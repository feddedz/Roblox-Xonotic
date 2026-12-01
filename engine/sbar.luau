--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc.

This program is free software; you can redistribute it and/or
modify it under the terms of the GNU General Public License
as published by the Free Software Foundation; either version 2
of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.

See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program; if not, write to the Free Software
Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.
]]
--[[
	Port of sbar.c @xonotic-v0.8.6, PARTIAL: the scoreboard sort (Sbar_SortFrags, Sbar_GetSortedPlayerIndex: the
	CSQC's getplayerkeyvalue with negative player numbers uses it), Sbar_Init (cvars, +showscores / -showscores),
	Sbar_ShowScores / Sbar_DontShowScores, Sbar_IsTeammatch, and what cl_screen.c's SCR_DrawScreen calls every frame:
	Sbar_ShowFPS_Update, Sbar_ShowFPS (showfps / showtime / showdate / showblur / showsound / showspeed / showtopspeed;
	showtex's traces logged), Sbar_Draw's crosshair and prydon cursor tail.
	The classic status bar / scoreboard DRAWING (Sbar_Draw's cl.csqc_vidvars.drawenginesbar part, the overlays,
	sbar_start's pics) is not used by Xonotic, whose HUD is the CSQC's: the C names are stubs that log
	`NOT YET PORTED: sbar.c <name>`.
	State: sbar.gamemode (common.c gamemode; "xonotic": Sbar_IsTeammatch is IS_OLDNEXUIZ_DERIVED, false for
	Xonotic: the tests set "nexuiz" to run the team sort), sbar.sb_showscores, the sort arrays (fragsort,
	scoreboardlines, teams, teamsort, teamlines: 0-based, read by the tests).
	sbar.install() (run when this module loads) sets clvm_cmds.hooks.Sbar_SortFrags / Sbar_GetSortedPlayerIndex; the
	first sort in a host (cvars not registered yet) runs Sbar_Init (Render_Init's call) first.
]]
local client = require("./client")
local cmd = require("./cmd")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local gl_draw = require("./gl_draw")
local libc = require("./_port/libc")
local prvm_cmds = require("./prvm_cmds")

local R = f32.round

local sbar = {}

local MAX_SCOREBOARD = 255 -- quakedef.h MAX_SCOREBOARD

sbar.gamemode = "xonotic"
sbar.sb_showscores = false -- qboolean sb_showscores
sbar.sb_lines = 0 -- int sb_lines

local notported: { [string]: boolean } = {}
local function notPorted(what: string)
	if not notported[what] then
		notported[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- a cvar, or a stand-in with its C default while the file that registers it has not (cl_screen.c, view.c, cl_main.c)
local function cvo(name: string, dflt: string): any
	local c = cvar.Cvar_FindVar(name)
	if c then
		return c
	end
	return { value = R(libc.atof(dflt)), integer = libc.atoi(dflt), string = { str = dflt } }
end

local function stub(name: string): (...any) -> ()
	return function()
		if not notported[name] then
			notported[name] = true
			print("NOT YET PORTED: sbar.c " .. name)
		end
	end
end

local CVAR_SAVE = cvar.CVAR_SAVE
-- data: sbar.c cvar_t L88-114 @xonotic-v0.8.6 (C variable name, flags, name, default, description)
local CVARS: { { any } } = {
	{ "showfps", CVAR_SAVE, "showfps", "0", "shows your rendered fps (frames per second)" },
	{
		"showsound",
		CVAR_SAVE,
		"showsound",
		"0",
		"shows number of active sound sources, sound latency, and other statistics",
	},
	{ "showblur", CVAR_SAVE, "showblur", "0", "shows the current alpha level of motionblur" },
	{
		"showspeed",
		CVAR_SAVE,
		"showspeed",
		"0",
		"shows your current speed (qu per second); number selects unit: 1 = qu/s, 2 = m/s, 3 = km/h, 4 = mph, 5 = knots",
	},
	{
		"showtopspeed",
		CVAR_SAVE,
		"showtopspeed",
		"0",
		"shows your top speed (kept on screen for max 3 seconds); value -1 takes over the unit from showspeed, otherwise it's an unit number just like in showspeed",
	},
	{ "showtime", CVAR_SAVE, "showtime", "0", "shows current time of day (useful on screenshots)" },
	{ "showtime_format", CVAR_SAVE, "showtime_format", "%H:%M:%S", "format string for time of day" },
	{ "showdate", CVAR_SAVE, "showdate", "0", "shows current date (useful on screenshots)" },
	{ "showdate_format", CVAR_SAVE, "showdate_format", "%Y-%m-%d", "format string for date" },
	{ "showtex", 0, "showtex", "0", "shows the name of the texture on the crosshair (for map debugging)" },
	{ "sbar_alpha_bg", CVAR_SAVE, "sbar_alpha_bg", "0.4", "opacity value of the statusbar background image" },
	{
		"sbar_alpha_fg",
		CVAR_SAVE,
		"sbar_alpha_fg",
		"1",
		"opacity value of the statusbar weapon/item icons and numbers",
	},
	{
		"sbar_hudselector",
		CVAR_SAVE,
		"sbar_hudselector",
		"0",
		"selects which of the builtin hud layouts to use (meaning is somewhat dependent on gamemode, so nexuiz has a very different set of hud layouts than quake for example)",
	},
	{
		"sbar_scorerank",
		CVAR_SAVE,
		"sbar_scorerank",
		"1",
		"shows an overlay for your score (or team score) and rank in the scoreboard",
	},
	{
		"sbar_gametime",
		CVAR_SAVE,
		"sbar_gametime",
		"1",
		"shows an overlay for the time left in the current match/level (or current game time if there is no timelimit set)",
	},
	{
		"sbar_miniscoreboard_size",
		CVAR_SAVE,
		"sbar_miniscoreboard_size",
		"-1",
		"sets the size of the mini deathmatch overlay in items, or disables it when set to 0, or sets it to a sane default when set to -1",
	},
	{
		"sbar_flagstatus_right",
		CVAR_SAVE,
		"sbar_flagstatus_right",
		"0",
		"moves Nexuiz flag status icons to the right",
	},
	{
		"sbar_flagstatus_pos",
		CVAR_SAVE,
		"sbar_flagstatus_pos",
		"115",
		"pixel position of the Nexuiz flag status icons, from the bottom",
	},
	{
		"sbar_info_pos",
		CVAR_SAVE,
		"sbar_info_pos",
		"0",
		"pixel position of the info strings (such as showfps), from the bottom",
	},
	{ "cl_deathscoreboard", 0, "cl_deathscoreboard", "1", "shows scoreboard (+showscores) while dead" },
	{ "crosshair_color_red", CVAR_SAVE, "crosshair_color_red", "1", "customizable crosshair color" },
	{ "crosshair_color_green", CVAR_SAVE, "crosshair_color_green", "0", "customizable crosshair color" },
	{ "crosshair_color_blue", CVAR_SAVE, "crosshair_color_blue", "0", "customizable crosshair color" },
	{ "crosshair_color_alpha", CVAR_SAVE, "crosshair_color_alpha", "1", "how opaque the crosshair should be" },
	{ "crosshair_size", CVAR_SAVE, "crosshair_size", "1", "adjusts size of the crosshair on the screen" },
}

local function RegisterVariable(var: string)
	for _, d in CVARS do
		if d[1] == var then
			cvar.Cvar_RegisterVariable(cvar.static(d[2], d[3], d[4], d[5]))
			return
		end
	end
	error("sbar: no cvar_t " .. var, 0)
end

local csprogs_mod: any = nil
local function CL_VM_UpdateShowingScoresState(showingscores: boolean)
	if not csprogs_mod then
		csprogs_mod = require("./csprogs") :: any
	end
	csprogs_mod.CL_VM_UpdateShowingScoresState(if showingscores then 1 else 0)
end

--[[
===============
Sbar_ShowScores

Tab key down
===============
]]
-- port: sbar.c Sbar_ShowScores L130-136 @xonotic-v0.8.6
local function Sbar_ShowScores()
	if sbar.sb_showscores then
		return
	end
	sbar.sb_showscores = true
	CL_VM_UpdateShowingScoresState(sbar.sb_showscores)
end
sbar.Sbar_ShowScores = Sbar_ShowScores

--[[
===============
Sbar_DontShowScores

Tab key up
===============
]]
-- port: sbar.c Sbar_DontShowScores L145-149 @xonotic-v0.8.6
local function Sbar_DontShowScores()
	sbar.sb_showscores = false
	CL_VM_UpdateShowingScoresState(sbar.sb_showscores)
end
sbar.Sbar_DontShowScores = Sbar_DontShowScores

-- (sbar_start L151-348: Draw_CachePic_Flags of the classic status bar pics, used only by the drawing below)
sbar.sbar_start = stub("sbar_start")

-- port: sbar.c sbar_shutdown L350-352 @xonotic-v0.8.6
function sbar.sbar_shutdown() end

-- port: sbar.c sbar_newmap L354-356 @xonotic-v0.8.6
function sbar.sbar_newmap() end

-- port: sbar.c Sbar_Init L358-391 @xonotic-v0.8.6
function sbar.Sbar_Init()
	cmd.Cmd_AddCommand("+showscores", Sbar_ShowScores, "show scoreboard")
	cmd.Cmd_AddCommand("-showscores", Sbar_DontShowScores, "hide scoreboard")
	RegisterVariable("showfps")
	RegisterVariable("showsound")
	RegisterVariable("showblur")
	RegisterVariable("showspeed")
	RegisterVariable("showtopspeed")
	RegisterVariable("showtime")
	RegisterVariable("showtime_format")
	RegisterVariable("showdate")
	RegisterVariable("showdate_format")
	RegisterVariable("showtex")
	RegisterVariable("sbar_alpha_bg")
	RegisterVariable("sbar_alpha_fg")
	RegisterVariable("sbar_hudselector")
	RegisterVariable("sbar_scorerank")
	RegisterVariable("sbar_gametime")
	RegisterVariable("sbar_miniscoreboard_size")
	RegisterVariable("sbar_info_pos")
	RegisterVariable("cl_deathscoreboard")

	RegisterVariable("crosshair_color_red")
	RegisterVariable("crosshair_color_green")
	RegisterVariable("crosshair_color_blue")
	RegisterVariable("crosshair_color_alpha")
	RegisterVariable("crosshair_size")

	RegisterVariable("sbar_flagstatus_right") -- (GAME_NEXUZI ONLY)
	RegisterVariable("sbar_flagstatus_pos") -- (GAME_NEXUIZ ONLY)

	-- (R_RegisterModule("sbar", sbar_start, sbar_shutdown, sbar_newmap): the renderer module list is not ported)
end

--=============================================================================
-- drawing routines are relative to the status bar location (not used by Xonotic: stubs)

sbar.sbar_x, sbar.sbar_y = 0, 0
sbar.Sbar_DrawStretchPic = stub("Sbar_DrawStretchPic")
sbar.Sbar_DrawPic = stub("Sbar_DrawPic")
sbar.Sbar_DrawAlphaPic = stub("Sbar_DrawAlphaPic")
sbar.Sbar_DrawCharacter = stub("Sbar_DrawCharacter")
sbar.Sbar_DrawString = stub("Sbar_DrawString")
sbar.Sbar_DrawNum = stub("Sbar_DrawNum")
sbar.Sbar_DrawXNum = stub("Sbar_DrawXNum")

--=============================================================================

-- port: sbar.c Sbar_IsTeammatch L515-520 @xonotic-v0.8.6
local function Sbar_IsTeammatch(): boolean
	-- currently only nexuiz uses the team score board
	local teamplay = cvar.Cvar_FindVar("teamplay")
	return (sbar.gamemode == "nexuiz" or sbar.gamemode == "voretournament")
		and (teamplay ~= nil and teamplay.integer > 0)
end
sbar.Sbar_IsTeammatch = Sbar_IsTeammatch

--[[
===============
Sbar_SortFrags
===============
]]
sbar.fragsort = table.create(MAX_SCOREBOARD, 0) :: { [number]: number } -- static int fragsort[MAX_SCOREBOARD] (0-based)
sbar.scoreboardlines = 0

-- port: sbar.c Sbar_GetSortedPlayerIndex L530-533 @xonotic-v0.8.6
function sbar.Sbar_GetSortedPlayerIndex(index: number): number
	return if index >= 0 and index < sbar.scoreboardlines then sbar.fragsort[index] else -1
end

sbar.teams = {} :: { [number]: { name: string, frags: number, colors: number } } -- scoreboard_t teams[] (0-based)
sbar.teamsort = {} :: { [number]: number }
sbar.teamlines = 0

-- port: sbar.c Sbar_SortFrags L538-638 @xonotic-v0.8.6
function sbar.Sbar_SortFrags()
	local k, color
	local cl = client.cl
	local fragsort = sbar.fragsort
	local scores = cl.scores

	-- sort by frags
	local scoreboardlines = 0
	for i = 0, cl.maxclients - 1 do
		if scores[i].name ~= "" then
			fragsort[scoreboardlines] = i
			scoreboardlines += 1
		end
	end
	sbar.scoreboardlines = scoreboardlines

	for i = 0, scoreboardlines - 1 do
		for j = 0, scoreboardlines - 1 - i - 1 do
			if scores[fragsort[j]].frags < scores[fragsort[j + 1]].frags then
				k = fragsort[j]
				fragsort[j] = fragsort[j + 1]
				fragsort[j + 1] = k
			end
		end
	end

	local teams, teamsort = sbar.teams, sbar.teamsort
	local teamlines = 0
	sbar.teamlines = 0
	if Sbar_IsTeammatch() then
		-- now sort players by teams.
		for i = 0, scoreboardlines - 1 do
			for j = 0, scoreboardlines - 1 - i - 1 do
				if scores[fragsort[j]].colors < scores[fragsort[j + 1]].colors then
					k = fragsort[j]
					fragsort[j] = fragsort[j + 1]
					fragsort[j + 1] = k
				end
			end
		end

		-- calculate team scores
		color = -1
		for i = 0, scoreboardlines - 1 do
			if color ~= bit32.band(scores[fragsort[i]].colors, 15) then
				local teamname

				color = bit32.band(scores[fragsort[i]].colors, 15)
				teamlines += 1

				if color == 4 then
					teamname = "^1Red Team"
				elseif color == 13 then
					teamname = "^4Blue Team"
				elseif color == 9 then
					teamname = "^6Pink Team"
				elseif color == 12 then
					teamname = "^3Yellow Team"
				else
					teamname = "Total Team Score"
				end
				teams[teamlines - 1] = { name = teamname, frags = 0, colors = color + 16 * color }
			end

			if scores[fragsort[i]].frags ~= -666 then
				-- do not add spedcators
				-- (ugly hack for nexuiz)
				teams[teamlines - 1].frags += scores[fragsort[i]].frags
			end
		end

		-- now sort teams by scores.
		for i = 0, teamlines - 1 do
			teamsort[i] = i
		end
		for i = 0, teamlines - 1 do
			for j = 0, teamlines - 1 - i - 1 do
				if teams[teamsort[j]].frags < teams[teamsort[j + 1]].frags then
					k = teamsort[j]
					teamsort[j] = teamsort[j + 1]
					teamsort[j + 1] = k
				end
			end
		end
		sbar.teamlines = teamlines
	end
end

-- the classic status bar / scoreboard drawing (not used by Xonotic's CSQC HUD)
sbar.Sbar_SoloScoreboard = stub("Sbar_SoloScoreboard")
sbar.Sbar_DrawScoreboard = stub("Sbar_DrawScoreboard")
sbar.Sbar_DrawWeapon = stub("Sbar_DrawWeapon")
sbar.Sbar_DrawInventory = stub("Sbar_DrawInventory")
sbar.Sbar_DrawFrags = stub("Sbar_DrawFrags")
sbar.Sbar_DrawFace = stub("Sbar_DrawFace")
-- port: sbar.c get_showspeed_unit L1032-1072 @xonotic-v0.8.6 (returns conversion_factor, unit)
local function get_showspeed_unit(unitnumber: number): (number, string)
	local conversion_factor, unit
	local nexuiz = true -- IS_NEXUIZ_DERIVED(gamemode): GAME_NEXUIZ, GAME_XONOTIC, GAME_VORETOURNAMENT
	if unitnumber < 0 then
		unitnumber = cvo("showspeed", "0").integer
	end
	if unitnumber == 2 then
		unit = "m/s"
		conversion_factor = 0.0254
		if not nexuiz then
			conversion_factor *= 1.5
		end
		-- 1qu=1.5in is for non-Nexuiz/Xonotic only - Nexuiz/Xonotic players are overly large, but 1qu=1in fixes that
	elseif unitnumber == 3 then
		unit = "km/h"
		conversion_factor = 0.0254 * 3.6
		if not nexuiz then
			conversion_factor *= 1.5
		end
	elseif unitnumber == 4 then
		unit = "mph"
		conversion_factor = 0.0254 * 3.6 * 0.6213711922
		if not nexuiz then
			conversion_factor *= 1.5
		end
	elseif unitnumber == 5 then
		unit = "knots"
		conversion_factor = 0.0254 * 1.943844492 -- 1 m/s = 1.943844492 knots, because 1 knot = 1.852 km/h
		if not nexuiz then
			conversion_factor *= 1.5
		end
	else -- default, case 1
		unit = if nexuiz then "in/s" else "qu/s"
		conversion_factor = 1.0
	end
	return conversion_factor, unit
end

local showfps_nexttime, showfps_lasttime = 0, -1
local showfps_framerate = 0
local showfps_framecount = 0
local topspeed, topspeedxy = 0, 0 -- static double
local current_time, top_time, topxy_time = 0, 0, 0 -- static time_t

local host_mod: any = nil
local function realtime(): number
	if not host_mod then
		host_mod = require("./host") :: any
	end
	return host_mod.realtime or 0
end

-- port: sbar.c Sbar_ShowFPS_Update L1078-1093 @xonotic-v0.8.6
function sbar.Sbar_ShowFPS_Update()
	local interval = 1
	local newtime
	newtime = realtime()
	if newtime >= showfps_nexttime then
		showfps_framerate = showfps_framecount / (newtime - showfps_lasttime)
		if showfps_nexttime < newtime - interval * 1.5 then
			showfps_nexttime = newtime
		end
		showfps_lasttime = newtime
		showfps_nexttime += interval
		showfps_framecount = 0
	end
	showfps_framecount += 1
end

-- printf %<w>.<p>f / %<w>i of a value that may be inf / nan (C prints "inf" / "nan")
local function cfloat(w: number, p: number, x: number): string
	if x ~= x then
		return string.rep(" ", w - 3) .. "nan"
	elseif x == math.huge or x == -math.huge then
		local s = if x > 0 then "inf" else "-inf"
		return string.rep(" ", w - #s) .. s
	end
	return string.format("%" .. w .. "." .. p .. "f", x)
end

-- port: sbar.c Sbar_ShowFPS L1095-1338 @xonotic-v0.8.6 (showtex: the traces are not ported, logged)
function sbar.Sbar_ShowFPS()
	local fps_x, fps_y, fps_scalex, fps_scaley
	local fps_strings = 0
	local soundstring, fpsstring, timestring, datestring = "", "", "", ""
	local timedemostring1, timedemostring2, speedstring, blurstring = "", "", "", ""
	local topspeedstring, texstring, entstring = "", "", ""
	local red = false
	local cl, cls = client.cl :: any, client.cls :: any
	if cvo("showfps", "0").integer ~= 0 then
		red = showfps_framerate < 1
		if cvo("showfps", "0").integer == 2 then
			fpsstring = cfloat(7, 3, 1000.0 / showfps_framerate) .. " mspf"
		elseif red then
			fpsstring = string.format("%4d spf", libc.toint(1.0 / showfps_framerate + 0.5))
		else
			fpsstring = string.format("%4d fps", libc.toint(showfps_framerate + 0.5))
		end
		fps_strings += 1
		if cls.timedemo then
			notPorted("sbar.c Sbar_ShowFPS timedemo strings (cl_demo.c)")
			fps_strings += 2
		end
	end
	if cvo("showtime", "0").integer ~= 0 then
		timestring = string.sub(
			libc.strftime(cvo("showtime_format", "%H:%M:%S").string.str, libc.localtime(os.time()), 128),
			1,
			31
		)
		fps_strings += 1
	end
	if cvo("showdate", "0").integer ~= 0 then
		datestring = string.sub(
			libc.strftime(cvo("showdate_format", "%Y-%m-%d").string.str, libc.localtime(os.time()), 128),
			1,
			31
		)
		fps_strings += 1
	end
	if cvo("showblur", "0").integer ~= 0 then
		blurstring = string.format("%3d%% blur", libc.toint((cl.motionbluralpha or 0) * 100))
		fps_strings += 1
	end
	if cvo("showsound", "0").integer ~= 0 then
		-- (cls.soundstats: the sound system is not ported: 0)
		local ss = cls.soundstats or { mixedsounds = 0, totalsounds = 0, latency_milliseconds = 0 }
		soundstring = string.format("%4d/4%d at %3dms", ss.mixedsounds, ss.totalsounds, ss.latency_milliseconds)
		fps_strings += 1
	end
	local showspeed, showtopspeed = cvo("showspeed", "0").integer, cvo("showtopspeed", "0").integer
	if showspeed ~= 0 or showtopspeed ~= 0 then
		local speed, speedxy, f
		local unit
		local v = cl.movement_velocity
		speed = math.sqrt(v[1] * v[1] + v[2] * v[2] + v[3] * v[3])
		speedxy = math.sqrt(v[1] * v[1] + v[2] * v[2])
		if showspeed ~= 0 then
			f, unit = get_showspeed_unit(showspeed)
			speedstring = string.format("%.0f (%.0f) %s", f * speed, f * speedxy, unit)
			fps_strings += 1
		end
		if showtopspeed ~= 0 then
			local topspeed_latched, topspeedxy_latched = false, false
			f, unit = get_showspeed_unit(showtopspeed)
			if speed >= topspeed or current_time - top_time > 3 then
				topspeed = speed
				top_time = os.time()
			else
				topspeed_latched = true
			end
			if speedxy >= topspeedxy or current_time - topxy_time > 3 then
				topspeedxy = speedxy
				topxy_time = os.time()
			else
				topspeedxy_latched = true
			end
			topspeedstring = string.sub(
				string.format(
					"%s%.0f%s (%s%.0f%s) %s",
					if topspeed_latched then "^1" else "^xf88",
					f * topspeed,
					"^xf88",
					if topspeedxy_latched then "^1" else "^xf88",
					f * topspeedxy,
					"^xf88",
					unit
				),
				1,
				47
			)
			current_time = os.time()
			fps_strings += 1
		end
	end
	if cvo("showtex", "0").integer ~= 0 then
		notPorted("sbar.c Sbar_ShowFPS showtex (SV_TraceLine / CL_TraceLine of the view)")
	end
	if fps_strings ~= 0 then
		gl_draw.ensure()
		local FONT_INFOBAR = prvm_cmds.dp_fonts.f[6]
		local conw = cvo("vid_conwidth", "640").integer
		local conh = cvo("vid_conheight", "480").integer
		fps_scalex = 12
		fps_scaley = 12
		--fps_y = vid_conheight.integer - sb_lines; // yes this may draw over the sbar
		--fps_y = bound(0, fps_y, vid_conheight.integer - fps_strings*fps_scaley);
		fps_y = R(R(conh - cvo("sbar_info_pos", "0").integer) - fps_strings * fps_scaley)
		local function line(s: string, ignorecolorcodes: boolean, r: number, g: number, b: number)
			if s == "" then
				return
			end
			fps_x = R(conw - gl_draw.DrawQ_TextWidth(s, 0, fps_scalex, fps_scaley, ignorecolorcodes, FONT_INFOBAR))
			gl_draw.DrawQ_Fill(fps_x, fps_y, R(conw - fps_x), fps_scaley, 0, 0, 0, 0.5, 0)
			gl_draw.DrawQ_String(
				fps_x,
				fps_y,
				s,
				0,
				fps_scalex,
				fps_scaley,
				r,
				g,
				b,
				1,
				0,
				nil,
				ignorecolorcodes,
				FONT_INFOBAR
			)
			fps_y = R(fps_y + fps_scaley)
		end
		line(soundstring, true, 1, 1, 1)
		if fpsstring ~= "" then
			gl_draw.r_draw2d_force = true
			if red then
				line(fpsstring, true, 1, 0, 0)
			else
				line(fpsstring, true, 1, 1, 1)
			end
			gl_draw.r_draw2d_force = false
		end
		line(timedemostring1, true, 1, 1, 1)
		line(timedemostring2, true, 1, 1, 1)
		line(timestring, true, 1, 1, 1)
		line(datestring, true, 1, 1, 1)
		line(speedstring, true, 1, 1, 1)
		line(topspeedstring, false, 1, 1, 1)
		line(blurstring, true, 1, 1, 1)
		line(texstring, true, 1, 1, 1)
		line(entstring, true, 1, 1, 1)
	end
end

sbar.Sbar_DrawGauge = stub("Sbar_DrawGauge")

--[[
===============
Sbar_Draw
===============
]]
-- port: sbar.c Sbar_Draw L1368-1782 @xonotic-v0.8.6 (the engine status bar of cl.csqc_vidvars.drawenginesbar is not
-- ported: Xonotic's CSQC never enables it; the crosshair and the prydon cursor run as in C)
function sbar.Sbar_Draw()
	local pic
	local cl = client.cl :: any

	if cl.csqc_vidvars.drawenginesbar then --[515]: csqc drawsbar
		notPorted("sbar.c Sbar_Draw engine status bar (cl.csqc_vidvars.drawenginesbar)")
	end

	local conw = cvo("vid_conwidth", "640").integer
	local conh = cvo("vid_conheight", "480").integer
	local crosshair = cvo("crosshair", "0").integer
	if
		cl.csqc_vidvars.drawcrosshair
		and crosshair >= 1
		and cl.intermission == 0
		and cvo("r_letterbox", "0").value == 0
	then
		gl_draw.ensure()
		pic = gl_draw.Draw_CachePic("gfx/crosshair" .. crosshair)
		local cs = cvo("crosshair_size", "1").value
		local pw, ph = R(pic.width * cs), R(pic.height * cs)
		gl_draw.DrawQ_Pic(
			R(R(conw - pw) * 0.5),
			R(R(conh - ph) * 0.5),
			pic,
			pw,
			ph,
			cvo("crosshair_color_red", "1").value,
			cvo("crosshair_color_green", "0").value,
			cvo("crosshair_color_blue", "0").value,
			cvo("crosshair_color_alpha", "1").value,
			0
		)
	end

	local prydon = cvo("cl_prydoncursor", "0").integer
	if prydon > 0 then
		gl_draw.ensure()
		local cs = (cl.cmd and cl.cmd.cursor_screen) or { 0, 0, 0 }
		gl_draw.DrawQ_Pic(
			R((R(cs[1] + 1) * 0.5) * conw),
			R((R(cs[2] + 1) * 0.5) * conh),
			gl_draw.Draw_CachePic(string.format("gfx/prydoncursor%03d", prydon)),
			0,
			0,
			1,
			1,
			1,
			1,
			0
		)
	end
end
sbar.Sbar_PrintScoreboardItem = stub("Sbar_PrintScoreboardItem")
sbar.Sbar_DeathmatchOverlay = stub("Sbar_DeathmatchOverlay")
sbar.Sbar_MiniDeathmatchOverlay = stub("Sbar_MiniDeathmatchOverlay")
sbar.Sbar_TeamColorCompare = stub("Sbar_TeamColorCompare")
sbar.Sbar_Score = stub("Sbar_Score")
sbar.Sbar_IntermissionOverlay = stub("Sbar_IntermissionOverlay")
sbar.Sbar_FinaleOverlay = stub("Sbar_FinaleOverlay")

-- Render_Init's Sbar_Init has not run in this host (cvars reset): run it first
local function ensure()
	if not cvar.Cvar_FindVar("showfps") then
		sbar.Sbar_Init()
	end
end
sbar.ensure = ensure

-- sets the clvm_cmds hooks (also done when this module loads: engine/cl_screen.luau loads it with the client)
function sbar.install()
	local clvm_cmds = require("./clvm_cmds") :: any
	clvm_cmds.hooks.Sbar_SortFrags = function()
		ensure()
		sbar.Sbar_SortFrags()
	end
	clvm_cmds.hooks.Sbar_GetSortedPlayerIndex = sbar.Sbar_GetSortedPlayerIndex
end

sbar.install()

return sbar
