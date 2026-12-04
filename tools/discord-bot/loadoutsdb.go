package main

import (
	"context"
	"fmt"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
)

// The rules suggest_loadout reads (its play stats are in loadoutstats.go), from the theater tables gg2_stats2 records
// (stats_11_theaters.sql). Fixed queries, run in the same read-only, time-limited
// transaction query_stats uses.

// loadoutModesSQL is each game mode's latest map run with a recorded theater.
// A run without the supply cvars gets gg2_supply's default floor, 100.
const loadoutModesSQL = `
SELECT DISTINCT ON (m.game_mode) m.game_mode, m.theater_version_id, m.started_at,
       COALESCE(s.starting_supply, 100), t.team::text
FROM map_runs m
LEFT JOIN v_map_run_supply s ON s.map_run_id = m.map_run_id
LEFT JOIN v_map_run_player_team t ON t.map_run_id = m.map_run_id
WHERE m.theater_version_id IS NOT NULL
ORDER BY m.game_mode, m.started_at DESC`

// Weapons a player can carry: a slot, and not an underbarrel launcher that
// comes with its upgrade.
const loadoutWeaponsSQL = `
SELECT w.weapon_name, w.weapon_slot::text, COALESCE(w.weapon_class, w.weapon_slot::text), COALESCE(w.cost, 0),
       w.security_access, w.insurgents_access, COALESCE(w.class_restricted, false), w.engine_id, COALESCE(w.print_name, '')
FROM theater_weapons w
WHERE w.theater_version_id = $1 AND w.weapon_slot IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM theater_upgrades u WHERE u.theater_version_id = w.theater_version_id AND u.attach_weapon = w.weapon_name)`

const loadoutUpgradesSQL = `
SELECT u.upgrade_name, u.upgrade_slot::text, COALESCE(u.cost, 0), u.security_access, u.insurgents_access,
       COALESCE(u.class_restricted, false), COALESCE(u.lock_slot::text, ''),
       ARRAY(SELECT x.weapon_name FROM theater_upgrade_weapons x WHERE x.theater_version_id = u.theater_version_id AND x.upgrade_name = u.upgrade_name ORDER BY 1),
       ARRAY(SELECT x.excluded_name FROM theater_upgrade_exclusions x WHERE x.theater_version_id = u.theater_version_id AND x.upgrade_name = u.upgrade_name ORDER BY 1),
       u.engine_id, COALESCE(u.print_name, '')
FROM theater_upgrades u
WHERE u.theater_version_id = $1 AND u.upgrade_slot IS NOT NULL`

const loadoutGearSQL = `
SELECT g.gear_name, g.gear_slot::text, COALESCE(g.cost, 0), g.security_access, g.insurgents_access, COALESCE(g.class_restricted, false),
       ARRAY(SELECT x.weapon_slot::text FROM theater_gear_weapon_slots x WHERE x.theater_version_id = g.theater_version_id AND x.gear_name = g.gear_name ORDER BY 1),
       ARRAY(SELECT x.change::int FROM theater_gear_weapon_slots x WHERE x.theater_version_id = g.theater_version_id AND x.gear_name = g.gear_name ORDER BY x.weapon_slot::text),
       g.engine_id, COALESCE(g.print_name, '')
FROM theater_gear g
WHERE g.theater_version_id = $1 AND g.gear_slot IS NOT NULL`

// The classes the team's squads name, in squad and slot order, each with the
// items its allowed_items lists.
const loadoutClassesSQL = `
SELECT s.class_template,
       COALESCE((SELECT c.print_name FROM theater_classes c WHERE c.theater_version_id = s.theater_version_id AND c.class_template = s.class_template), ''),
       ARRAY(SELECT weapon_name FROM theater_class_weapons x WHERE x.theater_version_id = s.theater_version_id AND x.class_template = s.class_template
             UNION SELECT upgrade_name FROM theater_class_upgrades x WHERE x.theater_version_id = s.theater_version_id AND x.class_template = s.class_template
             UNION SELECT gear_name FROM theater_class_gear x WHERE x.theater_version_id = s.theater_version_id AND x.class_template = s.class_template)
FROM (SELECT class_template, theater_version_id, min(squad || '/' || lpad(slot::text, 3, '0')) AS first
      FROM theater_squad_slots WHERE theater_version_id = $1 AND team = $2::team
      GROUP BY class_template, theater_version_id) s
ORDER BY s.first`

// LoadoutRules reads the loadout rules for every game mode the server in
// schema has recorded a theater for. No modes (nothing recorded yet, or a
// server without the theater tables) is not an error.
func (d *PostgresStatsDB) LoadoutRules(ctx context.Context, schema string) (*loadoutRules, error) {
	rules := &loadoutRules{}
	err := d.inReadOnlyTx(ctx, schema, func(ctx context.Context, tx pgx.Tx) error {
		var exists bool
		if err := tx.QueryRow(ctx, `SELECT to_regclass('theater_versions') IS NOT NULL`).Scan(&exists); err != nil || !exists {
			return err
		}
		rows, err := tx.Query(ctx, loadoutModesSQL)
		if err != nil {
			return err
		}
		for rows.Next() {
			m := &loadoutMode{}
			var team *string
			if err := rows.Scan(&m.Mode, &m.TheaterVersion, &m.PlayedAt, &m.StartingSupply, &team); err != nil {
				rows.Close()
				return err
			}
			switch {
			case team != nil:
				m.Team = *team
			case m.Mode == "survival":
				m.Team = "insurgents"
			default:
				m.Team = "security"
			}
			rules.Modes = append(rules.Modes, m)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		slices.SortStableFunc(rules.Modes, func(a, b *loadoutMode) int { return b.PlayedAt.Compare(a.PlayedAt) })

		names, err := loadLocalisedNames(ctx, tx)
		if err != nil {
			return err
		}
		rules.names = names

		// Modes on the same version and team share their items.
		shared := map[string]*theaterItems{}
		for _, m := range rules.Modes {
			key := fmt.Sprint(m.TheaterVersion, "/", m.Team)
			if shared[key] == nil {
				items, err := loadTheaterItems(ctx, tx, m.TheaterVersion, m.Team)
				if err != nil {
					return err
				}
				shared[key] = items
			}
			m.items = shared[key]
			if m.Classes, err = loadClasses(ctx, tx, m.TheaterVersion, m.Team); err != nil {
				return err
			}
			m.applyNames(names)
		}
		return nil
	})
	if err != nil {
		return nil, fmt.Errorf("reading the loadout rules: %w", err)
	}
	return rules, nil
}

func loadTheaterItems(ctx context.Context, tx pgx.Tx, version int, team string) (*theaterItems, error) {
	items := &theaterItems{Weapons: map[string]*theaterWeapon{}, Upgrades: map[string]*theaterUpgrade{}, Gear: map[string]*theaterGear{}}

	rows, err := tx.Query(ctx, loadoutWeaponsSQL, version)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id string
		var security, insurgents *bool
		w := &theaterWeapon{}
		if err := rows.Scan(&id, &w.Slot, &w.Class, &w.Cost, &security, &insurgents, &w.Restricted, &w.EngineID, &w.PrintName); err != nil {
			rows.Close()
			return nil, err
		}
		if sold(team, security, insurgents) && slices.Contains([]string{"primary", "secondary", "melee", "explosive"}, w.Slot) {
			w.Name = itemName(id, "weapon", "")
			items.Weapons[id] = w
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}

	rows, err = tx.Query(ctx, loadoutUpgradesSQL, version)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id string
		var security, insurgents *bool
		var fits []string
		u := &theaterUpgrade{}
		if err := rows.Scan(&id, &u.Slot, &u.Cost, &security, &insurgents, &u.Restricted, &u.Locks, &fits, &u.Excludes, &u.EngineID, &u.PrintName); err != nil {
			rows.Close()
			return nil, err
		}
		for _, w := range fits {
			if items.Weapons[w] != nil {
				u.Weapons = append(u.Weapons, w)
			}
		}
		// An upgrade the team can't buy, or that fits nothing it can carry, is left out.
		if sold(team, security, insurgents) && len(u.Weapons) > 0 {
			u.Name = itemName(id, "upgrade", u.Slot)
			items.Upgrades[id] = u
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	// Exclusions only between upgrades that are offered.
	for _, u := range items.Upgrades {
		u.Excludes = slices.DeleteFunc(u.Excludes, func(x string) bool { return items.Upgrades[x] == nil })
	}

	rows, err = tx.Query(ctx, loadoutGearSQL, version)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id string
		var security, insurgents *bool
		var slots []string
		var changes []int
		g := &theaterGear{}
		if err := rows.Scan(&id, &g.Slot, &g.Cost, &security, &insurgents, &g.Restricted, &slots, &changes, &g.EngineID, &g.PrintName); err != nil {
			rows.Close()
			return nil, err
		}
		if !sold(team, security, insurgents) {
			continue
		}
		if len(slots) > 0 {
			g.WeaponSlots = map[string]int{}
			for i, s := range slots {
				g.WeaponSlots[s] = changes[i]
			}
		}
		g.Name = itemName(id, "gear", "")
		items.Gear[id] = g
	}
	rows.Close()
	return items, rows.Err()
}

func loadClasses(ctx context.Context, tx pgx.Tx, version int, team string) ([]*loadoutClass, error) {
	rows, err := tx.Query(ctx, loadoutClassesSQL, version, team)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []*loadoutClass
	for rows.Next() {
		c := &loadoutClass{}
		if err := rows.Scan(&c.ID, &c.PrintName, &c.Unlocked); err != nil {
			return nil, err
		}
		c.Name = className(c.ID)
		out = append(out, c)
	}
	return out, rows.Err()
}

// loadoutRulesTTL is how long a server's rules are reused between calls. A
// theater change shows up at the next map anyway.
const loadoutRulesTTL = time.Minute

// loadLocalisedNames reads the English text of the theater's localisation
// tokens, which gg2_stats2 records from the server's own localisation files
// (localised_names). None (an older server) leaves the tidied theater names.
func loadLocalisedNames(ctx context.Context, tx pgx.Tx) (map[string]string, error) {
	var exists bool
	if err := tx.QueryRow(ctx, `SELECT to_regclass('localised_names') IS NOT NULL`).Scan(&exists); err != nil || !exists {
		return nil, err
	}
	rows, err := tx.Query(ctx, `SELECT lower(token), english FROM localised_names`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	names := map[string]string{}
	for rows.Next() {
		var token, english string
		if err := rows.Scan(&token, &english); err != nil {
			return nil, err
		}
		names[token] = english
	}
	return names, rows.Err()
}
