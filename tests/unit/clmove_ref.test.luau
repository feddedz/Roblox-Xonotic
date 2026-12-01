--!strict
-- The client movement prediction of engine/cl_input.luau (CL_ClientMovement_Unstick / UpdateStatus / Move /
-- Physics_Swim / Physics_CPM_PM_Aircontrol / AdjustAirAccelQW / PM_Accelerate / PM_AirAccelerate / Physics_Walk /
-- PlayerMove / PlayerMove_Frame / Replay) against the release's cl_input.c compiled unchanged
-- (tests/vectors/clmove.tsv, tools/testgen/clmove_vectors.sh). The vector file carries the synthetic world (a
-- Q3BSP model of brushes with its collision BIH: floor, walls, stairs, slopes, a low ceiling, a ledge, a player
-- clip brush, water / slime / lava pools), the client state (player boxes, one network player), the movevars of
-- every family (Xonotic, CPMA, Warsow, the cl_movement_* defaults, random) and every input; the test rebuilds the
-- world, replays every call through engine/cl_collision.luau's real traces and requires the resulting state
-- (origin, velocity, mins / maxs, onground, crouched, watertype, waterlevel, waterjumptime, canjump, frametime) to
-- be bit-identical. A sequence carries its state from step to step; after a mismatch the state is resynchronised
-- from the C's so each step is still checked on its own.
local t = require("../_lib/t")
local bih = require("../../engine/bih")
local client = require("../../engine/client")
local cl_input = require("../../engine/cl_input")
local collision = require("../../engine/collision")
local common = require("../../engine/common")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local f32 = require("../../engine/_port/f32")
local host = require("../../engine/host")
local matrixlib = require("../../engine/matrixlib")
local model_brush = require("../../engine/model_brush")

return function(ctx: t.Ctx)
	local okread, text = pcall(t.read, "tests/vectors/clmove.tsv")
	if not okread then
		t.skip(ctx, "tests/vectors/clmove.tsv missing (tools/testgen/clmove_vectors.sh)")
		return
	end
	local P = common.PROTOCOL
	local scratch = buffer.create(8)
	local function fb(hex: string): number
		return f32.frombits(tonumber(hex, 16) :: number)
	end
	local function db(hex: string): number
		buffer.writeu32(scratch, 4, tonumber(string.sub(hex, 1, 8), 16) :: number)
		buffer.writeu32(scratch, 0, tonumber(string.sub(hex, 9, 16), 16) :: number)
		return buffer.readf64(scratch, 0)
	end
	local function hf(v: number): string
		return string.format("%08x", f32.tobits(v))
	end
	local function hd(v: number): string
		buffer.writef64(scratch, 0, v)
		return string.format("%08x%08x", buffer.readu32(scratch, 4), buffer.readu32(scratch, 0))
	end
	local function num(s: string): number
		return tonumber(s) :: number
	end
	local function v3(c: { string }, i: number): { number }
		return { fb(c[i]), fb(c[i + 1]), fb(c[i + 2]) }
	end
	local function b(x: boolean): string
		return if x then "1" else "0"
	end
	local function hv(v: { number }): string
		return hf(v[1]) .. "\t" .. hf(v[2]) .. "\t" .. hf(v[3])
	end

	-- the state this test changes (restored at the end)
	local oldcl, oldcls, oldcv = client.cl, client.cls, host.cv
	local oldprog = cvar.prvm_prog_list[1]
	local oldsink = console.sink
	console.sink = function(_line: string) end
	cvar.reset()
	collision.Collision_Init()
	model_brush.Mod_BrushInit()
	host.cv = {}
	for _, name in { "cl_movement", "cl_movement_replay", "cl_movement_minping", "cl_movement_track_canjump" } do
		cl_input.reg(name)
	end
	cvar.prvm_prog_list[1] = nil -- CLVM_prog zeroed: no CSQC entities
	local tcl: any = {}
	client.CL_ClearStruct(tcl)
	local tcls: any = table.clone(oldcls)
	tcls.protocol = P.DARKPLACES7
	tcls.demoplayback = false
	client.cl, client.cls = tcl, tcls

	local textures: { any } = {}
	local brushes: { any } = {}
	local header: { string } = {}
	local planes: { any } = {}
	local mvnames: { string } = {}
	local s: any = nil
	local pending: string? = nil -- what the last C / RP call produced, compared with the next R / RR line
	local pendinglabel = ""
	local pendingop = ""
	local nstates, nsteps, nreplays, nmismatch = 0, 0, 0, 0
	local kinds: { [string]: number } = {}
	local fieldnames = {
		"origin x",
		"origin y",
		"origin z",
		"velocity x",
		"velocity y",
		"velocity z",
		"mins x",
		"mins y",
		"mins z",
		"maxs x",
		"maxs y",
		"maxs z",
		"onground",
		"crouched",
		"watertype",
		"waterlevel",
		"waterjumptime",
		"canjump",
		"frametime",
		"rv",
	}

	local rrnames = {
		"movement_origin x",
		"movement_origin y",
		"movement_origin z",
		"movement_velocity x",
		"movement_velocity y",
		"movement_velocity z",
		"onground",
		"movement_predicted",
		"movement_replay",
	}

	local function stateline(rv: number): string
		return table.concat({
			"R",
			hv(s.origin),
			hv(s.velocity),
			hv(s.mins),
			hv(s.maxs),
			b(s.onground),
			b(s.crouched),
			tostring(s.watertype),
			tostring(s.waterlevel),
			hf(s.waterjumptime),
			b(s.cmd.canjump),
			hd(s.cmd.frametime),
			tostring(rv),
		}, "\t")
	end
	local function setstate(c: { string }, i: number)
		s.origin = v3(c, i)
		s.velocity = v3(c, i + 3)
		s.mins = v3(c, i + 6)
		s.maxs = v3(c, i + 9)
		s.onground = c[i + 12] ~= "0"
		s.crouched = c[i + 13] ~= "0"
		s.watertype = num(c[i + 14])
		s.waterlevel = num(c[i + 15])
		s.waterjumptime = fb(c[i + 16])
	end
	local function compare(line: string, c: { string })
		local got = pending
		pending = nil
		if got == line then
			return
		end
		nmismatch += 1
		local kind = "(no call)"
		if got then
			local g = string.split(got, "\t")
			local diff = {}
			local names = if c[1] == "RR" then rrnames else fieldnames
			for k = 2, #c do
				if g[k] ~= c[k] then
					local fname = names[k - 1] or `canjump of movecmd[{k - 11}]`
					table.insert(diff, fname)
				end
			end
			kind = pendingop .. ": " .. table.concat(diff, ",")
		end
		kinds[kind] = (kinds[kind] or 0) + 1
		if nmismatch <= 12 then
			t.eq(ctx, got, line, pendinglabel)
		end
	end

	local lineno = 0
	for line in string.gmatch(text, "[^\r\n]+") do
		lineno += 1
		local c = string.split(line, "\t")
		local kind = c[1]
		if kind == "CVAR" then
			if not cvar.Cvar_FindVar(c[2]) then
				cvar.Cvar_RegisterVariable(cvar.static(0, c[2], c[3], ""))
			end
			cvar.Cvar_SetValue(c[2], num(c[3]))
		elseif kind == "TEX" then
			textures[num(c[2]) + 1] = {
				index = num(c[2]),
				name = "tex" .. c[2],
				supercontents = num(c[3]),
				surfaceflags = num(c[4]),
				currentmaterialflags = num(c[5]),
				basematerialflags = num(c[6]),
			}
		elseif kind == "B" then
			header = c
			planes = {}
		elseif kind == "P" then
			local texture = textures[num(c[6]) + 1]
			table.insert(planes, { normal = v3(c, 2), dist = fb(c[5]), q3surfaceflags = 0, texture = texture })
		elseif kind == "BR" then
			local texture = textures[num(header[4]) + 1]
			local br = collision.Collision_NewBrushFromPlanes(
				num(header[3]),
				planes,
				texture.supercontents,
				0,
				texture,
				header[5] ~= "0"
			)
			t.eq(ctx, if br then "1" else "0", c[2], "brush " .. header[2] .. " exists")
			brushes[num(header[2]) + 1] = { colbrushf = br, texture = texture, numbrushsides = 0, firstbrushside = 0 }
		elseif kind == "MODEL" then
			local nb = num(c[2])
			local m = model_brush.newmodel("clmove")
			local leafbrushes = buffer.create(nb * 4)
			for i = 0, nb - 1 do
				buffer.writei32(leafbrushes, i * 4, i)
			end
			local leaf = {
				index = 0,
				plane = nil,
				clusterindex = -1,
				areaindex = 0,
				containscollisionsurfaces = false,
				numleafsurfaces = 0,
				firstleafsurface = 0,
				numleafbrushes = nb,
				firstleafbrush = 0,
				mins = { 0, 0, 0 },
				maxs = { 0, 0, 0 },
				combinedsupercontents = 0,
			}
			m.data_textures = textures
			m.data_surfaces = {}
			m.num_surfaces = 0
			m.brush.data_brushes = brushes
			m.brush.data_nodes = { leaf }
			m.brush.data_leafs = { leaf }
			m.brush.data_leafbrushes = leafbrushes
			m.brush.data_leafsurfaces = buffer.create(0)
			m.brush.data_collisionvertex3f = buffer.create(0)
			m.brush.data_collisionelement3i = buffer.create(0)
			m.surfmesh = { data_vertex3f = buffer.create(0), data_element3i = buffer.create(0) }
			-- the function pointers Mod_Q3BSP_Load sets
			m.TraceBox = model_brush.Mod_Q3BSP_TraceBox
			m.TraceBrush = model_brush.Mod_Q3BSP_TraceBrush
			m.TraceLine = model_brush.Mod_Q3BSP_TraceLine
			m.TracePoint = model_brush.Mod_Q3BSP_TracePoint
			m.PointSuperContents = model_brush.Mod_Q3BSP_PointSuperContents
			m.TraceLineAgainstSurfaces = model_brush.Mod_CollisionBIH_TraceLine
			m.brush.submodel = 0
			m.firstmodelbrush = 0
			m.nummodelbrushes = nb
			m.firstmodelsurface = 0
			m.nummodelsurfaces = 0
			m.collision_bih = bih.new()
			model_brush.Mod_MakeCollisionBIH(m, false, m.collision_bih)
			t.eq(ctx, tostring(m.collision_bih.numnodes), c[3], "world BIH nodes")
			tcl.worldmodel = m
		elseif kind == "CLBOX" then
			tcl.playerstandmins = v3(c, 2)
			tcl.playerstandmaxs = v3(c, 5)
			tcl.playercrouchmins = v3(c, 8)
			tcl.playercrouchmaxs = v3(c, 11)
		elseif kind == "NP" then
			-- entity 1 is the local player, entity 2 the network player
			tcl.entities = {}
			for i = 0, 2 do
				tcl.entities[i] = client.entity_New()
			end
			local mx = matrixlib.new()
			matrixlib.Matrix4x4_CreateTranslate(mx, fb(c[2]), fb(c[3]), fb(c[4]))
			tcl.entities[2].render.matrix = mx
			tcl.entities_active = { 1, 1 } -- (index 0 unused: nil is inactive)
			local s0, s1 = client.scoreboard_New(), client.scoreboard_New()
			s0.name, s1.name = "me", "other"
			tcl.scores = {}
			tcl.scores[0], tcl.scores[1] = s0, s1
			tcl.maxclients = 2
			tcl.playerentity = 1
		elseif kind == "MVN" then
			for i = 2, #c do
				mvnames[i - 1] = c[i]
			end
		elseif kind == "MV" then
			tcl.moveflags = num(c[2])
			tcls.protocol = if c[3] == "1" then P.QUAKEWORLD else P.DARKPLACES7
			for i, name in mvnames do
				tcl["movevars_" .. name] = fb(c[3 + i])
			end
		elseif kind == "S" then
			nstates += 1
			s = cl_input.cl_clientmovement_state_New()
			setstate(c, 2)
		elseif kind == "C" then
			nsteps += 1
			local op = num(c[2])
			local cmd = s.cmd
			cmd.viewangles = v3(c, 3)
			cmd.forwardmove, cmd.sidemove, cmd.upmove = fb(c[6]), fb(c[7]), fb(c[8])
			cmd.frametime = db(c[9])
			cmd.jump, cmd.canjump, cmd.crouch = c[10] ~= "0", c[11] ~= "0", c[12] ~= "0"
			local rv = 0
			local names = { "PlayerMove_Frame", "PlayerMove", "UpdateStatus", "Unstick" }
			pendinglabel = `line {lineno}: {names[op + 1]}`
			pendingop = names[op + 1]
			local ok, err = pcall(function()
				if op == 0 then
					cl_input.CL_ClientMovement_PlayerMove_Frame(s)
				elseif op == 1 then
					cl_input.CL_ClientMovement_PlayerMove(s)
				elseif op == 2 then
					cl_input.CL_ClientMovement_UpdateStatus(s)
				else
					rv = if cl_input.CL_ClientMovement_Unstick(s) then 1 else 0
				end
			end)
			pending = if ok then stateline(rv) else "LUAERROR\t" .. tostring(err)
		elseif kind == "R" then
			compare(line, c)
			-- resynchronise (a no-op when equal)
			setstate(c, 2)
			s.cmd.canjump = c[19] ~= "0"
		elseif kind == "RP" then
			nreplays += 1
			tcl.entities[1].state_current.origin = v3(c, 2)
			tcl.mvelocity[1] = v3(c, 5)
			tcl.movement_predicted = c[8] ~= "0"
			tcl.movement_replay = c[9] ~= "0"
			tcl.onground = c[10] ~= "0"
			tcls.demoplayback = c[11] ~= "0"
			tcls.signon = num(c[12])
			tcl.stats[0] = num(c[13])
			tcl.intermission = num(c[14])
			tcls.servermovesequence = num(c[15])
			for i = 1, client.CL_MAX_USERCMDS do
				tcl.movecmd[i] = client.usercmd_New()
			end
			pendinglabel = `line {lineno}: Replay`
			pendingop = "Replay"
		elseif kind == "Q" then
			local q = tcl.movecmd[num(c[2]) + 1]
			q.viewangles = v3(c, 3)
			q.forwardmove, q.sidemove, q.upmove = fb(c[6]), fb(c[7]), fb(c[8])
			q.frametime = db(c[9])
			q.msec = num(c[10])
			q.jump, q.canjump, q.crouch = c[11] ~= "0", c[12] ~= "0", c[13] ~= "0"
			q.sequence = num(c[14])
		elseif kind == "RR" then
			local ok, err = pcall(cl_input.CL_ClientMovement_Replay)
			if ok then
				local parts = {
					"RR",
					hv(tcl.movement_origin),
					hv(tcl.movement_velocity),
					b(tcl.onground),
					b(tcl.movement_predicted),
					b(tcl.movement_replay),
				}
				for i = 1, #c - 10 do
					table.insert(parts, b(tcl.movecmd[i].canjump))
				end
				pending = table.concat(parts, "\t")
			else
				pending = "LUAERROR\t" .. tostring(err)
			end
			compare(line, c)
		elseif kind == "END" then
			t.ok(ctx, true, "reached the end of the vector file")
		end
	end
	t.eq(ctx, nmismatch, 0, "mismatching results")
	local bad = {}
	for k, v in kinds do
		table.insert(bad, `{k} x{v}`)
	end
	table.sort(bad)
	for i = 1, math.min(#bad, 40) do
		print("  clmove_ref mismatch " .. bad[i])
	end
	print(`clmove_ref: {nstates} states, {nsteps} steps, {nreplays} replays, {nmismatch} mismatches`)

	client.cl, client.cls, host.cv = oldcl, oldcls, oldcv
	cvar.prvm_prog_list[1] = oldprog
	console.sink = oldsink
	cvar.reset()
end
