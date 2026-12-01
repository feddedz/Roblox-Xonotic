--!strict
--[[
	platform/input: the Roblox device side of DarkPlaces' input, replacing vid_sdl.c's SDL event loop
	(Sys_SendKeyEvents, MapKey, buttonremap) and the SDL mouse calls under engine/vid_shared.luau's
	VID_SetMouse / IN_Move (vid_shared.backend). Not a port: each mapping cites the vid_sdl.c code it mirrors.

	input.install(env) -> handle
	  env.UserInputService   the service (or a fake with InputBegan / InputEnded / InputChanged :Connect, the
	                         MouseBehavior / MouseIconEnabled properties, optional GetStringForKeyCode / IsKeyDown)
	  env.Enum               Roblox's Enum (or a fake: Enum.MouseBehavior.Default / LockCenter)
	  env.keys               engine/keys.luau (Key_Event)
	  env.vid_shared         engine/vid_shared.luau (its .backend is filled here)
	  env.clock              optional () -> seconds, for the key repeat (handle.step)
	  env.numlock            optional () -> boolean: the Num Lock state (SDL_GetModState() & KMOD_NUM); Roblox
	                         reports no lock state, default true
	handle.step()            once per frame: key auto-repeat (SDL sends repeated SDL_KEYDOWN while a key is held,
	                         Roblox fires InputBegan once), re-applies the mouse lock
	handle.textInput(text)   text typed into a TextBox (chat / console on Roblox): each character as
	                         vid_sdl.c's lone SDL_TEXTINPUT, Key_Event(K_TEXT, ch, true) + Key_Event(K_TEXT, ch, false)
	handle.disconnect()

	Events, as vid_sdl.c Sys_SendKeyEvents (SDL2) handles them:
	  * SDL_KEYDOWN + the SDL_TEXTINPUT that follows: one Key_Event(MapKey(sym), unicode, true). Roblox reports
	    no text with a key (InputObject has KeyCode only), so the character is the key's character on a US layout
	    (shifted when Shift is down, letters by Caps Lock too; none while Ctrl or Alt is down, none for keys
	    that type nothing: SDL sends no SDL_TEXTINPUT for them). Letters follow the user's layout through
	    UserInputService:GetStringForKeyCode (AZERTY: KeyCode.Q types 'a' and is key 'a', as SDL's keysym is
	    the layout's symbol). SDL_KEYUP: Key_Event(MapKey(sym), 0, false).
	  * SDL_MOUSEBUTTONDOWN / UP: buttonremap: left K_MOUSE1, middle K_MOUSE3, right K_MOUSE2 (Roblox has no
	    buttons 4 and up, so K_MOUSE4 .. K_MOUSE16 never come).
	  * SDL_MOUSEWHEEL: per notch Key_Event(K_MWHEELUP / K_MWHEELDOWN, 0, true) then (..., false); the notch
	    count is InputObject.Position.Z (InputChanged, UserInputType.MouseWheel), at least one per event.
	  * SDL_MOUSEMOTION is not used by DarkPlaces: IN_Move polls SDL_GetRelativeMouseState / SDL_GetMouseState;
	    here InputChanged MouseMovement accumulates .Delta (the motion, also while the mouse is locked) and keeps
	    .Position (the window position), which backend.GetRelativeMouseState / GetMouseState return. Pixels,
	    unscaled, as SDL's.
	  * gameProcessedEvent (a TextBox or Roblox GUI took the input): such a press is not sent; a release is always
	    sent for a key that was sent down (no stuck keys).
	  * VID_SetMouse's SDL_SetRelativeMouseMode -> UserInputService.MouseBehavior LockCenter / Default;
	    SDL_ShowCursor -> MouseIconEnabled; SDL_WarpMouseInWindow: Roblox cannot move the cursor (logged once;
	    not reached: relative mode always works, vid_stick_mouse 0).
	NOT YET PORTED (logged once when reached): touch (vid_sdl.c SDL_FINGER* / IN_Move_TouchScreen_*), gamepad
	(vid_sdl.c VID_BuildJoyState's SDL joystick: backend.Joystick is left nil, the joystick logic of
	vid_shared.luau is ready for it), the screen keyboard.
	Roblox documentation (raw.githubusercontent.com/Roblox/creator-docs, checked 2026-12-01): UserInputService
	(InputBegan / InputEnded / InputChanged, gameProcessedEvent, MouseBehavior, GetStringForKeyCode), InputObject
	(KeyCode, UserInputType, Position: Z = wheel direction, Delta), KeyCode, UserInputType, MouseBehavior.
]]
local input = {}

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- keys.h key numbers used here (engine/keys.luau keys.K has them all)
local K_TAB, K_ENTER, K_ESCAPE, K_SPACE, K_BACKSPACE = 9, 13, 27, 32, 127
local K_UPARROW, K_DOWNARROW, K_LEFTARROW, K_RIGHTARROW = 128, 129, 130, 131
local K_ALT, K_CTRL, K_SHIFT, K_F1 = 132, 133, 134, 135
local K_INS, K_DEL, K_PGDN, K_PGUP, K_HOME, K_END = 147, 148, 149, 150, 151, 152
local K_PAUSE, K_NUMLOCK, K_CAPSLOCK, K_SCROLLOCK = 153, 154, 155, 156
local K_KP_0, K_KP_PERIOD, K_KP_DIVIDE, K_KP_MULTIPLY = 157, 167, 168, 169
local K_KP_MINUS, K_KP_PLUS, K_KP_ENTER, K_KP_EQUALS, K_PRINTSCREEN = 170, 171, 172, 173, 174
local K_MOUSE1, K_MOUSE2, K_MOUSE3, K_MWHEELUP, K_MWHEELDOWN = 512, 513, 514, 515, 516
local K_TEXT = 1

--[[
	vid_sdl.c MapKey (L121-369): Enum.KeyCode name -> key number, for the same physical key on a US layout.
	A KeyCode missing here maps to 0, as MapKey's default.
]]
local KEYMAP: { [string]: number } = {
	Return = K_ENTER, -- SDLK_RETURN
	Escape = K_ESCAPE,
	Backspace = K_BACKSPACE,
	Tab = K_TAB,
	Space = K_SPACE,
	-- (SDLK_EXCLAIM '!': Roblox has no KeyCode.Exclaim)
	QuotedDouble = 34, -- SDLK_QUOTEDBL '"'
	Hash = 35,
	Percent = 37,
	Dollar = 36,
	Ampersand = 38,
	Quote = 39, -- SDLK_QUOTE '\''
	LeftParenthesis = 40,
	RightParenthesis = 41,
	Asterisk = 42,
	Plus = 43,
	Comma = 44,
	Minus = 45,
	Period = 46,
	Slash = 47,
	Zero = 48,
	One = 49,
	Two = 50,
	Three = 51,
	Four = 52,
	Five = 53,
	Six = 54,
	Seven = 55,
	Eight = 56,
	Nine = 57,
	Colon = 58,
	Semicolon = 59,
	LessThan = 60,
	Equals = 61,
	GreaterThan = 62,
	Question = 63,
	At = 64,
	LeftBracket = 91,
	BackSlash = 92,
	RightBracket = 93,
	Caret = 94,
	Underscore = 95,
	Backquote = 96,
	-- (Tilde, Pipe, LeftCurly, RightCurly: SDL has no such keysym, MapKey's 0)
	CapsLock = K_CAPSLOCK,
	Print = K_PRINTSCREEN, -- SDLK_PRINTSCREEN
	ScrollLock = K_SCROLLOCK,
	Pause = K_PAUSE,
	Insert = K_INS,
	Home = K_HOME,
	PageUp = K_PGUP,
	Delete = K_DEL, -- (K_BACKSPACE on __IPHONEOS__)
	End = K_END,
	PageDown = K_PGDN,
	Right = K_RIGHTARROW,
	Left = K_LEFTARROW,
	Down = K_DOWNARROW,
	Up = K_UPARROW,
	NumLock = K_NUMLOCK, -- SDLK_NUMLOCKCLEAR
	KeypadDivide = K_KP_DIVIDE,
	KeypadMultiply = K_KP_MULTIPLY,
	KeypadMinus = K_KP_MINUS,
	KeypadPlus = K_KP_PLUS,
	KeypadEnter = K_KP_ENTER,
	KeypadFive = K_KP_0 + 5, -- SDLK_KP_5: K_KP_5 whatever Num Lock says
	KeypadEquals = K_KP_EQUALS,
	LeftControl = K_CTRL,
	LeftShift = K_SHIFT,
	LeftAlt = K_ALT,
	RightControl = K_CTRL,
	RightShift = K_SHIFT,
	RightAlt = K_ALT,
	-- (LeftSuper / RightSuper / Menu / F13-F15 / SysReq / Break / Clear: commented out in MapKey, 0)
}
for i = 1, 12 do
	KEYMAP["F" .. i] = K_F1 + i - 1
end
do
	local letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
	for i = 1, 26 do
		KEYMAP[string.sub(letters, i, i)] = 96 + i -- SDLK_a .. SDLK_z: 'a' .. 'z'
	end
end
input.KEYMAP = KEYMAP

-- the keypad keys whose number depends on Num Lock: { with Num Lock, without } (MapKey L232-242)
local KEYPAD: { [string]: { number } } = {
	KeypadOne = { K_KP_0 + 1, K_END },
	KeypadTwo = { K_KP_0 + 2, K_DOWNARROW },
	KeypadThree = { K_KP_0 + 3, K_PGDN },
	KeypadFour = { K_KP_0 + 4, K_LEFTARROW },
	KeypadSix = { K_KP_0 + 6, K_RIGHTARROW },
	KeypadSeven = { K_KP_0 + 7, K_HOME },
	KeypadEight = { K_KP_0 + 8, K_UPARROW },
	KeypadNine = { K_KP_0 + 9, K_PGUP },
	KeypadZero = { K_KP_0, K_INS },
	KeypadPeriod = { K_KP_PERIOD, K_DEL },
}
input.KEYPAD = KEYPAD

-- MapKey(sym) for a KeyCode name
function input.MapKey(name: string, numlock: boolean): number
	local kp = KEYPAD[name]
	if kp then
		return if numlock then kp[1] else kp[2]
	end
	return KEYMAP[name] or 0
end

-- the characters a key types on a US layout (SDL_TEXTINPUT): { unshifted, shifted }
local US: { [string]: string } = {
	Zero = "0)",
	One = "1!",
	Two = "2@",
	Three = "3#",
	Four = "4$",
	Five = "5%",
	Six = "6^",
	Seven = "7&",
	Eight = "8*",
	Nine = "9(",
	Backquote = "`~",
	Minus = "-_",
	Equals = "=+",
	LeftBracket = "[{",
	RightBracket = "]}",
	BackSlash = "\\|",
	Semicolon = ";:",
	Quote = "'\"",
	Comma = ",<",
	Period = ".>",
	Slash = "/?",
	Space = "  ",
}
local KEYPADTEXT: { [string]: string } = {
	KeypadZero = "0",
	KeypadOne = "1",
	KeypadTwo = "2",
	KeypadThree = "3",
	KeypadFour = "4",
	KeypadFive = "5",
	KeypadSix = "6",
	KeypadSeven = "7",
	KeypadEight = "8",
	KeypadNine = "9",
	KeypadPeriod = ".",
	KeypadDivide = "/",
	KeypadMultiply = "*",
	KeypadMinus = "-",
	KeypadPlus = "+",
}
-- the single-character keys (punctuation KeyCodes): they type themselves
local SELF: { [string]: boolean } = {
	QuotedDouble = true,
	Hash = true,
	Dollar = true,
	Percent = true,
	Ampersand = true,
	LeftParenthesis = true,
	RightParenthesis = true,
	Asterisk = true,
	Plus = true,
	Colon = true,
	LessThan = true,
	GreaterThan = true,
	Question = true,
	At = true,
	Caret = true,
	Underscore = true,
}

-- the unicode character a key press types (0 = none): see the header
function input.KeyText(name: string, shift: boolean, caps: boolean, numlock: boolean, layoutletter: string?): number
	if #name == 1 and string.match(name, "%u") then
		local l = layoutletter or name
		local upper = shift ~= caps
		return string.byte(if upper then string.upper(l) else string.lower(l))
	end
	local us = US[name]
	if us then
		return string.byte(us, if shift then 2 else 1)
	end
	local kp = KEYPADTEXT[name]
	if kp then
		if KEYPAD[name] and not numlock then
			return 0
		end
		return string.byte(kp)
	end
	if SELF[name] then
		return KEYMAP[name]
	end
	return 0
end

function input.install(env: any): any
	local uis = env.UserInputService
	local keys = env.keys
	local vid_shared = env.vid_shared
	local Enum_ = env.Enum
	local function numlock(): boolean
		if env.numlock then
			return env.numlock()
		end
		return true
	end
	local clock = env.clock or os.clock

	local held: { [string]: { key: number, ascii: number, next: number } } = {} -- keys sent down, by KeyCode name
	local modifiers: { [string]: boolean } = {}
	local caps = false
	local relx, rely = 0, 0 -- the motion since the last GetRelativeMouseState
	local posx, posy = 0, 0 -- the window position
	local relative = false
	local conns: { any } = {}

	local function name(e: any): string
		return if e then e.Name else ""
	end
	local function Key_Event(k: number, a: number, down: boolean)
		keys.Key_Event(k, a, down)
	end

	-- the layout's letter for a letter KeyCode (GetStringForKeyCode), when it is a single letter
	local function layoutletter(kc: any, n: string): string?
		if #n == 1 and uis.GetStringForKeyCode then
			local ok, s = pcall(uis.GetStringForKeyCode, uis, kc)
			if ok and type(s) == "string" and #s == 1 and string.match(s, "%a") then
				return s
			end
		end
		return nil
	end

	-- selene: allow(if_same_then_else)
	local function onBegan(io: any, processed: boolean)
		local ty = name(io.UserInputType)
		if ty == "Keyboard" then
			local n = name(io.KeyCode)
			if n == "LeftShift" or n == "RightShift" or n == "LeftControl" or n == "RightControl" then
				modifiers[n] = true
			elseif n == "LeftAlt" or n == "RightAlt" then
				modifiers[n] = true
			elseif n == "CapsLock" then
				caps = not caps
			end
			if processed then
				return
			end
			local ll = layoutletter(io.KeyCode, n)
			local keycode = if ll then string.byte(string.lower(ll)) else input.MapKey(n, numlock())
			local shift = modifiers.LeftShift or modifiers.RightShift or false
			local ctrlalt = modifiers.LeftControl
				or modifiers.RightControl
				or modifiers.LeftAlt
				or modifiers.RightAlt
				or false
			local unicode = if ctrlalt then 0 else input.KeyText(n, shift, caps, numlock(), ll)
			held[n] = { key = keycode, ascii = unicode, next = clock() + 0.5 }
			Key_Event(keycode, unicode, true)
		elseif ty == "MouseButton1" or ty == "MouseButton2" or ty == "MouseButton3" then
			if processed then
				return
			end
			local k = if ty == "MouseButton1" then K_MOUSE1 elseif ty == "MouseButton2" then K_MOUSE2 else K_MOUSE3
			held[ty] = { key = k, ascii = 0, next = math.huge }
			Key_Event(k, 0, true)
		elseif ty == "Touch" then
			notPorted("platform/input touch (vid_sdl.c SDL_FINGERDOWN, IN_Move_TouchScreen_Quake)")
		elseif string.sub(ty, 1, 7) == "Gamepad" then
			notPorted("platform/input gamepad (vid_sdl.c VID_BuildJoyState: vid_shared.backend.Joystick)")
		end
	end

	local function onEnded(io: any, _processed: boolean)
		local ty = name(io.UserInputType)
		local n = if ty == "Keyboard" then name(io.KeyCode) else ty
		if ty == "Keyboard" then
			modifiers[n] = nil
		end
		local h = held[n]
		if h then
			held[n] = nil
			Key_Event(h.key, 0, false)
		end
	end

	local function onChanged(io: any, processed: boolean)
		local ty = name(io.UserInputType)
		if ty == "MouseMovement" then
			local d, p = io.Delta, io.Position
			if d then
				relx += d.X
				rely += d.Y
			end
			if p then
				posx, posy = p.X, p.Y
			end
		elseif ty == "MouseWheel" then
			if processed then
				return
			end
			local z = if io.Position then io.Position.Z else 0
			local i = if z > 0 then math.max(1, math.floor(z)) elseif z < 0 then math.min(-1, math.ceil(z)) else 0
			while i > 0 do
				i -= 1
				Key_Event(K_MWHEELUP, 0, true)
				Key_Event(K_MWHEELUP, 0, false)
			end
			while i < 0 do
				i += 1
				Key_Event(K_MWHEELDOWN, 0, true)
				Key_Event(K_MWHEELDOWN, 0, false)
			end
		end
	end

	table.insert(conns, uis.InputBegan:Connect(onBegan))
	table.insert(conns, uis.InputEnded:Connect(onEnded))
	table.insert(conns, uis.InputChanged:Connect(onChanged))

	local function applyMouseBehavior()
		uis.MouseBehavior = if relative then Enum_.MouseBehavior.LockCenter else Enum_.MouseBehavior.Default
	end

	local backend = vid_shared.backend
	-- SDL_SetRelativeMouseMode(relative) == 0
	backend.SetRelativeMouseMode = function(rel: boolean): boolean
		relative = rel
		relx, rely = 0, 0
		applyMouseBehavior()
		return true
	end
	-- SDL_ShowCursor
	backend.ShowCursor = function(show: boolean)
		uis.MouseIconEnabled = show
	end
	-- SDL_GetRelativeMouseState: whole pixels since the last call (the fraction stays for the next one)
	backend.GetRelativeMouseState = function(): (number, number)
		local x = if relx >= 0 then math.floor(relx) else math.ceil(relx)
		local y = if rely >= 0 then math.floor(rely) else math.ceil(rely)
		relx -= x
		rely -= y
		return x, y
	end
	-- SDL_GetMouseState
	backend.GetMouseState = function(): (number, number)
		return math.floor(posx), math.floor(posy)
	end
	backend.WarpMouseInWindow = function(_x: number, _y: number)
		notPorted("SDL_WarpMouseInWindow (Roblox cannot move the cursor)")
	end
	backend.HasScreenKeyboardSupport = function(): boolean
		return false
	end

	local handle = {}
	-- key auto-repeat and the mouse lock (see the header)
	function handle.step()
		local now = clock()
		for _, h in held do
			if now >= h.next then
				h.next = now + 1 / 30
				Key_Event(h.key, h.ascii, true)
			end
		end
		if relative then
			applyMouseBehavior()
		end
	end
	-- text from a TextBox: vid_sdl.c's lone SDL_TEXTINPUT (L1381-1390)
	function handle.textInput(text: string)
		for _, cp in utf8.codes(text) do
			Key_Event(K_TEXT, cp, true)
			Key_Event(K_TEXT, cp, false)
		end
	end
	function handle.disconnect()
		for _, c in conns do
			c:Disconnect()
		end
		table.clear(conns)
	end
	return handle
end

return input
