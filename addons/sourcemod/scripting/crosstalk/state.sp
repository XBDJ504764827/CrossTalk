/*
	CrossTalk - State
	定时器：轮询共享 DB 新消息、定时清理过期消息；
	玩家 !cr 开关状态（共享 SQLite 持久化）；
	渲染分派：新消息按类型分发给 chat.sp / hud.sp。
*/

// =====[ STATE ]=====

enum PreferenceState
{
	Preference_Pending,
	Preference_Loading,
	Preference_Ready,
	Preference_Saving
}

PreferenceState g_PreferenceState[MAXPLAYERS + 1];
bool gB_CrEnabledCache[MAXPLAYERS + 1];
char gC_PlayerSteamId[MAXPLAYERS + 1][32];

// =====[ PUBLIC ]=====

void CT_State_Init()
{
	// 轮询定时器
	float interval = gCV_PollInterval != null ? gCV_PollInterval.FloatValue : 0.5;
	CreateTimer(interval, CT_Timer_Poll, _, TIMER_REPEAT);
	if (CT_IsDebug())
	{
		LogMessage("[CrossTalk] Poll timer started: %.2fs", interval);
	}

	// 清理定时器
	float cleanup = gCV_CleanupInterval != null ? gCV_CleanupInterval.FloatValue : 300.0;
	CreateTimer(cleanup, CT_Timer_Cleanup, _, TIMER_REPEAT);
}

void CT_State_OnClientConnected(int client)
{
	g_PreferenceState[client] = Preference_Pending;
	gB_CrEnabledCache[client] = false;
	gC_PlayerSteamId[client][0] = '\0';
}

// 入服、身份验证、旧 Cookie 和共享库就绪的顺序不固定，每次连接只加载一次。
void CT_TryLoadPreference(int client)
{
	if (!gB_DBReady || !CT_IsValidClient(client) || g_PreferenceState[client] != Preference_Pending
		|| !AreClientCookiesCached(client) || !GetClientAuthId(client, AuthId_SteamID64, gC_PlayerSteamId[client], sizeof(gC_PlayerSteamId[])))
	{
		return;
	}

	g_PreferenceState[client] = Preference_Loading;
	char query[192];
	gH_DB.Format(query, sizeof(query), "SELECT cr_enabled FROM player_preferences WHERE steam_id = '%s'", gC_PlayerSteamId[client]);
	SQL_TQuery(gH_DB, CT_OnPreferenceLoaded, query, GetClientSerial(client));
}

public void CT_OnPreferenceLoaded(Database db, DBResultSet results, const char[] error, any serial)
{
	int client = GetClientFromSerial(serial);
	if (!CT_IsValidClient(client))
	{
		return;
	}
	if (results == null || error[0] != '\0')
	{
		LogError("[CrossTalk] Load preference failed: %s", error);
		g_PreferenceState[client] = Preference_Pending;
		PrintToChat(client, "跨服聊天设置读取失败，暂时仅在本服发送。使用!cr重试");
		return;
	}

	g_PreferenceState[client] = Preference_Ready;
	if (results.FetchRow())
	{
		gB_CrEnabledCache[client] = results.FetchInt(0) != 0;
	}
	else
	{
		// 新玩家默认开启。旧版已关闭的玩家只迁移一次，不覆盖其他服的新选择。
		char value[4];
		GetClientCookie(client, gH_CrossTalkCookie, value, sizeof(value));
		gB_CrEnabledCache[client] = value[0] != '0';
		if (!gB_CrEnabledCache[client])
		{
			char query[192];
			gH_DB.Format(query, sizeof(query), "INSERT OR IGNORE INTO player_preferences (steam_id, cr_enabled) VALUES ('%s', 0)", gC_PlayerSteamId[client]);
			SQL_TQuery(gH_DB, CT_DB_Callback_Insert, query);
		}
	}

	if (!CT_IsEnabled())
	{
		return;
	}
	if (gB_CrEnabledCache[client])
	{
		PrintToChat(client, "您已开始跨服聊天使用!cr关闭或打开跨服聊天");
	}
	else
	{
		PrintToChat(client, "当前跨服聊天关闭使用!cr打开该功能");
	}
}

// 加载或保存期间只在本服发送，避免关闭状态尚未读出时误转发。
bool CT_PlayerCrEnabled(int client)
{
	return g_PreferenceState[client] == Preference_Ready && gB_CrEnabledCache[client];
}

void CT_TogglePlayerCr(int client)
{
	if (g_PreferenceState[client] != Preference_Ready)
	{
		CT_TryLoadPreference(client);
		PrintToChat(client, "跨服聊天设置尚未就绪，请稍后再试。");
		return;
	}

	g_PreferenceState[client] = Preference_Saving;
	gB_CrEnabledCache[client] = !gB_CrEnabledCache[client];
	char query[192];
	gH_DB.Format(query, sizeof(query), "INSERT OR REPLACE INTO player_preferences (steam_id, cr_enabled) VALUES ('%s', %d)",
		gC_PlayerSteamId[client], gB_CrEnabledCache[client] ? 1 : 0);
	SQL_TQuery(gH_DB, CT_OnPreferenceSaved, query, GetClientSerial(client));
}

public void CT_OnPreferenceSaved(Database db, DBResultSet results, const char[] error, any serial)
{
	if (error[0] != '\0')
	{
		LogError("[CrossTalk] Save preference failed: %s", error);
	}
	int client = GetClientFromSerial(serial);
	if (!CT_IsValidClient(client))
	{
		return;
	}

	g_PreferenceState[client] = Preference_Ready;
	if (error[0] != '\0')
	{
		PrintToChat(client, "跨服聊天设置保存失败，本次更改仅在当前连接生效。");
	}
	if (gB_CrEnabledCache[client])
	{
		PrintToChat(client, "\x01[\x04CrossTalk\x01] \x03跨服聊天已开启: 你的消息将显示在所有服务器。");
	}
	else
	{
		PrintToChat(client, "\x01[\x04CrossTalk\x01] \x03跨服聊天已关闭: 你的消息将只保留在本服。");
	}
}

// =====[ TIMERS ]=====

public Action CT_Timer_Poll(Handle timer)
{
	if (!CT_IsEnabled() || gH_DB == null || !gB_DBReady)
	{
		return Plugin_Continue;
	}

	CT_DB_PollNewMessages();
	return Plugin_Continue;
}

public Action CT_Timer_Cleanup(Handle timer)
{
	if (!CT_IsEnabled() || gH_DB == null || !gB_DBReady)
	{
		return Plugin_Continue;
	}
	CT_DB_Cleanup();
	return Plugin_Continue;
}

// =====[ RENDER DISPATCH ]=====

// 渲染一条收到的共享消息（来自轮询）
void CT_RenderIncomingMessage(const char[] serverId, const char[] serverName,
							  const char[] playerName, int msgType, const char[] content)
{
	// 本服自己的消息（本地已显示）→ 跳过渲染
	// 判定：server_id == 本服 server_id
	// 本地插入的消息轮询回来时 server_id==本服 → 跳过；
	// 喊话 !crall 由本服管理员发起，本地已由命令回显（HUD+聊天），同样跳过。
	// 防御：本服 server_id 尚未初始化（空）时不做本服判定，避免把空 ID 的
	// 消息（如其他服启动早期写入的）误判为本服消息而丢弃。
	if (gC_ServerId[0] != '\0' && StrEqual(serverId, gC_ServerId, false))
	{
		return;
	}

	switch (msgType)
	{
		case CT_MSG_TYPE_ANNOUNCE:
		{
			// 管理员喊话：HUD 弹屏 + 聊天框
			CT_HUD_ShowAnnounce(serverName, playerName, content);
			CT_Chat_ShowAnnounce(serverName, playerName, content);
		}
		default:
		{
			// 玩家跨服聊天（未知类型也按聊天显示）
			CT_Chat_ShowCrossChat(serverName, playerName, content);
		}
	}
}
