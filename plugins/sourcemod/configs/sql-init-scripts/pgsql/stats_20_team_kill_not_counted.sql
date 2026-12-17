-- =====================================================
-- Stats v2 (issue #44), part 20: cache and fire team kills don't count toward the auto-ban (issue
-- #144). Needs stats_18_team_kill_rules.sql.
--
-- gg2_teamkill now posts team kills by a cache blast or by fire (other than the flamethrower) and
-- leaves them out of the auto-ban count; they used to be skipped entirely. Only the description of
-- the rules changes: v_team_kill_status itself is unchanged. stats_18 has already run on the
-- servers, so the updated comment goes here rather than there.
-- =====================================================

COMMENT ON VIEW v_team_kill_status IS 'Each player''s team kill standing, by the rules the team kill plugin enforces, with the thresholds in team_kill_settings. '
    'AMNESTY (has_amnesty): at least amnesty_min_kills lifetime kills, and either no unforgiven team kills or more than amnesty_min_kills_per_tk kills per unforgiven team kill. '
    'Team kills the victim forgave (!forgive) never count against anyone, so a player who never team killed, or was forgiven every time, has amnesty once over the kill minimum. '
    'A player with amnesty is never auto-banned for team kills and their team kills count toward no ban; their victims are told so, and can still !forgive (the forgive is recorded). '
    'Amnesty is checked for players on the server when they join, at map start and every minute after, so it can be gained or lost mid-game. '
    'KNOWN OFFENDER (is_offender): at least offender_min_kills lifetime kills, at least one unforgiven team kill, and fewer than offender_max_kills_per_tk kills per unforgiven team kill; when one joins, the server warns everyone in chat. '
    'AUTO-BAN (everyone without amnesty): autoban_team_kills team kills within autoban_window_minutes bans the player for ban_minutes. A victim''s !forgive takes that team kill off the count; the count also resets at every round start and map change. Team kills by a weapons cache''s blast (weapon obj_weapon_cache) or by fire other than the flamethrower (Molotov, napalm, AN-M14, incendiary rounds) never count toward the auto-ban, for anyone: they are posted to the in-game log marked NOT COUNTED, and the victim can still !forgive them. They do count in team_kills here, like any team kill, unless forgiven. '
    'Kills are kills of enemies. NULL has_amnesty / is_offender: the server has not written its settings yet.';
