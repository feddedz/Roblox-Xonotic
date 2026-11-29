--!strict
--[[
DarkPlaces csprogs.c (the file carries no notice of its own; GPLv2 or later like the rest of DarkPlaces, see
engine/cvar.luau)
]]
--[[
	Port of csprogs.c @xonotic-v0.8.6, the client QuakeC VM (CSQC), the whole file in C order:
	CL_VM_PreventInformationLeaks, the required functions / fields / globals (cl_required_func; cl_reqfields and
	cl_reqglobals are engine/prvm_offsets.luau's client_fields / client_globals, generated from prvm_offsets.h),
	CL_VM_UpdateDmgGlobals, CSQC_UpdateNetworkTimes, CSQC_SetGlobals, CSQC_Predraw, CSQC_Think,
	CSQC_AddRenderEdict, CL_VM_InputEvent, CL_VM_UpdateView, CL_VM_ConsoleCommand, CL_VM_Parse_TempEntity,
	CL_VM_Parse_StuffCmd, CL_VM_Parse_Print, CSQC_AddPrintText, CL_VM_Parse_CenterPrint,
	CL_VM_UpdateIntermissionState, CL_VM_UpdateShowingScoresState, CL_VM_Event_Sound,
	CL_VM_UpdateCoopDeathmatchGlobals, CSQC_ReadEntities, the CLVM_* prog callbacks, MakeDownloadPacket, CL_VM_Init,
	CL_VM_ShutDown, CL_VM_GetEntitySoundOrigin, CL_VM_TransformView, CL_VM_GetViewEntity.

	The client prog (CLVM_prog) is cvar.prvm_prog_list[1]; nil stands for the zeroed prvm_prog_t (before the first
	CL_VM_Init and after PRVM_Prog_Reset). Edicts are numbers (0 = world); the per-edict engine data is
	prog.ed_free / ed_freetime (prvm_edict.luau), prog.ed_move, prog.ed_area (world.luau) and the frame blend data
	of prvm_cmds.EdictFrameBlend, as the server prog has them. cl.csqcrenderentities[n] is edict n's
	entity_render_t (engine/client.luau entity_render_New).
	The builtin table (prog->builtins = vm_cl_builtins): entry n is engine/clvm_cmds.luau's
	`clvm_cmds.builtins[n]` (C-indexed, resolved once, when CL_VM_Init first runs; the module may be missing;
	entries it marks in `clvm_cmds.stubs[n]` count as missing), numbuiltins `clvm_cmds.numbuiltins`, else for a generic prvm_cmds.c builtin (a name not starting with VM_CL_) prvm_cmds.BUILTINS[<C name>], else a
	stub that calls vm_setup_opts.onStub(n, cname, prog), logs `NOT YET PORTED: client builtin #<n> <cname>` once
	and returns 0 (OFS_RETURN cleared), as the server's svvm_cmds.install does. The names are
	engine/_port/builtin_names.luau's `cl` list (vm_cl_builtins, numbuiltins = 643). CLVM_init_cmd /
	CLVM_reset_cmd / CL_GetTagMatrix / CSQC_R_RecalcView are clvm_cmds.c's: clvm_cmds.<C name> when present.
	csprogs.vm_setup_opts = { install = function(prog), onStub = function(n, cname, prog) } plays the role of
	sv_main.vm_setup_opts: install(prog) runs right after PRVM_Prog_Load (the host installs the compiled QuakeC,
	game/generated/csprogs, there) and before CSQC_Init.
	The renderer / sound / screen functions csprogs.c calls go through csprogs.hooks.<C name> (falling back to
	engine/cl_parse.luau's hooks of the same name, so one SCR_CenterPrint serves both), nil = log
	`NOT YET PORTED: <name>` once:
	  CL_NewTempEntity(shadertime) -> entity_render_t?, CL_SetEntityColormapColors(entrender, colormap),
	  CL_UpdateRenderEntity(entrender), R_DecalSystem_Reset(decalsystem), R_TimeReport(desc),
	  R_RenderView_UpdateViewVectors(), SCR_CenterPrint(msg), CL_CutDemo() / CL_PasteDemo() /
	  CL_WriteDemoMessage(sizebuf) (cl_demo.c), World_Physics_RemoveFromEntity(world, ed) /
	  World_Physics_RemoveJointFromEntity(world, ed) (world.c ODE).
	Renderer state stand-ins (gl_rmain.c / vid_shared.c are not ported): csprogs.r_refdef = { scene = { entities,
	numentities, maxentities, numlights }, view = {} } (CL_Init's r_refdef.scene.maxentities), csprogs.vid =
	{ width, height }.
	Port instrumentation: csprogs.counts = { updated, spawned, removed } counts the CSQC_Ent_Update /
	CSQC_Ent_Remove calls of CSQC_ReadEntities (tests read it).
	The C error path: prog->error_cmd = Host_Error raises the Luau error "Host_Error: <text>".
]]
local builtin_names = require("./_port/builtin_names")
local cl_collision = require("./cl_collision")
local client = require("./client")
local cmd = require("./cmd")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local extensions = require("./_port/extensions")
local f32 = require("./_port/f32")
local fs = require("./fs")
local libc = require("./_port/libc")
local mathlib = require("./mathlib")
local matrixlib = require("./matrixlib")
local netconn = require("./netconn")
local prvm_cmds = require("./prvm_cmds")
local prvm_edict = require("./prvm_edict")
local prvm_offsets = require("./prvm_offsets")
local server = require("./server")
local world = require("./world")

local csprogs = {}

local R = f32.round
local toint = libc.toint
local band, bor = bit32.band, bit32.bor
local Con_Printf, Con_DPrintf, Con_Print, Con_DPrint =
	console.Con_Printf, console.Con_DPrintf, console.Con_Print, console.Con_DPrint
local FieldOfs = prvm_edict.FieldOfs
local GlobalOfs = prvm_cmds.GlobalOfs
local ExecuteProgram = prvm_edict.ExecuteProgram
local CL_GetModelFromEdict = cl_collision.CL_GetModelFromEdict
local Matrix4x4_OriginFromMatrix = cl_collision.Matrix4x4_OriginFromMatrix

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- modules that require this one (or are written elsewhere), resolved on first use
local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end

-- engine/clvm_cmds.luau (clvm_cmds.c, written by another port): nil while it is missing (resolved once)
local clvm_cmds_mod: any = nil
local clvm_cmds_tried = false
local function CLVMCMDS(): any
	if not clvm_cmds_tried then
		clvm_cmds_tried = true
		local ok, m = pcall(function(): any
			return (require :: any)("./clvm_cmds")
		end)
		if ok then
			clvm_cmds_mod = m
		else
			notPorted("engine/clvm_cmds.luau (clvm_cmds.c, the client builtins): " .. tostring(m))
		end
	end
	return clvm_cmds_mod
end

-- the not ported functions csprogs.c calls (see the header): nil = NOT YET PORTED
csprogs.hooks = {} :: { [string]: any }
local function hook(name: string, where: string, ...: any): any
	local f = csprogs.hooks[name]
	if not f then
		local cp = lazy("cl_parse")
		f = cp.hooks and cp.hooks[name]
	end
	if f then
		return f(...)
	end
	notPorted(name .. " (" .. where .. ")")
	return nil
end
-- a clvm_cmds.c function by its C name (clvm_cmds.<name>, then csprogs.hooks.<name>)
local function clvmfn(name: string): any
	local m = CLVMCMDS()
	local f = m and m[name]
	if f == nil then
		f = csprogs.hooks[name]
	end
	return f
end

local function Host_Error(fmt: string, ...: any)
	error("Host_Error: " .. libc.snprintf(16384, fmt, ...), 0)
end

-- quakedef.h / protocol.h / client.h constants
local MAX_EDICTS = 32768 -- quakedef.h L139
local CL_MAX_EDICTS = MAX_EDICTS -- csprogs.h L5
local MAX_INPUTLINE = 16384 -- quakedef.h L128
local NET_MAXMESSAGE = 65536 -- quakedef.h L137
local OFS_RETURN, OFS_PARM0 = 1, 4 -- pr_comp.h (OFS_PARMn = 4 + 3 * n)
local PRVM_OP_STATE = 1 -- progsvm.h L259
local GAME_COOP, GAME_DEATHMATCH = 0, 1 -- protocol.h
local svc_stufftext, svc_downloaddata = 9, 50
local PROTOCOL_QUAKEWORLD = common.PROTOCOL.QUAKEWORLD
local PROTOCOL_NEHAHRAMOVIE = common.PROTOCOL.NEHAHRAMOVIE
-- csprogs.h L61-74
local RF_VIEWMODEL, RF_EXTERNALMODEL, RF_DEPTHHACK, RF_ADDITIVE = 1, 2, 4, 8
local RF_USETRANSPARENTOFFSET, RF_WORLDOBJECT, RF_FULLBRIGHT, RF_NOSHADOW = 64, 128, 256, 512
local RF_MODELLIGHT, RF_DYNAMICMODELLIGHT = 4096, 8192
-- protocol.h L49-61, L330-348
local EF_ADDITIVE, EF_FULLBRIGHT, EF_NOSHADOW, EF_NODEPTHTEST = 32, 512, 4096, 8192
local EF_DOUBLESIDED, EF_NOSELFSHADOW, EF_DYNAMICMODELLIGHT = 32768, 65536, 131072
local RENDER_VIEWMODEL, RENDER_EXTERIORMODEL, RENDER_WORLDOBJECT = 4, 8, 64
local RENDER_CUSTOMIZEDMODELLIGHT, RENDER_SHADOW, RENDER_LIGHT, RENDER_NOSELFSHADOW = 4096, 65536, 131072, 262144
local RENDER_EQUALIZE, RENDER_NODEPTHTEST, RENDER_ADDITIVE, RENDER_DOUBLESIDED = 524288, 1048576, 2097152, 4194304
local RENDER_DYNAMICMODELLIGHT = 8388608

-- renderer / video state stand-ins (see the header)
csprogs.r_refdef = {
	scene = { entities = {} :: { any }, numentities = 0, maxentities = MAX_EDICTS + 256 + 512, numlights = 0 },
	view = {} :: { [string]: any },
}
csprogs.vid = { width = 0, height = 0 }
csprogs.counts = { updated = 0, spawned = 0, removed = 0 }

-- how CL_VM_Init sets the prog up (see the header)
export type VMSetupOpts = {
	install: ((any) -> ())?,
	onStub: ((number, string, any) -> ())?,
}
csprogs.vm_setup_opts = nil :: VMSetupOpts?

-- CLVM_prog (nil = the zeroed prvm_prog_t)
local function CLVM(): any
	return cvar.prvm_prog_list[1]
end

local function cvarint(name: string, default: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.integer else default
end
local function CV(name: string): any
	local v = cvar.Cvar_FindVar(name)
	if not v then
		error("csprogs: cvar " .. name .. " is not registered (run host.Host_Init_Dedicated and cl_main.CL_Init)", 0)
	end
	return v
end

-- PRVM_clientglobal* / PRVM_G_* / PRVM_clientedict* slots
local function GF(prog: any, g: string): number
	return buffer.readf32(prog.globals, GlobalOfs(prog, g) * 4)
end
local function SET_GF(prog: any, g: string, v: number)
	buffer.writef32(prog.globals, GlobalOfs(prog, g) * 4, v)
end
local function GI(prog: any, g: string): number
	return buffer.readi32(prog.globals, GlobalOfs(prog, g) * 4)
end
local function SET_GI(prog: any, g: string, v: number)
	buffer.writei32(prog.globals, GlobalOfs(prog, g) * 4, v)
end
local function GV(prog: any, g: string): { number }
	local o = GlobalOfs(prog, g) * 4
	return { buffer.readf32(prog.globals, o), buffer.readf32(prog.globals, o + 4), buffer.readf32(prog.globals, o + 8) }
end
local function SET_GV(prog: any, g: string, v: { number })
	local o = GlobalOfs(prog, g) * 4
	buffer.writef32(prog.globals, o, v[1])
	buffer.writef32(prog.globals, o + 4, v[2])
	buffer.writef32(prog.globals, o + 8, v[3])
end
local function G_FLOAT(prog: any, ofs: number): number
	return buffer.readf32(prog.globals, ofs * 4)
end
local function SET_G_FLOAT(prog: any, ofs: number, v: number)
	buffer.writef32(prog.globals, ofs * 4, v)
end
local function G_INT(prog: any, ofs: number): number
	return buffer.readi32(prog.globals, ofs * 4)
end
local function SET_G_INT(prog: any, ofs: number, v: number)
	buffer.writei32(prog.globals, ofs * 4, v)
end
local function G_VECTOR(prog: any, ofs: number): { number }
	return { G_FLOAT(prog, ofs), G_FLOAT(prog, ofs + 1), G_FLOAT(prog, ofs + 2) }
end
local function SET_G_VECTOR(prog: any, ofs: number, v: { number })
	SET_G_FLOAT(prog, ofs, v[1])
	SET_G_FLOAT(prog, ofs + 1, v[2])
	SET_G_FLOAT(prog, ofs + 2, v[3])
end
local function EF(prog: any, ed: number, f: string): number
	return buffer.readf32(prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4)
end
local function SET_EF(prog: any, ed: number, f: string, v: number)
	buffer.writef32(prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4, v)
end
local function EI(prog: any, ed: number, f: string): number
	return buffer.readi32(prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4)
end
local function SET_EI(prog: any, ed: number, f: string, v: number)
	buffer.writei32(prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4, v)
end
local function EV(prog: any, ed: number, f: string): { number }
	local b, o = prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4
	return { buffer.readf32(b, o), buffer.readf32(b, o + 4), buffer.readf32(b, o + 8) }
end
local function SET_EV(prog: any, ed: number, f: string, v: { number })
	local b, o = prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4
	buffer.writef32(b, o, v[1])
	buffer.writef32(b, o + 4, v[2])
	buffer.writef32(b, o + 8, v[3])
end

-- PRVM_clientfunction(name): the function number (0 = none), cached per prog as the server's
local function clientfunction(prog: any, name: string): number
	local fo = prog.funcoffsets
	if not fo then
		fo = {}
		prog.funcoffsets = fo
	end
	local f = fo[name]
	if f == nil then
		local _, fnum = prvm_edict.PRVM_ED_FindFunction(prog, name)
		f = fnum or 0
		fo[name] = f
	end
	return f
end

-- cl.csqc_server2csqcentitynumber[n] (unsigned short, nil = 0)
local function s2c(n: number): number
	return client.cl.csqc_server2csqcentitynumber[n] or 0
end

-- C char arrays of cl that the prog holds as engine strings: one reference per array (its address), reading
-- the array's current text (PRVM_GetString reads `.str`)
local function arrayref(field: string): any
	return setmetatable({}, {
		__index = function(_: any, k: any): any
			if k == "str" then
				return client.cl[field]
			end
			return nil
		end,
	})
end
local cl_worldname_ref = arrayref("worldname")
local cl_worldmessage_ref = arrayref("worldmessage")

-- memset(entrender, 0, sizeof(*entrender)) (in place: the table's identity is the entity_render_t's address)
local function memset_render(r: any)
	table.clear(r)
	for k, v in client.entity_render_New() do
		r[k] = v
	end
end

-- port: csprogs.c CL_VM_PreventInformationLeaks L18-27 @xonotic-v0.8.6
function csprogs.CL_VM_PreventInformationLeaks()
	local prog = CLVM()
	if not client.cl.csqc_loaded then
		return
	end
	-- CSQC_BEGIN
	local f = (prvm_cmds :: any).VM_ClearTraceGlobals
	if f then
		f(prog)
	else
		notPorted("VM_ClearTraceGlobals (prvm_cmds.c) in CL_VM_PreventInformationLeaks")
	end
	SET_GF(prog, "trace_networkentity", 0)
	-- CSQC_END
end

--[515]: these are required funcs
local cl_required_func = {
	"CSQC_Init",
	"CSQC_InputEvent",
	"CSQC_UpdateView",
	"CSQC_ConsoleCommand",
}
csprogs.cl_required_func = cl_required_func
-- cl_reqfields / cl_reqglobals (the PRVM_DECLARE_clientfield* / clientglobal* lines of prvm_offsets.h)
csprogs.cl_reqfields = prvm_offsets.client_fields
csprogs.cl_reqglobals = prvm_offsets.client_globals

-- port: csprogs.c CL_VM_UpdateDmgGlobals L198-209 @xonotic-v0.8.6
function csprogs.CL_VM_UpdateDmgGlobals(dmg_take: number, dmg_save: number, dmg_origin: { number })
	local prog = CLVM()
	if client.cl.csqc_loaded then
		-- CSQC_BEGIN
		SET_GF(prog, "dmg_take", dmg_take)
		SET_GF(prog, "dmg_save", dmg_save)
		SET_GV(prog, "dmg_origin", dmg_origin)
		-- CSQC_END
	end
end

-- port: csprogs.c CSQC_UpdateNetworkTimes L211-221 @xonotic-v0.8.6
function csprogs.CSQC_UpdateNetworkTimes(newtime: number, oldtime: number)
	local prog = CLVM()
	if not client.cl.csqc_loaded then
		return
	end
	-- CSQC_BEGIN
	SET_GF(prog, "servertime", newtime)
	SET_GF(prog, "serverprevtime", oldtime)
	SET_GF(prog, "serverdeltatime", newtime - oldtime) -- (double difference stored as float)
	-- CSQC_END
end

--[515]: set globals before calling R_UpdateView, WEIRD CRAP
-- port: csprogs.c CSQC_SetGlobals L224-259 @xonotic-v0.8.6
local function CSQC_SetGlobals(frametime: number)
	local cls, cl = client.cls, client.cl
	local pmove_org = { 0, 0, 0 }
	local prog = CLVM()
	-- CSQC_BEGIN
	SET_GF(prog, "time", cl.time)
	SET_GF(prog, "cltime", lazy("host").realtime) -- Spike named it that way.
	SET_GF(prog, "frametime", frametime)
	SET_GF(prog, "servercommandframe", cls.servermovesequence)
	SET_GF(prog, "clientcommandframe", cl.movecmd[1].sequence)
	SET_GV(prog, "input_angles", cl.viewangles)
	-- // FIXME: this actually belongs into getinputstate().. [12/17/2007 Black]
	SET_GF(prog, "input_buttons", cl.movecmd[1].buttons)
	SET_GV(prog, "input_movevalues", { cl.movecmd[1].forwardmove, cl.movecmd[1].sidemove, cl.movecmd[1].upmove })
	local vo, vofe = cl.csqc_vieworigin, cl.csqc_vieworiginfromengine
	vo[1], vo[2], vo[3] = vofe[1], vofe[2], vofe[3]
	local va, vafe = cl.csqc_viewangles, cl.csqc_viewanglesfromengine
	va[1], va[2], va[3] = vafe[1], vafe[2], vafe[3]

	-- LordHavoc: Spike says not to do this, but without pmove_org the
	-- CSQC is useless as it can't alter the view origin without
	-- completely replacing it
	Matrix4x4_OriginFromMatrix(cl.entities[cl.viewentity].render.matrix, pmove_org)
	SET_GV(prog, "pmove_org", pmove_org)
	SET_GV(prog, "pmove_vel", cl.movement_velocity)
	SET_GF(prog, "pmove_onground", if cl.onground then 1 else 0)
	SET_GF(prog, "pmove_inwater", if cl.inwater then 1 else 0)

	SET_GV(prog, "view_angles", cl.viewangles)
	SET_GV(prog, "view_punchangle", cl.punchangle)
	SET_GV(prog, "view_punchvector", cl.punchvector)
	SET_GF(prog, "maxclients", cl.maxclients)

	SET_GF(prog, "player_localentnum", cl.viewentity)

	local recalc = clvmfn("CSQC_R_RecalcView")
	if recalc then
		recalc()
	else
		notPorted("CSQC_R_RecalcView (clvm_cmds.c) in CSQC_SetGlobals")
	end
	-- CSQC_END
end

-- port: csprogs.c CSQC_Predraw L261-271 @xonotic-v0.8.6 (ed: edict number)
function csprogs.CSQC_Predraw(ed: number)
	local prog = CLVM()
	local b
	if EI(prog, ed, "predraw") == 0 then
		return
	end
	b = GI(prog, "self")
	SET_GI(prog, "self", ed)
	ExecuteProgram(prog, EI(prog, ed, "predraw"), "CSQC_Predraw: NULL function\n")
	SET_GI(prog, "self", b)
end

-- port: csprogs.c CSQC_Think L273-286 @xonotic-v0.8.6 (ed: edict number)
function csprogs.CSQC_Think(ed: number)
	local prog = CLVM()
	local b
	if EI(prog, ed, "think") ~= 0 then
		if EF(prog, ed, "nextthink") ~= 0 and EF(prog, ed, "nextthink") <= GF(prog, "time") then
			SET_EF(prog, ed, "nextthink", 0)
			b = GI(prog, "self")
			SET_GI(prog, "self", ed)
			ExecuteProgram(prog, EI(prog, ed, "think"), "CSQC_Think: NULL function\n")
			SET_GI(prog, "self", b)
		end
	end
end

-- !VectorLength2(v) of a float vector
local function zerolength2(v: { number }): boolean
	return R(R(R(v[1] * v[1]) + R(v[2] * v[2])) + R(v[3] * v[3])) == 0
end

-- port: csprogs.c CSQC_AddRenderEdict L290-432 @xonotic-v0.8.6 (ed: edict number)
function csprogs.CSQC_AddRenderEdict(ed: number, edictnum: number): boolean
	local prog = CLVM()
	local cls, cl = client.cls, client.cl
	local scene = csprogs.r_refdef.scene
	local renderflags
	local c
	local scale
	local entrender
	local model

	model = CL_GetModelFromEdict(ed)
	if not model then
		return false
	end

	if edictnum ~= 0 then
		if scene.numentities >= scene.maxentities then
			return false
		end
		entrender = cl.csqcrenderentities[edictnum]
		scene.entities[scene.numentities + 1] = entrender
		scene.numentities += 1
		entrender.entitynumber = edictnum + MAX_EDICTS
		--entrender->shadertime = 0; // shadertime was set by spawn()
		entrender.flags = 0
		entrender.effects = 0
		entrender.alpha = 1
		entrender.scale = 1
		entrender.colormod[1], entrender.colormod[2], entrender.colormod[3] = 1, 1, 1
		entrender.glowmod[1], entrender.glowmod[2], entrender.glowmod[3] = 1, 1, 1
		entrender.allowdecals = true
	else
		entrender = hook("CL_NewTempEntity", "cl_main.c", 0)
		if not entrender then
			return false
		end
	end

	entrender.userwavefunc_param[1] = EF(prog, ed, "userwavefunc_param0")
	entrender.userwavefunc_param[2] = EF(prog, ed, "userwavefunc_param1")
	entrender.userwavefunc_param[3] = EF(prog, ed, "userwavefunc_param2")
	entrender.userwavefunc_param[4] = EF(prog, ed, "userwavefunc_param3")

	entrender.model = model
	entrender.skinnum = toint(EF(prog, ed, "skin"))
	entrender.effects = bor(entrender.effects, entrender.model.effects or 0)
	renderflags = toint(EF(prog, ed, "renderflags"))
	entrender.alpha = EF(prog, ed, "alpha")
	scale = EF(prog, ed, "scale")
	entrender.scale = scale
	local colormod, glowmod = EV(prog, ed, "colormod"), EV(prog, ed, "glowmod")
	entrender.colormod[1], entrender.colormod[2], entrender.colormod[3] = colormod[1], colormod[2], colormod[3]
	entrender.glowmod[1], entrender.glowmod[2], entrender.glowmod[3] = glowmod[1], glowmod[2], glowmod[3]
	if EF(prog, ed, "effects") ~= 0 then
		entrender.effects = bor(entrender.effects, toint(EF(prog, ed, "effects")))
	end
	if entrender.alpha == 0 then
		entrender.alpha = 1.0
	end
	if entrender.scale == 0 then
		scale = 1.0
		entrender.scale = scale
	end
	if zerolength2(entrender.colormod) then
		entrender.colormod[1], entrender.colormod[2], entrender.colormod[3] = 1, 1, 1
	end
	if zerolength2(entrender.glowmod) then
		entrender.glowmod[1], entrender.glowmod[2], entrender.glowmod[3] = 1, 1, 1
	end

	-- LadyHavoc: use the CL_GetTagMatrix function on self to ensure consistent behavior (duplicate code would be bad)
	-- this also sets the custommodellight_origin for us
	entrender.matrix = entrender.matrix or matrixlib.new()
	local gettag = clvmfn("CL_GetTagMatrix")
	if gettag then
		gettag(prog, entrender.matrix, ed, 0, entrender.custommodellight_origin)
	else
		notPorted("CL_GetTagMatrix (clvm_cmds.c) in CSQC_AddRenderEdict")
	end

	-- set up the animation data
	local framegroupblend, frameblend, skeleton = prvm_cmds.EdictFrameBlend(prog, ed)
	prvm_cmds.VM_GenerateFrameGroupBlend(prog, framegroupblend, ed)
	prvm_cmds.VM_FrameBlendFromFrameGroupBlend(frameblend, framegroupblend, model, cl.time)
	prvm_cmds.VM_UpdateEdictSkeleton(prog, ed, model, frameblend)
	if EF(prog, ed, "shadertime") ~= 0 then -- hack for csprogs.dat files that do not set shadertime, leaves the value at entity spawn time
		entrender.shadertime = EF(prog, ed, "shadertime")
	end

	-- transparent offset
	if band(renderflags, RF_USETRANSPARENTOFFSET) ~= 0 then
		entrender.transparent_offset = GF(prog, "transparent_offset")
	end

	-- model light
	if band(renderflags, RF_MODELLIGHT) ~= 0 then
		-- (the C tests the field addresses, which are never NULL: the vectors are always copied)
		local a, d, l =
			EV(prog, ed, "modellight_ambient"), EV(prog, ed, "modellight_diffuse"), EV(prog, ed, "modellight_dir")
		local ca, cd, cl_ =
			entrender.custommodellight_ambient, entrender.custommodellight_diffuse, entrender.custommodellight_lightdir
		ca[1], ca[2], ca[3] = a[1], a[2], a[3]
		cd[1], cd[2], cd[3] = d[1], d[2], d[3]
		cl_[1], cl_[2], cl_[3] = l[1], l[2], l[3]
		entrender.flags = bor(entrender.flags, RENDER_CUSTOMIZEDMODELLIGHT)
	end

	if renderflags ~= 0 then
		if band(renderflags, RF_VIEWMODEL) ~= 0 then
			entrender.flags = bor(entrender.flags, RENDER_VIEWMODEL, RENDER_NODEPTHTEST)
		end
		if band(renderflags, RF_EXTERNALMODEL) ~= 0 then
			entrender.flags = bor(entrender.flags, RENDER_EXTERIORMODEL)
		end
		if band(renderflags, RF_WORLDOBJECT) ~= 0 then
			entrender.flags = bor(entrender.flags, RENDER_WORLDOBJECT)
		end
		if band(renderflags, RF_DEPTHHACK) ~= 0 then
			entrender.flags = bor(entrender.flags, RENDER_NODEPTHTEST)
		end
		if band(renderflags, RF_ADDITIVE) ~= 0 then
			entrender.flags = bor(entrender.flags, RENDER_ADDITIVE)
		end
		if band(renderflags, RF_DYNAMICMODELLIGHT) ~= 0 then
			entrender.flags = bor(entrender.flags, RENDER_DYNAMICMODELLIGHT)
		end
	end

	c = toint(EF(prog, ed, "colormap"))
	if c <= 0 then
		hook("CL_SetEntityColormapColors", "cl_main.c", entrender, -1)
	elseif c <= cl.maxclients and cl.scores ~= nil then
		hook("CL_SetEntityColormapColors", "cl_main.c", entrender, cl.scores[c - 1].colors)
	else
		hook("CL_SetEntityColormapColors", "cl_main.c", entrender, c)
	end

	entrender.flags = band(entrender.flags, bit32.bnot(bor(RENDER_SHADOW, RENDER_LIGHT, RENDER_NOSELFSHADOW)))
	-- either fullbright or lit
	if cvarint("r_fullbright", 0) == 0 then
		if band(entrender.effects, EF_FULLBRIGHT) == 0 and band(renderflags, RF_FULLBRIGHT) == 0 then
			entrender.flags = bor(entrender.flags, RENDER_LIGHT)
		elseif cvarint("r_equalize_entities_fullbright", 0) ~= 0 then
			entrender.flags = bor(entrender.flags, RENDER_LIGHT, RENDER_EQUALIZE)
		end
	end
	-- hide player shadow during intermission or nehahra movie
	if
		band(entrender.effects, bor(EF_NOSHADOW, EF_ADDITIVE, EF_NODEPTHTEST)) == 0
		and entrender.alpha >= 1
		and band(renderflags, RF_NOSHADOW) == 0
		and band(entrender.flags, RENDER_VIEWMODEL) == 0
		and (
			band(entrender.flags, RENDER_EXTERIORMODEL) == 0
			or (cl.intermission == 0 and cls.protocol ~= PROTOCOL_NEHAHRAMOVIE and cvarint("cl_noplayershadow", 0) == 0)
		)
	then
		entrender.flags = bor(entrender.flags, RENDER_SHADOW)
	end
	if band(entrender.flags, RENDER_VIEWMODEL) ~= 0 then
		entrender.flags = bor(entrender.flags, RENDER_NOSELFSHADOW)
	end
	if band(entrender.effects, EF_NOSELFSHADOW) ~= 0 then
		entrender.flags = bor(entrender.flags, RENDER_NOSELFSHADOW)
	end
	if band(entrender.effects, EF_NODEPTHTEST) ~= 0 then
		entrender.flags = bor(entrender.flags, RENDER_NODEPTHTEST)
	end
	if band(entrender.effects, EF_ADDITIVE) ~= 0 then
		entrender.flags = bor(entrender.flags, RENDER_ADDITIVE)
	end
	if band(entrender.effects, EF_DOUBLESIDED) ~= 0 then
		entrender.flags = bor(entrender.flags, RENDER_DOUBLESIDED)
	end
	if band(entrender.effects, EF_DYNAMICMODELLIGHT) ~= 0 then
		entrender.flags = bor(entrender.flags, RENDER_DYNAMICMODELLIGHT)
	end

	-- make the other useful stuff
	for i, g in framegroupblend do
		local d = entrender.framegroupblend[i]
		d.frame, d.lerp, d.start = g.frame, g.lerp, g.start
	end
	hook("CL_UpdateRenderEntity", "cl_main.c, renderer", entrender)

	-- override animation data with full control
	for i, b in frameblend do
		local d = entrender.frameblend[i]
		d.subframe, d.lerp = b.subframe, b.lerp
	end
	if skeleton.relativetransforms then
		entrender.skeleton = skeleton
	else
		entrender.skeleton = nil
	end

	return true
end

-- 0 = keydown, key, character (EXT_CSQC)
-- 1 = keyup, key, character (EXT_CSQC)
-- 2 = mousemove relative, x, y (EXT_CSQC)
-- 3 = mousemove absolute, x, y (DP_CSQC)
-- port: csprogs.c CL_VM_InputEvent L438-461 @xonotic-v0.8.6
function csprogs.CL_VM_InputEvent(eventtype: number, x: number, y: number): boolean
	local prog = CLVM()
	local cl = client.cl
	local r

	if not cl.csqc_loaded then
		return false
	end

	-- CSQC_BEGIN
	if clientfunction(prog, "CSQC_InputEvent") == 0 then
		r = false
	else
		SET_GF(prog, "time", cl.time)
		SET_GI(prog, "self", s2c(cl.playerentity))
		SET_G_FLOAT(prog, OFS_PARM0, eventtype)
		SET_G_FLOAT(prog, OFS_PARM0 + 3, x) -- key or x
		SET_G_FLOAT(prog, OFS_PARM0 + 6, y) -- ascii or y
		ExecuteProgram(prog, clientfunction(prog, "CSQC_InputEvent"), "QC function CSQC_InputEvent is missing")
		r = G_FLOAT(prog, OFS_RETURN) ~= 0
	end
	-- CSQC_END
	return r
end

-- csqc_original_r_refdef_view / csqc_main_r_refdef_view (clvm_cmds.c globals: copies of r_refdef.view)
-- (a struct copy: nested tables such as the view matrix are copied, not shared)
local function deepcopy(x: any): any
	if typeof(x) ~= "table" then
		return x
	end
	local t = {}
	for k, v in x do
		t[k] = deepcopy(v)
	end
	return t
end
local function copyview(v: { [string]: any }): { [string]: any }
	return deepcopy(v)
end

-- port: csprogs.c CL_VM_UpdateView L465-501 @xonotic-v0.8.6
function csprogs.CL_VM_UpdateView(frametime: number): boolean
	local prog = CLVM()
	local cl = client.cl
	local r_refdef = csprogs.r_refdef
	local emptyvector = { 0, 0, 0 }
	--	vec3_t oldangles;
	if not cl.csqc_loaded then
		return false
	end
	hook("R_TimeReport", "gl_rmain.c", "pre-UpdateView")
	-- CSQC_BEGIN
	r_refdef.view.ismain = true
	csprogs.csqc_original_r_refdef_view = copyview(r_refdef.view)
	csprogs.csqc_main_r_refdef_view = copyview(r_refdef.view)
	--VectorCopy(cl.viewangles, oldangles);
	SET_GF(prog, "time", cl.time)
	SET_GI(prog, "self", s2c(cl.playerentity))
	CSQC_SetGlobals(frametime)
	-- clear renderable entity and light lists to prevent crashes if the
	-- CSQC_UpdateView function does not call R_ClearScene as it should
	r_refdef.scene.numentities = 0
	r_refdef.scene.numlights = 0
	-- pass in width and height as parameters (EXT_CSQC_1)
	SET_G_FLOAT(prog, OFS_PARM0, csprogs.vid.width)
	SET_G_FLOAT(prog, OFS_PARM0 + 3, csprogs.vid.height)
	ExecuteProgram(prog, clientfunction(prog, "CSQC_UpdateView"), "QC function CSQC_UpdateView is missing")
	--VectorCopy(oldangles, cl.viewangles);
	-- Dresk : Reset Dmg Globals Here
	csprogs.CL_VM_UpdateDmgGlobals(0, 0, emptyvector)
	-- r_refdef.view = csqc_main_r_refdef_view (a struct copy into the live view, which keeps its identity)
	local live, saved = r_refdef.view, copyview(csprogs.csqc_main_r_refdef_view)
	table.clear(live)
	for k, v in saved do
		live[k] = v
	end
	hook("R_RenderView_UpdateViewVectors", "gl_rmain.c") -- we have to do this, as we undid the scene render doing this for us
	-- CSQC_END

	hook("R_TimeReport", "gl_rmain.c", "UpdateView")
	return true
end

-- port: csprogs.c CL_VM_ConsoleCommand L503-523 @xonotic-v0.8.6
function csprogs.CL_VM_ConsoleCommand(text: string): boolean
	local prog = CLVM()
	local cl = client.cl
	local restorevm_tempstringsbuf_cursize
	local r = false
	if not cl.csqc_loaded then
		return false
	end
	-- CSQC_BEGIN
	if clientfunction(prog, "CSQC_ConsoleCommand") ~= 0 then
		SET_GF(prog, "time", cl.time)
		SET_GI(prog, "self", s2c(cl.playerentity))
		restorevm_tempstringsbuf_cursize = prog.tempstringsbuf.cursize
		SET_G_INT(prog, OFS_PARM0, prvm_edict.PRVM_SetTempString(prog, text))
		ExecuteProgram(prog, clientfunction(prog, "CSQC_ConsoleCommand"), "QC function CSQC_ConsoleCommand is missing")
		prog.tempstringsbuf.cursize = restorevm_tempstringsbuf_cursize
		r = G_FLOAT(prog, OFS_RETURN) ~= 0
	end
	-- CSQC_END
	return r
end

-- port: csprogs.c CL_VM_Parse_TempEntity L525-548 @xonotic-v0.8.6
function csprogs.CL_VM_Parse_TempEntity(): boolean
	local prog = CLVM()
	local cl = client.cl
	local m = netconn.cl_message
	local t
	local r = false
	if not cl.csqc_loaded then
		return false
	end
	-- CSQC_BEGIN
	if clientfunction(prog, "CSQC_Parse_TempEntity") ~= 0 then
		t = m.readcount
		SET_GF(prog, "time", cl.time)
		SET_GI(prog, "self", s2c(cl.playerentity))
		ExecuteProgram(
			prog,
			clientfunction(prog, "CSQC_Parse_TempEntity"),
			"QC function CSQC_Parse_TempEntity is missing"
		)
		r = G_FLOAT(prog, OFS_RETURN) ~= 0
		if not r then
			m.readcount = t
			m.badread = false
		end
	end
	-- CSQC_END
	return r
end

-- port: csprogs.c CL_VM_Parse_StuffCmd L550-629 @xonotic-v0.8.6
function csprogs.CL_VM_Parse_StuffCmd(msg: string)
	local prog = CLVM()
	local cls, cl = client.cls, client.cl
	local restorevm_tempstringsbuf_cursize
	if string.sub(msg, 1, 4) == "csqc" then
		-- if this is setting a csqc variable, deprotect csqc_progcrc
		-- temporarily so that it can be set by the cvar command,
		-- and then reprotect it afterwards
		local csqc_progcrc, csqc_progsize = CV("csqc_progcrc"), CV("csqc_progsize")
		local crcflags = csqc_progcrc.flags
		local sizeflags = csqc_progcrc.flags -- engine quirk kept: csqc_progcrc's flags, not csqc_progsize's
		csqc_progcrc.flags = band(csqc_progcrc.flags, bit32.bnot(cvar.CVAR_READONLY))
		csqc_progsize.flags = band(csqc_progsize.flags, bit32.bnot(cvar.CVAR_READONLY))
		cmd.Cmd_ExecuteString(msg, cmd.src_command, true)
		csqc_progcrc.flags = crcflags
		csqc_progsize.flags = sizeflags
		return
	end

	if cls.demoplayback then
		if string.sub(msg, 1, 55) == "curl --clear_autodownload\ncurl --pak --forthismap --as " then
			-- special handling for map download commands
			-- run these commands IMMEDIATELY, instead of waiting for a client frame
			-- that way, there is no black screen when playing back demos
			-- I know this is a really ugly hack, but I can't think of any better way
			-- FIXME find the actual CAUSE of this, and make demo playback WAIT
			-- until all maps are loaded, then remove this hack

			local p = 1 -- (1-based position in msg)
			local l
			while true do
				local q = string.find(msg, "\n", p, true)
				if q then
					l = q - p
				else
					l = #msg - p + 1
				end
				if l > MAX_INPUTLINE - 1 then
					l = MAX_INPUTLINE - 1
				end
				local buf = string.sub(msg, p, p + l - 1) -- strlcpy needs a + 1 as it includes the newline!

				cmd.Cmd_ExecuteString(buf, cmd.src_command, true)

				p += l
				if string.sub(msg, p, p) == "\n" then
					p += 1 -- skip the newline and continue
				else
					break -- end of string or overflow
				end
			end
			cmd.Cmd_ExecuteString("curl --clear_autodownload", cmd.src_command, true) -- don't inhibit CSQC loading
			return
		end
	end

	if not cl.csqc_loaded then
		cmd.Cbuf_AddText(msg)
		return
	end
	-- CSQC_BEGIN
	if clientfunction(prog, "CSQC_Parse_StuffCmd") ~= 0 then
		SET_GF(prog, "time", cl.time)
		SET_GI(prog, "self", s2c(cl.playerentity))
		restorevm_tempstringsbuf_cursize = prog.tempstringsbuf.cursize
		SET_G_INT(prog, OFS_PARM0, prvm_edict.PRVM_SetTempString(prog, msg))
		ExecuteProgram(prog, clientfunction(prog, "CSQC_Parse_StuffCmd"), "QC function CSQC_Parse_StuffCmd is missing")
		prog.tempstringsbuf.cursize = restorevm_tempstringsbuf_cursize
	else
		cmd.Cbuf_AddText(msg)
	end
	-- CSQC_END
end

-- port: csprogs.c CL_VM_Parse_Print L631-641 @xonotic-v0.8.6
local function CL_VM_Parse_Print(msg: string)
	local prog = CLVM()
	local cl = client.cl
	local restorevm_tempstringsbuf_cursize
	SET_GF(prog, "time", cl.time)
	SET_GI(prog, "self", s2c(cl.playerentity))
	restorevm_tempstringsbuf_cursize = prog.tempstringsbuf.cursize
	SET_G_INT(prog, OFS_PARM0, prvm_edict.PRVM_SetTempString(prog, msg))
	ExecuteProgram(prog, clientfunction(prog, "CSQC_Parse_Print"), "QC function CSQC_Parse_Print is missing")
	prog.tempstringsbuf.cursize = restorevm_tempstringsbuf_cursize
end

-- strlcat(dst, src, size)
local function strlcat(dst: string, src: string, size: number): string
	return string.sub(dst .. src, 1, size - 1)
end

-- port: csprogs.c CSQC_AddPrintText L643-675 @xonotic-v0.8.6
function csprogs.CSQC_AddPrintText(msg: string)
	local prog = CLVM()
	local cl = client.cl
	local i
	if not cl.csqc_loaded then
		Con_Print(msg)
		return
	end
	-- CSQC_BEGIN
	if clientfunction(prog, "CSQC_Parse_Print") ~= 0 then
		-- FIXME: is this bugged?
		i = #msg - 1 -- (size_t: SIZE_MAX for an empty msg)
		-- (msg[SIZE_MAX] of an empty msg reads the byte before the string: taken as not a newline)
		local last = if i >= 0 then string.byte(msg, i + 1) else nil
		if last ~= 10 and last ~= 13 then
			-- strlen(cl.csqc_printtextbuf) + i in size_t: wraps for i == SIZE_MAX
			local sum = #cl.csqc_printtextbuf + i
			local over = if i < 0 then (#cl.csqc_printtextbuf == 0 or sum >= MAX_INPUTLINE) else sum >= MAX_INPUTLINE
			if over then
				CL_VM_Parse_Print(cl.csqc_printtextbuf)
				cl.csqc_printtextbuf = ""
			else
				cl.csqc_printtextbuf = strlcat(cl.csqc_printtextbuf, msg, MAX_INPUTLINE)
			end
			return
		end
		cl.csqc_printtextbuf = strlcat(cl.csqc_printtextbuf, msg, MAX_INPUTLINE)
		CL_VM_Parse_Print(cl.csqc_printtextbuf)
		cl.csqc_printtextbuf = ""
	else
		Con_Print(msg)
	end
	-- CSQC_END
end

-- port: csprogs.c CL_VM_Parse_CenterPrint L677-699 @xonotic-v0.8.6
function csprogs.CL_VM_Parse_CenterPrint(msg: string)
	local prog = CLVM()
	local cl = client.cl
	local restorevm_tempstringsbuf_cursize
	if not cl.csqc_loaded then
		hook("SCR_CenterPrint", "cl_screen.c", msg)
		return
	end
	-- CSQC_BEGIN
	if clientfunction(prog, "CSQC_Parse_CenterPrint") ~= 0 then
		SET_GF(prog, "time", cl.time)
		SET_GI(prog, "self", s2c(cl.playerentity))
		restorevm_tempstringsbuf_cursize = prog.tempstringsbuf.cursize
		SET_G_INT(prog, OFS_PARM0, prvm_edict.PRVM_SetTempString(prog, msg))
		ExecuteProgram(
			prog,
			clientfunction(prog, "CSQC_Parse_CenterPrint"),
			"QC function CSQC_Parse_CenterPrint is missing"
		)
		prog.tempstringsbuf.cursize = restorevm_tempstringsbuf_cursize
	else
		hook("SCR_CenterPrint", "cl_screen.c", msg)
	end
	-- CSQC_END
end

-- port: csprogs.c CL_VM_UpdateIntermissionState L701-710 @xonotic-v0.8.6
function csprogs.CL_VM_UpdateIntermissionState(intermission: number)
	local prog = CLVM()
	if client.cl.csqc_loaded then
		-- CSQC_BEGIN
		SET_GF(prog, "intermission", intermission)
		-- CSQC_END
	end
end
-- port: csprogs.c CL_VM_UpdateShowingScoresState L711-720 @xonotic-v0.8.6
function csprogs.CL_VM_UpdateShowingScoresState(showingscores: number)
	local prog = CLVM()
	if client.cl.csqc_loaded then
		-- CSQC_BEGIN
		SET_GF(prog, "sb_showscores", showingscores)
		-- CSQC_END
	end
end
-- port: csprogs.c CL_VM_Event_Sound L721-747 @xonotic-v0.8.6
function csprogs.CL_VM_Event_Sound(
	sound_num: number,
	fvolume: number,
	channel: number,
	attenuation: number,
	ent: number,
	pos: { number },
	flags: number,
	speed: number
): boolean
	local prog = CLVM()
	local cl = client.cl
	local r = false
	if cl.csqc_loaded then
		-- CSQC_BEGIN
		if clientfunction(prog, "CSQC_Event_Sound") ~= 0 then
			SET_GF(prog, "time", cl.time)
			SET_GI(prog, "self", s2c(cl.playerentity))
			SET_G_FLOAT(prog, OFS_PARM0, ent)
			SET_G_FLOAT(prog, OFS_PARM0 + 3, channel) -- CHAN_ENGINE2USER(channel) is (c) (sound.h L94)
			SET_G_INT(prog, OFS_PARM0 + 6, prvm_edict.PRVM_SetTempString(prog, cl.sound_name[sound_num] or ""))
			SET_G_FLOAT(prog, OFS_PARM0 + 9, fvolume)
			SET_G_FLOAT(prog, OFS_PARM0 + 12, attenuation)
			SET_G_VECTOR(prog, OFS_PARM0 + 15, pos)
			SET_G_FLOAT(prog, OFS_PARM0 + 18, R(speed * 100.0))
			SET_G_FLOAT(prog, OFS_PARM0 + 21, flags) -- flags
			ExecuteProgram(prog, clientfunction(prog, "CSQC_Event_Sound"), "QC function CSQC_Event_Sound is missing")
			r = G_FLOAT(prog, OFS_RETURN) ~= 0
		end
		-- CSQC_END
	end

	return r
end
-- port: csprogs.c CL_VM_UpdateCoopDeathmatchGlobals L748-780 @xonotic-v0.8.6
local function CL_VM_UpdateCoopDeathmatchGlobals(gametype: number)
	local prog = CLVM()
	-- Avoid global names for clean(er) coding
	local localcoop
	local localdeathmatch

	if client.cl.csqc_loaded then
		if gametype == GAME_COOP then
			localcoop = 1
			localdeathmatch = 0
		elseif gametype == GAME_DEATHMATCH then
			localcoop = 0
			localdeathmatch = 1
		else
			-- How did the ServerInfo send an unknown gametype?
			-- Better just assign the globals as 0...
			localcoop = 0
			localdeathmatch = 0
		end
		-- CSQC_BEGIN
		SET_GF(prog, "coop", localcoop)
		SET_GF(prog, "deathmatch", localdeathmatch)
		-- CSQC_END
	end
end
-- (csprogs.c L781-800: CL_VM_Event is #if 0)

-- port: csprogs.c CSQC_ReadEntities L802-870 @xonotic-v0.8.6
function csprogs.CSQC_ReadEntities()
	local prog = CLVM()
	local cl = client.cl
	local m = netconn.cl_message
	local entnum, oldself, realentnum
	if not cl.csqc_loaded then
		Host_Error("CSQC_ReadEntities: CSQC is not loaded")
		return
	end

	local map = cl.csqc_server2csqcentitynumber
	local counts = csprogs.counts
	-- CSQC_BEGIN
	SET_GF(prog, "time", cl.time)
	oldself = band(GI(prog, "self"), 0xFFFF) -- (unsigned short)
	while true do
		entnum = band(common.MSG_ReadShort(m), 0xFFFF)
		if entnum == 0 or m.badread then
			break
		end
		realentnum = band(entnum, 0x7FFF)
		SET_GI(prog, "self", map[realentnum] or 0)
		if band(entnum, 0x8000) ~= 0 then
			-- selene: allow(empty_if)
			if GI(prog, "self") ~= 0 then
				ExecuteProgram(prog, clientfunction(prog, "CSQC_Ent_Remove"), "QC function CSQC_Ent_Remove is missing")
				counts.removed += 1
				map[realentnum] = 0
			else
				-- LordHavoc: removing an entity that is already gone on
				-- the csqc side is possible for legitimate reasons (such
				-- as a repeat of the remove message), so no warning is
				-- needed
				--Con_Printf("Bad csqc_server2csqcentitynumber map\n");	//[515]: never happens ?
			end
		else
			if GI(prog, "self") == 0 then
				if clientfunction(prog, "CSQC_Ent_Spawn") == 0 then
					local ed = prvm_edict.PRVM_ED_Alloc(prog)
					SET_EF(prog, ed, "entnum", realentnum)
					map[realentnum] = band(ed, 0xFFFF)
					SET_GI(prog, "self", map[realentnum])
				else
					-- entity( float entnum ) CSQC_Ent_Spawn;
					-- the qc function should set entnum, too (this way it also can return world [2/1/2008 Andreas]
					SET_G_FLOAT(prog, OFS_PARM0, realentnum)
					-- make sure no one gets wrong ideas
					SET_GI(prog, "self", 0)
					ExecuteProgram(
						prog,
						clientfunction(prog, "CSQC_Ent_Spawn"),
						"QC function CSQC_Ent_Spawn is missing"
					)
					local n = G_INT(prog, OFS_RETURN)
					-- PRVM_EDICT(n): (unsigned)n < max_edicts, else PRVM_EDICT_NUM_ERROR
					local un = if n < 0 then n + 4294967296 else n
					if un >= prog.max_edicts then
						prog.error_cmd(
							libc.snprintf(
								1024,
								"PRVM_EDICT_NUM: %s: bad number %i (called at %s:%i)",
								prog.name,
								n,
								"csprogs.c",
								857
							)
						)
						un = 0
					end
					map[realentnum] = band(un, 0xFFFF)
					SET_GI(prog, "self", map[realentnum])
				end
				counts.spawned += 1
				SET_G_FLOAT(prog, OFS_PARM0, 1)
				ExecuteProgram(prog, clientfunction(prog, "CSQC_Ent_Update"), "QC function CSQC_Ent_Update is missing")
				counts.updated += 1
			else
				SET_G_FLOAT(prog, OFS_PARM0, 0)
				ExecuteProgram(prog, clientfunction(prog, "CSQC_Ent_Update"), "QC function CSQC_Ent_Update is missing")
				counts.updated += 1
			end
		end
	end
	SET_GI(prog, "self", oldself)
	-- CSQC_END
end

-- port: csprogs.c CLVM_begin_increase_edicts L872-876 @xonotic-v0.8.6
local function CLVM_begin_increase_edicts(_prog: any)
	-- links don't survive the transition, so unlink everything
	world.World_UnlinkAll(client.cl.world)
end

-- port: csprogs.c CLVM_end_increase_edicts L878-887 @xonotic-v0.8.6
local function CLVM_end_increase_edicts(prog: any)
	-- link every entity except world
	-- engine quirk kept: C starts ent at prog->edicts (edict 0) while i starts at 1, so ent is edict i - 1:
	-- edicts 0 .. num_edicts - 2 are relinked (CL_LinkEdict skips the world), the last one is not
	for i = 1, prog.num_edicts - 1 do
		local ent = i - 1
		if not prog.ed_free[ent] then
			local absmin, absmax = EV(prog, ent, "absmin"), EV(prog, ent, "absmax")
			if not (absmin[1] == absmax[1] and absmin[2] == absmax[2] and absmin[3] == absmax[3]) then
				cl_collision.CL_LinkEdict(ent)
			end
		end
	end
end

-- port: csprogs.c CLVM_init_edict L889-898 @xonotic-v0.8.6
local function CLVM_init_edict(prog: any, e: number)
	local cl = client.cl
	local edictnum = e
	local entrender
	lazy("cl_main").CL_ExpandCSQCRenderEntities(edictnum)
	entrender = cl.csqcrenderentities[edictnum]
	prog.ed_move = prog.ed_move or {}
	prog.ed_move[e] = false -- don't move on first frame
	memset_render(entrender)
	entrender.shadertime = cl.time
end

-- port: csprogs.c CLVM_free_edict L900-910 @xonotic-v0.8.6
local function CLVM_free_edict(prog: any, ed: number)
	local cl = client.cl
	local entrender = cl.csqcrenderentities and cl.csqcrenderentities[ed]
	if entrender then
		if entrender.decalsystem and entrender.decalsystem.numdecals and entrender.decalsystem.numdecals > 0 then
			hook("R_DecalSystem_Reset", "gl_rmain.c", entrender.decalsystem)
		end
		memset_render(entrender)
	end
	world.World_UnlinkEdict(prog, ed)
	buffer.fill(prog.edictsfields, ed * prog.entityfields * 4, 0, prog.entityfields * 4)
	prvm_cmds.VM_RemoveEdictSkeleton(prog, ed)
	if csprogs.hooks.World_Physics_RemoveFromEntity then
		csprogs.hooks.World_Physics_RemoveFromEntity(cl.world, ed)
		csprogs.hooks.World_Physics_RemoveJointFromEntity(cl.world, ed)
	else
		notPorted(
			"World_Physics_RemoveFromEntity / World_Physics_RemoveJointFromEntity (world.c, ODE) in CLVM_free_edict"
		)
	end
end

-- port: csprogs.c CLVM_count_edicts L912-934 @xonotic-v0.8.6
local function CLVM_count_edicts(prog: any)
	local active, models, solid = 0, 0, 0

	for i = 0, prog.num_edicts - 1 do
		local ent = i
		if prog.ed_free[ent] then
			continue
		end
		active += 1
		if EF(prog, ent, "solid") ~= 0 then
			solid += 1
		end
		if EI(prog, ent, "model") ~= 0 then
			models += 1
		end
	end

	Con_Printf("num_edicts:%3i\n", prog.num_edicts)
	Con_Printf("active    :%3i\n", active)
	Con_Printf("view      :%3i\n", models)
	Con_Printf("touch     :%3i\n", solid)
end

-- port: csprogs.c CLVM_load_edict L936-939 @xonotic-v0.8.6
local function CLVM_load_edict(_prog: any, _ent: number): boolean
	return true
end

-- returns true if the packet is valid, false if end of file is reached
-- used for dumping the CSQC download into demo files
-- port: csprogs.c MakeDownloadPacket L943-980 @xonotic-v0.8.6 (data: the file as a string)
function csprogs.MakeDownloadPacket(
	filename: string,
	data: string,
	len: number,
	crc: number,
	cnt: number,
	buf: any,
	protocol: number
): boolean
	local packetsize = buf.maxsize - 7 -- byte short long
	local npackets = libc.toint((len + packetsize - 1) / packetsize)

	if protocol == PROTOCOL_QUAKEWORLD then
		return false -- CSQC can't run in QW anyway
	end

	common.SZ_Clear(buf)
	if cnt == 0 then
		common.MSG_WriteByte(buf, svc_stufftext)
		common.MSG_WriteString(buf, libc.snprintf(1024, "\ncl_downloadbegin %d %s\n", len, filename)) -- (%lu)
		return true
	elseif cnt >= 1 and cnt <= npackets then
		local thispacketoffset = (cnt - 1) * packetsize
		local thispacketsize = len - thispacketoffset
		if thispacketsize > packetsize then
			thispacketsize = packetsize
		end

		common.MSG_WriteByte(buf, svc_downloaddata)
		common.MSG_WriteLong(buf, thispacketoffset)
		common.MSG_WriteShort(buf, thispacketsize)
		common.SZ_Write(buf, string.sub(data, thispacketoffset + 1, thispacketoffset + thispacketsize))

		return true
	elseif cnt == npackets + 1 then
		common.MSG_WriteByte(buf, svc_stufftext)
		common.MSG_WriteString(buf, libc.snprintf(1024, "\ncl_downloadfinished %d %d\n", len, crc)) -- (%lu %d)
		return true
	end
	return false
end

-- the client builtin table (prog->builtins = vm_cl_builtins; see the header)
local function CLVM_builtins(prog: any, onStub: ((number, string, any) -> ())?)
	local m = CLVMCMDS()
	local impl: { [number]: any } = (m and m.builtins) or {}
	local implstubs: { [number]: boolean } = (m and m.stubs) or {} -- (clvm_cmds.luau's own NOT YET PORTED stubs)
	local generic: { [string]: any } = (prvm_cmds :: any).BUILTINS or {}
	local names = builtin_names.cl
	local stubwarned: { [number]: boolean } = {}
	prog.numbuiltins = (m and m.numbuiltins) or #names -- vm_cl_numbuiltins
	prog.builtins = {}
	prog.builtinstubs = {} -- (port instrumentation: the numbers that got a stub)
	for i, cname in names do
		local n = i - 1
		if cname then
			local f = if implstubs[n] then nil else impl[n]
			if f == nil and string.sub(cname :: string, 1, 6) ~= "VM_CL_" then
				f = generic[cname :: string]
			end
			if f then
				prog.builtins[n] = f
			else
				prog.builtinstubs[n] = true
				prog.builtins[n] = function(p: any)
					if onStub then
						onStub(n, cname :: string, p)
					end
					if not stubwarned[n] then
						stubwarned[n] = true
						print(string.format("NOT YET PORTED: client builtin #%d %s", n, cname :: string))
					end
					buffer.writei32(p.globals, 4, 0)
					buffer.writei32(p.globals, 8, 0)
					buffer.writei32(p.globals, 12, 0)
				end
			end
		end
	end
end

-- prog->init_cmd / reset_cmd (clvm_cmds.c CLVM_init_cmd / CLVM_reset_cmd)
local function CLVM_init_cmd(prog: any)
	local f = clvmfn("CLVM_init_cmd")
	if f then
		f(prog)
	else
		notPorted("CLVM_init_cmd (clvm_cmds.c)")
	end
end
local function CLVM_reset_cmd(prog: any)
	local f = clvmfn("CLVM_reset_cmd")
	if f then
		f(prog)
	else
		notPorted("CLVM_reset_cmd (clvm_cmds.c)")
	end
end

-- port: prvm_edict.c PRVM_Prog_Reset L1839-1853 @xonotic-v0.8.6 (the memset is CLVM_prog = nil)
local function PRVM_Prog_Reset(prog: any)
	if prog and prog.loaded then
		if cvarint("prvm_leaktest", 0) ~= 0 then
			notPorted("PRVM_LeakTest (prvm_edict.c)")
		end
		prog.reset_cmd(prog)
		-- Mem_FreePool(&prog->progs_mempool); (no pools) / PRVM_PO_Destroy (no .po)
	end
	cvar.prvm_prog_list[prog and prog.progindex or 1] = nil
	local cl = client.cl
	if cl.world and cl.world.prog == prog then
		cl.world.prog = nil
	end
end

-- port: csprogs.c CL_VM_Init L983-1159 @xonotic-v0.8.6
function csprogs.CL_VM_Init()
	local prog = CLVM()
	local cls, cl = client.cls, client.cl
	local sv = server.sv :: any
	local csprogsfn: string? = nil
	local csprogsdata: string? = nil
	local csprogsdatasize = 0
	local csprogsdatacrc, requiredcrc
	local requiredsize
	local csqc_progcrc, csqc_progsize, csqc_progname = CV("csqc_progcrc"), CV("csqc_progsize"), CV("csqc_progname")

	-- reset csqc_progcrc after reading it, so that changing servers doesn't
	-- expect csqc on the next server
	requiredcrc = csqc_progcrc.integer
	requiredsize = csqc_progsize.integer
	cvar.Cvar_SetValueQuick(csqc_progcrc, -1)
	cvar.Cvar_SetValueQuick(csqc_progsize, -1)

	-- if the server is not requesting a csprogs, then we're done here
	if requiredcrc < 0 then
		return
	end

	-- see if the requested csprogs.dat file matches the requested crc
	if not cls.demoplayback or cvarint("csqc_usedemoprogs", 1) ~= 0 then
		csprogsfn = libc.snprintf(1024, "dlcache/%s.%i.%i", csqc_progname.string.str, requiredsize, requiredcrc)
		if
			cls.caughtcsprogsdata
			and cls.caughtcsprogsdatasize == requiredsize
			and common.CRC_Block(string.sub(cls.caughtcsprogsdata, 1, cls.caughtcsprogsdatasize)) == requiredcrc
		then
			Con_DPrintf('Using buffered "%s"\n', csprogsfn)
			csprogsdata = cls.caughtcsprogsdata
			csprogsdatasize = cls.caughtcsprogsdatasize
			cls.caughtcsprogsdata = nil
			cls.caughtcsprogsdatasize = 0
		else
			Con_DPrintf(
				'Not using buffered "%s" (buffered: %s, %d)\n',
				csprogsfn,
				if cls.caughtcsprogsdata then "(buffer)" else "(nil)",
				toint(cls.caughtcsprogsdatasize)
			)
			csprogsdata = fs.FS_LoadFile(csprogsfn :: string, true)
			csprogsdatasize = if csprogsdata then #csprogsdata else 0
		end
	end
	if not csprogsdata then
		csprogsfn = csqc_progname.string.str
		csprogsdata = fs.FS_LoadFile(csprogsfn :: string, true)
		csprogsdatasize = if csprogsdata then #csprogsdata else 0
	end
	if csprogsdata then
		csprogsdatacrc = common.CRC_Block(csprogsdata)
		if csprogsdatacrc ~= requiredcrc or csprogsdatasize ~= requiredsize then
			if cls.demoplayback then
				Con_Printf(
					"^1Warning: Your %s is not the same version as the demo was recorded with (CRC/size are %i/%i but should be %i/%i)\n",
					csqc_progname.string.str,
					csprogsdatacrc,
					csprogsdatasize,
					requiredcrc,
					requiredsize
				)
				-- Mem_Free(csprogsdata);
				-- return;
				-- We WANT to continue here, and play the demo with different csprogs!
				-- After all, this is just a warning. Sure things may go wrong from here.
			else
				-- Mem_Free(csprogsdata);
				Con_Printf(
					"^1Your %s is not the same version as the server (CRC is %i/%i but should be %i/%i)\n",
					csqc_progname.string.str,
					csprogsdatacrc,
					csprogsdatasize,
					requiredcrc,
					requiredsize
				)
				lazy("cl_main").CL_Disconnect()
				return
			end
		end
	else
		if requiredcrc >= 0 then
			if cls.demoplayback then
				Con_Printf('CL_VM_Init: demo requires CSQC, but "%s" wasn\'t found\n', csqc_progname.string.str)
			else
				Con_Printf('CL_VM_Init: server requires CSQC, but "%s" wasn\'t found\n', csqc_progname.string.str)
			end
			lazy("cl_main").CL_Disconnect()
		end
		return
	end

	-- PRVM_Prog_Init(prog): PRVM_Prog_Reset, then the zeroed prvm_prog_t
	PRVM_Prog_Reset(prog)
	prog = prvm_edict.NewProg("client")

	-- allocate the mempools
	-- prog->progs_mempool = Mem_AllocPool(csqc_progname.string, 0, NULL); (no pools)
	prog.edictprivate_size = 0 -- no private struct used
	prog.name = "client"
	prog.num_edicts = 1
	prog.max_edicts = 512
	prog.limit_edicts = CL_MAX_EDICTS
	prog.reserved_edicts = 0
	-- prog->edictprivate_size = sizeof(edict_engineprivate_t); (the ed_* tables)
	-- TODO: add a shared extension string #define and add real support for csqc extension strings [12/5/2007 Black]
	prog.extensionstring = extensions.sv
	local opts = csprogs.vm_setup_opts
	CLVM_builtins(prog, opts and opts.onStub)

	-- all callbacks must be defined (pointers are not checked before calling)
	prog.begin_increase_edicts = CLVM_begin_increase_edicts
	prog.end_increase_edicts = CLVM_end_increase_edicts
	prog.init_edict = CLVM_init_edict
	prog.free_edict = CLVM_free_edict
	prog.count_edicts = CLVM_count_edicts
	prog.load_edict = CLVM_load_edict
	prog.init_cmd = CLVM_init_cmd
	prog.reset_cmd = CLVM_reset_cmd
	prog.error_cmd = function(msg: string)
		Host_Error("%s", msg)
	end
	-- prog->ExecuteProgram = CLVM_ExecuteProgram: prvm_edict.ExecuteProgram (compiled code or the interpreter)

	prvm_edict.PRVM_Prog_Load(
		prog,
		csprogsfn :: string,
		buffer.fromstring(csprogsdata :: string),
		csprogs.cl_reqfields,
		csprogs.cl_reqglobals,
		cl_required_func
	)
	-- (C runs prog->init_cmd inside PRVM_Prog_Load, after PRVM_FindOffsets and before PRVM_MEM_Alloc; the
	-- port's PRVM_Prog_Load ends with PRVM_MEM_Alloc and does not call it)
	CLVM_init_cmd(prog)
	-- the compiled QuakeC (port support, see the header)
	if opts and opts.install then
		opts.install(prog)
	end
	-- (World_SetSize(&cl.world, ..., CLVM_prog) stored the address of this prog; CL_SetupWorldModel ran before
	-- it existed here)
	if cl.world then
		cl.world.prog = prog
	end

	if not prog.loaded then
		if not sv.active then
			lazy("cl_main").CL_Disconnect()
		end
		-- Mem_Free(csprogsdata);
		Host_Error("CSQC %s ^2failed to load\n", csprogsfn :: string)
		return
	end

	Con_DPrintf("CSQC %s ^5loaded (crc=%i, size=%i)\n", csprogsfn :: string, csprogsdatacrc, csprogsdatasize)

	if cls.demorecording then
		if cls.demo_lastcsprogssize ~= csprogsdatasize or cls.demo_lastcsprogscrc ~= csprogsdatacrc then
			local i
			local sb = common.SZ_New(NET_MAXMESSAGE)

			i = 0

			hook("CL_CutDemo", "cl_demo.c")
			while
				csprogs.MakeDownloadPacket(
					csqc_progname.string.str,
					csprogsdata :: string,
					csprogsdatasize,
					csprogsdatacrc,
					i,
					sb,
					cls.protocol
				)
			do
				i += 1
				hook("CL_WriteDemoMessage", "cl_demo.c", sb)
			end
			hook("CL_PasteDemo", "cl_demo.c")

			cls.demo_lastcsprogssize = csprogsdatasize
			cls.demo_lastcsprogscrc = csprogsdatacrc
		end
	end
	-- Mem_Free(csprogsdata);

	-- check if OP_STATE animation is possible in this dat file
	if
		FieldOfs(prog, "nextthink") >= 0
		and FieldOfs(prog, "frame") >= 0
		and FieldOfs(prog, "think") >= 0
		and GlobalOfs(prog, "self") >= 0
	then
		prog.flag = bor(prog.flag, PRVM_OP_STATE)
	end

	-- set time
	SET_GF(prog, "time", cl.time)
	SET_GI(prog, "self", 0)

	SET_GI(prog, "mapname", prvm_edict.PRVM_SetEngineString(prog, cl_worldname_ref))
	SET_GF(prog, "player_localnum", cl.realplayerentity - 1)
	SET_GF(prog, "player_localentnum", cl.viewentity)

	-- set map description (use world entity 0)
	SET_EI(prog, 0, "message", prvm_edict.PRVM_SetEngineString(prog, cl_worldmessage_ref))
	local wmins = if cl.world then cl.world.mins else { 0, 0, 0 }
	local wmaxs = if cl.world then cl.world.maxs else { 0, 0, 0 }
	SET_EV(prog, 0, "mins", wmins)
	SET_EV(prog, 0, "maxs", wmaxs)
	SET_EV(prog, 0, "absmin", wmins)
	SET_EV(prog, 0, "absmax", wmaxs)

	-- call the prog init
	ExecuteProgram(prog, clientfunction(prog, "CSQC_Init"), "QC function CSQC_Init is missing")

	-- Once CSQC_Init was called, we consider csqc code fully initialized.
	prog.inittime = lazy("host").realtime

	cl.csqc_loaded = true

	cl.csqc_vidvars.drawcrosshair = false
	cl.csqc_vidvars.drawenginesbar = false

	-- Update Coop and Deathmatch Globals (at this point the client knows them from ServerInfo)
	CL_VM_UpdateCoopDeathmatchGlobals(cl.gametype)
end

-- port: csprogs.c CL_VM_ShutDown L1161-1181 @xonotic-v0.8.6
function csprogs.CL_VM_ShutDown()
	local prog = CLVM()
	local cl = client.cl
	local clear = (cmd :: any).Cmd_ClearCsqcFuncs
	if clear then
		clear()
	else
		notPorted("Cmd_ClearCsqcFuncs (cmd.c) in CL_VM_ShutDown")
	end
	--Cvar_SetValueQuick(&csqc_progcrc, -1);
	--Cvar_SetValueQuick(&csqc_progsize, -1);
	if not cl.csqc_loaded then
		return
	end
	-- CSQC_BEGIN
	if prog and prog.loaded then
		SET_GF(prog, "time", cl.time)
		SET_GI(prog, "self", 0)
		if clientfunction(prog, "CSQC_Shutdown") ~= 0 then
			ExecuteProgram(prog, clientfunction(prog, "CSQC_Shutdown"), "QC function CSQC_Shutdown is missing")
		end
	end
	PRVM_Prog_Reset(prog)
	-- CSQC_END
	Con_DPrint("CSQC ^1unloaded\n")
	cl.csqc_loaded = false
end

-- port: csprogs.c CL_VM_GetEntitySoundOrigin L1183-1209 @xonotic-v0.8.6
function csprogs.CL_VM_GetEntitySoundOrigin(entnum: number, out: { number }): boolean
	local prog = CLVM()
	local ed
	local mod
	local matrix = matrixlib.new()
	local r = false

	-- CSQC_BEGIN;

	ed = entnum - MAX_EDICTS
	-- PRVM_EDICT_NUM(n): (unsigned)n < max_edicts, else PRVM_EDICT_NUM_ERROR
	local un = if ed < 0 then ed + 4294967296 else ed
	if un >= prog.max_edicts then
		prog.error_cmd(
			libc.snprintf(1024, "PRVM_EDICT_NUM: %s: bad number %i (called at %s:%i)", prog.name, ed, "csprogs.c", 1193)
		)
		ed = 0
	end

	if not prog.ed_free[ed] then
		mod = CL_GetModelFromEdict(ed)
		local origin = EV(prog, ed, "origin")
		out[1], out[2], out[3] = origin[1], origin[2], origin[3]
		local gettag = clvmfn("CL_GetTagMatrix")
		if gettag then
			if gettag(prog, matrix, ed, 0, nil) == 0 then
				Matrix4x4_OriginFromMatrix(matrix, out)
			end
		else
			notPorted("CL_GetTagMatrix (clvm_cmds.c) in CL_VM_GetEntitySoundOrigin")
		end
		if mod and mod.soundfromcenter then
			for k = 1, 3 do
				out[k] = R(R(R(1.0 * out[k]) + R(0.5 * mod.normalmins[k])) + R(0.5 * mod.normalmaxs[k]))
			end
		end
		r = true
	end

	-- CSQC_END;

	return r
end

-- port: csprogs.c CL_VM_TransformView L1211-1253 @xonotic-v0.8.6
-- (viewmatrix: matrix4x4_t, clipplane: mplane_t { normal, dist, normal_and_dist }, visorigin: vec3_t; nil = NULL)
function csprogs.CL_VM_TransformView(entnum: number, viewmatrix: any, clipplane: any, visorigin: { number }?): boolean
	local prog = CLVM()
	local cl = client.cl
	local ret = false
	local ed
	local forward, left, up, origin, ang = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local mat, matq = matrixlib.new(), matrixlib.new()

	-- CSQC_BEGIN
	ed = entnum
	-- camera:
	--   camera_transform
	if EI(prog, ed, "camera_transform") ~= 0 then
		ret = true
		if viewmatrix and clipplane and visorigin then
			local ml = matrixlib :: any
			local pc = prvm_cmds :: any
			local ToVectors, Invert_Full, FromVectors =
				ml.Matrix4x4_ToVectors or pc.Matrix4x4_ToVectors, pc.Matrix4x4_Invert_Full, pc.Matrix4x4_FromVectors
			if not (ToVectors and Invert_Full and FromVectors) then
				notPorted(
					"matrixlib.c Matrix4x4_ToVectors / Matrix4x4_Invert_Full / Matrix4x4_FromVectors in CL_VM_TransformView"
				)
				return ret
			end
			ToVectors(viewmatrix, forward, left, up, origin)
			mathlib.AnglesFromVectors(ang, forward, up, false)
			SET_GF(prog, "time", cl.time)
			SET_GI(prog, "self", entnum)
			SET_G_VECTOR(prog, OFS_PARM0, origin)
			SET_G_VECTOR(prog, OFS_PARM0 + 3, ang)
			SET_GV(prog, "v_forward", forward)
			SET_GV(prog, "v_right", { R(left[1] * -1), R(left[2] * -1), R(left[3] * -1) })
			SET_GV(prog, "v_up", up)
			SET_GV(prog, "trace_endpos", origin)
			ExecuteProgram(prog, EI(prog, ed, "camera_transform"), "QC function e.camera_transform is missing")
			origin = G_VECTOR(prog, OFS_RETURN)
			forward = GV(prog, "v_forward")
			local vr = GV(prog, "v_right")
			left = { R(vr[1] * -1), R(vr[2] * -1), R(vr[3] * -1) }
			up = GV(prog, "v_up")
			local te = GV(prog, "trace_endpos")
			visorigin[1], visorigin[2], visorigin[3] = te[1], te[2], te[3]
			Invert_Full(mat, viewmatrix)
			FromVectors(viewmatrix, forward, left, up, origin)
			matrixlib.Matrix4x4_Concat(matq, viewmatrix, mat)
			local nd = clipplane.normal_and_dist
			nd[1], nd[2], nd[3], nd[4] = matrixlib.Matrix4x4_TransformPositivePlane(
				matq,
				clipplane.normal[1],
				clipplane.normal[2],
				clipplane.normal[3],
				clipplane.dist
			)
		end
	end
	-- CSQC_END

	return ret
end

-- port: csprogs.c CL_VM_GetViewEntity L1255-1260 @xonotic-v0.8.6
function csprogs.CL_VM_GetViewEntity(): number
	local cl = client.cl
	if s2c(cl.viewentity) ~= 0 then
		return s2c(cl.viewentity) + MAX_EDICTS
	end
	return cl.viewentity
end

-- the client functions engine/cl_input.luau reaches through its hooks (cl_input.c calls CL_VM_InputEvent)
do
	local ok, cl_input = pcall(lazy, "cl_input")
	if ok and cl_input and cl_input.hooks and cl_input.hooks.CL_VM_InputEvent == nil then
		cl_input.hooks.CL_VM_InputEvent = csprogs.CL_VM_InputEvent
	end
end

-- the zeroed statics of a fresh process (tests)
function csprogs.reset_state()
	csprogs.counts.updated, csprogs.counts.spawned, csprogs.counts.removed = 0, 0, 0
	csprogs.r_refdef.scene.numentities = 0
	csprogs.r_refdef.scene.numlights = 0
	table.clear(csprogs.r_refdef.scene.entities)
	csprogs.r_refdef.view = {}
end

return csprogs
