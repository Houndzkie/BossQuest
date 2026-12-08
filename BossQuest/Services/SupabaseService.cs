using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using BossQuest.Models;
using Microsoft.Extensions.Configuration;
using Microsoft.JSInterop;

namespace BossQuest.Services;

/// <summary>
/// Lightweight Supabase Auth, PostgREST, and RPC client using HttpClient + localStorage session persistence.
/// </summary>
public class SupabaseService
{
    private const string SessionStorageKey = "bossquest_supabase_session";

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        PropertyNameCaseInsensitive = true
    };

    private readonly HttpClient _http;
    private readonly IJSRuntime _js;
    private readonly string _baseUrl;
    private readonly string _publishableKey;

    public SupabaseSession? CurrentSession { get; private set; }
    public bool IsConfigured => !string.IsNullOrWhiteSpace(_baseUrl) && !string.IsNullOrWhiteSpace(_publishableKey);
    public bool IsAuthenticated => CurrentSession != null && !string.IsNullOrWhiteSpace(CurrentSession.AccessToken);
    public string RealtimeEndpoint => _baseUrl;
    public string PublishableKey => _publishableKey;

    public SupabaseService(HttpClient http, IJSRuntime js, IConfiguration config)
    {
        _http = http;
        _js = js;
        _baseUrl = (config["Supabase:Url"] ?? "").TrimEnd('/');
        _publishableKey = (config["Supabase:PublishableKey"] ?? "").Trim();
    }

    public async Task<bool> InitializeSessionAsync()
    {
        if (!IsConfigured) return false;

        try
        {
            var raw = await _js.InvokeAsync<string?>("localStorage.getItem", SessionStorageKey);
            if (string.IsNullOrWhiteSpace(raw)) return false;

            var session = JsonSerializer.Deserialize<SupabaseSession>(raw, JsonOpts);
            if (session == null || string.IsNullOrWhiteSpace(session.AccessToken))
            {
                await ClearSessionAsync();
                return false;
            }

            CurrentSession = session;

            // Refresh if expiring within 60 seconds
            if (session.ExpiresAtUnix > 0 && DateTimeOffset.UtcNow.ToUnixTimeSeconds() >= session.ExpiresAtUnix - 60)
            {
                return await RefreshSessionAsync();
            }

            // Validate active user token
            var userResp = await SendAuthAsync(HttpMethod.Get, "/auth/v1/user", null, includeBearer: true);
            if (!userResp.IsSuccessStatusCode)
            {
                return await RefreshSessionAsync();
            }

            return true;
        }
        catch
        {
            await ClearSessionAsync();
            return false;
        }
    }

    public static bool IsValidUsername(string username)
    {
        var value = username.Trim();
        return value.Length is >= 2 and <= 24
            && char.IsAsciiLetterOrDigit(value[0])
            && value.All(character => char.IsAsciiLetterOrDigit(character) || character is '_' or '-');
    }

    private static string ToAuthEmail(string username)
        => $"{username.Trim().ToLowerInvariant()}@login.bossquest.invalid";

    public async Task<(bool Ok, string? Error)> SignUpAsync(string username, string password)
    {
        if (!IsConfigured) return (false, "Supabase is not configured.");
        if (!IsValidUsername(username)) return (false, "Username must be 2-24 characters and use letters, numbers, underscores, or hyphens.");

        var payload = new
        {
            email = ToAuthEmail(username),
            password,
            data = new { username = username.Trim() }
        };

        var resp = await SendAuthAsync(HttpMethod.Post, "/auth/v1/signup", payload, includeBearer: false);
        var body = await resp.Content.ReadAsStringAsync();

        if (!resp.IsSuccessStatusCode)
            return (false, ExtractError(body, "Sign up failed."));

        var auth = JsonSerializer.Deserialize<AuthTokenResponse>(body, JsonOpts);
        if (auth != null && !string.IsNullOrWhiteSpace(auth.AccessToken) && auth.User != null)
        {
            await SaveSessionAsync(auth);
            return (true, null);
        }

        // Try immediate sign-in; if Supabase still enforces email confirmation server-side, explain how to turn it off.
        var (signInOk, signInError) = await SignInAsync(username, password);
        if (signInOk)
            return (true, null);

        return (false, $"Username-only accounts use non-deliverable internal addresses. Disable email confirmation in Supabase Dashboard -> Authentication -> Providers -> Email, then try again. ({signInError})");
    }

    public async Task<(bool Ok, string? Error)> SignInAsync(string username, string password)
    {
        if (!IsConfigured) return (false, "Supabase is not configured.");
        if (!IsValidUsername(username)) return (false, "Username must be 2-24 characters and use letters, numbers, underscores, or hyphens.");

        var payload = new { email = ToAuthEmail(username), password };
        var resp = await SendAuthAsync(HttpMethod.Post, "/auth/v1/token?grant_type=password", payload, includeBearer: false);
        var body = await resp.Content.ReadAsStringAsync();

        if (!resp.IsSuccessStatusCode)
            return (false, ExtractError(body, "Invalid username or password."));

        var auth = JsonSerializer.Deserialize<AuthTokenResponse>(body, JsonOpts);
        if (auth == null || string.IsNullOrWhiteSpace(auth.AccessToken) || auth.User == null)
            return (false, "Authentication response was incomplete.");

        await SaveSessionAsync(auth);
        return (true, null);
    }

    public async Task SignOutAsync()
    {
        try
        {
            if (IsAuthenticated)
                await SendAuthAsync(HttpMethod.Post, "/auth/v1/logout", null, includeBearer: true);
        }
        catch
        {
            // Ignore network errors during sign-out cleanup
        }
        finally
        {
            await ClearSessionAsync();
        }
    }

    public async Task<bool> RefreshSessionAsync()
    {
        if (CurrentSession == null || string.IsNullOrWhiteSpace(CurrentSession.RefreshToken))
        {
            await ClearSessionAsync();
            return false;
        }

        var payload = new { refresh_token = CurrentSession.RefreshToken };
        var resp = await SendAuthAsync(HttpMethod.Post, "/auth/v1/token?grant_type=refresh_token", payload, includeBearer: false);
        if (!resp.IsSuccessStatusCode)
        {
            await ClearSessionAsync();
            return false;
        }

        var body = await resp.Content.ReadAsStringAsync();
        var auth = JsonSerializer.Deserialize<AuthTokenResponse>(body, JsonOpts);
        if (auth == null || string.IsNullOrWhiteSpace(auth.AccessToken) || auth.User == null)
        {
            await ClearSessionAsync();
            return false;
        }

        await SaveSessionAsync(auth);
        return true;
    }

    // ── Data & RPC Methods ──────────────────────────────────────────────────────

    public async Task<ProfileDto?> GetMyProfileAsync()
    {
        if (CurrentSession == null) return null;
        var list = await GetListAsync<ProfileDto>($"/rest/v1/profiles?id=eq.{CurrentSession.UserId}&select=*");
        return list.FirstOrDefault();
    }

    public async Task<PartyDto?> GetPartyAsync(Guid partyId)
    {
        var list = await GetListAsync<PartyDto>($"/rest/v1/parties?id=eq.{partyId}&select=*");
        return list.FirstOrDefault();
    }

    public async Task<List<ProfileDto>> GetPartyMembersAsync(Guid partyId)
        => await GetListAsync<ProfileDto>($"/rest/v1/profiles?party_id=eq.{partyId}&select=*");

    public async Task<List<BossDto>> GetBossesAsync()
        => await GetListAsync<BossDto>("/rest/v1/bosses?select=*");

    public async Task<BossEncounterDto?> GetActiveEncounterAsync(Guid partyId)
    {
        var list = await GetListAsync<BossEncounterDto>(
            $"/rest/v1/boss_encounters?party_id=eq.{partyId}&is_defeated=eq.false&order=started_at.desc&limit=1");
        return list.FirstOrDefault();
    }

    public async Task<List<TaskDto>> GetTasksAsync()
    {
        if (CurrentSession == null) return new();
        return await GetListAsync<TaskDto>($"/rest/v1/tasks?user_id=eq.{CurrentSession.UserId}&order=created_at.desc");
    }

    public async Task<TaskDto?> CreateTaskAsync(TaskItem task)
    {
        if (CurrentSession == null) return null;
        var payload = new
        {
            user_id = CurrentSession.UserId,
            title = task.Title.Trim(),
            description = task.Description ?? "",
            task_type = task.TaskType == TaskType.Daily ? "daily" : "quest",
            difficulty = task.Difficulty.ToString().ToLowerInvariant(),
            course_label = string.IsNullOrWhiteSpace(task.CourseLabel) ? null : task.CourseLabel.Trim(),
            due_date = task.DueDate?.ToUniversalTime()
        };

        var resp = await SendDataAsync(HttpMethod.Post, "/rest/v1/tasks", payload, preferReturnRep: true);
        EnsureSuccess(resp, await resp.Content.ReadAsStringAsync());
        var list = await resp.Content.ReadFromJsonAsync<List<TaskDto>>(JsonOpts);
        return list?.FirstOrDefault();
    }

    public async Task UpdateTaskAsync(TaskItem task)
    {
        var payload = new
        {
            title = task.Title.Trim(),
            description = task.Description ?? "",
            task_type = task.TaskType == TaskType.Daily ? "daily" : "quest",
            difficulty = task.Difficulty.ToString().ToLowerInvariant(),
            course_label = string.IsNullOrWhiteSpace(task.CourseLabel) ? null : task.CourseLabel.Trim(),
            due_date = task.DueDate?.ToUniversalTime()
        };

        var resp = await SendDataAsync(HttpMethod.Patch, $"/rest/v1/tasks?id=eq.{task.Id}", payload);
        EnsureSuccess(resp, await resp.Content.ReadAsStringAsync());
    }

    public async Task DeleteTaskAsync(Guid taskId)
    {
        var resp = await SendDataAsync(HttpMethod.Delete, $"/rest/v1/tasks?id=eq.{taskId}", null);
        EnsureSuccess(resp, await resp.Content.ReadAsStringAsync());
    }

    public async Task<List<CombatLogDto>> GetCombatLogsAsync(Guid partyId)
        => await GetListAsync<CombatLogDto>($"/rest/v1/combat_logs?party_id=eq.{partyId}&order=created_at.desc&limit=25");

    public async Task<List<ShopItemDto>> GetShopItemsAsync()
        => await GetListAsync<ShopItemDto>("/rest/v1/shop_items?select=*");

    public async Task<List<InventoryDto>> GetInventoryAsync()
    {
        if (CurrentSession == null) return new();
        return await GetListAsync<InventoryDto>($"/rest/v1/inventory?user_id=eq.{CurrentSession.UserId}&select=*,shop_items(*)");
    }

    public Task CallRpcAsync(string rpcName, object? payload = null)
        => CallRpcCoreAsync(rpcName, payload ?? new { });

    public async Task<T?> CallRpcAsync<T>(string rpcName, object? payload = null)
    {
        var resp = await SendDataAsync(HttpMethod.Post, $"/rest/v1/rpc/{rpcName}", payload ?? new { });
        var body = await resp.Content.ReadAsStringAsync();
        EnsureSuccess(resp, body);
        if (string.IsNullOrWhiteSpace(body) || body == "null") return default;
        return JsonSerializer.Deserialize<T>(body, JsonOpts);
    }

    // ── HTTP Helpers ────────────────────────────────────────────────────────────

    private async Task CallRpcCoreAsync(string rpcName, object payload)
    {
        var resp = await SendDataAsync(HttpMethod.Post, $"/rest/v1/rpc/{rpcName}", payload);
        var body = await resp.Content.ReadAsStringAsync();
        EnsureSuccess(resp, body);
    }

    private async Task<List<T>> GetListAsync<T>(string path)
    {
        var resp = await SendDataAsync(HttpMethod.Get, path, null);
        var body = await resp.Content.ReadAsStringAsync();
        EnsureSuccess(resp, body);
        return JsonSerializer.Deserialize<List<T>>(body, JsonOpts) ?? new List<T>();
    }

    private async Task<HttpResponseMessage> SendAuthAsync(HttpMethod method, string path, object? payload, bool includeBearer)
    {
        using var req = new HttpRequestMessage(method, $"{_baseUrl}{path}");
        req.Headers.Add("apikey", _publishableKey);
        if (includeBearer && IsAuthenticated)
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", CurrentSession!.AccessToken);

        if (payload != null)
            req.Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");

        return await _http.SendAsync(req);
    }

    private async Task<HttpResponseMessage> SendDataAsync(HttpMethod method, string path, object? payload, bool preferReturnRep = false)
    {
        var resp = await SendDataCoreAsync(method, path, payload, preferReturnRep);
        if (resp.StatusCode == HttpStatusCode.Unauthorized && await RefreshSessionAsync())
        {
            resp.Dispose();
            resp = await SendDataCoreAsync(method, path, payload, preferReturnRep);
        }
        return resp;
    }

    private Task<HttpResponseMessage> SendDataCoreAsync(HttpMethod method, string path, object? payload, bool preferReturnRep)
    {
        var req = new HttpRequestMessage(method, $"{_baseUrl}{path}");
        req.Headers.Add("apikey", _publishableKey);
        if (IsAuthenticated)
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", CurrentSession!.AccessToken);

        if (preferReturnRep)
            req.Headers.Add("Prefer", "return=representation");

        if (payload != null)
            req.Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");

        return _http.SendAsync(req);
    }

    private async Task SaveSessionAsync(AuthTokenResponse auth)
    {
        CurrentSession = new SupabaseSession
        {
            AccessToken = auth.AccessToken!,
            RefreshToken = auth.RefreshToken ?? "",
            UserId = auth.User!.Id,
            Email = auth.User.Email ?? "",
            ExpiresAtUnix = auth.ExpiresAt > 0
                ? auth.ExpiresAt
                : DateTimeOffset.UtcNow.ToUnixTimeSeconds() + Math.Max(auth.ExpiresIn, 300)
        };

        var json = JsonSerializer.Serialize(CurrentSession);
        await _js.InvokeVoidAsync("localStorage.setItem", SessionStorageKey, json);
    }

    private async Task ClearSessionAsync()
    {
        CurrentSession = null;
        try
        {
            await _js.InvokeVoidAsync("localStorage.removeItem", SessionStorageKey);
        }
        catch
        {
            // Ignore during pre-render or restricted contexts
        }
    }

    private static void EnsureSuccess(HttpResponseMessage resp, string body)
    {
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException(ExtractError(body, $"Supabase error ({(int)resp.StatusCode})"));
    }

    private static string ExtractError(string body, string fallback)
    {
        if (string.IsNullOrWhiteSpace(body)) return fallback;
        try
        {
            using var doc = JsonDocument.Parse(body);
            var root = doc.RootElement;
            foreach (var prop in new[] { "msg", "message", "error_description", "error", "hint" })
            {
                if (root.TryGetProperty(prop, out var val) && val.ValueKind == JsonValueKind.String)
                {
                    var text = val.GetString();
                    if (!string.IsNullOrWhiteSpace(text)) return text;
                }
            }
        }
        catch
        {
            // Not JSON
        }
        return fallback;
    }
}

public class SupabaseSession
{
    public string AccessToken { get; set; } = "";
    public string RefreshToken { get; set; } = "";
    public Guid UserId { get; set; }
    public string Email { get; set; } = "";
    public long ExpiresAtUnix { get; set; }
}

public class AuthTokenResponse
{
    [JsonPropertyName("access_token")] public string? AccessToken { get; set; }
    [JsonPropertyName("refresh_token")] public string? RefreshToken { get; set; }
    [JsonPropertyName("expires_in")] public long ExpiresIn { get; set; }
    [JsonPropertyName("expires_at")] public long ExpiresAt { get; set; }
    [JsonPropertyName("user")] public AuthUserDto? User { get; set; }
}

public class AuthUserDto
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("email")] public string? Email { get; set; }
}

public class ProfileDto
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("username")] public string Username { get; set; } = "Adventurer";
    [JsonPropertyName("avatar_url")] public string? AvatarUrl { get; set; }
    [JsonPropertyName("class")] public string Class { get; set; } = "None";
    [JsonPropertyName("level")] public int Level { get; set; } = 1;
    [JsonPropertyName("xp")] public int Xp { get; set; }
    [JsonPropertyName("xp_to_next")] public int XpToNext { get; set; } = 100;
    [JsonPropertyName("hp")] public int Hp { get; set; } = 50;
    [JsonPropertyName("max_hp")] public int MaxHp { get; set; } = 50;
    [JsonPropertyName("mp")] public int Mp { get; set; } = 30;
    [JsonPropertyName("max_mp")] public int MaxMp { get; set; } = 30;
    [JsonPropertyName("gold")] public int Gold { get; set; }
    [JsonPropertyName("attack")] public int Attack { get; set; } = 10;
    [JsonPropertyName("streak_days")] public int StreakDays { get; set; }
    [JsonPropertyName("party_id")] public Guid? PartyId { get; set; }
    [JsonPropertyName("equipped_gear")] public Dictionary<string, JsonElement>? EquippedGear { get; set; }
    [JsonPropertyName("created_at")] public DateTime CreatedAt { get; set; }
}

public class PartyDto
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("invite_code")] public string InviteCode { get; set; } = "";
    [JsonPropertyName("leader_id")] public Guid LeaderId { get; set; }
    [JsonPropertyName("max_members")] public int MaxMembers { get; set; } = 6;
    [JsonPropertyName("active_boss_id")] public Guid? ActiveBossId { get; set; }
    [JsonPropertyName("created_at")] public DateTime CreatedAt { get; set; }
}

public class BossDto
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("description")] public string? Description { get; set; }
    [JsonPropertyName("image_url")] public string? ImageUrl { get; set; }
    [JsonPropertyName("base_hp")] public int BaseHp { get; set; }
    [JsonPropertyName("attack")] public int Attack { get; set; }
    [JsonPropertyName("tier")] public string Tier { get; set; } = "Normal";
    [JsonPropertyName("xp_reward")] public int XpReward { get; set; }
    [JsonPropertyName("gold_reward")] public int GoldReward { get; set; }
}

public class BossEncounterDto
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("party_id")] public Guid PartyId { get; set; }
    [JsonPropertyName("boss_id")] public Guid BossId { get; set; }
    [JsonPropertyName("current_hp")] public int CurrentHp { get; set; }
    [JsonPropertyName("max_hp")] public int MaxHp { get; set; }
    [JsonPropertyName("is_defeated")] public bool IsDefeated { get; set; }
    [JsonPropertyName("started_at")] public DateTime StartedAt { get; set; }
    [JsonPropertyName("defeated_at")] public DateTime? DefeatedAt { get; set; }
}

public class TaskDto
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("user_id")] public Guid UserId { get; set; }
    [JsonPropertyName("title")] public string Title { get; set; } = "";
    [JsonPropertyName("description")] public string? Description { get; set; }
    [JsonPropertyName("task_type")] public string TaskType { get; set; } = "quest";
    [JsonPropertyName("difficulty")] public string Difficulty { get; set; } = "medium";
    [JsonPropertyName("course_label")] public string? CourseLabel { get; set; }
    [JsonPropertyName("due_date")] public DateTime? DueDate { get; set; }
    [JsonPropertyName("is_completed")] public bool IsCompleted { get; set; }
    [JsonPropertyName("completed_at")] public DateTime? CompletedAt { get; set; }
    [JsonPropertyName("damage_dealt")] public int DamageDealt { get; set; }
    [JsonPropertyName("xp_reward")] public int XpReward { get; set; }
    [JsonPropertyName("gold_reward")] public int GoldReward { get; set; }
    [JsonPropertyName("streak_count")] public int StreakCount { get; set; }
    [JsonPropertyName("created_at")] public DateTime CreatedAt { get; set; }
}

public class CombatLogDto
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("party_id")] public Guid PartyId { get; set; }
    [JsonPropertyName("encounter_id")] public Guid? EncounterId { get; set; }
    [JsonPropertyName("user_id")] public Guid? UserId { get; set; }
    [JsonPropertyName("event_type")] public string EventType { get; set; } = "damage";
    [JsonPropertyName("message")] public string Message { get; set; } = "";
    [JsonPropertyName("value")] public int Value { get; set; }
    [JsonPropertyName("created_at")] public DateTime CreatedAt { get; set; }
}

public class ShopItemDto
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("description")] public string? Description { get; set; }
    [JsonPropertyName("category")] public string Category { get; set; } = "weapon";
    [JsonPropertyName("image_url")] public string? ImageUrl { get; set; }
    [JsonPropertyName("gold_cost")] public int GoldCost { get; set; }
    [JsonPropertyName("stat_bonus")] public Dictionary<string, int>? StatBonus { get; set; }
    [JsonPropertyName("required_level")] public int RequiredLevel { get; set; } = 1;
    [JsonPropertyName("required_class")] public string? RequiredClass { get; set; }
    [JsonPropertyName("is_consumable")] public bool IsConsumable { get; set; }
}

public class InventoryDto
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("user_id")] public Guid UserId { get; set; }
    [JsonPropertyName("item_id")] public Guid ItemId { get; set; }
    [JsonPropertyName("quantity")] public int Quantity { get; set; } = 1;
    [JsonPropertyName("is_equipped")] public bool IsEquipped { get; set; }
    [JsonPropertyName("purchased_at")] public DateTime PurchasedAt { get; set; }
    [JsonPropertyName("shop_items")] public ShopItemDto? ShopItem { get; set; }
}
