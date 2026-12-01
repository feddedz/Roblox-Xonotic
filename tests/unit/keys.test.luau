--!strict
-- keys.c (engine/keys.luau): the key name table against keys.c's (parsed from work/source when present), the bind
-- commands and bind maps, bindlist / Key_WriteBindings text, Key_FindKeysForCommand, Key_Event routing for each
-- key_dest (game binds with the key number, no repeat spam, csqc consumption, console, toggleconsole, escape
-- rules, message line, menu, void, F keys, the event queue, Key_ReleaseAll) and the console edit line (cursor
-- movement, insert / overwrite, UTF-8, colour codes, history, Ctrl-Tab). Expectations derived from keys.c.
local t = require("../_lib/t")
local lfs = require("@lune/fs")
local cmd = require("../../engine/cmd")
local console = require("../../engine/console")
local csprogs = require("../../engine/csprogs")
local cvar = require("../../engine/cvar")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local keys = require("../../engine/keys")

local K = keys.K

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
	host.Host_Init_Dedicated({ maxclients = 1, client = true })
	local function run(text: string)
		cmd.Cbuf_AddText(text .. "\n")
		cmd.Cbuf_Execute()
	end
	local function lastline(): string
		return lines[#lines] or ""
	end

	------------------------------------------------------------------------------------------------------------
	-- the key names
	------------------------------------------------------------------------------------------------------------
	local src = "work/source/Xonotic/source/darkplaces/keys.c"
	local table_c: { { any } } = {}
	if lfs.isFile(src) then
		local text = lfs.readFile(src)
		local a = string.find(text, "keynames%[%] = {")
		local b = string.find(text, "{NULL, 0}", a or 1, true)
		local body = string.sub(text, a or 1, b or 0)
		for name, val in string.gmatch(body, '{"([%w_]+)",%s*([^}]-)%s*}') do
			local num
			local ch = string.match(val, "^'(.+)'$")
			if ch then
				num = if ch == "\\'" then 39 elseif ch == "\\\\" then 92 else string.byte(ch)
			else
				num = K[val]
			end
			table.insert(table_c, { name, num })
		end
		t.eq(ctx, #table_c, #keys.keynames, "the key name table has keys.c's length")
	else
		for _, kn in keys.keynames do
			table.insert(table_c, kn)
		end
	end
	local firstname: { [number]: string } = {}
	local bad = 0
	for i, kn in table_c do
		local name, num = kn[1], kn[2]
		if num == nil then
			bad += 1
			continue
		end
		if firstname[num] == nil then
			firstname[num] = name
		end
		local mine = keys.keynames[i]
		if not mine or mine[1] ~= name or mine[2] ~= num then
			bad += 1
		end
		if keys.Key_StringToKeynum(name) ~= num or keys.Key_StringToKeynum(string.lower(name)) ~= num then
			bad += 1
		end
	end
	t.eq(ctx, bad, 0, "every key name of keys.c: same order and number, Key_StringToKeynum (any case)")
	local bad2 = 0
	for num, name in firstname do
		if keys.Key_KeynumToString(num) ~= name then
			bad2 += 1
		end
	end
	t.eq(ctx, bad2, 0, "Key_KeynumToString gives the first name of the table (KP_INS for K_KP_0)")
	t.eq(ctx, K.K_KP_0, 157, "K_KP_0 = 157")
	t.eq(ctx, K.K_MWHEELDOWN, 516, "K_MWHEELDOWN = 516")
	t.eq(ctx, K.K_JOY_RIGHT, 843, "K_JOY_RIGHT = 843")
	t.eq(ctx, keys.Key_KeynumToString(K.K_KP_0), "KP_INS", "KP_0 prints as KP_INS")
	t.eq(ctx, keys.Key_StringToKeynum("A"), 97, "single character: tolower")
	t.eq(ctx, keys.Key_StringToKeynum(""), -1, "empty: -1")
	t.eq(ctx, keys.Key_StringToKeynum("NOSUCHKEY"), -1, "unknown name: -1")
	t.eq(ctx, keys.Key_KeynumToString(97), "a", "printable: the character")
	t.eq(ctx, keys.Key_KeynumToString(59), "SEMICOLON", "';' prints as SEMICOLON")
	t.eq(ctx, keys.Key_KeynumToString(1), "<UNKNOWN KEYNUM>", "K_TEXT has no name")
	t.eq(ctx, keys.Key_KeynumToString(-1), "<KEY NOT FOUND>", "-1")
	t.eq(ctx, keys.Key_KeynumToString(200), string.char(200), "200: a one-byte string")

	------------------------------------------------------------------------------------------------------------
	-- bind commands, bind maps
	------------------------------------------------------------------------------------------------------------
	run("bind w +forward")
	run("bind UPARROW +forward")
	t.eq(ctx, keys.keybindings[0][119], "+forward", "bind w +forward")
	run("bind w")
	t.eq(ctx, lastline(), '"w" = "+forward"', "bind w prints the binding")
	run("bind x")
	t.eq(ctx, lastline(), '"x" is not bound', "bind x: not bound")
	run("bind NOSUCH foo")
	t.eq(ctx, lastline(), '"NOSUCH" isn\'t a valid key', "bind of an unknown key")
	run('in_bind 1 x "say \\"hi\\""')
	t.eq(ctx, keys.keybindings[1][120], 'say "hi"', "in_bind 1 x")
	run("in_bind 0x2 y foo bar")
	t.eq(
		ctx,
		lastline(),
		"in_bind <bindmap> <key> [command] : attach a command to a key",
		"in_bind takes one command argument"
	)
	run('in_bind 0x2 y "foo bar"')
	t.eq(ctx, keys.keybindings[2][121], "foo bar", "in_bind 0x2 (strtol base 0) y")
	run("in_bind 8 y foo")
	t.eq(ctx, lastline(), "8 isn't a valid bindmap", "in_bind 8: no such bindmap")
	run("in_bind 1x y foo")
	t.eq(ctx, lastline(), "1x isn't a valid bindmap", "in_bind 1x: trailing garbage")
	run("in_unbind 2 y")
	t.eq(ctx, keys.keybindings[2][121], nil, "in_unbind 2 y")
	table.clear(lines)
	run("bindlist")
	t.eq(ctx, #lines, 2, "bindlist: two binds in bindmap 0")
	t.eq(ctx, lines[1], '^2w ^7= "+forward"', "bindlist line")
	t.eq(ctx, lines[2], '^2UPARROW ^7= "+forward"', "bindlist second line")
	table.clear(lines)
	run("in_bindlist")
	t.eq(ctx, lines[3], '^3bindmap 1: ^2x ^7= "say \\"hi\\""', "in_bindlist: bindmap 1 quoted")
	t.eq(
		ctx,
		keys.Key_WriteBindings(nil),
		'bind w "+forward"\nbind UPARROW "+forward"\nin_bind 1 x "say \\"hi\\""\n',
		"Key_WriteBindings"
	)
	local fk = keys.Key_FindKeysForCommand("+forward", 5, 0)
	t.eq(ctx, table.concat(fk, ","), "119,128,-1,-1,-1", "Key_FindKeysForCommand")
	t.eq(ctx, keys.Key_GetBind(120, -1), nil, "Key_GetBind -1: bindmaps 0 / 0")
	run("in_bindmap 1 0")
	t.eq(ctx, keys.Key_GetBind(120, -1), 'say "hi"', "in_bindmap 1 0: x from bindmap 1")
	t.eq(ctx, keys.Key_GetBind(119, -1), "+forward", "w falls back to bindmap 0")
	local fg, bg = keys.Key_GetBindMap()
	t.eq(ctx, fg * 10 + bg, 10, "Key_GetBindMap")
	t.ok(ctx, keys.Key_SetBindMap(0, -1) and not keys.Key_SetBindMap(8, 0), "Key_SetBindMap")
	t.ok(ctx, not keys.Key_SetBinding(-1, 0, "x") and not keys.Key_SetBinding(1024, 0, "x"), "Key_SetBinding range")
	run("unbind UPARROW")
	t.eq(ctx, keys.keybindings[0][K.K_UPARROW], nil, "unbind")
	run("unbindall")
	t.eq(ctx, keys.keybindings[1][120], nil, "unbindall: every bindmap")
	t.eq(ctx, keys.keybindings[0][119], nil, "unbindall: bindmap 0")

	------------------------------------------------------------------------------------------------------------
	-- Key_Event routing
	------------------------------------------------------------------------------------------------------------
	local hooks: { string } = {}
	keys.hooks.MR_ToggleMenu = function(m: number)
		table.insert(hooks, "MR_ToggleMenu " .. m)
	end
	keys.hooks.MR_KeyEvent = function(k: number, a: number, d: boolean)
		table.insert(hooks, string.format("MR_KeyEvent %d %d %s", k, a, tostring(d)))
	end
	keys.hooks.Con_ToggleConsole_f = function()
		table.insert(hooks, "Con_ToggleConsole_f")
		keys.key_consoleactive = bit32.bxor(keys.key_consoleactive, keys.KEY_CONSOLEACTIVE_USER)
	end
	local pending = cmd.pending
	local function flush()
		cmd.Cbuf_Execute()
	end
	run("bind w +forward")
	run("bind e +hook")
	run("bind F1 vyes")
	run("bind ` toggleconsole")
	flush()
	keys.key_dest = keys.key_game
	keys.Key_Event(119, 119, true)
	t.eq(ctx, pending(), "+forward 119\n", "game: +forward with the key number")
	keys.Key_Event(119, 119, true)
	t.eq(ctx, pending(), "+forward 119\n", "game: no repeat spam")
	t.eq(ctx, keys.keydown[120], 2, "keydown counts to 2 (repeating)")
	keys.Key_Event(119, 0, false)
	t.eq(ctx, pending(), "+forward 119\n-forward 119\n", "game: -forward with the key number on release")
	flush()
	run("bind k kill")
	flush()
	keys.Key_Event(107, 107, true)
	keys.Key_Event(107, 107, false)
	t.eq(ctx, pending(), "kill\n", "a non-button bind: on press only")
	flush()
	-- csqc consumes the event: no bind
	local saved = csprogs.CL_VM_InputEvent
	local got: { number } = {}
	(csprogs :: any).CL_VM_InputEvent = function(ty: number, x: number, y: number): boolean
		table.insert(got, ty * 10000 + x * 10 + (if y ~= 0 then 1 else 0))
		return true
	end
	keys.Key_Event(119, 119, true)
	keys.Key_Event(119, 119, false)
	t.eq(ctx, pending(), "", "CL_VM_InputEvent returning true stops the bind")
	t.eq(ctx, table.concat(got, ","), "1191,11191", "CL_VM_InputEvent(0, key, ascii) then (1, key, ascii of the press)");
	(csprogs :: any).CL_VM_InputEvent = saved
	-- F keys run their bind in any key_dest but key_menu_grabbed
	keys.key_dest = keys.key_menu
	keys.Key_Event(K.K_F1, 0, true)
	keys.Key_Event(K.K_F1, 0, false)
	t.eq(ctx, pending(), "vyes\n", "F1 in the menu runs its bind")
	flush()
	keys.key_dest = keys.key_menu_grabbed
	table.clear(hooks)
	keys.Key_Event(K.K_F1, 0, true)
	keys.Key_Event(K.K_F1, 0, false)
	t.eq(ctx, pending(), "", "F1 with the menu grabbing the keyboard: no bind")
	t.eq(ctx, hooks[1], "MR_KeyEvent 135 0 true", "menu grabbed: MR_KeyEvent")
	-- the menu, toggleconsole in the menu
	keys.key_dest = keys.key_menu
	table.clear(hooks)
	keys.Key_Event(97, 97, true)
	keys.Key_Event(97, 97, false)
	t.eq(ctx, table.concat(hooks, "|"), "MR_KeyEvent 97 97 true|MR_KeyEvent 97 97 false", "menu: MR_KeyEvent down / up")
	keys.Key_Event(96, 96, true)
	t.eq(ctx, pending(), "toggleconsole\n", "toggleconsole in the menu: deferred")
	table.clear(hooks)
	keys.Key_Event(96, 96, false)
	t.eq(ctx, #hooks, 0, "its release goes nowhere (key_void)")
	flush()
	-- escape
	keys.key_dest = keys.key_game
	table.clear(hooks)
	keys.Key_Event(K.K_ESCAPE, 27, true)
	keys.Key_Event(K.K_ESCAPE, 27, true)
	keys.Key_Event(K.K_ESCAPE, 27, false)
	t.eq(ctx, table.concat(hooks, "|"), "MR_ToggleMenu 1", "escape in game: the menu once (repeat ignored)")
	table.clear(hooks)
	keys.Key_Event(K.K_SHIFT, 0, true)
	keys.Key_Event(K.K_ESCAPE, 27, true)
	keys.Key_Event(K.K_ESCAPE, 27, false)
	keys.Key_Event(K.K_SHIFT, 0, false)
	t.eq(ctx, table.concat(hooks, "|"), "Con_ToggleConsole_f", "shift-escape toggles the console")
	t.eq(ctx, keys.key_consoleactive, keys.KEY_CONSOLEACTIVE_USER, "console active (user)")
	flush()
	-- the console gets the keys; the up events go nowhere; toggleconsole closes it at the line start
	keys.Key_ClearEditLine(0)
	keys.Key_Event(97, 97, true)
	keys.Key_Event(97, 97, false)
	t.eq(ctx, keys.key_line, "]a", "console: typing")
	t.eq(ctx, pending(), "", "console: no bind")
	table.clear(hooks)
	keys.Key_Event(96, 96, true)
	t.eq(ctx, #hooks, 0, "toggleconsole key not at the line start (con_closeontoggleconsole 1): typed")
	t.eq(ctx, keys.key_line, "]a`", "the backquote was typed")
	keys.Key_Event(96, 96, false)
	keys.Key_ClearEditLine(0)
	keys.Key_Event(96, 96, true)
	keys.Key_Event(96, 96, false)
	t.eq(ctx, hooks[1], "Con_ToggleConsole_f", "toggleconsole key at the line start closes the console")
	t.eq(ctx, keys.key_consoleactive, 0, "console closed")
	-- escape with a forced console: clears the user bit, opens the menu
	keys.key_consoleactive = keys.KEY_CONSOLEACTIVE_FORCED + keys.KEY_CONSOLEACTIVE_USER
	table.clear(hooks)
	keys.Key_Event(K.K_ESCAPE, 27, true)
	keys.Key_Event(K.K_ESCAPE, 27, false)
	t.eq(ctx, keys.key_consoleactive, keys.KEY_CONSOLEACTIVE_FORCED, "forced console: escape clears the user bit")
	t.eq(ctx, hooks[1], "MR_ToggleMenu 1", "and toggles the menu")
	keys.key_consoleactive = 0
	-- the message line
	keys.key_dest = keys.key_message
	keys.chat_mode = -1
	for _, c in { 115, 101, 116, 32, 107, 116, 95, 99, 104, 97, 116, 32, 53, 120 } do -- "set kt_chat 5x"
		keys.Key_Event(c, c, true)
		keys.Key_Event(c, c, false)
	end
	keys.Key_Event(K.K_BACKSPACE, 0, true)
	keys.Key_Event(K.K_BACKSPACE, 0, false)
	t.eq(ctx, keys.chat_buffer, "set kt_chat 5", "message line: typing and backspace")
	keys.Key_Event(K.K_ENTER, 13, true)
	keys.Key_Event(K.K_ENTER, 13, false)
	t.eq(ctx, cvar.Cvar_VariableString("kt_chat").str, "5", "chat_mode -1: Cmd_ExecuteString of the line")
	t.eq(ctx, keys.key_dest, keys.key_game, "enter: back to the game")
	keys.key_dest = keys.key_message
	keys.chat_mode = 0
	keys.Key_Event(104, 104, true)
	keys.Key_Event(104, 104, false)
	keys.Key_Event(K.K_ENTER, 13, true)
	t.eq(ctx, lastline(), 'Can\'t "say  h", not connected', 'chat_mode 0: "say " plus a space (C quirk)')
	keys.Key_Event(K.K_ENTER, 13, false)
	keys.key_dest = keys.key_message
	keys.Key_Event(104, 104, true)
	keys.Key_Event(104, 104, false)
	keys.Key_Event(K.K_ESCAPE, 27, true)
	keys.Key_Event(K.K_ESCAPE, 27, false)
	t.eq(ctx, keys.key_dest * 100 + #keys.chat_buffer, 0, "escape aborts the message line")
	-- key_void
	keys.key_dest = keys.key_void
	keys.Key_Event(119, 119, true)
	keys.Key_Event(119, 119, false)
	t.eq(ctx, pending(), "", "key_void: nothing")
	keys.key_dest = keys.key_game
	-- the event queue
	keys.Key_EventQueue_Block()
	keys.Key_Event(119, 119, true)
	t.eq(ctx, pending(), "", "blocked: queued")
	keys.Key_EventQueue_Unblock()
	t.eq(ctx, pending(), "+forward 119\n", "unblocked: delivered")
	-- Key_ReleaseAll
	keys.Key_Event(101, 101, true)
	flush()
	keys.Key_ReleaseAll()
	t.eq(ctx, pending(), "-hook 101\n-forward 119\n", "Key_ReleaseAll releases every down key in key order")
	flush()
	-- two keys on +forward
	run("bind UPARROW +forward")
	keys.Key_Event(119, 119, true)
	keys.Key_Event(K.K_UPARROW, 0, true)
	keys.Key_Event(119, 119, false)
	t.eq(ctx, pending(), "+forward 119\n+forward 128\n-forward 119\n", "two keys: each sends its number")
	keys.Key_Event(K.K_UPARROW, 0, false)
	flush()

	------------------------------------------------------------------------------------------------------------
	-- the console edit line
	------------------------------------------------------------------------------------------------------------
	local KC = keys.Key_Console
	local function typestr(s: string)
		for i = 1, #s do
			KC(string.byte(s, i), string.byte(s, i))
		end
	end
	local function ctrl(on: boolean)
		keys.keydown[K.K_CTRL + 1] = if on then 1 else 0
	end
	local function shift(on: boolean)
		keys.keydown[K.K_SHIFT + 1] = if on then 1 else 0
	end
	keys.Key_ClearEditLine(0)
	typestr("abc")
	t.eq(ctx, keys.key_line .. keys.key_linepos, "]abc4", "typing")
	KC(K.K_LEFTARROW, 0)
	KC(88, 88) -- 'X'
	t.eq(ctx, keys.key_line .. keys.key_linepos, "]abXc4", "left arrow, insert")
	KC(K.K_HOME, 0)
	t.eq(ctx, keys.key_linepos, 1, "home")
	KC(K.K_DEL, 0)
	t.eq(ctx, keys.key_line, "]bXc", "delete at the cursor")
	KC(K.K_END, 0)
	KC(K.K_BACKSPACE, 0)
	t.eq(ctx, keys.key_line .. keys.key_linepos, "]bX3", "end, backspace")
	KC(K.K_INS, 0)
	KC(K.K_LEFTARROW, 0)
	KC(89, 89) -- 'Y' overwrites X
	t.eq(ctx, keys.key_line .. keys.key_linepos, "]bY3", "insert key: overwrite mode")
	KC(K.K_INS, 0)
	KC(K.K_KP_HOME, 55)
	t.eq(ctx, keys.key_line, "]bY7", "keypad keys type their character (KP_HOME = '7')")
	-- UTF-8
	cvar.Cvar_SetValue("utf8_enable", 1)
	keys.Key_ClearEditLine(0)
	KC(0xE9, 0xE9)
	KC(97, 97)
	t.eq(ctx, keys.key_line .. keys.key_linepos, "]\195\169a4", "UTF-8 input: two bytes")
	KC(K.K_LEFTARROW, 0)
	KC(K.K_LEFTARROW, 0)
	t.eq(ctx, keys.key_linepos, 1, "left arrow skips the whole character")
	KC(K.K_RIGHTARROW, 0)
	t.eq(ctx, keys.key_linepos, 3, "right arrow too")
	KC(K.K_BACKSPACE, 0)
	t.eq(ctx, keys.key_line .. keys.key_linepos, "]a1", "backspace removes the whole character")
	cvar.Cvar_SetValue("utf8_enable", 0)
	-- colour codes (shift + arrows)
	keys.Key_ClearEditLine(0)
	typestr("a^1bc")
	KC(K.K_LEFTARROW, 0)
	KC(K.K_LEFTARROW, 0)
	shift(true)
	KC(K.K_LEFTARROW, 0)
	t.eq(ctx, keys.key_linepos, 1, "shift-left skips the colour code")
	KC(K.K_RIGHTARROW, 0)
	t.eq(ctx, keys.key_linepos, 4, "shift-right: past the character and the colour code after it")
	shift(false)
	-- words (ctrl + arrows), ctrl-u
	keys.Key_ClearEditLine(0)
	typestr("say hello world")
	ctrl(true)
	KC(K.K_LEFTARROW, 0)
	t.eq(ctx, keys.key_linepos, 11, "ctrl-left: start of the word")
	KC(K.K_LEFTARROW, 0)
	t.eq(ctx, keys.key_linepos, 5, "ctrl-left again")
	KC(K.K_RIGHTARROW, 0)
	t.eq(ctx, keys.key_linepos, 11, "ctrl-right: past the separators")
	KC(117, 117) -- ^u
	t.eq(ctx, keys.key_line .. keys.key_linepos, "]1", "ctrl-u clears the line")
	ctrl(false)
	-- Ctrl-Tab appends a cvar's value
	run("set kt_val 42")
	typestr("kt_val")
	ctrl(true)
	KC(K.K_TAB, 0)
	ctrl(false)
	t.eq(ctx, keys.key_line .. "|" .. keys.key_linepos, "]kt_val 42|10", "ctrl-tab: the cvar value")
	-- history
	keys.Key_ClearEditLine(0)
	typestr("echo one")
	KC(K.K_ENTER, 13)
	typestr("echo two")
	KC(K.K_ENTER, 13)
	t.eq(ctx, pending(), "echo one\necho two\n", "enter: the line into the command buffer")
	flush()
	t.eq(ctx, table.concat(keys.history_lines(), "|"), "echo one|echo two", "history")
	typestr("ec")
	KC(K.K_UPARROW, 0)
	t.eq(ctx, keys.key_line, "]echo two", "up: last line")
	KC(K.K_UPARROW, 0)
	t.eq(ctx, keys.key_line, "]echo one", "up again")
	KC(K.K_UPARROW, 0)
	t.eq(ctx, keys.key_line, "]echo one", "up at the first line stays")
	KC(K.K_DOWNARROW, 0)
	KC(K.K_DOWNARROW, 0)
	t.eq(ctx, keys.key_line .. keys.key_linepos, "]ec3", "down past the last: the saved line")
	keys.Key_ClearEditLine(0)
	typestr("rcon_password x")
	KC(K.K_ENTER, 13)
	flush()
	t.eq(ctx, #keys.history_lines(), 2, "rcon_password is not put into the history")
	keys.Key_ClearEditLine(0)
	typestr("one")
	ctrl(true)
	KC(114, 114) -- ^r
	ctrl(false)
	local hl, found = keys.history_state()
	t.ok(ctx, hl == 0 and found, "ctrl-r: backwards search finds 'echo one'")
	KC(K.K_UPARROW, 0)
	t.eq(ctx, keys.key_line, "]echo one", "up fetches the match")
	cmd.Cbuf_AddText("history\n")
	table.clear(lines)
	flush()
	t.eq(ctx, lines[1], "^3   1^7 echo one", "history command")

	keys.hooks = {}
	keys.reset_state()
	require("../../engine/client").reset() -- (Host_Init with a client left cls.state ca_disconnected)
	fs.SetProvider(nil)
	console.sink = oldsink
end
