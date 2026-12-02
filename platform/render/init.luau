--!strict
--[[
	platform/render: the Roblox backend replacing DarkPlaces' OpenGL renderer (gl_backend.c, gl_rmain.c, gl_rsurf.c,
	gl_textures.c, r_sprites.c, vid_*.c) for the 3D scene. The 2D drawing (DrawQ_*) is platform/render/draw2d.luau.
	Only OS-facing code lives here; the engine calls it through the hooks its C counterpart calls (see
	docs/subsystems/platform.md). Submodules: coords (Quake -> Roblox space, the one stud constant, D-008), skins
	(skin frames and texture images), meshdata (model surfaces -> plain mesh arrays, batching, chunking), scene
	(instances: world, entities, camera, counters).

	    local render = require(platform.render)
	    local backend = render.install({
	        engine = function(name) return <engine module or nil> end,   -- e.g. "model_shared", "clvm_cmds"
	        roblox = { workspace = workspace, AssetService = ..., Instance = Instance, CFrame = CFrame,
	                   Vector3 = Vector3, Vector2 = Vector2, Color3 = Color3, Content = Content, Enum = Enum },
	        textures = require(platform.render.texture_assets),
	        spawn = task.spawn, yield = task.wait (optional), clock = os.clock,
	    })

	Hooks set by install (nil engine modules are skipped):
	  engine/render.luau      render.backend.R_RenderView(r_refdef) (the GL part of gl_rmain.c R_RenderView),
	                          R_RenderScene (overlay views: NOT YET PORTED), R_NewMap(worldmodel), R_SkinFrame_*,
	                          R_GetCubemap, R_RTLight_Update / R_DecalSystem_Reset / R_HDR_UpdateIrisAdaptation (NOT
	                          YET PORTED), R_AnimCache_ClearCache / R_Textures_Frame / R_FrameData_NewFrame /
	                          R_BufferData_NewFrame (no-ops: GL resource work). The 2D hooks (R_ClearScreen,
	                          R_Mesh_Start / Finish, VID_Finish, Draw_Frame) are platform/render/draw2d.luau's.
	  engine/clvm_cmds.luau   hooks.R_SkinFrame_*, R_GetCubemap; hooks.R_RenderView only when engine/render.luau is
	                          missing (else render.InstallHooks routes VM_CL_R_RenderScene through the engine)
	  engine/model_shared.luau R_SkinFrame_LoadExternal / R_SkinFrame_LoadMissing / R_GetCubemap (the model loaders)
	  engine/model_sprite.luau R_SkinFrame_LoadInternalBGRA (NOT YET PORTED: returns nil)
	  engine/client.luau      client.renderer_available = true (the loaders' cls.state != ca_dedicated branches run)
	R_RenderView reads r_refdef: view.matrix (camera -> world), view.frustum_y, view.isoverlay, scene.worldmodel,
	scene.entities[1 .. numentities] (entity_render_t: model, matrix, frameblend, skeleton, skinnum, alpha,
	colormod, flags, shadertime), scene.time. Without an argument it reads render.r_refdef (else clvm_cmds.r_refdef()).

	VISUAL GAPS (each logs `NOT YET PORTED: <name>` once when it is reached):
	  * lightmaps (M1-LMAP open): flat light; the hook point is in scene.buildWorld. Dynamic lights
	    (R_RTLight_Update, r_refdef.scene.lights), shadows: not drawn. Models: the engine's per-entity light
	    (cl_main.c CL_UpdateEntityShading: render_modellight_ambient / diffuse / lightdir, from R_CompleteLightPoint,
	    which has no light grid yet) is NOT used: models are lit like the world, by the place's flat Roblox light
	    (the harness sets Lighting.Ambient); only colormod reaches them (vertex colour). Left for when the world's
	    light exists: modellight ambient + diffuse * the normal's angle to lightdir as vertex colour, fullbright
	    (MATERIALFLAG_FULLBRIGHT / !RENDER_LIGHT) unlit, specular and glow (_gloss / _glow images, glowmod).
	  * sky, fog, particles, decals, beams / polygons (vmpolygons), view blends / flashes, bloom / HDR,
	    reflections / refraction / water shaders, cubemap reflections, glow / gloss / normal maps (the image ids are
	    kept in the skin frames), shader stages beyond the base texture (tcMod, rgbGen, deforms, extra passes),
	    colormapped pants / shirt colours.
	  * blending: additive (MATERIALFLAG_ADD, RENDER_ADDITIVE, EF_ADDITIVE) and custom blend functions are drawn as
	    plain alpha blending; alpha test is drawn as alpha blending; alpha JPEG textures (separate _alpha image)
	    are opaque; hasalpha of TGA / PNG images is not known (no pixels).
	  * RENDER_NODEPTHTEST / short depth range (view models can clip into walls), depth sorting is Roblox's.
	  * colormod: vertex colour of a private mesh, clamped to 0..1 (overbright colormod is lost); glowmod not
	    drawn.
	  * sprites: one Decal on a thin Part, the highest-lerp frame only (no crossfade of frame blends); embedded
	    sprite / MDL skin pixels (R_SkinFrame_LoadInternal*) have no image; SPR_LABEL pixel snapping and sprite
	    tracking (r_track_sprites) not done.
	  * animated meshes: vertex positions follow the engine exactly; normals stay those of the first pose.
	  * the viewport (r_refdef.view.x / y / width / height) and frustum_x: Roblox draws full window with its own
	    aspect; vertical fov above 120 degrees is clamped (G-006); overlay views (isoverlay) are not drawn.
	Measured in Studio (2026-12-01): Roblox draws the counter-clockwise side of EditableMesh triangles (DarkPlaces
	shows the clockwise side: scene.FLIP_WINDING), a MeshPart's texture is multiplied by the face's vertex colour,
	meshes without colours use white defaults. Still to measure ([needs Studio]): Decal orientation on the Back
	face (sprites), how many animated vertices per frame are affordable (AnimatedVertices, FrameMs;
	backend.scene.maxAnimatedVertices caps it).
]]
local coords = require("@self/coords")
local meshdata = require("@self/meshdata")
local scene = require("@self/scene")
local skins = require("@self/skins")

local M = {}

M.coords = coords
M.meshdata = meshdata
M.scene = scene
M.skins = skins

export type Backend = {
	skins: skins.State,
	scene: scene.State,
	R_RenderView: (refdef: any?) -> (),
	R_NewMap: (worldmodel: any) -> (),
	R_SkinFrame_LoadExternal: (name: string, textureflags: number, complain: boolean) -> any,
	R_SkinFrame_LoadMissing: () -> any,
	R_SkinFrame_FindNextByName: (last: any, name: string) -> any,
	R_SkinFrame_MarkUsed: (sf: any) -> (),
	R_GetCubemap: (name: string) -> any,
	notported: (string) -> (),
	seen: { [string]: boolean },
}

local CVARS = {
	"chase_active",
	"r_drawviewmodel",
	"r_drawexteriormodel",
	"r_labelsprites_scale",
	"vid_conwidth",
	"vid_conheight",
}

function M.install(env: any): Backend
	local function eng(name: string): any
		local ok, m = pcall(env.engine, name)
		return if ok then m else nil
	end
	local seen: { [string]: boolean } = {}
	local log = env.log or print
	local function notported(what: string)
		if not seen[what] then
			seen[what] = true
			log("NOT YET PORTED: " .. what)
		end
	end
	local env2 = {
		roblox = env.roblox,
		spawn = env.spawn or function(f: () -> ())
			f()
		end,
		yield = env.yield,
		clock = env.clock or os.clock,
	}
	local sk = skins.new(env.textures or {}, notported)
	local model_shared = eng("model_shared")
	if model_shared then
		sk.lookupShader = function(name: string): any
			local ok, s = pcall(model_shared.Mod_LookupQ3Shader, name)
			return if ok then s else nil
		end
		local RG, AG = model_shared.Q3RGBGEN, model_shared.Q3ALPHAGEN
		if RG and AG then
			sk.shaderconst = {
				Q3RGBGEN_VERTEX = RG.VERTEX,
				Q3RGBGEN_LIGHTINGDIFFUSE = RG.LIGHTINGDIFFUSE,
				Q3ALPHAGEN_VERTEX = AG.VERTEX,
			}
		end
	end
	local sc = scene.new(env2, sk, notported)
	local cvar = eng("cvar")
	local clvm = eng("clvm_cmds")
	local csprogs = eng("csprogs")
	local client = eng("client")

	local function cvars(): { [string]: number }
		local out: { [string]: number } = {}
		if cvar and cvar.Cvar_FindVar then
			for _, n in CVARS do
				local v = cvar.Cvar_FindVar(n)
				if v then
					out[n] = v.value
				end
			end
		end
		return out
	end
	local function currentRefdef(): any
		local rm = eng("render")
		if rm and rm.r_refdef then
			return rm.r_refdef
		end
		if clvm and clvm.r_refdef then
			return clvm.r_refdef()
		end
		return csprogs and csprogs.r_refdef
	end

	local b: Backend = {} :: any
	b.skins = sk
	b.scene = sc
	b.seen = seen
	b.notported = notported
	-- gl_rmain.c R_RenderView
	b.R_RenderView = function(refdef: any?)
		local r = refdef or currentRefdef()
		if not r then
			return
		end
		local s = r.scene or {}
		local cl = client and client.cl
		if s.worldmodel == nil and cl then
			-- (r_refdef.scene.worldmodel is cl.worldmodel: CL_UpdateWorld / the engine scene path sets it)
			s.worldmodel = cl.worldmodel
		end
		local t = s.time or (cl and cl.time) or 0
		local ok, err = pcall(scene.renderView, sc, r, cvars(), t)
		if not ok then
			sc.root:SetAttribute("Error", string.sub(tostring(err), 1, 1500))
			error(err, 0)
		end
		if (r.scene and r.scene.numlights or 0) > 0 then
			notported("dynamic lights (r_refdef.scene.lights)")
		end
	end
	-- gl_rmain.c R_NewMap (the world's static meshes; yields between texture batches when env.yield is given)
	-- (built in env.spawn: CreateMeshPartAsync yields, the engine frame that calls R_NewMap must not)
	b.R_NewMap = function(worldmodel: any)
		env2.spawn(function()
			local ok, err = pcall(scene.buildWorld, sc, worldmodel)
			if not ok then
				sc.worldbuilding = false
				sc.root:SetAttribute("Error", "world: " .. string.sub(tostring(err), 1, 1500))
			end
		end)
	end
	b.R_SkinFrame_LoadExternal = function(name: string, textureflags: number, complain: boolean): any
		return skins.LoadExternal(sk, name, textureflags, complain)
	end
	b.R_SkinFrame_LoadMissing = function(): any
		return skins.LoadMissing(sk)
	end
	b.R_SkinFrame_FindNextByName = function(last: any, name: string): any
		return skins.FindNextByName(sk, last, name)
	end
	b.R_SkinFrame_MarkUsed = function(sf: any)
		skins.MarkUsed(sk, sf)
	end
	-- gl_rmain.c R_GetCubemap: cubemaps are not drawn (reflections / light filters)
	b.R_GetCubemap = function(name: string): any
		notported("cubemaps (R_GetCubemap " .. tostring(name) .. ")")
		return nil
	end

	-- gl_rmain.c R_RenderScene of an overlay view (view.isoverlay): not drawn
	local function overlay(_r: any)
		notported("overlay views (R_RenderScene with r_refdef.view.isoverlay)")
	end
	local function nop() end
	-- the GL-only work of the engine's frame path that has nothing to do here (frame data / buffer pools, the
	-- animation cache, texture purging, depth clear)
	local backendfns: { [string]: any } = {
		R_RenderView = b.R_RenderView,
		R_RenderScene = overlay,
		R_NewMap = b.R_NewMap,
		R_SkinFrame_LoadExternal = b.R_SkinFrame_LoadExternal,
		R_SkinFrame_LoadMissing = b.R_SkinFrame_LoadMissing,
		R_SkinFrame_FindNextByName = b.R_SkinFrame_FindNextByName,
		R_SkinFrame_MarkUsed = b.R_SkinFrame_MarkUsed,
		R_GetCubemap = b.R_GetCubemap,
		R_AnimCache_ClearCache = nop, -- (meshes keep their own pose keys: scene.luau)
		R_Textures_Frame = nop,
		R_FrameData_NewFrame = nop,
		R_BufferData_NewFrame = nop,
		R_DecalSystem_Reset = function(_d: any)
			notported("decals (R_DecalSystem_Reset)")
		end,
		R_RTLight_Update = function()
			notported("dynamic lights (R_RTLight_Update)")
		end,
		R_HDR_UpdateIrisAdaptation = function()
			notported("HDR iris adaptation (R_HDR_UpdateIrisAdaptation)")
		end,
	}
	-- engine/render.luau (the engine scene path, gl_rmain.c R_RenderView up to the GL work): the backend hooks by
	-- C name. Its own R_RenderView answers clvm_cmds.hooks.R_RenderView (render.InstallHooks), so the CSQC
	-- renderscene builtin goes through the engine's decisions first.
	local render = eng("render")
	if render then
		render.backend = render.backend or {}
		for n, f in backendfns do
			render.backend[n] = f
		end
	end
	if clvm and clvm.hooks then
		local h = clvm.hooks
		if not render then
			-- (no engine scene path: VM_CL_R_RenderScene draws r_refdef directly)
			h.R_RenderView = function()
				b.R_RenderView(nil)
			end
			if h.R_RTLight_Update == nil then
				h.R_RTLight_Update = backendfns.R_RTLight_Update
			end
		end
		h.R_SkinFrame_LoadExternal = b.R_SkinFrame_LoadExternal
		h.R_SkinFrame_FindNextByName = b.R_SkinFrame_FindNextByName
		h.R_SkinFrame_MarkUsed = b.R_SkinFrame_MarkUsed
		h.R_GetCubemap = b.R_GetCubemap
	end
	if model_shared then
		model_shared.R_SkinFrame_LoadExternal = b.R_SkinFrame_LoadExternal
		model_shared.R_SkinFrame_LoadMissing = b.R_SkinFrame_LoadMissing
		model_shared.R_GetCubemap = b.R_GetCubemap
	end
	local model_sprite = eng("model_sprite")
	if model_sprite then
		model_sprite.R_SkinFrame_LoadInternalBGRA = function(name: string): any
			notported(
				"R_SkinFrame_LoadInternalBGRA (sprite frames embedded in .spr files, e.g. " .. tostring(name) .. ")"
			)
			return nil
		end
	end
	if client then
		client.renderer_available = true
		if client.CL_StateChanged then
			client.CL_StateChanged()
		end
	end
	return b
end

return M
