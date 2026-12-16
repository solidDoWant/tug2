-- =====================================================
-- Stats v2 (issue #44), part 2: the player timeline and one row per game event.
-- Needs stats_01_schema.sql.
-- =====================================================

-- A stretch of one round on one team and class. Closed at any team or class change, disconnect or
-- round end; spans still open are written when the round ends.
CREATE TABLE IF NOT EXISTS player_spans (
    round_id       BIGINT NOT NULL REFERENCES rounds,
    steam_id       BIGINT NOT NULL REFERENCES players,
    started_at     TIMESTAMPTZ NOT NULL,
    ended_at       TIMESTAMPTZ NOT NULL CHECK (ended_at >= started_at),
    team           team NOT NULL,
    squad          SMALLINT,
    squad_slot     SMALLINT,
    class_template TEXT,
    PRIMARY KEY (round_id, steam_id, started_at)
);
CREATE INDEX IF NOT EXISTS idx_player_spans_steam_id ON player_spans (steam_id, started_at);

CREATE TABLE IF NOT EXISTS spawns (
    spawn_id   BIGSERIAL PRIMARY KEY,
    round_id   BIGINT NOT NULL REFERENCES rounds,
    steam_id   BIGINT NOT NULL REFERENCES players,
    spawned_at TIMESTAMPTZ NOT NULL,
    UNIQUE (steam_id, spawned_at),
    x REAL, y REAL, z REAL
);
-- Where they spawned: added after the first deploy, so earlier spawns have none. No view selects s.*.
ALTER TABLE spawns ADD COLUMN IF NOT EXISTS x REAL;
ALTER TABLE spawns ADD COLUMN IF NOT EXISTS y REAL;
ALTER TABLE spawns ADD COLUMN IF NOT EXISTS z REAL;
CREATE INDEX IF NOT EXISTS idx_spawns_round_id ON spawns (round_id);

CREATE TABLE IF NOT EXISTS spawn_items (
    spawn_id BIGINT NOT NULL REFERENCES spawns,
    item_id  SMALLINT NOT NULL REFERENCES items,
    PRIMARY KEY (spawn_id, item_id)
);

-- The upgrades (attachments) on each weapon of a spawn's loadout. The weapon is one of the spawn's
-- items; an upgrade on two weapons is a row for each.
CREATE TABLE IF NOT EXISTS spawn_upgrades (
    spawn_id        BIGINT NOT NULL,
    weapon_item_id  SMALLINT NOT NULL,
    upgrade_item_id SMALLINT NOT NULL REFERENCES items,
    PRIMARY KEY (spawn_id, weapon_item_id, upgrade_item_id),
    FOREIGN KEY (spawn_id, weapon_item_id) REFERENCES spawn_items
);

-- Every player_death: a human's, and a bot's whatever killed it (a player, the world, an admin's slay,
-- itself, another bot). Bot deaths with no human on either side were left out until issue #123, so
-- older rounds have only those with a human. Each side's team is as the game had it at the death
-- (humans and bots alike), so a kill's kind needs nothing but its own row.
CREATE TABLE IF NOT EXISTS kills (
    kill_id            BIGSERIAL PRIMARY KEY,
    round_id           BIGINT NOT NULL REFERENCES rounds,
    killed_at          TIMESTAMPTZ NOT NULL,
    victim_steam_id    BIGINT REFERENCES players,
    victim_bot_name    TEXT,
    victim_team        team,
    victim_bot_class_id SMALLINT REFERENCES bot_classes,
    victim_x REAL, victim_y REAL, victim_z REAL,
    attacker_steam_id  BIGINT REFERENCES players,
    attacker_bot_name  TEXT,
    attacker_team      team,
    attacker_bot_class_id SMALLINT REFERENCES bot_classes,
    attacker_x REAL, attacker_y REAL, attacker_z REAL,
    assister_steam_id  BIGINT REFERENCES players,
    assister_bot_name  TEXT,
    weapon_name        TEXT REFERENCES weapons,
    hitgroup           hitgroup,
    headshot           BOOLEAN NOT NULL,
    domination         BOOLEAN NOT NULL,
    revenge            BOOLEAN NOT NULL,
    savior             BOOLEAN NOT NULL,
    offensive          BOOLEAN NOT NULL,
    defensive          BOOLEAN NOT NULL,
    damagebits         INTEGER NOT NULL,
    customkill         SMALLINT NOT NULL,
    attacker_stance    stance,
    attacker_aim       aim_mode,
    damage             SMALLINT CHECK (damage >= 0),
    victim_yaw         REAL,
    CHECK (num_nonnulls(victim_steam_id, victim_bot_name) = 1),
    CHECK (num_nonnulls(attacker_steam_id, attacker_bot_name) <= 1),
    CHECK (num_nonnulls(assister_steam_id, assister_bot_name) <= 1),
    CHECK (victim_bot_name IS NOT NULL OR victim_bot_class_id IS NULL),
    CHECK (attacker_bot_name IS NOT NULL OR attacker_bot_class_id IS NULL)
);
-- Added after the first deploy, at the end like a fresh table has it. Every stats view is dropped first,
-- because v_kills selects k.* and a view's columns cannot be inserted before its last; stats_05..07
-- create them all again in this same boot.
DO $$
DECLARE v text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'kills'::regclass AND attname = 'damage' AND NOT attisdropped) THEN
        FOR v IN SELECT viewname FROM pg_views WHERE schemaname = current_schema() AND (viewname LIKE 'v\_%' OR viewname LIKE '%\_current') LOOP
            EXECUTE format('DROP VIEW IF EXISTS %I.%I CASCADE', current_schema(), v);
        END LOOP;
        ALTER TABLE kills ADD COLUMN damage SMALLINT CHECK (damage >= 0);
    END IF;
END $$;
CREATE INDEX IF NOT EXISTS idx_kills_round_id ON kills (round_id);
-- Kills arrive in time order, so a BRIN index serves time ranges at a few hundred KB a year instead
-- of ~55 MB for a b-tree. The per-player indexes hold only the SteamID: b-tree deduplication then
-- keeps each player's entries compact, and a player's time range combines it with the BRIN one.
CREATE INDEX IF NOT EXISTS idx_kills_killed_at ON kills USING brin (killed_at);
CREATE INDEX IF NOT EXISTS idx_kills_attacker ON kills (attacker_steam_id) WHERE attacker_steam_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_kills_victim ON kills (victim_steam_id) WHERE victim_steam_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_kills_attacker_bot ON kills (attacker_bot_name) WHERE attacker_bot_name IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_kills_team_kills ON kills (killed_at)
    WHERE attacker_steam_id IS NOT NULL AND attacker_team = victim_team;

-- Every player_hurt with a human on either side that did not kill: the hit that kills is its kill row
-- (kills.damage). Together they are each hit once. damage is the health the hit took, which on a
-- killing blow is less than the game's dmg_health (that is the whole uncapped damage).
CREATE TABLE IF NOT EXISTS hits (
    round_id              BIGINT NOT NULL REFERENCES rounds,
    hit_at                TIMESTAMPTZ NOT NULL,
    victim_steam_id       BIGINT REFERENCES players,
    victim_bot_name       TEXT,
    victim_team           team,
    victim_bot_class_id   SMALLINT REFERENCES bot_classes,
    victim_x REAL, victim_y REAL, victim_z REAL,
    attacker_steam_id     BIGINT REFERENCES players,
    attacker_bot_name     TEXT,
    attacker_team         team,
    attacker_bot_class_id SMALLINT REFERENCES bot_classes,
    attacker_x REAL, attacker_y REAL, attacker_z REAL,
    weapon_name           TEXT REFERENCES weapons,
    hitgroup              hitgroup,
    damage                SMALLINT NOT NULL CHECK (damage >= 0),
    health_after          SMALLINT NOT NULL CHECK (health_after > 0),
    damagebits            INTEGER NOT NULL,
    attacker_stance       stance,
    attacker_aim          aim_mode,
    victim_yaw            REAL,
    CHECK (num_nonnulls(victim_steam_id, victim_bot_name) = 1),
    CHECK (num_nonnulls(attacker_steam_id, attacker_bot_name) <= 1),
    CHECK (victim_steam_id IS NOT NULL OR attacker_steam_id IS NOT NULL),
    CHECK (victim_bot_name IS NOT NULL OR victim_bot_class_id IS NULL),
    CHECK (attacker_bot_name IS NOT NULL OR attacker_bot_class_id IS NULL)
);
-- Rows arrive in round and time order, so BRIN indexes find a round or a time range for a few hundred
-- KB a year. Per-player totals come from the per-round cache; the victim index answers "what hit me".
CREATE INDEX IF NOT EXISTS idx_hits_round_id ON hits USING brin (round_id) WITH (pages_per_range = 16);
CREATE INDEX IF NOT EXISTS idx_hits_hit_at ON hits USING brin (hit_at);
CREATE INDEX IF NOT EXISTS idx_hits_victim ON hits (victim_steam_id) WHERE victim_steam_id IS NOT NULL;

-- The direction each victim faced, added after the first deploy at the end of kills and hits, as damage
-- was: every stats view is dropped first (v_kills and v_hits select k.* and h.*), and stats_05..07
-- create them again in this same boot.
-- Views are dropped by schema-qualified name: CASCADE drops some before the loop reaches them, and an
-- unqualified name would then find the other server's view of that name through search_path (test's
-- search_path includes public, where main's views are), which this role does not own.
DO $$
DECLARE v text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'kills'::regclass AND attname = 'victim_yaw' AND NOT attisdropped)
       OR NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'hits'::regclass AND attname = 'victim_yaw' AND NOT attisdropped) THEN
        FOR v IN SELECT viewname FROM pg_views WHERE schemaname = current_schema() AND (viewname LIKE 'v\_%' OR viewname LIKE '%\_current') LOOP
            EXECUTE format('DROP VIEW IF EXISTS %I.%I CASCADE', current_schema(), v);
        END LOOP;
        ALTER TABLE kills ADD COLUMN IF NOT EXISTS victim_yaw REAL;
        ALTER TABLE hits ADD COLUMN IF NOT EXISTS victim_yaw REAL;
    END IF;
END $$;

-- What dealt each hit when it was not the attacker (issue #113): a grenade, a rocket, a cache. Added
-- the same way as victim_yaw, because v_hits selects h.*.
DO $$
DECLARE v text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'hits'::regclass AND attname = 'inflictor' AND NOT attisdropped) THEN
        FOR v IN SELECT viewname FROM pg_views WHERE schemaname = current_schema() AND (viewname LIKE 'v\_%' OR viewname LIKE '%\_current' OR viewname LIKE 'mapgen\_%') LOOP
            EXECUTE format('DROP VIEW IF EXISTS %I.%I CASCADE', current_schema(), v);
        END LOOP;
        ALTER TABLE hits ADD COLUMN IF NOT EXISTS inflictor TEXT;
    END IF;
END $$;

CREATE TABLE IF NOT EXISTS team_kill_forgives (
    kill_id     BIGINT PRIMARY KEY REFERENCES kills,
    forgiven_at TIMESTAMPTZ NOT NULL
);

CREATE TABLE IF NOT EXISTS revives (
    revive_id        BIGSERIAL PRIMARY KEY,
    round_id         BIGINT NOT NULL REFERENCES rounds,
    started_at       TIMESTAMPTZ NOT NULL,
    revived_at       TIMESTAMPTZ NOT NULL CHECK (revived_at >= started_at),
    reviver_steam_id BIGINT NOT NULL REFERENCES players,
    revived_steam_id BIGINT NOT NULL REFERENCES players,
    method           revive_method NOT NULL,
    x REAL, y REAL, z REAL
);
-- Where the revived player got up: added after the first deploy, so earlier revives have none.
ALTER TABLE revives ADD COLUMN IF NOT EXISTS x REAL;
ALTER TABLE revives ADD COLUMN IF NOT EXISTS y REAL;
ALTER TABLE revives ADD COLUMN IF NOT EXISTS z REAL;
CREATE INDEX IF NOT EXISTS idx_revives_round_id ON revives (round_id);
CREATE INDEX IF NOT EXISTS idx_revives_reviver ON revives (reviver_steam_id, revived_at);

CREATE TABLE IF NOT EXISTS revive_helpers (
    revive_id BIGINT NOT NULL REFERENCES revives,
    steam_id  BIGINT NOT NULL REFERENCES players,
    PRIMARY KEY (revive_id, steam_id)
);

CREATE TABLE IF NOT EXISTS heals (
    heal_id          BIGSERIAL PRIMARY KEY,
    round_id         BIGINT NOT NULL REFERENCES rounds,
    started_at       TIMESTAMPTZ NOT NULL,
    ended_at         TIMESTAMPTZ NOT NULL CHECK (ended_at >= started_at),
    healer_steam_id  BIGINT NOT NULL REFERENCES players,
    patient_steam_id BIGINT NOT NULL REFERENCES players,
    hp_healed        SMALLINT NOT NULL CHECK (hp_healed >= 0),
    to_full          BOOLEAN NOT NULL,
    patient_x REAL, patient_y REAL, patient_z REAL
);
-- Where the patient was when the heal started: added after the first deploy, so earlier heals have none.
ALTER TABLE heals ADD COLUMN IF NOT EXISTS patient_x REAL;
ALTER TABLE heals ADD COLUMN IF NOT EXISTS patient_y REAL;
ALTER TABLE heals ADD COLUMN IF NOT EXISTS patient_z REAL;
CREATE INDEX IF NOT EXISTS idx_heals_round_id ON heals (round_id);
CREATE INDEX IF NOT EXISTS idx_heals_healer ON heals (healer_steam_id, ended_at);

CREATE TABLE IF NOT EXISTS heal_holds (
    heal_id     BIGINT NOT NULL REFERENCES heals,
    started_at  TIMESTAMPTZ NOT NULL,
    ended_at    TIMESTAMPTZ NOT NULL CHECK (ended_at >= started_at),
    released_by heal_hold_release NOT NULL,
    PRIMARY KEY (heal_id, started_at)
);

CREATE TABLE IF NOT EXISTS fire_support_calls (
    call_id        BIGSERIAL PRIMARY KEY,
    round_id       BIGINT NOT NULL REFERENCES rounds,
    called_at      TIMESTAMPTZ NOT NULL,
    steam_id       BIGINT NOT NULL REFERENCES players,
    support_type   TEXT NOT NULL,
    target_x REAL, target_y REAL, target_z REAL,
    failure_reason TEXT,
    refunded_at    TIMESTAMPTZ CHECK (refunded_at >= called_at)
);
CREATE INDEX IF NOT EXISTS idx_fire_support_calls_round_id ON fire_support_calls (round_id);
CREATE INDEX IF NOT EXISTS idx_fire_support_calls_steam_id ON fire_support_calls (steam_id, called_at);

CREATE TABLE IF NOT EXISTS objective_events (
    objective_event_id BIGSERIAL PRIMARY KEY,
    round_id           BIGINT NOT NULL REFERENCES rounds,
    at                 TIMESTAMPTZ NOT NULL,
    kind               objective_kind NOT NULL,
    control_point      SMALLINT,
    cp_name            TEXT,
    team               team NOT NULL,
    weapon_name        TEXT REFERENCES weapons
);
CREATE INDEX IF NOT EXISTS idx_objective_events_round_id ON objective_events (round_id);

CREATE TABLE IF NOT EXISTS objective_participants (
    objective_event_id BIGINT NOT NULL REFERENCES objective_events,
    steam_id           BIGINT NOT NULL REFERENCES players,
    role               objective_role NOT NULL,
    PRIMARY KEY (objective_event_id, steam_id)
);
CREATE INDEX IF NOT EXISTS idx_objective_participants_steam_id ON objective_participants (steam_id);

-- Every grenade, rocket and other explosive that went off in a round (not smoke grenades), thrown or
-- fired by a human or a bot: grenade_detonate and missile_detonate. The thrower is NULL when the game
-- no longer knew them (they left or the entity outlived them).
CREATE TABLE IF NOT EXISTS explosions (
    explosion_id     BIGSERIAL PRIMARY KEY,
    round_id         BIGINT NOT NULL REFERENCES rounds,
    exploded_at      TIMESTAMPTZ NOT NULL,
    explosive        TEXT REFERENCES weapons,
    thrower_steam_id BIGINT REFERENCES players,
    thrower_bot_name TEXT,
    thrower_team     team,
    x REAL NOT NULL, y REAL NOT NULL, z REAL NOT NULL,
    enemies_affected SMALLINT CHECK (enemies_affected >= 0),
    CHECK (num_nonnulls(thrower_steam_id, thrower_bot_name) <= 1)
);
-- Rows arrive in round order: a BRIN index finds a round's for a few KB.
CREATE INDEX IF NOT EXISTS idx_explosions_round_id ON explosions USING brin (round_id) WITH (pages_per_range = 16);
CREATE INDEX IF NOT EXISTS idx_explosions_thrower ON explosions (thrower_steam_id) WHERE thrower_steam_id IS NOT NULL;
