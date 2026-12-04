//(C) 2020 rrrfffrrr <rrrfffrrr@naver.com>

#pragma semicolon 1
#pragma newdecls required

public Plugin myinfo =
{
    name        = "[INS] Fire support - Enhanced",
    author      = "rrrfffrrr, zachm",
    description = "Fire support with multiple weapons, database stats, Discord integration, translations, and immersive artillery sound effects",
    version     = "1.4.0",
    url         = "https://github.com/solidDoWant/tug2/tree/master/plugins/sourcemod"
};

#include <sourcemod>
#include <datapack>
#include <float>
#include <sdktools>
#include <sdktools_trace>
#include <sdktools_functions>
#include <sdkhooks>
#include <timers>
#include <morecolors>
#include <discord>
#undef REQUIRE_PLUGIN
#include <gg2_hint>
#include <gg2_stats>
#define REQUIRE_PLUGIN

const int   TEAM_SPECTATE     = 1;
const int   TEAM_SECURITY     = 2;
const int   TEAM_INSURGENT    = 3;

const float MATH_PI           = 3.14159265359;

const int   MAX_SUPPORT_TYPES = 10;

float       UP_VECTOR[3]      = { -90.0, 0.0, 0.0 };
float       DOWN_VECTOR[3]    = { 90.0, 0.0, 0.0 };

Handle      cGameConfig;
Handle      fCreateRocket;

int         gBeamSprite;

// Database integration for stat tracking
Database    g_Database = null;

// Special sound names to refer to a random sound from one of the arrays
// These require workshop item 2983737308 (TUG WW2 Sounds)
#define SOUND_REQUEST_ARTILLERY "#request_artillery_sound"
char requestArtillerySoundFmt[] = "m777/requestartillery/requestartillery%d.ogg";
int  requestArtillerySoundCount = 12;

#define SOUND_INVALID_ARTILLERY "#invalid_artillery_sound"
char          invalidArtillerySoundFmt[] = "m777/invalid/invalidtarget%d.ogg";
int           invalidArtillerySoundCount = 5;

char          distantArtillerySound[]    = "tug/arty_distant_1.wav";

// Global forward for other plugins to hook fire support calls
GlobalForward FireSupportCalledForward;
GlobalForward StatsCallResultForward, StatsRefundForward, StatsShellForward;    // gg2_stats2 and gg2_trace (include/gg2_stats.inc)

// Support type configuration
enum struct SupportType
{
    char  weapon[64];
    float spread;
    int   shells;
    float delay;
    float duration;          // Total time for all shells to land
    float jitter;            // Random variance in time between shells (0.0 to 1.0)
    char  projectile[64];    // Projectile type to spawn
    char  throwSound[PLATFORM_MAX_PATH];
    char  successSound[PLATFORM_MAX_PATH];
    char  failSound[PLATFORM_MAX_PATH];
    char  successMessage[256];
    char  failMessage[256];
    char  projectileMessage[256];    // Message displayed when each projectile fires
    char  completionMessage[256];    // Message displayed when fire support completes (format: {kills} {player_name})
    int   securityCount;             // Usage limit for Security team (0 = unlimited)
    float securityDelay;             // Cooldown for Security team
    int   insurgentCount;            // Usage limit for Insurgent team (0 = unlimited)
    float insurgentDelay;            // Cooldown for Insurgent team
    bool  spawnSmoke;                // Whether to spawn smoke on impact
    char  smokeType[64];             // Type of smoke grenade to spawn (e.g., "smokegrenade_projectile")
    char  discordMessage[256];       // Discord notification message (empty = no notification)

    // How a call of this type sets the caller's per-player cooldown (issue #17). Constant: always
    // player_cooldown. Polynomial: player_cooldown * x^exponent, x = the caller's calls of this
    // type so far this round including this one, capped at playerCooldownMax (0 = no cap).
    bool  playerCooldownPolynomial;
    float playerCooldownExponent;
    float playerCooldownMax;
}

SupportType gSupportTypes[MAX_SUPPORT_TYPES];
int         gNumSupportTypes;

// Per-player cooldown shared by every support type ("player_cooldown" at the top of the config).
// A support type with "player_cooldown_scaling" "polynomial" lengthens it with each call the player
// makes of that type in the round; see GetPlayerCooldown.
// Unlike the per-team limits it starts when the marker is thrown, not when it lands, so one player
// cannot get several strikes in flight by throwing markers before the first one pops.
float       gPlayerCooldown;
float       gPlayerNextCall[MAXPLAYERS + 1];    // GetGameTime() at which the player may call again
int         gPlayerCalls[MAXPLAYERS + 1][MAX_SUPPORT_TYPES];    // Calls this round, per type; drives polynomial cooldowns

ConVar      gCvarClass;
ConVar      gCvarEnableCmd;
ConVar      gCvarEnableWeapon;
ConVar      gCvarTeamDamageScale;
ConVar      gCvarSpectatorMessages;
ConVar      gCvarSkySearchRadius;
ConVar      gCvarSkySearchRings;
ConVar      gCvarSkySearchPoints;

bool        IsEnabled[MAXPLAYERS + 1];
bool        IsEnabledTeam[4][MAX_SUPPORT_TYPES];            // [team][supportType] - per-type cooldown tracking
int         CountAvailableSupport[4][MAX_SUPPORT_TYPES];    // [team][supportType]
float       gTeamReadyAt[4][MAX_SUPPORT_TYPES];             // [team][supportType] - GetGameTime() IsEnabledTeam turns back on

// Active fire support tracking
// Note: Entity references accumulate during the round as entities are created.
// When entities die naturally (rockets explode, smoke dissipates), the references
// remain in the arrays until round cleanup. This is intentional - the memory cost
// is negligible (~4 bytes per reference, typically <1KB per round), and using
// OnEntityDestroyed() to clean eagerly would add ~1000 callbacks/second overhead.
// Arrays are cleared on round start, which is sufficient for normal gameplay.
ArrayList   gActiveRockets;          // List of active rocket entity references
ArrayList   gActiveSmokeGrenades;    // List of active smoke grenade entity references
int         gCurrentRound;           // Current round number, incremented on each round_start

// Pending fire support triggered by grenades
// Stores DataPacks indexed by grenade entity index
// Fire support triggers when grenade detonates (grenade_detonate event)
Handle      gPendingFireSupport[2048];    // Max entities = 2048

// Fire support target offset
// Raises the target point above ground level to ensure proper sky tracing and avoid ground clipping
// 20 units ≈ 15 inches (38cm) - roughly knee height, well above ground but below player center
const float FIRE_SUPPORT_HEIGHT_OFFSET = 20.0;

// Fire support kill tracking
// Maps rocket entity index to fire support info (client, supportType, sessionIndex)
// Used to attribute kills to the correct fire support session and track kill counts
Handle      gRocketFireSupportInfo[2048];    // DataPack: client, supportType, sessionIndex

// Active fire support sessions
// Tracks ongoing fire support calls to count kills
// Structure: ArrayList of DataPacks containing: client, team, supportType, enemyKills, friendlyKills, roundNumber
ArrayList   gActiveFireSupport;

public void OnPluginStart()
{
    cGameConfig = LoadGameConfigFile("insurgency.games");
    if (cGameConfig == INVALID_HANDLE)
    {
        SetFailState("Fatal Error: Missing File \"insurgency.games\"!");
    }

    StartPrepSDKCall(SDKCall_Static);
    PrepSDKCall_SetFromConf(cGameConfig, SDKConf_Signature, "CBaseRocketMissile::CreateRocketMissile");
    PrepSDKCall_AddParameter(SDKType_CBasePlayer, SDKPass_Pointer);
    PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);
    PrepSDKCall_AddParameter(SDKType_Vector, SDKPass_ByRef);
    PrepSDKCall_AddParameter(SDKType_QAngle, SDKPass_ByRef);
    PrepSDKCall_SetReturnInfo(SDKType_CBaseEntity, SDKPass_ByValue);
    fCreateRocket = EndPrepSDKCall();
    if (fCreateRocket == INVALID_HANDLE)
    {
        SetFailState("Fatal Error: Unable to find CBaseRocketMissile::CreateRocketMissile");
    }

    // ConVars
    gCvarClass        = CreateConVar("sm_firesupport_class", "", "Set fire support specialist class. Leave empty to allow all classes.", FCVAR_PROTECTED);
    gCvarEnableCmd    = CreateConVar("sm_firesupport_enable_cmd", "0", "Player can call fire support using sm_firesupport_call.", FCVAR_PROTECTED);
    gCvarEnableWeapon = CreateConVar("sm_firesupport_enable_weapon", "1", "Player can call fire support using weapon.", FCVAR_PROTECTED);
    gCvarTeamDamageScale = CreateConVar("sm_firesupport_team_damage_scale", "0.5", "Multiplier applied to fire support damage dealt to the caller's own team. 1.0 = no reduction.", FCVAR_PROTECTED, true, 0.0, true, 1.0);
    gCvarSpectatorMessages = CreateConVar("sm_firesupport_spectator_messages", "1", "Spectators also see fire support messages, whichever team called it. Off restores the strictly team-only behaviour.", FCVAR_PROTECTED, true, 0.0, true, 1.0);
    gCvarSkySearchRadius = CreateConVar("sm_firesupport_sky_search_radius", "256.0", "If the marker itself has no sky overhead, search out to this radius for a spot that does. 0 = only check directly above, the old behaviour.", FCVAR_PROTECTED, true, 0.0, true, 1024.0);
    gCvarSkySearchRings = CreateConVar("sm_firesupport_sky_search_rings", "2", "How many rings of samples to try between the marker and the search radius.", FCVAR_PROTECTED, true, 1.0, true, 8.0);
    gCvarSkySearchPoints = CreateConVar("sm_firesupport_sky_search_points", "8", "Samples per ring. Total traces on a failed centre check is rings x points.", FCVAR_PROTECTED, true, 1.0, true, 32.0);

    AutoExecConfig(true, "firesupport");

    RegConsoleCmd("sm_firesupport_call", CmdCallFS, "Call fire support where you looking at.", 0);
    RegAdminCmd("sm_firesupport_ad_call", CmdCallAFS, 0);
    RegAdminCmd("sm_firesupport_reload", CmdReloadConfig, ADMFLAG_CONFIG, "Reload fire support configuration");

    HookEvent("weapon_fire", Event_WeaponFire);
    HookEvent("round_start", Event_RoundStart);
    HookEvent("player_pick_squad", Event_PlayerPickSquad);
    HookEvent("player_death", Event_PlayerDeath);
    HookEvent("grenade_thrown", Event_GrenadeThrown);
    HookEvent("grenade_detonate", Event_GrenadeDetonate);

    CreateTimer(0.5, Timer_ShowStatus, _, TIMER_REPEAT);

    // Database connection for stat tracking
    Database.Connect(OnDatabaseConnected, "insurgency-stats");

    // Create global forward for other plugins
    FireSupportCalledForward = new GlobalForward(
        "OnFireSupportCalled",
        ET_Event,
        Param_Cell,    // client
        Param_Cell,    // team
        Param_Cell     // supportType
    );

    StatsCallResultForward = new GlobalForward("FireSupport_OnCallResult", ET_Ignore, Param_Cell, Param_String, Param_Array, Param_Cell, Param_String);
    StatsRefundForward     = new GlobalForward("FireSupport_OnRefund", ET_Ignore, Param_Cell);
    StatsShellForward      = new GlobalForward("FireSupport_OnShell", ET_Ignore, Param_Cell, Param_String, Param_Cell);

    // Load translations
    LoadTranslations("firesupport.phrases");

    // Initialize tracking arrays
    gActiveRockets       = new ArrayList();
    gActiveSmokeGrenades = new ArrayList();
    gActiveFireSupport   = new ArrayList();
    gCurrentRound        = 0;

    // Initialize pending fire support and rocket tracking arrays
    for (int i = 0; i < sizeof(gPendingFireSupport); i++)
    {
        gPendingFireSupport[i]    = null;
        gRocketFireSupportInfo[i] = null;
    }

    InitSupportCount();
    LoadSupportConfig();

    // Hook clients that are already in game, in case the plugin was loaded mid-map
    for (int client = 1; client <= MaxClients; client++)
    {
        if (IsClientInGame(client))
        {
            SDKHook(client, SDKHook_OnTakeDamage, OnClientTakeDamage);
        }
    }
}

public void OnMapStart()
{
    gBeamSprite = PrecacheModel("sprites/laserbeam.vmt");
    PrecacheSounds();

    // Clear tracking arrays on map start (arrays are already initialized in OnPluginStart)
    if (gActiveRockets != null)
    {
        gActiveRockets.Clear();
    }
    if (gActiveSmokeGrenades != null)
    {
        gActiveSmokeGrenades.Clear();
    }
    gCurrentRound = 0;

    // Game time restarts with the map, so stale deadlines would block for the rest of the new one
    ResetPlayerCooldowns();

    // Clear pending fire support
    for (int i = 0; i < sizeof(gPendingFireSupport); i++)
    {
        if (gPendingFireSupport[i] != null)
        {
            delete gPendingFireSupport[i];
            gPendingFireSupport[i] = null;
        }
    }

    // Check if database connection is ready
    if (g_Database == null)
    {
        LogMessage("[FireSupport] Database unavailable at map start, attempting reconnection...");
        ReconnectDatabase();
    }
}

public void OnEntityDestroyed(int entity)
{
    // Check if this entity has pending fire support
    if (entity >= 0 && entity < sizeof(gPendingFireSupport))
    {
        if (gPendingFireSupport[entity] != null)
        {
            // Grenade destroyed before detonating (e.g., hit by explosion, removed by game)
            // Clean up without triggering fire support, and hand back the thrower's cooldown
            DataPack pack = view_as<DataPack>(gPendingFireSupport[entity]);
            pack.Reset();
            int client      = pack.ReadCell();
            pack.ReadCell();    // team
            int supportType = pack.ReadCell();
            SendStatsCallResult(client, supportType, NULL_VECTOR, false, "marker_destroyed");
            RefundPlayerCall(client, supportType);
            delete pack;
            gPendingFireSupport[entity] = null;
        }
    }

    // Check if this entity has rocket fire support info
    if (entity >= 0 && entity < sizeof(gRocketFireSupportInfo))
    {
        if (gRocketFireSupportInfo[entity] != null)
        {
            // Rocket destroyed, clean up the associated info
            DataPack pack = view_as<DataPack>(gRocketFireSupportInfo[entity]);
            delete pack;
            gRocketFireSupportInfo[entity] = null;
        }
    }

    // Note: Fire support is triggered by Event_GrenadeDetonate when grenade detonates,
    // not by entity destruction. This handler just cleans up if grenade is destroyed prematurely.
}

public void OnClientConnected(int client)
{
    IsEnabled[client]       = false;
    gPlayerNextCall[client] = 0.0;
    for (int i = 0; i < MAX_SUPPORT_TYPES; i++)
        gPlayerCalls[client][i] = 0;
}

public void OnClientPutInServer(int client)
{
    SDKHook(client, SDKHook_OnTakeDamage, OnClientTakeDamage);
}

// Scale down fire support damage dealt to the caller's own team.
// Artillery lands on top of a moving squad often enough that full friendly fire damage is a
// bigger source of teamkills than enemy fire; the strike itself is left at full strength
// against the other team.
public Action OnClientTakeDamage(int victim, int &attacker, int &inflictor, float &damage, int &damagetype)
{
    float scale = gCvarTeamDamageScale.FloatValue;
    if (scale >= 1.0) return Plugin_Continue;

    if (!IsFireSupportProjectile(inflictor)) return Plugin_Continue;

    if (!ValidateClient(victim) || !ValidateClient(attacker)) return Plugin_Continue;
    if (GetClientTeam(victim) != GetClientTeam(attacker)) return Plugin_Continue;

    damage *= scale;
    return Plugin_Changed;
}

// Returns true if the entity is a projectile spawned by fire support.
// Rockets that are still tracked are matched by entity index; the classname check covers
// projectiles whose tracking info has already been cleaned up.
bool IsFireSupportProjectile(int entity)
{
    if (entity <= MaxClients || !IsValidEntity(entity)) return false;

    if (entity < sizeof(gRocketFireSupportInfo) && gRocketFireSupportInfo[entity] != null) return true;

    char classname[64];
    if (!GetEntityClassname(entity, classname, sizeof(classname))) return false;

    for (int i = 0; i < gNumSupportTypes; i++)
    {
        if (gSupportTypes[i].projectile[0] == '\0') continue;
        if (StrEqual(classname, gSupportTypes[i].projectile, false)) return true;
    }

    return false;
}

void LoadSupportConfig()
{
    char configPath[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, configPath, sizeof(configPath), "configs/firesupport.cfg");

    KeyValues kv = new KeyValues("FireSupport");

    if (!kv.ImportFromFile(configPath))
    {
        LogError("Failed to load config file: %s - Creating default config", configPath);
        CreateDefaultConfig(configPath);
        delete kv;
        kv = new KeyValues("FireSupport");
        kv.ImportFromFile(configPath);
    }

    gNumSupportTypes = 0;

    gPlayerCooldown  = kv.GetFloat("player_cooldown", 0.0);
    LogMessage("Per-player cooldown: %.1fs", gPlayerCooldown);

    if (kv.GotoFirstSubKey())
    {
        do
        {
            if (gNumSupportTypes >= MAX_SUPPORT_TYPES)
            {
                LogError("Maximum support types (%d) reached, ignoring remaining entries", MAX_SUPPORT_TYPES);
                break;
            }

            kv.GetString("weapon", gSupportTypes[gNumSupportTypes].weapon, 64, "");
            gSupportTypes[gNumSupportTypes].spread   = kv.GetFloat("spread", 800.0);
            gSupportTypes[gNumSupportTypes].shells   = kv.GetNum("shells", 20);
            gSupportTypes[gNumSupportTypes].delay    = kv.GetFloat("delay", 10.0);
            gSupportTypes[gNumSupportTypes].duration = kv.GetFloat("duration", 20.0);
            gSupportTypes[gNumSupportTypes].jitter   = kv.GetFloat("jitter", 0.0);
            kv.GetString("projectile", gSupportTypes[gNumSupportTypes].projectile, 64, "rocket_rpg7");
            kv.GetString("throw_sound", gSupportTypes[gNumSupportTypes].throwSound, PLATFORM_MAX_PATH, "");
            kv.GetString("success_sound", gSupportTypes[gNumSupportTypes].successSound, PLATFORM_MAX_PATH, "");
            kv.GetString("fail_sound", gSupportTypes[gNumSupportTypes].failSound, PLATFORM_MAX_PATH, "");
            kv.GetString("success_message", gSupportTypes[gNumSupportTypes].successMessage, 256, "");
            kv.GetString("fail_message", gSupportTypes[gNumSupportTypes].failMessage, 256, "");
            kv.GetString("projectile_message", gSupportTypes[gNumSupportTypes].projectileMessage, 256, "");
            kv.GetString("completion_message", gSupportTypes[gNumSupportTypes].completionMessage, 256, "");
            gSupportTypes[gNumSupportTypes].securityCount  = kv.GetNum("security_count", 0);
            gSupportTypes[gNumSupportTypes].securityDelay  = kv.GetFloat("security_delay", 0.0);
            gSupportTypes[gNumSupportTypes].insurgentCount = kv.GetNum("insurgent_count", 0);
            gSupportTypes[gNumSupportTypes].insurgentDelay = kv.GetFloat("insurgent_delay", 0.0);
            gSupportTypes[gNumSupportTypes].spawnSmoke     = view_as<bool>(kv.GetNum("spawn_smoke", 0));
            kv.GetString("smoke_type", gSupportTypes[gNumSupportTypes].smokeType, 64, "grenade_m18");
            kv.GetString("discord_message", gSupportTypes[gNumSupportTypes].discordMessage, 256, "");

            char scaling[32];
            kv.GetString("player_cooldown_scaling", scaling, sizeof(scaling), "constant");
            gSupportTypes[gNumSupportTypes].playerCooldownPolynomial = StrEqual(scaling, "polynomial", false);
            if (!gSupportTypes[gNumSupportTypes].playerCooldownPolynomial && !StrEqual(scaling, "constant", false))
                LogError("Support type %d: unknown player_cooldown_scaling \"%s\", using constant", gNumSupportTypes, scaling);
            gSupportTypes[gNumSupportTypes].playerCooldownExponent = kv.GetFloat("player_cooldown_exponent", 0.3);
            gSupportTypes[gNumSupportTypes].playerCooldownMax      = kv.GetFloat("player_cooldown_max", 0.0);

            LogMessage("Loaded support type %d: weapon=%s, spread=%.1f, shells=%d, delay=%.1f, duration=%.1f, jitter=%.2f, projectile=%s, sec_count=%d, sec_delay=%.1f, ins_count=%d, ins_delay=%.1f, spawn_smoke=%d, smoke_type=%s, discord_msg=%s",
                       gNumSupportTypes,
                       gSupportTypes[gNumSupportTypes].weapon,
                       gSupportTypes[gNumSupportTypes].spread,
                       gSupportTypes[gNumSupportTypes].shells,
                       gSupportTypes[gNumSupportTypes].delay,
                       gSupportTypes[gNumSupportTypes].duration,
                       gSupportTypes[gNumSupportTypes].jitter,
                       gSupportTypes[gNumSupportTypes].projectile,
                       gSupportTypes[gNumSupportTypes].securityCount,
                       gSupportTypes[gNumSupportTypes].securityDelay,
                       gSupportTypes[gNumSupportTypes].insurgentCount,
                       gSupportTypes[gNumSupportTypes].insurgentDelay,
                       gSupportTypes[gNumSupportTypes].spawnSmoke,
                       gSupportTypes[gNumSupportTypes].smokeType,
                       gSupportTypes[gNumSupportTypes].discordMessage);

            if (gSupportTypes[gNumSupportTypes].playerCooldownPolynomial)
                LogMessage("Support type %d: per-player cooldown is polynomial, %.1fs * x^%.2f, max %.1fs (0 = none)",
                           gNumSupportTypes, gPlayerCooldown,
                           gSupportTypes[gNumSupportTypes].playerCooldownExponent,
                           gSupportTypes[gNumSupportTypes].playerCooldownMax);

            gNumSupportTypes++;
        }
        while (kv.GotoNextKey());
        kv.GoBack();
    }

    delete kv;

    if (gNumSupportTypes == 0)
    {
        LogError("No support types loaded! Plugin may not function correctly.");
    }
}

void CreateDefaultConfig(const char[] path)
{
    KeyValues kv = new KeyValues("FireSupport");

    // Security Forces - M18 US Smoke Grenade (limited uses, no cooldown)
    kv.JumpToKey("security_smoke", true);
    kv.SetString("weapon", "m18_us");
    kv.SetFloat("spread", 600.0);
    kv.SetNum("shells", 15);
    kv.SetFloat("delay", 8.0);
    kv.SetFloat("duration", 20.0);
    kv.SetFloat("jitter", 0.3);
    kv.SetString("projectile", "rocket_rpg7");
    kv.SetString("throw_sound", SOUND_REQUEST_ARTILLERY);
    kv.SetString("success_sound", distantArtillerySound);
    kv.SetString("fail_sound", SOUND_INVALID_ARTILLERY);
    kv.SetString("success_message", "[Fire Support] Artillery strike inbound on your position!");
    kv.SetString("fail_message", "[Fire Support] Unable to call artillery - invalid target location!");
    kv.SetString("projectile_message", "");                                                                                                   // No message by default
    kv.SetString("completion_message", "{olivedrab}[Fire Support]{default} Strike complete: {1} enemies, {3} friendlies - called by {2}");    // Format: {1}=enemies {2}=player {3}=friendlies
    kv.SetNum("security_count", 5);                                                                                                           // Security: 5 uses per round
    kv.SetFloat("security_delay", 0.0);                                                                                                       // Security: no cooldown
    kv.SetNum("insurgent_count", 0);                                                                                                          // Insurgent: unlimited (can't normally get this weapon)
    kv.SetFloat("insurgent_delay", 0.0);                                                                                                      // Insurgent: no cooldown
    kv.SetNum("spawn_smoke", 1);                                                                                                              // Spawn smoke on impact
    kv.SetString("smoke_type", "grenade_m18");
    kv.GoBack();

    // Insurgent Forces - M18 INS Smoke Grenade (unlimited uses, long cooldown)
    kv.JumpToKey("insurgent_smoke", true);
    kv.SetString("weapon", "m18_ins");
    kv.SetFloat("spread", 700.0);
    kv.SetNum("shells", 18);
    kv.SetFloat("delay", 10.0);
    kv.SetFloat("duration", 25.0);
    kv.SetFloat("jitter", 0.3);
    kv.SetString("projectile", "rocket_rpg7");
    kv.SetString("throw_sound", "player/voice/radial/security/leader/suppressed/holdposition1.ogg");
    kv.SetString("success_sound", distantArtillerySound);
    kv.SetString("fail_sound", "buttons/button11.wav");
    kv.SetString("success_message", "[Fire Support] Mortar strike authorized!");
    kv.SetString("fail_message", "[Fire Support] Cannot request mortar support - no line of sight!");
    kv.SetString("projectile_message", "");                                                                                              // No message by default
    kv.SetString("completion_message", "{deeppink}ICOM Chatter:{default} Mortar complete: {1} infidels, {3} brothers killed by {2}");    // Format: {1}=enemies {2}=player {3}=friendlies
    kv.SetNum("security_count", 0);                                                                                                      // Security: unlimited (can't normally get this weapon)
    kv.SetFloat("security_delay", 0.0);                                                                                                  // Security: no cooldown
    kv.SetNum("insurgent_count", 0);                                                                                                     // Insurgent: unlimited uses
    kv.SetFloat("insurgent_delay", 120.0);                                                                                               // Insurgent: 120 second cooldown
    kv.SetNum("spawn_smoke", 1);                                                                                                         // Spawn smoke on impact
    kv.SetString("smoke_type", "grenade_m18");
    kv.GoBack();

    kv.Rewind();
    kv.ExportToFile(path);
    delete kv;

    LogMessage("Created default config at: %s", path);
}

void PrecacheSoundNumbers(const char[] soundFmt, int count)
{
    char soundFile[512];
    for (int i = 1; i <= count; i++)
    {
        Format(soundFile, sizeof(soundFile), soundFmt, i);
        PrecacheSound(soundFile);
    }
}

void PrecacheSounds()
{
    // Precache artillery sound effects
    PrecacheSound(distantArtillerySound);
    PrecacheSoundNumbers(requestArtillerySoundFmt, requestArtillerySoundCount);
    PrecacheSoundNumbers(invalidArtillerySoundFmt, invalidArtillerySoundCount);

    // Precache support type specific sounds
    for (int i = 0; i < gNumSupportTypes; i++)
    {
        PrecacheConfigSound(gSupportTypes[i].throwSound);
        PrecacheConfigSound(gSupportTypes[i].successSound);
        PrecacheConfigSound(gSupportTypes[i].failSound);
    }
}

void PrecacheConfigSound(const char[] soundfile)
{
    if (StrEqual(soundfile, "")) return;

    // Skip special sound names
    if (StrEqual(soundfile, SOUND_REQUEST_ARTILLERY)) return;
    if (StrEqual(soundfile, SOUND_INVALID_ARTILLERY)) return;

    PrecacheSound(soundfile, true);
}

public Action Event_WeaponFire(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!gCvarEnableWeapon.BoolValue)
    {
        return Plugin_Handled;
    }

    int team = GetClientTeam(client);

    // Check if client is valid and on a valid team
    if ((team != TEAM_SECURITY && team != TEAM_INSURGENT) || !IsPlayerAlive(client))
    {
        return Plugin_Handled;
    }

    // For human players, check the IsEnabled flag
    // For bots, skip this check (bots don't trigger Event_PlayerPickSquad)
    if (!IsFakeClient(client) && !IsEnabled[client])
    {
        return Plugin_Handled;
    }

    char weapon[64];
    GetClientWeapon(client, weapon, sizeof(weapon));

    // Find matching support type
    int supportType = -1;
    for (int i = 0; i < gNumSupportTypes; i++)
    {
        if (StrContains(weapon, gSupportTypes[i].weapon, false) != -1)
        {
            supportType = i;
            break;
        }
    }

    if (supportType == -1)
    {
        return Plugin_Handled;
    }

    // Check if this support type is on cooldown. These two used to fail silently, so the marker
    // landed as a plain smoke with no word of why; the player is now told (and see Timer_ShowStatus).
    if (!IsEnabledTeam[team][supportType])
    {
        SendStatsCallResult(client, supportType, NULL_VECTOR, false, "team_cooldown");
        if (!IsFakeClient(client))
            CPrintToChat(client, "{olivedrab}[Fire Support]{default} Your team can't call this again for %d second(s); no strike called.",
                         RoundToCeil(gTeamReadyAt[team][supportType] - GetGameTime()));
        return Plugin_Handled;
    }

    // Check team-specific limits for this support type
    int maxCount = (team == TEAM_SECURITY) ? gSupportTypes[supportType].securityCount : gSupportTypes[supportType].insurgentCount;
    if (maxCount > 0 && CountAvailableSupport[team][supportType] < 1)
    {
        SendStatsCallResult(client, supportType, NULL_VECTOR, false, "team_limit");
        if (!IsFakeClient(client))
            CPrintToChat(client, "{olivedrab}[Fire Support]{default} Your team has used all its strikes this round; no strike called.");
        return Plugin_Handled;
    }

    // The marker still lands as a plain smoke grenade; only the strike is withheld
    if (IsPlayerOnCooldown(client))
    {
        SendStatsCallResult(client, supportType, NULL_VECTOR, false, "player_cooldown");
        return Plugin_Handled;
    }
    StartPlayerCooldown(client, supportType);

    // Play throw sound
    PlayConfigSound(client, team, gSupportTypes[supportType].throwSound);

    // Find the grenade entity that was just thrown by this client
    // We need to wait a frame for the entity to be created
    DataPack pack = new DataPack();
    pack.WriteCell(client);
    pack.WriteCell(team);
    pack.WriteCell(supportType);

    CreateTimer(0.1, Timer_FindThrownGrenade, pack, TIMER_FLAG_NO_MAPCHANGE);

    return Plugin_Continue;
}

public Action Event_GrenadeThrown(Event event, const char[] name, bool dontBroadcast)
{
    // Grenade throw sound is already played in Event_WeaponFire (PlaySoundToTeam)
    // This handler is here for future enhancements if needed
    return Plugin_Continue;
}

public Action Event_GrenadeDetonate(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!ValidateClient(client))
        return Plugin_Continue;

    int grenadeEntity = event.GetInt("entityid");
    if (grenadeEntity < 0 || grenadeEntity >= sizeof(gPendingFireSupport))
        return Plugin_Continue;

    // Check if this grenade has pending fire support
    if (gPendingFireSupport[grenadeEntity] == null)
        return Plugin_Continue;

    // Retrieve fire support data
    DataPack grenadeData = view_as<DataPack>(gPendingFireSupport[grenadeEntity]);
    grenadeData.Reset();
    int   storedClient = grenadeData.ReadCell();
    int   team         = grenadeData.ReadCell();
    int   supportType  = grenadeData.ReadCell();

    // Get detonation position
    float pos[3];
    GetEntPropVector(grenadeEntity, Prop_Send, "m_vecOrigin", pos);
    pos[2] += FIRE_SUPPORT_HEIGHT_OFFSET;

    // Clean up stored data
    delete grenadeData;
    gPendingFireSupport[grenadeEntity] = null;

    // Trigger fire support at detonation position
    bool validLocation                 = CallFireSupport(storedClient, pos, supportType, team);

    if (validLocation)
    {
        // Success
        PlayConfigSound(storedClient, team, gSupportTypes[supportType].successSound);
        PrintMessageToTeam(team, gSupportTypes[supportType].successMessage);

        // Decrease count if limited
        int maxCount = (team == TEAM_SECURITY) ? gSupportTypes[supportType].securityCount
                                               : gSupportTypes[supportType].insurgentCount;
        if (maxCount > 0)
        {
            CountAvailableSupport[team][supportType]--;
            int  remaining = CountAvailableSupport[team][supportType];
            char remainingMsg[128];
            Format(remainingMsg, sizeof(remainingMsg),
                   "{olivedrab}[Fire Support]{default} %d use(s) remaining for this strike type.",
                   remaining);
            PrintMessageToTeam(team, remainingMsg);
        }

        // Apply cooldown for this specific support type
        float cooldown = (team == TEAM_SECURITY) ? gSupportTypes[supportType].securityDelay
                                                 : gSupportTypes[supportType].insurgentDelay;
        if (cooldown > 0.0)
        {
            IsEnabledTeam[team][supportType] = false;
            gTeamReadyAt[team][supportType]  = GetGameTime() + cooldown;

            // Use DataPack to pass both team and supportType to timer
            DataPack cooldownPack            = new DataPack();
            cooldownPack.WriteCell(team);
            cooldownPack.WriteCell(supportType);
            CreateTimer(cooldown, Timer_EnableTeamSupport, cooldownPack,
                        TIMER_FLAG_NO_MAPCHANGE | TIMER_DATA_HNDL_CLOSE);
        }
    }
    else
    {
        // Failure - a strike that never came should not cost the caller their cooldown
        RefundPlayerCall(storedClient, supportType);
        PlayConfigSound(storedClient, team, gSupportTypes[supportType].failSound);
        PrintMessageToTeam(team, gSupportTypes[supportType].failMessage);
    }

    return Plugin_Continue;
}

// Timer to find the grenade that was just thrown
public Action Timer_FindThrownGrenade(Handle timer, DataPack pack)
{
    pack.Reset();
    int client        = pack.ReadCell();
    int team          = pack.ReadCell();
    int supportType   = pack.ReadCell();

    // Find the grenade THIS throw created: the highest-index grenade owned by this client that does
    // not already have fire support pending.
    //
    // This used to scan ascending and take the first match, on the assumption that a client only ever
    // has one grenade in flight. With two - which a player carrying an HE and a WP marker can easily
    // manage - the lowest index is the OLDER grenade, so the support got registered against the wrong
    // one: the throw that was just made detonated with nothing attached, and the earlier grenade's
    // pending handle was overwritten and leaked.
    //
    // Entity indices are handed out ascending, so the newest live entity has the highest index.
    // Skipping entities that already have a pending entry keeps a second throw from stealing the
    // first one's registration when indices are reused.
    int grenadeEntity = -1;
    int maxEntities   = GetMaxEntities();
    if (maxEntities > sizeof(gPendingFireSupport))
        maxEntities = sizeof(gPendingFireSupport);

    for (int entity = maxEntities - 1; entity > MaxClients; entity--)
    {
        if (!IsValidEntity(entity))
            continue;

        char classname[64];
        GetEntityClassname(entity, classname, sizeof(classname));

        // Check if this is a grenade projectile
        if (StrContains(classname, "grenade_", false) != 0)
            continue;

        // Check if this grenade's owner is our client
        int owner = GetEntPropEnt(entity, Prop_Send, "m_hOwnerEntity");
        if (owner != client)
            continue;

        // Already claimed by an earlier throw, so it is not the one we are looking for.
        if (gPendingFireSupport[entity] != null)
            continue;

        grenadeEntity = entity;
        break;
    }

    if (grenadeEntity == -1)
    {
        // Couldn't find the grenade, fire support fails
        SendStatsCallResult(client, supportType, NULL_VECTOR, false, "marker_lost");
        RefundPlayerCall(client, supportType);
        PlayConfigSound(client, team, gSupportTypes[supportType].failSound);
        PrintMessageToTeam(team, gSupportTypes[supportType].failMessage);
        delete pack;
        return Plugin_Handled;
    }

    // Store fire support data - will be used when grenade detonates (Event_GrenadeDetonate)
    DataPack grenadeData = new DataPack();
    grenadeData.WriteCell(client);
    grenadeData.WriteCell(team);
    grenadeData.WriteCell(supportType);

    // Guard the assignment: overwriting a live handle leaks it. The scan above should make this
    // unreachable, but the array is indexed by entity id and those get reused.
    if (gPendingFireSupport[grenadeEntity] != null)
    {
        delete gPendingFireSupport[grenadeEntity];
    }

    gPendingFireSupport[grenadeEntity] = view_as<Handle>(grenadeData);

    delete pack;
    return Plugin_Handled;
}

public Action Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
    // Clean up all active fire support from previous round
    CleanupActiveFireSupport();

    // Reset support counts for new round
    InitSupportCount();
    ResetPlayerCooldowns();

    // Increment round number - this will cause all old timers to self-terminate
    gCurrentRound++;

    return Plugin_Continue;
}

public Action Event_PlayerPickSquad(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    char template[64];
    event.GetString("class_template", template, sizeof(template), "");
    char class[64];
    gCvarClass.GetString(class, sizeof(class));

    // If class CVar is empty or not set, allow all classes to use fire support
    if (StrEqual(class, ""))
    {
        IsEnabled[client] = true;
    }
    else {
        IsEnabled[client] = (StrContains(template, class, false) > -1);
    }

    return Plugin_Continue;
}

public Action Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
    char weapon[64];
    event.GetString("weapon", weapon, sizeof(weapon));
    int attacker = GetClientOfUserId(event.GetInt("attacker"));
    int victim   = GetClientOfUserId(event.GetInt("userid"));

    // Check if this kill was from a fire support rocket
    // We need to match both the weapon AND the attacker (owner of the rocket)
    for (int i = 0; i < sizeof(gRocketFireSupportInfo); i++)
    {
        if (gRocketFireSupportInfo[i] != null)
        {
            DataPack pack = view_as<DataPack>(gRocketFireSupportInfo[i]);
            pack.Reset();
            int  rocketOwner   = pack.ReadCell();    // Client who called fire support
            int  supportType   = pack.ReadCell();
            int  sessionIndex  = pack.ReadCell();

            // Match if: weapon matches projectile type AND attacker matches rocket owner
            bool weaponMatches = (StrContains(weapon, gSupportTypes[supportType].projectile, false) != -1 || StrContains(weapon, "rpg", false) != -1 || StrContains(weapon, "rocket", false) != -1 || StrContains(weapon, "grenade", false) != -1);

            if (weaponMatches && attacker == rocketOwner)
            {
                // Get the session directly using sessionIndex
                if (sessionIndex >= 0 && sessionIndex < gActiveFireSupport.Length)
                {
                    DataPack sessionPack = view_as<DataPack>(gActiveFireSupport.Get(sessionIndex));
                    sessionPack.Reset();
                    int sessionClient      = sessionPack.ReadCell();
                    int sessionTeam        = sessionPack.ReadCell();
                    int sessionSupportType = sessionPack.ReadCell();
                    int enemyKills         = sessionPack.ReadCell();
                    int friendlyKills      = sessionPack.ReadCell();
                    int sessionRound       = sessionPack.ReadCell();

                    // Verify this is the correct session (round check)
                    if (sessionRound == gCurrentRound)
                    {
                        // Determine if this is an enemy or friendly kill
                        bool isEnemyKill = false;
                        if (ValidateClient(victim))
                        {
                            int victimTeam = GetClientTeam(victim);
                            isEnemyKill    = (victimTeam != sessionTeam);
                        }

                        // Increment appropriate kill count
                        if (isEnemyKill)
                        {
                            enemyKills++;
                        }
                        else
                        {
                            friendlyKills++;
                        }

                        delete sessionPack;

                        DataPack newPack = new DataPack();
                        newPack.WriteCell(sessionClient);
                        newPack.WriteCell(sessionTeam);
                        newPack.WriteCell(sessionSupportType);
                        newPack.WriteCell(enemyKills);
                        newPack.WriteCell(friendlyKills);
                        newPack.WriteCell(sessionRound);

                        gActiveFireSupport.Set(sessionIndex, newPack);
                    }
                }
                break;
            }
        }
    }

    return Plugin_Continue;
}

Action CmdCallFS(int client, int args)
{
    if (!gCvarEnableCmd.BoolValue)
    {
        return Plugin_Handled;
    }

    int team = GetClientTeam(client);
    if (!IsEnabled[client] || (team != TEAM_SECURITY && team != TEAM_INSURGENT) || !IsPlayerAlive(client))
    {
        return Plugin_Handled;
    }

    // Use first support type for command (index 0)
    int supportType = 0;
    if (gNumSupportTypes < 1)
    {
        CPrintToChat(client, "{olivedrab}[Fire Support]{default} No fire support types configured.");
        return Plugin_Handled;
    }

    if (!IsEnabledTeam[team][supportType])
    {
        CPrintToChat(client, "{olivedrab}[Fire Support]{default} Fire support on cooldown.");
        return Plugin_Handled;
    }

    int maxCount = (team == TEAM_SECURITY) ? gSupportTypes[supportType].securityCount : gSupportTypes[supportType].insurgentCount;
    if (maxCount > 0 && CountAvailableSupport[team][supportType] < 1)
    {
        CPrintToChat(client, "{olivedrab}[Fire Support]{default} No fire support available.");
        return Plugin_Handled;
    }

    if (IsPlayerOnCooldown(client))
    {
        return Plugin_Handled;
    }

    float ground[3];
    if (GetAimGround(client, ground))
    {
        // Raise target point above ground (same offset used for grenade-triggered fire support)
        ground[2] += FIRE_SUPPORT_HEIGHT_OFFSET;

        if (CallFireSupport(client, ground, supportType, team))
        {
            StartPlayerCooldown(client, supportType);

            if (maxCount > 0)
            {
                CountAvailableSupport[team][supportType]--;

                // Print remaining usage
                int remaining = CountAvailableSupport[team][supportType];
                CPrintToChat(client, "{olivedrab}[Fire Support]{default} %d use(s) remaining for this strike type.", remaining);
            }

            float cooldown = (team == TEAM_SECURITY) ? gSupportTypes[supportType].securityDelay : gSupportTypes[supportType].insurgentDelay;
            if (cooldown > 0.0)
            {
                IsEnabledTeam[team][supportType] = false;
                gTeamReadyAt[team][supportType]  = GetGameTime() + cooldown;

                DataPack pack                    = new DataPack();
                pack.WriteCell(team);
                pack.WriteCell(supportType);
                CreateTimer(cooldown, Timer_EnableTeamSupport, pack, TIMER_FLAG_NO_MAPCHANGE | TIMER_DATA_HNDL_CLOSE);
            }
        }
    }
    return Plugin_Handled;
}

Action CmdCallAFS(int client, int args)
{
    // Admin command requires a valid client (can't be called from server console)
    if (!ValidateClient(client) || !IsPlayerAlive(client))
    {
        ReplyToCommand(client, "[Fire Support] This command must be used by a player in-game.");
        return Plugin_Handled;
    }

    float ground[3];
    if (GetAimGround(client, ground))
    {
        ground[2] += FIRE_SUPPORT_HEIGHT_OFFSET;
        int team = GetClientTeam(client);
        CallFireSupport(client, ground, 0, team);
    }
    return Plugin_Handled;
}

Action CmdReloadConfig(int client, int args)
{
    LoadSupportConfig();
    PrecacheSounds();
    ReplyToCommand(client, "{olivedrab}[Fire Support]{default} Configuration reloaded. %d support types loaded.", gNumSupportTypes);
    return Plugin_Handled;
}

void PlaySoundToTeam(int team, const char[] sound)
{
    if (StrEqual(sound, ""))
    {
        return;
    }

    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && GetClientTeam(i) == team)
        {
            EmitSoundToClient(i, sound, SOUND_FROM_PLAYER, SNDCHAN_AUTO, SNDLEVEL_NORMAL);
        }
    }
}

// Spectators are included as well as the named team. Somebody watching has no side and no way to
// call fire support themselves, so hiding the strike announcements from them just makes the round
// harder to follow - and on coop the "other team" is bots, so there is nothing to leak. Turn
// sm_firesupport_spectator_messages off to restore strictly team-only delivery.
void PrintMessageToTeam(int team, const char[] message)
{
    if (StrEqual(message, "")) return;

    bool toSpectators = (gCvarSpectatorMessages == null) || gCvarSpectatorMessages.BoolValue;

    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i)) continue;

        int clientTeam = GetClientTeam(i);
        if (clientTeam != team && !(toSpectators && clientTeam == TEAM_SPECTATE)) continue;

        CPrintToChat(i, message);
    }
}

void PlayRequestArtillerySoundToAll(int client)
{
    char sSoundFile[128];
    Format(sSoundFile, sizeof(sSoundFile), requestArtillerySoundFmt, GetRandomInt(1, requestArtillerySoundCount));
    // Sound comes from the requesting client, so players hear it directionally
    EmitSoundToAll(sSoundFile, client, SNDCHAN_STATIC, _, _, 0.65);
}

void PlayInvalidArtillerySoundToAll()
{
    char sSoundFile[128];
    Format(sSoundFile, sizeof(sSoundFile), invalidArtillerySoundFmt, GetRandomInt(1, invalidArtillerySoundCount));
    EmitSoundToAll(sSoundFile);
}

void PlayArtilleryDistantSound()
{
    EmitSoundToAll(distantArtillerySound, _, SNDCHAN_STATIC, _, _, 0.65);
}

void PlayConfigSound(int client, int team, const char[] sound)
{
    if (StrEqual(sound, "")) return;

    // Special sound names
    if (StrEqual(sound, SOUND_REQUEST_ARTILLERY))
    {
        PlayRequestArtillerySoundToAll(client);
        return;
    }

    if (StrEqual(sound, SOUND_INVALID_ARTILLERY))
    {
        PlayInvalidArtillerySoundToAll();
        return;
    }

    PlaySoundToTeam(team, sound);
}

/// FireSupport
// Coordinate System Explanation:
// - ground[3]: Target position (already has +20 Z offset applied by caller)
// - GetSkyPos() traces upward from ground[3] to find the skybox ceiling
// - sky[3]: Position at the skybox (top of the map)
// - Missiles spawn at sky[3] and fall down toward ground[3]
// - The -20 offset on sky[2] prevents missiles from spawning too close to skybox ceiling
public bool CallFireSupport(int client, float ground[3], int supportType, int team)
{
    if (supportType < 0 || supportType >= gNumSupportTypes)
    {
        return false;
    }

    float sky[3];
    if (GetSkyPos(client, ground, sky))
    {
        // Lower missile spawn point slightly below skybox ceiling to prevent clipping
        sky[2] -= FIRE_SUPPORT_HEIGHT_OFFSET;

        float    time        = gSupportTypes[supportType].delay;
        int      shells      = gSupportTypes[supportType].shells;
        float    spread      = gSupportTypes[supportType].spread;
        float    duration    = gSupportTypes[supportType].duration;
        float    jitter      = gSupportTypes[supportType].jitter;

        // Create fire support session for kill tracking
        DataPack sessionPack = new DataPack();
        sessionPack.WriteCell(client);
        sessionPack.WriteCell(team);
        sessionPack.WriteCell(supportType);
        sessionPack.WriteCell(0);    // Initial enemy kill count
        sessionPack.WriteCell(0);    // Initial friendly kill count
        sessionPack.WriteCell(gCurrentRound);
        gActiveFireSupport.Push(sessionPack);
        int sessionIndex = gActiveFireSupport.Length - 1;

        // Track stats and notify external systems
        add_throw_to_db(client, supportType, team);
        SendStatsCallResult(client, supportType, ground, true, "");
        SendFireSupportForward(client, team, supportType);
        SendDiscordNotification(client, supportType);

        DataPack pack = new DataPack();
        pack.WriteCell(client);
        pack.WriteCell(shells);
        pack.WriteCell(shells);    // Store original shell count for timing calculations
        pack.WriteFloat(sky[0]);
        pack.WriteFloat(sky[1]);
        pack.WriteFloat(sky[2]);
        pack.WriteFloat(spread);
        pack.WriteFloat(duration);
        pack.WriteFloat(jitter);
        pack.WriteCell(supportType);
        pack.WriteCell(gCurrentRound);    // Store round number for validation
        pack.WriteCell(team);
        pack.WriteCell(sessionIndex);    // Index into gActiveFireSupport for this session

        ShowDelayEffect(ground, sky, time);

        // First shell fires after the initial delay, subsequent shells use timeBetweenShells
        // Note: No TIMER_DATA_HNDL_CLOSE because we reuse the pack for subsequent shells
        CreateTimer(time, Timer_LaunchMissile, pack, TIMER_FLAG_NO_MAPCHANGE);
        return true;
    }

    SendStatsCallResult(client, supportType, ground, true, "no_sky");
    return false;
}

void InitSupportCount()
{
    // Initialize counts for each support type based on their individual settings
    for (int i = 0; i < MAX_SUPPORT_TYPES; i++)
    {
        if (i < gNumSupportTypes)
        {
            CountAvailableSupport[TEAM_SECURITY][i]  = gSupportTypes[i].securityCount;
            CountAvailableSupport[TEAM_INSURGENT][i] = gSupportTypes[i].insurgentCount;
            IsEnabledTeam[TEAM_SECURITY][i]          = true;
            IsEnabledTeam[TEAM_INSURGENT][i]         = true;
        }
        else {
            // Initialize unused slots
            CountAvailableSupport[TEAM_SECURITY][i]  = 0;
            CountAvailableSupport[TEAM_INSURGENT][i] = 0;
            IsEnabledTeam[TEAM_SECURITY][i]          = true;
            IsEnabledTeam[TEAM_INSURGENT][i]         = true;
        }
    }
}

// Returns true, and tells the player how long is left, if they called fire support too recently.
bool IsPlayerOnCooldown(int client)
{
    float remaining = gPlayerNextCall[client] - GetGameTime();
    if (remaining <= 0.0)
        return false;

    CPrintToChat(client, "{olivedrab}[Fire Support]{default} You can call fire support again in %d second(s).",
                 RoundToCeil(remaining));
    return true;
}

// Starts the caller's cooldown for a call of supportType, counting the call towards that type's
// tally for the round. The tally is kept even when player_cooldown is 0 so that turning the
// cooldown on mid-round (sm_firesupport_reload) still sees earlier calls.
void StartPlayerCooldown(int client, int supportType)
{
    gPlayerCalls[client][supportType]++;

    float cooldown = GetPlayerCooldown(client, supportType);
    if (cooldown <= 0.0) return;

    gPlayerNextCall[client] = GetGameTime() + cooldown;
    if (IsFakeClient(client)) return;

    // Tell them when they can call again. The deadline goes with the timer, so a cooldown that has
    // since been handed back (failed strike) or reset (new map) doesn't announce anything.
    DataPack pack = new DataPack();
    pack.WriteCell(GetClientUserId(client));
    pack.WriteFloat(gPlayerNextCall[client]);
    CreateTimer(cooldown + 0.1, Timer_CooldownOver, pack, TIMER_FLAG_NO_MAPCHANGE | TIMER_DATA_HNDL_CLOSE);
}

// The cooldown a call of supportType gives, using the call count already including that call.
// Polynomial: f(x) = t_0 * x^e, so the first call of the round is plain t_0 (issue #17).
float GetPlayerCooldown(int client, int supportType)
{
    if (gPlayerCooldown <= 0.0 || !gSupportTypes[supportType].playerCooldownPolynomial)
        return gPlayerCooldown;

    int calls = gPlayerCalls[client][supportType];
    if (calls < 1) calls = 1;

    float cooldown = gPlayerCooldown * Pow(float(calls), gSupportTypes[supportType].playerCooldownExponent);
    float cap      = gSupportTypes[supportType].playerCooldownMax;
    if (cap > 0.0 && cooldown > cap)
        cooldown = cap;
    return cooldown;
}

// A call that never turned into a strike: hand back the cooldown and take it off the tally.
void RefundPlayerCall(int client, int supportType)
{
    Call_StartForward(StatsRefundForward);
    Call_PushCell(client);
    Call_Finish();

    gPlayerNextCall[client] = 0.0;
    if (gPlayerCalls[client][supportType] > 0)
        gPlayerCalls[client][supportType]--;
}

Action Timer_CooldownOver(Handle timer, DataPack pack)
{
    pack.Reset();
    int   client   = GetClientOfUserId(pack.ReadCell());
    float deadline = pack.ReadFloat();
    if (client == 0 || !IsClientInGame(client) || gPlayerNextCall[client] != deadline || !IsEnabled[client]) return Plugin_Stop;

    CPrintToChat(client, "{olivedrab}[Fire Support]{default} You can call fire support again.");
    return Plugin_Stop;
}

// While a player who can call fire support holds a marker grenade, shows in the hint box whether
// throwing it now will call a strike (issue #7). Before, they only found out after throwing: a
// marker thrown on cooldown lands as a plain smoke. Throws aren't blocked, since a plain smoke is
// still useful cover.
Action Timer_ShowStatus(Handle timer)
{
    if (!gCvarEnableWeapon.BoolValue) return Plugin_Continue;

    float now = GetGameTime();
    char  weapon[64];
    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client) || IsFakeClient(client) || !IsPlayerAlive(client) || !IsEnabled[client]) continue;

        int team = GetClientTeam(client);
        if (team != TEAM_SECURITY && team != TEAM_INSURGENT) continue;

        GetClientWeapon(client, weapon, sizeof(weapon));
        int supportType = -1;
        for (int i = 0; i < gNumSupportTypes; i++)
        {
            if (StrContains(weapon, gSupportTypes[i].weapon, false) != -1)
            {
                supportType = i;
                break;
            }
        }
        if (supportType == -1) continue;

        int   maxCount = (team == TEAM_SECURITY) ? gSupportTypes[supportType].securityCount : gSupportTypes[supportType].insurgentCount;
        float wait     = gPlayerNextCall[client] - now;
        if (!IsEnabledTeam[team][supportType] && gTeamReadyAt[team][supportType] - now > wait)
            wait = gTeamReadyAt[team][supportType] - now;

        if (maxCount > 0 && CountAvailableSupport[team][supportType] < 1)
            HintShow(client, "fire_support", HINT_PRI_STATUS, 1.0, "Fire support: none left this round");
        else if (wait > 0.0)
            HintShow(client, "fire_support", HINT_PRI_STATUS, 1.0, "Fire support: ready in %ds", RoundToCeil(wait));
        else if (maxCount > 0)
            HintShow(client, "fire_support", HINT_PRI_STATUS, 1.0, "Fire support: READY\n%d left this round", CountAvailableSupport[team][supportType]);
        else
            HintShow(client, "fire_support", HINT_PRI_STATUS, 1.0, "Fire support: READY");
    }
    return Plugin_Continue;
}

void ResetPlayerCooldowns()
{
    for (int i = 0; i <= MaxClients; i++)
    {
        gPlayerNextCall[i] = 0.0;
        for (int j = 0; j < MAX_SUPPORT_TYPES; j++)
            gPlayerCalls[i][j] = 0;
    }
}

void ShowDelayEffect(float ground[3], float sky[3], float time)
{
    TE_SetupBeamPoints(ground, sky, gBeamSprite, 0, 0, 1, time, 1.0, 0.0, 5, 0.0, { 255, 0, 0, 255 }, 10);
    TE_SendToAll();
    TE_SetupBeamRingPoint(ground, 500.0, 0.0, gBeamSprite, 0, 0, 1, time, 5.0, 0.0, { 255, 0, 0, 255 }, 10, 0);
    TE_SendToAll();
}

public Action Timer_LaunchMissile(Handle timer, DataPack pack)
{
    pack.Reset();
    int         client = pack.ReadCell();

    DataPackPos cursor = pack.Position;
    int         shells = pack.ReadCell();
    pack.Position      = cursor;
    pack.WriteCell(shells - 1);

    int   originalShells = pack.ReadCell();    // Read original shell count for timing

    float baseX          = pack.ReadFloat();
    float baseY          = pack.ReadFloat();
    float baseZ          = pack.ReadFloat();
    float spread         = pack.ReadFloat();
    float duration       = pack.ReadFloat();
    float jitter         = pack.ReadFloat();
    int   supportType    = pack.ReadCell();
    int   fireRound      = pack.ReadCell();    // Read the round this fire support was created in
    int   team           = pack.ReadCell();
    int   sessionIndex   = pack.ReadCell();    // Index into gActiveFireSupport for this session

    // Check if this fire support is from a previous round
    if (fireRound != gCurrentRound)
    {
        delete pack;    // Manually close the pack since we're stopping early
        return Plugin_Stop;
    }

    float dir    = GetURandomFloat() * MATH_PI * 8.0;
    float length = GetURandomFloat() * spread;

    float pos[3];
    pos[0] = baseX + Cosine(dir) * length;
    pos[1] = baseY + Sine(dir) * length;
    pos[2] = baseZ;

    if (ValidateClient(client))
    {
        int rocket = SDKCall(fCreateRocket, client, gSupportTypes[supportType].projectile, pos, DOWN_VECTOR);

        // Track rocket for cleanup
        if (rocket > 0 && IsValidEntity(rocket))
        {
            gActiveRockets.Push(EntIndexToEntRef(rocket));

            Call_StartForward(StatsShellForward);
            Call_PushCell(client);
            Call_PushString(gSupportTypes[supportType].weapon);
            Call_PushCell(rocket);
            Call_Finish();

            // Store fire support info for this rocket to track kill counts
            DataPack rocketInfo = new DataPack();
            rocketInfo.WriteCell(client);
            rocketInfo.WriteCell(supportType);
            rocketInfo.WriteCell(sessionIndex);
            gRocketFireSupportInfo[rocket] = view_as<Handle>(rocketInfo);

            // Hook smoke spawning if enabled for this support type
            if (gSupportTypes[supportType].spawnSmoke)
            {
                // Store support type index in the entity for later retrieval
                SetEntProp(rocket, Prop_Data, "m_iHammerID", supportType);

                // Hook the rocket's touch event
                SDKHook(rocket, SDKHook_Touch, OnRocketTouch);
            }
        }

        // Print projectile message to team if configured
        if (!StrEqual(gSupportTypes[supportType].projectileMessage, ""))
        {
            PrintMessageToTeam(team, gSupportTypes[supportType].projectileMessage);
        }

        if (shells > 1)
        {
            // Calculate base time between shells using ORIGINAL shell count
            float timeBetweenShells = duration / float(originalShells - 1);

            // Apply jitter: random variance of ±jitter fraction
            // jitter of 0.3 means ±30% variance
            float jitterAmount      = (GetURandomFloat() * 2.0 - 1.0) * jitter * timeBetweenShells;
            float nextDelay         = timeBetweenShells + jitterAmount;

            // Ensure delay is always positive
            if (nextDelay < 0.01)
            {
                nextDelay = 0.01;
            }

            // Reuse the same pack for the next shell
            CreateTimer(nextDelay, Timer_LaunchMissile, pack, TIMER_FLAG_NO_MAPCHANGE);
        }
        else
        {
            // This was the last shell - display completion message if configured
            if (!StrEqual(gSupportTypes[supportType].completionMessage, ""))
            {
                // Get the fire support session to retrieve kill count
                DataPack sessionPack = view_as<DataPack>(gActiveFireSupport.Get(sessionIndex));
                if (sessionPack != null)
                {
                    sessionPack.Reset();
                    int sessionClient = sessionPack.ReadCell();
                    int sessionTeam   = sessionPack.ReadCell();
                    sessionPack.ReadCell();    // sessionType - not needed for completion message
                    int  enemyKills    = sessionPack.ReadCell();
                    int  friendlyKills = sessionPack.ReadCell();

                    // Get player name
                    char playerName[64];
                    if (ValidateClient(sessionClient))
                    {
                        GetClientName(sessionClient, playerName, sizeof(playerName));
                    }
                    else
                    {
                        strcopy(playerName, sizeof(playerName), "Unknown");
                    }

                    // Format the completion message
                    char message[256];
                    strcopy(message, sizeof(message), gSupportTypes[supportType].completionMessage);

                    // Replace placeholders:
                    // {1} = enemy kills
                    // {2} = player name
                    // {3} = friendly kills
                    char enemyKillsStr[16];
                    char friendlyKillsStr[16];
                    IntToString(enemyKills, enemyKillsStr, sizeof(enemyKillsStr));
                    IntToString(friendlyKills, friendlyKillsStr, sizeof(friendlyKillsStr));
                    ReplaceString(message, sizeof(message), "{1}", enemyKillsStr, false);
                    ReplaceString(message, sizeof(message), "{2}", playerName, false);
                    ReplaceString(message, sizeof(message), "{3}", friendlyKillsStr, false);

                    // Send message to team
                    PrintMessageToTeam(sessionTeam, message);

                    // Note: Don't delete or erase the session here!
                    // Other rockets may still reference this sessionIndex.
                    // Sessions are cleaned up at round end in CleanupActiveFireSupport()
                }
            }

            // Clean up the pack
            delete pack;
        }
    }
    else
    {
        // Client invalid, clean up the pack
        delete pack;
    }
    return Plugin_Handled;
}

public Action Timer_EnableTeamSupport(Handle timer, DataPack pack)
{
    pack.Reset();
    int team                         = pack.ReadCell();
    int supportType                  = pack.ReadCell();
    IsEnabledTeam[team][supportType] = true;
    return Plugin_Handled;
}

/// UTILS
bool GetAimGround(int client, float vec[3])
{
    float pos[3];
    float dir[3];
    GetClientEyePosition(client, pos);
    GetClientEyeAngles(client, dir);
    Handle ray = TR_TraceRayFilterEx(pos, dir, MASK_SOLID_BRUSHONLY, RayType_Infinite, TraceWorldOnly, client);

    if (TR_DidHit(ray))
    {
        TR_GetEndPosition(pos, ray);
        CloseHandle(ray);

        ray = TR_TraceRayFilterEx(pos, DOWN_VECTOR, MASK_SOLID_BRUSHONLY, RayType_Infinite, TraceWorldOnly, client);
        if (TR_DidHit(ray))
        {
            TR_GetEndPosition(vec, ray);
            CloseHandle(ray);
            return true;
        }
        CloseHandle(ray);
    }
    else {
        CloseHandle(ray);
    }

    return false;
}

// One straight-up trace. True only if it ends on the skybox, which is what makes a spot reachable
// by something falling from above.
static bool SkyTraceAt(int client, const float from[3], float vec[3])
{
    Handle ray = TR_TraceRayFilterEx(from, UP_VECTOR, MASK_SOLID_BRUSHONLY, RayType_Infinite, TraceWorldOnly, client);

    bool hitSky = false;
    if (TR_DidHit(ray))
    {
        char surface[64];
        TR_GetSurfaceName(ray, surface, sizeof(surface));
        if (StrEqual(surface, "TOOLS/TOOLSSKYBOX", false))
        {
            TR_GetEndPosition(vec, ray);
            hitSky = true;
        }
    }

    CloseHandle(ray);
    return hitSky;
}

// How far short of a blocking wall a pulled-in sky sample stops. Keeps the upward trace from
// starting on, or inside, the wall's surface.
const float SKY_SEARCH_WALL_MARGIN = 16.0;

// Pull test[] back towards from[] if the world is in the way, so it stays on the marker's side
// of any wall. False if there is no usable room before the wall.
static bool ClampToReachable(int client, const float from[3], float test[3])
{
    Handle ray = TR_TraceRayFilterEx(from, test, MASK_SOLID_BRUSHONLY, RayType_EndPoint, TraceWorldOnly, client);

    if (!TR_DidHit(ray))
    {
        CloseHandle(ray);
        return true;
    }

    float hit[3];
    TR_GetEndPosition(hit, ray);
    CloseHandle(ray);

    float dir[3];
    SubtractVectors(test, from, dir);
    NormalizeVector(dir, dir);

    float dist = GetVectorDistance(from, hit) - SKY_SEARCH_WALL_MARGIN;
    if (dist <= 0.0) return false;

    ScaleVector(dir, dist);
    AddVectors(from, dir, test);
    return true;
}

// Find a spot near the target that the sky can actually reach.
//
// This used to be a single trace straight up from the marker. Anything overhead - a balcony, an
// awning, a bit of pipework, the lip of a courtyard - failed the whole call, even when open sky
// was a couple of feet away. Now the centre is tried first and, failing that, rings of samples
// outward until one sees sky.
//
// The point that succeeds becomes the barrage centre: shells spawn at sky[0]/sky[1] and fall
// straight down, so they have to come through the hole that was actually found. Searching from
// the centre outward and stopping at the first hit keeps that hole as close to the marker as
// possible. Cap the radius with sm_firesupport_sky_search_radius - too generous and a strike
// called under a roof lands somewhere the player was not pointing at.
//
// Cost is bounded and only paid on failure: rings x points traces, once, when someone throws a
// marker. Default 2 x 8 = 16.
bool GetSkyPos(int client, const float pos[3], float vec[3])
{
    if (SkyTraceAt(client, pos, vec)) return true;

    float maxRadius = (gCvarSkySearchRadius == null) ? 256.0 : gCvarSkySearchRadius.FloatValue;
    if (maxRadius <= 0.0) return false;

    int rings  = (gCvarSkySearchRings  == null) ? 2 : gCvarSkySearchRings.IntValue;
    int points = (gCvarSkySearchPoints == null) ? 8 : gCvarSkySearchPoints.IntValue;
    if (rings < 1 || points < 1) return false;

    for (int r = 1; r <= rings; r++)
    {
        float radius = maxRadius * float(r) / float(rings);

        // Offset each ring so samples do not stack along the same spokes - a narrow gap between
        // two buildings is easy to miss if every ring probes the same eight directions.
        float offset = (MATH_PI / float(points)) * float(r - 1);

        for (int i = 0; i < points; i++)
        {
            float ang = offset + (2.0 * MATH_PI * float(i) / float(points));

            float test[3];
            test[0] = pos[0] + Cosine(ang) * radius;
            test[1] = pos[1] + Sine(ang) * radius;
            test[2] = pos[2];

            // The sample must be reachable from the marker without going through the world.
            // A marker thrown against a wall would otherwise find sky on the far side of it and
            // move the whole strike there.
            if (!ClampToReachable(client, pos, test)) continue;

            if (SkyTraceAt(client, test, vec)) return true;
        }
    }

    return false;
}

public bool TraceWorldOnly(int entity, int mask, any data)
{
    if (entity == data || entity > 0)
        return false;
    return true;
}

public bool ValidateClient(int client)
{
    if (client < 1 || client > MaxClients)
    {
        return false;
    }

    if (!IsClientInGame(client))
        return false;

    return true;
}

/// FIRE SUPPORT CLEANUP
void CleanupActiveFireSupport()
{
    // Kill all active rockets
    int rocketsKilled = 0;
    for (int i = 0; i < gActiveRockets.Length; i++)
    {
        int rocketRef = gActiveRockets.Get(i);
        int rocket    = EntRefToEntIndex(rocketRef);
        if (rocket != INVALID_ENT_REFERENCE && IsValidEntity(rocket))
        {
            AcceptEntityInput(rocket, "Kill");
            rocketsKilled++;
        }
    }
    gActiveRockets.Clear();

    // Kill all active smoke grenades
    int smokeKilled = 0;
    for (int i = 0; i < gActiveSmokeGrenades.Length; i++)
    {
        int smokeRef = gActiveSmokeGrenades.Get(i);
        int smoke    = EntRefToEntIndex(smokeRef);
        if (smoke != INVALID_ENT_REFERENCE && IsValidEntity(smoke))
        {
            AcceptEntityInput(smoke, "Kill");
            smokeKilled++;
        }
    }
    gActiveSmokeGrenades.Clear();

    // Clean up pending fire support (grenades that haven't detonated yet)
    for (int i = 0; i < sizeof(gPendingFireSupport); i++)
    {
        if (gPendingFireSupport[i] != null)
        {
            delete gPendingFireSupport[i];
            gPendingFireSupport[i] = null;
        }
    }

    // Clean up rocket fire support info
    for (int i = 0; i < sizeof(gRocketFireSupportInfo); i++)
    {
        if (gRocketFireSupportInfo[i] != null)
        {
            delete gRocketFireSupportInfo[i];
            gRocketFireSupportInfo[i] = null;
        }
    }

    // Clean up fire support sessions
    for (int i = 0; i < gActiveFireSupport.Length; i++)
    {
        DataPack sessionPack = view_as<DataPack>(gActiveFireSupport.Get(i));
        if (sessionPack != null)
        {
            delete sessionPack;
        }
    }
    gActiveFireSupport.Clear();

    // Timers will self-terminate when they check round number or entity validity
}

/// SMOKE SPAWNING
void SpawnSmokeGrenade(float pos[3], const char[] smokeType)
{
    if (StrEqual(smokeType, ""))
    {
        return;
    }

    // Try to create the smoke entity
    int smokeEntity = CreateEntityByName(smokeType);
    if (smokeEntity == -1)
    {
        LogError("Failed to create smoke entity of type: %s", smokeType);
        return;
    }

    // Set owner to world (no owner)
    SetEntPropEnt(smokeEntity, Prop_Send, "m_hOwnerEntity", -1);

    // Spawn and activate the grenade projectile
    DispatchSpawn(smokeEntity);
    ActivateEntity(smokeEntity);

    // Track smoke grenade for cleanup
    gActiveSmokeGrenades.Push(EntIndexToEntRef(smokeEntity));

    // Set velocity to zero so it doesn't roll
    float zeroVel[3] = { 0.0, 0.0, 0.0 };

    // Teleport to position with zero velocity
    TeleportEntity(smokeEntity, pos, NULL_VECTOR, zeroVel);

    // Make the grenade model invisible (but keep smoke visible)
    SetEntityRenderMode(smokeEntity, RENDER_TRANSCOLOR);
    SetEntityRenderColor(smokeEntity, 0, 0, 0, 0);    // Fully transparent

    // The grenade will detonate on its own based on its normal fuse time
    // Auto-cleanup after 45 seconds (longer to ensure smoke dissipates)
    SetVariantString("OnUser1 !self:Kill::45:1");
    AcceptEntityInput(smokeEntity, "AddOutput");
    AcceptEntityInput(smokeEntity, "FireUser1");
}

public void OnRocketTouch(int rocket, int other)
{
    // Get the support type index stored in the rocket entity
    int supportType = GetEntProp(rocket, Prop_Data, "m_iHammerID");

    if (supportType < 0 || supportType >= gNumSupportTypes)
    {
        return;
    }

    if (!gSupportTypes[supportType].spawnSmoke)
    {
        return;
    }

    // Get rocket position
    float impactPos[3];
    GetEntPropVector(rocket, Prop_Send, "m_vecOrigin", impactPos);

    // Spawn smoke at impact location
    SpawnSmokeGrenade(impactPos, gSupportTypes[supportType].smokeType);

    // Unhook to prevent multiple calls
    SDKUnhook(rocket, SDKHook_Touch, OnRocketTouch);
}

// ============================================================================
// Database Integration Functions
// ============================================================================
public void OnDatabaseConnected(Database db, const char[] error, any data)
{
    if (db == null)
    {
        LogError("[FireSupport] Failed to connect to database: %s", error);
        SetFailState("Database connection failed");
        return;
    }

    g_Database = db;
    LogMessage("[FireSupport] Successfully connected to database");
}

// Attempt to reconnect to the database
void ReconnectDatabase()
{
    LogMessage("[FireSupport] Attempting to reconnect to database...");
    g_Database = null;
    Database.Connect(OnDatabaseReconnected, "insurgency-stats");
}

public void OnDatabaseReconnected(Database db, const char[] error, any data)
{
    if (db == null)
    {
        LogError("[FireSupport] Failed to reconnect to database: %s", error);
        // Try again after a delay
        CreateTimer(5.0, Timer_RetryReconnect);
        return;
    }

    g_Database = db;
    LogMessage("[FireSupport] Successfully reconnected to database");
}

public Action Timer_RetryReconnect(Handle timer)
{
    if (g_Database == null)
    {
        ReconnectDatabase();
    }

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
        LogError("[FireSupport] Lost connection to database: %s - attempting to reconnect", error);
        ReconnectDatabase();
        return false;
    }

    LogError("[FireSupport] Failed to %s: %s", operationName, error);
    return false;
}

public void OnFireSupportStatUpdated(Database db, DBResultSet results, const char[] error, any data)
{
    HandleQueryError(results, error, "update fire support stats");
}

void add_throw_to_db(int client, int supportType, int team)
{
    if (g_Database == null) return;

    if (!IsValidClient(client) || IsFakeClient(client)) return;

    char steamId[64];
    GetClientAuthId(client, AuthId_SteamID64, steamId, sizeof(steamId));

    if (StrEqual(steamId, "")) return;

    int  currentTime = GetTime();

    // The call is also logged with its time in fire_support_calls (issue #10), in the same statement
    // so the period counts and the lifetime counter can't disagree.
    char query[768];
    Format(query, sizeof(query),
           "WITH totals AS (INSERT INTO fire_support (steamId, arty_thrown, last_used) " ... "VALUES ('%s', 1, %d) " ... "ON CONFLICT (steamId) DO UPDATE SET " ... "arty_thrown = fire_support.arty_thrown + 1, " ... "last_used = EXCLUDED.last_used RETURNING 1) " ... "INSERT INTO fire_support_calls (steam_id) VALUES ('%s')",
           steamId, currentTime, steamId);

    g_Database.Query(OnFireSupportStatUpdated, query);
    LogMessage("[FireSupport] Incremented arty_thrown for %N (team=%d, type=%d)", client, team, supportType);
}

// ============================================================================
// Global Forward Functions
// ============================================================================

void SendStatsCallResult(int client, int supportType, const float target[3], bool hasTarget, const char[] failure)
{
    float pos[3];
    if (hasTarget)
        pos = target;
    Call_StartForward(StatsCallResultForward);
    Call_PushCell(client);
    Call_PushString(gSupportTypes[supportType].weapon);
    Call_PushArray(pos, 3);
    Call_PushCell(hasTarget);
    Call_PushString(failure);
    Call_Finish();
}

void SendFireSupportForward(int client, int team, int supportType)
{
    Action result;
    Call_StartForward(FireSupportCalledForward);
    Call_PushCell(client);
    Call_PushCell(team);
    Call_PushCell(supportType);
    Call_Finish(result);
}

// ============================================================================
// Discord Integration Functions
// ============================================================================

void SendDiscordNotification(int client, int supportType)
{
    if (strlen(gSupportTypes[supportType].discordMessage) == 0)
    {
        return;    // No discord message configured
    }

    if (!IsValidClient(client))
    {
        return;
    }

    send_to_discord(client, gSupportTypes[supportType].discordMessage);
}

// ============================================================================
// Utility Functions
// ============================================================================

bool IsValidClient(int client)
{
    return (client > 0 && client <= MaxClients && IsClientInGame(client));
}
