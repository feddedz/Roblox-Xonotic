--!strict
--[[
	platform/render/skins: skin frames (gl_rmain.c skinframe_t) for the Roblox backend. A skin frame here is a small
	table, not GPU textures:
	  { basename, base (Roblox image asset id or nil), vpath (the file the id is for), textureflags, hasalpha,
	    nmap, glow, gloss, pants, shirt, reflect (each { id, vpath } or nil: kept as data for later stages),
	    loadsequence, missing (the R_SkinFrame_LoadMissing frame) }
	Image files are not read: "loading" an image means finding its vpath in platform/render/texture_assets
	(every texture file of the release is uploaded) in the order image.c loadimagepixelsbgra tries them.

	Mirrors (cite): image.c Image_StripImageExtension, loadimagepixelsbgra (the imageformats_* lists: override/,
	textures/, the '*' -> '#' replacement), gl_rmain.c R_SkinFrame_Find, R_SkinFrame_FindNextByName,
	R_SkinFrame_MarkUsed, R_SkinFrame_LoadExternal (companion names _norm / _bump, _glow / .blend / _blend / _luma,
	_gloss, _pants, _shirt, _reflect), R_SkinFrame_LoadMissing, R_GetCurrentTexture (skin scenes, animated shader
	passes: LoopingFrameNumberFromDouble of mathlib.c), model_shared.c Mod_LoadTextureFromQ3Shader (the material
	layer choice, for textures loaded on a dedicated host that have no skin frames).

	JPEG + "<name>_alpha.jpg" (image.c merges the companion's blue channel into the alpha channel; M1-TEX-ALPHA,
	Q-016): platform/render/texture_merged.luau (tools/upload/asset_index.py from assets/manifest/alpha-merge.tsv)
	gives, per colour .jpg vpath, hasalpha = what C's alpha scan finds after the merge (false when the companion is
	all 255 or image.c ignores it: size mismatch) and ids = the merged RGBA upload. With TEXF_ALPHA the frame's base
	is the merged id when one exists (sf.merged = true), else the plain .jpg (opaque on Roblox); without TEXF_ALPHA
	C drops the alpha (non-alpha texture format), so the plain id is used. skins.new's third argument replaces the
	table (tests); without it the generated module is loaded.

	Gaps (also in init.luau):
	  * hasalpha needs the pixels (C scans the alpha channel): unknown here for anything but the jpg + _alpha pairs
	    above (a pair missing from texture_merged: true when the companion exists, the old approximation). Every
	    texture of the -high release is a .jpg, so no TGA / PNG alpha is involved.
	  * the merged id is used for the base image only; _norm / _gloss / ... companions with their own _alpha.jpg
	    (height / gloss alpha) keep the plain ids (those layers are not drawn yet).
	  * DDS files (r_texture_dds_load 0 in the release config: not tried, as C with that setting).
	  * R_SkinFrame_LoadInternal* (images built from model-embedded pixels: MDL skins, SPR frames): no runtime
	    upload exists; they log NOT YET PORTED and give no skin frame (C then uses LoadMissing).
	  * Animated q1bsp textures (texture.animated) and QW skins: not in Xonotic's data; not handled.
]]
local skins = {}

local band = bit32.band

-- model_shared.h (the flags read here)
local MATERIALFLAG_NODRAW = 0x00000200
-- r_qshader.h q3rgbgen_e / q3alphagen_e (engine/model_shared.luau Q3RGBGEN / Q3ALPHAGEN; State.shaderconst
-- takes the engine's tables when install() has them)
local Q3RGBGEN_VERTEX = 8
local Q3RGBGEN_LIGHTINGDIFFUSE = 5
local Q3ALPHAGEN_VERTEX = 7
local GL_ONE, GL_ZERO, GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA = 1, 0, 0x0302, 0x0303

export type Image = { id: number, vpath: string }
export type SkinFrame = {
	basename: string,
	base: number?,
	vpath: string?,
	textureflags: number,
	hasalpha: boolean,
	merged: boolean, -- base is the merged RGBA upload of a jpg + _alpha.jpg pair
	missing: boolean,
	loadsequence: number,
	nmap: Image?,
	glow: Image?,
	gloss: Image?,
	pants: Image?,
	shirt: Image?,
	reflect: Image?,
}

-- platform/render/texture_merged.luau
export type Merged = { ids: { [string]: number }, hasalpha: { [string]: boolean } }

export type State = {
	textures: { [string]: number },
	merged: Merged,
	frames: { [string]: SkinFrame }, -- by basename (R_SkinFrame_Find's hash)
	order: { SkinFrame }, -- creation order (FindNextByName walks it)
	missingframe: SkinFrame?,
	loadsequence: number,
	-- texture names (or basenames) nothing could be found for: name -> true
	missingnames: { [string]: boolean },
	nmissing: number,
	-- (texture name -> Image or false) for textures resolved without a skin frame
	fallback: { [string]: Image | false },
	lookupShader: ((string) -> any)?,
	shaderconst: { [string]: number },
	notported: (string) -> (),
}

-- the generated merged-image table (empty tables when the module is missing)
local defaultMerged: Merged? = nil
function skins.loadMerged(): Merged
	if not defaultMerged then
		local ok, m = pcall(function(): any
			return require("./texture_merged")
		end)
		defaultMerged = if ok and type(m) == "table" then m :: any else { ids = {}, hasalpha = {} }
	end
	return defaultMerged :: Merged
end

function skins.new(textures: { [string]: number }, notported: (string) -> (), merged: Merged?): State
	return {
		textures = textures,
		merged = merged or skins.loadMerged(),
		frames = {},
		order = {},
		missingframe = nil,
		loadsequence = 1,
		missingnames = {},
		nmissing = 0,
		fallback = {},
		lookupShader = nil,
		shaderconst = {},
		notported = notported,
	}
end

-- fs.c FS_FileExtension: the text after the last '.' of the last path component ("" when none)
local function fileExtension(name: string): string
	local slash = 0
	for i = #name, 1, -1 do
		local c = string.sub(name, i, i)
		if c == "/" or c == "\\" or c == ":" then
			slash = i
			break
		end
	end
	local last = string.sub(name, slash + 1)
	local dot = string.find(last, "%.[^%.]*$")
	if not dot then
		return ""
	end
	return string.sub(last, dot + 1)
end

-- image.c Image_StripImageExtension: strips .tga .pcx .lmp .png .jpg .wal only
function skins.stripImageExtension(name: string): string
	local ext = fileExtension(name)
	if ext == "tga" or ext == "pcx" or ext == "lmp" or ext == "png" or ext == "jpg" or ext == "wal" then
		return string.sub(name, 1, #name - #ext - 1)
	end
	return name
end

-- image.c imageformats_* (the format strings, in order; the GAME_TENEBRAE / GAME_DELUXEQUAKE lists do not apply)
local FORMATS_NOPATH = {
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
local FORMATS_TEXTURES = { "%s.tga", "%s.png", "%s.jpg", "%s.pcx", "%s.wal" }
local FORMATS_GFX = { "%s.tga", "%s.png", "%s.jpg", "%s.pcx" }
local FORMATS_OTHER = { "%s.tga", "%s.png", "%s.jpg", "%s.pcx" }

--[[
	The file names loadimagepixelsbgra(filename) tries, in its order (image.c): the extension is stripped, '*'
	becomes '#', and the list depends on the first path component ("textures", "gfx", no path, other).
]]
function skins.candidates(filename: string): { string }
	local basename = string.gsub(skins.stripImageExtension(filename), "%*", "#")
	local first = string.match(basename, "^([^/]*)/")
	local list
	if first and string.lower(first) == "textures" then
		list = FORMATS_TEXTURES
	elseif first and string.lower(first) == "gfx" then
		list = FORMATS_GFX
	elseif not first then
		list = FORMATS_NOPATH
	else
		list = FORMATS_OTHER
	end
	local out = table.create(#list)
	for i, f in list do
		out[i] = (string.gsub(f, "%%s", function()
			return basename
		end))
	end
	return out
end

-- loadimagepixelsbgra without the pixels: the first candidate file that has an uploaded image
function skins.findImage(st: State, filename: string): Image?
	for _, vpath in skins.candidates(filename) do
		local id = st.textures[vpath]
		if id then
			return { id = id, vpath = vpath }
		end
	end
	return nil
end

-- gl_rmain.c R_SkinFrame_Find (comparecrc 0 / add): the frame of this basename, created when add is set
local function find(st: State, name: string, textureflags: number, add: boolean): SkinFrame?
	local basename = skins.stripImageExtension(name)
	local item = st.frames[basename]
	if not item then
		if not add then
			return nil
		end
		item = {
			basename = basename,
			base = nil,
			vpath = nil,
			textureflags = textureflags,
			hasalpha = false,
			merged = false,
			missing = false,
			loadsequence = 0,
		}
		st.frames[basename] = item
		table.insert(st.order, item)
	end
	local it = item :: SkinFrame
	it.loadsequence = st.loadsequence -- R_SkinFrame_MarkUsed
	return it
end

-- gl_rmain.c R_SkinFrame_LoadExternal (the image lookups; see the header for what is not done)
function skins.LoadExternal(st: State, name: string, textureflags: number, _complain: boolean): SkinFrame?
	-- return an existing skinframe if already loaded
	local existing = find(st, name, textureflags, false)
	if existing and existing.base then
		return existing
	end
	local base = skins.findImage(st, name)
	if not base then
		local b = skins.stripImageExtension(name)
		if not st.missingnames[b] then
			st.missingnames[b] = true
			st.nmissing += 1
		end
		return nil
	end
	local sf = existing or (find(st, name, textureflags, true) :: SkinFrame)
	sf.base = base.id
	sf.vpath = base.vpath
	-- jpeg can't do alpha: C loads "<name>_alpha.jpg" into the alpha channel (loadimagepixelsbgra)
	sf.hasalpha = false
	sf.merged = false
	if string.sub(base.vpath, -4) == ".jpg" then
		local texfalpha = band(textureflags, 1) ~= 0 -- TEXF_ALPHA
		local known = st.merged.hasalpha[base.vpath]
		if known ~= nil then
			-- the alpha scan of R_SkinFrame_LoadExternal on the merged pixels (texture_merged.luau)
			sf.hasalpha = known and texfalpha
		else
			local alpha = string.sub(base.vpath, 1, -5) .. "_alpha.jpg"
			if st.textures[alpha] and texfalpha then
				sf.hasalpha = true
			end
		end
		local mid = if texfalpha then st.merged.ids[base.vpath] else nil
		if mid then
			sf.base = mid
			sf.merged = true
		end
	end
	local b = sf.basename
	-- _norm is the name used by tenebrae and has been adopted as standard (then _bump)
	sf.nmap = skins.findImage(st, b .. "_norm") or skins.findImage(st, b .. "_bump")
	-- _glow is the preferred name (_luma, .blend, _blend for compatibility)
	sf.glow = skins.findImage(st, b .. "_glow")
		or skins.findImage(st, b .. ".blend")
		or skins.findImage(st, b .. "_blend")
		or skins.findImage(st, b .. "_luma")
	sf.gloss = skins.findImage(st, b .. "_gloss")
	sf.pants = skins.findImage(st, b .. "_pants")
	sf.shirt = skins.findImage(st, b .. "_shirt")
	sf.reflect = skins.findImage(st, b .. "_reflect")
	return sf
end

-- gl_rmain.c R_SkinFrame_LoadMissing
function skins.LoadMissing(st: State): SkinFrame
	local sf = find(st, "missing", 0, true) :: SkinFrame
	sf.base = nil
	sf.hasalpha = false
	sf.merged = false
	sf.missing = true
	st.missingframe = sf
	return sf
end

-- gl_rmain.c R_SkinFrame_FindNextByName
function skins.FindNextByName(st: State, last: SkinFrame?, name: string): SkinFrame?
	local basename = skins.stripImageExtension(name)
	local start = 1
	if last then
		start = (table.find(st.order, last) or #st.order) + 1
	end
	for i = start, #st.order do
		local item = st.order[i]
		if item.basename == basename then
			return item
		end
	end
	return nil
end

-- gl_rmain.c R_SkinFrame_MarkUsed
function skins.MarkUsed(st: State, sf: SkinFrame?)
	if sf then
		sf.loadsequence = st.loadsequence
	end
end

-- mathlib.c LoopingFrameNumberFromDouble
function skins.LoopingFrameNumberFromDouble(t: number, loopframes: number): number
	if loopframes ~= 0 then
		local v = t - math.floor(t / loopframes) * loopframes
		return if v >= 0 then math.floor(v) else -math.floor(-v)
	end
	return if t >= 0 then math.floor(t) else -math.floor(-t)
end

--[[
	gl_rmain.c R_GetCurrentTexture, the texture switch: the texture of surface texture `t` (a texture_t of
	model.data_textures) for an entity with skin `skinnum` at `shadertime`: the skin scene's frame offsets the
	texture by s * model.num_surfaces (alias models). `index` is t's 0-based index in model.data_textures.
]]
function skins.currentTexture(model: any, t: any, skinnum: number, shadertime: number): any
	local s = skinnum
	local numskins = model.numskins or 0
	if s < 0 or s >= numskins then
		s = 0
	end
	local scenes = model.skinscenes
	if scenes and scenes[s + 1] then
		local sc = scenes[s + 1]
		if sc.framecount > 1 then
			local f = math.floor(shadertime * sc.framerate)
			if f < 0 then
				f = 0
			end
			s = sc.firstframe + f % sc.framecount
		else
			s = sc.firstframe
		end
	end
	if s > 0 and t.index ~= nil and model.data_textures then
		local alt = model.data_textures[t.index + s * (model.num_surfaces or 0) + 1]
		if alt then
			return alt
		end
	end
	return t
end

-- the skin frame R_GetCurrentTexture leaves in t->currentskinframe (animated material passes pick by time)
function skins.currentSkinFrame(t: any, shadertime: number): SkinFrame?
	local pass = t.materialshaderpass
	if pass and (pass.numframes or 1) >= 2 then
		local i = skins.LoopingFrameNumberFromDouble(shadertime * (pass.framerate or 0), pass.numframes)
		return pass.skinframes[i + 1]
	end
	return t.currentskinframe
end

--[[
	The material layer image of a texture that has no skin frames (models loaded while cls.state was ca_dedicated:
	Mod_LoadTextureFromQ3Shader skips R_SkinFrame_LoadExternal there). The layer is chosen as
	Mod_LoadTextureFromQ3Shader chooses materiallayer (model_shared.c L2622-2680: terrain blend, $lightmap
	position, rgbGen vertex, rgbGen lightingDiffuse, else the first layer); no shader: the texture's own name
	(the `fallback` branch).
]]
local function shaderMaterialName(st: State, texname: string): string?
	local lookup = st.lookupShader
	local shader = if lookup then lookup(texname) else nil
	if not shader then
		return texname
	end
	if (shader.numlayers or 0) == 0 then
		return nil
	end
	local layers = shader.layers
	local K = st.shaderconst
	local RGB_VERTEX = K.Q3RGBGEN_VERTEX or Q3RGBGEN_VERTEX
	local RGB_DIFFUSE = K.Q3RGBGEN_LIGHTINGDIFFUSE or Q3RGBGEN_LIGHTINGDIFFUSE
	local A_VERTEX = K.Q3ALPHAGEN_VERTEX or Q3ALPHAGEN_VERTEX
	local lightmaplayer, rgbgenvertexlayer, rgbgendiffuselayer = -1, -1, -1
	for i = 0, shader.numlayers - 1 do
		local l = layers[i + 1]
		if
			l.texturename ~= nil
			and type(l.texturename[1]) == "string"
			and string.lower(l.texturename[1]) == "$lightmap"
		then
			lightmaplayer = i
		end
		if l.rgbgen and l.rgbgen.rgbgen == RGB_VERTEX then
			rgbgenvertexlayer = i
		end
		if l.rgbgen and l.rgbgen.rgbgen == RGB_DIFFUSE then
			rgbgendiffuselayer = i
		end
	end
	local l0, l1 = layers[1], layers[2]
	local materiallayer
	-- (terrain blend: materiallayer 1; $lightmap first: materiallayer 1 too; C has the two branches separately)
	if
		lightmaplayer == 0
		or shader.numlayers >= 2
			and l1.alphagen
			and l1.alphagen.alphagen == A_VERTEX
			and (l0.blendfunc[1] == GL_ONE and l0.blendfunc[2] == GL_ZERO and not l0.alphatest)
			and ((l1.blendfunc[1] == GL_SRC_ALPHA and l1.blendfunc[2] == GL_ONE_MINUS_SRC_ALPHA) or (l1.blendfunc[1] == GL_ONE and l1.blendfunc[2] == GL_ZERO and l1.alphatest))
	then
		materiallayer = 1
	elseif lightmaplayer >= 1 then
		materiallayer = lightmaplayer - 1
	elseif rgbgenvertexlayer >= 0 then
		materiallayer = rgbgenvertexlayer
	elseif rgbgendiffuselayer >= 0 then
		materiallayer = rgbgendiffuselayer
	else
		materiallayer = 0
	end
	local l = layers[materiallayer + 1]
	if not l or not l.texturename or type(l.texturename[1]) ~= "string" then
		return nil
	end
	local n = l.texturename[1]
	if string.sub(n, 1, 1) == "$" then
		return nil
	end
	return n
end

--[[
	The Roblox image of texture_t `t` at `shadertime`: (image id or nil, the name looked up). A texture with a
	skin frame uses the frame's image; a missing frame (R_SkinFrame_LoadMissing) has none; a texture with no skin
	frame at all (loaded on a dedicated host) is resolved through its shader (see shaderMaterialName).
]]
function skins.textureImage(st: State, t: any, shadertime: number): (number?, string)
	local sf = skins.currentSkinFrame(t, shadertime)
	if sf then
		return sf.base, sf.basename
	end
	local name: string = t.name or ""
	local hit = st.fallback[name]
	if hit == nil then
		local mat = if name ~= "" then shaderMaterialName(st, name) else nil
		local img = if mat then skins.findImage(st, mat) else nil
		hit = img or false
		st.fallback[name] = hit
		if not img and not st.missingnames[name] then
			st.missingnames[name] = true
			st.nmissing += 1
		end
	end
	if hit == false then
		return nil, name
	end
	return (hit :: Image).id, name
end

-- surfaces a texture's flags say are never drawn in the base pass (gl_rmain.c R_DrawSurfaces / the
-- `currentmaterialflags & flagsmask` test of R_DrawTextureSurfaceList with flagsmask MATERIALFLAG_WALL: sky
-- surfaces go to the sky pass, NODRAW ones nowhere)
function skins.drawnInBasePass(flags: number): boolean
	return band(flags, 0x00000040) ~= 0 and band(flags, MATERIALFLAG_NODRAW) == 0
end

return skins
