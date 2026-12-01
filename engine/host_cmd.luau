--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces host_cmd.c; GPLv2 or later, see engine/cvar.luau)
]]
--[[
	Port of host_cmd.c @xonotic-v0.8.6, in C order. PORTED: Host_Status_f, Host_God_f, Host_Notarget_f,
	Host_Noclip_f, Host_Fly_f, Host_Ping_f, Host_Map_f (it runs sv_main.SV_SpawnServer, whose compiled-QuakeC hook is
	sv_main.vm_setup_opts), Host_Changelevel_f, Host_Restart_f, Host_Reconnect_f, Host_Connect_f, Host_Name_f,
	Host_Playermodel_f, Host_Playerskin_f, Host_Version_f, Host_Say / Host_Say_f / Host_Say_Team_f, Host_Tell_f,
	Host_Color / Host_Color_f / Host_TopColor_f / Host_BottomColor_f, Host_Rate_f, Host_Rate_BurstSize_f, Host_Kill_f,
	Host_Pause_f, Host_PModel_f, the signon commands Host_PreSpawn_f / Host_Spawn_f / Host_Begin_f, Host_Kick_f,
	Host_Give_f, FindViewthing / Host_Viewframe_f / PrintFrameName / Host_Viewnext_f / Host_Viewprev_f,
	Host_SendCvar_f, MaxPlayers_f, Host_User_f, Host_Users_f, Host_FullServerinfo_f, Host_FullInfo_f, Host_SetInfo_f,
	Host_Pings_f, Host_PingPLReport_f and the cls.userinfo default of Host_InitCommands (in Host_InitClientCommands).
	The console commands are host_cmd.PORTED (name -> function: engine/host.luau registers them), the client
	functions of the Cmd_AddCommand_WithClientCommand commands host_cmd.CLIENTCOMMANDS / PORTED (see
	Host_InitClientCommands). Their cvars (_cl_name, _cl_color, ..., team, skin, noaim, sv_cheats, ...) are registered
	by engine/host.luau from engine/_port/sv_init_defs.luau and looked up by name on use.
	The client state (cls, cl: engine/client.luau) and CL_SetInfo / CL_EstablishConnection (engine/cl_main.luau)
	are resolved on first use (those modules require this one); `noclip_anglehack` (a host_cmd.c global the client
	reads) is host_cmd.noclip_anglehack and is mirrored into cl_main.noclip_anglehack.
	NOT YET PORTED (logged when reached): Host_Quit_f (Sys_Quit), Host_Savegame_f / Host_Loadgame_f, the demo loop
	of Host_Startdemos_f / Host_Demos_f / Host_Stopdemo_f (cl_demo.c; the dedicated-server returns are ported),
	Host_Viewmodel_f's Mod_ForName / cl.model_precache, Host_PQRcon_f / Host_Rcon_f / Host_Packet_f (lhnet sockets),
	the QuakeWorld re-login of Host_Reconnect_f, SV_WriteNetnameIntoDemo with a demo file (sv_demo.c).
]]
local cmd = require("./cmd")
local console = require("./console")
local cvar = require("./cvar")
local libc = require("./_port/libc")
local R = require("./_port/f32").round

local host_cmd = {}

local MAX_SCOREBOARD = 255 -- quakedef.h
local MAX_SCOREBOARDNAME = 128 -- quakedef.h L145
local MAX_QPATH = 128 -- quakedef.h L205
local MAX_INPUTLINE = 16384 -- quakedef.h L128
local MAX_USERINFO_STRING = 1280 -- quakedef.h L146
local MAX_SERVERINFO_STRING = 512 -- quakedef.h L147
local NET_MINRATE = 1000 -- quakedef.h L216
local NETGRAPH_PACKETS, NETGRAPH_LOSTPACKET = 256, -1 -- netconn.h
local OFS_PARM0 = 4 -- pr_comp.h
local FL_GODMODE, FL_NOTARGET = 64, 128 -- server.h L373-374
local MOVETYPE_WALK, MOVETYPE_FLY, MOVETYPE_NOCLIP = 3, 5, 8 -- server.h
local IT_SHOTGUN, IT_GRENADE_LAUNCHER, IT_LIGHTNING = 1, 16, 64 -- quakedef.h
local HIT_PROXIMITY_GUN, HIT_MJOLNIR, HIT_LASER_CANNON = 65536, 128, 8388608 -- quakedef.h L365-367
local STRING_COLOR_TAG, STRING_COLOR_DEFAULT, STRING_COLOR_RGB_TAG_CHAR = 94, 7, 120 -- draw.h ('^', 7, 'x')
local STRING_COLOR_DEFAULT_STR = "^7"
local svc_stufftext, svc_setpause = 9, 24 -- protocol.h
local qw_svc_updateping, qw_svc_updatepl = 36, 53 -- protocol.h L874, L891
-- gamename / gamenetworkfiltername (common.c gamemode_info, GAME_XONOTIC) and buildstring (builddate.c, the
-- NO_BUILD_TIMESTAMPS form engine/sv_main.luau uses too)
local gamename, gamenetworkfiltername, buildstring = "Xonotic", "Xonotic", "-"

-- set by host.luau: svs (maxclients_next) and sv.active
host_cmd.svs = { maxclients = 8, maxclients_next = 8 }
host_cmd.sv_active = false

-- port: host_cmd.c MaxPlayers_f L2517-2542 @xonotic-v0.8.6
local function MaxPlayers_f()
	if cmd.Cmd_Argc() ~= 2 then
		console.Con_Printf('"maxplayers" is "%u"\n', host_cmd.svs.maxclients_next)
		return
	end
	if host_cmd.sv_active then
		console.Con_Print("maxplayers can not be changed while a server is running.\n")
		console.Con_Print('It will be changed on next server startup ("map" command).\n')
	end
	local n = libc.atoi(cmd.Cmd_Argv(1))
	n = math.clamp(n, 1, MAX_SCOREBOARD)
	console.Con_Printf('"maxplayers" set to "%u"\n', n)
	host_cmd.svs.maxclients_next = n
	if n == 1 then
		cvar.Cvar_Set("deathmatch", "0")
	else
		cvar.Cvar_Set("deathmatch", "1")
	end
end

-- host_cmd.c L32: qboolean allowcheats = false;
host_cmd.allowcheats = false
-- host_cmd.c L243: qboolean noclip_anglehack; (read by the client, cl_main.c)
host_cmd.noclip_anglehack = false

local notported: { [string]: boolean } = {}
host_cmd.notported_seen = notported -- (the NOT YET PORTED lines this module has logged: tests list them)
local function notPorted(what: string)
	if not notported[what] then
		notported[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

--[[
	Shared helpers. The engine modules below require this one (directly or through engine/host.luau), so they are
	resolved on first use and kept (a require() call resolves the path every time under Lune). Cvars are looked up
	by name on every use (tests re-run host.Host_Init_Dedicated, which registers new cvar objects).
]]
local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		if name == "server" then
			m = require("./server")
		elseif name == "sv_main" then
			m = require("./sv_main")
		elseif name == "common" then
			m = require("./common")
		elseif name == "prvm_edict" then
			m = require("./prvm_edict")
		elseif name == "prvm_cmds" then
			m = require("./prvm_cmds")
		elseif name == "host" then
			m = (require :: any)("./host")
		elseif name == "client" then
			m = (require :: any)("./client")
		elseif name == "cl_main" then
			m = (require :: any)("./cl_main")
		elseif name == "protocol" then
			m = require("./protocol")
		elseif name == "utf8lib" then
			m = require("./utf8lib")
		else
			error("host_cmd: unknown module " .. name)
		end
		lazymods[name] = m
	end
	return m
end

local function CV(name: string): any
	return cvar.Cvar_FindVar(name)
end

-- SVVM_prog
local function PROG(): any
	return cvar.prvm_prog_list[0]
end

-- PRVM_serveredictfloat / PRVM_serveredictstring / PRVM_serverglobal* (a field the progs do not have is not touched)
local function EF(prog: any, e: number, f: string): number
	local o = lazy("prvm_edict").FieldOfs(prog, f)
	return if o >= 0 then buffer.readf32(prog.edictsfields, (e * prog.entityfields + o) * 4) else 0
end
local function SET_EF(prog: any, e: number, f: string, v: number)
	local o = lazy("prvm_edict").FieldOfs(prog, f)
	if o >= 0 then
		buffer.writef32(prog.edictsfields, (e * prog.entityfields + o) * 4, v)
	end
end
local function EI(prog: any, e: number, f: string): number
	local o = lazy("prvm_edict").FieldOfs(prog, f)
	return if o >= 0 then buffer.readi32(prog.edictsfields, (e * prog.entityfields + o) * 4) else 0
end
local function SET_EI(prog: any, e: number, f: string, v: number)
	local o = lazy("prvm_edict").FieldOfs(prog, f)
	if o >= 0 then
		buffer.writei32(prog.edictsfields, (e * prog.entityfields + o) * 4, v)
	end
end
local function SET_GF(prog: any, g: string, v: number)
	local o = lazy("prvm_cmds").GlobalOfs(prog, g)
	if o >= 0 then
		buffer.writef32(prog.globals, o * 4, v)
	end
end
local function SET_GI(prog: any, g: string, v: number)
	local o = lazy("prvm_cmds").GlobalOfs(prog, g)
	if o >= 0 then
		buffer.writei32(prog.globals, o * 4, v)
	end
end
-- PRVM_serverfunction(name): the prog.funcoffsets cache engine/sv_main.luau and engine/sv_phys.luau use
local function serverfunction(prog: any, name: string): number
	local fo = prog.funcoffsets
	if not fo then
		fo = {}
		prog.funcoffsets = fo
	end
	local f = fo[name]
	if f == nil then
		local _, fnum = lazy("prvm_edict").PRVM_ED_FindFunction(prog, name)
		f = fnum or 0
		fo[name] = f
	end
	return f
end

-- svs.clients + i (created cleared on first use: Mem_Alloc'd zeroed memory)
local function svsclient(i: number): any
	return lazy("sv_main").client(i)
end
local function clientactive(i: number): boolean
	local svs = host_cmd.svs :: any
	local c = svs.clients and svs.clients[i]
	return c ~= nil and c.active == true
end
-- host_client - svs.clients
local function clientnum(c: any): number
	local svs = host_cmd.svs :: any
	for i = 0, svs.maxclients - 1 do
		if svs.clients and svs.clients[i] == c then
			return i
		end
	end
	return -1
end

-- C macros (mathlib.h L51-55): the second operand on ties
local function bound(mn: number, num: number, mx: number): number
	return if num >= mn then (if num < mx then num else mx) else mn
end
local function cmax(a: number, b: number): number
	return if a > b then a else b
end
-- C integer division (truncates toward zero)
local function idiv(a: number, b: number): number
	return libc.toint(a / b)
end
-- an unsigned 32-bit bit32 result as int
local function s32(x: number): number
	return if x >= 0x80000000 then x - 0x100000000 else x
end
-- strlcpy(dst, src, size): the C string, at most size - 1 bytes
local function strlcpy(s: string, size: number): string
	s = libc.cstr(s)
	if #s > size - 1 then
		s = string.sub(s, 1, size - 1)
	end
	return s
end
-- *p of a C string (1-based p; past the end is the terminator)
local function at(s: string, p: number): number
	return string.byte(s, p) or 0
end
local function isdigit(c: number): boolean
	return c >= 48 and c <= 57
end
local function isxdigit(c: number): boolean
	return (c >= 48 and c <= 57) or (c >= 97 and c <= 102) or (c >= 65 and c <= 70)
end
-- (int)floor(client->ping*1000+0.5) bounded to 0..9999 (client->ping is a float: the product is float math)
local function pingms(ping: number): number
	return bound(0, libc.toint(math.floor(R(ping * 1000) + 0.5)), 9999)
end
-- packet loss percentage of a client's incoming netgraph (Host_Status_f / Host_Pings_f)
local function netgraphloss(c: any): number
	local packetloss = 0
	if c and c.netconnection then
		local g = c.netconnection.incoming_netgraph or {}
		for j = 0, NETGRAPH_PACKETS - 1 do
			if g[j] and g[j].unreliablebytes == NETGRAPH_LOSTPACKET then
				packetloss += 1
			end
		end
	end
	return packetloss
end
-- the cls.state checks of the commands
local function cls_state(): (number, any)
	local client = lazy("client")
	return client.cls.state, client
end

--[[
==================
Host_Quit_f
==================
]]
-- (host_cmd.c Host_Quit_f L58-64: Sys_Quit, not ported)
local function Host_Quit_f()
	notPorted("Host_Quit_f (host_cmd.c L58-64: Sys_Quit)")
end

--[[
==================
Host_Status_f
==================
]]
-- port: host_cmd.c Host_Status_f L71-201 @xonotic-v0.8.6
local function Host_Status_f()
	local prog = PROG()
	local server, host, protocol = lazy("server"), lazy("host"), lazy("protocol")
	local sv = server.sv :: any
	local svs = host_cmd.svs :: any
	local qcstatus
	local seconds, minutes, hours, k, in_, players, ping, packetloss = 0, 0, 0, 0, 0, 0, 0, 0
	local print_: (string, ...any) -> ()
	local ip
	local frags

	if cmd.cmd_source == cmd.src_command then
		-- if running a client, try to send over network so the client's status report parser will see the report
		local state, client = cls_state()
		if state == client.ca_connected then
			cmd.Cmd_ForwardToServer()
			return
		end
		print_ = console.Con_Printf
	else
		print_ = host.SV_ClientPrintf
	end

	if not sv.active then
		return
	end

	in_ = 0
	if cmd.Cmd_Argc() == 2 then
		if cmd.Cmd_Argv(1) == "1" then
			in_ = 1
		elseif cmd.Cmd_Argv(1) == "2" then
			in_ = 2
		end
	end

	players = 0
	for i = 0, svs.maxclients - 1 do
		if clientactive(i) then
			players += 1
		end
	end
	print_("host:     %s\n", cvar.Cvar_VariableString("hostname").str)
	print_("version:  %s build %s (gamename %s)\n", gamename, buildstring, gamenetworkfiltername)
	print_(
		"protocol: %i (%s)\n",
		protocol.Protocol_NumberForEnum(sv.protocol),
		protocol.Protocol_NameForEnum(sv.protocol)
	)
	print_("map:      %s\n", sv.name)
	print_("timing:   %s\n", host.Host_TimingReport(1024))
	print_("players:  %i active (%i max)\n\n", players, svs.maxclients)

	if in_ == 1 then
		print_("^2IP                                             %%pl ping  time   frags  no   name\n")
	elseif in_ == 2 then
		print_("^5IP                                              no   name\n")
	end

	k = 0
	for i = 0, svs.maxclients - 1 do
		if not clientactive(i) then
			continue
		end
		local client = svs.clients[i]

		k += 1

		if in_ == 0 or in_ == 1 then
			seconds = libc.toint(lazy("prvm_edict").realtime - client.connecttime)
			minutes = idiv(seconds, 60)
			if minutes ~= 0 then
				seconds -= (minutes * 60)
				hours = idiv(minutes, 60)
				if hours ~= 0 then
					minutes -= (hours * 60)
				end
			else
				hours = 0
			end

			packetloss = netgraphloss(client)
			packetloss = idiv(packetloss * 100 + NETGRAPH_PACKETS - 1, NETGRAPH_PACKETS)
			ping = pingms(client.ping)
		end

		if CV("sv_status_privacy").integer ~= 0 and cmd.cmd_source ~= cmd.src_command then
			ip = strlcpy(if client.netconnection then "hidden" else "botclient", 48)
		else
			ip = strlcpy(
				if client.netconnection and client.netconnection.address
					then client.netconnection.address
					else "botclient",
				48
			)
		end

		frags = client.frags

		if CV("sv_status_show_qcstatus").integer ~= 0 then
			local ed = i + 1 -- PRVM_EDICT_NUM(i + 1)
			local str = lazy("prvm_edict").PRVM_GetString(prog, EI(prog, ed, "clientstatus"))
			if str and str ~= "" then
				local out = {}
				local q = 1
				while at(str, q) ~= 0 and #out ~= 256 - 1 do
					local ch = at(str, q)
					if ch ~= 92 and ch ~= 34 and not lazy("common").ISWHITESPACE(ch) then -- '\\', '"'
						table.insert(out, string.char(ch))
					end
					q += 1
				end
				qcstatus = table.concat(out)
				if qcstatus ~= "" then
					frags = libc.atoi(qcstatus)
				end
			end
		end

		if in_ == 0 then -- default layout
			if sv.protocol == lazy("common").PROTOCOL.QUAKE and svs.maxclients <= 99 then
				-- LordHavoc: this is very touchy because we must maintain ProQuake compatible status output
				print_("#%-2u %-16.16s  %3i  %2i:%02i:%02i\n", i + 1, client.name.str, frags, hours, minutes, seconds)
				print_("   %s\n", ip)
			else
				-- LordHavoc: no real restrictions here, not a ProQuake-compatible protocol anyway...
				print_("#%-3u %-16.16s %4i  %2i:%02i:%02i\n", i + 1, client.name.str, frags, hours, minutes, seconds)
				print_("   %s\n", ip)
			end
		elseif in_ == 1 then -- extended layout
			print_(
				"%s%-47s %2i %4i %2i:%02i:%02i %4i  #%-3u ^7%s\n",
				if k % 2 ~= 0 then "^3" else "^7",
				ip,
				packetloss,
				ping,
				hours,
				minutes,
				seconds,
				frags,
				i + 1,
				client.name.str
			)
		elseif in_ == 2 then -- reduced layout
			print_("%s%-47s #%-3u ^7%s\n", if k % 2 ~= 0 then "^3" else "^7", ip, i + 1, client.name.str)
		end
	end
end

--[[
==================
Host_God_f

Sets client to godmode
==================
]]
-- port: host_cmd.c Host_God_f L211-225 @xonotic-v0.8.6
local function Host_God_f()
	local prog = PROG()
	local host = lazy("host")
	local host_client = lazy("server").host_client
	if not host_cmd.allowcheats then
		host.SV_ClientPrint("No cheats allowed, use sv_cheats 1 and restart level to enable.\n")
		return
	end

	SET_EF(
		prog,
		host_client.edict,
		"flags",
		s32(bit32.bxor(libc.toint(EF(prog, host_client.edict, "flags")), FL_GODMODE))
	)
	if bit32.band(libc.toint(EF(prog, host_client.edict, "flags")), FL_GODMODE) == 0 then
		host.SV_ClientPrint("godmode OFF\n")
	else
		host.SV_ClientPrint("godmode ON\n")
	end
end

-- port: host_cmd.c Host_Notarget_f L227-241 @xonotic-v0.8.6
local function Host_Notarget_f()
	local prog = PROG()
	local host = lazy("host")
	local host_client = lazy("server").host_client
	if not host_cmd.allowcheats then
		host.SV_ClientPrint("No cheats allowed, use sv_cheats 1 and restart level to enable.\n")
		return
	end

	SET_EF(
		prog,
		host_client.edict,
		"flags",
		s32(bit32.bxor(libc.toint(EF(prog, host_client.edict, "flags")), FL_NOTARGET))
	)
	if bit32.band(libc.toint(EF(prog, host_client.edict, "flags")), FL_NOTARGET) == 0 then
		host.SV_ClientPrint("notarget OFF\n")
	else
		host.SV_ClientPrint("notarget ON\n")
	end
end

-- noclip_anglehack is one C global of host_cmd.c that cl_main.c reads
local function set_noclip_anglehack(v: boolean)
	host_cmd.noclip_anglehack = v
	lazy("cl_main").noclip_anglehack = v
end

-- port: host_cmd.c Host_Noclip_f L245-266 @xonotic-v0.8.6
local function Host_Noclip_f()
	local prog = PROG()
	local host = lazy("host")
	local host_client = lazy("server").host_client
	if not host_cmd.allowcheats then
		host.SV_ClientPrint("No cheats allowed, use sv_cheats 1 and restart level to enable.\n")
		return
	end

	if EF(prog, host_client.edict, "movetype") ~= MOVETYPE_NOCLIP then
		set_noclip_anglehack(true)
		SET_EF(prog, host_client.edict, "movetype", MOVETYPE_NOCLIP)
		host.SV_ClientPrint("noclip ON\n")
	else
		set_noclip_anglehack(false)
		SET_EF(prog, host_client.edict, "movetype", MOVETYPE_WALK)
		host.SV_ClientPrint("noclip OFF\n")
	end
end

--[[
==================
Host_Fly_f

Sets client to flymode
==================
]]
-- port: host_cmd.c Host_Fly_f L275-294 @xonotic-v0.8.6
local function Host_Fly_f()
	local prog = PROG()
	local host = lazy("host")
	local host_client = lazy("server").host_client
	if not host_cmd.allowcheats then
		host.SV_ClientPrint("No cheats allowed, use sv_cheats 1 and restart level to enable.\n")
		return
	end

	if EF(prog, host_client.edict, "movetype") ~= MOVETYPE_FLY then
		SET_EF(prog, host_client.edict, "movetype", MOVETYPE_FLY)
		host.SV_ClientPrint("flymode ON\n")
	else
		SET_EF(prog, host_client.edict, "movetype", MOVETYPE_WALK)
		host.SV_ClientPrint("flymode OFF\n")
	end
end

--[[
==================
Host_Ping_f

==================
]]
-- port: host_cmd.c Host_Ping_f L304-337 @xonotic-v0.8.6
local function Host_Ping_f()
	local svs = host_cmd.svs :: any
	local print_: (string, ...any) -> ()

	if cmd.cmd_source == cmd.src_command then
		-- if running a client, try to send over network so the client's ping report parser will see the report
		local state, client = cls_state()
		if state == client.ca_connected then
			cmd.Cmd_ForwardToServer()
			return
		end
		print_ = console.Con_Printf
	else
		print_ = lazy("host").SV_ClientPrintf
	end

	if not (lazy("server").sv :: any).active then
		return
	end

	print_("Client ping times:\n")
	for i = 0, svs.maxclients - 1 do
		if not clientactive(i) then
			continue
		end
		local client = svs.clients[i]
		print_("%4i %s\n", pingms(client.ping), client.name.str)
	end

	-- now call the Pings command also, which will send a report that contains packet loss for the scoreboard (as well as a simpler ping report)
	-- actually, don't, it confuses old clients (resulting in "unknown command pingplreport" flooding the console)
	--Host_Pings_f();
end

--[[
===============================================================================

SERVER TRANSITIONS

===============================================================================
]]

--[[
======================
Host_Map_f

handle a
map <servername>
command from the console.  Active clients are kicked off.
======================
]]
-- port: host_cmd.c Host_Map_f L356-396 @xonotic-v0.8.6
local function Host_Map_f()
	local level

	if cmd.Cmd_Argc() ~= 2 then
		console.Con_Print("map <levelname> : start a new game (kicks off all players)\n")
		return
	end

	-- GAME_DELUXEQUAKE - clear warpmark (used by QC): gamemode is GAME_XONOTIC

	local state, client = cls_state()
	client.cls.demonum = -1 -- stop demo loop in case this fails

	-- (CL_Disconnect returns at once on a dedicated server, cls.state == ca_dedicated)
	if state ~= client.ca_dedicated then
		lazy("cl_main").CL_Disconnect()
	end
	if host_cmd.sv_active then
		notPorted("Host_ShutdownServer (host.c L486-536) in Host_Map_f")
	end
	-- (Host_ShutdownServer returns at once while !sv.active)

	local svs = host_cmd.svs :: any
	if svs.maxclients ~= svs.maxclients_next then
		svs.maxclients = svs.maxclients_next
		-- Mem_Free(svs.clients); svs.clients = Mem_Alloc(sv_mempool, sizeof(client_t) * svs.maxclients): zeroed
		svs.clients = {}
	end

	-- (CONFIG_MENU MR_ToggleMenu: no menu VM)
	-- key_dest = key_game (engine/keys.luau owns key_dest; a dedicated server has no key state to set)
	if state ~= client.ca_dedicated then
		(require :: any)("./keys").key_dest = 0 -- key_game
	end

	svs.serverflags = 0 -- haven't completed an episode yet
	local cheats = cvar.Cvar_FindVar("sv_cheats")
	host_cmd.allowcheats = cheats ~= nil and cheats.integer ~= 0
	level = string.sub(cmd.Cmd_Argv(1), 1, 127) -- strlcpy(level, Cmd_Argv(1), sizeof(level)) (MAX_QPATH)
	require("./sv_main").SV_SpawnServer(level) -- sv_main requires this module
	if (lazy("server").sv :: any).active and client.cls.state == client.ca_disconnected then
		lazy("cl_main").CL_EstablishConnection("local:1", -2)
	end
end

--[[
==================
Host_Changelevel_f

Goes to a new map, taking all clients along
==================
]]
-- port: host_cmd.c Host_Changelevel_f L405-433 @xonotic-v0.8.6
local function Host_Changelevel_f()
	local level
	local sv = lazy("server").sv :: any

	if cmd.Cmd_Argc() ~= 2 then
		console.Con_Print("changelevel <levelname> : continue game on a new level\n")
		return
	end
	-- HACKHACKHACK
	if not sv.active then
		Host_Map_f()
		return
	end

	-- key_dest = key_game (client; CONFIG_MENU MR_ToggleMenu is client only)

	lazy("sv_main").SV_SaveSpawnparms()
	host_cmd.allowcheats = CV("sv_cheats").integer ~= 0
	level = strlcpy(cmd.Cmd_Argv(1), MAX_QPATH)
	lazy("sv_main").SV_SpawnServer(level)
	local state, client = cls_state()
	if sv.active and state == client.ca_disconnected then
		lazy("cl_main").CL_EstablishConnection("local:1", -2)
	end
end

--[[
==================
Host_Restart_f

Restarts the current server for a dead player
==================
]]
-- port: host_cmd.c Host_Restart_f L442-469 @xonotic-v0.8.6
local function Host_Restart_f()
	local mapname
	local sv = lazy("server").sv :: any

	if cmd.Cmd_Argc() ~= 1 then
		console.Con_Print("restart : restart current level\n")
		return
	end
	if not sv.active then
		console.Con_Print("Only the server may restart\n")
		return
	end

	-- key_dest = key_game (client; CONFIG_MENU MR_ToggleMenu is client only)

	host_cmd.allowcheats = CV("sv_cheats").integer ~= 0
	mapname = strlcpy(sv.name, MAX_QPATH)
	lazy("sv_main").SV_SpawnServer(mapname)
	local state, client = cls_state()
	if sv.active and state == client.ca_disconnected then
		lazy("cl_main").CL_EstablishConnection("local:1", -2)
	end
end

--[[
==================
Host_Reconnect_f

This command causes the client to wait for the signon messages again.
This is sent just before a server changes levels
==================
]]
-- port: host_cmd.c Host_Reconnect_f L479-525 @xonotic-v0.8.6
-- (the client: engine/client.luau / engine/cl_main.luau, resolved on first use; they require this module)
local function Host_Reconnect_f()
	local client = (require :: any)("./client")
	local cls = client.cls
	local temp
	-- if not connected, reconnect to the most recent server
	if not cls.netcon then
		-- if we have connected to a server recently, the userinfo
		-- will still contain its IP address, so get the address...
		temp = require("./common").InfoString_GetValue(cls.userinfo, "*ip", 128) or ""
		if temp ~= "" then
			(require :: any)("./cl_main").CL_EstablishConnection(temp, -1)
		else
			console.Con_Printf("Reconnect to what server?  (you have not connected to a server yet)\n")
		end
		return
	end
	-- if connected, do something based on protocol
	if cls.protocol == require("./common").PROTOCOL.QUAKEWORLD then
		-- quakeworld can just re-login
		notPorted("Host_Reconnect_f QuakeWorld re-login (host_cmd.c L501-513)")
	else
		-- netquake uses reconnect on level changes (silly)
		if cmd.Cmd_Argc() ~= 1 then
			console.Con_Print("reconnect : wait for signon messages again\n")
			return
		end
		if cls.signon == 0 then
			console.Con_Print("reconnect: no signon, ignoring reconnect\n")
			return
		end
		cls.signon = 0 -- need new connection messages
	end
end

--[[
=====================
Host_Connect_f

User command to connect to server
=====================
]]
-- port: host_cmd.c Host_Connect_f L534-545 @xonotic-v0.8.6
local function Host_Connect_f()
	if cmd.Cmd_Argc() < 2 then
		console.Con_Print("connect <serveraddress> [<key> <value> ...]: connect to a multiplayer game\n")
		return
	end
	-- clear the rcon password, to prevent vulnerability by stuffcmd-ing a connect command
	local rcon_secure = cvar.Cvar_FindVar("rcon_secure")
	if rcon_secure and rcon_secure.integer <= 0 then
		cvar.Cvar_SetQuick(cvar.Cvar_FindVar("rcon_password"), "")
	end
	(require :: any)("./cl_main").CL_EstablishConnection(cmd.Cmd_Argv(1), 2)
end

-- (host_cmd.c Host_Savegame_f L708-763 / Host_Loadgame_f L765-1105: savegames, not ported)
local function Host_Savegame_f()
	notPorted("Host_Savegame_f (host_cmd.c L708-763: savegames)")
end
local function Host_Loadgame_f()
	notPorted("Host_Loadgame_f (host_cmd.c L765-1105: savegames)")
end

--============================================================================

-- SV_WriteNetnameIntoDemo (sv_demo.c): returns at once without a demo file
local function SV_WriteNetnameIntoDemo(client: any)
	if client.sv_demo_file ~= nil then
		notPorted("SV_WriteNetnameIntoDemo (sv_demo.c) with a demo file")
	end
end

--[[
======================
Host_Name_f
======================
]]
-- (cvar_t cl_name = "_cl_name", host_cmd.c L1114)
-- port: host_cmd.c Host_Name_f L1115-1238 @xonotic-v0.8.6
local function Host_Name_f()
	local prog = PROG()
	local i, j
	local valid_colors
	local newNameSource
	local newName -- char newName[sizeof(host_client->name)]

	if cmd.Cmd_Argc() == 1 then
		if cmd.cmd_source == cmd.src_command then
			console.Con_Printf("name: %s\n", CV("_cl_name").string.str)
		end
		return
	end

	if cmd.Cmd_Argc() == 2 then
		newNameSource = cmd.Cmd_Argv(1)
	else
		newNameSource = cmd.Cmd_Args() or ""
	end

	newName = strlcpy(newNameSource, MAX_SCOREBOARDNAME)

	if cmd.cmd_source == cmd.src_command then
		cvar.Cvar_Set("_cl_name", newName)
		if #libc.cstr(newNameSource) >= MAX_SCOREBOARDNAME then -- overflowed
			console.Con_Printf("Your name is longer than %i chars! It has been truncated.\n", MAX_SCOREBOARDNAME - 1)
			console.Con_Printf("name: %s\n", CV("_cl_name").string.str)
		end
		return
	end

	local server, host, common = lazy("server"), lazy("host"), lazy("common")
	local sv = server.sv :: any
	local host_client = server.host_client
	local realtime = lazy("prvm_edict").realtime
	local timer = CV("sv_namechangetimer").value
	if realtime < host_client.nametime then
		-- SV_ClientPrintf("...%.1f seconds!\n", max(0.0f, sv_namechangetimer.value))
		host.SV_ClientPrint(
			"You can't change name more than once every "
				.. libc.format1("", 0, 1, "f", cmax(0.0, timer))
				.. " seconds!\n"
		)
		return
	end

	host_client.nametime = realtime + cmax(0.0, timer)

	-- host_client->name as its char [MAX_SCOREBOARDNAME] bytes (name[k] = nb[k + 1]); the array is followed in
	-- client_t by old_name (server.h L245), which name[MAX_SCOREBOARDNAME] (one write below can reach it) is
	local N = MAX_SCOREBOARDNAME
	local nb: { number } = table.create(N, 0)
	local oldzero = false -- old_name[0] = 0 written through name[N]
	local function get(k: number): number
		if k >= N then
			return if oldzero then 0 else at(host_client.old_name.str, k - N + 1)
		end
		return nb[k + 1]
	end
	local function put(k: number, v: number)
		if k >= N then
			if k == N and v == 0 then
				oldzero = true
			end
			return
		end
		nb[k + 1] = v
	end
	local function strlen(): number
		local l = 0
		while get(l) ~= 0 do
			l += 1
		end
		return l
	end
	local function cstr(): string
		local l = strlen()
		local out = table.create(l)
		for k = 0, l - 1 do
			out[k + 1] = string.char(get(k))
		end
		return table.concat(out)
	end

	-- point the string back at updateclient->name to keep it safe
	-- strlcpy (host_client->name, newName, sizeof (host_client->name));
	for k = 1, #newName do
		nb[k] = string.byte(newName, k)
	end

	i, j = 0, 0
	while get(i) ~= 0 do
		if get(i) ~= 13 and get(i) ~= 10 then
			put(j, get(i))
			j += 1
		end
		i += 1
	end
	put(j, 0)

	if get(0) == 1 or get(0) == 2 then
		-- may interfere with chat area, and will needlessly beep; so let's add a ^7
		-- memmove(host_client->name + 2, host_client->name, sizeof(host_client->name) - 2);
		for k = N - 3, 0, -1 do
			put(k + 2, get(k))
		end
		put(N - 1, 0)
		put(0, STRING_COLOR_TAG)
		put(1, 48 + STRING_COLOR_DEFAULT)
	end

	valid_colors = select(2, lazy("utf8lib").u8_COM_StringLengthNoColors(cstr(), 0))
	if not valid_colors then -- NOTE: this also proves the string is not empty, as "" is a valid colored string
		local l
		l = strlen()
		if l < N - 1 then
			-- duplicate the color tag to escape it
			-- (engine quirk kept: i is the length before the \r / \n removal and the ^7 insertion)
			put(i, STRING_COLOR_TAG)
			put(i + 1, 0)
			--Con_DPrintf("abuse detected, adding another trailing color tag\n");
		else
			-- remove the last character to fix the color code
			put(l - 1, 0)
			--Con_DPrintf("abuse detected, removing a trailing color tag\n");
		end
	end

	-- find the last color tag offset and decide if we need to add a reset tag
	i, j = 0, -1
	while get(i) ~= 0 do
		if get(i) == STRING_COLOR_TAG then
			if get(i + 1) >= 48 and get(i + 1) <= 57 then
				j = i
				-- if this happens to be a reset  tag then we don't need one
				if get(i + 1) == 48 + STRING_COLOR_DEFAULT then
					j = -1
				end
				i += 1
				i += 1
				continue
			end
			if
				get(i + 1) == STRING_COLOR_RGB_TAG_CHAR
				and isxdigit(get(i + 2))
				and isxdigit(get(i + 3))
				and isxdigit(get(i + 4))
			then
				j = i
				i += 4
				i += 1
				continue
			end
			if get(i + 1) == STRING_COLOR_TAG then
				i += 1
				i += 1
				continue
			end
		end
		i += 1
	end
	-- does not end in the default color string, so add it
	if j >= 0 and strlen() < N - 2 then
		-- memcpy(host_client->name + strlen(host_client->name), STRING_COLOR_DEFAULT_STR, strlen(STRING_COLOR_DEFAULT_STR) + 1);
		local l = strlen()
		put(l, string.byte(STRING_COLOR_DEFAULT_STR, 1))
		put(l + 1, string.byte(STRING_COLOR_DEFAULT_STR, 2))
		put(l + 2, 0)
	end

	host_client.name.str = cstr()
	if oldzero then
		host_client.old_name.str = ""
	end

	SET_EI(prog, host_client.edict, "netname", lazy("prvm_edict").PRVM_SetEngineString(prog, host_client.name))
	if host_client.old_name.str ~= host_client.name.str then
		if host_client.begun then
			host.SV_BroadcastPrintf("%s ^7changed name to %s\n", host_client.old_name.str, host_client.name.str)
		end
		host_client.old_name.str = strlcpy(host_client.name.str, MAX_SCOREBOARDNAME)
		-- send notification to all clients
		common.MSG_WriteByte(sv.reliable_datagram, 13) -- svc_updatename
		common.MSG_WriteByte(sv.reliable_datagram, clientnum(host_client))
		common.MSG_WriteString(sv.reliable_datagram, host_client.name.str)
		SV_WriteNetnameIntoDemo(host_client)
	end
end

-- newPath with '\r' / '\n' removed (the loops of Host_Playermodel_f / Host_Playerskin_f)
local function removecrlf(s: string): string
	return (string.gsub(s, "[\r\n]", ""))
end

--[[
======================
Host_Playermodel_f
======================
]]
-- (cvar_t cl_playermodel = "_cl_playermodel", host_cmd.c L1245; the old cl_playermodel in cl_main has been renamed to
-- __cl_playermodel)
-- port: host_cmd.c Host_Playermodel_f L1247-1299 @xonotic-v0.8.6
local function Host_Playermodel_f()
	local prog = PROG()
	local newPath -- char newPath[sizeof(host_client->playermodel)]

	if cmd.Cmd_Argc() == 1 then
		if cmd.cmd_source == cmd.src_command then
			console.Con_Printf('"playermodel" is "%s"\n', CV("_cl_playermodel").string.str)
		end
		return
	end

	if cmd.Cmd_Argc() == 2 then
		newPath = strlcpy(cmd.Cmd_Argv(1), MAX_QPATH)
	else
		newPath = strlcpy(cmd.Cmd_Args() or "", MAX_QPATH)
	end

	newPath = removecrlf(newPath)

	if cmd.cmd_source == cmd.src_command then
		cvar.Cvar_Set("_cl_playermodel", newPath)
		return
	end

	--[[
	if (realtime < host_client->nametime)
	{
		SV_ClientPrintf("You can't change playermodel more than once every 5 seconds!\n");
		return;
	}

	host_client->nametime = realtime + 5;
	]]

	local host_client = lazy("server").host_client
	-- point the string back at updateclient->name to keep it safe
	host_client.playermodel.str = strlcpy(newPath, MAX_QPATH)
	SET_EI(
		prog,
		host_client.edict,
		"playermodel",
		lazy("prvm_edict").PRVM_SetEngineString(prog, host_client.playermodel)
	)
	if host_client.old_model ~= host_client.playermodel.str then
		host_client.old_model = strlcpy(host_client.playermodel.str, MAX_QPATH)
		--[[// send notification to all clients
		MSG_WriteByte (&sv.reliable_datagram, svc_updatepmodel);
		MSG_WriteByte (&sv.reliable_datagram, host_client - svs.clients);
		MSG_WriteString (&sv.reliable_datagram, host_client->playermodel);]]
	end
end

--[[
======================
Host_Playerskin_f
======================
]]
-- (cvar_t cl_playerskin = "_cl_playerskin", host_cmd.c L1306)
-- port: host_cmd.c Host_Playerskin_f L1307-1361 @xonotic-v0.8.6
local function Host_Playerskin_f()
	local prog = PROG()
	local newPath -- char newPath[sizeof(host_client->playerskin)]

	if cmd.Cmd_Argc() == 1 then
		if cmd.cmd_source == cmd.src_command then
			console.Con_Printf('"playerskin" is "%s"\n', CV("_cl_playerskin").string.str)
		end
		return
	end

	if cmd.Cmd_Argc() == 2 then
		newPath = strlcpy(cmd.Cmd_Argv(1), MAX_QPATH)
	else
		newPath = strlcpy(cmd.Cmd_Args() or "", MAX_QPATH)
	end

	newPath = removecrlf(newPath)

	if cmd.cmd_source == cmd.src_command then
		cvar.Cvar_Set("_cl_playerskin", newPath)
		return
	end

	--[[
	if (realtime < host_client->nametime)
	{
		SV_ClientPrintf("You can't change playermodel more than once every 5 seconds!\n");
		return;
	}

	host_client->nametime = realtime + 5;
	]]

	local host_client = lazy("server").host_client
	-- point the string back at updateclient->name to keep it safe
	host_client.playerskin.str = strlcpy(newPath, MAX_QPATH)
	SET_EI(prog, host_client.edict, "playerskin", lazy("prvm_edict").PRVM_SetEngineString(prog, host_client.playerskin))
	if host_client.old_skin ~= host_client.playerskin.str then
		--if (host_client->begun)
		--	SV_BroadcastPrintf("%s changed skin to %s\n", host_client->name, host_client->playerskin);
		host_client.old_skin = strlcpy(host_client.playerskin.str, MAX_QPATH)
		--[[// send notification to all clients
		MSG_WriteByte (&sv.reliable_datagram, svc_updatepskin);
		MSG_WriteByte (&sv.reliable_datagram, host_client - svs.clients);
		MSG_WriteString (&sv.reliable_datagram, host_client->playerskin);]]
	end
end

-- port: host_cmd.c Host_Version_f L1363-1366 @xonotic-v0.8.6
local function Host_Version_f()
	console.Con_Printf("Version: %s build %s\n", gamename, buildstring)
end

-- port: host_cmd.c Host_Say L1368-1434 @xonotic-v0.8.6
local function Host_Say(teamonly: boolean)
	local prog = PROG()
	local server, host = lazy("server"), lazy("host")
	local svs = host_cmd.svs :: any
	local save
	local quoted
	local p1
	-- LordHavoc: long say messages
	local text -- char text[1024]
	local fromServer = false

	if cmd.cmd_source == cmd.src_command then
		local state, client = cls_state()
		if state == client.ca_dedicated then
			fromServer = true
			teamonly = false
		else
			cmd.Cmd_ForwardToServer()
			return
		end
	end

	if cmd.Cmd_Argc() < 2 then
		return
	end

	if CV("teamplay").integer == 0 then
		teamonly = false
	end

	p1 = cmd.Cmd_Args() or ""
	quoted = false
	if at(p1, 1) == 34 then -- '\"'
		quoted = true
		p1 = string.sub(p1, 2)
	end
	-- note this uses the chat prefix \001
	if not fromServer and not teamonly then
		text = libc.snprintf(1024, "\001%s: %s", server.host_client.name.str, p1)
	elseif not fromServer and teamonly then
		text = libc.snprintf(1024, "\001(%s): %s", server.host_client.name.str, p1)
	elseif CV("sv_adminnick").string.str ~= "" then
		text = libc.snprintf(1024, "\001<%s> %s", CV("sv_adminnick").string.str, p1)
	else
		text = libc.snprintf(1024, "\001<%s> %s", CV("hostname").string.str, p1)
	end
	local p2 = #text -- text + strlen(text)
	while p2 > 0 and (at(text, p2) == 13 or at(text, p2) == 10 or (at(text, p2) == 34 and quoted)) do
		if at(text, p2) == 34 and quoted then
			quoted = false
		end
		p2 -= 1 -- p2[-1] = 0; p2--;
	end
	text = string.sub(text, 1, p2)
	if #text < 1024 - 1 then -- strlcat(text, "\n", sizeof(text))
		text ..= "\n"
	end

	-- note: save is not a valid edict if fromServer is true
	save = server.host_client
	for j = 0, svs.maxclients - 1 do
		local host_client = svsclient(j)
		server.host_client = host_client
		if
			host_client.active
			and (not teamonly or EF(prog, host_client.edict, "team") == EF(prog, save.edict, "team"))
		then
			host.SV_ClientPrint(text)
		end
	end
	server.host_client = save

	if cls_state() == lazy("client").ca_dedicated then
		console.Con_Print(string.sub(text, 2))
	end
end

-- port: host_cmd.c Host_Say_f L1437-1440 @xonotic-v0.8.6
local function Host_Say_f()
	Host_Say(false)
end

-- port: host_cmd.c Host_Say_Team_f L1443-1446 @xonotic-v0.8.6
local function Host_Say_Team_f()
	Host_Say(true)
end

-- port: host_cmd.c Host_Tell_f L1449-1575 @xonotic-v0.8.6
local function Host_Tell_f()
	local server, host = lazy("server"), lazy("host")
	local svs = host_cmd.svs :: any
	local playername_start: number? = nil
	local playername_length = 0
	local playernumber = 0
	local save
	local j
	local p1, p2
	local text -- char text[MAX_INPUTLINE]
	local fromServer = false

	if cmd.cmd_source == cmd.src_command then
		local state, client = cls_state()
		if state == client.ca_dedicated then
			fromServer = true
		else
			cmd.Cmd_ForwardToServer()
			return
		end
	end

	if cmd.Cmd_Argc() < 2 then
		return
	end

	-- note this uses the chat prefix \001
	if not fromServer then
		text = libc.snprintf(MAX_INPUTLINE, "\001%s tells you: ", server.host_client.name.str)
	elseif CV("sv_adminnick").string.str ~= "" then
		text = libc.snprintf(MAX_INPUTLINE, "\001<%s tells you> ", CV("sv_adminnick").string.str)
	else
		text = libc.snprintf(MAX_INPUTLINE, "\001<%s tells you> ", CV("hostname").string.str)
	end

	local a = libc.cstr(cmd.Cmd_Args() or "")
	p1 = 1 -- p1 = Cmd_Args() (1-based index into a)
	p2 = #a + 1 -- p2 = p1 + strlen(p1)
	-- remove the target name
	while p1 < p2 and at(a, p1) == 32 do
		p1 += 1
	end
	if at(a, p1) == 35 then -- '#'
		p1 += 1
		while p1 < p2 and at(a, p1) == 32 do
			p1 += 1
		end
		while p1 < p2 and isdigit(at(a, p1)) do
			playernumber = playernumber * 10 + (at(a, p1) - 48)
			p1 += 1
		end
		playernumber -= 1
	elseif at(a, p1) == 34 then -- '"'
		p1 += 1
		playername_start = p1
		while p1 < p2 and at(a, p1) ~= 34 do
			p1 += 1
		end
		playername_length = p1 - (playername_start :: number)
		if p1 < p2 then
			p1 += 1
		end
	else
		playername_start = p1
		while p1 < p2 and at(a, p1) ~= 32 do
			p1 += 1
		end
		playername_length = p1 - (playername_start :: number)
	end
	while p1 < p2 and at(a, p1) == 32 do
		p1 += 1
	end
	if playername_start then
		-- set playernumber to the right client
		local namebuf -- char namebuf[128]
		if playername_length >= 128 then
			if fromServer then
				console.Con_Print("Host_Tell: too long player name/ID\n")
			else
				host.SV_ClientPrint("Host_Tell: too long player name/ID\n")
			end
			return
		end
		namebuf = string.sub(a, playername_start, playername_start + playername_length - 1)
		playernumber = 0
		while playernumber < svs.maxclients do
			if clientactive(playernumber) then
				if libc.strcasecmp(svs.clients[playernumber].name.str, namebuf) == 0 then
					break
				end
			end
			playernumber += 1
		end
	end
	if playernumber < 0 or playernumber >= svs.maxclients or not clientactive(playernumber) then
		if fromServer then
			console.Con_Print("Host_Tell: invalid player name/ID\n")
		else
			host.SV_ClientPrint("Host_Tell: invalid player name/ID\n")
		end
		return
	end
	-- remove trailing newlines
	while p2 > p1 and (at(a, p2 - 1) == 10 or at(a, p2 - 1) == 13) do
		p2 -= 1
	end
	-- remove quotes if present
	if at(a, p1) == 34 then
		p1 += 1
		if at(a, p2 - 1) == 34 then
			p2 -= 1
		elseif fromServer then
			console.Con_Print("Host_Tell: missing end quote\n")
		else
			host.SV_ClientPrint("Host_Tell: missing end quote\n")
		end
	end
	while p2 > p1 and (at(a, p2 - 1) == 10 or at(a, p2 - 1) == 13) do
		p2 -= 1
	end
	if p1 == p2 then
		return -- empty say
	end
	j = #text
	local out = { text }
	while j < MAX_INPUTLINE - 2 and p1 < p2 do
		table.insert(out, string.char(at(a, p1)))
		j += 1
		p1 += 1
	end
	table.insert(out, "\n")
	text = table.concat(out)

	save = server.host_client
	server.host_client = svs.clients[playernumber]
	host.SV_ClientPrint(text)
	server.host_client = save
end

--[[
==================
Host_Color_f
==================
]]
-- (cvar_t cl_color = "_cl_color", host_cmd.c L1583)
-- port: host_cmd.c Host_Color L1584-1638 @xonotic-v0.8.6
local function Host_Color(changetop: number, changebottom: number)
	local prog = PROG()
	local top, bottom, playercolor
	local cl_color = CV("_cl_color")

	-- get top and bottom either from the provided values or the current values
	-- (allows changing only top or bottom, or both at once)
	top = if changetop >= 0 then changetop else bit32.arshift(cl_color.integer, 4)
	bottom = if changebottom >= 0 then changebottom else cl_color.integer

	top = bit32.band(top, 15)
	bottom = bit32.band(bottom, 15)
	-- LordHavoc: allowing skin colormaps 14 and 15 by commenting this out
	--if (top > 13)
	--	top = 13;
	--if (bottom > 13)
	--	bottom = 13;

	playercolor = top * 16 + bottom

	if cmd.cmd_source == cmd.src_command then
		cvar.Cvar_SetValueQuick(cl_color, playercolor)
		return
	end

	if lazy("client").cls.protocol == lazy("common").PROTOCOL.QUAKEWORLD then
		return
	end

	local server = lazy("server")
	local sv = server.sv :: any
	local host_client = server.host_client
	if host_client.edict and serverfunction(prog, "SV_ChangeTeam") ~= 0 then
		console.Con_DPrint("Calling SV_ChangeTeam\n")
		buffer.writef32(prog.globals, OFS_PARM0 * 4, playercolor)
		SET_GF(prog, "time", sv.time)
		SET_GI(prog, "self", host_client.edict)
		lazy("prvm_edict").ExecuteProgram(
			prog,
			serverfunction(prog, "SV_ChangeTeam"),
			"QC function SV_ChangeTeam is missing"
		)
	else
		if host_client.edict then
			SET_EF(prog, host_client.edict, "clientcolors", playercolor)
			SET_EF(prog, host_client.edict, "team", bottom + 1)
		end
		host_client.colors = playercolor
		if host_client.old_colors ~= host_client.colors then
			local common = lazy("common")
			host_client.old_colors = host_client.colors
			-- send notification to all clients
			common.MSG_WriteByte(sv.reliable_datagram, 17) -- svc_updatecolors
			common.MSG_WriteByte(sv.reliable_datagram, clientnum(host_client))
			common.MSG_WriteByte(sv.reliable_datagram, host_client.colors)
		end
	end
end

-- port: host_cmd.c Host_Color_f L1640-1662 @xonotic-v0.8.6
local function Host_Color_f()
	local top, bottom

	if cmd.Cmd_Argc() == 1 then
		if cmd.cmd_source == cmd.src_command then
			local c = CV("_cl_color").integer
			console.Con_Printf('"color" is "%i %i"\n', s32(bit32.arshift(c, 4)), bit32.band(c, 15))
			console.Con_Print("color <0-15> [0-15]\n")
		end
		return
	end

	if cmd.Cmd_Argc() == 2 then
		top = libc.atoi(cmd.Cmd_Argv(1))
		bottom = top
	else
		top = libc.atoi(cmd.Cmd_Argv(1))
		bottom = libc.atoi(cmd.Cmd_Argv(2))
	end
	Host_Color(top, bottom)
end

-- port: host_cmd.c Host_TopColor_f L1664-1677 @xonotic-v0.8.6
local function Host_TopColor_f()
	if cmd.Cmd_Argc() == 1 then
		if cmd.cmd_source == cmd.src_command then
			console.Con_Printf('"topcolor" is "%i"\n', bit32.band(bit32.arshift(CV("_cl_color").integer, 4), 15))
			console.Con_Print("topcolor <0-15>\n")
		end
		return
	end

	Host_Color(libc.atoi(cmd.Cmd_Argv(1)), -1)
end

-- port: host_cmd.c Host_BottomColor_f L1679-1692 @xonotic-v0.8.6
local function Host_BottomColor_f()
	if cmd.Cmd_Argc() == 1 then
		if cmd.cmd_source == cmd.src_command then
			console.Con_Printf('"bottomcolor" is "%i"\n', bit32.band(CV("_cl_color").integer, 15))
			console.Con_Print("bottomcolor <0-15>\n")
		end
		return
	end

	Host_Color(-1, libc.atoi(cmd.Cmd_Argv(1)))
end

-- (cvar_t cl_rate = "_cl_rate", cl_rate_burstsize = "_cl_rate_burstsize", host_cmd.c L1694-1695)
-- port: host_cmd.c Host_Rate_f L1696-1719 @xonotic-v0.8.6
local function Host_Rate_f()
	local rate

	if cmd.Cmd_Argc() ~= 2 then
		if cmd.cmd_source == cmd.src_command then
			console.Con_Printf('"rate" is "%i"\n', CV("_cl_rate").integer)
			console.Con_Print("rate <bytespersecond>\n")
		end
		return
	end

	rate = libc.atoi(cmd.Cmd_Argv(1))

	if cmd.cmd_source == cmd.src_command then
		cvar.Cvar_SetValue("_cl_rate", cmax(NET_MINRATE, rate))
		return
	end

	lazy("server").host_client.rate = rate
end
-- port: host_cmd.c Host_Rate_BurstSize_f L1720-1740 @xonotic-v0.8.6
local function Host_Rate_BurstSize_f()
	local rate_burstsize

	if cmd.Cmd_Argc() ~= 2 then
		-- (engine quirk kept: printed on this console for a client's command too)
		console.Con_Printf('"rate_burstsize" is "%i"\n', CV("_cl_rate_burstsize").integer)
		console.Con_Print("rate_burstsize <bytes>\n")
		return
	end

	rate_burstsize = libc.atoi(cmd.Cmd_Argv(1))

	if cmd.cmd_source == cmd.src_command then
		cvar.Cvar_SetValue("_cl_rate_burstsize", rate_burstsize)
		return
	end

	lazy("server").host_client.rate_burstsize = rate_burstsize
end

--[[
==================
Host_Kill_f
==================
]]
-- port: host_cmd.c Host_Kill_f L1747-1759 @xonotic-v0.8.6
local function Host_Kill_f()
	local prog = PROG()
	local server = lazy("server")
	local host_client = server.host_client
	if EF(prog, host_client.edict, "health") <= 0 then
		lazy("host").SV_ClientPrint("Can't suicide -- already dead!\n")
		return
	end

	SET_GF(prog, "time", (server.sv :: any).time)
	SET_GI(prog, "self", host_client.edict)
	lazy("prvm_edict").ExecuteProgram(prog, serverfunction(prog, "ClientKill"), "QC function ClientKill is missing")
end

--[[
==================
Host_Pause_f
==================
]]
-- port: host_cmd.c Host_Pause_f L1767-1805 @xonotic-v0.8.6
local function Host_Pause_f()
	local server, host, common = lazy("server"), lazy("host"), lazy("common")
	local sv = server.sv :: any
	local print_: (string, ...any) -> ()
	if cmd.cmd_source == cmd.src_command then
		-- if running a client, try to send over network so the pause is handled by the server
		local state, client = cls_state()
		if state == client.ca_connected then
			cmd.Cmd_ForwardToServer()
			return
		end
		print_ = console.Con_Printf
	else
		print_ = host.SV_ClientPrintf
	end

	if CV("pausable").integer == 0 then
		if cmd.cmd_source == cmd.src_client then
			local state, client = cls_state()
			if state == client.ca_dedicated or server.host_client ~= svsclient(0) then -- non-admin
				print_("Pause not allowed.\n")
				return
			end
		end
	end

	sv.paused = not sv.paused -- sv.paused ^= 1
	if cmd.cmd_source ~= cmd.src_command then
		host.SV_BroadcastPrintf("%s %spaused the game\n", server.host_client.name.str, if sv.paused then "" else "un")
	elseif CV("sv_adminnick").string.str ~= "" then
		host.SV_BroadcastPrintf("%s %spaused the game\n", CV("sv_adminnick").string.str, if sv.paused then "" else "un")
	else
		host.SV_BroadcastPrintf("%s %spaused the game\n", CV("hostname").string.str, if sv.paused then "" else "un")
	end
	-- send notification to all clients
	common.MSG_WriteByte(sv.reliable_datagram, svc_setpause)
	common.MSG_WriteByte(sv.reliable_datagram, if sv.paused then 1 else 0)
end

--[[
======================
Host_PModel_f
LordHavoc: only supported for Nehahra, I personally think this is dumb, but Mindcrime won't listen.
LordHavoc: correction, Mindcrime will be removing pmodel in the future, but it's still stuck here for compatibility.
======================
]]
-- (cvar_t cl_pmodel = "_cl_pmodel", host_cmd.c L1814)
-- port: host_cmd.c Host_PModel_f L1815-1841 @xonotic-v0.8.6
local function Host_PModel_f()
	local prog = PROG()
	local i

	if cmd.Cmd_Argc() == 1 then
		if cmd.cmd_source == cmd.src_command then
			console.Con_Printf('"pmodel" is "%s"\n', CV("_cl_pmodel").string.str)
		end
		return
	end
	i = libc.atoi(cmd.Cmd_Argv(1))

	if cmd.cmd_source == cmd.src_command then
		if CV("_cl_pmodel").integer == i then
			return
		end
		cvar.Cvar_SetValue("_cl_pmodel", i)
		local state, client = cls_state()
		if state == client.ca_connected then
			cmd.Cmd_ForwardToServer()
		end
		return
	end

	SET_EF(prog, lazy("server").host_client.edict, "pmodel", i)
end

--===========================================================================

--[[
	The signon client commands (Cmd_AddCommand_WithClientCommand("prespawn", NULL, Host_PreSpawn_f, ...), L3067-3069:
	no console function, client function only). They act on server.host_client; SV_ReadClientMessage
	(engine/sv_user.luau) is what runs them for a network client, through host_cmd.CLIENTCOMMANDS.
]]
local svc_time, svc_setangle, svc_lightstyle, svc_updatename, svc_updatefrags = 7, 10, 12, 13, 14 -- protocol.h
local svc_updatecolors, svc_updatestat, svc_signonnum = 17, 3, 25
local STAT_TOTALSECRETS, STAT_TOTALMONSTERS, STAT_SECRETS, STAT_MONSTERS = 11, 12, 13, 14 -- quakedef.h
local NUM_SPAWN_PARMS, MAX_LIGHTSTYLES, MAX_CL_STATS = 16, 256, 256

-- engine modules that require this one, required on first use
local function mods(): (any, any, any, any, any)
	return lazy("server"), lazy("sv_main"), lazy("common"), lazy("prvm_edict"), lazy("prvm_cmds")
end

--[[
==================
Host_PreSpawn_f
==================
]]
-- port: host_cmd.c Host_PreSpawn_f L1851-1870 @xonotic-v0.8.6
local function Host_PreSpawn_f()
	local server, _, common = mods()
	local host_client = server.host_client
	local sv = server.sv
	if host_client.prespawned then
		console.Con_Print("prespawn not valid -- already prespawned\n")
		return
	end
	host_client.prespawned = true

	if host_client.netconnection then
		common.SZ_Write(host_client.netconnection.message, buffer.readstring(sv.signon.data, 0, sv.signon.cursize))
		common.MSG_WriteByte(host_client.netconnection.message, svc_signonnum)
		common.MSG_WriteByte(host_client.netconnection.message, 2)
		host_client.sendsignon = 0 -- enable unlimited sends again
	end

	-- reset the name change timer because the client will send name soon
	host_client.nametime = 0
end

--[[
==================
Host_Spawn_f
==================
]]
-- port: host_cmd.c Host_Spawn_f L1877-2013 @xonotic-v0.8.6
local function Host_Spawn_f()
	local server, sv_main, common, prvm_edict, prvm_cmds = mods()
	local prog: any = cvar.prvm_prog_list[0] -- SVVM_prog
	local sv = server.sv :: any
	local svs = host_cmd.svs :: any
	local host_client = server.host_client
	local stats: { [number]: number } = table.create(MAX_CL_STATS) -- int stats[MAX_CL_STATS] (0-based)
	local function GOFS(g: string): number
		return prvm_cmds.GlobalOfs(prog, g)
	end
	local function GF(g: string): number
		local o = GOFS(g)
		return if o >= 0 then buffer.readf32(prog.globals, o * 4) else 0
	end
	local function EV(e: number, f: string, i: number): number
		local o = prvm_edict.FieldOfs(prog, f)
		return if o >= 0 then buffer.readf32(prog.edictsfields, (e * prog.entityfields + o + i) * 4) else 0
	end

	if not host_client.prespawned then
		console.Con_Print("Spawn not valid -- not yet prespawned\n")
		return
	end
	if host_client.spawned then
		console.Con_Print("Spawn not valid -- already spawned\n")
		return
	end
	host_client.spawned = true

	-- reset name change timer again because they might want to change name
	-- again in the first 5 seconds after connecting
	host_client.nametime = 0

	-- LordHavoc: moved this above the QC calls at FrikaC's request
	-- LordHavoc: commented this out
	--if (host_client->netconnection)
	--	SZ_Clear (&host_client->netconnection->message);

	-- run the entrance script
	if sv.loadgame then
		-- loaded games are fully initialized already
		if serverfunction(prog, "RestoreGame") ~= 0 then
			console.Con_DPrint("Calling RestoreGame\n")
			SET_GF(prog, "time", sv.time)
			SET_GI(prog, "self", host_client.edict)
			prvm_edict.ExecuteProgram(prog, serverfunction(prog, "RestoreGame"), "QC function RestoreGame is missing")
		end
	else
		--Con_Printf("Host_Spawn_f: host_client->edict->netname = %s, ...);

		-- copy spawn parms out of the client_t
		local parm1 = GOFS("parm1")
		for i = 0, NUM_SPAWN_PARMS - 1 do
			buffer.writef32(prog.globals, (parm1 + i) * 4, host_client.spawn_parms[i])
		end

		-- call the spawn function
		host_client.clientconnectcalled = true
		SET_GF(prog, "time", sv.time)
		SET_GI(prog, "self", host_client.edict)
		prvm_edict.ExecuteProgram(prog, serverfunction(prog, "ClientConnect"), "QC function ClientConnect is missing")

		if cvar.cls_state_dedicated then
			console.Con_Printf("%s connected\n", host_client.name.str)
		end

		SET_GF(prog, "time", sv.time)
		prvm_edict.ExecuteProgram(
			prog,
			serverfunction(prog, "PutClientInServer"),
			"QC function PutClientInServer is missing"
		)
	end

	if not host_client.netconnection then
		return
	end
	local msg = host_client.netconnection.message

	-- send time of update
	common.MSG_WriteByte(msg, svc_time)
	common.MSG_WriteFloat(msg, sv.time)

	-- send all current names, colors, and frag counts
	for i = 0, svs.maxclients - 1 do
		local c = sv_main.client(i)
		if not c.active then
			continue
		end
		common.MSG_WriteByte(msg, svc_updatename)
		common.MSG_WriteByte(msg, i)
		common.MSG_WriteString(msg, c.name.str)
		common.MSG_WriteByte(msg, svc_updatefrags)
		common.MSG_WriteByte(msg, i)
		common.MSG_WriteShort(msg, c.frags)
		common.MSG_WriteByte(msg, svc_updatecolors)
		common.MSG_WriteByte(msg, i)
		common.MSG_WriteByte(msg, c.colors)
	end

	-- send all current light styles
	for i = 0, MAX_LIGHTSTYLES - 1 do
		if (sv.lightstyles[i] or "") ~= "" then
			common.MSG_WriteByte(msg, svc_lightstyle)
			common.MSG_WriteByte(msg, i) -- (char)i
			common.MSG_WriteString(msg, sv.lightstyles[i])
		end
	end

	-- send some stats
	common.MSG_WriteByte(msg, svc_updatestat)
	common.MSG_WriteByte(msg, STAT_TOTALSECRETS)
	common.MSG_WriteLong(msg, libc.toint(GF("total_secrets")))

	common.MSG_WriteByte(msg, svc_updatestat)
	common.MSG_WriteByte(msg, STAT_TOTALMONSTERS)
	common.MSG_WriteLong(msg, libc.toint(GF("total_monsters")))

	common.MSG_WriteByte(msg, svc_updatestat)
	common.MSG_WriteByte(msg, STAT_SECRETS)
	common.MSG_WriteLong(msg, libc.toint(GF("found_secrets")))

	common.MSG_WriteByte(msg, svc_updatestat)
	common.MSG_WriteByte(msg, STAT_MONSTERS)
	common.MSG_WriteLong(msg, libc.toint(GF("killed_monsters")))

	-- send a fixangle
	-- Never send a roll angle, because savegames can catch the server
	-- in a state where it is expecting the client to correct the angle
	-- and it won't happen if the game was just loaded, so you wind up
	-- with a permanent head tilt
	if sv.loadgame then
		common.MSG_WriteByte(msg, svc_setangle)
		common.MSG_WriteAngle(msg, EV(host_client.edict, "v_angle", 0), sv.protocol)
		common.MSG_WriteAngle(msg, EV(host_client.edict, "v_angle", 1), sv.protocol)
		common.MSG_WriteAngle(msg, 0, sv.protocol)
	else
		common.MSG_WriteByte(msg, svc_setangle)
		common.MSG_WriteAngle(msg, EV(host_client.edict, "angles", 0), sv.protocol)
		common.MSG_WriteAngle(msg, EV(host_client.edict, "angles", 1), sv.protocol)
		common.MSG_WriteAngle(msg, 0, sv.protocol)
	end

	sv_main.SV_WriteClientdataToMessage(host_client, host_client.edict, msg, stats)

	common.MSG_WriteByte(msg, svc_signonnum)
	common.MSG_WriteByte(msg, 3)
end

--[[
==================
Host_Begin_f
==================
]]
-- port: host_cmd.c Host_Begin_f L2020-2047 @xonotic-v0.8.6
local function Host_Begin_f()
	local server = mods()
	local host_client = server.host_client
	local sv = server.sv :: any
	local svs = host_cmd.svs :: any
	if not host_client.spawned then
		console.Con_Print("Begin not valid -- not yet spawned\n")
		return
	end
	if host_client.begun then
		console.Con_Print("Begin not valid -- already begun\n")
		return
	end
	host_client.begun = true

	-- LordHavoc: note: this code also exists in SV_DropClient
	if sv.loadgame then
		local i = 0
		while i < svs.maxclients do
			local c = svs.clients[i]
			if c and c.active and not c.spawned then
				break
			end
			i += 1
		end
		if i == svs.maxclients then
			console.Con_Printf("Loaded game, everyone rejoined - unpausing\n")
			sv.loadgame = false
			sv.paused = false -- we're basically done with loading now
		end
	end
end

--===========================================================================

--[[
==================
Host_Kick_f

Kicks a user off of the server
==================
]]
-- port: host_cmd.c Host_Kick_f L2059-2128 @xonotic-v0.8.6
local function Host_Kick_f()
	local server, host, common = lazy("server"), lazy("host"), lazy("common")
	local svs = host_cmd.svs :: any
	local who
	local message: string? = nil
	local save
	local i
	local byNumber = false

	if not (server.sv :: any).active then
		return
	end

	save = server.host_client

	if cmd.Cmd_Argc() > 2 and cmd.Cmd_Argv(1) == "#" then
		i = libc.toint(libc.atof(cmd.Cmd_Argv(2)) - 1)
		if i < 0 or i >= svs.maxclients then
			return
		end
		server.host_client = svsclient(i)
		if not server.host_client.active then
			return
		end
		byNumber = true
	else
		i = 0
		while i < svs.maxclients do
			server.host_client = svsclient(i)
			if server.host_client.active then
				if libc.strcasecmp(server.host_client.name.str, cmd.Cmd_Argv(1)) == 0 then
					break
				end
			end
			i += 1
		end
	end

	if i < svs.maxclients then
		if cmd.cmd_source == cmd.src_command then
			local state, client = cls_state()
			if state == client.ca_dedicated then
				who = "Console"
			else
				who = CV("_cl_name").string.str
			end
		else
			who = save.name.str
		end

		-- can't kick yourself!
		if server.host_client == save then
			return
		end

		if cmd.Cmd_Argc() > 2 then
			local args = cmd.Cmd_Args() or ""
			local _, mp = common.COM_ParseToken_Simple(args, 1, false, false, true)
			local m = mp or (#args + 1) -- (the parser never reaches the end here: Cmd_Argc() > 2)
			if byNumber then
				m += 1 -- skip the #
				while at(args, m) == 32 do -- skip white space
					m += 1
				end
				m += #cmd.Cmd_Argv(2) -- skip the number
			end
			while at(args, m) ~= 0 and at(args, m) == 32 do
				m += 1
			end
			message = string.sub(args, m)
		end
		if message then
			host.SV_ClientPrintf("Kicked by %s: %s\n", who, message)
		else
			host.SV_ClientPrintf("Kicked by %s\n", who)
		end
		host.SV_DropClient(false) -- kicked
	end

	server.host_client = save
end

--[[
===============================================================================

DEBUGGING TOOLS

===============================================================================
]]

--[[
==================
Host_Give_f
==================
]]
-- port: host_cmd.c Host_Give_f L2143-2264 @xonotic-v0.8.6
local function Host_Give_f()
	local prog = PROG()
	local host_client = lazy("server").host_client
	local e = host_client.edict
	local t
	local v
	local gamemode = cmd.gamemode
	local function orItems(bits: number)
		SET_EF(prog, e, "items", s32(bit32.bor(libc.toint(EF(prog, e, "items")), bits)))
	end

	if not host_cmd.allowcheats then
		lazy("host").SV_ClientPrint("No cheats allowed, use sv_cheats 1 and restart level to enable.\n")
		return
	end

	t = cmd.Cmd_Argv(1)
	v = libc.atoi(cmd.Cmd_Argv(2))

	local t0, t1 = at(t, 1), at(t, 2)
	if t0 >= 48 and t0 <= 57 then -- '0' .. '9'
		-- MED 01/04/97 added hipnotic give stuff
		if gamemode == "GAME_HIPNOTIC" or gamemode == "GAME_QUOTH" then
			if t0 == 54 then -- '6'
				if t1 == 97 then -- 'a'
					orItems(HIT_PROXIMITY_GUN)
				else
					orItems(IT_GRENADE_LAUNCHER)
				end
			elseif t0 == 57 then -- '9'
				orItems(HIT_LASER_CANNON)
			elseif t0 == 48 then -- '0'
				orItems(HIT_MJOLNIR)
			elseif t0 >= 50 then -- '2'
				orItems(bit32.lshift(IT_SHOTGUN, t0 - 50))
			end
		else
			if t0 >= 50 then
				orItems(bit32.lshift(IT_SHOTGUN, t0 - 50))
			end
		end
	elseif t0 == 115 then -- 's'
		if gamemode == "GAME_ROGUE" then
			SET_EF(prog, e, "ammo_shells1", v)
		end

		SET_EF(prog, e, "ammo_shells", v)
	elseif t0 == 110 then -- 'n'
		if gamemode == "GAME_ROGUE" then
			SET_EF(prog, e, "ammo_nails1", v)
			if EF(prog, e, "weapon") <= IT_LIGHTNING then
				SET_EF(prog, e, "ammo_nails", v)
			end
		else
			SET_EF(prog, e, "ammo_nails", v)
		end
	elseif t0 == 108 then -- 'l'
		if gamemode == "GAME_ROGUE" then
			SET_EF(prog, e, "ammo_lava_nails", v)
			if EF(prog, e, "weapon") > IT_LIGHTNING then
				SET_EF(prog, e, "ammo_nails", v)
			end
		end
	elseif t0 == 114 then -- 'r'
		if gamemode == "GAME_ROGUE" then
			SET_EF(prog, e, "ammo_rockets1", v)
			if EF(prog, e, "weapon") <= IT_LIGHTNING then
				SET_EF(prog, e, "ammo_rockets", v)
			end
		else
			SET_EF(prog, e, "ammo_rockets", v)
		end
	elseif t0 == 109 then -- 'm'
		if gamemode == "GAME_ROGUE" then
			SET_EF(prog, e, "ammo_multi_rockets", v)
			if EF(prog, e, "weapon") > IT_LIGHTNING then
				SET_EF(prog, e, "ammo_rockets", v)
			end
		end
	elseif t0 == 104 then -- 'h'
		SET_EF(prog, e, "health", v)
	elseif t0 == 99 then -- 'c'
		if gamemode == "GAME_ROGUE" then
			SET_EF(prog, e, "ammo_cells1", v)
			if EF(prog, e, "weapon") <= IT_LIGHTNING then
				SET_EF(prog, e, "ammo_cells", v)
			end
		else
			SET_EF(prog, e, "ammo_cells", v)
		end
	elseif t0 == 112 then -- 'p'
		if gamemode == "GAME_ROGUE" then
			SET_EF(prog, e, "ammo_plasma", v)
			if EF(prog, e, "weapon") > IT_LIGHTNING then
				SET_EF(prog, e, "ammo_cells", v)
			end
		end
	end
end

-- port: host_cmd.c FindViewthing L2266-2279 @xonotic-v0.8.6
local function FindViewthing(prog: any): number?
	for i = 0, prog.num_edicts - 1 do
		local e = i -- PRVM_EDICT_NUM(i)
		if lazy("prvm_edict").PRVM_GetString(prog, EI(prog, e, "classname")) == "viewthing" then
			return e
		end
	end
	console.Con_Print("No viewthing on map\n")
	return nil
end

--[[
==================
Host_Viewmodel_f
==================
]]
-- (host_cmd.c Host_Viewmodel_f L2286-2307: FindViewthing is ported, the Mod_ForName / cl.model_precache part not)
local function Host_Viewmodel_f()
	local prog = PROG()
	if not (lazy("server").sv :: any).active then
		return
	end

	local e = FindViewthing(prog)
	if e then
		notPorted("Host_Viewmodel_f: Mod_ForName / cl.model_precache of the viewthing (host_cmd.c L2298-2305)")
	end
end

-- cl.model_precache[(int)PRVM_serveredictfloat(e, modelindex)] (nil when the client has not loaded it)
local function viewthingmodel(prog: any, e: number): any
	local cl = lazy("client").cl
	local m = cl.model_precache and cl.model_precache[libc.toint(EF(prog, e, "modelindex"))]
	if m == nil then
		notPorted("cl.model_precache of the viewthing (client model of a listen server) in Host_View*_f")
	end
	return m
end

--[[
==================
Host_Viewframe_f
==================
]]
-- port: host_cmd.c Host_Viewframe_f L2314-2335 @xonotic-v0.8.6
local function Host_Viewframe_f()
	local prog = PROG()
	local f
	local m

	if not (lazy("server").sv :: any).active then
		return
	end

	local e = FindViewthing(prog)
	if e then
		m = viewthingmodel(prog, e)
		if m == nil then
			return
		end

		f = libc.atoi(cmd.Cmd_Argv(1))
		if f >= m.numframes then
			f = m.numframes - 1
		end

		SET_EF(prog, e, "frame", f)
	end
end

-- port: host_cmd.c PrintFrameName L2338-2344 @xonotic-v0.8.6
local function PrintFrameName(m: any, frame: number)
	if m.animscenes then
		console.Con_Printf("frame %i: %s\n", frame, m.animscenes[frame + 1].name)
	else
		console.Con_Printf("frame %i\n", frame)
	end
end

--[[
==================
Host_Viewnext_f
==================
]]
-- port: host_cmd.c Host_Viewnext_f L2351-2371 @xonotic-v0.8.6
local function Host_Viewnext_f()
	local prog = PROG()
	local m

	if not (lazy("server").sv :: any).active then
		return
	end

	local e = FindViewthing(prog)
	if e then
		m = viewthingmodel(prog, e)
		if m == nil then
			return
		end

		SET_EF(prog, e, "frame", R(EF(prog, e, "frame") + 1))
		if EF(prog, e, "frame") >= m.numframes then
			SET_EF(prog, e, "frame", m.numframes - 1)
		end

		PrintFrameName(m, libc.toint(EF(prog, e, "frame")))
	end
end

--[[
==================
Host_Viewprev_f
==================
]]
-- port: host_cmd.c Host_Viewprev_f L2378-2398 @xonotic-v0.8.6
local function Host_Viewprev_f()
	local prog = PROG()
	local m

	if not (lazy("server").sv :: any).active then
		return
	end

	local e = FindViewthing(prog)
	if e then
		m = viewthingmodel(prog, e)
		if m == nil then
			return
		end

		SET_EF(prog, e, "frame", R(EF(prog, e, "frame") - 1))
		if EF(prog, e, "frame") < 0 then
			SET_EF(prog, e, "frame", 0)
		end

		PrintFrameName(m, libc.toint(EF(prog, e, "frame")))
	end
end

--[[
===============================================================================

DEMO LOOP CONTROL

===============================================================================
]]

-- COM_CheckParm (common.c) over the command line
local function COM_CheckParm(parm: string): number
	local argv = cmd.com_argv or {}
	for i = 2, #argv do
		if argv[i] == parm then
			return i - 1
		end
	end
	return 0
end

--[[
==================
Host_Startdemos_f
==================
]]
-- (host_cmd.c Host_Startdemos_f L2414-2443: the dedicated / -listen return is ported, the demo loop is not)
local function Host_Startdemos_f()
	local state, client = cls_state()
	if
		state == client.ca_dedicated
		or COM_CheckParm("-listen") ~= 0
		or COM_CheckParm("-benchmark") ~= 0
		or COM_CheckParm("-demo") ~= 0
		or COM_CheckParm("-capturedemo") ~= 0
	then
		return
	end
	notPorted("Host_Startdemos_f demo loop (cls.demos, CL_NextDemo: cl_demo.c)")
end

-- (host_cmd.c Host_Demos_f L2453-2461: the dedicated return is ported, CL_NextDemo is not)
local function Host_Demos_f()
	local state, client = cls_state()
	if state == client.ca_dedicated then
		return
	end
	notPorted("Host_Demos_f demo loop (CL_Disconnect_f, CL_NextDemo: cl_demo.c)")
end

-- (host_cmd.c Host_Stopdemo_f L2470-2476: returns without demo playback; the rest is not ported)
local function Host_Stopdemo_f()
	if not lazy("client").cls.demoplayback then
		return
	end
	notPorted("Host_Stopdemo_f (CL_Disconnect, Host_ShutdownServer)")
end

-- port: host_cmd.c Host_SendCvar_f L2478-2515 @xonotic-v0.8.6
local function Host_SendCvar_f()
	local i
	local c
	local cvarname
	local old
	local svs = host_cmd.svs :: any

	if cmd.Cmd_Argc() ~= 2 then
		return
	end
	cvarname = cmd.Cmd_Argv(1)
	local state, client = cls_state()
	if state == client.ca_connected then
		c = cvar.Cvar_FindVar(cvarname)
		-- LordHavoc: if there is no such cvar or if it is private, send a
		-- reply indicating that it has no value
		if not c or bit32.band(c.flags, cvar.CVAR_PRIVATE) ~= 0 then
			cmd.Cmd_ForwardStringToServer(libc.snprintf(1024, "sentcvar %s", cvarname))
		else
			cmd.Cmd_ForwardStringToServer(libc.snprintf(1024, 'sentcvar %s "%s"', c.name, c.string.str))
		end
		return
	end
	local server = lazy("server")
	if not (server.sv :: any).active then -- || !PRVM_serverfunction(SV_ParseClientCommand))
		return
	end

	old = server.host_client
	if state ~= client.ca_dedicated then
		i = 1
	else
		i = 0
	end
	while i < svs.maxclients do
		if clientactive(i) and svs.clients[i].netconnection then
			server.host_client = svs.clients[i]
			lazy("host").Host_ClientCommands("sendcvar %s\n", cvarname)
		end
		i += 1
	end
	server.host_client = old
end

--[[
=====================
Host_PQRcon_f

ProQuake rcon support
=====================
]]
-- (host_cmd.c Host_PQRcon_f L2551-2599: lhnet sockets, not ported)
local function Host_PQRcon_f()
	notPorted("Host_PQRcon_f (host_cmd.c L2551-2599: ProQuake rcon packet)")
end

--=============================================================================

-- QuakeWorld commands

-- (host_cmd.c Host_Rcon_f L2613-2692: lhnet sockets / HMAC_MDFOUR, not ported)
local function Host_Rcon_f()
	notPorted("Host_Rcon_f (host_cmd.c L2613-2692: rcon packets)")
end

--[[
====================
Host_User_f

user <name or userid>

Dump userdata / masterdata for a user
====================
]]
-- port: host_cmd.c Host_User_f L2703-2727 @xonotic-v0.8.6
local function Host_User_f() -- credit: taken from QuakeWorld
	local uid
	local cl = lazy("client").cl

	if cmd.Cmd_Argc() ~= 2 then
		console.Con_Printf("Usage: user <username / userid>\n")
		return
	end

	uid = libc.atoi(cmd.Cmd_Argv(1))

	for i = 0, cl.maxclients - 1 do
		local s = cl.scores[i]
		if s.name == "" then
			continue
		end
		if s.qw_userid == uid or libc.strcasecmp(s.name, cmd.Cmd_Argv(1)) == 0 then
			lazy("common").InfoString_Print(s.qw_userinfo)
			return
		end
	end
	console.Con_Printf("User not in server.\n")
end

--[[
====================
Host_Users_f

Dump userids for all current players
====================
]]
-- port: host_cmd.c Host_Users_f L2736-2754 @xonotic-v0.8.6
local function Host_Users_f() -- credit: taken from QuakeWorld
	local c
	local cl = lazy("client").cl

	c = 0
	console.Con_Printf("userid frags name\n")
	console.Con_Printf("------ ----- ----\n")
	for i = 0, cl.maxclients - 1 do
		local s = cl.scores[i]
		if s.name ~= "" then
			console.Con_Printf("%6i %4i %s\n", s.qw_userid, s.frags, s.name)
			c += 1
		end
	end

	console.Con_Printf("%i total users\n", c)
end

--[[
==================
Host_FullServerinfo_f

Sent by server when serverinfo changes
==================
]]
-- TODO: shouldn't this be a cvar instead?
-- (cl.qw_serverinfo / cl.qw_teamplay: client.h fields that engine/client.luau's cl does not create yet; set here)
-- port: host_cmd.c Host_FullServerinfo_f L2764-2776 @xonotic-v0.8.6
local function Host_FullServerinfo_f() -- credit: taken from QuakeWorld
	local temp -- char temp[512]
	local cl = lazy("client").cl
	if cmd.Cmd_Argc() ~= 2 then
		console.Con_Printf("usage: fullserverinfo <complete info string>\n")
		return
	end

	cl.qw_serverinfo = strlcpy(cmd.Cmd_Argv(1), MAX_SERVERINFO_STRING)
	temp = lazy("common").InfoString_GetValue(cl.qw_serverinfo, "teamplay", 512) or ""
	cl.qw_teamplay = libc.atoi(temp)
end

--[[
==================
Host_FullInfo_f

Allow clients to change userinfo
==================
Casey was here :)
]]
-- port: host_cmd.c Host_FullInfo_f L2786-2831 @xonotic-v0.8.6
local function Host_FullInfo_f() -- credit: taken from QuakeWorld
	local key -- char key[512]
	local value -- char value[512]
	local s

	if cmd.Cmd_Argc() ~= 2 then
		console.Con_Printf("fullinfo <complete info string>\n")
		return
	end

	local a = cmd.Cmd_Argv(1)
	s = 1
	if at(a, s) == 92 then -- '\\'
		s += 1
	end
	-- strcspn(s, "\\")
	local function strcspn(p: number): number
		local n = 0
		while at(a, p + n) ~= 0 and at(a, p + n) ~= 92 do
			n += 1
		end
		return n
	end
	while at(a, s) ~= 0 do
		local len = strcspn(s)
		if len >= 512 then
			len = 512 - 1
		end
		key = string.sub(a, s, s + len - 1) -- strlcpy(key, s, len + 1)
		s += len
		if at(a, s) == 0 then
			console.Con_Printf("MISSING VALUE\n")
			return
		end
		s += 1 -- Skip over backslash.

		len = strcspn(s)
		if len >= 512 then
			len = 512 - 1
		end
		value = string.sub(a, s, s + len - 1)

		lazy("cl_main").CL_SetInfo(key, value, false, false, false, false)

		s += len
		if at(a, s) == 0 then
			break
		end
		s += 1 -- Skip over backslash.
	end
end

--[[
==================
CL_SetInfo_f

Allow clients to change userinfo
==================
]]
-- port: host_cmd.c Host_SetInfo_f L2840-2853 @xonotic-v0.8.6
local function Host_SetInfo_f() -- credit: taken from QuakeWorld
	if cmd.Cmd_Argc() == 1 then
		lazy("common").InfoString_Print(lazy("client").cls.userinfo)
		return
	end
	if cmd.Cmd_Argc() ~= 3 then
		console.Con_Printf("usage: setinfo [ <key> <value> ]\n")
		return
	end
	lazy("cl_main").CL_SetInfo(cmd.Cmd_Argv(1), cmd.Cmd_Argv(2), true, false, false, false)
end

-- (host_cmd.c Host_Packet_f L2864-2928: lhnet sockets, not ported)
local function Host_Packet_f()
	notPorted("Host_Packet_f (host_cmd.c L2864-2928: raw packet)")
end

--[[
====================
Host_Pings_f

Send back ping and packet loss update for all current players to this player
====================
]]
-- port: host_cmd.c Host_Pings_f L2937-2987 @xonotic-v0.8.6
local function Host_Pings_f()
	local server, common = lazy("server"), lazy("common")
	local sv = server.sv :: any
	local svs = host_cmd.svs :: any
	local host_client = server.host_client
	local ping, packetloss, movementloss
	local temp -- char temp[128]
	local P = common.PROTOCOL

	if not host_client.netconnection then
		return
	end
	local msg = host_client.netconnection.message

	if sv.protocol ~= P.QUAKEWORLD then
		common.MSG_WriteByte(msg, svc_stufftext)
		common.MSG_WriteUnterminatedString(msg, "pingplreport")
	end
	for i = 0, svs.maxclients - 1 do
		local c = svsclient(i)
		packetloss = 0
		movementloss = 0
		if c.netconnection then
			packetloss = netgraphloss(c)
			local mc = c.movement_count or {}
			for j = 0, NETGRAPH_PACKETS - 1 do
				if (mc[j] or 0) < 0 then
					movementloss += 1
				end
			end
		end
		packetloss = idiv(packetloss * 100 + NETGRAPH_PACKETS - 1, NETGRAPH_PACKETS)
		movementloss = idiv(movementloss * 100 + NETGRAPH_PACKETS - 1, NETGRAPH_PACKETS)
		ping = libc.toint(math.floor(R(c.ping * 1000) + 0.5))
		ping = bound(0, ping, 9999)
		if sv.protocol == P.QUAKEWORLD then
			-- send qw_svc_updateping and qw_svc_updatepl messages
			common.MSG_WriteByte(msg, qw_svc_updateping)
			common.MSG_WriteShort(msg, ping)
			common.MSG_WriteByte(msg, qw_svc_updatepl)
			common.MSG_WriteByte(msg, packetloss)
		else
			-- write the string into the packet as multiple unterminated strings to avoid needing a local buffer
			if movementloss ~= 0 then
				temp = libc.snprintf(128, " %d %d,%d", ping, packetloss, movementloss)
			else
				temp = libc.snprintf(128, " %d %d", ping, packetloss)
			end
			common.MSG_WriteUnterminatedString(msg, temp)
		end
	end
	if sv.protocol ~= P.QUAKEWORLD then
		common.MSG_WriteString(msg, "\n")
	end
end

-- strtol(s, &end, 0) (glibc, C locale): value and the 1-based index of the end pointer
local function strtol0(s: string): (number, number)
	local p = 1
	while true do
		local c = at(s, p)
		if c == 32 or (c >= 9 and c <= 13) then
			p += 1
		else
			break
		end
	end
	local neg = false
	if at(s, p) == 45 or at(s, p) == 43 then
		neg = at(s, p) == 45
		p += 1
	end
	local base = 10
	if at(s, p) == 48 and (at(s, p + 1) == 120 or at(s, p + 1) == 88) and isxdigit(at(s, p + 2)) then
		base = 16
		p += 2
	elseif at(s, p) == 48 then
		base = 8
	end
	local v, any_ = 0, false
	while true do
		local c = at(s, p)
		local d
		if c >= 48 and c <= 57 then
			d = c - 48
		elseif c >= 97 and c <= 122 then
			d = c - 87
		elseif c >= 65 and c <= 90 then
			d = c - 55
		else
			break
		end
		if d >= base then
			break
		end
		v = v * base + d
		any_ = true
		p += 1
	end
	if not any_ then
		return 0, 1
	end
	return if neg then -v else v, p
end

-- port: host_cmd.c Host_PingPLReport_f L2989-3005 @xonotic-v0.8.6
local function Host_PingPLReport_f()
	local errbyte
	local cl = lazy("client").cl
	local l = cmd.Cmd_Argc()
	if l > cl.maxclients then
		l = cl.maxclients
	end
	for i = 0, l - 1 do
		local s = cl.scores[i]
		s.qw_ping = libc.atoi(cmd.Cmd_Argv(1 + i * 2))
		local a = cmd.Cmd_Argv(1 + i * 2 + 1)
		s.qw_packetloss, errbyte = strtol0(a)
		if at(a, errbyte) == 44 then -- ','
			s.qw_movementloss = libc.atoi(string.sub(a, errbyte + 1))
		else
			s.qw_movementloss = 0
		end
	end
end

--=============================================================================

--[[
	The console commands of host_cmd.c (Host_InitCommands L3014-3105; name -> function): engine/host.luau registers
	every command of engine/_port/sv_init_defs.luau with the function found here (else a NOT YET PORTED stub).
	Commands with a client function too are given it by Host_InitClientCommands.
]]
host_cmd.PORTED = {
	status = Host_Status_f,
	quit = Host_Quit_f,
	map = Host_Map_f,
	restart = Host_Restart_f,
	changelevel = Host_Changelevel_f,
	connect = Host_Connect_f,
	reconnect = Host_Reconnect_f,
	version = Host_Version_f,
	say = Host_Say_f,
	say_team = Host_Say_Team_f,
	tell = Host_Tell_f,
	pause = Host_Pause_f,
	kick = Host_Kick_f,
	ping = Host_Ping_f,
	load = Host_Loadgame_f,
	save = Host_Savegame_f,
	startdemos = Host_Startdemos_f,
	demos = Host_Demos_f,
	stopdemo = Host_Stopdemo_f,
	viewmodel = Host_Viewmodel_f,
	viewframe = Host_Viewframe_f,
	viewnext = Host_Viewnext_f,
	viewprev = Host_Viewprev_f,
	name = Host_Name_f,
	color = Host_Color_f,
	rate = Host_Rate_f,
	rate_burstsize = Host_Rate_BurstSize_f,
	pmodel = Host_PModel_f,
	playermodel = Host_Playermodel_f,
	playerskin = Host_Playerskin_f,
	maxplayers = MaxPlayers_f,
	sendcvar = Host_SendCvar_f,
	rcon = Host_Rcon_f,
	srcon = Host_Rcon_f,
	pqrcon = Host_PQRcon_f,
	user = Host_User_f,
	users = Host_Users_f,
	fullserverinfo = Host_FullServerinfo_f,
	fullinfo = Host_FullInfo_f,
	setinfo = Host_SetInfo_f,
	packet = Host_Packet_f,
	topcolor = Host_TopColor_f,
	bottomcolor = Host_BottomColor_f,
	pingplreport = Host_PingPLReport_f,
	-- PRVM_Init's GameCommand commands (prvm_edict.c L2912-2914), registered from the same table
	sv_cmd = lazy("prvm_edict").PRVM_GameCommand_Server_f,
	cl_cmd = lazy("prvm_edict").PRVM_GameCommand_Client_f,
	menu_cmd = lazy("prvm_edict").PRVM_GameCommand_Menu_f,
} :: { [string]: () -> () }

-- the client functions of client commands (name -> function; run with server.host_client set): the
-- Cmd_AddCommand_WithClientCommand entries whose console function is NULL (the others use PORTED's function)
host_cmd.CLIENTCOMMANDS = {
	god = Host_God_f,
	notarget = Host_Notarget_f,
	fly = Host_Fly_f,
	noclip = Host_Noclip_f,
	give = Host_Give_f,
	kill = Host_Kill_f,
	prespawn = Host_PreSpawn_f,
	spawn = Host_Spawn_f,
	begin = Host_Begin_f,
	pings = Host_Pings_f,
} :: { [string]: () -> () }

--[[
	The Cmd_AddCommand_WithClientCommand registrations of Host_InitCommands (host_cmd.c L3018-3090) and
	SV_InitOperatorCommands (sv_main.c L451-452): { name, console function is NULL }. engine/host.luau registers
	every command of engine/_port/sv_init_defs.luau as a console command (the table does not record the client
	function), so Host_InitClientCommands gives these their client function (CLIENTCOMMANDS, else PORTED, else a
	stub that logs NOT YET PORTED) and clears the console function where C passes NULL. Call it once after
	the command registration of host.Host_Init_Dedicated (before Cmd_SaveInitState); it is idempotent.
]]
host_cmd.WITHCLIENTCOMMAND = {
	{ "status", false },
	{ "god", true },
	{ "notarget", true },
	{ "fly", true },
	{ "noclip", true },
	{ "give", true },
	{ "say", false },
	{ "say_team", false },
	{ "tell", false },
	{ "kill", true },
	{ "pause", false },
	{ "ping", false },
	{ "name", false },
	{ "color", false },
	{ "rate", false },
	{ "rate_burstsize", false },
	{ "pmodel", false },
	{ "playermodel", false },
	{ "playerskin", false },
	{ "prespawn", true },
	{ "spawn", true },
	{ "begin", true },
	{ "pings", true },
	{ "sv_startdownload", true },
	{ "download", true },
} :: { { any } }

function host_cmd.Host_InitClientCommands()
	-- Host_InitCommands (host_cmd.c L3016): the default userinfo of the client (cls is the zeroed memory until here)
	local cls = lazy("client").cls
	if cls.userinfo == "" then
		cls.userinfo = libc.snprintf(
			MAX_USERINFO_STRING,
			"\\name\\player\\team\\none\\topcolor\\0\\bottomcolor\\0\\rate\\10000\\msg\\1\\noaim\\1\\*ver\\dp"
		)
	end
	local byname: { [string]: any } = {}
	for _, c in cmd.commands() do
		byname[c.name] = c
	end
	for _, d in host_cmd.WITHCLIENTCOMMAND do
		local name, noconsole = d[1] :: string, d[2] :: boolean
		local c = byname[name]
		if c then
			if noconsole then
				c.consolefunction = nil
			end
			c.clientfunction = host_cmd.CLIENTCOMMANDS[name]
				or host_cmd.PORTED[name]
				or function()
					notPorted("client command " .. name)
				end
		end
	end
end

return host_cmd
