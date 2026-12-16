-- =====================================================
-- Stats v2 (issue #44), part 19: kit changes during a life (issue #148). Needs stats_01_schema.sql
-- and stats_02_events.sql.
--
-- spawn_items / spawn_upgrades hold the kit a life started with (with issue #147, including a kit
-- loaded within 10 s of the spawn). kit_changes logs what changed after that, item by item: a weapon
-- or piece of gear added or removed, or an upgrade (attachment) added to or removed from a weapon.
-- gg2_stats2 compares the kit with the one it last recorded at each resupply (the buy menu, a
-- resupply point, a LoadoutSaverSlots load), pickup and drop, and writes only the difference: a
-- change log, not a snapshot per change, since this is written far more than it is read.
--
-- The kit at any moment is the spawn's kit with the changes up to then applied: stats_kit_at(). An
-- item used up (the last grenade thrown) fires no event, so it shows as removed at the life's next
-- recorded change, not when it was thrown.
--
-- Comments are in this file.
-- =====================================================

CREATE TABLE IF NOT EXISTS kit_changes (
    spawn_id        BIGINT NOT NULL REFERENCES spawns,
    changed_at      TIMESTAMPTZ NOT NULL,
    item_id         SMALLINT NOT NULL REFERENCES items,
    upgrade_item_id SMALLINT REFERENCES items,
    added           BOOLEAN NOT NULL,
    cause           TEXT NOT NULL CHECK (cause IN ('resupply', 'pickup', 'drop'))
);
-- One row per item (or weapon and upgrade) per change; a flush sent again adds nothing. Also the
-- lookup by spawn.
CREATE UNIQUE INDEX IF NOT EXISTS idx_kit_changes_once ON kit_changes (spawn_id, changed_at, item_id, COALESCE(upgrade_item_id, -1));

-- The kit p_steam_id carried at p_at: their latest spawn at or before p_at, with its kit changes up to
-- p_at applied. An upgrade row is (weapon, upgrade); an item row has a NULL upgrade_name. After the
-- player died it is still the kit of that life (use it for moments they were alive, such as a kill
-- they made or a fire support call).
CREATE OR REPLACE FUNCTION stats_kit_at(p_steam_id BIGINT, p_at TIMESTAMPTZ)
RETURNS TABLE (item_name TEXT, upgrade_name TEXT)
LANGUAGE sql STABLE AS $f$
WITH sp AS (
    SELECT s.spawn_id FROM spawns s WHERE s.steam_id = p_steam_id AND s.spawned_at <= p_at
    ORDER BY s.spawned_at DESC LIMIT 1
), base AS (
    SELECT si.item_id, NULL::smallint AS upgrade_item_id FROM spawn_items si JOIN sp USING (spawn_id)
    UNION ALL
    SELECT su.weapon_item_id, su.upgrade_item_id FROM spawn_upgrades su JOIN sp USING (spawn_id)
), latest AS (
    SELECT DISTINCT ON (kc.item_id, COALESCE(kc.upgrade_item_id, -1)) kc.item_id, kc.upgrade_item_id, kc.added
    FROM kit_changes kc JOIN sp USING (spawn_id)
    WHERE kc.changed_at <= p_at
    ORDER BY kc.item_id, COALESCE(kc.upgrade_item_id, -1), kc.changed_at DESC
), kit AS (
    SELECT b.item_id, b.upgrade_item_id FROM base b
    WHERE NOT EXISTS (SELECT 1 FROM latest l WHERE l.item_id = b.item_id
                      AND l.upgrade_item_id IS NOT DISTINCT FROM b.upgrade_item_id)
    UNION
    SELECT l.item_id, l.upgrade_item_id FROM latest l WHERE l.added
)
SELECT i.item_name, u.item_name FROM kit JOIN items i ON i.item_id = kit.item_id
LEFT JOIN items u ON u.item_id = kit.upgrade_item_id
ORDER BY 1, 2 NULLS FIRST
$f$;

-- Pin it to this server's schema: never a fall-through to public.
DO $$
BEGIN
    EXECUTE format('ALTER FUNCTION stats_kit_at(bigint, timestamptz) SET search_path = %I', current_schema());
END $$;

COMMENT ON TABLE kit_changes IS 'Changes to a player''s kit during a life, after the spawn kit in spawn_items / spawn_upgrades: each weapon or gear item added or removed, and each upgrade (attachment) added to or removed from a weapon. Only the difference is stored. For the kit carried at a moment (for example at a kill or fire support call) call stats_kit_at(steam_id, at), which returns (item_name, upgrade_name) rows: upgrade_name is NULL for an item, else the row is that upgrade on the weapon item_name. An item used up (the last grenade thrown) shows as removed at the next recorded change of that life, not when it was used. Recorded from issue #148 on; earlier lives have no rows here.';
COMMENT ON COLUMN kit_changes.spawn_id IS 'spawns.spawn_id: the life the change happened in.';
COMMENT ON COLUMN kit_changes.changed_at IS 'When the change happened.';
COMMENT ON COLUMN kit_changes.item_id IS 'items.item_id of the weapon or gear item; for an upgrade row, of the weapon the upgrade is on.';
COMMENT ON COLUMN kit_changes.upgrade_item_id IS 'items.item_id of the upgrade (attachment) added to or removed from the weapon item_id; NULL when the row is about the item itself.';
COMMENT ON COLUMN kit_changes.added IS 'True: the item (or upgrade) was added to the kit. False: it was removed.';
COMMENT ON COLUMN kit_changes.cause IS 'What changed it: resupply (a kit handed over: the buy menu, a resupply point, a saved loadout loaded with !loadlo), pickup (a weapon picked up from the world) or drop (a weapon dropped).';
