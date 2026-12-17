#pragma semicolon 1
#pragma newdecls required
#include <sourcemod>
#include <sdkhooks>
#include <sdktools>
#include <discord>
#include <weaponnames>
#include <morecolors>
#include <dbi>
#include <gg2_stats>

// gg2_stats2 (include/gg2_stats.inc): raised when a victim forgives a team kill.
GlobalForward g_StatsForgivenForward;

#define TEAM_INS 3

public Plugin myinfo =
{
    name        = "[INS GG] TeamKilling",
    author      = "zachm",
    description = "TeamKill System",
    version     = "0.0.2",
    url         = ""
};

// TODO maybe this should track class/role as well - see original mstats2 plugin for reference

Database g_Database = null;
// Ban duration in minutes when auto-ban is triggered (how long to ban the player)
ConVar   g_cvarBanTime;
// Amnesty criteria CVars
ConVar   g_cvarAmnestyMinKPTK;         // Minimum kills-per-TK ratio for amnesty
ConVar   g_cvarAmnestyMinKillCount;    // Minimum total kills required for amnesty
// Known offender criteria CVars
ConVar   g_cvarOffenderMinKillCount;   // Minimum total kills to be a known offender
ConVar   g_cvarOffenderMaxKPTK;        // Kills-per-TK ratio under which a player is a known offender
// Stores the timestamps (Unix epoch seconds) of the last 3 teamkills for each player.
// Array contents: [player index][0-2] = timestamp of each TK, with older entries shifting left when full
int      g_PlayerTKTimestamps[MAXPLAYERS + 1][3];
// Stores the client index of the attacker who most recently teamkilled each player.
// Array contents: [victim index] = attacker client index (used for the forgive command)
int      g_PlayerLastAttacker[MAXPLAYERS + 1];
// [victim index] = true when that last team kill was by a player with amnesty. It added no TK
// timestamp, so forgiving it records the forgive but has no timestamp to pop (issue #115).
bool     g_PlayerLastAttackerAmnesty[MAXPLAYERS + 1];
int      EMPTY_TK_TIMESTAMPS[3] = { 0, 0, 0 };
// Time window in seconds for counting teamkills (e.g., 3 TKs within this period triggers auto-ban)
// This is different from g_cvarBanTime which controls how long the ban lasts
int      g_TKTimeWindowSeconds  = 600;    // 600 seconds = 10 minutes
char     INVALID_STEAM_ID[64]   = "STEAM_ID_STOP_IGNORING_RETVALS";

// Track connected players' Steam IDs (indexed by client ID)
char     g_ConnectedSteamIDs[MAXPLAYERS + 1][64];
// Amnesty status for connected players (indexed by client ID) - non-empty if player has amnesty
char     g_AmnestyPlayerSteamIDs[MAXPLAYERS + 1][64];
// Offender status for connected players (indexed by client ID) - non-empty if player is offender
char     g_OffenderSteamIDs[MAXPLAYERS + 1][64];
// Track whether we've already notified about an offender joining (to avoid duplicate messages)
bool     g_OffenderNotified[MAXPLAYERS + 1];

public void OnPluginStart()
{
    g_StatsForgivenForward    = new GlobalForward("TeamKill_OnForgiven", ET_Ignore, Param_Cell, Param_Cell);
    g_cvarBanTime             = CreateConVar("tk_ban_basetime", "60", "Base ban time (min)", FCVAR_PROTECTED);
    g_cvarAmnestyMinKPTK      = CreateConVar("tk_amnesty_min_kptk", "250", "Minimum kills-per-TK ratio for amnesty", FCVAR_PROTECTED);
    g_cvarAmnestyMinKillCount = CreateConVar("tk_amnesty_min_kills", "1000", "Minimum total kills required for amnesty", FCVAR_PROTECTED);
    g_cvarOffenderMinKillCount = CreateConVar("tk_offender_min_kills", "500", "Minimum total kills to be a known TK offender", FCVAR_PROTECTED);
    g_cvarOffenderMaxKPTK      = CreateConVar("tk_offender_max_kptk", "100", "Kills-per-TK ratio under which a player is a known TK offender", FCVAR_PROTECTED);
    // The rules live in the stats DB (v_team_kill_status), which reads these from team_kill_settings:
    // a change is written there and the lists refreshed (issue #127).
    g_cvarBanTime.AddChangeHook(OnSettingChanged);
    g_cvarAmnestyMinKPTK.AddChangeHook(OnSettingChanged);
    g_cvarAmnestyMinKillCount.AddChangeHook(OnSettingChanged);
    g_cvarOffenderMinKillCount.AddChangeHook(OnSettingChanged);
    g_cvarOffenderMaxKPTK.AddChangeHook(OnSettingChanged);
    // Kept so existing configs that set it still load; amnesty is only ever checked for connected
    // players, who always pass an activity cutoff (see QueryAmnestyPlayers).
    CreateConVar("tk_amnesty_time_cutoff", "7776000", "Unused since stats v2 (issue #44): only connected players are checked, and they are always recent", FCVAR_PROTECTED);
    HookEvent("round_start", Event_RoundStart);
    HookEvent("player_death", Event_PlayerDeath);

    // Localisation files are mounted by the engine and do not change between maps, so once is enough.
    WeaponNames_Load();

    RegConsoleCmd("forgive", Cmd_Forgive, "Forgive your attacker TK");
    RegConsoleCmd("пробачити", Cmd_Forgive, "Forgive in ukr");
    RegConsoleCmd("許す", Cmd_Forgive, "Forgive in ukr");
    RegConsoleCmd("原谅", Cmd_Forgive, "Forgive in chinese");
    RegConsoleCmd("простить", Cmd_Forgive, "Forgive in russ");
    RegConsoleCmd("perdonar", Cmd_Forgive, "Forgive in spanish");
    RegConsoleCmd("perdoar", Cmd_Forgive, "Forgive in portug");
    RegConsoleCmd("affetmek", Cmd_Forgive, "Forgive in turk");

    Database.Connect(OnDatabaseConnected, "insurgency-stats");

    LoadTranslations("tug.phrases");
    AutoExecConfig(true, "gg2_teamkill");
}

public void OnDatabaseConnected(Database db, const char[] error, any data)
{
    if (db == null)
    {
        LogError("[GG2 TEAMKILL] Failed to connect to database: %s", error);
        SetFailState("Database connection failed");
        return;
    }

    g_Database = db;
    LogMessage("[GG2 TEAMKILL] Successfully connected to database");
    WriteSettings();
    QueryAmnestyPlayers();
    QueryOffenderPlayers();
}

public void OnSettingChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
    WriteSettings();
    QueryAmnestyPlayers();
    QueryOffenderPlayers();
}

// Writes the settings the rules depend on into team_kill_settings (stats_18_team_kill_rules.sql),
// replacing whatever an older version wrote, so v_team_kill_status - which decides amnesty and
// offenders below - and the Discord bot that explains them both see this server's own values.
// Queued before the amnesty and offender queries on the same connection, so they run after it.
void WriteSettings()
{
    if (g_Database == null) return;
    char query[2048];
    Format(query, sizeof(query),
           "WITH s (setting, value, description) AS (VALUES "
         ... "('amnesty_min_kills', %d, 'Lifetime kills of enemies needed for TK amnesty (tk_amnesty_min_kills).'), "
         ... "('amnesty_min_kills_per_tk', %d, 'With unforgiven team kills, amnesty also needs more kills than this per unforgiven team kill (tk_amnesty_min_kptk).'), "
         ... "('offender_min_kills', %d, 'Lifetime kills of enemies from which a player can be a known TK offender (tk_offender_min_kills).'), "
         ... "('offender_max_kills_per_tk', %d, 'A known TK offender has fewer kills than this per unforgiven team kill (tk_offender_max_kptk).'), "
         ... "('autoban_team_kills', 3, 'Team kills within autoban_window_minutes that auto-ban a player without amnesty. Fixed.'), "
         ... "('autoban_window_minutes', %d, 'The auto-ban window in minutes. Fixed.'), "
         ... "('ban_minutes', %d, 'How long the auto-ban lasts, in minutes (tk_ban_basetime).')), "
         ... "d AS (DELETE FROM team_kill_settings WHERE setting NOT IN (SELECT setting FROM s)) "
         ... "INSERT INTO team_kill_settings (setting, value, description, updated_at) SELECT setting, value, description, now() FROM s "
         ... "ON CONFLICT (setting) DO UPDATE SET value = EXCLUDED.value, description = EXCLUDED.description, updated_at = EXCLUDED.updated_at",
           g_cvarAmnestyMinKillCount.IntValue, g_cvarAmnestyMinKPTK.IntValue,
           g_cvarOffenderMinKillCount.IntValue, g_cvarOffenderMaxKPTK.IntValue,
           (g_TKTimeWindowSeconds + 59) / 60, g_cvarBanTime.IntValue);
    g_Database.Query(OnSettingsWritten, query);
}

public void OnSettingsWritten(Database db, DBResultSet results, const char[] error, any data)
{
    HandleQueryError(results, error, "write team kill settings");
}

// Attempt to reconnect to the database
void ReconnectDatabase()
{
    LogMessage("[GG2 TEAMKILL] Attempting to reconnect to database...");
    g_Database = null;
    Database.Connect(OnDatabaseReconnected, "insurgency-stats");
}

public void OnDatabaseReconnected(Database db, const char[] error, any data)
{
    if (db == null)
    {
        LogError("[GG2 TEAMKILL] Failed to reconnect to database: %s", error);
        // Try again after a delay
        CreateTimer(5.0, Timer_RetryReconnect);
        return;
    }

    g_Database = db;
    LogMessage("[GG2 TEAMKILL] Successfully reconnected to database");
    WriteSettings();
    QueryAmnestyPlayers();
    QueryOffenderPlayers();
}

public Action Timer_RetryReconnect(Handle timer)
{
    if (g_Database == null)
        ReconnectDatabase();

    return Plugin_Stop;
}

// Helper function to handle database query errors
// Returns true if query was successful, false if there was an error
bool HandleQueryError(DBResultSet results, const char[] error, const char[] operationName)
{
    if (results != null) return true;

    // Check if the error is due to lost connection
    if (StrContains(error, "no connection to the server", false) != -1)
    {
        LogError("[GG2 TEAMKILL] Lost connection to database: %s - attempting to reconnect", error);
        ReconnectDatabase();
        return false;
    }

    LogError("[GG2 TEAMKILL] Failed to %s: %s", operationName, error);
    return false;
}

// Build a comma-separated list of connected player Steam IDs for SQL IN clause
// Set quoted for text columns (player_stats.steam_id); leave it off for numeric columns
// (player_tks.steam_id).
// Returns the number of connected players added to the buffer
int BuildConnectedSteamIDList(char[] buffer, int maxlen, bool quoted = false)
{
    int count  = 0;
    int offset = 0;

    for (int i = 1; i <= MaxClients; i++)
    {
        if (g_ConnectedSteamIDs[i][0] == '\0') continue;

        if (count > 0)
        {
            offset += FormatEx(buffer[offset], maxlen - offset, ",");
        }

        offset += FormatEx(buffer[offset], maxlen - offset, quoted ? "'%s'" : "%s", g_ConnectedSteamIDs[i]);
        count++;
    }

    return count;
}

public void OnClientAuthorized(int client)
{
    if (IsFakeClient(client)) return;

    char steam_id[64];
    if (!GetClientAuthId(client, AuthId_SteamID64, steam_id, sizeof(steam_id))) return;

    if (StrEqual(steam_id, "\0") || StrEqual(steam_id, INVALID_STEAM_ID)) return;

    // Track this player's Steam ID if it is valid
    strcopy(g_ConnectedSteamIDs[client], sizeof(g_ConnectedSteamIDs[]), steam_id);

    // Reset notification flag for this client slot
    g_OffenderNotified[client]         = false;

    // Clear any stale amnesty/offender data for this slot
    g_AmnestyPlayerSteamIDs[client][0] = '\0';
    g_OffenderSteamIDs[client][0]      = '\0';

    if (g_Database == null) return;

    // Query for amnesty and offender status for all connected players (including this new one)
    QueryAmnestyPlayers();
    QueryOffenderPlayers();
}

public Action Timer_RefreshAmnestyList(Handle timer)
{
    if (g_Database != null)
    {
        QueryAmnestyPlayers();
    }

    return Plugin_Continue;
}

public Action Timer_RefreshOffenderList(Handle timer)
{
    if (g_Database != null)
    {
        QueryOffenderPlayers();
    }

    return Plugin_Continue;
}

// The forgive is recorded by gg2_stats2 (team_kill_forgives) from this forward.
public void UpdateTKForgivenInDB(int attacker, int victim)
{
    Call_StartForward(g_StatsForgivenForward);
    Call_PushCell(victim);
    Call_PushCell(attacker);
    Call_Finish();
}

public bool PlayerHasAmnesty(int attacker_client)
{
    if (GetUserAdmin(attacker_client) != INVALID_ADMIN_ID)
    {
        LogMessage("[GG2 TEAMKILL] AMNESTY granted to admin %N", attacker_client);
        return true;
    }

    // Check if this client has amnesty status cached (directly by client index)
    if (g_AmnestyPlayerSteamIDs[attacker_client][0] != '\0')
    {
        LogMessage("[GG2 TEAMKILL] AMNESTY granted to %N", attacker_client);
        return true;
    }

    LogMessage("[GG2 TEAMKILL] NO AMNESTY granted to %N", attacker_client);
    return false;
}

// Amnesty: at least tk_amnesty_min_kills lifetime kills and a kill/TK ratio above
// tk_amnesty_min_kptk, counting only team kills the victim didn't forgive; a player with no
// unforgiven team kills passes the ratio. The rule is v_team_kill_status.has_amnesty in the stats DB
// (stats_18_team_kill_rules.sql), with the thresholds WriteSettings put there, so the Discord bot
// explains exactly what is enforced (issue #127). Only connected players are looked up, so the old
// "active within tk_amnesty_time_cutoff" test is always met and is not repeated.
public void QueryAmnestyPlayers()
{
    if (g_Database == null) return;

    char steamIdList[2048];
    if (BuildConnectedSteamIDList(steamIdList, sizeof(steamIdList)) == 0) return;

    char query[3072];
    Format(query, sizeof(query),
           "SELECT steam_id::text FROM v_team_kill_status WHERE steam_id = ANY(ARRAY[%s]::bigint[]) AND has_amnesty",
           steamIdList);

    g_Database.Query(OnAmnestyPlayersLoaded, query);
}

public void OnAmnestyPlayersLoaded(Database db, DBResultSet results, const char[] error, any data)
{
    if (!HandleQueryError(results, error, "query amnesty players")) return;

    // Clear all amnesty data before repopulating
    for (int i = 1; i <= MaxClients; i++)
    {
        g_AmnestyPlayerSteamIDs[i][0] = '\0';
    }

    int rows = results.RowCount;
    LogMessage("[GG2 TEAMKILL] Retrieved %i TK Amnesty players for connected clients", rows);

    if (rows == 0) return;

    char steamid_64[64];
    while (results.FetchRow())
    {
        results.FetchString(0, steamid_64, sizeof(steamid_64));

        // Find which connected client this Steam ID belongs to
        for (int client = 1; client <= MaxClients; client++)
        {
            if (g_ConnectedSteamIDs[client][0] == '\0') continue;

            if (!StrEqual(g_ConnectedSteamIDs[client], steamid_64)) continue;

            // Store amnesty status for this client
            strcopy(g_AmnestyPlayerSteamIDs[client], sizeof(g_AmnestyPlayerSteamIDs[]), steamid_64);
            break;
        }
    }
}

// Offenders: at least tk_offender_min_kills lifetime kills and a kill/TK ratio under
// tk_offender_max_kptk, like amnesty counting only team kills the victim didn't forgive, so at least
// one unforgiven team kill. The rule is v_team_kill_status.is_offender, as for amnesty. The old
// "active in the last 90 days" test is always met by a connected player.
public void QueryOffenderPlayers()
{
    if (g_Database == null) return;

    char steamIdList[2048];
    if (BuildConnectedSteamIDList(steamIdList, sizeof(steamIdList)) == 0) return;

    char query[3072];
    Format(query, sizeof(query),
           "SELECT steam_id::text FROM v_team_kill_status WHERE steam_id = ANY(ARRAY[%s]::bigint[]) AND is_offender",
           steamIdList);

    g_Database.Query(OnOffenderPlayersLoaded, query);
}

public void OnOffenderPlayersLoaded(Database db, DBResultSet results, const char[] error, any data)
{
    if (!HandleQueryError(results, error, "query offender players")) return;

    // Clear all offender data before repopulating
    for (int i = 1; i <= MaxClients; i++)
    {
        g_OffenderSteamIDs[i][0] = '\0';
    }

    int rows = results.RowCount;
    LogMessage("[GG2 TEAMKILL] Retrieved %i TK Offenders for connected clients", rows);

    if (rows == 0) return;

    char steamid_64[64];
    while (results.FetchRow())
    {
        results.FetchString(0, steamid_64, sizeof(steamid_64));

        // Find which connected client this Steam ID belongs to
        for (int client = 1; client <= MaxClients; client++)
        {
            if (g_ConnectedSteamIDs[client][0] == '\0') continue;

            if (!StrEqual(g_ConnectedSteamIDs[client], steamid_64)) continue;

            // Store offender status for this client
            strcopy(g_OffenderSteamIDs[client], sizeof(g_OffenderSteamIDs[]), steamid_64);

            // Only notify once per client session
            if (!g_OffenderNotified[client] && IsClientInGame(client))
            {
                g_OffenderNotified[client] = true;
                CPrintToChatAll("{fullred}[KNOWN TK OFFENDER]{common} %N joined, watch out for this dickhead", client);
            }
            break;
        }
    }
}

public void OnMapStart()
{
    for (int i = 1; i <= MaxClients; i++)
    {
        ResetPlayerTKData(i);
    }

    // Check if database connection is ready
    if (g_Database == null)
    {
        LogMessage("[GG2 TEAMKILL] Database unavailable at map start, attempting reconnection...");
        ReconnectDatabase();
    }

    // Refresh amnesty and offender lists at map start
    QueryAmnestyPlayers();
    QueryOffenderPlayers();

    // Set timers to refresh lists every 60 seconds
    CreateTimer(60.0, Timer_RefreshAmnestyList, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
    CreateTimer(60.0, Timer_RefreshOffenderList, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public void OnClientDisconnect(int client)
{
    if (IsFakeClient(client)) return;

    ResetPlayerTKData(client);
    // Nobody can forgive a player who has left: the slot may be reused by someone else before the
    // victim types !forgive. A normal TK was also guarded by the attacker's (now cleared) TK
    // timestamps, but an amnesty TK has none.
    for (int victim = 1; victim <= MaxClients; victim++)
    {
        if (g_PlayerLastAttacker[victim] != client) continue;
        g_PlayerLastAttacker[victim]        = 0;
        g_PlayerLastAttackerAmnesty[victim] = false;
    }

    // Clear tracking data for this client slot
    g_ConnectedSteamIDs[client][0]     = '\0';
    g_AmnestyPlayerSteamIDs[client][0] = '\0';
    g_OffenderSteamIDs[client][0]      = '\0';
    g_OffenderNotified[client]         = false;
}

public Action Cmd_Forgive(int client, int args)
{
    int attacker = g_PlayerLastAttacker[client];
    if (attacker == 0)
    {
        CPrintToChat(client, "%T", "teamkill_noone_to_forgive", client);
        LogMessage("[GG TK_AUTO_BAN] %N attempted to forgive but nobody was forgivable", client);
        return Plugin_Handled;
    }

    bool amnesty                        = g_PlayerLastAttackerAmnesty[client];
    g_PlayerLastAttacker[client]        = 0;
    g_PlayerLastAttackerAmnesty[client] = false;

    // A team kill by a player with amnesty counted towards no ban, so there is no TK timestamp to
    // clear, but the forgive is still recorded: without it an amnesty player's forgive rate in the
    // stats only ever fell (issue #115).
    bool forgiven = false;
    if (amnesty)
    {
        LogMessage("[GG TK_AUTO_BAN] %N forgave %N (amnesty)", client, attacker);
        forgiven = true;
        UpdateTKForgivenInDB(attacker, client);
    }
    else
    {
        LogMessage("[GG TK_AUTO_BAN] %N forgave %N, popping last entry in tk timer", client, attacker);
    }

    // Find and clear the most recent TK timestamp
    for (int i = 2; i >= 0 && !amnesty; i--)
    {
        if (g_PlayerTKTimestamps[attacker][i] == 0) continue;

        g_PlayerTKTimestamps[attacker][i] = 0;
        forgiven                          = true;
        UpdateTKForgivenInDB(attacker, client);
        break;
    }

    if (!forgiven)
    {
        CPrintToChat(client, "%T", "teamkill_noone_to_forgive", client);
        LogMessage("[GG TK_AUTO_BAN] %N attempted to forgive but nobody was forgivable", client);
        return Plugin_Handled;
    }

    char forgiver_name[64];
    Format(forgiver_name, sizeof(forgiver_name), "%N", client);
    char forgiven_name[64];
    Format(forgiven_name, sizeof(forgiven_name), "%N", attacker);
    CPrintToChatAll("%t", "teamkill_player_forgiven", forgiver_name, forgiven_name);

    char discord_message[1024];
    FormatEx(discord_message, sizeof(discord_message), "[TK Auto-Ban] %N has forgiven %N for TK", client, attacker);
    send_to_discord(client, discord_message);

    return Plugin_Handled;
}

public bool IsValidPlayer(int client)
{
    return client > 0 && client <= MaxClients && IsClientInGame(client);
}

void ResetPlayerTKData(int client)
{
    g_PlayerTKTimestamps[client]        = EMPTY_TK_TIMESTAMPS;
    g_PlayerLastAttacker[client]        = 0;
    g_PlayerLastAttackerAmnesty[client] = false;
}

void RecordTeamKill(int client, int victim)
{
    int insertedAtIndex          = -1;
    int now                      = GetTime();
    g_PlayerLastAttacker[victim] = client;
    for (int i = 0; i < 3; i++)
    {
        if (g_PlayerTKTimestamps[client][i] != 0) continue;

        g_PlayerTKTimestamps[client][i] = now;
        insertedAtIndex                 = i;
        break;
    }

    // shift arrays if we didn't insert
    if (insertedAtIndex != -1) return;

    g_PlayerTKTimestamps[client][0] = g_PlayerTKTimestamps[client][1];
    g_PlayerTKTimestamps[client][1] = g_PlayerTKTimestamps[client][2];
    g_PlayerTKTimestamps[client][2] = now;
}

// Calculates the number of valid (recent) teamkills for a player
// Returns: The count of teamkills that occurred within the g_TKTimeWindowSeconds time window
//
// Example: If a player has 3 TKs but 1 is older than g_TKTimeWindowSeconds, returns 2
int CountRecentTKs(int client)
{
    int now           = GetTime();
    int recentTKCount = 0;

    for (int i = 0; i < 3; i++)
    {
        int lastTKTime = g_PlayerTKTimestamps[client][i];

        // Empty slot - no more TKs to check
        if (lastTKTime == 0) break;

        // Check if this TK is within the time window
        if (now - lastTKTime <= g_TKTimeWindowSeconds)
        {
            recentTKCount++;
        }
    }

    return recentTKCount;
}

public bool ShouldLogWeapon(char[] weapon)
{
    return true;
    // rocket_arty kills are covered as 155 kills
    /*
    char blacklist_weapons[][] = {
        "grenade_m777_us",
        "grenade_m777_ins"
    };
    for (int i = 0; i <= sizeof(blacklist_weapons)-1; i++) {
        if (StrEqual(weapon, blacklist_weapons[i])) {
            return false;
        }
    }
    return true;
    */
}

bool ShouldTriggerAutoBan(int client)
{
    int span = g_PlayerTKTimestamps[client][2] - g_PlayerTKTimestamps[client][0];
    if (span < 0) return false;

    return span < g_TKTimeWindowSeconds;
}

public Action Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
    for (int client = 1; client <= MaxClients; client++)
    {
        ResetPlayerTKData(client);
    }

    return Plugin_Continue;
}

public Action Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
    char weapon[32];
    GetEventString(event, "weapon", weapon, sizeof(weapon));
    if (!ShouldLogWeapon(weapon)) return Plugin_Continue;

    // Ignore bot and non-existent victims
    int victim = GetClientOfUserId(event.GetInt("userid"));
    if (victim == 0 || IsFakeClient(victim)) return Plugin_Continue;

    // Ignore bot kills and non-existent attackers
    int attacker = GetClientOfUserId(GetEventInt(event, "attacker"));
    if (!IsValidPlayer(attacker) || !IsClientInGame(attacker)) return Plugin_Continue;

    // Ignore suicides and world damage
    if (victim == attacker) return Plugin_Continue;

    // A weapons cache's blast (obj_weapon_cache) and fire other than the flamethrower's (Molotov,
    // napalm, AN-M14, incendiary rounds) are posted like any team kill but never count toward the
    // auto-ban: the person who blew the cache or threw the fire rarely chose who walked into it.
    // These used to be skipped entirely, so they never reached the Discord log either (issue #144).
    bool isCache    = StrContains(weapon, "cache", false) != -1;
    bool isFire     = (GetEventInt(event, "damagebits") & DMG_BURN) != 0 && !StrEqual("weapon_flamethrower", weapon);
    bool notCounted = isCache || isFire;

    // Ignore if either player is on the INS team
    int attackerTeam = GetClientTeam(attacker);
    int victimTeam   = GetClientTeam(victim);
    if (victimTeam == TEAM_INS || attackerTeam == TEAM_INS) return Plugin_Continue;

    // Ignore if not a teamkill
    if (victimTeam != attackerTeam) return Plugin_Continue;

    LogMessage("[GG TK_AUTO_BAN] %N killed a teammate (%N)", attacker, victim);

    // The team kill itself is recorded by gg2_stats2 (a kills row of kind team_kill).

    // Both Discord lines below name the victim and the weapon, so build them once here.
    //
    // The victim's name is linked the same way send_to_discord links the attacker's, so both sides
    // of the TK are clickable rather than just the killer. discord_player_link only fails for a
    // client who is not in game, which is already ruled out above; the fallback is there so a future
    // change to that contract degrades to a plain name instead of an uninitialised buffer.
    char victim_link[192];
    if (!discord_player_link(victim, victim_link, sizeof(victim_link)))
        Format(victim_link, sizeof(victim_link), "%N", victim);

    // The display name, not the classname: "M67" rather than "grenade_m67". See weaponnames.inc.
    char weapon_name[64];
    if (isCache)
        strcopy(weapon_name, sizeof(weapon_name), "Weapons cache");
    else
        WeaponNames_Get(weapon, weapon_name, sizeof(weapon_name));

    if (notCounted)
    {
        // Nothing to count, so like an amnesty TK there is no timestamp for !forgive to pop - but
        // the forgive is still recorded, and forgiven team kills don't count against amnesty.
        g_PlayerLastAttacker[victim]        = attacker;
        g_PlayerLastAttackerAmnesty[victim] = true;

        char nc_attacker[64];
        Format(nc_attacker, sizeof(nc_attacker), "%N", attacker);
        CPrintToChat(victim, "%T", "teamkill_not_counted", victim, nc_attacker);

        char d_message[512];
        Format(d_message, sizeof(d_message), "__***TK'd***__ %s (%s) (NOT COUNTED: %s)", victim_link, weapon_name, isCache ? "cache" : "fire");
        send_to_discord(attacker, d_message);

        return Plugin_Continue;
    }

    if (PlayerHasAmnesty(attacker))
    {
        // Steam name can be a max of 32 chars. Double it to account for in-game name changes, like `[ADMIN]` and `[MEDIC]` prefixes.
        char amnesty_attacker[64];
        Format(amnesty_attacker, sizeof(amnesty_attacker), "%N", attacker);
        CPrintToChat(victim, "%T", "teamkiller_has_amnesty", victim, amnesty_attacker);

        // No ban follows, but the victim can still forgive it (issue #115).
        g_PlayerLastAttacker[victim]        = attacker;
        g_PlayerLastAttackerAmnesty[victim] = true;

        // The VICTIM goes in the message, not the attacker. send_to_discord already prefixes the
        // line with the name of the client passed as its first argument - "<attacker>: <message>" -
        // so naming the attacker again here printed them on both sides of the TK:
        //     pl0x: TK'd pl0x (p90) (AMNESTY GRANTED)
        // amnesty_attacker stays for the chat line above, where naming the attacker IS the point:
        // that one tells the victim who killed them.
        char d_message[512];
        Format(d_message, sizeof(d_message), "__***TK'd***__ %s (%s) (AMNESTY GRANTED)", victim_link, weapon_name);
        send_to_discord(attacker, d_message);

        return Plugin_Continue;
    }

    char d_message[512];
    Format(d_message, sizeof(d_message), "__***TK'd***__ %s (%s)", victim_link, weapon_name);
    send_to_discord(attacker, d_message);

    RecordTeamKill(attacker, victim);
    g_PlayerLastAttackerAmnesty[victim] = false;
    if (!ShouldTriggerAutoBan(attacker))
    {
        int tk_count = CountRecentTKs(attacker);
        // Disabled for now
        // if (tk_count == 1)
        // {
        //     ForcePlayerSuicide(attacker);
        // }

        // The window in whole minutes, as the message words it (#126).
        CPrintToChat(attacker, "%T", "teamkill_be_careful", attacker, tk_count + 1, (g_TKTimeWindowSeconds + 59) / 60);
        CPrintToChat(victim, "%T", "teamkill_how_to_forgive", victim);
        return Plugin_Continue;
    }

    LogMessage("[GG TK_AUTO_BAN] auto banning %N // %i / %i / %i // %d ", attacker, g_PlayerTKTimestamps[attacker][0], g_PlayerTKTimestamps[attacker][1], g_PlayerTKTimestamps[attacker][2], g_cvarBanTime.IntValue);

    char message[96];
    Format(message, sizeof(message), "Banned for %i minutes (TK AUTO-BAN)", g_cvarBanTime.IntValue);
    send_to_discord(attacker, message);

    int playerId = GetClientUserId(attacker);
    ServerCommand("sm_ban #%d %d Team Killing", playerId, g_cvarBanTime.IntValue);

    char attacker_name[64];
    Format(attacker_name, sizeof(attacker_name), "%N", attacker);
    // The ban length from tk_ban_basetime, the one sm_ban got above (#126).
    CPrintToChatAll("%t", "teamkill_player_banned", attacker_name, g_cvarBanTime.IntValue);

    ResetPlayerTKData(attacker);

    return Plugin_Continue;
}