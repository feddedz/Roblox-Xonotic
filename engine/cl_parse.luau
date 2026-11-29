--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces cl_parse.c; GPLv2 or later, see engine/cvar.luau)
]]
--[[
	Port of cl_parse.c @xonotic-v0.8.6: parse a message received from the server (netconn.cl_message, the C
	global sizebuf_t cl_message), in the C file's order.
	Ported: svc_strings, the cvars (CL_Parse_Init registers them into host.cv), CL_ParseStartSoundPacket,
	CL_KeepaliveMessage, CL_SetupWorldModel, CL_UpdateItemsAndWeapon, CL_BeginDownloads, CL_BeginDownloads_f,
	CL_StopDownload, CL_ParseDownload, CL_DownloadBegin_f, CL_StopDownload_f, CL_DownloadFinished_f,
	CL_SendPlayerInfo, CL_SignonReply, CL_ParseServerInfo (NQ / DarkPlaces branch), CL_ValidateState,
	CL_MoveLerpEntityStates, CL_ParseBaseline, CL_ParseClientdata, CL_ParseStatic, CL_ParseStaticSound,
	CL_ParseEffect, CL_ParseEffect2, CL_NewBeam, CL_ParseBeam, CL_ParseTempEntity (NQ / DarkPlaces branch),
	CL_ParseTrailParticles, CL_ParsePointParticles, CL_ParsePointParticles1, CL_ExaminePrintString,
	CL_NetworkTimeReceived, CL_ParseServerMessage (the NQ / DarkPlaces dispatcher: every svc_*), CL_Parse_DumpPacket,
	CL_Parse_ErrorCleanUp, CL_Parse_Init, CL_Parse_Shutdown.
	Also here, because cl_parse.c is their only caller so far: cl_collision.c CL_GetModelByIndex, fs.c
	FS_StripExtension, the message reads of view.c V_ParseDamage and cl_particles.c CL_ParseParticleEffect (their
	effect goes to the hooks), cl_screen.c SHOWLMP_decodehide / SHOWLMP_decodeshow (cl.showlmps state), and the
	`cl.csqc_loaded == false` branches of csprogs.c CSQC_AddPrintText, CL_VM_Parse_CenterPrint,
	CL_VM_Parse_StuffCmd, CL_VM_Parse_TempEntity, CL_VM_Event_Sound, CL_VM_UpdateIntermissionState,
	CSQC_UpdateNetworkTimes and CSQC_ReadEntities (the CSQC VM is not ported: cl.csqc_loaded stays false).
	Subsystems that are not ported get the parsed values through cl_parse.hooks.<C function name> (nil = log
	`NOT YET PORTED: <name>` once); the message is always read exactly as the C reads it:
	  sound (snd_main.c): S_StartSound_StartPosition_Flags(ent, channel, sfx, pos, fvol, attenuation, startpos,
	    flags, fspeed), S_StartSound(entnum, entchannel, sfx, origin, fvol, attenuation), S_StopSound(entnum,
	    entchannel), S_StaticSound(sfx, origin, fvol, attenuation), S_PrecacheSound(name, complain, levelsound) ->
	    sfx, S_IsSoundPrecached(sfx) -> boolean, S_ClearUsed(), S_PurgeUnused(), S_StopAllSounds(),
	    S_PauseGameSounds(toggle);
	  particles / effects (cl_particles.c, cl_main.c, palette.c): CL_ParticleEffect(effectnameindex, pcount,
	    originmins, originmaxs, velocitymins, velocitymaxs, ent, palettecolor), CL_ParticleTrail(effectnameindex,
	    pcount, originmins, originmaxs, velocitymins, velocitymaxs, ent, palettecolor, spawndlight,
	    spawnparticles, tintmins, tintmaxs, fade), CL_ParticleCube(mins, maxs, dir, count, colorbase, gravity,
	    randomvel), CL_ParticleRain(mins, maxs, dir, count, colorbase, type), CL_ParticleExplosion(org),
	    CL_ParticleExplosion2(org, colorStart, colorLength), CL_FindNonSolidLocation(in, out, radius) (nil: out
	    keeps in), CL_AllocLightFlash(ent, matrix, radius, red, green, blue, decay, lifetime, cubemapnum, style,
	    shadowenable, corona, coronasizescale, ambientscale, diffusescale, specularscale, flags),
	    CL_Effect(org, modelindex, startframe, framecount, framerate), palette_rgb(index) -> { r, g, b };
	  view / screen / render (view.c, cl_screen.c, r_sky.c ...): V_ParseDamage(armor, blood, from),
	    SCR_CenterPrint(msg), SCR_BeginLoadingPlaque(startup), SCR_PushLoadingScreen(redraw, msg, prog),
	    SCR_PopLoadingScreen(redraw), R_SetSkyBox(name), R_Modules_NewMap(), CL_VideoStop(), Con_ClearNotify(),
	    CDAudio_Play(track, looping) / CDAudio_Pause() / CDAudio_Resume();
	  others: CL_VM_Init() (csprogs.c), CL_Locs_Reload_f(), MR_NewMap() (menu), World_Start(world) /
	    World_Physics_Frame(world, frametime, gravity) (world.c ODE), Collision_Cache_Reset(flag),
	    CL_IPLog_Add(address, name, checkexisting, addtofile), CL_NextDemo(), CL_WriteDemoMessage(msg),
	    Curl_Have_forthismap() -> boolean (nil: false), Curl_Register_predownload(), Sys_AllowProfiling(on).
	Entity frames: svc_entities calls engine/protocol.luau's EntityFrame5_CL_ReadFrame (EntityFrame_CL_ReadFrame /
	EntityFrame4_CL_ReadFrame for DP1-3 / DP4), the fast update bit calls protocol.EntityFrameQuake_ReadEntity,
	resolved on first use and nil-checked: without the reader the entity data cannot be skipped, the parse of the
	message ends there (as a Host_Error longjmp would leave it) and `NOT YET PORTED: protocol.<name>` is logged once.
	This module sets protocol.clhooks (CL_ExpandEntities, CL_MoveLerpEntityStates, CL_NewFrameReceived,
	CL_GetModelByIndex). svc_csqcentities: C's CSQC_ReadEntities with cl.csqc_loaded false is
	Host_Error("CSQC_ReadEntities: CSQC is not loaded"): the parse of the message ends there (the longjmp); the
	disconnect of Host_Error is not done because the cause is the unported CSQC VM (CL_VM_Init would have loaded
	csprogs.dat or disconnected), and `NOT YET PORTED: CSQC_ReadEntities` is logged once. The same holds for an
	svc_temp_entity type CL_ParseTempEntity does not know (the game's temp entities, read by CSQC_Parse_TempEntity
	when the VM is loaded): C's Host_Error("CL_ParseTempEntity: bad type") ends the parse of the message.
	Host_Error raises a Luau error "Host_Error: <text>" (the C error path).
	NOT PORTED: the QuakeWorld protocol (QW_CL_* , the QW branches of CL_ParseServerMessage / CL_ParseServerInfo /
	CL_ParseTempEntity / CL_ParseStartSoundPacket: logged NOT YET PORTED, the message parse ends),
	CL_ParseEntityLump (fog / sky: the renderer), CL_IPLog_Load / CL_IPLog_List_f, the cl_autodemo recording.
]]
local client = require("./client")
local cmd = require("./cmd")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local fs = require("./fs")
local libc = require("./_port/libc")
local matrixlib = require("./matrixlib")
local model_shared = require("./model_shared")
local netconn = require("./netconn")
local prvm_cmds = require("./prvm_cmds")
local prvm_edict = require("./prvm_edict")
local server = require("./server")
local world = require("./world")
local R = require("./_port/f32").round

local cl_parse = {}

local P = common.PROTOCOL
local band, bor, rshift, lshift = bit32.band, bit32.bor, bit32.rshift, bit32.lshift
local MSG_ReadByte, MSG_ReadChar, MSG_ReadShort, MSG_ReadLong =
	common.MSG_ReadByte, common.MSG_ReadChar, common.MSG_ReadShort, common.MSG_ReadLong
local MSG_ReadFloat, MSG_ReadString = common.MSG_ReadFloat, common.MSG_ReadString
local MSG_ReadCoord, MSG_ReadAngle, MSG_ReadVector = common.MSG_ReadCoord, common.MSG_ReadAngle, common.MSG_ReadVector
local Con_Printf, Con_DPrintf, Con_Print, Con_DPrint =
	console.Con_Printf, console.Con_DPrintf, console.Con_Print, console.Con_DPrint

-- quakedef.h / protocol.h / client.h
local MAX_INPUTLINE = 16384 -- quakedef.h L128 (cl_readstring)
local MAX_EDICTS = 32768
local MAX_MODELS = 8192
local MAX_SOUNDS = 4096
local MAX_QPATH = 128
local MAX_STYLESTRING = 64
local MAX_SCOREBOARD = 255
local MAX_SCOREBOARDNAME = 128
local MAX_CL_STATS = 256
local NET_MAXMESSAGE = 65536
local SIGNONS = client.SIGNONS
local STAT_HEALTH, STAT_WEAPON, STAT_AMMO, STAT_ARMOR, STAT_WEAPONFRAME = 0, 2, 3, 4, 5
local STAT_SHELLS, STAT_NAILS, STAT_ROCKETS, STAT_CELLS, STAT_ACTIVEWEAPON = 6, 7, 8, 9, 10
local STAT_SECRETS, STAT_MONSTERS, STAT_ITEMS, STAT_VIEWHEIGHT, STAT_VIEWZOOM = 13, 14, 15, 16, 21
local DEFAULT_VIEWHEIGHT = 22 -- protocol.h L172
local DEFAULT_SOUND_PACKET_VOLUME, DEFAULT_SOUND_PACKET_ATTENUATION = 255, 1.0 -- sound.h L31-32
local CHANNELFLAG_NONE = 0
local SND_VOLUME, SND_ATTENUATION, SND_LARGEENTITY, SND_LARGESOUND, SND_SPEEDUSHORT4000 = 1, 2, 8, 16, 32
local SU_VIEWHEIGHT, SU_IDEALPITCH, SU_PUNCH1, SU_VELOCITY1 = 1, 2, 4, 32
local SU_ITEMS, SU_ONGROUND, SU_INWATER, SU_WEAPONFRAME, SU_ARMOR, SU_WEAPON = 512, 1024, 2048, 4096, 8192, 16384
local SU_EXTEND1, SU_PUNCHVEC1, SU_VIEWZOOM, SU_EXTEND2 = 32768, 65536, 524288, 8388608
local RENDER_COLORMAPPED, RENDER_STEP = 32, 1
local EF_MUZZLEFLASH, EF_RESTARTANIM_BIT, EF_TELEPORT_BIT = 2, 1048576, 2097152
local PFLAGS_FULLDYNAMIC = 128
local LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE = 1, 2
local GAME_COOP = 0 -- protocol.h
local clc_nop, clc_stringcmd = 1, 4
local RIC_GUNSHOT, RIC_GUNSHOTQUAD = 1, 2

-- svc_* (protocol.h)
local svc_nop, svc_disconnect, svc_updatestat, svc_version, svc_setview = 1, 2, 3, 4, 5
local svc_sound, svc_time, svc_print, svc_stufftext, svc_setangle = 6, 7, 8, 9, 10
local svc_serverinfo, svc_lightstyle, svc_updatename, svc_updatefrags, svc_clientdata = 11, 12, 13, 14, 15
local svc_stopsound, svc_updatecolors, svc_particle, svc_damage, svc_spawnstatic = 16, 17, 18, 19, 20
local svc_spawnbaseline, svc_temp_entity, svc_setpause, svc_signonnum, svc_centerprint = 22, 23, 24, 25, 26
local svc_killedmonster, svc_foundsecret, svc_spawnstaticsound, svc_intermission, svc_finale = 27, 28, 29, 30, 31
local svc_cdtrack, svc_sellscreen, svc_cutscene, svc_showlmp, svc_hidelmp, svc_skybox = 32, 33, 34, 35, 36, 37
local svc_downloaddata, svc_updatestatubyte, svc_effect, svc_effect2, svc_precache = 50, 51, 52, 53, 54
local svc_spawnbaseline2, svc_spawnstatic2, svc_entities, svc_csqcentities, svc_spawnstaticsound2 = 55, 56, 57, 58, 59
local svc_trailparticles, svc_pointparticles, svc_pointparticles1 = 60, 61, 62

-- effectnameindex_t (client.h L1701-1740)
local EFFECT_TE_GUNSHOT, EFFECT_TE_GUNSHOTQUAD, EFFECT_TE_SPIKE, EFFECT_TE_SPIKEQUAD = 1, 2, 3, 4
local EFFECT_TE_SUPERSPIKE, EFFECT_TE_SUPERSPIKEQUAD, EFFECT_TE_WIZSPIKE, EFFECT_TE_KNIGHTSPIKE = 5, 6, 7, 8
local EFFECT_TE_EXPLOSION, EFFECT_TE_EXPLOSIONQUAD, EFFECT_TE_TAREXPLOSION, EFFECT_TE_TELEPORT = 9, 10, 11, 12
local EFFECT_TE_LAVASPLASH, EFFECT_TE_SMALLFLASH, EFFECT_TE_FLAMEJET = 13, 14, 15
local EFFECT_TE_BLOOD, EFFECT_TE_SPARK, EFFECT_TE_PLASMABURN, EFFECT_TE_TEI_G3 = 17, 18, 19, 20
local EFFECT_TE_TEI_SMOKE, EFFECT_TE_TEI_BIGEXPLOSION, EFFECT_TE_TEI_PLASMAHIT = 21, 22, 23
local EFFECT_SVC_PARTICLE = 35
-- TE_* (protocol.h)
local TE_SPIKE, TE_SUPERSPIKE, TE_GUNSHOT, TE_EXPLOSION, TE_TAREXPLOSION = 0, 1, 2, 3, 4
local TE_LIGHTNING1, TE_LIGHTNING2, TE_WIZSPIKE, TE_KNIGHTSPIKE, TE_LIGHTNING3 = 5, 6, 7, 8, 9
local TE_LAVASPLASH, TE_TELEPORT, TE_EXPLOSION2, TE_BEAM, TE_EXPLOSION3, TE_LIGHTNING4NEH = 10, 11, 12, 13, 16, 17
local TE_BLOOD, TE_SPARK, TE_BLOODSHOWER, TE_EXPLOSIONRGB, TE_PARTICLECUBE = 50, 51, 52, 53, 54
local TE_PARTICLERAIN, TE_PARTICLESNOW, TE_GUNSHOTQUAD, TE_SPIKEQUAD, TE_SUPERSPIKEQUAD = 55, 56, 57, 58, 59
local TE_EXPLOSIONQUAD, TE_SMALLFLASH, TE_CUSTOMFLASH, TE_FLAMEJET, TE_PLASMABURN = 70, 72, 73, 74, 75
local TE_TEI_G3, TE_TEI_SMOKE, TE_TEI_BIGEXPLOSION, TE_TEI_PLASMAHIT = 76, 77, 78, 79

local vec3_origin = { 0, 0, 0 }

-- selene: allow(mixed_table)
-- cl_parse.c svc_strings L35-107 (the 128-entry table; entries 63-127 are NULL)
cl_parse.svc_strings = {
	[0] = "svc_bad",
	"svc_nop",
	"svc_disconnect",
	"svc_updatestat",
	"svc_version", -- [int] server version
	"svc_setview", -- [short] entity number
	"svc_sound", -- <see code>
	"svc_time", -- [float] server time
	"svc_print", -- [string] null terminated string
	"svc_stufftext", -- [string] stuffed into client's console buffer
	"svc_setangle", -- [vec3] set the view angle to this absolute value
	"svc_serverinfo", -- [int] version
	"svc_lightstyle", -- [byte] [string]
	"svc_updatename", -- [byte] [string]
	"svc_updatefrags", -- [byte] [short]
	"svc_clientdata", -- <shortbits + data>
	"svc_stopsound", -- <see code>
	"svc_updatecolors", -- [byte] [byte]
	"svc_particle", -- [vec3] <variable>
	"svc_damage", -- [byte] impact [byte] blood [vec3] from
	"svc_spawnstatic",
	"OBSOLETE svc_spawnbinary",
	"svc_spawnbaseline",
	"svc_temp_entity", -- <variable>
	"svc_setpause",
	"svc_signonnum",
	"svc_centerprint",
	"svc_killedmonster",
	"svc_foundsecret",
	"svc_spawnstaticsound",
	"svc_intermission",
	"svc_finale", -- [string] music [string] text
	"svc_cdtrack", -- [byte] track [byte] looptrack
	"svc_sellscreen",
	"svc_cutscene",
	"svc_showlmp", -- [string] iconlabel [string] lmpfile [short] x [short] y
	"svc_hidelmp", -- [string] iconlabel
	"svc_skybox", -- [string] skyname
	"", -- 38
	"", -- 39
	"", -- 40
	"", -- 41
	"", -- 42
	"", -- 43
	"", -- 44
	"", -- 45
	"", -- 46
	"", -- 47
	"", -- 48
	"", -- 49
	"svc_downloaddata", -- 50 [int] start [short] size [variable length] data
	"svc_updatestatubyte", -- 51 [byte] stat [byte] value
	"svc_effect", -- 52 [vector] org [byte] modelindex [byte] startframe [byte] framecount [byte] framerate
	"svc_effect2", -- 53 [vector] org [short] modelindex [short] startframe [byte] framecount [byte] framerate
	"svc_sound2", -- 54 short soundindex instead of byte
	"svc_spawnbaseline2", -- 55 short modelindex instead of byte
	"svc_spawnstatic2", -- 56 short modelindex instead of byte
	"svc_entities", -- 57 [int] deltaframe [int] thisframe [float vector] eye [variable length] entitydata
	"svc_csqcentities", -- 58 [short] entnum [variable length] entitydata ... [short] 0x0000
	"svc_spawnstaticsound2", -- 59 [coord3] [short] samp [byte] vol [byte] aten
	"svc_trailparticles", -- 60 [short] entnum [short] effectnum [vector] start [vector] end
	"svc_pointparticles", -- 61 [short] effectnum [vector] start [vector] velocity [short] count
	"svc_pointparticles1", -- 62 [short] effectnum [vector] start, same as svc_pointparticles except velocity is zero and count is 1
} :: { [number]: string }
local svc_strings = cl_parse.svc_strings

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- the subsystems that are not ported (see the header): nil = NOT YET PORTED
cl_parse.hooks = {} :: { [string]: any }
local function hook(name: string, where: string, ...: any): any
	local f = cl_parse.hooks[name]
	if f then
		return f(...)
	end
	notPorted(name .. " (" .. where .. ")")
	return nil
end

local function Host_Error(fmt: string, ...: any)
	error("Host_Error: " .. libc.snprintf(MAX_INPUTLINE, fmt, ...), 0)
end

-- modules that require this one (or each other), resolved on first use
local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end
local function CV(var: string): any
	local c = lazy("host").cv[var]
	if not c then
		error("cl_parse: cvar " .. var .. " is not registered (run cl_main.CL_Init)", 0)
	end
	return c
end
-- a cvar of a C file that may not be registered here (its static default otherwise)
local function CVopt(name: string, default: number): any
	local c = cvar.Cvar_FindVar(name)
	if c then
		return c
	end
	return { integer = default, value = default, string = { str = tostring(default) } }
end

local function cl_message(): any
	return netconn.cl_message
end

-- strlcpy into a char[size]
local function strlcpy(s: string, size: number): string
	return string.sub(s, 1, size - 1)
end

-- the protocol.c reader `name` (engine/protocol.luau, another port in progress): nil when not there yet
local protocolmod: any = nil
local function protocolfn(name: string): any
	if not protocolmod then
		protocolmod = lazy("protocol")
	end
	return protocolmod[name]
end

-- cvar_t of cl_parse.c (L169-193): { C variable, flags, name, default, description }
local CVAR_SAVE, CVAR_READONLY = cvar.CVAR_SAVE, cvar.CVAR_READONLY
cl_parse.CVARS = {
	{ "cl_worldmessage", CVAR_READONLY, "cl_worldmessage", "", "title of current level" },
	{ "cl_worldname", CVAR_READONLY, "cl_worldname", "", "name of current worldmodel" },
	{
		"cl_worldnamenoextension",
		CVAR_READONLY,
		"cl_worldnamenoextension",
		"",
		"name of current worldmodel without extension",
	},
	{
		"cl_worldbasename",
		CVAR_READONLY,
		"cl_worldbasename",
		"",
		"name of current worldmodel without maps/ prefix or extension",
	},
	{
		"developer_networkentities",
		0,
		"developer_networkentities",
		"0",
		"prints received entities, value is 0-10 (higher for more info, 10 being the most verbose)",
	},
	{
		"cl_gameplayfix_soundsmovewithentities",
		0,
		"cl_gameplayfix_soundsmovewithentities",
		"1",
		"causes sounds made by lifts, players, projectiles, and any other entities, to move with the entity, so for example a rocket noise follows the rocket rather than staying at the starting position",
	},
	{
		"cl_sound_wizardhit",
		0,
		"cl_sound_wizardhit",
		"wizard/hit.wav",
		"sound to play during TE_WIZSPIKE (empty cvar disables sound)",
	},
	{
		"cl_sound_hknighthit",
		0,
		"cl_sound_hknighthit",
		"hknight/hit.wav",
		"sound to play during TE_KNIGHTSPIKE (empty cvar disables sound)",
	},
	{
		"cl_sound_tink1",
		0,
		"cl_sound_tink1",
		"weapons/tink1.wav",
		"sound to play with 80% chance during TE_SPIKE/TE_SUPERSPIKE (empty cvar disables sound)",
	},
	{
		"cl_sound_ric1",
		0,
		"cl_sound_ric1",
		"weapons/ric1.wav",
		"sound to play with 5% chance during TE_SPIKE/TE_SUPERSPIKE (empty cvar disables sound)",
	},
	{
		"cl_sound_ric2",
		0,
		"cl_sound_ric2",
		"weapons/ric2.wav",
		"sound to play with 5% chance during TE_SPIKE/TE_SUPERSPIKE (empty cvar disables sound)",
	},
	{
		"cl_sound_ric3",
		0,
		"cl_sound_ric3",
		"weapons/ric3.wav",
		"sound to play with 10% chance during TE_SPIKE/TE_SUPERSPIKE (empty cvar disables sound)",
	},
	{
		"cl_readpicture_force",
		0,
		"cl_readpicture_force",
		"0",
		"when enabled, the low quality pictures read by ReadPicture() are preferred over the high quality pictures on the file system",
	},
	{
		"cl_sound_ric_gunshot",
		0,
		"cl_sound_ric_gunshot",
		"0",
		"specifies if and when the related cl_sound_ric and cl_sound_tink sounds apply to TE_GUNSHOT/TE_GUNSHOTQUAD, 0 = no sound, 1 = TE_GUNSHOT, 2 = TE_GUNSHOTQUAD, 3 = TE_GUNSHOT and TE_GUNSHOTQUAD",
	},
	{
		"cl_sound_r_exp3",
		0,
		"cl_sound_r_exp3",
		"weapons/r_exp3.wav",
		"sound to play during TE_EXPLOSION and related effects (empty cvar disables sound)",
	},
	{
		"cl_serverextension_download",
		0,
		"cl_serverextension_download",
		"0",
		"indicates whether the server supports the download command",
	},
	{
		"cl_joinbeforedownloadsfinish",
		CVAR_SAVE,
		"cl_joinbeforedownloadsfinish",
		"1",
		"if non-zero the game will begin after the map is loaded before other downloads finish",
	},
	{
		"cl_nettimesyncfactor",
		CVAR_SAVE,
		"cl_nettimesyncfactor",
		"0",
		"rate at which client time adapts to match server time, 1 = instantly, 0.125 = slowly, 0 = not at all (bounding still applies)",
	},
	{
		"cl_nettimesyncboundmode",
		CVAR_SAVE,
		"cl_nettimesyncboundmode",
		"6",
		"method of restricting client time to valid values, 0 = no correction, 1 = tight bounding (jerky with packet loss), 2 = loose bounding (corrects it if out of bounds), 3 = leniant bounding (ignores temporary errors due to varying framerate), 4 = slow adjustment method from Quake3, 5 = slighttly nicer version of Quake3 method, 6 = bounding + Quake3",
	},
	{
		"cl_nettimesyncboundtolerance",
		CVAR_SAVE,
		"cl_nettimesyncboundtolerance",
		"0.25",
		"how much error is tolerated by bounding check, as a fraction of frametime, 0.25 = up to 25% margin of error tolerated, 1 = use only new time, 0 = use only old time (same effect as setting cl_nettimesyncfactor to 1)",
	},
	{
		"cl_iplog_name",
		CVAR_SAVE,
		"cl_iplog_name",
		"darkplaces_iplog.txt",
		"name of iplog file containing player addresses for iplog_list command and automatic ip logging when parsing status command",
	},
} :: { { any } }
local function reg(var: string)
	for _, d in cl_parse.CVARS do
		if d[1] == var then
			lazy("cl_main").RegisterCvar(d)
			return
		end
	end
	error("cl_parse: no cvar_t " .. var, 0)
end

-- port: cl_collision.c CL_GetModelByIndex L86-102 @xonotic-v0.8.6
function cl_parse.CL_GetModelByIndex(modelindex: number): any
	local cl = client.cl
	if modelindex == 0 then
		return nil
	end
	if modelindex < 0 then
		modelindex = -(modelindex + 1)
		if modelindex < MAX_MODELS then
			return (cl.csqc_model_precache or {})[modelindex]
		end
	else
		if modelindex < MAX_MODELS then
			return cl.model_precache[modelindex]
		end
	end
	return nil
end
local CL_GetModelByIndex = cl_parse.CL_GetModelByIndex

-- port: fs.c FS_StripExtension L3421-3443 @xonotic-v0.8.6 (returns out)
local function FS_StripExtension(input: string, size_out: number): string
	local last: number? = nil
	local n = 0
	if size_out == 0 then
		return ""
	end
	local i = 1
	while i <= #input and size_out > 1 do
		local c = string.byte(input, i)
		if c == 0 then
			break
		end
		if c == 46 then -- '.'
			last = n
		elseif c == 47 or c == 92 or c == 58 then -- '/' '\\' ':'
			last = nil
		end
		n += 1
		i += 1
		size_out -= 1
	end
	return string.sub(input, 1, if last then last else n)
end

-- the cl.csqc_loaded == false branches of the csprogs.c entry points (the CSQC VM is not ported)
local function CSQC_AddPrintText(msg: string)
	if not client.cl.csqc_loaded then
		Con_Print(msg)
		return
	end
	hook("CSQC_AddPrintText", "csprogs.c", msg)
end
local function CL_VM_Parse_CenterPrint(msg: string)
	if not client.cl.csqc_loaded then
		hook("SCR_CenterPrint", "cl_screen.c", msg)
		return
	end
	hook("CL_VM_Parse_CenterPrint", "csprogs.c", msg)
end
-- port: csprogs.c CL_VM_Parse_StuffCmd L550-629 @xonotic-v0.8.6 (the !cl.csqc_loaded paths)
local function CL_VM_Parse_StuffCmd(msg: string)
	if string.sub(msg, 1, 4) == "csqc" then
		-- if this is setting a csqc variable, deprotect csqc_progcrc
		-- temporarily so that it can be set by the cvar command,
		-- and then reprotect it afterwards
		local csqc_progcrc, csqc_progsize = CV("csqc_progcrc"), CV("csqc_progsize")
		local crcflags = csqc_progcrc.flags
		local sizeflags = csqc_progcrc.flags -- engine quirk kept: csqc_progcrc's flags, not csqc_progsize's
		csqc_progcrc.flags = band(csqc_progcrc.flags, bit32.bnot(CVAR_READONLY))
		csqc_progsize.flags = band(csqc_progsize.flags, bit32.bnot(CVAR_READONLY))
		cmd.Cmd_ExecuteString(msg, cmd.src_command, true)
		csqc_progcrc.flags = crcflags
		csqc_progsize.flags = sizeflags
		return
	end

	if client.cls.demoplayback then
		if string.sub(msg, 1, 55) == "curl --clear_autodownload\ncurl --pak --forthismap --as " then
			notPorted("CL_VM_Parse_StuffCmd demo map download hack (csprogs.c L572-609)")
			return
		end
	end

	if not client.cl.csqc_loaded then
		cmd.Cbuf_AddText(msg)
		return
	end
	hook("CL_VM_Parse_StuffCmd", "csprogs.c", msg)
end
local function CL_VM_Parse_TempEntity(): boolean
	if not client.cl.csqc_loaded then
		return false
	end
	return hook("CL_VM_Parse_TempEntity", "csprogs.c") == true
end
local function CL_VM_Event_Sound(...: any): boolean
	if client.cl.csqc_loaded then
		return hook("CL_VM_Event_Sound", "csprogs.c", ...) == true
	end
	return false
end
local function CL_VM_UpdateIntermissionState(intermission: number)
	if client.cl.csqc_loaded then
		hook("CL_VM_UpdateIntermissionState", "csprogs.c", intermission)
	end
end
local function CSQC_UpdateNetworkTimes(newtime: number, oldtime: number)
	if not client.cl.csqc_loaded then
		return
	end
	hook("CSQC_UpdateNetworkTimes", "csprogs.c", newtime, oldtime)
end

--[[
==================
CL_ParseStartSoundPacket
==================
]]
-- port: cl_parse.c CL_ParseStartSoundPacket L206-296 @xonotic-v0.8.6
local function CL_ParseStartSoundPacket(largesoundindex: boolean)
	local cls, cl = client.cls, client.cl
	local m = cl_message()
	local pos = { 0, 0, 0 }
	local channel, ent
	local sound_num
	local nvolume
	local field_mask
	local attenuation
	local speed
	local fflags = CHANNELFLAG_NONE

	if cls.protocol == P.QUAKEWORLD then
		notPorted("CL_ParseStartSoundPacket QuakeWorld branch")
		return false
	else
		field_mask = MSG_ReadByte(m)

		if band(field_mask, SND_VOLUME) ~= 0 then
			nvolume = MSG_ReadByte(m)
		else
			nvolume = DEFAULT_SOUND_PACKET_VOLUME
		end

		if band(field_mask, SND_ATTENUATION) ~= 0 then
			attenuation = R(MSG_ReadByte(m) / 64.0)
		else
			attenuation = DEFAULT_SOUND_PACKET_ATTENUATION
		end

		if band(field_mask, SND_SPEEDUSHORT4000) ~= 0 then
			speed = R(band(MSG_ReadShort(m), 0xFFFF) / 4000.0)
		else
			speed = 1.0
		end

		if band(field_mask, SND_LARGEENTITY) ~= 0 then
			ent = band(MSG_ReadShort(m), 0xFFFF)
			channel = MSG_ReadChar(m)
		else
			channel = band(MSG_ReadShort(m), 0xFFFF)
			ent = rshift(channel, 3)
			channel = band(channel, 7)
		end

		if
			largesoundindex
			or band(field_mask, SND_LARGESOUND) ~= 0
			or cls.protocol == P.NEHAHRABJP2
			or cls.protocol == P.NEHAHRABJP3
		then
			sound_num = band(MSG_ReadShort(m), 0xFFFF)
		else
			sound_num = MSG_ReadByte(m)
		end
	end

	-- channel = CHAN_NET2ENGINE(channel): (c)

	MSG_ReadVector(m, pos, cls.protocol)

	if sound_num < 0 or sound_num >= MAX_SOUNDS then
		Con_Printf("CL_ParseStartSoundPacket: sound_num (%i) >= MAX_SOUNDS (%i)\n", sound_num, MAX_SOUNDS)
		return true
	end

	if ent >= MAX_EDICTS then
		Con_Printf("CL_ParseStartSoundPacket: ent = %i", ent)
		return true
	end

	if ent >= cl.max_entities then
		lazy("cl_main").CL_ExpandEntities(ent)
	end

	if not CL_VM_Event_Sound(sound_num, R(nvolume / 255.0), channel, attenuation, ent, pos, fflags, speed) then
		hook(
			"S_StartSound_StartPosition_Flags",
			"snd_main.c",
			ent,
			channel,
			cl.sound_precache[sound_num],
			pos,
			R(nvolume / 255.0),
			attenuation,
			0,
			fflags,
			speed
		)
	end
	return true
end

--[[
==================
CL_KeepaliveMessage

When the client is taking a long time to load stuff, send keepalive messages
so the server doesn't disconnect.
==================
]]
local olddata = buffer.create(NET_MAXMESSAGE)
local ka_lastdirtytime = 0 -- static double
local ka_recursive = false -- static qboolean
local ka_countdownmsg = 0 -- static double
local ka_countdownupdate = 0 -- static double
-- port: cl_parse.c CL_KeepaliveMessage L308-379 @xonotic-v0.8.6
function cl_parse.CL_KeepaliveMessage(readmessages: boolean)
	local cls = client.cls
	local dirtytime
	local deltatime
	local thisrecursive

	thisrecursive = ka_recursive
	ka_recursive = true

	dirtytime = prvm_cmds.Sys_DirtyTime()
	deltatime = dirtytime - ka_lastdirtytime
	ka_lastdirtytime = dirtytime
	if deltatime <= 0 or deltatime >= 1800.0 then
		return
	end

	ka_countdownmsg -= deltatime
	ka_countdownupdate -= deltatime

	if not thisrecursive then
		if cls.state ~= client.ca_dedicated then
			if ka_countdownupdate <= 0 then -- check if time stepped backwards
				hook("SCR_UpdateLoadingScreenIfShown", "cl_screen.c")
				ka_countdownupdate = 2
			end
		end
	end

	-- no need if server is local and definitely not if this is a demo
	if (server.sv :: any).active or not cls.netcon or cls.protocol == P.QUAKEWORLD or cls.signon >= SIGNONS then
		ka_recursive = thisrecursive
		return
	end

	if readmessages then
		-- read messages from server, should just be nops
		local m = cl_message()
		local old = { cursize = m.cursize, readcount = m.readcount, badread = m.badread, overflowed = m.overflowed }
		buffer.copy(olddata, 0, m.data, 0, m.cursize)

		netconn.NetConn_ClientFrame()

		m.cursize, m.readcount, m.badread, m.overflowed = old.cursize, old.readcount, old.badread, old.overflowed
		buffer.copy(m.data, 0, olddata, 0, m.cursize)
	end

	if cls.netcon and ka_countdownmsg <= 0 then -- check if time stepped backwards
		ka_countdownmsg = 5
		-- write out a nop
		-- LordHavoc: must use unreliable because reliable could kill the sigon message!
		Con_Print("--> client to server keepalive\n")
		local msg = common.SZ_New(4)
		common.MSG_WriteChar(msg, clc_nop)
		netconn.NetConn_SendUnreliableMessage(cls.netcon, msg, cls.protocol, 10000, 0, false)
	end

	ka_recursive = thisrecursive
end
local CL_KeepaliveMessage = cl_parse.CL_KeepaliveMessage

local defaultmins = { -4096, -4096, -4096 }
local defaultmaxs = { 4096, 4096, 4096 }
-- port: cl_parse.c CL_SetupWorldModel L475-534 @xonotic-v0.8.6
local function CL_SetupWorldModel()
	local cl = client.cl
	local prog = cvar.prvm_prog_list[1] -- CLVM_prog (nil: the client VM is not set up)
	-- update the world model
	cl.worldmodel = CL_GetModelByIndex(1)
	cl.entities[0].render.model = cl.worldmodel
	hook("CL_UpdateRenderEntity", "cl_main.c, renderer", cl.entities[0].render)

	-- make sure the cl.worldname and related cvars are set up now that we know the world model name
	-- set up csqc world for collision culling
	if not cl.world then
		cl.world = world.new()
	end
	if cl.worldmodel then
		cl.worldname = strlcpy(cl.worldmodel.name, MAX_QPATH)
		cl.worldnamenoextension = FS_StripExtension(cl.worldname, MAX_QPATH)
		cl.worldbasename = strlcpy(
			if string.sub(cl.worldnamenoextension, 1, 5) == "maps/"
				then string.sub(cl.worldnamenoextension, 6)
				else cl.worldnamenoextension,
			MAX_QPATH
		)
		cvar.Cvar_SetQuick(CV("cl_worldmessage"), cl.worldmessage)
		cvar.Cvar_SetQuick(CV("cl_worldname"), cl.worldname)
		cvar.Cvar_SetQuick(CV("cl_worldnamenoextension"), cl.worldnamenoextension)
		cvar.Cvar_SetQuick(CV("cl_worldbasename"), cl.worldbasename)
		world.World_SetSize(cl.world, cl.worldname, cl.worldmodel.normalmins, cl.worldmodel.normalmaxs, prog)
	else
		cvar.Cvar_SetQuick(CV("cl_worldmessage"), cl.worldmessage)
		cvar.Cvar_SetQuick(CV("cl_worldnamenoextension"), "")
		cvar.Cvar_SetQuick(CV("cl_worldbasename"), "")
		world.World_SetSize(cl.world, "", defaultmins, defaultmaxs, prog)
	end
	hook("World_Start", "world.c World_Physics_Start (ODE)", cl.world)

	-- load or reload .loc file for team chat messages
	hook("CL_Locs_Reload_f", "cl_main.c locs")

	-- make sure we send enough keepalives
	CL_KeepaliveMessage(false)

	-- reset particles and other per-level things
	hook("R_Modules_NewMap", "gl_backend.c / renderer")

	-- make sure we send enough keepalives
	CL_KeepaliveMessage(false)

	-- load the team chat beep if possible
	cl.foundtalk2wav = fs.FS_FileExists("sound/misc/talk2.wav")

	-- check memory integrity (Mem_CheckSentinelsGlobal: no pools)

	-- make menu know
	hook("MR_NewMap", "menu.c")

	-- load the csqc now
	if cl.loadcsqc then
		cl.loadcsqc = false

		hook("CL_VM_Init", "csprogs.c, the CSQC VM")
	end
end

-- port: cl_parse.c CL_UpdateItemsAndWeapon L1060-1076 @xonotic-v0.8.6
local function CL_UpdateItemsAndWeapon()
	local cl = client.cl
	local j
	-- check for important changes

	-- set flash times
	if cl.olditems ~= cl.stats[STAT_ITEMS] then
		j = 0
		while j < 32 do
			if band(cl.stats[STAT_ITEMS], lshift(1, j)) ~= 0 and band(cl.olditems, lshift(1, j)) == 0 then
				cl.item_gettime[j] = R(cl.time)
			end
			j += 1
		end
	end
	cl.olditems = cl.stats[STAT_ITEMS]

	-- GAME_NEXUIZ hud needs weapon change time
	if cl.activeweapon ~= cl.stats[STAT_ACTIVEWEAPON] then
		cl.weapontime = R(cl.time)
	end
	cl.activeweapon = cl.stats[STAT_ACTIVEWEAPON]
end

local LOADPROGRESSWEIGHT_SOUND = 1.0
local LOADPROGRESSWEIGHT_MODEL = 4.0
local LOADPROGRESSWEIGHT_WORLDMODEL = 30.0
local LOADPROGRESSWEIGHT_WORLDMODEL_INIT = 2.0

local function SCR_PushLoadingScreen(redraw: boolean, msg: string, prog: number)
	hook("SCR_PushLoadingScreen", "cl_screen.c", redraw, msg, prog)
end
local function SCR_PopLoadingScreen(redraw: boolean)
	hook("SCR_PopLoadingScreen", "cl_screen.c", redraw)
end
local function S_IsSoundPrecached(sfx: any): boolean
	return hook("S_IsSoundPrecached", "snd_main.c", sfx) == true
end
local function S_PrecacheSound(name: string, complain: boolean, levelsound: boolean): any
	return hook("S_PrecacheSound", "snd_main.c", name, complain, levelsound)
end

-- port: cl_parse.c CL_BeginDownloads L1083-1369 @xonotic-v0.8.6
local function CL_BeginDownloads(aborteddownload: boolean)
	local cls, cl = client.cls, client.cl
	local sv = server.sv :: any
	-- quakeworld works differently
	if cls.protocol == P.QUAKEWORLD then
		return
	end

	-- this would be a good place to do curl downloads
	if hook("Curl_Have_forthismap", "libcurl.c") == true then
		hook("Curl_Register_predownload", "libcurl.c") -- come back later
		return
	end

	-- if we got here...
	-- curl is done, so let's start with the business
	if not cl.loadbegun then
		SCR_PushLoadingScreen(false, "Loading precaches", 1)
	end
	cl.loadbegun = true

	-- if already downloading something from the previous level, don't stop it
	if cls.qw_downloadname ~= "" then
		return
	end

	if cl.downloadcsqc then
		cl.downloadcsqc = false
		local progname = CV("csqc_progname").string.str
		if
			cls.netcon
			and not sv.active
			and progname ~= ""
			and CV("csqc_progcrc").integer >= 0
			and CV("cl_serverextension_download").integer ~= 0
		then
			notPorted("CL_BeginDownloads csprogs download check (fs.c FS_CRCFile, cl_parse.c L1111-1126)")
		end
	end

	if cl.loadmodel_current < cl.loadmodel_total then
		-- loading models
		local wsum = (cl.loadmodel_total - 1) * LOADPROGRESSWEIGHT_MODEL
			+ LOADPROGRESSWEIGHT_WORLDMODEL
			+ LOADPROGRESSWEIGHT_WORLDMODEL_INIT
		if cl.loadmodel_current == 1 then
			-- worldmodel counts as 16 models (15 + world model setup), for better progress bar
			SCR_PushLoadingScreen(
				false,
				"Loading precached models",
				wsum / (wsum + cl.loadsound_total * LOADPROGRESSWEIGHT_SOUND)
			)
			hook("SCR_BeginLoadingPlaque", "cl_screen.c", false)
		end
		while cl.loadmodel_current < cl.loadmodel_total do
			local cur = cl.loadmodel_current
			SCR_PushLoadingScreen(
				false,
				cl.model_name[cur] or "",
				(if cur == 1 then LOADPROGRESSWEIGHT_WORLDMODEL else LOADPROGRESSWEIGHT_MODEL) / wsum
			)
			local mp = cl.model_precache[cur]
			if mp and mp.Draw then
				SCR_PopLoadingScreen(false)
				if cur == 1 then
					SCR_PushLoadingScreen(false, cl.model_name[cur] or "", 1.0 / cl.loadmodel_total)
					SCR_PopLoadingScreen(false)
				end
				cl.loadmodel_current += 1
				continue
			end
			CL_KeepaliveMessage(true)

			-- if running a local game, calling Mod_ForName is a completely wasted effort...
			if sv.active then
				cl.model_precache[cur] = sv.models[cur]
			else
				if cur == 1 then
					-- they'll be soon loaded, but make sure we apply freshly downloaded shaders from a curled pk3
					model_shared.Mod_FreeQ3Shaders()
				end
				local name = cl.model_name[cur] or ""
				cl.model_precache[cur] = model_shared.Mod_ForName(
					name,
					false,
					false,
					if string.sub(name, 1, 1) == "*" then cl.model_name[1] else nil
				)
			end
			SCR_PopLoadingScreen(false)
			mp = cl.model_precache[cur]
			if mp and mp.Draw and cur == 1 then
				-- we now have the worldmodel so we can set up the game world
				SCR_PushLoadingScreen(true, "world model setup", LOADPROGRESSWEIGHT_WORLDMODEL_INIT / wsum)
				CL_SetupWorldModel()
				SCR_PopLoadingScreen(true)
				if not cl.loadfinished and CV("cl_joinbeforedownloadsfinish").integer ~= 0 then
					cl.loadfinished = true
					-- now issue the spawn to move on to signon 2 like normal
					if cls.netcon then
						cmd.Cmd_ForwardStringToServer("prespawn")
					end
				end
			end
			cl.loadmodel_current += 1
		end
		SCR_PopLoadingScreen(false)
		-- finished loading models
	end

	if cl.loadsound_current < cl.loadsound_total then
		-- loading sounds
		if cl.loadsound_current == 1 then
			SCR_PushLoadingScreen(
				false,
				"Loading precached sounds",
				(cl.loadsound_total * LOADPROGRESSWEIGHT_SOUND)
					/ (
						(cl.loadmodel_total - 1) * LOADPROGRESSWEIGHT_MODEL
						+ LOADPROGRESSWEIGHT_WORLDMODEL
						+ LOADPROGRESSWEIGHT_WORLDMODEL_INIT
						+ cl.loadsound_total * LOADPROGRESSWEIGHT_SOUND
					)
			)
		end
		while cl.loadsound_current < cl.loadsound_total do
			local cur = cl.loadsound_current
			SCR_PushLoadingScreen(false, cl.sound_name[cur] or "", 1.0 / cl.loadsound_total)
			if cl.sound_precache[cur] and S_IsSoundPrecached(cl.sound_precache[cur]) then
				SCR_PopLoadingScreen(false)
				cl.loadsound_current += 1
				continue
			end
			CL_KeepaliveMessage(true)
			cl.sound_precache[cur] = S_PrecacheSound(cl.sound_name[cur] or "", false, true)
			SCR_PopLoadingScreen(false)
			cl.loadsound_current += 1
		end
		SCR_PopLoadingScreen(false)
		-- finished loading sounds
	end

	-- if(IS_NEXUIZ_DERIVED(gamemode)): GAME_XONOTIC
	cvar.Cvar_SetValueQuick(CV("cl_serverextension_download"), 0)
	-- in Nexuiz/Xonotic, the built in download protocol is kinda broken (misses lots
	-- of dependencies) anyway, and can mess around with the game directory;
	-- until this is fixed, only support pk3 downloads via curl, and turn off
	-- individual file downloads other than for CSQC
	-- on the other end of the download protocol, GAME_NEXUIZ/GAME_XONOTIC enforces writing
	-- to dlcache only
	-- idea: support download of pk3 files using this protocol later

	-- note: the reason these loops skip already-loaded things is that it
	-- enables this command to be issued during the game if desired

	if cl.downloadmodel_current < cl.loadmodel_total then
		-- loading models

		while cl.downloadmodel_current < cl.loadmodel_total do
			local cur = cl.downloadmodel_current
			local name = cl.model_name[cur] or ""
			if aborteddownload then
				if cur == 1 then
					-- the worldmodel failed, but we need to set up anyway
					model_shared.Mod_FreeQ3Shaders()
					CL_SetupWorldModel()
					if not cl.loadfinished and CV("cl_joinbeforedownloadsfinish").integer ~= 0 then
						cl.loadfinished = true
						-- now issue the spawn to move on to signon 2 like normal
						if cls.netcon then
							cmd.Cmd_ForwardStringToServer("prespawn")
						end
					end
				end
				aborteddownload = false
				cl.downloadmodel_current += 1
				continue
			end
			local mp = cl.model_precache[cur]
			if mp and mp.Draw then
				cl.downloadmodel_current += 1
				continue
			end
			CL_KeepaliveMessage(true)
			if string.sub(name, 1, 1) ~= "*" and name ~= "null" and not fs.FS_FileExists(name) then
				if cur == 1 then
					Con_Printf("Map %s not found\n", name)
				else
					Con_Printf("Model %s not found\n", name)
				end
				-- regarding the * check: don't try to download submodels
				if
					CV("cl_serverextension_download").integer ~= 0
					and cls.netcon
					and string.sub(name, 1, 1) ~= "*"
					and not sv.active
				then
					cmd.Cmd_ForwardStringToServer(libc.snprintf(1024, "download %s", name))
					-- we'll try loading again when the download finishes
					return
				end
			end

			if cur == 1 then
				-- they'll be soon loaded, but make sure we apply freshly downloaded shaders from a curled pk3
				model_shared.Mod_FreeQ3Shaders()
			end

			cl.model_precache[cur] = model_shared.Mod_ForName(
				name,
				false,
				true,
				if string.sub(name, 1, 1) == "*" then cl.model_name[1] else nil
			)
			if cur == 1 then
				-- we now have the worldmodel so we can set up the game world
				-- or maybe we do not have it (cl_serverextension_download 0)
				-- then we need to continue loading ANYWAY!
				CL_SetupWorldModel()
				if not cl.loadfinished and CV("cl_joinbeforedownloadsfinish").integer ~= 0 then
					cl.loadfinished = true
					-- now issue the spawn to move on to signon 2 like normal
					if cls.netcon then
						cmd.Cmd_ForwardStringToServer("prespawn")
					end
				end
			end
			cl.downloadmodel_current += 1
		end

		-- finished loading models
	end

	if cl.downloadsound_current < cl.loadsound_total then
		-- loading sounds

		while cl.downloadsound_current < cl.loadsound_total do
			local cur = cl.downloadsound_current
			if aborteddownload then
				aborteddownload = false
				cl.downloadsound_current += 1
				continue
			end
			if cl.sound_precache[cur] and S_IsSoundPrecached(cl.sound_precache[cur]) then
				cl.downloadsound_current += 1
				continue
			end
			CL_KeepaliveMessage(true)
			local soundname = strlcpy("sound/" .. (cl.sound_name[cur] or ""), MAX_QPATH)
			if not fs.FS_FileExists(soundname) and not fs.FS_FileExists(cl.sound_name[cur] or "") then
				Con_Printf("Sound %s not found\n", soundname)
				if CV("cl_serverextension_download").integer ~= 0 and cls.netcon and not sv.active then
					cmd.Cmd_ForwardStringToServer(libc.snprintf(1024, "download %s", soundname))
					-- we'll try loading again when the download finishes
					return
				end
			end
			cl.sound_precache[cur] = S_PrecacheSound(cl.sound_name[cur] or "", false, true)
			cl.downloadsound_current += 1
		end

		-- finished loading sounds
	end

	SCR_PopLoadingScreen(false)

	if not cl.loadfinished then
		cl.loadfinished = true

		-- check memory integrity (Mem_CheckSentinelsGlobal: no pools)

		-- now issue the spawn to move on to signon 2 like normal
		if cls.netcon then
			cmd.Cmd_ForwardStringToServer("prespawn")
		end
	end
end
cl_parse.CL_BeginDownloads = CL_BeginDownloads

-- port: cl_parse.c CL_BeginDownloads_f L1371-1379 @xonotic-v0.8.6
local function CL_BeginDownloads_f()
	-- prevent cl_begindownloads from being issued multiple times in one match
	-- to prevent accidentally cancelled downloads
	if client.cl.loadbegun then
		Con_Printf("cl_begindownloads is only valid once per match\n")
	else
		CL_BeginDownloads(false)
	end
end

-- port: cl_parse.c CL_StopDownload L1381-1473 @xonotic-v0.8.6
local function CL_StopDownload(size: number, crc: number)
	local cls = client.cls
	local mem = cls.qw_downloadmemory
	if
		mem
		and cls.qw_downloadmemorycursize == size
		and common.CRC_Block(buffer.readstring(mem, 0, cls.qw_downloadmemorycursize)) == crc
	then
		-- FS_Inflate / FS_CRCFile / FS_WriteFile / FS_Rescan of the finished file
		notPorted("CL_StopDownload saving the finished download (fs.c FS_Inflate / FS_CRCFile / FS_WriteFile)")
	elseif mem and size ~= 0 then
		Con_Printf(
			'Download "%s" is corrupt (%i bytes, %i CRC, should be %i bytes, %i CRC), discarding\n',
			cls.qw_downloadname,
			size,
			crc,
			cls.qw_downloadmemorycursize,
			common.CRC_Block(buffer.readstring(mem, 0, cls.qw_downloadmemorycursize))
		)
		CL_BeginDownloads(true)
	end

	-- (Mem_Free)
	cls.qw_downloadmemory = nil
	cls.qw_downloadname = ""
	cls.qw_downloadmemorymaxsize = 0
	cls.qw_downloadmemorycursize = 0
	cls.qw_downloadpercent = 0
end

local downloaddata = buffer.create(NET_MAXMESSAGE) -- static unsigned char data[NET_MAXMESSAGE]
-- port: cl_parse.c CL_ParseDownload L1475-1512 @xonotic-v0.8.6
local function CL_ParseDownload()
	local cls = client.cls
	local m = cl_message()
	local i, start, size
	start = MSG_ReadLong(m)
	size = band(MSG_ReadShort(m), 0xFFFF)

	-- record the start/size information to ack in the next input packet
	i = 0
	while i < client.CL_MAX_DOWNLOADACKS do
		local a = cls.dp_downloadack[i]
		if a.start == 0 and a.size == 0 then
			a.start = start
			a.size = size
			break
		end
		i += 1
	end

	common.MSG_ReadBytes(m, size, downloaddata)

	if cls.qw_downloadname == "" then
		if size > 0 then
			Con_Printf("CL_ParseDownload: received %i bytes with no download active\n", size)
		end
		return
	end

	if start + size > cls.qw_downloadmemorymaxsize then
		Host_Error("corrupt download message\n")
	end

	-- only advance cursize if the data is at the expected position
	-- (gaps are unacceptable)
	buffer.copy(cls.qw_downloadmemory, start, downloaddata, 0, size)
	cls.qw_downloadmemorycursize = start + size
	cls.qw_downloadpercent = libc.toint(math.floor((start + size) * 100.0 / cls.qw_downloadmemorymaxsize))
	local p = cls.qw_downloadpercent
	cls.qw_downloadpercent = if p >= 0 then (if p < 100 then p else 100) else 0
	cls.qw_downloadspeedcount += size
end

-- port: cl_parse.c CL_DownloadBegin_f L1514-1545 @xonotic-v0.8.6
local function CL_DownloadBegin_f()
	local cls = client.cls
	local size = libc.atoi(cmd.Cmd_Argv(1))

	if size < 0 or size > lshift(1, 30) or fs.FS_CheckNastyPath(cmd.Cmd_Argv(2), false) ~= 0 then
		Con_Printf("cl_downloadbegin: received bogus information\n")
		CL_StopDownload(0, 0)
		return
	end

	if cls.qw_downloadname ~= "" then
		Con_Printf("Download of %s aborted\n", cls.qw_downloadname)
	end

	CL_StopDownload(0, 0)

	-- we're really beginning a download now, so initialize stuff
	cls.qw_downloadname = strlcpy(cmd.Cmd_Argv(2), MAX_QPATH)
	cls.qw_downloadmemorymaxsize = size
	cls.qw_downloadmemory = buffer.create(cls.qw_downloadmemorymaxsize)
	cls.qw_downloadnumber += 1

	cls.qw_download_deflate = false
	if cmd.Cmd_Argc() >= 4 then
		if cmd.Cmd_Argv(3) == "deflate" then
			cls.qw_download_deflate = true
		end
		-- check further encodings here
	end

	cmd.Cmd_ForwardStringToServer("sv_startdownload")
end

-- port: cl_parse.c CL_StopDownload_f L1547-1556 @xonotic-v0.8.6
local function CL_StopDownload_f()
	local cls = client.cls
	hook("Curl_CancelAll", "libcurl.c")
	if cls.qw_downloadname ~= "" then
		Con_Printf("Download of %s aborted\n", cls.qw_downloadname)
		CL_StopDownload(0, 0)
	end
	CL_BeginDownloads(true)
end

-- port: cl_parse.c CL_DownloadFinished_f L1558-1567 @xonotic-v0.8.6
local function CL_DownloadFinished_f()
	if cmd.Cmd_Argc() < 3 then
		Con_Printf("Malformed cl_downloadfinished command\n")
		return
	end
	CL_StopDownload(libc.atoi(cmd.Cmd_Argv(1)), libc.atoi(cmd.Cmd_Argv(2)))
	CL_BeginDownloads(false)
end

-- port: cl_parse.c CL_SendPlayerInfo L1569-1599 @xonotic-v0.8.6
local function CL_SendPlayerInfo()
	local m = client.cls.netcon.message
	local W, S = common.MSG_WriteByte, common.MSG_WriteString
	W(m, clc_stringcmd)
	S(m, libc.snprintf(1024, 'name "%s"', CV("cl_name").string.str))

	local color = CV("cl_color").integer
	W(m, clc_stringcmd)
	S(m, libc.snprintf(1024, "color %i %i", bit32.arshift(color, 4), band(color, 15)))

	W(m, clc_stringcmd)
	S(m, libc.snprintf(1024, "rate %i", CV("cl_rate").integer))

	W(m, clc_stringcmd)
	S(m, libc.snprintf(1024, "rate_burstsize %i", CV("cl_rate_burstsize").integer))

	if CV("cl_pmodel").integer ~= 0 then
		W(m, clc_stringcmd)
		S(m, libc.snprintf(1024, "pmodel %i", CV("cl_pmodel").integer))
	end
	if CV("cl_playermodel").string.str ~= "" then
		W(m, clc_stringcmd)
		S(m, libc.snprintf(1024, "playermodel %s", CV("cl_playermodel").string.str))
	end
	if CV("cl_playerskin").string.str ~= "" then
		W(m, clc_stringcmd)
		S(m, libc.snprintf(1024, "playerskin %s", CV("cl_playerskin").string.str))
	end
end

-- COM_CheckParm (common.c) over the command line
local function COM_CheckParm(parm: string): number
	local argv = cmd.com_argv
	for i = 2, #argv do
		if argv[i] == parm then
			return i - 1
		end
	end
	return 0
end

--[[
=====================
CL_SignonReply

An svc_signonnum has been received, perform a client side setup
=====================
]]
-- port: cl_parse.c CL_SignonReply L1608-1667 @xonotic-v0.8.6
function cl_parse.CL_SignonReply()
	local cls = client.cls
	Con_DPrintf("CL_SignonReply: %i\n", cls.signon)

	local s = cls.signon
	if s == 1 then
		if cls.netcon then
			-- send player info before we begin downloads
			-- (so that the server can see the player name while downloading)
			CL_SendPlayerInfo()

			-- execute cl_begindownloads next frame
			-- (after any commands added by svc_stufftext have been executed)
			-- when done with downloads the "prespawn" will be sent
			cmd.Cbuf_AddText("\ncl_begindownloads\n")

			--MSG_WriteByte (&cls.netcon->message, clc_stringcmd);
			--MSG_WriteString (&cls.netcon->message, "prespawn");
		else -- playing a demo...  make sure loading occurs as soon as possible
			CL_BeginDownloads(false)
		end
	elseif s == 2 then
		if cls.netcon then
			-- LordHavoc: quake sent the player info here but due to downloads
			-- it is sent earlier instead
			-- CL_SendPlayerInfo();

			-- LordHavoc: changed to begin a loading stage and issue this when done
			common.MSG_WriteByte(cls.netcon.message, clc_stringcmd)
			common.MSG_WriteString(cls.netcon.message, "spawn")
		end
	elseif s == 3 then
		if cls.netcon then
			common.MSG_WriteByte(cls.netcon.message, clc_stringcmd)
			common.MSG_WriteString(cls.netcon.message, "begin")
		end
	elseif s == 4 then
		-- after the level has been loaded, we shouldn't need the shaders, and
		-- if they are needed again they will be automatically loaded...
		-- we also don't need the unused models or sounds from the last level
		model_shared.Mod_FreeQ3Shaders()
		model_shared.Mod_PurgeUnused()
		hook("S_PurgeUnused", "snd_main.c")

		hook("Con_ClearNotify", "console.c")
		if COM_CheckParm("-profilegameonly") ~= 0 then
			hook("Sys_AllowProfiling", "sys", true)
		end
	end
end
local CL_SignonReply = cl_parse.CL_SignonReply

--[[
==================
CL_ParseServerInfo
==================
]]
-- port: cl_parse.c CL_ParseServerInfo L1674-1955 @xonotic-v0.8.6
local function CL_ParseServerInfo()
	local cls, cl = client.cls, client.cl
	local sv = server.sv :: any
	local m = cl_message()
	local str
	local i
	local protocol
	local nummodels, numsounds

	-- if we start loading a level and a video is still playing, stop it
	hook("CL_VideoStop", "cl_video.c")

	Con_DPrint("Serverinfo packet received.\n")
	hook("Collision_Cache_Reset", "collision.c trace cache", true)

	-- if server is active, we already began a loading plaque
	if not sv.active then
		hook("SCR_BeginLoadingPlaque", "cl_screen.c", false)
		hook("S_StopAllSounds", "snd_main.c")
		-- free q3 shaders so that any newly downloaded shaders will be active
		model_shared.Mod_FreeQ3Shaders()
	end

	-- check memory integrity (Mem_CheckSentinelsGlobal: no pools)

	-- clear cl_serverextension cvars
	cvar.Cvar_SetValueQuick(CV("cl_serverextension_download"), 0)

	--
	-- wipe the client_state_t struct
	--
	lazy("cl_main").CL_ClearState()

	-- parse protocol version number
	i = MSG_ReadLong(m)
	protocol = lazy("protocol").Protocol_EnumForNumber(i)
	if protocol == P.UNKNOWN then
		Host_Error("CL_ParseServerInfo: Server is unrecognized protocol number (%i)", i)
		return
	end
	-- hack for unmarked Nehahra movie demos which had a custom protocol (gamemode GAME_XONOTIC: not taken)
	cls.protocol = protocol
	Con_DPrintf("Server protocol is %s\n", lazy("protocol").Protocol_NameForEnum(cls.protocol))

	cl.num_entities = 1

	if protocol == P.QUAKEWORLD then
		notPorted("CL_ParseServerInfo QuakeWorld branch (cl_parse.c L1724-1806)")
		return
	else
		-- parse maxclients
		cl.maxclients = MSG_ReadByte(m)
		if cl.maxclients < 1 or cl.maxclients > MAX_SCOREBOARD then
			Host_Error("Bad maxclients (%u) from server", cl.maxclients % 4294967296)
			return
		end
		local scores = {}
		for k = 0, cl.maxclients - 1 do
			scores[k] = client.scoreboard_New()
		end
		cl.scores = scores

		-- parse gametype
		cl.gametype = MSG_ReadByte(m)
		-- the original id singleplayer demos are bugged and contain
		-- GAME_DEATHMATCH even for singleplayer
		if cl.maxclients == 1 and cls.protocol == P.QUAKE then
			cl.gametype = GAME_COOP
		end

		-- parse signon message
		str = MSG_ReadString(m, MAX_INPUTLINE)
		cl.worldmessage = strlcpy(str, 40)

		-- seperate the printfs so the server message can have a color
		if cls.protocol ~= P.NEHAHRAMOVIE then -- no messages when playing the Nehahra movie
			Con_Printf("\n<===================================>\n\n\2%s\n", str)
		end

		-- check memory integrity (Mem_CheckSentinelsGlobal)

		-- parse model precache list
		nummodels = 1
		while true do
			str = MSG_ReadString(m, MAX_INPUTLINE)
			if str == "" then
				break
			end
			if nummodels == MAX_MODELS then
				Host_Error("Server sent too many model precaches")
			end
			if #str >= MAX_QPATH then
				Host_Error("Server sent a precache name of %i characters (max %i)", #str, MAX_QPATH - 1)
			end
			cl.model_name[nummodels] = strlcpy(str, MAX_QPATH)
			nummodels += 1
		end
		-- parse sound precache list
		numsounds = 1
		while true do
			str = MSG_ReadString(m, MAX_INPUTLINE)
			if str == "" then
				break
			end
			if numsounds == MAX_SOUNDS then
				Host_Error("Server sent too many sound precaches")
			end
			if #str >= MAX_QPATH then
				Host_Error("Server sent a precache name of %i characters (max %i)", #str, MAX_QPATH - 1)
			end
			cl.sound_name[numsounds] = strlcpy(str, MAX_QPATH)
			numsounds += 1
		end

		-- set the base name for level-specific things...  this gets updated again by CL_SetupWorldModel later
		cl.worldname = strlcpy(cl.model_name[1] or "", MAX_QPATH)
		cl.worldnamenoextension = FS_StripExtension(cl.worldname, MAX_QPATH)
		cl.worldbasename = strlcpy(
			if string.sub(cl.worldnamenoextension, 1, 5) == "maps/"
				then string.sub(cl.worldnamenoextension, 6)
				else cl.worldnamenoextension,
			MAX_QPATH
		)
		cvar.Cvar_SetQuick(CV("cl_worldmessage"), cl.worldmessage)
		cvar.Cvar_SetQuick(CV("cl_worldname"), cl.worldname)
		cvar.Cvar_SetQuick(CV("cl_worldnamenoextension"), cl.worldnamenoextension)
		cvar.Cvar_SetQuick(CV("cl_worldbasename"), cl.worldbasename)

		-- touch all of the precached models that are still loaded so we can free
		-- anything that isn't needed
		if not sv.active then
			model_shared.Mod_ClearUsed()
		end
		i = 1
		while i < nummodels do
			local name = cl.model_name[i] or ""
			model_shared.Mod_FindName(name, if string.sub(name, 1, 1) == "*" then cl.model_name[1] else nil)
			i += 1
		end
		-- precache any models used by the client (this also marks them used)
		cl.model_bolt = model_shared.Mod_ForName("progs/bolt.mdl", false, false, nil)
		cl.model_bolt2 = model_shared.Mod_ForName("progs/bolt2.mdl", false, false, nil)
		cl.model_bolt3 = model_shared.Mod_ForName("progs/bolt3.mdl", false, false, nil)
		cl.model_beam = model_shared.Mod_ForName("progs/beam.mdl", false, false, nil)

		-- we purge the models and sounds later in CL_SignonReply
		--Mod_PurgeUnused();
		--S_PurgeUnused();

		-- clear sound usage flags for purging of unused sounds
		hook("S_ClearUsed", "snd_main.c")

		-- precache any sounds used by the client
		cl.sfx_wizhit = S_PrecacheSound(CV("cl_sound_wizardhit").string.str, false, true)
		cl.sfx_knighthit = S_PrecacheSound(CV("cl_sound_hknighthit").string.str, false, true)
		cl.sfx_tink1 = S_PrecacheSound(CV("cl_sound_tink1").string.str, false, true)
		cl.sfx_ric1 = S_PrecacheSound(CV("cl_sound_ric1").string.str, false, true)
		cl.sfx_ric2 = S_PrecacheSound(CV("cl_sound_ric2").string.str, false, true)
		cl.sfx_ric3 = S_PrecacheSound(CV("cl_sound_ric3").string.str, false, true)
		cl.sfx_r_exp3 = S_PrecacheSound(CV("cl_sound_r_exp3").string.str, false, true)

		-- sounds used by the game
		i = 1
		while i < MAX_SOUNDS and (cl.sound_name[i] or "") ~= "" do
			cl.sound_precache[i] = S_PrecacheSound(cl.sound_name[i], true, true)
			i += 1
		end

		-- now we try to load everything that is new
		cl.loadmodel_current = 1
		cl.downloadmodel_current = 1
		cl.loadmodel_total = nummodels
		cl.loadsound_current = 1
		cl.downloadsound_current = 1
		cl.loadsound_total = numsounds
		cl.downloadcsqc = true
		cl.loadbegun = false
		cl.loadfinished = false
		cl.loadcsqc = true

		-- check memory integrity (Mem_CheckSentinelsGlobal)

		-- if cl_autodemo is set, automatically start recording a demo if one isn't being recorded already
		if CV("cl_autodemo").integer ~= 0 and cls.netcon and cls.protocol ~= P.QUAKEWORLD then
			notPorted("cl_autodemo recording (cl_parse.c L1918-1952, cl_demo.c)")
		end
	end
	cl.islocalgame = netconn.NetConn_IsLocalGame()
end

-- port: cl_parse.c CL_ValidateState L1957-1984 @xonotic-v0.8.6
function cl_parse.CL_ValidateState(s: any)
	local cl = client.cl
	local model

	if s.active == 0 then
		return
	end

	if s.modelindex >= MAX_MODELS then
		Host_Error("CL_ValidateState: modelindex (%i) >= MAX_MODELS (%i)\n", s.modelindex, MAX_MODELS)
	end

	-- these warnings are only warnings, no corrections are made to the state
	-- because states are often copied for decoding, which otherwise would
	-- propogate some of the corrections accidentally
	-- (this used to happen, sometimes affecting skin and frame)

	-- colormap is client index + 1
	if band(s.flags, RENDER_COLORMAPPED) == 0 and s.colormap > cl.maxclients then
		Con_DPrintf("CL_ValidateState: colormap (%i) > cl.maxclients (%i)\n", s.colormap, cl.maxclients)
	end

	if CVopt("developer_extra", 0).integer ~= 0 then
		model = CL_GetModelByIndex(s.modelindex)
		if model and model.type and s.frame >= model.numframes then
			Con_DPrintf(
				'CL_ValidateState: no such frame %i in "%s" (which has %i frames)\n',
				s.frame,
				model.name,
				model.numframes
			)
		end
		if
			model
			and model.type
			and s.skin > 0
			and s.skin >= model.numskins
			and band(s.lightpflags, PFLAGS_FULLDYNAMIC) == 0
		then
			Con_DPrintf(
				'CL_ValidateState: no such skin %i in "%s" (which has %i skins)\n',
				s.skin,
				model.name,
				model.numskins
			)
		end
	end
end

local function VectorCopy(a: { number }, b: { number })
	b[1], b[2], b[3] = a[1], a[2], a[3]
end
local function bound(lo: number, x: number, hi: number): number
	return if x >= lo then (if x < hi then x else hi) else lo
end

-- framegroupblend[1] = framegroupblend[0] (framegroupblend_t struct copy)
local function fgbcopy(d: any, s: any)
	d.frame, d.lerp, d.start = s.frame, s.lerp, s.start
end

-- port: cl_parse.c CL_MoveLerpEntityStates L1986-2096 @xonotic-v0.8.6
function cl_parse.CL_MoveLerpEntityStates(ent: any)
	local cl = client.cl
	local cur, prev, per = ent.state_current, ent.state_previous, ent.persistent
	local fgb = ent.render.framegroupblend
	local odelta = {
		R(cur.origin[1] - per.neworigin[1]),
		R(cur.origin[2] - per.neworigin[2]),
		R(cur.origin[3] - per.neworigin[3]),
	}
	local adelta = {
		R(cur.angles[1] - per.newangles[1]),
		R(cur.angles[2] - per.newangles[2]),
		R(cur.angles[3] - per.newangles[3]),
	}
	local function dot(a: { number }, b: { number }): number
		return R(R(R(a[1] * b[1]) + R(a[2] * b[2])) + R(a[3] * b[3]))
	end
	local function resetlerp()
		per.lerpdeltatime = 0
		per.lerpstarttime = R(cl.mtime[2])
		VectorCopy(cur.origin, per.oldorigin)
		VectorCopy(cur.angles, per.oldangles)
		VectorCopy(cur.origin, per.neworigin)
		VectorCopy(cur.angles, per.newangles)
	end
	if prev.active == 0 or prev.modelindex ~= cur.modelindex then
		-- reset all persistent stuff if this is a new entity
		resetlerp()
		-- reset animation interpolation as well
		fgb[1].frame, fgb[2].frame = cur.frame, cur.frame
		fgb[1].start, fgb[2].start = cl.time, cl.time
		fgb[1].lerp = 1
		fgb[2].lerp = 0
		ent.render.shadertime = cl.time
		-- reset various persistent stuff
		per.muzzleflash = 0
		per.trail_allowed = false
	elseif band(prev.effects, EF_TELEPORT_BIT) ~= band(cur.effects, EF_TELEPORT_BIT) then
		-- don't interpolate the move
		resetlerp()
		per.trail_allowed = false

		-- if(ent->state_current.frame != ent->state_previous.frame)
		-- do this even if we did change the frame
		-- teleport bit is only used if an animation restart, or a jump, is necessary
		-- so it should be always harmless to do this
		fgb[1].frame, fgb[2].frame = cur.frame, cur.frame
		fgb[1].start, fgb[2].start = cl.time, cl.time
		fgb[1].lerp = 1
		fgb[2].lerp = 0

		-- note that this case must do everything the following case does too
	elseif band(prev.effects, EF_RESTARTANIM_BIT) ~= band(cur.effects, EF_RESTARTANIM_BIT) then
		fgbcopy(fgb[2], fgb[1])
		fgb[2].lerp = 1
		fgb[1].frame = cur.frame
		fgb[1].start = cl.time
		fgb[1].lerp = 0
	elseif
		dot(odelta, odelta) > 1000 * 1000
		or (cl.fixangle[1] and not cl.fixangle[2])
		or prev.tagindex ~= cur.tagindex
		or prev.tagentity ~= cur.tagentity
	then
		-- don't interpolate the move
		-- (the fixangle[] check detects teleports, but not constant fixangles
		--  such as when spectating)
		resetlerp()
		per.trail_allowed = false
	elseif band(cur.flags, RENDER_STEP) ~= 0 then
		-- monster interpolation
		if R(dot(odelta, odelta) + dot(adelta, adelta)) > 0.01 then
			per.lerpdeltatime = R(bound(0, cl.mtime[2] - per.lerpstarttime, 0.1))
			per.lerpstarttime = R(cl.mtime[2])
			VectorCopy(per.neworigin, per.oldorigin)
			VectorCopy(per.newangles, per.oldangles)
			VectorCopy(cur.origin, per.neworigin)
			VectorCopy(cur.angles, per.newangles)
		end
	else
		-- not a monster
		per.lerpstarttime = R(prev.time)
		-- no lerp if it's singleplayer
		if cl.islocalgame and CVopt("sv_fixedframeratesingleplayer", 1).integer == 0 then
			per.lerpdeltatime = 0
		else
			per.lerpdeltatime = R(bound(0, cur.time - prev.time, 0.1))
		end
		VectorCopy(per.neworigin, per.oldorigin)
		VectorCopy(per.newangles, per.oldangles)
		VectorCopy(cur.origin, per.neworigin)
		VectorCopy(cur.angles, per.newangles)
	end
	-- trigger muzzleflash effect if necessary
	if band(cur.effects, EF_MUZZLEFLASH) ~= 0 then
		per.muzzleflash = 1
	end

	-- restart animation bit
	if band(prev.effects, EF_RESTARTANIM_BIT) ~= band(cur.effects, EF_RESTARTANIM_BIT) then
		fgbcopy(fgb[2], fgb[1])
		fgb[2].lerp = 1
		fgb[1].frame = cur.frame
		fgb[1].start = cl.time
		fgb[1].lerp = 0
	end
end

--[[
==================
CL_ParseBaseline
==================
]]
-- port: cl_parse.c CL_ParseBaseline L2103-2133 @xonotic-v0.8.6
local function CL_ParseBaseline(ent: any, large: boolean)
	local cls = client.cls
	local m = cl_message()
	local protocol = lazy("protocol")
	local b = ent.state_baseline
	local i

	protocol.EntityState_Copy(b, protocol.defaultstate)
	-- FIXME: set ent->state_baseline.number?
	b.active = 1 -- true
	if large then
		b.modelindex = band(MSG_ReadShort(m), 0xFFFF)
		b.frame = band(MSG_ReadShort(m), 0xFFFF)
	elseif cls.protocol == P.NEHAHRABJP or cls.protocol == P.NEHAHRABJP2 or cls.protocol == P.NEHAHRABJP3 then
		b.modelindex = band(MSG_ReadShort(m), 0xFFFF)
		b.frame = MSG_ReadByte(m)
	else
		b.modelindex = MSG_ReadByte(m)
		b.frame = MSG_ReadByte(m)
	end
	-- (unsigned char / unsigned short members: the -1 of a bad read is stored truncated)
	b.modelindex = band(b.modelindex, 0xFFFF)
	b.frame = band(b.frame, 0xFFFF)
	b.colormap = band(MSG_ReadByte(m), 0xFF)
	b.skin = band(MSG_ReadByte(m), 0xFF)
	i = 1
	while i <= 3 do
		b.origin[i] = MSG_ReadCoord(m, cls.protocol)
		b.angles[i] = MSG_ReadAngle(m, cls.protocol)
		i += 1
	end
	protocol.EntityState_Copy(ent.state_current, b)
	protocol.EntityState_Copy(ent.state_previous, ent.state_current)
end

--[[
==================
CL_ParseClientdata

Server information pertaining to this client only
==================
]]
-- port: cl_parse.c CL_ParseClientdata L2143-2257 @xonotic-v0.8.6
local function CL_ParseClientdata()
	local cls, cl = client.cls, client.cl
	local m = cl_message()
	local i, bits
	local p = cls.protocol
	local stats = cl.stats

	VectorCopy(cl.mpunchangle[1], cl.mpunchangle[2])
	VectorCopy(cl.mpunchvector[1], cl.mpunchvector[2])
	VectorCopy(cl.mvelocity[1], cl.mvelocity[2])
	cl.mviewzoom[2] = cl.mviewzoom[1]

	local quakeish = p == P.QUAKE
		or p == P.QUAKEDP
		or p == P.NEHAHRAMOVIE
		or p == P.NEHAHRABJP
		or p == P.NEHAHRABJP2
		or p == P.NEHAHRABJP3
	local dp1to4 = p == P.DARKPLACES1 or p == P.DARKPLACES2 or p == P.DARKPLACES3 or p == P.DARKPLACES4
	if quakeish or dp1to4 or p == P.DARKPLACES5 then
		stats[STAT_VIEWHEIGHT] = DEFAULT_VIEWHEIGHT
		stats[STAT_ITEMS] = 0
		stats[STAT_VIEWZOOM] = 255
	end
	cl.idealpitch = 0
	cl.mpunchangle[1][1], cl.mpunchangle[1][2], cl.mpunchangle[1][3] = 0, 0, 0
	cl.mpunchvector[1][1], cl.mpunchvector[1][2], cl.mpunchvector[1][3] = 0, 0, 0
	cl.mvelocity[1][1], cl.mvelocity[1][2], cl.mvelocity[1][3] = 0, 0, 0
	cl.mviewzoom[1] = 1

	bits = band(MSG_ReadShort(m), 0xFFFF)
	if band(bits, SU_EXTEND1) ~= 0 then
		bits = bor(bits, lshift(MSG_ReadByte(m), 16))
	end
	if band(bits, SU_EXTEND2) ~= 0 then
		bits = bor(bits, lshift(MSG_ReadByte(m), 24))
	end

	if band(bits, SU_VIEWHEIGHT) ~= 0 then
		stats[STAT_VIEWHEIGHT] = MSG_ReadChar(m)
	end

	if band(bits, SU_IDEALPITCH) ~= 0 then
		cl.idealpitch = MSG_ReadChar(m)
	end

	i = 0
	while i < 3 do
		if band(bits, lshift(SU_PUNCH1, i)) ~= 0 then
			if quakeish then
				cl.mpunchangle[1][i + 1] = MSG_ReadChar(m)
			else
				cl.mpunchangle[1][i + 1] = common.MSG_ReadAngle16i(m)
			end
		end
		if band(bits, lshift(SU_PUNCHVEC1, i)) ~= 0 then
			if dp1to4 then
				cl.mpunchvector[1][i + 1] = common.MSG_ReadCoord16i(m)
			else
				cl.mpunchvector[1][i + 1] = common.MSG_ReadCoord32f(m)
			end
		end
		if band(bits, lshift(SU_VELOCITY1, i)) ~= 0 then
			if quakeish or dp1to4 then
				cl.mvelocity[1][i + 1] = MSG_ReadChar(m) * 16
			else
				cl.mvelocity[1][i + 1] = common.MSG_ReadCoord32f(m)
			end
		end
		i += 1
	end

	-- LordHavoc: hipnotic demos don't have this bit set but should
	if band(bits, SU_ITEMS) ~= 0 or quakeish or dp1to4 or p == P.DARKPLACES5 then
		stats[STAT_ITEMS] = MSG_ReadLong(m)
	end

	cl.onground = band(bits, SU_ONGROUND) ~= 0
	cl.inwater = band(bits, SU_INWATER) ~= 0

	if p == P.DARKPLACES5 then
		stats[STAT_WEAPONFRAME] = if band(bits, SU_WEAPONFRAME) ~= 0 then MSG_ReadShort(m) else 0
		stats[STAT_ARMOR] = if band(bits, SU_ARMOR) ~= 0 then MSG_ReadShort(m) else 0
		stats[STAT_WEAPON] = if band(bits, SU_WEAPON) ~= 0 then MSG_ReadShort(m) else 0
		stats[STAT_HEALTH] = MSG_ReadShort(m)
		stats[STAT_AMMO] = MSG_ReadShort(m)
		stats[STAT_SHELLS] = MSG_ReadShort(m)
		stats[STAT_NAILS] = MSG_ReadShort(m)
		stats[STAT_ROCKETS] = MSG_ReadShort(m)
		stats[STAT_CELLS] = MSG_ReadShort(m)
		stats[STAT_ACTIVEWEAPON] = band(MSG_ReadShort(m), 0xFFFF)
	elseif quakeish or dp1to4 then
		stats[STAT_WEAPONFRAME] = if band(bits, SU_WEAPONFRAME) ~= 0 then MSG_ReadByte(m) else 0
		stats[STAT_ARMOR] = if band(bits, SU_ARMOR) ~= 0 then MSG_ReadByte(m) else 0
		if p == P.NEHAHRABJP or p == P.NEHAHRABJP2 or p == P.NEHAHRABJP3 then
			stats[STAT_WEAPON] = if band(bits, SU_WEAPON) ~= 0 then band(MSG_ReadShort(m), 0xFFFF) else 0
		else
			stats[STAT_WEAPON] = if band(bits, SU_WEAPON) ~= 0 then MSG_ReadByte(m) else 0
		end
		stats[STAT_HEALTH] = MSG_ReadShort(m)
		stats[STAT_AMMO] = MSG_ReadByte(m)
		stats[STAT_SHELLS] = MSG_ReadByte(m)
		stats[STAT_NAILS] = MSG_ReadByte(m)
		stats[STAT_ROCKETS] = MSG_ReadByte(m)
		stats[STAT_CELLS] = MSG_ReadByte(m)
		-- (GAME_HIPNOTIC / GAME_ROGUE / GAME_QUOTH / IS_OLDNEXUIZ_DERIVED: not GAME_XONOTIC)
		stats[STAT_ACTIVEWEAPON] = MSG_ReadByte(m)
	end

	if band(bits, SU_VIEWZOOM) ~= 0 then
		if p == P.DARKPLACES2 or p == P.DARKPLACES3 or p == P.DARKPLACES4 then
			stats[STAT_VIEWZOOM] = MSG_ReadByte(m)
		else
			stats[STAT_VIEWZOOM] = band(MSG_ReadShort(m), 0xFFFF)
		end
	end

	-- viewzoom interpolation
	local vz = stats[STAT_VIEWZOOM]
	cl.mviewzoom[1] = R((if vz > 2 then vz else 2) * R(1.0 / 255.0))
end

-- lhrandom(MIN,MAX) (mathlib.h): (((double)(rand() + 0.5) / ((double)RAND_MAX + 1)) * ((MAX)-(MIN)) + (MIN))
local function lhrandom(lo: number, hi: number): number
	return ((libc.rand() + 0.5) / (libc.RAND_MAX + 1)) * (hi - lo) + lo
end

--[[
=====================
CL_ParseStatic
=====================
]]
-- port: cl_parse.c CL_ParseStatic L2264-2297 @xonotic-v0.8.6
local function CL_ParseStatic(large: boolean)
	local cl = client.cl
	local ent

	if cl.num_static_entities >= cl.max_static_entities then
		Host_Error("Too many static entities")
	end
	ent = cl.static_entities[cl.num_static_entities]
	if not ent then
		ent = client.entity_New() -- (Mem_Alloc'd zeroed memory)
		cl.static_entities[cl.num_static_entities] = ent
	end
	cl.num_static_entities += 1
	CL_ParseBaseline(ent, large)

	local b = ent.state_baseline
	if b.modelindex == 0 then
		Con_DPrintf("svc_parsestatic: static entity without model at %f %f %f\n", b.origin[1], b.origin[2], b.origin[3])
		cl.num_static_entities -= 1
		-- This is definitely a cheesy way to conserve resources...
		return
	end

	-- copy it to the current state
	ent.render.model = CL_GetModelByIndex(b.modelindex)
	ent.render.framegroupblend[1].frame = b.frame
	ent.render.framegroupblend[1].lerp = 1
	-- make torchs play out of sync
	ent.render.framegroupblend[1].start = lhrandom(-10, -1)
	ent.render.skinnum = b.skin
	ent.render.effects = b.effects
	ent.render.alpha = 1

	--VectorCopy (ent->state_baseline.origin, ent->render.origin);
	--VectorCopy (ent->state_baseline.angles, ent->render.angles);

	ent.render.matrix = ent.render.matrix or matrixlib.new()
	matrixlib.Matrix4x4_CreateFromQuakeEntity(
		ent.render.matrix,
		b.origin[1],
		b.origin[2],
		b.origin[3],
		b.angles[1],
		b.angles[2],
		b.angles[3],
		1
	)
	ent.render.allowdecals = true
	hook("CL_UpdateRenderEntity", "cl_main.c, renderer", ent.render)
end

--[[
===================
CL_ParseStaticSound
===================
]]
-- port: cl_parse.c CL_ParseStaticSound L2304-2325 @xonotic-v0.8.6
local function CL_ParseStaticSound(large: boolean)
	local cls, cl = client.cls, client.cl
	local m = cl_message()
	local org = { 0, 0, 0 }
	local sound_num, vol, atten

	MSG_ReadVector(m, org, cls.protocol)
	if large or cls.protocol == P.NEHAHRABJP2 then
		sound_num = band(MSG_ReadShort(m), 0xFFFF)
	else
		sound_num = MSG_ReadByte(m)
	end

	if sound_num < 0 or sound_num >= MAX_SOUNDS then
		Con_Printf("CL_ParseStaticSound: sound_num(%i) >= MAX_SOUNDS (%i)\n", sound_num, MAX_SOUNDS)
		return
	end

	vol = MSG_ReadByte(m)
	atten = MSG_ReadByte(m)

	hook("S_StaticSound", "snd_main.c", cl.sound_precache[sound_num], org, R(vol / 255.0), atten)
end

-- port: cl_parse.c CL_ParseEffect L2327-2339 @xonotic-v0.8.6
local function CL_ParseEffect()
	local m = cl_message()
	local org = { 0, 0, 0 }
	local modelindex, startframe, framecount, framerate

	MSG_ReadVector(m, org, client.cls.protocol)
	modelindex = MSG_ReadByte(m)
	startframe = MSG_ReadByte(m)
	framecount = MSG_ReadByte(m)
	framerate = MSG_ReadByte(m)

	hook("CL_Effect", "cl_main.c effects", org, modelindex, startframe, framecount, framerate)
end

-- port: cl_parse.c CL_ParseEffect2 L2341-2353 @xonotic-v0.8.6
local function CL_ParseEffect2()
	local m = cl_message()
	local org = { 0, 0, 0 }
	local modelindex, startframe, framecount, framerate

	MSG_ReadVector(m, org, client.cls.protocol)
	modelindex = band(MSG_ReadShort(m), 0xFFFF)
	startframe = band(MSG_ReadShort(m), 0xFFFF)
	framecount = MSG_ReadByte(m)
	framerate = MSG_ReadByte(m)

	hook("CL_Effect", "cl_main.c effects", org, modelindex, startframe, framecount, framerate)
end

-- port: cl_parse.c CL_NewBeam L2355-2392 @xonotic-v0.8.6
function cl_parse.CL_NewBeam(ent: number, start: { number }, e: { number }, m: any, lightning: number)
	local cl = client.cl
	local i
	local b: any = nil

	if ent >= MAX_EDICTS then
		Con_Printf("CL_NewBeam: invalid entity number %i\n", ent)
		ent = 0
	end

	if ent >= cl.max_entities then
		lazy("cl_main").CL_ExpandEntities(ent)
	end

	-- override any beam with the same entity
	i = cl.max_beams
	if ent ~= 0 then
		i = 0
		while i < cl.max_beams do
			b = cl.beams[i]
			if b.entity == ent then
				break
			end
			i += 1
		end
	end
	-- if the entity was not found then just replace an unused beam
	if i == cl.max_beams then
		i = 0
		while i < cl.max_beams do
			b = cl.beams[i]
			if not b.model then
				break
			end
			i += 1
		end
	end
	if i < cl.max_beams then
		cl.num_beams = if cl.num_beams > i + 1 then cl.num_beams else i + 1
		b.entity = ent
		b.lightning = lightning
		b.model = m
		b.endtime = R(cl.mtime[1] + 0.2)
		VectorCopy(start, b.start)
		VectorCopy(e, b["end"])
	else
		Con_Print("beam list overflow!\n")
	end
end

-- port: cl_parse.c CL_ParseBeam L2394-2410 @xonotic-v0.8.6
local function CL_ParseBeam(m: any, lightning: number)
	local msg = cl_message()
	local ent
	local start, e = { 0, 0, 0 }, { 0, 0, 0 }

	ent = band(MSG_ReadShort(msg), 0xFFFF)
	MSG_ReadVector(msg, start, client.cls.protocol)
	MSG_ReadVector(msg, e, client.cls.protocol)

	if ent >= MAX_EDICTS then
		Con_Printf("CL_ParseBeam: invalid entity number %i\n", ent)
		ent = 0
	end

	cl_parse.CL_NewBeam(ent, start, e, m, lightning)
end

-- the effect calls of CL_ParseTempEntity
local function CL_FindNonSolidLocation(pos: { number }, radius: number)
	hook("CL_FindNonSolidLocation", "cl_collision.c", pos, pos, radius)
end
local function CL_ParticleEffect(...: any)
	hook("CL_ParticleEffect", "cl_particles.c", ...)
end
local function S_StartSound(sfx: any, pos: { number })
	hook("S_StartSound", "snd_main.c", -1, 0, sfx, pos, 1, 1)
end
local function CL_AllocLightFlash(...: any)
	hook("CL_AllocLightFlash", "cl_main.c lights", ...)
end
-- the tink / ricochet sounds of the spike / gunshot cases: rand() % 5, rand() & 3
local function spikesound(pos: { number })
	local cl = client.cl
	if libc.rand() % 5 ~= 0 then
		S_StartSound(cl.sfx_tink1, pos)
	else
		local rnd = band(libc.rand(), 3)
		if rnd == 1 then
			S_StartSound(cl.sfx_ric1, pos)
		elseif rnd == 2 then
			S_StartSound(cl.sfx_ric2, pos)
		else
			S_StartSound(cl.sfx_ric3, pos)
		end
	end
end

-- port: cl_parse.c CL_ParseTempEntity L2412-2942 @xonotic-v0.8.6
local function CL_ParseTempEntity(): boolean
	local cls, cl = client.cls, client.cl
	local m = cl_message()
	local proto = cls.protocol
	local typ
	local pos, pos2 = { 0, 0, 0 }, { 0, 0, 0 }
	local vel1, vel2 = { 0, 0, 0 }, { 0, 0, 0 }
	local dir = { 0, 0, 0 }
	local color = { 0, 0, 0 }
	local colorStart, colorLength, count
	local velspeed, radius
	local tempmatrix

	if proto == P.QUAKEWORLD then
		notPorted("CL_ParseTempEntity QuakeWorld branch")
		return false
	end
	typ = MSG_ReadByte(m)
	if typ == TE_WIZSPIKE then
		-- spike hitting wall
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_WIZSPIKE, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		S_StartSound(cl.sfx_wizhit, pos)
	elseif typ == TE_KNIGHTSPIKE then
		-- spike hitting wall
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_KNIGHTSPIKE, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		S_StartSound(cl.sfx_knighthit, pos)
	elseif typ == TE_SPIKE then
		-- spike hitting wall
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_SPIKE, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		spikesound(pos)
	elseif typ == TE_SPIKEQUAD then
		-- quad spike hitting wall
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_SPIKEQUAD, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		spikesound(pos)
	elseif typ == TE_SUPERSPIKE then
		-- super spike hitting wall
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_SUPERSPIKE, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		spikesound(pos)
	elseif typ == TE_SUPERSPIKEQUAD then
		-- quad super spike hitting wall
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_SUPERSPIKEQUAD, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		spikesound(pos)
	-- LordHavoc: added for improved blood splatters
	elseif typ == TE_BLOOD then
		-- blood puff
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		dir[1] = MSG_ReadChar(m)
		dir[2] = MSG_ReadChar(m)
		dir[3] = MSG_ReadChar(m)
		count = MSG_ReadByte(m)
		CL_ParticleEffect(EFFECT_TE_BLOOD, count, pos, pos, dir, dir, nil, 0)
	elseif typ == TE_SPARK then
		-- spark shower
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		dir[1] = MSG_ReadChar(m)
		dir[2] = MSG_ReadChar(m)
		dir[3] = MSG_ReadChar(m)
		count = MSG_ReadByte(m)
		CL_ParticleEffect(EFFECT_TE_SPARK, count, pos, pos, dir, dir, nil, 0)
	elseif typ == TE_PLASMABURN then
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_PLASMABURN, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
	-- LordHavoc: added for improved gore
	elseif typ == TE_BLOODSHOWER then
		-- vaporized body
		MSG_ReadVector(m, pos, proto) -- mins
		MSG_ReadVector(m, pos2, proto) -- maxs
		velspeed = MSG_ReadCoord(m, proto) -- speed
		count = band(MSG_ReadShort(m), 0xFFFF) -- number of particles
		vel1[1], vel1[2], vel1[3] = -velspeed, -velspeed, -velspeed
		vel2[1], vel2[2], vel2[3] = velspeed, velspeed, velspeed
		CL_ParticleEffect(EFFECT_TE_BLOOD, count, pos, pos2, vel1, vel2, nil, 0)
	elseif typ == TE_PARTICLECUBE then
		-- general purpose particle effect
		MSG_ReadVector(m, pos, proto) -- mins
		MSG_ReadVector(m, pos2, proto) -- maxs
		MSG_ReadVector(m, dir, proto) -- dir
		count = band(MSG_ReadShort(m), 0xFFFF) -- number of particles
		colorStart = MSG_ReadByte(m) -- color
		colorLength = MSG_ReadByte(m) -- gravity (1 or 0)
		velspeed = MSG_ReadCoord(m, proto) -- randomvel
		hook("CL_ParticleCube", "cl_particles.c", pos, pos2, dir, count, colorStart, colorLength ~= 0, velspeed)
	elseif typ == TE_PARTICLERAIN then
		-- general purpose particle effect
		MSG_ReadVector(m, pos, proto) -- mins
		MSG_ReadVector(m, pos2, proto) -- maxs
		MSG_ReadVector(m, dir, proto) -- dir
		count = band(MSG_ReadShort(m), 0xFFFF) -- number of particles
		colorStart = MSG_ReadByte(m) -- color
		hook("CL_ParticleRain", "cl_particles.c", pos, pos2, dir, count, colorStart, 0)
	elseif typ == TE_PARTICLESNOW then
		-- general purpose particle effect
		MSG_ReadVector(m, pos, proto) -- mins
		MSG_ReadVector(m, pos2, proto) -- maxs
		MSG_ReadVector(m, dir, proto) -- dir
		count = band(MSG_ReadShort(m), 0xFFFF) -- number of particles
		colorStart = MSG_ReadByte(m) -- color
		hook("CL_ParticleRain", "cl_particles.c", pos, pos2, dir, count, colorStart, 1)
	elseif typ == TE_GUNSHOT then
		-- bullet hitting wall
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_GUNSHOT, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		if band(CV("cl_sound_ric_gunshot").integer, RIC_GUNSHOT) ~= 0 then
			spikesound(pos)
		end
	elseif typ == TE_GUNSHOTQUAD then
		-- quad bullet hitting wall
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_GUNSHOTQUAD, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		if band(CV("cl_sound_ric_gunshot").integer, RIC_GUNSHOTQUAD) ~= 0 then
			spikesound(pos)
		end
	elseif typ == TE_EXPLOSION then
		-- rocket explosion
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 10)
		CL_ParticleEffect(EFFECT_TE_EXPLOSION, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		S_StartSound(cl.sfx_r_exp3, pos)
	elseif typ == TE_EXPLOSIONQUAD then
		-- quad rocket explosion
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 10)
		CL_ParticleEffect(EFFECT_TE_EXPLOSIONQUAD, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		S_StartSound(cl.sfx_r_exp3, pos)
	elseif typ == TE_EXPLOSION3 then
		-- Nehahra movie colored lighting explosion
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 10)
		color[1] = R(MSG_ReadCoord(m, proto) * (2.0 / 1.0))
		color[2] = R(MSG_ReadCoord(m, proto) * (2.0 / 1.0))
		color[3] = R(MSG_ReadCoord(m, proto) * (2.0 / 1.0))
		hook("CL_ParticleExplosion", "cl_particles.c", pos)
		tempmatrix = matrixlib.new()
		matrixlib.Matrix4x4_CreateTranslate(tempmatrix, pos[1], pos[2], pos[3])
		CL_AllocLightFlash(
			nil,
			tempmatrix,
			350,
			color[1],
			color[2],
			color[3],
			700,
			0.5,
			0,
			-1,
			true,
			1,
			0.25,
			0.25,
			1,
			1,
			LIGHTFLAG_NORMALMODE + LIGHTFLAG_REALTIMEMODE
		)
		S_StartSound(cl.sfx_r_exp3, pos)
	elseif typ == TE_EXPLOSIONRGB then
		-- colored lighting explosion
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 10)
		hook("CL_ParticleExplosion", "cl_particles.c", pos)
		color[1] = R(MSG_ReadByte(m) * R(2.0 / 255.0))
		color[2] = R(MSG_ReadByte(m) * R(2.0 / 255.0))
		color[3] = R(MSG_ReadByte(m) * R(2.0 / 255.0))
		tempmatrix = matrixlib.new()
		matrixlib.Matrix4x4_CreateTranslate(tempmatrix, pos[1], pos[2], pos[3])
		CL_AllocLightFlash(
			nil,
			tempmatrix,
			350,
			color[1],
			color[2],
			color[3],
			700,
			0.5,
			0,
			-1,
			true,
			1,
			0.25,
			0.25,
			1,
			1,
			LIGHTFLAG_NORMALMODE + LIGHTFLAG_REALTIMEMODE
		)
		S_StartSound(cl.sfx_r_exp3, pos)
	elseif typ == TE_TAREXPLOSION then
		-- tarbaby explosion
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 10)
		CL_ParticleEffect(EFFECT_TE_TAREXPLOSION, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		S_StartSound(cl.sfx_r_exp3, pos)
	elseif typ == TE_SMALLFLASH then
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 10)
		CL_ParticleEffect(EFFECT_TE_SMALLFLASH, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
	elseif typ == TE_CUSTOMFLASH then
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 4)
		radius = (MSG_ReadByte(m) + 1) * 8
		velspeed = R((MSG_ReadByte(m) + 1) * (1.0 / 256.0))
		color[1] = R(MSG_ReadByte(m) * R(2.0 / 255.0))
		color[2] = R(MSG_ReadByte(m) * R(2.0 / 255.0))
		color[3] = R(MSG_ReadByte(m) * R(2.0 / 255.0))
		tempmatrix = matrixlib.new()
		matrixlib.Matrix4x4_CreateTranslate(tempmatrix, pos[1], pos[2], pos[3])
		CL_AllocLightFlash(
			nil,
			tempmatrix,
			radius,
			color[1],
			color[2],
			color[3],
			R(radius / velspeed),
			velspeed,
			0,
			-1,
			true,
			1,
			0.25,
			1,
			1,
			1,
			LIGHTFLAG_NORMALMODE + LIGHTFLAG_REALTIMEMODE
		)
	elseif typ == TE_FLAMEJET then
		MSG_ReadVector(m, pos, proto)
		MSG_ReadVector(m, dir, proto)
		count = MSG_ReadByte(m)
		CL_ParticleEffect(EFFECT_TE_FLAMEJET, count, pos, pos, dir, dir, nil, 0)
	elseif typ == TE_LIGHTNING1 then
		-- lightning bolts
		CL_ParseBeam(cl.model_bolt, 1)
	elseif typ == TE_LIGHTNING2 then
		-- lightning bolts
		CL_ParseBeam(cl.model_bolt2, 1)
	elseif typ == TE_LIGHTNING3 then
		-- lightning bolts
		CL_ParseBeam(cl.model_bolt3, 0)
	-- PGM 01/21/97
	elseif typ == TE_BEAM then
		-- grappling hook beam
		CL_ParseBeam(cl.model_beam, 0)
	-- PGM 01/21/97
	-- LordHavoc: for compatibility with the Nehahra movie...
	elseif typ == TE_LIGHTNING4NEH then
		CL_ParseBeam(model_shared.Mod_ForName(MSG_ReadString(m, MAX_INPUTLINE), true, false, nil), 0)
	elseif typ == TE_LAVASPLASH then
		MSG_ReadVector(m, pos, proto)
		CL_ParticleEffect(EFFECT_TE_LAVASPLASH, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
	elseif typ == TE_TELEPORT then
		MSG_ReadVector(m, pos, proto)
		CL_ParticleEffect(EFFECT_TE_TELEPORT, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
	elseif typ == TE_EXPLOSION2 then
		-- color mapped explosion
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 10)
		colorStart = MSG_ReadByte(m)
		colorLength = MSG_ReadByte(m)
		if colorLength == 0 then
			colorLength = 1
		end
		hook("CL_ParticleExplosion2", "cl_particles.c", pos, colorStart, colorLength)
		local tempcolor = hook("palette_rgb", "palette.c", (libc.rand() % colorLength) + colorStart) or { 0, 0, 0 }
		color[1] = R(tempcolor[1] * R(2.0 / 255.0))
		color[2] = R(tempcolor[2] * R(2.0 / 255.0))
		color[3] = R(tempcolor[3] * R(2.0 / 255.0))
		tempmatrix = matrixlib.new()
		matrixlib.Matrix4x4_CreateTranslate(tempmatrix, pos[1], pos[2], pos[3])
		CL_AllocLightFlash(
			nil,
			tempmatrix,
			350,
			color[1],
			color[2],
			color[3],
			700,
			0.5,
			0,
			-1,
			true,
			1,
			0.25,
			0.25,
			1,
			1,
			LIGHTFLAG_NORMALMODE + LIGHTFLAG_REALTIMEMODE
		)
		S_StartSound(cl.sfx_r_exp3, pos)
	elseif typ == TE_TEI_G3 then
		MSG_ReadVector(m, pos, proto)
		MSG_ReadVector(m, pos2, proto)
		MSG_ReadVector(m, dir, proto)
		hook(
			"CL_ParticleTrail",
			"cl_particles.c",
			EFFECT_TE_TEI_G3,
			1,
			pos,
			pos2,
			dir,
			dir,
			nil,
			0,
			true,
			true,
			nil,
			nil,
			1
		)
	elseif typ == TE_TEI_SMOKE then
		MSG_ReadVector(m, pos, proto)
		MSG_ReadVector(m, dir, proto)
		count = MSG_ReadByte(m)
		CL_FindNonSolidLocation(pos, 4)
		CL_ParticleEffect(EFFECT_TE_TEI_SMOKE, count, pos, pos, vec3_origin, vec3_origin, nil, 0)
	elseif typ == TE_TEI_BIGEXPLOSION then
		MSG_ReadVector(m, pos, proto)
		CL_FindNonSolidLocation(pos, 10)
		CL_ParticleEffect(EFFECT_TE_TEI_BIGEXPLOSION, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
		S_StartSound(cl.sfx_r_exp3, pos)
	elseif typ == TE_TEI_PLASMAHIT then
		MSG_ReadVector(m, pos, proto)
		MSG_ReadVector(m, dir, proto)
		count = MSG_ReadByte(m)
		CL_FindNonSolidLocation(pos, 5)
		CL_ParticleEffect(EFFECT_TE_TEI_PLASMAHIT, count, pos, pos, vec3_origin, vec3_origin, nil, 0)
	else
		if not cl.csqc_loaded then
			-- the game's own temp entities are CSQC_Parse_TempEntity's (CL_VM_Parse_TempEntity read them before
			-- this function is reached); without the CSQC VM C ends here with the Host_Error below: the parse of
			-- the message ends (the longjmp), see the header
			notPorted(
				"CSQC_Parse_TempEntity (csprogs.c, the CSQC VM: the game's temp entity types; C's Host_Error 'bad type', the parse of the message ends here)"
			)
			return false
		end
		Host_Error("CL_ParseTempEntity: bad type %d (hex %02X)", typ, typ)
	end
	return true
end

-- port: cl_parse.c CL_ParseTrailParticles L2944-2958 @xonotic-v0.8.6
local function CL_ParseTrailParticles()
	local cl = client.cl
	local m = cl_message()
	local entityindex
	local effectindex
	local start, e = { 0, 0, 0 }, { 0, 0, 0 }
	entityindex = band(MSG_ReadShort(m), 0xFFFF)
	if entityindex >= MAX_EDICTS then
		entityindex = 0
	end
	if entityindex >= cl.max_entities then
		lazy("cl_main").CL_ExpandEntities(entityindex)
	end
	effectindex = band(MSG_ReadShort(m), 0xFFFF)
	MSG_ReadVector(m, start, client.cls.protocol)
	MSG_ReadVector(m, e, client.cls.protocol)
	hook(
		"CL_ParticleTrail",
		"cl_particles.c",
		effectindex,
		1,
		start,
		e,
		vec3_origin,
		vec3_origin,
		if entityindex > 0 then cl.entities[entityindex] else nil,
		0,
		true,
		true,
		nil,
		nil,
		1
	)
end

-- port: cl_parse.c CL_ParsePointParticles L2960-2969 @xonotic-v0.8.6
local function CL_ParsePointParticles()
	local m = cl_message()
	local effectindex, count
	local origin, velocity = { 0, 0, 0 }, { 0, 0, 0 }
	effectindex = band(MSG_ReadShort(m), 0xFFFF)
	MSG_ReadVector(m, origin, client.cls.protocol)
	MSG_ReadVector(m, velocity, client.cls.protocol)
	count = band(MSG_ReadShort(m), 0xFFFF)
	CL_ParticleEffect(effectindex, count, origin, origin, velocity, velocity, nil, 0)
end

-- port: cl_parse.c CL_ParsePointParticles1 L2971-2978 @xonotic-v0.8.6
local function CL_ParsePointParticles1()
	local m = cl_message()
	local effectindex
	local origin = { 0, 0, 0 }
	effectindex = band(MSG_ReadShort(m), 0xFFFF)
	MSG_ReadVector(m, origin, client.cls.protocol)
	CL_ParticleEffect(effectindex, 1, origin, origin, vec3_origin, vec3_origin, nil, 0)
end

-- port: cl_particles.c CL_ParseParticleEffect L1806-1823 @xonotic-v0.8.6 (the reads; the effect is the hook)
local function CL_ParseParticleEffect()
	local m = cl_message()
	local org, dir = { 0, 0, 0 }, { 0, 0, 0 }
	local i, count, msgcount, color

	MSG_ReadVector(m, org, client.cls.protocol)
	i = 1
	while i <= 3 do
		dir[i] = R(MSG_ReadChar(m) * (1.0 / 16.0))
		i += 1
	end
	msgcount = MSG_ReadByte(m)
	color = MSG_ReadByte(m)

	if msgcount == 255 then
		count = 1024
	else
		count = msgcount
	end

	CL_ParticleEffect(EFFECT_SVC_PARTICLE, count, org, org, dir, dir, nil, color)
end

-- port: view.c V_ParseDamage L257-316 @xonotic-v0.8.6 (the reads; the view effect is hooks.V_ParseDamage)
local function V_ParseDamage()
	local m = cl_message()
	local armor, blood
	local from = { 0, 0, 0 }

	armor = MSG_ReadByte(m)
	blood = MSG_ReadByte(m)
	MSG_ReadVector(m, from, client.cls.protocol)

	-- Send the Dmg Globals to CSQC (CL_VM_UpdateDmgGlobals: nothing without a loaded csqc)
	if client.cl.csqc_loaded then
		hook("CL_VM_UpdateDmgGlobals", "csprogs.c", blood, armor, from)
	end
	hook("V_ParseDamage", "view.c", armor, blood, from)
end

-- port: cl_screen.c SHOWLMP_decodehide L1918-1929 @xonotic-v0.8.6
local function SHOWLMP_decodehide()
	local cl = client.cl
	local i
	local lmplabel = MSG_ReadString(cl_message(), MAX_INPUTLINE)
	i = 0
	while i < cl.num_showlmps do
		local s = cl.showlmps[i]
		if s.isactive and s.label == lmplabel then
			s.isactive = false
			return
		end
		i += 1
	end
end

-- port: cl_screen.c SHOWLMP_decodeshow L1931-1973 @xonotic-v0.8.6
local function SHOWLMP_decodeshow()
	local cl = client.cl
	local m = cl_message()
	local k
	local lmplabel, picname
	local x, y
	lmplabel = strlcpy(MSG_ReadString(m, MAX_INPUTLINE), 256)
	picname = strlcpy(MSG_ReadString(m, MAX_INPUTLINE), 256)
	-- (gamemode == GAME_NEHAHRA: not GAME_XONOTIC)
	x = MSG_ReadShort(m)
	y = MSG_ReadShort(m)
	if not cl.showlmps or cl.num_showlmps >= cl.max_showlmps then
		local old = cl.showlmps
		cl.max_showlmps += 16
		local t = {}
		for n = 0, cl.max_showlmps - 1 do
			t[n] = if old and n < cl.num_showlmps
				then old[n]
				else { isactive = false, x = 0, y = 0, label = "", pic = "" }
		end
		cl.showlmps = t
	end
	k = 0
	while k < cl.max_showlmps do
		if cl.showlmps[k].isactive and cl.showlmps[k].label == lmplabel then
			break
		end
		k += 1
	end
	if k == cl.max_showlmps then
		k = 0
		while k < cl.max_showlmps do
			if not cl.showlmps[k].isactive then
				break
			end
			k += 1
		end
	end
	local s = cl.showlmps[k]
	s.isactive = true
	s.label = strlcpy(lmplabel, 32)
	s.pic = strlcpy(picname, 128)
	s.x = x
	s.y = y
	cl.num_showlmps = if cl.num_showlmps > k + 1 then cl.num_showlmps else k + 1
end

-- look for anything interesting like player IP addresses or ping reports
-- port: cl_parse.c CL_ExaminePrintString L3141-3282 @xonotic-v0.8.6
local function CL_ExaminePrintString(text: string): boolean
	local cls, cl = client.cls, client.cl
	local len
	local t
	local function at(s: string, i: number): number -- s[i] (0 past the end)
		return string.byte(s, i) or 0
	end
	local function isdigit(c: number): boolean
		return c >= 48 and c <= 57
	end
	local function scorename(i: number): string
		return cl.scores[i].name
	end
	if text == "Client ping times:\n" then
		cl.parsingtextmode = client.CL_PARSETEXTMODE_PING
		-- hide ping reports in demos
		if cls.demoplayback then
			cl.parsingtextexpectingpingforscores = 1
		end
		cl.parsingtextplayerindex = 0
		while cl.parsingtextplayerindex < cl.maxclients and scorename(cl.parsingtextplayerindex) == "" do
			cl.parsingtextplayerindex += 1
		end
		if cl.parsingtextplayerindex >= cl.maxclients then -- should never happen, since the client itself should be in cl.scores
			Con_Printf("ping reply but empty scoreboard?!?\n")
			cl.parsingtextmode = client.CL_PARSETEXTMODE_NONE
			cl.parsingtextexpectingpingforscores = 0
		end
		cl.parsingtextexpectingpingforscores = if cl.parsingtextexpectingpingforscores ~= 0 then 2 else 0
		return cl.parsingtextexpectingpingforscores == 0
	end
	if string.sub(text, 1, 9) == "host:    " then
		-- cl.parsingtextexpectingpingforscores = false; // really?
		cl.parsingtextmode = client.CL_PARSETEXTMODE_STATUS
		cl.parsingtextplayerindex = 0
		return true
	end
	if cl.parsingtextmode == client.CL_PARSETEXTMODE_PING then
		-- if anything goes wrong, we'll assume this is not a ping report
		local expected = cl.parsingtextexpectingpingforscores ~= 0
		cl.parsingtextexpectingpingforscores = 0
		cl.parsingtextmode = client.CL_PARSETEXTMODE_NONE
		t = 1
		while at(text, t) == 32 do
			t += 1
		end
		if isdigit(at(text, t)) or at(text, t) == 45 then
			local ping = libc.atoi(string.sub(text, t))
			while isdigit(at(text, t)) or at(text, t) == 45 do
				t += 1
			end
			if at(text, t) == 32 then
				local charindex = 0
				t += 1
				if cl.parsingtextplayerindex < cl.maxclients then
					local name = scorename(cl.parsingtextplayerindex)
					-- (name[charindex] == t[charindex]: the char array ends with its terminating 0)
					while at(name, charindex + 1) == at(text, t + charindex) do
						charindex += 1
						if charindex > #name then
							break
						end
					end
					-- note: the matching algorithm stops at the end of the player name because some servers append text such as " READY" after the player name in the scoreboard but not in the ping report
					--if (cl.scores[cl.parsingtextplayerindex].name[charindex] == 0 && t[charindex] == '\n')
					if at(text, t + charindex) == 10 then
						cl.scores[cl.parsingtextplayerindex].qw_ping = bound(0, ping, 9999)
						cl.parsingtextplayerindex += 1
						while
							cl.parsingtextplayerindex < cl.maxclients and scorename(cl.parsingtextplayerindex) == ""
						do
							cl.parsingtextplayerindex += 1
						end
						--if (cl.parsingtextplayerindex < cl.maxclients) // we could still get unconnecteds!
						-- we parsed a valid ping entry, so expect another to follow
						cl.parsingtextmode = client.CL_PARSETEXTMODE_PING
						cl.parsingtextexpectingpingforscores = if expected then 1 else 0
						return not expected
					end
				end
				if string.sub(text, t, t + 11) == "unconnected\n" then
					-- just ignore
					cl.parsingtextmode = client.CL_PARSETEXTMODE_PING
					cl.parsingtextexpectingpingforscores = if expected then 1 else 0
					return not expected
				else
					Con_DPrintf(
						"player names '%s' and '%s' didn't match\n",
						if cl.parsingtextplayerindex < cl.maxclients then scorename(cl.parsingtextplayerindex) else "",
						string.sub(text, t)
					)
				end
			end
		end
	end
	if cl.parsingtextmode == client.CL_PARSETEXTMODE_STATUS then
		if string.sub(text, 1, 9) == "players: " then
			cl.parsingtextmode = client.CL_PARSETEXTMODE_STATUS_PLAYERID
			cl.parsingtextplayerindex = 0
			return true
		elseif not string.find(text, ": ", 1, true) then
			cl.parsingtextmode = client.CL_PARSETEXTMODE_NONE -- status report ended
			return true
		end
	end
	if cl.parsingtextmode == client.CL_PARSETEXTMODE_STATUS_PLAYERID then
		-- if anything goes wrong, we'll assume this is not a status report
		cl.parsingtextmode = client.CL_PARSETEXTMODE_NONE
		if at(text, 1) == 35 and isdigit(at(text, 2)) then -- '#'
			t = 2
			cl.parsingtextplayerindex = libc.atoi(string.sub(text, t)) - 1
			while isdigit(at(text, t)) do
				t += 1
			end
			if at(text, t) == 32 then
				cl.parsingtextmode = client.CL_PARSETEXTMODE_STATUS_PLAYERIP
				return true
			end
			-- the player name follows here, along with frags and time
		end
	end
	if cl.parsingtextmode == client.CL_PARSETEXTMODE_STATUS_PLAYERIP then
		-- if anything goes wrong, we'll assume this is not a status report
		cl.parsingtextmode = client.CL_PARSETEXTMODE_NONE
		if at(text, 1) == 32 then
			t = 1
			while at(text, t) == 32 do
				t += 1
			end
			local temp = {}
			len = 0
			while at(text, t) ~= 0 and at(text, t) ~= 10 do
				if len < MAX_INPUTLINE - 1 then
					len += 1
					temp[len] = string.char(at(text, t))
				end
				t += 1
			end
			local temps = table.concat(temp)
			-- botclient is perfectly valid, but we don't care about bots
			-- also don't try to look up the name of an invalid player index
			if
				temps ~= "botclient"
				and cl.parsingtextplayerindex >= 0
				and cl.parsingtextplayerindex < cl.maxclients
				and scorename(cl.parsingtextplayerindex) ~= ""
			then
				-- log the player name and IP address string
				-- (this operates entirely on strings to avoid issues with the
				--  nature of a network address)
				hook("CL_IPLog_Add", "cl_parse.c iplog", temps, scorename(cl.parsingtextplayerindex), true, true)
			end
			cl.parsingtextmode = client.CL_PARSETEXTMODE_STATUS_PLAYERID
			return true
		end
	end
	return true
end
cl_parse.CL_ExaminePrintString = CL_ExaminePrintString

-- port: cl_parse.c CL_NetworkTimeReceived L3286-3382 @xonotic-v0.8.6
local function CL_NetworkTimeReceived(newtime: number)
	local cls, cl = client.cls, client.cl
	local timehigh
	local mtime = cl.mtime
	mtime[2] = mtime[1]
	mtime[1] = newtime
	if
		CV("cl_nolerp").integer ~= 0
		or cls.timedemo
		or (cl.islocalgame and CVopt("sv_fixedframeratesingleplayer", 1).integer == 0)
		or mtime[2] == mtime[1]
		or cls.signon < SIGNONS
	then
		cl.time = newtime
		mtime[2] = newtime
	elseif cls.demoplayback then
		-- when time falls behind during demo playback it means the cl.mtime[1] was altered
		-- due to a large time gap, so treat it as an instant change in time
		-- (this can also happen during heavy packet loss in the demo)
		if cl.time < newtime - 0.1 then
			cl.time = newtime
			mtime[2] = newtime
		end
	elseif cls.protocol ~= P.QUAKEWORLD then
		mtime[2] = if mtime[2] > mtime[1] - 0.1 then mtime[2] else mtime[1] - 0.1
		if CVopt("developer_extra", 0).integer ~= 0 and lazy("host").vid_activewindow then
			if cl.time < mtime[2] - (mtime[1] - mtime[2]) then
				Con_DPrintf("--- cl.time < cl.mtime[1] (%f < %f ... %f)\n", cl.time, mtime[2], mtime[1])
			elseif cl.time > mtime[1] + (mtime[1] - mtime[2]) then
				Con_DPrintf("--- cl.time > cl.mtime[0] (%f > %f ... %f)\n", cl.time, mtime[2], mtime[1])
			end
		end
		cl.time += (mtime[2] - cl.time) * bound(0, CV("cl_nettimesyncfactor").value, 1)
		timehigh = mtime[2] + (mtime[1] - mtime[2]) * CV("cl_nettimesyncboundtolerance").value
		local mode = CV("cl_nettimesyncboundmode").integer
		local ts = cl.movevars_timescale
		if mode == 1 then
			cl.time = bound(mtime[2], cl.time, mtime[1])
		elseif mode == 2 then
			if cl.time < mtime[2] or cl.time > timehigh then
				cl.time = mtime[2]
			end
		elseif mode == 3 then
			if (cl.time < mtime[2] and cl.oldtime < mtime[2]) or (cl.time > timehigh and cl.oldtime > timehigh) then
				cl.time = mtime[2]
			end
		elseif mode == 4 then
			if math.abs(cl.time - mtime[2]) > 0.5 then
				cl.time = mtime[2] -- reset
			elseif math.abs(cl.time - mtime[2]) > 0.1 then
				cl.time += 0.5 * (mtime[2] - cl.time) -- fast
			elseif cl.time > mtime[2] then
				cl.time -= 0.002 * ts -- fall into the past by 2ms
			else
				cl.time += 0.001 * ts -- creep forward 1ms
			end
		elseif mode == 5 then
			if math.abs(cl.time - mtime[2]) > 0.5 then
				cl.time = mtime[2] -- reset
			elseif math.abs(cl.time - mtime[2]) > 0.1 then
				cl.time += 0.5 * (mtime[2] - cl.time) -- fast
			else
				cl.time = bound(cl.time - 0.002 * ts, mtime[2], cl.time + 0.001 * ts)
			end
		elseif mode == 6 then
			cl.time = bound(mtime[2], cl.time, mtime[1])
			cl.time = bound(cl.time - 0.002 * ts, mtime[2], cl.time + 0.001 * ts)
		end
	end
	-- this packet probably contains a player entity update, so we will need
	-- to update the prediction
	cl.movement_replay = true
	-- this may get updated later in parsing by svc_clientdata
	cl.onground = false
	-- if true the cl.viewangles are interpolated from cl.mviewangles[]
	-- during this frame
	-- (makes spectating players much smoother and prevents mouse movement from turning)
	cl.fixangle[2] = cl.fixangle[1]
	cl.fixangle[1] = false
	if not cls.demoplayback then
		VectorCopy(cl.mviewangles[1], cl.mviewangles[2])
	end
	-- update the csqc's server timestamps, critical for proper sync
	CSQC_UpdateNetworkTimes(mtime[1], mtime[2])

	if mtime[1] > mtime[2] then
		hook("World_Physics_Frame", "world.c ODE", cl.world, mtime[1] - mtime[2], cl.movevars_gravity)
	end

	-- only lerp entities that also get an update in this frame, when lerp excess is used
	if CV("cl_lerpexcess").value > 0 then
		local i = 1
		while i < cl.num_entities do
			if cl.entities_active[i] then
				cl.entities[i].persistent.lerpdeltatime = 0
			end
			i += 1
		end
	end
end

cl_parse.parsingerror = false -- int parsingerror (L3391)

--[[
=====================
CL_ParseServerMessage
=====================
]]
-- port: cl_parse.c CL_ParseServerMessage L3392-4272 @xonotic-v0.8.6
function cl_parse.CL_ParseServerMessage()
	local cls, cl = client.cls, client.cl
	local m = cl_message()
	local c
	local i
	local protocol
	local cmdlog: { [number]: number } = {}
	local cmdlogname: { [number]: string } = {}
	local temp
	local cmdindex, cmdcount = 0, 0
	local strip_pqc
	local realtime = prvm_edict.realtime
	local cl_shownet = CV("cl_shownet").integer
	local function SHOWNET(x: string)
		if cl_shownet == 2 then
			Con_Printf("%3i:%s(%i)\n", (m.readcount or 0) - 1, x, c)
		end
	end

	-- LordHavoc: moved demo message writing from before the packet parse to
	-- after the packet parse so that CL_Stop_f can be called by cl_autodemo
	-- code in CL_ParseServerinfo
	--if (cls.demorecording)
	--	CL_WriteDemoMessage (&cl_message);

	cl.last_received_message = R(realtime)

	CL_KeepaliveMessage(false)

	--
	-- if recording demos, copy the message out
	--
	if cl_shownet == 1 then
		Con_Printf("%f %i\n", realtime, m.cursize)
	elseif cl_shownet == 2 then
		Con_Print("------------------\n")
	end

	--
	-- parse the message
	--
	--MSG_BeginReading ();

	cl_parse.parsingerror = true

	if cls.protocol == P.QUAKEWORLD then
		notPorted("CL_ParseServerMessage QuakeWorld protocol (cl_parse.c L3429-3787)")
		return
	end

	local cl_main = lazy("cl_main")
	while true do
		if m.badread then
			Host_Error("CL_ParseServerMessage: Bad server message")
		end

		c = MSG_ReadByte(m)

		if c == -1 then
			--				R_TimeReport("END OF MESSAGE");
			SHOWNET("END OF MESSAGE")
			break -- end of message
		end

		cmdindex = band(cmdcount, 31)
		cmdcount += 1
		cmdlog[cmdindex] = c

		-- if the high bit of the command byte is set, it is a fast update
		if band(c, 128) ~= 0 then
			-- LordHavoc: fix for bizarre problem in MSVC that I do not understand (if I assign the string pointer directly it ends up storing a NULL pointer)
			temp = "entity"
			cmdlogname[cmdindex] = temp
			SHOWNET("fast update")
			if cls.signon == SIGNONS - 1 then
				-- first update is the final signon stage
				cls.signon = SIGNONS
				CL_SignonReply()
			end
			local f = protocolfn("EntityFrameQuake_ReadEntity")
			if not f then
				notPorted("protocol.EntityFrameQuake_ReadEntity (the parse of the message ends here)")
				return
			end
			f(band(c, 127))
			continue
		end

		SHOWNET(svc_strings[c] or "<unknown>")
		cmdlogname[cmdindex] = svc_strings[c]
		if not cmdlogname[cmdindex] then
			-- LordHavoc: fix for bizarre problem in MSVC that I do not understand (if I assign the string pointer directly it ends up storing a NULL pointer)
			local d = "<unknown>"
			cmdlogname[cmdindex] = d
		end

		-- other commands
		local stop = false
		if c == svc_nop then
			if cls.signon < SIGNONS then
				Con_Print("<-- server to client keepalive\n")
			end
		elseif c == svc_time then
			CL_NetworkTimeReceived(MSG_ReadFloat(m))
		elseif c == svc_clientdata then
			CL_ParseClientdata()
		elseif c == svc_version then
			i = MSG_ReadLong(m)
			protocol = lazy("protocol").Protocol_EnumForNumber(i)
			if protocol == P.UNKNOWN then
				Host_Error("CL_ParseServerMessage: Server is unrecognized protocol number (%i)", i)
			end
			-- hack for unmarked Nehahra movie demos which had a custom protocol (GAME_NEHAHRA only)
			cls.protocol = protocol
		elseif c == svc_disconnect then
			Con_Printf("Server disconnected\n")
			if cls.demonum ~= -1 then
				hook("CL_NextDemo", "cl_demo.c")
			else
				cl_main.CL_Disconnect()
			end
		elseif c == svc_print then
			temp = MSG_ReadString(m, MAX_INPUTLINE)
			if CL_ExaminePrintString(temp) then -- look for anything interesting like player IP addresses or ping reports
				CSQC_AddPrintText(temp) --[515]: csqc
			end
		elseif c == svc_centerprint then
			CL_VM_Parse_CenterPrint(MSG_ReadString(m, MAX_INPUTLINE)) --[515]: csqc
		elseif c == svc_stufftext then
			temp = MSG_ReadString(m, MAX_INPUTLINE)
			--[[ if(utf8_enable.integer)
			{
				strip_pqc = true;
				// we can safely strip and even
				// interpret these in utf8 mode
			}
			else ]]
			if cls.protocol == P.QUAKE or cls.protocol == P.QUAKEDP then
				-- maybe add other protocols if
				-- so desired, but not DP7
				strip_pqc = true
			else
				-- ProQuake does not support
				-- these protocols
				strip_pqc = false
			end
			if strip_pqc then
				-- skip over ProQuake messages,
				-- TODO actually interpret them
				-- (they are sbar team score
				-- updates), see proquake cl_parse.c
				if string.byte(temp, 1) == 0x01 then
					local k = 2
					while (string.byte(temp, k) or 0) >= 0x01 and (string.byte(temp, k) or 0) <= 0x1F do
						k += 1
					end
					temp = string.sub(temp, k)
				end
			end
			CL_VM_Parse_StuffCmd(temp) --[515]: csqc
		elseif c == svc_damage then
			V_ParseDamage()
		elseif c == svc_serverinfo then
			CL_ParseServerInfo()
			if cls.protocol == P.QUAKEWORLD then
				stop = true -- (the QW serverinfo is not ported: its reads are not done)
			end
		elseif c == svc_setangle then
			i = 1
			while i <= 3 do
				cl.viewangles[i] = MSG_ReadAngle(m, cls.protocol)
				i += 1
			end
			if not cls.demoplayback then
				cl.fixangle[1] = true
				VectorCopy(cl.viewangles, cl.mviewangles[1])
				-- disable interpolation if this is new
				if not cl.fixangle[2] then
					VectorCopy(cl.viewangles, cl.mviewangles[2])
				end
			end
		elseif c == svc_setview then
			cl.viewentity = band(MSG_ReadShort(m), 0xFFFF)
			if cl.viewentity >= MAX_EDICTS then
				Host_Error("svc_setview >= MAX_EDICTS")
			end
			if cl.viewentity >= cl.max_entities then
				cl_main.CL_ExpandEntities(cl.viewentity)
			end
			-- LordHavoc: assume first setview recieved is the real player entity
			if cl.realplayerentity == 0 then
				cl.realplayerentity = cl.viewentity
			end
			-- update cl.playerentity to this one if it is a valid player
			if cl.viewentity >= 1 and cl.viewentity <= cl.maxclients then
				cl.playerentity = cl.viewentity
			end
		elseif c == svc_lightstyle then
			i = MSG_ReadByte(m)
			if i >= cl.max_lightstyle then
				Con_Printf("svc_lightstyle >= MAX_LIGHTSTYLES")
			else
				local ls = cl.lightstyle[i]
				ls.map = strlcpy(MSG_ReadString(m, MAX_INPUTLINE), MAX_STYLESTRING)
				ls.map = string.sub(ls.map, 1, MAX_STYLESTRING - 1)
				ls.length = #ls.map
			end
		elseif c == svc_sound then
			if not CL_ParseStartSoundPacket(false) then
				stop = true
			end
		elseif c == svc_precache then
			if cls.protocol == P.DARKPLACES1 or cls.protocol == P.DARKPLACES2 or cls.protocol == P.DARKPLACES3 then
				-- was svc_sound2 in protocols 1, 2, 3, removed in 4, 5, changed to svc_precache in 6
				CL_ParseStartSoundPacket(true)
			else
				local s
				i = band(MSG_ReadShort(m), 0xFFFF)
				s = MSG_ReadString(m, MAX_INPUTLINE)
				if i < 32768 then
					if i >= 1 and i < MAX_MODELS then
						local model = model_shared.Mod_ForName(
							s,
							false,
							false,
							if string.sub(s, 1, 1) == "*" then cl.model_name[1] else nil
						)
						if not model then
							Con_DPrintf('svc_precache: Mod_ForName("%s") failed\n', s)
						end
						cl.model_precache[i] = model
					else
						Con_Printf("svc_precache: index %i outside range %i...%i\n", i, 1, MAX_MODELS)
					end
				else
					i -= 32768
					if i >= 1 and i < MAX_SOUNDS then
						local sfx = S_PrecacheSound(s, true, true)
						if not sfx and CVopt("snd_initialized", 0).integer ~= 0 then
							Con_DPrintf('svc_precache: S_PrecacheSound("%s") failed\n', s)
						end
						cl.sound_precache[i] = sfx
					else
						Con_Printf("svc_precache: index %i outside range %i...%i\n", i, 1, MAX_SOUNDS)
					end
				end
			end
		elseif c == svc_stopsound then
			i = band(MSG_ReadShort(m), 0xFFFF)
			hook("S_StopSound", "snd_main.c", rshift(i, 3), band(i, 7))
		elseif c == svc_updatename then
			i = MSG_ReadByte(m)
			if i >= cl.maxclients then
				Host_Error("CL_ParseServerMessage: svc_updatename >= cl.maxclients")
			end
			cl.scores[i].name = strlcpy(MSG_ReadString(m, MAX_INPUTLINE), MAX_SCOREBOARDNAME)
		elseif c == svc_updatefrags then
			i = MSG_ReadByte(m)
			if i >= cl.maxclients then
				Host_Error("CL_ParseServerMessage: svc_updatefrags >= cl.maxclients")
			end
			local v = band(MSG_ReadShort(m), 0xFFFF)
			cl.scores[i].frags = if v >= 0x8000 then v - 0x10000 else v -- (signed short)
		elseif c == svc_updatecolors then
			i = MSG_ReadByte(m)
			if i >= cl.maxclients then
				Host_Error("CL_ParseServerMessage: svc_updatecolors >= cl.maxclients")
			end
			cl.scores[i].colors = MSG_ReadByte(m)
		elseif c == svc_particle then
			CL_ParseParticleEffect()
		elseif c == svc_effect then
			CL_ParseEffect()
		elseif c == svc_effect2 then
			CL_ParseEffect2()
		elseif c == svc_spawnbaseline then
			i = band(MSG_ReadShort(m), 0xFFFF)
			if i < 0 or i >= MAX_EDICTS then
				Host_Error("CL_ParseServerMessage: svc_spawnbaseline: invalid entity number %i", i)
			end
			if i >= cl.max_entities then
				cl_main.CL_ExpandEntities(i)
			end
			CL_ParseBaseline(cl.entities[i], false)
		elseif c == svc_spawnbaseline2 then
			i = band(MSG_ReadShort(m), 0xFFFF)
			if i < 0 or i >= MAX_EDICTS then
				Host_Error("CL_ParseServerMessage: svc_spawnbaseline2: invalid entity number %i", i)
			end
			if i >= cl.max_entities then
				cl_main.CL_ExpandEntities(i)
			end
			CL_ParseBaseline(cl.entities[i], true)
		elseif c == svc_spawnstatic then
			CL_ParseStatic(false)
		elseif c == svc_spawnstatic2 then
			CL_ParseStatic(true)
		elseif c == svc_temp_entity then
			if not CL_VM_Parse_TempEntity() then
				if not CL_ParseTempEntity() then
					stop = true
				end
			end
		elseif c == svc_setpause then
			cl.paused = MSG_ReadByte(m) ~= 0
			if cl.paused then
				hook("CDAudio_Pause", "cd_shared.c")
			else
				hook("CDAudio_Resume", "cd_shared.c")
			end
			hook("S_PauseGameSounds", "snd_main.c", cl.paused)
		elseif c == svc_signonnum then
			i = MSG_ReadByte(m)
			-- LordHavoc: it's rude to kick off the client if they missed the
			-- reconnect somehow, so allow signon 1 even if at signon 1
			if i <= cls.signon and i ~= 1 then
				Host_Error("Received signon %i when at %i", i, cls.signon)
			end
			cls.signon = i
			CL_SignonReply()
		elseif c == svc_killedmonster then
			cl.stats[STAT_MONSTERS] += 1
		elseif c == svc_foundsecret then
			cl.stats[STAT_SECRETS] += 1
		elseif c == svc_updatestat then
			i = MSG_ReadByte(m)
			if i < 0 or i >= MAX_CL_STATS then
				Host_Error("svc_updatestat: %i is invalid", i)
			end
			cl.stats[i] = MSG_ReadLong(m)
		elseif c == svc_updatestatubyte then
			i = MSG_ReadByte(m)
			if i < 0 or i >= MAX_CL_STATS then
				Host_Error("svc_updatestat: %i is invalid", i)
			end
			cl.stats[i] = MSG_ReadByte(m)
		elseif c == svc_spawnstaticsound then
			CL_ParseStaticSound(false)
		elseif c == svc_spawnstaticsound2 then
			CL_ParseStaticSound(true)
		elseif c == svc_cdtrack then
			cl.cdtrack = MSG_ReadByte(m)
			cl.looptrack = MSG_ReadByte(m)
			if (cls.demoplayback or cls.demorecording) and cls.forcetrack ~= -1 then
				hook("CDAudio_Play", "cd_shared.c", band(cls.forcetrack, 255), true)
			else
				hook("CDAudio_Play", "cd_shared.c", band(cl.cdtrack, 255), true)
			end
		elseif c == svc_intermission then
			if cl.intermission == 0 then
				cl.completed_time = cl.time
			end
			cl.intermission = 1
			CL_VM_UpdateIntermissionState(cl.intermission)
		elseif c == svc_finale then
			if cl.intermission == 0 then
				cl.completed_time = cl.time
			end
			cl.intermission = 2
			CL_VM_UpdateIntermissionState(cl.intermission)
			hook("SCR_CenterPrint", "cl_screen.c", MSG_ReadString(m, MAX_INPUTLINE))
		elseif c == svc_cutscene then
			if cl.intermission == 0 then
				cl.completed_time = cl.time
			end
			cl.intermission = 3
			CL_VM_UpdateIntermissionState(cl.intermission)
			hook("SCR_CenterPrint", "cl_screen.c", MSG_ReadString(m, MAX_INPUTLINE))
		elseif c == svc_sellscreen then
			cmd.Cmd_ExecuteString("help", cmd.src_command, true)
		elseif c == svc_hidelmp then
			-- (gamemode == GAME_TENEBRAE: not GAME_XONOTIC)
			SHOWLMP_decodehide()
		elseif c == svc_showlmp then
			-- (gamemode == GAME_TENEBRAE: not GAME_XONOTIC)
			SHOWLMP_decodeshow()
		elseif c == svc_skybox then
			hook("R_SetSkyBox", "r_sky.c", MSG_ReadString(m, MAX_INPUTLINE))
		elseif c == svc_entities then
			if cls.signon == SIGNONS - 1 then
				-- first update is the final signon stage
				cls.signon = SIGNONS
				CL_SignonReply()
			end
			local name
			if cls.protocol == P.DARKPLACES1 or cls.protocol == P.DARKPLACES2 or cls.protocol == P.DARKPLACES3 then
				name = "EntityFrame_CL_ReadFrame"
			elseif cls.protocol == P.DARKPLACES4 then
				name = "EntityFrame4_CL_ReadFrame"
			else
				name = "EntityFrame5_CL_ReadFrame"
			end
			local f = protocolfn(name)
			if f then
				f()
			else
				notPorted("protocol." .. name .. " (the parse of the message ends here)")
				return
			end
		elseif c == svc_csqcentities then
			-- CSQC_ReadEntities (csprogs.c L802-981)
			if not cl.csqc_loaded then
				-- Host_Error ("CSQC_ReadEntities: CSQC is not loaded"): see the header
				notPorted(
					"CSQC_ReadEntities (csprogs.c, the CSQC VM: C's Host_Error 'CSQC is not loaded', the parse of the message ends here)"
				)
				return
			end
			hook("CSQC_ReadEntities", "csprogs.c")
		elseif c == svc_downloaddata then
			CL_ParseDownload()
		elseif c == svc_trailparticles then
			CL_ParseTrailParticles()
		elseif c == svc_pointparticles then
			CL_ParsePointParticles()
		elseif c == svc_pointparticles1 then
			CL_ParsePointParticles1()
		else
			local description = { "packet dump: " }
			local count
			i = cmdcount - 32
			if i < 0 then
				i = 0
			end
			count = cmdcount - i
			i = band(i, 31)
			while count > 0 do
				table.insert(description, libc.snprintf(64, "%3i:%s ", cmdlog[i], cmdlogname[i]))
				count -= 1
				i += 1
				i = band(i, 31)
			end
			local d = strlcpy(table.concat(description), 32 * 64)
			d = string.sub(d, 1, #d - 1) .. "\n" -- replace the last space with a newline
			Con_Print(d)
			Host_Error("CL_ParseServerMessage: Illegible server message")
		end
		if stop then
			return
		end
		--			R_TimeReport(svc_strings[cmd]);
	end

	if cls.signon == SIGNONS then
		CL_UpdateItemsAndWeapon()
	end
	--	R_TimeReport("UpdateItems");

	local isde = protocolfn("EntityFrameQuake_ISeeDeadEntities")
	if isde then
		isde()
	else
		notPorted("protocol.EntityFrameQuake_ISeeDeadEntities")
	end
	--	R_TimeReport("ISeeDeadEntities");

	lazy("cl_input").CL_UpdateMoveVars()
	--	R_TimeReport("UpdateMoveVars");

	cl_parse.parsingerror = false

	-- LordHavoc: this was at the start of the function before cl_autodemo was
	-- implemented
	if cls.demorecording then
		hook("CL_WriteDemoMessage", "cl_demo.c", m)
		--		R_TimeReport("WriteDemo");
	end
end

-- port: cl_parse.c CL_Parse_DumpPacket L4274-4281 @xonotic-v0.8.6
function cl_parse.CL_Parse_DumpPacket()
	if not cl_parse.parsingerror then
		return
	end
	Con_Print("Packet dump:\n")
	notPorted("SZ_HexDumpToConsole (common.c) in CL_Parse_DumpPacket")
	cl_parse.parsingerror = false
end

-- port: cl_parse.c CL_Parse_ErrorCleanUp L4283-4287 @xonotic-v0.8.6
function cl_parse.CL_Parse_ErrorCleanUp()
	CL_StopDownload(0, 0)
	-- QW_CL_StopUpload(): the QW upload buffer (never set: QW is not ported)
	local cls = client.cls
	if cls.qw_uploaddata then
		notPorted("QW_CL_StopUpload (cl_parse.c QuakeWorld)")
	end
end

local function stub(name: string): () -> ()
	return function()
		notPorted("command " .. name)
	end
end

-- port: cl_parse.c CL_Parse_Init L4289-4328 @xonotic-v0.8.6
function cl_parse.CL_Parse_Init()
	reg("cl_worldmessage")
	reg("cl_worldname")
	reg("cl_worldnamenoextension")
	reg("cl_worldbasename")

	reg("developer_networkentities")
	reg("cl_gameplayfix_soundsmovewithentities")

	reg("cl_sound_wizardhit")
	reg("cl_sound_hknighthit")
	reg("cl_sound_tink1")
	reg("cl_sound_ric1")
	reg("cl_sound_ric2")
	reg("cl_sound_ric3")
	reg("cl_sound_ric_gunshot")
	reg("cl_sound_r_exp3")

	reg("cl_joinbeforedownloadsfinish")

	-- server extension cvars set by commands issued from the server during connect
	reg("cl_serverextension_download")

	reg("cl_nettimesyncfactor")
	reg("cl_nettimesyncboundmode")
	reg("cl_nettimesyncboundtolerance")
	reg("cl_iplog_name")
	reg("cl_readpicture_force")

	local AddCommand = cmd.Cmd_AddCommand
	AddCommand("nextul", stub("nextul"), "sends next fragment of current upload buffer (screenshot for example)")
	AddCommand("stopul", stub("stopul"), "aborts current upload (screenshot for example)")
	AddCommand("skins", stub("skins"), "downloads missing qw skins from server")
	AddCommand("changing", stub("changing"), "sent by qw servers to tell client to wait for level change")
	AddCommand(
		"cl_begindownloads",
		CL_BeginDownloads_f,
		"used internally by darkplaces client while connecting (causes loading of models and sounds or triggers downloads for missing ones)"
	)
	AddCommand(
		"cl_downloadbegin",
		CL_DownloadBegin_f,
		"(networking) informs client of download file information, client replies with sv_startsoundload to begin the transfer"
	)
	AddCommand("stopdownload", CL_StopDownload_f, "terminates a download")
	AddCommand(
		"cl_downloadfinished",
		CL_DownloadFinished_f,
		"signals that a download has finished and provides the client with file size and crc to check its integrity"
	)
	AddCommand(
		"iplog_list",
		stub("iplog_list"),
		"lists names of players whose IP address begins with the supplied text (example: iplog_list 123.456.789)"
	)

	-- the client functions the protocol.c readers call (engine/protocol.luau)
	local protocol = lazy("protocol")
	local clhooks = protocol.clhooks
	if clhooks then
		clhooks.CL_ExpandEntities = function(num: number)
			lazy("cl_main").CL_ExpandEntities(num)
		end
		clhooks.CL_MoveLerpEntityStates = cl_parse.CL_MoveLerpEntityStates
		clhooks.CL_NewFrameReceived = function(num: number)
			lazy("cl_input").CL_NewFrameReceived(num)
		end
		clhooks.CL_GetModelByIndex = CL_GetModelByIndex
	end
end

-- port: cl_parse.c CL_Parse_Shutdown L4330-4332 @xonotic-v0.8.6
function cl_parse.CL_Parse_Shutdown() end

-- the zeroed statics of a fresh process (tests)
function cl_parse.reset_state()
	ka_lastdirtytime, ka_recursive, ka_countdownmsg, ka_countdownupdate = 0, false, 0, 0
	cl_parse.parsingerror = false
end

return cl_parse
