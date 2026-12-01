--!strict
--[[
	Copyright (C) 1996-1997  Id Software, Inc.

	This program is free software; you can redistribute it and/or
	modify it under the terms of the GNU General Public License
	as published by the Free Software Foundation; either version 2
	of the License, or (at your option) any later version.

	This program is distributed in the hope that it will be useful,
	but WITHOUT ANY WARRANTY; without even the implied warranty of
	MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.

	See the GNU General Public License for more details.

	You should have received a copy of the GNU General Public License
	along with this program; if not, write to:

		Free Software Foundation, Inc.
		59 Temple Place - Suite 330
		Boston, MA  02111-1307, USA
]]
--[[
	Port of keys.c (and the keynum_t / keydest_t enums of keys.h) @xonotic-v0.8.6, complete: the console edit
	line and its history, the chat message line, the key names, the bind maps and their console commands,
	Key_WriteBindings, Key_Init / Key_Shutdown, Key_Event with its routing, the event queue, Key_ReleaseAll.
	This module owns keys.c's globals: keys.key_dest, keys.key_consoleactive, keys.key_line / keys.key_linepos /
	keys.key_insert, keys.keybindings[bindmap][key] (nil = NULL), keys.chat_mode / keys.chat_buffer /
	keys.chat_bufferlen. engine/cl_input.luau forwards its key_dest / key_consoleactive fields here.
	C strings: key_line and chat_buffer are Luau strings holding the bytes before the terminating NUL (strlen =
	#s); a C index i of key_line is byte i + 1 of the string.
	The conbuffer_t history is ported here from console.c (ConBuffer_Init / Clear / DeleteLine / BytesLeft /
	AddLine / GetLine; the cyclic text buffer is modelled by line offsets, the text kept per line), so are
	utf8lib.c's u8_prevbyte / u8_charidx (engine/utf8lib.luau has not got them).
	Functions of other C files that are not ported go through keys.hooks.<C name> (nil = log NOT YET PORTED once):
	Con_ToggleConsole_f(), Con_CompleteCommandLine() (console.c), Nicks_CompleteChatLine(buffer, size, pos) ->
	(newpos, newbuffer) (console.c), Sys_GetClipboardData() -> string|nil (sys), MR_ToggleMenu(mode),
	MR_KeyEvent(key, ascii, down) (menu.c: the menu VM is not ported), CL_Video_KeyEvent(key, ascii, down)
	(cl_video.c). console.c's con_backscroll is keys.con_backscroll until console.c is ported; con_textsize is
	read from the cvar when registered (Con_Init), else its static default 8.
	CL_VM_InputEvent is engine/csprogs.luau's, called as C calls it.
]]
local client = require("./client")
local cmd = require("./cmd")
local console = require("./console")
local cvar = require("./cvar")
local filematch = require("./filematch")
local fs = require("./fs")
local libc = require("./_port/libc")
local utf8lib = require("./utf8lib")

local keys = {}

local band, bnot = bit32.band, bit32.bnot
local Con_Printf, Con_Print = console.Con_Printf, console.Con_Print

-- quakedef.h
local MAX_INPUTLINE = 16384 -- L128
local CON_TEXTSIZE = 1048576 -- L129
local HIST_TEXTSIZE = 262144 -- L131
local HIST_MAXLINES = 4096 -- L132
local MAX_BINDMAPS = 8 -- L186
keys.MAX_BINDMAPS = MAX_BINDMAPS
-- draw.h
local STRING_COLOR_TAG = 94 -- '^'
local STRING_COLOR_RGB_TAG_CHAR = 120 -- 'x'

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- the functions of other C files keys.c calls that are not ported (see the header)
keys.hooks = {} :: { [string]: any }
local function hook(name: string, where: string, ...: any): any
	local f = keys.hooks[name]
	if f then
		return f(...)
	end
	notPorted(name .. " (" .. where .. ")")
	return nil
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

--[[
	keys.h: keynum_t (the key numbers that should be passed to Key_Event) and keydest_t
]]
local K: { [string]: number } = {}
do
	K.K_TEXT = 1 -- used only for unicode character input
	K.K_TAB = 9
	K.K_ENTER = 13
	K.K_ESCAPE = 27
	K.K_SPACE = 32
	-- normal keys should be passed as lowercased ascii
	local seq = {
		"K_BACKSPACE",
		"K_UPARROW",
		"K_DOWNARROW",
		"K_LEFTARROW",
		"K_RIGHTARROW",
		"K_ALT",
		"K_CTRL",
		"K_SHIFT",
		"K_F1",
		"K_F2",
		"K_F3",
		"K_F4",
		"K_F5",
		"K_F6",
		"K_F7",
		"K_F8",
		"K_F9",
		"K_F10",
		"K_F11",
		"K_F12",
		"K_INS",
		"K_DEL",
		"K_PGDN",
		"K_PGUP",
		"K_HOME",
		"K_END",
		"K_PAUSE",
		"K_NUMLOCK",
		"K_CAPSLOCK",
		"K_SCROLLOCK",
		"K_KP_0",
		"K_KP_1",
		"K_KP_2",
		"K_KP_3",
		"K_KP_4",
		"K_KP_5",
		"K_KP_6",
		"K_KP_7",
		"K_KP_8",
		"K_KP_9",
		"K_KP_PERIOD",
		"K_KP_DIVIDE",
		"K_KP_MULTIPLY",
		"K_KP_MINUS",
		"K_KP_PLUS",
		"K_KP_ENTER",
		"K_KP_EQUALS",
		"K_PRINTSCREEN",
	}
	for i, n in seq do
		K[n] = 127 + i - 1
	end
	K.K_KP_INS = K.K_KP_0
	K.K_KP_END = K.K_KP_1
	K.K_KP_DOWNARROW = K.K_KP_2
	K.K_KP_PGDN = K.K_KP_3
	K.K_KP_LEFTARROW = K.K_KP_4
	K.K_KP_RIGHTARROW = K.K_KP_6
	K.K_KP_HOME = K.K_KP_7
	K.K_KP_UPARROW = K.K_KP_8
	K.K_KP_PGUP = K.K_KP_9
	K.K_KP_DEL = K.K_KP_PERIOD
	K.K_KP_SLASH = K.K_KP_DIVIDE
	-- mouse buttons generate virtual keys
	K.K_MOUSE1 = 512
	K.K_OTHERDEVICESBEGIN = K.K_MOUSE1
	local mouse = { "K_MOUSE2", "K_MOUSE3", "K_MWHEELUP", "K_MWHEELDOWN" }
	for i, n in mouse do
		K[n] = 512 + i
	end
	for i = 4, 16 do
		K["K_MOUSE" .. i] = 517 + i - 4
	end
	-- joystick buttons
	for i = 1, 16 do
		K["K_JOY" .. i] = 768 + i - 1
	end
	-- aux keys are for multi-buttoned joysticks to generate so they can use the normal binding process
	for i = 1, 32 do
		K["K_AUX" .. i] = 784 + i - 1
	end
	-- Microsoft Xbox 360 Controller For Windows, then the generic joystick emulation for menu
	local x360 = {
		"K_X360_DPAD_UP",
		"K_X360_DPAD_DOWN",
		"K_X360_DPAD_LEFT",
		"K_X360_DPAD_RIGHT",
		"K_X360_START",
		"K_X360_BACK",
		"K_X360_LEFT_THUMB",
		"K_X360_RIGHT_THUMB",
		"K_X360_LEFT_SHOULDER",
		"K_X360_RIGHT_SHOULDER",
		"K_X360_A",
		"K_X360_B",
		"K_X360_X",
		"K_X360_Y",
		"K_X360_LEFT_TRIGGER",
		"K_X360_RIGHT_TRIGGER",
		"K_X360_LEFT_THUMB_UP",
		"K_X360_LEFT_THUMB_DOWN",
		"K_X360_LEFT_THUMB_LEFT",
		"K_X360_LEFT_THUMB_RIGHT",
		"K_X360_RIGHT_THUMB_UP",
		"K_X360_RIGHT_THUMB_DOWN",
		"K_X360_RIGHT_THUMB_LEFT",
		"K_X360_RIGHT_THUMB_RIGHT",
		"K_JOY_UP",
		"K_JOY_DOWN",
		"K_JOY_LEFT",
		"K_JOY_RIGHT",
	}
	for i, n in x360 do
		K[n] = 816 + i - 1
	end
	for i = 0, 127 do
		K["K_MIDINOTE" .. i] = 896 + i -- K_MIDINOTE0: to this, the note number is added
	end
	K.MAX_KEYS = 1024
end
keys.K = K
local MAX_KEYS = K.MAX_KEYS
local K_TAB, K_ENTER, K_ESCAPE = K.K_TAB, K.K_ENTER, K.K_ESCAPE
local K_BACKSPACE, K_UPARROW, K_DOWNARROW = K.K_BACKSPACE, K.K_UPARROW, K.K_DOWNARROW
local K_LEFTARROW, K_RIGHTARROW = K.K_LEFTARROW, K.K_RIGHTARROW
local K_CTRL, K_SHIFT, K_F1, K_F12 = K.K_CTRL, K.K_SHIFT, K.K_F1, K.K_F12
local K_INS, K_DEL, K_PGDN, K_PGUP, K_HOME, K_END = K.K_INS, K.K_DEL, K.K_PGDN, K.K_PGUP, K.K_HOME, K.K_END
local K_KP_INS, K_KP_DEL, K_KP_ENTER = K.K_KP_INS, K.K_KP_DEL, K.K_KP_ENTER
local K_KP_LEFTARROW, K_KP_RIGHTARROW = K.K_KP_LEFTARROW, K.K_KP_RIGHTARROW
local K_KP_UPARROW, K_KP_DOWNARROW = K.K_KP_UPARROW, K.K_KP_DOWNARROW
local K_KP_PGUP, K_KP_PGDN, K_KP_HOME, K_KP_END = K.K_KP_PGUP, K.K_KP_PGDN, K.K_KP_HOME, K.K_KP_END
local K_KP_PLUS, K_KP_MINUS = K.K_KP_PLUS, K.K_KP_MINUS
local K_MWHEELUP, K_MWHEELDOWN = K.K_MWHEELUP, K.K_MWHEELDOWN

-- keydest_t (keys.h)
local key_game, key_message, key_menu, key_menu_grabbed, key_console, key_void = 0, 1, 2, 3, 4, 5
keys.key_game, keys.key_message, keys.key_menu, keys.key_menu_grabbed, keys.key_console, keys.key_void =
	key_game, key_message, key_menu, key_menu_grabbed, key_console, key_void
-- key_consoleactive bits
keys.KEY_CONSOLEACTIVE_USER = 1 -- user wants console (halfscreen)
keys.KEY_CONSOLEACTIVE_FORCED = 4 -- console forced because there's nothing else active (fullscreen)
local KEY_CONSOLEACTIVE_USER, KEY_CONSOLEACTIVE_FORCED = 1, 4

-- cvar_t con_closeontoggleconsole (L28), registered by Key_Init
local CON_CLOSEONTOGGLECONSOLE_DESC =
	"allows toggleconsole binds to close the console as well; when set to 2, this even works when not at the start of the line in console input; when set to 3, this works even if the toggleconsole key is the color tag"

--[[
key up events are sent even if in console mode
]]

keys.key_line = "" -- char key_line[MAX_INPUTLINE]
keys.key_linepos = 0 -- int key_linepos
keys.key_insert = true -- qboolean key_insert: insert key toggle (for editing)
keys.key_dest = key_game -- keydest_t key_dest
keys.key_consoleactive = 0 -- int key_consoleactive
keys.keybindings = {} :: { [number]: { [number]: string } } -- char *keybindings[MAX_BINDMAPS][MAX_KEYS]
for m = 0, MAX_BINDMAPS - 1 do
	keys.keybindings[m] = {}
end
keys.con_backscroll = 0 -- (console.c int con_backscroll, see the header)

local history_line = -1 -- int history_line
local history_savedline = "" -- char history_savedline[MAX_INPUTLINE]
local history_searchstring = "" -- char history_searchstring[MAX_INPUTLINE]
local history_matchfound = false -- qboolean history_matchfound

-- C character helpers
local function isdigit(c: number): boolean
	return c >= 48 and c <= 57
end
local function isxdigit(c: number): boolean
	return (c >= 48 and c <= 57) or (c >= 65 and c <= 70) or (c >= 97 and c <= 102)
end
local function at(s: string, i: number): number -- byte i (1-based) of a C string, 0 past the end
	return string.byte(s, i) or 0
end
-- key_line[i] (C index)
local function KL(i: number): number
	return string.byte(keys.key_line, i + 1) or 0
end
-- strlcpy(key_line + 1, src, sizeof(key_line) - 1)
local function setline(src: string)
	keys.key_line = "]" .. string.sub(libc.cstr(src), 1, MAX_INPUTLINE - 2)
end
-- the integer the int (32 bit) conversion of a long (64 bit) gives
local function int32(v: number): number
	v = v % 4294967296
	return if v >= 2147483648 then v - 4294967296 else v
end
-- strtol(s, &errchar, 0) as an int: (value, errchar points at a non-NUL character)
local function strtol0(s: string): (number, boolean)
	s = libc.cstr(s)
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
	if at(s, p) == 45 then
		neg = true
		p += 1
	elseif at(s, p) == 43 then
		p += 1
	end
	local base = 10
	if at(s, p) == 48 and (at(s, p + 1) == 120 or at(s, p + 1) == 88) and isxdigit(at(s, p + 2)) then
		base = 16
		p += 2
	elseif at(s, p) == 48 then
		base = 8
	end
	local v, nd = 0, 0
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
		if v < 9.3e18 then
			v = v * base + d
		end
		nd += 1
		p += 1
	end
	if nd == 0 then
		return 0, #s > 0 -- no conversion: errchar = the string itself
	end
	if neg then
		v = -v
	end
	-- (long overflow saturates at LONG_MAX / LONG_MIN)
	if v > 9223372036854775807 then
		v = 9223372036854775807
	elseif v < -9223372036854775808 then
		v = -9223372036854775808
	end
	return int32(v), p <= #s
end

--[[
	conbuffer_t history (console.c ConBuffer_*: see the header)
]]
type ConBuffer = {
	active: boolean,
	textsize: number,
	maxlines: number,
	lines: { [number]: { start: number, len: number, text: string } },
	lines_first: number,
	lines_count: number,
}
local history: ConBuffer = {
	active = false,
	textsize = 0,
	maxlines = 0,
	lines = {},
	lines_first = 0,
	lines_count = 0,
}
local function CONBUFFER_LINES(buf: ConBuffer, i: number): any
	local k = (buf.lines_first + i) % buf.maxlines
	local l = buf.lines[k]
	if not l then
		l = { start = 0, len = 0, text = "" }
		buf.lines[k] = l
	end
	return l
end

-- port: console.c ConBuffer_Init L104-113 @xonotic-v0.8.6
local function ConBuffer_Init(buf: ConBuffer, textsize: number, maxlines: number)
	buf.active = true
	buf.textsize = textsize
	buf.maxlines = maxlines
	buf.lines = {}
	buf.lines_first = 0
	buf.lines_count = 0
end

-- port: console.c ConBuffer_Clear L208-211 @xonotic-v0.8.6
local function ConBuffer_Clear(buf: ConBuffer)
	buf.lines_count = 0
end

-- ConBuffer_Shutdown (console.c): frees the text and lines
local function ConBuffer_Shutdown(buf: ConBuffer)
	buf.active = false
	buf.lines = {}
	buf.lines_count = 0
end

-- port: console.c ConBuffer_DeleteLine L259-265 @xonotic-v0.8.6
local function ConBuffer_DeleteLine(buf: ConBuffer)
	if buf.lines_count == 0 then
		return
	end
	buf.lines_count -= 1
	buf.lines_first = (buf.lines_first + 1) % buf.maxlines
end

-- port: console.c ConBuffer_BytesLeft L289-319 @xonotic-v0.8.6 (offsets into buf.text; nil = NULL)
local function ConBuffer_BytesLeft(buf: ConBuffer, len: number): number?
	if len > buf.textsize then
		return nil
	end
	if buf.lines_count == 0 then
		return 0
	else
		local firstline_start = CONBUFFER_LINES(buf, 0).start
		local last = CONBUFFER_LINES(buf, buf.lines_count - 1)
		local lastline_onepastend = last.start + last.len
		-- the buffer is cyclic, so we first have two cases...
		if firstline_start < lastline_onepastend then -- buffer is contiguous
			-- put at end?
			if len <= buf.textsize - lastline_onepastend then
				return lastline_onepastend
			-- put at beginning?
			elseif len <= firstline_start then
				return 0
			else
				return nil
			end
		else -- buffer has a contiguous hole
			if len <= firstline_start - lastline_onepastend then
				return lastline_onepastend
			else
				return nil
			end
		end
	end
end

-- port: console.c ConBuffer_AddLine L328-360 @xonotic-v0.8.6 (ConBuffer_FixTimes / addtime / mask / height: the
-- history buffer does not use them)
local function ConBuffer_AddLine(buf: ConBuffer, line: string, len: number)
	local putpos

	-- developer_memory 1 during shutdown prints while conbuffer_t is being freed
	if not buf.active then
		return
	end

	local p0 = 1
	if len >= buf.textsize then
		-- line too large?
		-- only display end of line.
		p0 += len - buf.textsize + 1
		len = buf.textsize - 1
	end
	while true do
		putpos = ConBuffer_BytesLeft(buf, len + 1)
		if putpos and buf.lines_count < buf.maxlines then
			break
		end
		ConBuffer_DeleteLine(buf)
	end
	buf.lines_count += 1

	local p = CONBUFFER_LINES(buf, buf.lines_count - 1)
	p.start = putpos :: number
	p.len = len
	p.text = string.sub(line, p0, p0 + len - 1)
end

-- port: console.c ConBuffer_GetLine L382-389 @xonotic-v0.8.6
local function ConBuffer_GetLine(buf: ConBuffer, i: number): string
	local l = CONBUFFER_LINES(buf, i)
	local sz = if l.len + 1 > MAX_INPUTLINE then MAX_INPUTLINE else l.len + 1
	return libc.cstr(string.sub(l.text, 1, sz - 1))
end

local function CONBUFFER_LINES_COUNT(buf: ConBuffer): number
	return buf.lines_count
end

--[[
	utf8lib.c functions engine/utf8lib.luau has not got
]]
local U8_ANALYZE_INFINITY = 7

-- port: utf8lib.c u8_charidx L470-524 @xonotic-v0.8.6 (s from its C index 0: Luau byte 1; returns idx, *len)
local function u8_charidx(s: string, i: number): (number, number)
	local st, ln
	local ofs = 0
	local pofs = 0
	local idx = 0

	if not utf8lib.enabled() then
		return i, 0
	end

	while ofs < i and at(s, ofs + 1) ~= 0 do
		local c = at(s, ofs + 1)
		-- ascii character, skip u8_analyze
		if c < 0x80 then
			pofs = ofs
			idx += 1
			ofs += 1
			continue
		end

		-- invalid, skip u8_analyze
		if c < 0xC2 then
			ofs += 1
			continue
		end

		local ok
		ok, st, ln = utf8lib.u8_analyze(s, ofs + 1, U8_ANALYZE_INFINITY)
		if not ok then
			return -1, 0
		end
		-- see if next char is after the bytemark
		if ofs + st > i then
			return idx, i - pofs
		end
		idx += 1
		pofs = ofs + st
		ofs += st + ln
		-- see if bytemark is within the char
		if ofs > i then
			return idx, i - pofs
		end
	end
	return idx, 0
end

-- port: utf8lib.c u8_prevbyte L533-574 @xonotic-v0.8.6 (the string _s starts at Luau byte p0; offsets from there)
local function u8_prevbyte(s: string, p0: number, i: number): number
	local st, ln
	local lastofs = 0
	local ofs = 0

	if not utf8lib.enabled() then
		if i > 0 then
			return i - 1
		end
		return 0
	end

	while ofs < i and at(s, p0 + ofs) ~= 0 do
		local c = at(s, p0 + ofs)
		-- ascii character, skip u8_analyze
		if c < 0x80 then
			lastofs = ofs
			ofs += 1
			continue
		end

		-- invalid, skip u8_analyze
		if c < 0xC2 then
			ofs += 1
			continue
		end

		local ok
		ok, st, ln = utf8lib.u8_analyze(s, p0 + ofs, U8_ANALYZE_INFINITY)
		if not ok then
			return lastofs
		end
		if ofs + st > i then
			return lastofs
		end
		if ofs + st + ln >= i then
			return ofs + st
		end

		lastofs = ofs
		ofs += st + ln
	end
	return lastofs
end

-- u8_bytelen(key_line + i, 1)
local function bytelen1(i: number): number
	return utf8lib.u8_bytelen(keys.key_line, i + 1, 1)
end

-- port: keys.c Key_History_Init L50-91 @xonotic-v0.8.6
local function Key_History_Init()
	ConBuffer_Init(history, HIST_TEXTSIZE, HIST_MAXLINES)

	-- not necessary for mobile
	local historyfile = fs.FS_OpenRealFile("darkplaces_history.txt", "rb", false) -- rb to handle unix line endings on windows too
	if historyfile then
		local buf = {}
		local bufpos = 0
		local c

		bufpos = 0
		while true do
			c = fs.FS_Getc(historyfile)
			if c < 0 or c == 0 or c == 13 or c == 10 then
				if bufpos > 0 then
					local s = table.concat(buf, "", 1, bufpos)
					ConBuffer_AddLine(history, s, bufpos)
					bufpos = 0
				end
				if c < 0 then
					break
				end
			else
				if bufpos < MAX_INPUTLINE - 1 then
					bufpos += 1
					buf[bufpos] = string.char(c)
				end
			end
		end

		fs.FS_Close(historyfile)
	end

	history_line = -1
end

-- port: keys.c Key_History_Shutdown L93-110 @xonotic-v0.8.6
local function Key_History_Shutdown()
	-- TODO write history to a file

	-- not necessary for mobile
	local historyfile = fs.FS_OpenRealFile("darkplaces_history.txt", "w", false)
	if historyfile then
		for i = 0, CONBUFFER_LINES_COUNT(history) - 1 do
			fs.FS_Write(historyfile, string.format("%s\n", ConBuffer_GetLine(history, i)))
		end
		fs.FS_Close(historyfile)
	end

	ConBuffer_Shutdown(history)
end

-- port: keys.c Key_History_Push L112-124 @xonotic-v0.8.6
local function Key_History_Push()
	local kl = keys.key_line
	if KL(1) ~= 0 then -- empty?
		if kl ~= "]quit" then -- putting these into the history just sucks
			if not libc.strneq(kl, "]quit ", 6) then -- putting these into the history just sucks
				if kl ~= "]rcon_password" then -- putting these into the history just sucks
					if not libc.strneq(kl, "]rcon_password ", 15) then -- putting these into the history just sucks
						ConBuffer_AddLine(history, string.sub(kl, 2), #kl - 1)
					end
				end
			end
		end
	end
	Con_Printf("%s\n", kl) -- don't mark empty lines as history
	history_line = -1
	if history_matchfound then
		history_matchfound = false
	end
end

-- port: keys.c Key_History_Get_foundCommand L126-134 @xonotic-v0.8.6
local function Key_History_Get_foundCommand(): boolean
	if not history_matchfound then
		return false
	end
	setline(ConBuffer_GetLine(history, history_line))
	keys.key_linepos = #keys.key_line
	history_matchfound = false
	return true
end

-- port: keys.c Key_History_Up L136-159 @xonotic-v0.8.6
local function Key_History_Up()
	if history_line == -1 then -- editing the "new" line
		history_savedline = string.sub(keys.key_line, 2, MAX_INPUTLINE)
	end

	if Key_History_Get_foundCommand() then
		return
	end

	if history_line == -1 then
		history_line = CONBUFFER_LINES_COUNT(history) - 1
		if history_line ~= -1 then
			setline(ConBuffer_GetLine(history, history_line))
			keys.key_linepos = #keys.key_line
		end
	elseif history_line > 0 then
		history_line -= 1 -- this also does -1 -> 0, so it is good
		setline(ConBuffer_GetLine(history, history_line))
		keys.key_linepos = #keys.key_line
	end
end

-- port: keys.c Key_History_Down L161-181 @xonotic-v0.8.6
local function Key_History_Down()
	if history_line == -1 then -- editing the "new" line
		return
	end

	if Key_History_Get_foundCommand() then
		return
	end

	if history_line < CONBUFFER_LINES_COUNT(history) - 1 then
		history_line += 1
		setline(ConBuffer_GetLine(history, history_line))
	else
		history_line = -1
		setline(history_savedline)
	end

	keys.key_linepos = #keys.key_line
end

-- port: keys.c Key_History_First L183-194 @xonotic-v0.8.6
local function Key_History_First()
	if history_line == -1 then -- editing the "new" line
		history_savedline = string.sub(keys.key_line, 2, MAX_INPUTLINE)
	end

	if CONBUFFER_LINES_COUNT(history) > 0 then
		history_line = 0
		setline(ConBuffer_GetLine(history, history_line))
		keys.key_linepos = #keys.key_line
	end
end

-- port: keys.c Key_History_Last L196-207 @xonotic-v0.8.6
local function Key_History_Last()
	if history_line == -1 then -- editing the "new" line
		history_savedline = string.sub(keys.key_line, 2, MAX_INPUTLINE)
	end

	if CONBUFFER_LINES_COUNT(history) > 0 then
		history_line = CONBUFFER_LINES_COUNT(history) - 1
		setline(ConBuffer_GetLine(history, history_line))
		keys.key_linepos = #keys.key_line
	end
end

-- strlen(va("%i", HIST_MAXLINES))
local DIGITS = #tostring(HIST_MAXLINES)
-- the search pattern of the Key_History_Find_* functions
local function historypattern(partial: string): string
	if partial == "" then
		return "*"
	elseif not (string.find(partial, "*", 1, true) or string.find(partial, "?", 1, true)) then -- no pattern?
		return libc.snprintf(1024, "*%s*", partial)
	end
	return partial
end

-- port: keys.c Key_History_Find_Backwards L209-242 @xonotic-v0.8.6
local function Key_History_Find_Backwards()
	local i
	local partial = string.sub(keys.key_line, 2)

	if history_line == -1 then -- editing the "new" line
		history_savedline = string.sub(keys.key_line, 2, MAX_INPUTLINE)
	end

	if string.sub(keys.key_line, 2) ~= history_searchstring then -- different string? Start a new search
		history_searchstring = string.sub(keys.key_line, 2, MAX_INPUTLINE)
		i = CONBUFFER_LINES_COUNT(history) - 1
	elseif history_line == -1 then
		i = CONBUFFER_LINES_COUNT(history) - 1
	else
		i = history_line - 1
	end

	partial = historypattern(partial)

	while i >= 0 do
		if filematch.matchpattern_with_separator(ConBuffer_GetLine(history, i), partial, true, "", false) then
			Con_Printf("^2%" .. DIGITS .. "d^7 %s\n", i + 1, ConBuffer_GetLine(history, i))
			history_line = i
			history_matchfound = true
			return
		end
		i -= 1
	end
end

-- port: keys.c Key_History_Find_Forwards L244-274 @xonotic-v0.8.6
local function Key_History_Find_Forwards()
	local i
	local partial = string.sub(keys.key_line, 2)

	if history_line == -1 then -- editing the "new" line
		return
	end

	if string.sub(keys.key_line, 2) ~= history_searchstring then -- different string? Start a new search
		history_searchstring = string.sub(keys.key_line, 2, MAX_INPUTLINE)
		i = 0
	else
		i = history_line + 1
	end

	partial = historypattern(partial)

	while i < CONBUFFER_LINES_COUNT(history) do
		if filematch.matchpattern_with_separator(ConBuffer_GetLine(history, i), partial, true, "", false) then
			Con_Printf("^2%" .. DIGITS .. "d^7 %s\n", i + 1, ConBuffer_GetLine(history, i))
			history_line = i
			history_matchfound = true
			return
		end
		i += 1
	end
end

-- port: keys.c Key_History_Find_All L276-296 @xonotic-v0.8.6
local function Key_History_Find_All()
	local partial = string.sub(keys.key_line, 2)
	local count = 0
	Con_Printf('History commands containing "%s":\n', string.sub(keys.key_line, 2))

	partial = historypattern(partial)

	for i = 0, CONBUFFER_LINES_COUNT(history) - 1 do
		if filematch.matchpattern_with_separator(ConBuffer_GetLine(history, i), partial, true, "", false) then
			Con_Printf(
				"%s%" .. DIGITS .. "d^7 %s\n",
				if i == history_line then "^2" else "^3",
				i + 1,
				ConBuffer_GetLine(history, i)
			)
			count += 1
		end
	end
	Con_Printf("%i result%s\n\n", count, if count ~= 1 then "s" else "")
end

-- port: keys.c Key_History_f L298-322 @xonotic-v0.8.6
local function Key_History_f()
	local i = 0

	if cmd.Cmd_Argc() > 1 then
		if cmd.Cmd_Argv(1) == "-c" then
			ConBuffer_Clear(history)
			return
		end
		local errchar
		i, errchar = strtol0(cmd.Cmd_Argv(1))
		if i < 0 or i > CONBUFFER_LINES_COUNT(history) or errchar then
			i = 0
		else
			i = CONBUFFER_LINES_COUNT(history) - i
		end
	end

	while i < CONBUFFER_LINES_COUNT(history) do
		Con_Printf("^3%" .. DIGITS .. "d^7 %s\n", i + 1, ConBuffer_GetLine(history, i))
		i += 1
	end
	Con_Printf("\n")
end

local key_bmap, key_bmap2 = 0, 0 -- static int key_bmap, key_bmap2
local keydown: { [number]: number } = table.create(MAX_KEYS, 0) :: any -- static unsigned char keydown[MAX_KEYS]: 0 = up, 1 = down, 2 = repeating
keys.keydown = keydown -- (keydown[key + 1]: Luau index of key)
local function KD(key: number): number
	return keydown[key + 1] or 0
end

-- keyname_t keynames[] (L334-656): { name, keynum } in C order
local keynames: { { any } } = {}
do
	local function add(name: string, keynum: number)
		table.insert(keynames, { name, keynum })
	end
	add("TAB", K.K_TAB)
	add("ENTER", K.K_ENTER)
	add("ESCAPE", K.K_ESCAPE)
	add("SPACE", K.K_SPACE)
	-- spacer so it lines up with keys.h
	add("BACKSPACE", K.K_BACKSPACE)
	add("UPARROW", K.K_UPARROW)
	add("DOWNARROW", K.K_DOWNARROW)
	add("LEFTARROW", K.K_LEFTARROW)
	add("RIGHTARROW", K.K_RIGHTARROW)
	add("ALT", K.K_ALT)
	add("CTRL", K.K_CTRL)
	add("SHIFT", K.K_SHIFT)
	for i = 1, 12 do
		add("F" .. i, K["K_F" .. i])
	end
	add("INS", K.K_INS)
	add("DEL", K.K_DEL)
	add("PGDN", K.K_PGDN)
	add("PGUP", K.K_PGUP)
	add("HOME", K.K_HOME)
	add("END", K.K_END)
	add("PAUSE", K.K_PAUSE)
	add("NUMLOCK", K.K_NUMLOCK)
	add("CAPSLOCK", K.K_CAPSLOCK)
	add("SCROLLOCK", K.K_SCROLLOCK)
	add("KP_INS", K.K_KP_INS)
	add("KP_0", K.K_KP_0)
	add("KP_END", K.K_KP_END)
	add("KP_1", K.K_KP_1)
	add("KP_DOWNARROW", K.K_KP_DOWNARROW)
	add("KP_2", K.K_KP_2)
	add("KP_PGDN", K.K_KP_PGDN)
	add("KP_3", K.K_KP_3)
	add("KP_LEFTARROW", K.K_KP_LEFTARROW)
	add("KP_4", K.K_KP_4)
	add("KP_5", K.K_KP_5)
	add("KP_RIGHTARROW", K.K_KP_RIGHTARROW)
	add("KP_6", K.K_KP_6)
	add("KP_HOME", K.K_KP_HOME)
	add("KP_7", K.K_KP_7)
	add("KP_UPARROW", K.K_KP_UPARROW)
	add("KP_8", K.K_KP_8)
	add("KP_PGUP", K.K_KP_PGUP)
	add("KP_9", K.K_KP_9)
	add("KP_DEL", K.K_KP_DEL)
	add("KP_PERIOD", K.K_KP_PERIOD)
	add("KP_SLASH", K.K_KP_SLASH)
	add("KP_DIVIDE", K.K_KP_DIVIDE)
	add("KP_MULTIPLY", K.K_KP_MULTIPLY)
	add("KP_MINUS", K.K_KP_MINUS)
	add("KP_PLUS", K.K_KP_PLUS)
	add("KP_ENTER", K.K_KP_ENTER)
	add("KP_EQUALS", K.K_KP_EQUALS)
	add("PRINTSCREEN", K.K_PRINTSCREEN)
	add("MOUSE1", K.K_MOUSE1)
	add("MOUSE2", K.K_MOUSE2)
	add("MOUSE3", K.K_MOUSE3)
	add("MWHEELUP", K.K_MWHEELUP)
	add("MWHEELDOWN", K.K_MWHEELDOWN)
	for i = 4, 16 do
		add("MOUSE" .. i, K["K_MOUSE" .. i])
	end
	for i = 1, 16 do
		add("JOY" .. i, K["K_JOY" .. i])
	end
	for i = 1, 32 do
		add("AUX" .. i, K["K_AUX" .. i])
	end
	for _, n in
		{
			"X360_DPAD_UP",
			"X360_DPAD_DOWN",
			"X360_DPAD_LEFT",
			"X360_DPAD_RIGHT",
			"X360_START",
			"X360_BACK",
			"X360_LEFT_THUMB",
			"X360_RIGHT_THUMB",
			"X360_LEFT_SHOULDER",
			"X360_RIGHT_SHOULDER",
			"X360_A",
			"X360_B",
			"X360_X",
			"X360_Y",
			"X360_LEFT_TRIGGER",
			"X360_RIGHT_TRIGGER",
			"X360_LEFT_THUMB_UP",
			"X360_LEFT_THUMB_DOWN",
			"X360_LEFT_THUMB_LEFT",
			"X360_LEFT_THUMB_RIGHT",
			"X360_RIGHT_THUMB_UP",
			"X360_RIGHT_THUMB_DOWN",
			"X360_RIGHT_THUMB_LEFT",
			"X360_RIGHT_THUMB_RIGHT",
			"JOY_UP",
			"JOY_DOWN",
			"JOY_LEFT",
			"JOY_RIGHT",
		}
	do
		add(n, K["K_" .. n])
	end
	add("SEMICOLON", 59) -- ';': because a raw semicolon separates commands
	add("TILDE", 126) -- '~'
	add("BACKQUOTE", 96) -- '`'
	add("QUOTE", 34) -- '"'
	add("APOSTROPHE", 39) -- '\''
	add("BACKSLASH", 92) -- '\\': because a raw backslash is used for special characters
	for i = 0, 127 do
		add("MIDINOTE" .. i, K["K_MIDINOTE" .. i])
	end
end
keys.keynames = keynames

--[[
==============================================================================

			LINE TYPING INTO THE CONSOLE

==============================================================================
]]

-- port: keys.c Key_ClearEditLine L666-672 @xonotic-v0.8.6
function keys.Key_ClearEditLine(_edit_line: number)
	keys.key_line = "]"
	keys.key_linepos = 1
end

-- the separators of the word movement / Ctrl-Tab code: '"' ';' ' ' '\''
local function issep(k: number): boolean
	return k == 34 or k == 59 or k == 32 or k == 39
end

-- the keypad keys Key_Console turns into characters
local KPCHAR: { [number]: number } = {
	[K.K_KP_SLASH] = 47, -- '/'
	[K.K_KP_MINUS] = 45, -- '-'
	[K.K_KP_PLUS] = 43, -- '+'
	[K.K_KP_HOME] = 55, -- '7'
	[K.K_KP_UPARROW] = 56, -- '8'
	[K.K_KP_PGUP] = 57, -- '9'
	[K.K_KP_LEFTARROW] = 52, -- '4'
	[K.K_KP_5] = 53, -- '5'
	[K.K_KP_RIGHTARROW] = 54, -- '6'
	[K.K_KP_END] = 49, -- '1'
	[K.K_KP_DOWNARROW] = 50, -- '2'
	[K.K_KP_PGDN] = 51, -- '3'
	[K.K_KP_INS] = 48, -- '0'
	[K.K_KP_DEL] = 46, -- '.'
}

-- con_textsize.integer (console.c; its static default "8" while Con_Init has not registered it)
local function con_textsize(): number
	local c = cvar.Cvar_FindVar("con_textsize")
	return if c then c.integer else 8
end
-- vid_conheight.integer (cl_screen.c; static default "480")
local function vid_conheight(): number
	local c = cvar.Cvar_FindVar("vid_conheight")
	return if c then c.integer else 480
end
-- C int division (truncation toward zero)
local function idiv(a: number, b: number): number
	local q = a / b
	return if q < 0 then math.ceil(q) else math.floor(q)
end

--[[
====================
Interactive line editing and console scrollback
====================
]]
-- port: keys.c Key_Console L679-1190 @xonotic-v0.8.6
local function Key_Console(key: number, unicode: number)
	-- LordHavoc: copied most of this from Q2 to improve keyboard handling
	local kp = KPCHAR[key]
	if kp then
		key = kp
	end

	if (key == 118 and KD(K_CTRL) ~= 0) or ((key == K_INS or key == K_KP_INS) and KD(K_SHIFT) ~= 0) then -- 'v'
		local cbd: string? = hook("Sys_GetClipboardData", "sys")
		if cbd ~= nil then
			local i
			local s = libc.cstr(cbd)
			s = string.gsub(s, "\r\n", "; ")
			s = string.gsub(s, "[\n\r\b]", ";")
			i = #s
			if i + keys.key_linepos >= MAX_INPUTLINE then
				i = MAX_INPUTLINE - keys.key_linepos - 1
			end
			if i > 0 then
				local kl = keys.key_line
				local nl = string.sub(kl, 1, keys.key_linepos)
					.. string.sub(s, 1, i)
					.. string.sub(kl, keys.key_linepos + 1)
				keys.key_line = string.sub(nl, 1, MAX_INPUTLINE - 1)
				keys.key_linepos += i
			end
		end
		return
	end

	if key == 108 and KD(K_CTRL) ~= 0 then -- 'l'
		cmd.Cbuf_AddText("clear\n")
		return
	end

	if key == 117 and KD(K_CTRL) ~= 0 then -- 'u': like vi/readline ^u: delete currently edited line
		-- clear line
		keys.key_line = "]"
		keys.key_linepos = 1
		return
	end

	if key == 113 and KD(K_CTRL) ~= 0 then -- 'q': like zsh ^q: push line to history, don't execute, and clear
		-- clear line
		Key_History_Push()
		keys.key_line = "]"
		keys.key_linepos = 1
		return
	end

	if key == K_ENTER or key == K_KP_ENTER then
		cmd.Cbuf_AddText(string.sub(keys.key_line, 2)) -- skip the ]
		cmd.Cbuf_AddText("\n")
		Key_History_Push()
		keys.key_line = "]" -- EvilTypeGuy: null terminate
		keys.key_linepos = 1
		-- force an update, because the command may take some time
		if client.cls.state == client.ca_disconnected then
			lazy("cl_screen").CL_UpdateScreen()
		end
		return
	end

	if key == K_TAB then
		if KD(K_CTRL) ~= 0 then -- append to the cvar its value
			local cvar_len, cvar_str_len, chars_to_move
			local k
			local cvarname

			-- go to the start of the variable
			while true do
				keys.key_linepos -= 1
				if keys.key_linepos == 0 then
					break
				end
				k = KL(keys.key_linepos)
				if issep(k) then
					break
				end
			end
			keys.key_linepos += 1

			-- save the variable name in cvar
			cvar_len = 0
			while true do
				k = KL(keys.key_linepos + cvar_len)
				if k == 0 or issep(k) then
					break
				end
				cvar_len += 1
			end
			if cvar_len == 0 then
				return
			end
			cvarname = string.sub(keys.key_line, keys.key_linepos + 1, keys.key_linepos + cvar_len)

			-- go to the end of the cvar
			keys.key_linepos += cvar_len

			-- save the content of the variable in cvar_str
			local cvar_str = cvar.Cvar_VariableString(cvarname).str
			cvar_str_len = #cvar_str
			if cvar_str_len == 0 then
				return
			end

			-- insert space and cvar_str in key_line
			chars_to_move = #keys.key_line - keys.key_linepos
			if keys.key_linepos + 1 + cvar_str_len + chars_to_move < MAX_INPUTLINE then
				local kl = keys.key_line
				keys.key_line = string.sub(kl, 1, keys.key_linepos)
					.. " "
					.. cvar_str
					.. string.sub(kl, keys.key_linepos + 1)
				keys.key_linepos += 1 + cvar_str_len
			else
				Con_Printf("Couldn't append cvar value, edit line too long.\n")
			end
			return
		end
		-- Enhanced command completion
		-- by EvilTypeGuy eviltypeguy@qeradiant.com
		-- Thanks to Fett, Taniwha
		hook("Con_CompleteCommandLine", "console.c")
		return
	end

	-- Advanced Console Editing by Radix radix@planetquake.com
	-- Added/Modified by EvilTypeGuy eviltypeguy@qeradiant.com
	-- Enhanced by [515]
	-- Enhanced by terencehill

	-- move cursor to the previous character
	if key == K_LEFTARROW or key == K_KP_LEFTARROW then
		if keys.key_linepos < 2 then
			return
		end
		if KD(K_CTRL) ~= 0 then -- move cursor to the previous word
			local pos
			local k
			pos = keys.key_linepos - 1

			if pos ~= 0 then -- skip all "; ' after the word
				while true do
					pos -= 1
					if pos == 0 then
						break
					end
					k = KL(pos)
					if not issep(k) then
						break
					end
				end
			end

			if pos ~= 0 then
				while true do
					pos -= 1
					if pos == 0 then
						break
					end
					k = KL(pos)
					if issep(k) then
						break
					end
				end
			end
			keys.key_linepos = pos + 1
		elseif KD(K_SHIFT) ~= 0 then -- move cursor to the previous character ignoring colors
			local pos
			local inchar
			pos = u8_prevbyte(keys.key_line, 2, keys.key_linepos - 1) + 1 -- do NOT give the ']' to u8_prevbyte
			while pos ~= 0 do
				if pos - 1 > 0 and KL(pos - 1) == STRING_COLOR_TAG and isdigit(KL(pos)) then
					pos -= 2
				elseif
					pos - 4 > 0
					and KL(pos - 4) == STRING_COLOR_TAG
					and KL(pos - 3) == STRING_COLOR_RGB_TAG_CHAR
					and isxdigit(KL(pos - 2))
					and isxdigit(KL(pos - 1))
					and isxdigit(KL(pos))
				then
					pos -= 5
				else
					if pos - 1 > 0 and KL(pos - 1) == STRING_COLOR_TAG and KL(pos) == STRING_COLOR_TAG then -- consider ^^ as a character
						pos -= 1
					end
					pos -= 1
					break
				end
			end
			-- we need to move to the beginning of the character when in a wide character:
			_, inchar = u8_charidx(keys.key_line, pos + 1)
			keys.key_linepos = libc.toint(pos + 1 - inchar)
		else
			keys.key_linepos = u8_prevbyte(keys.key_line, 2, keys.key_linepos - 1) + 1 -- do NOT give the ']' to u8_prevbyte
		end
		return
	end

	-- delete char before cursor
	if key == K_BACKSPACE or (key == 104 and KD(K_CTRL) ~= 0) then -- 'h'
		if keys.key_linepos > 1 then
			local newpos = u8_prevbyte(keys.key_line, 2, keys.key_linepos - 1) + 1 -- do NOT give the ']' to u8_prevbyte
			local kl = keys.key_line
			keys.key_line = string.sub(kl, 1, newpos) .. string.sub(kl, keys.key_linepos + 1)
			keys.key_linepos = newpos
		end
		return
	end

	-- delete char on cursor
	if key == K_DEL or key == K_KP_DEL then
		local linelen
		linelen = #keys.key_line
		if keys.key_linepos < linelen then
			local kl = keys.key_line
			keys.key_line = string.sub(kl, 1, keys.key_linepos)
				.. string.sub(kl, keys.key_linepos + bytelen1(keys.key_linepos) + 1)
		end
		return
	end

	-- move cursor to the next character
	if key == K_RIGHTARROW or key == K_KP_RIGHTARROW then
		if keys.key_linepos >= #keys.key_line then
			return
		end
		if KD(K_CTRL) ~= 0 then -- move cursor to the next word
			local pos, len
			local k
			len = #keys.key_line
			pos = keys.key_linepos

			while true do
				pos += 1
				if not (pos < len) then
					break
				end
				k = KL(pos)
				if issep(k) then
					break
				end
			end

			if pos < len then -- skip all "; ' after the word
				while true do
					pos += 1
					if not (pos < len) then
						break
					end
					k = KL(pos)
					if not issep(k) then
						break
					end
				end
			end
			keys.key_linepos = pos
		elseif KD(K_SHIFT) ~= 0 then -- move cursor to the next character ignoring colors
			local pos, len
			len = #keys.key_line
			pos = keys.key_linepos

			-- go beyond all initial consecutive color tags, if any
			if pos < len then
				while KL(pos) == STRING_COLOR_TAG do
					if isdigit(KL(pos + 1)) then
						pos += 2
					elseif
						KL(pos + 1) == STRING_COLOR_RGB_TAG_CHAR
						and isxdigit(KL(pos + 2))
						and isxdigit(KL(pos + 3))
						and isxdigit(KL(pos + 4))
					then
						pos += 5
					else
						break
					end
				end
			end

			-- skip the char
			if KL(pos) == STRING_COLOR_TAG and KL(pos + 1) == STRING_COLOR_TAG then -- consider ^^ as a character
				pos += 1
			end
			pos += bytelen1(pos)

			-- now go beyond all next consecutive color tags, if any
			if pos < len then
				while KL(pos) == STRING_COLOR_TAG do
					if isdigit(KL(pos + 1)) then
						pos += 2
					elseif
						KL(pos + 1) == STRING_COLOR_RGB_TAG_CHAR
						and isxdigit(KL(pos + 2))
						and isxdigit(KL(pos + 3))
						and isxdigit(KL(pos + 4))
					then
						pos += 5
					else
						break
					end
				end
			end
			keys.key_linepos = pos
		else
			keys.key_linepos += bytelen1(keys.key_linepos)
		end
		return
	end

	if key == K_INS or key == K_KP_INS then -- toggle insert mode
		keys.key_insert = not keys.key_insert -- (key_insert ^= 1)
		return
	end

	-- End Advanced Console Editing

	if key == K_UPARROW or key == K_KP_UPARROW or (key == 112 and KD(K_CTRL) ~= 0) then -- 'p'
		Key_History_Up()
		return
	end

	if key == K_DOWNARROW or key == K_KP_DOWNARROW or (key == 110 and KD(K_CTRL) ~= 0) then -- 'n'
		Key_History_Down()
		return
	end

	if KD(K_CTRL) ~= 0 then
		-- prints all the matching commands
		if key == 102 then -- 'f'
			Key_History_Find_All()
			return
		end
		-- Search forwards/backwards, pointing the history's index to the
		-- matching command but without fetching it to let one continue the search.
		-- To fetch it, it suffices to just press UP or DOWN.
		if key == 114 then -- 'r'
			if KD(K_SHIFT) ~= 0 then
				Key_History_Find_Forwards()
			else
				Key_History_Find_Backwards()
			end
			return
		end
		-- go to the last/first command of the history
		if key == 44 then -- ','
			Key_History_First()
			return
		end
		if key == 46 then -- '.'
			Key_History_Last()
			return
		end
	end

	if key == K_PGUP or key == K_KP_PGUP then
		if KD(K_CTRL) ~= 0 then
			keys.con_backscroll += idiv(bit32.arshift(vid_conheight(), 2), con_textsize()) - 1
		else
			keys.con_backscroll += idiv(bit32.arshift(vid_conheight(), 1), con_textsize()) - 3
		end
		return
	end

	if key == K_PGDN or key == K_KP_PGDN then
		if KD(K_CTRL) ~= 0 then
			keys.con_backscroll -= idiv(bit32.arshift(vid_conheight(), 2), con_textsize()) - 1
		else
			keys.con_backscroll -= idiv(bit32.arshift(vid_conheight(), 1), con_textsize()) - 3
		end
		return
	end

	if key == K_MWHEELUP then
		if KD(K_CTRL) ~= 0 then
			keys.con_backscroll += 1
		elseif KD(K_SHIFT) ~= 0 then
			keys.con_backscroll += idiv(bit32.arshift(vid_conheight(), 2), con_textsize()) - 1
		else
			keys.con_backscroll += 5
		end
		return
	end

	if key == K_MWHEELDOWN then
		if KD(K_CTRL) ~= 0 then
			keys.con_backscroll -= 1
		elseif KD(K_SHIFT) ~= 0 then
			keys.con_backscroll -= idiv(bit32.arshift(vid_conheight(), 2), con_textsize()) - 1
		else
			keys.con_backscroll -= 5
		end
		return
	end

	if KD(K_CTRL) ~= 0 then
		local cts = cvar.Cvar_FindVar("con_textsize")
		-- text zoom in
		if key == 43 or key == K_KP_PLUS then -- '+'
			if con_textsize() < 128 then
				if cts then
					cvar.Cvar_SetValueQuick(cts, con_textsize() + 1)
				else
					notPorted("con_textsize (console.c Con_Init) in Key_Console")
				end
			end
			return
		end
		-- text zoom out
		if key == 45 or key == K_KP_MINUS then -- '-'
			if con_textsize() > 1 then
				if cts then
					cvar.Cvar_SetValueQuick(cts, con_textsize() - 1)
				else
					notPorted("con_textsize (console.c Con_Init) in Key_Console")
				end
			end
			return
		end
		-- text zoom reset
		if key == 48 or key == K_KP_INS then -- '0'
			if cts then
				cvar.Cvar_SetValueQuick(cts, libc.atoi(cvar.Cvar_VariableDefString("con_textsize").str))
			else
				notPorted("con_textsize (console.c Con_Init) in Key_Console")
			end
			return
		end
	end

	if key == K_HOME or key == K_KP_HOME then
		if KD(K_CTRL) ~= 0 then
			keys.con_backscroll = CON_TEXTSIZE
		else
			keys.key_linepos = 1
		end
		return
	end

	if key == K_END or key == K_KP_END then
		if KD(K_CTRL) ~= 0 then
			keys.con_backscroll = 0
		else
			keys.key_linepos = #keys.key_line
		end
		return
	end

	-- non printable
	if unicode < 32 then
		return
	end

	if keys.key_linepos < MAX_INPUTLINE - 1 then
		local len
		local blen, buf = utf8lib.u8_fromchar(unicode, 16)
		if blen == 0 then
			return
		end
		local kl = keys.key_line
		local pos = keys.key_linepos
		len = #kl - pos
		-- check insert mode, or always insert if at end of line
		if keys.key_insert or len == 0 then
			if pos + len + blen >= MAX_INPUTLINE then
				return
			end
			-- can't use strcpy to move string to right
			len += 1
			if pos + blen + len >= MAX_INPUTLINE then
				return
			end
			keys.key_line = string.sub(kl, 1, pos) .. buf .. string.sub(kl, pos + 1)
		elseif pos + len + blen - bytelen1(pos) >= MAX_INPUTLINE then
			return
		else
			if blen > len then
				keys.key_line = string.sub(kl, 1, pos) .. buf
			else
				keys.key_line = string.sub(kl, 1, pos) .. buf .. string.sub(kl, pos + blen + 1)
			end
		end
		-- END OF FIXME
		keys.key_linepos += blen
	end
end
keys.Key_Console = Key_Console

--============================================================================

keys.chat_mode = 0 -- int chat_mode: 0 for say, 1 for say_team, -1 for command
keys.chat_buffer = "" -- char chat_buffer[MAX_INPUTLINE]
keys.chat_bufferlen = 0 -- unsigned int chat_bufferlen

-- port: keys.c Key_Message L1198-1251 @xonotic-v0.8.6
local function Key_Message(key: number, ascii: number)
	if key == K_ENTER or key == K_KP_ENTER or ascii == 10 or ascii == 13 then
		if keys.chat_mode < 0 then
			cmd.Cmd_ExecuteString(keys.chat_buffer, cmd.src_command, true) -- not Cbuf_AddText to allow semiclons in args; however, this allows no variables then. Use aliases!
		else
			cmd.Cmd_ForwardStringToServer(
				libc.snprintf(1024, "%s %s", if keys.chat_mode ~= 0 then "say_team" else "say ", keys.chat_buffer)
			)
		end

		keys.key_dest = key_game
		keys.chat_bufferlen = 0
		keys.chat_buffer = ""
		return
	end

	-- TODO add support for arrow keys and simple editing

	if key == K_ESCAPE then
		keys.key_dest = key_game
		keys.chat_bufferlen = 0
		keys.chat_buffer = ""
		return
	end

	if key == K_BACKSPACE then
		if keys.chat_bufferlen ~= 0 then
			keys.chat_bufferlen = u8_prevbyte(keys.chat_buffer, 1, keys.chat_bufferlen)
			keys.chat_buffer = string.sub(keys.chat_buffer, 1, keys.chat_bufferlen)
		end
		return
	end

	if key == K_TAB then
		local newlen, newbuf =
			hook("Nicks_CompleteChatLine", "console.c", keys.chat_buffer, MAX_INPUTLINE, keys.chat_bufferlen)
		if newlen ~= nil then
			keys.chat_bufferlen = newlen
			keys.chat_buffer = newbuf or keys.chat_buffer
		end
		return
	end

	-- ctrl+key generates an ascii value < 32 and shows a char from the charmap
	if ascii > 0 and ascii < 32 and utf8lib.enabled() then
		ascii = 0xE000 + ascii
	end

	if keys.chat_bufferlen == MAX_INPUTLINE - 1 then
		return -- all full
	end

	if ascii == 0 then
		return -- non printable
	end

	local n, bytes = utf8lib.u8_fromchar(ascii, MAX_INPUTLINE - keys.chat_bufferlen - 1)
	if n > 0 then
		keys.chat_buffer = string.sub(keys.chat_buffer, 1, keys.chat_bufferlen) .. bytes
	end
	keys.chat_bufferlen += n

	--chat_buffer[chat_bufferlen++] = ascii;
	--chat_buffer[chat_bufferlen] = 0;
end
keys.Key_Message = Key_Message

--============================================================================

--[[
===================
Returns a key number to be used to index keybindings[] by looking at
the given string.  Single ascii characters return themselves, while
the K_* names are matched up.
===================
]]
-- port: keys.c Key_StringToKeynum L1263-1278 @xonotic-v0.8.6
function keys.Key_StringToKeynum(str: string?): number
	if str == nil or str == "" then
		return -1
	end
	local s = libc.cstr(str)
	if s == "" then
		return -1
	end
	if #s == 1 then
		-- tolower(str[0]) of a (signed) char
		local c = string.byte(s)
		if c >= 65 and c <= 90 then
			return c + 32
		end
		return if c >= 128 then c - 256 else c
	end

	for _, kn in keynames do
		if libc.strcasecmp(s, kn[1]) == 0 then
			return kn[2]
		end
	end
	return -1
end

--[[
===================
Returns a string (either a single ascii char, or a K_* name) for the
given keynum.
FIXME: handle quote special (general escape sequence?)
===================
]]
-- port: keys.c Key_KeynumToString L1287-1314 @xonotic-v0.8.6
function keys.Key_KeynumToString(keynum: number): string
	-- -1 is an invalid code
	if keynum < 0 then
		return "<KEY NOT FOUND>"
	end

	-- search overrides first, because some characters are special
	for _, kn in keynames do
		if keynum == kn[2] then
			return kn[1]
		end
	end

	-- if it is printable, output it as a single character
	if keynum > 32 and keynum < 256 then
		return string.char(keynum)
	end

	-- if it is not overridden and not printable, we don't know what to do with it
	return "<UNKNOWN KEYNUM>"
end

-- port: keys.c Key_SetBinding L1317-1342 @xonotic-v0.8.6
function keys.Key_SetBinding(keynum: number, bindmap: number, binding: string): boolean
	if keynum == -1 or keynum >= MAX_KEYS then
		return false
	end
	if bindmap < 0 or bindmap >= MAX_BINDMAPS then
		return false
	end

	-- free old bindings
	local kb = keys.keybindings[bindmap]
	if kb[keynum] then
		kb[keynum] = nil
	end
	binding = libc.cstr(binding)
	if binding == "" then -- make "" binds be removed --blub
		return true
	end
	-- allocate memory for new binding
	kb[keynum] = binding
	return true
end

-- port: keys.c Key_GetBindMap L1344-1350 @xonotic-v0.8.6 (returns *fg, *bg)
function keys.Key_GetBindMap(): (number, number)
	return key_bmap, key_bmap2
end

-- port: keys.c Key_SetBindMap L1352-1363 @xonotic-v0.8.6
function keys.Key_SetBindMap(fg: number, bg: number): boolean
	if fg >= MAX_BINDMAPS then
		return false
	end
	if bg >= MAX_BINDMAPS then
		return false
	end
	if fg >= 0 then
		key_bmap = fg
	end
	if bg >= 0 then
		key_bmap2 = bg
	end
	return true
end

-- port: keys.c Key_In_Unbind_f L1365-1390 @xonotic-v0.8.6
local function Key_In_Unbind_f()
	local b, m

	if cmd.Cmd_Argc() ~= 3 then
		Con_Print("in_unbind <bindmap> <key> : remove commands from a key\n")
		return
	end

	local errchar
	m, errchar = strtol0(cmd.Cmd_Argv(1))
	if m < 0 or m >= MAX_BINDMAPS or errchar then
		Con_Printf("%s isn't a valid bindmap\n", cmd.Cmd_Argv(1))
		return
	end

	b = keys.Key_StringToKeynum(cmd.Cmd_Argv(2))
	if b == -1 then
		Con_Printf('"%s" isn\'t a valid key\n', cmd.Cmd_Argv(2))
		return
	end

	if not keys.Key_SetBinding(b, m, "") then
		Con_Printf("Key_SetBinding failed for unknown reason\n")
	end
end

-- strlcat (cmd, Cmd_Argv (i), sizeof (cmd)) / strlcat (cmd, " ", sizeof (cmd)) of the bind commands
local function restofline(first: number, c: number): string
	local s = ""
	for i = first, c - 1 do
		s = string.sub(s .. cmd.Cmd_Argv(i), 1, MAX_INPUTLINE - 1)
		if i ~= c - 1 then
			s = string.sub(s .. " ", 1, MAX_INPUTLINE - 1)
		end
	end
	return s
end

-- port: keys.c Key_In_Bind_f L1392-1435 @xonotic-v0.8.6
local function Key_In_Bind_f()
	local c, b, m

	c = cmd.Cmd_Argc()

	if c ~= 3 and c ~= 4 then
		Con_Print("in_bind <bindmap> <key> [command] : attach a command to a key\n")
		return
	end

	local errchar
	m, errchar = strtol0(cmd.Cmd_Argv(1))
	if m < 0 or m >= MAX_BINDMAPS or errchar then
		Con_Printf("%s isn't a valid bindmap\n", cmd.Cmd_Argv(1))
		return
	end

	b = keys.Key_StringToKeynum(cmd.Cmd_Argv(2))
	if b == -1 or b >= MAX_KEYS then
		Con_Printf('"%s" isn\'t a valid key\n', cmd.Cmd_Argv(2))
		return
	end

	if c == 3 then
		if keys.keybindings[m][b] then
			Con_Printf('"%s" = "%s"\n', cmd.Cmd_Argv(2), keys.keybindings[m][b])
		else
			Con_Printf('"%s" is not bound\n', cmd.Cmd_Argv(2))
		end
		return
	end
	-- copy the rest of the command line
	local line = restofline(3, c) -- start out with a null string

	if not keys.Key_SetBinding(b, m, line) then
		Con_Printf("Key_SetBinding failed for unknown reason\n")
	end
end

-- port: keys.c Key_In_Bindmap_f L1437-1464 @xonotic-v0.8.6
local function Key_In_Bindmap_f()
	local m1, m2, c

	c = cmd.Cmd_Argc()

	if c ~= 3 then
		Con_Print("in_bindmap <bindmap> <fallback>: set current bindmap and fallback\n")
		return
	end

	local errchar
	m1, errchar = strtol0(cmd.Cmd_Argv(1))
	if m1 < 0 or m1 >= MAX_BINDMAPS or errchar then
		Con_Printf("%s isn't a valid bindmap\n", cmd.Cmd_Argv(1))
		return
	end

	m2, errchar = strtol0(cmd.Cmd_Argv(2))
	if m2 < 0 or m2 >= MAX_BINDMAPS or errchar then
		Con_Printf("%s isn't a valid bindmap\n", cmd.Cmd_Argv(2))
		return
	end

	key_bmap = m1
	key_bmap2 = m2
end

-- port: keys.c Key_Unbind_f L1466-1484 @xonotic-v0.8.6
local function Key_Unbind_f()
	local b

	if cmd.Cmd_Argc() ~= 2 then
		Con_Print("unbind <key> : remove commands from a key\n")
		return
	end

	b = keys.Key_StringToKeynum(cmd.Cmd_Argv(1))
	if b == -1 then
		Con_Printf('"%s" isn\'t a valid key\n', cmd.Cmd_Argv(1))
		return
	end

	if not keys.Key_SetBinding(b, 0, "") then
		Con_Printf("Key_SetBinding failed for unknown reason\n")
	end
end

-- port: keys.c Key_Unbindall_f L1486-1495 @xonotic-v0.8.6
local function Key_Unbindall_f()
	for j = 0, MAX_BINDMAPS - 1 do
		for i = 0, MAX_KEYS - 1 do
			if keys.keybindings[j][i] then
				keys.Key_SetBinding(i, j, "")
			end
		end
	end
end

-- Cmd_QuoteString(bindbuf, sizeof(bindbuf), p, "\"\\", false)
local function quotebind(p: string): string
	local _, out = cmd.Cmd_QuoteString(MAX_INPUTLINE, p, '"\\', false)
	return out
end

-- port: keys.c Key_PrintBindList L1497-1517 @xonotic-v0.8.6
local function Key_PrintBindList(j: number)
	local p

	for i = 0, MAX_KEYS - 1 do
		p = keys.keybindings[j][i]
		if p then
			local bindbuf = quotebind(p)
			if j == 0 then
				Con_Printf('^2%s ^7= "%s"\n', keys.Key_KeynumToString(i), bindbuf)
			else
				Con_Printf('^3bindmap %d: ^2%s ^7= "%s"\n', j, keys.Key_KeynumToString(i), bindbuf)
			end
		end
	end
end

-- port: keys.c Key_In_BindList_f L1519-1539 @xonotic-v0.8.6
local function Key_In_BindList_f()
	local m

	if cmd.Cmd_Argc() >= 2 then
		local errchar
		m, errchar = strtol0(cmd.Cmd_Argv(1))
		if m < 0 or m >= MAX_BINDMAPS or errchar then
			Con_Printf("%s isn't a valid bindmap\n", cmd.Cmd_Argv(1))
			return
		end
		Key_PrintBindList(m)
	else
		for mm = 0, MAX_BINDMAPS - 1 do
			Key_PrintBindList(mm)
		end
	end
end

-- port: keys.c Key_BindList_f L1541-1545 @xonotic-v0.8.6
local function Key_BindList_f()
	Key_PrintBindList(0)
end

-- port: keys.c Key_Bind_f L1547-1582 @xonotic-v0.8.6
local function Key_Bind_f()
	local c, b

	c = cmd.Cmd_Argc()

	if c ~= 2 and c ~= 3 then
		Con_Print("bind <key> [command] : attach a command to a key\n")
		return
	end
	b = keys.Key_StringToKeynum(cmd.Cmd_Argv(1))
	if b == -1 or b >= MAX_KEYS then
		Con_Printf('"%s" isn\'t a valid key\n', cmd.Cmd_Argv(1))
		return
	end

	if c == 2 then
		if keys.keybindings[0][b] then
			Con_Printf('"%s" = "%s"\n', cmd.Cmd_Argv(1), keys.keybindings[0][b])
		else
			Con_Printf('"%s" is not bound\n', cmd.Cmd_Argv(1))
		end
		return
	end
	-- copy the rest of the command line
	local line = restofline(2, c) -- start out with a null string

	if not keys.Key_SetBinding(b, 0, line) then
		Con_Printf("Key_SetBinding failed for unknown reason\n")
	end
end

--[[
============
Writes lines containing "bind key value"
============
]]
-- port: keys.c Key_WriteBindings L1589-1612 @xonotic-v0.8.6
-- (returns the text; with a file (fs.luau qfile_t) it is also written there, FS_Printf being FS_Write here)
function keys.Key_WriteBindings(f: any?): string
	local p
	local out = {}

	for j = 0, MAX_BINDMAPS - 1 do
		for i = 0, MAX_KEYS - 1 do
			p = keys.keybindings[j][i]
			if p then
				local bindbuf = quotebind(p) -- don't need to escape $ because cvars are not expanded inside bind
				local line
				if j == 0 then
					line = string.format('bind %s "%s"\n', keys.Key_KeynumToString(i), bindbuf)
				else
					line = string.format('in_bind %d %s "%s"\n', j, keys.Key_KeynumToString(i), bindbuf)
				end
				table.insert(out, line)
				if f then
					fs.FS_Write(f, line)
				end
			end
		end
	end
	return table.concat(out)
end

-- port: keys.c Key_Init L1615-1640 @xonotic-v0.8.6
function keys.Key_Init()
	Key_History_Init()
	keys.key_line = "]"
	keys.key_linepos = 1

	--
	-- register our functions
	--
	local AddCommand = cmd.Cmd_AddCommand
	AddCommand("in_bind", Key_In_Bind_f, "binds a command to the specified key in the selected bindmap")
	AddCommand("in_unbind", Key_In_Unbind_f, "removes command on the specified key in the selected bindmap")
	AddCommand("in_bindlist", Key_In_BindList_f, "bindlist: displays bound keys for all bindmaps, or the given bindmap")
	AddCommand(
		"in_bindmap",
		Key_In_Bindmap_f,
		"selects active foreground and background (used only if a key is not bound in the foreground) bindmaps for typing"
	)
	AddCommand("in_releaseall", keys.Key_ReleaseAll, "releases all currently pressed keys (debug command)")

	AddCommand("bind", Key_Bind_f, "binds a command to the specified key in bindmap 0")
	AddCommand("unbind", Key_Unbind_f, "removes a command on the specified key in bindmap 0")
	AddCommand("bindlist", Key_BindList_f, "bindlist: displays bound keys for bindmap 0 bindmaps")
	AddCommand(
		"unbindall",
		Key_Unbindall_f,
		"removes all commands from all keys in all bindmaps (leaving only shift-escape and escape)"
	)

	AddCommand(
		"history",
		Key_History_f,
		"prints the history of executed commands (history X prints the last X entries, history -c clears the whole history)"
	)

	cvar.Cvar_RegisterVariable(
		cvar.static(cvar.CVAR_SAVE, "con_closeontoggleconsole", "1", CON_CLOSEONTOGGLECONSOLE_DESC)
	)
end

-- port: keys.c Key_Shutdown L1642-1646 @xonotic-v0.8.6
function keys.Key_Shutdown()
	Key_History_Shutdown()
end

-- port: keys.c Key_GetBind L1648-1666 @xonotic-v0.8.6 (nil = NULL)
function keys.Key_GetBind(key: number, bindmap: number): string?
	local bind
	if key < 0 or key >= MAX_KEYS then
		return nil
	end
	if bindmap >= MAX_BINDMAPS then
		return nil
	end
	if bindmap >= 0 then
		bind = keys.keybindings[bindmap][key]
	else
		bind = keys.keybindings[key_bmap][key]
		if not bind then
			bind = keys.keybindings[key_bmap2][key]
		end
	end
	return bind
end

-- port: keys.c Key_FindKeysForCommand L1668-1694 @xonotic-v0.8.6 (returns keys[0..numkeys-1] as a 1-based array)
function keys.Key_FindKeysForCommand(command: string, numkeys: number, bindmap: number): { number }
	local count
	local b
	local out = table.create(numkeys, -1)

	for j = 1, numkeys do
		out[j] = -1
	end

	if bindmap >= MAX_BINDMAPS then
		return out
	end

	count = 0

	for j = 0, MAX_KEYS - 1 do
		b = keys.Key_GetBind(j, bindmap)
		if b and b == command then
			count += 1
			out[count] = j
			if count == numkeys then
				break
			end
		end
	end
	return out
end

--[[
===================
Called by the system between frames for both key up and key down events
Should NOT be called during an interrupt!
===================
]]
local tbl_keyascii: { [number]: number } = {} -- static char tbl_keyascii[MAX_KEYS] (signed char values)
local tbl_keydest: { [number]: number } = {} -- static keydest_t tbl_keydest[MAX_KEYS]

local events_blocked = false -- static int events_blocked
local eventqueue: { { key: number, ascii: number, down: boolean } } = {} -- static eventqueueitem_t eventqueue[32]
for i = 1, 32 do
	eventqueue[i] = { key = 0, ascii = 0, down = false }
end
local eventqueue_idx = 0 -- static unsigned eventqueue_idx

-- port: keys.c Key_EventQueue_Add L1716-1725 @xonotic-v0.8.6
local function Key_EventQueue_Add(key: number, ascii: number, down: boolean)
	if eventqueue_idx < #eventqueue then
		local e = eventqueue[eventqueue_idx + 1]
		e.key = key
		e.ascii = ascii
		e.down = down
		eventqueue_idx += 1
	end
end

-- port: keys.c Key_EventQueue_Block L1727-1731 @xonotic-v0.8.6
function keys.Key_EventQueue_Block()
	-- block key events until call to Unblock
	events_blocked = true
end

-- port: keys.c Key_EventQueue_Unblock L1733-1741 @xonotic-v0.8.6
function keys.Key_EventQueue_Unblock()
	-- unblocks key events again
	events_blocked = false
	local i = 0
	while i < eventqueue_idx do
		local e = eventqueue[i + 1]
		keys.Key_Event(e.key, e.ascii, e.down)
		i += 1
	end
	eventqueue_idx = 0
end

-- (char) of an int: the signed char a tbl_keyascii entry holds
local function schar(v: number): number
	v = v % 256
	return if v >= 128 then v - 256 else v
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

-- CL_VM_InputEvent (csprogs.c)
local function CL_VM_InputEvent(eventtype: number, x: number, y: number): boolean
	return lazy("csprogs").CL_VM_InputEvent(eventtype, x, y)
end

-- the bind of a key event in the game: button commands add keynum as a parm (L1878-1892, L1959-1973)
local function sendbind(bind: string, key: number, down: boolean)
	if KD(key) == 1 and down then
		-- button commands add keynum as a parm
		if string.byte(bind) == 43 then -- '+'
			cmd.Cbuf_AddText(libc.snprintf(1024, "%s %i\n", bind, key))
		else
			cmd.Cbuf_AddText(bind)
			cmd.Cbuf_AddText("\n")
		end
	elseif string.byte(bind) == 43 and not down and KD(key) == 0 then
		cmd.Cbuf_AddText(libc.snprintf(1024, "-%s %i\n", string.sub(bind, 2), key))
	end
end

-- port: keys.c Key_Event L1743-1978 @xonotic-v0.8.6
function keys.Key_Event(key: number, ascii: number, down: boolean)
	local bind
	local q
	local keydest = keys.key_dest

	if key < 0 or key >= MAX_KEYS then
		return
	end

	if events_blocked then
		Key_EventQueue_Add(key, ascii, down)
		return
	end

	-- get key binding
	bind = keys.keybindings[key_bmap][key]
	if not bind then
		bind = keys.keybindings[key_bmap2][key]
	end

	local dev = cvar.Cvar_FindVar("developer_insane")
	if dev and dev.integer ~= 0 then
		console.Con_DPrintf(
			"Key_Event(%i, '%s', %s) keydown %i bind \"%s\"\n",
			key,
			if ascii ~= 0 then string.char(ascii % 256) else "?",
			if down then "down" else "up",
			KD(key),
			bind or ""
		)
	end

	if keys.key_consoleactive ~= 0 then
		keydest = key_console
	end

	if down then
		-- increment key repeat count each time a down is received so that things
		-- which want to ignore key repeat can ignore it
		keydown[key + 1] = if KD(key) + 1 < 2 then KD(key) + 1 else 2 -- min(keydown[key] + 1, 2)
		if KD(key) == 1 then
			tbl_keyascii[key] = schar(ascii)
			tbl_keydest[key] = keydest
		else
			ascii = tbl_keyascii[key] or 0
			keydest = tbl_keydest[key] or key_game
		end
	else
		-- clear repeat count now that the key is released
		keydown[key + 1] = 0
		keydest = tbl_keydest[key] or key_game
		ascii = tbl_keyascii[key] or 0
	end

	if keydest == key_void then
		return
	end

	-- key_consoleactive is a flag not a key_dest because the console is a
	-- high priority overlay ontop of the normal screen (designed as a safety
	-- feature so that developers and users can rescue themselves from a bad
	-- situation).
	--
	-- this also means that toggling the console on/off does not lose the old
	-- key_dest state

	-- specially handle escape (togglemenu) and shift-escape (toggleconsole)
	-- engine bindings, these are not handled as normal binds so that the user
	-- can recover from a completely empty bindmap
	if key == K_ESCAPE then
		-- ignore key repeats on escape
		if KD(key) > 1 then
			return
		end

		-- escape does these things:
		-- key_consoleactive - close console
		-- key_message - abort messagemode
		-- key_menu - go to parent menu (or key_game)
		-- key_game - open menu

		-- in all modes shift-escape toggles console
		if KD(K_SHIFT) ~= 0 then
			if down then
				hook("Con_ToggleConsole_f", "console.c")
				tbl_keydest[key] = key_void -- esc release should go nowhere (especially not to key_menu or key_game)
			end
			return
		end

		if keydest == key_console then
			if down then
				if band(keys.key_consoleactive, KEY_CONSOLEACTIVE_FORCED) ~= 0 then
					keys.key_consoleactive = band(keys.key_consoleactive, bnot(KEY_CONSOLEACTIVE_USER))
					hook("MR_ToggleMenu", "menu.c", 1)
				else
					hook("Con_ToggleConsole_f", "console.c")
				end
			end
		elseif keydest == key_message then
			if down then
				Key_Message(key, ascii) -- that'll close the message input
			end
		elseif keydest == key_menu or keydest == key_menu_grabbed then
			hook("MR_KeyEvent", "menu.c", key, ascii, down)
		elseif keydest == key_game then
			-- csqc has priority over toggle menu if it wants to (e.g. handling escape for UI stuff in-game.. :sick:)
			q = CL_VM_InputEvent(if down then 0 else 1, key, ascii)
			if not q and down then
				hook("MR_ToggleMenu", "menu.c", 1)
			end
		else
			Con_Printf("Key_Event: Bad key_dest\n")
		end
		return
	end

	-- send function keydowns to interpreter no matter what mode is (unless the menu has specifically grabbed the keyboard, for rebinding keys)
	-- VorteX: Omnicide does bind F* keys
	if keydest ~= key_menu_grabbed then
		if key >= K_F1 and key <= K_F12 and cmd.gamemode ~= "GAME_BLOODOMNICIDE" then
			if bind then
				sendbind(bind, key, down)
			end
			return
		end
	end

	-- send input to console if it wants it
	if keydest == key_console then
		if not down then
			return
		end
		-- con_closeontoggleconsole enables toggleconsole keys to close the
		-- console, as long as they are not the color prefix character
		-- (special exemption for german keyboard layouts)
		local cct = cvar.Cvar_FindVar("con_closeontoggleconsole")
		local ccti = if cct then cct.integer else 1
		if
			ccti ~= 0
			and bind
			and libc.strneq(bind, "toggleconsole", 13)
			and band(keys.key_consoleactive, KEY_CONSOLEACTIVE_USER) ~= 0
			and (ccti >= (if ascii ~= STRING_COLOR_TAG then 2 else 3) or keys.key_linepos == 1)
		then
			hook("Con_ToggleConsole_f", "console.c")
			return
		end

		if COM_CheckParm("-noconsole") ~= 0 then
			return -- only allow the key bind to turn off console
		end

		Key_Console(key, ascii)
		return
	end

	-- handle toggleconsole in menu too
	if keydest == key_menu then
		local cct = cvar.Cvar_FindVar("con_closeontoggleconsole")
		local ccti = if cct then cct.integer else 1
		if down and ccti ~= 0 and bind and libc.strneq(bind, "toggleconsole", 13) and ascii ~= STRING_COLOR_TAG then
			cmd.Cbuf_AddText("toggleconsole\n") -- Deferred to next frame so we're not sending the text event to the console.
			tbl_keydest[key] = key_void -- key release should go nowhere (especially not to key_menu or key_game)
			return
		end
	end

	-- ignore binds while a video is played, let the video system handle the key event
	if lazy("prvm_cmds").cl_videoplaying then
		if cmd.gamemode == "GAME_BLOODOMNICIDE" then -- menu controls key events
			hook("MR_KeyEvent", "menu.c", key, ascii, down)
		else
			hook("CL_Video_KeyEvent", "cl_video.c", key, ascii, KD(key) ~= 0)
		end
		return
	end

	-- anything else is a key press into the game, chat line, or menu
	if keydest == key_message then
		if down then
			Key_Message(key, ascii)
		end
	elseif keydest == key_menu or keydest == key_menu_grabbed then
		hook("MR_KeyEvent", "menu.c", key, ascii, down)
	elseif keydest == key_game then
		q = CL_VM_InputEvent(if down then 0 else 1, key, ascii)
		-- ignore key repeats on binds and only send the bind if the event hasnt been already processed by csqc
		if not q and bind then
			sendbind(bind, key, down)
		end
	else
		Con_Printf("Key_Event: Bad key_dest\n")
	end
end

-- a helper to simulate release of ALL keys
-- port: keys.c Key_ReleaseAll L1981-1993 @xonotic-v0.8.6
function keys.Key_ReleaseAll()
	-- clear the event queue first
	eventqueue_idx = 0
	-- then send all down events (possibly into the event queue)
	for key = 0, MAX_KEYS - 1 do
		if KD(key) ~= 0 then
			keys.Key_Event(key, 0, false)
		end
	end
	-- now all keys are guaranteed down (once the event queue is unblocked)
	-- and only future events count
end

-- the hooks of engine/prvm_cmds.luau (the Key_* functions its builtins call), set where nothing else did
do
	local okp, prvm_cmds = pcall(lazy, "prvm_cmds")
	if okp and prvm_cmds and prvm_cmds.hooks then
		local h = prvm_cmds.hooks
		for _, name in
			{
				"Key_KeynumToString",
				"Key_FindKeysForCommand",
				"Key_StringToKeynum",
				"Key_GetBind",
				"Key_SetBinding",
				"Key_GetBindMap",
				"Key_SetBindMap",
			}
		do
			if h[name] == nil then
				h[name] = (keys :: any)[name]
			end
		end
	end
end

-- the zeroed statics of a fresh process (tests)
function keys.reset_state()
	keys.key_line = ""
	keys.key_linepos = 0
	keys.key_insert = true
	keys.key_dest = key_game
	keys.key_consoleactive = 0
	for m = 0, MAX_BINDMAPS - 1 do
		keys.keybindings[m] = {}
	end
	keys.con_backscroll = 0
	history_line = -1
	history_savedline = ""
	history_searchstring = ""
	history_matchfound = false
	ConBuffer_Init(history, HIST_TEXTSIZE, HIST_MAXLINES)
	history.active = false
	key_bmap, key_bmap2 = 0, 0
	table.clear(keydown)
	table.clear(tbl_keyascii)
	table.clear(tbl_keydest)
	events_blocked = false
	eventqueue_idx = 0
	keys.chat_mode = 0
	keys.chat_buffer = ""
	keys.chat_bufferlen = 0
end

-- (test introspection)
function keys.history_lines(): { string }
	local r = {}
	for i = 0, CONBUFFER_LINES_COUNT(history) - 1 do
		table.insert(r, ConBuffer_GetLine(history, i))
	end
	return r
end
function keys.history_state(): (number, boolean)
	return history_line, history_matchfound
end

return keys
