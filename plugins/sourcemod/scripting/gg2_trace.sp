// gg2_trace - per-round traces for insurgency-mapgen (issue #113).
//
// Writes every round as a spool of JSON lines that the trace-uploader sidecar (tools/trace-uploader)
// assembles into one human-trace version 2 document (insurgency-mapgen docs/dev/human-trace.md),
// gzips and uploads. The bucket is private: see gg2_trace.md beside this file.
//
//   <sm_trace_dir>/<round>.jsonl.part   while the round is played
//   <sm_trace_dir>/<round>.jsonl        once it ends; the sidecar takes it from there
//
// Each line is an object with "k" saying what it is:
//   head    the round's top-level keys (round, session, map, mode, started_at, rate_hz, bot_rate_hz,
//           settings), written at time zero
//   player  a player id ({"id", "bot", "team"}); a player who changes team gets a new id
//   life    a life starts: {"id", "start", "class"}
//   kit     the life's kit, once the game has handed it out (about 0.5 s after the spawn)
//   s       samples of the current life: {"id", "d": [sample, ...]}, in order
//   mags    {"id", "t", "m": [rounds, ...]}, once a second
//   end     a life ends: {"id", "t", "died"}
//   e       an event: the event object itself, plus "k"
//   tail    {"round_seconds", "stages"}, written last
//
// Times are ticks from time zero (the engine's round start, the start of the freeze) divided by the
// tickrate, so they are exact and a sample's time is its life's start plus its index over the rate,
// as the reader assumes. People are sampled every tickrate/sm_trace_rate ticks, bots every
// tickrate/sm_trace_bot_rate.
//
// A round in which no person was on a team is discarded, as gg2_stats2 does not record it either.
// gg2_stats2 records the round's trace_rounds row from the Trace_OnRoundStart/End forwards.
//
// The game hooks are the ones verified live in issue #113's Phase 0: see the "gg2_trace" entries in
// gamedata/tug2.games.txt.

#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <dhooks>
#include <classtemplate>
#include <theateritems>
#include <gg2_stats>

#define PLUGIN_VERSION "1.0.0"
#define TRACE_VERSION  2

#define TEAM_SECURITY  2
#define TEAM_INSURGENT 3

#define MOVETYPE_LADDER_ 9
#define PFLAG_SIGHTS     0x1
#define PFLAG_BIPOD      0x2
#define PFLAG_SPRINT     0x4
#define PFLAG_SLIDE      0x40

#define INS_FIRE   0x1
#define INS_USE    0x40
#define INS_RELOAD 0x800

#define OFF_MAGMAP 0x17d8     // CINSPlayer: CUtlMap<int ammo type, CINSWeaponMagazines*>
#define SAMPLE_BUF 3600
#define MAX_PELLETS 64
#define MAX_ENTS 2048

public Plugin myinfo =
{
    name        = "gg2_trace",
    author      = "tug2",
    description = "Per-round traces for insurgency-mapgen (issue #113)",
    version     = PLUGIN_VERSION,
    url         = ""
};

ConVar g_cvEnabled, g_cvDir, g_cvRate, g_cvBotRate;
GlobalForward g_fwdStart, g_fwdEnd;    // Trace_OnRoundStart / Trace_OnRoundEnd (include/gg2_stats.inc)

// The round being written.
File  g_out;
bool  g_active;
char  g_partPath[PLATFORM_MAX_PATH], g_donePath[PLATFORM_MAX_PATH];
char  g_round[33], g_session[33];
int   g_zeroTick;
float g_zeroGameTime;
int   g_tickrate = 64;
int   g_rate, g_botRate, g_humanStep, g_botStep;
int   g_stages;
int   g_humans, g_bots;
bool  g_startForwarded;
char  g_settings[16384];    // the settings object, built once per map
bool  g_settingsReady;

// Objectives.
int   g_objRes = INVALID_ENT_REFERENCE;
int   g_activeStage = -1;
int   g_capping;               // capping team of the active point at the last poll
bool  g_captured[64];          // the stage's capture_end was written (so its capping drop is no interruption)
#define CACHE_HEALTH_OFFSET 3120     // a weapons cache's health: see Hook_CacheDamage
float g_cacheHealthBefore[MAX_ENTS + 1];
bool  g_cacheGone[MAX_ENTS + 1];
int   g_cacheEventTick = -1;      // the tick the game's object_destroyed last fired
int   g_counterStage = -1;
bool  g_counter;
float g_deadline = -1.0;
int   g_lastCaptured = -1;

// Per client.
char  g_id[MAXPLAYERS + 1][33];
int   g_idTeam[MAXPLAYERS + 1];
bool  g_declared[MAXPLAYERS + 1];
bool  g_life[MAXPLAYERS + 1];
int   g_lifeStart[MAXPLAYERS + 1];
int   g_samples[MAXPLAYERS + 1];
char  g_buf[MAXPLAYERS + 1][SAMPLE_BUF];
int   g_nextMags[MAXPLAYERS + 1];
int   g_spawnTick[MAXPLAYERS + 1];
bool  g_inZone[MAXPLAYERS + 1];
int   g_lastFlags[MAXPLAYERS + 1];
int   g_lightWeapon[MAXPLAYERS + 1];
int   g_lightBits[MAXPLAYERS + 1];
int   g_armed[MAXPLAYERS + 1] = { INVALID_ENT_REFERENCE, ... };
float g_spoonAt[MAXPLAYERS + 1];
bool  g_dropping[MAXPLAYERS + 1];
int   g_resupplyCmd[MAXPLAYERS + 1];
int   g_resupplyCmdTick[MAXPLAYERS + 1];
bool  g_inResupply[MAXPLAYERS + 1];
// The kit last written for the life (its "kit" line, then each kit_change): a resupply that hands
// over a different one is a kit_change whatever started it (issue #148).
char  g_lastKit[MAXPLAYERS + 1][2048];
int   g_dropTick[MAXPLAYERS + 1];
char  g_dropItem[MAXPLAYERS + 1][64];
char  g_inflictor[MAXPLAYERS + 1][64];
int   g_inflictorTick[MAXPLAYERS + 1];

// Per weapon entity.
int   g_ammoType[MAX_ENTS + 1] = { -1, ... };
int   g_createdTick[MAX_ENTS + 1];   // a weapon created this tick was handed out, not picked up
bool  g_rackPending[MAX_ENTS + 1];
bool  g_cycled[MAX_ENTS + 1];
int   g_preClip[MAX_ENTS + 1];
StringMap g_shellLoaded;       // classnames seen loading shell by shell: their mags are []

// Shots.
int   g_shooter = -1;
float g_shotSrc[3], g_shotDir[2], g_shotSpread;
char  g_shotWeapon[64];
int   g_pellets;
float g_pellet[MAX_PELLETS][2];

// Doors, fire support, launches.
int   g_doorUser[MAX_ENTS + 1];
int   g_doorUserTick[MAX_ENTS + 1];
char  g_shellKind[MAX_ENTS + 1][64];
int   g_shellRef[MAX_ENTS + 1] = { INVALID_ENT_REFERENCE, ... };
ArrayList g_launches;          // [userid, entref, tick] of missiles launched, read a frame later

// ===================================================================================================
// Setup
// ===================================================================================================

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
    MarkNativeAsOptional("TheaterItem_Name");
    MarkNativeAsOptional("TheaterItem_Ready");
    return APLRes_Success;
}

public void OnPluginStart()
{
    g_cvEnabled = CreateConVar("sm_trace_enabled", "1", "Write per-round traces (issue #113)", _, true, 0.0, true, 1.0);
    g_cvDir     = CreateConVar("sm_trace_dir", "", "Directory the trace spool is written to, shared with the trace-uploader sidecar. Empty: not recording");
    g_cvRate    = CreateConVar("sm_trace_rate", "32", "Samples per second for people (must divide the tickrate)", _, true, 16.0, true, 128.0);
    g_cvBotRate = CreateConVar("sm_trace_bot_rate", "4", "Samples per second for bots (0: none; must divide the tickrate)", _, true, 0.0, true, 128.0);
    AutoExecConfig(true, "gg2_trace");

    g_fwdStart = new GlobalForward("Trace_OnRoundStart", ET_Ignore, Param_String, Param_String, Param_Cell, Param_Cell, Param_Cell);
    g_fwdEnd   = new GlobalForward("Trace_OnRoundEnd", ET_Ignore, Param_String, Param_Cell, Param_Cell);
    g_shellLoaded = new StringMap();
    g_launches    = new ArrayList(3);
    ClassTemplate_Init();

    HookEvent("round_start", Event_RoundStart, EventHookMode_Pre);
    HookEvent("round_freeze_end", Event_FreezeEnd);
    HookEvent("round_end", Event_RoundEnd);
    HookEvent("player_team", Event_PlayerTeam);
    HookEvent("player_spawn", Event_PlayerSpawn);
    HookEvent("player_hurt", Event_PlayerHurt);
    HookEvent("player_death", Event_PlayerDeath);
    HookEvent("weapon_reload", Event_WeaponReload);
    HookEvent("weapon_firemode", Event_FireMode);
    HookEvent("grenade_detonate", Event_Detonate);
    HookEvent("missile_detonate", Event_Detonate);
    HookEvent("missile_launched", Event_MissileLaunched);
    HookEvent("controlpoint_starttouch", Event_ZoneTouch);
    HookEvent("controlpoint_endtouch", Event_ZoneTouch);
    HookEvent("controlpoint_captured", Event_Captured);
    HookEvent("object_destroyed", Event_ObjectDestroyed);

    AddCommandListener(Cmd_Resupply, "inventory_resupply");
    AddCommandListener(Cmd_Confirm, "inventory_confirm");

    char doors[][] = { "prop_door_rotating", "func_door", "func_door_rotating" };
    for (int i = 0; i < sizeof(doors); i++)
    {
        HookEntityOutput(doors[i], "OnOpen", Output_Door);
        HookEntityOutput(doors[i], "OnClose", Output_Door);
    }
    char breaks[][] = { "func_breakable", "func_breakable_surf", "prop_physics", "prop_physics_multiplayer",
                        "prop_physics_override", "prop_dynamic", "prop_dynamic_override" };
    for (int i = 0; i < sizeof(breaks); i++) HookEntityOutput(breaks[i], "OnBreak", Output_Break);

    SetupDetours();

    for (int c = 1; c <= MaxClients; c++)
        if (IsClientInGame(c)) OnClientPutInServer(c);
}

public void OnPluginEnd()
{
    CloseRound("other");
}

DynamicDetour Detour(GameData conf, const char[] name, CallingConvention cc, ReturnType ret, ThisPointerType thisType)
{
    Address addr = conf.GetMemSig(name);
    if (addr == Address_Null)
    {
        LogError("[TRACE] %s not found in gamedata tug2.games: its events are not written", name);
        return null;
    }
    return new DynamicDetour(addr, cc, ret, thisType);
}

void SetupDetours()
{
    GameData conf = new GameData("tug2.games");
    if (conf == null) SetFailState("Missing gamedata tug2.games");
    DynamicDetour d;

    if ((d = Detour(conf, "CINSPlayer::FireBullet", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
    {
        d.AddParam(HookParamType_VectorPtr);    // src
        d.AddParam(HookParamType_VectorPtr);    // dir
        d.AddParam(HookParamType_VectorPtr);    // spread (QAngle*)
        d.AddParam(HookParamType_Float);
        d.AddParam(HookParamType_Int);          // weapon def id
        d.AddParam(HookParamType_Int);          // ammo type
        d.AddParam(HookParamType_Int);          // clip count
        d.AddParam(HookParamType_Int);          // seed
        d.Enable(Hook_Pre, Detour_FirePre);
        d.Enable(Hook_Post, Detour_FirePost);
    }
    if ((d = Detour(conf, "TraceBullet", CallConv_CDECL, ReturnType_Void, ThisPointer_Ignore)) != null)
    {
        d.AddParam(HookParamType_Int, -1, DHookPass_ByVal, DHookRegister_EAX);
        d.AddParam(HookParamType_VectorPtr, -1, DHookPass_ByVal, DHookRegister_EDX);
        d.AddParam(HookParamType_Int);
        d.AddParam(HookParamType_Int);
        d.Enable(Hook_Pre, Detour_TracePre);
    }
    if ((d = Detour(conf, "CINSWeapon::FinishReload", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
    {
        d.Enable(Hook_Pre, Detour_FinishPre);
        d.Enable(Hook_Post, Detour_FinishPost);
    }
    if ((d = Detour(conf, "CINSWeapon::AbortReload", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
        d.Enable(Hook_Pre, Detour_AbortPre);
    if ((d = Detour(conf, "CINSWeapon::ReloadCycle", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
        d.Enable(Hook_Post, Detour_CyclePost);
    if ((d = Detour(conf, "CINSWeapon::OnDeploy", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
        d.Enable(Hook_Pre, Detour_DeployPre);
    if ((d = Detour(conf, "CINSWeapon::OnDeployComplete", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
        d.Enable(Hook_Post, Detour_DeployCompletePost);
    if ((d = Detour(conf, "CINSGrenadeBase::EmitGrenade", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
    {
        d.AddParam(HookParamType_Object, 12, DHookPass_ByVal);    // origin
        d.AddParam(HookParamType_Object, 12, DHookPass_ByVal);    // angles
        d.AddParam(HookParamType_Object, 12, DHookPass_ByVal);    // velocity
        d.AddParam(HookParamType_Object, 12, DHookPass_ByVal);    // angular velocity
        d.AddParam(HookParamType_CBaseEntity);                    // thrower
        d.Enable(Hook_Pre, Detour_Emit);
    }
    if ((d = Detour(conf, "CINSGrenadeBase::DropGrenade", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
    {
        d.AddParam(HookParamType_CBaseEntity);
        d.Enable(Hook_Pre, Detour_DropPre);
        d.Enable(Hook_Post, Detour_DropPost);
    }
    if ((d = Detour(conf, "CINSGrenadeBase::StartGrenadePrime", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
        d.Enable(Hook_Post, Detour_PrimePost);
    if ((d = Detour(conf, "CINSGrenadeBase::PullSpoon", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
        d.Enable(Hook_Post, Detour_SpoonPost);
    if ((d = Detour(conf, "CINSPlayer::Resupply", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
    {
        d.AddParam(HookParamType_Bool);
        d.Enable(Hook_Pre, Detour_ResupplyPre);
        d.Enable(Hook_Post, Detour_ResupplyPost);
    }
    if ((d = Detour(conf, "CINSPlayer::Jumped", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
        d.Enable(Hook_Pre, Detour_Jumped);
    if ((d = Detour(conf, "CINSPlayer::Blind", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
    {
        d.AddParam(HookParamType_Float);
        d.AddParam(HookParamType_Float);
        d.AddParam(HookParamType_Float);
        d.Enable(Hook_Pre, Detour_Blind);
    }
    if ((d = Detour(conf, "CINSGearNVG::OnBeginUse", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
        d.Enable(Hook_Post, Detour_NvgOn);
    if ((d = Detour(conf, "CINSGearNVG::OnEndUse", CallConv_THISCALL, ReturnType_Void, ThisPointer_CBaseEntity)) != null)
        d.Enable(Hook_Post, Detour_NvgOff);
    delete conf;
}

public void OnMapStart()
{
    NewId(g_session);
    g_settingsReady = false;
    g_objRes = INVALID_ENT_REFERENCE;
    g_tickrate = RoundToNearest(1.0 / GetTickInterval());
    g_launches.Clear();
    for (int i = 0; i <= MAX_ENTS; i++)
    {
        g_ammoType[i] = -1;
        g_rackPending[i] = false;
        g_shellRef[i] = INVALID_ENT_REFERENCE;
    }
}

public void OnMapEnd()
{
    CloseRound("other");
}

public void OnClientPutInServer(int client)
{
    NewId(g_id[client]);
    g_idTeam[client]   = 0;
    g_declared[client] = false;
    g_life[client]     = false;
    g_inZone[client]   = false;
    g_armed[client]    = INVALID_ENT_REFERENCE;
    g_buf[client][0]   = '\0';
    SDKHook(client, SDKHook_OnTakeDamageAlive, Hook_TakeDamage);
    SDKHook(client, SDKHook_WeaponDropPost, Hook_WeaponDrop);
    SDKHook(client, SDKHook_WeaponEquipPost, Hook_WeaponEquip);
}

public void OnClientDisconnect(int client)
{
    if (g_life[client]) EndLife(client, false);
    g_declared[client] = false;
    g_idTeam[client]   = 0;
}

public void OnEntityCreated(int entity, const char[] classname)
{
    if (entity < 0 || entity > MAX_ENTS) return;
    g_ammoType[entity] = -1;
    g_createdTick[entity] = GetGameTickCount();
    g_rackPending[entity] = false;
    g_cycled[entity] = false;
    g_doorUserTick[entity] = 0;
    if (StrEqual(classname, "prop_door_rotating") || StrEqual(classname, "func_door") || StrEqual(classname, "func_door_rotating"))
        SDKHook(entity, SDKHook_Use, Hook_DoorUse);
    else if (StrEqual(classname, "obj_weapon_cache"))
    {
        g_cacheGone[entity] = false;
        SDKHook(entity, SDKHook_OnTakeDamage, Hook_CacheDamage);
        SDKHook(entity, SDKHook_OnTakeDamagePost, Hook_CacheDamagePost);
    }
}

public void OnEntityDestroyed(int entity)
{
    if (entity < 0 || entity > MAX_ENTS) return;
    if (g_shellRef[entity] != INVALID_ENT_REFERENCE && EntRefToEntIndex(g_shellRef[entity]) == entity)
    {
        float pos[3];
        GetEntPropVector(entity, Prop_Data, "m_vecAbsOrigin", pos);
        char kind[140], p[96], line[400];
        JsonString(g_shellKind[entity], kind, sizeof(kind));
        Pos(pos, p, sizeof(p));
        Format(line, sizeof(line), "\"type\":\"fire_support_impact\",\"kind\":%s,\"pos\":%s", kind, p);
        WriteEvent(line);
    }
    g_shellRef[entity] = INVALID_ENT_REFERENCE;
}

// ===================================================================================================
// Ids, time, JSON
// ===================================================================================================

void NewId(char[] out)
{
    Format(out, 33, "%08x%08x%08x%08x", GetURandomInt(), GetURandomInt(), GetURandomInt(), GetURandomInt());
}

float Now()
{
    return float(GetGameTickCount() - g_zeroTick) / float(g_tickrate);
}

float TickTime(int tick)
{
    return float(tick - g_zeroTick) / float(g_tickrate);
}

// A JSON string literal, with the quotes.
void JsonString(const char[] s, char[] out, int maxlen)
{
    int o = 0;
    if (maxlen < 3) { out[0] = '\0'; return; }
    out[o++] = '"';
    for (int i = 0; s[i] != '\0' && o < maxlen - 8; i++)
    {
        int ch = s[i];
        if (ch == '"' || ch == '\\') { out[o++] = '\\'; out[o++] = ch; }
        else if (ch < 0x20) { Format(out[o], maxlen - o, "\\u%04x", ch); o += 6; }
        else out[o++] = ch;
    }
    out[o++] = '"';
    out[o] = '\0';
}

float NormYaw(float y)
{
    while (y > 180.0) y -= 360.0;
    while (y < -180.0) y += 360.0;
    return y;
}

float ClampPitch(float p)
{
    if (p > 180.0) p -= 360.0;
    if (p > 90.0) p = 90.0;
    if (p < -90.0) p = -90.0;
    return p;
}

float Clamp(float v, float lo, float hi)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

void Pos(const float v[3], char[] out, int maxlen)
{
    Format(out, maxlen, "[%.1f,%.1f,%.1f]", Clamp(v[0], -65536.0, 65536.0), Clamp(v[1], -65536.0, 65536.0), Clamp(v[2], -65536.0, 65536.0));
}

void DirFromVector(const float v[3], float out[2])
{
    float ang[3];
    GetVectorAngles(v, ang);
    out[0] = NormYaw(ang[1]);
    out[1] = ClampPitch(ang[0]);
}

// File.WriteLine formats into a 2048-byte buffer and cuts longer lines (the head's settings and a
// second of samples are longer), so every line is written with WriteString, which has no limit.
void Put(const char[] text)
{
    g_out.WriteString(text, false);
}

void WriteLine(const char[] line)
{
    if (g_out == null) return;
    Put(line);
    Put("\n");
}

// Writes {"k":"e","t":<now>,<fields>}: fields is the rest of the object, starting with "type".
void WriteEvent(const char[] fields)
{
    WriteEventAt(Now(), fields);
}

void WriteEventAt(float t, const char[] fields)
{
    if (!g_active || g_out == null) return;
    char head[48];
    Format(head, sizeof(head), "{\"k\":\"e\",\"t\":%.6f,", t < 0.0 ? 0.0 : t);
    Put(head);
    Put(fields);
    Put("}\n");
}

// The client's player id, declaring the player in this round's file first. False when the client is
// not on a playing team (no id can be written for them).
bool Ref(int client, char[] out, int maxlen)
{
    if (!g_active || client < 1 || client > MaxClients || !IsClientInGame(client)) return false;
    int team = GetClientTeam(client);
    if (team != TEAM_SECURITY && team != TEAM_INSURGENT) return false;
    if (g_declared[client] && g_idTeam[client] != team)
    {
        // A team change without player_team (rare): a new player entry.
        if (g_life[client]) EndLife(client, false);
        NewId(g_id[client]);
        g_declared[client] = false;
    }
    if (!g_declared[client])
    {
        g_idTeam[client] = team;
        g_declared[client] = true;
        bool bot = IsFakeClient(client);
        if (bot) g_bots++;
        else g_humans++;
        char line[160];
        Format(line, sizeof(line), "{\"k\":\"player\",\"id\":\"%s\",\"bot\":%s,\"team\":%d}", g_id[client], bot ? "true" : "false", team);
        WriteLine(line);
    }
    Format(out, maxlen, "\"%s\"", g_id[client]);
    return true;
}

// The client's id, or null.
void RefOrNull(int client, char[] out, int maxlen)
{
    if (!Ref(client, out, maxlen)) strcopy(out, maxlen, "null");
}

int OwnerOf(int entity)
{
    if (entity <= 0 || !IsValidEntity(entity) || !HasEntProp(entity, Prop_Send, "m_hOwnerEntity")) return -1;
    int owner = GetEntPropEnt(entity, Prop_Send, "m_hOwnerEntity");
    return (owner >= 1 && owner <= MaxClients && IsClientInGame(owner)) ? owner : -1;
}

void Classname(int entity, char[] out, int maxlen)
{
    out[0] = '\0';
    if (entity > 0 && IsValidEntity(entity)) GetEntityClassname(entity, out, maxlen);
}

// An item name from a game event's weapon string: "xm8" -> "weapon_xm8"; "" -> "world".
// gg2_burn renames a fire death's "entityflame" to "Burnt Up" for the kill feed: undo that.
void ItemName(const char[] raw, char[] out, int maxlen)
{
    if (raw[0] == '\0') strcopy(out, maxlen, "world");
    else if (StrEqual(raw, "Burnt Up")) strcopy(out, maxlen, "entityflame");
    else if (StrContains(raw, "_") == -1) Format(out, maxlen, "weapon_%s", raw);
    else strcopy(out, maxlen, raw);
}

int RoundsIn(int weapon)
{
    if (weapon <= 0 || !IsValidEntity(weapon) || !HasEntProp(weapon, Prop_Send, "m_iClip1")) return -1;
    int clip = GetEntProp(weapon, Prop_Send, "m_iClip1");
    if (clip < 0 || clip >= 255) return -1;
    if (HasEntProp(weapon, Prop_Send, "m_bChamberedRound") && GetEntProp(weapon, Prop_Send, "m_bChamberedRound")) clip++;
    return clip > 1000 ? 1000 : clip;
}

int AliveOnTeam(int team)
{
    int n = 0;
    for (int c = 1; c <= MaxClients; c++)
        if (IsClientInGame(c) && IsPlayerAlive(c) && GetClientTeam(c) == team) n++;
    return n;
}

// ===================================================================================================
// Round lifecycle
// ===================================================================================================

public Action Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
    CloseRound("other");
    if (!g_cvEnabled.BoolValue) return Plugin_Continue;
    OpenRound();
    return Plugin_Continue;
}

void OpenRound()
{
    g_rate    = g_cvRate.IntValue;
    g_botRate = g_cvBotRate.IntValue;
    if (g_rate < 16 || g_tickrate % g_rate != 0 || (g_botRate > 0 && (g_tickrate % g_botRate != 0 || g_botRate > g_rate)))
    {
        LogError("[TRACE] sm_trace_rate %d / sm_trace_bot_rate %d must divide the tickrate %d: not recording", g_rate, g_botRate, g_tickrate);
        return;
    }
    g_humanStep = g_tickrate / g_rate;
    g_botStep   = g_botRate > 0 ? g_tickrate / g_botRate : 0;

    char dir[PLATFORM_MAX_PATH];
    g_cvDir.GetString(dir, sizeof(dir));
    // SourceMod's file functions put the game directory in front of every path unless it starts
    // with file://, so an absolute spool directory (/traces) has to be passed that way.
    if (dir[0] == '/') Format(dir, sizeof(dir), "file://%s", dir);
    if (dir[0] == '\0') return;    // this server does not record traces
    if (!DirExists(dir))
    {
        static bool warned;
        if (!warned) LogError("[TRACE] %s does not exist: not recording (mount the trace spool there)", dir);
        warned = true;
        return;
    }
    NewId(g_round);
    Format(g_partPath, sizeof(g_partPath), "%s/%s.jsonl.part", dir, g_round);
    Format(g_donePath, sizeof(g_donePath), "%s/%s.jsonl", dir, g_round);
    g_out = OpenFile(g_partPath, "w");
    if (g_out == null)
    {
        LogError("[TRACE] Cannot write %s: not recording", g_partPath);
        return;
    }
    if (!g_settingsReady) BuildSettings();

    g_zeroTick     = GetGameTickCount();
    g_zeroGameTime = GetGameTime();
    g_active       = true;
    g_startForwarded = false;
    g_humans = 0;
    g_bots   = 0;
    g_activeStage  = -1;
    g_capping      = 0;
    g_counter      = false;
    g_counterStage = -1;
    g_lastCaptured = -1;
    g_deadline     = -1.0;
    for (int i = 0; i < sizeof(g_captured); i++) g_captured[i] = false;
    g_objRes = INVALID_ENT_REFERENCE;
    g_stages = CountStages();

    char map[128], mode[64], qmap[300], qmode[160], started[32];
    GetCurrentMap(map, sizeof(map));
    ConVar cv = FindConVar("mp_gamemode");
    if (cv != null) cv.GetString(mode, sizeof(mode));
    else strcopy(mode, sizeof(mode), "unknown");
    JsonString(map, qmap, sizeof(qmap));
    JsonString(mode, qmode, sizeof(qmode));
    UtcIso(GetTime(), started, sizeof(started));
    char head[1024];
    Format(head, sizeof(head), "{\"k\":\"head\",\"schema\":\"human-trace\",\"version\":%d,\"round\":\"%s\",\"session\":\"%s\",\"map\":%s,\"mode\":%s,\"started_at\":\"%s\",\"rate_hz\":%d,\"bot_rate_hz\":%d,\"settings\":",
           TRACE_VERSION, g_round, g_session, qmap, qmode, started, g_rate, g_botRate);
    Put(head);
    Put(g_settings);
    Put("}\n");

    for (int c = 1; c <= MaxClients; c++)
    {
        g_declared[c] = false;
        g_life[c]     = false;
        g_inZone[c]   = false;
        g_buf[c][0]   = '\0';
        if (!IsClientInGame(c)) continue;
        char ref[40];
        if (Ref(c, ref, sizeof(ref)) && IsPlayerAlive(c)) StartLife(c);
    }
}

public void Event_FreezeEnd(Event event, const char[] name, bool dontBroadcast)
{
    if (!g_active) return;
    WriteEvent("\"type\":\"round_start\"");
    // gg2_stats2 has its round key by now (it is built at round_start).
    Call_StartForward(g_fwdStart);
    Call_PushString(g_round);
    Call_PushString(g_session);
    Call_PushCell(TRACE_VERSION);
    Call_PushCell(g_rate);
    Call_PushCell(g_botRate);
    Call_Finish();
    g_startForwarded = true;
}

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
    if (!g_active) return;
    char reason[16];
    switch (event.GetInt("reason"))
    {
        case 0: strcopy(reason, sizeof(reason), "capture");
        case 1: strcopy(reason, sizeof(reason), "wipe");
        case 2: strcopy(reason, sizeof(reason), "time");
        default: strcopy(reason, sizeof(reason), "other");
    }
    CloseRound(reason);
}

// Ends every life, writes round_end and the tail, and hands the file to the uploader (or discards it
// when no person played).
void CloseRound(const char[] reason)
{
    if (!g_active) return;
    for (int c = 1; c <= MaxClients; c++)
        if (g_life[c]) EndLife(c, false);
    char line[64];
    Format(line, sizeof(line), "\"type\":\"round_end\",\"reason\":\"%s\"", reason);
    WriteEvent(line);
    g_out.WriteLine("{\"k\":\"tail\",\"round_seconds\":%.6f,\"stages\":%d}", Now(), g_stages);
    delete g_out;
    g_active = false;

    if (g_humans == 0)
    {
        DeleteFile(g_partPath);
        return;
    }
    if (!RenameFile(g_donePath, g_partPath))
    {
        LogError("[TRACE] Cannot rename %s to %s", g_partPath, g_donePath);
        return;
    }
    if (g_fwdEnd != null && g_startForwarded)
    {
        Call_StartForward(g_fwdEnd);
        Call_PushString(g_round);
        Call_PushCell(g_humans);
        Call_PushCell(g_bots);
        Call_Finish();
    }
}

int CountStages()
{
    int res = ObjectiveResource();
    int n = 0;
    if (res != -1 && HasEntProp(res, Prop_Send, "m_iNumControlPoints"))
        n = GetEntProp(res, Prop_Send, "m_iNumControlPoints");
    if (n < 1) n = 1;
    if (n > 64) n = 64;
    return n;
}

int ObjectiveResource()
{
    int res = EntRefToEntIndex(g_objRes);
    if (res == INVALID_ENT_REFERENCE || res <= 0)
    {
        res = FindEntityByClassname(-1, "ins_objective_resource");
        g_objRes = res > 0 ? EntIndexToEntRef(res) : INVALID_ENT_REFERENCE;
    }
    return res > 0 ? res : -1;
}

// "2026-12-04T06:30:00Z" from a Unix time (FormatTime would use the server's zone).
void UtcIso(int unix, char[] out, int maxlen)
{
    int days = unix / 86400, secs = unix % 86400;
    // Howard Hinnant's civil_from_days.
    int z = days + 719468;
    int era = z / 146097;
    int doe = z - era * 146097;
    int yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    int y = yoe + era * 400;
    int doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    int mp = (5 * doy + 2) / 153;
    int d = doy - (153 * mp + 2) / 5 + 1;
    int m = mp < 10 ? mp + 3 : mp - 9;
    if (m <= 2) y++;
    Format(out, maxlen, "%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, secs / 3600, (secs / 60) % 60, secs % 60);
}

// ===================================================================================================
// Lives and samples
// ===================================================================================================

void StartLife(int client)
{
    if (!g_active) return;
    char ref[40];
    if (!Ref(client, ref, sizeof(ref))) return;
    if (g_life[client]) EndLife(client, false);
    int tick = GetGameTickCount() + 1;    // this tick's frame has run: the first sample is the next one
    g_life[client]      = true;
    g_lastKit[client][0] = '\0';
    g_lifeStart[client] = tick;
    g_samples[client]   = 0;
    g_nextMags[client]  = tick;
    g_spawnTick[client] = tick;
    g_buf[client][0]    = '\0';
    g_lastFlags[client] = 0;
    g_lightWeapon[client] = -1;
    char cls[128], qcls[300], line[400];
    if (!ClassTemplate_Get(client, cls, sizeof(cls)) || cls[0] == '\0') strcopy(cls, sizeof(cls), "unknown");
    JsonString(cls, qcls, sizeof(qcls));
    Format(line, sizeof(line), "{\"k\":\"life\",\"id\":%s,\"start\":%.6f,\"class\":%s}", ref, TickTime(tick), qcls);
    WriteLine(line);
    // The game hands the loadout out just after the spawn event.
    CreateTimer(0.5, Timer_Kit, GetClientUserId(client), TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_Kit(Handle timer, int userid)
{
    int client = GetClientOfUserId(userid);
    if (client < 1 || !g_life[client] || !IsPlayerAlive(client)) return Plugin_Stop;
    char kit[2048], line[2200];
    BuildKit(client, kit, sizeof(kit));
    strcopy(g_lastKit[client], sizeof(g_lastKit[]), kit);
    Format(line, sizeof(line), "{\"k\":\"kit\",\"id\":\"%s\",\"kit\":%s}", g_id[client], kit);
    WriteLine(line);
    return Plugin_Stop;
}

void EndLife(int client, bool died)
{
    if (!g_life[client]) return;
    FlushSamples(client);
    char line[160];
    Format(line, sizeof(line), "{\"k\":\"end\",\"id\":\"%s\",\"t\":%.6f,\"died\":%s}", g_id[client], Now(), died ? "true" : "false");
    WriteLine(line);
    g_life[client] = false;
    if (g_inZone[client] && g_activeStage >= 0)
    {
        Format(line, sizeof(line), "\"type\":\"zone_leave\",\"player\":\"%s\",\"stage\":%d", g_id[client], g_activeStage);
        WriteEvent(line);
    }
    g_inZone[client] = false;
    g_armed[client]  = INVALID_ENT_REFERENCE;
}

void FlushSamples(int client)
{
    if (g_buf[client][0] == '\0') return;
    char head[80];
    Format(head, sizeof(head), "{\"k\":\"s\",\"id\":\"%s\",\"d\":[", g_id[client]);
    Put(head);
    Put(g_buf[client]);
    Put("]}\n");
    g_buf[client][0] = '\0';
}

public void OnGameFrame()
{
    if (!g_active) return;
    int tick = GetGameTickCount();
    for (int c = 1; c <= MaxClients; c++)
    {
        if (!g_life[c]) continue;
        if (!IsClientInGame(c) || !IsPlayerAlive(c)) continue;
        int step = IsFakeClient(c) ? g_botStep : g_humanStep;
        if (step > 0)
        {
            // A sample per step from the life's start; a skipped tick repeats the current state, so the
            // samples stay on the grid the reader assumes.
            int guard = 0;
            while (g_lifeStart[c] + g_samples[c] * step <= tick && guard++ < 8)
            {
                AppendSample(c);
                g_samples[c]++;
            }
        }
        if (tick >= g_nextMags[c])
        {
            WriteMags(c);
            g_nextMags[c] += g_tickrate;
        }
        if (g_armed[c] != INVALID_ENT_REFERENCE) CheckCancel(c);
        if ((tick & 7) == 0) CheckToggles(c);
    }
    if ((tick & 7) == 0) PollObjectives();
    if (g_launches.Length > 0) ReadLaunches(tick);
}

void AppendSample(int client)
{
    float pos[3], ang[3], vel[3];
    GetClientAbsOrigin(client, pos);
    GetClientEyeAngles(client, ang);
    GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", vel);
    int flags = GetEntProp(client, Prop_Send, "m_iPlayerFlags");
    int stance;
    if (GetEntityMoveType(client) == view_as<MoveType>(MOVETYPE_LADDER_)) stance = 4;
    else if (flags & PFLAG_SLIDE) stance = 3;
    else
    {
        stance = GetEntProp(client, Prop_Send, "m_iCurrentStance");
        if (stance < 0 || stance > 2) stance = 0;
    }
    float leanF = GetEntPropFloat(client, Prop_Send, "m_flLean");
    int lean = leanF > 0.5 ? 1 : (leanF < -0.5 ? -1 : 0);
    int held = GetClientButtons(client);
    int buttons = ((held & INS_FIRE) ? 1 : 0) | ((flags & PFLAG_SIGHTS) ? 2 : 0) | ((held & INS_RELOAD) ? 4 : 0) | ((held & INS_USE) ? 8 : 0);
    int weapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
    char cls[64] = "";
    Classname(weapon, cls, sizeof(cls));
    int health = GetClientHealth(client);
    if (health < 0) health = 0;
    if (health > 100) health = 100;

    char s[300];
    Format(s, sizeof(s), "[%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%d,%d,%d,%d,\"%s\",%d,%d]",
           Clamp(pos[0], -65536.0, 65536.0), Clamp(pos[1], -65536.0, 65536.0), Clamp(pos[2], -65536.0, 65536.0),
           NormYaw(ang[1]), ClampPitch(ang[0]),
           Clamp(vel[0], -10000.0, 10000.0), Clamp(vel[1], -10000.0, 10000.0), Clamp(vel[2], -10000.0, 10000.0),
           stance, lean, (flags & PFLAG_SPRINT) ? 1 : 0, buttons, cls, RoundsIn(weapon), health);
    if (strlen(g_buf[client]) + strlen(s) + 2 >= SAMPLE_BUF) FlushSamples(client);
    if (g_buf[client][0] != '\0') StrCat(g_buf[client], SAMPLE_BUF, ",");
    StrCat(g_buf[client], SAMPLE_BUF, s);
}

// Bipod, weapon light and laser: written when they change on the weapon in hand.
void CheckToggles(int client)
{
    int flags = GetEntProp(client, Prop_Send, "m_iPlayerFlags");
    int weapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
    char cls[64], qcls[140], line[300];
    Classname(weapon, cls, sizeof(cls));
    if (cls[0] == '\0') return;
    JsonString(cls, qcls, sizeof(qcls));
    if ((flags ^ g_lastFlags[client]) & PFLAG_BIPOD)
    {
        Format(line, sizeof(line), "\"type\":\"bipod\",\"player\":\"%s\",\"weapon\":%s,\"deployed\":%s",
               g_id[client], qcls, (flags & PFLAG_BIPOD) ? "true" : "false");
        WriteEvent(line);
    }
    g_lastFlags[client] = flags;

    int bits = 0;
    if (HasEntProp(weapon, Prop_Send, "m_bFlashlightOn") && GetEntProp(weapon, Prop_Send, "m_bFlashlightOn")) bits |= 1;
    if (HasEntProp(weapon, Prop_Send, "m_bLaserOn") && GetEntProp(weapon, Prop_Send, "m_bLaserOn")) bits |= 2;
    if (g_lightWeapon[client] == weapon)
    {
        int changed = bits ^ g_lightBits[client];
        for (int k = 0; k < 2; k++)
        {
            if (!(changed & (1 << k))) continue;
            Format(line, sizeof(line), "\"type\":\"light\",\"player\":\"%s\",\"weapon\":%s,\"kind\":\"%s\",\"on\":%s",
                   g_id[client], qcls, k == 0 ? "flashlight" : "laser", (bits & (1 << k)) ? "true" : "false");
            WriteEvent(line);
        }
    }
    g_lightWeapon[client] = weapon;
    g_lightBits[client]   = bits;
}

// The rounds in each magazine carried for the primary weapon, read from the player's magazine map
// without creating entries (GetMagazines would). Only the slots the game itself counts as valid are
// read: index <= m_LastAlloc and not on the free list. Reading past them crashed the test server.
void WriteMags(int client)
{
    int primary = GetPlayerWeaponSlot(client, 0);
    char rounds[400] = "";
    if (primary > 0)
    {
        char cls[64];
        Classname(primary, cls, sizeof(cls));
        bool shell;
        if (!g_shellLoaded.GetValue(cls, shell))
        {
            int type = g_ammoType[primary];
            if (type < 0 && HasEntProp(primary, Prop_Send, "m_iPrimaryAmmoType")) type = GetEntProp(primary, Prop_Send, "m_iPrimaryAmmoType");
            ReadMags(client, type, rounds, sizeof(rounds));
        }
    }
    char line[520];
    Format(line, sizeof(line), "{\"k\":\"mags\",\"id\":\"%s\",\"t\":%.6f,\"m\":[%s]}", g_id[client], Now(), rounds);
    WriteLine(line);
}

void ReadMags(int client, int wantType, char[] out, int maxlen)
{
    out[0] = '\0';
    if (wantType < 0) return;
    Address p = GetEntityAddress(client);
    if (p == Address_Null) return;
    Address mem = view_as<Address>(LoadFromAddress(p + view_as<Address>(OFF_MAGMAP + 4), NumberType_Int32));
    int alloc = LoadFromAddress(p + view_as<Address>(OFF_MAGMAP + 8), NumberType_Int32);
    int last  = LoadFromAddress(p + view_as<Address>(OFF_MAGMAP + 0x16), NumberType_Int16) & 0xffff;
    if (last == 0xffff || last >= alloc || last > 63 || (view_as<int>(mem) >= 0 && view_as<int>(mem) < 0x10000)) return;
    for (int i = 0; i <= last; i++)
    {
        Address node = mem + view_as<Address>(i * 16);
        int left = LoadFromAddress(node, NumberType_Int16) & 0xffff;
        if (left == i) continue;
        if (LoadFromAddress(node + view_as<Address>(8), NumberType_Int32) != wantType) continue;
        Address m = view_as<Address>(LoadFromAddress(node + view_as<Address>(12), NumberType_Int32));
        if (view_as<int>(m) >= 0 && view_as<int>(m) < 0x10000) return;
        int cnt = LoadFromAddress(m + view_as<Address>(0x14), NumberType_Int32);
        Address arr = view_as<Address>(LoadFromAddress(m + view_as<Address>(8), NumberType_Int32));
        if (cnt <= 0 || cnt > 64 || (view_as<int>(arr) >= 0 && view_as<int>(arr) < 0x10000)) return;
        for (int j = 0; j < cnt; j++)
        {
            int r = LoadFromAddress(arr + view_as<Address>(j * 4), NumberType_Int32);
            if (r < 0) r = 0;
            if (r > 1000) r = 1000;
            Format(out, maxlen, "%s%s%d", out, j > 0 ? "," : "", r);
        }
        return;
    }
}

// The kit object of the spec: class, primary and its attachments, secondary, explosives, armour.
void BuildKit(int client, char[] out, int maxlen)
{
    char cls[128], qcls[300], primary[64] = "", secondary[64] = "", armor[96] = "", item[96], q[200];
    if (!ClassTemplate_Get(client, cls, sizeof(cls)) || cls[0] == '\0') strcopy(cls, sizeof(cls), "unknown");
    JsonString(cls, qcls, sizeof(qcls));
    int pw = GetPlayerWeaponSlot(client, 0);
    Classname(pw, primary, sizeof(primary));
    Classname(GetPlayerWeaponSlot(client, 1), secondary, sizeof(secondary));

    bool names = GetFeatureStatus(FeatureType_Native, "TheaterItem_Name") == FeatureStatus_Available && TheaterItem_Ready();
    char attachments[900] = "";
    if (names && pw > 0 && HasEntProp(pw, Prop_Send, "m_upgradeSlots"))
    {
        int n = GetEntPropArraySize(pw, Prop_Send, "m_upgradeSlots");
        for (int u = 0; u < n; u++)
        {
            int id = GetEntProp(pw, Prop_Send, "m_upgradeSlots", 4, u);
            if (id <= 0 || id == 255 || !TheaterItem_Name(TheaterCategory_Upgrade, id, item, sizeof(item))) continue;
            JsonString(item, q, sizeof(q));
            Format(attachments, sizeof(attachments), "%s%s%s", attachments, attachments[0] ? "," : "", q);
        }
    }
    if (names && HasEntProp(client, Prop_Send, "m_EquippedGear"))
    {
        int n = GetEntPropArraySize(client, Prop_Send, "m_EquippedGear");
        for (int i = 0; i < n && armor[0] == '\0'; i++)
        {
            int id = GetEntProp(client, Prop_Send, "m_EquippedGear", 4, i);
            if (id > 0 && TheaterItem_Name(TheaterCategory_Gear, id, item, sizeof(item)) && StrContains(item, "armor", false) != -1)
                strcopy(armor, sizeof(armor), item);
        }
    }
    // Explosives: every throwable carried, with the count the player has.
    char explosives[600] = "";
    int count = GetEntPropArraySize(client, Prop_Send, "m_hMyWeapons");
    for (int i = 0; i < count; i++)
    {
        int w = GetEntPropEnt(client, Prop_Send, "m_hMyWeapons", i);
        if (w <= 0 || !IsValidEntity(w) || !HasEntProp(w, Prop_Send, "m_bPinPulled")) continue;
        Classname(w, item, sizeof(item));
        if (StrContains(item, "healthkit") != -1) continue;
        int type = HasEntProp(w, Prop_Send, "m_iPrimaryAmmoType") ? GetEntProp(w, Prop_Send, "m_iPrimaryAmmoType") : -1;
        int n = type >= 0 ? GetEntProp(client, Prop_Send, "m_iAmmo", _, type) : 1;
        if (n < 0) n = 0;
        if (n > 1000) n = 1000;
        JsonString(item, q, sizeof(q));
        if (StrContains(explosives, q) != -1) continue;
        Format(explosives, sizeof(explosives), "%s%s%s:%d", explosives, explosives[0] ? "," : "", q, n);
    }
    char qp[140], qs[140], qa[200];
    JsonString(primary, qp, sizeof(qp));
    JsonString(secondary, qs, sizeof(qs));
    JsonString(armor, qa, sizeof(qa));
    Format(out, maxlen, "{\"class\":%s,\"primary\":%s,\"primary_attachments\":[%s],\"secondary\":%s,\"explosives\":{%s},\"armor\":%s}",
           qcls, qp, attachments, qs, explosives, qa);
}

// ===================================================================================================
// Players
// ===================================================================================================

public void Event_PlayerTeam(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client < 1 || !IsClientInGame(client)) return;
    int team = event.GetInt("team");
    if (team == g_idTeam[client]) return;
    if (g_life[client]) EndLife(client, false);
    if (g_declared[client])
    {
        NewId(g_id[client]);
        g_declared[client] = false;
    }
    g_idTeam[client] = 0;
    // Declared now, so a person on a team counts even before they spawn.
    if (team == TEAM_SECURITY || team == TEAM_INSURGENT) RequestFrame(Frame_Declare, GetClientUserId(client));
}

public void Frame_Declare(int userid)
{
    int client = GetClientOfUserId(userid);
    char ref[40];
    if (client > 0) Ref(client, ref, sizeof(ref));
}

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client < 1 || !IsClientInGame(client) || !IsPlayerAlive(client)) return;
    int team = GetClientTeam(client);
    if (team != TEAM_SECURITY && team != TEAM_INSURGENT) return;
    StartLife(client);
}

public Action Hook_TakeDamage(int victim, int &attacker, int &inflictor, float &damage, int &damagetype, int &weapon, float damageForce[3], float damagePosition[3])
{
    g_inflictor[victim][0] = '\0';
    if (inflictor > MaxClients && inflictor != attacker && IsValidEntity(inflictor))
    {
        char cls[64];
        GetEntityClassname(inflictor, cls, sizeof(cls));
        if (StrContains(cls, "weapon_") != 0)
        {
            strcopy(g_inflictor[victim], sizeof(g_inflictor[]), cls);
            g_inflictorTick[victim] = GetGameTickCount();
        }
    }
    return Plugin_Continue;
}

// A hit on a weapons cache, from either team: a defender's own grenade, rocket or fire damages it
// too. The game ignores some damage (club, crush and slash always; bullets unless the cache allows
// them; a team the objective is locked for), so the event is written only when its health dropped.
//
// A cache keeps its health in CBaseObject's own float (200 when full), not m_iHealth, which stays 0.
// It is neither networked nor in the data map, so it is read at its offset (found by RE of
// CBaseObject::OnTakeDamage, confirmed live on test: 200 -> 180 for a 20-point blast).
// (CACHE_HEALTH_OFFSET and the cache arrays are declared with the other globals.)

float CacheHealth(int cache)
{
    return GetEntDataFloat(cache, CACHE_HEALTH_OFFSET);
}

public Action Hook_CacheDamage(int cache, int &attacker, int &inflictor, float &damage, int &damagetype, int &weapon, float damageForce[3], float damagePosition[3])
{
    g_cacheHealthBefore[cache] = CacheHealth(cache);
    return Plugin_Continue;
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

// Who to credit with a hit on a cache: the attacker when it is a player, else the owner of what hit
// it. A suicide bomber's IED (gg2_bomber) has no thrower, so the game credits nobody, but its owner is
// the bomber.
int CacheBlame(int attacker, int inflictor)
{
    if (attacker >= 1 && attacker <= MaxClients && IsClientInGame(attacker)) return attacker;
    if (inflictor > MaxClients && IsValidEntity(inflictor) && HasEntProp(inflictor, Prop_Data, "m_hOwnerEntity"))
    {
        int owner = GetEntPropEnt(inflictor, Prop_Data, "m_hOwnerEntity");
        if (owner >= 1 && owner <= MaxClients && IsClientInGame(owner)) return owner;
    }
    return 0;
}

public void Hook_CacheDamagePost(int cache, int attacker, int inflictor, float damage, int damagetype, int weapon, const float damageForce[3], const float damagePosition[3])
{
    if (!g_active || g_cacheGone[cache]) return;
    float health = CacheHealth(cache);
    float lost = g_cacheHealthBefore[cache] - (health > 0.0 ? health : 0.0);
    if (lost <= 0.0) return;
    char a[40], cls[64], name[64], qw[140], line[400];
    int blame = CacheBlame(attacker, inflictor);
    RefOrNull(blame, a, sizeof(a));
    name[0] = '\0';
    if (inflictor > MaxClients && IsValidEntity(inflictor))
    {
        GetEntityClassname(inflictor, cls, sizeof(cls));
        if (StrContains(cls, "weapon_") != 0) strcopy(name, sizeof(name), cls);
    }
    if (name[0] == '\0' && weapon > MaxClients && IsValidEntity(weapon))
    {
        GetEntityClassname(weapon, cls, sizeof(cls));
        ItemName(cls, name, sizeof(name));
    }
    if (name[0] == '\0' && attacker >= 1 && attacker <= MaxClients && IsClientInGame(attacker))
    {
        GetClientWeapon(attacker, cls, sizeof(cls));
        ItemName(cls, name, sizeof(name));
    }
    JsonString(name, qw, sizeof(qw));
    // "by" is optional in the spec: left out when nobody is behind the hit.
    Format(line, sizeof(line), "\"type\":\"cache_damaged\",\"stage\":%d,\"weapon\":%s,\"amount\":%.1f",
           CacheObjective(cache), qw, lost);
    if (blame > 0)
    {
        StrCat(line, sizeof(line), ",\"by\":");
        StrCat(line, sizeof(line), a);
    }
    WriteEvent(line);
    if (health > 0.0) return;

    // Destroyed. The game fires object_destroyed (inside this damage, so before this hook) only when it
    // credits a player; a cache blown by something nobody is credited with (a suicide bomber's IED)
    // gets no event, so it is written here, credited as above.
    g_cacheGone[cache] = true;
    int cp = CacheObjective(cache);
    if (g_cacheEventTick == GetGameTickCount() || cp < 0 || cp >= g_stages) return;
    g_captured[cp] = true;
    g_lastCaptured = cp;
    Format(line, sizeof(line), "\"type\":\"cache_destroyed\",\"stage\":%d,\"by\":%s,\"weapon\":%s", cp, a, qw);
    WriteEvent(line);
}

// What dealt the damage: the inflictor's class when it was not the attacker (a grenade, a rocket, a
// cache), else the event's weapon as an item name.
void DamageWeapon(int victim, Event event, char[] out, int maxlen)
{
    if (g_inflictor[victim][0] != '\0' && g_inflictorTick[victim] == GetGameTickCount())
    {
        strcopy(out, maxlen, g_inflictor[victim]);
        return;
    }
    char raw[64];
    event.GetString("weapon", raw, sizeof(raw));
    ItemName(raw, out, maxlen);
}

public void Event_PlayerHurt(Event event, const char[] name, bool dontBroadcast)
{
    if (!g_active) return;
    int victim = GetClientOfUserId(event.GetInt("userid"));
    char v[40], a[40], weapon[64], qw[140], line[400];
    if (!Ref(victim, v, sizeof(v)) || !g_life[victim]) return;
    RefOrNull(GetClientOfUserId(event.GetInt("attacker")), a, sizeof(a));
    DamageWeapon(victim, event, weapon, sizeof(weapon));
    JsonString(weapon, qw, sizeof(qw));
    int hitgroup = event.GetInt("hitgroup");
    if (hitgroup < 0 || hitgroup > 7) hitgroup = 0;
    Format(line, sizeof(line), "\"type\":\"damage\",\"attacker\":%s,\"victim\":%s,\"weapon\":%s,\"hitgroup\":%d,\"amount\":%d",
           a, v, qw, hitgroup, event.GetInt("dmg_health"));
    WriteEvent(line);
}

public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
    if (!g_active) return;
    int victim = GetClientOfUserId(event.GetInt("userid"));
    char v[40], a[40], weapon[64], qw[140], line[400];
    if (!Ref(victim, v, sizeof(v)) || !g_life[victim]) return;
    RefOrNull(GetClientOfUserId(event.GetInt("attacker")), a, sizeof(a));
    DamageWeapon(victim, event, weapon, sizeof(weapon));
    JsonString(weapon, qw, sizeof(qw));
    // The kill is at the life's end: the same tick, so the reader finds the victim alive at it.
    EndLife(victim, true);
    Format(line, sizeof(line), "\"type\":\"kill\",\"attacker\":%s,\"victim\":%s,\"weapon\":%s", a, v, qw);
    WriteEvent(line);
}

// ===================================================================================================
// Shots and reloads
// ===================================================================================================

public MRESReturn Detour_FirePre(int player, DHookParam p)
{
    g_shooter = -1;
    if (!g_active || player < 1 || player > MaxClients || !g_life[player]) return MRES_Ignored;
    float dir[3], spread[3];
    p.GetVector(1, g_shotSrc);
    p.GetVector(2, dir);
    p.GetVector(3, spread);
    DirFromVector(dir, g_shotDir);
    g_shotSpread = Clamp(FloatAbs(spread[0]), 0.0, 180.0);
    int weapon = GetEntPropEnt(player, Prop_Send, "m_hActiveWeapon");
    Classname(weapon, g_shotWeapon, sizeof(g_shotWeapon));
    if (weapon > 0 && weapon <= MAX_ENTS) g_ammoType[weapon] = p.Get(6);
    if (g_shotWeapon[0] == '\0') strcopy(g_shotWeapon, sizeof(g_shotWeapon), "unknown");
    g_pellets = 0;
    g_shooter = player;
    return MRES_Ignored;
}

public MRESReturn Detour_TracePre(DHookParam p)
{
    if (g_shooter == -1 || g_pellets >= MAX_PELLETS) return MRES_Ignored;
    float dir[3];
    p.GetVector(2, dir);
    DirFromVector(dir, g_pellet[g_pellets]);
    g_pellets++;
    return MRES_Ignored;
}

public MRESReturn Detour_FirePost(int player, DHookParam p)
{
    if (g_shooter != player || g_shooter == -1) return MRES_Ignored;
    g_shooter = -1;
    char ref[40], qw[140], origin[96], line[2400];
    if (!Ref(player, ref, sizeof(ref))) return MRES_Ignored;
    JsonString(g_shotWeapon, qw, sizeof(qw));
    Pos(g_shotSrc, origin, sizeof(origin));
    Format(line, sizeof(line), "\"type\":\"shot\",\"player\":%s,\"weapon\":%s,\"origin\":%s,\"dir\":[%.2f,%.2f],\"spread\":%.3f",
           ref, qw, origin, g_shotDir[0], g_shotDir[1], g_shotSpread);
    if (g_pellets > 1)
    {
        StrCat(line, sizeof(line), ",\"pellets\":[");
        for (int i = 0; i < g_pellets; i++)
            Format(line, sizeof(line), "%s%s[%.2f,%.2f]", line, i > 0 ? "," : "", g_pellet[i][0], g_pellet[i][1]);
        StrCat(line, sizeof(line), "]");
    }
    WriteEvent(line);
    return MRES_Ignored;
}

public void Event_WeaponReload(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    char ref[40], cls[64], qw[140], line[300];
    if (!Ref(client, ref, sizeof(ref)) || !g_life[client]) return;
    int weapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
    Classname(weapon, cls, sizeof(cls));
    if (cls[0] == '\0') return;
    if (weapon <= MAX_ENTS) g_cycled[weapon] = false;
    int clip = RoundsIn(weapon);
    if (clip < 0) clip = 0;
    JsonString(cls, qw, sizeof(qw));
    Format(line, sizeof(line), "\"type\":\"reload_start\",\"player\":%s,\"weapon\":%s,\"kind\":\"%s\",\"clip\":%d",
           ref, qw, clip > 0 ? "tactical" : "empty", clip);
    WriteEvent(line);
}

public MRESReturn Detour_FinishPre(int weapon)
{
    if (weapon > 0 && weapon <= MAX_ENTS && IsValidEntity(weapon) && HasEntProp(weapon, Prop_Send, "m_iClip1"))
        g_preClip[weapon] = GetEntProp(weapon, Prop_Send, "m_iClip1");
    return MRES_Ignored;
}

public MRESReturn Detour_FinishPost(int weapon)
{
    ReloadEnd(weapon, false, true);
    return MRES_Ignored;
}

public MRESReturn Detour_AbortPre(int weapon)
{
    if (weapon > 0 && IsValidEntity(weapon) && HasEntProp(weapon, Prop_Data, "m_bInReload") && GetEntProp(weapon, Prop_Data, "m_bInReload"))
        ReloadEnd(weapon, true, false);
    return MRES_Ignored;
}

void ReloadEnd(int weapon, bool aborted, bool finished)
{
    int client = OwnerOf(weapon);
    char ref[40], cls[64], qw[140], line[400];
    if (client < 0 || !Ref(client, ref, sizeof(ref)) || !g_life[client] || weapon > MAX_ENTS) return;
    Classname(weapon, cls, sizeof(cls));
    JsonString(cls, qw, sizeof(qw));
    int clip = RoundsIn(weapon);
    if (clip < 0) clip = 0;
    bool shell = g_cycled[weapon];
    // A shell-by-shell reload ends early when the player fires out of it.
    bool interrupted = aborted || (shell && finished && (GetClientButtons(client) & INS_FIRE));
    Format(line, sizeof(line), "\"type\":\"reload_end\",\"player\":%s,\"weapon\":%s,\"clip\":%d,\"interrupted\":%s",
           ref, qw, clip, interrupted ? "true" : "false");
    if (finished && !shell && HasEntProp(weapon, Prop_Send, "m_iClip1"))
    {
        int pre = g_preClip[weapon], post = GetEntProp(weapon, Prop_Send, "m_iClip1");
        if (pre >= 0 && pre < 255 && post >= 0 && post < 255)
            Format(line, sizeof(line), "%s,\"mag_out\":%d,\"mag_in\":%d", line, pre, post);
    }
    g_cycled[weapon] = false;
    WriteEvent(line);
}

public MRESReturn Detour_CyclePost(int weapon)
{
    int client = OwnerOf(weapon);
    char ref[40], cls[64], qw[140], line[300];
    if (client < 0 || weapon > MAX_ENTS || !Ref(client, ref, sizeof(ref)) || !g_life[client]) return MRES_Ignored;
    g_cycled[weapon] = true;
    Classname(weapon, cls, sizeof(cls));
    g_shellLoaded.SetValue(cls, true);
    JsonString(cls, qw, sizeof(qw));
    int clip = RoundsIn(weapon);
    if (clip < 0) clip = 0;
    Format(line, sizeof(line), "\"type\":\"round_loaded\",\"player\":%s,\"weapon\":%s,\"clip\":%d", ref, qw, clip);
    WriteEvent(line);
    return MRES_Ignored;
}

// The rack: the first draw after a spawn or resupply chambers a round.
public MRESReturn Detour_DeployPre(int weapon)
{
    if (weapon > 0 && weapon <= MAX_ENTS && IsValidEntity(weapon) && HasEntProp(weapon, Prop_Send, "m_bFirstDeploy"))
        g_rackPending[weapon] = GetEntProp(weapon, Prop_Send, "m_bFirstDeploy") != 0;
    return MRES_Ignored;
}

public MRESReturn Detour_DeployCompletePost(int weapon)
{
    if (weapon <= 0 || weapon > MAX_ENTS || !g_rackPending[weapon]) return MRES_Ignored;
    g_rackPending[weapon] = false;
    int client = OwnerOf(weapon);
    char ref[40], cls[64], qw[140], line[300];
    if (client < 0 || !Ref(client, ref, sizeof(ref)) || !g_life[client]) return MRES_Ignored;
    Classname(weapon, cls, sizeof(cls));
    // Throwables have no round to chamber.
    if (HasEntProp(weapon, Prop_Send, "m_bPinPulled")) return MRES_Ignored;
    JsonString(cls, qw, sizeof(qw));
    Format(line, sizeof(line), "\"type\":\"rack\",\"player\":%s,\"weapon\":%s", ref, qw);
    WriteEvent(line);
    return MRES_Ignored;
}

public void Event_FireMode(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    char ref[40], cls[64], qw[140], line[300], mode[8];
    if (!Ref(client, ref, sizeof(ref)) || !g_life[client]) return;
    switch (event.GetInt("firemode"))
    {
        case 0: strcopy(mode, sizeof(mode), "semi");
        case 1: strcopy(mode, sizeof(mode), "burst");
        case 2: strcopy(mode, sizeof(mode), "auto");
        default: return;    // rapid, slow, bolt, pump: not in the format
    }
    Classname(GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon"), cls, sizeof(cls));
    if (cls[0] == '\0') return;
    JsonString(cls, qw, sizeof(qw));
    Format(line, sizeof(line), "\"type\":\"fire_mode\",\"player\":%s,\"weapon\":%s,\"mode\":\"%s\"", ref, qw, mode);
    WriteEvent(line);
}

// ===================================================================================================
// Throwables and launchers
// ===================================================================================================

bool IsThrowable(int weapon, char[] cls, int maxlen)
{
    Classname(weapon, cls, maxlen);
    return cls[0] != '\0' && StrContains(cls, "healthkit") == -1;
}

public MRESReturn Detour_PrimePost(int weapon)
{
    int client = OwnerOf(weapon);
    char ref[40], cls[64], qw[140], line[300];
    if (client < 0 || !IsThrowable(weapon, cls, sizeof(cls)) || !Ref(client, ref, sizeof(ref)) || !g_life[client]) return MRES_Ignored;
    g_armed[client]   = EntIndexToEntRef(weapon);
    g_spoonAt[client] = -1.0;
    JsonString(cls, qw, sizeof(qw));
    Format(line, sizeof(line), "\"type\":\"pin_pulled\",\"player\":%s,\"weapon\":%s", ref, qw);
    WriteEvent(line);
    return MRES_Ignored;
}

public MRESReturn Detour_SpoonPost(int weapon)
{
    int client = OwnerOf(weapon);
    if (client > 0) g_spoonAt[client] = GetGameTime();
    return MRES_Ignored;
}

public MRESReturn Detour_DropPre(int weapon, DHookParam p)
{
    int client = p.Get(1);
    if (client >= 1 && client <= MaxClients) g_dropping[client] = true;
    return MRES_Ignored;
}

public MRESReturn Detour_DropPost(int weapon, DHookParam p)
{
    int client = p.Get(1);
    if (client >= 1 && client <= MaxClients) g_dropping[client] = false;
    return MRES_Ignored;
}

public MRESReturn Detour_Emit(int weapon, DHookParam p)
{
    int client = p.IsNull(5) ? -1 : p.Get(5);
    if (client < 1 || client > MaxClients) client = OwnerOf(weapon);
    char ref[40], cls[64], qw[140], origin[96], line[400];
    if (client < 1 || !IsThrowable(weapon, cls, sizeof(cls)) || !Ref(client, ref, sizeof(ref))) return MRES_Ignored;
    JsonString(cls, qw, sizeof(qw));
    float o[3], v[3], dir[2];
    for (int i = 0; i < 3; i++)
    {
        o[i] = p.GetObjectVar(1, i * 4, ObjectValueType_Float);
        v[i] = p.GetObjectVar(3, i * 4, ObjectValueType_Float);
    }
    float cooked = -1.0;
    if (g_spoonAt[client] >= 0.0 && EntRefToEntIndex(g_armed[client]) == weapon)
        cooked = Clamp(GetGameTime() - g_spoonAt[client], 0.0, 10.0);
    g_armed[client]   = INVALID_ENT_REFERENCE;
    g_spoonAt[client] = -1.0;
    if (g_dropping[client])
    {
        GetClientAbsOrigin(client, o);
        Pos(o, origin, sizeof(origin));
        Format(line, sizeof(line), "\"type\":\"throw\",\"player\":%s,\"weapon\":%s,\"origin\":%s,\"dropped\":true", ref, qw, origin);
    }
    else
    {
        Pos(o, origin, sizeof(origin));
        DirFromVector(v, dir);
        Format(line, sizeof(line), "\"type\":\"throw\",\"player\":%s,\"weapon\":%s,\"origin\":%s,\"dir\":[%.2f,%.2f]", ref, qw, origin, dir[0], dir[1]);
    }
    if (cooked >= 0.0) Format(line, sizeof(line), "%s,\"cooked\":%.3f", line, cooked);
    WriteEvent(line);
    return MRES_Ignored;
}

// A prepared throwable put away without going off: only a molotov can be (frags cannot be re-pinned).
void CheckCancel(int client)
{
    int weapon = EntRefToEntIndex(g_armed[client]);
    if (weapon == INVALID_ENT_REFERENCE || weapon <= 0)
    {
        g_armed[client] = INVALID_ENT_REFERENCE;
        return;
    }
    bool pinned = GetEntProp(weapon, Prop_Send, "m_bPinPulled") != 0;
    bool inHand = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon") == weapon;
    if (pinned && inHand) return;
    g_armed[client] = INVALID_ENT_REFERENCE;
    char ref[40], cls[64], qw[140], line[300];
    if (!Ref(client, ref, sizeof(ref))) return;
    Classname(weapon, cls, sizeof(cls));
    JsonString(cls, qw, sizeof(qw));
    Format(line, sizeof(line), "\"type\":\"throw_cancelled\",\"player\":%s,\"weapon\":%s", ref, qw);
    WriteEvent(line);
}

// A rocket or launcher round: its position and velocity are set a frame after the event.
public void Event_MissileLaunched(Event event, const char[] name, bool dontBroadcast)
{
    if (!g_active) return;
    int entity = event.GetInt("entityid");
    if (entity <= 0 || !IsValidEntity(entity)) return;
    int row[3];
    row[0] = event.GetInt("userid");
    row[1] = EntIndexToEntRef(entity);
    row[2] = GetGameTickCount();
    g_launches.PushArray(row);
}

void ReadLaunches(int tick)
{
    for (int i = g_launches.Length - 1; i >= 0; i--)
    {
        int row[3];
        g_launches.GetArray(i, row);
        if (row[2] >= tick) continue;
        g_launches.Erase(i);
        int entity = EntRefToEntIndex(row[1]);
        int client = GetClientOfUserId(row[0]);
        if (entity == INVALID_ENT_REFERENCE || entity <= 0) continue;
        if (entity <= MAX_ENTS && g_shellRef[entity] == row[1]) continue;    // a fire support shell
        char ref[40], cls[64], qw[140], origin[96], line[400];
        if (!Ref(client, ref, sizeof(ref))) continue;
        Classname(GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon"), cls, sizeof(cls));
        if (cls[0] == '\0') Classname(entity, cls, sizeof(cls));
        JsonString(cls, qw, sizeof(qw));
        float o[3], v[3], dir[2];
        GetEntPropVector(entity, Prop_Data, "m_vecAbsOrigin", o);
        GetEntPropVector(entity, Prop_Data, "m_vecAbsVelocity", v);
        Pos(o, origin, sizeof(origin));
        DirFromVector(v, dir);
        Format(line, sizeof(line), "\"type\":\"throw\",\"player\":%s,\"weapon\":%s,\"origin\":%s,\"dir\":[%.2f,%.2f]", ref, qw, origin, dir[0], dir[1]);
        WriteEventAt(TickTime(row[2]), line);
    }
}

public void Event_Detonate(Event event, const char[] name, bool dontBroadcast)
{
    if (!g_active) return;
    char cls[64], qw[140], p[96], ref[40], line[400];
    Classname(event.GetInt("entityid"), cls, sizeof(cls));
    if (cls[0] == '\0') strcopy(cls, sizeof(cls), StrEqual(name, "missile_detonate") ? "rocket" : "grenade");
    JsonString(cls, qw, sizeof(qw));
    float pos[3];
    pos[0] = event.GetFloat("x");
    pos[1] = event.GetFloat("y");
    pos[2] = event.GetFloat("z");
    Pos(pos, p, sizeof(p));
    Format(line, sizeof(line), "\"type\":\"detonate\",\"weapon\":%s,\"pos\":%s", qw, p);
    if (Ref(GetClientOfUserId(event.GetInt("userid")), ref, sizeof(ref)))
        Format(line, sizeof(line), "%s,\"player\":%s", line, ref);
    WriteEvent(line);
}

// ===================================================================================================
// Kit, resupply, drops and pickups
// ===================================================================================================

public Action Cmd_Resupply(int client, const char[] command, int argc)
{
    if (client > 0) { g_resupplyCmd[client] = 1; g_resupplyCmdTick[client] = GetGameTickCount(); }
    return Plugin_Continue;
}

public Action Cmd_Confirm(int client, const char[] command, int argc)
{
    if (client > 0) { g_resupplyCmd[client] = 2; g_resupplyCmdTick[client] = GetGameTickCount(); }
    return Plugin_Continue;
}

public MRESReturn Detour_ResupplyPre(int client, DHookParam p)
{
    if (client >= 1 && client <= MaxClients) g_inResupply[client] = true;
    return MRES_Ignored;
}

public MRESReturn Detour_ResupplyPost(int client, DHookParam p)
{
    if (client < 1 || client > MaxClients) return MRES_Ignored;
    g_inResupply[client] = false;
    char ref[40], line[2300];
    if (!Ref(client, ref, sizeof(ref)) || !g_life[client]) return MRES_Ignored;
    bool kitChange = g_resupplyCmd[client] == 2 && GetGameTickCount() - g_resupplyCmdTick[client] < g_tickrate;
    g_resupplyCmd[client] = 0;
    // A kit handed over without the buy menu's confirm (inventory_resupply, or LoadoutSaverSlots'
    // loads: issue #148) is a kit change too when it differs from the last one written.
    char kit[2048];
    BuildKit(client, kit, sizeof(kit));
    if (!StrEqual(kit, g_lastKit[client])) kitChange = true;
    if (kitChange)
    {
        strcopy(g_lastKit[client], sizeof(g_lastKit[]), kit);
        Format(line, sizeof(line), "\"type\":\"kit_change\",\"player\":%s,\"kit\":%s", ref, kit);
    }
    else
    {
        Format(line, sizeof(line), "\"type\":\"resupply\",\"player\":%s", ref);
    }
    WriteEvent(line);
    return MRES_Ignored;
}

// A weapon leaves a player's hands. Only a drop into the world counts: the game and plugins also take
// weapons away (at a round start, or a bot loadout swapped at the freeze's end) and delete them. So the
// event is written a frame later, at the drop's time, only if the player was alive and the weapon is
// still there.
public void Hook_WeaponDrop(int client, int weapon)
{
    char ref[40], cls[64], qw[140], p[96], line[400];
    if (weapon <= 0 || !IsValidEntity(weapon) || g_inResupply[client] || !g_life[client] || !Ref(client, ref, sizeof(ref))) return;
    Classname(weapon, cls, sizeof(cls));
    if (cls[0] == '\0') return;
    g_dropTick[client] = GetGameTickCount();
    strcopy(g_dropItem[client], sizeof(g_dropItem[]), cls);
    JsonString(cls, qw, sizeof(qw));
    float pos[3];
    GetClientAbsOrigin(client, pos);
    Pos(pos, p, sizeof(p));
    Format(line, sizeof(line), "\"type\":\"drop\",\"player\":%s,\"item\":%s,\"pos\":%s", ref, qw, p);
    int clip = RoundsIn(weapon);
    if (clip >= 0) Format(line, sizeof(line), "%s,\"clip\":%d", line, clip);
    DataPack pack = new DataPack();
    pack.WriteCell(EntIndexToEntRef(weapon));
    pack.WriteFloat(Now());
    pack.WriteString(g_round);
    pack.WriteString(line);
    RequestFrame(Frame_Drop, pack);
}

public void Frame_Drop(DataPack pack)
{
    pack.Reset();
    int weapon = EntRefToEntIndex(pack.ReadCell());
    float t = pack.ReadFloat();
    char round[40], line[400];
    pack.ReadString(round, sizeof(round));
    pack.ReadString(line, sizeof(line));
    delete pack;
    if (weapon == INVALID_ENT_REFERENCE || !IsValidEntity(weapon)) return;    // deleted, not dropped
    if (!StrEqual(round, g_round)) return;                                    // that round's file is closed
    WriteEventAt(t, line);
}

public void Hook_WeaponEquip(int client, int weapon)
{
    // The loadout handed out at a spawn or resupply is not a pickup.
    // Nor is a weapon created to be given (a bot loadout swapped at the freeze's end): a pickup takes one
    // that was already in the world.
    if (!g_life[client] || g_inResupply[client] || GetGameTickCount() - g_spawnTick[client] < 2 * g_tickrate) return;
    char ref[40], cls[64], qw[140], qr[140], line[400];
    if (weapon <= 0 || weapon > MAX_ENTS || !IsValidEntity(weapon) || GetGameTickCount() - g_createdTick[weapon] <= 1
        || !Ref(client, ref, sizeof(ref))) return;
    Classname(weapon, cls, sizeof(cls));
    if (cls[0] == '\0') return;
    JsonString(cls, qw, sizeof(qw));
    int clip = RoundsIn(weapon);
    Format(line, sizeof(line), "\"type\":\"pickup\",\"player\":%s,\"item\":%s,\"clip\":%d", ref, qw, clip < 0 ? 0 : clip);
    if (g_dropTick[client] == GetGameTickCount() && g_dropItem[client][0] != '\0')
    {
        JsonString(g_dropItem[client], qr, sizeof(qr));
        Format(line, sizeof(line), "%s,\"replaced\":%s", line, qr);
    }
    WriteEvent(line);
}

// ===================================================================================================
// Movement, senses
// ===================================================================================================

public MRESReturn Detour_Jumped(int client)
{
    char ref[40], p[96], line[200];
    if (client < 1 || client > MaxClients || !g_life[client] || !Ref(client, ref, sizeof(ref))) return MRES_Ignored;
    float pos[3];
    GetClientAbsOrigin(client, pos);
    Pos(pos, p, sizeof(p));
    Format(line, sizeof(line), "\"type\":\"jump\",\"player\":%s,\"pos\":%s", ref, p);
    WriteEvent(line);
    return MRES_Ignored;
}

public MRESReturn Detour_Blind(int client, DHookParam p)
{
    char ref[40], line[240];
    if (client < 1 || client > MaxClients || !g_life[client] || !Ref(client, ref, sizeof(ref))) return MRES_Ignored;
    float hold = Clamp(p.Get(1), 0.0, 60.0), fade = Clamp(p.Get(2), 0.0, 60.0), alpha = Clamp(p.Get(3), 0.0, 255.0);
    Format(line, sizeof(line), "\"type\":\"blinded\",\"player\":%s,\"hold\":%.3f,\"fade\":%.3f,\"alpha\":%d", ref, hold, fade, RoundToNearest(alpha));
    WriteEvent(line);
    return MRES_Ignored;
}

void Nvg(int gear, bool on)
{
    int client = OwnerOf(gear);
    char ref[40], line[160];
    if (client < 0 || !g_life[client] || !Ref(client, ref, sizeof(ref))) return;
    Format(line, sizeof(line), "\"type\":\"nvg\",\"player\":%s,\"on\":%s", ref, on ? "true" : "false");
    WriteEvent(line);
}

public MRESReturn Detour_NvgOn(int gear)  { Nvg(gear, true);  return MRES_Ignored; }
public MRESReturn Detour_NvgOff(int gear) { Nvg(gear, false); return MRES_Ignored; }

// ===================================================================================================
// World: doors, breakables, fire support
// ===================================================================================================

public Action Hook_DoorUse(int entity, int activator, int caller, UseType type, float value)
{
    if (entity > 0 && entity <= MAX_ENTS && activator >= 1 && activator <= MaxClients)
    {
        g_doorUser[entity]     = GetClientUserId(activator);
        g_doorUserTick[entity] = GetGameTickCount();
    }
    return Plugin_Continue;
}

int HammerId(int entity)
{
    return HasEntProp(entity, Prop_Data, "m_iHammerID") ? GetEntProp(entity, Prop_Data, "m_iHammerID") : 0;
}

public void Output_Door(const char[] output, int caller, int activator, float delay)
{
    if (!g_active || caller <= 0 || caller > MAX_ENTS) return;
    char line[240], ref[40];
    Format(line, sizeof(line), "\"type\":\"door\",\"entity\":%d,\"state\":\"%s\"", caller, StrEqual(output, "OnOpen") ? "open" : "closed");
    int user = activator >= 1 && activator <= MaxClients ? activator : -1;
    if (user < 0 && GetGameTickCount() - g_doorUserTick[caller] < 2 * g_tickrate) user = GetClientOfUserId(g_doorUser[caller]);
    if (user > 0 && Ref(user, ref, sizeof(ref))) Format(line, sizeof(line), "%s,\"player\":%s", line, ref);
    int hammer = HammerId(caller);
    if (hammer > 0) Format(line, sizeof(line), "%s,\"hammer\":%d", line, hammer);
    WriteEvent(line);
}

public void Output_Break(const char[] output, int caller, int activator, float delay)
{
    if (!g_active || caller <= 0 || caller > 65535) return;
    char cls[64], qc[140], weapon[64] = "", qw[140], ref[40], line[400];
    Classname(caller, cls, sizeof(cls));
    if (cls[0] == '\0') return;
    JsonString(cls, qc, sizeof(qc));
    Format(line, sizeof(line), "\"type\":\"break\",\"entity\":%d,\"class\":%s", caller, qc);
    int player = -1;
    if (activator >= 1 && activator <= MaxClients)
    {
        player = activator;
        Classname(GetEntPropEnt(activator, Prop_Send, "m_hActiveWeapon"), weapon, sizeof(weapon));
    }
    else if (activator > MaxClients && IsValidEntity(activator))
    {
        // A grenade or rocket broke it: its thrower did.
        Classname(activator, weapon, sizeof(weapon));
        if (HasEntProp(activator, Prop_Send, "m_hThrower")) player = GetEntPropEnt(activator, Prop_Send, "m_hThrower");
        if ((player < 1 || player > MaxClients) && HasEntProp(activator, Prop_Send, "m_hOwnerEntity")) player = GetEntPropEnt(activator, Prop_Send, "m_hOwnerEntity");
    }
    if (player >= 1 && player <= MaxClients && Ref(player, ref, sizeof(ref))) Format(line, sizeof(line), "%s,\"player\":%s", line, ref);
    if (weapon[0] != '\0')
    {
        JsonString(weapon, qw, sizeof(qw));
        Format(line, sizeof(line), "%s,\"weapon\":%s", line, qw);
    }
    int hammer = HammerId(caller);
    if (hammer > 0) Format(line, sizeof(line), "%s,\"hammer\":%d", line, hammer);
    WriteEvent(line);
}

public void FireSupport_OnCallResult(int client, const char[] supportType, const float target[3], bool hasTarget, const char[] failure)
{
    if (!hasTarget || failure[0] != '\0') return;
    char ref[40], kind[140], p[96], line[400];
    if (!Ref(client, ref, sizeof(ref))) return;
    JsonString(supportType, kind, sizeof(kind));
    Pos(target, p, sizeof(p));
    Format(line, sizeof(line), "\"type\":\"fire_support_call\",\"player\":%s,\"kind\":%s,\"target\":%s", ref, kind, p);
    WriteEvent(line);
}

public void FireSupport_OnShell(int client, const char[] supportType, int projectile)
{
    if (projectile <= 0 || projectile > MAX_ENTS || !IsValidEntity(projectile)) return;
    g_shellRef[projectile] = EntIndexToEntRef(projectile);
    strcopy(g_shellKind[projectile], sizeof(g_shellKind[]), supportType);
}

// ===================================================================================================
// Objectives and the round clock
// ===================================================================================================

public void Event_ZoneTouch(Event event, const char[] name, bool dontBroadcast)
{
    if (!g_active || g_activeStage < 0 || event.GetInt("area") != g_activeStage) return;
    int client = GetClientOfUserId(event.GetInt("player"));
    char ref[40], line[200];
    if (client < 1 || !g_life[client] || !Ref(client, ref, sizeof(ref))) return;
    bool enter = StrEqual(name, "controlpoint_starttouch");
    if (enter == g_inZone[client]) return;
    g_inZone[client] = enter;
    Format(line, sizeof(line), "\"type\":\"%s\",\"player\":%s,\"stage\":%d", enter ? "zone_enter" : "zone_leave", ref, g_activeStage);
    WriteEvent(line);
}

public void Event_Captured(Event event, const char[] name, bool dontBroadcast)
{
    int cp = event.GetInt("cp");
    if (!g_active || cp < 0 || cp >= g_stages) return;
    g_captured[cp]  = true;
    g_lastCaptured  = cp;
    char line[200];
    Format(line, sizeof(line), "\"type\":\"capture_end\",\"stage\":%d,\"attackers_alive\":%d", cp, AliveOnTeam(event.GetInt("team")));
    WriteEvent(line);
}

public void Event_ObjectDestroyed(Event event, const char[] name, bool dontBroadcast)
{
    g_cacheEventTick = GetGameTickCount();
    int cp = event.GetInt("cp");
    if (!g_active || cp < 0 || cp >= g_stages) return;
    g_captured[cp] = true;
    g_lastCaptured = cp;
    char by[40], raw[64], weapon[64], qw[140], line[300];
    RefOrNull(event.GetInt("attacker"), by, sizeof(by));    // a client index here, not a userid
    event.GetString("weapon", raw, sizeof(raw));
    ItemName(raw, weapon, sizeof(weapon));
    JsonString(weapon, qw, sizeof(qw));
    Format(line, sizeof(line), "\"type\":\"cache_destroyed\",\"stage\":%d,\"by\":%s,\"weapon\":%s", cp, by, qw);
    WriteEvent(line);
}

void PollObjectives()
{
    char line[200];
    int res = ObjectiveResource();
    if (res != -1)
    {
        int active = GetEntProp(res, Prop_Send, "m_nActivePushPointIndex");
        if (active != g_activeStage)
        {
            // Everyone standing in the old zone leaves it.
            for (int c = 1; c <= MaxClients; c++)
            {
                if (!g_inZone[c]) continue;
                g_inZone[c] = false;
                if (g_activeStage >= 0)
                {
                    Format(line, sizeof(line), "\"type\":\"zone_leave\",\"player\":\"%s\",\"stage\":%d", g_id[c], g_activeStage);
                    WriteEvent(line);
                }
            }
            g_activeStage = active;
            g_capping = 0;
            if (active >= 0 && active < g_stages)
            {
                bool cache = HasEntProp(res, Prop_Send, "m_iObjectType") && GetEntProp(res, Prop_Send, "m_iObjectType", _, active) == 0;
                Format(line, sizeof(line), "\"type\":\"objective_active\",\"stage\":%d,\"kind\":\"%s\"", active, cache ? "cache" : "capture");
                WriteEvent(line);
            }
        }
        if (g_activeStage >= 0 && g_activeStage < g_stages)
        {
            int capping = GetEntProp(res, Prop_Send, "m_iCappingTeam", _, g_activeStage);
            if (capping != g_capping)
            {
                if (capping >= TEAM_SECURITY && g_capping == 0)
                {
                    Format(line, sizeof(line), "\"type\":\"capture_start\",\"stage\":%d,\"attackers_alive\":%d", g_activeStage, AliveOnTeam(capping));
                    WriteEvent(line);
                }
                else if (capping == 0 && g_capping >= TEAM_SECURITY && !g_captured[g_activeStage])
                {
                    Format(line, sizeof(line), "\"type\":\"capture_interrupted\",\"stage\":%d,\"attackers_alive\":%d", g_activeStage, AliveOnTeam(g_capping));
                    WriteEvent(line);
                }
                g_capping = capping;
            }
        }
    }

    bool counter = view_as<bool>(GameRules_GetProp("m_bCounterAttack"));
    if (counter != g_counter)
    {
        if (counter) g_counterStage = g_lastCaptured >= 0 ? g_lastCaptured : (g_activeStage >= 0 ? g_activeStage : 0);
        if (g_counterStage >= 0 && g_counterStage < g_stages)
        {
            Format(line, sizeof(line), "\"type\":\"%s\",\"stage\":%d", counter ? "counterattack_start" : "counterattack_end", g_counterStage);
            WriteEvent(line);
        }
        g_counter = counter;
    }

    float deadline = GameRules_GetPropFloat("m_flRoundStartTime") + GameRules_GetPropFloat("m_flRoundLength") - g_zeroGameTime;
    if (deadline < 0.0) deadline = 0.0;
    if (FloatAbs(deadline - g_deadline) > 0.05)
    {
        g_deadline = deadline;
        Format(line, sizeof(line), "\"type\":\"round_timer\",\"deadline\":%.3f", deadline);
        WriteEvent(line);
    }
}

// ===================================================================================================
// Settings: the cvars mapgen asked for, the tickrate, and the theater file's name and SHA-256
// ===================================================================================================

static const char g_cvarPrefixes[][] =
{
    "mp_cp_", "mp_checkpoint_counterattack_", "sm_respawn_", "sm_botspawn", "mp_supply_", "mp_player_resupply_",
    "ins_bot_", "bot_", "mp_friendlyfire", "mp_friendly_fire_", "mp_fire_support_", "sm_firesupport_",
    "mp_roundtime", "mp_timer_"
};

// The reader refuses a key naming a person and any value that looks like a SteamID or an IP address.
static const char g_identityWords[][] =
{
    "name", "names", "nick", "nickname", "username", "playername", "persona", "steam", "steamid",
    "steamid64", "steamid3", "accountid", "account", "userid", "uniqueid", "ip", "ipaddress", "addr",
    "address", "email"
};

bool SafeCvar(const char[] name, const char[] value)
{
    for (int i = 0; name[i] != '\0'; i++)
    {
        int ch = name[i];
        if (!((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_')) return false;
    }
    char words[16][64];
    int n = ExplodeString(name, "_", words, sizeof(words), sizeof(words[]));
    for (int w = 0; w < n; w++)
        for (int k = 0; k < sizeof(g_identityWords); k++)
            if (StrEqual(words[w], g_identityWords[k])) return false;
    if (strlen(value) > 256 || StrContains(value, "STEAM_", false) != -1 || StrContains(value, "7656119") != -1
        || StrContains(value, "[U:1:") != -1)
        return false;
    // Anything with three dots between digits could read as an IPv4 address.
    int dots = 0;
    for (int i = 0; value[i] != '\0'; i++)
    {
        if (value[i] < 0x20 || value[i] > 0x7e) return false;
        if (value[i] == '.') dots++;
    }
    return dots < 3;
}

void BuildSettings()
{
    char cvars[12000] = "", name[160], value[300], qn[340], qv[640];
    bool isCommand;
    int flags, count = 0;
    char desc[2];
    Handle it = FindFirstConCommand(name, sizeof(name), isCommand, flags, desc, sizeof(desc));
    if (it != null)
    {
        do
        {
            if (isCommand) continue;
            bool want = false;
            for (int i = 0; i < sizeof(g_cvarPrefixes) && !want; i++)
                want = strncmp(name, g_cvarPrefixes[i], strlen(g_cvarPrefixes[i])) == 0;
            if (!want) continue;
            ConVar cv = FindConVar(name);
            if (cv == null) continue;
            cv.GetString(value, sizeof(value));
            if (!SafeCvar(name, value) || count >= 1024) continue;
            JsonString(name, qn, sizeof(qn));
            JsonString(value, qv, sizeof(qv));
            if (strlen(cvars) + strlen(qn) + strlen(qv) + 4 >= sizeof(cvars)) break;
            Format(cvars, sizeof(cvars), "%s%s%s:%s", cvars, count > 0 ? "," : "", qn, qv);
            count++;
        } while (FindNextConCommand(it, name, sizeof(name), isCommand, flags, desc, sizeof(desc)));
        delete it;
    }

    char theater[128] = "", path[PLATFORM_MAX_PATH], mode[64], sha[65], qt[300];
    ConVar cv = FindConVar("mp_theater_override");
    if (cv != null) cv.GetString(theater, sizeof(theater));
    cv = FindConVar("mp_gamemode");
    if (cv != null) cv.GetString(mode, sizeof(mode));
    bool found = false;
    if (theater[0] != '\0')
    {
        Format(path, sizeof(path), "scripts/theaters/%s_%s.theater", theater, mode);
        found = FileExists(path, true);
        if (!found)
        {
            Format(path, sizeof(path), "scripts/theaters/%s.theater", theater);
            found = FileExists(path, true);
        }
    }
    if (!found || !Sha256File(path, sha))
    {
        LogError("[TRACE] Theater file for '%s' not found: its sha256 is written as that of an empty file", theater);
        strcopy(sha, sizeof(sha), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    }
    if (theater[0] == '\0') strcopy(theater, sizeof(theater), "unknown");
    JsonString(theater, qt, sizeof(qt));
    Format(g_settings, sizeof(g_settings), "{\"tickrate\":%d,\"theater\":{\"name\":%s,\"sha256\":\"%s\"},\"cvars\":{%s}}",
           g_tickrate, qt, sha, cvars);
    g_settingsReady = true;
}

// ---------------------------------------------------------------------------------------------------
// SHA-256 (FIPS 180-4). SourcePawn has no hash functions; this runs once per map over the theater file.

static const int K256[64] =
{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
};

int Rotr(int x, int n)
{
    return (x >>> n) | (x << (32 - n));
}

void Sha256Block(int h[8], const int block[64])
{
    int w[64];
    for (int i = 0; i < 16; i++)
        w[i] = (block[i * 4] << 24) | (block[i * 4 + 1] << 16) | (block[i * 4 + 2] << 8) | block[i * 4 + 3];
    for (int i = 16; i < 64; i++)
    {
        int s0 = Rotr(w[i - 15], 7) ^ Rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        int s1 = Rotr(w[i - 2], 17) ^ Rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    int a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int i = 0; i < 64; i++)
    {
        int S1 = Rotr(e, 6) ^ Rotr(e, 11) ^ Rotr(e, 25);
        int ch = (e & f) ^ (~e & g);
        int t1 = hh + S1 + ch + K256[i] + w[i];
        int S0 = Rotr(a, 2) ^ Rotr(a, 13) ^ Rotr(a, 22);
        int maj = (a & b) ^ (a & c) ^ (b & c);
        int t2 = S0 + maj;
        hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}

bool Sha256File(const char[] path, char out[65])
{
    File f = OpenFile(path, "rb", true);
    if (f == null) return false;
    int h[8] = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
    int block[64], buf[4096];
    int fill = 0, total = 0, n;
    while ((n = f.Read(buf, sizeof(buf), 1)) > 0)
    {
        for (int i = 0; i < n; i++)
        {
            block[fill++] = buf[i] & 0xff;
            if (fill == 64) { Sha256Block(h, block); fill = 0; }
        }
        total += n;
    }
    delete f;
    // Padding: 0x80, zeros, then the length in bits as a 64-bit big-endian number.
    block[fill++] = 0x80;
    if (fill > 56)
    {
        while (fill < 64) block[fill++] = 0;
        Sha256Block(h, block);
        fill = 0;
    }
    while (fill < 56) block[fill++] = 0;
    int bitsHigh = total >>> 29, bitsLow = total << 3;
    for (int i = 0; i < 4; i++) block[56 + i] = (bitsHigh >>> (24 - 8 * i)) & 0xff;
    for (int i = 0; i < 4; i++) block[60 + i] = (bitsLow >>> (24 - 8 * i)) & 0xff;
    Sha256Block(h, block);
    for (int i = 0; i < 8; i++) Format(out[i * 8], 65 - i * 8, "%08x", h[i]);
    return true;
}
