#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

#define HOLD_TIME 0.20
#define RELOAD_RATE 0.5

bool g_Held[MAXPLAYERS + 1];
bool g_Silent[MAXPLAYERS + 1];
float g_PressedAt[MAXPLAYERS + 1];
int g_Weapon[MAXPLAYERS + 1];
int g_ViewModel[MAXPLAYERS + 1];
int g_PressSerial[MAXPLAYERS + 1];
int g_LatchedWeapon[MAXPLAYERS + 1];
bool g_BoundHeld[MAXPLAYERS + 1];
bool g_BoundTriggered[MAXPLAYERS + 1];
float g_BoundPressedAt[MAXPLAYERS + 1];
int g_BoundWeapon[MAXPLAYERS + 1];
int g_QueuedReload[MAXPLAYERS + 1]; // 0: none, 1: normal, 2: slow
int g_StartingSlowWeapon[MAXPLAYERS + 1];

enum struct PendingReload
{
    int userId;
    int pressSerial;
    int weaponRef;
    float decideAt;
    bool audible;
    bool reliable;
    int animation;
    float origin[3];
    int count;
    int recipients[MAXPLAYERS];
}

ArrayList g_PendingReloads;

public Plugin myinfo =
{
    name = "Slow Reload",
    author = "Rxpev",
    description = "Hold reload for a silent reload at half animation speed",
    version = "1.1.0",
    url = "https://steamcommunity.com/id/rxpev/"
};

public void OnPluginStart()
{
    if (GetEngineVersion() != Engine_CSGO)
        SetFailState("Slow Reload requires CS:GO.");

    UserMsg reloadEffect = GetUserMessageId("ReloadEffect");
    if (reloadEffect == INVALID_MESSAGE_ID)
        SetFailState("ReloadEffect user message is unavailable.");

    HookUserMessage(reloadEffect, OnReloadEffect, true);
    g_PendingReloads = new ArrayList(sizeof(PendingReload));
    RegConsoleCmd("+slowreload", OnBoundReloadDown);
    RegConsoleCmd("-slowreload", OnBoundReloadUp);
    for (int client = 1; client <= MaxClients; client++)
        ResetClient(client);

    int entity = -1;
    while ((entity = FindEntityByClassname(entity, "weapon_*")) != -1)
        SDKHook(entity, SDKHook_ReloadPost, OnWeaponReloadPost);
}

public void OnEntityCreated(int entity, const char[] classname)
{
    if (strncmp(classname, "weapon_", 7) == 0)
        SDKHook(entity, SDKHook_ReloadPost, OnWeaponReloadPost);
}

public Action OnBoundReloadDown(int client, int args)
{
    if (client == 0 || !IsClientInGame(client) || !IsPlayerAlive(client))
        return Plugin_Handled;

    if (!g_BoundHeld[client])
    {
        UpdateSlowReloadState(client);
        int weapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
        g_BoundWeapon[client] = weapon > MaxClients ? EntIndexToEntRef(weapon) : INVALID_ENT_REFERENCE;
        g_BoundPressedAt[client] = GetGameTime();
        g_BoundTriggered[client] = g_LatchedWeapon[client] != INVALID_ENT_REFERENCE;
        g_BoundHeld[client] = true;
    }
    return Plugin_Handled;
}

public Action OnBoundReloadUp(int client, int args)
{
    if (client == 0 || !IsClientInGame(client))
        return Plugin_Handled;

    if (g_BoundHeld[client] && !g_BoundTriggered[client])
        g_QueuedReload[client] = GetGameTime() - g_BoundPressedAt[client] >= HOLD_TIME ? 2 : 1;
    g_BoundHeld[client] = false;
    return Plugin_Handled;
}

public void OnWeaponReloadPost(int weapon, bool successful)
{
    int client = GetEntPropEnt(weapon, Prop_Send, "m_hOwnerEntity");
    if (client < 1 || client > MaxClients || !IsClientInGame(client)
        || g_StartingSlowWeapon[client] != EntIndexToEntRef(weapon))
        return;

    g_StartingSlowWeapon[client] = INVALID_ENT_REFERENCE;
    if (!successful || !IsReloading(weapon))
        return;

    g_LatchedWeapon[client] = EntIndexToEntRef(weapon);
    g_Silent[client] = true;
    ApplyReloadAnimation(client, weapon);
}

public void OnClientPutInServer(int client)
{
    ResetClient(client);
}

public void OnClientDisconnect(int client)
{
    ResetClient(client);
}

public void OnMapEnd()
{
    g_PendingReloads.Clear();
    for (int client = 1; client <= MaxClients; client++)
        ResetClient(client);
}

public void OnPluginEnd()
{
    for (int client = 1; client <= MaxClients; client++)
        RestoreAnimation(client);
}

public Action OnPlayerRunCmd(int client, int &buttons, int &impulse,
    float vel[3], float angles[3], int &weapon)
{
    if (!IsPlayerAlive(client) || IsFakeClient(client))
    {
        ResetClient(client);
        return Plugin_Continue;
    }

    // Commit a hold that reaches the threshold on the release tick
    UpdateSlowReloadState(client);
    g_StartingSlowWeapon[client] = INVALID_ENT_REFERENCE;
    bool committed = g_LatchedWeapon[client] != INVALID_ENT_REFERENCE;
    if (committed)
    {
        g_QueuedReload[client] = 0;
        if (g_BoundHeld[client])
            g_BoundTriggered[client] = true;
    }
    bool held = (buttons & IN_RELOAD) != 0;
    if (held)
    {
        if (!g_Held[client])
        {
            g_PressedAt[client] = GetGameTime();
            g_PressSerial[client]++;
        }
    }
    else if (!committed && g_Held[client]
        && GetGameTime() - g_PressedAt[client] < HOLD_TIME)
    {
        // Keep native reload input unchanged to avoid prediction corrections
        PendingReload effect;
        for (int i = 0; i < g_PendingReloads.Length; i++)
        {
            g_PendingReloads.GetArray(i, effect, sizeof(effect));
            if (effect.userId == GetClientUserId(client)
                && effect.pressSerial == g_PressSerial[client])
            {
                effect.audible = true;
                g_PendingReloads.SetArray(i, effect, sizeof(effect));
            }
        }
    }
    g_Held[client] = held;
    g_Silent[client] = committed;

    // Prevent attacks from interrupting shotgun shell loading
    if (committed && (buttons & (IN_ATTACK | IN_ATTACK2)) != 0)
    {
        buttons &= ~(IN_ATTACK | IN_ATTACK2);
        return Plugin_Changed;
    }

    int activeWeapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
    if (activeWeapon != EntRefToEntIndex(g_BoundWeapon[client]) || weapon != 0)
    {
        g_QueuedReload[client] = 0;
        g_BoundTriggered[client] = true;
    }
    if (g_BoundHeld[client] && !g_BoundTriggered[client]
        && GetGameTime() - g_BoundPressedAt[client] >= HOLD_TIME)
    {
        g_QueuedReload[client] = 2;
        g_BoundTriggered[client] = true;
    }
    if (g_QueuedReload[client] != 0)
    {
        int mode = g_QueuedReload[client];
        g_QueuedReload[client] = 0;
        if (!committed && activeWeapon > MaxClients && IsValidEntity(activeWeapon))
        {
            if (mode == 2)
            {
                g_StartingSlowWeapon[client] = EntIndexToEntRef(activeWeapon);
                g_Silent[client] = true;
            }
            buttons |= IN_RELOAD;
            return Plugin_Changed;
        }
    }
    return Plugin_Continue;
}

void UpdateSlowReloadState(int client)
{
    int weapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
    bool reloading = weapon > MaxClients && IsValidEntity(weapon) && IsReloading(weapon);
    int reference = reloading ? EntIndexToEntRef(weapon) : INVALID_ENT_REFERENCE;

    if (g_LatchedWeapon[client] != reference)
        g_LatchedWeapon[client] = INVALID_ENT_REFERENCE;

    if (reloading && g_Held[client]
        && GetGameTime() - g_PressedAt[client] >= HOLD_TIME)
        g_LatchedWeapon[client] = reference;

    g_Silent[client] = g_LatchedWeapon[client] != INVALID_ENT_REFERENCE;
}

public void OnGameFrame()
{
    float now = GetGameTime();
    FlushReloadEffects(now);
    float delay = GetTickInterval() * (1.0 - RELOAD_RATE);
    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client) || !IsPlayerAlive(client))
        {
            ResetClient(client);
            continue;
        }

        UpdateSlowReloadState(client);
        if (!g_Silent[client])
        {
            RestoreAnimation(client);
            continue;
        }

        int weapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
        if (weapon <= MaxClients || !IsValidEntity(weapon) || !IsReloading(weapon))
        {
            RestoreAnimation(client);
            continue;
        }

        // Extend deadlines each tick so engine ammo transfers follow the slower animation
        DelayDeadline(client, "m_flNextAttack", now, delay);
        DelayDeadline(weapon, "m_flNextPrimaryAttack", now, delay);
        DelayDeadline(weapon, "m_flNextSecondaryAttack", now, delay);
        DelayDeadline(weapon, "m_flTimeWeaponIdle", now, delay);
        ApplyReloadAnimation(client, weapon);
    }
}

void ApplyReloadAnimation(int client, int weapon)
{
    int reference = EntIndexToEntRef(weapon);
    if (g_Weapon[client] != reference)
    {
        RestoreAnimation(client);
        g_Weapon[client] = reference;
    }
    SetEntPropFloat(weapon, Prop_Send, "m_flPlaybackRate", RELOAD_RATE);

    int viewModel = GetEntPropEnt(client, Prop_Send, "m_hViewModel", 0);
    int viewReference = viewModel > MaxClients && IsValidEntity(viewModel)
        ? EntIndexToEntRef(viewModel) : INVALID_ENT_REFERENCE;
    if (g_ViewModel[client] != viewReference)
    {
        RestoreRate(g_ViewModel[client]);
        g_ViewModel[client] = viewReference;
    }
    if (viewReference != INVALID_ENT_REFERENCE)
        SetEntPropFloat(viewModel, Prop_Send, "m_flPlaybackRate", RELOAD_RATE);
}

bool IsReloading(int weapon)
{
    if (HasEntProp(weapon, Prop_Send, "m_reloadState")
        && GetEntProp(weapon, Prop_Send, "m_reloadState") != 0)
        return true;

    return HasEntProp(weapon, Prop_Data, "m_bInReload")
        && GetEntProp(weapon, Prop_Data, "m_bInReload") != 0;
}

void DelayDeadline(int entity, const char[] property, float now, float delay)
{
    float deadline = GetEntPropFloat(entity, Prop_Send, property);
    if (deadline > now)
        SetEntPropFloat(entity, Prop_Send, property, deadline + delay);
}

public Action OnReloadEffect(UserMsg id, Protobuf message, const int[] players,
    int playersNum, bool reliable, bool init)
{
    int client = message.ReadInt("entidx");
    if (client >= 1 && client <= MaxClients && IsClientInGame(client)
        && g_StartingSlowWeapon[client] != INVALID_ENT_REFERENCE)
        return Plugin_Handled;
    if (client >= 1 && client <= MaxClients && IsClientInGame(client)
        && IsPlayerAlive(client) && (g_Held[client] || g_Silent[client]))
    {
        if (g_LatchedWeapon[client] == INVALID_ENT_REFERENCE
            && GetGameTime() - g_PressedAt[client] < HOLD_TIME)
        {
            PendingReload effect;
            effect.userId = GetClientUserId(client);
            effect.pressSerial = g_PressSerial[client];
            effect.weaponRef = EntIndexToEntRef(GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon"));
            effect.decideAt = g_PressedAt[client] + HOLD_TIME;
            effect.audible = false;
            effect.reliable = reliable;
            effect.animation = message.ReadInt("actanim");
            effect.origin[0] = message.ReadFloat("origin_x");
            effect.origin[1] = message.ReadFloat("origin_y");
            effect.origin[2] = message.ReadFloat("origin_z");
            effect.count = playersNum;
            for (int i = 0; i < playersNum; i++)
                effect.recipients[i] = GetClientUserId(players[i]);
            g_PendingReloads.PushArray(effect, sizeof(effect));
        }
        return Plugin_Handled;
    }

    return Plugin_Continue;
}

void FlushReloadEffects(float now)
{
    PendingReload effect;
    for (int i = g_PendingReloads.Length - 1; i >= 0; i--)
    {
        g_PendingReloads.GetArray(i, effect, sizeof(effect));
        if (now < effect.decideAt)
            continue;
        g_PendingReloads.Erase(i);

        int client = GetClientOfUserId(effect.userId);
        if (!effect.audible || client == 0 || !IsClientInGame(client)
            || !IsPlayerAlive(client))
            continue;
        int weapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
        if (weapon != EntRefToEntIndex(effect.weaponRef))
            continue;

        int recipients[MAXPLAYERS];
        int count;
        for (int j = 0; j < effect.count; j++)
        {
            int recipient = GetClientOfUserId(effect.recipients[j]);
            if (recipient != 0 && IsClientInGame(recipient))
                recipients[count++] = recipient;
        }
        if (count == 0)
            continue;

        int flags = USERMSG_BLOCKHOOKS;
        if (effect.reliable)
            flags |= USERMSG_RELIABLE;
        Protobuf message = UserMessageToProtobuf(StartMessage("ReloadEffect", recipients, count, flags));
        message.SetInt("entidx", client);
        message.SetInt("actanim", effect.animation);
        message.SetFloat("origin_x", effect.origin[0]);
        message.SetFloat("origin_y", effect.origin[1]);
        message.SetFloat("origin_z", effect.origin[2]);
        EndMessage();
    }
}

void RestoreRate(int reference)
{
    int entity = EntRefToEntIndex(reference);
    if (entity > MaxClients && IsValidEntity(entity))
        SetEntPropFloat(entity, Prop_Send, "m_flPlaybackRate", 1.0);
}

void RestoreAnimation(int client)
{
    RestoreRate(g_Weapon[client]);
    RestoreRate(g_ViewModel[client]);
    g_Weapon[client] = INVALID_ENT_REFERENCE;
    g_ViewModel[client] = INVALID_ENT_REFERENCE;
}

void ResetClient(int client)
{
    RestoreAnimation(client);
    g_Held[client] = false;
    g_Silent[client] = false;
    g_LatchedWeapon[client] = INVALID_ENT_REFERENCE;
    g_PressedAt[client] = 0.0;
    g_BoundHeld[client] = false;
    g_BoundTriggered[client] = false;
    g_BoundWeapon[client] = INVALID_ENT_REFERENCE;
    g_QueuedReload[client] = 0;
    g_StartingSlowWeapon[client] = INVALID_ENT_REFERENCE;
}
