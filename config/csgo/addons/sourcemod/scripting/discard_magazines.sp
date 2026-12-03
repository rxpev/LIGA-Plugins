#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

ConVar g_Enabled;
ConVar g_Debug;
int g_ReloadWeapon[MAXPLAYERS + 1];
int g_OldClip[MAXPLAYERS + 1];
int g_ReserveAtStart[MAXPLAYERS + 1];
int g_PlayerReserveAtStart[MAXPLAYERS + 1];
char g_DebugPath[PLATFORM_MAX_PATH];

public Plugin myinfo =
{
    name = "Discard Magazines",
    author = "Rxpev",
    description = "Discards ammunition left in a magazine when reloading",
    version = "1.2.0",
    url = "https://steamcommunity.com/id/rxpev/"
};

public void OnPluginStart()
{
    if (GetEngineVersion() != Engine_CSGO)
        SetFailState("Discard Magazines requires CS:GO.");

    g_Enabled = CreateConVar("sm_discard_magazines", "1",
        "Discard remaining magazine rounds when a reload completes (players and bots).",
        FCVAR_NOTIFY, true, 0.0, true, 1.0);
    AutoExecConfig(true, "discard_magazines");
    g_Debug = CreateConVar("sm_discard_magazines_debug", "0",
        "Write reload snapshots and discard results to logs/discard_magazines.log.",
        0, true, 0.0, true, 1.0);
    BuildPath(Path_SM, g_DebugPath, sizeof(g_DebugPath), "logs/discard_magazines.log");
    HookEvent("weapon_reload", OnReloadStarted, EventHookMode_Post);

    for (int client = 1; client <= MaxClients; client++)
    {
        g_ReloadWeapon[client] = INVALID_ENT_REFERENCE;
        if (IsClientInGame(client))
            OnClientPutInServer(client);
    }

}

public void OnClientPutInServer(int client)
{
    g_ReloadWeapon[client] = INVALID_ENT_REFERENCE;
    SDKHook(client, SDKHook_WeaponSwitchPost, OnWeaponSwitchPost);
    SDKHook(client, SDKHook_WeaponDropPost, OnWeaponDropPost);
}

public void OnClientDisconnect(int client)
{
    g_ReloadWeapon[client] = INVALID_ENT_REFERENCE;
}

public void OnMapEnd()
{
    for (int client = 1; client <= MaxClients; client++)
        g_ReloadWeapon[client] = INVALID_ENT_REFERENCE;
}

public void OnWeaponSwitchPost(int client, int weapon)
{
    if (weapon != EntRefToEntIndex(g_ReloadWeapon[client]))
        g_ReloadWeapon[client] = INVALID_ENT_REFERENCE;
}

public void OnWeaponDropPost(int client, int weapon)
{
    if (weapon == EntRefToEntIndex(g_ReloadWeapon[client]))
        g_ReloadWeapon[client] = INVALID_ENT_REFERENCE;
}

public void OnReloadStarted(Event event, const char[] name, bool dontBroadcast)
{
    if (!g_Enabled.BoolValue)
        return;
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client == 0 || !IsClientInGame(client) || !IsPlayerAlive(client))
        return;
    int weapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
    if (weapon <= MaxClients || !IsValidEntity(weapon))
        return;

    // Skip shell-fed shotguns but include the magazine-fed MAG-7
    if (HasEntProp(weapon, Prop_Send, "m_reloadState")
        || (HasEntProp(weapon, Prop_Data, "m_bReloadsSingly")
            && GetEntProp(weapon, Prop_Data, "m_bReloadsSingly") != 0))
        return;

    if (!HasEntProp(weapon, Prop_Data, "m_bInReload")
        || !HasEntProp(weapon, Prop_Send, "m_iClip1"))
        return;

    if (GetEntProp(weapon, Prop_Send, "m_iClip1") <= 0)
        return;

    g_ReloadWeapon[client] = EntIndexToEntRef(weapon);
    g_OldClip[client] = GetEntProp(weapon, Prop_Send, "m_iClip1");
    ReadReserves(client, weapon, g_ReserveAtStart[client], g_PlayerReserveAtStart[client]);
    if (g_Debug.BoolValue)
        LogToFileEx(g_DebugPath, "start userid=%d weapon=%d clip=%d weapon_reserve=%d player_reserve=%d",
            GetClientUserId(client), weapon, g_OldClip[client],
            g_ReserveAtStart[client], g_PlayerReserveAtStart[client]);
}

public void OnPlayerRunCmdPost(int client, int buttons, int impulse,
    const float vel[3], const float angles[3], int selectedWeapon, int subtype,
    int cmdnum, int tickcount, int seed, const int mouse[2])
{
    int weapon = EntRefToEntIndex(g_ReloadWeapon[client]);
    if (!g_Enabled.BoolValue || !IsPlayerAlive(client)
        || weapon <= MaxClients || !IsValidEntity(weapon)
        || GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon") != weapon)
    {
        g_ReloadWeapon[client] = INVALID_ENT_REFERENCE;
        return;
    }

    int clip = GetEntProp(weapon, Prop_Send, "m_iClip1");
    int weaponReserve, playerReserve;
    ReadReserves(client, weapon, weaponReserve, playerReserve);
    bool weaponSpent = weaponReserve >= 0 && weaponReserve < g_ReserveAtStart[client];
    bool playerSpent = playerReserve >= 0 && playerReserve < g_PlayerReserveAtStart[client];
    int discarded = g_OldClip[client];
    bool reloading = GetEntProp(weapon, Prop_Data, "m_bInReload") != 0;
    if (clip <= discarded && (reloading || (!weaponSpent && !playerSpent)))
        // Wait for an ammo transfer rather than just a reload flag change
        return;

    g_ReloadWeapon[client] = INVALID_ENT_REFERENCE;
    // Use whichever reserve store the engine consumed
    int reserve = weaponSpent ? weaponReserve : playerReserve;
    if (!weaponSpent && !playerSpent)
    {
        if (g_Debug.BoolValue)
            LogToFileEx(g_DebugPath, "refill without reserve consumption userid=%d (infinite ammo or another plugin)", GetClientUserId(client));
        return;
    }
    // Charge for replacing the old rounds and reduce the clip if reserves fall short
    int extra = reserve < discarded ? reserve : discarded;
    int newClip = clip - (discarded - extra);
    if (weaponReserve >= 0)
        SetEntProp(weapon, Prop_Send, "m_iPrimaryReserveAmmoCount", reserve - extra);
    if (playerSpent)
        SetEntProp(client, Prop_Send, "m_iAmmo", reserve - extra, 4, GetAmmoType(client, weapon));
    SetEntProp(weapon, Prop_Send, "m_iClip1", newClip > 0 ? newClip : 0);
    if (g_Debug.BoolValue)
        LogToFileEx(g_DebugPath, "discard userid=%d rounds=%d clip=%d reserve=%d backend=%s",
            GetClientUserId(client), discarded, newClip > 0 ? newClip : 0,
            reserve - extra, weaponSpent ? "weapon" : "player");
}

int GetAmmoType(int client, int weapon)
{
    if (!HasEntProp(weapon, Prop_Data, "m_iPrimaryAmmoType")
        || !HasEntProp(client, Prop_Send, "m_iAmmo"))
        return -1;
    int type = GetEntProp(weapon, Prop_Data, "m_iPrimaryAmmoType");
    return type >= 0 && type < GetEntPropArraySize(client, Prop_Send, "m_iAmmo") ? type : -1;
}

void ReadReserves(int client, int weapon, int &weaponReserve, int &playerReserve)
{
    weaponReserve = HasEntProp(weapon, Prop_Send, "m_iPrimaryReserveAmmoCount")
        ? GetEntProp(weapon, Prop_Send, "m_iPrimaryReserveAmmoCount") : -1;
    int type = GetAmmoType(client, weapon);
    playerReserve = type != -1 ? GetEntProp(client, Prop_Send, "m_iAmmo", 4, type) : -1;
}
