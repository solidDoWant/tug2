-- =====================================================
-- Stats v2 (issue #44), part 21: say what fire_support_calls.support_type is. Needs
-- stats_09_comments.sql and stats_10_comments.sql. Comment-only.
--
-- It was described only as "Kind of strike.", so nothing told the Discord bot that its values are
-- the marker grenade's weapon name. In issue #159's Discord thread the bot compared a player's throws
-- of the ordinary smoke grenade with all of their calls, then guessed from the gap that every smoke
-- was counted under one weapon name - which was false, and became issues #158 and #159. stats_09 and
-- stats_10 have already run on the servers, so the comment goes here; v_fire_support_calls repeats
-- it, as stats_10 does for the view's other columns.
-- =====================================================

COMMENT ON COLUMN fire_support_calls.support_type IS 'Kind of strike: the weapon name of the marker grenade thrown to call it, the same name player_round_weapons and kills use for that grenade. So throws of that weapon (player_round_weapons.shots) compare directly with these calls, per player and round; smoke grenades under other weapon names are ordinary smokes and never make a call.';
COMMENT ON COLUMN v_fire_support_calls.support_type IS 'Kind of strike: the weapon name of the marker grenade thrown to call it, the same name player_round_weapons and kills use for that grenade. So throws of that weapon (player_round_weapons.shots) compare directly with these calls, per player and round; smoke grenades under other weapon names are ordinary smokes and never make a call. NULL for old calls from before the cutover.';
