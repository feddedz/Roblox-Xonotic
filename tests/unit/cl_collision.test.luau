--!strict
-- engine/cl_collision.luau (CL_TracePoint / CL_TraceLine / CL_TraceBox, CL_LinkEdict, CL_GenericHitSuperContentsMask,
-- CL_GetModelByIndex / CL_GetModelFromEdict, the network player clip) against the server twins of engine/sv_phys.luau:
-- the same edicts are spawned in a synthetic server prog (linked into sv.world by SV_LinkEdict) and a synthetic client
-- prog (linked into cl.world by CL_LinkEdict), the same box models are the world / bmodels of both, and every trace
-- must give the same result (fraction, endpos, plane, solid flags, contents, ent) for the cases where the C of the two
-- files is the same (no FL_MONSTER edicts: CL_TracePoint / CL_TraceBox clip those with the box clip for every move
-- type, a C difference kept on purpose). Model space boxes come from Collision_ClipTrace_Box / _Point.
local t = require("../_lib/t")
local cl_collision = require("../../engine/cl_collision")
local client = require("../../engine/client")
local collision = require("../../engine/collision")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local f32 = require("../../engine/_port/f32")
local matrixlib = require("../../engine/matrixlib")
local prvm_edict = require("../../engine/prvm_edict")
local server = require("../../engine/server")
local sv_phys = require("../../engine/sv_phys")
local world = require("../../engine/world")
require("../../engine/model_brush") -- sets collision.Collision_ClipTrace_Box / _Point

local R = f32.round
local SOLID, BODY, CORPSE, WATER = 0x1, 0x20, 0x40, 0x8
local MOVE_NORMAL, MOVE_NOMONSTERS, MOVE_MISSILE, MOVE_WORLDONLY =
	sv_phys.MOVE_NORMAL, sv_phys.MOVE_NOMONSTERS, sv_phys.MOVE_MISSILE, sv_phys.MOVE_WORLDONLY

-- a model that is one axis-aligned box (in model space)
local function boxmodel(cmins: { number }, cmaxs: { number }, contents: number): any
	local m: any = {
		type = "mod_brushq3",
		name = "*box",
		numframes = 1,
		brush = {},
		normalmins = { cmins[1], cmins[2], cmins[3] },
		normalmaxs = { cmaxs[1], cmaxs[2], cmaxs[3] },
	}
	m.TraceBox = function(_m, _fb, _sk, tr, s, mins, maxs, e, hit, skip, skipmat)
		collision.Collision_ClipTrace_Box(tr, cmins, cmaxs, s, mins, maxs, e, hit, skip, skipmat, contents, 0, nil)
	end
	m.TraceLine = function(_m, _fb, _sk, tr, s, e, hit, skip, skipmat)
		local z = { 0, 0, 0 }
		collision.Collision_ClipTrace_Box(tr, cmins, cmaxs, s, z, z, e, hit, skip, skipmat, contents, 0, nil)
	end
	m.TracePoint = function(_m, _fb, _sk, tr, s, hit, skip, skipmat)
		collision.Collision_ClipTrace_Point(tr, cmins, cmaxs, s, hit, skip, skipmat, contents, 0, nil)
	end
	return m
end

local FIELDS = {
	{ "owner", 1 },
	{ "solid", 1 },
	{ "flags", 1 },
	{ "mins", 3 },
	{ "maxs", 3 },
	{ "origin", 3 },
	{ "angles", 3 },
	{ "modelindex", 1 },
	{ "dphitcontentsmask", 1 },
	{ "pflags", 1 },
	{ "movetype", 1 },
	{ "avelocity", 3 },
	{ "absmin", 3 },
	{ "absmax", 3 },
	{ "frame", 1 },
}

-- a synthetic prog: one slot per float, three per vector
local function makeprog(name: string): any
	local prog: any = prvm_edict.NewProg(name)
	prog.fieldofs_cache, prog.globalofs_cache = {}, {}
	local n = 0
	for _, f in FIELDS do
		prog.fieldofs_cache[f[1]] = n
		n += f[2]
	end
	prog.entityfields = n
	prog.numglobals = 28
	prog.globals = buffer.create(28 * 4)
	prog.max_edicts = 64
	prog.reserved_edicts = 0
	prog.limit_edicts = 512
	prvm_edict.PRVM_MEM_Alloc(prog)
	return prog
end

return function(ctx: t.Ctx)
	local oldsink = console.sink
	console.sink = function(_line: string) end
	cvar.reset()
	collision.Collision_Init()
	prvm_edict.realtime = 10

	local svprog, clprog = makeprog("server"), makeprog("client")
	cvar.prvm_prog_list[0] = svprog
	cvar.prvm_prog_list[1] = clprog
	local progs = { svprog, clprog }

	local function setF(e: number, f: string, v: number)
		for _, p in progs do
			buffer.writef32(p.edictsfields, (e * p.entityfields + prvm_edict.FieldOfs(p, f)) * 4, v)
		end
	end
	local function setI(e: number, f: string, v: number)
		for _, p in progs do
			buffer.writei32(p.edictsfields, (e * p.entityfields + prvm_edict.FieldOfs(p, f)) * 4, v)
		end
	end
	local function setV(e: number, f: string, v: { number })
		for _, p in progs do
			local o = (e * p.entityfields + prvm_edict.FieldOfs(p, f)) * 4
			buffer.writef32(p.edictsfields, o, v[1])
			buffer.writef32(p.edictsfields, o + 4, v[2])
			buffer.writef32(p.edictsfields, o + 8, v[3])
		end
	end
	local function V(p: any, e: number, f: string): { number }
		local o = (e * p.entityfields + prvm_edict.FieldOfs(p, f)) * 4
		local b = p.edictsfields
		return { buffer.readf32(b, o), buffer.readf32(b, o + 4), buffer.readf32(b, o + 8) }
	end

	-- the same world (a floor slab) and bmodel on both sides; the area grids over +-4096
	local sv = server.sv
	local cl = client.cl
	local oldclworld, oldclworldmodel, oldclprecache = cl.world, cl.worldmodel, cl.model_precache
	sv.world = world.new()
	sv.models = {}
	sv.time = 12.345678901
	cl.world = world.new()
	cl.model_precache = {}
	world.World_SetSize(sv.world, "maps/test.bsp", { -4096, -4096, -4096 }, { 4096, 4096, 4096 }, svprog)
	world.World_SetSize(cl.world, "maps/test.bsp", { -4096, -4096, -4096 }, { 4096, 4096, 4096 }, clprog)
	local worldmodel = boxmodel({ -1024, -1024, -64 }, { 1024, 1024, 0 }, SOLID)
	sv.worldmodel = worldmodel
	cl.worldmodel = worldmodel
	sv.models[1] = worldmodel
	cl.model_precache[1] = worldmodel
	local bmodel = boxmodel({ -32, -32, -32 }, { 32, 32, 32 }, bit32.bor(SOLID, WATER))
	local rr = R(math.sqrt(3 * 32 * 32))
	bmodel.rotatedmins, bmodel.rotatedmaxs = { -rr, -rr, -rr }, { rr, rr, rr }
	local yr = R(math.sqrt(2 * 32 * 32))
	bmodel.yawmins, bmodel.yawmaxs = { -yr, -yr, -32 }, { yr, yr, 32 }
	sv.models[2] = bmodel
	cl.model_precache[2] = bmodel

	local function spawn(solid: number, origin: { number }, mins: { number }, maxs: { number }): number
		local e = prvm_edict.PRVM_ED_Alloc(svprog)
		local e2 = prvm_edict.PRVM_ED_Alloc(clprog)
		assert(e == e2, "the two progs allocate the same edict numbers")
		setF(e, "solid", solid)
		setV(e, "origin", origin)
		setV(e, "mins", mins)
		setV(e, "maxs", maxs)
		sv_phys.SV_LinkEdict(e)
		cl_collision.CL_LinkEdict(e)
		return e
	end
	local function near(x: number, want: number): boolean
		return math.abs(x - want) < 0.05
	end
	local function key(tr: collision.trace_t): string
		local p = tr.plane.normal
		return `{tr.fraction} {tr.endpos[1]} {tr.endpos[2]} {tr.endpos[3]} {p[1]} {p[2]} {p[3]} {tr.plane.dist} {tr.startsolid} {tr.allsolid} {tr.worldstartsolid} {tr.bmodelstartsolid} {tr.startsupercontents} {tr.hitsupercontents} {tostring(
			tr.ent
		)}`
	end

	-- edicts: boxes (bbox / slidebox / corpse / trigger / not), a bmodel (plain, yawed, rotated), an owned box
	local walker = spawn(sv_phys.SOLID_SLIDEBOX, { 100, 0, 24 }, { -16, -16, -24 }, { 16, 16, 45 })
	local crate = spawn(sv_phys.SOLID_BBOX, { -100, 50, 16 }, { -16, -16, -16 }, { 16, 16, 16 })
	local corpse = spawn(sv_phys.SOLID_CORPSE, { 0, -120, 8 }, { -20, -20, -8 }, { 20, 20, 8 })
	local trigger = spawn(sv_phys.SOLID_TRIGGER, { 0, 0, 64 }, { -40, -40, -40 }, { 40, 40, 40 })
	local ghost = spawn(sv_phys.SOLID_NOT, { 50, 50, 50 }, { -8, -8, -8 }, { 8, 8, 8 })
	local _point = spawn(sv_phys.SOLID_BBOX, { -40, -40, 30 }, { 0, 0, 0 }, { 0, 0, 0 })
	setF(walker, "modelindex", 0)
	local door = prvm_edict.PRVM_ED_Alloc(svprog)
	assert(prvm_edict.PRVM_ED_Alloc(clprog) == door, "same edict numbers")
	setF(door, "solid", sv_phys.SOLID_BSP)
	setF(door, "modelindex", 2)
	setV(door, "origin", { 200, 200, 32 })
	sv_phys.SV_LinkEdict(door)
	cl_collision.CL_LinkEdict(door)
	local spinner = prvm_edict.PRVM_ED_Alloc(svprog)
	assert(prvm_edict.PRVM_ED_Alloc(clprog) == spinner, "same edict numbers")
	setF(spinner, "solid", sv_phys.SOLID_BSP)
	setF(spinner, "modelindex", 2)
	setV(spinner, "origin", { -200, -200, 40 })
	setV(spinner, "angles", { 0, 30, 0 })
	sv_phys.SV_LinkEdict(spinner)
	cl_collision.CL_LinkEdict(spinner)
	local missile = spawn(sv_phys.SOLID_BBOX, { 120, 0, 40 }, { -2, -2, -2 }, { 2, 2, 2 })
	setI(missile, "owner", walker)
	t.ok(ctx, ghost > 0, "a SOLID_NOT edict is linked too (it never clips)")

	-- CL_LinkEdict: absmin / absmax are origin + mins / maxs (no sv_legacy_bbox_expand on the client), the bmodel
	-- boxes come from the model's normal / yaw boxes
	t.eq(
		ctx,
		table.concat(V(clprog, crate, "absmin"), " ") .. " " .. table.concat(V(clprog, crate, "absmax"), " "),
		"-116 34 0 -84 66 32",
		"CL_LinkEdict: abs box of a bbox"
	)
	t.eq(
		ctx,
		table.concat(V(svprog, crate, "absmin"), " "),
		"-117 33 -1",
		"(the server's SV_LinkEdict expands by 1: sv_legacy_bbox_expand)"
	)
	t.eq(ctx, table.concat(V(clprog, door, "absmin"), " "), "168 168 0", "CL_LinkEdict: SOLID_BSP normalmins")
	t.eq(
		ctx,
		table.concat(V(clprog, spinner, "absmax"), " "),
		`{R(-200 + yr)} {R(-200 + yr)} 72`,
		"CL_LinkEdict: yawed SOLID_BSP uses yawmaxs"
	)
	local list: { number } = {}
	t.eq(
		ctx,
		world.World_EntitiesInBox(cl.world, { -120, 30, -10 }, { -80, 70, 40 }, 32, list),
		1,
		"cl.world holds the linked csqc edict"
	)
	t.eq(ctx, list[1], crate, "World_EntitiesInBox(cl.world) finds it")

	-- the same traces on both sides
	local seed = 4242
	local function frand(lo: number, hi: number): number
		seed = (seed * 1103515245 + 12345) % 2147483648
		return R(lo + (hi - lo) * (seed % 65536) / 65536)
	end
	local types = { MOVE_NORMAL, MOVE_NOMONSTERS, MOVE_MISSILE, MOVE_WORLDONLY }
	local passes: { number? } = { nil, 0, walker, missile, crate }
	local nb, nl, np, badb, badl, badp, hits = 0, 0, 0, 0, 0, 0, 0
	local firstbad: string? = nil
	for i = 1, 400 do
		local s = { frand(-260, 260), frand(-260, 260), frand(-40, 160) }
		local e = if i % 7 == 0 then { s[1], s[2], s[3] } else { frand(-260, 260), frand(-260, 260), frand(-80, 160) }
		local mins, maxs = { -16, -16, -24 }, { 16, 16, 45 }
		if i % 5 == 0 then
			mins, maxs = { -4, -4, -4 }, { 4, 4, 4 }
		end
		local typ = types[(i % #types) + 1]
		local pass = passes[(i % #passes) + 1]
		local hit = if i % 3 == 0 then bit32.bor(SOLID, BODY, CORPSE) else bit32.bor(SOLID, BODY)
		local ext = if i % 4 == 0 then R(1 / 32) else 0

		local sb = sv_phys.SV_TraceBox(s, mins, maxs, e, typ, pass, hit, 0, 0, ext)
		local cb = cl_collision.CL_TraceBox(s, mins, maxs, e, typ, pass, hit, 0, 0, ext, false, false, nil, true)
		nb += 1
		if key(sb) ~= key(cb) then
			badb += 1
			firstbad = firstbad or `box {i}: sv {key(sb)} / cl {key(cb)}`
		end
		if sb.fraction < 1 or sb.startsolid then
			hits += 1
		end
		local sl = sv_phys.SV_TraceLine(s, e, typ, pass, hit, 0, 0, ext)
		local clt = cl_collision.CL_TraceLine(s, e, typ, pass, hit, 0, 0, ext, false, false, nil, true, false)
		nl += 1
		if key(sl) ~= key(clt) then
			badl += 1
			firstbad = firstbad or `line {i}: sv {key(sl)} / cl {key(clt)}`
		end
		local sp = sv_phys.SV_TracePoint(s, typ, pass, hit, 0, 0)
		local cp = cl_collision.CL_TracePoint(s, typ, pass, hit, 0, 0, false, false, nil, true)
		np += 1
		if key(sp) ~= key(cp) then
			badp += 1
			firstbad = firstbad or `point {i}: sv {key(sp)} / cl {key(cp)}`
		end
	end
	t.eq(ctx, badb, 0, `CL_TraceBox == SV_TraceBox ({nb} traces) {firstbad or ""}`)
	t.eq(ctx, badl, 0, `CL_TraceLine == SV_TraceLine ({nl} traces)`)
	t.eq(ctx, badp, 0, `CL_TracePoint == SV_TracePoint ({np} traces)`)
	t.ok(ctx, hits > 100, "the traces hit things: " .. hits)

	-- directed cases
	local function both(s: { number }, e: { number }, mins: { number }, maxs: { number }, typ: number, pass: number?)
		local sb = sv_phys.SV_TraceBox(s, mins, maxs, e, typ, pass, bit32.bor(SOLID, BODY, CORPSE), 0, 0, 0)
		local cb = cl_collision.CL_TraceBox(
			s,
			mins,
			maxs,
			e,
			typ,
			pass,
			bit32.bor(SOLID, BODY, CORPSE),
			0,
			0,
			0,
			false,
			false,
			nil,
			true
		)
		return sb, cb
	end
	local sb, cb = both({ -100, 50, 100 }, { -100, 50, -100 }, { 0, 0, 0 }, { 0, 0, 0 }, MOVE_NORMAL, nil)
	t.eq(ctx, cb.ent, crate, "a line down onto the crate hits the crate")
	t.eq(ctx, key(cb), key(sb), "  (same as the server)")
	sb, cb = both({ -100, 50, 100 }, { -100, 50, -100 }, { 0, 0, 0 }, { 0, 0, 0 }, MOVE_NOMONSTERS, nil)
	t.eq(ctx, cb.ent, 0, "MOVE_NOMONSTERS goes through the crate to the world")
	sb, cb = both({ 200, 200, 120 }, { 200, 200, -100 }, { -4, -4, -4 }, { 4, 4, 4 }, MOVE_NOMONSTERS, nil)
	t.eq(ctx, cb.ent, door, "MOVE_NOMONSTERS still hits SOLID_BSP")
	t.eq(ctx, R(cb.endpos[3]), R(sb.endpos[3]), "  door top as the server")
	sb, cb = both({ 120, 0, 80 }, { 120, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, MOVE_NORMAL, missile)
	t.eq(ctx, cb.ent, 0, "the missile's line ignores its owner (passedict owner) and hits the floor")
	sb, cb = both({ 0, 0, 100 }, { 0, 0, 30 }, { 0, 0, 0 }, { 0, 0, 0 }, MOVE_NORMAL, nil)
	t.eq(ctx, cb.fraction, 1, "SOLID_TRIGGER is not clipped against")
	sb, cb = both({ -40, -40, 80 }, { -40, -40, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, MOVE_NORMAL, walker)
	t.eq(ctx, cb.ent, 0, "points don't clip against points (passedict set)")
	t.eq(ctx, key(cb), key(sb), "  (same as the server)")
	sb, cb = both({ -100, 50, 100 }, { -100, 50, -100 }, { 0, 0, 0 }, { 0, 0, 0 }, MOVE_WORLDONLY, nil)
	t.eq(ctx, cb.ent, 0, "MOVE_WORLDONLY: the world only")
	t.ok(ctx, near(cb.endpos[3], 0), "  floor at 0 (+ collision_impactnudge): " .. cb.endpos[3])

	-- CL_GenericHitSuperContentsMask == SV_GenericHitSuperContentsMask
	local masksame = true
	for _, e in { walker, crate, corpse, trigger, door } do
		if cl_collision.CL_GenericHitSuperContentsMask(e) ~= sv_phys.SV_GenericHitSuperContentsMask(e) then
			masksame = false
		end
	end
	setF(crate, "dphitcontentsmask", 0x100)
	masksame = masksame
		and cl_collision.CL_GenericHitSuperContentsMask(crate) == 0x100
		and cl_collision.CL_GenericHitSuperContentsMask(nil) == sv_phys.SV_GenericHitSuperContentsMask(nil)
	setF(crate, "dphitcontentsmask", 0)
	t.ok(ctx, masksame, "CL_GenericHitSuperContentsMask == SV_GenericHitSuperContentsMask")

	-- CL_GetModelByIndex / CL_GetModelFromEdict
	local csqcm = boxmodel({ -1, -1, -1 }, { 1, 1, 1 }, SOLID)
	cl.csqc_model_precache = { [3] = csqcm }
	t.eq(ctx, cl_collision.CL_GetModelByIndex(-4), csqcm, "negative modelindex: csqc_model_precache[-(i+1)]")
	t.eq(ctx, cl_collision.CL_GetModelByIndex(2), bmodel, "positive modelindex: model_precache")
	t.eq(ctx, cl_collision.CL_GetModelByIndex(0), nil, "modelindex 0: NULL")
	t.eq(ctx, cl_collision.CL_GetModelByIndex(8192), nil, "modelindex >= MAX_MODELS: NULL")
	t.eq(ctx, cl_collision.CL_GetModelFromEdict(door), bmodel, "CL_GetModelFromEdict")
	t.eq(ctx, cl_collision.CL_GetModelFromEdict(nil), nil, "CL_GetModelFromEdict(NULL)")

	-- the network players (hitnetworkplayers): player 2 stands at (0, 200, 24); hitnetworkentity is written
	local oldscores, oldents, oldactive, oldmax, oldpe =
		cl.scores, cl.entities, cl.entities_active, cl.maxclients, cl.playerentity
	cl.maxclients = 2
	cl.playerentity = 1
	cl.scores = { [0] = client.scoreboard_New(), [1] = client.scoreboard_New() }
	cl.scores[0].name = "me"
	cl.scores[1].name = "other"
	cl.entities = { [0] = client.entity_New(), [1] = client.entity_New(), [2] = client.entity_New() }
	cl.entities_active = { [1] = true, [2] = true }
	cl.playerstandmins = { -16, -16, -24 }
	cl.playerstandmaxs = { 16, 16, 45 }
	for i = 1, 2 do
		cl.entities[i].render.matrix = matrixlib.new()
	end
	matrixlib.Matrix4x4_CreateTranslate(cl.entities[1].render.matrix, 0, 0, 24)
	matrixlib.Matrix4x4_CreateTranslate(cl.entities[2].render.matrix, 0, 200, 24)
	local hne = { -1 }
	local tr = cl_collision.CL_TraceLine(
		{ 0, 100, 30 },
		{ 0, 300, 30 },
		MOVE_NORMAL,
		nil,
		bit32.bor(SOLID, BODY),
		0,
		0,
		0,
		false,
		true,
		hne,
		true,
		false
	)
	t.eq(ctx, hne[1], 2, "hitnetworkplayers: the line hits player 2 (hitnetworkentity)")
	t.ok(ctx, near(tr.endpos[2], 184), "  at its box (y = 200 - 16 - nudge): " .. tr.endpos[2])
	t.eq(ctx, tr.ent, nil, "  a network player is not an edict (trace.ent NULL)")
	hne[1] = -1
	tr = cl_collision.CL_TraceLine(
		{ 0, -100, 30 },
		{ 0, 100, 30 },
		MOVE_NORMAL,
		nil,
		bit32.bor(SOLID, BODY),
		0,
		0,
		0,
		false,
		true,
		hne,
		true,
		false
	)
	t.eq(ctx, hne[1], 0, "the client's own player entity is never hit")
	cl.scores[1].name = ""
	hne[1] = -1
	cl_collision.CL_TraceBox(
		{ 0, 100, 30 },
		{ -4, -4, -4 },
		{ 4, 4, 4 },
		{ 0, 300, 30 },
		MOVE_NORMAL,
		nil,
		bit32.bor(SOLID, BODY),
		0,
		0,
		0,
		false,
		true,
		hne,
		true
	)
	t.eq(ctx, hne[1], 0, "a player slot without a name is not hit")

	-- CL_SelectTraceLine: the world only here (no active bmodel entities with models)
	local impact, normal, hitent = { 0, 0, 0 }, { 0, 0, 0 }, { -1 }
	local frac = cl_collision.CL_SelectTraceLine({ 10, 10, 100 }, { 10, 10, -100 }, impact, normal, hitent, nil)
	local wtr = collision.newtrace()
	worldmodel.TraceLine(worldmodel, nil, nil, wtr, { 10, 10, 100 }, { 10, 10, -100 }, SOLID, 0, 0)
	t.eq(ctx, frac, R(wtr.fraction), "CL_SelectTraceLine: the world model's TraceLine fraction (as float)")
	t.ok(ctx, near(frac, 0.5), "  about half the line")
	t.eq(
		ctx,
		table.concat(impact, " ") .. " / " .. table.concat(normal, " "),
		`10 10 {R(100 + R(frac * -200))} / 0 0 1`,
		"  impact = VectorLerp(start, frac, end) in float / normal"
	)
	t.eq(ctx, hitent[1], 0, "  hitent 0 (the world)")

	-- without a client prog (CLVM_prog zeroed): no csqc edicts, trace.ent NULL even on a world hit
	cvar.prvm_prog_list[1] = nil
	local savedprog = cl.world.prog
	cl.world.prog = nil
	tr = cl_collision.CL_TraceLine(
		{ -100, 50, 100 },
		{ -100, 50, -100 },
		MOVE_NORMAL,
		nil,
		SOLID,
		0,
		0,
		0,
		false,
		false,
		nil,
		true,
		false
	)
	t.ok(ctx, near(tr.endpos[3], 0), "no client prog: the crate is not there, the floor is")
	t.eq(ctx, tr.ent, nil, "  trace.ent is prog->edicts of the zeroed prog: NULL")
	cl.world.prog = savedprog
	cvar.prvm_prog_list[1] = clprog

	-- the free edict is not linked
	prvm_edict.PRVM_ED_Free(clprog, crate)
	world.World_UnlinkEdict(clprog, crate)
	cl_collision.CL_LinkEdict(crate)
	t.eq(
		ctx,
		world.World_EntitiesInBox(cl.world, { -120, 30, -10 }, { -80, 70, 40 }, 32, list),
		0,
		"free edict not linked"
	)

	-- restore
	cl.scores, cl.entities, cl.entities_active, cl.maxclients, cl.playerentity =
		oldscores, oldents, oldactive, oldmax, oldpe
	cl.playerstandmins, cl.playerstandmaxs = { 0, 0, 0 }, { 0, 0, 0 }
	cl.csqc_model_precache = {}
	cl.world, cl.worldmodel, cl.model_precache = oldclworld, oldclworldmodel, oldclprecache
	sv.worldmodel = nil
	sv.models = {}
	sv.world = world.new()
	console.sink = oldsink
	cvar.reset()
end
