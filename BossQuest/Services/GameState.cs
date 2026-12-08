using System.Text.Json;
using BossQuest.Models;
using Microsoft.JSInterop;

namespace BossQuest.Services;

public class GameState : IAsyncDisposable
{
    private readonly SupabaseService _supabase;
    private readonly IJSRuntime _js;
    private readonly SemaphoreSlim _loadLock = new(1, 1);
    private IJSObjectReference? _realtimeModule;
    private IJSObjectReference? _realtimeSubscription;
    private DotNetObjectReference<GameState>? _realtimeCallback;
    private Guid? _realtimePartyId;
    private bool _disposed;

    public event Action? OnStateChanged;

    public bool IsInitialized { get; private set; }
    public bool IsDemoMode { get; private set; }
    public bool IsAuthenticated => _supabase.IsAuthenticated;
    public bool HasAccess => IsAuthenticated || IsDemoMode;
    public bool IsBusy { get; private set; }
    public bool IsRealtimeConnected { get; private set; }
    public string? RealtimeError { get; private set; }
    public string? LastError { get; set; }

    public CharacterProfile CurrentUser { get; private set; } = new();
    public Party? CurrentParty { get; private set; }
    public BossEncounter? ActiveEncounter { get; private set; }
    public List<TaskItem> Tasks { get; private set; } = new();
    public List<CombatLogEntry> CombatLog { get; private set; } = new();
    public List<Boss> Bosses { get; private set; } = new();
    public List<ShopItem> ShopItems { get; private set; } = new();
    public List<InventoryItem> Inventory { get; private set; } = new();
    public FocusSession? ActiveFocusSession { get; set; }

    // Active buffs
    public bool HasArcaneFocusBuff { get; set; }
    public bool HasStreakFreezeBuff { get; set; }
    public bool HasAutoReviveBuff { get; set; }

    public static readonly string[] AvailableClasses = { "Warrior", "Mage", "Healer", "Rogue" };

    public GameState(SupabaseService supabase, IJSRuntime js)
    {
        _supabase = supabase;
        _js = js;
        SeedDemoData();
    }

    public async Task InitializeAsync()
    {
        if (IsInitialized) return;

        var hasSession = await _supabase.InitializeSessionAsync();
        if (hasSession)
        {
            IsDemoMode = false;
            await LoadFromSupabaseAsync();
        }
        IsInitialized = true;
        NotifyStateChanged();
    }

    public async Task<(bool Ok, string? Error)> SignInWithSupabaseAsync(string username, string password)
    {
        LastError = null;
        var (ok, error) = await _supabase.SignInAsync(username, password);
        if (!ok) return (false, error);

        IsDemoMode = false;
        IsInitialized = true;
        await LoadFromSupabaseAsync();
        if (!string.IsNullOrWhiteSpace(LastError))
            return (false, LastError);

        NotifyStateChanged();
        return (true, null);
    }

    public async Task<(bool Ok, string? Error)> SignUpWithSupabaseAsync(string username, string password)
    {
        LastError = null;
        var (ok, error) = await _supabase.SignUpAsync(username, password);
        if (!ok) return (false, error);

        IsDemoMode = false;
        IsInitialized = true;
        await LoadFromSupabaseAsync();
        if (!string.IsNullOrWhiteSpace(LastError))
            return (false, LastError);

        NotifyStateChanged();
        return (true, null);
    }

    public void EnterDemoMode()
    {
        LastError = null;
        RealtimeError = null;
        IsDemoMode = true;
        IsInitialized = true;
        SeedDemoData();
        NotifyStateChanged();
    }

    public async Task LogoutAsync()
    {
        LastError = null;
        IsDemoMode = false;
        RealtimeError = null;
        await StopRealtimeSubscriptionAsync();
        await _supabase.SignOutAsync();
        SeedDemoData();
        IsInitialized = true;
        NotifyStateChanged();
    }

    public async Task LoadFromSupabaseAsync()
    {
        if (!IsAuthenticated || _disposed) return;

        await _loadLock.WaitAsync();

        try
        {
            IsBusy = true;
            LastError = null;

            var profileDto = await _supabase.GetMyProfileAsync();
            if (profileDto == null)
            {
                LastError = "Profile not found. Make sure supabase_schema.sql has been executed in your Supabase SQL Editor.";
                return;
            }

            CurrentUser = MapProfile(profileDto);
            HasArcaneFocusBuff = ReadGearFlag(profileDto.EquippedGear, "arcane_focus");
            HasStreakFreezeBuff = ReadGearFlag(profileDto.EquippedGear, "streak_freeze");
            HasAutoReviveBuff = ReadGearFlag(profileDto.EquippedGear, "auto_revive");

            var bossesTask = _supabase.GetBossesAsync();
            var shopTask = _supabase.GetShopItemsAsync();
            var tasksTask = _supabase.GetTasksAsync();
            var invTask = _supabase.GetInventoryAsync();

            await Task.WhenAll(bossesTask, shopTask, tasksTask, invTask);

            Bosses = bossesTask.Result.Select(b => new Boss
            {
                Id = b.Id,
                Name = b.Name,
                Description = b.Description ?? "",
                ImageUrl = b.ImageUrl ?? "/images/bosses/default.png",
                BaseHp = b.BaseHp,
                Attack = b.Attack,
                Tier = b.Tier,
                XpReward = b.XpReward,
                GoldReward = b.GoldReward
            }).ToList();

            ShopItems = shopTask.Result.Select(MapShopItem).ToList();
            Tasks = tasksTask.Result.Select(MapTask).ToList();
            Inventory = invTask.Result.Select(i => new InventoryItem
            {
                Id = i.Id,
                UserId = i.UserId,
                ItemId = i.ItemId,
                Quantity = i.Quantity,
                IsEquipped = i.IsEquipped,
                PurchasedAt = i.PurchasedAt,
                Item = i.ShopItem != null ? MapShopItem(i.ShopItem) : ShopItems.FirstOrDefault(s => s.Id == i.ItemId)
            }).ToList();

            if (CurrentUser.PartyId.HasValue)
            {
                var partyDto = await _supabase.GetPartyAsync(CurrentUser.PartyId.Value);
                if (partyDto != null)
                {
                    var membersDto = await _supabase.GetPartyMembersAsync(partyDto.Id);
                    var members = membersDto.Select(MapProfile).ToList();
                    var encDto = await _supabase.GetActiveEncounterAsync(partyDto.Id);
                    var logsDto = await _supabase.GetCombatLogsAsync(partyDto.Id);

                    ActiveEncounter = encDto == null ? null : new BossEncounter
                    {
                        Id = encDto.Id,
                        PartyId = encDto.PartyId,
                        BossId = encDto.BossId,
                        Boss = Bosses.FirstOrDefault(b => b.Id == encDto.BossId),
                        CurrentHp = encDto.CurrentHp,
                        MaxHp = encDto.MaxHp,
                        IsDefeated = encDto.IsDefeated,
                        StartedAt = encDto.StartedAt,
                        DefeatedAt = encDto.DefeatedAt
                    };

                    CurrentParty = new Party
                    {
                        Id = partyDto.Id,
                        Name = partyDto.Name,
                        InviteCode = partyDto.InviteCode,
                        LeaderId = partyDto.LeaderId,
                        MaxMembers = partyDto.MaxMembers,
                        ActiveBossId = partyDto.ActiveBossId,
                        ActiveBoss = ActiveEncounter,
                        Members = members,
                        CreatedAt = partyDto.CreatedAt
                    };

                    CombatLog = logsDto
                        .AsEnumerable()
                        .Reverse()
                        .Select(l => new CombatLogEntry
                        {
                            Id = l.Id,
                            PartyId = l.PartyId,
                            EncounterId = l.EncounterId,
                            UserId = l.UserId,
                            Username = members.FirstOrDefault(m => m.Id == l.UserId)?.Username,
                            EventType = l.EventType,
                            Message = l.Message,
                            Value = l.Value,
                            CreatedAt = l.CreatedAt
                        })
                        .ToList();
                }
                else
                {
                    CurrentParty = null;
                    ActiveEncounter = null;
                    CombatLog = new();
                }
            }
            else
            {
                CurrentParty = null;
                ActiveEncounter = null;
                CombatLog = new();
            }
        }
        catch (Exception ex)
        {
            LastError = ex.Message.Contains("schema cache", StringComparison.OrdinalIgnoreCase)
                ? $"{ex.Message} — Please run supabase_schema.sql in your Supabase SQL Editor first."
                : ex.Message;
        }
        finally
        {
            IsBusy = false;
            try
            {
                await SynchronizeRealtimeSubscriptionAsync();
            }
            finally
            {
                _loadLock.Release();
                NotifyStateChanged();
            }
        }
    }

    [JSInvokable]
    public async Task HandleRealtimeUpdate()
    {
        if (!_disposed && IsAuthenticated && !IsDemoMode)
            await LoadFromSupabaseAsync();
    }

    [JSInvokable]
    public Task HandleRealtimeStatus(string status, string? detail)
    {
        if (_disposed)
            return Task.CompletedTask;

        IsRealtimeConnected = status == "connected";
        RealtimeError = status is "error" or "reconnecting" ? detail : null;
        NotifyStateChanged();
        return Task.CompletedTask;
    }

    [JSInvokable]
    public async Task<RealtimeSession?> RefreshRealtimeSession()
    {
        if (_disposed || !_supabase.IsAuthenticated)
            return null;

        if (!await _supabase.RefreshSessionAsync() || _supabase.CurrentSession is not { } session)
            return null;

        return new RealtimeSession(session.AccessToken, session.ExpiresAtUnix);
    }

    private async Task SynchronizeRealtimeSubscriptionAsync()
    {
        var partyId = IsAuthenticated && !IsDemoMode ? CurrentParty?.Id : null;
        if (partyId == _realtimePartyId && _realtimeSubscription != null)
            return;

        await StopRealtimeSubscriptionAsync();
        if (!partyId.HasValue || _disposed || _supabase.CurrentSession == null)
        {
            RealtimeError = null;
            return;
        }

        try
        {
            _realtimeModule ??= await _js.InvokeAsync<IJSObjectReference>("import", "./js/supabaseRealtime.js");
            _realtimeCallback ??= DotNetObjectReference.Create(this);
            var session = _supabase.CurrentSession;
            _realtimeSubscription = await _realtimeModule.InvokeAsync<IJSObjectReference>(
                "subscribe",
                _supabase.RealtimeEndpoint,
                _supabase.PublishableKey,
                session.AccessToken,
                session.ExpiresAtUnix,
                partyId.Value.ToString(),
                _realtimeCallback);
            _realtimePartyId = partyId;
            RealtimeError = null;
        }
        catch (JSException ex)
        {
            RealtimeError = $"Live party updates could not start: {ex.Message}";
            IsRealtimeConnected = false;
        }
    }

    private async Task StopRealtimeSubscriptionAsync()
    {
        var subscription = _realtimeSubscription;
        _realtimeSubscription = null;
        _realtimePartyId = null;
        IsRealtimeConnected = false;

        if (subscription == null)
            return;

        try
        {
            await subscription.InvokeVoidAsync("stop");
        }
        catch (JSDisconnectedException)
        {
        }
        finally
        {
            try
            {
                await subscription.DisposeAsync();
            }
            catch (JSDisconnectedException)
            {
            }
        }
    }

    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;

        await _loadLock.WaitAsync();
        try
        {
            await StopRealtimeSubscriptionAsync();
            _realtimeCallback?.Dispose();
            if (_realtimeModule != null)
            {
                try
                {
                    await _realtimeModule.DisposeAsync();
                }
                catch (JSDisconnectedException)
                {
                }
            }
        }
        finally
        {
            _loadLock.Release();
        }
    }

    public sealed record RealtimeSession(string AccessToken, long ExpiresAtUnix);

    private async Task RunRemoteAsync(Func<Task> remoteCall)
    {
        try
        {
            IsBusy = true;
            LastError = null;
            await remoteCall();
            await LoadFromSupabaseAsync();
        }
        catch (Exception ex)
        {
            LastError = ex.Message;
            NotifyStateChanged();
        }
        finally
        {
            IsBusy = false;
        }
    }

    // ── Async Actions (Supabase when signed in, Demo Mode otherwise) ───────────

    public Task CompleteTaskAsync(Guid taskId)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("complete_task", new { p_task_id = taskId }))
            : RunLocal(() => CompleteTask(taskId));

    public Task CompleteFocusSessionAsync()
    {
        int minutes = ActiveFocusSession?.DurationMinutes ?? 25;
        string subject = ActiveFocusSession?.SubjectLabel ?? "Deep Focus";
        if (!IsAuthenticated) return RunLocal(CompleteFocusSession);

        ActiveFocusSession = null;
        return RunRemoteAsync(() => _supabase.CallRpcAsync("complete_focus_session", new
        {
            p_duration_minutes = minutes,
            p_subject_label = subject
        }));
    }

    public Task SimulateBossAttackAsync()
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("retaliate_party"))
            : RunLocal(SimulateBossAttack);

    public Task StartNewDayAsync()
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("reset_dailies"))
            : RunLocal(StartNewDay);

    public Task AddTaskAsync(TaskItem task)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CreateTaskAsync(task))
            : RunLocal(() => AddTask(task));

    public Task UpdateTaskAsync(TaskItem task)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.UpdateTaskAsync(task))
            : RunLocal(() => UpdateTask(task));

    public Task DeleteTaskAsync(Guid taskId)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.DeleteTaskAsync(taskId))
            : RunLocal(() => DeleteTask(taskId));

    public Task SelectBossAsync(Guid bossId)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("start_boss_encounter", new { p_boss_id = bossId }))
            : RunLocal(() => SelectBoss(bossId));

    public Task PurchaseItemAsync(Guid itemId)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("purchase_shop_item", new { p_item_id = itemId }))
            : RunLocal(() => PurchaseItem(itemId));

    public Task EquipItemAsync(Guid inventoryId)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("use_or_toggle_inventory_item", new { p_inventory_id = inventoryId }))
            : RunLocal(() => EquipItem(inventoryId));

    public Task UseSkillAsync(string skillName)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("use_class_skill", new { p_skill_name = skillName }))
            : RunLocal(() => UseSkill(skillName));

    public Task CreatePartyAsync(string name)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("create_party", new { p_name = name }))
            : RunLocal(() => CreateParty(name));

    public Task JoinPartyAsync(string inviteCode)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("join_party_by_code", new { p_invite_code = inviteCode }))
            : RunLocal(() => JoinParty(inviteCode));

    public Task LeavePartyAsync()
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("leave_party"))
            : RunLocal(LeaveParty);

    public Task SetClassAsync(string className)
        => IsAuthenticated
            ? RunRemoteAsync(() => _supabase.CallRpcAsync("select_class", new { p_class = className }))
            : RunLocal(() => SetClass(className));

    private static Task RunLocal(Action action)
    {
        action();
        return Task.CompletedTask;
    }

    // ── Seed Data & Calculations ────────────────────────────────────────────────

    private void SeedDemoData()
    {
        HasArcaneFocusBuff = false;
        HasStreakFreezeBuff = false;
        HasAutoReviveBuff = false;
        ActiveFocusSession = null;

        var helgeId = Guid.NewGuid();
        CurrentUser = new CharacterProfile
        {
            Id = helgeId,
            Username = "Helge",
            Class = "Warrior",
            Level = 5,
            Xp = 65,
            XpToNext = 500,
            Hp = 42,
            MaxHp = 50,
            Mp = 20,
            MaxMp = 30,
            Gold = 350,
            Attack = 15,
            StreakDays = 7
        };

        var ariaId = Guid.NewGuid();
        var rivenId = Guid.NewGuid();
        var mariaId = Guid.NewGuid();

        var aria = new CharacterProfile
        {
            Id = ariaId,
            Username = "Aria",
            Class = "Healer",
            Level = 4,
            Xp = 30,
            XpToNext = 400,
            Hp = 48,
            MaxHp = 50,
            Mp = 25,
            MaxMp = 30,
            Gold = 220,
            Attack = 10,
            StreakDays = 5
        };

        var riven = new CharacterProfile
        {
            Id = rivenId,
            Username = "Riven",
            Class = "Mage",
            Level = 3,
            Xp = 80,
            XpToNext = 300,
            Hp = 35,
            MaxHp = 50,
            Mp = 30,
            MaxMp = 30,
            Gold = 180,
            Attack = 12,
            StreakDays = 3
        };

        var maria = new CharacterProfile
        {
            Id = mariaId,
            Username = "Maria",
            Class = "Rogue",
            Level = 4,
            Xp = 45,
            XpToNext = 400,
            Hp = 40,
            MaxHp = 50,
            Mp = 18,
            MaxMp = 30,
            Gold = 410,
            Attack = 14,
            StreakDays = 9
        };

        var partyId = Guid.NewGuid();
        CurrentParty = new Party
        {
            Id = partyId,
            Name = "Dragon Slayers",
            InviteCode = "BOSS2024",
            LeaderId = helgeId,
            Members = new List<CharacterProfile> { CurrentUser, aria, riven, maria }
        };
        CurrentUser.PartyId = partyId;

        Bosses = new List<Boss>
        {
            new Boss { Name = "The Procrastination Hydra", Description = "A many-headed beast that grows stronger every hour you delay. Each head whispers 'just five more minutes...'", BaseHp = 800, Attack = 12, Tier = "Normal", XpReward = 150, GoldReward = 80 },
            new Boss { Name = "Midterm Lich", Description = "An undead sorcerer fueled by forgotten formulas and unread chapters. Its phylactery is hidden inside a blue book.", BaseHp = 1200, Attack = 18, Tier = "Elite", XpReward = 300, GoldReward = 150 },
            new Boss { Name = "Syntax Error Golem", Description = "A hulking construct of tangled code and missing semicolons. It crashes through defenses with segfaults.", BaseHp = 1000, Attack = 15, Tier = "Normal", XpReward = 200, GoldReward = 100 },
            new Boss { Name = "Deadline Dragon", Description = "A colossal wyrm whose fiery breath incinerates schedules. It lands on the night before submission day.", BaseHp = 1500, Attack = 22, Tier = "Legendary", XpReward = 500, GoldReward = 250 },
            new Boss { Name = "All-Nighter Specter", Description = "A ghostly presence that drains your energy and blurs your vision. Fueled by caffeine and desperation.", BaseHp = 600, Attack = 10, Tier = "Normal", XpReward = 100, GoldReward = 60 },
            new Boss { Name = "Thesis Titan", Description = "An ancient colossus built from citation stacks and literature reviews. Its weak point is the methodology section.", BaseHp = 2000, Attack = 25, Tier = "Legendary", XpReward = 800, GoldReward = 400 }
        };

        var golem = Bosses[2];
        ActiveEncounter = new BossEncounter
        {
            PartyId = partyId,
            BossId = golem.Id,
            Boss = golem,
            CurrentHp = 680,
            MaxHp = 1000
        };
        CurrentParty.ActiveBossId = ActiveEncounter.Id;
        CurrentParty.ActiveBoss = ActiveEncounter;

        Tasks = new List<TaskItem>
        {
            new TaskItem { UserId = helgeId, Title = "Daily Review", Description = "Review today's lecture notes and summarize in Obsidian", TaskType = TaskType.Daily, Difficulty = Difficulty.Easy, CourseLabel = "CS 301", StreakCount = 7 },
            new TaskItem { UserId = helgeId, Title = "Flashcard Drill", Description = "Complete 25 spaced repetition flashcards", TaskType = TaskType.Daily, Difficulty = Difficulty.Easy, CourseLabel = "MATH 240", StreakCount = 5 },
            new TaskItem { UserId = helgeId, Title = "Class Attendance", Description = "Attend all scheduled university classes on time", TaskType = TaskType.Daily, Difficulty = Difficulty.Easy, CourseLabel = "CS 301", StreakCount = 12 },
            new TaskItem { UserId = helgeId, Title = "Finish Automata Problem Set", Description = "Solve questions 1-15 on DFA to NFA and regex equivalence", TaskType = TaskType.Quest, Difficulty = Difficulty.Hard, CourseLabel = "CS 301", DueDate = DateTime.UtcNow.AddDays(2) },
            new TaskItem { UserId = helgeId, Title = "Database Schema Design & ERD", Description = "Build normalized relational schema for the hospital information system", TaskType = TaskType.Quest, Difficulty = Difficulty.Medium, CourseLabel = "CS 302", DueDate = DateTime.UtcNow.AddDays(4) },
            new TaskItem { UserId = helgeId, Title = "Calculus Integration Worksheet", Description = "Solve integration by parts and trigonometric substitution drills", TaskType = TaskType.Quest, Difficulty = Difficulty.Easy, CourseLabel = "MATH 240", DueDate = DateTime.UtcNow.AddDays(1) },
            new TaskItem { UserId = helgeId, Title = "Final Project Architecture Proposal", Description = "Write complete architecture specification with component & sequence diagrams", TaskType = TaskType.Quest, Difficulty = Difficulty.Exam, CourseLabel = "CS 301", DueDate = DateTime.UtcNow.AddDays(6) }
        };

        CombatLog = new List<CombatLogEntry>
        {
            new CombatLogEntry { PartyId = partyId, UserId = helgeId, Username = "Helge", EventType = "damage", Message = "Helge dealt 25 DMG with 'Database Normalization Exercise'!", Value = 25, CreatedAt = DateTime.UtcNow.AddHours(-3) },
            new CombatLogEntry { PartyId = partyId, UserId = ariaId, Username = "Aria", EventType = "heal", Message = "Aria restored 15 HP to Riven with Healing Light!", Value = 15, CreatedAt = DateTime.UtcNow.AddHours(-2.5) },
            new CombatLogEntry { PartyId = partyId, UserId = rivenId, Username = "Riven", EventType = "critical", Message = "Riven dealt 42 CRIT DMG via Focus: 'Linear Algebra Matrix Inversion'!", Value = 42, CreatedAt = DateTime.UtcNow.AddHours(-2) },
            new CombatLogEntry { PartyId = partyId, EventType = "boss_attack", Message = "Syntax Error Golem retaliates! Party takes 15 DMG from missed daily reviews!", Value = 15, CreatedAt = DateTime.UtcNow.AddHours(-1) },
            new CombatLogEntry { PartyId = partyId, UserId = mariaId, Username = "Maria", EventType = "damage", Message = "Maria dealt 32 DMG with 'Data Structures Lab 4' (+8 Gold bonus)!", Value = 32, CreatedAt = DateTime.UtcNow.AddMinutes(-45) },
            new CombatLogEntry { PartyId = partyId, UserId = helgeId, Username = "Helge", EventType = "damage", Message = "Helge dealt 35 DMG with 'Finish Automata Homework'!", Value = 35, CreatedAt = DateTime.UtcNow.AddMinutes(-20) },
            new CombatLogEntry { PartyId = partyId, UserId = helgeId, Username = "Helge", EventType = "skill_use", Message = "Helge activated Power Strike! Next attack deals 1.5x damage!", Value = 0, CreatedAt = DateTime.UtcNow.AddMinutes(-5) }
        };

        ShopItems = new List<ShopItem>
        {
            new ShopItem { Name = "Wooden Sword", Description = "A humble training blade. Every hero starts somewhere.", Category = "weapon", GoldCost = 0, StatBonus = new Dictionary<string, int> { { "attack", 2 } }, RequiredLevel = 1 },
            new ShopItem { Name = "Iron Broadsword", Description = "Reliable steel for crunch-time cramming sessions.", Category = "weapon", GoldCost = 100, StatBonus = new Dictionary<string, int> { { "attack", 5 } }, RequiredLevel = 3 },
            new ShopItem { Name = "Scholar's Staff", Description = "Channels arcane study focus into devastating critical strikes.", Category = "weapon", GoldCost = 150, StatBonus = new Dictionary<string, int> { { "attack", 4 }, { "max_mp", 10 } }, RequiredLevel = 3 },
            new ShopItem { Name = "Leather Cap", Description = "Basic head protection against GPA drops.", Category = "helmet", GoldCost = 50, StatBonus = new Dictionary<string, int> { { "max_hp", 5 } }, RequiredLevel = 1 },
            new ShopItem { Name = "Mage's Hood", Description = "Enhances concentration and deep focus stamina.", Category = "helmet", GoldCost = 120, StatBonus = new Dictionary<string, int> { { "max_mp", 15 } }, RequiredLevel = 4 },
            new ShopItem { Name = "Chainmail Vest", Description = "Sturdy armor forged to withstand grueling exam weeks.", Category = "armor", GoldCost = 200, StatBonus = new Dictionary<string, int> { { "max_hp", 20 } }, RequiredLevel = 4 },
            new ShopItem { Name = "HP Potion (Small)", Description = "Restores 15 HP immediately. Tastes like citrus energy drink.", Category = "potion", GoldCost = 30, StatBonus = new Dictionary<string, int> { { "hp_restore", 15 } }, RequiredLevel = 1, IsConsumable = true },
            new ShopItem { Name = "HP Potion (Large)", Description = "Restores 40 HP immediately. Infused with double espresso.", Category = "potion", GoldCost = 80, StatBonus = new Dictionary<string, int> { { "hp_restore", 40 } }, RequiredLevel = 2, IsConsumable = true },
            new ShopItem { Name = "XP Scroll", Description = "Grants 50 bonus XP instantly upon reading.", Category = "potion", GoldCost = 100, StatBonus = new Dictionary<string, int> { { "xp_bonus", 50 } }, RequiredLevel = 1, IsConsumable = true },
            new ShopItem { Name = "Streak Freeze Shield", Description = "Shields your daily habit streak from breaking for one missed day.", Category = "shield", GoldCost = 150, StatBonus = new Dictionary<string, int> { { "streak_protection", 1 } }, RequiredLevel = 1, IsConsumable = true },
            new ShopItem { Name = "Golden Quill", Description = "A glittering heirloom quill marking a peerless scholar.", Category = "cosmetic", GoldCost = 300, StatBonus = new Dictionary<string, int>(), RequiredLevel = 5 },
            new ShopItem { Name = "Phoenix Feather Cape", Description = "Grants emergency auto-revive if your HP reaches 0.", Category = "shield", GoldCost = 450, StatBonus = new Dictionary<string, int> { { "auto_revive", 1 } }, RequiredLevel = 5, IsConsumable = true }
        };

        Inventory = new List<InventoryItem>
        {
            new InventoryItem { UserId = helgeId, ItemId = ShopItems[0].Id, Item = ShopItems[0], IsEquipped = true, Quantity = 1 },
            new InventoryItem { UserId = helgeId, ItemId = ShopItems[6].Id, Item = ShopItems[6], IsEquipped = false, Quantity = 2 }
        };
    }

    public int CalculateDamage(Difficulty diff, bool isFocus = false)
    {
        int baseDmg = diff switch
        {
            Difficulty.Easy => 10,
            Difficulty.Medium => 20,
            Difficulty.Hard => 35,
            Difficulty.Exam => 50,
            _ => 10
        };
        baseDmg += CurrentUser.Attack / 2;

        double multiplier = 1.0;
        if (CurrentUser.Class == "Warrior" && (diff == Difficulty.Hard || diff == Difficulty.Exam))
            multiplier = 1.5;

        if (CurrentUser.Class == "Rogue")
            multiplier *= 1.1;

        if (isFocus)
        {
            multiplier *= 1.25;
            if (CurrentUser.Class == "Mage")
                multiplier *= 1.3;
        }

        return Math.Max(5, (int)(baseDmg * multiplier));
    }

    public int CalculateGold(Difficulty diff)
    {
        int baseGold = diff switch
        {
            Difficulty.Easy => 5,
            Difficulty.Medium => 10,
            Difficulty.Hard => 20,
            Difficulty.Exam => 35,
            _ => 5
        };
        if (CurrentUser.Class == "Rogue")
            baseGold = (int)(baseGold * 1.25);
        return baseGold;
    }

    public int CalculateXp(Difficulty diff, bool isFocus = false)
    {
        int baseXp = diff switch
        {
            Difficulty.Easy => 10,
            Difficulty.Medium => 20,
            Difficulty.Hard => 35,
            Difficulty.Exam => 50,
            _ => 10
        };
        if (CurrentUser.Class == "Mage" && isFocus)
            baseXp = (int)(baseXp * 1.3);

        return baseXp;
    }

    public int PreviewFocusDamage(int minutes)
    {
        int baseDmg = minutes >= 50 ? 55 : 30;
        baseDmg += CurrentUser.Attack / 3;
        double multiplier = 1.25;
        if (CurrentUser.Class == "Mage") multiplier *= 1.3;
        return (int)(baseDmg * multiplier);
    }

    // ── Local Demo-Mode Mutations ───────────────────────────────────────────────

    public void CompleteTask(Guid taskId)
    {
        var task = Tasks.FirstOrDefault(t => t.Id == taskId);
        if (task == null || task.IsCompleted) return;

        task.IsCompleted = true;
        task.CompletedAt = DateTime.UtcNow;

        int damage = CalculateDamage(task.Difficulty);
        int xp = CalculateXp(task.Difficulty);
        int gold = CalculateGold(task.Difficulty);

        task.DamageDealt = damage;
        task.XpReward = xp;
        task.GoldReward = gold;

        CurrentUser.Xp += xp;
        CurrentUser.Gold += gold;

        if (task.TaskType == TaskType.Daily)
        {
            task.StreakCount++;
            CurrentUser.StreakDays++;
        }

        DealDamageToBoss(damage, $"{CurrentUser.Username} dealt {damage} DMG with '{task.Title}'!");

        CheckLevelUp();
        NotifyStateChanged();
    }

    public void StartFocusSession(int minutes, string subject)
    {
        ActiveFocusSession = new FocusSession
        {
            UserId = CurrentUser.Id,
            DurationMinutes = minutes,
            SubjectLabel = string.IsNullOrWhiteSpace(subject) ? "Deep Work" : subject,
            StartedAt = DateTime.UtcNow
        };
        NotifyStateChanged();
    }

    public void CompleteFocusSession()
    {
        int minutes = ActiveFocusSession?.DurationMinutes ?? 25;
        string subject = ActiveFocusSession?.SubjectLabel ?? "Deep Focus";

        int damage = PreviewFocusDamage(minutes);
        int mpRestore = minutes >= 50 ? 10 : 5;
        int xpEarn = minutes >= 50 ? 40 : 20;
        int goldEarn = minutes >= 50 ? 15 : 8;
        if (CurrentUser.Class == "Mage") xpEarn = (int)(xpEarn * 1.3);
        if (CurrentUser.Class == "Rogue") goldEarn = (int)(goldEarn * 1.25);
        if (HasArcaneFocusBuff)
        {
            xpEarn *= 2;
            HasArcaneFocusBuff = false;
        }

        CurrentUser.Mp = Math.Min(CurrentUser.Mp + mpRestore, CurrentUser.MaxMp);
        CurrentUser.Xp += xpEarn;
        CurrentUser.Gold += goldEarn;

        DealDamageToBoss(damage, $"⚡ {CurrentUser.Username} landed a CRITICAL STRIKE of {damage} DMG via Focus: '{subject}'! (+{mpRestore} MP, +{xpEarn} XP, +{goldEarn} Gold)");

        ActiveFocusSession = null;
        CheckLevelUp();
        NotifyStateChanged();
    }

    public void DealDamageToBoss(int amount, string message)
    {
        if (ActiveEncounter == null || ActiveEncounter.IsDefeated) return;

        ActiveEncounter.CurrentHp = Math.Max(0, ActiveEncounter.CurrentHp - amount);

        var logEntry = new CombatLogEntry
        {
            PartyId = CurrentParty?.Id ?? Guid.Empty,
            EncounterId = ActiveEncounter.Id,
            UserId = CurrentUser.Id,
            Username = CurrentUser.Username,
            EventType = message.Contains("CRITICAL") || message.Contains("CRIT") ? "critical" : "damage",
            Message = message,
            Value = amount,
            CreatedAt = DateTime.UtcNow
        };
        CombatLog.Add(logEntry);

        if (ActiveEncounter.CurrentHp <= 0)
        {
            ActiveEncounter.IsDefeated = true;
            ActiveEncounter.DefeatedAt = DateTime.UtcNow;
            var boss = ActiveEncounter.Boss;
            if (boss != null)
            {
                CurrentUser.Xp += boss.XpReward;
                CurrentUser.Gold += boss.GoldReward;

                CombatLog.Add(new CombatLogEntry
                {
                    PartyId = CurrentParty?.Id ?? Guid.Empty,
                    EventType = "boss_defeat",
                    Message = $"🏆 {boss.Name} has been SLAIN! Party earned {boss.XpReward} XP and {boss.GoldReward} Gold!",
                    Value = 0,
                    CreatedAt = DateTime.UtcNow
                });
            }
        }
    }

    public void SimulateBossAttack()
    {
        if (ActiveEncounter == null || ActiveEncounter.IsDefeated) return;

        int attackPower = ActiveEncounter.Boss?.Attack ?? 15;
        CurrentUser.Hp = Math.Max(0, CurrentUser.Hp - attackPower);

        if (CurrentParty != null)
        {
            foreach (var member in CurrentParty.Members)
            {
                if (member.Id != CurrentUser.Id)
                    member.Hp = Math.Max(0, member.Hp - attackPower);
            }
        }

        AddCombatLog("boss_attack", $"💥 {ActiveEncounter.Boss?.Name ?? "The Boss"} unleashes Retaliation! Everyone in the party took {attackPower} DMG!", attackPower);

        if (CurrentUser.Hp <= 0)
        {
            if (HasAutoReviveBuff)
            {
                HasAutoReviveBuff = false;
                CurrentUser.Hp = Math.Max(1, CurrentUser.MaxHp / 2);
                AddCombatLog("revive", $"🔥 Phoenix Feather Cape triggered! {CurrentUser.Username} auto-revived with {CurrentUser.Hp} HP!", CurrentUser.Hp, CurrentUser.Id, CurrentUser.Username);
            }
            else
            {
                AddCombatLog("player_down", $"💀 {CurrentUser.Username} has fallen! Drink a potion or use Healing Light to recover.", 0, CurrentUser.Id, CurrentUser.Username);
            }
        }

        NotifyStateChanged();
    }

    public void StartNewDay()
    {
        var dailies = Tasks.Where(t => t.TaskType == TaskType.Daily).ToList();
        var missedDailies = dailies.Where(t => !t.IsCompleted).ToList();

        if (missedDailies.Count > 0)
        {
            if (HasStreakFreezeBuff)
            {
                HasStreakFreezeBuff = false;
                AddCombatLog("revive", $"🛡️ Streak Freeze Shield activated! {missedDailies.Count} missed daily habit(s) were forgiven and your streak is safe.", 0, CurrentUser.Id, CurrentUser.Username);
            }
            else
            {
                CurrentUser.StreakDays = 0;
                foreach (var missed in missedDailies)
                    missed.StreakCount = 0;

                AddCombatLog("boss_attack", $"⚠️ Midnight passed with {missedDailies.Count} incomplete daily habit(s)! Daily streaks reset.");
                SimulateBossAttack();
            }
        }
        else
        {
            AddCombatLog("revive", $"🌅 New day started! All {dailies.Count} daily habits completed yesterday — streaks preserved!", 0, CurrentUser.Id, CurrentUser.Username);
        }

        foreach (var daily in dailies)
        {
            daily.IsCompleted = false;
            daily.CompletedAt = null;
        }

        NotifyStateChanged();
    }

    public void AddTask(TaskItem task)
    {
        task.UserId = CurrentUser.Id;
        Tasks.Add(task);
        NotifyStateChanged();
    }

    public void UpdateTask(TaskItem task)
    {
        var idx = Tasks.FindIndex(t => t.Id == task.Id);
        if (idx >= 0) Tasks[idx] = task;
        NotifyStateChanged();
    }

    public void DeleteTask(Guid taskId)
    {
        Tasks.RemoveAll(t => t.Id == taskId);
        NotifyStateChanged();
    }

    public void SelectBoss(Guid bossId)
    {
        var boss = Bosses.FirstOrDefault(b => b.Id == bossId);
        if (boss == null) return;

        int partySize = CurrentParty?.Members.Count ?? 1;
        int scaledHp = (int)(boss.BaseHp * (1 + 0.25 * (partySize - 1)));

        ActiveEncounter = new BossEncounter
        {
            PartyId = CurrentParty?.Id ?? Guid.Empty,
            BossId = boss.Id,
            Boss = boss,
            CurrentHp = scaledHp,
            MaxHp = scaledHp
        };

        if (CurrentParty != null)
        {
            CurrentParty.ActiveBossId = ActiveEncounter.Id;
            CurrentParty.ActiveBoss = ActiveEncounter;
        }

        CombatLog.Add(new CombatLogEntry
        {
            PartyId = CurrentParty?.Id ?? Guid.Empty,
            EncounterId = ActiveEncounter.Id,
            EventType = "damage",
            Message = $"⚔️ The party engaged {boss.Name}! ({scaledHp} HP)",
            Value = 0,
            CreatedAt = DateTime.UtcNow
        });

        NotifyStateChanged();
    }

    public void PurchaseItem(Guid itemId)
    {
        var item = ShopItems.FirstOrDefault(i => i.Id == itemId);
        if (item == null || CurrentUser.Gold < item.GoldCost) return;
        if (CurrentUser.Level < item.RequiredLevel) return;

        var existing = Inventory.FirstOrDefault(i => i.ItemId == itemId);
        if (existing != null && !item.IsConsumable) return;

        CurrentUser.Gold -= item.GoldCost;

        if (existing != null && item.IsConsumable)
        {
            existing.Quantity++;
        }
        else
        {
            Inventory.Add(new InventoryItem
            {
                UserId = CurrentUser.Id,
                ItemId = item.Id,
                Item = item,
                Quantity = 1
            });
        }
        NotifyStateChanged();
    }

    public void EquipItem(Guid inventoryId)
    {
        var inv = Inventory.FirstOrDefault(i => i.Id == inventoryId);
        if (inv?.Item == null) return;

        if (inv.Item.IsConsumable)
        {
            if (inv.Item.StatBonus.ContainsKey("hp_restore") && CurrentUser.Hp >= CurrentUser.MaxHp) return;
            if (inv.Item.StatBonus.ContainsKey("streak_protection") && HasStreakFreezeBuff) return;
            if (inv.Item.StatBonus.ContainsKey("auto_revive") && HasAutoReviveBuff) return;

            foreach (var kvp in inv.Item.StatBonus)
            {
                switch (kvp.Key)
                {
                    case "hp_restore":
                        CurrentUser.Hp = Math.Min(CurrentUser.Hp + kvp.Value, CurrentUser.MaxHp);
                        AddCombatLog("heal", $"🧪 {CurrentUser.Username} drank {inv.Item.Name} and recovered {kvp.Value} HP!", kvp.Value, CurrentUser.Id, CurrentUser.Username);
                        break;
                    case "xp_bonus":
                        CurrentUser.Xp += kvp.Value;
                        AddCombatLog("revive", $"✨ {CurrentUser.Username} consumed {inv.Item.Name} and gained {kvp.Value} XP!", kvp.Value, CurrentUser.Id, CurrentUser.Username);
                        CheckLevelUp();
                        break;
                    case "streak_protection":
                        HasStreakFreezeBuff = true;
                        AddCombatLog("revive", $"🛡️ {CurrentUser.Username} activated {inv.Item.Name}! Daily streak is shielded for the next missed day.", 0, CurrentUser.Id, CurrentUser.Username);
                        break;
                    case "auto_revive":
                        HasAutoReviveBuff = true;
                        AddCombatLog("revive", $"🔥 {CurrentUser.Username} equipped {inv.Item.Name}! Auto-revive is ready if HP hits 0.", 0, CurrentUser.Id, CurrentUser.Username);
                        break;
                }
            }
            inv.Quantity--;
            if (inv.Quantity <= 0)
                Inventory.Remove(inv);
        }
        else
        {
            var sameCategory = Inventory.Where(i => i.Item?.Category == inv.Item.Category && i.Id != inv.Id && i.IsEquipped);
            foreach (var other in sameCategory)
            {
                other.IsEquipped = false;
                RemoveStatBonus(other.Item);
            }

            inv.IsEquipped = !inv.IsEquipped;
            if (inv.IsEquipped)
                ApplyStatBonus(inv.Item);
            else
                RemoveStatBonus(inv.Item);
        }
        NotifyStateChanged();
    }

    private void ApplyStatBonus(ShopItem? item)
    {
        if (item == null) return;
        foreach (var stat in item.StatBonus)
        {
            if (stat.Key == "attack") CurrentUser.Attack += stat.Value;
            if (stat.Key == "max_hp") { CurrentUser.MaxHp += stat.Value; CurrentUser.Hp += stat.Value; }
            if (stat.Key == "max_mp") { CurrentUser.MaxMp += stat.Value; CurrentUser.Mp += stat.Value; }
        }
    }

    private void RemoveStatBonus(ShopItem? item)
    {
        if (item == null) return;
        foreach (var stat in item.StatBonus)
        {
            if (stat.Key == "attack") CurrentUser.Attack = Math.Max(5, CurrentUser.Attack - stat.Value);
            if (stat.Key == "max_hp") { CurrentUser.MaxHp = Math.Max(20, CurrentUser.MaxHp - stat.Value); CurrentUser.Hp = Math.Min(CurrentUser.Hp, CurrentUser.MaxHp); }
            if (stat.Key == "max_mp") { CurrentUser.MaxMp = Math.Max(10, CurrentUser.MaxMp - stat.Value); CurrentUser.Mp = Math.Min(CurrentUser.Mp, CurrentUser.MaxMp); }
        }
    }

    public void UseSkill(string skillName)
    {
        switch (skillName)
        {
            case "Power Strike" when CurrentUser.Mp >= 10:
                CurrentUser.Mp -= 10;
                int psDmg = (int)(CurrentUser.Attack * 1.5);
                DealDamageToBoss(psDmg, $"{CurrentUser.Username} executed Power Strike for {psDmg} DMG!");
                break;

            case "Arcane Focus" when CurrentUser.Mp >= 15:
                CurrentUser.Mp -= 15;
                HasArcaneFocusBuff = true;
                AddCombatLog("skill_use", $"🔮 {CurrentUser.Username} cast Arcane Focus! Next focus session awards 2x XP!", 0, CurrentUser.Id, CurrentUser.Username);
                break;

            case "Healing Light" when CurrentUser.Mp >= 20:
                CurrentUser.Mp -= 20;
                if (CurrentParty != null && CurrentParty.Members.Any())
                {
                    var lowest = CurrentParty.Members.OrderBy(m => (double)m.Hp / m.MaxHp).First();
                    lowest.Hp = Math.Min(lowest.Hp + 20, lowest.MaxHp);
                    AddCombatLog("heal", $"💚 {CurrentUser.Username} cast Healing Light on {lowest.Username}, restoring 20 HP!", 20, CurrentUser.Id, CurrentUser.Username);
                }
                else
                {
                    CurrentUser.Hp = Math.Min(CurrentUser.Hp + 20, CurrentUser.MaxHp);
                }
                break;

            case "Gold Rush" when CurrentUser.Mp >= 10:
                CurrentUser.Mp -= 10;
                CurrentUser.Gold += 35;
                AddCombatLog("skill_use", $"💰 {CurrentUser.Username} activated Gold Rush and scavenged 35 Gold!", 35, CurrentUser.Id, CurrentUser.Username);
                break;
        }
        NotifyStateChanged();
    }

    public void CreateParty(string name)
    {
        if (string.IsNullOrWhiteSpace(name)) return;
        var newPartyId = Guid.NewGuid();
        CurrentParty = new Party
        {
            Id = newPartyId,
            Name = name,
            InviteCode = "QUEST" + new Random().Next(100, 999),
            LeaderId = CurrentUser.Id,
            Members = new List<CharacterProfile> { CurrentUser }
        };
        CurrentUser.PartyId = newPartyId;
        AddCombatLog("revive", $"🛡️ Party '{name}' formed by {CurrentUser.Username}!");
        NotifyStateChanged();
    }

    public void JoinParty(string inviteCode)
    {
        if (string.IsNullOrWhiteSpace(inviteCode)) return;
        if (CurrentParty != null && CurrentParty.InviteCode.Equals(inviteCode.Trim(), StringComparison.OrdinalIgnoreCase))
            return;

        var joinedPartyId = Guid.NewGuid();
        CurrentParty = new Party
        {
            Id = joinedPartyId,
            Name = "Fellowship of " + inviteCode.ToUpper(),
            InviteCode = inviteCode.ToUpper(),
            LeaderId = Guid.NewGuid(),
            Members = new List<CharacterProfile>
            {
                new CharacterProfile { Username = "PartyLeader", Class = "Mage", Level = 5, Hp = 45, MaxHp = 50 },
                CurrentUser
            }
        };
        CurrentUser.PartyId = joinedPartyId;
        NotifyStateChanged();
    }

    public void LeaveParty()
    {
        CurrentUser.PartyId = null;
        CurrentParty = null;
        ActiveEncounter = null;
        NotifyStateChanged();
    }

    public void SetClass(string className)
    {
        if (CurrentUser.Level < 3 || !AvailableClasses.Contains(className) || CurrentUser.Class == className)
            return;

        CurrentUser.Class = className;
        if (className != "Mage")
            HasArcaneFocusBuff = false;

        AddCombatLog("skill_use", $"🎭 {CurrentUser.Username} switched class to {className} ({CurrentUser.ClassRoleTitle})!", 0, CurrentUser.Id, CurrentUser.Username);
        NotifyStateChanged();
    }

    private void CheckLevelUp()
    {
        while (CurrentUser.Xp >= CurrentUser.XpToNext)
        {
            CurrentUser.Xp -= CurrentUser.XpToNext;
            CurrentUser.Level++;
            CurrentUser.XpToNext = 100 * CurrentUser.Level;
            CurrentUser.MaxHp += 10;
            CurrentUser.MaxMp += 5;
            CurrentUser.Attack += 2;
            CurrentUser.Hp = CurrentUser.MaxHp;
            CurrentUser.Mp = CurrentUser.MaxMp;

            AddCombatLog("revive", $"🎉 LEVEL UP! {CurrentUser.Username} reached Level {CurrentUser.Level}! (+10 Max HP, +5 Max MP, +2 ATK)", 0, CurrentUser.Id, CurrentUser.Username);
        }
    }

    private void AddCombatLog(string eventType, string message, int value = 0, Guid? userId = null, string? username = null)
    {
        CombatLog.Add(new CombatLogEntry
        {
            PartyId = CurrentParty?.Id ?? Guid.Empty,
            EncounterId = ActiveEncounter?.Id,
            UserId = userId,
            Username = username,
            EventType = eventType,
            Message = message,
            Value = value,
            CreatedAt = DateTime.UtcNow
        });
    }

    // ── DTO Mappers ─────────────────────────────────────────────────────────────

    private static CharacterProfile MapProfile(ProfileDto dto) => new()
    {
        Id = dto.Id,
        Username = dto.Username,
        AvatarUrl = dto.AvatarUrl ?? "/images/avatars/default.png",
        Class = dto.Class,
        Level = dto.Level,
        Xp = dto.Xp,
        XpToNext = dto.XpToNext,
        Hp = dto.Hp,
        MaxHp = dto.MaxHp,
        Mp = dto.Mp,
        MaxMp = dto.MaxMp,
        Gold = dto.Gold,
        Attack = dto.Attack,
        StreakDays = dto.StreakDays,
        PartyId = dto.PartyId,
        CreatedAt = dto.CreatedAt
    };

    private static ShopItem MapShopItem(ShopItemDto dto) => new()
    {
        Id = dto.Id,
        Name = dto.Name,
        Description = dto.Description ?? "",
        Category = dto.Category,
        ImageUrl = dto.ImageUrl ?? "/images/items/default.png",
        GoldCost = dto.GoldCost,
        StatBonus = dto.StatBonus ?? new(),
        RequiredLevel = dto.RequiredLevel,
        RequiredClass = dto.RequiredClass ?? "Any",
        IsConsumable = dto.IsConsumable
    };

    private static TaskItem MapTask(TaskDto dto) => new()
    {
        Id = dto.Id,
        UserId = dto.UserId,
        Title = dto.Title,
        Description = dto.Description ?? "",
        TaskType = dto.TaskType == "daily" ? TaskType.Daily : TaskType.Quest,
        Difficulty = dto.Difficulty switch
        {
            "easy" => Difficulty.Easy,
            "hard" => Difficulty.Hard,
            "exam" => Difficulty.Exam,
            _ => Difficulty.Medium
        },
        CourseLabel = dto.CourseLabel,
        DueDate = dto.DueDate,
        IsCompleted = dto.IsCompleted,
        CompletedAt = dto.CompletedAt,
        DamageDealt = dto.DamageDealt,
        XpReward = dto.XpReward,
        GoldReward = dto.GoldReward,
        StreakCount = dto.StreakCount,
        CreatedAt = dto.CreatedAt
    };

    private static bool ReadGearFlag(Dictionary<string, JsonElement>? gear, string key)
    {
        if (gear == null || !gear.TryGetValue(key, out var val)) return false;
        return val.ValueKind == JsonValueKind.True;
    }

    public void NotifyStateChanged() => OnStateChanged?.Invoke();
}
