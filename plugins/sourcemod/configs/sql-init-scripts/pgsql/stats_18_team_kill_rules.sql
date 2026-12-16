-- =====================================================
-- Stats v2 (issue #44), part 18: team kill rules (issue #127). Needs stats_06_views.sql
-- (v_player_lifetime) and stats_07_views.sql (v_team_kills).
--
-- The one definition of TK amnesty and of a known TK offender, used by gg2_teamkill to decide who has
-- them and readable by the Discord bot to explain them. gg2_teamkill writes its current settings
-- (its cvars and fixed limits) into team_kill_settings whenever it connects or a setting changes, so
-- the thresholds here are always the server's own. The rules themselves are in v_team_kill_status
-- and described in its comments: change both together.
--
-- Comments are in this file.
-- =====================================================

CREATE TABLE IF NOT EXISTS team_kill_settings (
    setting     TEXT PRIMARY KEY CHECK (length(setting) BETWEEN 1 AND 64),
    value       NUMERIC NOT NULL,
    description TEXT NOT NULL CHECK (length(description) BETWEEN 1 AND 512),
    updated_at  TIMESTAMPTZ NOT NULL
);

-- Each player's standing under the rules: lifetime kills, team kills (all, forgiven, unforgiven), and
-- whether they have amnesty or are a known offender, with the server's current thresholds.
CREATE OR REPLACE VIEW v_team_kill_status AS
WITH s AS (
    SELECT max(value) FILTER (WHERE setting = 'amnesty_min_kills') AS amnesty_min_kills,
           max(value) FILTER (WHERE setting = 'amnesty_min_kills_per_tk') AS amnesty_min_kptk,
           max(value) FILTER (WHERE setting = 'offender_min_kills') AS offender_min_kills,
           max(value) FILTER (WHERE setting = 'offender_max_kills_per_tk') AS offender_max_kptk
    FROM team_kill_settings
)
SELECT l.steam_id, l.kills, l.team_kills, f.n AS forgiven_team_kills, l.team_kills - f.n AS unforgiven_team_kills,
       CASE WHEN l.team_kills > f.n THEN l.kills::numeric / (l.team_kills - f.n) END AS kills_per_unforgiven_tk,
       -- NULL, not false, until the plugin has written the thresholds.
       CASE WHEN num_nulls(s.amnesty_min_kills, s.amnesty_min_kptk) = 0 THEN
           l.kills >= s.amnesty_min_kills
           AND (l.team_kills <= f.n OR l.kills::numeric / (l.team_kills - f.n) > s.amnesty_min_kptk) END AS has_amnesty,
       CASE WHEN num_nulls(s.offender_min_kills, s.offender_max_kptk) = 0 THEN
           l.kills >= s.offender_min_kills AND l.team_kills > f.n
           AND l.kills::numeric / (l.team_kills - f.n) < s.offender_max_kptk END AS is_offender
FROM v_player_lifetime l
CROSS JOIN s
CROSS JOIN LATERAL (SELECT count(*) AS n FROM v_team_kills t WHERE t.attacker_steam_id = l.steam_id AND t.forgiven) f;

COMMENT ON TABLE team_kill_settings IS 'The team kill plugin''s current settings on this server, written by the plugin itself (so always what the server runs): amnesty and offender thresholds, and the auto-ban (how many team kills in how many minutes, and the ban length). v_team_kill_status applies them; its description has the rules.';
COMMENT ON COLUMN team_kill_settings.setting IS 'Name: amnesty_min_kills, amnesty_min_kills_per_tk, offender_min_kills, offender_max_kills_per_tk, autoban_team_kills, autoban_window_minutes, ban_minutes.';
COMMENT ON COLUMN team_kill_settings.value IS 'Its value.';
COMMENT ON COLUMN team_kill_settings.description IS 'What it means, as the plugin states it.';
COMMENT ON COLUMN team_kill_settings.updated_at IS 'When the plugin last wrote it (it rewrites all of them on connecting and on any change).';

COMMENT ON VIEW v_team_kill_status IS 'Each player''s team kill standing, by the rules the team kill plugin enforces, with the thresholds in team_kill_settings. '
    'AMNESTY (has_amnesty): at least amnesty_min_kills lifetime kills, and either no unforgiven team kills or more than amnesty_min_kills_per_tk kills per unforgiven team kill. '
    'Team kills the victim forgave (!forgive) never count against anyone, so a player who never team killed, or was forgiven every time, has amnesty once over the kill minimum. '
    'A player with amnesty is never auto-banned for team kills and their team kills count toward no ban; their victims are told so, and can still !forgive (the forgive is recorded). '
    'Amnesty is checked for players on the server when they join, at map start and every minute after, so it can be gained or lost mid-game. '
    'KNOWN OFFENDER (is_offender): at least offender_min_kills lifetime kills, at least one unforgiven team kill, and fewer than offender_max_kills_per_tk kills per unforgiven team kill; when one joins, the server warns everyone in chat. '
    'AUTO-BAN (everyone without amnesty): autoban_team_kills team kills within autoban_window_minutes bans the player for ban_minutes. A victim''s !forgive takes that team kill off the count; the count also resets at every round start and map change. '
    'Kills are kills of enemies. NULL has_amnesty / is_offender: the server has not written its settings yet.';
COMMENT ON COLUMN v_team_kill_status.steam_id IS 'players: the player.';
COMMENT ON COLUMN v_team_kill_status.kills IS 'Lifetime kills of enemies (v_player_lifetime.kills).';
COMMENT ON COLUMN v_team_kill_status.team_kills IS 'Lifetime team kills, forgiven or not (v_player_lifetime.team_kills).';
COMMENT ON COLUMN v_team_kill_status.forgiven_team_kills IS 'Of those, how many the victim forgave.';
COMMENT ON COLUMN v_team_kill_status.unforgiven_team_kills IS 'team_kills - forgiven_team_kills: the ones that count.';
COMMENT ON COLUMN v_team_kill_status.kills_per_unforgiven_tk IS 'kills / unforgiven_team_kills; NULL with no unforgiven team kills (which passes amnesty''s ratio).';
COMMENT ON COLUMN v_team_kill_status.has_amnesty IS 'Has TK amnesty now (see the view''s description).';
COMMENT ON COLUMN v_team_kill_status.is_offender IS 'Is a known TK offender now (see the view''s description).';
