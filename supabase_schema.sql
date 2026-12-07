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
    username        TEXT UNIQUE NOT NULL,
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

-- Auto-create profile on sign-up (collision-safe username, fixed search_path)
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

    IF EXISTS (SELECT 1 FROM public.profiles WHERE username = final_name) THEN
        final_name := final_name || '_' || substr(NEW.id::text, 1, 6);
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
