#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <discord>
#include <weaponnames>
#include <classtemplate>
#undef REQUIRE_PLUGIN
#include <gg2_hint>
#define REQUIRE_PLUGIN

#pragma newdecls required

#define TEAM_1_SEC    2
#define TEAM_2_INS    3
#define HITGROUP_HEAD 1

public Plugin myinfo =
{
    name        = "[GG2 DAMAGE] One Shot Kills and NERFS",
    author      = "zachm",
    description = "Adjust damage for one-shot kill weapons",
    version     = "0.2",
    url         = "https://insurgency.lol"
};

bool   g_isBomber[MAXPLAYERS + 1];
int    g_playerGaveTeamDamageCooldown[MAXPLAYERS + 1] = { 0, ... };
// Track last time attacker was notified about bomber headshots (uses GetGameTime() in seconds)
float  g_fLastBomberNotifyTime[MAXPLAYERS + 1];

char   GRENADE_IED[12] = "grenade_ied";

ConVar gg_bomber_headshot_multiplier;
ConVar gg_bomber_nonheadshot_value;
ConVar gg_notification_cooldown;
ConVar gg_defib_team_damage;
ConVar gg_ied_falloff_factor;
ConVar gg_ied_falloff_distance;
ConVar gg_ied_falloff_debug;

char   g_one_shot_weapons[][] = {
    "weapon_defib",
    "weapon_kabar",
    "weapon_sandstorm_kabar",
    "weapon_sandstorm_m24",
    "weapon_sandstorm_mosin",
    "weapon_vietnam_m40",
    "weapon_enfield",
    "weapon_kar98",
    "weapon_springfield",
    "weapon_remingtonmsr",
    "weapon_m40a1",
    "weapon_mosin"
};

public bool IsValidPlayer(int client)
{
    return client > 0 && client <= MaxClients && IsClientInGame(client);
}

public void OnPluginStart()
{
    HookEvent("player_disconnect", Event_PlayerDisconnect);
    HookEvent("player_pick_squad", Event_PlayerPickSquad);

    // Localisation files are mounted by the engine and do not change between maps, so once is enough.
    WeaponNames_Load();

    gg_bomber_headshot_multiplier = CreateConVar("gg_bomber_headshot_multiplier", "500.0", "Multiply headshot on bombers by this much");
    gg_bomber_nonheadshot_value   = CreateConVar("gg_bomber_nonheadshot_value", "35.0", "Non-Headshots on bombers give this much damage");
    gg_notification_cooldown      = CreateConVar("gg_bomber_notification_cooldown", "3.0", "Cooldown time in seconds for bomber hit notifications");
    // weapon_defib is in g_one_shot_weapons, so a paddle hit is normally rewritten to 1024 damage,
    // and CalculateTeamDamage deliberately exempts defib from the friendly-fire reduction. Together
    // that meant a medic who swung the paddles at the instant their target came back up killed them
    // outright. Cap friendly paddle damage just below the lowest health a medic revive can leave
    // someone on, so the hit can never be fatal: sm_medic_critical_revive_hp is 35, hence 34.
    // Keep this below that cvar (and below sm_medic_moderate_revive_hp / sm_medic_minor_revive_hp,
    // 50 and 70) if any of them are ever retuned in plugin.respawn.cfg.
    gg_defib_team_damage          = CreateConVar("gg_defib_team_damage", "34.0", "Damage a defib does to a teammate. Must stay below sm_medic_critical_revive_hp so it cannot kill a just-revived player.");
    // IED blast falloff, applied on top of the engine's own radius falloff to every grenade_ied hit
    // (players' IEDs and gg2_bomber's alike): damage / factor ^ (distance / distance_step), distance
    // measured origin to origin - from the IED to the victim's feet. The defaults are the values this
    // plugin always hard-coded, which make the IED lethal (100 HP) only within about 7 ft; the stock
    // game has no such falloff and kills out to roughly 55 ft.
    gg_ied_falloff_factor         = CreateConVar("gg_ied_falloff_factor", "2.2", "IED damage is divided by this for every gg_ied_falloff_distance units from the blast. 1 disables the falloff.", _, true, 1.0);
    gg_ied_falloff_distance       = CreateConVar("gg_ied_falloff_distance", "75.0", "Distance in units over which IED damage is divided by gg_ied_falloff_factor once.", _, true, 1.0);
    // Logs distance, the damage the engine passed in (already after its own falloff) and the result,
    // which is what calibrating the two cvars above against a target lethal distance needs.
    gg_ied_falloff_debug          = CreateConVar("gg_ied_falloff_debug", "0", "Log every IED hit: distance, incoming damage, scaled damage.", _, true, 0.0, true, 1.0);
    AutoExecConfig(true, "gg2_damage");

    LoadTranslations("tug.phrases.txt");

    // Loaded mid-map (a reload or hot patch): OnClientPutInServer and player_pick_squad already
    // happened for everyone here, so without this nobody's damage is hooked and no bot is a bomber.
    ClassTemplate_Init();
    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client)) continue;
        OnClientPutInServer(client);

        char class_template[64];
        if (IsFakeClient(client) && ClassTemplate_Get(client, class_template, sizeof(class_template)))
            g_isBomber[client] = (StrContains(class_template, "bomber") != -1);
    }
}

public void OnMapStart()
{
    CreateTimer(1.0, Timer_DecrementTeamDamageCooldown, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public void OnClientPutInServer(int client)
{
    SDKHook(client, SDKHook_OnTakeDamage, OnTakeDamage);

    // Only hook fake clients (bots) for TraceAttack
    if (!IsFakeClient(client)) return;
    SDKHook(client, SDKHook_TraceAttack, SHook_TraceAttack);
}

public Action Timer_DecrementTeamDamageCooldown(Handle Timer)
{
    for (int client = 1; client <= MaxClients; client++)
    {
        if (g_playerGaveTeamDamageCooldown[client] <= 0) continue;
        g_playerGaveTeamDamageCooldown[client]--;
    }

    return Plugin_Continue;
}

public Action Event_PlayerPickSquad(Handle event, char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(GetEventInt(event, "userid"));
    if (client == 0) return Plugin_Continue;

    // Only track class for bots (used for bomber detection)
    if (!IsFakeClient(client)) return Plugin_Continue;

    char class_template[64];
    GetEventString(event, "class_template", class_template, sizeof(class_template));
    g_isBomber[client] = (StrContains(class_template, "bomber") != -1);

    return Plugin_Continue;
}

public Action Event_PlayerDisconnect(Event event, char[] name, bool dontBroadcast)
{
    int UserId = event.GetInt("userid");
    if (UserId == 0) return Plugin_Continue;

    int client = GetClientOfUserId(UserId);
    if (client == 0) return Plugin_Continue;

    SDKUnhook(client, SDKHook_OnTakeDamage, OnTakeDamage);
    g_isBomber[client] = false;

    if (!IsFakeClient(client)) return Plugin_Continue;
    SDKUnhook(client, SDKHook_TraceAttack, SHook_TraceAttack);

    return Plugin_Continue;
}

public Action SHook_TraceAttack(int victim, int& attacker, int& inflictor, float& damage, int& damagetype, int& ammotype, int hitbox, int hitgroup)
{
    if (!(damagetype & DMG_BULLET)) return Plugin_Continue;
    if (!g_isBomber[victim]) return Plugin_Continue;
    if (GetClientTeam(victim) != TEAM_2_INS) return Plugin_Continue;

    if (hitgroup == HITGROUP_HEAD)
    {
        damage *= gg_bomber_headshot_multiplier.FloatValue;
        return Plugin_Changed;
    }

    damage                = gg_bomber_nonheadshot_value.FloatValue;

    // Send "shoot in head" notification to attacker periodically
    float currentGameTime = GetGameTime();
    if (g_fLastBomberNotifyTime[attacker] >= currentGameTime - gg_notification_cooldown.FloatValue) return Plugin_Changed;

    g_fLastBomberNotifyTime[attacker] = currentGameTime;
    if (gg_bomber_nonheadshot_value.IntValue < 10)
    {
        PrintToChat(attacker, "%T", "bomber_shoot_in_the_head", attacker);
    }

    return Plugin_Changed;
}

public Action OnTakeDamage(int victim, int& attacker, int& inflictor, float& damage, int& damagetype)
{
    float scaledIEDDamage = CalculateScaledIEDDamage(victim, inflictor, damage, damagetype);
    if (scaledIEDDamage != damage)
    {
        damage = scaledIEDDamage;
        return Plugin_Changed;
    }

    if (!IsValidPlayer(attacker)) return Plugin_Continue;

    char weapon[32];
    GetClientWeapon(attacker, weapon, sizeof(weapon));

    // The two rules below key off the weapon the attacker is holding NOW, so they must only touch a
    // hit that weapon actually dealt. Without this, artillery, grenade and fire damage credited to a
    // player who had since switched to a bolt-action, knife or defib was rewritten to 1024 (or to the
    // defib cap) - teammates died to single shells at the edge of a barrage, and to cache-fire ticks
    // seconds after the cache fell (issues #152, #149, #143).
    bool heldWeaponHit = IsHeldWeaponHit(attacker, inflictor, damagetype);

    // Friendly defib hits are capped so they cannot finish off a teammate who has just been
    // revived - see gg_defib_team_damage. Checked before CalculateTeamDamage because that function
    // exempts defib, and before IsOneShotKillWeapon because that would otherwise raise it to 1024.
    if (heldWeaponHit
        && StrEqual(weapon, "weapon_defib", false)
        && IsValidPlayer(victim)
        && GetClientTeam(victim) == GetClientTeam(attacker))
    {
        damage = gg_defib_team_damage.FloatValue;
        return Plugin_Changed;
    }

    float teamDamage = CalculateTeamDamage(victim, attacker, weapon, damage, damagetype);
    if (teamDamage != damage)
    {
        damage = teamDamage;

        PrintToChat(victim, "%N If you are in the way, fucking move", victim);
        PrintToChat(attacker, "%N Check your fire and watch out for fucking idiots in the way", attacker);

        if (g_playerGaveTeamDamageCooldown[attacker] == 0)
        {
            HintShow(victim, "team_damage", HINT_PRI_WARNING, 3.0, "If you are in the way, fucking move");
            HintShow(attacker, "team_damage", HINT_PRI_WARNING, 3.0, "Check your fire, you are shooting teammates");

            // The victim's name is linked the same way send_to_discord links the attacker's, so
            // both sides of the incident are clickable rather than just the one who fired. The
            // weapon is the display name, not the classname - see weaponnames.inc.
            char victim_link[192];
            if (!discord_player_link(victim, victim_link, sizeof(victim_link)))
                Format(victim_link, sizeof(victim_link), "%N", victim);

            char weapon_name[64];
            WeaponNames_Get(weapon, weapon_name, sizeof(weapon_name));

            char d_message[512];
            Format(d_message, sizeof(d_message), "__***Attacked Teammate***__ %s (%s)", victim_link, weapon_name);
            send_to_discord(attacker, d_message);

            g_playerGaveTeamDamageCooldown[attacker] = gg_notification_cooldown.IntValue;
        }

        return Plugin_Changed;
    }

    if (heldWeaponHit && IsOneShotKillWeapon(weapon))
    {
        damage = 1024.0;
        return Plugin_Changed;
    }

    return Plugin_Continue;
}

// True when this hit came from the weapon in the attacker's hands: a bullet or a melee/paddle swing
// (DMG_SLASH), dealt directly by the attacker. Gunfire and melee arrive with the attacker (or, in
// some engine paths, the weapon) as the inflictor; grenades, rockets, artillery shells, fire and
// cache blasts have their own entity as the inflictor and blast/burn damage bits.
bool IsHeldWeaponHit(int attacker, int inflictor, int damagetype)
{
    if ((damagetype & (DMG_BULLET | DMG_SLASH)) == 0) return false;
    if ((damagetype & (DMG_BLAST | DMG_BURN)) != 0) return false;
    if (inflictor == attacker) return true;

    int active = GetEntPropEnt(attacker, Prop_Send, "m_hActiveWeapon");
    return active != -1 && inflictor == active;
}

float CalculateScaledIEDDamage(int victim, int inflictor, float baseDamage, int damagetype)
{
    if ((damagetype & DMG_BLAST) == 0) return baseDamage;

    if (!IsValidEntity(inflictor)) return baseDamage;

    char blast_weapon[32];
    GetEdictClassname(inflictor, blast_weapon, sizeof(blast_weapon));

    if (!StrEqual(GRENADE_IED, blast_weapon)) return baseDamage;

    float distanceFromIED = GetEntitiesDistance(inflictor, victim);

    // y = baseDamage / (factor ^ (distance / step)) - exponential falloff, cut by the factor every
    // step units away. Max distance is still bounded by the IED's theater damage radius.
    float scaled = baseDamage / Pow(gg_ied_falloff_factor.FloatValue, distanceFromIED / gg_ied_falloff_distance.FloatValue);

    if (gg_ied_falloff_debug.BoolValue)
        LogMessage("[IED falloff] victim %d at %.0f units (%.1f ft): engine damage %.1f -> %.1f",
                   victim, distanceFromIED, distanceFromIED / 16.0, baseDamage, scaled);

    return scaled;
}

float CalculateTeamDamage(int victim, int attacker, char[] weapon, float baseDamage, int damagetype)
{
    if ((damagetype & (DMG_BULLET | DMG_SLASH)) == 0) return baseDamage;
    if (!IsValidPlayer(attacker)) return baseDamage;
    if (IsFakeClient(attacker)) return baseDamage;
    if (GetClientTeam(victim) != TEAM_1_SEC) return baseDamage;
    if (GetClientTeam(attacker) != TEAM_1_SEC) return baseDamage;

    if (StrEqual(weapon, "weapon_defib", false)) return baseDamage;

    // Require ~2.2x more damage to TK than normal
    return baseDamage / 2.2;
}

public bool IsOneShotKillWeapon(char[] weapon)
{
    for (int i = 0; i < sizeof(g_one_shot_weapons); i++)
    {
        if (StrEqual(weapon, g_one_shot_weapons[i], false)) return true;
    }

    return false;
}

stock float GetEntitiesDistance(int ent1, int ent2)
{
    float orig1[3];
    GetEntPropVector(ent1, Prop_Send, "m_vecOrigin", orig1);

    float orig2[3];
    GetEntPropVector(ent2, Prop_Send, "m_vecOrigin", orig2);

    return GetVectorDistance(orig1, orig2);
}