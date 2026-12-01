--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc.

This program is free software; you can redistribute it and/or
modify it under the terms of the GNU General Public License
as published by the Free Software Foundation; either version 2
of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.

See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program; if not, write to the Free Software
Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.

ft2.c: "FreeType 2 and UTF-8 encoding support for DarkPlaces" (DarkPlaces contributors, same license).
]]
--[[
	Port of gl_draw.c @xonotic-v0.8.6 (the 2D drawing logic: cachepic table, font table, loadfont, the text
	color-code state machine and width measurement, DrawQ_*) and of ft2.c's metric path (font maps, sizes, size
	snapping, advances, kerning, postprocess padding). What OpenGL / FreeType did is behind gl_draw.backend
	(platform/render/draw2d.luau on Roblox, a fake in the tests; nil = no renderer: nothing is drawn, no image or
	font file loads, as a DarkPlaces client without textures / FreeType DLL):

	  backend.GetPicSize(filename) -> (width, height, hasalpha?) | nil
	      the image decoder's result for one image FILE (with extension: image.c's format order is ported here);
	  backend.FontFace(filename) -> face | nil
	      the font file as FreeType would read it: the table data of tools/fonts/extract_metrics.py
	      (game/generated/fonts/<name>.luau: upem, ascender, descender, height, cmap runs, advances (run-length),
	      kern pairs, bbox); the FreeType calls ft2.c makes (FT_Set_Char_Size, FT_Get_Char_Index, FT_Load_Glyph's
	      metrics, FT_Get_Kerning) are reproduced below from it ("FreeType stand-in");
	  backend.Setup2D(conwidth, conheight)  (R_ResetViewRendering2D_Common: ortho 0..conwidth x 0..conheight)
	  backend.EmitPic(tex, x, y, w, h, s1, t1, s2, t2, s3, t3, s4, t4, r1, g1, b1, a1, r2, g2, b2, a2, r3, g3, b3, a3,
	      r4, g4, b4, a4, flags)   corners 1 = top left, 2 = top right, 3 = bottom left, 4 = bottom right (the
	      DrawQ_SuperPic order); DrawQ_Pic and the old-style (image font) text glyphs come through here too;
	  backend.EmitRotPic(tex, x1, y1, x2, y2, x3, y3, x4, y4, r, g, b, a, flags)   corners top left, top right,
	      bottom right, bottom left (DrawQ_RotPic's vertex order), texcoords 0..1;
	  backend.EmitFill(x, y, w, h, r, g, b, a, flags);
	  backend.EmitGlyph(glyph, x1, y1, x2, y2, r, g, b, a, flags)   a FreeType glyph quad placed by the engine
	      (glyph = the font map's glyph slot: .ch codepoint, .gid, .face (font file), .size / .intSize of the map,
	      .txmin/.txmax/.tymin/.tymax in the map texture layout of Font_LoadMap, .vxmin/.vxmax/.vymin/.vymax,
	      .advance_x, .map_identifier, .outline / .blur of the font's settings);
	  backend.EmitLine(width, x1, y1, x2, y2, r, g, b, a, flags);
	  backend.EmitMesh(mesh, flags, hasalpha)  (DrawQ_Mesh, optional);
	  backend.SetClipArea(ix, iy, iw, ih)  real pixels, top-left origin (GL_Scissor gets vid.height - iy - ih);
	  backend.ResetClipArea(); backend.Finish()  (DrawQ_Finish: end of the 2D frame).
	Every backend function is optional. Coordinates are the virtual vid_conwidth x vid_conheight canvas.

	A texture (rtexture_t) is a table { kind, name, width, height, hasalpha?, alphaname?, pixels? }: kind "file"
	(an image file: name with extension; alphaname = the <name>_alpha.jpg image.c merges), "notexture"
	(r_texture_notexture, 16x16), "generated" (draw_generatepic's embedded / conchars / ditherpattern images),
	"lmp" (palette lump), "fontmap" (a FreeType glyph map texture: name = Font_LoadMap's map_identifier),
	"newpic" (Draw_NewPic pixels, BGRA buffer).

	State of other C files used here (plain values, documented C defaults while their owner is not ported):
	  gl_draw.vid = { width, height } (vid_shared.c viddef_t vid: engine/render.luau's render.vid, bound by R_Init2D /
	    draw2d.install; the platform sets it from the real window; 0 = no window yet, then vid_width / vid_height as
	    VID_Open would use them);
	  gl_draw.r_refdef = { draw2dstage, view = { x, y, width, height } } (render.h r_refdef: a renderer port may
	    replace it with the real one; view.width 0 = the whole window);
	  cvars registered by unported files read through their C defaults while unregistered: r_draw2d "1"
	    (gl_rmain.c), vid_conwidth "640" / vid_conheight "480" (cl_screen.c), vid_width "640" / vid_height
	    "480" (vid_shared.c), gl_texturecompression / gl_texturecompression_2d / r_texture_dds_load "0"
	    (gl_textures.c), developer_loading "0".
	Port instrumentation: gl_draw.stats = { pics, rotpics, fills, glyphs, oldglyphs, lines, strings } counts the
	emitted primitives (tests and cl_signon read and reset it).
	gl_draw.install() (run when this module loads; engine/cl_screen.luau loads it with the client) sets
	prvm_cmds.hooks (see engine/prvm_cmds.luau's header); each hook first runs gl_draw.ensure(): the first time in
	a host (cvars not registered yet) what Render_Init / R_Modules_Start do for this file: Font_Init, GL_Draw_Init,
	gl_draw_start.
	NOT YET PORTED (GPU work, logged once when reached): the pixel work of draw_generateconchars /
	draw_generateditherpattern / embedded pics (only names and sizes), the glyph rasterising and outline / blur
	pixel processing of Font_LoadMap / Font_Postprocess (tools/fonts/make_atlas.py does it offline), DrawQ_LineLoop,
	DrawQ_Lines, the DDS cache, cl_dyntexture.c, wad.c (Xonotic ships no gfx.wad).
]]
local cmd = require("./cmd")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local fs = require("./fs")
local libc = require("./_port/libc")
local libm = require("./_port/libm")
local prvm_cmds = require("./prvm_cmds")
local utf8lib = require("./utf8lib")

local gl_draw = {}

local R = f32.round
local toint = libc.toint
local band, bor, bxor, rshift, lshift = bit32.band, bit32.bor, bit32.bxor, bit32.rshift, bit32.lshift
local Con_Printf, Con_DPrintf = console.Con_Printf, console.Con_DPrintf

export type Texture = {
	kind: string,
	name: string,
	width: number,
	height: number,
	hasalpha: boolean?,
	alphaname: string?,
	pixels: any?,
	texflags: number?,
}

gl_draw.backend = nil :: any
gl_draw.vid = { width = 0, height = 0 }
gl_draw.r_refdef = { draw2dstage = 0, view = { x = 0, y = 0, width = 0, height = 0 } } :: any
gl_draw.stats = { pics = 0, rotpics = 0, fills = 0, glyphs = 0, oldglyphs = 0, lines = 0, strings = 0 }
gl_draw.r_draw2d_force = false -- qboolean r_draw2d_force
gl_draw.blend = { src = "GL_ONE", dst = "GL_ZERO", depthmask = true } -- the last DrawQ_ProcessDrawFlag state

local MAX_QPATH = 128
local MAX_CACHED_PICS, CACHEPICHASHSIZE = 1024, 256 -- quakedef.h L167-168
local CACHEPICFLAG_NOTPERSISTENT, CACHEPICFLAG_QUIET, CACHEPICFLAG_NOCOMPRESSION = 1, 2, 4 -- draw.h L53-63
local CACHEPICFLAG_NOCLAMP, CACHEPICFLAG_NEWPIC, CACHEPICFLAG_MIPMAP, CACHEPICFLAG_NEAREST = 8, 16, 32, 64
local TEXF_ALPHA, TEXF_MIPMAP, TEXF_CLAMP, TEXF_FORCENEAREST, TEXF_COMPRESS = 0x1, 0x2, 0x20, 0x40, 0x200 -- r_textures.h
local DRAWFLAG_ADDITIVE, DRAWFLAG_MODULATE, DRAWFLAG_2XMODULATE, DRAWFLAG_SCREEN = 1, 2, 3, 4 -- draw.h L91-101
local MAX_FONT_SIZES, MAX_FONT_FALLBACKS = 16, 3 -- draw.h L112-113
local MAX_FONTS, FONTS_EXPAND = 16, 8 -- draw.h L140-141
local STRING_COLOR_TAG, STRING_COLOR_DEFAULT, STRING_COLOR_RGB_TAG_CHAR = 94, 7, 120 -- draw.h L154-157 ('^', 'x')
local FONT_CHARS_PER_LINE, FONT_CHAR_LINES = 16, 16 -- ft2_fontdefs.h
local FONT_CHARS_PER_MAP = FONT_CHARS_PER_LINE * FONT_CHAR_LINES
local POSTPROCESS_MAXRADIUS = 8 -- ft2.c L226
local MAX_FONTFILES = 8 -- ft2.c L247

-- the bytes of a C string (1-based index; NUL past the end)
local function at(s: string, i: number): number
	return string.byte(s, i) or 0
end

--=============================================================================
-- cvars

local CVAR_SAVE = cvar.CVAR_SAVE
-- the cvar_t of gl_draw.c (L34-46) and ft2.c (L36-43): C variable name -> { flags, name, default, description }
local CVARDEFS: { [string]: { any } } = {
	r_textshadow = {
		CVAR_SAVE,
		"r_textshadow",
		"0",
		"draws a shadow on all text to improve readability (note: value controls offset, 1 = 1 pixel, 1.5 = 1.5 pixels, etc)",
	},
	r_textbrightness = {
		CVAR_SAVE,
		"r_textbrightness",
		"0",
		"additional brightness for text color codes (0 keeps colors as is, 1 makes them all white)",
	},
	r_textcontrast = {
		CVAR_SAVE,
		"r_textcontrast",
		"1",
		"additional contrast for text color codes (1 keeps colors as is, 0 makes them all black)",
	},
	r_font_postprocess_blur = { CVAR_SAVE, "r_font_postprocess_blur", "0", "font blur amount" },
	r_font_postprocess_outline = { CVAR_SAVE, "r_font_postprocess_outline", "0", "font outline amount" },
	r_font_postprocess_shadow_x = {
		CVAR_SAVE,
		"r_font_postprocess_shadow_x",
		"0",
		"font shadow X shift amount, applied during outlining",
	},
	r_font_postprocess_shadow_y = {
		CVAR_SAVE,
		"r_font_postprocess_shadow_y",
		"0",
		"font shadow Y shift amount, applied during outlining",
	},
	r_font_postprocess_shadow_z = {
		CVAR_SAVE,
		"r_font_postprocess_shadow_z",
		"0",
		"font shadow Z shift amount, applied during blurring",
	},
	r_font_hinting = {
		CVAR_SAVE,
		"r_font_hinting",
		"3",
		"0 = no hinting, 1 = light autohinting, 2 = full autohinting, 3 = full hinting",
	},
	r_font_antialias = { CVAR_SAVE, "r_font_antialias", "1", "0 = monochrome, 1 = grey" },
	r_nearest_2d = {
		CVAR_SAVE,
		"r_nearest_2d",
		"0",
		"use nearest filtering on all 2d textures (including conchars)",
	},
	r_nearest_conchars = { CVAR_SAVE, "r_nearest_conchars", "0", "use nearest filtering on conchars texture" },
	r_font_disable_freetype = {
		CVAR_SAVE,
		"r_font_disable_freetype",
		"1",
		"disable freetype support for fonts entirely",
	},
	r_font_use_alpha_textures = {
		CVAR_SAVE,
		"r_font_use_alpha_textures",
		"0",
		"use alpha-textures for font rendering, this should safe memory",
	},
	r_font_size_snapping = {
		CVAR_SAVE,
		"r_font_size_snapping",
		"1",
		"stick to good looking font sizes whenever possible - bad when the mod doesn't support it!",
	},
	r_font_kerning = { CVAR_SAVE, "r_font_kerning", "1", "Use kerning if available" },
	r_font_diskcache = {
		CVAR_SAVE,
		"r_font_diskcache",
		"0",
		"save font textures to disk for future loading rather than generating them every time",
	},
	r_font_compress = {
		CVAR_SAVE,
		"r_font_compress",
		"0",
		"use texture compression on font textures to save video memory",
	},
	r_font_nonpoweroftwo = {
		CVAR_SAVE,
		"r_font_nonpoweroftwo",
		"1",
		"use nonpoweroftwo textures for font (saves memory, potentially slower)",
	},
	developer_font = { CVAR_SAVE, "developer_font", "0", "prints debug messages about fonts" },
}
-- defaults of the cvars of other (unported) files read here (see the header)
local FOREIGN: { [string]: string } = {
	r_draw2d = "1",
	vid_conwidth = "640",
	vid_conheight = "480",
	vid_width = "640",
	vid_height = "480",
	gl_texturecompression = "0",
	gl_texturecompression_2d = "0",
	r_texture_dds_load = "0",
	developer_loading = "0",
}

-- value and integer of a cvar: the registered one, else its C default (a cvar_t parses its default string)
local function cv(name: string): (number, number)
	local c = cvar.Cvar_FindVar(name)
	if c then
		return c.value, c.integer
	end
	local d = FOREIGN[name] or (CVARDEFS[name] :: { any })[3]
	return R(libc.atof(d)), libc.atoi(d)
end
local function cvvalue(name: string): number
	return (cv(name))
end
local function cvint(name: string): number
	local _, i = cv(name)
	return i
end

local function RegisterVariable(var: string)
	local d = CVARDEFS[var]
	cvar.Cvar_RegisterVariable(cvar.static(d[1], d[2], d[3], d[4]))
end

-- vid.width / vid.height (see the header)
local function vidwidth(): number
	local w = gl_draw.vid.width
	if w > 0 then
		return w
	end
	return cvint("vid_width")
end
local function vidheight(): number
	local h = gl_draw.vid.height
	if h > 0 then
		return h
	end
	return cvint("vid_height")
end

local notported: { [string]: boolean } = {}
local function notPorted(what: string)
	if not notported[what] then
		notported[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

local function B(): any
	return gl_draw.backend
end

-- FS_LoadFile (engine/fs.luau; a file that does not exist is nil without fs.luau's "no provider" log line)
local function FS_LoadFile(path: string, quiet: boolean): string?
	if fs.realfiles[path] == nil and not fs.FS_FileExists(path) then
		return nil
	end
	return fs.FS_LoadFile(path, quiet)
end

--=============================================================================
-- textures (gl_textures.c stand-ins)

-- gl_rmain.c R_BuildNoTexture: r_texture_notexture, 16x16
local r_texture_notexture: Texture = { kind = "notexture", name = "notexture", width = 16, height = 16 }
gl_draw.r_texture_notexture = r_texture_notexture

-- R_TextureWidth / R_TextureHeight (0 for NULL)
local function R_TextureWidth(tex: Texture?): number
	return if tex then tex.width else 0
end
local function R_TextureHeight(tex: Texture?): number
	return if tex then tex.height else 0
end

--=============================================================================
-- image.c (which file loadimagepixelsbgra loads, and its size)

local image_width, image_height = 0, 0

-- fs.c FS_FileExtension: the extension after the last '.' of the last path component ("" if none)
local function FS_FileExtension(inp: string): string
	local sep = 0
	for i = #inp, 1, -1 do
		local c = string.sub(inp, i, i)
		if c == "/" or c == "\\" or c == ":" then
			sep = i
			break
		end
	end
	local dot = nil
	for i = #inp, sep + 1, -1 do
		if string.sub(inp, i, i) == "." then
			dot = i
			break
		end
	end
	return if dot then string.sub(inp, dot + 1) else ""
end

-- port: image.c Image_StripImageExtension L838-850 @xonotic-v0.8.6
local function Image_StripImageExtension(inp: string): string
	local ext = FS_FileExtension(inp)
	if ext == "tga" or ext == "pcx" or ext == "lmp" or ext == "png" or ext == "jpg" or ext == "wal" then
		-- FS_StripExtension: cut at the last '.'
		return string.sub(inp, 1, #inp - #ext - 1)
	end
	return string.sub(inp, 1, MAX_QPATH - 1)
end

-- image.c L908-963 (Xonotic is not GAME_TENEBRAE / GAME_DELUXEQUAKE)
local imageformats_nopath = {
	"override/%s.tga",
	"override/%s.png",
	"override/%s.jpg",
	"textures/%s.tga",
	"textures/%s.png",
	"textures/%s.jpg",
	"%s.tga",
	"%s.png",
	"%s.jpg",
	"%s.pcx",
}
local imageformats_textures = { "%s.tga", "%s.png", "%s.jpg", "%s.pcx", "%s.wal" }
local imageformats_gfx = { "%s.tga", "%s.png", "%s.jpg", "%s.pcx" }
local imageformats_other = { "%s.tga", "%s.png", "%s.jpg", "%s.pcx" }

-- port: image.c loadimagepixelsbgra L966-1083 @xonotic-v0.8.6
-- (the decoder is backend.GetPicSize: the result is the loaded file's texture record, image_width / image_height
-- set as the C sets them; the jpeg <name>_alpha.jpg merge is recorded in alphaname; r_fixtrans_auto and sRGB
-- conversion change pixels only)
local function loadimagepixelsbgra(filename: string, complain: boolean): Texture?
	local basename = Image_StripImageExtension(filename)
	-- replace *'s with #, so commandline utils don't get confused when dealing with the external files
	basename = string.gsub(basename, "%*", "#")
	local name = ""
	local slash = string.find(basename, "/", 1, true)
	if slash then
		name = string.sub(basename, 1, slash - 1)
	end
	local firstformat
	if libc.strcasecmp(name, "textures") == 0 then
		firstformat = imageformats_textures
	elseif libc.strcasecmp(name, "gfx") == 0 then
		firstformat = imageformats_gfx
	elseif not slash then
		firstformat = imageformats_nopath
	else
		firstformat = imageformats_other
	end
	local backend = B()
	local getsize = backend and backend.GetPicSize
	for _, format in firstformat do
		local fname = string.sub(string.gsub(format, "%%s", (string.gsub(basename, "%%", "%%%%"))), 1, MAX_QPATH - 1)
		if getsize then
			local w, h, hasalpha = getsize(fname)
			if w then
				image_width = w
				image_height = h
				local tex: Texture = { kind = "file", name = fname, width = w, height = h, hasalpha = hasalpha == true }
				if string.sub(format, -4) == ".jpg" then -- jpeg can't do alpha, so let's simulate it by loading another jpeg
					local name2 = string.sub(
						string.gsub(format, "%%s", (string.gsub(basename .. "_alpha", "%%", "%%%%"))),
						1,
						MAX_QPATH - 1
					)
					local w2, h2 = getsize(name2)
					if w2 then
						if w2 == w and h2 == h then
							tex.alphaname = name2
							tex.hasalpha = true
						else
							Con_Printf("loadimagepixelsrgba: corrupt or invalid alpha image %s_alpha\n", basename)
						end
					end
				end
				if cvint("developer_loading") ~= 0 then
					Con_DPrintf("loaded image %s (%dx%d)\n", fname, image_width, image_height)
				end
				return tex
			end
		end
	end
	if complain then
		Con_Printf("Couldn't load %s using ", filename)
		for k, format in firstformat do
			Con_Printf(if k == 1 then '"%s"' elseif k < #firstformat then ', "%s"' else ' or "%s".\n', format)
		end
	end
	return nil
end

--=============================================================================
-- gl_draw.c

local cachepichash: { [number]: any } = {} -- [0..CACHEPICHASHSIZE-1] chain heads
local cachepics: { any } = {} -- cachepics[1 .. numcachepics]
local numcachepics = 0
local drawtexturepool = false -- rtexturepool_t *drawtexturepool (allocated by gl_draw_start)

local function newcachepic(): any
	return {
		width = 0,
		height = 0,
		autoload = false,
		texflags = 0,
		lastusedframe = 0,
		tex = nil :: Texture?,
		chain = nil,
		flags = 0,
		hasalpha = false,
		name = "",
		allow_free_tex = false,
		notexture = false, -- port: tex == r_texture_notexture, for prvm_cmds' hooks
	}
end
local function settex(pic: any, tex: Texture?)
	pic.tex = tex
	pic.notexture = tex == r_texture_notexture
end

-- (the pixels of the generated images are GPU data, see the header: name and size only)
-- port: gl_draw.c draw_generateconchars L63-115 @xonotic-v0.8.6
local function draw_generateconchars(): Texture
	notPorted("gl_draw.c draw_generateconchars pixels (lhfont.h)")
	return { kind = "generated", name = "conchars", width = 256, height = 256, hasalpha = true }
end

-- port: gl_draw.c draw_generateditherpattern L117-125 @xonotic-v0.8.6
local function draw_generateditherpattern(): Texture
	return { kind = "generated", name = "ditherpattern", width = 8, height = 8 }
end

-- data: gl_draw.c embeddedpics L136-288 @xonotic-v0.8.6 (name, width, height; the pixel strings are GPU data)
local embeddedpics = {
	{ "gfx/prydoncursor001", 16, 16 },
	{ "ui/mousepointer", 16, 16 },
	{ "gfx/crosshair1", 16, 16 },
	{ "gfx/crosshair2", 16, 16 },
	{ "gfx/crosshair3", 16, 16 },
	{ "gfx/crosshair4", 16, 16 },
	{ "gfx/crosshair5", 8, 8 },
	{ "gfx/crosshair6", 2, 2 },
	{ "gfx/crosshair7", 16, 16 },
}

-- port: gl_draw.c draw_generatepic L290-303 @xonotic-v0.8.6
local function draw_generatepic(name: string, quiet: boolean): Texture
	for _, p in embeddedpics do
		if name == p[1] then
			return { kind = "generated", name = p[1], width = p[2], height = p[3], hasalpha = true }
		end
	end
	if name == "gfx/conchars" then
		return draw_generateconchars()
	end
	if name == "gfx/colorcontrol/ditherpattern" then
		return draw_generateditherpattern()
	end
	if not quiet then
		Con_DPrintf("Draw_CachePic: failed to load %s\n", name)
	end
	return r_texture_notexture
end

local draw_frame = 1

-- cl_dyntexture.c CL_GetDynTexture: no dynamic texture is linked (cl_video.c / cl_dyntexture.c not ported)
local function CL_GetDynTexture(_name: string): Texture?
	return nil
end

-- wad.c W_GetLumpName: Xonotic ships no gfx.wad (wad.c not ported)
local function W_GetLumpName(_name: string): string?
	return nil
end

local function hashof(path: string): number
	local crc = common.CRC_Block(path)
	return bxor(rshift(crc, 8), crc) % CACHEPICHASHSIZE
end

-- a texture record of a loaded image (R_LoadTexture2D)
local function R_LoadTexture2D(img: Texture, texflags: number): Texture
	return {
		kind = img.kind,
		name = img.name,
		width = img.width,
		height = img.height,
		hasalpha = img.hasalpha,
		alphaname = img.alphaname,
		pixels = img.pixels,
		texflags = texflags,
	}
end

--[[
================
Draw_CachePic
================
]]
-- FIXME: move this to client somehow
-- port: gl_draw.c Draw_CachePic_Flags L313-510 @xonotic-v0.8.6
local function Draw_CachePic_Flags(path: string, cachepicflags: number): any
	local crc, hashkey
	local pixels: Texture? = nil
	local pic: any
	local lmpdata
	local lmpname
	local texflags
	local loaded = false

	texflags = TEXF_ALPHA
	if band(cachepicflags, CACHEPICFLAG_NOCLAMP) == 0 then
		texflags = bor(texflags, TEXF_CLAMP)
	end
	if band(cachepicflags, CACHEPICFLAG_MIPMAP) ~= 0 then
		texflags = bor(texflags, TEXF_MIPMAP)
	end
	if
		band(cachepicflags, CACHEPICFLAG_NOCOMPRESSION) == 0
		and cvint("gl_texturecompression_2d") ~= 0
		and cvint("gl_texturecompression") ~= 0
	then
		texflags = bor(texflags, TEXF_COMPRESS)
	end
	if band(cachepicflags, CACHEPICFLAG_NEAREST) ~= 0 or cvint("r_nearest_2d") ~= 0 then
		texflags = bor(texflags, TEXF_FORCENEAREST)
	end

	-- check whether the picture has already been cached
	crc = common.CRC_Block(path)
	hashkey = bxor(rshift(crc, 8), crc) % CACHEPICHASHSIZE
	local reload = false
	pic = cachepichash[hashkey]
	while pic do
		if path == pic.name then
			-- if it was created (or replaced) by Draw_NewPic, just return it
			if band(pic.flags, CACHEPICFLAG_NEWPIC) ~= 0 then
				return pic
			end
			-- ignore TEXF_COMPRESS when comparing, because fallback pics remove the flag, and ignore TEXF_MIPMAP
			-- because QC specifies that
			if band(bxor(pic.texflags, texflags), bit32.bnot(bor(TEXF_COMPRESS, TEXF_MIPMAP))) == 0 then
				if band(cachepicflags, CACHEPICFLAG_NOTPERSISTENT) == 0 then
					if pic.tex then
						pic.autoload = false -- persist it
					else
						reload = true -- load it below, and then persist
					end
				end
				if not reload then
					return pic
				end
				break
			end
		end
		pic = pic.chain
	end

	if not reload then
		if numcachepics == MAX_CACHED_PICS then
			Con_Printf("Draw_CachePic: numcachepics == MAX_CACHED_PICS\n")
			-- FIXME: support NULL in callers?
			return cachepics[1] -- return the first one
		end
		numcachepics += 1
		pic = newcachepic()
		cachepics[numcachepics] = pic
		pic.name = string.sub(path, 1, MAX_QPATH - 1)
		-- link into list
		pic.chain = cachepichash[hashkey]
		cachepichash[hashkey] = pic
	end

	-- reload:
	-- TODO why does this crash?
	-- (if(pic->allow_free_tex && pic->tex) R_PurgeTexture(pic->tex): GPU memory)

	-- check whether it is an dynamic texture (if so, we can directly use its texture handler)
	pic.flags = cachepicflags
	settex(pic, CL_GetDynTexture(path))
	-- if so, set the width/height, too
	if pic.tex then
		pic.allow_free_tex = false
		pic.width = R_TextureWidth(pic.tex)
		pic.height = R_TextureHeight(pic.tex)
		-- we're done now (early-out)
		return pic
	end

	pic.allow_free_tex = true

	pic.hasalpha = true -- assume alpha unless we know it has none
	pic.texflags = texflags
	pic.autoload = band(cachepicflags, CACHEPICFLAG_NOTPERSISTENT) ~= 0
	pic.lastusedframe = draw_frame

	-- load a high quality image from disk if possible
	-- (r_texture_dds_load: the DDS cache is not ported, see the header)
	if not loaded and cvint("r_texture_dds_load") ~= 0 then
		notPorted("gl_draw.c Draw_CachePic_Flags DDS load (r_texture_dds_load)")
	end
	if not loaded then
		pixels = loadimagepixelsbgra(pic.name, false)
		if not pixels and string.sub(pic.name, 1, 4) == "gfx/" then
			pixels = loadimagepixelsbgra(string.sub(pic.name, 5), false)
		end
	end
	if not loaded and pixels then
		local img = pixels :: Texture
		loaded = true
		pic.hasalpha = false
		if band(pic.texflags, TEXF_ALPHA) ~= 0 then
			-- (the scan for a pixel with alpha < 255: the decoder's hasalpha)
			if img.hasalpha then
				pic.hasalpha = true
			end
		end

		pic.width = image_width
		pic.height = image_height
		if not pic.autoload then
			settex(
				pic,
				R_LoadTexture2D(img, band(pic.texflags, if pic.hasalpha then 0xFFFFFFFF else bit32.bnot(TEXF_ALPHA)))
			)
			-- (r_texture_dds_save: not ported)
		end
	end
	if not loaded then
		pic.autoload = false
		-- never compress the fallback images
		pic.texflags = band(pic.texflags, bit32.bnot(TEXF_COMPRESS))
	end

	-- now read the low quality version (wad or lmp file), and take the pic
	-- size from that even if we don't upload the texture, this way the pics
	-- show up the right size in the menu even if they were replaced with
	-- higher or lower resolution versions
	lmpname = string.sub(pic.name .. ".lmp", 1, MAX_QPATH - 1)
	lmpdata = nil
	if string.sub(pic.name, 1, 4) == "gfx/" then
		lmpdata = FS_LoadFile(lmpname, false)
	end
	if lmpdata then
		local lmp = lmpdata :: string
		if cvint("developer_loading") ~= 0 then
			Con_Printf('loading lump "%s"\n', pic.name)
		end

		if #lmp >= 9 then
			pic.width = at(lmp, 1) + at(lmp, 2) * 256 + at(lmp, 3) * 65536 + at(lmp, 4) * 16777216
			pic.height = at(lmp, 5) + at(lmp, 6) * 256 + at(lmp, 7) * 65536 + at(lmp, 8) * 16777216
			-- if no high quality replacement image was found, upload the original low quality texture
			if not loaded then
				loaded = true
				settex(pic, {
					kind = "lmp",
					name = lmpname,
					width = pic.width,
					height = pic.height,
					pixels = string.sub(lmp, 9),
					texflags = pic.texflags,
				})
			end
		end
	else
		local lump = W_GetLumpName(string.sub(pic.name, 5))
		if lump then
			if cvint("developer_loading") ~= 0 then
				Con_Printf('loading gfx.wad lump "%s"\n', string.sub(pic.name, 5))
			end
			if pic.name == "gfx/conchars" then
				-- conchars is a raw image and with color 0 as transparent instead of 255
				pic.width = 128
				pic.height = 128
				-- if no high quality replacement image was found, upload the original low quality texture
				if not loaded then
					loaded = true
					settex(pic, { kind = "lmp", name = pic.name, width = 128, height = 128, pixels = lump })
				end
			else
				pic.width = at(lump, 1) + at(lump, 2) * 256 + at(lump, 3) * 65536 + at(lump, 4) * 16777216
				pic.height = at(lump, 5) + at(lump, 6) * 256 + at(lump, 7) * 65536 + at(lump, 8) * 16777216
				-- if no high quality replacement image was found, upload the original low quality texture
				if not loaded then
					loaded = true
					settex(pic, {
						kind = "lmp",
						name = pic.name,
						width = pic.width,
						height = pic.height,
						pixels = string.sub(lump, 9),
					})
				end
			end
		end
	end

	if not loaded then
		-- if it's not found on disk, generate an image
		settex(pic, draw_generatepic(pic.name, band(cachepicflags, CACHEPICFLAG_QUIET) ~= 0))
		pic.width = R_TextureWidth(pic.tex)
		pic.height = R_TextureHeight(pic.tex)
		pic.allow_free_tex = pic.tex ~= r_texture_notexture
	end

	return pic
end
gl_draw.Draw_CachePic_Flags = Draw_CachePic_Flags

-- port: gl_draw.c Draw_CachePic L512-515 @xonotic-v0.8.6
function gl_draw.Draw_CachePic(path: string): any
	return Draw_CachePic_Flags(path, 0) -- default to persistent!
end

-- gl_textures.c loadtextureimage: the texture of loadimagepixelsbgra's image (nil if none)
local function loadtextureimage(filename: string, texflags: number): Texture?
	local img = loadimagepixelsbgra(filename, false)
	if not img then
		return nil
	end
	return R_LoadTexture2D(img, texflags)
end

-- port: gl_draw.c Draw_GetPicTexture L517-549 @xonotic-v0.8.6
local function Draw_GetPicTexture(pic: any): Texture?
	if pic.autoload and not pic.tex then
		if pic.tex == nil and cvint("r_texture_dds_load") ~= 0 then
			notPorted("gl_draw.c Draw_GetPicTexture DDS load (r_texture_dds_load)")
		end
		if pic.tex == nil then
			settex(pic, loadtextureimage(pic.name, pic.texflags))
		end
		if pic.tex == nil and string.sub(pic.name, 1, 4) == "gfx/" then
			settex(pic, loadtextureimage(string.sub(pic.name, 5), pic.texflags))
		end
		if pic.tex == nil then
			settex(pic, draw_generatepic(pic.name, true))
		end
	end
	pic.lastusedframe = draw_frame
	return pic.tex
end
gl_draw.Draw_GetPicTexture = Draw_GetPicTexture

local nextpurgetime = 0 -- static double nextpurgetime
local host_mod: any = nil
-- port: gl_draw.c Draw_Frame L551-568 @xonotic-v0.8.6
function gl_draw.Draw_Frame()
	if not host_mod then
		host_mod = require("./host") :: any
	end
	local realtime = host_mod.realtime or 0
	if nextpurgetime > realtime then
		return
	end
	nextpurgetime = realtime + 0.05
	for i = 1, numcachepics do
		local pic = cachepics[i]
		if pic.autoload and pic.tex and pic.lastusedframe < draw_frame then
			settex(pic, nil) -- R_FreeTexture
		end
	end
	draw_frame += 1
end

-- port: gl_draw.c Draw_NewPic L570-612 @xonotic-v0.8.6
function gl_draw.Draw_NewPic(picname: string, width: number, height: number, alpha: boolean, pixels_bgra: any): any
	local hashkey = hashof(picname)
	local pic = cachepichash[hashkey]
	while pic do
		if picname == pic.name then
			break
		end
		pic = pic.chain
	end

	if pic then
		if pic.flags == CACHEPICFLAG_NEWPIC and pic.tex and pic.width == width and pic.height == height then
			-- R_UpdateTexture
			pic.tex.pixels = pixels_bgra
			return pic
		end
	else
		if numcachepics == MAX_CACHED_PICS then
			Con_Printf("Draw_NewPic: numcachepics == MAX_CACHED_PICS\n")
			-- FIXME: support NULL in callers?
			return cachepics[1] -- return the first one
		end
		numcachepics += 1
		pic = newcachepic()
		cachepics[numcachepics] = pic
		pic.name = string.sub(picname, 1, MAX_QPATH - 1)
		-- link into list
		pic.chain = cachepichash[hashkey]
		cachepichash[hashkey] = pic
	end

	pic.flags = CACHEPICFLAG_NEWPIC -- disable texflags checks in Draw_CachePic
	pic.width = width
	pic.height = height
	-- (if (pic->allow_free_tex && pic->tex) R_FreeTexture(pic->tex))
	settex(pic, {
		kind = "newpic",
		name = picname,
		width = width,
		height = height,
		hasalpha = alpha,
		pixels = pixels_bgra,
		texflags = if alpha then TEXF_ALPHA else 0,
	})
	return pic
end

-- port: gl_draw.c Draw_FreePic L614-633 @xonotic-v0.8.6
function gl_draw.Draw_FreePic(picname: string)
	-- this doesn't really free the pic, but does free it's texture
	local pic = cachepichash[hashof(picname)]
	while pic do
		if picname == pic.name and pic.tex then
			settex(pic, nil) -- R_FreeTexture
			pic.width = 0
			pic.height = 0
			return
		end
		pic = pic.chain
	end
end

--=============================================================================
-- ft2.c (the metric path; FreeType itself is the stand-in below)

-- FreeType's fixed-point helpers (fttrigon / ftcalc.c): FT_MulFix, FT_DivFix, FT_MulDiv, FT_PIX_*
local function FT_MulFix(a: number, b: number): number
	local s = 1
	if a < 0 then
		a = -a
		s = -s
	end
	if b < 0 then
		b = -b
		s = -s
	end
	local c = (a * b + 0x8000) // 65536
	return if s < 0 then -c else c
end
local function FT_DivFix(a: number, b: number): number
	local s = 1
	if a < 0 then
		a = -a
		s = -s
	end
	if b < 0 then
		b = -b
		s = -s
	end
	local q = if b > 0 then (a * 65536 + b // 2) // b else 0x7FFFFFFF
	return if s < 0 then -q else q
end
local function FT_MulDiv(a: number, b: number, c: number): number
	local s = 1
	if a < 0 then
		a = -a
		s = -s
	end
	if b < 0 then
		b = -b
		s = -s
	end
	if c < 0 then
		c = -c
		s = -s
	end
	local d = if c > 0 then (a * b + c // 2) // c else 0x7FFFFFFF
	return if s < 0 then -d else d
end
local function FT_PIX_FLOOR(x: number): number
	return x - x % 64
end
local function FT_PIX_ROUND(x: number): number
	return FT_PIX_FLOOR(x + 32)
end
local function FT_PIX_CEIL(x: number): number
	return FT_PIX_FLOOR(x + 63)
end

-- FT_LOAD_* (freetype.h)
local FT_LOAD_NO_HINTING, FT_LOAD_RENDER, FT_LOAD_FORCE_AUTOHINT = 0x2, 0x4, 0x20
local FT_LOAD_MONOCHROME, FT_LOAD_NO_AUTOHINT = 0x1000, 0x8000
local FT_LOAD_TARGET_NORMAL, FT_LOAD_TARGET_LIGHT, FT_LOAD_TARGET_MONO = 0, 0x10000, 0x20000

-- a font file as FreeType's memory face reads it: the generated table data decoded once (see the header)
local decoded: { [any]: any } = setmetatable({}, { __mode = "k" }) :: any
local function decodeface(data: any): any
	local d = decoded[data]
	if d then
		return d
	end
	local adv = table.create(data.numGlyphs, 0)
	local a = data.advances
	local n = 0
	for k = 1, #a, 2 do
		for _ = 1, a[k + 1] do
			n += 1
			adv[n] = a[k]
		end
	end
	local kern: { [number]: number }? = nil
	if data.kern then
		local kt: { [number]: number } = {}
		local kv = data.kern
		for k = 1, #kv, 2 do
			kt[kv[k]] = kv[k + 1]
		end
		kern = kt
	end
	local bbox: { [number]: { number } }? = nil
	if data.bbox then
		local bt: { [number]: { number } } = {}
		local bv = data.bbox
		for k = 1, #bv, 5 do
			bt[bv[k]] = { bv[k + 1], bv[k + 2], bv[k + 3], bv[k + 4] }
		end
		bbox = bt
	end
	d = {
		name = data.name,
		upem = data.upem,
		ascender = data.ascender,
		descender = data.descender,
		height = data.height,
		numGlyphs = data.numGlyphs,
		cmap = data.cmap,
		adv = adv, -- adv[gid + 1]
		kern = kern,
		bbox = bbox,
	}
	decoded[data] = d
	return d
end

-- FT_New_Memory_Face (status, face): the generated data holds face 0 only
local function qFT_New_Memory_Face(data: any, faceindex: number): (number, any)
	if faceindex ~= 0 then
		return 6, nil -- FT_Err_Invalid_Argument
	end
	return 0,
		{
			file = data,
			face_flags_kerning = data.kern ~= nil, -- FT_FACE_FLAG_KERNING: a 'kern' table
			x_scale = 0,
			y_scale = 0,
			x_ppem = 0,
			y_ppem = 0,
			size = { metrics = { ascender = 0, descender = 0, height = 0 } },
			glyph = { advance_x = 0, bitmap_left = 0, bitmap_top = 0, width = 0, rows = 0, horiBearingX = 0 },
		}
end

-- FT_Set_Char_Size (FT_Request_Size, nominal; scalable sfnt: ft_recompute_scaled_metrics with GRID_FIT_METRICS)
local function qFT_Set_Char_Size(face: any, char_width: number, char_height: number, hres: number, vres: number): number
	if char_width == 0 then
		char_width = char_height
	elseif char_height == 0 then
		char_height = char_width
	end
	if hres == 0 then
		hres = vres
	elseif vres == 0 then
		vres = hres
	end
	if char_width < 64 then
		char_width = 64
	end
	if char_height < 64 then
		char_height = 64
	end
	local scaled_w = (char_width * hres + 36) // 72
	local scaled_h = (char_height * vres + 36) // 72
	local f = face.file
	face.x_scale = FT_DivFix(scaled_w, f.upem)
	face.y_scale = FT_DivFix(scaled_h, f.upem)
	face.x_ppem = (scaled_w + 32) // 64
	face.y_ppem = (scaled_h + 32) // 64
	local m = face.size.metrics
	m.ascender = FT_PIX_CEIL(FT_MulFix(f.ascender, face.y_scale))
	m.descender = FT_PIX_FLOOR(FT_MulFix(f.descender, face.y_scale))
	m.height = FT_PIX_ROUND(FT_MulFix(f.height, face.y_scale))
	return 0
end

-- FT_Get_Char_Index (the selected Unicode charmap; 0 = missing glyph)
local function qFT_Get_Char_Index(face: any, ch: number): number
	if not face then
		return 0 -- (FT_Get_Char_Index(NULL, ...): an image font's main face)
	end
	local runs = face.file.cmap
	local lo, hi = 0, #runs // 3 - 1
	while lo <= hi do
		local mid = (lo + hi) // 2
		local first, last = runs[mid * 3 + 1], runs[mid * 3 + 2]
		if ch < first then
			hi = mid - 1
		elseif ch > last then
			lo = mid + 1
		else
			return runs[mid * 3 + 3] + (ch - first)
		end
	end
	return 0
end

-- FT_Load_Glyph's metrics: advance.x in 26.6 (scaled advance width, pixel-rounded unless FT_LOAD_NO_HINTING), the
-- bitmap box of FT_LOAD_RENDER from the outline's control box (FT_PIX_FLOOR / FT_PIX_CEIL of the scaled bbox; a face
-- without bbox data gets the advance x ascender..descender cell). Hinter changes to outlines / advances are not
-- reproduced (see tests/unit/gl_draw.test.luau).
local function qFT_Load_Glyph(face: any, glyphIndex: number, load_flags: number): number
	if not face then
		return 35 -- FT_Err_Invalid_Face_Handle
	end
	local f = face.file
	if glyphIndex < 0 or glyphIndex >= f.numGlyphs then
		return 6 -- FT_Err_Invalid_Argument
	end
	local g = face.glyph
	local adv = FT_MulFix(f.adv[glyphIndex + 1], face.x_scale)
	if band(load_flags, FT_LOAD_NO_HINTING) == 0 then
		adv = FT_PIX_ROUND(adv)
	end
	g.advance_x = adv
	local bb = f.bbox and f.bbox[glyphIndex]
	if bb then
		local x0 = FT_PIX_FLOOR(FT_MulFix(bb[1], face.x_scale))
		local y0 = FT_PIX_FLOOR(FT_MulFix(bb[2], face.y_scale))
		local x1 = FT_PIX_CEIL(FT_MulFix(bb[3], face.x_scale))
		local y1 = FT_PIX_CEIL(FT_MulFix(bb[4], face.y_scale))
		g.bitmap_left = x0 // 64
		g.bitmap_top = y1 // 64
		g.width = (x1 - x0) // 64
		g.rows = (y1 - y0) // 64
		g.horiBearingX = FT_MulFix(bb[1], face.x_scale)
	elseif f.bbox then
		-- (a glyph without outline: empty bitmap)
		g.bitmap_left, g.bitmap_top, g.width, g.rows, g.horiBearingX = 0, 0, 0, 0, 0
	else
		local m = face.size.metrics
		g.bitmap_left = 0
		g.bitmap_top = m.ascender // 64
		g.width = FT_PIX_ROUND(adv) // 64
		g.rows = (m.ascender - m.descender) // 64
		g.horiBearingX = 0
	end
	return 0
end

-- FT_Get_Kerning (FT_KERNING_DEFAULT): tt_face_get_kerning's pair value, scaled, damped below 25 ppem, rounded
local function qFT_Get_Kerning(face: any, left: number, right: number): (number, number, number)
	local f = face.file
	local v = if f.kern then (f.kern[left * 65536 + right] or 0) else 0
	local x = FT_MulFix(v, face.x_scale)
	local y = FT_MulFix(0, face.y_scale)
	-- we scale down kerning values for small ppem values so that they don't become too big
	if face.x_ppem < 25 then
		x = FT_MulDiv(x, face.x_ppem, 25)
	end
	if face.y_ppem < 25 then
		y = FT_MulDiv(y, face.y_ppem, 25)
	end
	x = FT_PIX_ROUND(x)
	y = FT_PIX_ROUND(y)
	return 0, x, y
end

-- data: ft2.c img_fontmap L11-28 @xonotic-v0.8.6 (1 for 0..127: drawn from the image font)
local function img_fontmap(ch: number): number
	return if ch < 128 then 1 else 0
end

-- ft2_oldstyle_map ((ft2_font_map_t*)-1)
local ft2_oldstyle_map = { oldstyle = true } :: any

-- static font_postprocess_t pp (the padding part; the tables are pixel work)
local pp = {
	buf = false,
	blur = 0,
	outline = 0,
	shadowx = 0,
	shadowy = 0,
	shadowz = 0,
	padding_t = 0,
	padding_b = 0,
	padding_l = 0,
	padding_r = 0,
	blurpadding_lt = 0,
	blurpadding_rb = 0,
	outlinepadding_t = 0,
	outlinepadding_b = 0,
	outlinepadding_l = 0,
	outlinepadding_r = 0,
	bufwidth = 0,
	bufheight = 0,
	bufpitch = 0,
}

-- static fontfilecache_t fontfiles[MAX_FONTFILES] (buf = the decoded face data)
local fontfiles: { any } = {}
for i = 1, MAX_FONTFILES do
	fontfiles[i] = { buf = nil, refcount = 0, path = "" }
end

local font_ft2lib = false -- FT_Library font_ft2lib

-- port: ft2.c fontfilecache_LoadFile L249-280 @xonotic-v0.8.6 (FS_LoadFile = backend.FontFace)
local function fontfilecache_LoadFile(path: string, _quiet: boolean): any
	for i = 1, MAX_FONTFILES do
		if fontfiles[i].refcount > 0 then
			if path == fontfiles[i].path then
				fontfiles[i].refcount += 1
				return fontfiles[i].buf
			end
		end
	end

	local backend = B()
	local raw = backend and backend.FontFace and backend.FontFace(path)
	local buf = if raw then decodeface(raw) else nil
	if buf then
		for i = 1, MAX_FONTFILES do
			if fontfiles[i].refcount <= 0 then
				fontfiles[i].path = string.sub(path, 1, MAX_QPATH - 1)
				fontfiles[i].buf = buf
				fontfiles[i].refcount = 1
				return buf
			end
		end
	end

	return buf
end

-- port: ft2.c fontfilecache_Free L281-299 @xonotic-v0.8.6
local function fontfilecache_Free(buf: any)
	for i = 1, MAX_FONTFILES do
		if fontfiles[i].refcount > 0 then
			if fontfiles[i].buf == buf then
				fontfiles[i].refcount -= 1
				if fontfiles[i].refcount <= 0 then
					fontfiles[i].buf = nil
				end
				return
			end
		end
	end
	-- if we get here, it used regular allocation
end

-- port: ft2.c fontfilecache_FreeAll L300-310 @xonotic-v0.8.6
local function fontfilecache_FreeAll()
	for i = 1, MAX_FONTFILES do
		fontfiles[i].buf = nil
		fontfiles[i].refcount = 0
	end
end

--[[
====================
Font_CloseLibrary

Unload the FreeType2 DLL
====================
]]
-- port: ft2.c Font_CloseLibrary L319-333 @xonotic-v0.8.6
function gl_draw.Font_CloseLibrary()
	fontfilecache_FreeAll()
	font_ft2lib = false
	pp.buf = false
end

--[[
====================
Font_OpenLibrary

Try to load the FreeType2 DLL
====================
]]
-- port: ft2.c Font_OpenLibrary L342-374 @xonotic-v0.8.6 (the "DLL" is a backend with FontFace)
local function Font_OpenLibrary(): boolean
	if cvint("r_font_disable_freetype") ~= 0 then
		return false
	end
	local backend = B()
	if not (backend and backend.FontFace) then
		return false
	end
	return true
end
gl_draw.Font_OpenLibrary = Font_OpenLibrary

-- port: ft2.c font_start L384-403 @xonotic-v0.8.6
local function font_start()
	if not Font_OpenLibrary() then
		return
	end
	font_ft2lib = true
end

local Font_UnloadFont: (any) -> ()
local dp_fonts = prvm_cmds.dp_fonts

-- port: ft2.c font_shutdown L405-417 @xonotic-v0.8.6
local function font_shutdown()
	for i = 0, dp_fonts.maxsize - 1 do
		if dp_fonts.f[i].ft2 then
			Font_UnloadFont(dp_fonts.f[i].ft2)
			dp_fonts.f[i].ft2 = nil
		end
	end
	gl_draw.Font_CloseLibrary()
end

-- port: ft2.c font_newmap L419-421 @xonotic-v0.8.6
local function font_newmap() end

-- port: ft2.c Font_Init L423-436 @xonotic-v0.8.6
function gl_draw.Font_Init()
	RegisterVariable("r_font_nonpoweroftwo")
	RegisterVariable("r_font_disable_freetype")
	RegisterVariable("r_font_use_alpha_textures")
	RegisterVariable("r_font_size_snapping")
	RegisterVariable("r_font_kerning")
	RegisterVariable("r_font_diskcache")
	RegisterVariable("r_font_compress")
	RegisterVariable("developer_font")

	-- let's open it at startup already
	Font_OpenLibrary()
end

local function newft2font(): any
	return {
		name = "",
		image_font = false,
		has_kerning = false,
		face = nil,
		data = nil,
		next = nil,
		font_maps = {} :: { [number]: any }, -- [0..MAX_FONT_SIZES-1]
		settings = nil,
		currentw = 0,
		currenth = 0,
		attachments = nil,
		attachmentcount = 0,
	}
end

-- port: ft2.c Font_Alloc L446-455 @xonotic-v0.8.6
local function Font_Alloc(): any
	if not font_ft2lib then
		return nil
	end
	return newft2font()
end

-- port: ft2.c Font_Attach L457-473 @xonotic-v0.8.6
local function Font_Attach(font: any, attachment: any): boolean
	font.attachmentcount += 1
	font.attachments = font.attachments or {}
	font.attachments[font.attachmentcount] = attachment
	return true
end

-- port: ft2.c Font_VirtualToRealSize L475-491 @xonotic-v0.8.6
local function Font_VirtualToRealSize(sz: number): number
	local vh
	local si
	local sn
	if sz < 0 then
		return sz
	end
	--vw = ((vid.width > 0) ? vid.width : vid_width.value);
	vh = if gl_draw.vid.height > 0 then gl_draw.vid.height else toint(cvvalue("vid_height"))
	-- now try to scale to our actual size:
	sn = R(R(sz * vh) / cvvalue("vid_conheight"))
	si = toint(sn)
	if R(sn - si) >= 0.5 then
		si += 1
	end
	return si
end
gl_draw.Font_VirtualToRealSize = Font_VirtualToRealSize

-- port: ft2.c Font_SnapTo L493-496 @xonotic-v0.8.6
local function Font_SnapTo(val: number, snapwidth: number): number
	return R(math.floor(R(R(val / snapwidth) + 0.5)) * snapwidth)
end
gl_draw.Font_SnapTo = Font_SnapTo

local Font_LoadFile: (string, number, any, any) -> boolean
local Font_LoadSize: (any, number, boolean) -> boolean
local Font_SearchSize: (any, any, number) -> number
local Font_LoadMap: (any, any, number) -> (boolean, any)

-- port: ft2.c Font_LoadFont L500-605 @xonotic-v0.8.6
local function Font_LoadFont(name: string, dpfnt: any): boolean
	local count, i
	local ft2, fbfont, fb

	ft2 = Font_Alloc()
	if not ft2 then
		dpfnt.ft2 = nil
		return false
	end

	-- check if a fallback font has been specified, if it has been, and the
	-- font fails to load, use the image font as main font
	i = 0
	while i < MAX_FONT_FALLBACKS do
		if dpfnt.fallbacks[i] ~= "" then
			break
		end
		i += 1
	end

	if not Font_LoadFile(name, dpfnt.req_face, dpfnt.settings, ft2) then
		if i >= MAX_FONT_FALLBACKS then
			dpfnt.ft2 = nil
			return false
		end
		ft2.name = string.sub(name, 1, MAX_QPATH - 1)
		ft2.image_font = true
		ft2.has_kerning = false
	else
		ft2.image_font = false
	end

	-- attempt to load fallback fonts:
	fbfont = ft2
	for k = 0, MAX_FONT_FALLBACKS - 1 do
		if dpfnt.fallbacks[k] == "" then
			break
		end
		fb = Font_Alloc()
		if not fb then
			Con_Printf("Failed to allocate font for fallback %i of font %s\n", k, name)
			break
		end

		if not Font_LoadFile(dpfnt.fallbacks[k], dpfnt.fallback_faces[k], dpfnt.settings, fb) then
			if
				not fs.FS_FileExists(dpfnt.fallbacks[k] .. ".tga")
				and not fs.FS_FileExists(dpfnt.fallbacks[k] .. ".png")
				and not fs.FS_FileExists(dpfnt.fallbacks[k] .. ".jpg")
				and not fs.FS_FileExists(dpfnt.fallbacks[k] .. ".pcx")
			then
				Con_Printf("Failed to load font %s for fallback %i of font %s\n", dpfnt.fallbacks[k], k, name)
			end
			continue
		end
		count = 0
		local s = 0
		while s < MAX_FONT_SIZES and dpfnt.req_sizes[s] >= 0 do
			if Font_LoadSize(fb, Font_VirtualToRealSize(dpfnt.req_sizes[s]), true) then
				count += 1
			end
			s += 1
		end
		if count == 0 then
			Con_Printf("Failed to allocate font for fallback %i of font %s\n", k, name)
			Font_UnloadFont(fb)
			break
		end
		-- at least one size of the fallback font loaded successfully
		-- link it:
		fbfont.next = fb
		fbfont = fb
	end

	if fbfont == ft2 and ft2.image_font then
		-- no fallbacks were loaded successfully:
		dpfnt.ft2 = nil
		return false
	end

	count = 0
	local s = 0
	while s < MAX_FONT_SIZES and dpfnt.req_sizes[s] >= 0 do
		if Font_LoadSize(ft2, Font_VirtualToRealSize(dpfnt.req_sizes[s]), false) then
			count += 1
		end
		s += 1
	end
	if count == 0 then
		-- loading failed for every requested size
		Font_UnloadFont(ft2)
		dpfnt.ft2 = nil
		return false
	end

	--Con_Printf("%i sizes loaded\n", count);
	dpfnt.ft2 = ft2
	return true
end
gl_draw.Font_LoadFont = Font_LoadFont

-- port: ft2.c Font_LoadFile L607-710 @xonotic-v0.8.6
function Font_LoadFile(name: string, _face: number, settings: any, font: any): boolean
	local namelen
	local filename
	local status
	local data

	-- memset(font, 0, sizeof(*font))
	for k, v in newft2font() do
		font[k] = v
	end

	if not Font_OpenLibrary() then
		if cvint("r_font_disable_freetype") == 0 then
			Con_Printf("WARNING: can't open load font %s\nYou need the FreeType2 DLL to load font files\n", name)
		end
		return false
	end

	font.settings = settings

	namelen = #name
	if namelen + 5 > MAX_QPATH then
		Con_Printf("WARNING: too long font name. Cannot load this.\n")
		return false
	end

	-- try load direct file
	filename = name
	data = fontfilecache_LoadFile(filename, false)
	-- try load .ttf
	if not data then
		filename = name .. ".ttf"
		data = fontfilecache_LoadFile(filename, false)
	end
	-- try load .otf
	if not data then
		filename = name .. ".otf"
		data = fontfilecache_LoadFile(filename, false)
	end
	-- try load .pfb/afm
	if not data then
		filename = name .. ".pfb"
		data = fontfilecache_LoadFile(filename, false)

		if data then
			filename = name .. ".afm"
			local afm = fontfilecache_LoadFile(filename, false)
			if afm then
				Font_Attach(font, { data = afm })
			end
		end
	end
	if not data then
		-- FS_LoadFile being not-quiet should print an error :)
		return false
	end
	Con_DPrintf("Loading font %s face %i...\n", filename, _face)

	status, font.face = qFT_New_Memory_Face(data, _face)
	if status ~= 0 and _face ~= 0 then
		Con_Printf("Failed to load face %i of %s. Falling back to face 0\n", _face, name)
		_face = 0
		status, font.face = qFT_New_Memory_Face(data, _face)
	end
	font.data = data
	if status ~= 0 then
		Con_Printf("ERROR: can't create face for %s\nError %i\n", name, status)
		Font_UnloadFont(font)
		return false
	end

	-- add the attachments
	-- (FT_Attach_Stream of the .afm: metrics of Type 1 fonts; no Xonotic font is Type 1)

	font.name = string.sub(name, 1, MAX_QPATH - 1)
	font.image_font = false
	font.has_kerning = font.face.face_flags_kerning
	return true
end

-- port: ft2.c Font_Postprocess_Update L712-764 @xonotic-v0.8.6
-- (the padding; the gauss table / circle matrix / buffers are pixel work: tools/fonts/make_atlas.py)
local function Font_Postprocess_Update(fnt: any, _bpp: number, w: number, h: number)
	local function bound(mn: number, num: number, mx: number): number
		return if num >= mn then (if num < mx then num else mx) else mn
	end
	pp.blur = fnt.settings.blur
	pp.outline = fnt.settings.outline
	pp.shadowx = fnt.settings.shadowx
	pp.shadowy = fnt.settings.shadowy
	pp.shadowz = fnt.settings.shadowz
	pp.outlinepadding_l = bound(0, math.ceil(R(pp.outline - pp.shadowx)), POSTPROCESS_MAXRADIUS)
	pp.outlinepadding_r = bound(0, math.ceil(R(pp.outline + pp.shadowx)), POSTPROCESS_MAXRADIUS)
	pp.outlinepadding_t = bound(0, math.ceil(R(pp.outline - pp.shadowy)), POSTPROCESS_MAXRADIUS)
	pp.outlinepadding_b = bound(0, math.ceil(R(pp.outline + pp.shadowy)), POSTPROCESS_MAXRADIUS)
	pp.blurpadding_lt = bound(0, math.ceil(R(pp.blur - pp.shadowz)), POSTPROCESS_MAXRADIUS)
	pp.blurpadding_rb = bound(0, math.ceil(R(pp.blur + pp.shadowz)), POSTPROCESS_MAXRADIUS)
	pp.padding_l = pp.blurpadding_lt + pp.outlinepadding_l
	pp.padding_r = pp.blurpadding_rb + pp.outlinepadding_r
	pp.padding_t = pp.blurpadding_lt + pp.outlinepadding_t
	pp.padding_b = pp.blurpadding_rb + pp.outlinepadding_b
	pp.bufwidth = w + pp.padding_l + pp.padding_r
	pp.bufheight = h + pp.padding_t + pp.padding_b
	pp.bufpitch = pp.bufwidth
	pp.buf = true
end

-- port: ft2.c Font_Postprocess L766-886 @xonotic-v0.8.6 (returns pad_l, pad_r, pad_t, pad_b; imagedata is never
-- present here: the outline / blur pixel pass is tools/fonts/make_atlas.py's)
local function Font_Postprocess(
	fnt: any,
	imagedata: any,
	pitch: number,
	bpp: number,
	w: number,
	h: number,
	pad_l: number,
	pad_r: number,
	pad_t: number,
	pad_b: number
): (number, number, number, number)
	-- calculate gauss table
	Font_Postprocess_Update(fnt, bpp, w, h)

	if imagedata or pitch ~= 0 then
		-- perform operation, not exceeding the passed padding values,
		-- but possibly reducing them
		pad_l = if pad_l < pp.padding_l then pad_l else pp.padding_l
		pad_r = if pad_r < pp.padding_r then pad_r else pp.padding_r
		pad_t = if pad_t < pp.padding_t then pad_t else pp.padding_t
		pad_b = if pad_b < pp.padding_b then pad_b else pp.padding_b
	else
		-- just calculate parameters
		pad_l = pp.padding_l
		pad_r = pp.padding_r
		pad_t = pp.padding_t
		pad_b = pp.padding_b
	end
	return pad_l, pad_r, pad_t, pad_b
end

-- port: ft2.c Font_LoadSize L890-975 @xonotic-v0.8.6
function Font_LoadSize(font: any, size: number, check_only: boolean): boolean
	local map_index
	local fmap, temp
	local gpad_l, gpad_r, gpad_t, gpad_b

	if not (size > R(0.001) and size < 1000) then
		size = 0
	end

	if size == 0 then
		size = 16
	end
	if size < 2 then -- bogus sizes are not allowed - and they screw up our allocations
		return false
	end

	map_index = 0
	while map_index < MAX_FONT_SIZES do
		if not font.font_maps[map_index] then
			break
		end
		-- if a similar size has already been loaded, ignore this one
		--abs(font->font_maps[map_index]->size - size) < 4
		if font.font_maps[map_index].size == size then
			return true
		end
		map_index += 1
	end

	if map_index >= MAX_FONT_SIZES then
		return false
	end

	if check_only then
		local fontface
		if font.image_font then
			fontface = font.next.face
		else
			fontface = font.face
		end
		return Font_SearchSize(font, fontface, size) > 0
	end

	gpad_l, gpad_r, gpad_t, gpad_b =
		Font_Postprocess(font, nil, 0, 4, toint(R(size * 2)), toint(R(size * 2)), 0, 0, 0, 0)

	temp = {
		size = size,
		glyphSize = toint(
			R(R(size * 2) + (if gpad_l + gpad_r > gpad_t + gpad_b then gpad_l + gpad_r else gpad_t + gpad_b))
		),
		sfx = (1.0 / 64.0) / size,
		sfy = (1.0 / 64.0) / size,
		intSize = -1, -- negative value: LoadMap must search now :)
		next = nil,
		start = 0,
	}
	-- (r_font_nonpoweroftwo with vid.support.arb_texture_non_power_of_two: no CeilPowerOf2)
	if cvint("r_font_nonpoweroftwo") == 0 then
		local p = 1
		while p < temp.glyphSize do
			p *= 2
		end
		temp.glyphSize = p
	end
	local ok
	ok, fmap = Font_LoadMap(font, temp, 0)
	if not ok then
		Con_Printf("ERROR: can't load the first character map for %s\nThis is fatal\n", font.name)
		Font_UnloadFont(font)
		return false
	end
	font.font_maps[map_index] = temp.next

	fmap.sfx = temp.sfx
	fmap.sfy = temp.sfy

	-- load the default kerning vector:
	if font.has_kerning then
		local kerning: { [number]: { number } } = {}
		local gi = table.create(256, 0)
		for c = 0, 255 do
			gi[c + 1] = qFT_Get_Char_Index(font.face, c)
		end
		local snap = R(1 / fmap.size)
		for l = 0, 255 do
			for r = 0, 255 do
				local ul, ur = gi[l + 1], gi[r + 1]
				local status, kx, ky = qFT_Get_Kerning(font.face, ul, ur)
				if status == 0 and (kx ~= 0 or ky ~= 0) then
					kerning[l * 256 + r] = {
						Font_SnapTo(R((kx / 64.0) / fmap.size), snap),
						Font_SnapTo(R((ky / 64.0) / fmap.size), snap),
					}
				end
				-- (error or a zero vector: [l][r] = 0, 0)
			end
		end
		fmap.kerning = kerning
	end
	return true
end

-- port: ft2.c Font_IndexForSize L977-1028 @xonotic-v0.8.6 (outw / outh: the values behind the pointers, nil =
-- NULL; returns match, outw, outh)
local function Font_IndexForSize(font: any, _fsize: number, outw: number?, outh: number?): (number, number?, number?)
	local match = -1
	local value = 1000000
	local nval
	local matchsize = -10000
	local fsize_x, fsize_y
	local maps = font.font_maps
	local vw, vh = vidwidth(), vidheight()
	local cw, ch = cvvalue("vid_conwidth"), cvvalue("vid_conheight")

	fsize_y = R(R(_fsize * vh) / ch)
	fsize_x = fsize_y
	if outw and outw ~= 0 then
		fsize_x = R(R(outw * vw) / cw)
	end
	if outh and outh ~= 0 then
		fsize_y = R(R(outh * vh) / ch)
	end

	if fsize_x < 0 then
		if fsize_y < 0 then
			fsize_x = 16
			fsize_y = 16
		else
			fsize_x = fsize_y
		end
	else
		if fsize_y < 0 then
			fsize_y = fsize_x
		end
	end

	for m = 0, MAX_FONT_SIZES - 1 do
		if not maps[m] then
			continue
		end
		-- "round up" to the bigger size if two equally-valued matches exist
		nval = R(0.5 * (math.abs(R(maps[m].size - fsize_x)) + math.abs(R(maps[m].size - fsize_y))))
		if match == -1 or nval < value or (nval == value and matchsize < maps[m].size) then
			value = nval
			match = m
			matchsize = toint(maps[m].size)
			if value == 0 then -- there is no better match
				break
			end
		end
	end
	if value <= cvvalue("r_font_size_snapping") then
		-- do NOT keep the aspect for perfect rendering
		if outh then
			outh = R(R(maps[match].size * ch) / vh)
		end
		if outw then
			outw = R(R(maps[match].size * cw) / vw)
		end
	end
	return match, outw, outh
end
gl_draw.Font_IndexForSize = Font_IndexForSize

-- port: ft2.c Font_MapForIndex L1030-1035 @xonotic-v0.8.6
local function Font_MapForIndex(font: any, index: number): any
	if index < 0 or index >= MAX_FONT_SIZES then
		return nil
	end
	return font.font_maps[index]
end
gl_draw.Font_MapForIndex = Font_MapForIndex

-- port: ft2.c Font_SetSize L1037-1061 @xonotic-v0.8.6
local function Font_SetSize(font: any, w: number, h: number): boolean
	if
		font.currenth == h
		and ((w == 0 and (font.currentw == 0 or font.currentw == font.currenth)) or font.currentw == w) -- same size has been requested
	then
		return true
	end
	-- sorry, but freetype doesn't seem to care about other sizes
	w = toint(w)
	h = toint(h)
	if font.image_font then
		if qFT_Set_Char_Size(font.next.face, toint(R(w * 64)), toint(R(h * 64)), 72, 72) ~= 0 then
			return false
		end
	else
		if qFT_Set_Char_Size(font.face, toint(R(w * 64)), toint(R(h * 64)), 72, 72) ~= 0 then
			return false
		end
	end
	font.currentw = w
	font.currenth = h
	return true
end

-- port: ft2.c Font_GetKerningForMap L1063-1119 @xonotic-v0.8.6 (returns ok, outx, outy)
local function Font_GetKerningForMap(
	font: any,
	map_index: number,
	_w: number,
	_h: number,
	left: number,
	right: number
): (boolean, number, number)
	local fmap
	if not font.has_kerning or cvint("r_font_kerning") == 0 then
		return false, 0, 0
	end
	if map_index < 0 or map_index >= MAX_FONT_SIZES then
		return false, 0, 0
	end
	fmap = font.font_maps[map_index]
	if not fmap then
		return false, 0, 0
	end
	if left < 256 and right < 256 then
		-- quick-kerning, be aware of the size: scale it
		local k = fmap.kerning and fmap.kerning[left * 256 + right]
		if k then
			return true, k[1], k[2]
		end
		return true, 0, 0
	else
		local ul, ur
		-- (#if 0 block not compiled)
		if not Font_SetSize(font, fmap.intSize, fmap.intSize) then
			-- this deserves an error message
			Con_Printf("Failed to get kerning for %s\n", font.name)
			return false, 0, 0
		end
		ul = qFT_Get_Char_Index(font.face, left)
		ur = qFT_Get_Char_Index(font.face, right)
		local status, kx, ky = qFT_Get_Kerning(font.face, ul, ur)
		-- (the C tests the FT_Error as true: kerning is only taken when FT_Get_Kerning FAILS, quirk kept)
		if status ~= 0 then
			local snap = R(1 / fmap.size)
			return true, Font_SnapTo(R(kx * fmap.sfx), snap), Font_SnapTo(R(ky * fmap.sfy), snap)
		end
		return false, 0, 0
	end
end
gl_draw.Font_GetKerningForMap = Font_GetKerningForMap

-- port: ft2.c Font_GetKerningForSize L1121-1124 @xonotic-v0.8.6
function gl_draw.Font_GetKerningForSize(
	font: any,
	w: number,
	h: number,
	left: number,
	right: number
): (boolean, number, number)
	return Font_GetKerningForMap(font, (Font_IndexForSize(font, h, nil, nil)), w, h, left, right)
end

-- port: ft2.c UnloadMapRec L1126-1136 @xonotic-v0.8.6
local function UnloadMapRec(map: any)
	if map.pic then
		--Draw_FreePic(map->pic); // FIXME: refcounting needed...
		map.pic = nil
	end
	if map.next then
		UnloadMapRec(map.next)
	end
end

-- port: ft2.c Font_UnloadFont L1138-1180 @xonotic-v0.8.6
function Font_UnloadFont(font: any)
	-- unload fallbacks
	if font.next then
		Font_UnloadFont(font.next)
	end

	if font.attachments and font.attachmentcount ~= 0 then
		for i = 1, font.attachmentcount do
			if font.attachments[i].data then
				fontfilecache_Free(font.attachments[i].data)
			end
		end
		font.attachmentcount = 0
		font.attachments = nil
	end
	for i = 0, MAX_FONT_SIZES - 1 do
		if font.font_maps[i] then
			UnloadMapRec(font.font_maps[i])
			font.font_maps[i] = nil
		end
	end
	if font.face then
		font.face = nil
	end
	if font.data then
		fontfilecache_Free(font.data)
		font.data = nil
	end
end
gl_draw.Font_UnloadFont = Font_UnloadFont

-- port: ft2.c Font_SearchSize L1182-1201 @xonotic-v0.8.6
function Font_SearchSize(font: any, fontface: any, size: number): number
	local intSize = size
	while true do
		if not Font_SetSize(font, intSize, intSize) then
			Con_Printf("ERROR: can't set size for font %s: %f ((%f))\n", font.name, size, intSize)
			return -1
		end
		if fontface.size.metrics.height // 64 <= size then
			return intSize
		end
		if intSize < 2 then
			Con_Printf("ERROR: no appropriate size found for font %s: %f\n", font.name, size)
			return -1
		end
		intSize = R(intSize - 1)
	end
end

-- port: ft2.c Font_LoadMap L1203-1674 @xonotic-v0.8.6 (returns ok, outmap; the glyph bitmaps are not rendered: the
-- map texture is a "fontmap" record named map_identifier, see the header)
function Font_LoadMap(font: any, mapstart: any, _ch: number): (boolean, any)
	local map_identifier
	local mapidx = _ch // FONT_CHARS_PER_MAP
	local ch, mapch
	local status
	local load_flags
	local gpad_l, gpad_r, gpad_t, gpad_b

	local gR, gC -- glyph position: row and column

	local map, nxt
	local usefont

	local fontface

	local bytesPerPixel = 4 -- change the conversion loop too if you change this!

	if cvint("r_font_use_alpha_textures") ~= 0 then
		bytesPerPixel = 1
	end

	if font.image_font then
		fontface = font.next.face
	else
		fontface = font.face
	end

	local antialias, hinting = font.settings.antialias, font.settings.hinting
	if antialias == 0 then
		if hinting == 0 then
			load_flags = bor(FT_LOAD_NO_HINTING, FT_LOAD_NO_AUTOHINT, FT_LOAD_TARGET_MONO, FT_LOAD_MONOCHROME)
		elseif hinting == 1 or hinting == 2 then
			load_flags = bor(FT_LOAD_FORCE_AUTOHINT, FT_LOAD_TARGET_MONO, FT_LOAD_MONOCHROME)
		else
			load_flags = bor(FT_LOAD_TARGET_MONO, FT_LOAD_MONOCHROME)
		end
	else
		if hinting == 0 then
			load_flags = bor(FT_LOAD_NO_HINTING, FT_LOAD_NO_AUTOHINT, FT_LOAD_TARGET_NORMAL)
		elseif hinting == 1 then
			load_flags = bor(FT_LOAD_FORCE_AUTOHINT, FT_LOAD_TARGET_LIGHT)
		elseif hinting == 2 then
			load_flags = bor(FT_LOAD_FORCE_AUTOHINT, FT_LOAD_TARGET_NORMAL)
		else
			load_flags = FT_LOAD_TARGET_NORMAL
		end
	end

	--status = qFT_Set_Pixel_Sizes((FT_Face)font->face, /*size*/0, mapstart->size);
	if font.image_font and mapstart.intSize < 0 then
		mapstart.intSize = mapstart.size
	end
	if mapstart.intSize < 0 then
		-- (the old search loop is commented out in C)
		mapstart.intSize = Font_SearchSize(font, fontface, mapstart.size)
		if mapstart.intSize <= 0 then
			return false, nil
		end
		Con_DPrintf("Using size: %f for requested size %f\n", mapstart.intSize, mapstart.size)
	end

	if not font.image_font and not Font_SetSize(font, mapstart.intSize, mapstart.intSize) then
		Con_Printf("ERROR: can't set sizes for font %s: %f\n", font.name, mapstart.size)
		return false, nil
	end

	map = {}

	-- create a totally unique name for this map, then we will use it to make a unique cachepic_t to avoid redundant textures
	map_identifier = libc.snprintf(
		MAX_QPATH,
		"%s_cache_%g_%d_%g_%g_%g_%g_%g_%u",
		font.name,
		mapstart.intSize,
		load_flags,
		font.settings.blur,
		font.settings.outline,
		font.settings.shadowx,
		font.settings.shadowy,
		font.settings.shadowz,
		mapidx
	)

	-- create a cachepic_t from the data now, or reuse an existing one
	map.pic = Draw_CachePic_Flags(map_identifier, CACHEPICFLAG_QUIET)
	if cvint("developer_font") ~= 0 then
		if map.pic.tex == r_texture_notexture then
			Con_Printf(
				"Generating font map %s (size: %.1f MB)\n",
				map_identifier,
				mapstart.glyphSize * (256 * 4 / 1048576.0) * mapstart.glyphSize
			)
		else
			Con_Printf(
				"Using cached font map %s (size: %.1f MB)\n",
				map_identifier,
				mapstart.glyphSize * (256 * 4 / 1048576.0) * mapstart.glyphSize
			)
		end
	end

	gpad_l, gpad_r, gpad_t, gpad_b = Font_Postprocess(
		font,
		nil,
		0,
		bytesPerPixel,
		toint(R(mapstart.size * 2)),
		toint(R(mapstart.size * 2)),
		0,
		0,
		0,
		0
	)

	-- copy over the information
	map.size = mapstart.size
	map.intSize = mapstart.intSize
	map.glyphSize = mapstart.glyphSize
	map.sfx = mapstart.sfx
	map.sfy = mapstart.sfy
	map.kerning = nil
	map.font = font
	map.glyphs = {} :: { [number]: any }

	local pitch = map.glyphSize * FONT_CHARS_PER_LINE * bytesPerPixel
	-- (map->pic->tex == r_texture_notexture: the texture data would be generated here; the glyph images are
	-- imagedata, see the header)
	local data = map.pic.tex == r_texture_notexture

	map.width_of = table.create(256, 0) :: { [number]: number }
	for c = 0, 255 do
		map.width_of[c] = 0
	end

	-- insert the map
	map.start = mapidx * FONT_CHARS_PER_MAP
	nxt = mapstart
	while nxt.next and nxt.next.start < map.start do
		nxt = nxt.next
	end
	map.next = nxt.next
	nxt.next = map

	gR = 0
	gC = -1
	ch = map.start
	while ch < map.start + FONT_CHARS_PER_MAP do
		local glyphIndex
		local w, h
		local face
		local pad_l, pad_r, pad_t, pad_b

		mapch = ch - map.start
		local mapglyph = {
			image = false,
			txmin = 0,
			txmax = 0,
			tymin = 0,
			tymax = 0,
			vxmin = 0,
			vxmax = 0,
			vymin = 0,
			vymax = 0,
			advance_x = 0,
			advance_y = 0,
			-- port: what the backend needs to draw it (see the header)
			ch = ch,
			gid = 0,
			face = "",
			size = map.size,
			intSize = map.intSize,
			glyphSize = map.glyphSize,
			map_identifier = map_identifier,
			outline = font.settings.outline,
			blur = font.settings.blur,
		}
		map.glyphs[mapch] = mapglyph

		if cvint("developer_font") ~= 0 then
			console.Con_DPrint("glyphinfo: ------------- GLYPH INFO -----------------\n")
		end

		gC += 1
		if gC >= FONT_CHARS_PER_LINE then
			gC -= FONT_CHARS_PER_LINE
			gR += 1
		end

		--status = qFT_Load_Char(face, ch, FT_LOAD_RENDER);
		-- we need the glyphIndex
		face = font.face
		usefont = nil
		if font.image_font and mapch == ch and img_fontmap(mapch) ~= 0 then
			map.glyphs[mapch].image = true
			ch += 1
			continue
		end
		glyphIndex = qFT_Get_Char_Index(face, ch)
		if glyphIndex == 0 then
			-- by convention, 0 is the "missing-glyph"-glyph
			-- try to load from a fallback font
			usefont = font.next
			while usefont ~= nil do
				if Font_SetSize(usefont, mapstart.intSize, mapstart.intSize) then
					-- try that glyph
					face = usefont.face
					glyphIndex = qFT_Get_Char_Index(face, ch)
					if glyphIndex ~= 0 then
						status = qFT_Load_Glyph(face, glyphIndex, bor(FT_LOAD_RENDER, load_flags))
						if status == 0 then
							break
						end
					end
				end
				usefont = usefont.next
			end
			if not usefont then
				--Con_Printf("failed to load fallback glyph for char %lx from font %s\n", (unsigned long)ch, font->name);
				-- now we let it use the "missing-glyph"-glyph
				face = font.face
				glyphIndex = 0
			end
		end

		if not usefont then
			usefont = font
			face = font.face
			status = qFT_Load_Glyph(face, glyphIndex, bor(FT_LOAD_RENDER, load_flags))
			if status ~= 0 then
				--Con_Printf("failed to load glyph %lu for %s\n", glyphIndex, font->name);
				Con_DPrintf("failed to load glyph for char %x from font %s\n", ch, font.name)
				ch += 1
				continue
			end
		end

		local glyph = (face :: any).glyph

		w = glyph.width
		h = glyph.rows

		if w > (map.glyphSize - gpad_l - gpad_r) or h > (map.glyphSize - gpad_t - gpad_b) then
			Con_Printf("WARNING: Glyph %u is too big in font %s, size %g: %i x %i\n", ch, font.name, map.size, w, h)
			if w > map.glyphSize then
				w = map.glyphSize - gpad_l - gpad_r
			end
			if h > map.glyphSize then
				h = map.glyphSize
			end
		end

		-- (the bitmap copy and Font_Postprocess(font, imagedata, ...) when generating, else Font_Postprocess(font,
		-- NULL, pitch, ...): both bound the pads by pp's, which are the gpad values)
		pad_l, pad_r, pad_t, pad_b = Font_Postprocess(
			font,
			if data then true else nil,
			pitch,
			bytesPerPixel,
			w,
			h,
			gpad_l,
			gpad_r,
			gpad_t,
			gpad_b
		)

		-- now fill map->glyphs[ch - map->start]
		do
			-- old way
			-- double advance = (double)glyph->metrics.horiAdvance * map->sfx;

			local bearingX = (glyph.horiBearingX / 64.0) / map.size
			local advance = (glyph.advance_x / 64.0) / map.size
			local gs = map.glyphSize

			mapglyph.txmin = R((gC * gs + (gpad_l - pad_l)) / (gs * FONT_CHARS_PER_LINE))
			mapglyph.txmax = R(mapglyph.txmin + (glyph.width + pad_l + pad_r) / (gs * FONT_CHARS_PER_LINE))
			mapglyph.tymin = R((gR * gs + (gpad_r - pad_r)) / (gs * FONT_CHAR_LINES))
			mapglyph.tymax = R(mapglyph.tymin + (glyph.rows + pad_t + pad_b) / (gs * FONT_CHAR_LINES))
			mapglyph.vxmin = R((glyph.bitmap_left - pad_l) / map.size)
			mapglyph.vxmax = R(mapglyph.vxmin + R((glyph.width + pad_l + pad_r) / map.size)) -- don't ask
			mapglyph.vymin = R((-glyph.bitmap_top - pad_t) / map.size)
			mapglyph.vymax = R(mapglyph.vymin + R((glyph.rows + pad_t + pad_b) / map.size))
			mapglyph.advance_x = Font_SnapTo(R(advance), R(1 / map.size))
			mapglyph.advance_y = 0
			mapglyph.gid = glyphIndex
			mapglyph.face = usefont.data and usefont.data.name or ""

			if cvint("developer_font") ~= 0 then
				Con_DPrintf("glyphinfo:   Glyph: %u   at (%i, %i)\n", ch, gC, gR)
				Con_DPrintf("glyphinfo:   %f, %f, %d\n", bearingX, map.sfx, glyph.horiBearingX)
				Con_DPrintf("glyphinfo:   Advance: %f, %f\n", mapglyph.advance_x, mapglyph.advance_y)
			end
		end
		map.glyphs[mapch].image = false
		ch += 1
	end

	if map.pic.tex == r_texture_notexture then
		local w = map.glyphSize * FONT_CHARS_PER_LINE
		local h = map.glyphSize * FONT_CHAR_LINES
		-- abuse the Draw_CachePic system to keep track of this texture
		settex(map.pic, { kind = "fontmap", name = map_identifier, width = w, height = h, hasalpha = true })
		if cvint("r_font_diskcache") >= 1 then
			notPorted("ft2.c Font_LoadMap r_font_diskcache")
		end
	end

	if map.pic.tex == r_texture_notexture then
		-- if the first try isn't successful, keep it with a broken texture
		-- otherwise we retry to load it every single frame where ft2 rendering is used
		-- this would be bad...
		-- only `data' must be freed
		Con_Printf("ERROR: Failed to generate texture for font %s size %f map %u\n", font.name, mapstart.size, mapidx)
		return false, nil
	end
	return true, map
end

-- port: ft2.c Font_LoadMapForIndex L1676-1684 @xonotic-v0.8.6 (returns ok, outmap)
local function Font_LoadMapForIndex(font: any, map_index: number, _ch: number): (boolean, any)
	if map_index < 0 or map_index >= MAX_FONT_SIZES then
		return false, nil
	end
	-- the first map must have been loaded already
	if not font.font_maps[map_index] then
		return false, nil
	end
	return Font_LoadMap(font, font.font_maps[map_index], _ch)
end

-- port: ft2.c FontMap_FindForChar L1686-1693 @xonotic-v0.8.6
local function FontMap_FindForChar(start: any, ch: number): any
	while start and start.start + FONT_CHARS_PER_MAP <= ch do
		start = start.next
	end
	if start and start.start > ch then
		return nil
	end
	return start
end

--=============================================================================
-- gl_draw.c: fonts

local function newfont(): any
	local f = {
		tex = nil :: Texture?,
		width_of = {} :: { [number]: number },
		maxwidth = 0,
		texpath = "",
		title = "",
		req_face = 0,
		req_sizes = {} :: { [number]: number },
		fallbacks = {} :: { [number]: string },
		fallback_faces = {} :: { [number]: number },
		ft2 = nil,
		settings = {
			scale = 0,
			voffset = 0,
			antialias = 0,
			hinting = 0,
			outline = 0,
			blur = 0,
			shadowx = 0,
			shadowy = 0,
			shadowz = 0,
		},
	}
	for c = 0, 255 do
		f.width_of[c] = 0
	end
	for i = 0, MAX_FONT_SIZES - 1 do
		f.req_sizes[i] = 0
	end
	for i = 0, MAX_FONT_FALLBACKS - 1 do
		f.fallbacks[i] = ""
		f.fallback_faces[i] = 0
	end
	return f
end

-- port: gl_draw.c LoadFont L637-784 @xonotic-v0.8.6
local function LoadFont(override: boolean, name: string, fnt: any, scale: number, voffset: number)
	local i, ch
	local maxwidth
	local widthfile
	local widthbuf

	if override or fnt.texpath == "" then
		fnt.texpath = string.sub(name, 1, MAX_QPATH - 1)
		-- load the cvars when the font is FIRST loader
		fnt.settings.scale = scale
		fnt.settings.voffset = voffset
		fnt.settings.antialias = cvint("r_font_antialias")
		fnt.settings.hinting = cvint("r_font_hinting")
		fnt.settings.outline = cvvalue("r_font_postprocess_outline")
		fnt.settings.blur = cvvalue("r_font_postprocess_blur")
		fnt.settings.shadowx = cvvalue("r_font_postprocess_shadow_x")
		fnt.settings.shadowy = cvvalue("r_font_postprocess_shadow_y")
		fnt.settings.shadowz = cvvalue("r_font_postprocess_shadow_z")
	end
	-- fix bad scale
	if fnt.settings.scale <= 0 then
		fnt.settings.scale = 1
	end

	if not drawtexturepool then
		return -- before gl_draw_start, so will be loaded later
	end

	if fnt.ft2 then
		-- clear freetype font
		Font_UnloadFont(fnt.ft2)
		fnt.ft2 = nil
	end

	if fnt.req_face ~= -1 then
		if not Font_LoadFont(fnt.texpath, fnt) then
			Con_DPrintf("Failed to load font-file for '%s', it will not support as many characters.\n", fnt.texpath)
		end
	end

	local nearest = if cvint("r_nearest_conchars") ~= 0 then CACHEPICFLAG_NEAREST else 0
	fnt.tex = Draw_CachePic_Flags(fnt.texpath, bor(CACHEPICFLAG_QUIET, CACHEPICFLAG_NOCOMPRESSION, nearest)).tex
	if fnt.tex == r_texture_notexture then
		i = 0
		while i < MAX_FONT_FALLBACKS do
			if fnt.fallbacks[i] == "" then
				break
			end
			fnt.tex =
				Draw_CachePic_Flags(fnt.fallbacks[i], bor(CACHEPICFLAG_QUIET, CACHEPICFLAG_NOCOMPRESSION, nearest)).tex
			if fnt.tex ~= r_texture_notexture then
				break
			end
			i += 1
		end
		if fnt.tex == r_texture_notexture then
			fnt.tex = Draw_CachePic_Flags("gfx/conchars", bor(CACHEPICFLAG_NOCOMPRESSION, nearest)).tex
			widthfile = "gfx/conchars.width"
		else
			widthfile = string.sub(fnt.fallbacks[i] .. ".width", 1, MAX_QPATH - 1)
		end
	else
		widthfile = string.sub(fnt.texpath .. ".width", 1, MAX_QPATH - 1)
	end

	-- unspecified width == 1 (base width)
	for c = 0, 255 do
		fnt.width_of[c] = 1
	end

	-- FIXME load "name.width", if it fails, fill all with 1
	widthbuf = FS_LoadFile(widthfile, true)
	if widthbuf then
		local extraspacing = 0
		local p: number? = 1

		ch = 0
		while ch < 256 do
			local ok
			ok, p = common.COM_ParseToken_Simple(widthbuf, p, false, false, true)
			if not ok then
				return
			end

			local tok = common.com_token
			local c0 = string.sub(tok, 1, 1)
			if string.find("0123456789+-.", c0, 1, true) and c0 ~= "" then
				fnt.width_of[ch] = R(libc.atof(tok) + extraspacing)
				ch += 1
			else
				if tok == "extraspacing" then
					ok, p = common.COM_ParseToken_Simple(widthbuf, p, false, false, true)
					if not ok then
						return
					end
					extraspacing = R(libc.atof(common.com_token))
				elseif tok == "scale" then
					ok, p = common.COM_ParseToken_Simple(widthbuf, p, false, false, true)
					if not ok then
						return
					end
					fnt.settings.scale = R(libc.atof(common.com_token))
				else
					Con_Printf("Warning: skipped unknown font property %s\n", tok)
					ok, p = common.COM_ParseToken_Simple(widthbuf, p, false, false, true)
					if not ok then
						return
					end
				end
			end
		end
	end

	if fnt.ft2 then
		for k = 0, MAX_FONT_SIZES - 1 do
			local map = Font_MapForIndex(fnt.ft2, k)
			if not map then
				break
			end
			local snap = R(1 / map.size)
			for c = 0, 255 do
				map.width_of[c] = Font_SnapTo(fnt.width_of[c], snap)
			end
		end
	end

	maxwidth = fnt.width_of[0]
	for k = 1, 255 do
		maxwidth = if maxwidth > fnt.width_of[k] then maxwidth else fnt.width_of[k]
	end
	fnt.maxwidth = maxwidth

	-- fix up maxwidth for overlap
	fnt.maxwidth = R(fnt.maxwidth * fnt.settings.scale)

	-- (if(fnt == FONT_CONSOLE) con_linewidth = -1: console.c's rewrap, not ported)
end
gl_draw.LoadFont = LoadFont

-- port: gl_draw.c FindFont L787-822 @xonotic-v0.8.6 (returns the font and its index)
local function FindFont(title: string, allocate_new: boolean): (any, number?)
	local oldsize

	-- find font
	for i = 0, dp_fonts.maxsize - 1 do
		if dp_fonts.f[i].title == title then
			return dp_fonts.f[i], i
		end
	end
	-- if not found - try allocate
	if allocate_new then
		-- find any font with empty title
		for i = 0, dp_fonts.maxsize - 1 do
			if dp_fonts.f[i].title == "" then
				dp_fonts.f[i].title = string.sub(title, 1, MAX_QPATH - 1)
				return dp_fonts.f[i], i
			end
		end
		-- if no any 'free' fonts - expand buffer
		oldsize = dp_fonts.maxsize
		dp_fonts.maxsize = dp_fonts.maxsize + FONTS_EXPAND
		if cvint("developer_font") ~= 0 then
			Con_Printf("FindFont: enlarging fonts buffer (%i -> %i)\n", oldsize, dp_fonts.maxsize)
		end
		for i = oldsize, dp_fonts.maxsize - 1 do
			dp_fonts.f[i] = newfont()
		end
		-- relink ft2 structures
		-- (the settings are referenced, not copied: nothing to relink)
		-- register a font in first expanded slot
		dp_fonts.f[oldsize].title = string.sub(title, 1, MAX_QPATH - 1)
		return dp_fonts.f[oldsize], oldsize
	end
	return nil, nil
end
gl_draw.FindFont = FindFont

-- port: gl_draw.c snap_to_pixel_x L824-835 @xonotic-v0.8.6
local function snap_to_pixel_x(x: number, roundUpAt: number): number
	local vw, cw = vidwidth(), cvvalue("vid_conwidth")
	local pixelpos = R(R(x * vw) / cw)
	local snap = toint(pixelpos)
	if R(pixelpos - snap) >= roundUpAt then
		snap += 1
	end
	return R(R(snap * cw) / vw)
end

-- port: gl_draw.c snap_to_pixel_y L837-848 @xonotic-v0.8.6
local function snap_to_pixel_y(y: number, roundUpAt: number): number
	local vh, ch = vidheight(), cvvalue("vid_conheight")
	local pixelpos = R(R(y * vh) / ch)
	local snap = toint(pixelpos)
	if R(pixelpos - snap) > roundUpAt then
		snap += 1
	end
	return R(R(snap * ch) / vh)
end

-- port: gl_draw.c LoadFont_f L850-995 @xonotic-v0.8.6
local function LoadFont_f()
	local f
	local sizes
	local filelist, c, cm
	local sz, scale, voffset
	local mainfont
	local Argc, Argv = cmd.Cmd_Argc, cmd.Cmd_Argv

	if Argc() < 2 then
		Con_Printf("Available font commands:\n")
		for i = 0, dp_fonts.maxsize - 1 do
			if dp_fonts.f[i].title ~= "" then
				Con_Printf("  loadfont %s gfx/tgafile[...] [custom switches] [sizes...]\n", dp_fonts.f[i].title)
			end
		end
		Con_Printf(
			"A font can simply be gfx/tgafile, or alternatively you\n"
				.. "can specify multiple fonts and faces\n"
				.. "Like this: gfx/vera-sans:2,gfx/fallback:1\n"
				.. "to load face 2 of the font gfx/vera-sans and use face 1\n"
				.. "of gfx/fallback as fallback font.\n"
				.. "You can also specify a list of font sizes to load, like this:\n"
				.. "loadfont console gfx/conchars,gfx/fallback 8 12 16 24 32\n"
				.. "In many cases, 8 12 16 24 32 should be a good choice.\n"
				.. "custom switches:\n"
				.. " scale x : scale all characters by this amount when rendering (doesnt change line height)\n"
				.. " voffset x : offset all chars vertical when rendering, this is multiplied to character height\n"
		)
		return
	end
	f = FindFont(Argv(1), true)
	if f == nil then
		Con_Printf("font function not found\n")
		return
	end

	if Argc() < 3 then
		filelist = "gfx/conchars"
	else
		filelist = Argv(2)
	end

	for k = 0, MAX_FONT_FALLBACKS - 1 do
		f.fallbacks[k] = ""
		f.fallback_faces[k] = 0
	end

	-- first font is handled "normally"
	c = string.find(filelist, ":", 1, true)
	cm = string.find(filelist, ",", 1, true)
	if c and (not cm or c < cm) then
		f.req_face = libc.atoi(string.sub(filelist, c + 1))
	else
		f.req_face = 0
		c = cm
	end

	if not c or (c - 1) > MAX_QPATH then
		mainfont = string.sub(filelist, 1, MAX_QPATH - 1)
	else
		mainfont = string.sub(filelist, 1, c - 1)
	end

	for i = 0, MAX_FONT_FALLBACKS - 1 do
		c = string.find(filelist, ",", 1, true)
		if not c then
			break
		end
		filelist = string.sub(filelist, c + 1)
		if filelist == "" then
			break
		end
		c = string.find(filelist, ":", 1, true)
		cm = string.find(filelist, ",", 1, true)
		if c and (not cm or c < cm) then
			f.fallback_faces[i] = libc.atoi(string.sub(filelist, c + 1))
		else
			f.fallback_faces[i] = 0 -- f->req_face; could make it stick to the default-font's face index
			c = cm
		end
		if not c or (c - 1) > MAX_QPATH then
			f.fallbacks[i] = string.sub(filelist, 1, MAX_QPATH - 1)
		else
			f.fallbacks[i] = string.sub(filelist, 1, c - 1)
		end
	end

	-- for now: by default load only one size: the default size
	f.req_sizes[0] = 0
	for i = 1, MAX_FONT_SIZES - 1 do
		f.req_sizes[i] = -1
	end

	scale = 1
	voffset = 0
	if Argc() >= 4 then
		sizes = 0
		local i = 3
		while i < Argc() do
			-- special switches
			if Argv(i) == "scale" then
				i += 1
				if i < Argc() then
					scale = R(libc.atof(Argv(i)))
				end
				i += 1
				continue
			end
			if Argv(i) == "voffset" then
				i += 1
				if i < Argc() then
					voffset = R(libc.atof(Argv(i)))
				end
				i += 1
				continue
			end

			if sizes == -1 then
				i += 1
				continue -- no slot for other sizes
			end

			-- parse one of sizes
			sz = R(libc.atof(Argv(i)))
			if sz > R(0.001) and sz < 1000 then -- do not use crap sizes
				-- search for duplicated sizes
				local j = 0
				while j < sizes do
					if f.req_sizes[j] == sz then
						break
					end
					j += 1
				end
				if j ~= sizes then
					i += 1
					continue -- sz already in req_sizes, don't add it again
				end

				if sizes == MAX_FONT_SIZES then
					Con_Printf(
						"Warning: specified more than %i different font sizes, exceding ones are ignored\n",
						MAX_FONT_SIZES
					)
					sizes = -1
					i += 1
					continue
				end
				f.req_sizes[sizes] = sz
				sizes += 1
			end
			i += 1
		end
	end

	LoadFont(true, mainfont, f, scale, voffset)
end
gl_draw.LoadFont_f = LoadFont_f

--[[
===============
Draw_Init
===============
]]
-- port: gl_draw.c gl_draw_start L1002-1020 @xonotic-v0.8.6
function gl_draw.gl_draw_start()
	drawtexturepool = true -- R_AllocTexturePool

	numcachepics = 0
	table.clear(cachepics)
	table.clear(cachepichash)

	font_start()

	-- load default font textures
	for i = 0, dp_fonts.maxsize - 1 do
		if dp_fonts.f[i].title ~= "" then
			LoadFont(false, "gfx/font_" .. dp_fonts.f[i].title, dp_fonts.f[i], 1, 0)
		end
	end

	-- draw the loading screen so people have something to see in the newly opened window
	-- (SCR_UpdateLoadingScreen(true, true): cl_screen.c)
end

-- port: gl_draw.c gl_draw_shutdown L1022-1030 @xonotic-v0.8.6
function gl_draw.gl_draw_shutdown()
	font_shutdown()

	drawtexturepool = false -- R_FreeTexturePool

	numcachepics = 0
	table.clear(cachepics)
	table.clear(cachepichash)
end

-- port: gl_draw.c gl_draw_newmap L1032-1035 @xonotic-v0.8.6
function gl_draw.gl_draw_newmap()
	font_newmap()
end

-- port: gl_draw.c GL_Draw_Init L1037-1076 @xonotic-v0.8.6
function gl_draw.GL_Draw_Init()
	RegisterVariable("r_font_postprocess_blur")
	RegisterVariable("r_font_postprocess_outline")
	RegisterVariable("r_font_postprocess_shadow_x")
	RegisterVariable("r_font_postprocess_shadow_y")
	RegisterVariable("r_font_postprocess_shadow_z")
	RegisterVariable("r_font_hinting")
	RegisterVariable("r_font_antialias")
	RegisterVariable("r_textshadow")
	RegisterVariable("r_textbrightness")
	RegisterVariable("r_textcontrast")
	RegisterVariable("r_nearest_2d")
	RegisterVariable("r_nearest_conchars")

	-- allocate fonts storage
	dp_fonts.maxsize = MAX_FONTS
	table.clear(dp_fonts.f)
	for i = 0, dp_fonts.maxsize - 1 do
		dp_fonts.f[i] = newfont()
	end

	-- assign starting font names
	dp_fonts.f[0].title = "default"
	dp_fonts.f[0].texpath = "gfx/conchars"
	dp_fonts.f[1].title = "console"
	dp_fonts.f[2].title = "sbar"
	dp_fonts.f[3].title = "notify"
	dp_fonts.f[4].title = "chat"
	dp_fonts.f[5].title = "centerprint"
	dp_fonts.f[6].title = "infobar"
	dp_fonts.f[7].title = "menu"
	local j = 0
	for i = 0, dp_fonts.maxsize - 8 - 1 do
		if dp_fonts.f[8 + i].title == "" then
			dp_fonts.f[8 + i].title = "user" .. j
			j += 1
		end
	end

	cmd.Cmd_AddCommand(
		"loadfont",
		LoadFont_f,
		"loadfont function tganame loads a font; example: loadfont console gfx/veramono; loadfont without arguments lists the available functions"
	)
	-- (R_RegisterModule("GL_Draw", gl_draw_start, gl_draw_shutdown, gl_draw_newmap): install() starts it)
end

--=============================================================================
-- gl_draw.c: DrawQ

-- port: gl_draw.c _DrawQ_Setup L1078-1085 @xonotic-v0.8.6 -- see R_ResetViewRendering2D
local function _DrawQ_Setup()
	local r_refdef = gl_draw.r_refdef
	if r_refdef.draw2dstage == 1 then
		return
	end
	r_refdef.draw2dstage = 1

	-- R_ResetViewRendering2D_Common(0, NULL, NULL, vid_conwidth.integer, vid_conheight.integer) (gl_rmain.c)
	local backend = B()
	if backend and backend.Setup2D then
		backend.Setup2D(cvint("vid_conwidth"), cvint("vid_conheight"))
	end
end

local function draw2d_off(): boolean
	return cvint("r_draw2d") == 0 and not gl_draw.r_draw2d_force
end

local DrawQ_ProcessDrawFlag: (number, boolean) -> ()

-- port: gl_draw.c _DrawQ_SetupAndProcessDrawFlag L1088-1094 @xonotic-v0.8.6
local function _DrawQ_SetupAndProcessDrawFlag(flags: number, pic: any, alpha: number)
	_DrawQ_Setup()
	if draw2d_off() then
		return
	end
	DrawQ_ProcessDrawFlag(flags, alpha < 1 or (pic ~= nil and pic.hasalpha))
end

-- port: gl_draw.c DrawQ_ProcessDrawFlag L1095-1127 @xonotic-v0.8.6 (the GL state is gl_draw.blend)
function DrawQ_ProcessDrawFlag(flags: number, alpha: boolean)
	local b = gl_draw.blend
	if flags == DRAWFLAG_ADDITIVE then
		b.depthmask = false
		b.src, b.dst = if alpha then "GL_SRC_ALPHA" else "GL_ONE", "GL_ONE"
	elseif flags == DRAWFLAG_MODULATE then
		b.depthmask = false
		b.src, b.dst = "GL_DST_COLOR", "GL_ZERO"
	elseif flags == DRAWFLAG_2XMODULATE then
		b.depthmask = false
		b.src, b.dst = "GL_DST_COLOR", "GL_SRC_COLOR"
	elseif flags == DRAWFLAG_SCREEN then
		b.depthmask = false
		b.src, b.dst = "GL_ONE_MINUS_DST_COLOR", "GL_ONE"
	elseif alpha then
		b.depthmask = false
		b.src, b.dst = "GL_SRC_ALPHA", "GL_ONE_MINUS_SRC_ALPHA"
	else
		b.depthmask = true
		b.src, b.dst = "GL_ONE", "GL_ZERO"
	end
end
gl_draw.DrawQ_ProcessDrawFlag = DrawQ_ProcessDrawFlag

local function emitpic(
	tex: Texture?,
	x: number,
	y: number,
	w: number,
	h: number,
	s1: number,
	t1: number,
	s2: number,
	t2: number,
	s3: number,
	t3: number,
	s4: number,
	t4: number,
	r1: number,
	g1: number,
	b1: number,
	a1: number,
	r2: number,
	g2: number,
	b2: number,
	a2: number,
	r3: number,
	g3: number,
	b3: number,
	a3: number,
	r4: number,
	g4: number,
	b4: number,
	a4: number,
	flags: number
)
	local backend = B()
	if backend and backend.EmitPic then
		backend.EmitPic(
			tex,
			x,
			y,
			w,
			h,
			s1,
			t1,
			s2,
			t2,
			s3,
			t3,
			s4,
			t4,
			r1,
			g1,
			b1,
			a1,
			r2,
			g2,
			b2,
			a2,
			r3,
			g3,
			b3,
			a3,
			r4,
			g4,
			b4,
			a4,
			flags
		)
	end
end

-- port: gl_draw.c DrawQ_Pic L1129-1178 @xonotic-v0.8.6
function gl_draw.DrawQ_Pic(
	x: number,
	y: number,
	pic: any,
	width: number,
	height: number,
	red: number,
	green: number,
	blue: number,
	alpha: number,
	flags: number
)
	_DrawQ_SetupAndProcessDrawFlag(flags, pic, alpha)
	if draw2d_off() then
		return
	end

	local tex = nil
	if pic then
		if width == 0 then
			width = pic.width
		end
		if height == 0 then
			height = pic.height
		end
		tex = Draw_GetPicTexture(pic)
		-- (#if 0 texel correction not compiled)
	end

	-- floats[0..11]: x, y, x + width, y + height; texcoords 0..1
	gl_draw.stats.pics += 1
	local x2, y2 = R(x + width), R(y + height)
	emitpic(
		tex,
		x,
		y,
		R(x2 - x),
		R(y2 - y),
		0,
		0,
		1,
		0,
		0,
		1,
		1,
		1,
		red,
		green,
		blue,
		alpha,
		red,
		green,
		blue,
		alpha,
		red,
		green,
		blue,
		alpha,
		red,
		green,
		blue,
		alpha,
		flags
	)
end

local DEG2RAD_K = R(R(math.pi) / 180) -- (float) M_PI / 180.0f
-- port: gl_draw.c DrawQ_RotPic L1180-1235 @xonotic-v0.8.6
function gl_draw.DrawQ_RotPic(
	x: number,
	y: number,
	pic: any,
	width: number,
	height: number,
	org_x: number,
	org_y: number,
	angle: number,
	red: number,
	green: number,
	blue: number,
	alpha: number,
	flags: number
)
	local af = R(R(-angle) * DEG2RAD_K) -- forward
	local ar = R(R(-angle + 90) * DEG2RAD_K) -- right
	local sinaf = R(libm.sin(af))
	local cosaf = R(libm.cos(af))
	local sinar = R(libm.sin(ar))
	local cosar = R(libm.cos(ar))

	_DrawQ_SetupAndProcessDrawFlag(flags, pic, alpha)
	if draw2d_off() then
		return
	end

	local tex = nil
	if pic then
		if width == 0 then
			width = pic.width
		end
		if height == 0 then
			height = pic.height
		end
		tex = Draw_GetPicTexture(pic)
	end

	local wo, ho = R(width - org_x), R(height - org_y)
	-- top left
	local x1 = R(R(x - R(cosaf * org_x)) - R(cosar * org_y))
	local y1 = R(R(y - R(sinaf * org_x)) - R(sinar * org_y))
	-- top right
	local x2 = R(R(x + R(cosaf * wo)) - R(cosar * org_y))
	local y2 = R(R(y + R(sinaf * wo)) - R(sinar * org_y))
	-- bottom right
	local x3 = R(R(x + R(cosaf * wo)) + R(cosar * ho))
	local y3 = R(R(y + R(sinaf * wo)) + R(sinar * ho))
	-- bottom left
	local x4 = R(R(x - R(cosaf * org_x)) + R(cosar * ho))
	local y4 = R(R(y - R(sinaf * org_x)) + R(sinar * ho))

	gl_draw.stats.rotpics += 1
	local backend = B()
	if backend and backend.EmitRotPic then
		backend.EmitRotPic(tex, x1, y1, x2, y2, x3, y3, x4, y4, red, green, blue, alpha, flags)
	end
end

-- port: gl_draw.c DrawQ_Fill L1237-1264 @xonotic-v0.8.6
function gl_draw.DrawQ_Fill(
	x: number,
	y: number,
	width: number,
	height: number,
	red: number,
	green: number,
	blue: number,
	alpha: number,
	flags: number
)
	_DrawQ_SetupAndProcessDrawFlag(flags, nil, alpha)
	if draw2d_off() then
		return
	end

	gl_draw.stats.fills += 1
	local backend = B()
	if backend and backend.EmitFill then
		local x2, y2 = R(x + width), R(y + height)
		backend.EmitFill(x, y, R(x2 - x), R(y2 - y), red, green, blue, alpha, flags)
	end
end

--/ color tag printing
-- data: gl_draw.c string_colors L1267-1292 @xonotic-v0.8.6
local string_colors = { -- (1-based: string_colors[colorindex + 1])
	{ 0.0, 0.0, 0.0, 1.0 }, -- black
	{ 1.0, 0.0, 0.0, 1.0 }, -- red
	{ 0.0, 1.0, 0.0, 1.0 }, -- green
	{ 1.0, 1.0, 0.0, 1.0 }, -- yellow
	{ 0.0, 0.0, 1.0, 1.0 }, -- blue
	{ 0.0, 1.0, 1.0, 1.0 }, -- cyan
	{ 1.0, 0.0, 1.0, 1.0 }, -- magenta
	{ 1.0, 1.0, 1.0, 1.0 }, -- white
	-- [515]'s BX_COLOREDTEXT extension
	{ 1.0, 1.0, 1.0, 0.5 }, -- half transparent
	{ 0.5, 0.5, 0.5, 1.0 }, -- half brightness
}

-- port: gl_draw.c DrawQ_GetTextColor L1296-1315 @xonotic-v0.8.6 (color: 1-based r, g, b, a)
local function DrawQ_GetTextColor(
	color: { number },
	colorindex: number,
	r: number,
	g: number,
	b: number,
	a: number,
	shadow: boolean
)
	local C = cvvalue("r_textcontrast")
	local Bv = cvvalue("r_textbrightness")
	local c0, c1, c2, c3
	if band(colorindex, 0x10000) ~= 0 then -- that bit means RGB color
		c0 = R(band(rshift(colorindex, 12), 0xf) / 15.0)
		c1 = R(band(rshift(colorindex, 8), 0xf) / 15.0)
		c2 = R(band(rshift(colorindex, 4), 0xf) / 15.0)
		c3 = R(band(colorindex, 0xf) / 15.0)
	else
		local sc = string_colors[colorindex + 1]
		c0, c1, c2, c3 = sc[1], sc[2], sc[3], sc[4]
	end
	color[1] = R(R(R(c0 * r) * C) + Bv)
	color[2] = R(R(R(c1 * g) * C) + Bv)
	color[3] = R(R(R(c2 * b) * C) + Bv)
	color[4] = R(c3 * a)
	if shadow then
		local shadowalpha = R(R(R(color[1] + color[2]) + color[3]) * 0.8)
		local bnd = if shadowalpha >= 0 then (if shadowalpha < 1 then shadowalpha else 1) else 0
		color[1], color[2], color[3], color[4] = 0, 0, 0, R(color[4] * bnd)
	end
end
gl_draw.DrawQ_GetTextColor = DrawQ_GetTextColor

local function tolower(c: number): number
	return if c >= 65 and c <= 90 then c + 32 else c
end

-- the hex digit value of a color code character, or -1
local function hexdigit(ch: number): number
	if ch <= 57 and ch >= 48 then
		return ch - 48
	elseif ch >= 97 and ch <= 102 then
		return ch - 87
	end
	return -1
end

-- utf8lib.h u8_getnchar (returns ch, end index)
local function u8_getnchar(s: string, p: number, n: number, utf8on: boolean): (number, number)
	if utf8on then
		local ok, st, ln, ch = utf8lib.u8_analyze(s, p, n)
		if not ok then
			ch = 0
		end
		return ch, p + st + ln
	end
	if n <= 0 then
		return 0, p
	end
	return utf8lib.u8_quake2utf8map(at(s, p)), p + 1
end

-- ^x parse of text[1..3] after the 'x' at p (the 3 tolower'd hex digits): 0 when one is not a hex digit
local function rgbtag(text: string, p: number): number
	local tempcolorindex = 0x10000 -- binary: 1,0000,0000,0000,0000
	local d = hexdigit(tolower(at(text, p + 1)))
	if d < 0 then
		return 0
	end
	tempcolorindex = bor(tempcolorindex, lshift(d, 12))
	d = hexdigit(tolower(at(text, p + 2)))
	if d < 0 then
		return 0
	end
	tempcolorindex = bor(tempcolorindex, lshift(d, 8))
	d = hexdigit(tolower(at(text, p + 3)))
	if d < 0 then
		return 0
	end
	return bor(tempcolorindex, lshift(d, 4))
end

-- NOTE: this function always draws exactly one character if maxwidth <= 0
-- port: gl_draw.c DrawQ_TextWidth_UntilWidth_TrackColors_Scale L1318-1504 @xonotic-v0.8.6
-- (text: a C string; maxlen / outcolor are the values behind the pointers (outcolor nil = NULL); returns the width,
-- *maxlen and *outcolor)
local function DrawQ_TextWidth_UntilWidth_TrackColors_Scale(
	text: string,
	maxlen: number,
	w: number,
	h: number,
	sw: number,
	_sh: number,
	outcolor: number?,
	ignorecolorcodes: boolean,
	fnt: any,
	maxwidth: number
): (number, number, number?)
	local text_start = 1
	local p = 1
	local colorindex
	local i
	local x = 0
	local ch, mapch, nextch
	local prevch = 0 -- used for kerning
	local map_index = 0
	local bytes_left
	local fontmap = nil
	local map = nil
	local ft2 = fnt.ft2
	local snap = true
	local least_one = false
	local dw -- display w
	local width_of

	if h == 0 then
		h = w
	end
	if h == 0 then
		w = 1
		h = 1
		snap = false
	end
	-- do this in the end
	w = R(w * fnt.settings.scale)
	h = R(h * fnt.settings.scale)

	-- find the most fitting size:
	if ft2 ~= nil then
		if snap then
			local nw, nh
			map_index, nw, nh = Font_IndexForSize(ft2, h, w, h)
			w, h = nw :: number, nh :: number
		else
			map_index = Font_IndexForSize(ft2, h, nil, nil)
		end
		fontmap = Font_MapForIndex(ft2, map_index)
	end

	dw = R(w * sw)
	--dh = h * sh;

	if maxlen < 1 then
		maxlen = 1073741824 -- 1<<30
	end

	if outcolor == nil or outcolor == -1 then
		colorindex = STRING_COLOR_DEFAULT
	else
		colorindex = outcolor
	end

	-- maxwidth /= fnt->scale; // w and h are multiplied by it already
	-- ftbase_x = snap_to_pixel_x(0);

	if maxwidth <= 0 then
		least_one = true
		maxwidth = -maxwidth
	end

	--if (snap)
	--	x = snap_to_pixel_x(x, 0.4); // haha, it's 0 anyway

	if fontmap then
		width_of = fontmap.width_of
	else
		width_of = fnt.width_of
	end

	local utf8on = utf8lib.enabled()
	i = 0
	while true do
		bytes_left = maxlen - (p - text_start)
		if not (bytes_left > 0 and at(text, p) ~= 0) then
			break
		end
		local i0 = i
		ch, p = u8_getnchar(text, p, bytes_left, utf8on)
		nextch = ch
		i = p - text_start
		if ch == 0 then
			break
		end
		if ch == 32 and not fontmap then
			if not least_one or i0 ~= 0 then -- never skip the first character
				if R(x + R(width_of[32] * dw)) > maxwidth then
					i = i0
					break -- oops, can't draw this
				end
			end
			x = R(x + R(width_of[32] * dw))
			continue
		end
		-- i points to the char after ^
		if ch == STRING_COLOR_TAG and not ignorecolorcodes and i < maxlen then
			ch = at(text, p) -- colors are ascii, so no u8_ needed
			if ch <= 57 and ch >= 48 then -- ^[0-9] found
				colorindex = ch - 48
				p += 1
				i += 1
				continue
			-- i points to the char after ^...
			-- i+3 points to 3 in ^x123
			-- i+3 == *maxlen would mean that char is missing
			elseif ch == STRING_COLOR_RGB_TAG_CHAR and i + 3 < maxlen then -- ^x found
				-- building colorindex...
				local tempcolorindex = rgbtag(text, p)
				if tempcolorindex ~= 0 then
					colorindex = bor(tempcolorindex, 0xf)
					-- ...done! now colorindex has rgba codes (1,rrrr,gggg,bbbb,aaaa)
					i += 4
					p += 4
					continue
				end
			elseif ch == STRING_COLOR_TAG then -- ^^ found, ignore the first ^ and go to print the second
				i += 1
				p += 1
			end
			i -= 1
		end
		ch = nextch

		if not fontmap or (ch <= 0xFF and fontmap.glyphs[ch].image) or (ch >= 0xE000 and ch <= 0xE0FF) then
			if ch > 0xE000 then
				ch -= 0xE000
			end
			if ch > 0xFF then
				continue
			end
			if fontmap then
				map = ft2_oldstyle_map
			end
			prevch = 0
			if not least_one or i0 ~= 0 then -- never skip the first character
				if R(x + R(width_of[ch] * dw)) > maxwidth then
					i = i0
					break -- oops, can't draw this
				end
			end
			x = R(x + R(width_of[ch] * dw))
		else
			if not map or map == ft2_oldstyle_map or ch < map.start or ch >= map.start + FONT_CHARS_PER_MAP then
				map = FontMap_FindForChar(fontmap, ch)
				if not map then
					local ok
					ok, map = Font_LoadMapForIndex(ft2, map_index, ch)
					if not ok then
						break
					end
					if not map then
						break
					end
				end
			end
			mapch = ch - map.start
			if prevch ~= 0 then
				local ok, kx = Font_GetKerningForMap(ft2, map_index, w, h, prevch, ch)
				if ok then
					x = R(x + R(kx * dw))
				end
			end
			x = R(x + R(map.glyphs[mapch].advance_x * dw))
			--prevmap = map;
			prevch = ch
		end
	end

	maxlen = i

	if outcolor ~= nil then
		outcolor = colorindex
	end

	return x, maxlen, outcolor
end
gl_draw.DrawQ_TextWidth_UntilWidth_TrackColors_Scale = DrawQ_TextWidth_UntilWidth_TrackColors_Scale

local DrawQ_Color = prvm_cmds.DrawQ_Color -- float DrawQ_Color[4] (1-based)
gl_draw.DrawQ_Color = DrawQ_Color

-- port: gl_draw.c DrawQ_String_Scale L1507-1856 @xonotic-v0.8.6 (returns x and *outcolor; outcolor nil = NULL)
local function DrawQ_String_Scale(
	startx: number,
	starty: number,
	text: string,
	maxlen: number,
	w: number,
	h: number,
	sw: number,
	sh: number,
	basered: number,
	basegreen: number,
	baseblue: number,
	basealpha: number,
	flags: number,
	outcolor: number?,
	ignorecolorcodes: boolean,
	fnt: any
): (number, number?)
	local shadow
	local colorindex = STRING_COLOR_DEFAULT
	local i
	local x = startx
	local y, s, t, u, v, thisw
	local ch, mapch, nextch
	local prevch = 0 -- used for kerning
	local map_index = 0
	local map = nil -- the currently used map
	local fontmap = nil -- the font map for the size
	local ftbase_y
	local text_start = 1
	local p = 1
	local kx, ky
	local ft2 = fnt.ft2
	local snap = true
	local pix_x, pix_y
	local bytes_left
	local dw, dh
	local width_of

	local tw, th
	tw = R_TextureWidth(fnt.tex)
	th = R_TextureHeight(fnt.tex)

	if h == 0 then
		h = w
	end
	if h == 0 then
		h = 1
		w = 1
		snap = false
	end

	starty = R(starty - (R(R(fnt.settings.scale - 1) * h) * 0.5 - R(fnt.settings.voffset * h))) -- center & offset
	w = R(w * fnt.settings.scale)
	h = R(h * fnt.settings.scale)

	if ft2 ~= nil then
		if snap then
			local nw, nh
			map_index, nw, nh = Font_IndexForSize(ft2, h, w, h)
			w, h = nw :: number, nh :: number
		else
			map_index = Font_IndexForSize(ft2, h, nil, nil)
		end
		fontmap = Font_MapForIndex(ft2, map_index)
	end

	dw = R(w * sw)
	dh = R(h * sh)

	-- draw the font at its baseline when using freetype
	--ftbase_x = 0;
	ftbase_y = R(dh * (4.5 / 6.0))

	if maxlen < 1 then
		maxlen = 1073741824 -- 1<<30
	end

	gl_draw.stats.strings += 1
	_DrawQ_SetupAndProcessDrawFlag(flags, nil, 0)
	if draw2d_off() then
		return R(
			startx
				+ (
					DrawQ_TextWidth_UntilWidth_TrackColors_Scale(
						text,
						maxlen,
						w,
						h,
						sw,
						sh,
						nil,
						ignorecolorcodes,
						fnt,
						1000000000
					)
				)
		),
			outcolor
	end

	-- (R_Mesh_TexBind / R_SetupShader_Generic(fnt->tex, ...): the texture of each emitted quad)

	--ftbase_x = snap_to_pixel_x(ftbase_x);
	if snap then
		startx = snap_to_pixel_x(startx, R(0.4))
		starty = snap_to_pixel_y(starty, R(0.4))
		ftbase_y = snap_to_pixel_y(ftbase_y, R(0.3))
	end

	pix_x = R(vidwidth() / cvvalue("vid_conwidth"))
	pix_y = R(vidheight() / cvvalue("vid_conheight"))

	if fontmap then
		width_of = fontmap.width_of
	else
		width_of = fnt.width_of
	end

	local textshadow = cvvalue("r_textshadow")
	local nearest = cvint("r_nearest_conchars") ~= 0
	local utf8on = utf8lib.enabled()
	local backend = B()
	local stats = gl_draw.stats
	local shadowdx, shadowdy = (1.0 / pix_x) * textshadow, (1.0 / pix_y) * textshadow

	shadow = if textshadow ~= 0 and basealpha > 0 then 1 else 0
	while shadow >= 0 do
		prevch = 0
		p = text_start

		if outcolor == nil or outcolor == -1 then
			colorindex = STRING_COLOR_DEFAULT
		else
			colorindex = outcolor
		end

		DrawQ_GetTextColor(DrawQ_Color, colorindex, basered, basegreen, baseblue, basealpha, shadow ~= 0)

		x = startx
		y = starty
		-- (the shadow offset of the whole string is commented out in C)
		while true do
			bytes_left = maxlen - (p - text_start)
			if not (bytes_left > 0 and at(text, p) ~= 0) then
				break
			end
			ch, p = u8_getnchar(text, p, bytes_left, utf8on)
			nextch = ch
			i = p - text_start
			if ch == 0 then
				break
			end
			if ch == 32 and not fontmap then
				x = R(x + R(width_of[32] * dw))
				continue
			end
			if ch == STRING_COLOR_TAG and not ignorecolorcodes and i < maxlen then
				ch = at(text, p) -- colors are ascii, so no u8_ needed
				if ch <= 57 and ch >= 48 then -- ^[0-9] found
					colorindex = ch - 48
					DrawQ_GetTextColor(DrawQ_Color, colorindex, basered, basegreen, baseblue, basealpha, shadow ~= 0)
					p += 1
					i += 1
					continue
				elseif ch == STRING_COLOR_RGB_TAG_CHAR and i + 3 < maxlen then -- ^x found
					-- building colorindex...
					local tempcolorindex = rgbtag(text, p)
					if tempcolorindex ~= 0 then
						colorindex = bor(tempcolorindex, 0xf)
						-- ...done! now colorindex has rgba codes (1,rrrr,gggg,bbbb,aaaa)
						DrawQ_GetTextColor(
							DrawQ_Color,
							colorindex,
							basered,
							basegreen,
							baseblue,
							basealpha,
							shadow ~= 0
						)
						i += 4
						p += 4
						continue
					end
				elseif ch == STRING_COLOR_TAG then
					i += 1
					p += 1
				end
				i -= 1
			end
			-- get the backup
			ch = nextch
			-- using a value of -1 for the oldstyle map because NULL means uninitialized...
			-- this way we don't need to rebind fnt->tex for every old-style character
			-- E000..E0FF: emulate old-font characters (to still have smileys and such available)
			if shadow ~= 0 then
				x = R(x + shadowdx)
				y = R(y + shadowdy)
			end
			if not fontmap or (ch <= 0xFF and fontmap.glyphs[ch].image) or (ch >= 0xE000 and ch <= 0xE0FF) then
				if ch >= 0xE000 then
					ch -= 0xE000
				end
				if ch <= 0xFF then -- (ch > 0xFF: goto out)
					if fontmap then
						if map ~= ft2_oldstyle_map then
							-- (switching from freetype to non-freetype rendering: batch flush + shader of fnt->tex)
							map = ft2_oldstyle_map
						end
					end
					prevch = 0
					--num = (unsigned char) text[i];
					--thisw = fnt->width_of[num];
					thisw = fnt.width_of[ch]
					-- FIXME make these smaller to just include the occupied part of the character for slightly faster rendering
					if nearest then
						s = R(band(ch, 15) * R(0.0625))
						t = R(rshift(ch, 4) * R(0.0625))
						u = R(R(0.0625) * thisw)
						v = R(0.0625)
					else
						s = R(R(band(ch, 15) * R(0.0625)) + R(0.5 / tw))
						t = R(R(rshift(ch, 4) * R(0.0625)) + R(0.5 / th))
						u = R(R(R(0.0625) * thisw) - R(1.0 / tw))
						v = R(R(0.0625) - R(1.0 / th))
					end
					local c = DrawQ_Color
					stats.oldglyphs += 1
					if backend and backend.EmitPic then
						local x2, y2 = R(x + R(dw * thisw)), R(y + dh)
						local su, tv = R(s + u), R(t + v)
						backend.EmitPic(
							fnt.tex,
							x,
							y,
							R(x2 - x),
							R(y2 - y),
							s,
							t,
							su,
							t,
							s,
							tv,
							su,
							tv,
							c[1],
							c[2],
							c[3],
							c[4],
							c[1],
							c[2],
							c[3],
							c[4],
							c[1],
							c[2],
							c[3],
							c[4],
							c[1],
							c[2],
							c[3],
							c[4],
							flags
						)
					end
					x = R(x + R(width_of[ch] * dw))
				end
			else
				local failed = false
				if not map or map == ft2_oldstyle_map or ch < map.start or ch >= map.start + FONT_CHARS_PER_MAP then
					-- new charmap - need to render
					-- (we need a different character map, render what we currently have: batch flush)
					-- find the new map
					map = FontMap_FindForChar(fontmap, ch)
					if not map then
						local ok
						ok, map = Font_LoadMapForIndex(ft2, map_index, ch)
						if not ok or not map then
							-- (map == NULL: this shouldn't happen)
							failed = true
						end
					end
					-- (R_SetupShader_Generic(map->pic->tex, ...))
				end
				if failed then
					shadow = -1
					break
				end

				mapch = ch - map.start
				local glyph = map.glyphs[mapch]
				thisw = glyph.advance_x

				--x += ftbase_x;
				y = R(y + ftbase_y)
				local ok
				if prevch ~= 0 then
					ok, kx, ky = Font_GetKerningForMap(ft2, map_index, w, h, prevch, ch)
				else
					ok = false
				end
				if ok then
					x = R(x + R(kx * dw))
					y = R(y + R(ky * dh))
				else
					kx = 0
					ky = 0
				end
				local c = DrawQ_Color
				stats.glyphs += 1
				if backend and backend.EmitGlyph then
					backend.EmitGlyph(
						glyph,
						R(x + R(dw * glyph.vxmin)),
						R(y + R(dh * glyph.vymin)),
						R(x + R(dw * glyph.vxmax)),
						R(y + R(dh * glyph.vymax)),
						c[1],
						c[2],
						c[3],
						c[4],
						flags
					)
				end
				--x -= ftbase_x;
				y = R(y - ftbase_y)

				x = R(x + R(thisw * dw))

				--prevmap = map;
				prevch = ch
			end
			-- out:
			if shadow ~= 0 then
				x = R(x - shadowdx)
				y = R(y - shadowdy)
			end
		end
		shadow -= 1
	end

	if outcolor ~= nil then
		outcolor = colorindex
	end

	-- note: this relies on the proper text (not shadow) being drawn last
	return x, outcolor
end
gl_draw.DrawQ_String_Scale = DrawQ_String_Scale

-- port: gl_draw.c DrawQ_String L1858-1861 @xonotic-v0.8.6
function gl_draw.DrawQ_String(
	startx: number,
	starty: number,
	text: string,
	maxlen: number,
	w: number,
	h: number,
	basered: number,
	basegreen: number,
	baseblue: number,
	basealpha: number,
	flags: number,
	outcolor: number?,
	ignorecolorcodes: boolean,
	fnt: any
): (number, number?)
	return DrawQ_String_Scale(
		startx,
		starty,
		text,
		maxlen,
		w,
		h,
		1,
		1,
		basered,
		basegreen,
		baseblue,
		basealpha,
		flags,
		outcolor,
		ignorecolorcodes,
		fnt
	)
end

-- port: gl_draw.c DrawQ_TextWidth_UntilWidth_TrackColors L1863-1866 @xonotic-v0.8.6
local function DrawQ_TextWidth_UntilWidth_TrackColors(
	text: string,
	maxlen: number,
	w: number,
	h: number,
	outcolor: number?,
	ignorecolorcodes: boolean,
	fnt: any,
	maxwidth: number
): (number, number, number?)
	return DrawQ_TextWidth_UntilWidth_TrackColors_Scale(
		text,
		maxlen,
		w,
		h,
		1,
		1,
		outcolor,
		ignorecolorcodes,
		fnt,
		maxwidth
	)
end
gl_draw.DrawQ_TextWidth_UntilWidth_TrackColors = DrawQ_TextWidth_UntilWidth_TrackColors

-- port: gl_draw.c DrawQ_TextWidth_UntilWidth L1873-1876 @xonotic-v0.8.6 (returns the width and *maxlen)
local function DrawQ_TextWidth_UntilWidth(
	text: string,
	maxlen: number,
	w: number,
	h: number,
	ignorecolorcodes: boolean,
	fnt: any,
	maxWidth: number
): (number, number)
	local x, ml = DrawQ_TextWidth_UntilWidth_TrackColors(text, maxlen, w, h, nil, ignorecolorcodes, fnt, maxWidth)
	return x, ml
end
gl_draw.DrawQ_TextWidth_UntilWidth = DrawQ_TextWidth_UntilWidth

-- port: gl_draw.c DrawQ_TextWidth L1868-1871 @xonotic-v0.8.6
function gl_draw.DrawQ_TextWidth(
	text: string,
	maxlen: number,
	w: number,
	h: number,
	ignorecolorcodes: boolean,
	fnt: any
): number
	return (DrawQ_TextWidth_UntilWidth(text, maxlen, w, h, ignorecolorcodes, fnt, 1000000000))
end

-- (DrawQ_BuildColoredText is #if 0 in C)

-- port: gl_draw.c DrawQ_SuperPic L1918-1954 @xonotic-v0.8.6
function gl_draw.DrawQ_SuperPic(
	x: number,
	y: number,
	pic: any,
	width: number,
	height: number,
	s1: number,
	t1: number,
	r1: number,
	g1: number,
	b1: number,
	a1: number,
	s2: number,
	t2: number,
	r2: number,
	g2: number,
	b2: number,
	a2: number,
	s3: number,
	t3: number,
	r3: number,
	g3: number,
	b3: number,
	a3: number,
	s4: number,
	t4: number,
	r4: number,
	g4: number,
	b4: number,
	a4: number,
	flags: number
)
	_DrawQ_SetupAndProcessDrawFlag(flags, pic, R(R(R(a1 * a2) * a3) * a4))
	if draw2d_off() then
		return
	end

	local tex = nil
	if pic then
		if width == 0 then
			width = pic.width
		end
		if height == 0 then
			height = pic.height
		end
		tex = Draw_GetPicTexture(pic)
	end

	gl_draw.stats.pics += 1
	local x2, y2 = R(x + width), R(y + height)
	emitpic(
		tex,
		x,
		y,
		R(x2 - x),
		R(y2 - y),
		s1,
		t1,
		s2,
		t2,
		s3,
		t3,
		s4,
		t4,
		r1,
		g1,
		b1,
		a1,
		r2,
		g2,
		b2,
		a2,
		r3,
		g3,
		b3,
		a3,
		r4,
		g4,
		b4,
		a4,
		flags
	)
end

-- port: gl_draw.c DrawQ_Mesh L1956-1968 @xonotic-v0.8.6
function gl_draw.DrawQ_Mesh(mesh: any, flags: number, hasalpha: boolean)
	_DrawQ_Setup()
	if draw2d_off() then
		return
	end
	DrawQ_ProcessDrawFlag(flags, hasalpha)

	local backend = B()
	if backend and backend.EmitMesh then
		backend.EmitMesh(mesh, flags, hasalpha)
	end
end

-- port: gl_draw.c DrawQ_LineLoop L1970-2015 @xonotic-v0.8.6
function gl_draw.DrawQ_LineLoop(_mesh: any, flags: number)
	_DrawQ_SetupAndProcessDrawFlag(flags, nil, 1)
	if draw2d_off() then
		return
	end
	notPorted("gl_draw.c DrawQ_LineLoop (GL_LINE_LOOP)")
end

--[515]: this is old, delete
-- port: gl_draw.c DrawQ_Line L2018-2062 @xonotic-v0.8.6 (GL_LINES; qglLineWidth is commented out: 1 pixel)
function gl_draw.DrawQ_Line(
	width: number,
	x1: number,
	y1: number,
	x2: number,
	y2: number,
	r: number,
	g: number,
	b: number,
	alpha: number,
	flags: number
)
	_DrawQ_SetupAndProcessDrawFlag(flags, nil, alpha)
	if draw2d_off() then
		return
	end

	gl_draw.stats.lines += 1
	local backend = B()
	if backend and backend.EmitLine then
		backend.EmitLine(width, x1, y1, x2, y2, r, g, b, alpha, flags)
	end
end

-- port: gl_draw.c DrawQ_Lines L2064-2103 @xonotic-v0.8.6
function gl_draw.DrawQ_Lines(_width: number, _numlines: number, flags: number, hasalpha: boolean)
	_DrawQ_SetupAndProcessDrawFlag(flags, nil, if hasalpha then R(0.5) else 1)

	if draw2d_off() then
		return
	end
	notPorted("gl_draw.c DrawQ_Lines (qglDrawArrays GL_LINES)")
end

-- port: gl_draw.c DrawQ_SetClipArea L2105-2138 @xonotic-v0.8.6
function gl_draw.DrawQ_SetClipArea(x: number, y: number, width: number, height: number)
	local ix, iy, iw, ih
	_DrawQ_Setup()

	local view = gl_draw.r_refdef.view
	local vx, vy, vw, vh = view.x, view.y, view.width, view.height
	if vw == 0 then
		vx, vy, vw, vh = 0, 0, vidwidth(), vidheight()
	end
	local cw, ch = cvint("vid_conwidth"), cvint("vid_conheight")
	-- We have to convert the con coords into real coords
	-- OGL uses top to bottom
	ix = toint(0.5 + R(x * R(vw / cw))) + vx
	iy = toint(0.5 + R(y * R(vh / ch))) + vy
	iw = toint(0.5 + R(width * R(vw / cw)))
	ih = toint(0.5 + R(height * R(vh / ch)))
	-- (GL_Scissor(ix, vid.height - iy - ih, iw, ih); GL_ScissorTest(true))
	local backend = B()
	if backend and backend.SetClipArea then
		backend.SetClipArea(ix, iy, iw, ih)
	end
end

-- port: gl_draw.c DrawQ_ResetClipArea L2140-2144 @xonotic-v0.8.6
function gl_draw.DrawQ_ResetClipArea()
	_DrawQ_Setup()
	local backend = B()
	if backend and backend.ResetClipArea then
		backend.ResetClipArea()
	end
end

-- port: gl_draw.c DrawQ_Finish L2146-2149 @xonotic-v0.8.6
function gl_draw.DrawQ_Finish()
	gl_draw.r_refdef.draw2dstage = 0
	local backend = B()
	if backend and backend.Finish then
		backend.Finish()
	end
end

-- port: gl_draw.c DrawQ_RecalcView L2151-2155 @xonotic-v0.8.6
function gl_draw.DrawQ_RecalcView()
	local r_refdef = gl_draw.r_refdef
	if r_refdef.draw2dstage ~= 0 then
		r_refdef.draw2dstage = -1 -- next draw call will set viewport etc. again
	end
end

--=============================================================================
-- the hooks of engine/prvm_cmds.luau / engine/clvm_cmds.luau

-- Render_Init / R_Modules_Start for this file (see the header)
function gl_draw.R_Init2D()
	-- vid: engine/render.luau's render.vid (the platform's window) when that module exists
	local ok, render = pcall(require :: any, "./render")
	if ok and type(render) == "table" and render.vid then
		gl_draw.vid = render.vid
	end
	gl_draw.Font_Init()
	gl_draw.GL_Draw_Init()
	gl_draw.gl_draw_start()
end

-- Render_Init has not run in this host (cvars reset): run this file's part first (see the header)
local function ensure()
	if not cvar.Cvar_FindVar("r_textshadow") then
		gl_draw.R_Init2D()
	end
end
gl_draw.ensure = ensure

-- sets prvm_cmds.hooks (also done when this module loads: engine/cl_screen.luau loads it with the client); every
-- hook first runs ensure()
function gl_draw.install()
	local hooks: { [string]: any } = {}
	local function font(i: number): any
		return dp_fonts.f[i]
	end
	hooks.Draw_CachePic_Flags = Draw_CachePic_Flags
	hooks.Draw_FreePic = gl_draw.Draw_FreePic
	hooks.Draw_NewPic = gl_draw.Draw_NewPic
	hooks.DrawQ_String_Scale = function(
		x: number,
		y: number,
		text: string,
		maxlen: number,
		w: number,
		h: number,
		sx: number,
		sy: number,
		r: number,
		g: number,
		b: number,
		a: number,
		flags: number,
		ignorecolorcodes: boolean,
		fontindex: number
	): number
		return (
			DrawQ_String_Scale(
				x,
				y,
				text,
				maxlen,
				w,
				h,
				sx,
				sy,
				r,
				g,
				b,
				a,
				flags,
				nil,
				ignorecolorcodes,
				font(fontindex)
			)
		)
	end
	hooks.DrawQ_TextWidth_UntilWidth_TrackColors_Scale = function(
		text: string,
		maxlen: number,
		w: number,
		h: number,
		sx: number,
		sy: number,
		ignorecolorcodes: boolean,
		fontindex: number,
		maxwidth: number
	): number
		return (
			DrawQ_TextWidth_UntilWidth_TrackColors_Scale(
				text,
				maxlen,
				w,
				h,
				sx,
				sy,
				nil,
				ignorecolorcodes,
				font(fontindex),
				maxwidth
			)
		)
	end
	hooks.DrawQ_Pic = function(
		x: number,
		y: number,
		picname: string,
		w: number,
		h: number,
		r: number,
		g: number,
		b: number,
		a: number,
		flags: number
	)
		gl_draw.DrawQ_Pic(x, y, Draw_CachePic_Flags(picname, CACHEPICFLAG_NOTPERSISTENT), w, h, r, g, b, a, flags)
	end
	hooks.DrawQ_RotPic = function(
		x: number,
		y: number,
		picname: string,
		w: number,
		h: number,
		ox: number,
		oy: number,
		angle: number,
		r: number,
		g: number,
		b: number,
		a: number,
		flags: number
	)
		gl_draw.DrawQ_RotPic(
			x,
			y,
			Draw_CachePic_Flags(picname, CACHEPICFLAG_NOTPERSISTENT),
			w,
			h,
			ox,
			oy,
			angle,
			r,
			g,
			b,
			a,
			flags
		)
	end
	hooks.DrawQ_SuperPic = function(x: number, y: number, picname: string, ...: any)
		gl_draw.DrawQ_SuperPic(x, y, Draw_CachePic_Flags(picname, CACHEPICFLAG_NOTPERSISTENT), ...)
	end
	hooks.DrawQ_Fill = gl_draw.DrawQ_Fill
	hooks.DrawQ_SetClipArea = gl_draw.DrawQ_SetClipArea
	hooks.DrawQ_ResetClipArea = gl_draw.DrawQ_ResetClipArea
	hooks.DrawQ_Line = gl_draw.DrawQ_Line
	hooks.DrawQ_Mesh = gl_draw.DrawQ_Mesh
	hooks.DrawQ_RecalcView = gl_draw.DrawQ_RecalcView
	hooks.FindFont = function(title: string, allocate: boolean): number?
		local _, i = FindFont(title, allocate)
		return i
	end
	hooks.LoadFont = function(override: boolean, mainfont: string, fontindex: number, scale: number, voffset: number)
		LoadFont(override, mainfont, font(fontindex), scale, voffset)
	end

	for name, f in hooks do
		prvm_cmds.hooks[name] = function(...: any): ...any
			ensure()
			return f(...)
		end
	end
end

-- (port helpers for the tests: the cachepic table)
function gl_draw._numcachepics(): number
	return numcachepics
end

gl_draw.install()

return gl_draw
