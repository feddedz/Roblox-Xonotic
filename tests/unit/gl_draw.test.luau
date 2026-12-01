--!strict
-- engine/gl_draw.luau (gl_draw.c + ft2.c metric path @xonotic-v0.8.6) with a fake backend: color codes, UTF-8, the
-- width limit, snapping, kerning, font fallback, the cachepic lookup order, and pinned stringwidth values.
-- The metric cases use game/generated/fonts/metrics.json (python3 tools/fonts/extract_metrics.py) and are skipped
-- without it.
--
-- THE PINNED stringwidth VALUES BELOW ARE NOT VERIFIED AGAINST THE REAL ENGINE. They are what this port computes
-- from the font tables (FreeType's advance formula without the autohinter's adjustments); they only guard against
-- regressions. Checking them needs a C reference built with FreeType (tools/testgen/font_vectors.c, not written yet).
local t = require("../_lib/t")
local lfs = require("@lune/fs")
local serde = require("@lune/serde")
local process = require("@lune/process")
local cmd = require("../../engine/cmd")
local cvar = require("../../engine/cvar")
local gl_draw = require("../../engine/gl_draw")
local prvm_cmds = require("../../engine/prvm_cmds")
local f32round = require("../../engine/_port/f32").round

local JSON = "game/generated/fonts/metrics.json"

-- the extracted JSON as the generated Luau face data (cmap runs, run-length advances, flat kern / bbox)
local function faceFromJson(j: any): any
	local runs = {}
	local cps = {}
	for k in j.cmap do
		table.insert(cps, tonumber(k) :: number)
	end
	table.sort(cps)
	for _, cp in cps do
		table.insert(runs, cp)
		table.insert(runs, cp)
		table.insert(runs, j.cmap[tostring(cp)])
	end
	local adv = {}
	local last = nil
	for g = 0, j.numGlyphs - 1 do
		local a = j.advances[tostring(g)] or 0
		if last == a then
			adv[#adv] += 1
		else
			table.insert(adv, a)
			table.insert(adv, 1)
			last = a
		end
	end
	local kern = nil
	if j.kern then
		kern = {}
		for k, v in j.kern do
			local l, r = string.match(k, "^(%d+),(%d+)$")
			table.insert(kern, (tonumber(l) :: number) * 65536 + (tonumber(r) :: number))
			table.insert(kern, v)
		end
	end
	local bbox = nil
	if j.bbox then
		bbox = {}
		for g, b in j.bbox do
			table.insert(bbox, tonumber(g))
			for _, v in b do
				table.insert(bbox, v)
			end
		end
	end
	return {
		name = j.name,
		upem = j.upem,
		ascender = j.ascender,
		descender = j.descender,
		height = j.height,
		numGlyphs = j.numGlyphs,
		cmap = runs,
		advances = adv,
		kern = kern,
		bbox = bbox,
	}
end

local function setcv(name: string, value: string)
	local c = cvar.Cvar_FindVar(name)
	if not c then
		c = cvar.static(0, name, value, "")
		cvar.Cvar_RegisterVariable(c)
	end
	cvar.Cvar_SetQuick(c, value)
end

-- a fresh gl_draw with the given backend: Render_Init's part, Xonotic's font cvars, then gl_draw_start
local function setup(backend: any)
	cvar.reset()
	gl_draw.backend = backend
	gl_draw.vid = { width = 800, height = 600 }
	setcv("utf8_enable", "1")
	setcv("vid_conwidth", "800")
	setcv("vid_conheight", "600")
	gl_draw.Font_Init()
	gl_draw.GL_Draw_Init()
	-- xonotic-client.cfg "safe font defaults"
	setcv("r_font_disable_freetype", "0")
	setcv("r_font_hinting", "2")
	setcv("r_font_size_snapping", "4")
	setcv("r_font_postprocess_blur", "1")
	setcv("r_font_postprocess_outline", "1")
	gl_draw.gl_draw_start()
end

local function exec(line: string)
	cmd.Cmd_ExecuteString(line, cmd.src_command, false)
end

return function(ctx: t.Ctx)
	local savedvid, savedbackend = gl_draw.vid, gl_draw.backend
	local function restore()
		gl_draw.vid, gl_draw.backend = savedvid, savedbackend
	end
	local calls: { { any } } = {}
	local pics: { [string]: { number } } = {}
	local faces: { [string]: any } = {}
	local backend = {
		GetPicSize = function(name: string): (number?, number?, boolean?)
			local p = pics[name]
			if p then
				return p[1], p[2], p[3] == 1
			end
			return nil, nil, nil
		end,
		FontFace = function(name: string): any
			return faces[name]
		end,
		EmitPic = function(tex: any, x: number, y: number, w: number, h: number, ...: any)
			local a = { ... }
			table.insert(calls, { "pic", tex and tex.name, x, y, w, h, a[9], a[10], a[11], a[12] })
		end,
		EmitGlyph = function(
			g: any,
			x1: number,
			y1: number,
			x2: number,
			y2: number,
			r: number,
			gg: number,
			b: number,
			al: number
		)
			table.insert(calls, { "glyph", g.ch, x1, y1, x2, y2, r, gg, b, al, g.face })
		end,
		EmitFill = function(...: any)
			table.insert(calls, { "fill", ... })
		end,
	}

	---------------------------------------------------------------------------
	-- image font (no FreeType: the conchars widths, all 1): color codes, UTF-8, width limit
	setup(backend)
	local f0 = prvm_cmds.dp_fonts.f[0]
	t.eq(ctx, f0.title, "default", "FONT_DEFAULT title")
	t.eq(ctx, prvm_cmds.dp_fonts.f[8].title, "user0", "FONT_USER(0) title")
	t.eq(ctx, prvm_cmds.dp_fonts.maxsize, 16, "MAX_FONTS")
	t.ok(ctx, f0.ft2 == nil, "no FreeType font for gfx/font_default")
	t.eq(ctx, f0.tex.name, "conchars", "default font falls back to the generated gfx/conchars")
	local function W(s: string, ign: boolean?, maxw: number?, fnt: any?): (number, number, number?)
		return gl_draw.DrawQ_TextWidth_UntilWidth_TrackColors_Scale(
			s,
			0,
			8,
			8,
			1,
			1,
			-1,
			ign == true,
			fnt or f0,
			maxw or 1000000000
		)
	end
	t.eq(ctx, (W("abc")), 24, "3 chars")
	t.eq(ctx, (W("^1ab")), 16, "^1 skipped")
	t.eq(ctx, (W("^1ab", true)), 32, "ignorecolorcodes counts ^1")
	t.eq(ctx, (W("a^^b")), 24, "^^ draws one ^")
	t.eq(ctx, (W("a^^b", true)), 32, "^^ ignored")
	t.eq(ctx, (W("^xzzzq")), 48, "^x with bad hex: all drawn")
	t.eq(ctx, (W("^xF0Aq")), 8, "^xF0A skipped")
	t.eq(ctx, (W("^x12")), 32, "^x at string end: drawn")
	t.eq(ctx, (W("ab^")), 24, "^ at string end: drawn")
	t.eq(ctx, (W("^7^3")), 0, "only codes")
	local _, _, oc = W("^3abc")
	t.eq(ctx, oc, 3, "outcolor ^3")
	_, _, oc = W("ab^xf00")
	t.eq(ctx, oc, 0x1f00f, "outcolor ^xf00 (rgba nibbles)")
	_, _, oc = W("^xF0")
	t.eq(ctx, oc, 7, "^xF0 too short (i+3 < maxlen fails at the end of maxlen?) keeps the default")
	-- maxlen limits the ^x parse: maxlen 4 of "^x123": i+3 < 4 fails
	local wml, mlo = gl_draw.DrawQ_TextWidth_UntilWidth_TrackColors_Scale("^x123", 4, 8, 8, 1, 1, nil, false, f0, 1e9)
	t.eq(ctx, wml, 32, "^x cut by maxlen: drawn")
	t.eq(ctx, mlo, 4, "maxlen out")
	-- UTF-8
	t.eq(ctx, (W("\195\169")), 8, "é is one char with utf8_enable 1")
	setcv("utf8_enable", "0")
	t.eq(ctx, (W("\195\169")), 16, "é is two quake chars with utf8_enable 0")
	setcv("utf8_enable", "1")
	t.eq(ctx, (W("\238\128\129")), 8, "U+E001 (old-style char 1)")
	t.eq(ctx, (W("\238\128\128")), 0, "U+E000 is skipped by the width function (ch > 0xE000 quirk)")
	t.eq(ctx, (W("\226\134\144")), 0, "U+2190 without FreeType: > 0xFF, skipped")
	-- width limit
	local w2, ml2 = W("abcdef", false, 20)
	t.eq(ctx, w2, 16, "cut at maxwidth 20")
	t.eq(ctx, ml2, 2, "maxlen after the cut")
	w2, ml2 = W("abcdef", false, -1)
	t.eq(ctx, w2, 8, "maxwidth <= 0 draws exactly one character")
	t.eq(ctx, ml2, 1, "one byte")
	w2, ml2 = W("^1abc", false, 12)
	t.eq(ctx, w2, 8, "cut after a color code")
	t.eq(ctx, ml2, 3, "the color code is inside the cut")
	w2, ml2 = W("^^ab", false, 12)
	t.eq(ctx, ml2, 1, "cut between the two ^ of ^^ (i0 quirk)")
	-- drawing: colors and quads
	table.clear(calls)
	local x = gl_draw.DrawQ_String_Scale(10, 20, "^1A^xf80B", 0, 8, 8, 1, 1, 1, 1, 1, 1, 0, nil, false, f0)
	t.eq(ctx, #calls, 2, "two quads")
	t.eq(ctx, calls[1][7], 1, "^1 red r")
	t.eq(ctx, calls[1][8], 0, "^1 red g")
	t.eq(ctx, calls[2][8], f32round(0.5333333333333333), "^xf80 green = 8/15")
	t.eq(ctx, x, 26, "pen after two chars (snapped start 10)")
	local c = prvm_cmds.DrawQ_Color
	t.eq(ctx, c[1], 1, "DrawQ_Color tracks the last color")
	setcv("r_textcontrast", "0.8")
	setcv("r_textbrightness", "0.2")
	gl_draw.DrawQ_String_Scale(0, 0, "^2x", 0, 8, 8, 1, 1, 1, 1, 1, 1, 0, nil, false, f0)
	t.eq(ctx, c[2], f32round(1.0), "contrast * 1 + brightness")
	t.eq(ctx, c[1], f32round(0.2), "contrast * 0 + brightness")
	setcv("r_textcontrast", "1")
	setcv("r_textbrightness", "0")
	-- r_draw2d 0: nothing emitted, the width is returned
	table.clear(calls)
	setcv("r_draw2d", "0")
	t.eq(
		ctx,
		(gl_draw.DrawQ_String_Scale(0, 0, "abc", 0, 8, 8, 1, 1, 1, 1, 1, 1, 0, nil, false, f0)),
		24,
		"r_draw2d 0 width"
	)
	t.eq(ctx, #calls, 0, "r_draw2d 0 draws nothing")
	setcv("r_draw2d", "1")

	---------------------------------------------------------------------------
	-- cachepic lookup order and notexture
	pics["gfx/foo.png"] = { 32, 16, 1 }
	pics["gfx/foo.jpg"] = { 64, 64, 0 }
	pics["gfx/bar.jpg"] = { 8, 8, 0 }
	pics["gfx/bar_alpha.jpg"] = { 8, 8, 0 }
	pics["baz.tga"] = { 4, 2, 0 }
	pics["override/qux.png"] = { 3, 3, 0 }
	pics["qux.tga"] = { 5, 5, 0 }
	pics["textures/w.wal"] = { 7, 7, 0 }
	local p = gl_draw.Draw_CachePic_Flags("gfx/foo", 0)
	t.eq(ctx, p.tex.name, "gfx/foo.png", "tga, png, jpg: png before jpg")
	t.eq(ctx, p.width, 32, "width from the image")
	t.ok(ctx, p.hasalpha, "png alpha")
	t.ok(ctx, gl_draw.Draw_CachePic_Flags("gfx/foo", 0) == p, "cached")
	p = gl_draw.Draw_CachePic_Flags("gfx/bar.tga", 0)
	t.eq(ctx, p.tex.name, "gfx/bar.jpg", "extension stripped, jpg found")
	t.eq(ctx, p.tex.alphaname, "gfx/bar_alpha.jpg", "jpeg _alpha merge recorded")
	t.ok(ctx, p.hasalpha, "_alpha gives alpha")
	p = gl_draw.Draw_CachePic_Flags("gfx/baz", 0)
	t.eq(ctx, p.tex.name, "baz.tga", "gfx/ prefix dropped as second try")
	p = gl_draw.Draw_CachePic_Flags("qux", 0)
	t.eq(ctx, p.tex.name, "override/qux.png", "no path: override/ first")
	p = gl_draw.Draw_CachePic_Flags("textures/w", 0)
	t.eq(ctx, p.tex.name, "textures/w.wal", "textures/: .wal allowed")
	p = gl_draw.Draw_CachePic_Flags("gfx/missing", 2)
	t.ok(ctx, p.notexture, "missing: notexture")
	t.eq(ctx, p.width, 16, "notexture is 16x16")
	p = gl_draw.Draw_CachePic_Flags("gfx/crosshair5", 0)
	t.eq(ctx, p.tex.kind, "generated", "embedded crosshair")
	t.eq(ctx, p.width, 8, "embedded size")
	p = gl_draw.Draw_CachePic_Flags("gfx/foo2", 1)
	t.ok(ctx, p.notexture, "missing NOTPERSISTENT: notexture (autoload cleared)")
	pics["gfx/auto.tga"] = { 10, 10, 0 }
	p = gl_draw.Draw_CachePic_Flags("gfx/auto", 1)
	t.ok(ctx, p.tex == nil and p.autoload, "NOTPERSISTENT found: loaded on use")
	t.eq(ctx, p.width, 10, "size known before load")
	t.eq(ctx, gl_draw.Draw_GetPicTexture(p).name, "gfx/auto.tga", "Draw_GetPicTexture loads it")
	gl_draw.Draw_FreePic("gfx/auto")
	t.eq(ctx, p.width, 0, "Draw_FreePic clears the size")
	-- hooks (what VM_drawpic / VM_getimagesize call)
	gl_draw.install()
	table.clear(calls)
	prvm_cmds.hooks.DrawQ_Pic(1, 2, "gfx/foo", 0, 0, 1, 1, 1, 1, 0)
	t.eq(ctx, calls[1][2], "gfx/foo.png", "hook DrawQ_Pic")
	t.eq(ctx, calls[1][5], 32, "size 0 = the pic's width")
	t.eq(ctx, prvm_cmds.hooks.FindFont("user1", false), 9, "hook FindFont index")

	---------------------------------------------------------------------------
	-- FreeType fonts from the extracted metrics
	if not lfs.isFile(JSON) then
		t.skip(ctx, "metric cases need " .. JSON .. " (python3 tools/fonts/extract_metrics.py)")
		restore()
		return
	end
	local js = serde.decode("json", lfs.readFile(JSON))
	for name, j in js do
		j.name = name
		faces[name] = faceFromJson(j)
	end
	setup(backend)
	-- font-xolonium.cfg (con_textsize 10, hud_fontsize 11)
	exec("loadfont console fonts/unifont,fonts/xolonium-regular.otf,gfx/vera-sans 10")
	exec("loadfont user1 fonts/xolonium-regular.otf,fonts/unifont,gfx/vera-sans 4 6 8 10 12 14 16 20 24 28 32 11")
	exec("loadfont user2 fonts/xolonium-bold.otf,fonts/unifont,gfx/vera-sans 4 6 8 10 12 14 16 20 24 28 32 11")
	local fonts = prvm_cmds.dp_fonts.f
	local u1, u2, con = fonts[9], fonts[10], fonts[1]
	t.ok(ctx, u1.ft2 ~= nil and u2.ft2 ~= nil and con.ft2 ~= nil, "FreeType fonts loaded")
	if not u1.ft2 then
		restore()
		return
	end
	t.eq(ctx, u1.ft2.font_maps[4].size, 12, "map size 12")
	t.eq(ctx, u1.ft2.font_maps[4].intSize, 10, "Font_SearchSize: xolonium height 1.2 em -> 10 px for 12")
	t.ok(ctx, u1.ft2.next ~= nil and u1.ft2.next.name == "fonts/unifont", "unifont fallback linked")
	t.ok(ctx, u1.ft2.has_kerning, "xolonium has a kern table")
	local function SW(s: string, size: number, fnt: any, ign: boolean?): number
		return (
			gl_draw.DrawQ_TextWidth_UntilWidth_TrackColors_Scale(s, 0, size, size, 1, 1, nil, ign == true, fnt, 1e9)
		)
	end
	-- snapping: 11.6 snaps to a map size with r_font_size_snapping 4, not with 0
	local snapped = SW("Hello", 11.6, u1)
	setcv("r_font_size_snapping", "0")
	local unsnapped = SW("Hello", 11.6, u1)
	setcv("r_font_size_snapping", "4")
	t.ok(ctx, snapped ~= unsnapped, "size snapping changes the width")
	t.eq(ctx, snapped, SW("Hello", 12, u1), "11.6 snaps to the 12 px map")
	-- kerning
	local kpair = nil
	for _, pair in { "AV", "To", "AT", "Ty", "LT", "Yo", "AY", "VA", "Te", "P." } do
		local a = SW(pair, 24, u1)
		setcv("r_font_kerning", "0")
		local b = SW(pair, 24, u1)
		setcv("r_font_kerning", "1")
		if a ~= b then
			kpair = pair
			break
		end
	end
	t.ok(ctx, kpair ~= nil, "a kerned pair changes the width")
	-- fallback: U+0149 is not in xolonium, unifont has it
	table.clear(calls)
	gl_draw.DrawQ_String_Scale(0, 0, "\197\137", 0, 12, 12, 1, 1, 1, 1, 1, 1, 0, nil, false, u1)
	t.eq(ctx, calls[1] and calls[1][11], "fonts/unifont.ttf", "glyph from the fallback face")
	-- glyph quads come in order, the pen advances by the engine's advance
	table.clear(calls)
	local xe = gl_draw.DrawQ_String_Scale(0, 0, "ab", 0, 12, 12, 1, 1, 1, 1, 1, 1, 0, nil, false, u1)
	t.eq(ctx, #calls, 2, "two FreeType glyphs")
	t.eq(ctx, xe, SW("ab", 12, u1), "drawn advance == stringwidth")
	-- U+E0xx in a FreeType font: old-style image glyphs of gfx/vera-sans (no file here: conchars)
	table.clear(calls)
	gl_draw.DrawQ_String_Scale(0, 0, "\238\128\129", 0, 12, 12, 1, 1, 1, 1, 1, 1, 0, nil, false, u1)
	t.eq(ctx, calls[1] and calls[1][1], "pic", "U+E001 drawn from the image font")

	-- the reference values PIL's FreeType (native hinter) gives: how often the table formula differs
	local diff, total = 0, 0
	for name, j in js do
		local ref = j.reference_pil_freetype
		if ref and j.upem then
			for size, r in ref do
				local ppem = tonumber(size) :: number
				for cp, adv in r.advance do
					local gid = j.cmap[cp]
					if gid then
						local units = j.advances[tostring(gid)]
						local mine = math.floor(units * ppem / j.upem + 0.5)
						total += 1
						if mine ~= adv then
							diff += 1
						end
					end
				end
			end
		end
		local _ = name
	end
	print(
		string.format(
			"gl_draw: advance formula vs PIL/FreeType native hinter: %d of %d ASCII advances differ",
			diff,
			total
		)
	)

	-- pinned stringwidth values (NOT verified against the real engine, see the header; codepoints < U+0180: the JSON's range)
	local pins: { { any } } = {
		-- { font, size, text, ignorecolorcodes, width }
		{ "user1", 11, "Hello world", false, 52 },
		{ "user1", 11, "^1Red ^2Green ^7White", false, 82 },
		{ "user1", 11, "^1Red ^2Green ^7White", true, 115 },
		{ "user1", 12, "AVATAR Tokyo", false, 85 },
		{ "user1", 12, "The quick brown fox jumps over the lazy dog", false, 239 },
		{ "user1", 12, "0123456789", false, 70.00000762939453 },
		{ "user1", 12, "100%", false, 32 },
		{ "user1", 12, "^xf80Orange^7 text", false, 61 },
		{ "user1", 12, "Frags: 25  Deaths: 3", false, 106 },
		{ "user1", 14, "Capture the Flag", false, 108 },
		{ "user1", 16, "WWWWWWWWWW", false, 150 },
		{ "user1", 16, "iiiiiiiiii", false, 30 },
		{ "user1", 20, "Xonotic", false, 67 },
		{ "user1", 24, "VICTORY", false, 99 },
		{ "user1", 8, "small text", false, 35 },
		{ "user1", 10, "Ünïcödé ÄÖÜ ß", false, 62 },
		{ "user1", 10, "Łódź Šđž Ŧŋ", false, 54 },
		{ "user1", 13.5, "between sizes", false, 92 },
		{ "user1", 32, "Big", false, 46 },
		{ "user1", 6, "tiny", false, 9 },
		{ "user2", 11, "Hello world", false, 55 },
		{ "user2", 12, "AVATAR Tokyo", false, 87 },
		{ "user2", 16, "Scoreboard", false, 83 },
		{ "user2", 24, "^3Yellow^7 Bold", false, 129 },
		{ "user2", 12, "Kills 10 - 2", false, 58 },
		{ "console", 10, "]connect localhost", false, 90 },
		{ "console", 10, "Hello world", false, 55 },
		{ "console", 10, "^1error: ^7missing file", false, 95 },
		{ "console", 10, "ŉ ſ Ő", false, 25 },
		{ "console", 12, "^^caret ^xzzz", false, 60 },
	}
	local out = {}
	for _, pin in pins do
		local fnt = if pin[1] == "user1" then u1 elseif pin[1] == "user2" then u2 else con
		local got = SW(pin[3], pin[2], fnt, pin[4])
		if process.env.GLDRAW_PIN == "1" then
			table.insert(
				out,
				string.format(
					'\t\t{ "%s", %s, %q, %s, %.17g },',
					pin[1],
					tostring(pin[2]),
					pin[3],
					tostring(pin[4]),
					got
				)
			)
		else
			t.eq(ctx, got, pin[5], "stringwidth " .. pin[1] .. " " .. pin[2] .. " " .. pin[3])
		end
	end
	if #out > 0 then
		print(table.concat(out, "\n"))
	end
	restore()
end
