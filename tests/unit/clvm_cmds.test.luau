--!strict
-- The client builtins (engine/clvm_cmds.luau, clvm_cmds.c @xonotic-v0.8.6) on a synthetic client prog: the table
-- against the C table text, getstat*, the Read* builtins on a crafted cl_message, setproperty / getproperty for every
-- VF_*, setmodel / setsize / setorigin, the hook dispatch of a drawing and a particle builtin, and error paths.
-- cl_collision.luau is replaced by a recording fake through clvm_cmds.lazymods (it is being ported elsewhere).
local t = require("../_lib/t")
local client = require("../../engine/client")
local clvm_cmds = require("../../engine/clvm_cmds")
local common = require("../../engine/common")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local f32 = require("../../engine/_port/f32")
local matrixlib = require("../../engine/matrixlib")
local netconn = require("../../engine/netconn")
local prvm_cmds = require("../../engine/prvm_cmds")
local prvm_edict = require("../../engine/prvm_edict")
local cl_parse = require("../../engine/cl_parse")

local R = f32.round
local OFS_RETURN, OFS_PARM0 = 1, 4

return function(ctx: t.Ctx)
	local oldsink = console.sink
	local lines: { string } = {}
	console.sink = function(line: string)
		table.insert(lines, line)
	end
	local oldprog1 = cvar.prvm_prog_list[1]
	local oldcoll = clvm_cmds.lazymods.cl_collision
	local oldcsprogs = clvm_cmds.lazymods.csprogs
	clvm_cmds.lazymods.csprogs = false -- (the local r_refdef tables; csprogs.luau is tested on its own)
	local B = clvm_cmds.builtins

	-- 1. the table: numbers and names against the C source (if present), every non-NULL entry callable
	do
		local ok, src = pcall(t.read, "work/source/Xonotic/source/darkplaces/clvm_cmds.c")
		if ok then
			local body = string.match(src, "prvm_builtin_t vm_cl_builtins%[%] = {(.-)\n};")
			local items = {}
			if body then
				body = string.gsub(body, "//[^\n]*", "")
				for item in string.gmatch(body .. ",", "%s*([%w_]+)%s*,") do
					table.insert(items, item)
				end
			end
			t.eq(ctx, #items, 644, "C table has 644 entries")
			t.eq(ctx, clvm_cmds.numbuiltins, #items, "numbuiltins = vm_cl_numbuiltins")
			local bad = 0
			for i, name in items do
				local n = i - 1
				if name == "NULL" then
					if B[n] ~= nil or clvm_cmds.names[n] ~= nil then
						bad += 1
					end
				elseif clvm_cmds.names[n] ~= name or type(B[n]) ~= "function" then
					bad += 1
				end
			end
			t.eq(ctx, bad, 0, "every entry matches the C table (NULL = nil, else the named function)")
		else
			t.eq(ctx, clvm_cmds.numbuiltins, 644, "numbuiltins (pinned)")
		end
		-- a pinned spread
		local pinned = {
			[1] = "VM_CL_makevectors",
			[2] = "VM_CL_setorigin",
			[19] = "VM_precache_sound",
			[48] = "VM_CL_particle",
			[90] = "VM_CL_tracebox",
			[263] = "VM_CL_skel_create",
			[303] = "VM_CL_R_SetView",
			[309] = "VM_CL_R_SetView",
			[322] = "VM_drawpic",
			[330] = "VM_CL_getstatf",
			[360] = "VM_CL_ReadByte",
			[367] = "VM_CL_ReadFloat",
			[443] = "VM_CL_setattachment",
			[501] = "VM_CL_ReadPicture",
			[504] = "VM_CL_GetEntity",
			[531] = "VM_CL_setpause",
			[638] = "VM_CL_RotateMoves",
			[640] = "VM_CL_V_CalcRefdef",
			[642] = "VM_coverage",
		}
		for n, name in pinned do
			t.eq(ctx, clvm_cmds.names[n], name, "#" .. n)
		end
		t.eq(ctx, B[0], nil, "#0 NULL")
		t.eq(ctx, B[17], nil, "#17 NULL (checkclient)")
		t.eq(ctx, B[643], nil, "#643 NULL")
		t.ok(ctx, B[303] == B[309], "#303 and #309 are the same function")
		local stubs = {}
		for n in clvm_cmds.stubs do
			table.insert(stubs, n)
		end
		t.eq(ctx, #stubs, 0, "no NOT YET PORTED stub left in the table")
	end

	-- the synthetic client prog
	local FIELDS = {
		{ "modelindex", 1 },
		{ "model", 1 },
		{ "origin", 3 },
		{ "angles", 3 },
		{ "velocity", 3 },
		{ "avelocity", 3 },
		{ "mins", 3 },
		{ "maxs", 3 },
		{ "size", 3 },
		{ "absmin", 3 },
		{ "absmax", 3 },
		{ "solid", 1 },
		{ "flags", 1 },
		{ "chain", 1 },
		{ "skin", 1 },
		{ "frame", 1 },
		{ "scale", 1 },
		{ "renderflags", 1 },
		{ "drawmask", 1 },
		{ "tag_entity", 1 },
		{ "tag_index", 1 },
		{ "groundentity", 1 },
		{ "gravity", 1 },
		{ "pmove_flags", 1 },
		{ "view_ofs", 3 },
		{ "enemy", 1 },
	}
	local GLOBALS = {
		{ "self", 1 },
		{ "time", 1 },
		{ "v_forward", 3 },
		{ "v_right", 3 },
		{ "v_up", 3 },
		{ "trace_allsolid", 1 },
		{ "trace_startsolid", 1 },
		{ "trace_fraction", 1 },
		{ "trace_inwater", 1 },
		{ "trace_inopen", 1 },
		{ "trace_endpos", 3 },
		{ "trace_plane_normal", 3 },
		{ "trace_plane_dist", 1 },
		{ "trace_ent", 1 },
		{ "trace_dpstartcontents", 1 },
		{ "trace_dphitcontents", 1 },
		{ "trace_dphitq3surfaceflags", 1 },
		{ "trace_dphittexturename", 1 },
		{ "trace_networkentity", 1 },
		{ "input_angles", 3 },
		{ "input_buttons", 1 },
		{ "input_movevalues", 3 },
		{ "input_timelength", 1 },
		{ "pmove_mins", 3 },
		{ "pmove_maxs", 3 },
		{ "drawfont", 1 },
		{ "drawfontscale", 3 },
	}
	local prog: any = prvm_edict.NewProg("client")
	prog.fieldofs_cache, prog.globalofs_cache = {}, {}
	local n = 0
	for _, f in FIELDS do
		prog.fieldofs_cache[f[1]] = n
		n += f[2]
	end
	prog.entityfields = n
	n = 28
	for _, g in GLOBALS do
		prog.globalofs_cache[g[1]] = n
		n += g[2]
	end
	prog.numglobals = n
	prog.globals = buffer.create(n * 4)
	prog.max_edicts = 64
	prog.reserved_edicts = 0
	prog.limit_edicts = 512
	prog.error_cmd = function(msg: string)
		error("error_cmd: " .. msg, 0)
	end
	prvm_edict.PRVM_MEM_Alloc(prog)
	cvar.prvm_prog_list[1] = prog

	-- the fake cl_collision: records the calls
	local linked: { number } = {}
	local lasttrace: any = nil
	local fakecoll = {
		CL_LinkEdict = function(e: number)
			table.insert(linked, e)
		end,
		CL_GenericHitSuperContentsMask = function(_e: number?): number
			return 0x21
		end,
		CL_TraceLine = function(...: any): any
			lasttrace = table.pack(...)
			local tr: any = {
				allsolid = false,
				startsolid = false,
				inwater = false,
				inopen = true,
				fraction = 0.5,
				endpos = { 1, 2, 3 },
				plane = { normal = { 0, 0, 1 }, dist = 3 },
				ent = nil,
				startsupercontents = 0,
				hitsupercontents = 1,
				hitq3surfaceflags = 0,
			}
			local holder = select(11, ...)
			if holder then
				holder[1] = 7
			end
			return tr
		end,
		CL_GetModelByIndex = function(i: number): any
			return cl_parse.CL_GetModelByIndex(i)
		end,
		CL_GetModelFromEdict = function(ed: number): any
			if prog.ed_free[ed] then
				return nil
			end
			-- modelindex is field 0
			local x = buffer.readf32(prog.edictsfields, (ed * prog.entityfields) * 4)
			return cl_parse.CL_GetModelByIndex(if x < 0 then math.ceil(x) else math.floor(x))
		end,
	}
	clvm_cmds.lazymods.cl_collision = fakecoll

	local function OF(f: string): number
		return prvm_edict.FieldOfs(prog, f)
	end
	local function F(e: number, f: string): number
		return buffer.readf32(prog.edictsfields, (e * prog.entityfields + OF(f)) * 4)
	end
	local function I(e: number, f: string): number
		return buffer.readi32(prog.edictsfields, (e * prog.entityfields + OF(f)) * 4)
	end
	local function V(e: number, f: string): { number }
		local o = (e * prog.entityfields + OF(f)) * 4
		local b = prog.edictsfields
		return { buffer.readf32(b, o), buffer.readf32(b, o + 4), buffer.readf32(b, o + 8) }
	end
	local function setF(e: number, f: string, v: number)
		buffer.writef32(prog.edictsfields, (e * prog.entityfields + OF(f)) * 4, v)
	end
	local function vs(v: { number }): string
		return `{v[1]} {v[2]} {v[3]}`
	end
	local function GO(g: string): number
		return prog.globalofs_cache[g]
	end
	local function GF(g: string): number
		return buffer.readf32(prog.globals, GO(g) * 4)
	end
	local function GV(g: string): { number }
		local o = GO(g) * 4
		return {
			buffer.readf32(prog.globals, o),
			buffer.readf32(prog.globals, o + 4),
			buffer.readf32(prog.globals, o + 8),
		}
	end
	local function setGV(g: string, v: { number })
		local o = GO(g) * 4
		buffer.writef32(prog.globals, o, v[1])
		buffer.writef32(prog.globals, o + 4, v[2])
		buffer.writef32(prog.globals, o + 8, v[3])
	end
	local function pV(i: number, v: { number })
		local o = (OFS_PARM0 + 3 * i) * 4
		buffer.writef32(prog.globals, o, v[1])
		buffer.writef32(prog.globals, o + 4, v[2])
		buffer.writef32(prog.globals, o + 8, v[3])
	end
	local function pF(i: number, v: number)
		buffer.writef32(prog.globals, (OFS_PARM0 + 3 * i) * 4, v)
	end
	local function pI(i: number, v: number)
		buffer.writei32(prog.globals, (OFS_PARM0 + 3 * i) * 4, v)
	end
	local function pS(i: number, s: string)
		pI(i, prvm_edict.PRVM_SetTempString(prog, s))
	end
	local function retF(): number
		return buffer.readf32(prog.globals, OFS_RETURN * 4)
	end
	local function retI(): number
		return buffer.readi32(prog.globals, OFS_RETURN * 4)
	end
	local function retV(): { number }
		return {
			buffer.readf32(prog.globals, OFS_RETURN * 4),
			buffer.readf32(prog.globals, OFS_RETURN * 4 + 4),
			buffer.readf32(prog.globals, OFS_RETURN * 4 + 8),
		}
	end
	local function retS(): string
		return prvm_edict.PRVM_GetString(prog, retI())
	end
	local function call(num: number, argc: number): (boolean, any)
		prog.argc = argc
		return pcall(B[num], prog)
	end
	local function lastline(): string
		return lines[#lines] or ""
	end

	client.CL_ClearStruct(client.cl)
	local cl = client.cl

	-- 2. getstatf / getstati / getstats (#330-#332)
	do
		local fb = buffer.create(4)
		buffer.writef32(fb, 0, R(12.75))
		cl.stats[40] = buffer.readi32(fb, 0)
		pF(0, 40)
		call(330, 1)
		t.eq(ctx, retF(), R(12.75), "getstatf: the float of the int's bits")
		cl.stats[41] = -123456
		pF(0, 41)
		call(331, 1)
		t.eq(ctx, retF(), -123456, "getstati: whole int")
		cl.stats[42] = 0x00F0A5 -- bits
		pF(0, 42)
		pF(1, 4)
		pF(2, 4)
		call(331, 3)
		t.eq(ctx, retF(), 0xA, "getstati: bits 4..7")
		pF(1, 7)
		call(331, 2)
		t.eq(ctx, retF(), 1, "getstati: one bit (7)")
		cl.stats[43] = -1
		pF(0, 43)
		pF(1, 24)
		pF(2, 8)
		call(331, 3)
		t.eq(ctx, retF(), 255, "getstati: top byte of -1, unsigned shift")
		pF(0, 256)
		buffer.writef32(prog.globals, OFS_RETURN * 4, 99)
		call(331, 1)
		t.eq(ctx, lastline(), "VM_CL_getstati: index>=MAX_CL_STATS or index<0", "getstati: range warning")
		t.eq(ctx, retF(), 99, "getstati: return untouched on a bad index")
		-- "abcdefg" in stats 50.. (little endian)
		cl.stats[50] = string.byte("a")
			+ string.byte("b") * 256
			+ string.byte("c") * 65536
			+ string.byte("d") * 16777216
		cl.stats[51] = string.byte("e") + string.byte("f") * 256 + string.byte("g") * 65536
		pF(0, 50)
		call(332, 1)
		t.eq(ctx, retS(), "abcdefg", "getstats: bytes up to the NUL")
		pF(0, 253)
		call(332, 1)
		t.eq(ctx, retI(), 0, "getstats: index > MAX_CL_STATS-4 -> null string")
		t.ok(ctx, not (call(330, 2)), "getstatf: parameter count checked")
		t.ok(ctx, not (call(331, 4)), "getstati: parameter count range checked")
	end

	-- 3. Read* (#360-#367) on a crafted cl_message, and reading past the end
	do
		local m = netconn.cl_message
		common.SZ_Clear(m)
		common.MSG_WriteByte(m, 200)
		common.MSG_WriteChar(m, -5)
		common.MSG_WriteShort(m, -1234)
		common.MSG_WriteLong(m, 70000)
		common.MSG_WriteFloat(m, R(3.25))
		common.MSG_WriteString(m, "hello")
		client.cls.protocol = common.PROTOCOL.DARKPLACES7
		common.MSG_WriteCoord(m, R(17.5), client.cls.protocol)
		common.MSG_WriteAngle(m, 90, client.cls.protocol)
		common.MSG_BeginReading(m)
		call(360, 0)
		t.eq(ctx, retF(), 200, "ReadByte")
		call(361, 0)
		t.eq(ctx, retF(), -5, "ReadChar")
		call(362, 0)
		t.eq(ctx, retF(), -1234, "ReadShort")
		call(363, 0)
		t.eq(ctx, retF(), 70000, "ReadLong")
		call(367, 0)
		t.eq(ctx, retF(), R(3.25), "ReadFloat")
		call(366, 0)
		t.eq(ctx, retS(), "hello", "ReadString (tempstring)")
		call(364, 0)
		t.eq(ctx, retF(), R(17.5), "ReadCoord (cls.protocol)")
		call(365, 0)
		t.eq(ctx, retF(), 90, "ReadAngle (cls.protocol)")
		call(360, 0)
		t.eq(ctx, retF(), -1, "ReadByte past the end: -1")
		t.eq(ctx, m.badread, true, "badread set")
		call(363, 0)
		t.eq(ctx, retF(), -1, "ReadLong past the end: -1")
		t.ok(ctx, not (call(360, 1)), "ReadByte: parameter count checked")
		-- ReadPicture: name, size 3, three bytes (no renderer: read as the jpeg)
		common.SZ_Clear(m)
		common.MSG_WriteString(m, "gfx/pic")
		common.MSG_WriteShort(m, 3)
		common.MSG_WriteByte(m, 1)
		common.MSG_WriteByte(m, 2)
		common.MSG_WriteByte(m, 3)
		common.MSG_WriteByte(m, 77)
		common.MSG_BeginReading(m)
		call(501, 0)
		t.eq(ctx, retS(), "gfx/pic", "ReadPicture returns the name")
		call(360, 0)
		t.eq(ctx, retF(), 77, "ReadPicture consumed exactly the picture bytes")
		common.SZ_Clear(m)
		common.MSG_BeginReading(m)
	end

	-- 4. setproperty / getproperty (#303 / #309) round trips for every VF_*
	do
		clvm_cmds.reset()
		local function set(c: number, v: any, v2: { number }?): number
			pF(0, c)
			if type(v) == "table" then
				pV(1, v)
			else
				pF(1, v)
			end
			if v2 then
				pV(2, v2)
			end
			call(303, if v2 then 3 else 2)
			return retF()
		end
		local function getf(c: number): number
			pF(0, c)
			call(309, 1)
			return retF()
		end
		local function getv(c: number): string
			pF(0, c)
			call(309, 1)
			return vs(retV())
		end
		t.eq(ctx, set(1, { 10.7, 20.2, 0 }), 1, "VF_MIN set returns 1")
		t.eq(ctx, getv(1), "10 20 0", "VF_MIN (int)")
		set(2, 33.9)
		t.eq(ctx, getf(2), 33, "VF_MIN_X")
		set(3, 44.1)
		t.eq(ctx, getf(3), 44, "VF_MIN_Y")
		set(4, { 640.5, 480.5, 0 })
		t.eq(ctx, getv(4), "640 480 0", "VF_SIZE")
		set(5, 800)
		t.eq(ctx, getf(5), 800, "VF_SIZE_X")
		set(6, 600)
		t.eq(ctx, getf(6), 600, "VF_SIZE_Y")
		set(7, { 1, 2, 0 }, { 300, 200, 0 })
		t.eq(ctx, getv(1) .. "/" .. getv(4), "1 2 0/300 200 0", "VF_VIEWPORT sets min and size")
		buffer.writef32(prog.globals, OFS_RETURN * 4, 55)
		pF(0, 7)
		call(309, 1)
		t.eq(
			ctx,
			lastline(),
			"VM_CL_R_GetView : VF_VIEWPORT can't be retrieved, use VF_MIN/VF_SIZE instead",
			"get VF_VIEWPORT warns"
		)
		t.eq(ctx, retF(), 55, "get VF_VIEWPORT leaves the return value")
		set(8, { 90, 73.75, 0 })
		t.eq(ctx, getv(8), `90 {R(73.75)} 0`, "VF_FOV (ortho)")
		t.eq(
			ctx,
			clvm_cmds.r_refdef().view.frustum_x,
			R(require("../../engine/_port/libm").tan(90 * math.pi / 360)),
			"VF_FOV frustum_x = tan"
		)
		set(9, 100)
		t.eq(ctx, getf(9), 100, "VF_FOVX")
		set(10, 80)
		t.eq(ctx, getf(10), 80, "VF_FOVY")
		set(11, { 1, 2, 3 })
		t.eq(ctx, getv(11), "1 2 3", "VF_ORIGIN")
		t.eq(ctx, clvm_cmds.r_refdef().view.matrix.m[1][4], 1, "VF_ORIGIN recalcs the view matrix")
		set(12, 4)
		set(13, 5)
		set(14, 6)
		t.eq(ctx, `{getf(12)} {getf(13)} {getf(14)}`, "4 5 6", "VF_ORIGIN_X/Y/Z")
		set(15, { 10, 20, 30 })
		t.eq(ctx, getv(15), "10 20 30", "VF_ANGLES")
		set(16, 1)
		set(17, 2)
		set(18, 3)
		t.eq(ctx, `{getf(16)} {getf(17)} {getf(18)}`, "1 2 3", "VF_ANGLES_X/Y/Z")
		set(19, 1)
		t.eq(ctx, getf(19), 0, "VF_DRAWWORLD: r_drawworld unregistered (no renderer) -> 0")
		set(20, 1)
		t.eq(ctx, getf(20), 1, "VF_DRAWENGINESBAR")
		set(21, 1)
		t.eq(ctx, getf(21), 1, "VF_DRAWCROSSHAIR")
		set(33, { 7, 8, 9 })
		t.eq(ctx, getv(33), "7 8 9", "VF_CL_VIEWANGLES")
		t.eq(ctx, vs(cl.viewangles), "7 8 9", "VF_CL_VIEWANGLES writes cl.viewangles")
		set(34, 1)
		set(35, 2)
		set(36, 3)
		t.eq(ctx, `{getf(34)} {getf(35)} {getf(36)}`, "1 2 3", "VF_CL_VIEWANGLES_X/Y/Z")
		set(200, 1)
		t.eq(ctx, getf(200), 1, "VF_PERSPECTIVE")
		set(201, 0)
		t.eq(ctx, getf(201), 1, "VF_CLEARSCREEN 0 -> isoverlay")
		set(201, 1)
		t.eq(ctx, getf(201), 0, "VF_CLEARSCREEN 1 -> not overlay")
		set(202, R(0.25))
		t.eq(ctx, getf(202), R(0.25), "VF_FOG_DENSITY")
		set(203, { R(0.1), R(0.2), R(0.3) })
		t.eq(ctx, getv(203), `{R(0.1)} {R(0.2)} {R(0.3)}`, "VF_FOG_COLOR")
		set(204, R(0.5))
		set(205, R(0.6))
		set(206, R(0.7))
		pF(0, 204)
		call(309, 1)
		t.eq(ctx, retV()[1], R(0.5), "VF_FOG_COLOR_R (in [0])")
		pF(0, 205)
		call(309, 1)
		t.eq(ctx, retV()[2], R(0.6), "VF_FOG_COLOR_G (in [1])")
		pF(0, 206)
		call(309, 1)
		t.eq(ctx, retV()[3], R(0.7), "VF_FOG_COLOR_B (in [2])")
		for c = 207, 211 do
			set(c, c + R(0.5))
			t.eq(ctx, getf(c), c + R(0.5), "VF_FOG_* " .. c)
		end
		clvm_cmds.r_refdef().view.ismain = true
		t.eq(ctx, set(400, 0), 1, "VF_MAINVIEW set: returns 1 (quirk)")
		t.eq(ctx, getf(400), 1, "VF_MAINVIEW get")
		set(401, R(0.75))
		t.eq(ctx, getf(401), R(0.75), "VF_MINFPS_QUALITY")
		t.eq(ctx, set(999, 1), 0, "unknown property: set returns 0")
		t.eq(ctx, lastline(), "VM_CL_R_SetView : unknown parm 999", "unknown property warns")
		t.eq(ctx, getf(999), 0, "unknown property: get returns 0")
		t.ok(ctx, not (call(303, 4)), "setproperty: parameter count range checked")
		-- clearscene restores the original view
		clvm_cmds.csqc_original_view().x = 5
		call(300, 0)
		t.eq(ctx, getf(2), 5, "clearscene restores csqc_original_r_refdef_view")
		t.eq(ctx, clvm_cmds.r_refdef().scene.numentities, 0, "clearscene: no entities")
	end

	-- 5. setmodel / setsize / setorigin
	do
		local mdl = { name = "models/a.md3", normalmins = { -8, -8, -8 }, normalmaxs = { 8, 8, 24 } }
		local csqcmdl = { name = "models/b.md3", normalmins = { -1, -2, -3 }, normalmaxs = { 1, 2, 3 } }
		cl.model_precache[5] = mdl
		clvm_cmds.csqcstate().csqc_model_precache[0] = csqcmdl
		local e = prvm_edict.PRVM_ED_Alloc(prog)
		table.clear(linked)
		pI(0, e)
		pS(1, "models/a.md3")
		t.ok(ctx, (call(3, 2)), "setmodel runs")
		t.eq(ctx, F(e, "modelindex"), 5, "setmodel: modelindex of the server precache")
		t.eq(ctx, prvm_edict.PRVM_GetString(prog, I(e, "model")), "models/a.md3", "setmodel: model string")
		t.eq(ctx, vs(V(e, "mins")) .. "/" .. vs(V(e, "size")), "-8 -8 -8/16 16 32", "setmodel: setsize from the model")
		t.ok(ctx, #linked >= 1 and linked[1] == e, "setmodel links the edict")
		pS(1, "models/b.md3")
		call(3, 2)
		t.eq(ctx, F(e, "modelindex"), -1, "setmodel: csqc precache -> -(i+1)")
		pS(1, "models/missing.md3")
		call(3, 2)
		t.eq(ctx, F(e, "modelindex"), 0, "setmodel: not precached -> 0")
		t.eq(ctx, vs(V(e, "maxs")), "0 0 0", "setmodel: not precached -> zero size")
		t.eq(ctx, lastline(), "setmodel: model 'models/missing.md3' not precached", "setmodel: warning")
		-- setsize
		table.clear(linked)
		pI(0, e)
		pV(1, { R(-1.5), -2, -3 })
		pV(2, { R(1.25), 2, 3 })
		t.ok(ctx, (call(4, 3)), "setsize runs")
		t.eq(ctx, vs(V(e, "size")), `{R(R(1.25) - R(-1.5))} 4 6`, "setsize: size = max - min (float)")
		t.eq(ctx, #linked, 2, "setsize links twice (quirk kept)")
		pV(1, { 1, 0, 0 })
		pV(2, { 0, 0, 0 })
		local ok, err = call(4, 3)
		t.ok(
			ctx,
			not ok and string.find(tostring(err), "backwards mins/maxs", 1, true) ~= nil,
			"setsize: backwards -> error"
		)
		pI(0, 0)
		call(4, 3)
		t.eq(ctx, lastline(), "setsize: can not modify world entity", "setsize: world refused")
		-- setorigin
		table.clear(linked)
		pI(0, e)
		pV(1, { R(100.3), -7, 8 })
		prog.ed_mark = { [e] = -1 }
		call(2, 2)
		t.eq(ctx, vs(V(e, "origin")), `{R(100.3)} -7 8`, "setorigin: origin")
		t.eq(ctx, prog.ed_mark[e], -2, "setorigin: mark caught")
		t.eq(ctx, linked[1], e, "setorigin links")
		local e2 = prvm_edict.PRVM_ED_Alloc(prog)
		prvm_edict.PRVM_ED_Free(prog, e2)
		pI(0, e2)
		call(2, 2)
		t.eq(ctx, lastline(), "setorigin: can not modify free entity", "setorigin: free refused")
		t.ok(ctx, not (call(2, 3)), "setorigin: parameter count checked")
		-- setmodelindex / modelnameforindex
		pI(0, e)
		pF(1, 5)
		call(333, 2)
		t.eq(ctx, F(e, "modelindex"), 5, "setmodelindex")
		pF(0, 5)
		call(334, 1)
		t.eq(ctx, retS(), "models/a.md3", "modelnameforindex")
		pF(0, 6)
		call(334, 1)
		t.eq(ctx, retI(), 0, "modelnameforindex: no model -> null")
		-- traceline through the fake cl_collision: arguments and globals
		pV(0, { 1, 2, 3 })
		pV(1, { 4, 5, 6 })
		pF(2, 1) -- MOVE_NOMONSTERS
		pI(3, e)
		call(16, 4)
		t.eq(ctx, lasttrace[3], 1, "traceline: move type")
		t.eq(ctx, lasttrace[4], e, "traceline: passedict")
		t.eq(ctx, lasttrace[5], 0x21, "traceline: CL_GenericHitSuperContentsMask")
		t.eq(
			ctx,
			tostring(lasttrace[9]) .. tostring(lasttrace[10]),
			"truefalse",
			"traceline: hitnetwork brush / players"
		)
		t.eq(ctx, GF("trace_fraction"), 0.5, "traceline: trace_fraction")
		t.eq(ctx, GF("trace_networkentity"), 7, "traceline: trace_networkentity")
		pV(0, { 0 / 0, 0, 0 })
		local ok2, err2 = call(16, 4)
		t.ok(
			ctx,
			not ok2 and string.find(tostring(err2), "NAN errors detected in traceline", 1, true) ~= nil,
			"traceline: NaN error"
		)
		t.ok(ctx, not (call(16, 5)), "traceline: exactly 4 parameters")
	end

	-- 6. hook dispatch: a drawing builtin (drawstring #321) and a particle builtin (pointparticles #337)
	do
		local got: any = nil
		prvm_cmds.hooks.DrawQ_String_Scale = function(...: any)
			got = table.pack(...)
		end
		pV(0, { 10, 20, 0 })
		pS(1, "hi there")
		pV(2, { 8, 9, 0 })
		pV(3, { R(0.5), R(0.25), 1 })
		pF(4, R(0.75))
		pF(5, 1)
		call(321, 6)
		t.ok(ctx, got ~= nil, "drawstring calls DrawQ_String_Scale")
		if got then
			t.eq(
				ctx,
				`{got[1]} {got[2]} {got[3]} {got[5]} {got[6]} {got[9]} {got[10]} {got[11]} {got[12]} {got[13]}`,
				`10 20 hi there 8 9 {R(0.5)} {R(0.25)} 1 {R(0.75)} 1`,
				"drawstring: the hook gets the QC arguments"
			)
			t.eq(ctx, `{got[7]} {got[8]}`, "1 1", "drawstring: drawfontscale 0 -> 1, 1")
		end
		t.eq(ctx, retF(), 1, "drawstring returns 1")
		pF(5, 9)
		call(321, 6)
		t.eq(ctx, retF(), -2, "drawstring: bad flag -> -2")
		prvm_cmds.hooks.DrawQ_String_Scale = nil

		local pgot: any = nil
		local old = cl_parse.hooks.CL_ParticleEffect
		cl_parse.hooks.CL_ParticleEffect = function(...: any)
			pgot = table.pack(...)
		end
		pF(0, 12)
		pV(1, { 1, 2, 3 })
		pV(2, { 4, 5, 6 })
		pF(3, R(2.5))
		pF(4, 7)
		call(337, 5)
		t.ok(ctx, pgot ~= nil, "pointparticles calls cl_parse.hooks.CL_ParticleEffect")
		if pgot then
			t.eq(
				ctx,
				`{pgot[1]} {pgot[2]} {vs(pgot[3])} {vs(pgot[4])} {vs(pgot[5])} {vs(pgot[6])} {pgot[7]} {pgot[8]}`,
				`12 {R(2.5)} 1 2 3 1 2 3 4 5 6 4 5 6 nil 7`,
				"pointparticles: the hook gets the QC arguments"
			)
		end
		pgot = nil
		pF(0, -1)
		call(337, 4)
		t.eq(ctx, pgot, nil, "pointparticles: negative effect -> no call")
		cl_parse.hooks.CL_ParticleEffect = old
	end

	-- 7. a few more pure-state builtins
	do
		-- makevectors
		pV(0, { 0, 90, 0 })
		call(1, 1)
		t.eq(ctx, math.floor(GV("v_forward")[2] + 0.5), 1, "makevectors: v_forward of yaw 90")
		-- getinputstate
		cl.movecmd[3].sequence = 42
		cl.movecmd[3].forwardmove = 200
		cl.movecmd[3].buttons = 3
		cl.playerstandmins = { -16, -16, -24 }
		pF(0, 42)
		call(345, 1)
		t.eq(ctx, retF(), 1, "getinputstate: found")
		t.eq(ctx, GV("input_movevalues")[1], 200, "getinputstate: input_movevalues")
		t.eq(ctx, GF("input_buttons"), 3, "getinputstate: input_buttons")
		t.eq(ctx, vs(GV("pmove_mins")), "-16 -16 -24", "getinputstate: stand mins")
		pF(0, 43)
		call(345, 1)
		t.eq(ctx, retF(), 0, "getinputstate: not found")
		-- setpause / setsensitivityscale
		pF(0, 1)
		call(531, 1)
		t.eq(ctx, cl.csqc_paused, true, "setpause")
		pF(0, R(0.5))
		call(346, 1)
		t.eq(ctx, cl.sensitivityscale, R(0.5), "setsensitivityscale")
		-- getplayerkey
		cl.maxclients = 2
		cl.scores = { [0] = client.scoreboard_New(), [1] = client.scoreboard_New() }
		cl.scores[1].name = "Player"
		cl.scores[1].frags = 12
		cl.scores[1].colors = 0x3c
		pF(0, 1)
		pS(1, "NAME")
		call(348, 2)
		t.eq(ctx, retS(), "Player", "getplayerkey name (strcasecmp)")
		pS(1, "frags")
		call(348, 2)
		t.eq(ctx, retS(), "12", "getplayerkey frags")
		pS(1, "bottomcolor")
		call(348, 2)
		t.eq(ctx, retS(), "192", "getplayerkey bottomcolor ((c & 15) << 4)")
		pS(1, "nothing")
		call(348, 2)
		t.eq(ctx, retI(), 0, "getplayerkey unknown key -> null")
		pF(0, 5)
		pS(1, "name")
		call(348, 2)
		t.eq(ctx, retI(), 0, "getplayerkey out of range -> null")
		-- iscachedpic / precache_pic without the renderer
		pS(0, "gfx/x")
		call(316, 1)
		t.eq(ctx, retF(), 0, "iscachedpic: always false")
		call(317, 1)
		t.eq(ctx, retI(), 0, "precache_pic: no texture -> null")
		-- particle spawner
		pF(0, 2)
		call(522, 1)
		t.eq(ctx, retF(), 1, "initparticlespawner")
		t.eq(ctx, clvm_cmds.vmpartspawner.max_themes, 4, "initparticlespawner: at least 4 themes")
		call(525, 0)
		t.eq(ctx, retF(), 1, "particlethemesave: first free theme")
		pF(0, 0)
		call(526, 1)
		t.eq(ctx, lastline(), "VM_CL_ParticleThemeFree: bad theme number 0", "particlethemefree: theme 0 refused")
		-- R_PolygonBegin / Vertex / End
		pS(0, "")
		pF(1, 0)
		pF(2, 0)
		call(306, 3)
		for k = 0, 2 do
			pV(0, { k, k * 2, 0 })
			pV(1, { 0, 0, 0 })
			pV(2, { 1, 1, 1 })
			pF(3, 1)
			call(307, 4)
		end
		call(308, 0)
		t.eq(ctx, prog.vmpolygons.num_triangles, 1, "polygon: one 3D triangle queued")
		t.eq(ctx, prog.vmpolygons.data_vertex3f[4], 2, "polygon: vertex data")
		call(308, 0)
		t.eq(ctx, lastline(), "VM_CL_R_PolygonEnd: VM_CL_R_PolygonBegin wasn't called", "polygon end without begin")
		-- skeletons on a two-bone model
		local skm: any = {
			name = "models/skel.iqm",
			num_bones = 2,
			data_bones = { { name = "root", parent = -1 }, { name = "arm", parent = 0 } },
			normalmins = { 0, 0, 0 },
			normalmaxs = { 0, 0, 0 },
		}
		cl.model_precache[7] = skm
		pF(0, 7)
		call(263, 1)
		t.eq(ctx, retF(), 1, "skel_create returns 1")
		pF(0, 1)
		call(265, 1)
		t.eq(ctx, retF(), 2, "skel_get_numbones")
		pF(1, 2)
		call(266, 2)
		t.eq(ctx, retS(), "arm", "skel_get_bonename")
		call(267, 2)
		t.eq(ctx, retF(), 1, "skel_get_boneparent")
		setGV("v_forward", { 1, 0, 0 })
		setGV("v_right", { 0, -1, 0 })
		setGV("v_up", { 0, 0, 1 })
		pF(0, 1)
		pF(1, 1)
		pV(2, { 5, 0, 0 })
		call(271, 3)
		pF(1, 2)
		pV(2, { 0, 3, 0 })
		call(271, 3)
		pF(0, 1)
		pF(1, 2)
		call(270, 2)
		t.eq(ctx, vs(retV()), "5 3 0", "skel_get_boneabs: parent chain")
		pF(0, 1)
		call(275, 1)
		pF(0, 1)
		call(265, 1)
		t.eq(ctx, retF(), 0, "skel_delete")
		-- spawn / tracetoss world refusal / droptofloor world refusal
		call(14, 0)
		t.ok(ctx, retI() > 0, "spawn returns an edict")
		pI(0, 0)
		pI(1, 0)
		call(64, 2)
		t.eq(ctx, lastline(), "tracetoss: can not use world entity", "tracetoss: world refused")
		buffer.writei32(prog.globals, GO("self") * 4, 0)
		call(34, 0)
		t.eq(ctx, lastline(), "droptofloor: can not modify world entity", "droptofloor: world refused")
		t.eq(ctx, retF(), 0, "droptofloor: failure returned")
		-- a missing cl_collision function takes the VM error path
		clvm_cmds.lazymods.cl_collision = {}
		local e3 = prvm_edict.PRVM_ED_Alloc(prog)
		pI(0, e3)
		pV(1, { 1, 1, 1 })
		local ok3, err3 = call(2, 2)
		t.ok(
			ctx,
			not ok3 and string.find(tostring(err3), "NOT YET PORTED: cl_collision.CL_LinkEdict", 1, true) ~= nil,
			"missing CL_LinkEdict -> VM error"
		)
		clvm_cmds.lazymods.cl_collision = fakecoll
		setF(e3, "scale", 0)
	end

	-- 8. install
	do
		local p2: any = {}
		clvm_cmds.install(p2)
		t.eq(ctx, p2.numbuiltins, 644, "install: numbuiltins")
		t.ok(ctx, p2.builtins[2] == B[2], "install: the table")
	end

	common.SZ_Clear(netconn.cl_message)
	common.MSG_BeginReading(netconn.cl_message)
	clvm_cmds.lazymods.cl_collision = oldcoll
	clvm_cmds.lazymods.csprogs = oldcsprogs
	cvar.prvm_prog_list[1] = oldprog1
	client.CL_ClearStruct(client.cl)
	clvm_cmds.reset()
	console.sink = oldsink
	local _ = matrixlib
end
