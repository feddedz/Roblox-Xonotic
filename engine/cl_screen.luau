--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces cl_screen.c; GPLv2 or later, see engine/cvar.luau)
]]
--[[
	Port of cl_screen.c @xonotic-v0.8.6, the frame path: the cvars of the file (CL_SCREEN_CVARS, generated from
	CL_Screen_Init, registered in C order by CL_Screen_Init), R_TimeReport / R_TimeReport_BeginFrame, SCR_SizeUp_f,
	SCR_SizeDown_f, CL_Screen_Shutdown, CL_Screen_Init, R_ClearScreen (the GL clear: render.backend), SCR_DrawScreen,
	R_Stereo_ColorMasking, R_Stereo_Active, CL_UpdateScreen, CL_Screen_NewMap.
	SCR_DrawScreen decides r_refdef.view (viewport size, perspective, frustum_x / frustum_y from fov and viewzoom,
	ortho_x / ortho_y) and runs csprogs.CL_VM_UpdateView (the client QuakeC draws the 3D view and the HUD) or, without
	CSQC, CL_UpdateEntityShading + render.R_RenderView.
	The 2D parts and the other subsystems it calls go through cl_screen.hooks.<C name>, then the module that owns
	the C file when it exists (engine/sbar.luau: Sbar_Draw, Sbar_ShowFPS, Sbar_ShowFPS_Update; engine/gl_draw.luau:
	Draw_Frame, DrawQ_Finish), else log `NOT YET PORTED: <name>` once: Con_DrawNotify, SCR_DrawNet, SCR_DrawTurtle,
	SCR_DrawPause, SHOWLMP_drawall, SCR_CheckDrawCenterString, SCR_DrawNetGraph, MR_Draw (menu), CL_DrawVideo,
	R_Shadow_EditLights_DrawSelectedLightProperties, SCR_DrawConsole, SCR_DrawBrand, SCR_DrawInfobar,
	SCR_DrawTouchscreenOverlay, R_TimeReport_EndFrame (r_speeds display), SCR_SetUpToDrawConsole, SCR_CaptureVideo,
	SCR_ScreenShot (timedemo screenshots). VID_SetMouse is engine/vid_shared.luau's. The GL calls are render.backend hooks: R_FrameData_NewFrame,
	R_BufferData_NewFrame, R_HDR_UpdateIrisAdaptation(point), R_ClearScreen(fogcolor), R_Mesh_Start, R_Mesh_Finish,
	VID_Finish (the qglDrawBuffer / dither / stipple / viewport / scissor state is the backend's).
	NOT YET PORTED here (not the frame path): the centerprint, net graph, loading screen, console drawing,
	screenshot / envmap / video capture code; their commands are registered as stubs that log `NOT YET PORTED:
	command <name>`.
]]
local client = require("./client")
local cmd = require("./cmd")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local libc = require("./_port/libc")
local libm = require("./_port/libm")

local cl_screen = {}

local R = f32.round
local toint = libc.toint
local band = bit32.band
local CVAR_SAVE = cvar.CVAR_SAVE
local M_PI = 3.14159265358979323846 -- mathlib.h L28
local GL_FRONT, GL_BACK = 0x0404, 0x0405 -- glquake.h
local key_game, key_message = 0, 1 -- keys.h keydest_t
local KEY_CONSOLEACTIVE_FORCED = 4 -- keys.h

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end
-- a module that another port writes (engine/sbar.luau, engine/gl_draw.luau): nil while it is missing
local optmods: { [string]: any } = {}
local function optmod(name: string): any
	local m = optmods[name]
	if m == nil then
		local ok, mod = pcall(require :: any, "./" .. name)
		m = if ok and type(mod) == "table" then mod else false
		optmods[name] = m
	end
	return if m then m else nil
end

-- the functions of other C files the frame path calls (see the header)
cl_screen.hooks = {} :: { [string]: any }
local OWNER: { [string]: string } = {
	Sbar_Draw = "sbar",
	Sbar_ShowFPS = "sbar",
	Sbar_ShowFPS_Update = "sbar",
	Draw_Frame = "gl_draw",
	DrawQ_Finish = "gl_draw",
}
local function hook(name: string, where: string, ...: any): any
	local f = cl_screen.hooks[name]
	if not f and OWNER[name] then
		local m = optmod(OWNER[name])
		f = m and m[name]
	end
	if f then
		return f(...)
	end
	notPorted(name .. " (" .. where .. ")")
	return nil
end

local function RENDER(): any
	return lazy("render")
end
local function cvval(name: string, dflt: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.value else dflt
end
local function cvint(name: string, dflt: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.integer else dflt
end
local function cvstr(name: string, dflt: string): string
	local v = cvar.Cvar_FindVar(name)
	return if v then v.string.str else dflt
end

--[[
	cl_screen.c cvars: CL_Screen_Init's registrations in C order { C variable, flags, name, default, description }
	(GENERATED from cl_screen.c CL_Screen_Init by a one-off script; CONFIG_MENU and CONFIG_VIDEO_CAPTURE are defined
	in the client build, makefile.inc L178). Registered into host.cv by C variable name.
]]
cl_screen.CL_SCREEN_CVARS = {
	{ "scr_fov", CVAR_SAVE, "fov", "90", "field of vision, 1-170 degrees, default 90, some players use 110-130" },
	{
		"scr_viewsize",
		CVAR_SAVE,
		"viewsize",
		"100",
		"how large the view should be, 110 disables inventory bar, 120 disables status bar",
	},
	{ "scr_conalpha", CVAR_SAVE, "scr_conalpha", "1", "opacity of console background gfx/conback" },
	{
		"scr_conalphafactor",
		CVAR_SAVE,
		"scr_conalphafactor",
		"1",
		"opacity of console background gfx/conback relative to scr_conalpha; when 0, gfx/conback is not drawn",
	},
	{
		"scr_conalpha2factor",
		CVAR_SAVE,
		"scr_conalpha2factor",
		"0",
		"opacity of console background gfx/conback2 relative to scr_conalpha; when 0, gfx/conback2 is not drawn",
	},
	{
		"scr_conalpha3factor",
		CVAR_SAVE,
		"scr_conalpha3factor",
		"0",
		"opacity of console background gfx/conback3 relative to scr_conalpha; when 0, gfx/conback3 is not drawn",
	},
	{ "scr_conscroll_x", CVAR_SAVE, "scr_conscroll_x", "0", "scroll speed of gfx/conback in x direction" },
	{ "scr_conscroll_y", CVAR_SAVE, "scr_conscroll_y", "0", "scroll speed of gfx/conback in y direction" },
	{ "scr_conscroll2_x", CVAR_SAVE, "scr_conscroll2_x", "0", "scroll speed of gfx/conback2 in x direction" },
	{ "scr_conscroll2_y", CVAR_SAVE, "scr_conscroll2_y", "0", "scroll speed of gfx/conback2 in y direction" },
	{ "scr_conscroll3_x", CVAR_SAVE, "scr_conscroll3_x", "0", "scroll speed of gfx/conback3 in x direction" },
	{ "scr_conscroll3_y", CVAR_SAVE, "scr_conscroll3_y", "0", "scroll speed of gfx/conback3 in y direction" },
	{
		"scr_conbrightness",
		CVAR_SAVE,
		"scr_conbrightness",
		"1",
		"brightness of console background (0 = black, 1 = image)",
	},
	{
		"scr_conforcewhiledisconnected",
		0,
		"scr_conforcewhiledisconnected",
		"1",
		"forces fullscreen console while disconnected",
	},
	{ "scr_menuforcewhiledisconnected", 0, "scr_menuforcewhiledisconnected", "0", "forces menu while disconnected" },
	{
		"scr_loadingscreen_background",
		0,
		"scr_loadingscreen_background",
		"0",
		"show the last visible background during loading screen (costs one screenful of video memory)",
	},
	{ "scr_loadingscreen_scale", 0, "scr_loadingscreen_scale", "1", "scale factor of the background" },
	{ "scr_loadingscreen_scale_base", 0, "scr_loadingscreen_scale_base", "0", "0 = console pixels, 1 = video pixels" },
	{
		"scr_loadingscreen_scale_limit",
		0,
		"scr_loadingscreen_scale_limit",
		"0",
		"0 = no limit, 1 = until first edge hits screen edge, 2 = until last edge hits screen edge, 3 = until width hits screen width, 4 = until height hits screen height",
	},
	{
		"scr_loadingscreen_picture",
		CVAR_SAVE,
		"scr_loadingscreen_picture",
		"gfx/loading",
		"picture shown during loading",
	},
	{
		"scr_loadingscreen_count",
		0,
		"scr_loadingscreen_count",
		"1",
		"number of loading screen files to use randomly (named loading.tga, loading2.tga, loading3.tga, ...)",
	},
	{
		"scr_loadingscreen_firstforstartup",
		0,
		"scr_loadingscreen_firstforstartup",
		"0",
		"remove loading.tga from random scr_loadingscreen_count selection and only display it on client startup, 0 = normal, 1 = firstforstartup",
	},
	{
		"scr_loadingscreen_barcolor",
		0,
		"scr_loadingscreen_barcolor",
		"0 0 1",
		"rgb color of loadingscreen progress bar",
	},
	{
		"scr_loadingscreen_barheight",
		0,
		"scr_loadingscreen_barheight",
		"8",
		"the height of the loadingscreen progress bar",
	},
	{
		"scr_loadingscreen_maxfps",
		0,
		"scr_loadingscreen_maxfps",
		"10",
		"restrict maximal FPS for loading screen so it will not update very often (this will make lesser loading times on a maps loading large number of models)",
	},
	{ "scr_infobar_height", 0, "scr_infobar_height", "8", "the height of the infobar items" },
	{ "scr_showram", CVAR_SAVE, "showram", "1", "show ram icon if low on surface cache memory (not used)" },
	{ "scr_showturtle", CVAR_SAVE, "showturtle", "0", "show turtle icon when framerate is too low" },
	{ "scr_showpause", CVAR_SAVE, "showpause", "1", "show pause icon when game is paused" },
	{
		"scr_showbrand",
		0,
		"showbrand",
		"0",
		"shows gfx/brand.tga in a corner of the screen (different values select different positions, including centered)",
	},
	{ "scr_centertime", 0, "scr_centertime", "2", "how long centerprint messages show" },
	{
		"scr_printspeed",
		0,
		"scr_printspeed",
		"0",
		"speed of intermission printing (episode end texts), a value of 0 disables the slow printing",
	},
	{ "vid_conwidth", CVAR_SAVE, "vid_conwidth", "640", "virtual width of 2D graphics system" },
	{ "vid_conheight", CVAR_SAVE, "vid_conheight", "480", "virtual height of 2D graphics system" },
	{
		"vid_pixelheight",
		CVAR_SAVE,
		"vid_pixelheight",
		"1",
		"adjusts vertical field of vision to account for non-square pixels (1280x1024 on a CRT monitor for example)",
	},
	{ "scr_screenshot_jpeg", CVAR_SAVE, "scr_screenshot_jpeg", "1", "save jpeg instead of targa" },
	{ "scr_screenshot_jpeg_quality", CVAR_SAVE, "scr_screenshot_jpeg_quality", "0.9", "image quality of saved jpeg" },
	{ "scr_screenshot_png", CVAR_SAVE, "scr_screenshot_png", "0", "save png instead of targa" },
	{
		"scr_screenshot_gammaboost",
		CVAR_SAVE,
		"scr_screenshot_gammaboost",
		"1",
		"gamma correction on saved screenshots and videos, 1.0 saves unmodified images",
	},
	{
		"scr_screenshot_name_in_mapdir",
		CVAR_SAVE,
		"scr_screenshot_name_in_mapdir",
		"0",
		"if set to 1, screenshots are placed in a subdirectory named like the map they are from",
	},
	{
		"scr_screenshot_alpha",
		0,
		"scr_screenshot_alpha",
		"0",
		"try to write an alpha channel to screenshots (debugging feature)",
	},
	{
		"scr_screenshot_timestamp",
		CVAR_SAVE,
		"scr_screenshot_timestamp",
		"1",
		"use a timestamp based number of the type YYYYMMDDHHMMSSsss instead of sequential numbering",
	},
	{
		"cl_capturevideo",
		0,
		"cl_capturevideo",
		"0",
		"enables saving of video to a .avi file using uncompressed I420 colorspace and PCM audio, note that scr_screenshot_gammaboost affects the brightness of the output)",
	},
	{
		"cl_capturevideo_demo_stop",
		CVAR_SAVE,
		"cl_capturevideo_demo_stop",
		"1",
		"automatically stops video recording when demo ends",
	},
	{
		"cl_capturevideo_printfps",
		CVAR_SAVE,
		"cl_capturevideo_printfps",
		"1",
		"prints the frames per second captured in capturevideo (is only written to the log file, not to the console, as that would be visible on the video)",
	},
	{
		"cl_capturevideo_width",
		CVAR_SAVE,
		"cl_capturevideo_width",
		"0",
		"scales all frames to this resolution before saving the video",
	},
	{
		"cl_capturevideo_height",
		CVAR_SAVE,
		"cl_capturevideo_height",
		"0",
		"scales all frames to this resolution before saving the video",
	},
	{
		"cl_capturevideo_realtime",
		0,
		"cl_capturevideo_realtime",
		"0",
		"causes video saving to operate in realtime (mostly useful while playing, not while capturing demos), this can produce a much lower quality video due to poor sound/video sync and will abort saving if your machine stalls for over a minute",
	},
	{
		"cl_capturevideo_fps",
		CVAR_SAVE,
		"cl_capturevideo_fps",
		"30",
		"how many frames per second to save (29.97 for NTSC, 30 for typical PC video, 15 can be useful)",
	},
	{
		"cl_capturevideo_nameformat",
		CVAR_SAVE,
		"cl_capturevideo_nameformat",
		"dpvideo",
		"prefix for saved videos (the date is encoded using strftime escapes)",
	},
	{
		"cl_capturevideo_number",
		CVAR_SAVE,
		"cl_capturevideo_number",
		"1",
		"number to append to video filename, incremented each time a capture begins",
	},
	{
		"cl_capturevideo_ogg",
		CVAR_SAVE,
		"cl_capturevideo_ogg",
		"1",
		"save captured video data as Ogg/Vorbis/Theora streams",
	},
	{
		"cl_capturevideo_framestep",
		CVAR_SAVE,
		"cl_capturevideo_framestep",
		"1",
		"when set to n >= 1, render n frames to capture one (useful for motion blur like effects)",
	},
	{
		"r_letterbox",
		0,
		"r_letterbox",
		"0",
		"reduces vertical height of view to simulate a letterboxed movie effect (can be used by mods for cutscenes)",
	},
	{
		"r_stereo_separation",
		0,
		"r_stereo_separation",
		"4",
		"separation distance of eyes in the world (negative values are only useful for cross-eyed viewing)",
	},
	{
		"r_stereo_sidebyside",
		0,
		"r_stereo_sidebyside",
		"0",
		"side by side views for those who can't afford glasses but can afford eye strain (note: use a negative r_stereo_separation if you want cross-eyed viewing)",
	},
	{
		"r_stereo_horizontal",
		0,
		"r_stereo_horizontal",
		"0",
		"aspect skewed side by side view for special decoder/display hardware",
	},
	{
		"r_stereo_vertical",
		0,
		"r_stereo_vertical",
		"0",
		"aspect skewed top and bottom view for special decoder/display hardware",
	},
	{
		"r_stereo_redblue",
		0,
		"r_stereo_redblue",
		"0",
		"red/blue anaglyph stereo glasses (note: most of these glasses are actually red/cyan, try that one too)",
	},
	{
		"r_stereo_redcyan",
		0,
		"r_stereo_redcyan",
		"0",
		"red/cyan anaglyph stereo glasses, the kind given away at drive-in movies like Creature From The Black Lagoon In 3D",
	},
	{
		"r_stereo_redgreen",
		0,
		"r_stereo_redgreen",
		"0",
		"red/green anaglyph stereo glasses (for those who don't mind yellow)",
	},
	{
		"r_stereo_angle",
		0,
		"r_stereo_angle",
		"0",
		"separation angle of eyes (makes the views look different directions, as an example, 90 gives a 90 degree separation where the views are 45 degrees left and 45 degrees right)",
	},
	{ "scr_stipple", 0, "scr_stipple", "0", "interlacing-like stippling of the display" },
	{ "scr_refresh", 0, "scr_refresh", "1", "allows you to completely shut off rendering for benchmarking purposes" },
	{
		"shownetgraph",
		CVAR_SAVE,
		"shownetgraph",
		"0",
		"shows a graph of packet sizes and other information, 0 = off, 1 = show client netgraph, 2 = show client and server netgraphs (when hosting a server)",
	},
	{
		"cl_demo_mousegrab",
		0,
		"cl_demo_mousegrab",
		"0",
		"Allows reading the mouse input while playing demos. Useful for camera mods developed in csqc. (0: never, 1: always)",
	},
	{
		"timedemo_screenshotframelist",
		0,
		"timedemo_screenshotframelist",
		"",
		"when performing a timedemo, take screenshots of each frame in this space-separated list - example: 1 201 401",
	},
	{ "vid_touchscreen_outlinealpha", 0, "vid_touchscreen_outlinealpha", "0", "opacity of touchscreen area outlines" },
	{ "vid_touchscreen_overlayalpha", 0, "vid_touchscreen_overlayalpha", "0.25", "opacity of touchscreen area icons" },
	{ "r_speeds_graph", CVAR_SAVE, "r_speeds_graph", "0", "display a graph of renderer statistics " },
	{
		"r_speeds_graph_filter[0]",
		CVAR_SAVE,
		"r_speeds_graph_filter_r",
		"timedelta",
		"Red - display the specified renderer statistic",
	},
	{
		"r_speeds_graph_filter[1]",
		CVAR_SAVE,
		"r_speeds_graph_filter_g",
		"batch_batches",
		"Green - display the specified renderer statistic",
	},
	{
		"r_speeds_graph_filter[2]",
		CVAR_SAVE,
		"r_speeds_graph_filter_b",
		"batch_triangles",
		"Blue - display the specified renderer statistic",
	},
	{
		"r_speeds_graph_filter[3]",
		CVAR_SAVE,
		"r_speeds_graph_filter_y",
		"fast_triangles",
		"Yellow - display the specified renderer statistic",
	},
	{
		"r_speeds_graph_filter[4]",
		CVAR_SAVE,
		"r_speeds_graph_filter_c",
		"copytriangles_triangles",
		"Cyan - display the specified renderer statistic",
	},
	{
		"r_speeds_graph_filter[5]",
		CVAR_SAVE,
		"r_speeds_graph_filter_m",
		"dynamic_triangles",
		"Magenta - display the specified renderer statistic",
	},
	{
		"r_speeds_graph_filter[6]",
		CVAR_SAVE,
		"r_speeds_graph_filter_w",
		"animcache_shade_vertices",
		"White - display the specified renderer statistic",
	},
	{
		"r_speeds_graph_filter[7]",
		CVAR_SAVE,
		"r_speeds_graph_filter_o",
		"animcache_shape_vertices",
		"Orange - display the specified renderer statistic",
	},
	{
		"r_speeds_graph_length",
		CVAR_SAVE,
		"r_speeds_graph_length",
		"1024",
		"number of frames in statistics graph, can be from 4 to 8192",
	},
	{
		"r_speeds_graph_seconds",
		CVAR_SAVE,
		"r_speeds_graph_seconds",
		"2",
		"number of seconds in graph, can be from 0.1 to 120",
	},
	{ "r_speeds_graph_x", CVAR_SAVE, "r_speeds_graph_x", "0", "position of graph" },
	{ "r_speeds_graph_y", CVAR_SAVE, "r_speeds_graph_y", "0", "position of graph" },
	{ "r_speeds_graph_width", CVAR_SAVE, "r_speeds_graph_width", "256", "size of graph" },
	{ "r_speeds_graph_height", CVAR_SAVE, "r_speeds_graph_height", "128", "size of graph" },
	{
		"r_speeds_graph_maxtimedelta",
		CVAR_SAVE,
		"r_speeds_graph_maxtimedelta",
		"16667",
		"maximum timedelta to display in the graph (this value will be the top line)",
	},
	{
		"r_speeds_graph_maxdefault",
		CVAR_SAVE,
		"r_speeds_graph_maxdefault",
		"100",
		"if the minimum and maximum observed values are closer than this, use this value as the graph range (keeps small numbers from being big graphs)",
	},
} :: { { any } }

-- cl_screen.c globals
cl_screen.scr_initialized = false -- qboolean scr_initialized (L120)
cl_screen.scr_con_current = 0 -- float scr_con_current (L122)
cl_screen.r_stereo_side = 0 -- int r_stereo_side (L2106)
cl_screen.sb_lines = 0 -- int sb_lines (sbar.c L97; set here by CL_UpdateScreen)
cl_screen.r_speeds_timestring = "" -- char r_speeds_timestring[4096] (L931)
cl_screen.speedstringcount = 0
cl_screen.r_timereport_active = false -- int r_timereport_active (L932)
cl_screen.r_timereport_temp, cl_screen.r_timereport_current, cl_screen.r_timereport_start = 0, 0, 0 -- (L933)
cl_screen.r_speeds_longestitem = 0 -- (L934)
local cl_updatescreen_quality = 1 -- static double (L2688)
local drawscreenstart = 0.0 -- static double, CL_UpdateScreen (L2692)

local function Sys_DirtyTime(): number
	return lazy("prvm_cmds").Sys_DirtyTime()
end

-- port: cl_screen.c R_TimeReport L936-969 @xonotic-v0.8.6 (GL_Finish: the backend's, only with r_speeds 2)
function cl_screen.R_TimeReport(desc: string)
	local tempbuf
	local length
	local t

	if cvint("r_speeds", 0) < 2 or not cl_screen.r_timereport_active then
		return
	end

	if cvint("r_speeds", 0) == 2 then
		RENDER().callbackend("GL_Finish")
	end
	cl_screen.r_timereport_temp = cl_screen.r_timereport_current
	cl_screen.r_timereport_current = Sys_DirtyTime()
	t = toint((cl_screen.r_timereport_current - cl_screen.r_timereport_temp) * 1000000.0 + 0.5)

	tempbuf = libc.snprintf(256, "%8i %s", t, desc)
	length = #tempbuf
	if cl_screen.r_speeds_longestitem < length then
		cl_screen.r_speeds_longestitem = length
	end
	while length < cl_screen.r_speeds_longestitem do
		tempbuf ..= " "
		length += 1
	end

	if cl_screen.speedstringcount + length > (cvint("vid_conwidth", 640) // 8) then
		cl_screen.r_speeds_timestring ..= "\n"
		cl_screen.speedstringcount = 0
	end
	cl_screen.r_speeds_timestring = string.sub(cl_screen.r_speeds_timestring .. tempbuf, 1, 4095)
	cl_screen.speedstringcount += length
end

-- port: cl_screen.c R_TimeReport_BeginFrame L971-983 @xonotic-v0.8.6
local function R_TimeReport_BeginFrame()
	cl_screen.speedstringcount = 0
	cl_screen.r_speeds_timestring = ""
	cl_screen.r_timereport_active = false
	table.clear(RENDER().r_refdef.stats)

	if cvint("r_speeds", 0) >= 2 then
		cl_screen.r_timereport_active = true
		cl_screen.r_timereport_current = Sys_DirtyTime()
		cl_screen.r_timereport_start = cl_screen.r_timereport_current
	end
end

-- port: cl_screen.c SCR_SizeUp_f L1292-1295 @xonotic-v0.8.6
local function SCR_SizeUp_f()
	cvar.Cvar_SetValue("viewsize", R(cvval("viewsize", 100) + 10))
end

-- port: cl_screen.c SCR_SizeDown_f L1305-1308 @xonotic-v0.8.6
local function SCR_SizeDown_f()
	cvar.Cvar_SetValue("viewsize", R(cvval("viewsize", 100) - 10))
end

-- port: cl_screen.c CL_Screen_Shutdown L1313-1318 @xonotic-v0.8.6
function cl_screen.CL_Screen_Shutdown()
	hook("SCR_CaptureVideo_EndVideo", "cl_screen.c video capture")
end

local function stub(name: string): () -> ()
	return function()
		notPorted("command " .. name)
	end
end

-- port: cl_screen.c CL_Screen_Init L1320-1423 @xonotic-v0.8.6
function cl_screen.CL_Screen_Init()
	local render = RENDER()
	for _, d in cl_screen.CL_SCREEN_CVARS do
		render.RegisterCvar(d)
	end

	-- if we want no console, turn it off here too
	local argv = cmd.com_argv
	for i = 2, #argv do
		if argv[i] == "-noconsole" then
			cvar.Cvar_SetQuick(cvar.Cvar_FindVar("scr_conforcewhiledisconnected"), "0")
			break
		end
	end

	cmd.Cmd_AddCommand("sizeup", SCR_SizeUp_f, "increase view size (increases viewsize cvar)")
	cmd.Cmd_AddCommand("sizedown", SCR_SizeDown_f, "decrease view size (decreases viewsize cvar)")
	cmd.Cmd_AddCommand("screenshot", stub("screenshot"), "takes a screenshot of the next rendered frame")
	cmd.Cmd_AddCommand("envmap", stub("envmap"), "render a cubemap (skybox) of the current scene")
	cmd.Cmd_AddCommand("infobar", stub("infobar"), "display a text in the infobar (usage: infobar expiretime string)")

	notPorted("SCR_CaptureVideo_Ogg_Init (cap_ogg.c)")

	cl_screen.scr_initialized = true
end

-- port: cl_screen.c R_ClearScreen L2084-2104 @xonotic-v0.8.6 (the clear color decision; GL_Clear: the backend)
function cl_screen.R_ClearScreen(fogcolor: boolean)
	local clearcolor
	if cvint("scr_screenshot_alpha", 0) ~= 0 then
		-- clear to transparency (so png screenshots can contain alpha channel, useful for building model pictures)
		clearcolor = { 0, 0, 0, 0 }
	else
		-- clear to opaque black (if we're being composited it might otherwise render as transparent)
		clearcolor = { 0, 0, 0, 1 }
	end
	if fogcolor and cvint("r_fog_clear", 1) ~= 0 then
		RENDER().callbackend("R_UpdateFog")
		local fc = RENDER().r_refdef.fogcolor
		clearcolor[1], clearcolor[2], clearcolor[3] = fc[1], fc[2], fc[3]
	end
	RENDER().callbackend("R_ClearScreen", clearcolor)
end

-- port: cl_screen.c SCR_DrawScreen L2108-2279 @xonotic-v0.8.6
local function SCR_DrawScreen()
	local render = RENDER()
	local r_refdef = render.r_refdef
	local vid = render.vid
	local cls, cl = client.cls, client.cl

	hook("Draw_Frame", "gl_draw.c")

	render.callbackend("R_Mesh_Start")

	render.R_UpdateVariables()

	-- Quake uses clockwise winding, so these are swapped
	r_refdef.view.cullface_front = GL_BACK
	r_refdef.view.cullface_back = GL_FRONT

	if cls.signon == client.SIGNONS then
		local size

		size = R(cvval("viewsize", 100) * (1.0 / 100.0))
		size = if size < 1 then size else 1

		local lb = cvval("r_letterbox", 0)
		lb = if lb >= 0 then (if lb < 100 then lb else 100) else 0 -- bound(0, r_letterbox.value, 100)
		local view = r_refdef.view
		if cvint("r_stereo_sidebyside", 0) ~= 0 then
			view.width = toint(R(vid.width * size) / 2.5)
			view.height = toint(R(vid.height * size) / 2.5 * R(1 - R(lb / 100)))
			view.depth = 1
			view.x = toint((vid.width - view.width * 2.5) * 0.5)
			view.y = toint((vid.height - view.height) / 2)
			view.z = 0
			if cl_screen.r_stereo_side ~= 0 then
				view.x += toint(view.width * 1.5)
			end
		elseif cvint("r_stereo_horizontal", 0) ~= 0 then
			view.width = toint(R(R(vid.width * size) / 2))
			view.height = toint(R(R(vid.height * size) * R(1 - R(lb / 100))))
			view.depth = 1
			view.x = toint((vid.width - view.width * 2.0) / 2)
			view.y = toint((vid.height - view.height) / 2)
			view.z = 0
			if cl_screen.r_stereo_side ~= 0 then
				view.x += view.width
			end
		elseif cvint("r_stereo_vertical", 0) ~= 0 then
			view.width = toint(R(vid.width * size))
			view.height = toint(R(R(R(vid.height * size) * R(1 - R(lb / 100))) / 2))
			view.depth = 1
			view.x = toint((vid.width - view.width) / 2)
			view.y = toint((vid.height - view.height * 2.0) / 2)
			view.z = 0
			if cl_screen.r_stereo_side ~= 0 then
				view.y += view.height
			end
		else
			view.width = toint(R(vid.width * size))
			view.height = toint(R(R(vid.height * size) * R(1 - R(lb / 100))))
			view.depth = 1
			view.x = toint((vid.width - view.width) / 2)
			view.y = toint((vid.height - view.height) / 2)
			view.z = 0
		end

		-- LordHavoc: viewzoom (zoom in for sniper rifles, etc)
		-- LordHavoc: this is designed to produce widescreen fov values
		-- when the screen is wider than 4/3 width/height aspect, to do
		-- this it simply assumes the requested fov is the vertical fov
		-- for a 4x3 display, if the ratio is not 4x3 this makes the fov
		-- higher/lower according to the ratio
		view.useperspective = 1
		view.frustum_y = R(libm.tan(cvval("fov", 90) * M_PI / 360.0) * (3.0 / 4.0) * cl.viewzoom)
		view.frustum_x = R(R(R(view.frustum_y * view.width) / view.height) / cvval("vid_pixelheight", 1))

		view.frustum_x = R(view.frustum_x * r_refdef.frustumscale_x)
		view.frustum_y = R(view.frustum_y * r_refdef.frustumscale_y)
		view.ortho_x = R(libm.atan(view.frustum_x) * (360.0 / M_PI)) -- abused as angle by VM_CL_R_SetView
		view.ortho_y = R(libm.atan(view.frustum_y) * (360.0 / M_PI)) -- abused as angle by VM_CL_R_SetView

		-- if CSQC is loaded, it is required to provide the CSQC_UpdateView function,
		-- and won't render a view if it does not call that.
		if cl.csqc_loaded then
			local d = cl.time - cl.oldtime
			lazy("csprogs").CL_VM_UpdateView(if cl_screen.r_stereo_side ~= 0 then 0.0 else (if 0.0 > d then 0.0 else d))
		else
			lazy("cl_main").CL_UpdateEntityShading()
			render.R_RenderView()
		end
	end

	if
		cvint("r_stereo_sidebyside", 0) == 0
		and cvint("r_stereo_horizontal", 0) == 0
		and cvint("r_stereo_vertical", 0) == 0
	then
		local view = r_refdef.view -- (CL_VM_UpdateView keeps the table, not its members)
		view.width = vid.width
		view.height = vid.height
		view.depth = 1
		view.x = 0
		view.y = 0
		view.z = 0
		view.useperspective = 0
	end

	if cls.timedemo and (cls.td_frames or 0) > 0 and cvstr("timedemo_screenshotframelist", "") ~= "" then
		hook("SCR_ScreenShot", "cl_screen.c timedemo screenshots")
	end

	-- draw 2D stuff
	local keys = lazy("keys")
	if cl_screen.scr_con_current == 0 and band(keys.key_consoleactive, KEY_CONSOLEACTIVE_FORCED) == 0 then
		if (keys.key_dest == key_game or keys.key_dest == key_message) and cvval("r_letterbox", 0) == 0 then
			hook("Con_DrawNotify", "console.c") -- only draw notify in game
		end
	end

	if cls.signon == client.SIGNONS then
		hook("SCR_DrawNet", "cl_screen.c")
		hook("SCR_DrawTurtle", "cl_screen.c")
		hook("SCR_DrawPause", "cl_screen.c")
		if cvval("r_letterbox", 0) == 0 then
			hook("Sbar_Draw", "sbar.c")
		end
		hook("SHOWLMP_drawall", "cl_screen.c")
		hook("SCR_CheckDrawCenterString", "cl_screen.c")
	end
	hook("SCR_DrawNetGraph", "cl_screen.c")
	hook("MR_Draw", "menu.c")
	hook("CL_DrawVideo", "cl_video.c")
	hook("R_Shadow_EditLights_DrawSelectedLightProperties", "r_shadow.c")

	hook("SCR_DrawConsole", "cl_screen.c / console.c")

	hook("SCR_DrawBrand", "cl_screen.c")

	hook("SCR_DrawInfobar", "cl_screen.c")

	hook("SCR_DrawTouchscreenOverlay", "cl_screen.c")

	if cl_screen.r_timereport_active then
		cl_screen.R_TimeReport("2d")
	end

	if cvint("r_speeds", 0) ~= 0 then
		hook("R_TimeReport_EndFrame", "cl_screen.c r_speeds display")
	end
	R_TimeReport_BeginFrame()
	hook("Sbar_ShowFPS", "sbar.c")

	hook("DrawQ_Finish", "gl_draw.c")

	render.callbackend("R_Mesh_Finish")
end

-- port: cl_screen.c R_Stereo_ColorMasking L2670-2673 @xonotic-v0.8.6
function cl_screen.R_Stereo_ColorMasking(): boolean
	return cvint("r_stereo_redblue", 0) ~= 0 or cvint("r_stereo_redgreen", 0) ~= 0 or cvint("r_stereo_redcyan", 0) ~= 0
end

-- port: cl_screen.c R_Stereo_Active L2675-2678 @xonotic-v0.8.6
function cl_screen.R_Stereo_Active(): boolean
	return RENDER().vid.stereobuffer
		or cvint("r_stereo_sidebyside", 0) ~= 0
		or cvint("r_stereo_horizontal", 0) ~= 0
		or cvint("r_stereo_vertical", 0) ~= 0
		or cl_screen.R_Stereo_ColorMasking()
end

-- (unsigned char)(x): x is in 1 .. 255 here
local function uchar(x: number): number
	return band(toint(x), 255)
end

-- port: cl_screen.c CL_UpdateScreen L2689-2957 @xonotic-v0.8.6
function cl_screen.CL_UpdateScreen()
	local render = RENDER()
	local r_refdef = render.r_refdef
	local cl = client.cl
	local cls = client.cls
	local vieworigin = { 0, 0, 0 }
	local drawscreendelta
	local conwidth, conheight

	if drawscreenstart ~= 0 then
		drawscreendelta = Sys_DirtyTime() - drawscreenstart
		local cl_minfps = cvval("cl_minfps", 40)
		if
			cl_minfps > 0
			and (cvint("cl_minfps_force", 0) ~= 0 or not (cls.timedemo or (cls.capturevideo.active and not cls.capturevideo.realtime)))
			and drawscreendelta >= 0
			and drawscreendelta < 60
		then
			-- quality adjustment according to render time
			local actualframetime
			local targetframetime
			local adjust
			local f
			local h

			-- fade lastdrawscreentime
			r_refdef.lastdrawscreentime += (drawscreendelta - r_refdef.lastdrawscreentime) * cvval("cl_minfps_fade", 1)

			-- find actual and target frame times
			actualframetime = r_refdef.lastdrawscreentime
			targetframetime = (1.0 / cl_minfps)

			-- we scale hysteresis by quality
			h = cl_updatescreen_quality * cvval("cl_minfps_qualityhysteresis", 0.05)

			-- calculate adjustment assuming linearity
			f = cl_updatescreen_quality / actualframetime * cvval("cl_minfps_qualitymultiply", 0.2)
			adjust = (targetframetime - actualframetime) * f

			-- one sided hysteresis
			if adjust > 0 then
				local a = adjust - h
				adjust = if 0 > a then 0 else a
			end

			-- don't adjust too much at once
			local stepmax = cvval("cl_minfps_qualitystepmax", 0.1)
			adjust = if adjust >= -stepmax then (if adjust < stepmax then adjust else stepmax) else -stepmax

			-- adjust!
			cl_updatescreen_quality += adjust
			local qmin = cvval("cl_minfps_qualitymin", 0.25)
			qmin = if 0.01 > qmin then 0.01 else qmin
			local qmax = cvval("cl_minfps_qualitymax", 1)
			cl_updatescreen_quality = if cl_updatescreen_quality >= qmin
				then (if cl_updatescreen_quality < qmax then cl_updatescreen_quality else qmax)
				else qmin
		else
			cl_updatescreen_quality = 1
			r_refdef.lastdrawscreentime = 0
		end
	end

	drawscreenstart = Sys_DirtyTime()

	hook("Sbar_ShowFPS_Update", "sbar.c")

	if not cl_screen.scr_initialized or cvint("scr_refresh", 1) == 0 then -- (con_initialized: Con_Init has run)
		return -- not initialized yet
	end

	-- loadingscreendone = false; (the loading screen is not ported)

	-- if(IS_NEXUIZ_DERIVED(gamemode))
	do
		-- play a bit with the palette (experimental)
		local e = 2.718281828459045 -- exp(1.0f)
		local pc, sc = render.palette_rgb_pantscolormap[15], render.palette_rgb_shirtcolormap[15]
		pc[1] = uchar(128 + 127 * libm.sin(cl.time / e + 0.0 * M_PI / 3.0))
		pc[2] = uchar(128 + 127 * libm.sin(cl.time / e + 2.0 * M_PI / 3.0))
		pc[3] = uchar(128 + 127 * libm.sin(cl.time / e + 4.0 * M_PI / 3.0))
		sc[1] = uchar(128 + 127 * libm.sin(cl.time / M_PI + 5.0 * M_PI / 3.0))
		sc[2] = uchar(128 + 127 * libm.sin(cl.time / M_PI + 3.0 * M_PI / 3.0))
		sc[3] = uchar(128 + 127 * libm.sin(cl.time / M_PI + 1.0 * M_PI / 3.0))
		local ps, ss = render.palette_rgb_pantsscoreboard[15], render.palette_rgb_shirtscoreboard[15]
		ps[1], ps[2], ps[3] = pc[1], pc[2], pc[3]
		ss[1], ss[2], ss[3] = sc[1], sc[2], sc[3]
	end

	if render.vid_hidden then
		render.callbackend("VID_Finish")
		return
	end

	local cw, ch = cvval("vid_conwidth", 640), cvval("vid_conheight", 480)
	conwidth = R(if cw >= 160 then (if cw < 32768 then cw else 32768) else 160)
	conheight = R(if ch >= 90 then (if ch < 24576 then ch else 24576) else 90)
	if cw ~= conwidth then
		cvar.Cvar_SetValue("vid_conwidth", conwidth)
	end
	if ch ~= conheight then
		cvar.Cvar_SetValue("vid_conheight", conheight)
	end

	-- bound viewsize
	if cvval("viewsize", 100) < 30 then
		cvar.Cvar_Set("viewsize", "30")
	end
	if cvval("viewsize", 100) > 120 then
		cvar.Cvar_Set("viewsize", "120")
	end

	-- bound field of view
	if cvval("fov", 90) < 1 then
		cvar.Cvar_Set("fov", "1")
	end
	if cvval("fov", 90) > 170 then
		cvar.Cvar_Set("fov", "170")
	end

	-- intermission is always full screen
	if cl.intermission ~= 0 then
		cl_screen.sb_lines = 0
	else
		local vs = cvval("viewsize", 100)
		if vs >= 120 then
			cl_screen.sb_lines = 0 -- no status bar at all
		elseif vs >= 110 then
			cl_screen.sb_lines = 24 -- no inventory
		else
			cl_screen.sb_lines = 24 + 16 + 8
		end
	end

	render.callbackend("R_FrameData_NewFrame")
	render.callbackend("R_BufferData_NewFrame")

	lazy("prvm_cmds").Matrix4x4_OriginFromMatrix(r_refdef.view.matrix, vieworigin)
	render.callbackend("R_HDR_UpdateIrisAdaptation", vieworigin)

	r_refdef.view.colormask[1] = 1
	r_refdef.view.colormask[2] = 1
	r_refdef.view.colormask[3] = 1

	hook("SCR_SetUpToDrawConsole", "cl_screen.c console")

	-- qglDrawBuffer / dithering, R_Viewport_InitOrtho(vid_conwidth x vid_conheight) / R_SetViewport /
	-- GL_ScissorTest / GL_ColorMask / GL_DepthMask: the backend's 2D setup
	cl_screen.R_ClearScreen(false)
	r_refdef.view.clear = false
	r_refdef.view.isoverlay = false

	-- calculate r_refdef.view.quality
	r_refdef.view.quality = R(cl_updatescreen_quality)

	if cvint("scr_stipple", 0) ~= 0 then
		notPorted("scr_stipple (qglPolygonStipple)")
	end

	if cl_screen.R_Stereo_Active() then
		cl_screen.r_stereo_side = 0

		if cl_screen.R_Stereo_ColorMasking() then
			r_refdef.view.colormask[1] = 1
			r_refdef.view.colormask[2] = 0
			r_refdef.view.colormask[3] = 0
		end

		SCR_DrawScreen()

		cl_screen.r_stereo_side = 1
		r_refdef.view.clear = true

		if cl_screen.R_Stereo_ColorMasking() then
			r_refdef.view.colormask[1] = 0
			r_refdef.view.colormask[2] = if cvint("r_stereo_redcyan", 0) ~= 0
					or cvint("r_stereo_redgreen", 0) ~= 0
				then 1
				else 0
			r_refdef.view.colormask[3] = if cvint("r_stereo_redcyan", 0) ~= 0
					or cvint("r_stereo_redblue", 0) ~= 0
				then 1
				else 0
		end

		SCR_DrawScreen()
		cl_screen.r_stereo_side = 0
	else
		cl_screen.r_stereo_side = 0
		SCR_DrawScreen()
	end

	-- CONFIG_VIDEO_CAPTURE
	if cls.capturevideo.active then
		hook("SCR_CaptureVideo", "cl_screen.c video capture")
	end

	-- (qglFlush: the backend's)
	do
		local keys = lazy("keys")
		local vid_shared = lazy("vid_shared")
		local VID_SetMouse = vid_shared.VID_SetMouse
		local fullscreen = render.vid.fullscreen
		local vid_mouse, vid_touchscreen = cvint("vid_mouse", 1) ~= 0, cvint("vid_touchscreen", 0) ~= 0
		local in_client_mouse = vid_shared.in_client_mouse
		if not lazy("host").vid_activewindow then
			VID_SetMouse(false, false, false)
		elseif keys.key_consoleactive ~= 0 then
			VID_SetMouse(fullscreen, false, false)
		elseif keys.key_dest == keys.key_menu_grabbed then
			VID_SetMouse(true, vid_mouse and not in_client_mouse and not vid_touchscreen, not vid_touchscreen)
		elseif keys.key_dest == keys.key_menu then
			VID_SetMouse(fullscreen, vid_mouse and not in_client_mouse and not vid_touchscreen, not vid_touchscreen)
		else
			VID_SetMouse(
				fullscreen,
				vid_mouse
					and not cl.csqc_wantsmousemove
					and cvint("cl_prydoncursor", 0) <= 0
					and (not cls.demoplayback or cvint("cl_demo_mousegrab", 0) ~= 0)
					and not vid_touchscreen,
				not vid_touchscreen
			)
		end
	end

	render.callbackend("VID_Finish")
end

-- port: cl_screen.c CL_Screen_NewMap L2959-2961 @xonotic-v0.8.6
function cl_screen.CL_Screen_NewMap() end

-- the zeroed statics of a fresh process (tests)
function cl_screen.reset_state()
	cl_screen.scr_initialized = false
	cl_screen.r_stereo_side = 0
	cl_screen.r_timereport_active = false
	cl_updatescreen_quality = 1
	drawscreenstart = 0.0
end

return cl_screen
