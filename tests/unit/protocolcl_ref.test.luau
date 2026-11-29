--!strict
-- The client readers of engine/protocol.luau against the release's protocol.c compiled unchanged
-- (tests/vectors/protocolcl.tsv, tools/testgen/protocolcl_vectors.sh): EntityFrame5_CL_ReadFrame of
-- EntityFrame5_WriteFrame sequences (lost / acked frames, small packets, stats) and of random and mutated frames,
-- EntityState5_ReadUpdate of EntityState5_WriteUpdate output, EntityState_ReadExtendBits + EntityState_ReadFields
-- of the DP1-4 EntityState_WriteUpdate output, EntityFrameQuake_ReadEntity / EntityFrameQuake_ISeeDeadEntities of
-- random Quake / Nehahra / DP1-4 updates. After every read the changed entities (all fields, floats by bits),
-- the read position, badread, Host_Error and the client counters must equal the C build's. The hooks mirror the
-- generator's stubs of CL_ExpandEntities (cl_main.c's), CL_MoveLerpEntityStates (logged), CL_NewFrameReceived
-- (latestframenums only) and CL_GetModelByIndex (the CM models).
local t = require("../_lib/t")
local common = require("../../engine/common")
local console = require("../../engine/console")
local f32 = require("../../engine/_port/f32")
local client = require("../../engine/client")
local protocol = require("../../engine/protocol")

local band, bor, bxor, bnot, lshift, rshift = bit32.band, bit32.bor, bit32.bxor, bit32.bnot, bit32.lshift, bit32.rshift
type State = protocol.entity_state_t

return function(ctx: t.Ctx)
	local MAX_EDICTS = protocol.MAX_EDICTS
	local defaultstate = protocol.defaultstate
	local LATESTFRAMENUMS = 32

	-- ---- helpers
	local function num(s: string): number
		return tonumber(s) :: number
	end
	local function fb(h: string): number
		return f32.frombits(tonumber(h, 16) :: number)
	end
	local dbuf = buffer.create(8)
	local function db(h: string): number
		buffer.writeu32(dbuf, 4, tonumber(string.sub(h, 1, 8), 16) :: number)
		buffer.writeu32(dbuf, 0, tonumber(string.sub(h, 9, 16), 16) :: number)
		return buffer.readf64(dbuf, 0)
	end
	local function fhex(x: number): string
		local u = f32.tobits(x)
		if band(u, 0x7F800000) == 0x7F800000 and band(u, 0x007FFFFF) ~= 0 then
			u = bor(u, 0x00400000)
		end
		return string.format("%08x", u)
	end
	local function dhex(x: number): string
		buffer.writef64(dbuf, 0, x)
		local hi, lo = buffer.readu32(dbuf, 4), buffer.readu32(dbuf, 0)
		if band(hi, 0x7FF00000) == 0x7FF00000 and (band(hi, 0x000FFFFF) ~= 0 or lo ~= 0) then
			hi = bor(hi, 0x00080000)
		end
		return string.format("%08x%08x", hi, lo)
	end
	local function mix(h: number, v: number): number
		h = bxor(h, v % 4294967296)
		h = bxor(h, lshift(h, 13))
		h = bxor(h, rshift(h, 17))
		h = bxor(h, lshift(h, 5))
		return h
	end
	local function frombytes(h: string): (buffer, number)
		if h == "-" then
			return buffer.create(0), 0
		end
		local n = #h // 2
		local b = buffer.create(n)
		for i = 0, n - 1 do
			buffer.writeu8(b, i, tonumber(string.sub(h, i * 2 + 1, i * 2 + 2), 16) :: number)
		end
		return b, n
	end
	local function lfn(list: { [number]: number }): string -- a 0-based LATESTFRAMENUMS list
		local p = table.create(LATESTFRAMENUMS)
		for i = 0, LATESTFRAMENUMS - 1 do
			p[i + 1] = tostring(list[i])
		end
		return table.concat(p, ",")
	end
	local function csv(list: { number }): string
		if #list == 0 then
			return "-"
		end
		local p = table.create(#list)
		for i, v in list do
			p[i] = tostring(v)
		end
		return table.concat(p, ",")
	end

	-- ---- entity state text (the generator's pc_text) and parsing
	local function stateText(s: State): string
		local p = {
			s.number,
			s.active,
			s.modelindex,
			s.frame,
			s.skin,
			s.effects,
			s.flags,
			s.alpha,
			s.scale,
			s.colormap,
			s.tagentity,
			s.tagindex,
			s.viewmodelforclient,
			s.exteriormodelforclient,
			s.traileffectnum,
			s.light[1],
			s.light[2],
			s.light[3],
			s.light[4],
			s.lightstyle,
			s.lightpflags,
			s.glowsize,
			s.glowcolor,
			s.colormod[1],
			s.colormod[2],
			s.colormod[3],
			s.glowmod[1],
			s.glowmod[2],
			s.glowmod[3],
			s.customizeentityforclient,
			s.specialvisibilityradius,
			s.nodrawtoclient,
			s.drawonlytoclient,
			s.internaleffects,
		} :: { any }
		for i = 1, #p do
			p[i] = string.format("%d", p[i])
		end
		for i = 1, 3 do
			table.insert(p, fhex(s.origin[i]))
		end
		for i = 1, 3 do
			table.insert(p, fhex(s.angles[i]))
		end
		for i = 1, 3 do
			table.insert(p, fhex(s.netcenter[i]))
		end
		table.insert(p, dhex(s.time))
		for i = 1, 4 do
			local g = s.framegroupblend[i]
			table.insert(p, string.format("%d", g.frame))
			table.insert(p, fhex(g.lerp))
			table.insert(p, dhex(g.start))
		end
		local sk = s.skeletonobject
		local id = if sk.model then sk.model.id else 0
		local count, h = -1, 0
		local rt = sk.relativetransforms
		if rt then
			count = #rt
			h = 2166136261
			for k = 1, count do
				local m = rt[k].m
				for r = 1, 4 do
					for c = 1, 4 do
						h = mix(h, f32.tobits(m[r][c]))
					end
				end
			end
		end
		table.insert(p, string.format("%d", id))
		table.insert(p, string.format("%d", count))
		table.insert(p, string.format("%08x", h))
		return "\t" .. table.concat(p, "\t")
	end
	local function textHash(s: State): number
		local str = stateText(s)
		local h = 2166136261
		for i = 1, #str do
			h = mix(h, string.byte(str, i))
		end
		return h
	end
	local function parseState(c: { string }, i: number): State
		local s = protocol.EntityState_New()
		s.number, s.active, s.modelindex, s.frame = num(c[i]), num(c[i + 1]), num(c[i + 2]), num(c[i + 3])
		s.skin, s.effects, s.flags, s.alpha = num(c[i + 4]), num(c[i + 5]), num(c[i + 6]), num(c[i + 7])
		s.scale, s.colormap, s.tagentity, s.tagindex = num(c[i + 8]), num(c[i + 9]), num(c[i + 10]), num(c[i + 11])
		s.viewmodelforclient, s.exteriormodelforclient = num(c[i + 12]), num(c[i + 13])
		s.traileffectnum = num(c[i + 14])
		s.light = { num(c[i + 15]), num(c[i + 16]), num(c[i + 17]), num(c[i + 18]) }
		s.lightstyle, s.lightpflags, s.glowsize, s.glowcolor =
			num(c[i + 19]), num(c[i + 20]), num(c[i + 21]), num(c[i + 22])
		s.colormod = { num(c[i + 23]), num(c[i + 24]), num(c[i + 25]) }
		s.glowmod = { num(c[i + 26]), num(c[i + 27]), num(c[i + 28]) }
		s.customizeentityforclient, s.specialvisibilityradius = num(c[i + 29]), num(c[i + 30])
		s.nodrawtoclient, s.drawonlytoclient, s.internaleffects = num(c[i + 31]), num(c[i + 32]), num(c[i + 33])
		s.origin = { fb(c[i + 34]), fb(c[i + 35]), fb(c[i + 36]) }
		s.angles = { fb(c[i + 37]), fb(c[i + 38]), fb(c[i + 39]) }
		s.netcenter = { fb(c[i + 40]), fb(c[i + 41]), fb(c[i + 42]) }
		s.time = db(c[i + 43])
		for k = 0, 3 do
			local g = s.framegroupblend[k + 1]
			g.frame, g.lerp, g.start = num(c[i + 44 + k * 3]), fb(c[i + 45 + k * 3]), db(c[i + 46 + k * 3])
		end
		-- (input states carry no skeleton: c[i + 56..58] = 0, -1, 0)
		return s
	end

	-- field by field equality (the generator's pc_same: floats and doubles by bits, the skeleton by identity)
	local function feq(a: number, b: number): boolean
		if a == b then
			return a ~= 0 or 1 / a == 1 / b
		end
		return a ~= a and b ~= b and f32.tobits(a) == f32.tobits(b)
	end
	local function deq(a: number, b: number): boolean
		if a == b then
			return a ~= 0 or 1 / a == 1 / b
		end
		return a ~= a and b ~= b and dhex(a) == dhex(b)
	end
	local function same(a: State, b: State): boolean
		if not deq(a.time, b.time) then
			return false
		end
		for i = 1, 3 do
			if
				not feq(a.netcenter[i], b.netcenter[i])
				or not feq(a.origin[i], b.origin[i])
				or not feq(a.angles[i], b.angles[i])
			then
				return false
			end
		end
		if
			a.effects ~= b.effects
			or a.customizeentityforclient ~= b.customizeentityforclient
			or a.number ~= b.number
			or a.modelindex ~= b.modelindex
			or a.frame ~= b.frame
			or a.tagentity ~= b.tagentity
			or a.specialvisibilityradius ~= b.specialvisibilityradius
			or a.viewmodelforclient ~= b.viewmodelforclient
			or a.exteriormodelforclient ~= b.exteriormodelforclient
			or a.nodrawtoclient ~= b.nodrawtoclient
			or a.drawonlytoclient ~= b.drawonlytoclient
			or a.traileffectnum ~= b.traileffectnum
		then
			return false
		end
		for i = 1, 4 do
			if a.light[i] ~= b.light[i] then
				return false
			end
		end
		if
			a.active ~= b.active
			or a.lightstyle ~= b.lightstyle
			or a.lightpflags ~= b.lightpflags
			or a.colormap ~= b.colormap
			or a.skin ~= b.skin
			or a.alpha ~= b.alpha
			or a.scale ~= b.scale
			or a.glowsize ~= b.glowsize
			or a.glowcolor ~= b.glowcolor
			or a.flags ~= b.flags
			or a.internaleffects ~= b.internaleffects
			or a.tagindex ~= b.tagindex
		then
			return false
		end
		for i = 1, 3 do
			if a.colormod[i] ~= b.colormod[i] or a.glowmod[i] ~= b.glowmod[i] then
				return false
			end
		end
		for i = 1, 4 do
			local x, y = a.framegroupblend[i], b.framegroupblend[i]
			if x.frame ~= y.frame or not feq(x.lerp, y.lerp) or not deq(x.start, y.start) then
				return false
			end
		end
		return a.skeletonobject.model == b.skeletonobject.model
			and a.skeletonobject.relativetransforms == b.skeletonobject.relativetransforms
	end
	local function copyState(s: State): State
		local c = protocol.EntityState_New()
		protocol.EntityState_Copy(c, s)
		return c
	end

	-- ---- the client and the hooks (the generator's stubs)
	local saved = {
		protocol = client.cls.protocol,
		servermovesequence = client.cls.servermovesequence,
		hooks = protocol.clhooks,
		msg = protocol.cl_message,
		sink = console.sink,
	}
	console.sink = function(_line: string) end
	-- cl.entities / entities_active / isquakeentity are empty proxies over these stores that log every index the
	-- readers touch: an entity the readers did not touch is unchanged, so only touched ones are compared (the
	-- generator compares all of them)
	local estore: { [number]: any } = {}
	local astore: { [number]: any } = {}
	local qstore: { [number]: any } = {}
	local touched: { [number]: boolean } = {}
	local function logged(store: { [number]: any }): any
		return setmetatable({}, {
			__index = function(_, k: number): any
				touched[k] = true
				return store[k]
			end,
			__newindex = function(_, k: number, v: any)
				touched[k] = true
				store[k] = v
			end,
		})
	end
	local clmodels: { [number]: any } = {}
	local lerps: { number } = {}
	local expands: { number } = {}
	protocol.clhooks = {
		CL_ExpandEntities = function(n: number)
			local cl = client.cl
			table.insert(expands, n)
			if n >= cl.max_entities then
				if n >= MAX_EDICTS then
					error(string.format("Host_Error: CL_ExpandEntities: num %d >= %d", n, MAX_EDICTS), 0)
				end
				local oldmaxentities = cl.max_entities
				cl.max_entities = band(n, bnot(255)) + 256
				for i = oldmaxentities, cl.max_entities - 1 do
					estore[i] = protocol.CL_NewEntity() -- (behind the access log: fresh entities are unchanged)
				end
			end
		end,
		CL_MoveLerpEntityStates = function(ent: any)
			table.insert(lerps, ent.state_current.number)
		end,
		CL_NewFrameReceived = function(n: number)
			local cl = client.cl
			cl.latestframenums[cl.latestframenumsposition] = n
			cl.latestframenumsposition = (cl.latestframenumsposition + 1) % LATESTFRAMENUMS
		end,
		CL_GetModelByIndex = function(modelindex: number): any
			return clmodels[modelindex]
		end,
	}
	local msg: common.SizeBuf = common.SZ_New(1)
	protocol.cl_message = msg
	local function setmsg(hex: string, start: number)
		local b, n = frombytes(hex)
		msg.data, msg.cursize, msg.maxsize = b, n, n
		msg.readcount, msg.badread = start, false
	end

	-- shadow copies of the entities after the previous report (the generator's pc_sh*)
	local shcur: { State } = {}
	local shprev: { State } = {}
	local shactive: { number } = {}
	local shquake: { number } = {}
	-- (a missing shadow is a fresh entity: defaultstate, inactive; the generator compares the entities past the
	-- previous num_entities with that, and the untouched ones before it are fresh too)
	local function snapshotEntity(e: number)
		local ent = estore[e]
		shcur[e + 1] = copyState(ent.state_current)
		shprev[e + 1] = copyState(ent.state_previous)
		shactive[e + 1] = if astore[e] then 1 else 0
		shquake[e + 1] = if qstore[e] then 1 else 0
	end
	local function reset(name: string)
		client.CL_ClearStruct(client.cl)
		local cl, cls = client.cl, client.cls
		estore, astore, qstore = {}, {}, {}
		cl.entities, cl.entities_active, cl.isquakeentity = logged(estore), logged(astore), logged(qstore)
		cls.protocol = protocol.Protocol_EnumForName(name)
		cls.servermovesequence = 0
		cl.max_entities = 256
		cl.num_entities = 1
		for i = 0, cl.max_entities - 1 do
			estore[i] = protocol.CL_NewEntity()
		end
		shcur, shprev, shactive, shquake = {}, {}, {}, {}
		table.clear(touched)
	end
	local function report(err: number): { string }
		local cl, cls = client.cl, client.cls
		local out = {}
		local list = {}
		for e in touched do
			if e >= 0 and e < cl.num_entities then
				table.insert(list, e)
			end
		end
		table.sort(list)
		table.clear(touched)
		for _, e in list do
			local ent = estore[e]
			local active = if astore[e] then 1 else 0
			local quake = if qstore[e] then 1 else 0
			if
				same(ent.state_current, shcur[e + 1] or defaultstate)
				and same(ent.state_previous, shprev[e + 1] or defaultstate)
				and active == (shactive[e + 1] or 0)
				and quake == (shquake[e + 1] or 0)
			then
				continue
			end
			table.insert(
				out,
				string.format("OE\t%d\t%d\t%d", e, active, quake)
					.. stateText(ent.state_current)
					.. string.format("\t%08x", textHash(ent.state_previous))
			)
			snapshotEntity(e)
		end
		table.insert(
			out,
			string.format(
				"OC\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t",
				err,
				msg.readcount or 0,
				if msg.badread then 1 else 0,
				cls.servermovesequence,
				cl.num_entities,
				cl.max_entities,
				cl.lastquakeentity,
				cl.latestframenumsposition
			)
				.. lfn(cl.latestframenums)
				.. "\t"
				.. csv(lerps)
				.. "\t"
				.. csv(expands)
		)
		table.clear(lerps)
		table.clear(expands)
		return out
	end

	-- ---- the vector file
	local counts = { I5 = 0, IQ = 0, ID = 0, IU = 0, IF = 0, OE = 0, err = 0 }
	local lineno = 0
	local reachedEnd = false
	local pending: { string } = {}
	local pendingAt = 1
	local pendingWhat = ""
	local function run(f: () -> ()): number
		local ok, e = pcall(f)
		if ok then
			return 0
		end
		local m = tostring(e)
		if string.sub(m, 1, 11) == "Host_Error:" or string.sub(m, 1, 10) == "Sys_Error:" then
			counts.err += 1
			return 1
		end
		t.ok(ctx, false, `line {lineno}: {pendingWhat}: Luau error {m}`)
		return 2
	end
	local function expectLines(lines: { string }, what: string)
		if pendingAt <= #pending then
			t.ok(
				ctx,
				false,
				`line {lineno}: {#pending - pendingAt + 1} expected lines of {pendingWhat} not in the C output`
			)
		end
		pending, pendingAt, pendingWhat = lines, 1, what
	end

	for line in string.gmatch(t.read("tests/vectors/protocolcl.tsv"), "[^\r\n]+") do
		lineno += 1
		local c = string.split(line, "\t")
		local kind = c[1]
		if kind == "OE" or kind == "OC" or kind == "OU" or kind == "OF" then
			if kind == "OE" then
				counts.OE += 1
			end
			local want = pending[pendingAt]
			pendingAt += 1
			t.eq(ctx, want, line, `line {lineno}: {kind} after {pendingWhat}`)
			continue
		end
		if pendingAt <= #pending then
			t.ok(ctx, false, `line {lineno}: {#pending - pendingAt + 1} more lines expected after {pendingWhat}`)
			pending, pendingAt = {}, 1
		end
		if kind == "CM" then
			for i = 2, #c - 1, 2 do
				clmodels[num(c[i])] = { id = num(c[i]), num_bones = num(c[i + 1]) }
			end
		elseif kind == "RESET" then
			reset(c[2])
		elseif kind == "PROTO" then
			client.cls.protocol = protocol.Protocol_EnumForName(c[2])
		elseif kind == "CLT" then
			local cl = protocol.CL_ProtocolFields()
			cl.time = db(c[2])
			cl.mtime[1] = db(c[3])
		elseif kind == "I5" then
			counts.I5 += 1
			pendingWhat = `EntityFrame5_CL_ReadFrame (line {lineno})`
			setmsg(c[3], num(c[2]))
			local err = run(protocol.EntityFrame5_CL_ReadFrame)
			expectLines(report(err), pendingWhat)
		elseif kind == "IQ" then
			counts.IQ += 1
			pendingWhat = `EntityFrameQuake_ReadEntity (line {lineno})`
			setmsg(c[3], 0)
			local bits = num(c[2])
			local err = run(function()
				protocol.EntityFrameQuake_ReadEntity(bits)
			end)
			expectLines(report(err), pendingWhat)
		elseif kind == "ID" then
			counts.ID += 1
			pendingWhat = `EntityFrameQuake_ISeeDeadEntities (line {lineno})`
			local err = run(protocol.EntityFrameQuake_ISeeDeadEntities)
			expectLines(report(err), pendingWhat)
		elseif kind == "IU" then
			counts.IU += 1
			pendingWhat = `EntityState5_ReadUpdate (line {lineno})`
			local number = num(c[2])
			setmsg(c[4], num(c[3]))
			local s = parseState(c, 5)
			local err = run(function()
				protocol.EntityState5_ReadUpdate(s, number)
			end)
			expectLines({
				string.format("OU\t%d\t%d\t%d", err, msg.readcount or 0, if msg.badread then 1 else 0) .. stateText(s),
			}, pendingWhat)
		elseif kind == "IF" then
			counts.IF += 1
			pendingWhat = `EntityState_ReadFields (line {lineno})`
			setmsg(c[3], num(c[2]))
			local s = parseState(c, 4)
			local bits = 0
			local err = run(function()
				bits = protocol.EntityState_ReadExtendBits()
				protocol.EntityState_ReadFields(s, bits)
			end)
			expectLines({
				string.format("OF\t%d\t%d\t%d\t%d", err, bits, msg.readcount or 0, if msg.badread then 1 else 0)
					.. stateText(s),
			}, pendingWhat)
		elseif kind == "END" then
			reachedEnd = true
		elseif kind == "UNEXPECTED" then
			t.ok(ctx, false, `line {lineno}: the C reference failed outside a case: {line}`)
		end
	end
	t.ok(ctx, pendingAt > #pending, "the C output ends early")
	t.ok(ctx, reachedEnd, "reached the end of the vector file")
	t.ok(
		ctx,
		counts.I5 >= 1000 and counts.IQ >= 1500 and counts.ID >= 100 and counts.IU >= 2000 and counts.IF >= 2000,
		"vector counts"
	)
	print(
		string.format(
			"protocolcl_ref: %d I5, %d IQ, %d ID, %d IU, %d IF reads, %d changed entities, %d Host_Error/Sys_Error",
			counts.I5,
			counts.IQ,
			counts.ID,
			counts.IU,
			counts.IF,
			counts.OE,
			counts.err
		)
	)

	-- ---- restore
	client.CL_ClearStruct(client.cl)
	client.cls.protocol = saved.protocol
	client.cls.servermovesequence = saved.servermovesequence
	protocol.clhooks = saved.hooks
	protocol.cl_message = saved.msg
	console.sink = saved.sink
end
