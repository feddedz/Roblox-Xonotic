--!strict
-- The QuakeC console command paths: prvm_edict.c PRVM_GameCommand (sv_cmd / cl_cmd / menu_cmd: the program lookup
-- PRVM_FriendlyProgFromString and its messages, GameCommand called with Cmd_Args() as a temp string, the
-- tempstring buffer restored) and cmd.c's csqc commands (Cmd_AddCommand with no function = csqcfunc, as
-- VM_CL_registercmd makes them; Cmd_ExecuteString offers the whole line to CL_VM_ConsoleCommand first; a false
-- return falls through to the engine's own handling; Cmd_ClearCsqcFuncs).
-- Xonotic depends on both: its server QC replicates client settings with `cl_cmd sendcvar <cvar>` (lib/replicate.qh),
-- its client QC answers with `cmd sentcvar ...`, and every client command of the client QC is a registercommand.
-- Synthetic progs (strings, functions, globals) stand in for the compiled QuakeC; expectations derived from the C.
local t = require("../_lib/t")
local client = require("../../engine/client")
local cmd = require("../../engine/cmd")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local prvm_edict = require("../../engine/prvm_edict")

local OFS_RETURN, OFS_PARM0 = 1, 4

-- a loaded prog whose functions are `names` (fnum 1..), ExecuteProgram recorded in `calls`
local function fakeprog(name: string, names: { string }, calls: { any }, ret: number): any
	local prog: any = prvm_edict.NewProg(name)
	local strings = "\0"
	prog.functions = { { s_name = 0 } } -- fnum 0: the NULL function
	for _, n in names do
		table.insert(prog.functions, { s_name = #strings })
		strings ..= n .. "\0"
	end
	prog.strings = strings
	prog.stringssize = #strings
	prog.numfunctions = #prog.functions
	prog.numglobals = 64
	prog.globals = buffer.create(64 * 4)
	prog.globalofs_cache = { time = 40, self = 41 }
	prog.loaded = true
	prog.ExecuteProgram = function(p: any, fnum: number, _msg: string)
		local s = prvm_edict.PRVM_GetString(p, buffer.readi32(p.globals, OFS_PARM0 * 4))
		local fname = prvm_edict.PRVM_GetString(p, p.functions[fnum + 1].s_name)
		table.insert(calls, { fn = fname, arg = s, temp = p.tempstringsbuf.cursize })
		buffer.writef32(p.globals, OFS_RETURN * 4, ret)
	end
	return prog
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
	host.Host_Init_Dedicated({ maxclients = 1 })
	local function run(text: string)
		table.clear(lines)
		cmd.Cbuf_AddText(text .. "\n")
		cmd.Cbuf_Execute()
	end
	local saved = { cvar.prvm_prog_list[0], cvar.prvm_prog_list[1], cvar.prvm_prog_list[2] }

	-- registration: PRVM_Init's commands carry the ported functions (not the NOT YET PORTED stubs)
	local byname: { [string]: any } = {}
	for _, c in cmd.commands() do
		byname[c.name] = c
	end
	t.eq(
		ctx,
		byname.cl_cmd and byname.cl_cmd.consolefunction,
		prvm_edict.PRVM_GameCommand_Client_f,
		"cl_cmd -> PRVM_GameCommand_Client_f"
	)
	t.eq(
		ctx,
		byname.sv_cmd and byname.sv_cmd.consolefunction,
		prvm_edict.PRVM_GameCommand_Server_f,
		"sv_cmd -> PRVM_GameCommand_Server_f"
	)
	t.eq(
		ctx,
		byname.menu_cmd and byname.menu_cmd.consolefunction,
		prvm_edict.PRVM_GameCommand_Menu_f,
		"menu_cmd -> PRVM_GameCommand_Menu_f"
	)

	-- PRVM_FriendlyProgFromString: no prog loaded / menu never loaded
	cvar.prvm_prog_list[1] = nil
	run("cl_cmd sendcvar cl_weaponpriority")
	t.eq(ctx, lines[1], "client: program is not loaded", "cl_cmd without a client prog")
	run("menu_cmd foo")
	t.eq(ctx, lines[1], "menu: program is not loaded", "menu_cmd: the menu VM is not loaded")
	t.eq(ctx, prvm_edict.PRVM_FriendlyProgFromString("nonsense"), nil, "unknown program name")
	t.eq(ctx, lines[2], "nonsense: unknown program name", "unknown program name message")

	-- a client prog without GameCommand
	local calls: { any } = {}
	cvar.prvm_prog_list[1] = fakeprog("client", { "CSQC_Init" }, calls, 0)
	run("cl_cmd hello")
	t.eq(ctx, lines[1], "client program do not support GameCommand!", "no GameCommand in the prog")
	t.eq(ctx, #calls, 0, "nothing executed")

	-- GameCommand gets Cmd_Args() (the text after the command name) as a temp string; the buffer is restored
	local cprog = fakeprog("client", { "CSQC_Init", "GameCommand", "CSQC_ConsoleCommand" }, calls, 0)
	cvar.prvm_prog_list[1] = cprog
	local temp0 = cprog.tempstringsbuf.cursize
	run('cl_cmd sendcvar  cl_weaponpriority "a b"')
	t.eq(ctx, #calls, 1, "cl_cmd ran one QC function")
	t.eq(ctx, calls[1] and calls[1].fn, "GameCommand", "the QC function is GameCommand")
	t.eq(ctx, calls[1] and calls[1].arg, 'sendcvar  cl_weaponpriority "a b"', "its argument is Cmd_Args()")
	t.ok(ctx, calls[1] and calls[1].temp > temp0, "the argument was a temp string")
	t.eq(ctx, cprog.tempstringsbuf.cursize, temp0, "tempstringsbuf.cursize restored after the call")
	run("cl_cmd")
	t.eq(ctx, calls[2] and calls[2].arg, "", 'cl_cmd alone: GameCommand("") (Cmd_Args() is NULL -> "")')

	-- sv_cmd goes to the server prog
	local svcalls: { any } = {}
	cvar.prvm_prog_list[0] = fakeprog("server", { "GameCommand" }, svcalls, 0)
	run("sv_cmd adminmsg 3 hi")
	t.eq(ctx, svcalls[1] and svcalls[1].arg, "adminmsg 3 hi", "sv_cmd -> server GameCommand")

	-- csqc commands: a registercommand'd name (Cmd_AddCommand(name, NULL, ...)) is a csqcfunc
	cmd.Cmd_AddCommand("csqc_test_cmd", nil, "console command created by QuakeC")
	local c: any = nil
	for _, x in cmd.commands() do
		if x.name == "csqc_test_cmd" then
			c = x
		end
	end
	t.ok(ctx, c ~= nil and c.csqcfunc, "Cmd_AddCommand with no function: csqcfunc")
	-- a second registration of an existing engine command only marks it (cmd.c L1656-1660)
	cmd.Cmd_AddCommand("echo", nil, "console command created by QuakeC")
	local echo = byname.echo
	t.ok(ctx, echo.csqcfunc and echo.consolefunction ~= nil, "registercommand on an engine command marks it csqcfunc")

	local cl = client.cl
	cl.csqc_loaded = true
	table.clear(calls)
	local handled = fakeprog("client", { "GameCommand", "CSQC_ConsoleCommand" }, calls, 1)
	cvar.prvm_prog_list[1] = handled
	run("csqc_test_cmd one two")
	t.eq(ctx, calls[1] and calls[1].fn, "CSQC_ConsoleCommand", "the csqc command goes to CSQC_ConsoleCommand")
	t.eq(ctx, calls[1] and calls[1].arg, "csqc_test_cmd one two", "with the whole command line")
	t.eq(ctx, #lines, 0, "handled by the QC (true): nothing else runs")
	run("echo hi")
	t.eq(ctx, #lines, 0, "a csqcfunc engine command the QC handles does not run the engine function")

	-- the QC returns false: the engine's handling follows
	table.clear(calls)
	cvar.prvm_prog_list[1] = fakeprog("client", { "CSQC_ConsoleCommand" }, calls, 0)
	run("csqc_test_cmd x")
	t.eq(ctx, #calls, 1, "CSQC_ConsoleCommand asked")
	t.eq(ctx, lines[1], 'Command "csqc_test_cmd" can not be executed', "not handled: no function to run")
	run("echo hi")
	t.eq(ctx, lines[1], "hi ", "not handled: the engine's echo runs")

	-- without a loaded csqc (cl.csqc_loaded false) CL_VM_ConsoleCommand returns false at once
	cl.csqc_loaded = false
	table.clear(calls)
	run("echo again")
	t.eq(ctx, #calls, 0, "no csqc: not asked")
	t.eq(ctx, lines[1], "again ", "no csqc: the engine command runs")

	-- Cmd_ClearCsqcFuncs (CL_VM_ShutDown)
	cmd.Cmd_ClearCsqcFuncs()
	local anyset = false
	for _, x in cmd.commands() do
		anyset = anyset or x.csqcfunc
	end
	t.ok(ctx, not anyset, "Cmd_ClearCsqcFuncs clears every csqcfunc flag")

	-- restore
	cvar.prvm_prog_list[0], cvar.prvm_prog_list[1], cvar.prvm_prog_list[2] = saved[1], saved[2], saved[3]
	client.reset()
	fs.SetProvider(nil)
	console.sink = oldsink
	cvar.reset()
	cmd.reset()
end
