--!strict
-- cl_input.c's key button commands (engine/cl_input.luau KeyDown / KeyUp: the two-key tracking, the key number of
-- the bind, console unsticking, three keys), impulse, bestweapon / register_bestweapon / IN_CycleWeapon from crafted
-- cl.stats, the mouse path (engine/vid_shared.luau VID_SetMouse / IN_Move -> CL_Input: deltas into cl.viewangles
-- with sensitivity, m_yaw / m_pitch, m_filter, cl_ignoremousemoves, the pitch clamp, float32), the joystick
-- logic (VID_JoyState_GetAxis, VID_ApplyJoyState) and platform/input over a fake UserInputService (vid_sdl.c's
-- MapKey table for the common keys, the two-call text scheme, buttons, wheel, relative mouse).
-- Expectations derived from cl_input.c / vid_sdl.c / vid_shared.c.
local t = require("../_lib/t")
local cl_input = require("../../engine/cl_input")
local client = require("../../engine/client")
local cmd = require("../../engine/cmd")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local fs = require("../../engine/fs")
local f32 = require("../../engine/_port/f32")
local host = require("../../engine/host")
local keys = require("../../engine/keys")
local libc = require("../../engine/_port/libc")
local vid_shared = require("../../engine/vid_shared")
local input = require("../../platform/input")

local R = f32.round
local K = keys.K

-- a minimal signal
local function signal(): any
	local s = { fns = {} :: { any } }
	function s.Connect(self: any, fn: any): any
		table.insert(self.fns, fn)
		return {
			Disconnect = function()
				table.clear(self.fns)
			end,
		}
	end
	function s.Fire(self: any, ...: any)
		for _, f in self.fns do
			f(...)
		end
	end
	return s
end
local function en(n: string): any
	return { Name = n }
end

return function(ctx: t.Ctx)
	local oldsink = console.sink
	local lines: { string } = {}
	console.sink = function(l: string)
		table.insert(lines, l)
	end
	fs.SetProvider({
		files = {},
		load = function(_p: string): string?
			return nil
		end,
	})
	-- (a non-dedicated Host_Init: cls.state ca_disconnected, CL_Init before the configs)
	host.Host_Init_Dedicated({ maxclients = 1, client = true })
	local cls, cl = client.cls, client.cl
	t.eq(ctx, cls.state, client.ca_disconnected, "Host_ServerOptions with a client: cls.state = ca_disconnected")
	t.ok(ctx, cvar.Cvar_FindVar("cl_movement") ~= nil, "CL_Init ran inside Host_Init (cl_movement registered)")
	cl_input.reset_state()
	vid_shared.reset_state()
	local function run(text: string)
		cmd.Cbuf_AddText(text .. "\n")
		cmd.Cbuf_Execute()
	end
	local fwd = cl_input.in_forward

	------------------------------------------------------------------------------------------------------------
	-- KeyDown / KeyUp
	------------------------------------------------------------------------------------------------------------
	t.eq(ctx, cl_input.key_dest, keys.key_game, "cl_input.key_dest reads keys.key_dest")
	cl_input.key_dest = keys.key_menu
	t.eq(ctx, keys.key_dest, keys.key_menu, "cl_input.key_dest writes keys.key_dest")
	cl_input.key_dest = keys.key_game
	run("bind w +forward")
	run("bind UPARROW +forward")
	keys.Key_Event(119, 119, true)
	keys.Key_Event(K.K_UPARROW, 0, true)
	cmd.Cbuf_Execute()
	t.eq(ctx, fwd.state, 3, "two keys down: down + impulse down")
	t.eq(ctx, fwd.down[1] * 1000 + fwd.down[2], 119128, "down[0] = 119, down[1] = 128")
	keys.Key_Event(119, 0, false)
	cmd.Cbuf_Execute()
	t.eq(ctx, fwd.state, 3, "one of two released: still down")
	cl.realframetime = 0.01
	cl.sensitivityscale = 1
	cl.viewzoom = 1
	cl_input.cl_ignoremousemoves = 0
	cl_input.CL_Input()
	t.eq(ctx, cl.cmd.forwardmove, R(400 * 0.5), "CL_Input: pressed and held this frame = 0.5 * cl_forwardspeed")
	cl_input.CL_Input()
	t.eq(ctx, cl.cmd.forwardmove, 400, "held: the full speed (releasing one key keeps moving)")
	keys.Key_Event(K.K_UPARROW, 0, false)
	cmd.Cbuf_Execute()
	t.eq(ctx, fwd.state, 4, "both released: up + impulse up")
	run("+forward 5")
	run("+forward 5")
	t.eq(ctx, fwd.down[1], 5, "repeating key ignored")
	run("+forward 6")
	run("+forward 7")
	t.eq(ctx, lines[#lines], "Three keys down for a button!", "three keys")
	run("-forward 9")
	t.eq(ctx, fwd.down[1] * 10 + fwd.down[2], 56, "key up without a matching down: ignored")
	run("-forward")
	t.eq(ctx, fwd.state * 100 + fwd.down[1] + fwd.down[2], 400, "-forward typed: unstick, state 4")
	run("+jump")
	t.eq(ctx, cl_input.in_jump.down[1], -1, "+jump typed at the console: key -1")
	run("-jump")
	for k = 3, 16 do
		run("+button" .. k .. " 1")
	end
	local nb = 0
	for k = 3, 16 do
		nb += if bit32.band((cl_input :: any)["in_button" .. k].state, 1) ~= 0 then 1 else 0
	end
	t.eq(ctx, nb, 14, "+button3 .. +button16")
	-- the +fire alias of Xonotic: the alias runs +attack without the key number
	run('alias +fire "+attack"')
	run('alias -fire "-attack"')
	run("bind MOUSE1 +fire")
	keys.Key_Event(K.K_MOUSE1, 0, true)
	cmd.Cbuf_Execute()
	t.eq(ctx, cl_input.in_attack.state, 3, "+fire 512 -> +attack")
	keys.Key_Event(K.K_MOUSE1, 0, false)
	cmd.Cbuf_Execute()
	t.eq(ctx, cl_input.in_attack.state, 4, "-fire 512 -> -attack (no number: clears)")

	------------------------------------------------------------------------------------------------------------
	-- impulse, bestweapon
	------------------------------------------------------------------------------------------------------------
	run("impulse 7")
	t.eq(ctx, cl_input.in_impulse, 7, "impulse 7")
	cl_input.IN_BestWeapon_ResetData()
	t.eq(ctx, cl_input.in_bestweapon_info[12].name, "h", "13 quake weapons registered")
	cl.stats[15] = 1 + 32 -- IT_SHOTGUN | IT_ROCKET_LAUNCHER
	cl.stats[6] = 10 -- shells
	cl.stats[8] = 0 -- rockets
	cl_input.in_impulse = 0
	run("bestweapon 7 2")
	t.eq(ctx, cl_input.in_impulse, 2, "bestweapon 7 2: no rockets, the shotgun")
	cl.stats[8] = 1
	run("bestweapon 7 2")
	t.eq(ctx, cl_input.in_impulse, 7, "bestweapon 7 2: rockets")
	run("register_bestweapon x 50 1024 1024 9 5")
	cl.stats[15] = 1024
	cl.stats[9] = 5
	cl_input.in_impulse = 0
	run("bestweapon x 2")
	t.eq(ctx, cl_input.in_impulse, 50, "register_bestweapon: a new weapon")
	run("register_bestweapon 7 7 -1 -1 -1 3")
	t.eq(ctx, cl_input.in_bestweapon_info[6].ammomin * 100 + cl_input.in_bestweapon_info[6].weaponbit, 332, "-1 keeps")
	run("register_bestweapon clear")
	cl_input.in_impulse = 0
	run("bestweapon x")
	t.eq(ctx, cl_input.in_impulse, 0, "register_bestweapon clear")
	run("register_bestweapon quake")
	cmd.Cmd_AddCommand("kt_cycle", cl_input.IN_CycleWeapon, "test")
	cl.stats[15] = 1 + 2 + 32
	cl.stats[6], cl.stats[8] = 5, 5
	cl.stats[10] = 2 -- active: super shotgun
	run("kt_cycle 2 3 7")
	t.eq(ctx, cl_input.in_impulse, 7, "IN_CycleWeapon: the next usable after the active one")
	cl.stats[10] = 32
	run("kt_cycle 2 3 7")
	t.eq(ctx, cl_input.in_impulse, 2, "IN_CycleWeapon: wraps to the first")

	------------------------------------------------------------------------------------------------------------
	-- the mouse: VID_SetMouse, IN_Move, CL_Input
	------------------------------------------------------------------------------------------------------------
	local queue = { 0, 0 }
	local relmode = 0
	vid_shared.backend = {
		SetRelativeMouseMode = function(_rel: boolean): boolean
			relmode += 1
			return true
		end,
		ShowCursor = function(_s: boolean) end,
		GetRelativeMouseState = function(): (number, number)
			local x, y = queue[1], queue[2]
			queue[1], queue[2] = 0, 0
			return x, y
		end,
		GetMouseState = function(): (number, number)
			return 320, 240
		end,
	}
	vid_shared.VID_SetMouse(false, true, true)
	vid_shared.VID_SetMouse(false, true, true)
	t.eq(ctx, relmode, 1, "VID_SetMouse calls the device only on a change")
	t.eq(ctx, cl_input.cl_ignoremousemoves, 2, "grabbing the mouse ignores two frames of motion")
	local va = cl.viewangles
	va[1], va[2], va[3] = 0, 0, 0
	queue[1], queue[2] = 100, 50
	cl_input.CL_Input()
	t.eq(ctx, va[2], 0, "first frame after the grab: motion ignored")
	t.eq(ctx, cl_input.in_windowmouse_x * 1000 + cl_input.in_windowmouse_y, 320240, "in_windowmouse from GetMouseState")
	cl_input.CL_Input()
	t.eq(ctx, cl_input.cl_ignoremousemoves, 0, "two frames ignored")
	local function anglemod(a: number): number
		return R(bit32.band(libc.toint(a * (65536.0 / 360.0)), 65535) * (360.0 / 65536))
	end
	local function expectyaw(y0: number, mx: number): number
		local myaw = cvar.Cvar_FindVar("m_yaw").value
		local sens = R(cvar.Cvar_FindVar("sensitivity").value * cl.sensitivityscale)
		local y = R(y0 - R(R(R(myaw * mx) * sens) * cl.viewzoom))
		y = anglemod(y)
		if y >= 180 then
			y = R(y - 360)
		end
		return y
	end
	local function expectpitch(p0: number, my: number): number
		local mp = cvar.Cvar_FindVar("m_pitch").value
		local sens = R(cvar.Cvar_FindVar("sensitivity").value * cl.sensitivityscale)
		local p = R(p0 + R(R(R(mp * my) * sens) * cl.viewzoom))
		p = anglemod(p)
		if p >= 180 then
			p = R(p - 360)
		end
		return if p >= -90 then (if p < 90 then p else 90) else -90
	end
	queue[1], queue[2] = 100, 50
	cl_input.CL_Input()
	t.eq(ctx, va[2], expectyaw(0, 100), "yaw: -m_yaw * dx * sensitivity, float32, ANGLEMOD")
	t.eq(ctx, va[1], expectpitch(0, 50), "pitch: m_pitch * dy * sensitivity")
	t.ok(ctx, math.abs(va[2] - (360 - 6.6)) < 0.01 or math.abs(va[2] + 6.6) < 0.01, "yaw about -6.6: " .. va[2])
	-- m_filter: the average of this and the last frame's motion
	run("m_filter 1")
	local y0, p0 = va[2], va[1]
	queue[1], queue[2] = 0, 0
	cl_input.CL_Input()
	t.eq(ctx, va[2], expectyaw(y0, 50), "m_filter 1: half of the last motion")
	run("m_filter 0")
	-- the pitch clamp
	queue[1], queue[2] = 0, 100000
	cl_input.CL_Input()
	t.eq(ctx, va[1], 90, "pitch clamped to in_pitch_max")
	_ = p0
	-- not in the game: no turning
	keys.key_consoleactive = keys.KEY_CONSOLEACTIVE_USER
	local y1 = va[2]
	queue[1], queue[2] = 500, 0
	cl_input.CL_Input()
	t.eq(ctx, va[2], y1, "console active: the mouse does not turn")
	keys.key_consoleactive = 0

	------------------------------------------------------------------------------------------------------------
	-- joystick logic
	------------------------------------------------------------------------------------------------------------
	local js = vid_shared.newjoystate()
	js.axis[0] = R(0.5)
	t.eq(ctx, vid_shared.VID_JoyState_GetAxis(js, 0, 2, 0), 1, "GetAxis: value * sensitivity")
	t.eq(
		ctx,
		vid_shared.VID_JoyState_GetAxis(js, 0, 1, R(0.25)),
		R(R(R(0.5) - R(0.25)) * R(1 / R(1 - R(0.25)))),
		"GetAxis: deadzone rescale"
	)
	t.eq(ctx, vid_shared.VID_JoyState_GetAxis(js, 20, 1, 0), 0, "GetAxis: out of range axis 0")
	cl.cmd.forwardmove = 0
	js.axis[1] = R(-0.5) -- joy_axisforward 1, sensitivity -1: forward
	js.button[0] = 1
	local evs: { string } = {}
	local KE: any = keys
	local savedKE = keys.Key_Event
	KE.Key_Event = function(k: number, _a: number, d: boolean)
		table.insert(evs, k .. ":" .. tostring(d))
	end
	vid_shared.VID_ApplyJoyState(js)
	t.eq(ctx, cl.cmd.forwardmove, 200, "VID_ApplyJoyState: forwardmove = axis * -1 * cl_forwardspeed")
	t.eq(ctx, evs[1], K.K_JOY1 .. ":true", "button 0 pressed: K_JOY1 down")
	js.button[0] = 0
	vid_shared.VID_ApplyJoyState(js)
	t.eq(ctx, evs[2], K.K_JOY1 .. ":false", "released: K_JOY1 up")

	------------------------------------------------------------------------------------------------------------
	-- platform/input over a fake UserInputService
	------------------------------------------------------------------------------------------------------------
	-- vid_sdl.c MapKey for the common keys (KeyCode name -> keynum)
	local MAP = {
		{ "W", 119 },
		{ "A", 97 },
		{ "Z", 122 },
		{ "Zero", 48 },
		{ "Nine", 57 },
		{ "Return", 13 },
		{ "Escape", 27 },
		{ "Backspace", 127 },
		{ "Tab", 9 },
		{ "Space", 32 },
		{ "Up", 128 },
		{ "Down", 129 },
		{ "Left", 130 },
		{ "Right", 131 },
		{ "LeftAlt", 132 },
		{ "RightAlt", 132 },
		{ "LeftControl", 133 },
		{ "RightControl", 133 },
		{ "LeftShift", 134 },
		{ "RightShift", 134 },
		{ "F1", 135 },
		{ "F12", 146 },
		{ "Insert", 147 },
		{ "Delete", 148 },
		{ "PageDown", 149 },
		{ "PageUp", 150 },
		{ "Home", 151 },
		{ "End", 152 },
		{ "Pause", 153 },
		{ "NumLock", 154 },
		{ "CapsLock", 155 },
		{ "ScrollLock", 156 },
		{ "KeypadZero", 157 },
		{ "KeypadFive", 162 },
		{ "KeypadPeriod", 167 },
		{ "KeypadDivide", 168 },
		{ "KeypadEnter", 172 },
		{ "KeypadEquals", 173 },
		{ "Print", 174 },
		{ "Backquote", 96 },
		{ "Minus", 45 },
		{ "Equals", 61 },
		{ "LeftBracket", 91 },
		{ "BackSlash", 92 },
		{ "Semicolon", 59 },
		{ "Quote", 39 },
		{ "Comma", 44 },
		{ "Period", 46 },
		{ "Slash", 47 },
		{ "Tilde", 0 },
		{ "F13", 0 },
		{ "LeftSuper", 0 },
	}
	local mbad = {}
	for _, m in MAP do
		if input.MapKey(m[1], true) ~= m[2] then
			table.insert(mbad, m[1])
		end
	end
	t.eq(ctx, table.concat(mbad, ","), "", "platform key map = vid_sdl.c MapKey for " .. #MAP .. " keys")
	t.eq(ctx, input.MapKey("KeypadOne", true), K.K_KP_1, "KeypadOne with Num Lock: K_KP_1")
	t.eq(ctx, input.MapKey("KeypadOne", false), K.K_END, "KeypadOne without Num Lock: K_END")
	local uis: any = {
		InputBegan = signal(),
		InputEnded = signal(),
		InputChanged = signal(),
		MouseBehavior = "Default",
		MouseIconEnabled = true,
	}
	local fakeEnum = { MouseBehavior = { Default = "Default", LockCenter = "LockCenter" } }
	vid_shared.backend = {}
	local h = input.install({ UserInputService = uis, Enum = fakeEnum, keys = keys, vid_shared = vid_shared })
	table.clear(evs)
	local function key(n: string, down: boolean, processed: boolean?)
		local io = { UserInputType = en("Keyboard"), KeyCode = en(n) }
		if down then
			uis.InputBegan:Fire(io, processed or false)
		else
			uis.InputEnded:Fire(io, processed or false)
		end
	end
	KE.Key_Event = function(k: number, a: number, d: boolean)
		table.insert(evs, string.format("%d/%d/%s", k, a, if d then "d" else "u"))
	end
	key("W", true)
	key("W", false)
	key("LeftShift", true)
	key("W", true)
	key("One", true)
	key("One", false)
	key("W", false)
	key("LeftShift", false)
	t.eq(
		ctx,
		table.concat(evs, " "),
		"119/119/d 119/0/u 134/0/d 119/87/d 49/33/d 49/0/u 119/0/u 134/0/u",
		"keys: key number + the character on press (shifted), 0 on release"
	)
	table.clear(evs)
	key("LeftControl", true)
	key("V", true)
	key("V", false)
	key("LeftControl", false)
	t.eq(ctx, evs[2], "118/0/d", "ctrl held: no character")
	table.clear(evs)
	key("E", true, true)
	key("E", false, true)
	t.eq(ctx, #evs, 0, "gameProcessedEvent: nothing sent")
	uis.InputBegan:Fire({ UserInputType = en("MouseButton1") }, false)
	uis.InputEnded:Fire({ UserInputType = en("MouseButton1") }, false)
	uis.InputBegan:Fire({ UserInputType = en("MouseButton2") }, false)
	uis.InputBegan:Fire({ UserInputType = en("MouseButton3") }, false)
	uis.InputChanged:Fire({ UserInputType = en("MouseWheel"), Position = { X = 0, Y = 0, Z = -1 } }, false)
	t.eq(
		ctx,
		table.concat(evs, " "),
		"512/0/d 512/0/u 513/0/d 514/0/d 516/0/d 516/0/u",
		"buttons (left / right / middle = MOUSE1 / MOUSE2 / MOUSE3), wheel down"
	)
	uis.InputEnded:Fire({ UserInputType = en("MouseButton2") }, false)
	uis.InputEnded:Fire({ UserInputType = en("MouseButton3") }, false)
	table.clear(evs)
	h.textInput("h\195\169")
	t.eq(ctx, table.concat(evs, " "), "1/104/d 1/104/u 1/233/d 1/233/u", "TextBox text: K_TEXT per character")
	vid_shared.reset_state()
	vid_shared.VID_SetMouse(false, true, true)
	t.eq(ctx, uis.MouseBehavior, "LockCenter", "VID_SetMouse(relative) locks the mouse")
	t.eq(ctx, uis.MouseIconEnabled, false, "hidecursor hides it")
	uis.InputChanged:Fire(
		{ UserInputType = en("MouseMovement"), Delta = { X = 3.5, Y = -2 }, Position = { X = 10, Y = 20 } },
		false
	)
	uis.InputChanged:Fire(
		{ UserInputType = en("MouseMovement"), Delta = { X = 3, Y = -2 }, Position = { X = 11, Y = 21 } },
		false
	)
	local rx, ry = vid_shared.backend.GetRelativeMouseState()
	t.eq(ctx, rx * 100 + ry, 6 * 100 - 4, "relative motion accumulated (whole pixels)")
	local rx2 = vid_shared.backend.GetRelativeMouseState()
	t.eq(ctx, rx2, 0, "the half pixel stays")
	local wx, wy = vid_shared.backend.GetMouseState()
	t.eq(ctx, wx * 100 + wy, 1121, "window position")
	vid_shared.VID_SetMouse(false, false, false)
	t.eq(ctx, uis.MouseBehavior, "Default", "released")
	h.disconnect()
	KE.Key_Event = savedKE
	vid_shared.backend = {}
	vid_shared.reset_state()
	keys.reset_state()
	client.reset()
	cl_input.reset_state()
	fs.SetProvider(nil)
	console.sink = oldsink
end
