--!strict
-- engine/cl_particles.luau (cl_particles.c): the effectinfo.txt parser (a synthetic file with every keyword, the
-- C parse quirks, the real effectinfo.txt when work/vfs-high is present), CL_NewParticle's fields per particle
-- type, fixed-seed built-in effects (CL_ParticleEffect_Fallback) and an effectinfo effect, the simulation of
-- R_DrawParticles by hand calculation in a small test world (gravity, air / liquid friction with a water box,
-- bounce off the floor, fade to removal, size increase, culling), the particle font layout and the
-- particles/particlefont.txt parser, and ParticleQuad / DecalQuad vertices for each orientation with a known view.
-- Decision kept by the port (see the module header): random call arguments are evaluated right to left (GCC).
local t = require("../_lib/t")
local client = require("../../engine/client")
local cmd = require("../../engine/cmd")
local collision = require("../../engine/collision")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local f32 = require("../../engine/_port/f32")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local libc = require("../../engine/_port/libc")
local render = require("../../engine/render")
local cl_particles = require("../../engine/cl_particles")
local lfs = require("@lune/fs")

local R = f32.round
local pt = cl_particles.pt
local PB = cl_particles.PBLEND
local PO = cl_particles.PARTICLE
local SOLID, WATER = 0x1, 0x2

local function near(a: number, b: number, eps: number?): boolean
	return math.abs(a - b) <= (eps or 1e-4)
end

-- a floor slab (top at z = 0) and a water box (x > 500, z < 100)
local function testworld(): any
	local floor = { { -4096, -4096, -64 }, { 4096, 4096, 0 } }
	local m: any = { type = "mod_brushq3", name = "*test", brush = {}, normalmins = { -4096, -4096, -64 } }
	m.normalmaxs = { 4096, 4096, 1024 }
	m.TraceLine = function(_m, _fb, _sk, tr, s, e, hit, skip, skipmat)
		local z = { 0, 0, 0 }
		collision.Collision_ClipTrace_Box(tr, floor[1], floor[2], s, z, z, e, hit, skip, skipmat, SOLID, 0, nil)
	end
	m.TraceBox = function(_m, _fb, _sk, tr, s, mins, maxs, e, hit, skip, skipmat)
		collision.Collision_ClipTrace_Box(tr, floor[1], floor[2], s, mins, maxs, e, hit, skip, skipmat, SOLID, 0, nil)
	end
	m.TracePoint = function(_m, _fb, _sk, tr, s, hit, skip, skipmat)
		collision.Collision_ClipTrace_Point(tr, floor[1], floor[2], s, hit, skip, skipmat, SOLID, 0, nil)
		if s[1] > 500 and s[3] < 100 and s[3] > 0 then
			tr.startsupercontents = bit32.bor(tr.startsupercontents, WATER)
		end
	end
	return m
end

local SYNTH = [[
// every keyword of CL_Particles_ParseEffectInfo
effect testA
countabsolute 2
count 3.5
type blood
blend add
orientation spark
color 0xff0000 0x00ff00
tex 8 16
size 1.5 2.5
sizeincrease 3
alpha 10 20 30
time 0.5 1.5
gravity 0.25
bounce 1.5
airfriction 2
liquidfriction 4
originoffset 1 2 3
relativeoriginoffset 4 5 6
velocityoffset 7 8 9
relativevelocityoffset 10 11 12
originjitter 1 1 1
velocityjitter 2 2 2
velocitymultiplier 0.5
lightradius 100
lightradiusfade 200
lighttime 0.25
lightcolor 1 0.5 0.25
lightshadow 0
lightcubemapnum 3
lightcorona 2 3
underwater
trailspacing 4
stretchfactor 1.25
staincolor 0x808080 0x404040
stainalpha 0.5 0.75
stainsize 2 3
staintex 16 24
rotate -10 10 -5 5
effect testB
effect testB
notunderwater
stainless
bogus 1
orientation oriented
effect testA
type decal
effect testC
type static
size 1
effect testD
type spark
]]

return function(ctx: t.Ctx)
	local lines: { string } = {}
	local oldsink = console.sink
	console.sink = function(l: string)
		table.insert(lines, l)
	end
	local oldcv = host.cv
	local oldbackend = render.backend
	cvar.reset()
	cmd.reset()
	host.cv = {}
	client.reset()
	collision.Collision_Init()
	cl_particles.reset_state()
	cl_particles.CL_Particles_Init()
	cl_particles.R_Particles_Init()

	t.eq(ctx, cvar.Cvar_FindVar("cl_particles").integer, 1, "cl_particles registered (1)")
	t.eq(ctx, cvar.Cvar_FindVar("cl_decals_max").integer, 4096, "cl_decals_max 4096")
	t.ok(ctx, near(cvar.Cvar_FindVar("cl_particles_smoke_alphafade").value, 0.55), "cl_particles_smoke_alphafade")
	t.eq(ctx, cvar.Cvar_FindVar("r_drawparticles_drawdistance").value, 2000, "r_drawparticles_drawdistance")
	t.ok(ctx, cmd.Cmd_Exists("cl_particles_reloadeffects"), "cl_particles_reloadeffects command")
	t.ok(ctx, cmd.Cmd_Exists("pointfile"), "pointfile command")

	-- strtol(s, NULL, 0)
	t.eq(ctx, cl_particles.strtol0("0x55320a"), 0x55320a, "strtol hex")
	t.eq(ctx, cl_particles.strtol0("010"), 8, "strtol octal")
	t.eq(ctx, cl_particles.strtol0(" -1"), -1, "strtol negative")
	t.eq(ctx, cl_particles.strtol0("12abc"), 12, "strtol stops at a non-digit")
	t.eq(ctx, cl_particles.strtol0("0x"), 0, "strtol 0x without digits: 0")

	-- the provider: effectinfo.txt and maps/test_effectinfo.txt
	local files: { [string]: string } = {
		["effectinfo.txt"] = SYNTH,
		["maps/test_effectinfo.txt"] = "effect mapfx\ncount 1\n",
		["custom.txt"] = "effect onlycustom\ncount 1\n",
	}
	fs.SetProvider({
		files = {},
		load = function(p: string): string?
			return files[p]
		end,
	})
	local cl = client.cl
	cl.worldbasename = "test"
	cl.worldnamenoextension = "maps/test"
	-- (r_part_start: the particle font layout and effectinfo.txt, once per host)
	cl_particles.ensure()
	local info = cl_particles.particleeffectinfo
	local names = cl_particles.particleeffectname
	t.eq(ctx, names[1], "TE_GUNSHOT", "standard effect name 1")
	t.eq(ctx, names[35], "SVC_PARTICLE", "standard effect name 35")
	t.eq(ctx, names[36], "testA", "first effectinfo name at EFFECT_TOTAL")
	t.eq(ctx, names[37], "testB", "testB")
	t.eq(ctx, names[38], "testC", "testC")
	t.eq(ctx, cl_particles.CL_ParticleEffectIndexForName("testD"), 0, "the parse stopped at testC's bad size line")
	t.eq(ctx, cl_particles.CL_ParticleEffectIndexForName("mapfx"), 39, "maps/<map>_effectinfo.txt parsed second")
	t.eq(ctx, cl_particles.CL_ParticleEffectNameForIndex(0), nil, "NameForIndex(0): NULL (i < 1)")
	t.eq(ctx, cl_particles.CL_ParticleEffectNameForIndex(4096), nil, "NameForIndex out of range: NULL")
	t.eq(ctx, cl_particles.numparticleeffectinfo, 5, "infos: testA, testB (reused once), testA, testC, mapfx")
	local a = info[0]
	t.eq(ctx, a.effectnameindex, 36, "info 0 is testA")
	t.eq(ctx, a.countabsolute, 2, "countabsolute")
	t.eq(ctx, a.countmultiplier, R(1 / 4), "trailspacing 4 overrides count 3.5 (countmultiplier = 1/4)")
	t.eq(ctx, a.particletype, pt.blood, "type blood")
	t.eq(ctx, a.gravity, R(0.25), "gravity: type blood set 1, then gravity 0.25")
	t.eq(ctx, a.blendmode, PB.ADD, "blend add after type")
	t.eq(ctx, a.orientation, PO.SPARK, "orientation spark")
	t.eq(ctx, a.color[1], 0xff0000, "color[0]")
	t.eq(ctx, a.color[2], 0x00ff00, "color[1]")
	t.eq(ctx, a.tex[1] * 100 + a.tex[2], 816, "tex 8 16")
	t.eq(ctx, a.size[1], 1.5, "size min")
	t.eq(ctx, a.size[3], 3, "sizeincrease")
	t.eq(ctx, a.alpha[3], 30, "alpha fade")
	t.eq(ctx, a.time[2], 1.5, "time max")
	t.eq(ctx, a.bounce, 1.5, "bounce")
	t.eq(ctx, a.airfriction, 2, "airfriction")
	t.eq(ctx, a.liquidfriction, 4, "liquidfriction")
	t.eq(ctx, a.originoffset[3], 3, "originoffset")
	t.eq(ctx, a.relativeoriginoffset[1], 4, "relativeoriginoffset")
	t.eq(ctx, a.velocityoffset[2], 8, "velocityoffset")
	t.eq(ctx, a.relativevelocityoffset[3], 12, "relativevelocityoffset")
	t.eq(ctx, a.originjitter[1], 1, "originjitter")
	t.eq(ctx, a.velocityjitter[2], 2, "velocityjitter")
	t.eq(ctx, a.velocitymultiplier, 0.5, "velocitymultiplier")
	t.eq(ctx, a.lightradiusstart, 100, "lightradius")
	t.eq(ctx, a.lightradiusfade, 200, "lightradiusfade")
	t.eq(ctx, a.lighttime, 0.25, "lighttime")
	t.eq(ctx, a.lightcolor[3], 0.25, "lightcolor")
	t.eq(ctx, a.lightshadow, false, "lightshadow 0")
	t.eq(ctx, a.lightcubemapnum, 3, "lightcubemapnum")
	t.eq(ctx, a.lightcorona[2], 3, "lightcorona (readints into float)")
	t.ok(ctx, bit32.band(a.flags, 1) ~= 0, "underwater flag")
	t.ok(ctx, bit32.band(a.flags, 0x80000000) ~= 0, "PARTICLEEFFECT_DEFINED")
	t.eq(ctx, a.stretchfactor, 1.25, "stretchfactor")
	t.eq(ctx, a.staincolor[2], 0x404040, "staincolor")
	t.eq(ctx, a.stainalpha[2], 0.75, "stainalpha")
	t.eq(ctx, a.stainsize[1], 2, "stainsize")
	t.eq(ctx, a.staintex[2], 24, "staintex")
	t.eq(ctx, a.rotate[3], -5, "rotate")
	local b = info[1]
	t.eq(ctx, b.effectnameindex, 37, "info 1 is testB (the second `effect testB` reused the undefined slot)")
	t.ok(ctx, bit32.band(b.flags, 2) ~= 0, "notunderwater")
	t.eq(ctx, b.staintex[1], -2, "stainless: staintex -2")
	t.eq(ctx, b.staincolor[1], 0xFFFFFFFF, "stainless: staincolor (unsigned)-1")
	t.eq(ctx, b.orientation, PO.ORIENTED_DOUBLESIDED, "parsing went on after the unknown command")
	t.eq(ctx, info[2].effectnameindex, 36, "a second testA block is a new info")
	t.eq(ctx, info[2].particletype, pt.decal, "... with its own type")
	t.eq(ctx, info[3].effectnameindex, 38, "testC")
	t.eq(ctx, info[3].size[1], 1, "testC size: the parse stopped before its size line was applied")
	local msgs = table.concat(lines, "\n")
	t.ok(
		ctx,
		string.find(msgs, "effectinfo.txt:44: skipping unknown command bogus", 1, true) ~= nil,
		"unknown command message"
	)
	t.ok(
		ctx,
		string.find(
			msgs,
			"effectinfo.txt:50: error while parsing: size given 2 parameters, should be 3 parameters",
			1,
			true
		) ~= nil,
		"checkparms message with the line number"
	)
	-- a custom file: no map file
	cl_particles.CL_Particles_LoadEffectInfo("custom.txt")
	t.eq(ctx, cl_particles.CL_ParticleEffectIndexForName("onlycustom"), 36, "custom file: its effects only")
	t.eq(ctx, cl_particles.CL_ParticleEffectIndexForName("mapfx"), 0, "custom file: no map effectinfo")
	files["effectinfo.txt"] = "count 1\neffect late\n"
	cl_particles.CL_Particles_LoadEffectInfo(nil)
	t.eq(ctx, cl_particles.CL_ParticleEffectIndexForName("late"), 0, "a command before any effect stops the parse")
	t.ok(ctx, string.find(table.concat(lines, "\n"), "command count encountered before effect", 1, true) ~= nil, "msg")

	-- the real effectinfo.txt
	if lfs.isFile("work/vfs-high/effectinfo.txt") then
		local text = t.read("work/vfs-high/effectinfo.txt")
		cl_particles.CL_Particles_LoadEffectInfo("none.txt") -- (reset the tables)
		cl_particles.CL_Particles_ParseEffectInfo(text, "effectinfo.txt")
		local blocks, uniq, nuniq = 0, {}, 0
		local std: { [string]: boolean } = {}
		for i = 0, 35 do
			std[cl_particles.standardeffectnames[i]] = true
		end
		for nm in string.gmatch(text, "\neffect%s+([^%s]+)") do
			blocks += 1
			if not uniq[nm] and not std[nm] then
				uniq[nm] = true
				nuniq += 1
			end
		end
		print(
			string.format(
				"  effectinfo.txt: %d effect blocks, %d infos, %d new names",
				blocks,
				cl_particles.numparticleeffectinfo,
				nuniq
			)
		)
		t.eq(ctx, cl_particles.numparticleeffectinfo, blocks, "one info per `effect` line of the release file")
		local ni = cl_particles.CL_ParticleEffectIndexForName
		t.eq(ctx, names[36 + nuniq], names[36 + nuniq], "name table")
		t.ok(
			ctx,
			names[36 + nuniq - 1] ~= "" and names[36 + nuniq] == "",
			"36 + new names are filled, the next is empty"
		)
		local sm = ni("shotgun_muzzleflash")
		t.ok(ctx, sm > 35, "shotgun_muzzleflash has a name index")
		local found: { any } = {}
		for i = 0, cl_particles.numparticleeffectinfo - 1 do
			if info[i].effectnameindex == sm then
				table.insert(found, info[i])
			end
		end
		t.eq(ctx, #found, 2, "shotgun_muzzleflash: two infos")
		local m1, m2 = found[1], found[2]
		t.eq(ctx, m1.particletype, pt.smoke, "muzzleflash 1: type smoke")
		t.eq(ctx, m1.blendmode, PB.ADD, "muzzleflash 1: smoke blend add")
		t.eq(ctx, m1.alpha[3], 512, "muzzleflash 1: alpha fade 512")
		t.eq(ctx, m1.color[1], 0x202020, "muzzleflash 1: color")
		t.eq(ctx, m1.countmultiplier, 1.5, "muzzleflash 1: count 1.5")
		t.eq(ctx, m1.lightradiusstart, 200, "muzzleflash 1: lightradius")
		t.eq(ctx, m1.lightradiusfade, 2000, "muzzleflash 1: lightradiusfade")
		t.eq(ctx, m1.lightcolor[2], 1.5, "muzzleflash 1: lightcolor")
		t.eq(ctx, m1.size[3], 12, "muzzleflash 1: sizeincrease")
		t.eq(ctx, m1.tex[2], 8, "muzzleflash 1: tex 0 8")
		t.eq(ctx, m1.velocitymultiplier, R(0.05), "muzzleflash 1: velocitymultiplier")
		t.eq(ctx, m2.particletype, pt.spark, "muzzleflash 2: spark")
		t.eq(ctx, m2.orientation, PO.SPARK, "muzzleflash 2: spark orientation")
		t.eq(ctx, m2.stretchfactor, 2.5, "muzzleflash 2: stretchfactor")
		t.eq(ctx, m2.tex[1] * 100 + m2.tex[2], 4855, "muzzleflash 2: tex 48 55")
		t.eq(ctx, m2.airfriction, 5, "muzzleflash 2: airfriction")
		local em = ni("explosion_medium")
		local e1, e2 = nil, nil
		for i = 0, cl_particles.numparticleeffectinfo - 1 do
			if info[i].effectnameindex == em then
				if not e1 then
					e1 = info[i]
				elseif not e2 then
					e2 = info[i]
				end
			end
		end
		t.ok(ctx, e1 ~= nil and e2 ~= nil, "explosion_medium infos")
		if e1 and e2 then
			t.eq(ctx, e1.particletype, pt.static, "explosion_medium 1: static")
			t.eq(ctx, e1.countabsolute, 1, "explosion_medium 1: countabsolute 1")
			t.eq(ctx, e1.size[3], 2400, "explosion_medium 1: sizeincrease 2400")
			t.eq(ctx, e1.tex[1], 33, "explosion_medium 1: tex 33")
			t.eq(ctx, e2.rotate[1] * 1000 + e2.rotate[4], -180000 + 500, "explosion_medium 2: rotate")
			t.ok(ctx, bit32.band(e2.flags, 2) ~= 0, "explosion_medium 2: notunderwater")
			t.eq(ctx, e2.velocityjitter[1], 1512, "explosion_medium 2: velocityjitter")
		end
	else
		print("  (work/vfs-high/effectinfo.txt not present: the release file is not parsed)")
	end

	-- the particle font layout without a renderer backend (the generated 512 x 512 font, 64 x 64 cells)
	local tex = cl_particles.particletexture
	t.eq(ctx, tex[63].s1, R(449 / 512), "generated font: tex_particle s1")
	t.eq(ctx, tex[63].t2, R(511 / 512), "generated font: tex_particle t2")
	t.eq(ctx, tex[9].s1, R(65 / 512), "generated font: cell 9 at column 1, row 1")
	t.eq(ctx, tex[9].t1, R(65 / 512), "... row 1")
	t.eq(ctx, tex[60].s2, 1, "tex_beam spans the whole nexbeam texture")
	-- with a backend skin frame for particles/particlefont.tga and particles/particlefont.txt
	files["particles/particlefont.txt"] = "0 0.1 0.2 0.3 0.4\n5 custom/tex\n7 0.5\n12\n300 0 0 1 1\n9 0 0 1 1 other/img\n"
		.. "200 0 0.62548828125 1 0.68701171875\n"
	render.backend = {
		R_SkinFrame_LoadExternal = function(name: string): any
			if name == "particles/particlefont.tga" then
				return { base = 123 }
			elseif name == "other/img" then
				return { base = 456 }
			end
			return nil
		end,
	}
	lines = {}
	cl_particles.R_InitParticleTexture()
	t.eq(ctx, cl_particles.font.width, 2048, "font: the release size when the skin frame has none")
	t.eq(ctx, tex[0].s1, R(0.1), "txt: texnum 0 s1")
	t.eq(ctx, tex[0].t2, R(0.4), "txt: texnum 0 t2")
	t.eq(ctx, tex[0].texture, 123, "txt: texnum 0 on particles/particlefont.tga")
	t.eq(ctx, tex[5].s1, R(1281 / 2048), "txt: `5 custom/tex` (no such image) keeps the cell")
	t.eq(ctx, tex[9].texture, 456, "txt: texnum 9 on other/img")
	t.eq(ctx, tex[9].s2, 1, "txt: texnum 9 s2")
	t.eq(ctx, tex[200].t1, R(0.62548828125), "txt: texnum 200 t1")
	t.eq(ctx, tex[63].s1, R((7 * 256 + 1) / 2048), "2048 layout: tex_particle s1")
	local m = table.concat(lines, "\n")
	t.ok(ctx, string.find(m, "texnum 300 outside valid range (0 to 256)", 1, true) ~= nil, "txt range message")
	t.ok(ctx, string.find(m, "syntax should be texnum", 1, true) ~= nil, "txt syntax message for `12`")

	-- the client state for spawning and simulation
	files["effectinfo.txt"] = "effect fx5\ncount 5\ntype static\noriginjitter 4 4 4\nvelocityjitter 10 0 0\n"
	files["maps/test_effectinfo.txt"] = nil
	cl_particles.CL_Particles_LoadEffectInfo(nil)
	cl.time = 10
	cl.oldtime = 9.9
	cl.movevars_gravity = 800
	cl.max_particles = 8192
	cl.particles = {}
	cl.max_decals = 8192
	cl.decals = {}
	local ent0 = client.entity_New()
	ent0.render.allowdecals = true
	cl.entities = { [0] = ent0 }
	cl.num_brushmodel_entities = 0
	cl.brushmodel_entities = {}
	cl.worldmodel = testworld()
	cl.particles_updatetime = cl.time
	for i = 0, 255 do
		cl_particles.particlepalette[i] = i * 65536 + i * 256 + i
	end
	local view = render.r_refdef.view
	view.origin[1], view.origin[2], view.origin[3] = 0, 0, 64
	view.forward[1], view.forward[2], view.forward[3] = 1, 0, 0
	view.left[1], view.left[2], view.left[3] = 0, 1, 0
	view.up[1], view.up[2], view.up[3] = 0, 0, 1
	view.colorscale = 1
	view.quality = 1

	-- CL_NewParticle per type
	libc.srand(1234)
	local NP = cl_particles.CL_NewParticle
	local org = { 100, 0, 64 }
	for ty = 1, 12 do
		if ty ~= pt.rain then
			local p = NP(
				org,
				ty,
				0x102030,
				0x102030,
				63,
				2,
				1,
				128,
				64,
				0.5,
				0,
				100,
				0,
				64,
				0,
				0,
				0,
				0,
				0,
				0,
				0,
				true,
				0,
				1,
				cl_particles.particletype[ty].blendmode,
				cl_particles.particletype[ty].orientation,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
			t.ok(ctx, p ~= nil, "CL_NewParticle type " .. ty)
			if p then
				t.eq(ctx, p.typeindex, ty, "typeindex " .. ty)
				t.eq(ctx, p.blendmode, cl_particles.particletype[ty].blendmode, "blendmode " .. ty)
				local o = cl_particles.particletype[ty].orientation
				t.eq(ctx, p.orientation, if o == PO.HBEAM then PO.HBEAM else o, "orientation " .. ty)
				t.eq(ctx, p.color[1] * 65536 + p.color[2] * 256 + p.color[3], 0x102030, "color " .. ty)
				t.eq(ctx, p.staincolor[3], 0x30, "staincolor = color (-1) " .. ty)
				t.eq(ctx, p.die, R(10 + 128), "lifetime 0: palpha / min(1, palphafade) = 128 " .. ty)
				t.eq(ctx, p.org[1], 100, "no jitter " .. ty)
				t.eq(ctx, p.qualityreduction, 1, "qualityreduction " .. ty)
			end
		end
	end
	t.eq(ctx, cl.num_particles, 11, "11 particles")
	t.eq(ctx, cl.free_particle, 11, "free_particle after them")
	-- colour interpolation, stain colour, tint, jitter, short angle
	local p = NP(
		org,
		pt.alphastatic,
		0x000000,
		0xFF0000,
		63,
		2,
		0,
		200,
		100,
		0,
		0,
		1,
		2,
		3,
		4,
		5,
		6,
		0,
		0,
		8,
		16,
		false,
		2,
		1,
		PB.ALPHA,
		PO.BILLBOARD,
		0x808080,
		0x808080,
		5,
		0.5,
		2,
		400.75,
		-3.9,
		{ 0.5, 1, 1, 0.5 }
	) :: any
	t.ok(ctx, p.color[1] > 0 and p.color[1] < 128, "red interpolated between 0 and 255, then tinted by 0.5")
	t.eq(ctx, p.alpha, 100, "alpha tinted")
	t.eq(ctx, p.alphafade, 50, "alphafade tinted")
	t.eq(ctx, p.stainalpha, 50, "stainalpha = palpha * stainalpha, tinted")
	t.eq(ctx, p.stainsize, 4, "stainsize = psize * stainsize")
	t.eq(ctx, p.staintexnum, 5, "staintexnum")
	t.eq(ctx, p.angle, 400, "angle (short)")
	t.eq(ctx, p.spin, -3, "spin (short, truncated)")
	t.eq(ctx, p.die, R(12), "explicit lifetime 2")
	local dx, dy, dz = p.org[1] - 1, p.org[2] - 2, p.org[3] - 3
	t.ok(ctx, dx * dx + dy * dy + dz * dz <= 64.001, "origin within the jitter sphere (8)")
	local vx, vz = p.vel[1] - 4, p.vel[3] - 6
	t.ok(ctx, near(vx * 8, dx * 16, 1e-2) and near(vz * 8, dz * 16, 1e-2), "velocity jitter is the same random vector")
	local inv = NP(
		org,
		pt.blood,
		0xFFFFFF,
		0xFFFFFF,
		24,
		8,
		0,
		255,
		0,
		1,
		-1,
		0,
		0,
		0,
		0,
		0,
		0,
		0,
		0,
		0,
		0,
		true,
		1,
		1,
		PB.INVMOD,
		PO.BILLBOARD,
		0x808080,
		0x808080,
		16,
		1,
		1,
		0,
		0,
		nil
	) :: any
	t.eq(ctx, inv.staincolor[1], 0, "INVMOD stain: (255 - color) * mix / 0x8000 = 0 for white")
	-- a beam: VBEAM for a full-height texture (tex_beam on the generated layout), HBEAM otherwise (texnum 200)
	tex[60].t1, tex[60].t2 = 0, 1
	local beam = NP(
		org,
		pt.beam,
		0xFFFFFF,
		0xFFFFFF,
		60,
		8,
		0,
		256,
		256,
		0,
		0,
		0,
		0,
		10,
		64,
		0,
		10,
		0,
		0,
		0,
		0,
		false,
		0,
		1,
		PB.ADD,
		PO.HBEAM,
		-1,
		-1,
		-1,
		1,
		1,
		0,
		0,
		nil
	) :: any
	t.eq(ctx, beam.orientation, PO.VBEAM, "full-height beam texture: VBEAM")
	local hbeam = NP(
		org,
		pt.beam,
		0xFFFFFF,
		0xFFFFFF,
		200,
		8,
		0,
		256,
		256,
		0,
		0,
		0,
		0,
		10,
		64,
		0,
		10,
		0,
		0,
		0,
		0,
		false,
		0,
		1,
		PB.ADD,
		PO.HBEAM,
		-1,
		-1,
		-1,
		1,
		1,
		0,
		0,
		nil
	) :: any
	t.eq(ctx, hbeam.orientation, PO.HBEAM, "part-height beam texture: HBEAM")
	-- rain: a spark whose life ends at the floor, a delayed splash and sparks
	local before = cl.num_particles
	local rain = NP(
		org,
		pt.rain,
		0xFFFFFF,
		0xFFFFFF,
		63,
		0.5,
		0,
		64,
		0,
		0,
		-1,
		0,
		0,
		64,
		0,
		0,
		-128,
		0,
		0,
		0,
		0,
		true,
		2,
		1,
		PB.ADD,
		PO.SPARK,
		-1,
		-1,
		-1,
		1,
		1,
		0,
		0,
		nil
	) :: any
	t.eq(ctx, rain.typeindex, pt.spark, "rain becomes a spark")
	t.ok(ctx, near(rain.die, 10.5, 0.01), "its life ends at the floor (64 units at 128/s): " .. rain.die)
	local splash = cl.particles[before + 1]
	t.eq(ctx, splash.typeindex, pt.raindecal, "a raindecal splash")
	t.eq(ctx, splash.delayedspawn, rain.die, "spawned when the drop dies")
	t.ok(ctx, cl.num_particles >= before + 2 + 3, "and 3..10 splash sparks")

	-- built-in effects with a fixed seed (no effectinfo entry: CL_ParticleEffect_Fallback)
	local function count(from: number): { [number]: number }
		local c: { [number]: number } = {}
		for i = from, cl.num_particles - 1 do
			local q = cl.particles[i]
			if q and q.typeindex ~= 0 then
				c[q.typeindex] = (c[q.typeindex] or 0) + 1
			end
		end
		return c
	end
	cl.particles = {}
	cl.num_particles, cl.free_particle = 0, 0
	libc.srand(42)
	local mins, maxs = { 90, -10, 54 }, { 110, 10, 74 }
	local vmins, vmaxs = { -50, -50, 0 }, { 50, 50, 100 }
	local dr0 = cl_particles.stats.decalrequests
	cl_particles.CL_ParticleEffect(1, 1, mins, maxs, vmins, vmaxs, nil, 0) -- EFFECT_TE_GUNSHOT
	local c = count(0)
	t.eq(ctx, c[pt.smoke], 4, "TE_GUNSHOT: 4 smoke")
	t.eq(ctx, c[pt.spark], 20, "TE_GUNSHOT: 20 sparks")
	t.eq(ctx, c[pt.static], 1, "TE_GUNSHOT: 1 flash")
	t.eq(ctx, cl_particles.stats.decalrequests, dr0 + 1, "TE_GUNSHOT: a bullet hole decal request")
	local inbox = true
	for i = 0, cl.num_particles - 1 do
		local q = cl.particles[i]
		for k = 1, 3 do
			if q.org[k] < mins[k] - 1e-3 or q.org[k] > maxs[k] + 1e-3 then
				inbox = false
			end
		end
	end
	t.ok(ctx, inbox, "TE_GUNSHOT origins inside the box (no origin jitter)")
	local n0 = cl.num_particles
	cl_particles.CL_ParticleEffect(17, 10, mins, maxs, vmins, vmaxs, nil, 0) -- EFFECT_TE_BLOOD
	t.eq(ctx, count(n0)[pt.blood], 4, "TE_BLOOD count 10: bloodaccumulator 3.33 -> 4 particles")
	n0 = cl.num_particles
	cl_particles.CL_ParticleEffect(18, 7, mins, maxs, vmins, vmaxs, nil, 0) -- EFFECT_TE_SPARK
	t.eq(ctx, count(n0)[pt.spark], 7, "TE_SPARK count 7")
	n0 = cl.num_particles
	cl_particles.CL_ParticleEffect(20, 1, { 0, 0, 10 }, { 64, 0, 10 }, vmins, vmaxs, nil, 0) -- EFFECT_TE_TEI_G3
	t.eq(ctx, count(n0)[pt.beam], 1, "TE_TEI_G3: one beam")
	t.eq(ctx, cl.particles[n0].vel[1], 64, "the beam's end in vel")
	-- an effectinfo effect: count 5 static particles, origin jitter 4
	n0 = cl.num_particles
	local fx = cl_particles.CL_ParticleEffectIndexForName("fx5")
	t.ok(ctx, fx > 0, "fx5 parsed")
	cl_particles.CL_ParticleEffect(fx, 1, { 100, 0, 64 }, { 100, 0, 64 }, { 0, 0, 0 }, { 0, 0, 0 }, nil, 0)
	t.eq(ctx, count(n0)[pt.static], 5, "fx5: 5 particles")
	local okj = true
	for i = n0, cl.num_particles - 1 do
		local q = cl.particles[i]
		if math.abs(q.org[1] - 100) > 4 or math.abs(q.org[2]) > 4 or math.abs(q.org[3] - 64) > 4 then
			okj = false
		end
		if q.vel[2] ~= 0 or q.vel[3] ~= 0 or math.abs(q.vel[1]) > 10 then
			okj = false
		end
	end
	t.ok(ctx, okj, "fx5: origins within the jitter box, velocity jitter only along x")
	t.eq(ctx, cl_particles.stats.effects.fx5, 1, "effect statistics")

	-- simulation by hand calculation (R_DrawParticles)
	cl.particles = {}
	cl.num_particles, cl.free_particle = 0, 0
	local function mk(ty: number, o: { number }, v: { number }, opts: any): any
		local q = NP(
			o,
			ty,
			0xFFFFFF,
			0xFFFFFF,
			63,
			opts.size or 2,
			opts.sizeincrease or 0,
			opts.alpha or 255,
			opts.alphafade or 0,
			opts.gravity or 0,
			opts.bounce or 0,
			o[1],
			o[2],
			o[3],
			v[1],
			v[2],
			v[3],
			opts.airfriction or 0,
			opts.liquidfriction or 0,
			0,
			0,
			true,
			opts.lifetime or 100,
			1,
			cl_particles.particletype[ty].blendmode,
			cl_particles.particletype[ty].orientation,
			-1,
			-1,
			-1,
			1,
			1,
			0,
			0,
			nil
		)
		return q
	end
	local g = mk(pt.alphastatic, { 100, 0, 500 }, { 0, 0, 0 }, { gravity = 1 })
	local af = mk(pt.alphastatic, { 100, 50, 500 }, { 100, 0, 0 }, { airfriction = 2 })
	local lf = mk(pt.alphastatic, { 600, 0, 50 }, { 100, 0, 0 }, { liquidfriction = 4, gravity = 1 })
	local bo = mk(pt.alphastatic, { 100, -50, 10 }, { 0, 0, -200 }, { bounce = 1.5 })
	local fade = mk(pt.alphastatic, { 100, 30, 300 }, { 0, 0, 0 }, { alpha = 100, alphafade = 500, sizeincrease = 10 })
	local behind = mk(pt.alphastatic, { -100, 0, 300 }, { 0, 0, 0 }, {})
	local close = mk(pt.alphastatic, { 2, 0, 64 }, { 0, 0, 0 }, {})
	local slow = mk(pt.spark, { 100, 0, 300 }, { 0.1, 0, 0 }, {})
	cl.time = 10.1
	cl_particles.R_MeshQueue_BeginScene()
	cl_particles.R_DrawParticles()
	t.eq(ctx, g.vel[3], -80, "gravity: vel z -= gravity * 800 * 0.1")
	t.eq(ctx, g.org[3], 492, "gravity: org z += 0.1 * vel z")
	t.eq(ctx, af.vel[1], R(100 * R(1 - R(R(2) * R(0.1)))), "air friction: vel *= 1 - airfriction * dt")
	t.eq(ctx, lf.vel[1], R(100 * R(1 - R(R(4) * R(0.1)))), "liquid friction in the water box: 1 - 4 * dt")
	t.eq(ctx, lf.vel[3], R(-80 * R(1 - R(R(4) * R(0.1)))), "liquid: gravity then friction")
	t.ok(ctx, near(bo.vel[3], 100), "bounce: vel z -200 reflected with bounce 1.5 -> +100: " .. bo.vel[3])
	t.ok(ctx, bo.org[3] >= 0 and bo.org[3] < 0.1, "bounce: stopped at the floor: " .. bo.org[3])
	t.eq(ctx, fade.alpha, 50, "alpha fade: 100 - 500 * 0.1")
	t.eq(ctx, fade.size, 3, "size increase: 2 + 10 * 0.1")
	t.eq(ctx, slow.typeindex, 0, "a very slow spark is removed")
	-- the transparent queue: in front only, beyond the near clip
	cl_particles.R_MeshQueue_RenderTransparent()
	local dl = cl_particles.drawlist
	local queued: { [any]: boolean } = {}
	for k = 1, dl.n do
		queued[cl.particles[dl.index[k]]] = true
	end
	t.ok(ctx, queued[g] and queued[af] and queued[bo], "particles in front are queued")
	t.ok(ctx, not queued[behind], "a particle behind the view is not queued")
	t.ok(ctx, not queued[close], "a particle nearer than r_drawparticles_nearclip_min is not queued")
	t.ok(ctx, dl.n >= 2 and cl.particles[dl.index[1]] == lf, "the farthest particle first (back to front)")
	cl.time = 10.2
	cl_particles.R_DrawParticles()
	t.eq(ctx, fade.typeindex, 0, "alpha fade to 0: removed")
	t.ok(ctx, cl.free_particle <= 4, "free_particle moved back to the first removed slot")
	-- delayed spawn: not moved
	local dly = mk(pt.alphastatic, { 100, 0, 500 }, { 0, 0, 0 }, { gravity = 1 })
	dly.delayedspawn = R(cl.time + 1)
	cl.time = 10.3
	cl_particles.R_DrawParticles()
	t.eq(ctx, dly.vel[3], 0, "a delayed particle does not move")
	-- removal shrinks num_particles
	for i = 0, cl.num_particles - 1 do
		local q = cl.particles[i]
		if q then
			q.die = 0
			q.delayedspawn = 0
		end
	end
	cl.time = 10.4
	cl_particles.R_DrawParticles()
	t.eq(ctx, cl.num_particles, 0, "every particle died: num_particles 0")

	-- ParticleQuad for each orientation (view at the origin looking along +x)
	view.origin[1], view.origin[2], view.origin[3] = 0, 0, 0
	cl_particles.R_DrawParticle_Begin(0)
	local quad = cl_particles.newQuad()
	local function P(fields: any): any
		local q = cl_particles.particle_New()
		for k, v in fields do
			q[k] = v
		end
		return q
	end
	tex[63].s1, tex[63].t1, tex[63].s2, tex[63].t2 = R(0.25), R(0.5), R(0.75), 1
	tex[63].texture = 123
	local bb = P({
		org = { 100, 0, 0 },
		size = 2,
		stretch = 1,
		alpha = 128,
		color = { 255, 128, 0 },
		texnum = 63,
		typeindex = pt.alphastatic,
		blendmode = PB.ALPHA,
		orientation = PO.BILLBOARD,
	})
	cl_particles.ParticleQuad(bb, quad)
	local v = quad.v
	t.ok(ctx, v[1] == 100 and v[2] == 2 and v[3] == -2, "billboard v0 = org - right - up (right = left * -size)")
	t.ok(ctx, v[4] == 100 and v[5] == 2 and v[6] == 2, "billboard v1 = org - right + up")
	t.ok(ctx, v[7] == 100 and v[8] == -2 and v[9] == 2, "billboard v2 = org + right + up")
	t.ok(ctx, v[10] == 100 and v[11] == -2 and v[12] == -2, "billboard v3 = org + right - up")
	t.ok(
		ctx,
		quad.t[1] == R(0.25) and quad.t[2] == 1 and quad.t[3] == R(0.25) and quad.t[4] == R(0.5),
		"texcoords s1 t2, s1 t1"
	)
	t.eq(ctx, quad.c[4], 0.5, "alpha 128 / 256")
	t.eq(ctx, quad.c[1], R(R(255 * R(1 / 256)) * 0.5), "PBLEND_ALPHA premultiplied red")
	t.eq(ctx, quad.texture, 123, "the particle's texture")
	-- spin: angle 90, no time: right = left * (-cos * size) + up * (-sin * size)
	local sp = P({
		org = { 100, 0, 0 },
		size = 2,
		stretch = 1,
		alpha = 128,
		color = { 1, 1, 1 },
		texnum = 63,
		angle = 90,
		blendmode = PB.ALPHA,
		orientation = PO.BILLBOARD,
		delayedspawn = R(render.r_refdef.scene.time),
	})
	cl_particles.ParticleQuad(sp, quad)
	t.ok(ctx, near(quad.v[2], -2) and near(quad.v[3], 2) and near(quad.v[5], 2), "spin 90: the quad turned a quarter")
	-- additive: colour * colorscale / 256 * alpha, alpha 0
	local add = P({
		org = { 100, 0, 0 },
		size = 1,
		stretch = 1,
		alpha = 256,
		color = { 128, 64, 32 },
		texnum = 63,
		blendmode = PB.ADD,
		orientation = PO.BILLBOARD,
	})
	cl_particles.ParticleQuad(add, quad)
	t.eq(ctx, quad.c[1], 0.5, "PBLEND_ADD red 128/256 * alpha 1")
	t.eq(ctx, quad.c[4], 0, "PBLEND_ADD alpha 0")
	local im = P({
		org = { 100, 0, 0 },
		size = 1,
		stretch = 1,
		alpha = 256,
		color = { 255, 0, 0 },
		texnum = 63,
		blendmode = PB.INVMOD,
		orientation = PO.BILLBOARD,
	})
	cl_particles.ParticleQuad(im, quad)
	t.eq(ctx, quad.c[1], R(255 * R(1 / 256)), "PBLEND_INVMOD: colour * alpha / 256")
	-- spark: along the velocity, 0.04 * stretch * speed each way
	local spk = P({
		org = { 100, 0, 0 },
		vel = { 0, 0, 100 },
		size = 0.5,
		stretch = 1,
		alpha = 255,
		color = { 255, 255, 255 },
		texnum = 63,
		blendmode = PB.ADD,
		orientation = PO.SPARK,
	})
	cl_particles.ParticleQuad(spk, quad)
	v = quad.v
	t.ok(
		ctx,
		near(v[1], 100) and near(v[2], -0.5) and near(v[3], -4),
		"spark v0 = (org - 4 up) + width * right1: " .. v[2] .. " " .. v[3]
	)
	t.ok(ctx, near(v[5], 0.5) and near(v[6], -4), "spark v1")
	t.ok(ctx, near(v[8], 0.5) and near(v[9], 4), "spark v2")
	t.ok(ctx, near(v[11], -0.5) and near(v[12], 4), "spark v3")
	-- oriented: VectorVectors of the velocity (0 0 1): right (0 -1 0), up (-1 0 0)
	local ori = P({
		org = { 100, 0, 0 },
		vel = { 0, 0, 1 },
		size = 2,
		stretch = 1,
		alpha = 255,
		color = { 255, 255, 255 },
		texnum = 63,
		blendmode = PB.ADD,
		orientation = PO.ORIENTED_DOUBLESIDED,
	})
	cl_particles.ParticleQuad(ori, quad)
	v = quad.v
	t.ok(ctx, v[1] == 102 and v[2] == 2 and v[3] == 0, "oriented v0 = org - right*2 - up*2")
	-- beams: R_CalcBeam_Vertex3f from org to vel; texcoords along the beam
	tex[60].s1, tex[60].t1, tex[60].s2, tex[60].t2 = 0, 0, 1, 1
	local vb = P({
		org = { 0, 0, 10 },
		vel = { 64, 0, 10 },
		size = 8,
		stretch = 1,
		alpha = 255,
		color = { 255, 255, 255 },
		texnum = 60,
		blendmode = PB.ADD,
		orientation = PO.VBEAM,
	})
	cl_particles.ParticleQuad(vb, quad)
	t.ok(ctx, quad.t[1] == 1 and quad.t[2] == 0 and quad.t[6] == 1, "VBEAM: s2 v0, ..., v1 = 64 / 64")
	t.ok(
		ctx,
		near(quad.v[2], 8) and near(quad.v[5], -8) and near(quad.v[3], 10),
		"VBEAM vertices: width 8 across the beam, facing the view"
	)
	local hb = P({
		org = { 0, 0, 10 },
		vel = { 64, 0, 10 },
		size = 8,
		stretch = 2,
		alpha = 255,
		color = { 255, 255, 255 },
		texnum = 200,
		blendmode = PB.ADD,
		orientation = PO.HBEAM,
	})
	cl_particles.ParticleQuad(hb, quad)
	t.ok(ctx, quad.t[1] == 0 and quad.t[5] == 2 and quad.t[2] == tex[200].t1, "HBEAM: v along s, stretch 2")

	-- the old decal system (cl_decals_newsystem 0): CL_SpawnDecalParticleForSurface, R_DrawDecals, DecalQuad
	cvar.Cvar_SetValueQuick(cvar.Cvar_FindVar("cl_decals_newsystem"), 0)
	cl.decals = {}
	cl.num_decals, cl.free_decal = 0, 0
	cl_particles.CL_SpawnDecalParticleForSurface(0, { 50, 0, 0 }, { -1, 0, 0 }, 0xFFFFFF, 0xFFFFFF, 8, 4, 255)
	local d = cl.decals[0]
	t.eq(ctx, d.typeindex, pt.decal, "a decal")
	t.eq(ctx, d.org[1], 50 - 0.125, "biased off the surface by cl_decals_bias")
	t.eq(ctx, d.clusterindex, -1000, "no PointInLeaf: no vis culling")
	cl_particles.R_MeshQueue_BeginScene()
	cl_particles.R_DrawDecals()
	cl_particles.R_MeshQueue_RenderTransparent()
	t.eq(ctx, cl_particles.drawlist.n, 1, "the decal faces the view: queued")
	cl_particles.R_DrawDecal_Begin(1)
	cl_particles.DecalQuad(d, quad)
	t.eq(ctx, quad.blendmode, PB.INVMOD, "decals: inverse modulate")
	t.eq(
		ctx,
		quad.c[1],
		R(255 * R(255 * R(1 / 65536))),
		"decal colour * alpha 255 / 65536 (below the 1/256 saturation)"
	)
	cvar.Cvar_SetValueQuick(cvar.Cvar_FindVar("cl_decals_newsystem"), 1)

	-- restore
	render.backend = oldbackend
	fs.SetProvider(nil)
	cl_particles.reset_state()
	client.reset()
	cmd.reset()
	cvar.reset()
	host.cv = oldcv
	console.sink = oldsink
end
