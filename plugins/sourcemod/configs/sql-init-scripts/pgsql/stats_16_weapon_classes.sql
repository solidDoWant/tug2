-- =====================================================
-- Stats v2 (issue #44), part 16: each weapon's class from the theater versions (issue #87). Needs
-- stats_01_schema.sql and stats_11_theaters.sql.
--
-- weapons.weapon_type was meant to hold a weapon's category, but nothing ever wrote it: it was NULL
-- on every row. A category belongs to a theater version anyway (theater_weapons.weapon_class), since
-- a theater change can move a weapon to another one. The column is dropped, and v_weapon_classes
-- gives each weapon the class the most recently used theater version had for it.
--
-- Comments are in this file.
-- =====================================================

-- Qualified: on test, an unqualified name could resolve to main's copy in public.
DO $$ BEGIN
    EXECUTE format('ALTER TABLE %I.weapons DROP COLUMN IF EXISTS weapon_type', current_schema());
END $$;

-- Each weapon's own theater entry (kill and stats names have no weapon_ prefix), or for a projectile
-- (rocket_rpg7, grenade_m67) the weapon that fires it, matched as v_kill_weapons matches it. Of all
-- the versions that know the weapon, the one a map run used last wins.
CREATE OR REPLACE VIEW v_weapon_classes AS
WITH found AS (
    SELECT w.weapon_name, tw.theater_version_id, tw.weapon_class, tw.weapon_type
    FROM weapons w
    JOIN theater_weapons tw ON lower(tw.weapon_name) = 'weapon_' || lower(w.weapon_name)
    UNION ALL
    SELECT w.weapon_name, tx.theater_version_id, fw.weapon_class, fw.weapon_type
    FROM weapons w
    JOIN theater_explosives tx ON lower(tx.explosive_name) = lower(w.weapon_name)
    CROSS JOIN LATERAL (SELECT f.weapon_class, f.weapon_type FROM theater_weapons f
                        WHERE f.theater_version_id = tx.theater_version_id AND f.explosive_name = tx.explosive_name
                        ORDER BY f.engine_id LIMIT 1) fw
    WHERE NOT EXISTS (SELECT 1 FROM theater_weapons t WHERE t.theater_version_id = tx.theater_version_id
                      AND lower(t.weapon_name) = 'weapon_' || lower(w.weapon_name))
)
SELECT DISTINCT ON (f.weapon_name) f.weapon_name, f.weapon_class, f.weapon_type, f.theater_version_id
FROM found f
LEFT JOIN v_theater_versions v ON v.theater_version_id = f.theater_version_id
ORDER BY f.weapon_name, v.last_used_at DESC NULLS LAST, f.theater_version_id DESC;

COMMENT ON VIEW v_weapon_classes IS 'Each weapon''s category as of the latest theater version a map run used that has it. A weapon no recorded theater version has (one seen before theater capture, or removed since) has no row; for the class a weapon had at the time of a kill use v_kill_weapons.';
COMMENT ON COLUMN v_weapon_classes.weapon_name IS 'weapons.weapon_name (no weapon_ prefix; explosives by projectile).';
COMMENT ON COLUMN v_weapon_classes.weapon_class IS 'Category (weapon_types): rifle_automatic_fire, smg, pistol, sniper_rifle, lmg, shotgun, launcher, grenade_frag, ... For a projectile, the class of the weapon that fires it.';
COMMENT ON COLUMN v_weapon_classes.weapon_type IS 'ballistic, grenade, projectile or melee.';
COMMENT ON COLUMN v_weapon_classes.theater_version_id IS 'theater_versions: the version the class comes from.';
