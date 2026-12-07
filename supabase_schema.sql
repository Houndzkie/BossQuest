-- ============================================================
-- BossQuest – Hardened Supabase PostgreSQL Schema
-- A gamified student productivity RPG
-- ============================================================

-- ============================================================
-- 0. PRIVATE SCHEMA FOR INTERNAL RLS HELPERS (NOT EXPOSED TO API)
-- ============================================================
CREATE SCHEMA IF NOT EXISTS private;

-- ============================================================
-- 1. PROFILES – character sheet for every authenticated user
-- ============================================================
CREATE TABLE public.profiles (
    id              UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    username        TEXT NOT NULL,
    avatar_url      TEXT DEFAULT '/images/avatars/default.png',
    class           TEXT DEFAULT 'None' CHECK (class IN ('None','Warrior','Mage','Healer','Rogue')),
    level           INT  DEFAULT 1  CHECK (level >= 1),
    xp              INT  DEFAULT 0  CHECK (xp >= 0),
    xp_to_next      INT  DEFAULT 100 CHECK (xp_to_next > 0),
    hp              INT  DEFAULT 50 CHECK (hp >= 0),
    max_hp          INT  DEFAULT 50 CHECK (max_hp > 0),
    mp              INT  DEFAULT 30 CHECK (mp >= 0),
    max_mp          INT  DEFAULT 30 CHECK (max_mp > 0),
    gold            INT  DEFAULT 0  CHECK (gold >= 0),
    attack          INT  DEFAULT 10 CHECK (attack >= 1),
    streak_days     INT  DEFAULT 0  CHECK (streak_days >= 0),
    party_id        UUID,                -- FK added after parties table
    equipped_gear   JSONB DEFAULT '{}',  -- { "head": "...", "weapon": "...", ... }
    created_at      TIMESTAMPTZ DEFAULT now(),
    updated_at      TIMESTAMPTZ DEFAULT now()
);

-- ============================================================
-- 2. PARTIES – co-op groups (up to 6 members)
-- ============================================================
CREATE TABLE public.parties (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name            TEXT NOT NULL CHECK (char_length(trim(name)) > 0),
    invite_code     TEXT UNIQUE NOT NULL DEFAULT upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8)),
    leader_id       UUID NOT NULL REFERENCES public.profiles(id),
    max_members     INT  DEFAULT 6 CHECK (max_members BETWEEN 1 AND 12),
    active_boss_id  UUID,                -- FK added after boss_encounters table
    created_at      TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE public.profiles
    ADD CONSTRAINT fk_profiles_party
    FOREIGN KEY (party_id) REFERENCES public.parties(id) ON DELETE SET NULL;

-- ============================================================
-- 3. BOSSES – bestiary of monsters the party can fight
-- ============================================================
CREATE TABLE public.bosses (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name            TEXT NOT NULL,
    description     TEXT,
    image_url       TEXT DEFAULT '/images/bosses/default.png',
    base_hp         INT  NOT NULL DEFAULT 1000 CHECK (base_hp > 0),
    attack          INT  NOT NULL DEFAULT 15 CHECK (attack >= 0),
    tier            TEXT DEFAULT 'Normal' CHECK (tier IN ('Normal','Elite','Legendary')),
    xp_reward       INT  DEFAULT 200 CHECK (xp_reward >= 0),
    gold_reward     INT  DEFAULT 100 CHECK (gold_reward >= 0),
    is_template     BOOLEAN DEFAULT TRUE
);

-- ============================================================
-- 4. ACTIVE BOSS ENCOUNTERS – per-party boss instances
-- ============================================================
CREATE TABLE public.boss_encounters (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    party_id        UUID NOT NULL REFERENCES public.parties(id) ON DELETE CASCADE,
    boss_id         UUID NOT NULL REFERENCES public.bosses(id),
    current_hp      INT  NOT NULL CHECK (current_hp >= 0),
    max_hp          INT  NOT NULL CHECK (max_hp > 0),
    is_defeated     BOOLEAN DEFAULT FALSE,
    started_at      TIMESTAMPTZ DEFAULT now(),
    defeated_at     TIMESTAMPTZ
);

ALTER TABLE public.parties
    ADD CONSTRAINT fk_parties_active_boss
    FOREIGN KEY (active_boss_id) REFERENCES public.boss_encounters(id) ON DELETE SET NULL;

-- ============================================================
-- 5. TASKS – dailies and quests
-- ============================================================
CREATE TYPE public.task_type AS ENUM ('daily', 'quest');
CREATE TYPE public.difficulty AS ENUM ('easy', 'medium', 'hard', 'exam');

CREATE TABLE public.tasks (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id         UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    title           TEXT NOT NULL CHECK (char_length(trim(title)) > 0),
    description     TEXT,
    task_type       public.task_type NOT NULL DEFAULT 'quest',
    difficulty      public.difficulty NOT NULL DEFAULT 'medium',
    course_label    TEXT,
    due_date        TIMESTAMPTZ,
    is_completed    BOOLEAN DEFAULT FALSE,
    completed_at    TIMESTAMPTZ,
    damage_dealt    INT DEFAULT 0 CHECK (damage_dealt >= 0),
    xp_reward       INT DEFAULT 0 CHECK (xp_reward >= 0),
    gold_reward     INT DEFAULT 0 CHECK (gold_reward >= 0),
    streak_count    INT DEFAULT 0 CHECK (streak_count >= 0),
    created_at      TIMESTAMPTZ DEFAULT now()
);

-- ============================================================
-- 6. FOCUS SESSIONS – pomodoro study timer records
-- ============================================================
CREATE TABLE public.focus_sessions (
    id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id          UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    duration_minutes INT NOT NULL DEFAULT 25 CHECK (duration_minutes > 0),
    subject_label    TEXT,
    started_at       TIMESTAMPTZ DEFAULT now(),
    ended_at         TIMESTAMPTZ,
    is_completed     BOOLEAN DEFAULT FALSE,
    damage_dealt     INT DEFAULT 0 CHECK (damage_dealt >= 0),
    xp_earned        INT DEFAULT 0 CHECK (xp_earned >= 0),
    mp_restored      INT DEFAULT 0 CHECK (mp_restored >= 0),
    created_at       TIMESTAMPTZ DEFAULT now()
);

-- ============================================================
-- 7. COMBAT LOG – real-time party combat feed
-- ============================================================
CREATE TABLE public.combat_logs (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    party_id        UUID NOT NULL REFERENCES public.parties(id) ON DELETE CASCADE,
    encounter_id    UUID REFERENCES public.boss_encounters(id) ON DELETE CASCADE,
    user_id         UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    event_type      TEXT NOT NULL CHECK (event_type IN (
        'damage',
        'boss_attack',
        'heal',
        'critical',
        'boss_defeat',
        'player_down',
        'revive',
        'skill_use'
    )),
    message         TEXT NOT NULL,
    value           INT DEFAULT 0,
    created_at      TIMESTAMPTZ DEFAULT now()
);

-- ============================================================
-- 8. SHOP ITEMS – gear and consumables
-- ============================================================
CREATE TABLE public.shop_items (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name            TEXT NOT NULL,
    description     TEXT,
    category        TEXT NOT NULL CHECK (category IN ('weapon','armor','helmet','potion','shield','cosmetic')),
    image_url       TEXT DEFAULT '/images/items/default.png',
    gold_cost       INT  NOT NULL DEFAULT 50 CHECK (gold_cost >= 0),
    stat_bonus      JSONB DEFAULT '{}',
    required_level  INT DEFAULT 1 CHECK (required_level >= 1),
    required_class  TEXT DEFAULT 'Any',
    is_consumable   BOOLEAN DEFAULT FALSE
);

-- ============================================================
-- 9. INVENTORY – items owned by users
-- ============================================================
CREATE TABLE public.inventory (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id         UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    item_id         UUID NOT NULL REFERENCES public.shop_items(id) ON DELETE CASCADE,
    quantity        INT DEFAULT 1 CHECK (quantity >= 0),
    is_equipped     BOOLEAN DEFAULT FALSE,
    purchased_at    TIMESTAMPTZ DEFAULT now(),
    UNIQUE(user_id, item_id)
);

-- ============================================================
-- 10. INDEXES – foreign keys & RLS filter columns
-- ============================================================
CREATE INDEX idx_profiles_party_id           ON public.profiles (party_id);
CREATE UNIQUE INDEX idx_profiles_username_lower ON public.profiles (lower(username));
CREATE INDEX idx_parties_leader_id           ON public.parties (leader_id);
CREATE INDEX idx_parties_active_boss_id      ON public.parties (active_boss_id);
CREATE INDEX idx_boss_encounters_party_id    ON public.boss_encounters (party_id);
CREATE INDEX idx_boss_encounters_boss_id     ON public.boss_encounters (boss_id);
CREATE INDEX idx_tasks_user_id               ON public.tasks (user_id);
CREATE INDEX idx_focus_sessions_user_id      ON public.focus_sessions (user_id);
CREATE INDEX idx_combat_logs_party_id        ON public.combat_logs (party_id);
CREATE INDEX idx_combat_logs_encounter_id    ON public.combat_logs (encounter_id);
CREATE INDEX idx_inventory_user_id           ON public.inventory (user_id);
CREATE INDEX idx_inventory_item_id           ON public.inventory (item_id);

-- ============================================================
-- 11. PRIVATE RLS HELPER (avoids recursion on profiles table)
-- ============================================================
CREATE OR REPLACE FUNCTION private.current_user_party_id()
RETURNS UUID
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT party_id
    FROM public.profiles
    WHERE id = (select auth.uid());
$$;

REVOKE ALL ON SCHEMA private FROM PUBLIC;
GRANT USAGE ON SCHEMA private TO authenticated;
REVOKE ALL ON FUNCTION private.current_user_party_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.current_user_party_id() TO authenticated;

-- ============================================================
-- 12. LEAST-PRIVILEGE TABLE GRANTS FOR DATA API
-- ============================================================
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon;

GRANT SELECT ON public.profiles TO authenticated;
-- Restrict direct client updates to cosmetic profile fields only;
-- stats, gold, level, class, and party_id are mutated by server RPCs.
GRANT UPDATE (username, avatar_url) ON public.profiles TO authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON public.parties TO authenticated;
GRANT SELECT ON public.bosses TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.boss_encounters TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.tasks TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.focus_sessions TO authenticated;
GRANT SELECT, INSERT ON public.combat_logs TO authenticated;
GRANT SELECT ON public.shop_items TO authenticated;
-- Inventory writes go through purchase_shop_item() RPC; client can read/delete own rows.
GRANT SELECT, DELETE ON public.inventory TO authenticated;

-- ============================================================
-- 13. ROW LEVEL SECURITY (RLS)
-- ============================================================
ALTER TABLE public.profiles        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.parties         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bosses          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.boss_encounters ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tasks           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.focus_sessions  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.combat_logs     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shop_items      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory       ENABLE ROW LEVEL SECURITY;

-- ── PROFILES ────────────────────────────────────────────────
CREATE POLICY "Users can view own and party profiles"
    ON public.profiles FOR SELECT
    TO authenticated
    USING (
        id = (select auth.uid())
        OR (party_id IS NOT NULL AND party_id = (select private.current_user_party_id()))
    );

CREATE POLICY "Users can update own profile"
    ON public.profiles FOR UPDATE
    TO authenticated
    USING (id = (select auth.uid()))
    WITH CHECK (id = (select auth.uid()));

-- ── PARTIES ─────────────────────────────────────────────────
CREATE POLICY "Party members can view their party"
    ON public.parties FOR SELECT
    TO authenticated
    USING (
        id = (select private.current_user_party_id())
        OR leader_id = (select auth.uid())
    );

CREATE POLICY "Authenticated users can create parties"
    ON public.parties FOR INSERT
    TO authenticated
    WITH CHECK (leader_id = (select auth.uid()));

CREATE POLICY "Party leader can update party"
    ON public.parties FOR UPDATE
    TO authenticated
    USING (leader_id = (select auth.uid()))
    WITH CHECK (leader_id = (select auth.uid()));

CREATE POLICY "Party leader can delete party"
    ON public.parties FOR DELETE
    TO authenticated
    USING (leader_id = (select auth.uid()));

-- ── BOSSES (read-only bestiary for authenticated users) ─────
CREATE POLICY "Authenticated users can view bosses"
    ON public.bosses FOR SELECT
    TO authenticated
    USING (true);

-- ── BOSS ENCOUNTERS ─────────────────────────────────────────
CREATE POLICY "Party members can view encounters"
    ON public.boss_encounters FOR SELECT
    TO authenticated
    USING (party_id = (select private.current_user_party_id()));

CREATE POLICY "Party members can update encounters"
    ON public.boss_encounters FOR UPDATE
    TO authenticated
    USING (party_id = (select private.current_user_party_id()))
    WITH CHECK (party_id = (select private.current_user_party_id()));

CREATE POLICY "Party leader can create encounters"
    ON public.boss_encounters FOR INSERT
    TO authenticated
    WITH CHECK (
        party_id IN (SELECT id FROM public.parties WHERE leader_id = (select auth.uid()))
    );

-- ── TASKS ───────────────────────────────────────────────────
CREATE POLICY "Users can view own tasks"
    ON public.tasks FOR SELECT
    TO authenticated
    USING (user_id = (select auth.uid()));

CREATE POLICY "Users can insert own tasks"
    ON public.tasks FOR INSERT
    TO authenticated
    WITH CHECK (user_id = (select auth.uid()));

CREATE POLICY "Users can update own tasks"
    ON public.tasks FOR UPDATE
    TO authenticated
    USING (user_id = (select auth.uid()))
    WITH CHECK (user_id = (select auth.uid()));

CREATE POLICY "Users can delete own tasks"
    ON public.tasks FOR DELETE
    TO authenticated
    USING (user_id = (select auth.uid()));

-- ── FOCUS SESSIONS ──────────────────────────────────────────
CREATE POLICY "Users can view own sessions"
    ON public.focus_sessions FOR SELECT
    TO authenticated
    USING (user_id = (select auth.uid()));

CREATE POLICY "Users can insert own sessions"
    ON public.focus_sessions FOR INSERT
    TO authenticated
    WITH CHECK (user_id = (select auth.uid()));

CREATE POLICY "Users can update own sessions"
    ON public.focus_sessions FOR UPDATE
    TO authenticated
    USING (user_id = (select auth.uid()))
    WITH CHECK (user_id = (select auth.uid()));

-- ── COMBAT LOGS ─────────────────────────────────────────────
CREATE POLICY "Party members can view combat logs"
    ON public.combat_logs FOR SELECT
    TO authenticated
    USING (party_id = (select private.current_user_party_id()));

CREATE POLICY "Party members can insert own combat logs"
    ON public.combat_logs FOR INSERT
    TO authenticated
    WITH CHECK (
        party_id = (select private.current_user_party_id())
        AND (user_id IS NULL OR user_id = (select auth.uid()))
    );

-- ── SHOP ITEMS (read-only for authenticated users) ──────────
CREATE POLICY "Authenticated users can view shop items"
    ON public.shop_items FOR SELECT
    TO authenticated
    USING (true);

-- ── INVENTORY ───────────────────────────────────────────────
CREATE POLICY "Users can view own inventory"
    ON public.inventory FOR SELECT
    TO authenticated
    USING (user_id = (select auth.uid()));

CREATE POLICY "Users can delete own inventory"
    ON public.inventory FOR DELETE
    TO authenticated
    USING (user_id = (select auth.uid()));

-- ============================================================
-- 14. FUNCTIONS & TRIGGERS
-- ============================================================

-- Auto-create profile on sign-up; username uniqueness is case-insensitive.
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    requested_name TEXT;
    final_name TEXT;
BEGIN
    requested_name := NULLIF(trim(NEW.raw_user_meta_data->>'username'), '');
    final_name := COALESCE(requested_name, 'Adventurer_' || substr(NEW.id::text, 1, 6));

    IF requested_name IS NOT NULL AND requested_name !~ '^[A-Za-z0-9][A-Za-z0-9_-]{1,23}$' THEN
        RAISE EXCEPTION 'Username must be 2-24 characters and use letters, numbers, underscores, or hyphens.';
    END IF;

    IF EXISTS (SELECT 1 FROM public.profiles WHERE lower(username) = lower(final_name)) THEN
        RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'Username is already taken.';
    END IF;

    INSERT INTO public.profiles (id, username)
    VALUES (NEW.id, final_name);

    RETURN NEW;
END;
$$;

CREATE TRIGGER on_auth_user_created
    AFTER INSERT ON auth.users
    FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- Keep updated_at current on profile edits
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_profiles_updated_at
    BEFORE UPDATE ON public.profiles
    FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Create a party safely and assign the creator's party_id atomically
CREATE OR REPLACE FUNCTION public.create_party(p_name TEXT)
RETURNS public.parties
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_party public.parties;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    IF p_name IS NULL OR char_length(trim(p_name)) = 0 THEN
        RAISE EXCEPTION 'Party name is required';
    END IF;

    INSERT INTO public.parties (name, leader_id)
    VALUES (trim(p_name), v_uid)
    RETURNING * INTO v_party;

    UPDATE public.profiles
    SET party_id = v_party.id
    WHERE id = v_uid;

    RETURN v_party;
END;
$$;

-- Join a party safely using invite_code (prevents exposing all parties via SELECT)
CREATE OR REPLACE FUNCTION public.join_party_by_code(p_invite_code TEXT)
RETURNS public.parties
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_party public.parties;
    v_member_count INT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    SELECT * INTO v_party
    FROM public.parties
    WHERE upper(invite_code) = upper(trim(p_invite_code));

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invalid party invite code';
    END IF;

    SELECT count(*) INTO v_member_count
    FROM public.profiles
    WHERE party_id = v_party.id;

    IF v_member_count >= v_party.max_members THEN
        RAISE EXCEPTION 'Party is already full';
    END IF;

    UPDATE public.profiles
    SET party_id = v_party.id
    WHERE id = v_uid;

    RETURN v_party;
END;
$$;

-- Leave current party safely
CREATE OR REPLACE FUNCTION public.leave_party()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    UPDATE public.profiles
    SET party_id = NULL
    WHERE id = v_uid;
END;
$$;

-- Select/switch class safely (requires Level >= 3)
CREATE OR REPLACE FUNCTION public.select_class(p_class TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_level INT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    IF p_class NOT IN ('Warrior', 'Mage', 'Healer', 'Rogue') THEN
        RAISE EXCEPTION 'Invalid class';
    END IF;

    SELECT level INTO v_level FROM public.profiles WHERE id = v_uid;
    IF v_level IS NULL OR v_level < 3 THEN
        RAISE EXCEPTION 'Classes unlock at Level 3';
    END IF;

    UPDATE public.profiles
    SET class = p_class
    WHERE id = v_uid;
END;
$$;

-- Purchase shop item atomically (validates Gold, Level, and non-consumables)
CREATE OR REPLACE FUNCTION public.purchase_shop_item(p_item_id UUID)
RETURNS public.inventory
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_profile public.profiles;
    v_item public.shop_items;
    v_inv public.inventory;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    SELECT * INTO v_profile FROM public.profiles WHERE id = v_uid FOR UPDATE;
    SELECT * INTO v_item FROM public.shop_items WHERE id = p_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Shop item not found';
    END IF;

    IF v_profile.level < v_item.required_level THEN
        RAISE EXCEPTION 'Level % required', v_item.required_level;
    END IF;

    IF v_profile.gold < v_item.gold_cost THEN
        RAISE EXCEPTION 'Insufficient Gold';
    END IF;

    SELECT * INTO v_inv
    FROM public.inventory
    WHERE user_id = v_uid AND item_id = p_item_id;

    IF v_inv.id IS NOT NULL AND NOT v_item.is_consumable THEN
        RAISE EXCEPTION 'Item already owned';
    END IF;

    UPDATE public.profiles
    SET gold = gold - v_item.gold_cost
    WHERE id = v_uid;

    IF v_inv.id IS NOT NULL AND v_item.is_consumable THEN
        UPDATE public.inventory
        SET quantity = quantity + 1
        WHERE id = v_inv.id
        RETURNING * INTO v_inv;
    ELSE
        INSERT INTO public.inventory (user_id, item_id, quantity)
        VALUES (v_uid, p_item_id, 1)
        RETURNING * INTO v_inv;
    END IF;

    RETURN v_inv;
END;
$$;

-- Calculate damage based on difficulty and player stats
CREATE OR REPLACE FUNCTION public.calculate_damage(
    p_difficulty public.difficulty,
    p_attack INT,
    p_class TEXT,
    p_is_focus BOOLEAN DEFAULT FALSE
)
RETURNS INT
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
    base_dmg INT;
    multiplier FLOAT := 1.0;
BEGIN
    base_dmg := CASE p_difficulty
        WHEN 'easy'   THEN 10
        WHEN 'medium' THEN 20
        WHEN 'hard'   THEN 35
        WHEN 'exam'   THEN 50
    END;

    base_dmg := base_dmg + (p_attack / 2);

    IF p_class = 'Warrior' AND p_difficulty IN ('hard', 'exam') THEN
        multiplier := 1.5;
    ELSIF p_class = 'Mage' AND p_is_focus THEN
        multiplier := 1.3;
    ELSIF p_class = 'Rogue' THEN
        multiplier := 1.1;
    END IF;

    IF p_is_focus THEN
        multiplier := multiplier * 1.25;
    END IF;

    RETURN FLOOR(base_dmg * multiplier);
END;
$$;

-- Internal helper: level up loop when XP >= xp_to_next
CREATE OR REPLACE FUNCTION private.apply_level_up(p_user_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_prof public.profiles;
BEGIN
    SELECT * INTO v_prof FROM public.profiles WHERE id = p_user_id FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;

    WHILE v_prof.xp >= v_prof.xp_to_next LOOP
        v_prof.xp := v_prof.xp - v_prof.xp_to_next;
        v_prof.level := v_prof.level + 1;
        v_prof.xp_to_next := 100 * v_prof.level;
        v_prof.max_hp := v_prof.max_hp + 10;
        v_prof.max_mp := v_prof.max_mp + 5;
        v_prof.attack := v_prof.attack + 2;
        v_prof.hp := v_prof.max_hp;
        v_prof.mp := v_prof.max_mp;

        IF v_prof.party_id IS NOT NULL THEN
            INSERT INTO public.combat_logs (party_id, user_id, event_type, message)
            VALUES (
                v_prof.party_id,
                v_prof.id,
                'revive',
                '🎉 LEVEL UP! ' || v_prof.username || ' reached Level ' || v_prof.level || '! (+10 Max HP, +5 Max MP, +2 ATK)'
            );
        END IF;
    END LOOP;

    UPDATE public.profiles
    SET xp = v_prof.xp,
        level = v_prof.level,
        xp_to_next = v_prof.xp_to_next,
        max_hp = v_prof.max_hp,
        max_mp = v_prof.max_mp,
        attack = v_prof.attack,
        hp = v_prof.hp,
        mp = v_prof.mp
    WHERE id = p_user_id;
END;
$$;

-- Internal helper: deal damage to active party boss encounter
CREATE OR REPLACE FUNCTION private.deal_boss_damage(
    p_user_id UUID,
    p_party_id UUID,
    p_damage INT,
    p_event_type TEXT,
    p_message TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_enc public.boss_encounters;
    v_boss public.bosses;
    v_new_hp INT;
BEGIN
    IF p_party_id IS NULL THEN RETURN; END IF;

    SELECT be.* INTO v_enc
    FROM public.boss_encounters be
    JOIN public.parties p ON p.active_boss_id = be.id
    WHERE p.id = p_party_id AND be.is_defeated = FALSE
    FOR UPDATE;

    IF NOT FOUND THEN RETURN; END IF;

    v_new_hp := GREATEST(0, v_enc.current_hp - p_damage);

    INSERT INTO public.combat_logs (party_id, encounter_id, user_id, event_type, message, value)
    VALUES (p_party_id, v_enc.id, p_user_id, p_event_type, p_message, p_damage);

    IF v_new_hp = 0 THEN
        UPDATE public.boss_encounters
        SET current_hp = 0, is_defeated = TRUE, defeated_at = now()
        WHERE id = v_enc.id;

        SELECT * INTO v_boss FROM public.bosses WHERE id = v_enc.boss_id;
        IF FOUND THEN
            UPDATE public.profiles
            SET xp = xp + v_boss.xp_reward,
                gold = gold + v_boss.gold_reward
            WHERE id = p_user_id;

            INSERT INTO public.combat_logs (party_id, encounter_id, event_type, message, value)
            VALUES (
                p_party_id,
                v_enc.id,
                'boss_defeat',
                '🏆 ' || v_boss.name || ' has been SLAIN! Earned ' || v_boss.xp_reward || ' XP and ' || v_boss.gold_reward || ' Gold!',
                0
            );
        END IF;
    ELSE
        UPDATE public.boss_encounters
        SET current_hp = v_new_hp
        WHERE id = v_enc.id;
    END IF;
END;
$$;

-- Complete a task (daily or quest), award XP/Gold, and damage active boss
CREATE OR REPLACE FUNCTION public.complete_task(p_task_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_task public.tasks;
    v_prof public.profiles;
    v_dmg INT;
    v_xp INT;
    v_gold INT;
BEGIN
    IF v_uid IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;

    SELECT * INTO v_task FROM public.tasks WHERE id = p_task_id AND user_id = v_uid FOR UPDATE;
    IF NOT FOUND OR v_task.is_completed THEN RETURN; END IF;

    SELECT * INTO v_prof FROM public.profiles WHERE id = v_uid FOR UPDATE;

    v_dmg := public.calculate_damage(v_task.difficulty, v_prof.attack, v_prof.class, FALSE);
    v_xp := CASE v_task.difficulty WHEN 'easy' THEN 10 WHEN 'medium' THEN 20 WHEN 'hard' THEN 35 WHEN 'exam' THEN 50 END;
    v_gold := CASE v_task.difficulty WHEN 'easy' THEN 5 WHEN 'medium' THEN 10 WHEN 'hard' THEN 20 WHEN 'exam' THEN 35 END;
    IF v_prof.class = 'Rogue' THEN v_gold := FLOOR(v_gold * 1.25); END IF;

    UPDATE public.tasks
    SET is_completed = TRUE,
        completed_at = now(),
        damage_dealt = v_dmg,
        xp_reward = v_xp,
        gold_reward = v_gold,
        streak_count = CASE WHEN v_task.task_type = 'daily' THEN streak_count + 1 ELSE streak_count END
    WHERE id = v_task.id;

    UPDATE public.profiles
    SET xp = xp + v_xp,
        gold = gold + v_gold,
        streak_days = CASE WHEN v_task.task_type = 'daily' THEN streak_days + 1 ELSE streak_days END
    WHERE id = v_uid;

    PERFORM private.deal_boss_damage(
        v_uid,
        v_prof.party_id,
        v_dmg,
        'damage',
        v_prof.username || ' dealt ' || v_dmg || ' DMG with ''' || v_task.title || '''!'
    );

    PERFORM private.apply_level_up(v_uid);
END;
$$;

-- Complete a Pomodoro focus session
CREATE OR REPLACE FUNCTION public.complete_focus_session(
    p_duration_minutes INT,
    p_subject_label TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_prof public.profiles;
    v_base_dmg INT;
    v_mult FLOAT := 1.25;
    v_dmg INT;
    v_mp INT;
    v_xp INT;
    v_gold INT;
    v_has_arcane BOOLEAN;
BEGIN
    IF v_uid IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;

    SELECT * INTO v_prof FROM public.profiles WHERE id = v_uid FOR UPDATE;

    v_base_dmg := CASE WHEN p_duration_minutes >= 50 THEN 55 ELSE 30 END + (v_prof.attack / 3);
    IF v_prof.class = 'Mage' THEN v_mult := v_mult * 1.3; END IF;
    v_dmg := FLOOR(v_base_dmg * v_mult);

    v_mp := CASE WHEN p_duration_minutes >= 50 THEN 10 ELSE 5 END;
    v_xp := CASE WHEN p_duration_minutes >= 50 THEN 40 ELSE 20 END;
    v_gold := CASE WHEN p_duration_minutes >= 50 THEN 15 ELSE 8 END;

    IF v_prof.class = 'Mage' THEN v_xp := FLOOR(v_xp * 1.3); END IF;
    IF v_prof.class = 'Rogue' THEN v_gold := FLOOR(v_gold * 1.25); END IF;

    v_has_arcane := COALESCE((v_prof.equipped_gear->>'arcane_focus')::boolean, FALSE);
    IF v_has_arcane THEN
        v_xp := v_xp * 2;
    END IF;

    INSERT INTO public.focus_sessions (user_id, duration_minutes, subject_label, ended_at, is_completed, damage_dealt, xp_earned, mp_restored)
    VALUES (v_uid, p_duration_minutes, COALESCE(NULLIF(trim(p_subject_label), ''), 'Deep Focus'), now(), TRUE, v_dmg, v_xp, v_mp);

    UPDATE public.profiles
    SET mp = LEAST(mp + v_mp, max_mp),
        xp = xp + v_xp,
        gold = gold + v_gold,
        equipped_gear = COALESCE(equipped_gear, '{}'::jsonb) - 'arcane_focus'
    WHERE id = v_uid;

    PERFORM private.deal_boss_damage(
        v_uid,
        v_prof.party_id,
        v_dmg,
        'critical',
        '⚡ ' || v_prof.username || ' landed a CRITICAL STRIKE of ' || v_dmg || ' DMG via Focus: ''' || COALESCE(NULLIF(trim(p_subject_label), ''), 'Deep Focus') || '''! (+' || v_mp || ' MP, +' || v_xp || ' XP, +' || v_gold || ' Gold)'
    );

    PERFORM private.apply_level_up(v_uid);
END;
$$;

-- Execute a class skill (Power Strike, Arcane Focus, Healing Light, Gold Rush)
CREATE OR REPLACE FUNCTION public.use_class_skill(p_skill_name TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_prof public.profiles;
    v_dmg INT;
    v_lowest public.profiles;
BEGIN
    IF v_uid IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;

    SELECT * INTO v_prof FROM public.profiles WHERE id = v_uid FOR UPDATE;

    IF p_skill_name = 'Power Strike' AND v_prof.mp >= 10 THEN
        v_dmg := FLOOR(v_prof.attack * 1.5);
        UPDATE public.profiles SET mp = mp - 10 WHERE id = v_uid;
        PERFORM private.deal_boss_damage(v_uid, v_prof.party_id, v_dmg, 'damage', v_prof.username || ' executed Power Strike for ' || v_dmg || ' DMG!');
        PERFORM private.apply_level_up(v_uid);

    ELSIF p_skill_name = 'Arcane Focus' AND v_prof.mp >= 15 THEN
        UPDATE public.profiles
        SET mp = mp - 15,
            equipped_gear = jsonb_set(COALESCE(equipped_gear, '{}'::jsonb), '{arcane_focus}', 'true'::jsonb)
        WHERE id = v_uid;

        IF v_prof.party_id IS NOT NULL THEN
            INSERT INTO public.combat_logs (party_id, user_id, event_type, message)
            VALUES (v_prof.party_id, v_uid, 'skill_use', '🔮 ' || v_prof.username || ' cast Arcane Focus! Next focus session awards 2x XP!');
        END IF;

    ELSIF p_skill_name = 'Healing Light' AND v_prof.mp >= 20 THEN
        UPDATE public.profiles SET mp = mp - 20 WHERE id = v_uid;

        IF v_prof.party_id IS NOT NULL THEN
            SELECT * INTO v_lowest
            FROM public.profiles
            WHERE party_id = v_prof.party_id
            ORDER BY (hp::float / GREATEST(max_hp, 1)) ASC
            LIMIT 1
            FOR UPDATE;
        ELSE
            v_lowest := v_prof;
        END IF;

        IF v_lowest.id IS NOT NULL THEN
            UPDATE public.profiles
            SET hp = LEAST(hp + 20, max_hp)
            WHERE id = v_lowest.id;

            IF v_prof.party_id IS NOT NULL THEN
                INSERT INTO public.combat_logs (party_id, user_id, event_type, message, value)
                VALUES (v_prof.party_id, v_uid, 'heal', '💚 ' || v_prof.username || ' cast Healing Light on ' || v_lowest.username || ', restoring 20 HP!', 20);
            END IF;
        END IF;

    ELSIF p_skill_name = 'Gold Rush' AND v_prof.mp >= 10 THEN
        UPDATE public.profiles SET mp = mp - 10, gold = gold + 35 WHERE id = v_uid;

        IF v_prof.party_id IS NOT NULL THEN
            INSERT INTO public.combat_logs (party_id, user_id, event_type, message, value)
            VALUES (v_prof.party_id, v_uid, 'skill_use', '💰 ' || v_prof.username || ' activated Gold Rush and scavenged 35 Gold!', 35);
        END IF;
    END IF;
END;
$$;

-- Equip/unequip gear or consume an inventory item safely
CREATE OR REPLACE FUNCTION public.use_or_toggle_inventory_item(p_inventory_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_inv public.inventory;
    v_item public.shop_items;
    v_prof public.profiles;
    v_other RECORD;
    v_atk_delta INT := 0;
    v_hp_delta INT := 0;
    v_mp_delta INT := 0;
BEGIN
    IF v_uid IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;

    SELECT * INTO v_inv FROM public.inventory WHERE id = p_inventory_id AND user_id = v_uid FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;

    SELECT * INTO v_item FROM public.shop_items WHERE id = v_inv.item_id;
    SELECT * INTO v_prof FROM public.profiles WHERE id = v_uid FOR UPDATE;

    IF v_item.is_consumable THEN
        IF v_item.stat_bonus ? 'hp_restore' THEN
            IF v_prof.hp >= v_prof.max_hp THEN RETURN; END IF;
            UPDATE public.profiles SET hp = LEAST(hp + (v_item.stat_bonus->>'hp_restore')::int, max_hp) WHERE id = v_uid;
        ELSIF v_item.stat_bonus ? 'xp_bonus' THEN
            UPDATE public.profiles SET xp = xp + (v_item.stat_bonus->>'xp_bonus')::int WHERE id = v_uid;
            PERFORM private.apply_level_up(v_uid);
        ELSIF v_item.stat_bonus ? 'streak_protection' THEN
            IF COALESCE((v_prof.equipped_gear->>'streak_freeze')::boolean, FALSE) THEN RETURN; END IF;
            UPDATE public.profiles SET equipped_gear = jsonb_set(COALESCE(equipped_gear, '{}'::jsonb), '{streak_freeze}', 'true'::jsonb) WHERE id = v_uid;
        ELSIF v_item.stat_bonus ? 'auto_revive' THEN
            IF COALESCE((v_prof.equipped_gear->>'auto_revive')::boolean, FALSE) THEN RETURN; END IF;
            UPDATE public.profiles SET equipped_gear = jsonb_set(COALESCE(equipped_gear, '{}'::jsonb), '{auto_revive}', 'true'::jsonb) WHERE id = v_uid;
        END IF;

        IF v_inv.quantity <= 1 THEN
            DELETE FROM public.inventory WHERE id = v_inv.id;
        ELSE
            UPDATE public.inventory SET quantity = quantity - 1 WHERE id = v_inv.id;
        END IF;
    ELSE
        -- Unequip other items in same category
        FOR v_other IN
            SELECT i.id, s.stat_bonus
            FROM public.inventory i
            JOIN public.shop_items s ON s.id = i.item_id
            WHERE i.user_id = v_uid AND i.is_equipped = TRUE AND s.category = v_item.category AND i.id <> v_inv.id
        LOOP
            UPDATE public.inventory SET is_equipped = FALSE WHERE id = v_other.id;
            v_atk_delta := v_atk_delta - COALESCE((v_other.stat_bonus->>'attack')::int, 0);
            v_hp_delta  := v_hp_delta  - COALESCE((v_other.stat_bonus->>'max_hp')::int, 0);
            v_mp_delta  := v_mp_delta  - COALESCE((v_other.stat_bonus->>'max_mp')::int, 0);
        END LOOP;

        IF v_inv.is_equipped THEN
            UPDATE public.inventory SET is_equipped = FALSE WHERE id = v_inv.id;
            v_atk_delta := v_atk_delta - COALESCE((v_item.stat_bonus->>'attack')::int, 0);
            v_hp_delta  := v_hp_delta  - COALESCE((v_item.stat_bonus->>'max_hp')::int, 0);
            v_mp_delta  := v_mp_delta  - COALESCE((v_item.stat_bonus->>'max_mp')::int, 0);
        ELSE
            UPDATE public.inventory SET is_equipped = TRUE WHERE id = v_inv.id;
            v_atk_delta := v_atk_delta + COALESCE((v_item.stat_bonus->>'attack')::int, 0);
            v_hp_delta  := v_hp_delta  + COALESCE((v_item.stat_bonus->>'max_hp')::int, 0);
            v_mp_delta  := v_mp_delta  + COALESCE((v_item.stat_bonus->>'max_mp')::int, 0);
        END IF;

        UPDATE public.profiles
        SET attack = GREATEST(5, attack + v_atk_delta),
            max_hp = GREATEST(20, max_hp + v_hp_delta),
            hp     = LEAST(GREATEST(20, max_hp + v_hp_delta), GREATEST(0, hp + GREATEST(0, v_hp_delta))),
            max_mp = GREATEST(10, max_mp + v_mp_delta),
            mp     = LEAST(GREATEST(10, max_mp + v_mp_delta), GREATEST(0, mp + GREATEST(0, v_mp_delta)))
        WHERE id = v_uid;
    END IF;
END;
$$;

-- Start a boss encounter for the user's party (scales HP +25% per extra member)
CREATE OR REPLACE FUNCTION public.start_boss_encounter(p_boss_id UUID)
RETURNS public.boss_encounters
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_prof public.profiles;
    v_boss public.bosses;
    v_party_size INT;
    v_scaled_hp INT;
    v_enc public.boss_encounters;
BEGIN
    IF v_uid IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;

    SELECT * INTO v_prof FROM public.profiles WHERE id = v_uid;
    IF v_prof.party_id IS NULL THEN RAISE EXCEPTION 'Join or create a party first'; END IF;

    SELECT * INTO v_boss FROM public.bosses WHERE id = p_boss_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Boss not found'; END IF;

    SELECT count(*) INTO v_party_size FROM public.profiles WHERE party_id = v_prof.party_id;
    v_scaled_hp := FLOOR(v_boss.base_hp * (1 + 0.25 * GREATEST(0, v_party_size - 1)));

    INSERT INTO public.boss_encounters (party_id, boss_id, current_hp, max_hp)
    VALUES (v_prof.party_id, v_boss.id, v_scaled_hp, v_scaled_hp)
    RETURNING * INTO v_enc;

    UPDATE public.parties SET active_boss_id = v_enc.id WHERE id = v_prof.party_id;

    INSERT INTO public.combat_logs (party_id, encounter_id, event_type, message)
    VALUES (v_prof.party_id, v_enc.id, 'damage', '⚔️ The party engaged ' || v_boss.name || '! (' || v_scaled_hp || ' HP)');

    RETURN v_enc;
END;
$$;

-- Trigger boss retaliation across the party (honors Phoenix Feather auto-revive)
CREATE OR REPLACE FUNCTION public.retaliate_party()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_prof public.profiles;
    v_enc public.boss_encounters;
    v_boss public.bosses;
    v_member RECORD;
    v_new_hp INT;
BEGIN
    IF v_uid IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;

    SELECT * INTO v_prof FROM public.profiles WHERE id = v_uid;
    IF v_prof.party_id IS NULL THEN RETURN; END IF;

    SELECT be.* INTO v_enc
    FROM public.boss_encounters be
    JOIN public.parties p ON p.active_boss_id = be.id
    WHERE p.id = v_prof.party_id AND be.is_defeated = FALSE;
    IF NOT FOUND THEN RETURN; END IF;

    SELECT * INTO v_boss FROM public.bosses WHERE id = v_enc.boss_id;

    FOR v_member IN SELECT * FROM public.profiles WHERE party_id = v_prof.party_id FOR UPDATE LOOP
        v_new_hp := GREATEST(0, v_member.hp - COALESCE(v_boss.attack, 15));
        IF v_new_hp = 0 AND COALESCE((v_member.equipped_gear->>'auto_revive')::boolean, FALSE) THEN
            v_new_hp := GREATEST(1, v_member.max_hp / 2);
            UPDATE public.profiles
            SET hp = v_new_hp,
                equipped_gear = COALESCE(equipped_gear, '{}'::jsonb) - 'auto_revive'
            WHERE id = v_member.id;

            INSERT INTO public.combat_logs (party_id, encounter_id, user_id, event_type, message, value)
            VALUES (v_prof.party_id, v_enc.id, v_member.id, 'revive', '🔥 Phoenix Feather Cape triggered! ' || v_member.username || ' auto-revived with ' || v_new_hp || ' HP!', v_new_hp);
        ELSE
            UPDATE public.profiles SET hp = v_new_hp WHERE id = v_member.id;
        END IF;
    END LOOP;

    INSERT INTO public.combat_logs (party_id, encounter_id, event_type, message, value)
    VALUES (v_prof.party_id, v_enc.id, 'boss_attack', '💥 ' || v_boss.name || ' unleashes Retaliation! Party took ' || v_boss.attack || ' DMG!', v_boss.attack);
END;
$$;

-- Simulate midnight daily reset for the current user
CREATE OR REPLACE FUNCTION public.reset_dailies()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid UUID := (select auth.uid());
    v_prof public.profiles;
    v_missed INT;
BEGIN
    IF v_uid IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;

    SELECT * INTO v_prof FROM public.profiles WHERE id = v_uid FOR UPDATE;
    SELECT count(*) INTO v_missed FROM public.tasks WHERE user_id = v_uid AND task_type = 'daily' AND is_completed = FALSE;

    IF v_missed > 0 THEN
        IF COALESCE((v_prof.equipped_gear->>'streak_freeze')::boolean, FALSE) THEN
            UPDATE public.profiles
            SET equipped_gear = COALESCE(equipped_gear, '{}'::jsonb) - 'streak_freeze'
            WHERE id = v_uid;

            IF v_prof.party_id IS NOT NULL THEN
                INSERT INTO public.combat_logs (party_id, user_id, event_type, message)
                VALUES (v_prof.party_id, v_uid, 'revive', '🛡️ Streak Freeze Shield activated! ' || v_missed || ' missed daily habit(s) forgiven.');
            END IF;
        ELSE
            UPDATE public.profiles SET streak_days = 0 WHERE id = v_uid;
            UPDATE public.tasks SET streak_count = 0 WHERE user_id = v_uid AND task_type = 'daily' AND is_completed = FALSE;
            PERFORM public.retaliate_party();
        END IF;
    END IF;

    UPDATE public.tasks
    SET is_completed = FALSE, completed_at = NULL
    WHERE user_id = v_uid AND task_type = 'daily';
END;
$$;

REVOKE ALL ON FUNCTION private.apply_level_up(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.deal_boss_damage(UUID, UUID, INT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.complete_task(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.complete_focus_session(INT, TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.use_class_skill(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.use_or_toggle_inventory_item(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.start_boss_encounter(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.retaliate_party() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.reset_dailies() FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.complete_task(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.complete_focus_session(INT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.use_class_skill(TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.use_or_toggle_inventory_item(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.start_boss_encounter(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.retaliate_party() TO authenticated;
GRANT EXECUTE ON FUNCTION public.reset_dailies() TO authenticated;

REVOKE ALL ON FUNCTION public.create_party(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.join_party_by_code(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.leave_party() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.select_class(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.purchase_shop_item(UUID) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.create_party(TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.join_party_by_code(TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.leave_party() TO authenticated;
GRANT EXECUTE ON FUNCTION public.select_class(TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.purchase_shop_item(UUID) TO authenticated;

-- ============================================================
-- 15. SEED DATA – Bosses (Bestiary)
-- ============================================================
INSERT INTO public.bosses (name, description, image_url, base_hp, attack, tier, xp_reward, gold_reward) VALUES
('The Procrastination Hydra', 'A many-headed beast that grows stronger every hour you delay. Each head whispers "just five more minutes..."', '/images/bosses/hydra.png', 800, 12, 'Normal', 150, 80),
('Midterm Lich', 'An undead sorcerer fueled by forgotten formulas and unread chapters. Its phylactery is hidden inside a blue book.', '/images/bosses/lich.png', 1200, 18, 'Elite', 300, 150),
('Syntax Error Golem', 'A hulking construct of tangled code and missing semicolons. It crashes through your defenses with segfaults.', '/images/bosses/golem.png', 1000, 15, 'Normal', 200, 100),
('Deadline Dragon', 'A colossal wyrm whose fiery breath incinerates schedules. It lands on the night before submission day.', '/images/bosses/dragon.png', 1500, 22, 'Legendary', 500, 250),
('All-Nighter Specter', 'A ghostly presence that drains your energy and blurs your vision. Fueled by caffeine and desperation.', '/images/bosses/specter.png', 600, 10, 'Normal', 100, 60),
('Thesis Titan', 'An ancient colossus built from citation stacks and literature reviews. Its weak point is the methodology section.', '/images/bosses/titan.png', 2000, 25, 'Legendary', 800, 400);

-- ============================================================
-- 16. SEED DATA – Shop Items
-- ============================================================
INSERT INTO public.shop_items (name, description, category, gold_cost, stat_bonus, required_level, is_consumable) VALUES
('Wooden Sword', 'A humble training blade. Every hero starts somewhere.', 'weapon', 0, '{"attack": 2}', 1, FALSE),
('Iron Broadsword', 'Reliable steel for reliable students.', 'weapon', 100, '{"attack": 5}', 3, FALSE),
('Scholar''s Staff', 'Channels arcane focus energy into raw power.', 'weapon', 150, '{"attack": 4, "max_mp": 10}', 3, FALSE),
('Leather Cap', 'Basic head protection against falling GPAs.', 'helmet', 50, '{"max_hp": 5}', 1, FALSE),
('Mage''s Hood', 'A hood that enhances concentration.', 'helmet', 120, '{"max_mp": 15}', 5, FALSE),
('Chainmail Vest', 'Sturdy armor for the academic battlefield.', 'armor', 200, '{"max_hp": 20}', 5, FALSE),
('HP Potion (Small)', 'Restores 15 HP. Tastes like energy drinks.', 'potion', 30, '{"hp_restore": 15}', 1, TRUE),
('HP Potion (Large)', 'Restores 40 HP. Contains double espresso.', 'potion', 80, '{"hp_restore": 40}', 1, TRUE),
('XP Scroll', 'Grants 50 bonus XP. Smells like old textbooks.', 'potion', 100, '{"xp_bonus": 50}', 1, TRUE),
('Streak Freeze Shield', 'Protects your daily streak for one day. Perfect for exam week.', 'shield', 150, '{"streak_protection": 1}', 1, TRUE),
('Golden Quill (Cosmetic)', 'A glittering heirloom quill marking a peerless scholar.', 'cosmetic', 300, '{}', 10, FALSE),
('Phoenix Feather Cape', 'Auto-revive once when you hit 0 HP. Consumed on use.', 'shield', 500, '{"auto_revive": 1}', 8, TRUE);

-- ============================================================
-- 17. REALTIME – Enable realtime for combat & encounters
-- ============================================================
ALTER PUBLICATION supabase_realtime ADD TABLE public.combat_logs;
ALTER PUBLICATION supabase_realtime ADD TABLE public.boss_encounters;
ALTER PUBLICATION supabase_realtime ADD TABLE public.profiles;

-- ============================================================
-- 18. BACKFILL – Create profiles for any users signed up before schema ran
-- ============================================================
INSERT INTO public.profiles (id, username)
SELECT
    u.id,
    COALESCE(NULLIF(trim(u.raw_user_meta_data->>'username'), ''), 'Adventurer') || '_' || substr(u.id::text, 1, 6)
FROM auth.users u
WHERE NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = u.id);
