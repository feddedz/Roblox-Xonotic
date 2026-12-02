--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces vid_shared.c / vid_sdl.c; GPLv2 or later, see
engine/cvar.luau. vid_shared.c carries no notice of its own; vid_sdl.c is GPLv2 or later.)
]]
--[[
	Port of the device-independent input part of vid_shared.c @xonotic-v0.8.6 and of vid_sdl.c's input code
	above the SDL calls:
	  * vid_shared.c: the globals in_client_mouse / vid_joystate / vid_joybuttontimer, the cvars VID_Shared_Init
	    registers (all of them, into host.cv like the other client modules), Force_CenterView_f, the joystick
	    logic VID_JoyState_GetAxis / VID_JoyBlockEmulatedKeys / VID_Shared_BuildJoyState_Begin (the non-WIN32
	    build: no XInput) / VID_Shared_BuildJoyState_Finish / VID_KeyEventForButton / VID_ApplyJoyState /
	    VID_Shared_SetJoystick, pure logic over a vid_joystate_t table { axis = {[0..15]}, button = {[0..35]},
	    is360 }. VID_Shared_Init takes the SSE_POSSIBLE build with SSE2 (every x86 Xonotic build).
	  * vid_sdl.c: VID_SetMouse, IN_Move (mouse + joystick; the touchscreen branches are NOT YET PORTED),
	    VID_BuildJoyState, VID_ShowKeyboard, with the SDL calls going to vid_shared.backend (the platform,
	    platform/input; nil = log NOT YET PORTED once, values 0 / false):
	      SetRelativeMouseMode(relative) -> boolean  (SDL_SetRelativeMouseMode(...) == 0)
	      ShowCursor(show)                            (SDL_ShowCursor)
	      GetRelativeMouseState() -> (x, y)           (SDL_GetRelativeMouseState: the motion since the last call)
	      GetMouseState() -> (x, y)                   (SDL_GetMouseState: the window position)
	      WarpMouseInWindow(x, y)                     (SDL_WarpMouseInWindow)
	      Joystick() -> { axes: {[0..]: int16}, buttons: {[0..]: 0|1} } | nil   (vid_sdljoystick and its state)
	      HasScreenKeyboardSupport() -> boolean, IsTextInputActive() -> boolean, StartTextInput(), StopTextInput()
	The mouse globals in_mouse_x / in_mouse_y / in_windowmouse_x / in_windowmouse_y of vid_shared.c live in
	engine/cl_input.luau (their reader); vid_activewindow is engine/host.luau's, vid is engine/render.luau's.
	NOT YET PORTED (log when reached): the GL / video mode / gamma parts of vid_shared.c (VID_Restart_f,
	VID_Mode, VID_UpdateGamma, ...: the renderer's), IN_Move_TouchScreen_Quake / _SteelStorm (vid_sdl.c touch).
]]
local cmd = require("./cmd")
local console = require("./console")
local cvar = require("./cvar")
local libc = require("./_port/libc")
local R = require("./_port/f32").round

local vid_shared = {}

local band = bit32.band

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

-- the platform's device functions (see the header)
vid_shared.backend = {} :: { [string]: any }
-- With no input backend installed the calls below stand for a pointer device that exists but never moves: the
-- cursor stays where the last SDL_WarpMouseInWindow put it, relative motion is 0, relative mode is refused
-- (SDL_SetRelativeMouseMode != 0). Without this IN_Move's stick path (x - win_half_width after the warp) would
-- read the cursor at (0, 0) every frame = a constant drag towards the top left corner.
local nodevice_x, nodevice_y = 0, 0
local function dev(name: string, ...: any): ...any
	local f = vid_shared.backend[name]
	if f then
		return f(...)
	end
	notPorted("vid_shared.backend." .. name .. " (vid_sdl.c SDL input)")
	if name == "WarpMouseInWindow" then
		nodevice_x, nodevice_y = ...
		return nil
	elseif name == "GetMouseState" then
		return nodevice_x, nodevice_y
	elseif name == "GetRelativeMouseState" then
		return 0, 0
	elseif name == "SetRelativeMouseMode" then
		return false
	end
	return nil
end

-- vid.h
local MAXJOYAXIS = 16
local MAXJOYBUTTON = 36
-- keys.h
local key_game, key_message, key_console = 0, 1, 4
local KEY_CONSOLEACTIVE_USER = 1

-- AK FIXME -> input_dest
vid_shared.in_client_mouse = true -- qboolean in_client_mouse (L78)

-- cvar_t of vid_shared.c (L93-199): { C variable, flags, name, default, description }, registered by
-- VID_Shared_Init
local CVAR_SAVE, CVAR_READONLY = cvar.CVAR_SAVE, cvar.CVAR_READONLY
local DZ = "deadzone tolerance, suggested values are in the range 0 to 0.01"
local MM = "movement multiplier"
vid_shared.CVARS = {
	{
		"joy_xinputavailable",
		CVAR_READONLY,
		"joy_xinputavailable",
		"0",
		"indicates which devices are being reported by the Windows XInput API (first controller = 1, second = 2, third = 4, fourth = 8, added together)",
	},
	{ "joy_active", CVAR_READONLY, "joy_active", "0", "indicates that a joystick is active (detected and enabled)" },
	{ "joy_detected", CVAR_READONLY, "joy_detected", "0", "number of joysticks detected by engine" },
	{ "joy_enable", CVAR_SAVE, "joy_enable", "0", "enables joystick support" },
	{
		"joy_index",
		0,
		"joy_index",
		"0",
		"selects which joystick to use if you have multiple (0 uses the first controller, 1 uses the second, ...)",
	},
	{ "joy_axisforward", 0, "joy_axisforward", "1", "which joystick axis to query for forward/backward movement" },
	{ "joy_axisside", 0, "joy_axisside", "0", "which joystick axis to query for right/left movement" },
	{ "joy_axisup", 0, "joy_axisup", "-1", "which joystick axis to query for up/down movement" },
	{ "joy_axispitch", 0, "joy_axispitch", "3", "which joystick axis to query for looking up/down" },
	{ "joy_axisyaw", 0, "joy_axisyaw", "2", "which joystick axis to query for looking right/left" },
	{ "joy_axisroll", 0, "joy_axisroll", "-1", "which joystick axis to query for tilting head right/left" },
	{ "joy_deadzoneforward", 0, "joy_deadzoneforward", "0", DZ },
	{ "joy_deadzoneside", 0, "joy_deadzoneside", "0", DZ },
	{ "joy_deadzoneup", 0, "joy_deadzoneup", "0", DZ },
	{ "joy_deadzonepitch", 0, "joy_deadzonepitch", "0", DZ },
	{ "joy_deadzoneyaw", 0, "joy_deadzoneyaw", "0", DZ },
	{ "joy_deadzoneroll", 0, "joy_deadzoneroll", "0", DZ },
	{ "joy_sensitivityforward", 0, "joy_sensitivityforward", "-1", MM },
	{ "joy_sensitivityside", 0, "joy_sensitivityside", "1", MM },
	{ "joy_sensitivityup", 0, "joy_sensitivityup", "1", MM },
	{ "joy_sensitivitypitch", 0, "joy_sensitivitypitch", "1", MM },
	{ "joy_sensitivityyaw", 0, "joy_sensitivityyaw", "-1", MM },
	{ "joy_sensitivityroll", 0, "joy_sensitivityroll", "1", MM },
	{
		"joy_axiskeyevents",
		CVAR_SAVE,
		"joy_axiskeyevents",
		"0",
		"generate uparrow/leftarrow etc. keyevents for joystick axes, use if your joystick driver is not generating them",
	},
	{ "joy_axiskeyevents_deadzone", CVAR_SAVE, "joy_axiskeyevents_deadzone", "0.5", "deadzone value for axes" },
	{
		"joy_x360_axisforward",
		0,
		"joy_x360_axisforward",
		"1",
		"which joystick axis to query for forward/backward movement",
	},
	{ "joy_x360_axisside", 0, "joy_x360_axisside", "0", "which joystick axis to query for right/left movement" },
	{ "joy_x360_axisup", 0, "joy_x360_axisup", "-1", "which joystick axis to query for up/down movement" },
	{ "joy_x360_axispitch", 0, "joy_x360_axispitch", "3", "which joystick axis to query for looking up/down" },
	{ "joy_x360_axisyaw", 0, "joy_x360_axisyaw", "2", "which joystick axis to query for looking right/left" },
	{
		"joy_x360_axisroll",
		0,
		"joy_x360_axisroll",
		"-1",
		"which joystick axis to query for tilting head right/left",
	},
	{ "joy_x360_deadzoneforward", 0, "joy_x360_deadzoneforward", "0.266", DZ },
	{ "joy_x360_deadzoneside", 0, "joy_x360_deadzoneside", "0.266", DZ },
	{ "joy_x360_deadzoneup", 0, "joy_x360_deadzoneup", "0.266", DZ },
	{ "joy_x360_deadzonepitch", 0, "joy_x360_deadzonepitch", "0.266", DZ },
	{ "joy_x360_deadzoneyaw", 0, "joy_x360_deadzoneyaw", "0.266", DZ },
	{ "joy_x360_deadzoneroll", 0, "joy_x360_deadzoneroll", "0.266", DZ },
	{ "joy_x360_sensitivityforward", 0, "joy_x360_sensitivityforward", "1", MM },
	{ "joy_x360_sensitivityside", 0, "joy_x360_sensitivityside", "1", MM },
	{ "joy_x360_sensitivityup", 0, "joy_x360_sensitivityup", "1", MM },
	{ "joy_x360_sensitivitypitch", 0, "joy_x360_sensitivitypitch", "-1", MM },
	{ "joy_x360_sensitivityyaw", 0, "joy_x360_sensitivityyaw", "-1", MM },
	{ "joy_x360_sensitivityroll", 0, "joy_x360_sensitivityroll", "1", MM },
	{
		"vid_soft",
		CVAR_SAVE,
		"vid_soft",
		"0",
		"enables use of the DarkPlaces Software Rasterizer rather than OpenGL or Direct3D",
	},
	{
		"vid_soft_threads",
		CVAR_SAVE,
		"vid_soft_threads",
		"8",
		"the number of threads the DarkPlaces Software Rasterizer should use",
	},
	{
		"vid_soft_interlace",
		CVAR_SAVE,
		"vid_soft_interlace",
		"1",
		"whether the DarkPlaces Software Rasterizer should interlace the screen bands occupied by each thread",
	},
	{ "gl_info_vendor", CVAR_READONLY, "gl_info_vendor", "", "indicates brand of graphics chip" },
	{
		"gl_info_renderer",
		CVAR_READONLY,
		"gl_info_renderer",
		"",
		"indicates graphics chip model and other information",
	},
	{
		"gl_info_version",
		CVAR_READONLY,
		"gl_info_version",
		"",
		"indicates version of current renderer. begins with 1.0.0, 1.1.0, 1.2.0, 1.3.1 etc.",
	},
	{
		"gl_info_extensions",
		CVAR_READONLY,
		"gl_info_extensions",
		"",
		"indicates extension list found by engine, space separated.",
	},
	{ "gl_info_platform", CVAR_READONLY, "gl_info_platform", "", "indicates GL platform: WGL, GLX, or AGL." },
	{
		"gl_info_driver",
		CVAR_READONLY,
		"gl_info_driver",
		"",
		"name of driver library (opengl32.dll, libGL.so.1, or whatever).",
	},
	{ "vid_fullscreen", CVAR_SAVE, "vid_fullscreen", "1", "use fullscreen (1) or windowed (0)" },
	{ "vid_width", CVAR_SAVE, "vid_width", "640", "resolution" },
	{ "vid_height", CVAR_SAVE, "vid_height", "480", "resolution" },
	{
		"vid_bitsperpixel",
		CVAR_SAVE,
		"vid_bitsperpixel",
		"32",
		"how many bits per pixel to render at (32 or 16, 32 is recommended)",
	},
	{
		"vid_samples",
		CVAR_SAVE,
		"vid_samples",
		"1",
		"how many anti-aliasing samples per pixel to request from the graphics driver (4 is recommended, 1 is faster)",
	},
	{
		"vid_refreshrate",
		CVAR_SAVE,
		"vid_refreshrate",
		"60",
		"refresh rate to use, in hz (higher values flicker less, if supported by your monitor)",
	},
	{
		"vid_userefreshrate",
		CVAR_SAVE,
		"vid_userefreshrate",
		"0",
		"set this to 1 to make vid_refreshrate used, or to 0 to let the engine choose a sane default",
	},
	{
		"vid_stereobuffer",
		CVAR_SAVE,
		"vid_stereobuffer",
		"0",
		"enables 'quad-buffered' stereo rendering for stereo shutterglasses, HMD (head mounted display) devices, or polarized stereo LCDs, if supported by your drivers",
	},
	{
		"vid_touchscreen_density",
		0,
		"vid_touchscreen_density",
		"2.0",
		"Standard quantized screen density multiplier (see Android documentation for DisplayMetrics), similar values are given on iPhoneOS",
	},
	{
		"vid_touchscreen_xdpi",
		0,
		"vid_touchscreen_xdpi",
		"300",
		"Horizontal DPI of the screen (only valid on Android currently)",
	},
	{
		"vid_touchscreen_ydpi",
		0,
		"vid_touchscreen_ydpi",
		"300",
		"Vertical DPI of the screen (only valid on Android currently)",
	},
	{
		"vid_vsync",
		CVAR_SAVE,
		"vid_vsync",
		"0",
		"sync to vertical blank, prevents 'tearing' (seeing part of one frame and part of another on the screen at the same time), automatically disabled when doing timedemo benchmarks",
	},
	{
		"vid_mouse",
		CVAR_SAVE,
		"vid_mouse",
		"1",
		"whether to use the mouse in windowed mode (fullscreen always does)",
	},
	{
		"vid_grabkeyboard",
		CVAR_SAVE,
		"vid_grabkeyboard",
		"0",
		"whether to grab the keyboard when mouse is active (prevents use of volume control keys, music player keys, etc on some keyboards)",
	},
	{
		"vid_minwidth",
		0,
		"vid_minwidth",
		"0",
		"minimum vid_width that is acceptable (to be set in default.cfg in mods)",
	},
	{
		"vid_minheight",
		0,
		"vid_minheight",
		"0",
		"minimum vid_height that is acceptable (to be set in default.cfg in mods)",
	},
	{
		"vid_gl13",
		0,
		"vid_gl13",
		"1",
		"enables faster rendering using OpenGL 1.3 features (such as GL_ARB_texture_env_combine extension)",
	},
	{
		"vid_gl20",
		0,
		"vid_gl20",
		"1",
		"enables faster rendering using OpenGL 2.0 features (such as GL_ARB_fragment_shader extension)",
	},
	{
		"gl_finish",
		0,
		"gl_finish",
		"0",
		"make the cpu wait for the graphics processor at the end of each rendered frame (can help with strange input or video lag problems on some machines)",
	},
	{
		"vid_sRGB",
		CVAR_SAVE,
		"vid_sRGB",
		"0",
		"if hardware is capable, modify rendering to be gamma corrected for the sRGB color standard (computer monitors, TVs), recommended",
	},
	{
		"vid_sRGB_fallback",
		CVAR_SAVE,
		"vid_sRGB_fallback",
		"0",
		"do an approximate sRGB fallback if not properly supported by hardware (2: also use the fallback if framebuffer is 8bit, 3: always use the fallback even if sRGB is supported)",
	},
	{
		"vid_touchscreen",
		0,
		"vid_touchscreen",
		"0",
		"Use touchscreen-style input (no mouse grab, track mouse motion only while button is down, screen areas for mimicing joystick axes and buttons",
	},
	{
		"vid_touchscreen_showkeyboard",
		0,
		"vid_touchscreen_showkeyboard",
		"0",
		"shows the platform's screen keyboard for text entry, can be set by csqc or menu qc if it wants to receive text input, does nothing if the platform has no screen keyboard",
	},
	{
		"vid_touchscreen_supportshowkeyboard",
		CVAR_READONLY,
		"vid_touchscreen_supportshowkeyboard",
		"0",
		"indicates if the platform supports a virtual keyboard",
	},
	{
		"vid_stick_mouse",
		CVAR_SAVE,
		"vid_stick_mouse",
		"0",
		"have the mouse stuck in the center of the screen",
	},
	{
		"vid_resizable",
		CVAR_SAVE,
		"vid_resizable",
		"0",
		"0: window not resizable, 1: resizable, 2: window can be resized but the framebuffer isn't adjusted",
	},
	{
		"vid_desktopfullscreen",
		CVAR_SAVE,
		"vid_desktopfullscreen",
		"0",
		"force desktop resolution for fullscreen; also use some OS dependent tricks for better fullscreen integration",
	},
	{
		"v_gamma",
		CVAR_SAVE,
		"v_gamma",
		"1",
		"inverse gamma correction value, a brightness effect that does not affect white or black, and tends to make the image grey and dull",
	},
	{
		"v_contrast",
		CVAR_SAVE,
		"v_contrast",
		"1",
		"brightness of white (values above 1 give a brighter image with increased color saturation, unlike v_gamma)",
	},
	{ "v_brightness", CVAR_SAVE, "v_brightness", "0", "brightness of black, useful for monitors that are too dark" },
	{
		"v_contrastboost",
		CVAR_SAVE,
		"v_contrastboost",
		"1",
		"by how much to multiply the contrast in dark areas (1 is no change)",
	},
	{
		"v_color_enable",
		CVAR_SAVE,
		"v_color_enable",
		"0",
		"enables black-grey-white color correction curve controls",
	},
	{ "v_color_black_r", CVAR_SAVE, "v_color_black_r", "0", "desired color of black" },
	{ "v_color_black_g", CVAR_SAVE, "v_color_black_g", "0", "desired color of black" },
	{ "v_color_black_b", CVAR_SAVE, "v_color_black_b", "0", "desired color of black" },
	{ "v_color_grey_r", CVAR_SAVE, "v_color_grey_r", "0.5", "desired color of grey" },
	{ "v_color_grey_g", CVAR_SAVE, "v_color_grey_g", "0.5", "desired color of grey" },
	{ "v_color_grey_b", CVAR_SAVE, "v_color_grey_b", "0.5", "desired color of grey" },
	{ "v_color_white_r", CVAR_SAVE, "v_color_white_r", "1", "desired color of white" },
	{ "v_color_white_g", CVAR_SAVE, "v_color_white_g", "1", "desired color of white" },
	{ "v_color_white_b", CVAR_SAVE, "v_color_white_b", "1", "desired color of white" },
	{
		"v_glslgamma_2d",
		CVAR_SAVE,
		"v_glslgamma_2d",
		"1",
		"applies GLSL gamma to 2d pictures (HUD, fonts)",
	},
	{
		"v_psycho",
		0,
		"v_psycho",
		"0",
		"easter egg - R.I.P. zinx http://obits.al.com/obituaries/birmingham/obituary.aspx?n=christopher-robert-lais&pid=186080667",
	},
} :: { { any } }
local DEFAULTS: { [string]: string } = {}
for _, d in vid_shared.CVARS do
	DEFAULTS[d[3]] = d[4]
end
-- the cvars of other files this one reads (their static defaults while unregistered)
DEFAULTS.cl_forwardspeed = "400"
DEFAULTS.cl_sidespeed = "350"
DEFAULTS.cl_upspeed = "400"
DEFAULTS.cl_pitchspeed = "150"
DEFAULTS.cl_yawspeed = "140"

-- a cvar's value / integer: the registered one, else its static default (cvars are looked up on each use)
local function cv(name: string): (number, number)
	local c = cvar.Cvar_FindVar(name)
	if c then
		return c.value, c.integer
	end
	local d = DEFAULTS[name] or "0"
	return R(libc.atof(d)), libc.atoi(d)
end
local function cvvalue(name: string): number
	return (cv(name))
end
local function cvint(name: string): number
	local _, i = cv(name)
	return i
end

-- Cvar_RegisterVariable(&<var>) of a vid_shared.c cvar_t (into host.cv)
local function reg(var: string)
	for _, d in vid_shared.CVARS do
		if d[1] == var then
			lazy("cl_main").RegisterCvar(d)
			return
		end
	end
	error("vid_shared: no cvar_t " .. var, 0)
end

-- a fresh vid_joystate_t (memset 0)
local function newjoystate(): any
	local j = { axis = {}, button = {}, is360 = false }
	for i = 0, MAXJOYAXIS - 1 do
		j.axis[i] = 0
	end
	for i = 0, MAXJOYBUTTON - 1 do
		j.button[i] = 0
	end
	return j
end
vid_shared.newjoystate = newjoystate
vid_shared.vid_joystate = newjoystate() -- vid_joystate_t vid_joystate (L90)

-- port: vid_shared.c VID_JoyState_GetAxis L1218-1226 @xonotic-v0.8.6
function vid_shared.VID_JoyState_GetAxis(joystate: any, axis: number, fsensitivity: number, deadzone: number): number
	local value
	value = if axis >= 0 and axis < MAXJOYAXIS then joystate.axis[axis] else 0.0
	value = if value > deadzone then R(value - deadzone) else (if value < -deadzone then R(value + deadzone) else 0.0)
	value = R(value * (if deadzone > 0 then R(1.0 / R(1.0 - deadzone)) else 1.0))
	value = if value >= -1 then (if value < 1 then value else 1) else -1 -- bound(-1, value, 1)
	return R(value * fsensitivity)
end
local VID_JoyState_GetAxis = vid_shared.VID_JoyState_GetAxis

-- port: vid_shared.c VID_JoyBlockEmulatedKeys L1228-1247 @xonotic-v0.8.6
function vid_shared.VID_JoyBlockEmulatedKeys(keycode: number): boolean
	local joystate

	if cvint("joy_axiskeyevents") == 0 then
		return false
	end
	if vid_shared.vid_joystate.is360 then
		return false
	end
	local K = lazy("keys").K
	if
		keycode ~= K.K_UPARROW
		and keycode ~= K.K_DOWNARROW
		and keycode ~= K.K_RIGHTARROW
		and keycode ~= K.K_LEFTARROW
	then
		return false
	end

	-- block system-generated key events for arrow keys if we're emulating the arrow keys ourselves
	joystate = newjoystate()
	vid_shared.VID_BuildJoyState(joystate)
	for j = 32, 35 do
		if vid_shared.vid_joystate.button[j] ~= 0 or joystate.button[j] ~= 0 then
			return true
		end
	end

	return false
end

-- port: vid_shared.c VID_Shared_BuildJoyState_Begin L1249-1291 @xonotic-v0.8.6 (not WIN32: no XInput)
function vid_shared.VID_Shared_BuildJoyState_Begin(joystate: any)
	-- memset(joystate, 0, sizeof(*joystate))
	for i = 0, MAXJOYAXIS - 1 do
		joystate.axis[i] = 0
	end
	for i = 0, MAXJOYBUTTON - 1 do
		joystate.button[i] = 0
	end
	joystate.is360 = false
end

-- port: vid_shared.c VID_Shared_BuildJoyState_Finish L1293-1308 @xonotic-v0.8.6
function vid_shared.VID_Shared_BuildJoyState_Finish(joystate: any)
	local f, r
	if joystate.is360 then
		return
	end
	-- emulate key events for thumbstick
	f = R(
		VID_JoyState_GetAxis(joystate, cvint("joy_axisforward"), 1, cvvalue("joy_axiskeyevents_deadzone"))
			* cvvalue("joy_sensitivityforward")
	)
	r = R(
		VID_JoyState_GetAxis(joystate, cvint("joy_axisside"), 1, cvvalue("joy_axiskeyevents_deadzone"))
			* cvvalue("joy_sensitivityside")
	)
	joystate.button[32] = if f > 0.0 then 1 else 0
	joystate.button[33] = if f < 0.0 then 1 else 0
	joystate.button[34] = if r > 0.0 then 1 else 0
	joystate.button[35] = if r < 0.0 then 1 else 0
end

-- port: vid_shared.c VID_KeyEventForButton L1310-1336 @xonotic-v0.8.6 (timer: { [j] = double }, index j)
local function VID_KeyEventForButton(oldbutton: boolean, newbutton: boolean, key: number, timer: { number }, j: number)
	local realtime = lazy("prvm_edict").realtime
	local Key_Event = lazy("keys").Key_Event
	if oldbutton then
		if newbutton then
			if realtime >= timer[j] then
				Key_Event(key, 0, true)
				timer[j] = realtime + 0.1
			end
		else
			Key_Event(key, 0, false)
			timer[j] = 0
		end
	else
		if newbutton then
			Key_Event(key, 0, true)
			timer[j] = realtime + 0.5
		end
	end
end

-- static int joybuttonkey[MAXJOYBUTTON][2], joybuttonkey360[][2] (L1341-1374): key names of keys.luau's K table
local joybuttonkey: { { string } } = {}
for i = 1, 16 do
	joybuttonkey[i] = { "K_JOY" .. i, if i == 1 then "K_ENTER" elseif i == 2 then "K_ESCAPE" else "" }
end
for i = 1, 16 do
	joybuttonkey[16 + i] = { "K_AUX" .. i, "" }
end
joybuttonkey[33] = { "K_JOY_UP", "K_UPARROW" }
joybuttonkey[34] = { "K_JOY_DOWN", "K_DOWNARROW" }
joybuttonkey[35] = { "K_JOY_RIGHT", "K_RIGHTARROW" }
joybuttonkey[36] = { "K_JOY_LEFT", "K_LEFTARROW" }
local joybuttonkey360: { { string } } = {
	{ "K_X360_DPAD_UP", "K_UPARROW" },
	{ "K_X360_DPAD_DOWN", "K_DOWNARROW" },
	{ "K_X360_DPAD_LEFT", "K_LEFTARROW" },
	{ "K_X360_DPAD_RIGHT", "K_RIGHTARROW" },
	{ "K_X360_START", "K_ESCAPE" },
	{ "K_X360_BACK", "K_ESCAPE" },
	{ "K_X360_LEFT_THUMB", "" },
	{ "K_X360_RIGHT_THUMB", "" },
	{ "K_X360_LEFT_SHOULDER", "" },
	{ "K_X360_RIGHT_SHOULDER", "" },
	{ "K_X360_A", "K_ENTER" },
	{ "K_X360_B", "K_ESCAPE" },
	{ "K_X360_X", "" },
	{ "K_X360_Y", "" },
	{ "K_X360_LEFT_TRIGGER", "" },
	{ "K_X360_RIGHT_TRIGGER", "" },
	{ "K_X360_LEFT_THUMB_DOWN", "K_DOWNARROW" },
	{ "K_X360_LEFT_THUMB_UP", "K_UPARROW" },
	{ "K_X360_LEFT_THUMB_LEFT", "K_LEFTARROW" },
	{ "K_X360_LEFT_THUMB_RIGHT", "K_RIGHTARROW" },
	{ "K_X360_RIGHT_THUMB_DOWN", "" },
	{ "K_X360_RIGHT_THUMB_UP", "" },
	{ "K_X360_RIGHT_THUMB_LEFT", "" },
	{ "K_X360_RIGHT_THUMB_RIGHT", "" },
}
local function keynum(K: { [string]: number }, name: string): number
	return if name == "" then 0 else K[name]
end

vid_shared.vid_joybuttontimer = table.create(MAXJOYBUTTON, 0) :: { number } -- double vid_joybuttontimer[MAXJOYBUTTON]

-- port: vid_shared.c VID_ApplyJoyState L1377-1419 @xonotic-v0.8.6
function vid_shared.VID_ApplyJoyState(joystate: any)
	local cl = lazy("client").cl
	local K = lazy("keys").K
	local c = if cvint("joy_axiskeyevents") ~= 0 then 2 else 1
	local timer = vid_shared.vid_joybuttontimer
	local old = vid_shared.vid_joystate
	local fm, sm, um, ps, ys
	if joystate.is360 then
		-- emit key events for buttons
		for j = 0, #joybuttonkey360 - 1 do
			VID_KeyEventForButton(
				old.button[j] ~= 0,
				joystate.button[j] ~= 0,
				keynum(K, joybuttonkey360[j + 1][c]),
				timer,
				j + 1
			)
		end

		-- axes
		fm = VID_JoyState_GetAxis(
			joystate,
			cvint("joy_x360_axisforward"),
			cvvalue("joy_x360_sensitivityforward"),
			cvvalue("joy_x360_deadzoneforward")
		)
		sm = VID_JoyState_GetAxis(
			joystate,
			cvint("joy_x360_axisside"),
			cvvalue("joy_x360_sensitivityside"),
			cvvalue("joy_x360_deadzoneside")
		)
		um = VID_JoyState_GetAxis(
			joystate,
			cvint("joy_x360_axisup"),
			cvvalue("joy_x360_sensitivityup"),
			cvvalue("joy_x360_deadzoneup")
		)
		ps = VID_JoyState_GetAxis(
			joystate,
			cvint("joy_x360_axispitch"),
			cvvalue("joy_x360_sensitivitypitch"),
			cvvalue("joy_x360_deadzonepitch")
		)
		ys = VID_JoyState_GetAxis(
			joystate,
			cvint("joy_x360_axisyaw"),
			cvvalue("joy_x360_sensitivityyaw"),
			cvvalue("joy_x360_deadzoneyaw")
		)
	else
		-- emit key events for buttons
		for j = 0, MAXJOYBUTTON - 1 do
			VID_KeyEventForButton(
				old.button[j] ~= 0,
				joystate.button[j] ~= 0,
				keynum(K, joybuttonkey[j + 1][c]),
				timer,
				j + 1
			)
		end

		-- axes
		fm = VID_JoyState_GetAxis(
			joystate,
			cvint("joy_axisforward"),
			cvvalue("joy_sensitivityforward"),
			cvvalue("joy_deadzoneforward")
		)
		sm = VID_JoyState_GetAxis(
			joystate,
			cvint("joy_axisside"),
			cvvalue("joy_sensitivityside"),
			cvvalue("joy_deadzoneside")
		)
		um =
			VID_JoyState_GetAxis(joystate, cvint("joy_axisup"), cvvalue("joy_sensitivityup"), cvvalue("joy_deadzoneup"))
		ps = VID_JoyState_GetAxis(
			joystate,
			cvint("joy_axispitch"),
			cvvalue("joy_sensitivitypitch"),
			cvvalue("joy_deadzonepitch")
		)
		ys = VID_JoyState_GetAxis(
			joystate,
			cvint("joy_axisyaw"),
			cvvalue("joy_sensitivityyaw"),
			cvvalue("joy_deadzoneyaw")
		)
	end
	-- (float * float into float; the angle terms are float * double (cl.realframetime) * float, added in double)
	cl.cmd.forwardmove = R(cl.cmd.forwardmove + R(fm * cvvalue("cl_forwardspeed")))
	cl.cmd.sidemove = R(cl.cmd.sidemove + R(sm * cvvalue("cl_sidespeed")))
	cl.cmd.upmove = R(cl.cmd.upmove + R(um * cvvalue("cl_upspeed")))
	cl.viewangles[1] = R(cl.viewangles[1] + ps * cl.realframetime * cvvalue("cl_pitchspeed"))
	cl.viewangles[2] = R(cl.viewangles[2] + ys * cl.realframetime * cvvalue("cl_yawspeed"))
	--cl.viewangles[2] += ... cl_rollspeed (commented out in C)

	-- vid_joystate = *joystate
	for i = 0, MAXJOYAXIS - 1 do
		old.axis[i] = joystate.axis[i]
	end
	for i = 0, MAXJOYBUTTON - 1 do
		old.button[i] = joystate.button[i]
	end
	old.is360 = joystate.is360
end

-- port: vid_shared.c VID_Shared_SetJoystick L1421-1452 @xonotic-v0.8.6 (not WIN32)
function vid_shared.VID_Shared_SetJoystick(_index: number): number
	return 0
end

-- port: vid_shared.c Force_CenterView_f L1455-1458 @xonotic-v0.8.6
local function Force_CenterView_f()
	lazy("client").cl.viewangles[1] = 0 -- PITCH
end

-- port: vid_shared.c VID_Shared_Init L1637-1759 @xonotic-v0.8.6
function vid_shared.VID_Shared_Init()
	-- SSE_POSSIBLE, Sys_HaveSSE2()
	console.Con_Printf("DPSOFTRAST available (SSE2 instructions detected)\n")
	reg("vid_soft")
	reg("vid_soft_threads")
	reg("vid_soft_interlace")

	reg("gl_info_vendor")
	reg("gl_info_renderer")
	reg("gl_info_version")
	reg("gl_info_extensions")
	reg("gl_info_platform")
	reg("gl_info_driver")
	reg("v_gamma")
	reg("v_brightness")
	reg("v_contrastboost")
	reg("v_contrast")

	reg("v_color_enable")
	reg("v_color_black_r")
	reg("v_color_black_g")
	reg("v_color_black_b")
	reg("v_color_grey_r")
	reg("v_color_grey_g")
	reg("v_color_grey_b")
	reg("v_color_white_r")
	reg("v_color_white_g")
	reg("v_color_white_b")

	reg("v_glslgamma_2d")

	reg("v_psycho")

	reg("vid_fullscreen")
	reg("vid_width")
	reg("vid_height")
	reg("vid_bitsperpixel")
	reg("vid_samples")
	reg("vid_refreshrate")
	reg("vid_userefreshrate")
	reg("vid_stereobuffer")
	reg("vid_touchscreen_density")
	reg("vid_touchscreen_xdpi")
	reg("vid_touchscreen_ydpi")
	reg("vid_vsync")
	reg("vid_mouse")
	reg("vid_grabkeyboard")
	reg("vid_touchscreen")
	reg("vid_touchscreen_showkeyboard")
	reg("vid_touchscreen_supportshowkeyboard")
	reg("vid_stick_mouse")
	reg("vid_resizable")
	reg("vid_desktopfullscreen")
	reg("vid_minwidth")
	reg("vid_minheight")
	reg("vid_gl13")
	reg("vid_gl20")
	reg("gl_finish")
	reg("vid_sRGB")
	reg("vid_sRGB_fallback")

	reg("joy_active")
	reg("joy_detected")
	reg("joy_enable")
	reg("joy_index")
	reg("joy_axisforward")
	reg("joy_axisside")
	reg("joy_axisup")
	reg("joy_axispitch")
	reg("joy_axisyaw")
	--Cvar_RegisterVariable(&joy_axisroll);
	reg("joy_deadzoneforward")
	reg("joy_deadzoneside")
	reg("joy_deadzoneup")
	reg("joy_deadzonepitch")
	reg("joy_deadzoneyaw")
	--Cvar_RegisterVariable(&joy_deadzoneroll);
	reg("joy_sensitivityforward")
	reg("joy_sensitivityside")
	reg("joy_sensitivityup")
	reg("joy_sensitivitypitch")
	reg("joy_sensitivityyaw")
	--Cvar_RegisterVariable(&joy_sensitivityroll);
	reg("joy_axiskeyevents")
	reg("joy_axiskeyevents_deadzone")
	reg("joy_x360_axisforward")
	reg("joy_x360_axisside")
	reg("joy_x360_axisup")
	reg("joy_x360_axispitch")
	reg("joy_x360_axisyaw")
	--Cvar_RegisterVariable(&joy_x360_axisroll);
	reg("joy_x360_deadzoneforward")
	reg("joy_x360_deadzoneside")
	reg("joy_x360_deadzoneup")
	reg("joy_x360_deadzonepitch")
	reg("joy_x360_deadzoneyaw")
	--Cvar_RegisterVariable(&joy_x360_deadzoneroll);
	reg("joy_x360_sensitivityforward")
	reg("joy_x360_sensitivityside")
	reg("joy_x360_sensitivityup")
	reg("joy_x360_sensitivitypitch")
	reg("joy_x360_sensitivityyaw")
	--Cvar_RegisterVariable(&joy_x360_sensitivityroll);

	cmd.Cmd_AddCommand("force_centerview", Force_CenterView_f, "recenters view (stops looking up/down)")
	cmd.Cmd_AddCommand("vid_restart", function()
		notPorted("command vid_restart (vid_shared.c VID_Restart_f: the renderer)")
	end, "restarts video system (closes and reopens the window, restarts renderer)")
end

--[[
	vid_sdl.c input (the SDL calls: vid_shared.backend)
]]
local vid_usingmouse = false -- static qboolean vid_usingmouse
local vid_usingmouse_relativeworks = false -- static qboolean vid_usingmouse_relativeworks: SDL2 workaround for unimplemented RelativeMouse mode
local vid_usinghidecursor = false -- static qboolean vid_usinghidecursor
vid_shared.win_half_width, vid_shared.win_half_height = 50, 50 -- static int win_half_width / win_half_height

-- port: vid_sdl.c VID_ShowKeyboard L380-397 @xonotic-v0.8.6
function vid_shared.VID_ShowKeyboard(show: boolean)
	if not dev("HasScreenKeyboardSupport") then
		return
	end

	if show then
		if not dev("IsTextInputActive") then
			dev("StartTextInput")
		end
	else
		if dev("IsTextInputActive") then
			dev("StopTextInput")
		end
	end
end

-- port: vid_sdl.c VID_SetMouse L408-485 @xonotic-v0.8.6 (not MACOSX)
function vid_shared.VID_SetMouse(_fullscreengrab: boolean, relative: boolean, hidecursor: boolean)
	if vid_usingmouse ~= relative then
		vid_usingmouse = relative
		lazy("cl_input").cl_ignoremousemoves = 2
		vid_usingmouse_relativeworks = dev("SetRelativeMouseMode", relative) == true
		--		Con_Printf("VID_SetMouse(%i, %i, %i) relativeworks = %i\n", ...);
	end
	if vid_usinghidecursor ~= hidecursor then
		vid_usinghidecursor = hidecursor
		dev("ShowCursor", not hidecursor)
	end
end

-- the mouse state of VID_SetMouse (tests, the platform)
function vid_shared.mousestate(): (boolean, boolean, boolean)
	return vid_usingmouse, vid_usingmouse_relativeworks, vid_usinghidecursor
end

-- port: vid_sdl.c VID_BuildJoyState L730-749 @xonotic-v0.8.6
function vid_shared.VID_BuildJoyState(joystate: any)
	vid_shared.VID_Shared_BuildJoyState_Begin(joystate)

	local joy = vid_shared.backend.Joystick and vid_shared.backend.Joystick()
	if joy then
		local numaxes = #joy.axes + (if joy.axes[0] ~= nil then 1 else 0)
		for j = 0, numaxes - 1 do
			if j < MAXJOYAXIS then
				joystate.axis[j] = R((joy.axes[j] or 0) * R(1.0 / 32767.0))
			end
		end
		local numbuttons = #joy.buttons + (if joy.buttons[0] ~= nil then 1 else 0)
		for j = 0, numbuttons - 1 do
			if j < MAXJOYBUTTON then
				joystate.button[j] = joy.buttons[j] or 0
			end
		end
	end

	vid_shared.VID_Shared_BuildJoyState_Finish(joystate)
end

-- the statics of IN_Move
local old_x, old_y = 0, 0 -- static int old_x, old_y
local stuck = 0 -- static int stuck
local oldkeydest = key_game -- static keydest_t oldkeydest
local oldshowkeyboard = false -- static qboolean oldshowkeyboard
local in_move_joystate = newjoystate() -- (vid_joystate_t joystate: a stack variable)

-- selene: allow(if_same_then_else)
-- port: vid_sdl.c IN_Move L966-1050 @xonotic-v0.8.6
function vid_shared.IN_Move()
	local x, y
	local keys = lazy("keys")
	local cl_input = lazy("cl_input")
	local keydest = if band(keys.key_consoleactive, KEY_CONSOLEACTIVE_USER) ~= 0 then key_console else keys.key_dest

	-- scr_numtouchscreenareas = 0; (cl_screen.c touchscreen areas: drawn by the touchscreen code, not ported)

	-- Only apply the new keyboard state if the input changes.
	local showkb = cvint("vid_touchscreen_showkeyboard") ~= 0
	if keydest ~= oldkeydest or showkb ~= oldshowkeyboard then
		if keydest == key_console then
			vid_shared.VID_ShowKeyboard(true)
		elseif keydest == key_message then
			vid_shared.VID_ShowKeyboard(true)
		else
			vid_shared.VID_ShowKeyboard(showkb)
		end
	end
	oldkeydest = keydest
	oldshowkeyboard = showkb

	if cvint("vid_touchscreen") ~= 0 then
		if cmd.gamemode == "GAME_STEELSTORM" then
			notPorted("IN_Move_TouchScreen_SteelStorm (vid_sdl.c)")
		else
			notPorted("IN_Move_TouchScreen_Quake (vid_sdl.c)")
		end
	else
		if vid_usingmouse then
			if cvint("vid_stick_mouse") ~= 0 or not vid_usingmouse_relativeworks then
				-- have the mouse stuck in the middle, example use: prevent expose effect of beryl during the game when not using
				-- window grabbing. --blub

				-- we need 2 frames to initialize the center position
				if stuck == 0 then
					dev("WarpMouseInWindow", vid_shared.win_half_width, vid_shared.win_half_height)
					dev("GetMouseState")
					dev("GetRelativeMouseState")
					stuck += 1
				else
					x, y = dev("GetRelativeMouseState")
					cl_input.in_mouse_x = (x or 0) + old_x
					cl_input.in_mouse_y = (y or 0) + old_y
					x, y = dev("GetMouseState")
					old_x = (x or 0) - vid_shared.win_half_width
					old_y = (y or 0) - vid_shared.win_half_height
					dev("WarpMouseInWindow", vid_shared.win_half_width, vid_shared.win_half_height)
				end
			else
				x, y = dev("GetRelativeMouseState")
				cl_input.in_mouse_x = x or 0
				cl_input.in_mouse_y = y or 0
			end
		end

		x, y = dev("GetMouseState")
		cl_input.in_windowmouse_x = x or 0
		cl_input.in_windowmouse_y = y or 0
	end

	vid_shared.VID_BuildJoyState(in_move_joystate)
	vid_shared.VID_ApplyJoyState(in_move_joystate)
end

-- the zeroed statics of a fresh process (tests)
function vid_shared.reset_state()
	vid_usingmouse, vid_usingmouse_relativeworks, vid_usinghidecursor = false, false, false
	nodevice_x, nodevice_y = 0, 0
	old_x, old_y, stuck = 0, 0, 0
	oldkeydest, oldshowkeyboard = key_game, false
	vid_shared.vid_joystate = newjoystate()
	for i = 1, MAXJOYBUTTON do
		vid_shared.vid_joybuttontimer[i] = 0
	end
	vid_shared.in_client_mouse = true
	vid_shared.win_half_width, vid_shared.win_half_height = 50, 50
end

return vid_shared
