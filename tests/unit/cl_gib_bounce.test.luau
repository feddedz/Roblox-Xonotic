--!strict
-- A bouncing client-side (csqc) edict stays inside the client world: the engine path Xonotic's client QuakeC uses to
-- move its gibs (common/physics/movetypes/toss.qc _Movetype_Physics_Toss for MOVETYPE_BOUNCE, called from Gib_Draw:
-- tracebox(origin, mins, maxs, origin + velocity * dt, MOVE_NORMAL, gib) -> engine/cl_collision.luau CL_TraceBox
-- with CL_GenericHitSuperContentsMask(gib), then setorigin -> CL_LinkEdict), here driven by a Luau copy of the QC
-- loop: gravity 800, bouncefactor 0.5, bouncestop 60 / 800, ClipVelocity(vel, normal, 1 + bouncefactor), the
-- onground rule (normal.z > 0.7 and the bounce speed below gravity * bouncestop). The client world is a closed
-- room of six slabs (cl.worldmodel); SOLID_CORPSE gibs are thrown in many directions at up to 3000 units/s.
-- Every position must stay inside the room and every gib must come to rest on the floor.
-- (The gibs once seen outside stormkeep in tests/integration/cl_signon.test.luau were placed there by the server
-- QuakeC: a Vortex hit's chunks spawn at the beam's end point, FireRailgunBullet's railgunhitloc = end.)
local t = require("../_lib/t")
local cl_collision = require("../../engine/cl_collision")
local client = require("../../engine/client")
local collision = require("../../engine/collision")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local f32 = require("../../engine/_port/f32")
local prvm_edict = require("../../engine/prvm_edict")
local world = require("../../engine/world")
require("../../engine/model_brush") -- sets collision.Collision_ClipTrace_Box / _Point

local R = f32.round
local SOLID, BODY = 0x1, 0x20
local MOVE_NORMAL = 0
local SOLID_CORPSE = 5

-- the room: inside x, y in [-512, 512], z in [0, 256]; walls 64 thick
local SLABS = {
	{ { -576, -576, -64 }, { 576, 576, 0 } }, -- floor
	{ { -576, -576, 256 }, { 576, 576, 320 } }, -- ceiling
	{ { -576, -576, 0 }, { -512, 576, 256 } },
	{ { 512, -576, 0 }, { 576, 576, 256 } },
	{ { -576, -576, 0 }, { 576, -512, 256 } },
	{ { -576, 512, 0 }, { 576, 576, 256 } },
}
local function roommodel(): any
	local m: any = {
		type = "mod_brushq3",
		name = "*room",
		numframes = 1,
		brush = {},
		normalmins = { -576, -576, -64 },
		normalmaxs = { 576, 576, 320 },
	}
	-- (Collision_ClipTrace_Box gives the whole trace of one box: the slab hit first (or started in) gives the trace)
	local function nearest(s: { number }, mins: { number }, maxs: { number }, e: { number }, hit: number): any
		local best, bestf = SLABS[1], 2
		for _, b in SLABS do
			local tr = collision.newtrace()
			collision.Collision_ClipTrace_Box(tr, b[1], b[2], s, mins, maxs, e, hit, 0, 0, SOLID, 0, nil)
			local f = if tr.startsolid then -1 else tr.fraction
			if f < bestf then
				best, bestf = b, f
			end
		end
		return best
	end
	m.TraceBox = function(_m, _fb, _sk, tr, s, mins, maxs, e, hit, skip, skipmat)
		local b = nearest(s, mins, maxs, e, hit)
		collision.Collision_ClipTrace_Box(tr, b[1], b[2], s, mins, maxs, e, hit, skip, skipmat, SOLID, 0, nil)
	end
	m.TraceLine = function(_m, _fb, _sk, tr, s, e, hit, skip, skipmat)
		local z = { 0, 0, 0 }
		local b = nearest(s, z, z, e, hit)
		collision.Collision_ClipTrace_Box(tr, b[1], b[2], s, z, z, e, hit, skip, skipmat, SOLID, 0, nil)
	end
	m.TracePoint = function(_m, _fb, _sk, tr, s, hit, skip, skipmat)
		local z = { 0, 0, 0 }
		local b = nearest(s, z, z, s, hit)
		collision.Collision_ClipTrace_Point(tr, b[1], b[2], s, hit, skip, skipmat, SOLID, 0, nil)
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
	{ "movetype", 1 },
	{ "avelocity", 3 },
	{ "absmin", 3 },
	{ "absmax", 3 },
	{ "frame", 1 },
}

return function(ctx: t.Ctx)
	local oldsink = console.sink
	console.sink = function(_line: string) end
	cvar.reset()
	collision.Collision_Init()

	local prog: any = prvm_edict.NewProg("client")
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
	local oldprog = cvar.prvm_prog_list[1]
	cvar.prvm_prog_list[1] = prog

	local cl = client.cl
	local saved = {
		world = cl.world,
		worldmodel = cl.worldmodel,
		precache = cl.model_precache,
		nbe = cl.num_brushmodel_entities,
		maxclients = cl.maxclients,
	}
	cl.world = world.new()
	world.World_SetSize(cl.world, "maps/room.bsp", { -1024, -1024, -1024 }, { 1024, 1024, 1024 }, prog)
	local room = roommodel()
	cl.worldmodel = room
	cl.model_precache = { [1] = room }
	cl.num_brushmodel_entities = 0
	cl.maxclients = 0

	local function fofs(e: number, f: string): number
		return (e * prog.entityfields + prvm_edict.FieldOfs(prog, f)) * 4
	end
	local function setv(e: number, f: string, v: { number })
		local o = fofs(e, f)
		buffer.writef32(prog.edictsfields, o, v[1])
		buffer.writef32(prog.edictsfields, o + 4, v[2])
		buffer.writef32(prog.edictsfields, o + 8, v[3])
	end
	local function getv(e: number, f: string): { number }
		local o = fofs(e, f)
		return {
			buffer.readf32(prog.edictsfields, o),
			buffer.readf32(prog.edictsfields, o + 4),
			buffer.readf32(prog.edictsfields, o + 8),
		}
	end

	-- TossGib's edict: solid SOLID_CORPSE, setsize '-8 -8 -8' '8 8 8'
	local gib = prvm_edict.PRVM_ED_Alloc(prog)
	buffer.writef32(prog.edictsfields, fofs(gib, "solid"), SOLID_CORPSE)
	setv(gib, "mins", { -8, -8, -8 })
	setv(gib, "maxs", { 8, 8, 8 })
	local mask = cl_collision.CL_GenericHitSuperContentsMask(gib)
	t.eq(ctx, mask, bit32.bor(SOLID, BODY), "CL_GenericHitSuperContentsMask of a SOLID_CORPSE gib: SOLID | BODY")

	local dt = R(1 / 30)
	local grav, bouncefac, bstop = 800, 0.5, R(60 / 800)
	local outside, notrest, firstbad = 0, 0, nil :: string?
	local throws = 0
	for k = 0, 23 do
		local a = k * math.pi / 12
		local speed = 300 + (k % 4) * 900 -- 300 .. 3000 units/s
		local vel = { R(speed * math.cos(a)), R(speed * math.sin(a)), R(((k % 5) - 2) * 600) }
		local org = { 0, 0, 64 }
		setv(gib, "origin", org)
		cl_collision.CL_LinkEdict(gib)
		local onground = false
		throws += 1
		for step = 1, 300 do
			if onground then
				break
			end
			-- _Movetype_Physics_Toss: gravity, then up to MAX_CLIP_PLANES pushes
			vel[3] = R(vel[3] - R(dt * grav))
			local movetime = dt
			for _ = 1, 5 do
				if movetime <= 0 then
					break
				end
				local o = getv(gib, "origin")
				local e =
					{ R(o[1] + R(vel[1] * movetime)), R(o[2] + R(vel[2] * movetime)), R(o[3] + R(vel[3] * movetime)) }
				local tr = cl_collision.CL_TraceBox(
					o,
					{ -8, -8, -8 },
					{ 8, 8, 8 },
					e,
					MOVE_NORMAL,
					gib,
					mask,
					0,
					0,
					0,
					true,
					true,
					nil,
					true
				)
				if tr.startsolid then
					break
				end
				setv(gib, "origin", { R(tr.endpos[1]), R(tr.endpos[2]), R(tr.endpos[3]) })
				cl_collision.CL_LinkEdict(gib)
				if tr.fraction == 1 then
					break
				end
				movetime = R(movetime * R(1 - math.min(1, tr.fraction)))
				-- ClipVelocity(vel, normal, 1 + bouncefac)
				local nrm = tr.plane.normal
				local backoff = R(R(R(R(vel[1] * nrm[1]) + R(vel[2] * nrm[2])) + R(vel[3] * nrm[3])) * (1 + bouncefac))
				for q = 1, 3 do
					vel[q] = R(vel[q] - R(nrm[q] * backoff))
				end
				if nrm[3] > 0.7 and vel[3] < R(grav * bstop) then
					onground = true
					vel = { 0, 0, 0 }
					movetime = 0
				else
					movetime = 0 -- (no sv_gameplayfix_slidemoveprojectiles)
				end
			end
			local p = getv(gib, "origin")
			if
				p[1] < -512 + 8 - 0.5
				or p[1] > 512 - 8 + 0.5
				or p[2] < -512 + 8 - 0.5
				or p[2] > 512 - 8 + 0.5
				or p[3] < 8 - 0.5
				or p[3] > 256 - 8 + 0.5
			then
				outside += 1
				if not firstbad then
					firstbad = string.format("throw %d step %d at %.2f %.2f %.2f", k, step, p[1], p[2], p[3])
				end
			end
		end
		local p = getv(gib, "origin")
		if not (onground and math.abs(p[3] - 8) < 0.1) then
			notrest += 1
			if not firstbad then
				firstbad =
					string.format("throw %d did not come to rest on the floor: %.2f %.2f %.2f", k, p[1], p[2], p[3])
			end
		end
		local amin = getv(gib, "absmin")
		t.ok(
			ctx,
			amin[1] == R(p[1] - 8) and amin[3] == R(p[3] - 8),
			"CL_LinkEdict keeps absmin = origin + mins (throw " .. k .. ")"
		)
	end
	t.eq(ctx, outside, 0, "the bouncing csqc edict never leaves the room: " .. tostring(firstbad))
	t.eq(ctx, notrest, 0, "every gib comes to rest on the floor (z 8): " .. tostring(firstbad))
	t.eq(ctx, throws, 24, "24 throws")

	-- restore
	prvm_edict.PRVM_ED_Free(prog, gib)
	cl.world, cl.worldmodel, cl.model_precache = saved.world, saved.worldmodel, saved.precache
	cl.num_brushmodel_entities, cl.maxclients = saved.nbe, saved.maxclients
	cvar.prvm_prog_list[1] = oldprog
	console.sink = oldsink
	cvar.reset()
end
