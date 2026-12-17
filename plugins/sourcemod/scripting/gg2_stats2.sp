// gg2_stats2 - stats v2 recorder (issue #44).
//
// Records raw game facts into the stats v2 tables: the match timeline (build, boot, map runs,
// rounds, survival levels, counterattacks), who was on which team and class when, every death of a human
// or a bot, objectives, revives, heals, fire support calls, loadouts at spawn, and the
// per-round counters that are too many to keep one row each (shots, hits, damage, ...). Totals are never
// stored: the views in stats_05..07.sql derive them. See stats_01_schema.sql for the tables.
//
// It replaced the old stats plugins (gg2_mstats2, gg2_medic_tracker, map_logger, gg2_connection_tracker),
// whose tables are now read-only history (stats_15_retire_old.sql). It also shows players their score at
// round end, as gg2_mstats2 did.
//
// Writing:
//   - Every row names its round by values the server already knows; the round key is one SQL call,
//     stats_round_id(boot, build, map start, map, mode, theater, load, round number, round start), which
//     creates whatever is missing. Nothing waits on the database to learn an id.
//   - Events are buffered and flushed every FLUSH_INTERVAL seconds or FLUSH_ROWS rows, and at round
//     start/end, disconnect and map end, in one transaction. A crash loses at most one interval.
//   - Times are boot time + engine time (to_timestamp(<boot unix> + <engine seconds>)): sub-second, and
//     never a 32-bit float of a Unix time, which would be ~2 minutes coarse.
//   - Connection errors are retried; anything else (a constraint the data broke) is logged with the
//     query and dropped, since resending it can never succeed and would block every later flush.
//   - SourceMod's pgsql driver never reconnects a handle: after a Postgres restart or failover every
//     query on it fails with "no connection to the server". A lost connection is replaced (as
//     gg2_mstats2 does), and flushes made meanwhile wait in g_pending, already keyed to their rounds,
//     until it is back. Before this, one restart stopped all v2 recording until the next server boot.
//   - A flush for a round that is over (its end, and anything after) ends with stats_refresh_round(), which
//     recomputes the round's cached results (stats_03_results.sql) from everything written for it.
//   - Recording is off until the stats_*.sql migrations have created the v2 tables in the server's
//     schema (checked at connect and each map start), so a server that does not list them records
//     nothing.
//   - Once per map, the theater it runs (stats_11_theaters.sql) and the English text of the names that
//     theater's items show players, read from the mounted localisation files (stats_12_names.sql).
//     See "Theater capture" and "Localised names" below.
//   - At map load, the map's floor plan from its nav mesh and the mode's objectives and spawn zones
//     (stats_13_maps.sql), for the Discord bot's heatmaps. See "Map floor plan" and "Objective
//     layouts" below.

#pragma semicolon 1
#pragma newdecls required
#pragma dynamic 65536    // the theater capture's statement buffers and recursive merge

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <dhooks>
#include <classtemplate>
#include <theateritems>
#include <gg2_stats>

#define PLUGIN_VERSION "1.0.0"

#define FLUSH_INTERVAL 30.0
#define FLUSH_ROWS     200
#define MAX_BUFFERED   20000    // rows kept while the database is unreachable; older ones are dropped
#define STMT_MAX       16000    // longest statement built (multi-row inserts are split to fit)
#define RETRY_MAX      5
#define RECONNECT_DELAY 10.0
#define MAX_PENDING_STMTS 1500  // statements of flushes held while disconnected (~16 KB each); oldest dropped
#define ADMIN_PENDING_MAX 200   // player_connections inserts held while disconnected

#define TEAM_SPECTATOR 1
#define TEAM_SECURITY  2
#define TEAM_INSURGENT 3

#define GAME_STATE_RUNNING 4

#define HEAL_GAP 1.5    // seconds between ticks that still count as one continuous heal

public Plugin myinfo =
{
    name        = "[INS] GG2 Stats v2",
    author      = "sdw",
    description = "Records raw game facts for the stats v2 schema (issue #44)",
    version     = PLUGIN_VERSION,
    url         = "https://github.com/solidDoWant/tug2"
};

// ---------------------------------------------------------------------------------------------------
// Buffered rows. Each table's rows are kept as VALUES tuples (without the round_id, which is added at
// flush time as (SELECT id FROM r)) and inserted in chunks.
// ---------------------------------------------------------------------------------------------------

enum
{
    T_KILLS = 0,
    T_SPANS,
    T_FIRE,
    T_LEVELS,
    T_COUNTERATTACKS,
    T_HITS,
    T_EXPLOSIONS,
    T_COUNT
};

char g_tableInsert[T_COUNT][] = {
    "INSERT INTO kills (round_id, killed_at, victim_steam_id, victim_bot_name, victim_team, victim_bot_class_id, victim_x, victim_y, victim_z, attacker_steam_id, attacker_bot_name, attacker_team, attacker_bot_class_id, attacker_x, attacker_y, attacker_z, assister_steam_id, assister_bot_name, weapon_name, hitgroup, headshot, domination, revenge, savior, offensive, defensive, damagebits, customkill, attacker_stance, attacker_aim, damage, victim_yaw) VALUES ",
    "INSERT INTO player_spans (round_id, steam_id, started_at, ended_at, team, squad, squad_slot, class_template) VALUES ",
    "INSERT INTO fire_support_calls (round_id, called_at, steam_id, support_type, target_x, target_y, target_z, failure_reason, refunded_at) VALUES ",
    "INSERT INTO survival_levels (round_id, level, reached_at) VALUES ",
    "INSERT INTO counterattacks (round_id, control_point, started_at, ended_at, finale) VALUES ",
    "INSERT INTO hits (round_id, hit_at, victim_steam_id, victim_bot_name, victim_team, victim_bot_class_id, victim_x, victim_y, victim_z, attacker_steam_id, attacker_bot_name, attacker_team, attacker_bot_class_id, attacker_x, attacker_y, attacker_z, weapon_name, hitgroup, damage, health_after, damagebits, attacker_stance, attacker_aim, victim_yaw, inflictor) VALUES ",
    "INSERT INTO explosions (round_id, exploded_at, explosive, thrower_steam_id, thrower_bot_name, thrower_team, x, y, z, enemies_affected) VALUES "
};

char g_tableSuffix[T_COUNT][] = {
    "",
    " ON CONFLICT DO NOTHING",
    "",
    " ON CONFLICT DO NOTHING",
    " ON CONFLICT DO NOTHING",
    "",
    ""
};

ArrayList g_rows[T_COUNT];    // VALUES tuples, each without its leading "((SELECT id FROM r), "
ArrayList g_stmts;            // whole round-scoped statements (each may use r), run after the tuples
ArrayList g_plainStmts;       // statements needing no round (sessions, names), run first
StringMap g_flushPlayers;     // steam ids referenced by buffered rows
StringMap g_flushWeapons;     // weapon names referenced by buffered rows
StringMap g_flushBotClasses;  // bot class templates referenced by buffered kills
StringMap g_flushItems;       // theater item names referenced by buffered loadouts
int       g_bufferedRows;

// ---------------------------------------------------------------------------------------------------
// Database and timeline state
// ---------------------------------------------------------------------------------------------------

Database g_db;
Database g_adminDb;           // punitive-persistence, for player_connections
ArrayList g_pending;          // flushes made while g_db is lost: [queries, attempt], oldest first
int       g_pendingStmts;     // statements in g_pending
int       g_pendingDropped;   // flushes dropped from g_pending since the connection was lost
bool      g_reconnecting;     // a connect to insurgency-stats is under way or scheduled
int       g_dbGen;            // bumped at each connect; a query's callback says which connection it ran on
ArrayList g_adminPending;     // player_connections inserts made while g_adminDb is lost
bool      g_adminReconnecting;
int       g_adminGen;
bool     g_ready;             // connected and the v2 tables found
bool     g_disabled;          // no v2 tables in this server's schema: record nothing

int   g_bootUnix;             // Unix seconds the engine clock started at
char  g_buildCommit[96] = "unknown";
char  g_buildVersion[96] = "unknown";

bool  g_mapActive;
float g_mapStart;             // engine time
float g_lastMapEnd = -1.0;    // engine time the previous map ended; -1 after a (re)start
float g_loadSeconds = -1.0;
char  g_map[160], g_mode[64], g_theater[160];

int   g_round;                // current round number; 0 = no round yet on this map
float g_roundStart;
bool  g_roundHumans;          // a human was on a team this round, so the round is written at all
bool  g_roundOver;            // round_end fired; no spans until the next round_start
bool  g_resuming;             // late load: waiting for the database to say which map run, round and sessions are open
bool  g_skipMapStart;         // late load: OnMapStart follows OnPluginStart, but this map is already under way
bool  g_closingRound;         // CloseAllAndFlush: the round's last rows (map end, next round, unload)
float g_roundLive;            // engine time play started (round_freeze_end); 0 = not yet
char  g_roundKey[1024];       // stats_round_id(...) for the current round

// Issue #113 tracking (see "Objective zones, captures, bots, votes, frame time" below)
#define MAX_CP 64
#define CACHE_HEALTH_OFFSET 3120   // a weapons cache's health: see Cache_DamagePost
int  g_cacheEventTick = -1;    // the tick the game's object_destroyed last fired
bool g_cacheGone[2049];
#define PFLAG_SPAWNZONE 0x800
// Issue #147: the spawn whose recorded kit a resupply soon after it replaces (see SPAWN_KIT_WINDOW).
float g_spawnEngineTime[MAXPLAYERS + 1];   // the life's spawn, for SPAWN_KIT_WINDOW
char  g_spawnTs[MAXPLAYERS + 1][64];       // its spawned_at literal: with the SteamID, the spawn's key
// The kit last recorded for the life (the spawn kit, then with each logged change): item names, and
// "weapon<KIT_SEP>upgrade" for upgrades. null until the spawn's kit is recorded. Issue #148.
StringMap g_kit[MAXPLAYERS + 1];
#define KIT_SEP "\t"
// The engine's marker for an empty upgrade slot: m_upgradeSlots is an 8-bit SendProp.
#define UPGRADE_NONE 255
bool  g_inResupply[MAXPLAYERS + 1];        // inside CINSPlayer::Resupply: its equips aren't pickups
// A kit check waiting to run (Timer_KitCheck): when the first event of it happened, and its cause.
bool  g_kitCheckPending[MAXPLAYERS + 1];
float g_kitCheckAt[MAXPLAYERS + 1];
int   g_kitCheckCause[MAXPLAYERS + 1];
#define KIT_CAUSE_DROP     1
#define KIT_CAUSE_PICKUP   2
#define KIT_CAUSE_RESUPPLY 3
char  g_hitInflictor[MAXPLAYERS + 1][64];
int   g_hitInflictorTick[MAXPLAYERS + 1];
int   g_hitInflictorRef[MAXPLAYERS + 1] = { INVALID_ENT_REFERENCE, ... };   // the entity, for admin flames

// Issue #121: the deaths admin actions cause (see "Admin actions" below), per target client.
char  g_adminActTs[MAXPLAYERS + 1][64];       // the last action's acted_at, as written
int   g_adminActTick[MAXPLAYERS + 1] = { -1, ... };
int   g_adminFlameRef[MAXPLAYERS + 1] = { INVALID_ENT_REFERENCE, ... };   // a flame an action lit on them
char  g_adminFlameTs[MAXPLAYERS + 1][64];     // that action's acted_at
int   g_flameCreatedTick[2049] = { -1, ... };  // per entity index: the tick an entityflame was made
bool  g_capDone[MAX_CP];          // the objective fell: its capping team dropping is no interruption
int   g_capTeam = -1;             // capping team of the active objective at the last poll
int   g_capPoint = -1;            // the active objective at the last poll
float g_zoneSince[MAXPLAYERS + 1];   // in the active zone since (engine time); 0 = not in it
int   g_zonePoint[MAXPLAYERS + 1];
float g_stuckAnchor[MAXPLAYERS + 1][3];
float g_stuckSince[MAXPLAYERS + 1];  // when the bot was last at least the stuck distance from its anchor
bool  g_stuckOpen[MAXPLAYERS + 1];
int   g_stuckPoint[MAXPLAYERS + 1];
float g_exitSpawned[MAXPLAYERS + 1]; // a bot life being tracked: its spawn time; 0 = none
float g_exitLeft[MAXPLAYERS + 1];
float g_exitEngaged[MAXPLAYERS + 1];
float g_exitSeen[MAXPLAYERS + 1];
char  g_exitClass[MAXPLAYERS + 1][200];
char  g_exitName[MAXPLAYERS + 1][140];
int   g_perfFrames;
float g_perfSum, g_perfMax, g_perfLast;
int   g_perfOver;
int   g_perfBots;
float g_fbLast[MAXPLAYERS + 1];
ConVar g_cvStuckDistance, g_cvStuckSeconds;
// The end-of-map vote being recorded (CMapVoting detours plus the MapVoteStart user message).
bool  g_voteOpen;
float g_voteStarted;
char  g_voteKey[200];             // (SELECT vote_id FROM map_votes WHERE ...) for statements
ArrayList g_voteOptions;          // "map mode" strings of the vote being opened, by index

// Theater capture (issue #87; see "Theater capture" below)
#define THEATER_PIECE 7000      // raw JSON per statement; escaped it stays under STMT_MAX

enum struct KvPair
{
    char key[64];
    char value[256];
    ArrayList block;    // child pairs, or null for a leaf
}

char g_theaterSections[][] = { "explosives", "weapons", "weapon_upgrades", "player_gear", "player_templates" };
// The blocks kept per section, as "|name|name|". Must match theater_doc.py's SECTIONS.
char g_keepBlocks[][] = { "||", "|explosives|ammo_clip|", "|allowed_weapons|excluded_upgrades|", "|weapon_slots|", "|allowed_items|" };
// gg2_theater_items' category per section; -1: none (classes).
int  g_theaterCategory[] = { 2, 0, 1, 3, -1 };

bool      g_theaterItemsReady;  // TheaterItems_OnReady fired for this map
bool      g_theaterCaptured;    // this map's theater has been read (or given up on)
ArrayList g_theaterParts;       // pending set_config statements
char      g_theaterCall[4096];  // pending stats_record_theater call, after the round key; "" = none

char g_json[THEATER_PIECE + 64];
int  g_jsonLen;
ArrayList g_jsonPieces;

// Localised names (see "Localised names" below)
#define LOC_TOKEN_MAX 1024      // code points kept of one quoted string in a localisation file
#define LOC_TEXT_MAX  200       // code points of text recorded per token (item names are short)
#define LOC_ESC_MAX   (LOC_TEXT_MAX * 9 + 8)   // that text as the body of a U&'' literal

StringMap g_locWanted;          // print_name tokens of the theater being read: lower case, no '#'
StringMap g_locText;            // token -> its text, as the body of a U&'' literal
ArrayList g_locFiles;           // localisation files to read, in order (later ones win)
StringMap g_locFileSeen;        // lower-case paths already in g_locFiles
ArrayList g_locQueries;         // pending localised_names upserts, sent in their own transaction

File g_locFile;                 // the file being read, through the engine's file system
bool g_locUtf16;
int  g_locBuf[4096];            // bytes read ahead
int  g_locBufLen;
int  g_locBufPos;
int  g_locUnitBack = -1;        // a code unit read ahead (an unpaired surrogate's successor)
int  g_locCharBack = -1;        // a code point read ahead (the end of a bare word)
int  g_tok[LOC_TOKEN_MAX];      // the current token's code points
int  g_tokLen;

// Map floor plan (see "Map floor plan" below)
#define NAV_MAGIC           0xFEEDFACE
#define NAV_AREAS_PER_TICK  800         // areas read per timer tick while uploading a new nav

bool      g_haveMaps;           // stats_13_maps.sql is applied: map versions and layouts are recorded
bool      g_navStarted;         // this map's nav was looked at (or given up on)
bool      g_navKnown;           // its fingerprint is in map_nav_files, so map runs can be linked to it
int       g_navSerial;          // bumped at each map change, so a late callback is ignored
int       g_navGen;             // g_dbGen the nav's query in flight was sent on
int       g_navSize, g_navBspSize, g_navAreaCount, g_navVersion, g_navSubversion, g_bspSize;
int       g_navAreasRead;
int       g_navHideSize;        // bytes per hiding spot the areas are being read with: 17 or 19
bool      g_navHideRetried;     // the other size was tried after the first failed
int       g_navAreasStart;      // file position of the first area, to read again from
File      g_navFile;
ArrayList g_navStmts;           // upload statements, filled as the areas are read
char      g_navStmt[STMT_MAX + 1];
char      g_navTupleHead[400];  // the fingerprint columns every staging row starts with

// Objective layouts (see "Objective layouts" below)
#define LAYOUT_MAX_POINTS 32
#define LAYOUT_MAX_ZONES  64
#define LAYOUT_RETRY      2.0   // seconds between map-load reads, until the objectives' entities exist
#define LAYOUT_TRIES      15

bool  g_layoutStarted;          // this map's layout read was started (or given up on)
int   g_layoutSerial;           // bumped at each map change, so a late timer or callback is ignored
int   g_layoutTries;
int   g_layoutId;               // objective_layouts id once recorded; 0 = none yet
int   g_layoutCount;            // objectives, by control point index 0..count-1
bool  g_layoutSeen[LAYOUT_MAX_POINTS];
bool  g_layoutCache[LAYOUT_MAX_POINTS];
bool  g_layoutHasZone[LAYOUT_MAX_POINTS];
float g_layoutPos[LAYOUT_MAX_POINTS][3];
float g_layoutZone[LAYOUT_MAX_POINTS][6];
char  g_layoutName[LAYOUT_MAX_POINTS][64];
int   g_layoutZoneCount;
int   g_layoutZoneCp[LAYOUT_MAX_ZONES];
int   g_layoutZoneTeam[LAYOUT_MAX_ZONES];
float g_layoutZoneBox[LAYOUT_MAX_ZONES][6];

// counterattack in progress
bool  g_counterActive;
float g_counterStart;
int   g_counterPoint;
bool  g_counterFinale;

// MVP lookup, as gg2_discord does it
Handle  g_hFindTopPlayers;
Address g_pGameStats = Address_Null;

// ---------------------------------------------------------------------------------------------------
// Per-client state
// ---------------------------------------------------------------------------------------------------

char  g_sid[MAXPLAYERS + 1][24];    // SteamID64; empty for bots and unauthenticated

// The open span: a stretch on one team and class
bool  g_spanOpen[MAXPLAYERS + 1];
float g_spanStart[MAXPLAYERS + 1];
int   g_spanTeam[MAXPLAYERS + 1];
int   g_spanSquad[MAXPLAYERS + 1];
int   g_spanSlot[MAXPLAYERS + 1];
char  g_spanClass[MAXPLAYERS + 1][64];

// Round counters (player_rounds), since the last flush
int   g_suppressions[MAXPLAYERS + 1];
int   g_timesSuppressed[MAXPLAYERS + 1];
int   g_enemiesFlashed[MAXPLAYERS + 1];
int   g_teammatesFlashed[MAXPLAYERS + 1];
// The health the killing blow took, from its player_hurt, for the kill row that player_death writes
// next in the same tick.
int   g_killDamage[MAXPLAYERS + 1];
int   g_killDamageTick[MAXPLAYERS + 1] = { -1, ... };
// Health just before the latest hit, and the tick it was read in. On a killing blow player_hurt's
// dmg_health is the whole uncapped damage (561050 for one rifle headshot on test), so damage is
// counted as health lost instead: the before value comes from OnTakeDamage, which runs in the same
// tick just before the game applies the hit and fires player_hurt.
int   g_healthBefore[MAXPLAYERS + 1];
int   g_healthBeforeTick[MAXPLAYERS + 1] = { -1, ... };
// What the game's round stats held at the last flush (they are cumulative within a round)
int   g_lastScore[MAXPLAYERS + 1];
int   g_lastCaptureTicks[MAXPLAYERS + 1];
int   g_lastResets[MAXPLAYERS + 1];

// Weapon counters (player_round_weapons): name -> int[W_COUNT]
enum
{
    W_SHOTS = 0,
    W_HIT_ENEMY,
    W_HIT_FRIENDLY,
    W_RELOADS,
    W_DEPLOYS,
    W_MS_DRAWN,
    W_COUNT
};
StringMap g_weapons[MAXPLAYERS + 1];

// Shot/hit attribution (as gg2_mstats2): player_hurt for a round fires in the same tick as, and
// before, that round's weapon_fire.
int   g_hitTick[MAXPLAYERS + 1] = { -1, ... };
bool  g_hitEnemy[MAXPLAYERS + 1];
bool  g_hitFriendly[MAXPLAYERS + 1];

// The last hit each victim took, for the kill's hitgroup
int   g_lastHitgroup[MAXPLAYERS + 1] = { -1, ... };
int   g_lastHitTick[MAXPLAYERS + 1];

int   g_blindTick[MAXPLAYERS + 1];  // tick player_blind fired, matched to the grenade's detonation

// Heals in progress, one per healer
bool  g_healOpen[MAXPLAYERS + 1];
int   g_healPatient[MAXPLAYERS + 1];
float g_healStart[MAXPLAYERS + 1];
float g_healLast[MAXPLAYERS + 1];
float g_healPos[MAXPLAYERS + 1][3];   // where the patient was when the heal started
int   g_healHp[MAXPLAYERS + 1];
bool  g_healFull[MAXPLAYERS + 1];
ArrayList g_healHolds[MAXPLAYERS + 1];    // {start, end, reason} rows
float g_holdStart[MAXPLAYERS + 1] = { -1.0, ... };    // per medic

// Sessions survive map changes (SourceMod re-runs client callbacks at every map), so they are keyed by
// SteamID: steam id -> engine time connected.
StringMap g_sessionStart;
// steam id -> the name last recorded in this session, without class tags (see StripClassTags).
StringMap g_sessionName;

// ===================================================================================================
// Setup
// ===================================================================================================

public void OnPluginStart()
{
    CreateConVar("gg2_stats2_version", PLUGIN_VERSION, "gg2_stats2 version", FCVAR_NOTIFY | FCVAR_DONTRECORD);

    for (int t = 0; t < T_COUNT; t++)
        g_rows[t] = new ArrayList(ByteCountToCells(1536));   // a kill row with two bot classes is the longest
    g_stmts         = new ArrayList(ByteCountToCells(4096));
    g_plainStmts    = new ArrayList(ByteCountToCells(3072));   // an admin action's log line, quoted, is the longest
    g_flushPlayers  = new StringMap();
    g_flushWeapons  = new StringMap();
    g_flushBotClasses = new StringMap();
    g_flushItems    = new StringMap();
    g_sessionStart  = new StringMap();
    g_sessionName   = new StringMap();
    g_navStmts      = new ArrayList(ByteCountToCells(STMT_MAX + 1));
    ResetTheaterCapture(true);

    // Whole seconds of wall time minus engine uptime; a reload can land a second off, which
    // stats_round_id absorbs.
    g_bootUnix = GetTime() - RoundToFloor(GetEngineTime());
    LoadBuildInfo();
    PrepareGameStats();
    ClassTemplate_Init();

    HookEvent("round_start", Event_RoundStart, EventHookMode_Pre);
    HookEvent("round_freeze_end", Event_RoundFreezeEnd);
    HookEvent("round_end", Event_RoundEnd);
    HookEvent("round_level_advanced", Event_RoundLevelAdvanced);
    HookEvent("game_end", Event_GameEnd);
    HookEvent("player_team", Event_PlayerTeam);
    HookEvent("player_pick_squad", Event_PlayerPickSquad);
    HookEvent("player_spawn", Event_PlayerSpawn);
    HookEvent("player_death", Event_PlayerDeath, EventHookMode_Pre);
    HookEvent("player_hurt", Event_PlayerHurt);
    HookEvent("player_suppressed", Event_PlayerSuppressed);
    HookEvent("player_blind", Event_PlayerBlind);
    HookEvent("player_disconnect", Event_PlayerDisconnect, EventHookMode_Pre);
    HookEvent("player_changename", Event_PlayerChangeName);
    HookEvent("weapon_fire", Event_WeaponFire, EventHookMode_Pre);
    HookEvent("weapon_reload", Event_WeaponReload);
    HookEvent("weapon_deploy", Event_WeaponDeploy);
    HookEvent("time_weapon", Event_TimeWeapon);
    HookEvent("grenade_thrown", Event_GrenadeThrown);
    HookEvent("grenade_detonate", Event_GrenadeDetonate);
    HookEvent("missile_detonate", Event_MissileDetonate);
    HookEvent("controlpoint_captured", Event_ControlPointCaptured);
    HookEvent("controlpoint_neutralized", Event_ControlPointNeutralized);
    HookEvent("object_destroyed", Event_ObjectDestroyed);

    RegServerCmd("sm_stats2_status", Cmd_Status, "Prints gg2_stats2's recording state");
    StartTracking();

    CreateTimer(FLUSH_INTERVAL, Timer_Flush, _, TIMER_REPEAT);
    CreateTimer(1.0, Timer_Second, _, TIMER_REPEAT);

    g_pending      = new ArrayList(2);
    g_adminPending = new ArrayList(ByteCountToCells(256));
    g_reconnecting = true;
    Database.Connect(OnDatabaseConnected, "insurgency-stats");
    g_adminReconnecting = true;
    Database.Connect(OnAdminDatabaseConnected, "punitive-persistence");

    // Late load: pick up the map, the round and whoever is already here. The round number comes from
    // the game. The map and round start times are guesses until ResumeFromDatabase reads the real ones
    // (game time stands still while the server is empty, so the map start can be minutes out), and
    // nothing is written before then: rows recorded meanwhile wait in the buffers.
    // A client in the game is the proof that the map has loaded and with it the gamerules entity, which
    // GameRules_GetProp needs (it is a native error before then, e.g. when SourceMod reloads a changed
    // plugin at a map change; gg2_hostname_rounds measured that looking the entity up does not work).
    // A load mid-map with nobody in the game starts the map afresh at OnMapStart.
    if (GetClientCount(true) > 0)
    {
        g_skipMapStart = true;
        g_resuming     = true;
        // SteamIDs first: StartRound reads each human's round stats so far as the baseline.
        for (int client = 1; client <= MaxClients; client++)
            if (IsClientInGame(client))
                SetClientSid(client);
        StartMap(GetEngineTime() - GetGameTime());
        if (GameRules_GetProp("m_iGameState") >= 3)
            StartRound(false);
        for (int client = 1; client <= MaxClients; client++)
            if (IsHuman(client) && HaveRound() && !g_roundOver && GetClientTeam(client) >= TEAM_SPECTATOR)
                OpenSpan(client, GetClientTeam(client), GetEngineTime());
        // gg2_theater_items read this map's tables before this load, so its forward will not come.
        CreateTimer(2.0, Timer_LateTheater);
    }
    for (int client = 1; client <= MaxClients; client++)
        if (IsClientInGame(client))
            OnClientPutInServer(client);
}

public Action Cmd_Status(int args)
{
    PrintToServer("[STATS2] ready=%d disabled=%d db=%d map_active=%d round=%d round_over=%d live=%d game_state=%d buffered=%d stmts=%d plain=%d",
                  g_ready, g_disabled, g_db != null, g_mapActive, g_round, g_roundOver, IsLive(),
                  GameRules_GetProp("m_iGameState"), g_bufferedRows, g_stmts.Length, g_plainStmts.Length);
    PrintToServer("[STATS2] connection: reconnecting=%d pending=%d flushes (%d statements, %d dropped); admin: db=%d reconnecting=%d pending=%d",
                  g_reconnecting, g_pending.Length, g_pendingStmts, g_pendingDropped, g_adminDb != null, g_adminReconnecting, g_adminPending.Length);
    PrintToServer("[STATS2] round key: %s", g_roundKey);
    PrintToServer("[STATS2] theater: items_ready=%d captured=%d pending=%d pieces=%d file=%s_%s",
                  g_theaterItemsReady, g_theaterCaptured, g_theaterCall[0] != '\0', g_theaterParts.Length, g_theater, g_mode);
    PrintToServer("[STATS2] maps: schema=%d nav_started=%d known=%d reading=%d areas=%d/%d size=%d bsp=%d/%d sub=%d; layout: started=%d tries=%d id=%d objectives=%d zones=%d",
                  g_haveMaps, g_navStarted, g_navKnown, g_navFile != null, g_navAreasRead, g_navAreaCount, g_navSize,
                  g_navBspSize, g_bspSize, g_navSubversion, g_layoutStarted, g_layoutTries, g_layoutId, g_layoutCount, g_layoutZoneCount);
    for (int client = 1; client <= MaxClients; client++)
        if (IsClientInGame(client) && !IsFakeClient(client))
            PrintToServer("[STATS2] client %d: human=%d team=%d", client, IsHuman(client), GetClientTeam(client));
    return Plugin_Handled;
}

// Bots too: damage dealt to them is counted.
public void OnClientPutInServer(int client)
{
    g_healthBeforeTick[client] = -1;
    g_adminActTick[client]     = -1;
    g_adminFlameRef[client]    = INVALID_ENT_REFERENCE;
    SDKHook(client, SDKHook_OnTakeDamage, OnTakeDamage_HealthBefore);
    SDKHook(client, SDKHook_WeaponEquipPost, Hook_KitWeaponEquip);
    SDKHook(client, SDKHook_WeaponDropPost, Hook_KitWeaponDrop);
}

public Action OnTakeDamage_HealthBefore(int victim, int &attacker, int &inflictor, float &damage, int &damagetype)
{
    g_healthBefore[victim]     = GetClientHealth(victim);
    g_healthBeforeTick[victim] = GetGameTickCount();
    NoteInflictor(victim, attacker, inflictor);
    return Plugin_Continue;
}

// The health a player_hurt took away: dmg_health, capped at what the victim had left.
int HealthLost(int victim, Event event)
{
    int dmg = event.GetInt("dmg_health");
    if (g_healthBeforeTick[victim] == GetGameTickCount())
    {
        int lost = g_healthBefore[victim] - event.GetInt("health");
        if (lost >= 0 && lost < dmg) dmg = lost;
    }
    return dmg;
}

public void OnPluginEnd()
{
    CloseAllAndFlush();
}

// Build identity, written into the image by the Dockerfile from the Makefile's build arguments:
//   "Build" { "commit" "<git sha>[-dirty]" "version" "<image tag>" }
void LoadBuildInfo()
{
    char path[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, path, sizeof(path), "configs/gg2_build.cfg");
    KeyValues kv = new KeyValues("Build");
    if (kv.ImportFromFile(path))
    {
        kv.GetString("commit", g_buildCommit, sizeof(g_buildCommit), "unknown");
        kv.GetString("version", g_buildVersion, sizeof(g_buildVersion), "unknown");
    }
    else
    {
        LogMessage("[STATS2] %s missing; recording the build as unknown", path);
    }
    delete kv;
}

void PrepareGameStats()
{
    GameData conf = new GameData("tug2.games");
    if (conf == null)
    {
        LogError("[STATS2] Missing gamedata tug2.games: no MVP, round score or capture ticks");
        return;
    }
    g_pGameStats = conf.GetAddress("INSServerGameStats");
    StartPrepSDKCall(SDKCall_Raw);
    if (PrepSDKCall_SetFromConf(conf, SDKConf_Signature, "CINSServerGameStats::FindTopPlayers"))
    {
        PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Pointer, _, VENCODE_FLAG_COPYBACK);
        PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Pointer, _, VENCODE_FLAG_COPYBACK);
        PrepSDKCall_AddParameter(SDKType_Bool, SDKPass_Plain);
        g_hFindTopPlayers = EndPrepSDKCall();
    }
    delete conf;
    if (g_hFindTopPlayers == null || g_pGameStats == Address_Null)
        LogError("[STATS2] CINSServerGameStats unavailable: no MVP, round score or capture ticks");
}

// ===================================================================================================
// Database
// ===================================================================================================

public void OnDatabaseConnected(Database db, const char[] error, any data)
{
    if (db == null)
    {
        LogError("[STATS2] Could not connect to insurgency-stats: %s; retrying in 30 s", error);
        CreateTimer(30.0, Timer_Reconnect);
        return;
    }
    g_reconnecting = false;
    if (g_db != null)
    {
        delete db;
        return;
    }
    g_db = db;
    g_dbGen++;
    CheckTables();
}

// The error of a query on a connection that is gone: Postgres restarted, failed over, or ended it.
// The first query after a restart sees "server closed the connection unexpectedly" (or the
// "terminating connection due to administrator command" it was sent), every later one "no connection
// to the server".
bool IsConnectionLost(const char[] error)
{
    return StrContains(error, "no connection to the server", false) != -1
        || StrContains(error, "server closed the connection", false) != -1
        || StrContains(error, "terminating connection", false) != -1;
}

// Drops a connection that is gone and connects afresh in RECONNECT_DELAY seconds. Only the current
// connection counts: failures of queries sent before it was replaced arrive later, from the old one.
// That is told by gen (g_dbGen when the query was sent), not by the callback's Database, which
// SourceMod makes afresh for each callback. A callback can also run inside the Query call itself, so a
// caller that resends or restarts on failure relies on this emptying g_db to stop. The handle is let go
// rather than deleted, as gg2_mstats2 does, since queries still queued on it hold it.
void DatabaseLost(int gen, const char[] error)
{
    if (g_db == null || gen != g_dbGen) return;
    LogError("[STATS2] Lost the connection to insurgency-stats (%s); reconnecting in %.0f s", error, RECONNECT_DELAY);
    g_db = null;
    g_pendingDropped = 0;
    ScheduleReconnect(RECONNECT_DELAY);
}

void ScheduleReconnect(float delay)
{
    if (g_reconnecting || g_db != null) return;
    g_reconnecting = true;
    CreateTimer(delay, Timer_Reconnect);
}

// The v2 tables exist once the stats_*.sql migrations have run in this server's schema; stats_round_id
// stands for them all. Without them this server does not record v2 stats. ::int, since FetchInt reads
// a PostgreSQL boolean as 0.
void CheckTables()
{
    g_db.Query(OnTablesChecked, "SELECT (to_regproc('stats_round_id') IS NOT NULL)::int, current_schema(), "
                              ... "(to_regproc('stats_record_layout') IS NOT NULL AND to_regproc('stats_map_nav_finish') IS NOT NULL)::int",
                g_dbGen);
}

public Action Timer_Reconnect(Handle timer)
{
    if (g_db == null)
    {
        g_reconnecting = true;
        Database.Connect(OnDatabaseConnected, "insurgency-stats");
    }
    else
        g_reconnecting = false;
    return Plugin_Stop;
}

public void OnTablesChecked(Database db, DBResultSet results, const char[] error, int gen)
{
    if (results == null || !results.FetchRow())
    {
        LogError("[STATS2] Table check failed: %s", error);
        if (results == null && IsConnectionLost(error))
            DatabaseLost(gen, error);
        return;
    }
    char schema[128];
    results.FetchString(1, schema, sizeof(schema));
    if (results.FetchInt(0) == 0)
    {
        if (!g_disabled)
            LogMessage("[STATS2] No stats v2 tables in schema %s (stats_*.sql not applied): not recording", schema);
        g_disabled = true;
        ClearBuffers();
        ClearPending();
        return;
    }
    g_disabled = false;
    g_haveMaps = results.FetchInt(2) != 0;
    LogMessage("[STATS2] Recording into schema %s%s", schema, g_haveMaps ? "" : " (no stats_13_maps.sql: no floor plans or objective layouts)");
    CloseEarlierBootsSessions();
    SendPending();
    if (g_resuming)
        ResumeFromDatabase();
    else
    {
        g_ready = true;
        StartNavCapture();
        StartLayoutCapture();
    }
}

// Holds a flush until the connection is back. Past MAX_PENDING_STMTS the oldest flushes are dropped:
// an outage long enough to fill it loses its start rather than the server's memory.
void QueuePending(ArrayList queries, int attempt)
{
    int index = g_pending.Push(queries);
    g_pending.Set(index, attempt, 1);
    g_pendingStmts += queries.Length;
    while (g_pendingStmts > MAX_PENDING_STMTS && g_pending.Length > 1)
    {
        ArrayList oldest = g_pending.Get(0);
        g_pendingStmts -= oldest.Length;
        delete oldest;
        g_pending.Erase(0);
        g_pendingDropped++;
    }
}

// Sends the flushes held while disconnected, oldest first (the database runs them in that order).
void SendPending()
{
    if (g_pending.Length == 0) return;
    if (g_pendingDropped > 0)
        LogError("[STATS2] Connection back: sending %d held flushes; %d older ones were dropped (over %d statements held)",
                 g_pending.Length, g_pendingDropped, MAX_PENDING_STMTS);
    else
        LogMessage("[STATS2] Connection back: sending %d held flushes (%d statements)", g_pending.Length, g_pendingStmts);
    ArrayList held = g_pending.Clone();
    g_pending.Clear();
    g_pendingStmts = 0;
    g_pendingDropped = 0;
    for (int i = 0; i < held.Length; i++)
        Execute(held.Get(i), held.Get(i, 1));
    delete held;
}

void ClearPending()
{
    for (int i = 0; i < g_pending.Length; i++)
    {
        ArrayList queries = g_pending.Get(i);
        delete queries;
    }
    g_pending.Clear();
    g_pendingStmts = 0;
}

// A restart or crash ends every session without a player_disconnect, so sessions an earlier boot left
// open are closed at this boot's start (the latest they can have lasted). Once per plugin load.
void CloseEarlierBootsSessions()
{
    static bool done;
    if (done) return;
    done = true;
    char stmt[300];
    Format(stmt, sizeof(stmt),
           "UPDATE sessions SET disconnected_at = to_timestamp(%d), disconnect_reason = 'server restarted' "
         ... "WHERE disconnected_at IS NULL AND connected_at < to_timestamp(%d) - interval '5 seconds'",
           g_bootUnix, g_bootUnix);
    AddPlain(stmt);
}

// Late load, part two: the map run and round this server already wrote, by this boot and map, and the
// sessions still open. Times come back as seconds after the boot, which a float holds to the
// millisecond; a Unix time in a float would be 2 minutes out.
void ResumeFromDatabase()
{
    char map[140], q[1024];
    Quote(g_map, map, sizeof(map));
    Format(q, sizeof(q),
           "SELECT extract(epoch FROM m.booted_at)::bigint, extract(epoch FROM m.started_at - m.booted_at)::float8, "
         ... "extract(epoch FROM r.started_at - m.booted_at)::float8, extract(epoch FROM r.live_at - m.booted_at)::float8, "
         ... "(r.ended_at IS NOT NULL)::int "
         ... "FROM map_runs m LEFT JOIN rounds r ON r.map_run_id = m.map_run_id AND r.round_number = %d "
         ... "WHERE m.booted_at BETWEEN to_timestamp(%d) - interval '5 seconds' AND to_timestamp(%d) + interval '5 seconds' "
         ... "AND m.map_name = %s AND m.game_over_at IS NULL ORDER BY m.started_at DESC LIMIT 1",
           g_round, g_bootUnix, g_bootUnix, map);
    g_db.Query(OnResumeMapRun, q);
}

public void OnResumeMapRun(Database db, DBResultSet results, const char[] error, any data)
{
    if (results == null)
    {
        LogError("[STATS2] Late load: could not read the open map run (%s); recording under a new one", error);
        FinishResume();
        return;
    }
    if (results.FetchRow())
    {
        // The boot as first recorded, so times written from now on line up with the ones before.
        g_bootUnix = results.FetchInt(0);
        g_mapStart = results.FetchFloat(1);
        if (!results.IsFieldNull(2))
        {
            g_roundStart = results.FetchFloat(2);
            if (!results.IsFieldNull(3)) g_roundLive = results.FetchFloat(3);
            if (results.FetchInt(4) != 0) g_roundOver = true;
        }
        if (g_round > 0) BuildRoundKey();
    }
    if (g_db == null)
    {
        // Lost meanwhile (DatabaseLost): sessions start afresh, as if none were open.
        FinishResume();
        return;
    }

    // Oldest first, so a player with more than one open session resumes the latest.
    char q[512];
    Format(q, sizeof(q),
           "SELECT steam_id::text, extract(epoch FROM connected_at - to_timestamp(%d))::float8, "
         ... "(SELECT n.name FROM name_changes n WHERE n.steam_id = s.steam_id AND n.connected_at = s.connected_at ORDER BY n.changed_at DESC LIMIT 1) "
         ... "FROM sessions s WHERE disconnected_at IS NULL AND connected_at >= to_timestamp(%d) - interval '5 seconds' ORDER BY connected_at",
           g_bootUnix, g_bootUnix);
    g_db.Query(OnResumeSessions, q);
}

public void OnResumeSessions(Database db, DBResultSet results, const char[] error, any data)
{
    if (results == null)
        LogError("[STATS2] Late load: could not read open sessions (%s); starting new ones", error);
    else
    {
        char sid[24], name[MAX_NAME_LENGTH];
        while (results.FetchRow())
        {
            results.FetchString(0, sid, sizeof(sid));
            g_sessionStart.SetValue(sid, results.FetchFloat(1));
            if (!results.IsFieldNull(2))
            {
                results.FetchString(2, name, sizeof(name));
                StripClassTags(name, sizeof(name));
                g_sessionName.SetString(sid, name);
            }
        }
    }
    FinishResume();
}

void FinishResume()
{
    g_resuming = false;
    // Loaded with the round already live and no live time recorded: the game went live before this
    // load, at a time nobody saw. This load is the earliest the round is known to be live, so it is
    // written now, before a later load or the round end could only offer a later time.
    if (HaveRound() && !g_roundOver && IsLive() && g_roundLive > 0.0)
    {
        char ts[64], stmt[200];
        Ts(g_roundLive, ts, sizeof(ts));
        Format(stmt, sizeof(stmt), "UPDATE rounds SET live_at = COALESCE(live_at, %s) WHERE round_id = (SELECT id FROM r)", ts);
        AddStmt(stmt);
    }
    // Anyone without an open session gets one, as if they had just joined.
    for (int client = 1; client <= MaxClients; client++)
        if (IsHuman(client))
            StartSessionIfNew(client);
    g_ready = true;
    LogMessage("[STATS2] Late load: resumed round %d", g_round);
    StartNavCapture();
    StartLayoutCapture();
}

public void OnAdminDatabaseConnected(Database db, const char[] error, any data)
{
    if (db == null)
    {
        LogError("[STATS2] Could not connect to punitive-persistence: %s; retrying in 30 s", error);
        CreateTimer(30.0, Timer_AdminReconnect);
        return;
    }
    g_adminReconnecting = false;
    if (g_adminDb != null)
    {
        delete db;
        return;
    }
    g_adminDb = db;
    g_adminGen++;
    char q[256];
    ArrayList held = g_adminPending.Clone();
    g_adminPending.Clear();
    for (int i = 0; i < held.Length; i++)
    {
        held.GetString(i, q, sizeof(q));
        SendAdminQuery(q, 0);
    }
    delete held;
}

public Action Timer_AdminReconnect(Handle timer)
{
    if (g_adminDb == null)
    {
        g_adminReconnecting = true;
        Database.Connect(OnAdminDatabaseConnected, "punitive-persistence");
    }
    else
        g_adminReconnecting = false;
    return Plugin_Stop;
}

// An IP history insert; held while the connection is lost, like a flush.
void SendAdminQuery(const char[] q, int attempt)
{
    if (g_adminDb == null)
    {
        if (g_adminPending.Length >= ADMIN_PENDING_MAX) g_adminPending.Erase(0);
        g_adminPending.PushString(q);
        return;
    }
    DataPack pack = new DataPack();
    pack.WriteCell(attempt);
    pack.WriteCell(g_adminGen);
    pack.WriteString(q);
    g_adminDb.Query(OnAdminQuery, q, pack);
}

void ClearBuffers()
{
    for (int t = 0; t < T_COUNT; t++)
        g_rows[t].Clear();
    g_stmts.Clear();
    g_plainStmts.Clear();
    g_flushPlayers.Clear();
    g_flushWeapons.Clear();
    g_flushBotClasses.Clear();
    g_flushItems.Clear();
    g_bufferedRows = 0;
}

// ===================================================================================================
// SQL formatting helpers
// ===================================================================================================

// A string literal: single quotes doubled (standard_conforming_strings is on).
void Quote(const char[] value, char[] out, int maxlen)
{
    int j = 0;
    if (j < maxlen - 1) out[j++] = '\'';
    for (int i = 0; value[i] != '\0' && j < maxlen - 3; i++)
    {
        if (value[i] == '\'') out[j++] = '\'';
        out[j++] = value[i];
    }
    out[j++] = '\'';
    out[j]   = '\0';
}

// A literal or NULL when empty.
void QuoteOrNull(const char[] value, char[] out, int maxlen)
{
    if (value[0] == '\0')
        strcopy(out, maxlen, "NULL");
    else
        Quote(value, out, maxlen);
}

// An instant from engine time.
void Ts(float engineTime, char[] out, int maxlen)
{
    Format(out, maxlen, "to_timestamp(%d+%.3f)", g_bootUnix, engineTime);
}

void TeamName(int team, char[] out, int maxlen)
{
    switch (team)
    {
        case TEAM_SPECTATOR: strcopy(out, maxlen, "'spectator'");
        case TEAM_SECURITY: strcopy(out, maxlen, "'security'");
        case TEAM_INSURGENT: strcopy(out, maxlen, "'insurgents'");
        default: strcopy(out, maxlen, "NULL");
    }
}

void StripWeaponPrefix(const char[] weapon, char[] out, int maxlen)
{
    if (StrContains(weapon, "weapon_", false) == 0)
        strcopy(out, maxlen, weapon[7]);
    else
        strcopy(out, maxlen, weapon);
}

bool IsHuman(int client)
{
    return client >= 1 && client <= MaxClients && IsClientInGame(client) && !IsFakeClient(client)
        && g_sid[client][0] != '\0';
}

bool IsLive()
{
    return GameRules_GetProp("m_iGameState") == GAME_STATE_RUNNING;
}

void NotePlayer(const char[] sid)
{
    if (sid[0] != '\0') g_flushPlayers.SetValue(sid, true);
}

void NoteWeapon(const char[] weapon)
{
    if (weapon[0] != '\0') g_flushWeapons.SetValue(weapon, true);
}

// Rebuilds g_roundKey from the current map and round.
void BuildRoundKey()
{
    char commit[200], version[200], map[330], mode[140], theater[330], load[32], boot[64], mapTs[64], roundTs[64];
    Quote(g_buildCommit, commit, sizeof(commit));
    Quote(g_buildVersion, version, sizeof(version));
    Quote(g_map, map, sizeof(map));
    Quote(g_mode, mode, sizeof(mode));
    QuoteOrNull(g_theater, theater, sizeof(theater));
    if (g_loadSeconds >= 0.0)
        Format(load, sizeof(load), "%.3f", g_loadSeconds);
    else
        strcopy(load, sizeof(load), "NULL");
    Format(boot, sizeof(boot), "to_timestamp(%d)", g_bootUnix);
    Ts(g_mapStart, mapTs, sizeof(mapTs));
    Ts(g_roundStart, roundTs, sizeof(roundTs));
    Format(g_roundKey, sizeof(g_roundKey), "stats_round_id(%s, %s, %s, %s, %s, %s, %s, %s, %d::smallint, %s)",
           boot, commit, version, mapTs, map, mode, theater, load, g_round, roundTs);
}

bool HaveRound()
{
    return g_mapActive && g_round > 0;
}

void AddRow(int table, const char[] tuple)
{
    if (g_disabled) return;
    if (g_bufferedRows >= MAX_BUFFERED)
    {
        static int dropped;
        if (dropped++ % 1000 == 0)
            LogError("[STATS2] Buffer full (database unreachable?): dropping rows (%d so far)", dropped);
        return;
    }
    g_rows[table].PushString(tuple);
    g_bufferedRows++;
    if (g_bufferedRows >= FLUSH_ROWS) Flush();
}

void AddPlain(const char[] stmt)
{
    if (g_disabled || g_plainStmts.Length >= MAX_BUFFERED) return;
    g_plainStmts.PushString(stmt);
}

void AddStmt(const char[] stmt)
{
    if (g_disabled || g_bufferedRows >= MAX_BUFFERED) return;
    g_stmts.PushString(stmt);
    g_bufferedRows++;
}

// ===================================================================================================
// Flushing
// ===================================================================================================

public Action Timer_Flush(Handle timer)
{
    EmitAllCounters();
    Flush();
    return Plugin_Continue;
}

// Writes everything buffered in one transaction. Must run before the round key changes.
void Flush()
{
    // Disconnected, it still builds the flush (under the round key of now) and holds it: see Execute.
    if (!g_ready) return;
    SendLocalisedNames();
    if (g_bufferedRows == 0 && g_plainStmts.Length == 0) return;

    bool haveRoundRows = g_stmts.Length > 0;
    for (int t = 0; t < T_COUNT && !haveRoundRows; t++)
        haveRoundRows = g_rows[t].Length > 0;
    if (haveRoundRows && !HaveRound())
    {
        // Rows with no round to hang them on (should not happen: they are only made in a round).
        LogError("[STATS2] Dropping %d rows recorded outside a round", g_bufferedRows);
        ClearBuffers();
        return;
    }

    ArrayList queries = new ArrayList(ByteCountToCells(STMT_MAX + 1));
    char stmt[STMT_MAX + 1];

    // Players and weapons first: everything references them.
    BuildKeyInsert(queries, g_flushPlayers, "INSERT INTO players (steam_id) VALUES ", "", " ON CONFLICT DO NOTHING");
    BuildKeyInsert(queries, g_flushWeapons, "INSERT INTO weapons (weapon_name) VALUES ", "'", " ON CONFLICT DO NOTHING");
    // Small-id lookups: insert only names not there yet, so their identity sequences don't advance
    // on every flush (ON CONFLICT alone would use up a smallint key in weeks).
    BuildKeyInsert(queries, g_flushBotClasses, "INSERT INTO bot_classes (class_template) SELECT n FROM (VALUES ", "'",
                   ") v(n) WHERE NOT EXISTS (SELECT 1 FROM bot_classes b WHERE b.class_template = v.n) ON CONFLICT DO NOTHING");
    BuildKeyInsert(queries, g_flushItems, "INSERT INTO items (item_name) SELECT n FROM (VALUES ", "'",
                   ") v(n) WHERE NOT EXISTS (SELECT 1 FROM items i WHERE i.item_name = v.n) ON CONFLICT DO NOTHING");

    for (int i = 0; i < g_plainStmts.Length; i++)
    {
        g_plainStmts.GetString(i, stmt, sizeof(stmt));
        queries.PushString(stmt);
    }

    if (haveRoundRows)
    {
        // This map's theater, once: its JSON pieces need no round, its call does (after the rows).
        AddTheaterPieces(queries);
        char head[1100];
        Format(head, sizeof(head), "WITH r AS (SELECT %s AS id) ", g_roundKey);
        for (int t = 0; t < T_COUNT; t++)
            BuildTupleInserts(queries, head, t);
        for (int i = 0; i < g_stmts.Length; i++)
        {
            char body[STMT_MAX - 1100];
            g_stmts.GetString(i, body, sizeof(body));
            Format(stmt, sizeof(stmt), "%s%s", head, body);
            queries.PushString(stmt);
        }
        AddTheaterCall(queries, head);
        AddMapStatements(queries, head);
        // A round that is over gets its cached results (re)computed with everything written for it,
        // in the same transaction (stats_03_results.sql). It never fails the flush.
        if (g_roundOver || g_closingRound)
        {
            Format(stmt, sizeof(stmt), "%sSELECT stats_refresh_round((SELECT id FROM r))", head);
            queries.PushString(stmt);
        }
    }

    ClearBuffers();
    Execute(queries, 0);
}

// One multi-row insert (or more, if it would not fit) of the keys in a set.
void BuildKeyInsert(ArrayList queries, StringMap keys, const char[] insert, const char[] quote, const char[] suffix)
{
    if (keys.Size == 0) return;
    StringMapSnapshot snap = keys.Snapshot();
    char stmt[STMT_MAX + 1], key[200], value[420];
    stmt[0] = '\0';
    for (int i = 0; i < snap.Length; i++)
    {
        snap.GetKey(i, key, sizeof(key));
        if (quote[0] != '\0')
        {
            char quoted[410];
            Quote(key, quoted, sizeof(quoted));
            Format(value, sizeof(value), "(%s)", quoted);
        }
        else
        {
            Format(value, sizeof(value), "(%s)", key);
        }
        if (stmt[0] != '\0' && strlen(stmt) + strlen(value) + strlen(suffix) + 2 >= STMT_MAX)
        {
            StrCat(stmt, sizeof(stmt), suffix);
            queries.PushString(stmt);
            stmt[0] = '\0';
        }
        if (stmt[0] == '\0')
            strcopy(stmt, sizeof(stmt), insert);
        else
            StrCat(stmt, sizeof(stmt), ",");
        StrCat(stmt, sizeof(stmt), value);
    }
    delete snap;
    if (stmt[0] != '\0')
    {
        StrCat(stmt, sizeof(stmt), suffix);
        queries.PushString(stmt);
    }
}

void BuildTupleInserts(ArrayList queries, const char[] head, int table)
{
    if (g_rows[table].Length == 0) return;
    char stmt[STMT_MAX + 1], tuple[1536];
    int  base = strlen(head) + strlen(g_tableInsert[table]) + strlen(g_tableSuffix[table]);
    stmt[0]   = '\0';
    for (int i = 0; i < g_rows[table].Length; i++)
    {
        g_rows[table].GetString(i, tuple, sizeof(tuple));
        if (stmt[0] != '\0' && strlen(stmt) + strlen(tuple) + base + 32 >= STMT_MAX)
        {
            StrCat(stmt, sizeof(stmt), g_tableSuffix[table]);
            queries.PushString(stmt);
            stmt[0] = '\0';
        }
        if (stmt[0] == '\0')
            Format(stmt, sizeof(stmt), "%s%s", head, g_tableInsert[table]);
        else
            StrCat(stmt, sizeof(stmt), ",");
        StrCat(stmt, sizeof(stmt), "((SELECT id FROM r),");
        StrCat(stmt, sizeof(stmt), tuple);
        StrCat(stmt, sizeof(stmt), ")");
    }
    if (stmt[0] != '\0')
    {
        StrCat(stmt, sizeof(stmt), g_tableSuffix[table]);
        queries.PushString(stmt);
    }
}

void Execute(ArrayList queries, int attempt)
{
    if (g_db == null)
    {
        QueuePending(queries, attempt);
        ScheduleReconnect(RECONNECT_DELAY);
        return;
    }
    Transaction txn = new Transaction();
    char stmt[STMT_MAX + 1];
    for (int i = 0; i < queries.Length; i++)
    {
        queries.GetString(i, stmt, sizeof(stmt));
        txn.AddQuery(stmt);
    }
    DataPack pack = new DataPack();
    pack.WriteCell(queries);
    pack.WriteCell(attempt);
    pack.WriteCell(g_dbGen);
    g_db.Execute(txn, OnFlushDone, OnFlushFailed, pack);
}

public void OnFlushDone(Database db, DataPack pack, int numQueries, DBResultSet[] results, any[] queryData)
{
    pack.Reset();
    ArrayList queries = pack.ReadCell();
    delete queries;
    delete pack;
}

public void OnFlushFailed(Database db, DataPack pack, int numQueries, const char[] error, int failIndex, any[] queryData)
{
    pack.Reset();
    ArrayList queries = pack.ReadCell();
    int attempt = pack.ReadCell(), gen = pack.ReadCell();
    delete pack;

    // Only a lost connection is worth resending; a constraint or type error never goes away. A connection
    // that is gone is replaced and the flush held until then; anything else that might pass is retried
    // on the same connection.
    if (IsConnectionLost(error) && attempt < RETRY_MAX)
    {
        DatabaseLost(gen, error);
        Execute(queries, attempt + 1);
        return;
    }
    bool connection = StrContains(error, "connection", false) != -1 || StrContains(error, "terminat", false) != -1
                   || StrContains(error, "timeout", false) != -1 || StrContains(error, "could not", false) != -1;
    if (connection && attempt < RETRY_MAX)
    {
        LogError("[STATS2] Flush failed (%s); retry %d of %d in 10 s", error, attempt + 1, RETRY_MAX);
        DataPack retry = new DataPack();
        retry.WriteCell(queries);
        retry.WriteCell(attempt + 1);
        CreateTimer(10.0, Timer_Retry, retry);
        return;
    }

    char stmt[STMT_MAX + 1];
    if (failIndex >= 0 && failIndex < queries.Length)
        queries.GetString(failIndex, stmt, sizeof(stmt));
    LogError("[STATS2] Flush dropped (%s) at query %d of %d: %.900s", error, failIndex + 1, numQueries, stmt);
    delete queries;
}

public Action Timer_Retry(Handle timer, DataPack pack)
{
    pack.Reset();
    ArrayList queries = pack.ReadCell();
    int attempt = pack.ReadCell();
    delete pack;
    Execute(queries, attempt);
    return Plugin_Stop;
}

// ===================================================================================================
// Map and round timeline
// ===================================================================================================

public void OnMapStart()
{
    if (g_skipMapStart)
    {
        g_skipMapStart = false;
        return;
    }
    float now = GetEngineTime();
    g_loadSeconds = g_lastMapEnd >= 0.0 ? now - g_lastMapEnd : -1.0;
    StartMap(now);
    // A first boot can connect before DatabaseMigrator has created the tables, or before a later
    // migration (stats_13_maps.sql) has: main's 0.0.122 rollout checked a second too early and recorded
    // no floor plans until gg2_stats2 was reloaded.
    if ((g_disabled || !g_haveMaps) && g_db != null)
        CheckTables();
    if (g_db == null)
        ScheduleReconnect(0.1);
}

void StartMap(float startedAt)
{
    g_mapActive   = true;
    g_mapStart    = startedAt;
    g_round       = 0;
    g_roundOver   = false;
    g_roundHumans = false;
    g_counterActive = false;
    GetCurrentMap(g_map, sizeof(g_map));
    ConVar cv = FindConVar("mp_gamemode");
    if (cv != null) cv.GetString(g_mode, sizeof(g_mode));
    else strcopy(g_mode, sizeof(g_mode), "unknown");
    cv = FindConVar("mp_theater_override");
    if (cv != null) cv.GetString(g_theater, sizeof(g_theater));
    else g_theater[0] = '\0';
    // gg2_theater_items may have read this map's tables before this ran.
    ResetTheaterCapture(false);
    if (g_theaterItemsReady) CaptureTheater();
    ResetNavCapture();
    StartNavCapture();
    ResetLayoutCapture();
    StartLayoutCapture();
}

public Action Timer_LateTheater(Handle timer)
{
    if (g_mapActive && TheaterItem_Ready())
    {
        g_theaterItemsReady = true;
        CaptureTheater();
    }
    return Plugin_Stop;
}

public void OnMapEnd()
{
    CutShortVote();
    CloseAllAndFlush();
    ResetTheaterCapture(true);
    ResetNavCapture();
    ResetLayoutCapture();
    g_mapActive  = false;
    g_round      = 0;
    g_lastMapEnd = GetEngineTime();
}

// Closes every open span, heal and counterattack, writes all counters, and flushes.
void CloseAllAndFlush()
{
    if (HaveRound())
    {
        float now = GetEngineTime();
        for (int client = 1; client <= MaxClients; client++)
        {
            CloseSpan(client, now);
            CloseHeal(client);
        }
        EndCounterattack(now);
        EmitAllCounters();
        CloseTracking(now);
    }
    g_closingRound = true;
    Flush();
    g_closingRound = false;
}

public Action Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
    // Everything of the previous round goes out under its own key first.
    CloseAllAndFlush();
    StartRound(true);
    return Plugin_Continue;
}

void StartRound(bool fresh)
{
    if (!g_mapActive) StartMap(GetEngineTime() - GetGameTime());
    g_round       = GameRules_GetProp("m_iRoundPlayedCount") + 1;
    g_roundStart  = GetEngineTime();
    g_roundOver   = false;
    g_roundHumans = false;
    g_roundLive   = fresh ? 0.0 : (GameRules_GetProp("m_iGameState") == GAME_STATE_RUNNING ? g_roundStart : 0.0);
    g_counterActive = false;
    BuildRoundKey();

    // The game resets its round stats at round start; a late load keeps what is there.
    for (int client = 1; client <= MaxClients; client++)
    {
        if (fresh)
        {
            g_lastScore[client]        = 0;
            g_lastCaptureTicks[client] = 0;
            g_lastResets[client]       = 0;
        }
        else if (IsHuman(client))
        {
            g_lastScore[client]        = GameStat(client, 20);
            g_lastCaptureTicks[client] = GameStat(client, 12);
            g_lastResets[client]       = GameStat(client, 11);
        }
        if (IsHuman(client))
            OpenSpan(client, GetClientTeam(client), g_roundStart);
    }
}

public void Event_RoundFreezeEnd(Event event, const char[] name, bool dontBroadcast)
{
    if (!HaveRound()) return;
    g_roundLive = GetEngineTime();
    // Nobody playing yet: the round end writes it if someone joins (Event_RoundEnd).
    if (!g_roundHumans) return;
    char ts[64], stmt[256];
    Ts(g_roundLive, ts, sizeof(ts));
    Format(stmt, sizeof(stmt), "UPDATE rounds SET live_at = %s WHERE round_id = (SELECT id FROM r)", ts);
    AddStmt(stmt);
}

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
    ShowRoundScores();
    if (!HaveRound()) return;
    float now = GetEngineTime();

    // The round row is written only if a human was on a team: the round_end the game fires when the
    // server empties is not a played round.
    if (g_roundHumans)
    {
        char ts[64], live[64], winner[24], reason[24], mvp[32], stmt[640];
        Ts(now, ts, sizeof(ts));
        if (g_roundLive > 0.0) Ts(g_roundLive, live, sizeof(live));
        else strcopy(live, sizeof(live), "NULL");
        TeamName(event.GetInt("winner"), winner, sizeof(winner));
        if (event.GetInt("winner") < TEAM_SECURITY) strcopy(winner, sizeof(winner), "NULL");
        switch (event.GetInt("reason"))
        {
            case 0: strcopy(reason, sizeof(reason), "'objective'");
            case 1: strcopy(reason, sizeof(reason), "'elimination'");
            case 2: strcopy(reason, sizeof(reason), "'time_expired'");
            case 3: strcopy(reason, sizeof(reason), "'draw'");
            default: strcopy(reason, sizeof(reason), "NULL");
        }
        int best = FindRoundMvp();
        if (best > 0)
        {
            strcopy(mvp, sizeof(mvp), g_sid[best]);
            NotePlayer(g_sid[best]);
        }
        else
        {
            strcopy(mvp, sizeof(mvp), "NULL");
        }
        Format(stmt, sizeof(stmt),
               "UPDATE rounds SET ended_at = %s, live_at = COALESCE(live_at, %s), winner = %s, end_reason = %s, mvp_steam_id = %s WHERE round_id = (SELECT id FROM r)",
               ts, live, winner, reason, mvp);
        AddStmt(stmt);
    }

    for (int client = 1; client <= MaxClients; client++)
    {
        CloseSpan(client, now);
        CloseHeal(client);
    }
    EndCounterattack(now);
    EmitAllCounters();
    CloseTracking(now);
    g_roundOver = true;
    Flush();
}

// Each player who scored this round sees their total score, as gg2_mstats2 showed it before stats v2.
void ShowRoundScores()
{
    int resource = GetPlayerResourceEntity();
    if (resource == -1) return;
    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client) || IsFakeClient(client) || GameStat(client, 20) <= 0) continue;
        PrintToChat(client, "GG2 // Player: %N Score: %i", client, GetEntProp(resource, Prop_Send, "m_iPlayerScore", _, client));
    }
}

public void Event_RoundLevelAdvanced(Event event, const char[] name, bool dontBroadcast)
{
    if (!HaveRound()) return;
    char ts[64], tuple[128];
    Ts(GetEngineTime(), ts, sizeof(ts));
    Format(tuple, sizeof(tuple), "%d,%s", event.GetInt("level"), ts);
    AddRow(T_LEVELS, tuple);
}

public void Event_GameEnd(Event event, const char[] name, bool dontBroadcast)
{
    if (!HaveRound()) return;
    char ts[64], stmt[256];
    Ts(GetEngineTime(), ts, sizeof(ts));
    Format(stmt, sizeof(stmt),
           "UPDATE map_runs SET game_over_at = %s WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r))",
           ts);
    AddStmt(stmt);
    Flush();
}

// The game's own round MVP on the players' side (see gg2_discord's FindMvp); 0 if a bot or none.
int FindRoundMvp()
{
    if (g_hFindTopPlayers == null || g_pGameStats == Address_Null) return 0;
    int top[2] = { -1, -1 };
    SDKCall(g_hFindTopPlayers, g_pGameStats, top[0], top[1], true);
    int sec = top[0];
    if (!IsHuman(sec) || GetClientTeam(sec) != TEAM_SECURITY || GameStat(sec, 20) <= 0) return 0;
    return sec;
}

// The game's round stat for a player: CINSServerGameStats block at +0x18 + entindex*0x594, round copy
// at +0x118, 4 bytes per stat id (20 Score, 12 ObjectiveCaptureTicks, 11 ObjectivesReset).
int GameStat(int client, int id)
{
    if (g_pGameStats == Address_Null) return 0;
    int offset = 0x18 + client * 0x594 + 0x118 + 4 * id;
    return LoadFromAddress(g_pGameStats + view_as<Address>(offset), NumberType_Int32);
}

public Action Timer_Second(Handle timer)
{
    if (!HaveRound()) return Plugin_Continue;
    float now = GetEngineTime();

    // Heals with no tick for a while, or that reached full health, are over.
    for (int healer = 1; healer <= MaxClients; healer++)
    {
        if (g_healOpen[healer] && (g_healFull[healer] || now - g_healLast[healer] > HEAL_GAP))
            CloseHeal(healer);
    }

    // Counterattacks (checkpoint): the game exposes only whether one is on.
    if (!g_roundOver)
    {
        bool on = view_as<bool>(GameRules_GetProp("m_bCounterAttack"));
        if (on && !g_counterActive)
        {
            g_counterActive = true;
            g_counterStart  = now;
            g_counterPoint  = Ins_ObjectiveResource_GetPropSafe("m_nActivePushPointIndex");
            int numPoints   = Ins_ObjectiveResource_GetPropSafe("m_iNumControlPoints");
            g_counterFinale = numPoints > 0 && g_counterPoint + 1 == numPoints;
            // Written once, when it ends (EndCounterattack): one row, never an upsert of itself.
        }
        else if (!on && g_counterActive)
        {
            EndCounterattack(now);
        }
    }
    return Plugin_Continue;
}

void EndCounterattack(float now)
{
    if (!g_counterActive) return;
    g_counterActive = false;
    char start[64], end[64], tuple[200];
    Ts(g_counterStart, start, sizeof(start));
    Ts(now, end, sizeof(end));
    Format(tuple, sizeof(tuple), "%d,%s,%s,%s", g_counterPoint < 0 ? 0 : g_counterPoint, start, end,
           g_counterFinale ? "true" : "false");
    AddRow(T_COUNTERATTACKS, tuple);
}

// The objective resource's props, read straight from the entity (gg2_insurgency's natives need its
// library loaded; this does not).
int Ins_ObjectiveResource_GetPropSafe(const char[] prop)
{
    int ent = FindEntityByClassname(-1, "ins_objective_resource");
    if (ent == -1 || !HasEntProp(ent, Prop_Send, prop)) return -1;
    return GetEntProp(ent, Prop_Send, prop);
}

// ===================================================================================================
// Players: sessions, names, spans
// ===================================================================================================

public void OnClientPostAdminCheck(int client)
{
    if (!SetClientSid(client)) return;
    // While a late load resumes, FinishResume starts the sessions once it knows which are open.
    if (g_resuming) return;
    // Joined mid-round already on a team: open their span.
    if (StartSessionIfNew(client) && HaveRound() && !g_roundOver && GetClientTeam(client) >= TEAM_SPECTATOR)
        OpenSpan(client, GetClientTeam(client), GetEngineTime());
}

// Clears the client's counters and reads their SteamID64. False for bots and unauthenticated players.
bool SetClientSid(int client)
{
    g_sid[client][0] = '\0';
    ResetClientCounters(client);
    if (IsFakeClient(client)) return false;
    if (!GetClientAuthId(client, AuthId_SteamID64, g_sid[client], sizeof(g_sid[])) || !IsAllDigits(g_sid[client]))
    {
        g_sid[client][0] = '\0';
        return false;
    }
    return true;
}

// A new session unless this SteamID is already in one (a map change re-runs OnClientPostAdminCheck).
// True when it started one.
bool StartSessionIfNew(int client)
{
    float start;
    if (g_sessionStart.GetValue(g_sid[client], start)) return false;
    start = GetEngineTime();
    g_sessionStart.SetValue(g_sid[client], start);

    char ts[64], name[MAX_NAME_LENGTH], qname[2 * MAX_NAME_LENGTH + 3], stmt[512];
    Ts(start, ts, sizeof(ts));
    NotePlayer(g_sid[client]);
    Format(stmt, sizeof(stmt), "INSERT INTO sessions (steam_id, connected_at) VALUES (%s, %s) ON CONFLICT DO NOTHING",
           g_sid[client], ts);
    AddPlain(stmt);
    GetClientName(client, name, sizeof(name));
    StripClassTags(name, sizeof(name));
    g_sessionName.SetString(g_sid[client], name);
    Quote(name, qname, sizeof(qname));
    Format(stmt, sizeof(stmt), "INSERT INTO name_changes (steam_id, connected_at, changed_at, name) VALUES (%s, %s, %s, %s) ON CONFLICT DO NOTHING",
           g_sid[client], ts, ts, qname);
    AddPlain(stmt);

    // IP history goes to the admin database only, keyed like the session.
    char ip[64];
    if (GetClientIP(client, ip, sizeof(ip)))
    {
        char qip[80], q[256];
        Quote(ip, qip, sizeof(qip));
        Format(q, sizeof(q), "INSERT INTO player_connections (steam_id, connected_at, ip) VALUES (%s, %s, %s::inet) ON CONFLICT DO NOTHING",
               g_sid[client], ts, qip);
        SendAdminQuery(q, 0);
    }
    return true;
}

public void OnAdminQuery(Database db, DBResultSet results, const char[] error, DataPack pack)
{
    pack.Reset();
    int attempt = pack.ReadCell(), gen = pack.ReadCell();
    char q[256];
    pack.ReadString(q, sizeof(q));
    delete pack;
    if (results != null) return;
    if (!IsConnectionLost(error) || attempt >= RETRY_MAX)
    {
        LogError("[STATS2] player_connections insert failed: %s", error);
        return;
    }
    // Same as DatabaseLost, for the admin connection.
    if (g_adminDb != null && gen == g_adminGen)
    {
        LogError("[STATS2] Lost the connection to punitive-persistence (%s); reconnecting in %.0f s", error, RECONNECT_DELAY);
        g_adminDb = null;
        if (!g_adminReconnecting)
        {
            g_adminReconnecting = true;
            CreateTimer(RECONNECT_DELAY, Timer_AdminReconnect);
        }
    }
    SendAdminQuery(q, attempt + 1);
}

// The engine keeps a player name to 31 bytes.
#define ENGINE_NAME_BYTES 31

// Removes the class tags bm2_respawn puts in front of a player's name ([ADMIN], [MEDIC], [SGT], [MG],
// in any combination; see its ApplyNicknameTags), so the stats keep the player's own name.
void StripClassTags(char[] name, int maxlen)
{
    static const char tags[][] = { "[ADMIN]", "[MEDIC]", "[SGT]", "[MG]" };
    bool stripped = true;
    while (stripped)
    {
        stripped = false;
        for (int i = 0; i < sizeof(tags); i++)
        {
            int len = strlen(tags[i]);
            if (strncmp(name, tags[i], len) != 0) continue;
            if (name[len] == ' ') len++;
            strcopy(name, maxlen, name[len]);
            stripped = true;
        }
    }
}

bool IsAllDigits(const char[] s)
{
    if (s[0] == '\0') return false;
    for (int i = 0; s[i] != '\0'; i++)
        if (s[i] < '0' || s[i] > '9') return false;
    return true;
}

public void Event_PlayerChangeName(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsHuman(client)) return;
    float start;
    if (!g_sessionStart.GetValue(g_sid[client], start)) return;
    char newname[MAX_NAME_LENGTH], last[MAX_NAME_LENGTH], qname[2 * MAX_NAME_LENGTH + 3], connected[64], now[64], stmt[512];
    event.GetString("newname", newname, sizeof(newname));
    bool nearCap = strlen(newname) >= ENGINE_NAME_BYTES - 3;
    StripClassTags(newname, sizeof(newname));
    if (g_sessionName.GetString(g_sid[client], last, sizeof(last)))
    {
        // bm2_respawn tagging or untagging the name: the player's own name didn't change. A tag can
        // also push the end of a long name past the engine's limit, leaving a cut-off copy of it.
        if (StrEqual(newname, last)) return;
        if (nearCap && newname[0] != '\0' && strncmp(last, newname, strlen(newname)) == 0) return;
    }
    g_sessionName.SetString(g_sid[client], newname);
    Quote(newname, qname, sizeof(qname));
    Ts(start, connected, sizeof(connected));
    Ts(GetEngineTime(), now, sizeof(now));
    Format(stmt, sizeof(stmt), "INSERT INTO name_changes (steam_id, connected_at, changed_at, name) VALUES (%s, %s, %s, %s) ON CONFLICT DO NOTHING",
           g_sid[client], connected, now, qname);
    AddPlain(stmt);
}

// A real disconnect (not a map change).
public Action Event_PlayerDisconnect(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsHuman(client)) return Plugin_Continue;

    float now = GetEngineTime();
    if (HaveRound())
    {
        CloseSpan(client, now);
        CloseHealsOf(client);
        EmitCounters(client);
    }

    float start;
    if (g_sessionStart.GetValue(g_sid[client], start))
    {
        char reason[256], qreason[520], connected[64], ended[64], stmt[1024];
        event.GetString("reason", reason, sizeof(reason));
        QuoteOrNull(reason, qreason, sizeof(qreason));
        Ts(start, connected, sizeof(connected));
        Ts(now, ended, sizeof(ended));
        Format(stmt, sizeof(stmt), "UPDATE sessions SET disconnected_at = %s, disconnect_reason = %s WHERE steam_id = %s AND connected_at = %s",
               ended, qreason, g_sid[client], connected);
        AddPlain(stmt);
        g_sessionStart.Remove(g_sid[client]);
        g_sessionName.Remove(g_sid[client]);
    }
    return Plugin_Continue;
}

public void OnClientDisconnect(int client)
{
    // Map changes come through here too; the disconnect event above has already handled a real one.
    if (HaveRound() && IsHuman(client))
    {
        CloseSpan(client, GetEngineTime());
        CloseHealsOf(client);
        EmitCounters(client);
    }
    ResetClientCounters(client);
    g_sid[client][0] = '\0';
    delete g_kit[client];
    g_inResupply[client]      = false;
    g_kitCheckPending[client] = false;
}

void ResetClientCounters(int client)
{
    g_suppressions[client]     = 0;
    g_timesSuppressed[client]  = 0;
    g_enemiesFlashed[client]   = 0;
    g_teammatesFlashed[client] = 0;
    g_killDamageTick[client]   = -1;
    g_lastScore[client]        = 0;
    g_lastCaptureTicks[client] = 0;
    g_lastResets[client]       = 0;
    g_hitTick[client]          = -1;
    g_lastHitgroup[client]     = -1;
    g_spanOpen[client]         = false;
    g_healOpen[client]         = false;
    g_holdStart[client]        = -1.0;
    delete g_healHolds[client];
    if (g_weapons[client] != null) g_weapons[client].Clear();
}

public void Event_PlayerTeam(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsHuman(client) || !HaveRound() || g_roundOver) return;
    float now = GetEngineTime();
    CloseSpan(client, now);
    int team = event.GetInt("team");
    if (team >= TEAM_SPECTATOR)
        OpenSpan(client, team, now);
}

public void Event_PlayerPickSquad(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsHuman(client) || !HaveRound() || g_roundOver) return;
    char cls[64];
    event.GetString("class_template", cls, sizeof(cls));
    int squad = event.GetInt("squad"), slot = event.GetInt("squad_slot");
    if (g_spanOpen[client] && StrEqual(cls, g_spanClass[client]) && squad == g_spanSquad[client] && slot == g_spanSlot[client])
        return;
    float now = GetEngineTime();
    int   team = GetClientTeam(client);
    CloseSpan(client, now);
    OpenSpanWith(client, team, squad, slot, cls, now);
}

void OpenSpan(int client, int team, float at)
{
    if (team < TEAM_SPECTATOR) return;
    char cls[64];
    int  squad = -1, slot = -1;
    if (team != TEAM_SPECTATOR)
    {
        ClassTemplate_Get(client, cls, sizeof(cls));
        int res = GetPlayerResourceEntity();
        if (res != -1 && HasEntProp(res, Prop_Send, "m_iSquad"))
        {
            squad = GetEntProp(res, Prop_Send, "m_iSquad", _, client);
            slot  = GetEntProp(res, Prop_Send, "m_iSquadSlot", _, client);
        }
    }
    OpenSpanWith(client, team, squad, slot, cls, at);
}

void OpenSpanWith(int client, int team, int squad, int slot, const char[] cls, float at)
{
    g_spanOpen[client]  = true;
    g_spanStart[client] = at;
    g_spanTeam[client]  = team;
    g_spanSquad[client] = squad;
    g_spanSlot[client]  = slot;
    strcopy(g_spanClass[client], sizeof(g_spanClass[]), cls);
    if (team == TEAM_SECURITY || team == TEAM_INSURGENT) g_roundHumans = true;
}

void CloseSpan(int client, float at)
{
    if (!g_spanOpen[client]) return;
    g_spanOpen[client] = false;
    if (!IsHuman(client)) return;
    if (at < g_spanStart[client]) at = g_spanStart[client];    // clamp: never a negative span
    // Spectator time before anyone played is not worth a row on its own.
    if (g_spanTeam[client] == TEAM_SPECTATOR && !g_roundHumans) return;

    char start[64], end[64], team[24], cls[140], squad[16], slot[16], tuple[512];
    Ts(g_spanStart[client], start, sizeof(start));
    Ts(at, end, sizeof(end));
    TeamName(g_spanTeam[client], team, sizeof(team));
    QuoteOrNull(g_spanClass[client], cls, sizeof(cls));
    if (g_spanSquad[client] >= 0) IntToString(g_spanSquad[client], squad, sizeof(squad));
    else strcopy(squad, sizeof(squad), "NULL");
    if (g_spanSlot[client] >= 0) IntToString(g_spanSlot[client], slot, sizeof(slot));
    else strcopy(slot, sizeof(slot), "NULL");
    Format(tuple, sizeof(tuple), "%s,%s,%s,%s,%s,%s,%s", g_sid[client], start, end, team, squad, slot, cls);
    NotePlayer(g_sid[client]);
    AddRow(T_SPANS, tuple);
}

// ===================================================================================================
// Spawns and loadouts
// ===================================================================================================

// A kit handed over this soon after the spawn replaces the spawn's recorded items (issue #147).
// LoadoutSaverSlots applies its loads - the class-pick auto-load, a !loadlo held from death - 1 s
// after the spawn (plus the database fetch for a named one), after the 0.5 s read below, and a
// player in the spawn zone may change kit from the buy menu straight away. Either is the kit the
// life is actually played with. CINSPlayer::Resupply is only reached from inventory_resupply and
// inventory_confirm (never from the spawn itself), so it marks exactly such a change.
#define SPAWN_KIT_WINDOW 10.0

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client >= 1 && client <= MaxClients) delete g_kit[client];
    if (!IsHuman(client) || !HaveRound() || g_roundOver) return;
    if (GetClientTeam(client) < TEAM_SECURITY) return;
    DataPack pack = new DataPack();
    pack.WriteCell(GetClientUserId(client));
    pack.WriteFloat(GetEngineTime());
    // Where the game placed them; the loadout is read a moment later, by when they may have moved.
    float pos[3];
    GetClientAbsOrigin(client, pos);
    pack.WriteFloat(pos[0]);
    pack.WriteFloat(pos[1]);
    pack.WriteFloat(pos[2]);
    // The game hands the loadout out just after the spawn event.
    CreateTimer(0.5, Timer_RecordSpawn, pack, TIMER_FLAG_NO_MAPCHANGE | TIMER_DATA_HNDL_CLOSE);
}

public Action Timer_RecordSpawn(Handle timer, DataPack pack)
{
    pack.Reset();
    int   client  = GetClientOfUserId(pack.ReadCell());
    float spawned = pack.ReadFloat();
    float pos[3];
    pos[0] = pack.ReadFloat();
    pos[1] = pack.ReadFloat();
    pos[2] = pack.ReadFloat();
    if (!IsHuman(client) || !IsPlayerAlive(client) || !HaveRound()) return Plugin_Stop;

    char ts[64], stmt[4096];
    Ts(spawned, ts, sizeof(ts));
    // Continues the "WITH r AS (...)" the flush puts in front.
    Format(stmt, sizeof(stmt),
           ", s AS (INSERT INTO spawns (round_id, steam_id, spawned_at, x, y, z) SELECT id, %s, %s, %.1f, %.1f, %.1f FROM r ON CONFLICT DO NOTHING RETURNING spawn_id) ",
           g_sid[client], ts, pos[0], pos[1], pos[2]);
    g_spawnEngineTime[client] = spawned;
    strcopy(g_spawnTs[client], sizeof(g_spawnTs[]), ts);
    RecordSpawnKit(client, stmt, ts, false);
    return Plugin_Stop;
}

// client's current kit: gear by theater name, weapons by classname, and each weapon's upgrades as
// "weapon<KIT_SEP>upgrade". Duplicates collapse.
StringMap ReadKit(int client)
{
    StringMap kit = new StringMap();
    char item[96], upgrade[96], key[200];
    if (TheaterItem_Ready() && HasEntProp(client, Prop_Send, "m_EquippedGear"))
    {
        int n = GetEntPropArraySize(client, Prop_Send, "m_EquippedGear");
        for (int i = 0; i < n; i++)
        {
            int id = GetEntProp(client, Prop_Send, "m_EquippedGear", 4, i);
            if (id <= 0 || !TheaterItem_Name(TheaterCategory_Gear, id, item, sizeof(item))) continue;
            kit.SetValue(item, true);
        }
    }
    int count = GetEntPropArraySize(client, Prop_Send, "m_hMyWeapons");
    for (int i = 0; i < count; i++)
    {
        int weapon = GetEntPropEnt(client, Prop_Send, "m_hMyWeapons", i);
        if (weapon <= 0 || !IsValidEntity(weapon)) continue;
        GetEntityClassname(weapon, item, sizeof(item));
        if (item[0] == '\0') continue;
        kit.SetValue(item, true);
        if (!TheaterItem_Ready() || !HasEntProp(weapon, Prop_Send, "m_upgradeSlots")) continue;
        int n = GetEntPropArraySize(weapon, Prop_Send, "m_upgradeSlots");
        for (int u = 0; u < n; u++)
        {
            int id = GetEntProp(weapon, Prop_Send, "m_upgradeSlots", 4, u);
            if (id <= 0 || id == UPGRADE_NONE) continue;
            if (!TheaterItem_Name(TheaterCategory_Upgrade, id, upgrade, sizeof(upgrade))) continue;
            Format(key, sizeof(key), "%s%s%s", item, KIT_SEP, upgrade);
            kit.SetValue(key, true);
        }
    }
    return kit;
}

// Whether every key of a is in b.
bool KitWithin(StringMap a, StringMap b)
{
    StringMapSnapshot snap = a.Snapshot();
    char key[200];
    bool dummy, within = true;
    for (int i = 0; i < snap.Length && within; i++)
    {
        snap.GetKey(i, key, sizeof(key));
        within = b.GetValue(key, dummy);
    }
    delete snap;
    return within;
}

// Records client's current kit as the spawn's items, after stmt (which defines s, the spawn's id).
// Does nothing when the kit is the one already recorded for this spawn. With replace, the spawn's
// recorded items, upgrades and kit changes are deleted first, by its key: the spawn row may already be
// in the database. The kit becomes the life's recorded kit, which later changes are logged against.
void RecordSpawnKit(int client, char stmt[4096], const char[] ts, bool replace)
{
    StringMap kit = ReadKit(client);
    if (g_kit[client] != null && kit.Size == g_kit[client].Size && KitWithin(kit, g_kit[client]))
    {
        delete kit;
        return;
    }

    char values[3500], key[200], q[200];
    values[0] = '\0';
    ArrayList upgradeWeapons = new ArrayList(ByteCountToCells(96)), upgrades = new ArrayList(ByteCountToCells(96));
    StringMapSnapshot snap = kit.Snapshot();
    for (int i = 0; i < snap.Length; i++)
    {
        snap.GetKey(i, key, sizeof(key));
        int sep = StrContains(key, KIT_SEP);
        if (sep != -1)
        {
            key[sep] = '\0';
            upgradeWeapons.PushString(key);
            upgrades.PushString(key[sep + 1]);
            continue;
        }
        g_flushItems.SetValue(key, true);
        Quote(key, q, sizeof(q));
        Format(values, sizeof(values), "%s%s(%s)", values, values[0] == '\0' ? "" : ",", q);
    }
    delete snap;
    delete g_kit[client];
    g_kit[client] = kit;

    if (replace)
    {
        // Upgrades first, for their foreign key to the items.
        char del[300];
        char tables[][] = { "kit_changes", "spawn_upgrades", "spawn_items" };
        for (int t = 0; t < sizeof(tables); t++)
        {
            Format(del, sizeof(del), "DELETE FROM %s WHERE spawn_id IN (SELECT spawn_id FROM spawns WHERE steam_id = %s AND spawned_at = %s)",
                   tables[t], g_sid[client], ts);
            AddStmt(del);
        }
    }

    NotePlayer(g_sid[client]);
    if (values[0] != '\0')
    {
        Format(stmt, sizeof(stmt), "%sINSERT INTO spawn_items (spawn_id, item_id) SELECT s.spawn_id, i.item_id FROM s, (VALUES %s) v(item) JOIN items i ON i.item_name = v.item ON CONFLICT DO NOTHING",
               stmt, values);
    }
    else
    {
        StrCat(stmt, sizeof(stmt), "SELECT 1 FROM s");
    }
    AddStmt(stmt);
    AddSpawnUpgrades(g_sid[client], ts, upgradeWeapons, upgrades);
    delete upgradeWeapons;
    delete upgrades;
}

// Kit changes during a life (issue #148). Each resupply, pickup and drop schedules a check a moment
// later (the game finishes handing out or taking away first); the check logs the difference from the
// recorded kit, if any. Events within one check are one change, with the strongest cause.
void QueueKitCheck(int client, int cause)
{
    if (client < 1 || client > MaxClients || g_kit[client] == null) return;
    if (g_kitCheckPending[client])
    {
        if (cause > g_kitCheckCause[client]) g_kitCheckCause[client] = cause;
        return;
    }
    g_kitCheckPending[client] = true;
    g_kitCheckAt[client]      = GetEngineTime();
    g_kitCheckCause[client]   = cause;
    CreateTimer(0.1, Timer_KitCheck, GetClientUserId(client), TIMER_FLAG_NO_MAPCHANGE);
}

public MRESReturn Detour_ResupplyPre(int client, DHookParam p)
{
    if (client >= 1 && client <= MaxClients) g_inResupply[client] = true;
    return MRES_Ignored;
}

// CINSPlayer::Resupply(bool) post. Within SPAWN_KIT_WINDOW of the spawn it replaces the spawn's kit.
public MRESReturn Detour_ResupplyPost(int client, DHookParam p)
{
    if (client < 1 || client > MaxClients) return MRES_Ignored;
    g_inResupply[client] = false;
    QueueKitCheck(client, KIT_CAUSE_RESUPPLY);
    return MRES_Ignored;
}

// Weapons the game hands out or takes away in a resupply are the resupply's, not pickups or drops.
// A death's drops come with the player dead, which the check skips.
public void Hook_KitWeaponEquip(int client, int weapon)
{
    if (!g_inResupply[client]) QueueKitCheck(client, KIT_CAUSE_PICKUP);
}
public void Hook_KitWeaponDrop(int client, int weapon)
{
    if (!g_inResupply[client]) QueueKitCheck(client, KIT_CAUSE_DROP);
}

public Action Timer_KitCheck(Handle timer, int userid)
{
    int client = GetClientOfUserId(userid);
    if (client < 1) return Plugin_Stop;
    g_kitCheckPending[client] = false;
    if (!IsHuman(client) || !IsPlayerAlive(client) || !HaveRound() || g_kit[client] == null) return Plugin_Stop;

    if (g_kitCheckCause[client] == KIT_CAUSE_RESUPPLY && g_kitCheckAt[client] - g_spawnEngineTime[client] <= SPAWN_KIT_WINDOW)
    {
        // All of a replacement or none of it: the deletes must not run without the inserts.
        if (g_disabled || g_bufferedRows + 8 >= MAX_BUFFERED) return Plugin_Stop;
        char stmt[4096];
        Format(stmt, sizeof(stmt), ", s AS (SELECT spawn_id FROM spawns WHERE steam_id = %s AND spawned_at = %s) ",
               g_sid[client], g_spawnTs[client]);
        RecordSpawnKit(client, stmt, g_spawnTs[client], true);
        return Plugin_Stop;
    }
    LogKitChange(client);
    return Plugin_Stop;
}

// Logs the difference between client's kit and the recorded one as kit_changes rows, and makes the
// current kit the recorded one. Nothing when they are the same.
void LogKitChange(int client)
{
    StringMap kit = ReadKit(client);
    ArrayList tuples = new ArrayList(ByteCountToCells(420));
    AddKitDiff(kit, g_kit[client], true, tuples);
    AddKitDiff(g_kit[client], kit, false, tuples);
    if (tuples.Length == 0 || g_disabled || g_bufferedRows + tuples.Length >= MAX_BUFFERED)
    {
        // A change that can't be buffered stays in the next check's difference.
        delete kit;
        delete tuples;
        return;
    }

    char ts[64], cause[16], values[3000], tuple[420], stmt[4000];
    Ts(g_kitCheckAt[client], ts, sizeof(ts));
    strcopy(cause, sizeof(cause), g_kitCheckCause[client] == KIT_CAUSE_RESUPPLY ? "resupply" : g_kitCheckCause[client] == KIT_CAUSE_PICKUP ? "pickup" : "drop");
    values[0] = '\0';
    for (int i = 0; i < tuples.Length; i++)
    {
        tuples.GetString(i, tuple, sizeof(tuple));
        if (values[0] != '\0' && strlen(values) + strlen(tuple) + 2 >= sizeof(values))
        {
            FormatKitChanges(stmt, sizeof(stmt), g_sid[client], g_spawnTs[client], ts, cause, values);
            AddStmt(stmt);
            values[0] = '\0';
        }
        if (values[0] != '\0') StrCat(values, sizeof(values), ",");
        StrCat(values, sizeof(values), tuple);
    }
    FormatKitChanges(stmt, sizeof(stmt), g_sid[client], g_spawnTs[client], ts, cause, values);
    AddStmt(stmt);
    NotePlayer(g_sid[client]);
    delete tuples;
    delete g_kit[client];
    g_kit[client] = kit;
}

// Adds a (item, upgrade, added) VALUES tuple to tuples for each key of a that b lacks.
void AddKitDiff(StringMap a, StringMap b, bool added, ArrayList tuples)
{
    StringMapSnapshot snap = a.Snapshot();
    char key[200], qi[200], qu[200], tuple[420];
    bool dummy;
    for (int i = 0; i < snap.Length; i++)
    {
        snap.GetKey(i, key, sizeof(key));
        if (b.GetValue(key, dummy)) continue;
        int sep = StrContains(key, KIT_SEP);
        if (sep != -1)
        {
            key[sep] = '\0';
            g_flushItems.SetValue(key[sep + 1], true);
            Quote(key[sep + 1], qu, sizeof(qu));
        }
        else
        {
            strcopy(qu, sizeof(qu), "NULL");
        }
        g_flushItems.SetValue(key, true);
        Quote(key, qi, sizeof(qi));
        Format(tuple, sizeof(tuple), "(%s,%s,%s)", qi, qu, added ? "true" : "false");
        tuples.PushString(tuple);
    }
    delete snap;
}

// One statement inserting a life's kit changes; it continues the "WITH r AS (...)" the flush puts in
// front. An upgrade whose name the items table lacks is skipped rather than recorded as the weapon.
void FormatKitChanges(char[] stmt, int maxlen, const char[] sid, const char[] spawnTs, const char[] ts, const char[] cause, const char[] values)
{
    Format(stmt, maxlen,
           "INSERT INTO kit_changes (spawn_id, changed_at, item_id, upgrade_item_id, added, cause) "
         ... "SELECT sp.spawn_id, %s, w.item_id, u.item_id, v.added, '%s' FROM spawns sp, (VALUES %s) v(item, upgrade, added) "
         ... "JOIN items w ON w.item_name = v.item LEFT JOIN items u ON u.item_name = v.upgrade "
         ... "WHERE sp.steam_id = %s AND sp.spawned_at = %s AND (v.upgrade IS NULL) = (u.item_id IS NULL) "
         ... "ON CONFLICT DO NOTHING",
           ts, cause, values, sid, spawnTs);
}

// Queues the spawn's upgrades, found by its key (steam_id, spawned_at) since they run as statements of
// their own after the spawn's. Each statement takes as many pairs as fit its 4 KB buffer slot.
void AddSpawnUpgrades(const char[] sid, const char[] ts, ArrayList weapons, ArrayList upgrades)
{
    if (upgrades.Length == 0) return;
    char values[3000], tuple[420], qw[200], qu[200], stmt[4000], weapon[96], upgrade[96];
    values[0] = '\0';
    for (int i = 0; i < upgrades.Length; i++)
    {
        weapons.GetString(i, weapon, sizeof(weapon));
        upgrades.GetString(i, upgrade, sizeof(upgrade));
        g_flushItems.SetValue(weapon, true);
        g_flushItems.SetValue(upgrade, true);
        Quote(weapon, qw, sizeof(qw));
        Quote(upgrade, qu, sizeof(qu));
        Format(tuple, sizeof(tuple), "(%s,%s)", qw, qu);
        if (values[0] != '\0' && strlen(values) + strlen(tuple) + 2 >= sizeof(values))
        {
            FormatSpawnUpgrades(stmt, sizeof(stmt), sid, ts, values);
            AddStmt(stmt);
            values[0] = '\0';
        }
        if (values[0] != '\0') StrCat(values, sizeof(values), ",");
        StrCat(values, sizeof(values), tuple);
    }
    FormatSpawnUpgrades(stmt, sizeof(stmt), sid, ts, values);
    AddStmt(stmt);
}

// One statement inserting a spawn's (weapon, upgrade) pairs; it continues the "WITH r AS (...)" the
// flush puts in front. Only weapons recorded in the spawn's items count, which the foreign key needs.
void FormatSpawnUpgrades(char[] stmt, int maxlen, const char[] sid, const char[] ts, const char[] values)
{
    Format(stmt, maxlen,
           "INSERT INTO spawn_upgrades (spawn_id, weapon_item_id, upgrade_item_id) "
         ... "SELECT sp.spawn_id, w.item_id, u.item_id FROM spawns sp, (VALUES %s) v(weapon, upgrade) "
         ... "JOIN items w ON w.item_name = v.weapon JOIN items u ON u.item_name = v.upgrade "
         ... "WHERE sp.steam_id = %s AND sp.spawned_at = %s "
         ... "AND EXISTS (SELECT 1 FROM spawn_items si WHERE si.spawn_id = sp.spawn_id AND si.item_id = w.item_id) "
         ... "ON CONFLICT DO NOTHING",
           values, sid, ts);
}

// ===================================================================================================
// Kills and damage
// ===================================================================================================

public Action Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
    // Which admin action, if any, this death comes from; worked out for every death so a stale flame
    // can't outlive its target.
    char adminCause[24], adminTs[64];
    AdminDeathCause(GetClientOfUserId(event.GetInt("userid")), adminCause, adminTs);

    if (!HaveRound()) return Plugin_Continue;
    int victim   = GetClientOfUserId(event.GetInt("userid"));
    int attacker = GetClientOfUserId(event.GetInt("attacker"));
    int assister = GetClientOfUserId(event.GetInt("assister"));
    if (victim < 1 || !IsClientInGame(victim)) return Plugin_Continue;
    bool victimHuman   = IsHuman(victim);
    bool attackerHuman = IsHuman(attacker);
    // Every death is recorded, a bot's with no human on either side too (a slay, a fall, fire, another
    // bot: issue #123), so bot deaths add up. Those rows count for no player: v_kills gives them a kind
    // that no per-player stat reads for them, and the heatmap draws them on their own.
    // A human not yet authenticated has neither a SteamID nor a bot name: no row can name them.
    if (!victimHuman && !IsFakeClient(victim)) return Plugin_Continue;

    char ts[64];
    Ts(GetEngineTime(), ts, sizeof(ts));

    // Victim: team, and SteamID or bot name and class.
    char vsid[24] = "NULL", vbot[140] = "NULL", vteam[24] = "NULL", vcls[200] = "NULL";
    DescribeSide(victim, vsid, vbot, vteam, vcls);

    char asid[24] = "NULL", abot[140] = "NULL", ateam[24] = "NULL", acls[200] = "NULL";
    char ax[16] = "NULL", ay[16] = "NULL", az[16] = "NULL", stance[16] = "NULL", aim[16] = "NULL";
    if (attacker >= 1 && attacker <= MaxClients && IsClientInGame(attacker))
    {
        DescribeSide(attacker, asid, abot, ateam, acls);
        float pos[3];
        GetClientAbsOrigin(attacker, pos);
        FloatToString(pos[0], ax, sizeof(ax));
        FloatToString(pos[1], ay, sizeof(ay));
        FloatToString(pos[2], az, sizeof(az));
        if (attackerHuman)
        {
            AttackerStance(attacker, stance, sizeof(stance));
            AttackerAim(attacker, aim, sizeof(aim));
        }
    }

    char ssid[24] = "NULL", sbot[140] = "NULL", dummyTeam[24], dummyCls[200];
    if (assister >= 1 && assister <= MaxClients && IsClientInGame(assister) && assister != attacker)
        DescribeSide(assister, ssid, sbot, dummyTeam, dummyCls);

    char weapon[64], qweapon[140] = "NULL";
    event.GetString("weapon", weapon, sizeof(weapon));
    if (weapon[0] != '\0' && attacker >= 1)
    {
        char stripped[64];
        StripWeaponPrefix(weapon, stripped, sizeof(stripped));
        NoteWeapon(stripped);
        Quote(stripped, qweapon, sizeof(qweapon));
    }

    char hitgroup[24] = "NULL";
    if (g_lastHitTick[victim] == GetGameTickCount() || g_lastHitTick[victim] == GetGameTickCount() - 1)
        HitgroupName(g_lastHitgroup[victim], hitgroup, sizeof(hitgroup));

    // The killing blow's damage, when this death came from one (not, say, a team change).
    char damage[12] = "NULL";
    if (g_killDamageTick[victim] == GetGameTickCount())
        IntToString(g_killDamage[victim], damage, sizeof(damage));
    g_killDamageTick[victim] = -1;

    char yaw[16];
    VictimYaw(victim, yaw, sizeof(yaw));

    int flags = event.GetInt("deathflags");
    char tuple[1536];
    Format(tuple, sizeof(tuple),
           "%s,%s,%s,%s,%s,%.1f,%.1f,%.1f,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%d,%d,%s,%s,%s,%s",
           ts, vsid, vbot, vteam, vcls,
           event.GetFloat("x"), event.GetFloat("y"), event.GetFloat("z"),
           asid, abot, ateam, acls, ax, ay, az, ssid, sbot, qweapon, hitgroup,
           (flags & 0x10) ? "true" : "false", (flags & 0x04) ? "true" : "false",
           (flags & 0x08) ? "true" : "false", (flags & 0x20) ? "true" : "false",
           (flags & 0x40) ? "true" : "false", (flags & 0x80) ? "true" : "false",
           event.GetInt("damagebits"), event.GetInt("customkill"), stance, aim, damage, yaw);
    AddRow(T_KILLS, tuple);

    if (adminCause[0] != '\0')
    {
        // After the kill row and the action's own statement in the flush, so both are there to join.
        // A bot is matched by its name, as OnLogAction wrote it for the action (#123).
        char stmt[900];
        if (victimHuman)
            Format(stmt, sizeof(stmt),
                   " INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause)"
                 ... " SELECT k.kill_id, a.admin_action_id, '%s' FROM kills k JOIN admin_actions a ON a.target_steam_id = k.victim_steam_id"
                 ... " WHERE k.round_id = (SELECT id FROM r) AND k.victim_steam_id = %s AND k.killed_at = %s AND a.acted_at = %s"
                 ... " ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING",
                   adminCause, g_sid[victim], ts, adminTs);
        else
            Format(stmt, sizeof(stmt),
                   " INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause)"
                 ... " SELECT k.kill_id, a.admin_action_id, '%s' FROM kills k JOIN admin_actions a ON a.target_bot_name = k.victim_bot_name"
                 ... " WHERE k.round_id = (SELECT id FROM r) AND k.victim_bot_name = %s AND k.killed_at = %s AND a.acted_at = %s"
                 ... " ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING",
                   adminCause, vbot, ts, adminTs);
        AddStmt(stmt);
    }
    return Plugin_Continue;
}

// The direction a player faces, in degrees (0 = +x, 90 = +y), from their view angles.
void VictimYaw(int client, char[] out, int maxlen)
{
    float ang[3];
    GetClientEyeAngles(client, ang);
    float yaw = ang[1];
    while (yaw > 180.0) yaw -= 360.0;
    while (yaw < -180.0) yaw += 360.0;
    Format(out, maxlen, "%.1f", yaw);
}

// One side of a kill: a human's SteamID, or a bot's name, team and class.
// A bot's class is written as its bot_classes key, looked up by name in the insert.
void DescribeSide(int client, char sid[24], char bot[140], char team[24], char cls[200])
{
    if (IsHuman(client))
    {
        strcopy(sid, 24, g_sid[client]);
        NotePlayer(g_sid[client]);
        TeamName(GetClientTeam(client), team, 24);
        return;
    }
    if (!IsFakeClient(client)) return;    // an unauthenticated human: leave the side anonymous
    char name[MAX_NAME_LENGTH], c[64];
    GetClientName(client, name, sizeof(name));
    Quote(name, bot, 140);
    TeamName(GetClientTeam(client), team, 24);
    if (ClassTemplate_Get(client, c, sizeof(c)) && c[0] != '\0')
    {
        char q[140];
        Quote(c, q, sizeof(q));
        Format(cls, 200, "(SELECT bot_class_id FROM bot_classes WHERE class_template = %s)", q);
        g_flushBotClasses.SetValue(c, true);
    }
}

// m_iCurrentStance: 0 standing, 1 crouched, 2 prone (CINSPlayerShared).
void AttackerStance(int client, char[] out, int maxlen)
{
    if (!HasEntProp(client, Prop_Send, "m_iCurrentStance")) return;
    switch (GetEntProp(client, Prop_Send, "m_iCurrentStance"))
    {
        case 0: strcopy(out, maxlen, "'standing'");
        case 1: strcopy(out, maxlen, "'crouched'");
        case 2: strcopy(out, maxlen, "'prone'");
    }
}

// m_iPlayerFlags (CINSPlayerShared): 0x1 iron sights, 0x2 bipod, 0x20 focus (read off SetIronsightsState,
// SetBipodState and SetFocusMode in server_srv.so).
void AttackerAim(int client, char[] out, int maxlen)
{
    if (!HasEntProp(client, Prop_Send, "m_iPlayerFlags")) return;
    int flags = GetEntProp(client, Prop_Send, "m_iPlayerFlags");
    if (flags & 0x2) strcopy(out, maxlen, "'bipod'");
    else if (flags & 0x20) strcopy(out, maxlen, "'focus'");
    else if (flags & 0x1) strcopy(out, maxlen, "'sights'");
    else strcopy(out, maxlen, "'hip'");
}

void HitgroupName(int hitgroup, char[] out, int maxlen)
{
    switch (hitgroup)
    {
        case 0: strcopy(out, maxlen, "'generic'");
        case 1: strcopy(out, maxlen, "'head'");
        case 2: strcopy(out, maxlen, "'chest'");
        case 3: strcopy(out, maxlen, "'stomach'");
        case 4: strcopy(out, maxlen, "'left_arm'");
        case 5: strcopy(out, maxlen, "'right_arm'");
        case 6: strcopy(out, maxlen, "'left_leg'");
        case 7: strcopy(out, maxlen, "'right_leg'");
        case 10: strcopy(out, maxlen, "'gear'");
    }
}

public void Event_PlayerHurt(Event event, const char[] name, bool dontBroadcast)
{
    int victim   = GetClientOfUserId(event.GetInt("userid"));
    int attacker = GetClientOfUserId(event.GetInt("attacker"));
    if (victim < 1) return;
    // The game reports the victim's last hit location even for damage that has none: a fall after a
    // bullet hit came through as right_arm. Only bullets and melee land on a body part.
    int hitgroup = (event.GetInt("damagebits") & (DMG_BULLET | DMG_SLASH | DMG_CLUB)) ? event.GetInt("hitgroup") : 0;
    g_lastHitgroup[victim] = hitgroup;
    g_lastHitTick[victim]  = GetGameTickCount();
    if (!HaveRound()) return;

    bool victimHuman   = IsHuman(victim);
    bool attackerHuman = IsHuman(attacker);
    if (!victimHuman && !attackerHuman) return;    // bot vs bot
    // A human not yet authenticated has neither a SteamID nor a bot name: no row can name them.
    if (!victimHuman && !IsFakeClient(victim)) return;
    int dmg    = HealthLost(victim, event);
    int health = event.GetInt("health");

    // The killing blow is the kill row's damage; player_death follows in this tick.
    if (health <= 0)
    {
        g_killDamage[victim]     = dmg;
        g_killDamageTick[victim] = GetGameTickCount();
    }
    else
        AddHitRow(victim, attacker, event, hitgroup, dmg, health);

    // Shot attribution, bullets only: this round's weapon_fire comes next in the same tick.
    if (!attackerHuman || attacker == victim || !IsLive() || !(event.GetInt("damagebits") & DMG_BULLET)) return;
    bool friendly = GetClientTeam(victim) == GetClientTeam(attacker);
    int tick = GetGameTickCount();
    if (g_hitTick[attacker] != tick)
    {
        g_hitTick[attacker]     = tick;
        g_hitEnemy[attacker]    = false;
        g_hitFriendly[attacker] = false;
    }
    if (friendly) g_hitFriendly[attacker] = true;
    else g_hitEnemy[attacker] = true;
}

// One hits row: like a kill row, without the kill-only flags, plus the health left.
void AddHitRow(int victim, int attacker, Event event, int hitgroup, int dmg, int health)
{
    char ts[64];
    Ts(GetEngineTime(), ts, sizeof(ts));

    char vsid[24] = "NULL", vbot[140] = "NULL", vteam[24] = "NULL", vcls[200] = "NULL";
    char vx[16], vy[16], vz[16];
    DescribeSide(victim, vsid, vbot, vteam, vcls);
    float pos[3];
    GetClientAbsOrigin(victim, pos);
    FloatToString(pos[0], vx, sizeof(vx));
    FloatToString(pos[1], vy, sizeof(vy));
    FloatToString(pos[2], vz, sizeof(vz));

    char asid[24] = "NULL", abot[140] = "NULL", ateam[24] = "NULL", acls[200] = "NULL";
    char ax[16] = "NULL", ay[16] = "NULL", az[16] = "NULL", stance[16] = "NULL", aim[16] = "NULL";
    if (attacker >= 1 && attacker <= MaxClients && IsClientInGame(attacker))
    {
        DescribeSide(attacker, asid, abot, ateam, acls);
        GetClientAbsOrigin(attacker, pos);
        FloatToString(pos[0], ax, sizeof(ax));
        FloatToString(pos[1], ay, sizeof(ay));
        FloatToString(pos[2], az, sizeof(az));
        if (IsHuman(attacker))
        {
            AttackerStance(attacker, stance, sizeof(stance));
            AttackerAim(attacker, aim, sizeof(aim));
        }
    }

    char weapon[64], qweapon[140] = "NULL";
    event.GetString("weapon", weapon, sizeof(weapon));
    if (weapon[0] != '\0' && attacker >= 1)
    {
        char stripped[64];
        StripWeaponPrefix(weapon, stripped, sizeof(stripped));
        NoteWeapon(stripped);
        Quote(stripped, qweapon, sizeof(qweapon));
    }
    char group[24] = "NULL";
    HitgroupName(hitgroup, group, sizeof(group));
    char yaw[16];
    VictimYaw(victim, yaw, sizeof(yaw));

    char inflictor[140];
    InflictorOf(victim, inflictor, sizeof(inflictor));
    char tuple[1536];
    Format(tuple, sizeof(tuple), "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%d,%d,%d,%s,%s,%s,%s",
           ts, vsid, vbot, vteam, vcls, vx, vy, vz, asid, abot, ateam, acls, ax, ay, az, qweapon, group,
           dmg, health, event.GetInt("damagebits"), stance, aim, yaw, inflictor);
    AddRow(T_HITS, tuple);
}

void GetWeaponCounts(int client, const char[] weapon, int counts[W_COUNT])
{
    if (g_weapons[client] == null) g_weapons[client] = new StringMap();
    if (!g_weapons[client].GetArray(weapon, counts, W_COUNT))
    {
        for (int i = 0; i < W_COUNT; i++) counts[i] = 0;
    }
}

void AddWeaponCount(int client, const char[] weapon, int index, int amount)
{
    if (weapon[0] == '\0') return;
    int counts[W_COUNT];
    GetWeaponCounts(client, weapon, counts);
    counts[index] += amount;
    g_weapons[client].SetArray(weapon, counts, W_COUNT);
}

bool ActiveWeaponName(int client, char[] name, int maxlen)
{
    char classname[64];
    if (!GetClientWeapon(client, classname, sizeof(classname)) || classname[0] == '\0') return false;
    StripWeaponPrefix(classname, name, maxlen);
    return true;
}

public Action Event_WeaponFire(Event event, const char[] name, bool dontBroadcast)
{
    if (!HaveRound() || !IsLive()) return Plugin_Continue;
    if (event.GetInt("shots", -1) == -1) return Plugin_Continue;    // not a firearm round
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsHuman(client)) return Plugin_Continue;
    char weapon[64];
    if (!ActiveWeaponName(client, weapon, sizeof(weapon))) return Plugin_Continue;

    int counts[W_COUNT];
    GetWeaponCounts(client, weapon, counts);
    counts[W_SHOTS]++;
    if (g_hitTick[client] == GetGameTickCount())
    {
        if (g_hitEnemy[client]) counts[W_HIT_ENEMY]++;
        if (g_hitFriendly[client]) counts[W_HIT_FRIENDLY]++;
    }
    g_hitTick[client] = -1;
    g_weapons[client].SetArray(weapon, counts, W_COUNT);
    return Plugin_Continue;
}

public void Event_GrenadeThrown(Event event, const char[] name, bool dontBroadcast)
{
    if (!HaveRound() || !IsLive()) return;
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsHuman(client)) return;
    char weapon[64];
    if (ActiveWeaponName(client, weapon, sizeof(weapon)))
        AddWeaponCount(client, weapon, W_SHOTS, 1);
}

public void Event_WeaponReload(Event event, const char[] name, bool dontBroadcast)
{
    if (!HaveRound() || !IsLive()) return;
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsHuman(client)) return;
    char weapon[64];
    if (ActiveWeaponName(client, weapon, sizeof(weapon)))
        AddWeaponCount(client, weapon, W_RELOADS, 1);
}

// weapon_deploy and time_weapon carry the weapon's theater id.
bool TheaterWeaponName(int id, char[] out, int maxlen)
{
    char theaterName[96];
    if (!TheaterItem_Ready() || !TheaterItem_Name(TheaterCategory_Weapon, id, theaterName, sizeof(theaterName)))
        return false;
    StripWeaponPrefix(theaterName, out, maxlen);
    return true;
}

public void Event_WeaponDeploy(Event event, const char[] name, bool dontBroadcast)
{
    if (!HaveRound() || !IsLive()) return;
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsHuman(client)) return;
    char weapon[64];
    if (TheaterWeaponName(event.GetInt("weaponid"), weapon, sizeof(weapon)) || ActiveWeaponName(client, weapon, sizeof(weapon)))
        AddWeaponCount(client, weapon, W_DEPLOYS, 1);
}

public void Event_TimeWeapon(Event event, const char[] name, bool dontBroadcast)
{
    if (!HaveRound()) return;
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsHuman(client)) return;
    char weapon[64];
    float seconds = event.GetFloat("seconds");
    if (seconds > 0.0 && TheaterWeaponName(event.GetInt("weapon"), weapon, sizeof(weapon)))
        AddWeaponCount(client, weapon, W_MS_DRAWN, RoundToNearest(seconds * 1000.0));
}

public void Event_PlayerSuppressed(Event event, const char[] name, bool dontBroadcast)
{
    if (!HaveRound() || !IsLive()) return;
    int attacker = GetClientOfUserId(event.GetInt("attacker"));
    int victim   = GetClientOfUserId(event.GetInt("victim"));
    if (attacker == victim) return;
    if (IsHuman(attacker) && (victim < 1 || GetClientTeam(victim) != GetClientTeam(attacker)))
        g_suppressions[attacker]++;
    if (IsHuman(victim))
        g_timesSuppressed[victim]++;
}

// Flashes, matched exactly as gg2_teamflash does: every player_blind a flashbang causes fires in the
// same tick as, and before, its grenade_detonate.
public void Event_PlayerBlind(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client >= 1) g_blindTick[client] = GetGameTickCount();
}

public void Event_GrenadeDetonate(Event event, const char[] name, bool dontBroadcast)
{
    RecordExplosion(event, true);
    int tick     = GetGameTickCount();
    int thrower  = GetClientOfUserId(event.GetInt("userid"));
    bool counted = HaveRound() && IsHuman(thrower);
    int team     = counted ? GetClientTeam(thrower) : 0;
    for (int i = 1; i <= MaxClients; i++)
    {
        if (g_blindTick[i] != tick) continue;
        g_blindTick[i] = 0;
        if (!counted || i == thrower || !IsClientInGame(i)) continue;
        if (GetClientTeam(i) == team) g_teammatesFlashed[thrower]++;
        else g_enemiesFlashed[thrower]++;
    }
}

public void Event_MissileDetonate(Event event, const char[] name, bool dontBroadcast)
{
    RecordExplosion(event, false);
}

// One explosions row: where a grenade, rocket or other explosive went off, and who threw or fired it.
// Smoke grenades are left out (nothing explodes). Only rounds a human plays are written, so a bots-only
// server records nothing.
void RecordExplosion(Event event, bool grenade)
{
    if (!HaveRound() || g_roundOver || !g_roundHumans) return;
    char explosive[64], qexplosive[140] = "NULL";
    explosive[0] = '\0';
    int ent = event.GetInt("entityid");
    if (ent > MaxClients && IsValidEntity(ent))
        GetEntityClassname(ent, explosive, sizeof(explosive));
    if (StrContains(explosive, "smoke", false) != -1) return;
    if (explosive[0] != '\0')
    {
        NoteWeapon(explosive);
        Quote(explosive, qexplosive, sizeof(qexplosive));
    }

    char sid[24] = "NULL", bot[140] = "NULL", team[24] = "NULL", cls[200] = "NULL";
    int thrower = GetClientOfUserId(event.GetInt("userid"));
    if (thrower >= 1 && thrower <= MaxClients && IsClientInGame(thrower) && (IsHuman(thrower) || IsFakeClient(thrower)))
        DescribeSide(thrower, sid, bot, team, cls);

    char ts[64], enemies[12] = "NULL", tuple[600];
    Ts(GetEngineTime(), ts, sizeof(ts));
    if (grenade)
    {
        int n = event.GetInt("effectedEnemies");
        IntToString(n < 0 ? 0 : (n > 32767 ? 32767 : n), enemies, sizeof(enemies));
    }
    Format(tuple, sizeof(tuple), "%s,%s,%s,%s,%s,%.1f,%.1f,%.1f,%s",
           ts, qexplosive, sid, bot, team, event.GetFloat("x"), event.GetFloat("y"), event.GetFloat("z"), enemies);
    AddRow(T_EXPLOSIONS, tuple);
}

// ===================================================================================================
// Objectives
// ===================================================================================================

public void Event_ControlPointCaptured(Event event, const char[] name, bool dontBroadcast)
{
    RecordPointEvent(event, "captured");
}

public void Event_ControlPointNeutralized(Event event, const char[] name, bool dontBroadcast)
{
    RecordPointEvent(event, "neutralized");
}

void RecordPointEvent(Event event, const char[] kind)
{
    if (!HaveRound()) return;
    char cappers[MAXPLAYERS + 1], participants[2048];
    event.GetString("cappers", cappers, sizeof(cappers));
    participants[0] = '\0';
    // cappers is a string of client index bytes; bots in it are skipped, not a reason to stop.
    for (int i = 0; cappers[i] != '\0'; i++)
    {
        int client = cappers[i];
        if (!IsHuman(client)) continue;
        AppendParticipant(participants, sizeof(participants), client, "capper");
    }
    char cpname[64], qname[140], team[24];
    event.GetString("cpname", cpname, sizeof(cpname));
    QuoteOrNull(cpname, qname, sizeof(qname));
    TeamName(event.GetInt("team"), team, sizeof(team));
    RecordObjective(kind, event.GetInt("cp"), qname, team, "NULL", participants, AliveOnTeam(event.GetInt("team")));
    if (StrEqual(kind, "captured")) g_capDone[CpSlot(event.GetInt("cp"))] = true;
}

public void Event_ObjectDestroyed(Event event, const char[] name, bool dontBroadcast)
{
    g_cacheEventTick = GetGameTickCount();
    if (!HaveRound()) return;
    // attacker and assister here are client indices, not userids.
    char participants[512];
    participants[0] = '\0';
    int attacker = event.GetInt("attacker"), assister = event.GetInt("assister");
    if (IsHuman(attacker)) AppendParticipant(participants, sizeof(participants), attacker, "attacker");
    if (IsHuman(assister) && assister != attacker) AppendParticipant(participants, sizeof(participants), assister, "assister");

    char weapon[64], stripped[64], qweapon[140] = "NULL", team[24];
    event.GetString("weapon", weapon, sizeof(weapon));
    if (weapon[0] != '\0')
    {
        StripWeaponPrefix(weapon, stripped, sizeof(stripped));
        NoteWeapon(stripped);
        Quote(stripped, qweapon, sizeof(qweapon));
    }
    // team is the destroyer's: a defender whose own grenade, rocket or fire set the cache off is
    // credited too (the game names whichever player it scores the kill to). attackers_alive is always
    // the attacking side, the team that does not own the cache, whoever destroyed it.
    TeamName(event.GetInt("attackerteam"), team, sizeof(team));
    if (StrEqual(team, "NULL")) strcopy(team, sizeof(team), "'security'");
    int owner = event.GetInt("team");
    int attackers = owner == TEAM_INSURGENT ? TEAM_SECURITY : owner == TEAM_SECURITY ? TEAM_INSURGENT : TEAM_SECURITY;
    RecordObjective("cache_destroyed", event.GetInt("cp"), "NULL", team, qweapon, participants, AliveOnTeam(attackers));
    g_capDone[CpSlot(event.GetInt("cp"))] = true;
}

// A weapons cache destroyed by something nobody is credited with (a suicide bomber's IED, which has no
// thrower) gets no object_destroyed event, so it would go unrecorded. The cache's own damage hook
// catches it: when a hit takes it to 0 and the event did not fire inside that hit, the destruction is
// recorded here, credited to the attacker if a player, else to the owner of what hit it (the bomber).
//
// A cache keeps its health in CBaseObject's own float at this offset (200 when full); its m_iHealth
// stays 0. Found by RE of CBaseObject::OnTakeDamage and confirmed live on test.

public void OnEntityCreated(int entity, const char[] classname)
{
    if (entity >= 0 && entity <= 2048 && StrEqual(classname, "entityflame"))
    {
        g_flameCreatedTick[entity] = GetGameTickCount();
        return;
    }
    if (entity < 0 || entity > 2048 || !StrEqual(classname, "obj_weapon_cache")) return;
    g_cacheGone[entity] = false;
    SDKHook(entity, SDKHook_OnTakeDamagePost, Cache_DamagePost);
}

// The objective a cache belongs to: the control point nearest it (a cache has no property naming its
// objective, and in checkpoint a cache that is not the active one can still be hit).
int CacheObjective(int cache)
{
    int res = FindEntityByClassname(-1, "ins_objective_resource");
    if (res == -1 || !HasEntProp(res, Prop_Send, "m_vCPPositions")) return -1;
    int n = GetEntProp(res, Prop_Send, "m_iNumControlPoints");
    int size = GetEntPropArraySize(res, Prop_Send, "m_vCPPositions");
    if (n > size) n = size;
    float at[3], pos[3];
    GetEntPropVector(cache, Prop_Send, "m_vecOrigin", at);
    int best = -1;
    float bestDist = 0.0;
    for (int cp = 0; cp < n; cp++)
    {
        GetEntPropVector(res, Prop_Send, "m_vCPPositions", pos, cp);
        float d = GetVectorDistance(at, pos, true);
        if (best == -1 || d < bestDist) { best = cp; bestDist = d; }
    }
    return best;
}

public void Cache_DamagePost(int cache, int attacker, int inflictor, float damage, int damagetype, int weapon, const float damageForce[3], const float damagePosition[3])
{
    if (g_cacheGone[cache] || GetEntDataFloat(cache, CACHE_HEALTH_OFFSET) > 0.0) return;
    g_cacheGone[cache] = true;
    if (g_cacheEventTick == GetGameTickCount() || !HaveRound()) return;    // the event recorded it

    int blame = 0;
    if (attacker >= 1 && attacker <= MaxClients && IsClientInGame(attacker)) blame = attacker;
    else if (inflictor > MaxClients && IsValidEntity(inflictor) && HasEntProp(inflictor, Prop_Data, "m_hOwnerEntity"))
    {
        int owner = GetEntPropEnt(inflictor, Prop_Data, "m_hOwnerEntity");
        if (owner >= 1 && owner <= MaxClients && IsClientInGame(owner)) blame = owner;
    }
    char participants[512], cls[64], stripped[64], qweapon[140] = "NULL", team[24] = "'security'";
    participants[0] = '\0';
    cls[0] = '\0';
    if (IsHuman(blame)) AppendParticipant(participants, sizeof(participants), blame, "attacker");
    if (blame > 0) TeamName(GetClientTeam(blame), team, sizeof(team));
    if (StrEqual(team, "NULL")) strcopy(team, sizeof(team), "'security'");
    if (inflictor > MaxClients && IsValidEntity(inflictor) && GetEntityClassname(inflictor, cls, sizeof(cls)))
    {
        StripWeaponPrefix(cls, stripped, sizeof(stripped));
        NoteWeapon(stripped);
        Quote(stripped, qweapon, sizeof(qweapon));
    }
    int cp = CacheObjective(cache);
    int owner = GetEntProp(cache, Prop_Send, "m_iTeamNum");
    int attackers = owner == TEAM_INSURGENT ? TEAM_SECURITY : owner == TEAM_SECURITY ? TEAM_INSURGENT : TEAM_SECURITY;
    LogMessage("[STATS2] Cache at objective %d destroyed with nobody credited by the game (by %N, %s): recorded", cp, blame, cls);
    RecordObjective("cache_destroyed", cp, "NULL", team, qweapon, participants, AliveOnTeam(attackers));
    if (cp >= 0) g_capDone[CpSlot(cp)] = true;
}

void AppendParticipant(char[] list, int maxlen, int client, const char[] role)
{
    NotePlayer(g_sid[client]);
    if (list[0] != '\0') StrCat(list, maxlen, ",");
    Format(list, maxlen, "%s(%s,'%s')", list, g_sid[client], role);
}

void RecordObjective(const char[] kind, int cp, const char[] qname, const char[] team, const char[] qweapon, const char[] participants, int attackersAlive = -1)
{
    char ts[64], stmt[3500], cpv[16], alive[16] = "NULL";
    if (attackersAlive >= 0) IntToString(attackersAlive, alive, sizeof(alive));
    Ts(GetEngineTime(), ts, sizeof(ts));
    if (cp >= 0) IntToString(cp, cpv, sizeof(cpv));
    else strcopy(cpv, sizeof(cpv), "NULL");
    Format(stmt, sizeof(stmt),
           ", e AS (INSERT INTO objective_events (round_id, at, kind, control_point, cp_name, team, weapon_name, attackers_alive) SELECT id, %s, '%s', %s, %s, %s, %s, %s FROM r RETURNING objective_event_id) ",
           ts, kind, cpv, qname, team, qweapon, alive);
    if (participants[0] != '\0')
        Format(stmt, sizeof(stmt), "%sINSERT INTO objective_participants (objective_event_id, steam_id, role) SELECT e.objective_event_id, v.sid, v.role::objective_role FROM e, (VALUES %s) v(sid, role) ON CONFLICT DO NOTHING",
               stmt, participants);
    else
        StrCat(stmt, sizeof(stmt), "SELECT 1 FROM e");
    AddStmt(stmt);
}

// ===================================================================================================
// Revives, heals, fire support, team kill forgives (forwards from other plugins)
// ===================================================================================================

public void Stats_OnRevive(int reviver, int revived, float startedAt, int method, const int[] helpers, int helperCount)
{
    if (!HaveRound() || !IsHuman(reviver) || !IsHuman(revived)) return;
    char start[64], done[64], stmt[2048], m[16], list[1024];
    Ts(startedAt, start, sizeof(start));
    Ts(GetEngineTime(), done, sizeof(done));
    switch (method)
    {
        case STATS_REVIVE_DEFIB: strcopy(m, sizeof(m), "defib");
        case STATS_REVIVE_KNIFE: strcopy(m, sizeof(m), "knife");
        default: strcopy(m, sizeof(m), "healthkit");
    }
    NotePlayer(g_sid[reviver]);
    NotePlayer(g_sid[revived]);
    float pos[3];
    GetClientAbsOrigin(revived, pos);
    Format(stmt, sizeof(stmt),
           ", v AS (INSERT INTO revives (round_id, started_at, revived_at, reviver_steam_id, revived_steam_id, method, x, y, z) SELECT id, %s, %s, %s, %s, '%s', %.1f, %.1f, %.1f FROM r RETURNING revive_id) ",
           start, done, g_sid[reviver], g_sid[revived], m, pos[0], pos[1], pos[2]);
    list[0] = '\0';
    for (int i = 0; i < helperCount; i++)
    {
        if (!IsHuman(helpers[i]) || helpers[i] == reviver) continue;
        NotePlayer(g_sid[helpers[i]]);
        if (list[0] != '\0') StrCat(list, sizeof(list), ",");
        Format(list, sizeof(list), "%s(%s)", list, g_sid[helpers[i]]);
    }
    if (list[0] != '\0')
        Format(stmt, sizeof(stmt), "%sINSERT INTO revive_helpers (revive_id, steam_id) SELECT v.revive_id, h.sid FROM v, (VALUES %s) h(sid) ON CONFLICT DO NOTHING",
               stmt, list);
    else
        StrCat(stmt, sizeof(stmt), "SELECT 1 FROM v");
    AddStmt(stmt);
}

public void Stats_OnHealTick(int healer, int patient, int hpGained, bool reachedMax)
{
    if (!HaveRound() || !IsHuman(healer) || !IsHuman(patient)) return;
    float now = GetEngineTime();
    if (g_healOpen[healer] && (g_healPatient[healer] != patient || g_healFull[healer] || now - g_healLast[healer] > HEAL_GAP))
        CloseHeal(healer);
    if (!g_healOpen[healer])
        OpenHeal(healer, patient, now);
    g_healLast[healer] = now;
    g_healHp[healer] += hpGained;
    if (reachedMax) g_healFull[healer] = true;
}

void OpenHeal(int healer, int patient, float now)
{
    g_healOpen[healer]    = true;
    g_healPatient[healer] = patient;
    g_healStart[healer]   = now;
    g_healLast[healer]    = now;
    g_healHp[healer]      = 0;
    g_healFull[healer]    = false;
    GetClientAbsOrigin(patient, g_healPos[healer]);
    delete g_healHolds[healer];
}

public void Stats_OnHealHold(int medic, int patient, bool started, int reason)
{
    if (!HaveRound() || !IsHuman(medic) || !IsHuman(patient)) return;
    float now = GetEngineTime();
    if (started)
    {
        // The hold engages on the heal's first tick, before the tick forward: open the heal for it.
        if (!g_healOpen[medic] || g_healPatient[medic] != patient)
        {
            CloseHeal(medic);
            OpenHeal(medic, patient, now);
        }
        g_holdStart[medic] = now;
        return;
    }
    if (g_holdStart[medic] < 0.0 || !g_healOpen[medic] || g_healPatient[medic] != patient) return;
    if (g_healHolds[medic] == null) g_healHolds[medic] = new ArrayList(3);
    any row[3];
    row[0] = g_holdStart[medic];
    row[1] = now;
    row[2] = reason;
    g_healHolds[medic].PushArray(row);
    g_holdStart[medic] = -1.0;
}

void CloseHealsOf(int client)
{
    CloseHeal(client);
    for (int healer = 1; healer <= MaxClients; healer++)
        if (g_healOpen[healer] && g_healPatient[healer] == client)
            CloseHeal(healer);
}

void CloseHeal(int healer)
{
    if (!g_healOpen[healer]) return;
    g_healOpen[healer] = false;
    int patient = g_healPatient[healer];
    // A hold still on when the heal ends (round end, disconnect) ends with it.
    if (g_holdStart[healer] >= 0.0)
    {
        if (g_healHolds[healer] == null) g_healHolds[healer] = new ArrayList(3);
        any row[3];
        row[0] = g_holdStart[healer];
        row[1] = g_healLast[healer] > g_holdStart[healer] ? g_healLast[healer] : g_holdStart[healer];
        row[2] = g_roundOver ? STATS_HOLD_ROUND_END : STATS_HOLD_LOST_TARGET;
        g_healHolds[healer].PushArray(row);
        g_holdStart[healer] = -1.0;
    }
    if (!HaveRound() || !IsHuman(healer) || g_sid[patient][0] == '\0' || (g_healHp[healer] <= 0 && g_healHolds[healer] == null))
    {
        delete g_healHolds[healer];
        return;
    }

    char start[64], end[64], stmt[3000];
    Ts(g_healStart[healer], start, sizeof(start));
    Ts(g_healLast[healer], end, sizeof(end));
    NotePlayer(g_sid[healer]);
    NotePlayer(g_sid[patient]);
    Format(stmt, sizeof(stmt),
           ", h AS (INSERT INTO heals (round_id, started_at, ended_at, healer_steam_id, patient_steam_id, hp_healed, to_full, patient_x, patient_y, patient_z) SELECT id, %s, %s, %s, %s, %d, %s, %.1f, %.1f, %.1f FROM r RETURNING heal_id) ",
           start, end, g_sid[healer], g_sid[patient], g_healHp[healer] > 32767 ? 32767 : g_healHp[healer],
           g_healFull[healer] ? "true" : "false", g_healPos[healer][0], g_healPos[healer][1], g_healPos[healer][2]);
    if (g_healHolds[healer] != null && g_healHolds[healer].Length > 0)
    {
        static const char reasons[][] = { "full_health", "keys_released", "lost_target", "death", "disconnect", "round_end", "map_end" };
        char list[2000], hs[64], he[64];
        list[0] = '\0';
        for (int i = 0; i < g_healHolds[healer].Length; i++)
        {
            any row[3];
            g_healHolds[healer].GetArray(i, row);
            float hstart = view_as<float>(row[0]), hend = view_as<float>(row[1]);
            int   reason = row[2];
            if (reason < 0 || reason >= sizeof(reasons)) reason = STATS_HOLD_LOST_TARGET;
            if (hend < hstart) hend = hstart;
            Ts(hstart, hs, sizeof(hs));
            Ts(hend, he, sizeof(he));
            if (list[0] != '\0') StrCat(list, sizeof(list), ",");
            Format(list, sizeof(list), "%s(%s,%s,'%s')", list, hs, he, reasons[reason]);
        }
        Format(stmt, sizeof(stmt), "%sINSERT INTO heal_holds (heal_id, started_at, ended_at, released_by) SELECT h.heal_id, v.s, v.e, v.why::heal_hold_release FROM h, (VALUES %s) v(s, e, why) ON CONFLICT DO NOTHING",
               stmt, list);
    }
    else
    {
        StrCat(stmt, sizeof(stmt), "SELECT 1 FROM h");
    }
    delete g_healHolds[healer];
    AddStmt(stmt);
}

// Calls not yet flushed, so a refund can be folded into its call: {client, engine time, row index}
public void FireSupport_OnCallResult(int client, const char[] supportType, const float target[3], bool hasTarget, const char[] failure)
{
    if (!HaveRound() || !IsHuman(client)) return;
    char ts[64], qtype[140], qfail[140], x[16] = "NULL", y[16] = "NULL", z[16] = "NULL", tuple[512];
    Ts(GetEngineTime(), ts, sizeof(ts));
    char stripped[64];
    StripWeaponPrefix(supportType, stripped, sizeof(stripped));
    Quote(stripped, qtype, sizeof(qtype));
    QuoteOrNull(failure, qfail, sizeof(qfail));
    if (hasTarget)
    {
        FloatToString(target[0], x, sizeof(x));
        FloatToString(target[1], y, sizeof(y));
        FloatToString(target[2], z, sizeof(z));
    }
    NotePlayer(g_sid[client]);
    Format(tuple, sizeof(tuple), "%s,%s,%s,%s,%s,%s,%s,NULL", ts, g_sid[client], qtype, x, y, z, qfail);
    AddRow(T_FIRE, tuple);
}

public void FireSupport_OnRefund(int client)
{
    if (!HaveRound() || !IsHuman(client)) return;
    // Refunds follow their call within a moment; mark the caller's latest call. Run after the call
    // rows go in (round-scoped statements come after the tuple inserts).
    char ts[64], stmt[512];
    Ts(GetEngineTime(), ts, sizeof(ts));
    Format(stmt, sizeof(stmt),
           "UPDATE fire_support_calls SET refunded_at = %s WHERE call_id = (SELECT max(call_id) FROM fire_support_calls WHERE steam_id = %s AND refunded_at IS NULL)",
           ts, g_sid[client]);
    AddStmt(stmt);
}

public void TeamKill_OnForgiven(int victim, int attacker)
{
    if (!HaveRound() || !IsHuman(victim) || !IsHuman(attacker)) return;
    char ts[64], stmt[512];
    Ts(GetEngineTime(), ts, sizeof(ts));
    // The latest kill of this victim by this attacker; it may still be in this flush, so this runs
    // after the kill rows.
    Format(stmt, sizeof(stmt),
           "INSERT INTO team_kill_forgives (kill_id, forgiven_at) SELECT kill_id, %s FROM kills WHERE attacker_steam_id = %s AND victim_steam_id = %s ORDER BY killed_at DESC LIMIT 1 ON CONFLICT DO NOTHING",
           ts, g_sid[attacker], g_sid[victim]);
    AddStmt(stmt);
}

// ===================================================================================================
// Per-round counters
// ===================================================================================================

void EmitAllCounters()
{
    if (!HaveRound()) return;
    for (int client = 1; client <= MaxClients; client++)
        if (IsHuman(client))
            EmitCounters(client);
}

// Writes what this player added since the last flush, as additive upserts.
void EmitCounters(int client)
{
    if (!HaveRound() || !IsHuman(client)) return;

    // The game's round stats are cumulative within the round: write the change.
    int score  = GameStat(client, 20), ticks = GameStat(client, 12), resets = GameStat(client, 11);
    int dScore = score - g_lastScore[client], dTicks = ticks - g_lastCaptureTicks[client], dResets = resets - g_lastResets[client];
    g_lastScore[client]        = score;
    g_lastCaptureTicks[client] = ticks;
    g_lastResets[client]       = resets;
    if (dTicks < 0) dTicks = 0;
    if (dResets < 0) dResets = 0;

    bool hasWeapons = g_weapons[client] != null && g_weapons[client].Size > 0;
    if (dScore == 0 && dTicks == 0 && dResets == 0 && g_suppressions[client] == 0 && g_timesSuppressed[client] == 0
        && g_enemiesFlashed[client] == 0 && g_teammatesFlashed[client] == 0 && !hasWeapons)
        return;

    NotePlayer(g_sid[client]);
    char stmt[2048];
    Format(stmt, sizeof(stmt),
           "INSERT INTO player_rounds AS p (round_id, steam_id, score, capture_ticks, objective_resets, suppressions, times_suppressed, enemies_flashed, teammates_flashed) "
         ... "SELECT id, %s, %d, %d, %d, %d, %d, %d, %d FROM r ON CONFLICT (round_id, steam_id) DO UPDATE SET "
         ... "score = p.score + EXCLUDED.score, capture_ticks = p.capture_ticks + EXCLUDED.capture_ticks, "
         ... "objective_resets = p.objective_resets + EXCLUDED.objective_resets, suppressions = p.suppressions + EXCLUDED.suppressions, "
         ... "times_suppressed = p.times_suppressed + EXCLUDED.times_suppressed, enemies_flashed = p.enemies_flashed + EXCLUDED.enemies_flashed, "
         ... "teammates_flashed = p.teammates_flashed + EXCLUDED.teammates_flashed",
           g_sid[client], dScore, dTicks, dResets, g_suppressions[client], g_timesSuppressed[client],
           g_enemiesFlashed[client], g_teammatesFlashed[client]);
    AddStmt(stmt);

    g_suppressions[client]     = 0;
    g_timesSuppressed[client]  = 0;
    g_enemiesFlashed[client]   = 0;
    g_teammatesFlashed[client] = 0;

    if (!hasWeapons) return;
    // Statements are buffered in 4 KB slots (g_stmts), so the weapons go out in as many as needed.
    char values[2400], row[200], weapon[64], qweapon[140];
    values[0] = '\0';
    StringMapSnapshot snap = g_weapons[client].Snapshot();
    for (int i = 0; i < snap.Length; i++)
    {
        snap.GetKey(i, weapon, sizeof(weapon));
        int c[W_COUNT];
        g_weapons[client].GetArray(weapon, c, W_COUNT);
        NoteWeapon(weapon);
        Quote(weapon, qweapon, sizeof(qweapon));
        Format(row, sizeof(row), "(%s,%d,%d,%d,%d,%d,%d)", qweapon,
               c[W_SHOTS], c[W_HIT_ENEMY], c[W_HIT_FRIENDLY], c[W_RELOADS], c[W_DEPLOYS], RoundToNearest(c[W_MS_DRAWN] / 1000.0));
        if (values[0] != '\0' && strlen(values) + strlen(row) + 2 >= sizeof(values))
        {
            EmitWeaponRows(client, values);
            values[0] = '\0';
        }
        if (values[0] != '\0') StrCat(values, sizeof(values), ",");
        StrCat(values, sizeof(values), row);
    }
    delete snap;
    g_weapons[client].Clear();
    if (values[0] != '\0') EmitWeaponRows(client, values);
}

void EmitWeaponRows(int client, const char[] values)
{
    char stmt[4096];
    Format(stmt, sizeof(stmt),
           "INSERT INTO player_round_weapons AS w (round_id, steam_id, weapon_name, shots, shots_hit_enemy, shots_hit_friendly, reloads, deploys, seconds_drawn) "
         ... "SELECT r.id, %s, v.* FROM r, (VALUES %s) v ON CONFLICT (round_id, steam_id, weapon_name) DO UPDATE SET "
         ... "shots = w.shots + EXCLUDED.shots, shots_hit_enemy = w.shots_hit_enemy + EXCLUDED.shots_hit_enemy, "
         ... "shots_hit_friendly = w.shots_hit_friendly + EXCLUDED.shots_hit_friendly, "
         ... "reloads = w.reloads + EXCLUDED.reloads, deploys = w.deploys + EXCLUDED.deploys, seconds_drawn = w.seconds_drawn + EXCLUDED.seconds_drawn",
           g_sid[client], values);
    AddStmt(stmt);
}

// ===================================================================================================
// Theater capture (issue #87)
// ===================================================================================================
//
// Once per map, the theater the engine loaded is read again from its file and sent to
// stats_record_theater() (stats_11_theaters.sql) with the map run's first flush, together with the
// values of the cvars listed in configs/gg2_stats2_cvars.txt.
//
// The file is scripts/theaters/<mp_theater_override>_<mode>.theater, or <override>.theater when that
// does not exist, the order the engine tries them in. KeyValues.ImportFromFile reads it through the
// engine's file system, so it finds main's workshop copy and merges #base the way the game does.
// "import" is then resolved within each section the way tools/theater-build does: a definition is
// merged over the one it imports, recursively, its own keys winning (MergePairs). Only the keys
// stats_theater_rows reads are kept: every leaf of a definition, and the blocks in g_keepBlocks. A
// conditional block ("?nightmap") and the definitions inside it are recorded, with the condition, when
// the game registered them for the map: it registers the block itself as an item named "?nightmap".
// tools/stats-schema-test/theater_doc.py builds the same document from a file, for the schema tests.
//
// Before anything is sent, the names read are checked against gg2_theater_items, which reads the
// engine's own tables: the same names in each category, or the theater is not recorded for that map
// (the cvars still are). Engine ids come from gg2_theater_items too.
//
// The JSON (~230 KB) is too long for one buffered statement, so it is appended in pieces to the
// transaction-local setting stats.theater, which stats_record_theater() reads. The pieces go into the
// first flush that has round rows, because the call names the map run through the round key, and a
// map run exists only once a round with players in it is written.


public void TheaterItems_OnReady()
{
    g_theaterItemsReady = true;
    if (g_mapActive) CaptureTheater();
}

// Called at the end of StartMap and at map end.
void ResetTheaterCapture(bool mapEnd)
{
    if (g_theaterParts == null) g_theaterParts = new ArrayList(ByteCountToCells(STMT_MAX + 1));
    g_theaterParts.Clear();
    g_theaterCall[0] = '\0';
    g_theaterCaptured = false;
    if (mapEnd) g_theaterItemsReady = false;
}

// Adds the pending theater statements to a flush that has round rows: the pieces after the plain
// statements, the call after the round's own statements.
void AddTheaterPieces(ArrayList queries)
{
    if (g_theaterCall[0] == '\0') return;
    char stmt[STMT_MAX + 1];
    for (int i = 0; i < g_theaterParts.Length; i++)
    {
        g_theaterParts.GetString(i, stmt, sizeof(stmt));
        queries.PushString(stmt);
    }
}

void AddTheaterCall(ArrayList queries, const char[] head)
{
    if (g_theaterCall[0] == '\0') return;
    char stmt[STMT_MAX + 1];
    Format(stmt, sizeof(stmt), "%s%s", head, g_theaterCall);
    queries.PushString(stmt);
    g_theaterParts.Clear();
    g_theaterCall[0] = '\0';
}

void CaptureTheater()
{
    if (g_theaterCaptured || g_disabled) return;
    g_theaterCaptured = true;

    char cvars[1400];
    BuildCvarJson(cvars, sizeof(cvars));

    char path[PLATFORM_MAX_PATH], file[PLATFORM_MAX_PATH + 8];
    strcopy(file, sizeof(file), "NULL");
    if (g_theater[0] == '\0')
    {
        LogMessage("[STATS2] mp_theater_override is empty: recording cvars only");
    }
    else if (!FindTheaterFile(path, sizeof(path)))
    {
        LogError("[STATS2] No theater file for %s (mode %s): recording cvars only", g_theater, g_mode);
    }
    else if (ReadTheater(path))
    {
        Quote(path, file, sizeof(file));
    }

    char qcvars[2900];
    Quote(cvars, qcvars, sizeof(qcvars));
    Format(g_theaterCall, sizeof(g_theaterCall),
           "SELECT stats_record_theater((SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r)), %s, %s::jsonb)",
           file, qcvars);
}

bool FindTheaterFile(char[] path, int maxlen)
{
    Format(path, maxlen, "scripts/theaters/%s_%s.theater", g_theater, g_mode);
    if (FileExists(path, true)) return true;
    Format(path, maxlen, "scripts/theaters/%s.theater", g_theater);
    return FileExists(path, true);
}

// {"cvar": "value", ...} for the cvars in configs/gg2_stats2_cvars.txt that exist.
void BuildCvarJson(char[] out, int maxlen)
{
    strcopy(out, maxlen, "{");
    char path[PLATFORM_MAX_PATH], line[256], value[512], piece[900], qname[300], qvalue[600];
    BuildPath(Path_SM, path, sizeof(path), "configs/gg2_stats2_cvars.txt");
    File f = OpenFile(path, "r");
    if (f == null)
    {
        LogError("[STATS2] %s missing: no cvars recorded", path);
        StrCat(out, maxlen, "}");
        return;
    }
    bool first = true;
    while (f.ReadLine(line, sizeof(line)))
    {
        int comment = StrContains(line, "//");
        if (comment != -1) line[comment] = '\0';
        TrimString(line);
        if (line[0] == '\0') continue;
        ConVar cv = FindConVar(line);
        if (cv == null) continue;
        cv.GetString(value, sizeof(value));
        JsonQuote(line, qname, sizeof(qname));
        JsonQuote(value, qvalue, sizeof(qvalue));
        Format(piece, sizeof(piece), "%s%s:%s", first ? "" : ",", qname, qvalue);
        if (strlen(out) + strlen(piece) + 2 >= maxlen) break;
        StrCat(out, maxlen, piece);
        first = false;
    }
    delete f;
    StrCat(out, maxlen, "}");
}

// A JSON string literal. Bytes outside ASCII become \u00XX (the file read as latin-1, as
// tools/theater-build reads it), so the JSON is plain ASCII and can be split anywhere.
void JsonQuote(const char[] s, char[] out, int maxlen)
{
    int j = 0;
    out[j++] = '"';
    for (int i = 0; s[i] != '\0' && j < maxlen - 8; i++)
    {
        int c = s[i] & 0xFF;
        if (c == '"' || c == '\\')
        {
            out[j++] = '\\';
            out[j++] = c;
        }
        else if (c < 0x20 || c >= 0x7F)
        {
            Format(out[j], maxlen - j, "\\u%04x", c);
            j += 6;
        }
        else
        {
            out[j++] = c;
        }
    }
    out[j++] = '"';
    out[j] = '\0';
}

void JsonAppend(const char[] s)
{
    int n = strlen(s);
    if (g_jsonLen + n >= THEATER_PIECE)
        JsonCut();
    strcopy(g_json[g_jsonLen], sizeof(g_json) - g_jsonLen, s);
    g_jsonLen += n;
}

void JsonCut()
{
    if (g_jsonLen == 0) return;
    g_jsonPieces.PushString(g_json);
    g_json[0] = '\0';
    g_jsonLen = 0;
}

void JsonString(const char[] s)
{
    char q[600];
    JsonQuote(s, q, sizeof(q));
    JsonAppend(q);
}

// Reads the theater, checks it, and queues its JSON. False if it is not to be recorded.
bool ReadTheater(const char[] path)
{
    KeyValues kv = new KeyValues("theater");
    if (!kv.ImportFromFile(path))
    {
        LogError("[STATS2] Could not read %s: recording cvars only", path);
        delete kv;
        return false;
    }

    g_jsonPieces = new ArrayList(ByteCountToCells(THEATER_PIECE + 64));
    g_locWanted = new StringMap();
    g_json[0] = '\0';
    g_jsonLen = 0;
    bool ok = true;
    int counts[sizeof(g_theaterSections)];

    JsonAppend("{");
    for (int s = 0; s < sizeof(g_theaterSections) && ok; s++)
    {
        if (s > 0) JsonAppend(",");
        JsonString(g_theaterSections[s]);
        JsonAppend(":[");
        ok = EmitSection(kv, s, counts[s]);
        JsonAppend("]");
    }
    if (ok)
    {
        JsonAppend(",\"teams\":");
        if (kv.JumpToKey("teams"))
        {
            EmitTree(kv);
            kv.GoBack();
        }
        else
        {
            JsonAppend("[]");
        }
        JsonAppend("}");
        JsonCut();
        FindLocalisationFiles(kv);
    }
    delete kv;

    if (ok)
    {
        char stmt[STMT_MAX + 1], piece[THEATER_PIECE + 64], quoted[2 * THEATER_PIECE + 64];
        for (int i = 0; i < g_jsonPieces.Length; i++)
        {
            g_jsonPieces.GetString(i, piece, sizeof(piece));
            Quote(piece, quoted, sizeof(quoted));
            Format(stmt, sizeof(stmt), "SELECT set_config('stats.theater', COALESCE(current_setting('stats.theater', true), '') || %s, true)", quoted);
            g_theaterParts.PushString(stmt);
        }
        LogMessage("[STATS2] Theater %s read: %d weapons, %d upgrades, %d explosives, %d gear, %d classes (%d statements)",
                   path, counts[1], counts[2], counts[0], counts[3], counts[4], g_jsonPieces.Length);
    }
    delete g_jsonPieces;
    if (ok) RecordLocalisedNames();
    delete g_locWanted;
    delete g_locFiles;
    delete g_locFileSeen;
    return ok;
}

// One section's definitions, import resolved. Checks the names against gg2_theater_items.
bool EmitSection(KeyValues kv, int s, int &count)
{
    count = 0;
    int category = g_theaterCategory[s];
    if (!kv.JumpToKey(g_theaterSections[s]))
    {
        if (category >= 0 && TheaterItem_Count(view_as<TheaterCategory>(category)) > 0)
        {
            LogError("[STATS2] %s: the file has no %s section but the game loaded some: not recording it", g_theater, g_theaterSections[s]);
            return false;
        }
        return true;
    }

    ArrayList names = new ArrayList(ByteCountToCells(64));
    ArrayList own   = new ArrayList();           // each definition's own pairs
    ArrayList done  = new ArrayList();           // its resolved pairs, or null until resolved
    StringMap index = new StringMap();           // lower-case name -> index
    ArrayList conds = new ArrayList(ByteCountToCells(64));   // the "?condition" block it is in, or ""
    char name[64], inner[64];
    if (kv.GotoFirstSubKey(false))
    {
        do
        {
            if (kv.GetDataType(NULL_STRING) != KvData_None) continue;
            kv.GetSectionName(name, sizeof(name));
            if (name[0] != '?')
            {
                AddDefinition(kv, s, name, "", names, own, done, index, conds);
                continue;
            }
            // A conditional block ("?nightmap"). The game registers the block itself as an item of
            // that name (gear 16 "?nightmap" on test, on a day map), and its definitions only when the
            // condition holds. Both are taken as conditional: recorded if gg2_theater_items has them.
            AddDefinition(kv, s, name, name, names, own, done, index, conds);
            if (kv.GotoFirstSubKey(false))
            {
                do
                {
                    if (kv.GetDataType(NULL_STRING) != KvData_None) continue;
                    kv.GetSectionName(inner, sizeof(inner));
                    AddDefinition(kv, s, inner, name, names, own, done, index, conds);
                }
                while (kv.GotoNextKey(false));
                kv.GoBack();
            }
        }
        while (kv.GotoNextKey(false));
        kv.GoBack();
    }
    kv.GoBack();

    bool ok = true;
    bool firstOut = true;
    char value[256], cond[64];
    for (int i = 0; i < names.Length && ok; i++)
    {
        names.GetString(i, name, sizeof(name));
        conds.GetString(i, cond, sizeof(cond));
        ArrayList pairs = own.Get(i);
        if (PairValue(pairs, "IsBase", value, sizeof(value)) && !StrEqual(value, "0") && value[0] != '\0')
            continue;
        int id = 0;
        if (cond[0] != '\0')
        {
            // Conditional: recorded only if the game added it for this map. Classes cannot be checked.
            if (category < 0) continue;
            id = TheaterItem_Find(view_as<TheaterCategory>(category), name);
            if (id <= 0) continue;
        }
        ArrayList resolved = Resolve(i, own, done, index, names, 0);
        if (category >= 0 && id <= 0)
        {
            id = TheaterItem_Find(view_as<TheaterCategory>(category), name);
            if (id <= 0)
            {
                LogError("[STATS2] %s: %s %s is not in the loaded theater: not recording it (file %s read differently from the game)",
                         g_theater, g_theaterSections[s], name, g_theaterSections[s]);
                ok = false;
                break;
            }
        }
        count++;
        // Weapons, upgrades, gear and classes: the token of the name players see.
        if (s >= 1 && PairValue(resolved, "print_name", value, sizeof(value)))
            WantLocalisedName(value);
        if (!firstOut) JsonAppend(",");
        firstOut = false;
        JsonAppend("[");
        JsonString(name);
        if (id > 0)
        {
            char num[16];
            Format(num, sizeof(num), ",%d,", id);
            JsonAppend(num);
        }
        else
        {
            JsonAppend(",null,");
        }
        EmitPairs(resolved);
        if (cond[0] != '\0')
        {
            JsonAppend(",");
            JsonString(cond);
        }
        JsonAppend("]");
    }
    if (ok && category >= 0 && count != TheaterItem_Count(view_as<TheaterCategory>(category)))
    {
        LogError("[STATS2] %s: read %d %s, the game loaded %d: not recording it",
                 g_theater, count, g_theaterSections[s], TheaterItem_Count(view_as<TheaterCategory>(category)));
        ok = false;
    }

    for (int i = 0; i < own.Length; i++)
    {
        ArrayList pairs = own.Get(i);
        ArrayList resolved = done.Get(i);
        if (resolved != null && resolved != pairs) DeletePairs(resolved);
        DeletePairs(pairs);
    }
    delete names;
    delete own;
    delete done;
    delete index;
    delete conds;
    return ok;
}

// Adds the definition at kv's current position, unless one of that name came first (the engine finds
// the first). cond is the "?condition" block it is in, or "".
void AddDefinition(KeyValues kv, int s, const char[] name, const char[] cond, ArrayList names, ArrayList own,
                   ArrayList done, StringMap index, ArrayList conds)
{
    char lower[64];
    strcopy(lower, sizeof(lower), name);
    StringToLower(lower);
    int unused;
    if (index.GetValue(lower, unused)) return;
    index.SetValue(lower, names.Length);
    names.PushString(name);
    conds.PushString(cond);
    ArrayList pairs = new ArrayList(sizeof(KvPair));
    LoadPairs(kv, pairs, g_keepBlocks[s], false);
    own.Push(pairs);
    done.Push(0);
}

// The pairs under kv's current section: every leaf, and the blocks named in keep ("|a|b|") with their
// leaves. With all, every block, to any depth (the teams section).
void LoadPairs(KeyValues kv, ArrayList out, const char[] keep, bool all)
{
    if (!kv.GotoFirstSubKey(false)) return;
    char lower[70];
    do
    {
        KvPair p;
        kv.GetSectionName(p.key, sizeof(p.key));
        if (kv.GetDataType(NULL_STRING) == KvData_None)
        {
            if (!all)
            {
                Format(lower, sizeof(lower), "|%s|", p.key);
                StringToLower(lower);
                if (StrContains(keep, lower) == -1) continue;
            }
            p.block = new ArrayList(sizeof(KvPair));
            // Kept blocks are read one level deep, as stats_theater_rows reads them.
            if (all) LoadPairs(kv, p.block, keep, true);
            else LoadLeaves(kv, p.block);
        }
        else
        {
            kv.GetString(NULL_STRING, p.value, sizeof(p.value));
            p.block = null;
        }
        out.PushArray(p);
    }
    while (kv.GotoNextKey(false));
    kv.GoBack();
}

void LoadLeaves(KeyValues kv, ArrayList out)
{
    if (!kv.GotoFirstSubKey(false)) return;
    do
    {
        if (kv.GetDataType(NULL_STRING) == KvData_None) continue;
        KvPair p;
        kv.GetSectionName(p.key, sizeof(p.key));
        kv.GetString(NULL_STRING, p.value, sizeof(p.value));
        p.block = null;
        out.PushArray(p);
    }
    while (kv.GotoNextKey(false));
    kv.GoBack();
}

// The first leaf named key.
bool PairValue(ArrayList pairs, const char[] key, char[] value, int maxlen)
{
    KvPair p;
    for (int i = 0; i < pairs.Length; i++)
    {
        pairs.GetArray(i, p);
        if (p.block == null && StrEqual(p.key, key, false))
        {
            strcopy(value, maxlen, p.value);
            return true;
        }
    }
    return false;
}

// A definition with its import merged in (tools/theater-build's resolve: copy, then merge the
// resolved import into it). Cached in done; depth guards against an import cycle.
ArrayList Resolve(int i, ArrayList own, ArrayList done, StringMap index, ArrayList names, int depth)
{
    ArrayList cached = done.Get(i);
    if (cached != null) return cached;
    ArrayList pairs = own.Get(i);
    ArrayList result = CopyPairs(pairs);
    char imp[256];
    int j;
    if (depth < 32 && PairValue(pairs, "import", imp, sizeof(imp)))
    {
        StringToLower(imp);
        if (index.GetValue(imp, j) && j != i)
            MergePairs(result, Resolve(j, own, done, index, names, depth + 1));
    }
    done.Set(i, result);
    return result;
}

// RecursiveMergeKeyValues (build.merge): each base entry merges into the first entry of this with the
// same name, else is appended. Leaves are never overwritten, so this side wins.
void MergePairs(ArrayList self, ArrayList base)
{
    KvPair b, d;
    for (int i = 0; i < base.Length; i++)
    {
        base.GetArray(i, b);
        bool found = false;
        for (int k = 0; k < self.Length; k++)
        {
            self.GetArray(k, d);
            if (StrEqual(d.key, b.key, false))
            {
                if (d.block != null && b.block != null) MergePairs(d.block, b.block);
                found = true;
                break;
            }
        }
        if (!found)
        {
            if (b.block != null) b.block = CopyPairs(b.block);
            self.PushArray(b);
        }
    }
}

ArrayList CopyPairs(ArrayList pairs)
{
    ArrayList out = new ArrayList(sizeof(KvPair));
    KvPair p;
    for (int i = 0; i < pairs.Length; i++)
    {
        pairs.GetArray(i, p);
        if (p.block != null) p.block = CopyPairs(p.block);
        out.PushArray(p);
    }
    return out;
}

void DeletePairs(ArrayList pairs)
{
    if (pairs == null) return;
    KvPair p;
    for (int i = 0; i < pairs.Length; i++)
    {
        pairs.GetArray(i, p);
        if (p.block != null) DeletePairs(p.block);
    }
    delete pairs;
}

void EmitPairs(ArrayList pairs)
{
    KvPair p;
    JsonAppend("[");
    for (int i = 0; i < pairs.Length; i++)
    {
        pairs.GetArray(i, p);
        JsonAppend(i > 0 ? ",[" : "[");
        JsonString(p.key);
        JsonAppend(",");
        if (p.block != null) EmitPairs(p.block);
        else JsonString(p.value);
        JsonAppend("]");
    }
    JsonAppend("]");
}

// The current section's whole subtree as pairs.
void EmitTree(KeyValues kv)
{
    ArrayList pairs = new ArrayList(sizeof(KvPair));
    LoadPairs(kv, pairs, "", true);
    EmitPairs(pairs);
    DeletePairs(pairs);
}

void StringToLower(char[] s)
{
    for (int i = 0; s[i] != '\0'; i++)
        s[i] = CharToLower(s[i]);
}

// ===================================================================================================
// Map floor plan (stats_13_maps.sql)
// ===================================================================================================
//
// Once per map, the map's nav mesh: the walkable areas bots move on, which the Discord bot draws as the
// floor plan under its heatmaps. maps/<map>.nav is found through the engine's file system: loose, packed
// into the map, or in a VPK (a fixed-nav workshop pack overrides some maps' own navs).
//
// A fingerprint read from the file (its size, the map size in its header, its area count) is looked
// up in map_nav_files. A nav seen before uploads nothing. A new one is read a few thousand areas per
// timer tick, keeping only each area's id, flags and corners (Insurgency navs are version 16; the
// visibility lists that make one tens of MB are skipped), and sent in one transaction: staging rows,
// then stats_map_nav_finish(), which stores a new version or reuses one with identical areas. Map runs are linked to the version at their rounds' ends (AddMapStatements).

void ResetNavCapture()
{
    g_navSerial++;
    g_navStarted    = false;
    g_navKnown      = false;
    g_navAreasRead  = 0;
    g_navAreaCount  = 0;
    g_navSize = g_navBspSize = g_navVersion = g_navSubversion = g_bspSize = 0;
    g_navHideRetried = false;
    delete g_navFile;
    g_navStmts.Clear();
    g_navStmt[0] = '\0';
}

// Starts this map's capture once the map is up and the database ready; called from both.
void StartNavCapture()
{
    if (g_navStarted || !g_mapActive || !g_ready || g_disabled || !g_haveMaps || g_db == null) return;
    g_navStarted = true;

    char path[PLATFORM_MAX_PATH];
    Format(path, sizeof(path), "maps/%s.nav", g_map);
    File f = OpenFile(path, "rb", true, NULL_STRING);
    if (f == null)
    {
        LogMessage("[STATS2] No nav for %s: no floor plan recorded", g_map);
        return;
    }
    int magic, places, unnamed, len;
    bool ok = f.ReadInt32(magic) && magic == NAV_MAGIC && f.ReadInt32(g_navVersion) && f.ReadInt32(g_navSubversion)
           && f.ReadInt32(g_navBspSize) && NavSkip(f, 1) && f.ReadUint16(places);
    for (int i = 0; ok && i < places; i++)
        ok = f.ReadUint16(len) && NavSkip(f, len);
    ok = ok && f.ReadUint8(unnamed) && f.ReadInt32(g_navAreaCount);
    if (!ok || g_navVersion != 16 || g_navAreaCount <= 0 || g_navAreaCount > 200000)
    {
        LogError("[STATS2] %s: nav format not understood (version %d.%d, %d areas): no floor plan recorded",
                 path, g_navVersion, g_navSubversion, g_navAreaCount);
        delete f;
        return;
    }
    // The subversion says how big a hiding spot is: 17 bytes up to 3, 19 from 4. Some maps pack a nav
    // whose subversion field holds the map's size instead (dusty_anguish_coopvfix's says 63295835 over
    // an otherwise intact 16.3 file), so it is only a first guess: the other size is tried if the areas
    // don't read.
    g_navHideSize = g_navSubversion == 4 ? 19 : 17;
    g_navAreasStart = f.Position;
    g_navFile = f;
    g_navSize = FileSize(path, true, NULL_STRING);
    Format(path, sizeof(path), "maps/%s.bsp", g_map);
    g_bspSize = FileSize(path, true, NULL_STRING);
    if (g_bspSize > 0 && g_bspSize != g_navBspSize)
        LogMessage("[STATS2] %s.nav was built for a %d-byte map but the map is %d bytes: its floor plan may not match", g_map, g_navBspSize, g_bspSize);

    char map[330], q[700];
    Quote(g_map, map, sizeof(map));
    Format(g_navTupleHead, sizeof(g_navTupleHead), "%s,%d,%d,%d", map, g_navSize, g_navBspSize, g_navAreaCount);
    Format(q, sizeof(q), "SELECT map_version_id FROM map_nav_files WHERE map_name = %s AND nav_size = %d AND nav_bsp_size = %d AND area_count = %d",
           map, g_navSize, g_navBspSize, g_navAreaCount);
    g_navGen = g_dbGen;
    g_db.Query(OnNavLookup, q, g_navSerial);
}

public void OnNavLookup(Database db, DBResultSet results, const char[] error, int serial)
{
    if (serial != g_navSerial) return;
    if (results == null)
    {
        LogError("[STATS2] Looking up %s's nav failed: %s", g_map, error);
        delete g_navFile;
        // Read again once reconnected (OnTablesChecked starts it).
        if (IsConnectionLost(error))
        {
            DatabaseLost(g_navGen, error);
            ResetNavCapture();
            StartNavCapture();    // at once if this was an older connection and a new one is up
        }
        return;
    }
    if (results.FetchRow())
    {
        g_navKnown = true;
        delete g_navFile;
        return;
    }
    LogMessage("[STATS2] New nav for %s (%d areas, version %d.%d): recording its floor plan", g_map, g_navAreaCount, g_navVersion, g_navSubversion);
    CreateTimer(0.1, Timer_ReadNav, serial, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_ReadNav(Handle timer, int serial)
{
    if (serial != g_navSerial || g_navFile == null) return Plugin_Stop;
    char tuple[400];
    for (int n = 0; n < NAV_AREAS_PER_TICK && g_navAreasRead < g_navAreaCount; n++)
    {
        if (!ReadNavArea(g_navFile, tuple, sizeof(tuple)))
        {
            if (!g_navHideRetried && g_navFile.Seek(g_navAreasStart, SEEK_SET) && g_navFile.Position == g_navAreasStart)
            {
                g_navHideRetried = true;
                g_navHideSize = g_navHideSize == 19 ? 17 : 19;
                g_navAreasRead = 0;
                g_navStmts.Clear();
                g_navStmt[0] = '\0';
                return Plugin_Continue;
            }
            LogError("[STATS2] %s.nav: area %d of %d not understood (version %d.%d): no floor plan recorded",
                     g_map, g_navAreasRead + 1, g_navAreaCount, g_navVersion, g_navSubversion);
            delete g_navFile;
            g_navStmts.Clear();
            return Plugin_Stop;
        }
        AddNavTuple(tuple);
        g_navAreasRead++;
    }
    if (g_navAreasRead < g_navAreaCount) return Plugin_Continue;

    delete g_navFile;
    if (g_navStmt[0] != '\0')
    {
        g_navStmts.PushString(g_navStmt);
        g_navStmt[0] = '\0';
    }
    SendNavUpload();
    return Plugin_Stop;
}

// Skips n bytes. Always from the start of the file: on a file the game serves from a VPK (navs from a
// fixed-nav workshop pack) a seek from the current position lands near the end of the file instead.
bool NavSkip(File f, int n)
{
    int to = f.Position + n;
    return f.Seek(to, SEEK_SET) && f.Position == to;
}

void SwapFloat(float &a, float &b)
{
    float t = a;
    a = b;
    b = t;
}

// Reads one area at the file's position into a staging row's VALUES tuple. False if the bytes don't
// fit the layout: the capture then reads again with the other hiding-spot size, or ends.
bool ReadNavArea(File f, char[] tuple, int maxlen)
{
    int id, attributes, n, v;
    float c[8];
    if (!f.ReadInt32(id) || !f.ReadInt32(attributes)) return false;
    for (int i = 0; i < 8; i++)
    {
        if (!f.ReadInt32(v)) return false;
        c[i] = view_as<float>(v);
    }
    // c: nw x y z, se x y z, ne z, sw z. Bytes read with the wrong layout come out as coordinates far
    // outside any map.
    for (int i = 0; i < 8; i++)
        if (!(FloatAbs(c[i]) <= 32768.0)) return false;
    // A few areas are stored mirrored (the_burbs_coop has one 17 units "inverted" north to south):
    // name the corners so that nw is the smallest x and y.
    if (c[0] > c[3])
    {
        SwapFloat(c[0], c[3]);
        SwapFloat(c[2], c[6]);                                 // nw z <-> ne z
        SwapFloat(c[5], c[7]);                                 // se z <-> sw z
    }
    if (c[1] > c[4])
    {
        SwapFloat(c[1], c[4]);
        SwapFloat(c[2], c[7]);                                 // nw z <-> sw z
        SwapFloat(c[5], c[6]);                                 // se z <-> ne z
    }
    for (int dir = 0; dir < 4; dir++)                          // connections
        if (!f.ReadInt32(n) || n < 0 || n > 4096 || !NavSkip(f, 4 * n)) return false;
    if (!f.ReadUint8(n) || !NavSkip(f, n * g_navHideSize)) return false;   // hiding spots
    // Encounter paths (most navs have none): from area and direction, to area and direction, then the
    // spots along the way, 5 bytes each.
    int spots;
    if (!f.ReadInt32(n) || n < 0 || n > 100000) return false;
    for (int k = 0; k < n; k++)
        if (!NavSkip(f, 10) || !f.ReadUint8(spots) || !NavSkip(f, 5 * spots)) return false;
    if (!NavSkip(f, 2)) return false;                          // place
    for (int dir = 0; dir < 2; dir++)                          // ladders
        if (!f.ReadInt32(n) || n < 0 || n > 4096 || !NavSkip(f, 4 * n)) return false;
    if (!NavSkip(f, 24)) return false;                         // earliest occupy times, light intensity
    if (!f.ReadInt32(n) || n < 0 || n > 1000000 || !NavSkip(f, 5 * n)) return false;   // visible areas
    if (!NavSkip(f, 8)) return false;                          // inherited visibility, Insurgency's own data
    Format(tuple, maxlen, "(%s,%d,%d,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f)",
           g_navTupleHead, id, attributes, c[0], c[1], c[2], c[3], c[4], c[5], c[6], c[7]);
    return true;
}

void AddNavTuple(const char[] tuple)
{
    static const char insert[] = "INSERT INTO map_nav_upload (map_name, nav_size, nav_bsp_size, area_count, area_id, attributes, nw_x, nw_y, nw_z, se_x, se_y, se_z, ne_z, sw_z) VALUES ";
    static const char suffix[] = " ON CONFLICT DO NOTHING";
    if (g_navStmt[0] != '\0' && strlen(g_navStmt) + strlen(tuple) + sizeof(suffix) + 2 >= STMT_MAX)
    {
        StrCat(g_navStmt, sizeof(g_navStmt), suffix);
        g_navStmts.PushString(g_navStmt);
        g_navStmt[0] = '\0';
    }
    if (g_navStmt[0] == '\0')
        strcopy(g_navStmt, sizeof(g_navStmt), insert);
    else
        StrCat(g_navStmt, sizeof(g_navStmt), ",");
    StrCat(g_navStmt, sizeof(g_navStmt), tuple);
}

// The subversion recorded for the nav: its own when that matches the layout it was read with, else the
// first subversion with that layout (a junk value wouldn't fit a smallint anyway).
int NavLayoutSubversion()
{
    if (g_navHideSize == 19) return g_navSubversion >= 4 && g_navSubversion <= 32767 ? g_navSubversion : 4;
    return g_navSubversion >= 0 && g_navSubversion <= 3 ? g_navSubversion : 3;
}

void SendNavUpload()
{
    if (g_db == null)
    {
        // Lost while reading: read it again once reconnected.
        ResetNavCapture();
        return;
    }
    char map[330], stmt[STMT_MAX + 1], bsp[24];
    Quote(g_map, map, sizeof(map));
    if (g_bspSize > 0) IntToString(g_bspSize, bsp, sizeof(bsp));
    else strcopy(bsp, sizeof(bsp), "NULL");

    Transaction txn = new Transaction();
    Format(stmt, sizeof(stmt), "DELETE FROM map_nav_upload WHERE map_name = %s AND nav_size = %d AND nav_bsp_size = %d AND area_count = %d",
           map, g_navSize, g_navBspSize, g_navAreaCount);
    txn.AddQuery(stmt);
    for (int i = 0; i < g_navStmts.Length; i++)
    {
        g_navStmts.GetString(i, stmt, sizeof(stmt));
        if (StrContains(stmt, " ON CONFLICT DO NOTHING") == -1) StrCat(stmt, sizeof(stmt), " ON CONFLICT DO NOTHING");
        txn.AddQuery(stmt);
    }
    g_navStmts.Clear();
    Format(stmt, sizeof(stmt), "SELECT stats_map_nav_finish(%s, %d, %d, %d, %d::smallint, %d::smallint, %s)",
           map, g_navSize, g_navBspSize, g_navAreaCount, g_navVersion, NavLayoutSubversion(), bsp);
    txn.AddQuery(stmt);
    g_navGen = g_dbGen;
    g_db.Execute(txn, OnNavUploaded, OnNavUploadFailed, g_navSerial);
}

public void OnNavUploaded(Database db, int serial, int numQueries, DBResultSet[] results, any[] queryData)
{
    LogMessage("[STATS2] Recorded the floor plan of %s", g_map);
    if (serial == g_navSerial) g_navKnown = true;
}

public void OnNavUploadFailed(Database db, int serial, int numQueries, const char[] error, int failIndex, any[] queryData)
{
    // Not retried, unless the connection was lost: the next load of this map tries again.
    LogError("[STATS2] Recording the floor plan of %s failed at query %d of %d: %s", g_map, failIndex + 1, numQueries, error);
    if (IsConnectionLost(error) && serial == g_navSerial)
    {
        DatabaseLost(g_navGen, error);
        ResetNavCapture();
        StartNavCapture();
    }
}

// Statements for a flush with round rows: at a round's end, the links from the map run to its floor
// plan and its objective layout.
void AddMapStatements(ArrayList queries, const char[] head)
{
    if (!g_haveMaps) return;
    char stmt[STMT_MAX + 1];
    if (g_navKnown && (g_roundOver || g_closingRound))
    {
        char map[330];
        Quote(g_map, map, sizeof(map));
        Format(stmt, sizeof(stmt),
               "%sUPDATE map_runs SET map_version_id = f.map_version_id FROM map_nav_files f "
             ... "WHERE map_runs.map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r)) AND map_runs.map_version_id IS NULL "
             ... "AND f.map_name = %s AND f.nav_size = %d AND f.nav_bsp_size = %d AND f.area_count = %d",
               head, map, g_navSize, g_navBspSize, g_navAreaCount);
        queries.PushString(stmt);
    }
    if (g_layoutId > 0 && (g_roundOver || g_closingRound))
    {
        Format(stmt, sizeof(stmt),
               "%sUPDATE map_runs SET objective_layout_id = %d WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r)) "
             ... "AND objective_layout_id IS NULL",
               head, g_layoutId);
        queries.PushString(stmt);
    }
}

// ===================================================================================================
// Objective layouts (stats_13_maps.sql)
// ===================================================================================================
//
// At map load, the mode's objectives and the spawn zones that go with each, read from the map's
// objective file (maps/<map>.txt, through the engine's file system) and placed from the live entities:
//
//   - The "<mode>" block's "controlpoint" entries, in order, are the objectives (control point 0 = A).
//     Each is at the point_controlpoint of that name. It is a cache when an obj_weapon_cache stands
//     there, and its capture zone is the smallest trigger_capture_zone around it. In outpost and
//     survival these are the possible locations the game chooses among.
//   - The block's "spawnzones" list names, per objective, the zone enabled while it is the target; each
//     ins_spawnzone of that name gives a team's zone (where players resupply). Survival spawns on the
//     nav mesh and lists none.
//
// The read is retried every LAYOUT_RETRY seconds until the objectives' entities exist (the mode's own
// entities are spawned at level start), then sent to stats_record_layout(), which reuses an identical
// layout of the map and mode or stores a new one. Nothing needs a round: map runs are linked to it at
// their rounds' ends (AddMapStatements). A map without an objective file for its mode falls back to
// the objectives ins_objective_resource has.

void ResetLayoutCapture()
{
    g_layoutSerial++;
    g_layoutStarted   = false;
    g_layoutTries     = 0;
    g_layoutId        = 0;
    g_layoutCount     = 0;
    g_layoutZoneCount = 0;
}

// Starts this map's read once the map is up and the database ready; called from both.
void StartLayoutCapture()
{
    if (g_layoutStarted || !g_mapActive || !g_ready || g_disabled || !g_haveMaps || g_db == null) return;
    g_layoutStarted = true;
    CreateTimer(LAYOUT_RETRY, Timer_ReadLayout, g_layoutSerial, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_ReadLayout(Handle timer, int serial)
{
    if (serial != g_layoutSerial) return Plugin_Stop;
    bool last = ++g_layoutTries >= LAYOUT_TRIES;
    if (ReadLayout(last))
    {
        SendLayout();
        return Plugin_Stop;
    }
    if (last)
    {
        LogMessage("[STATS2] No objectives found for %s (%s): no objective layout recorded", g_map, g_mode);
        return Plugin_Stop;
    }
    return Plugin_Continue;
}

// Reads the mode's objectives and spawn zones. False to try again later: an objective's entity is not
// there yet (on the last try those objectives are left out), or none were found.
bool ReadLayout(bool last)
{
    for (int i = 0; i < LAYOUT_MAX_POINTS; i++) g_layoutSeen[i] = false;
    g_layoutCount     = 0;
    g_layoutZoneCount = 0;

    char path[PLATFORM_MAX_PATH], key[64], value[96];
    Format(path, sizeof(path), "maps/%s.txt", g_map);
    KeyValues kv = new KeyValues("cpsetup");
    if (!kv.ImportFromFile(path) || !kv.JumpToKey(g_mode))
    {
        delete kv;
        ReadObjectivesFromResource();
        return g_layoutCount > 0;
    }

    ArrayList zoneNames = new ArrayList(ByteCountToCells(sizeof(value)));
    bool missing = false;
    if (kv.GotoFirstSubKey(false))
    {
        do
        {
            kv.GetSectionName(key, sizeof(key));
            if (StrEqual(key, "controlpoint", false))
            {
                kv.GetString(NULL_STRING, value, sizeof(value));
                if (g_layoutCount >= LAYOUT_MAX_POINTS) continue;
                if (!PlaceObjective(g_layoutCount, value)) missing = true;
                g_layoutCount++;
            }
            else if (StrEqual(key, "spawnzones", false) && kv.GotoFirstSubKey(false))
            {
                do
                {
                    kv.GetSectionName(key, sizeof(key));
                    if (!IsAllDigits(key) || key[0] == '\0') continue;
                    kv.GetString(NULL_STRING, value, sizeof(value));
                    int cp = StringToInt(key);
                    if (cp < 0 || cp >= LAYOUT_MAX_POINTS) continue;
                    while (zoneNames.Length <= cp) zoneNames.PushString("");
                    zoneNames.SetString(cp, value);
                }
                while (kv.GotoNextKey(false));
                kv.GoBack();
            }
        }
        while (kv.GotoNextKey(false));
    }
    delete kv;
    if (missing && !last)
    {
        delete zoneNames;
        return false;
    }
    for (int cp = 0; cp < zoneNames.Length && cp < g_layoutCount; cp++)
    {
        zoneNames.GetString(cp, value, sizeof(value));
        if (value[0] != '\0' && g_layoutSeen[cp]) ReadSpawnZones(cp, value);
    }
    delete zoneNames;
    for (int cp = 0; cp < g_layoutCount; cp++)
        if (g_layoutSeen[cp]) return true;
    return false;
}

// Places objective cp at the point_controlpoint named name. False if there is none (yet).
bool PlaceObjective(int cp, const char[] name)
{
    int point = NamedEntity("point_controlpoint", name);
    if (point == -1 || !HasEntProp(point, Prop_Data, "m_vecAbsOrigin")) return false;
    float pos[3];
    GetEntPropVector(point, Prop_Data, "m_vecAbsOrigin", pos);
    strcopy(g_layoutName[cp], sizeof(g_layoutName[]), name);
    SetObjective(cp, pos);
    return true;
}

// Objectives from ins_objective_resource, for a map without an objective file for its mode: named
// after the point_controlpoint at each.
void ReadObjectivesFromResource()
{
    int res = FindEntityByClassname(-1, "ins_objective_resource");
    if (res == -1 || !HasEntProp(res, Prop_Send, "m_iNumControlPoints") || !HasEntProp(res, Prop_Send, "m_vCPPositions")) return;
    int n = GetEntProp(res, Prop_Send, "m_iNumControlPoints");
    int size = GetEntPropArraySize(res, Prop_Send, "m_vCPPositions");
    if (n > size) n = size;
    if (n > LAYOUT_MAX_POINTS) n = LAYOUT_MAX_POINTS;
    for (int cp = 0; cp < n; cp++)
    {
        float pos[3];
        GetEntPropVector(res, Prop_Send, "m_vCPPositions", pos, cp);
        if (pos[0] == 0.0 && pos[1] == 0.0 && pos[2] == 0.0) continue;
        g_layoutName[cp][0] = '\0';
        int point = NearEntity("point_controlpoint", pos, 96.0, 200.0);
        if (point != -1 && HasEntProp(point, Prop_Data, "m_iName"))
            GetEntPropString(point, Prop_Data, "m_iName", g_layoutName[cp], sizeof(g_layoutName[]));
        SetObjective(cp, pos);
    }
    g_layoutCount = n;
}

// Records objective cp at pos: whether it is a cache, and its capture zone.
void SetObjective(int cp, const float pos[3])
{
    g_layoutSeen[cp]    = true;
    g_layoutPos[cp]     = pos;
    g_layoutCache[cp]   = NearEntity("obj_weapon_cache", pos, 160.0, 200.0) != -1;
    g_layoutHasZone[cp] = false;
    if (g_layoutCache[cp]) return;
    // The smallest capture zone around the objective.
    float best = -1.0, box[6];
    int e = -1;
    while ((e = FindEntityByClassname(e, "trigger_capture_zone")) != -1)
    {
        if (!EntityBox(e, box)) continue;
        if (pos[0] < box[0] - 32.0 || pos[0] > box[3] + 32.0 || pos[1] < box[1] - 32.0 || pos[1] > box[4] + 32.0
            || pos[2] < box[2] - 256.0 || pos[2] > box[5] + 256.0) continue;
        float area = (box[3] - box[0]) * (box[4] - box[1]);
        if (best >= 0.0 && area >= best) continue;
        best = area;
        for (int i = 0; i < 6; i++) g_layoutZone[cp][i] = box[i];
        g_layoutHasZone[cp] = true;
    }
}

// The first entity of a class with the given targetname (any case), or -1.
int NamedEntity(const char[] classname, const char[] name)
{
    char buf[96];
    int e = -1;
    while ((e = FindEntityByClassname(e, classname)) != -1)
    {
        if (!HasEntProp(e, Prop_Data, "m_iName")) continue;
        GetEntPropString(e, Prop_Data, "m_iName", buf, sizeof(buf));
        if (StrEqual(buf, name, false)) return e;
    }
    return -1;
}

// The entity of a class nearest pos within the given horizontal and vertical distances, or -1.
int NearEntity(const char[] classname, const float pos[3], float maxXY, float maxZ)
{
    int best = -1, e = -1;
    float bestDist = maxXY, o[3];
    while ((e = FindEntityByClassname(e, classname)) != -1)
    {
        if (!HasEntProp(e, Prop_Data, "m_vecAbsOrigin")) continue;
        GetEntPropVector(e, Prop_Data, "m_vecAbsOrigin", o);
        float d = SquareRoot((o[0] - pos[0]) * (o[0] - pos[0]) + (o[1] - pos[1]) * (o[1] - pos[1]));
        if (d <= bestDist && FloatAbs(o[2] - pos[2]) <= maxZ)
        {
            best     = e;
            bestDist = d;
        }
    }
    return best;
}

// A brush entity's world bounds as {min x, y, z, max x, y, z}: its origin plus its collision bounds.
bool EntityBox(int e, float box[6])
{
    float o[3], mins[3], maxs[3];
    if (HasEntProp(e, Prop_Send, "m_vecMins") && HasEntProp(e, Prop_Send, "m_vecMaxs"))
    {
        GetEntPropVector(e, Prop_Send, "m_vecMins", mins);
        GetEntPropVector(e, Prop_Send, "m_vecMaxs", maxs);
    }
    else if (HasEntProp(e, Prop_Data, "m_vecMins") && HasEntProp(e, Prop_Data, "m_vecMaxs"))
    {
        GetEntPropVector(e, Prop_Data, "m_vecMins", mins);
        GetEntPropVector(e, Prop_Data, "m_vecMaxs", maxs);
    }
    else
        return false;
    if (maxs[0] <= mins[0] || maxs[1] <= mins[1] || !HasEntProp(e, Prop_Data, "m_vecAbsOrigin")) return false;
    GetEntPropVector(e, Prop_Data, "m_vecAbsOrigin", o);
    for (int i = 0; i < 3; i++)
    {
        box[i]     = o[i] + mins[i];
        box[i + 3] = o[i] + maxs[i];
    }
    return true;
}

// Every ins_spawnzone named name, as objective cp's zones for their teams.
void ReadSpawnZones(int cp, const char[] name)
{
    char buf[96];
    float box[6];
    int e = -1;
    while ((e = FindEntityByClassname(e, "ins_spawnzone")) != -1)
    {
        if (!HasEntProp(e, Prop_Data, "m_iName") || !HasEntProp(e, Prop_Data, "m_iTeamNum")) continue;
        GetEntPropString(e, Prop_Data, "m_iName", buf, sizeof(buf));
        if (!StrEqual(buf, name, false)) continue;
        int team = GetEntProp(e, Prop_Data, "m_iTeamNum");
        if (team != TEAM_SECURITY && team != TEAM_INSURGENT) continue;
        if (!EntityBox(e, box) || g_layoutZoneCount >= LAYOUT_MAX_ZONES) continue;
        g_layoutZoneCp[g_layoutZoneCount]   = cp;
        g_layoutZoneTeam[g_layoutZoneCount] = team;
        for (int i = 0; i < 6; i++) g_layoutZoneBox[g_layoutZoneCount][i] = box[i];
        g_layoutZoneCount++;
    }
}

// Sends the layout to stats_record_layout(); its id comes back for linking map runs.
void SendLayout()
{
    if (g_db == null)
    {
        ResetLayoutCapture();    // read again once reconnected
        return;
    }
    char json[STMT_MAX / 2], piece[400], qname[160];
    strcopy(json, sizeof(json), "{\"objectives\":[");
    int objectives = 0;
    for (int cp = 0; cp < g_layoutCount; cp++)
    {
        if (!g_layoutSeen[cp]) continue;
        JsonQuote(g_layoutName[cp], qname, sizeof(qname));
        Format(piece, sizeof(piece), "%s{\"cp\":%d,\"name\":%s,\"kind\":\"%s\",\"pos\":[%.1f,%.1f,%.1f],\"zone\":",
               objectives > 0 ? "," : "", cp, qname, g_layoutCache[cp] ? "cache" : "capture",
               g_layoutPos[cp][0], g_layoutPos[cp][1], g_layoutPos[cp][2]);
        if (g_layoutHasZone[cp])
            Format(piece, sizeof(piece), "%s[%.1f,%.1f,%.1f,%.1f,%.1f,%.1f]}", piece, g_layoutZone[cp][0], g_layoutZone[cp][1],
                   g_layoutZone[cp][2], g_layoutZone[cp][3], g_layoutZone[cp][4], g_layoutZone[cp][5]);
        else
            StrCat(piece, sizeof(piece), "null}");
        if (strlen(json) + strlen(piece) + 64 >= sizeof(json)) break;
        StrCat(json, sizeof(json), piece);
        objectives++;
    }
    StrCat(json, sizeof(json), "],\"spawn_zones\":[");
    for (int i = 0; i < g_layoutZoneCount; i++)
    {
        Format(piece, sizeof(piece), "%s{\"cp\":%d,\"team\":\"%s\",\"box\":[%.1f,%.1f,%.1f,%.1f,%.1f,%.1f]}",
               i > 0 ? "," : "", g_layoutZoneCp[i], g_layoutZoneTeam[i] == TEAM_SECURITY ? "security" : "insurgents",
               g_layoutZoneBox[i][0], g_layoutZoneBox[i][1], g_layoutZoneBox[i][2],
               g_layoutZoneBox[i][3], g_layoutZoneBox[i][4], g_layoutZoneBox[i][5]);
        if (strlen(json) + strlen(piece) + 8 >= sizeof(json)) break;
        StrCat(json, sizeof(json), piece);
    }
    StrCat(json, sizeof(json), "]}");

    char quoted[STMT_MAX / 2 + 200], map[330], mode[140], q[STMT_MAX];
    Quote(json, quoted, sizeof(quoted));
    Quote(g_map, map, sizeof(map));
    Quote(g_mode, mode, sizeof(mode));
    Format(q, sizeof(q), "SELECT stats_record_layout(%s, %s, %s::jsonb)", map, mode, quoted);
    DataPack pack = new DataPack();
    pack.WriteCell(g_layoutSerial);
    pack.WriteCell(objectives);
    pack.WriteCell(g_layoutZoneCount);
    pack.WriteCell(g_dbGen);
    g_db.Query(OnLayoutRecorded, q, pack);
}

public void OnLayoutRecorded(Database db, DBResultSet results, const char[] error, DataPack pack)
{
    pack.Reset();
    int serial = pack.ReadCell(), objectives = pack.ReadCell(), zones = pack.ReadCell(), gen = pack.ReadCell();
    delete pack;
    if (results == null)
    {
        LogError("[STATS2] Recording the objective layout of %s (%s) failed: %s", g_map, g_mode, error);
        if (IsConnectionLost(error))
        {
            DatabaseLost(gen, error);
            if (serial == g_layoutSerial)
            {
                ResetLayoutCapture();
                StartLayoutCapture();
            }
        }
        return;
    }
    if (serial != g_layoutSerial || !results.FetchRow() || results.IsFieldNull(0)) return;
    g_layoutId = results.FetchInt(0);
    LogMessage("[STATS2] Objective layout of %s (%s): %d objectives, %d spawn zones (layout %d)", g_map, g_mode, objectives, zones, g_layoutId);
}

// ===================================================================================================
// Localised names
// ===================================================================================================
//
// With each theater it records, the English text of every print_name token the recorded weapons,
// upgrades, gear and classes use (#M4A1 -> "M4A1") is upserted into localised_names
// (stats_12_names.sql), one row per token, so readers such as the Discord bot need no copy of the
// game's text. Only those tokens are kept, never whole files.
//
// The text is in the localisation files the server mounts, read through the engine's file system
// (use_valve_fs), which sees the stock VPKs and workshop items as KeyValues.ImportFromFile does. The
// files, in the order read, later ones winning a token both define:
//   1. resource/insurgency_english.txt, the stock text;
//   2. every *english*.txt directly in resource/ and resource/ui/, by name (closecaption_* and
//      subtitles_* skipped: they are large and name no items);
//   3. the files the theater's core/precache block names with "localize" (%language% -> english),
//      which is how a mod's text reaches clients; one the server does not have is skipped.
//
// The files are UTF-16 LE with a byte order mark (UTF-8 is also read, with or without one), in the
// KeyValues-like form "lang" { "Language" "English" "Tokens" { "token" "text" ... } }, with //
// comments. A pair followed by a condition is kept only when it holds on a Windows client
// ([$WIN32], [!$X360]; console ones are dropped). The text is decoded to code points here (surrogate
// pairs joined, anything malformed U+FFFD) and sent as U&'' escapes, so the statement is plain ASCII
// and can never carry invalid UTF-8.
//
// The upserts go in their own transaction with the next flush, so a problem with them can never
// drop recorded stats.

void WantLocalisedName(const char[] printName)
{
    if (printName[0] != '#' || printName[1] == '\0') return;
    char token[128];
    strcopy(token, sizeof(token), printName[1]);
    StringToLower(token);
    g_locWanted.SetValue(token, true);
}

// The files to read, in order. kv is at the theater's root.
void FindLocalisationFiles(KeyValues kv)
{
    g_locFiles = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
    g_locFileSeen = new StringMap();
    AddLocalisationFile("resource/insurgency_english.txt");
    AddLocalisationDir("resource");
    AddLocalisationDir("resource/ui");

    char key[64], value[PLATFORM_MAX_PATH];
    if (kv.JumpToKey("core"))
    {
        if (kv.JumpToKey("precache"))
        {
            if (kv.GotoFirstSubKey(false))
            {
                do
                {
                    if (kv.GetDataType(NULL_STRING) == KvData_None) continue;
                    kv.GetSectionName(key, sizeof(key));
                    if (!StrEqual(key, "localize", false)) continue;
                    kv.GetString(NULL_STRING, value, sizeof(value));
                    ReplaceString(value, sizeof(value), "%language%", "english", false);
                    AddLocalisationFile(value);
                }
                while (kv.GotoNextKey(false));
                kv.GoBack();
            }
            kv.GoBack();
        }
        kv.GoBack();
    }
}

void AddLocalisationFile(const char[] path)
{
    char lower[PLATFORM_MAX_PATH];
    strcopy(lower, sizeof(lower), path);
    StringToLower(lower);
    ReplaceString(lower, sizeof(lower), "\\", "/");
    if (g_locFileSeen.ContainsKey(lower)) return;
    g_locFileSeen.SetValue(lower, true);
    if (!FileExists(path, true))
    {
        // A theater's own localisation is served to clients from a content-hashed path
        // (resource/ui/twp_loc_<hash>/...) the server never has. The image ships the same file
        // unhashed in resource/ui, already read above, so that one is not missing anything.
        if (!LocalisationFileNameRead(lower))
            LogMessage("[STATS2] Localisation file %s not found: its names are not recorded", path);
        return;
    }
    g_locFiles.PushString(path);
}

// Whether a file with the same name as lowerPath (lower case, '/' separators) is already queued.
bool LocalisationFileNameRead(const char[] lowerPath)
{
    int cut = FindCharInString(lowerPath, '/', true);
    char other[PLATFORM_MAX_PATH];
    for (int i = 0; i < g_locFiles.Length; i++)
    {
        g_locFiles.GetString(i, other, sizeof(other));
        StringToLower(other);
        ReplaceString(other, sizeof(other), "\\", "/");
        int otherCut = FindCharInString(other, '/', true);
        if (StrEqual(other[otherCut + 1], lowerPath[cut + 1])) return true;
    }
    return false;
}

void AddLocalisationDir(const char[] dir)
{
    DirectoryListing listing = OpenDirectory(dir, true);
    if (listing == null) return;
    ArrayList names = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
    char name[PLATFORM_MAX_PATH], lower[PLATFORM_MAX_PATH], path[PLATFORM_MAX_PATH];
    FileType type;
    while (listing.GetNext(name, sizeof(name), type))
    {
        if (type != FileType_File) continue;
        strcopy(lower, sizeof(lower), name);
        StringToLower(lower);
        int n = strlen(lower);
        if (n < 4 || !StrEqual(lower[n - 4], ".txt") || StrContains(lower, "english") == -1) continue;
        if (StrContains(lower, "closecaption") == 0 || StrContains(lower, "subtitles") == 0) continue;
        names.PushString(name);
    }
    delete listing;
    names.Sort(Sort_Ascending, Sort_String);
    for (int i = 0; i < names.Length; i++)
    {
        names.GetString(i, name, sizeof(name));
        Format(path, sizeof(path), "%s/%s", dir, name);
        AddLocalisationFile(path);
    }
    delete names;
}

// Reads the files and queues the upserts.
void RecordLocalisedNames()
{
    if (g_locWanted.Size == 0 || g_locFiles == null) return;
    float started = GetEngineTime();
    g_locText = new StringMap();
    char path[PLATFORM_MAX_PATH], used[1024], piece[PLATFORM_MAX_PATH + 16];
    used[0] = '\0';
    for (int i = 0; i < g_locFiles.Length; i++)
    {
        g_locFiles.GetString(i, path, sizeof(path));
        int found = ReadLocalisationFile(path);
        if (found < 0)
        {
            LogError("[STATS2] Could not read localisation file %s", path);
            continue;
        }
        if (found == 0) continue;
        Format(piece, sizeof(piece), "%s%s (%d)", used[0] == '\0' ? "" : ", ", path, found);
        StrCat(used, sizeof(used), piece);
    }

    // The tokens no file defines, for the log.
    char missing[600], token[128], text[LOC_ESC_MAX];
    missing[0] = '\0';
    int nMissing = 0;
    StringMapSnapshot snap = g_locWanted.Snapshot();
    for (int i = 0; i < snap.Length; i++)
    {
        snap.GetKey(i, token, sizeof(token));
        if (g_locText.ContainsKey(token)) continue;
        if (nMissing++ < 20)
        {
            if (missing[0] != '\0') StrCat(missing, sizeof(missing), " ");
            StrCat(missing, sizeof(missing), token);
        }
    }
    delete snap;

    // INSERT ... ON CONFLICT, split to fit STMT_MAX.
    char head[] = "INSERT INTO localised_names (token, english, recorded_at) VALUES ";
    char tail[] = " ON CONFLICT (token) DO UPDATE SET english = EXCLUDED.english, recorded_at = EXCLUDED.recorded_at";
    char stmt[STMT_MAX + 1], tuple[LOC_ESC_MAX + 300], qtoken[300];
    stmt[0] = '\0';
    if (g_locQueries == null) g_locQueries = new ArrayList(ByteCountToCells(STMT_MAX + 1));
    g_locQueries.Clear();
    snap = g_locText.Snapshot();
    for (int i = 0; i < snap.Length; i++)
    {
        snap.GetKey(i, token, sizeof(token));
        g_locText.GetString(token, text, sizeof(text));
        Quote(token, qtoken, sizeof(qtoken));
        Format(tuple, sizeof(tuple), "(%s,U&'%s',now())", qtoken, text);
        if (stmt[0] != '\0' && strlen(stmt) + strlen(tuple) + sizeof(tail) + 2 >= STMT_MAX)
        {
            StrCat(stmt, sizeof(stmt), tail);
            g_locQueries.PushString(stmt);
            stmt[0] = '\0';
        }
        if (stmt[0] == '\0') strcopy(stmt, sizeof(stmt), head);
        else StrCat(stmt, sizeof(stmt), ",");
        StrCat(stmt, sizeof(stmt), tuple);
    }
    delete snap;
    if (stmt[0] != '\0')
    {
        StrCat(stmt, sizeof(stmt), tail);
        g_locQueries.PushString(stmt);
    }

    LogMessage("[STATS2] Localised names: %d of %d tokens found in %d files in %.2f s (%d statements); from: %s",
               g_locText.Size, g_locWanted.Size, g_locFiles.Length, GetEngineTime() - started, g_locQueries.Length,
               used[0] == '\0' ? "none" : used);
    if (nMissing > 0)
        LogMessage("[STATS2] Localised names: %d tokens defined by no file, e.g. %s", nMissing, missing);
    delete g_locText;
}

// Sends the queued upserts, in their own transaction (Execute retries a lost connection).
void SendLocalisedNames()
{
    if (g_locQueries == null || g_locQueries.Length == 0) return;
    ArrayList queries = g_locQueries;
    g_locQueries = null;
    Execute(queries, 0);
}

// Reads one file, keeping the text of wanted tokens in g_locText. The number kept, or -1 if it
// could not be opened.
int ReadLocalisationFile(const char[] path)
{
    g_locFile = OpenFile(path, "rb", true);
    if (g_locFile == null) return -1;
    g_locBufLen = 0;
    g_locBufPos = 0;
    g_locUnitBack = -1;
    g_locCharBack = -1;

    // Byte order mark: FF FE is UTF-16 LE, EF BB BF (or none) UTF-8.
    int b0 = LocByte(), b1 = LocByte();
    g_locUtf16 = b0 == 0xFF && b1 == 0xFE;
    if (!g_locUtf16 && !(b0 == 0xEF && b1 == 0xBB && LocByte() == 0xBF))
        g_locBufPos = 0;    // no mark: still the first buffer, so start again

    int depth = 0, found = 0, type;
    bool inTokens, haveKey, havePending;
    char key[128], pendingKey[128], pendingText[LOC_ESC_MAX];
    while ((type = LocToken()) != 0)
    {
        if (type == 4)
        {
            // A condition after a pair applies to that pair.
            if (havePending && !LocConditionHolds()) havePending = false;
            continue;
        }
        if (havePending)
        {
            g_locText.SetString(pendingKey, pendingText);
            found++;
            havePending = false;
        }
        if (type == 2)
        {
            depth++;
            inTokens = depth == 2 && haveKey && StrEqual(key, "tokens");
            haveKey = false;
        }
        else if (type == 3)
        {
            if (depth == 2) inTokens = false;
            if (depth > 0) depth--;
            haveKey = false;
        }
        else if (!haveKey)
        {
            TokenAsKey(key, sizeof(key));
            haveKey = true;
        }
        else
        {
            haveKey = false;
            int unused;
            if (inTokens && depth == 2 && key[0] != '\0' && g_locWanted.GetValue(key, unused))
            {
                TokenAsLiteral(pendingText, sizeof(pendingText));
                if (pendingText[0] != '\0')
                {
                    strcopy(pendingKey, sizeof(pendingKey), key);
                    havePending = true;
                }
            }
        }
    }
    if (havePending)
    {
        g_locText.SetString(pendingKey, pendingText);
        found++;
    }
    delete g_locFile;
    return found;
}

int LocByte()
{
    if (g_locBufPos >= g_locBufLen)
    {
        g_locBufLen = g_locFile.Read(g_locBuf, sizeof(g_locBuf), 1);
        g_locBufPos = 0;
        if (g_locBufLen <= 0)
        {
            g_locBufLen = 0;
            return -1;
        }
    }
    return g_locBuf[g_locBufPos++] & 0xFF;
}

// The next UTF-16 code unit, or byte for UTF-8; -1 at the end.
int LocUnit()
{
    if (g_locUnitBack >= 0)
    {
        int u = g_locUnitBack;
        g_locUnitBack = -1;
        return u;
    }
    int lo = LocByte();
    if (lo < 0 || !g_locUtf16) return lo;
    int hi = LocByte();
    if (hi < 0) return -1;
    return lo | (hi << 8);
}

// The next code point, or -1 at the end. Malformed input gives U+FFFD, never a surrogate.
int LocChar()
{
    if (g_locCharBack >= 0)
    {
        int c = g_locCharBack;
        g_locCharBack = -1;
        return c;
    }
    int u = LocUnit();
    if (u < 0) return -1;
    if (g_locUtf16)
    {
        if (u >= 0xD800 && u <= 0xDBFF)
        {
            int v = LocUnit();
            if (v >= 0xDC00 && v <= 0xDFFF)
                return 0x10000 + ((u - 0xD800) << 10) + (v - 0xDC00);
            if (v >= 0) g_locUnitBack = v;
            return 0xFFFD;
        }
        if (u >= 0xDC00 && u <= 0xDFFF) return 0xFFFD;
        return u;
    }
    if (u < 0x80) return u;
    int more, cp, min;
    if (u >= 0xC2 && u <= 0xDF)      { more = 1; cp = u & 0x1F; min = 0x80; }
    else if (u >= 0xE0 && u <= 0xEF) { more = 2; cp = u & 0x0F; min = 0x800; }
    else if (u >= 0xF0 && u <= 0xF4) { more = 3; cp = u & 0x07; min = 0x10000; }
    else return 0xFFFD;
    for (int i = 0; i < more; i++)
    {
        int b = LocUnit();
        if (b < 0x80 || b > 0xBF)
        {
            if (b >= 0) g_locUnitBack = b;
            return 0xFFFD;
        }
        cp = (cp << 6) | (b & 0x3F);
    }
    if (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return 0xFFFD;
    return cp;
}

void TokenPush(int c)
{
    if (g_tokLen < LOC_TOKEN_MAX) g_tok[g_tokLen++] = c;
}

bool LocSpace(int c)
{
    return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == 0xFEFF;
}

// The next token into g_tok: 0 end, 1 quoted string, 2 '{', 3 '}', 4 condition ([...], without
// the brackets), 5 bare word.
int LocToken()
{
    int c;
    g_tokLen = 0;
    for (;;)
    {
        c = LocChar();
        if (c < 0) return 0;
        if (LocSpace(c)) continue;
        if (c == '/')
        {
            int d = LocChar();
            if (d == '/')
            {
                while ((c = LocChar()) >= 0 && c != '\n') {}
                continue;
            }
            if (d >= 0) g_locCharBack = d;
        }
        break;
    }
    if (c == '{') return 2;
    if (c == '}') return 3;
    if (c == '"')
    {
        while ((c = LocChar()) >= 0 && c != '"')
        {
            if (c == '\\')
            {
                int e = LocChar();
                if (e < 0) break;
                if (e == 'n') c = '\n';
                else if (e == 't') c = '\t';
                else if (e == '"' || e == '\\') c = e;
                else
                {
                    TokenPush('\\');
                    c = e;
                }
            }
            TokenPush(c);
        }
        return 1;
    }
    if (c == '[')
    {
        while ((c = LocChar()) >= 0 && c != ']' && c != '\n') TokenPush(c);
        return 4;
    }
    TokenPush(c);
    while ((c = LocChar()) >= 0)
    {
        if (LocSpace(c) || c == '"' || c == '{' || c == '}')
        {
            g_locCharBack = c;
            break;
        }
        TokenPush(c);
    }
    return 5;
}

// The token as a lower-case key; "" if it is not plain ASCII or too long.
void TokenAsKey(char[] out, int maxlen)
{
    out[0] = '\0';
    if (g_tokLen >= maxlen) return;
    for (int i = 0; i < g_tokLen; i++)
    {
        int c = g_tok[i];
        if (c <= 0 || c >= 0x80)
        {
            out[0] = '\0';
            return;
        }
        out[i] = CharToLower(c);
    }
    out[g_tokLen] = '\0';
}

// The token, trimmed and cut to LOC_TEXT_MAX code points, as the body of a U&'' literal: printable
// ASCII as is (' and \ doubled), everything else \XXXX or \+XXXXXX.
void TokenAsLiteral(char[] out, int maxlen)
{
    int first = 0, last = g_tokLen - 1;
    while (first <= last && g_tok[first] <= ' ') first++;
    while (last >= first && g_tok[last] <= ' ') last--;
    if (last - first + 1 > LOC_TEXT_MAX) last = first + LOC_TEXT_MAX - 1;
    int j = 0;
    for (int i = first; i <= last && j < maxlen - 10; i++)
    {
        int c = g_tok[i];
        if (c == 0) continue;
        if (c == '\'' || c == '\\')
        {
            out[j++] = c;
            out[j++] = c;
        }
        else if (c >= 0x20 && c < 0x7F)
        {
            out[j++] = c;
        }
        else if (c < 0x10000)
        {
            Format(out[j], maxlen - j, "\\%04X", c);
            j += 5;
        }
        else
        {
            Format(out[j], maxlen - j, "\\+%06X", c);
            j += 8;
        }
    }
    out[j] = '\0';
}

// Whether the condition in g_tok holds on a Windows PC client: terms joined by || and &&, each
// optionally negated with !. $WIN32 and $WINDOWS hold; every other ($X360, $PS3, $OSX, ...) not.
bool LocConditionHolds()
{
    char cond[128];
    int j = 0;
    for (int i = 0; i < g_tokLen && j < sizeof(cond) - 1; i++)
    {
        int c = g_tok[i];
        if (c > ' ' && c < 0x80) cond[j++] = CharToUpper(c);
    }
    cond[j] = '\0';

    char alts[8][128], terms[8][64];
    int nAlts = ExplodeString(cond, "||", alts, sizeof(alts), sizeof(alts[]));
    for (int a = 0; a < nAlts; a++)
    {
        int nTerms = ExplodeString(alts[a], "&&", terms, sizeof(terms), sizeof(terms[]));
        bool all = nTerms > 0;
        for (int t = 0; t < nTerms && all; t++)
        {
            bool neg = terms[t][0] == '!';
            char name[64];
            strcopy(name, sizeof(name), terms[t][neg ? 1 : 0]);
            bool holds = StrEqual(name, "$WIN32") || StrEqual(name, "$WINDOWS");
            all = holds != neg;
        }
        if (all) return true;
    }
    return false;
}

// ===================================================================================================
// Traces (issue #113): gg2_trace says which trace file belongs to this round; the trace-uploader sets
// json_key, json_bytes and uploaded_at once the file is in the bucket.
// ===================================================================================================

char g_traceRound[33], g_traceSession[33];
int  g_traceVersion, g_traceRate, g_traceBotRate;

public void Trace_OnRoundStart(const char[] traceRound, const char[] traceSession, int version, int rateHz, int botRateHz)
{
    strcopy(g_traceRound, sizeof(g_traceRound), traceRound);
    strcopy(g_traceSession, sizeof(g_traceSession), traceSession);
    g_traceVersion = version;
    g_traceRate    = rateHz;
    g_traceBotRate = botRateHz;
}

// Raised at round end, before gg2_stats2 flushes the round (at the next round_start or map end), so
// the row goes out with the round's other rows under the same key.
public void Trace_OnRoundEnd(const char[] traceRound, int humans, int bots)
{
    if (!HaveRound() || !StrEqual(traceRound, g_traceRound)) return;
    char stmt[600];
    Format(stmt, sizeof(stmt),
           " INSERT INTO trace_rounds (round_id, trace_round, trace_session, format_version, rate_hz, bot_rate_hz, humans, bots) SELECT id, '%s', '%s', %d, %d, %d, %d, %d FROM r ON CONFLICT DO NOTHING",
           g_traceRound, g_traceSession, g_traceVersion, g_traceRate, g_traceBotRate, humans, bots);
    AddStmt(stmt);
    g_traceRound[0] = '\0';
}

// ===================================================================================================
// Objective zones, captures, bots, votes, frame time, feedback (issue #113, stats_14)
//
// Everything here is written only for rounds with a person on a team (g_roundHumans), like the round
// row itself: stats_round_id would otherwise create rows for the rounds an empty server plays.
// ===================================================================================================

void StartTracking()
{
    g_cvStuckDistance = CreateConVar("gg2_stats2_stuck_distance", "32", "bot_stuck_spells: a bot that moves less than this (world units)...", _, true, 1.0);
    g_cvStuckSeconds  = CreateConVar("gg2_stats2_stuck_seconds", "15", "...for at least this many seconds of live play is stuck", _, true, 1.0);
    g_voteOptions = new ArrayList(ByteCountToCells(160));

    HookEvent("controlpoint_starttouch", Track_ZoneTouch);
    HookEvent("controlpoint_endtouch", Track_ZoneTouch);
    HookEvent("player_spawn", Track_Spawn);
    HookEvent("player_death", Track_Death);
    HookEvent("player_disconnect", Track_Disconnect, EventHookMode_Pre);
    HookEvent("weapon_fire", Track_Fire);
    HookEvent("player_hurt", Track_Hurt);
    CreateTimer(0.25, Timer_Track, _, TIMER_REPEAT);
    CreateTimer(1.0, Timer_TrackSecond, _, TIMER_REPEAT);
    RegConsoleCmd("sm_fb", Cmd_Feedback, "Send feedback about this map or round: !fb <text>");

    UserMsg um = GetUserMessageId("MapVoteStart");
    if (um != INVALID_MESSAGE_ID) HookUserMessage(um, UM_MapVoteStart);
    else LogError("[STATS2] No MapVoteStart user message: map votes are recorded without their options");

    GameData conf = new GameData("tug2.games");
    if (conf == null) return;
    DynamicDetour d;
    // Same declaration as gg2_trace's, which detours it too.
    Address resupply = conf.GetMemSig("CINSPlayer::Resupply");
    if (resupply == Address_Null)
        LogError("[STATS2] CINSPlayer::Resupply not found in gamedata tug2.games: kit changes after the spawn are not recorded");
    else
    {
        d = new DynamicDetour(resupply, CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity);
        d.AddParam(HookParamType_Bool);
        d.Enable(Hook_Pre, Detour_ResupplyPre);
        d.Enable(Hook_Post, Detour_ResupplyPost);
    }
    if ((d = VoteDetour(conf, "CMapVoting::StartVote")) != null)
    {
        d.AddParam(HookParamType_Bool);
        d.Enable(Hook_Pre, Detour_VoteStartPre);
        d.Enable(Hook_Post, Detour_VoteStartPost);
    }
    if ((d = VoteDetour(conf, "CMapVoting::RegisterVote")) != null)
    {
        d.AddParam(HookParamType_CBaseEntity);
        d.AddParam(HookParamType_Int);
        d.Enable(Hook_Pre, Detour_VoteRegister);
    }
    if ((d = VoteDetour(conf, "CMapVoting::EndVote")) != null)
    {
        d.AddParam(HookParamType_Int);
        d.Enable(Hook_Pre, Detour_VoteEnd);
    }
    delete conf;
}

DynamicDetour VoteDetour(GameData conf, const char[] name)
{
    Address addr = conf.GetMemSig(name);
    if (addr == Address_Null)
    {
        LogError("[STATS2] %s not found in gamedata tug2.games: map votes are not recorded", name);
        return null;
    }
    return new DynamicDetour(addr, CallConv_THISCALL, ReturnType_Void, ThisPointer_Address);
}

bool Tracking()
{
    return HaveRound() && !g_roundOver && !g_disabled;
}

int AliveOnTeam(int team)
{
    int n = 0;
    for (int c = 1; c <= MaxClients; c++)
        if (IsClientInGame(c) && IsPlayerAlive(c) && GetClientTeam(c) == team) n++;
    return n;
}

int CpSlot(int cp)
{
    return (cp >= 0 && cp < MAX_CP) ? cp : 0;
}

int ActivePoint()
{
    int ent = FindEntityByClassname(-1, "ins_objective_resource");
    if (ent == -1) return -1;
    return GetEntProp(ent, Prop_Send, "m_nActivePushPointIndex");
}

// The side's identity for a row: "steam_id, bot_name" values, or false when the client has neither
// (an unauthenticated person).
bool Who(int client, char[] out, int maxlen)
{
    if (IsHuman(client))
    {
        NotePlayer(g_sid[client]);
        Format(out, maxlen, "%s,NULL", g_sid[client]);
        return true;
    }
    if (client < 1 || client > MaxClients || !IsClientInGame(client) || !IsFakeClient(client)) return false;
    char name[MAX_NAME_LENGTH], q[140];
    GetClientName(client, name, sizeof(name));
    Quote(name, q, sizeof(q));
    Format(out, maxlen, "NULL,%s", q);
    return true;
}

// ---------------------------------------------------------------------------------------------------
// hits.inflictor: what dealt the damage when it was not the attacker (a grenade, rocket or cache).

void NoteInflictor(int victim, int attacker, int inflictor)
{
    g_hitInflictor[victim][0] = '\0';
    g_hitInflictorRef[victim] = (inflictor > MaxClients && IsValidEntity(inflictor)) ? EntIndexToEntRef(inflictor) : INVALID_ENT_REFERENCE;
    g_hitInflictorTick[victim] = GetGameTickCount();
    if (inflictor <= MaxClients || inflictor == attacker || !IsValidEntity(inflictor)) return;
    char cls[64];
    GetEntityClassname(inflictor, cls, sizeof(cls));
    if (StrContains(cls, "weapon_") == 0) return;
    strcopy(g_hitInflictor[victim], sizeof(g_hitInflictor[]), cls);
    g_hitInflictorTick[victim] = GetGameTickCount();
}

void InflictorOf(int victim, char[] out, int maxlen)
{
    if (g_hitInflictor[victim][0] != '\0' && g_hitInflictorTick[victim] == GetGameTickCount())
        Quote(g_hitInflictor[victim], out, maxlen);
    else
        strcopy(out, maxlen, "NULL");
}

// ---------------------------------------------------------------------------------------------------
// Round close: everything still open ends now, and the round's frame time is written.

void CloseTracking(float now)
{
    for (int c = 1; c <= MaxClients; c++)
    {
        CloseZone(c, now);
        CloseStuck(c, now);
        CloseSpawnExit(c, now);
        g_stuckSince[c] = 0.0;
    }
    if (g_roundHumans && g_perfFrames > 0)
    {
        float mean = g_perfSum / float(g_perfFrames) * 1000.0, max = g_perfMax * 1000.0;
        if (max < mean) max = mean;
        char stmt[400];
        Format(stmt, sizeof(stmt),
               " INSERT INTO round_perf (round_id, frames, frame_ms_mean, frame_ms_max, frames_over_tick, max_living_bots) SELECT id, %d, %.3f, %.3f, %d, %d FROM r ON CONFLICT DO NOTHING",
               g_perfFrames, mean, max, g_perfOver, g_perfBots);
        AddStmt(stmt);
    }
    g_perfFrames = 0;
    g_perfSum    = 0.0;
    g_perfMax    = 0.0;
    g_perfLast   = 0.0;
    g_perfOver   = 0;
    g_perfBots   = 0;
    g_capTeam    = -1;
    g_capPoint   = -1;
    for (int i = 0; i < MAX_CP; i++) g_capDone[i] = false;
}

public void OnGameFrame()
{
    if (!Tracking() || g_roundLive <= 0.0)
    {
        g_perfLast = 0.0;
        return;
    }
    float now = GetEngineTime();
    if (g_perfLast > 0.0)
    {
        float dt = now - g_perfLast;
        g_perfFrames++;
        g_perfSum += dt;
        if (dt > g_perfMax) g_perfMax = dt;
        if (dt > 1.5 * GetTickInterval()) g_perfOver++;
    }
    g_perfLast = now;
}

// ---------------------------------------------------------------------------------------------------
// Zone visits: stays in the active objective's capture zone.

public void Track_ZoneTouch(Event event, const char[] name, bool dontBroadcast)
{
    if (!Tracking()) return;
    int client = GetClientOfUserId(event.GetInt("player"));
    if (client < 1 || !IsClientInGame(client)) return;
    float now = GetEngineTime();
    if (StrEqual(name, "controlpoint_starttouch"))
    {
        int area = event.GetInt("area");
        if (area != ActivePoint() || g_zoneSince[client] > 0.0 || !IsPlayerAlive(client)) return;
        g_zoneSince[client] = now;
        g_zonePoint[client] = area;
    }
    else if (event.GetInt("area") == g_zonePoint[client])
    {
        CloseZone(client, now);
    }
}

void CloseZone(int client, float now)
{
    if (g_zoneSince[client] <= 0.0) return;
    float since = g_zoneSince[client];
    g_zoneSince[client] = 0.0;
    char who[200], team[24], start[64], end[64], stmt[600];
    if (!g_roundHumans || !IsClientInGame(client) || !Who(client, who, sizeof(who))) return;
    TeamName(GetClientTeam(client), team, sizeof(team));
    if (StrEqual(team, "NULL") || StrEqual(team, "'spectator'")) return;
    Ts(since, start, sizeof(start));
    Ts(now, end, sizeof(end));
    Format(stmt, sizeof(stmt),
           " INSERT INTO objective_zone_visits (round_id, control_point, steam_id, bot_name, team, entered_at, left_at) SELECT id, %d, %s, %s, %s, %s FROM r",
           g_zonePoint[client], who, team, start, end);
    AddStmt(stmt);
}

// ---------------------------------------------------------------------------------------------------
// Captures (polled), spawn-zone exits and the most bots alive.

public Action Timer_Track(Handle timer)
{
    if (!Tracking()) return Plugin_Continue;
    float now = GetEngineTime();
    int ent = FindEntityByClassname(-1, "ins_objective_resource");
    if (ent != -1)
    {
        int active = GetEntProp(ent, Prop_Send, "m_nActivePushPointIndex");
        if (active != g_capPoint)
        {
            for (int c = 1; c <= MaxClients; c++) CloseZone(c, now);
            g_capPoint = active;
            g_capTeam  = 0;
        }
        if (active >= 0 && active < MAX_CP && active < GetEntPropArraySize(ent, Prop_Send, "m_iCappingTeam"))
        {
            int capping = GetEntProp(ent, Prop_Send, "m_iCappingTeam", _, active);
            if (capping != g_capTeam)
            {
                if (capping >= TEAM_SECURITY && g_capTeam == 0)
                    RecordCaptureProgress(active, "start", AliveOnTeam(capping), now);
                else if (capping == 0 && g_capTeam >= TEAM_SECURITY && !g_capDone[active])
                    RecordCaptureProgress(active, "interrupted", AliveOnTeam(g_capTeam), now);
                g_capTeam = capping;
            }
        }
    }

    int bots = 0;
    for (int c = 1; c <= MaxClients; c++)
    {
        if (!IsClientInGame(c) || !IsFakeClient(c) || !IsPlayerAlive(c)) continue;
        bots++;
        if (g_exitSpawned[c] > 0.0 && g_exitLeft[c] <= 0.0 && !(GetEntProp(c, Prop_Send, "m_iPlayerFlags") & PFLAG_SPAWNZONE))
            g_exitLeft[c] = now;
    }
    if (bots > g_perfBots) g_perfBots = bots;
    return Plugin_Continue;
}

void RecordCaptureProgress(int cp, const char[] kind, int alive, float now)
{
    if (!g_roundHumans) return;
    char ts[64], stmt[300];
    Ts(now, ts, sizeof(ts));
    Format(stmt, sizeof(stmt),
           " INSERT INTO capture_progress (round_id, control_point, at, kind, attackers_alive) SELECT id, %d, %s, '%s', %d FROM r ON CONFLICT DO NOTHING",
           cp, ts, kind, alive);
    AddStmt(stmt);
}

// ---------------------------------------------------------------------------------------------------
// Bots: stuck spells and spawn exits.

public Action Timer_TrackSecond(Handle timer)
{
    if (!Tracking()) return Plugin_Continue;
    float now = GetEngineTime();
    bool live = g_roundLive > 0.0 && IsLive();
    float distance = g_cvStuckDistance.FloatValue, seconds = g_cvStuckSeconds.FloatValue;
    for (int c = 1; c <= MaxClients; c++)
    {
        if (!IsClientInGame(c) || !IsFakeClient(c) || !IsPlayerAlive(c)) continue;
        float pos[3];
        GetClientAbsOrigin(c, pos);
        if (!live || g_stuckSince[c] <= 0.0)
        {
            CloseStuck(c, now);
            g_stuckAnchor[c] = pos;
            g_stuckSince[c]  = live ? now : 0.0;
        }
        else if (GetVectorDistance(pos, g_stuckAnchor[c]) >= distance)
        {
            CloseStuck(c, now);
            g_stuckAnchor[c] = pos;
            g_stuckSince[c]  = now;
        }
        else if (!g_stuckOpen[c] && now - g_stuckSince[c] >= seconds)
        {
            g_stuckOpen[c]  = true;
            g_stuckPoint[c] = ActivePoint();
        }

        // An enemy in sight while the bot is still in its spawn zone.
        if (g_exitSpawned[c] > 0.0 && g_exitLeft[c] <= 0.0 && g_exitSeen[c] <= 0.0 && EnemyInSight(c))
            g_exitSeen[c] = now;
    }
    return Plugin_Continue;
}

bool EnemyInSight(int bot)
{
    float eye[3], target[3];
    GetClientEyePosition(bot, eye);
    int team = GetClientTeam(bot);
    for (int c = 1; c <= MaxClients; c++)
    {
        if (c == bot || !IsClientInGame(c) || !IsPlayerAlive(c)) continue;
        int other = GetClientTeam(c);
        if (other < TEAM_SECURITY || other == team) continue;
        GetClientEyePosition(c, target);
        TR_TraceRayFilter(eye, target, MASK_VISIBLE, RayType_EndPoint, Filter_NotPlayers);
        if (!TR_DidHit()) return true;
    }
    return false;
}

public bool Filter_NotPlayers(int entity, int mask)
{
    return entity > MaxClients;
}

void CloseStuck(int client, float now)
{
    if (!g_stuckOpen[client]) return;
    g_stuckOpen[client] = false;
    char who[200], start[64], end[64], cp[16] = "NULL", stmt[600];
    if (!g_roundHumans || !IsClientInGame(client) || !IsFakeClient(client) || !Who(client, who, sizeof(who))) return;
    Ts(g_stuckSince[client], start, sizeof(start));
    Ts(now, end, sizeof(end));
    if (g_stuckPoint[client] >= 0) IntToString(g_stuckPoint[client], cp, sizeof(cp));
    // who is "NULL,'name'" for a bot: only the name goes in.
    Format(stmt, sizeof(stmt),
           " INSERT INTO bot_stuck_spells (round_id, bot_name, started_at, ended_at, x, y, z, control_point) SELECT id, %s, %s, %s, %.1f, %.1f, %.1f, %s FROM r ON CONFLICT DO NOTHING",
           who[5], start, end, g_stuckAnchor[client][0], g_stuckAnchor[client][1], g_stuckAnchor[client][2], cp);
    AddStmt(stmt);
}

public void Track_Spawn(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client < 1 || !IsClientInGame(client)) return;
    float now = GetEngineTime();
    CloseZone(client, now);
    CloseStuck(client, now);
    CloseSpawnExit(client, now);
    g_stuckSince[client] = 0.0;
    if (!Tracking() || !IsFakeClient(client) || GetClientTeam(client) < TEAM_SECURITY) return;
    g_exitSpawned[client] = now;
    g_exitLeft[client]    = 0.0;
    g_exitEngaged[client] = 0.0;
    g_exitSeen[client]    = 0.0;
    char n[MAX_NAME_LENGTH], c[64], q[140];
    GetClientName(client, n, sizeof(n));
    Quote(n, g_exitName[client], sizeof(g_exitName[]));
    strcopy(g_exitClass[client], sizeof(g_exitClass[]), "NULL");
    if (ClassTemplate_Get(client, c, sizeof(c)) && c[0] != '\0')
    {
        Quote(c, q, sizeof(q));
        Format(g_exitClass[client], sizeof(g_exitClass[]), "(SELECT bot_class_id FROM bot_classes WHERE class_template = %s)", q);
        g_flushBotClasses.SetValue(c, true);
    }
}

void CloseSpawnExit(int client, float now)
{
    if (g_exitSpawned[client] <= 0.0) return;
    float spawned = g_exitSpawned[client];
    g_exitSpawned[client] = 0.0;
    if (!g_roundHumans) return;
    char sp[64], left[64] = "NULL", engaged[64] = "NULL", seen[64] = "NULL", end[64], stmt[900];
    Ts(spawned, sp, sizeof(sp));
    if (g_exitLeft[client] > 0.0) Ts(g_exitLeft[client], left, sizeof(left));
    if (g_exitEngaged[client] > 0.0) Ts(g_exitEngaged[client], engaged, sizeof(engaged));
    if (g_exitSeen[client] > 0.0) Ts(g_exitSeen[client], seen, sizeof(seen));
    Ts(now, end, sizeof(end));
    Format(stmt, sizeof(stmt),
           " INSERT INTO bot_spawn_exits (round_id, bot_name, bot_class_id, spawned_at, left_spawn_at, first_engaged_at, first_enemy_seen_at, ended_at) SELECT id, %s, %s, %s, %s, %s, %s, %s FROM r ON CONFLICT DO NOTHING",
           g_exitName[client], g_exitClass[client], sp, left, engaged, seen, end);
    AddStmt(stmt);
}

void Engaged(int client)
{
    if (client >= 1 && client <= MaxClients && g_exitSpawned[client] > 0.0 && g_exitEngaged[client] <= 0.0)
        g_exitEngaged[client] = GetEngineTime();
}

public void Track_Fire(Event event, const char[] name, bool dontBroadcast)
{
    Engaged(GetClientOfUserId(event.GetInt("userid")));
}

public void Track_Hurt(Event event, const char[] name, bool dontBroadcast)
{
    int victim = GetClientOfUserId(event.GetInt("userid")), attacker = GetClientOfUserId(event.GetInt("attacker"));
    if (attacker == victim) return;
    Engaged(victim);
    Engaged(attacker);
}

public void Track_Death(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client < 1) return;
    float now = GetEngineTime();
    CloseZone(client, now);
    CloseStuck(client, now);
    CloseSpawnExit(client, now);
    g_stuckSince[client] = 0.0;
}

public Action Track_Disconnect(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client < 1) return Plugin_Continue;
    float now = GetEngineTime();
    CloseZone(client, now);
    CloseStuck(client, now);
    CloseSpawnExit(client, now);
    g_stuckSince[client] = 0.0;
    g_fbLast[client] = 0.0;
    return Plugin_Continue;
}

// ---------------------------------------------------------------------------------------------------
// The end-of-map vote. StartVote opens it and sends MapVoteStart (a count byte, then "map mode"
// strings, index 0 first); RegisterVote is each ballot; EndVote(winner) closes it: a map index, -1 this
// map again, -4 nobody voted (the game then starts another vote). An admin map change leaves it open:
// it is closed as cut_short at map end.

public Action UM_MapVoteStart(UserMsg msg_id, BfRead msg, const int[] players, int playersNum, bool reliable, bool init)
{
    g_voteOptions.Clear();
    int count = msg.ReadByte();
    char option[160];
    for (int i = 0; i < count && msg.BytesLeft > 0; i++)
    {
        msg.ReadString(option, sizeof(option));
        g_voteOptions.PushString(option);
    }
    if (g_voteOpen) WriteVoteOptions();
    return Plugin_Continue;
}

public MRESReturn Detour_VoteStartPre(Address self, DHookParam p)
{
    if (g_voteOpen) CutShortVote();
    g_voteOptions.Clear();
    return MRES_Ignored;
}

public MRESReturn Detour_VoteStartPost(Address self, DHookParam p)
{
    if (!HaveRound() || !g_roundHumans || g_disabled) return MRES_Ignored;
    g_voteStarted = GetEngineTime();
    char ts[64], stmt[600];
    Ts(g_voteStarted, ts, sizeof(ts));
    Format(g_voteKey, sizeof(g_voteKey),
           "(SELECT vote_id FROM map_votes WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r)) AND started_at = %s)", ts);
    Format(stmt, sizeof(stmt),
           " INSERT INTO map_votes (map_run_id, started_at) SELECT map_run_id, %s FROM rounds WHERE round_id = (SELECT id FROM r) ON CONFLICT DO NOTHING", ts);
    AddStmt(stmt);
    g_voteOpen = true;
    if (g_voteOptions.Length > 0) WriteVoteOptions();
    return MRES_Ignored;
}

void WriteVoteOptions()
{
    char option[160], map[160], mode[64], qmap[340], qmode[140], values[STMT_MAX / 2] = "", stmt[STMT_MAX];
    for (int i = 0; i < g_voteOptions.Length; i++)
    {
        g_voteOptions.GetString(i, option, sizeof(option));
        int space = FindCharInString(option, ' ', true);
        if (space <= 0) continue;
        strcopy(map, space + 1 < sizeof(map) ? space + 1 : sizeof(map), option);
        strcopy(mode, sizeof(mode), option[space + 1]);
        if (map[0] == '\0' || mode[0] == '\0') continue;
        Quote(map, qmap, sizeof(qmap));
        Quote(mode, qmode, sizeof(qmode));
        Format(stmt, sizeof(stmt), "INSERT INTO maps (map_name) VALUES (%s) ON CONFLICT DO NOTHING", qmap);
        AddPlain(stmt);
        Format(stmt, sizeof(stmt), "INSERT INTO game_modes (game_mode) VALUES (%s) ON CONFLICT DO NOTHING", qmode);
        AddPlain(stmt);
        if (strlen(values) + strlen(qmap) + strlen(qmode) + 32 >= sizeof(values)) break;
        Format(values, sizeof(values), "%s%s(%d,%s,%s)", values, values[0] ? "," : "", i, qmap, qmode);
    }
    g_voteOptions.Clear();
    if (values[0] == '\0') return;
    Format(stmt, sizeof(stmt),
           ", k AS (SELECT %s AS id) INSERT INTO map_vote_options (vote_id, option_index, map_name, game_mode) SELECT k.id, v.i, v.m, v.g FROM k, (VALUES %s) v(i, m, g) WHERE k.id IS NOT NULL ON CONFLICT DO NOTHING",
           g_voteKey, values);
    AddStmt(stmt);
}

public MRESReturn Detour_VoteRegister(Address self, DHookParam p)
{
    if (!g_voteOpen || p.IsNull(1)) return MRES_Ignored;
    int client = p.Get(1), option = p.Get(2);
    if (!IsHuman(client)) return MRES_Ignored;
    NotePlayer(g_sid[client]);
    char ts[64], stmt[1400];
    Ts(GetEngineTime(), ts, sizeof(ts));
    if (option < 0)
    {
        // A special option (this map again, random, ...): a row with no map, so the ballot can name it.
        Format(stmt, sizeof(stmt),
               ", k AS (SELECT %s AS id) INSERT INTO map_vote_options (vote_id, option_index) SELECT id, %d FROM k WHERE id IS NOT NULL ON CONFLICT DO NOTHING",
               g_voteKey, option);
        AddStmt(stmt);
    }
    // Only for an option that was recorded: a ballot never fails the flush.
    Format(stmt, sizeof(stmt),
           ", k AS (SELECT %s AS id) INSERT INTO map_vote_ballots (vote_id, option_index, steam_id, voted_at) SELECT k.id, %d, %s, %s FROM k WHERE EXISTS (SELECT 1 FROM map_vote_options o WHERE o.vote_id = k.id AND o.option_index = %d) ON CONFLICT DO NOTHING",
           g_voteKey, option, g_sid[client], ts, option);
    AddStmt(stmt);
    return MRES_Ignored;
}

public MRESReturn Detour_VoteEnd(Address self, DHookParam p)
{
    if (!g_voteOpen) return MRES_Ignored;
    int winner = p.Get(1);
    char result[16], option[16] = "NULL", ts[64], stmt[900];
    if (winner >= 0)
    {
        strcopy(result, sizeof(result), "map");
        IntToString(winner, option, sizeof(option));
    }
    else if (winner == -1) strcopy(result, sizeof(result), "same_map");
    else if (winner == -4) strcopy(result, sizeof(result), "no_votes");
    else
    {
        // Not seen on the test server: left open, closed as cut_short at map end.
        LogMessage("[STATS2] Map vote ended with unknown result %d", winner);
        return MRES_Ignored;
    }
    g_voteOpen = false;
    Ts(GetEngineTime(), ts, sizeof(ts));
    Format(stmt, sizeof(stmt),
           " UPDATE map_votes SET ended_at = %s, result = '%s', winner_option = %s WHERE vote_id = %s AND result IS NULL",
           ts, result, option, g_voteKey);
    AddStmt(stmt);
    return MRES_Ignored;
}

void CutShortVote()
{
    if (!g_voteOpen) return;
    g_voteOpen = false;
    if (!HaveRound()) return;
    char stmt[600];
    Format(stmt, sizeof(stmt), " UPDATE map_votes SET result = 'cut_short' WHERE vote_id = %s AND result IS NULL", g_voteKey);
    AddStmt(stmt);
}

// ---------------------------------------------------------------------------------------------------
// Admin actions (issue #121): everything a plugin logs with LogAction against a human player - slay,
// ignite, slap, kick, mute, rename and the rest, from a command or the admin menu. Stock SourceMod logs
// one line per target, "<admin>" <verb> "<target>" (<details>), so the verb is the action.

// Finds the next %L identity in a log line: name<userid><authid><team>, by convention in quotes. Since a
// name may contain anything, the three bracketed fields are what is matched. start/end bound it with its
// quotes. (gg2_admin_logger parses the same way.)
static bool FindLogIdentity(const char[] msg, int from, int &start, int &end)
{
    int len = strlen(msg);
    for (int i = from; i < len; i++)
    {
        if (msg[i] != '<') continue;
        int p = i + 1, digits = 0;
        while (p < len && msg[p] >= '0' && msg[p] <= '9')
        {
            p++;
            digits++;
        }
        if (digits == 0 || p >= len || msg[p] != '>') continue;
        p++;
        int fields = 0;
        for (; fields < 2; fields++)
        {
            if (p >= len || msg[p] != '<') break;
            p++;
            while (p < len && msg[p] != '>') p++;
            if (p >= len) break;
            p++;
        }
        if (fields < 2) continue;

        start = i;
        for (int q = i - 1; q >= from; q--)
        {
            if (msg[q] == '"')
            {
                start = q;
                break;
            }
        }
        end = p;
        if (start != i && end < len && msg[end] == '"') end++;
        return true;
    }
    return false;
}

// Cuts s to at most maxBytes on a UTF-8 character boundary.
static void CutUtf8(char[] s, int maxBytes)
{
    if (strlen(s) <= maxBytes) return;
    int cut = maxBytes;
    while (cut > 0 && (s[cut] & 0xc0) == 0x80) cut--;
    s[cut] = '\0';
}

// A death caused by an admin action is found where it happens, not guessed from times:
//  - Slay and slap log their line and then, in the same call, kill: ForcePlayerSuicide / SlapPlayer
//    fire player_death before control returns. A death in the tick of an action on the player is
//    that action's ('during_action').
//  - Ignite (IgniteEntity) makes an entityflame, puts it in the player's m_hEffectEntity, and logs
//    right after. That flame is the action's; a death whose killing blow's inflictor is that flame
//    is the action's ('admin_flame'). A molotov's or a spreading fire's flame (gg2_burn) is not.
//    Igniting a player already on fire makes no new flame (the engine keeps the one they have), so
//    their death stays with whatever lit them first.
// TimeBomb and FireBomb go off later in funcommands' own timer without logging, so their deaths
// can't be told from any other and aren't linked.
// All of this was confirmed on the test server with bots (2026-12-16): sm_slay and sm_slap deaths in
// the action's tick, sm_burn's flame made in its tick and the inflictor of the burning death, a second
// sm_burn reusing the first flame, and players set alight by gg2_burn's spreading not linked.
void NoteAdminAction(int target, const char[] ts)
{
    int tick = GetGameTickCount();
    strcopy(g_adminActTs[target], sizeof(g_adminActTs[]), ts);
    g_adminActTick[target] = tick;
    int flame = GetEntPropEnt(target, Prop_Data, "m_hEffectEntity");
    if (flame > MaxClients && flame <= 2048 && g_flameCreatedTick[flame] == tick)
    {
        char cls[32];
        GetEntityClassname(flame, cls, sizeof(cls));
        if (StrEqual(cls, "entityflame"))
        {
            g_adminFlameRef[target] = EntIndexToEntRef(flame);
            strcopy(g_adminFlameTs[target], sizeof(g_adminFlameTs[]), ts);
        }
    }
}

// cause and ts for a death of victim: 'during_action' or 'admin_flame' and the action's acted_at, or
// empty. Clears the victim's admin flame: it goes out with the death.
void AdminDeathCause(int victim, char cause[24], char ts[64])
{
    cause[0] = '\0';
    if (victim < 1 || victim > MaxClients) return;
    int tick = GetGameTickCount();
    if (g_adminActTick[victim] == tick)
    {
        strcopy(cause, 24, "during_action");
        strcopy(ts, 64, g_adminActTs[victim]);
    }
    else if (g_adminFlameRef[victim] != INVALID_ENT_REFERENCE && g_hitInflictorTick[victim] == tick
             && g_hitInflictorRef[victim] == g_adminFlameRef[victim])
    {
        strcopy(cause, 24, "admin_flame");
        strcopy(ts, 64, g_adminFlameTs[victim]);
    }
    g_adminFlameRef[victim] = INVALID_ENT_REFERENCE;
}

public Action OnLogAction(Handle source, Identity ident, int client, int target, const char[] message)
{
    if (target < 1 || target > MaxClients || !IsClientInGame(target) || message[0] == '\0') return Plugin_Continue;
    char ts[64];
    Ts(GetEngineTime(), ts, sizeof(ts));
    NoteAdminAction(target, ts);
    // Humans by SteamID, bots by name (#123: a bot's slay is linked to its death too). A human not yet
    // authenticated has neither.
    bool targetHuman = IsHuman(target);
    if (g_disabled || (!targetHuman && !IsFakeClient(target))) return Plugin_Continue;

    char plugin[PLATFORM_MAX_PATH];
    switch (ident)
    {
        case Identity_Plugin: GetPluginFilename(source, plugin, sizeof(plugin));
        case Identity_Extension: strcopy(plugin, sizeof(plugin), "extension");
        default: strcopy(plugin, sizeof(plugin), "core");
    }
    CutUtf8(plugin, 128);

    // The verb between the first two identities, and what follows the second without its parentheses.
    char action[256], details[512];
    int s1, e1, s2, e2;
    if (FindLogIdentity(message, 0, s1, e1) && FindLogIdentity(message, e1, s2, e2))
    {
        int n = s2 - e1 + 1;
        strcopy(action, n < sizeof(action) ? n : sizeof(action), message[e1]);
        TrimString(action);
        strcopy(details, sizeof(details), message[e2]);
        TrimString(details);
        int dlen = strlen(details);
        if (dlen >= 2 && details[0] == '(' && details[dlen - 1] == ')')
        {
            details[dlen - 1] = '\0';
            char inner[sizeof(details)];
            strcopy(inner, sizeof(inner), details[1]);
            TrimString(inner);
            strcopy(details, sizeof(details), inner);
        }
    }
    CutUtf8(action, 128);
    CutUtf8(details, 511);
    char line[513];
    strcopy(line, sizeof(line), message);
    CutUtf8(line, 512);

    char admin[24] = "NULL", sid[24] = "NULL", bot[140] = "NULL", qplugin[300], qaction[300], qdetails[1100], qline[1100], stmt[3072];
    if (IsHuman(client))
    {
        strcopy(admin, sizeof(admin), g_sid[client]);
        NotePlayer(g_sid[client]);
    }
    if (targetHuman)
    {
        strcopy(sid, sizeof(sid), g_sid[target]);
        NotePlayer(g_sid[target]);
    }
    else
    {
        char name[MAX_NAME_LENGTH];
        GetClientName(target, name, sizeof(name));
        Quote(name, bot, sizeof(bot));
    }
    Quote(plugin, qplugin, sizeof(qplugin));
    QuoteOrNull(action, qaction, sizeof(qaction));
    QuoteOrNull(details, qdetails, sizeof(qdetails));
    Quote(line, qline, sizeof(qline));

    if (HaveRound() && g_roundHumans)
    {
        Format(stmt, sizeof(stmt),
               " INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, target_bot_name, plugin, action, details, message)"
             ... " SELECT %s, id, %s, %s, %s, %s, %s, %s, %s FROM r ON CONFLICT DO NOTHING",
               ts, admin, sid, bot, qplugin, qaction, qdetails, qline);
        AddStmt(stmt);
    }
    else
    {
        Format(stmt, sizeof(stmt),
               "INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, target_bot_name, plugin, action, details, message)"
             ... " VALUES (%s, NULL, %s, %s, %s, %s, %s, %s, %s) ON CONFLICT DO NOTHING",
               ts, admin, sid, bot, qplugin, qaction, qdetails, qline);
        AddPlain(stmt);
    }
    // Never Plugin_Handled: Core's own log and gg2_admin_logger's Discord post must still happen.
    return Plugin_Continue;
}

// ---------------------------------------------------------------------------------------------------
// !fb: free-text feedback with where the player stood and looked.

public Action Cmd_Feedback(int client, int args)
{
    if (client < 1) return Plugin_Handled;
    if (!IsHuman(client) || g_disabled)
    {
        ReplyToCommand(client, "[SM] Feedback can't be recorded right now.");
        return Plugin_Handled;
    }
    char body[512];
    GetCmdArgString(body, sizeof(body));
    StripQuotes(body);
    TrimString(body);
    if (body[0] == '\0')
    {
        ReplyToCommand(client, "[SM] Usage: !fb <your feedback about this map or round>");
        return Plugin_Handled;
    }
    float now = GetEngineTime();
    if (g_fbLast[client] > 0.0 && now - g_fbLast[client] < 30.0)
    {
        ReplyToCommand(client, "[SM] Please wait a little before sending more feedback.");
        return Plugin_Handled;
    }
    g_fbLast[client] = now;
    // At most 256 bytes (so at most 256 characters), cut on a UTF-8 character boundary.
    if (strlen(body) > 256)
    {
        int cut = 256;
        while (cut > 0 && (body[cut] & 0xc0) == 0x80) cut--;
        body[cut] = '\0';
    }
    char qbody[1100], ts[64], pos[160] = "NULL, NULL, NULL, NULL, NULL", stmt[1500];
    Quote(body, qbody, sizeof(qbody));
    Ts(now, ts, sizeof(ts));
    if (IsPlayerAlive(client) && GetClientTeam(client) >= TEAM_SECURITY)
    {
        float o[3], a[3];
        GetClientAbsOrigin(client, o);
        GetClientEyeAngles(client, a);
        float pitch = a[0] > 180.0 ? a[0] - 360.0 : a[0];
        Format(pos, sizeof(pos), "%.1f, %.1f, %.1f, %.1f, %.1f", o[0], o[1], o[2], a[1], pitch);
    }
    NotePlayer(g_sid[client]);
    if (HaveRound() && g_roundHumans)
    {
        Format(stmt, sizeof(stmt),
               " INSERT INTO player_feedback (steam_id, at, round_id, x, y, z, yaw, pitch, body) SELECT %s, %s, id, %s, %s FROM r ON CONFLICT DO NOTHING",
               g_sid[client], ts, pos, qbody);
        AddStmt(stmt);
    }
    else
    {
        Format(stmt, sizeof(stmt),
               "INSERT INTO player_feedback (steam_id, at, round_id, x, y, z, yaw, pitch, body) VALUES (%s, %s, NULL, %s, %s) ON CONFLICT DO NOTHING",
               g_sid[client], ts, pos, qbody);
        AddPlain(stmt);
    }
    ReplyToCommand(client, "[SM] Thanks, your feedback was recorded.");
    return Plugin_Handled;
}
