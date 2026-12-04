--!strict
--[[
	Debug harness (not part of the port): the ported server AND the ported client in one VM inside Roblox Studio,
	the client's 3D view drawn by platform/render (the real backend, not a debug view).
	Place: studio-clientview.project.json (rojo build, open the .rbxl). In Studio, edit mode is enough; in the
	command bar:
	    require(game.ReplicatedStorage.ClientView.Run).start()
	    require(game.ReplicatedStorage.ClientView.Run).stop()
	Options: start({ map = "stormkeep", bots = 4, camera = true, maxAnimatedVertices = math.huge, input = false,
	spectate = false, composeAlpha = true }): input = true installs platform/input (keyboard / mouse play; the
	viewport must have focus, edit-mode shortcuts may take keys); spectate = true sets sv_spectate 1 (default 0: a
	playing first-person view); composeAlpha = false draws the particle font jpg without its _alpha image.
	Backends installed before Host_Init: platform/render (3D), platform/render/draw2d (HUD),
	platform/render/particles (particles and old decals into Workspace.XonoticScene.Particles; counters
	ParticlesAlive, ParticleQuads, ParticleMeshes, ParticleFrameMs) and platform/sound (engine/snd_main.luau's
	channels as Audio API voices under SoundService.XonoticAudio).
	ClientMatch.luau boots (backends, Host_Init with the client, map + bots, which connects, signon) with yields; then every Heartbeat
	runs one host frame (server + client: Host_Client_Frame's CL_UpdateScreen draws through both backends: the 3D
	scene into Workspace.XonoticScene, the HUD (platform/render/draw2d.luau) into StarterGui.XonoticHUD.Canvas).
	Attributes of Workspace.XonoticScene:
	  Status, Error, BootSeconds, Frames, HostFrameMs (whole frame: server + client + both backends, mean of 30),
	  AnimatedVerticesPerFrame, Draw2DPicsPerFrame, Draw2DGlyphsPerFrame, Draw2DFillsPerFrame, Draw2DStringsPerFrame,
	  Draw2DLinesPerFrame, Draw2DWritesPerFrame (GUI property writes) (means of 30 frames), and the 3D backend's own
	  counters (written each R_RenderView):
	  Entities, SceneEntities, MeshesBuilt, MeshRebuilds, AnimatedVertices, AnimatedVerticesTotal, FrameMs
	  (backend time of the last R_RenderView), WorldParts, MissingTextures, PendingParts, PooledParts,
	  MeshBudgetFailures, RenderViews.
]]
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerStorage = game:GetService("ServerStorage")
local AssetService = game:GetService("AssetService")

local Run = {}

local conn: RBXScriptConnection? = nil
Run.running = false
Run.backend = nil :: any
Run.draw2d = nil :: any
Run.input = nil :: any
Run.particles = nil :: any
Run.sound = nil :: any

local function req(inst: Instance?): any
	return (require :: any)(inst)
end

function Run.stop()
	if conn then
		conn:Disconnect()
		conn = nil
	end
	if Run.input then
		Run.input.disconnect()
		Run.input = nil
	end
	Run.running = false
end

local function statusFolder(): Folder
	local f = workspace:FindFirstChild("XonoticScene")
	if not f then
		f = Instance.new("Folder")
		f.Name = "XonoticScene"
		f.Parent = workspace
	end
	return f :: Folder
end

function Run.start(opts: {
	map: string?,
	bots: number?,
	camera: boolean?,
	maxAnimatedVertices: number?,
	input: boolean?,
	spectate: boolean?,
	composeAlpha: boolean?,
}?)
	if Run.running then
		return
	end
	Run.running = true
	local root = script.Parent :: Instance
	local xonotic = ReplicatedStorage:FindFirstChild("Xonotic") :: Instance
	local engineFolder = xonotic:FindFirstChild("engine") :: Instance
	local platform = xonotic:FindFirstChild("platform") :: Instance
	-- game data: ServerStorage in the edit-mode place, ReplicatedStorage in the Play-button place
	-- (studio-play.project.json: everything runs on the client there, so the data must replicate to it)
	local gamedata = (
		ReplicatedStorage:FindFirstChild("XonoticGame") or ServerStorage:FindFirstChild("XonoticGame")
	) :: Instance
	local function eng(name: string): any
		local inst: Instance? = engineFolder
		for seg in string.gmatch(name, "[^/]+") do
			inst = if inst then inst:FindFirstChild(seg) else nil
		end
		if not inst then
			error("engine module " .. name .. " is not in the place", 0)
		end
		return req(inst)
	end
	local ClientMatch = req(root:FindFirstChild("ClientMatch"))
	local renderModule = platform:FindFirstChild("render") :: Instance
	local inputModule = req(platform:FindFirstChild("input"))
	local folder = statusFolder()
	folder:SetAttribute("Error", nil)
	folder:SetAttribute("Status", "starting")

	task.spawn(function()
		local ok, err = xpcall(function()
			local t0 = os.clock()
			ClientMatch.onStatus = function(text: string)
				folder:SetAttribute("Status", text)
			end
			folder:SetAttribute("Status", "loading game data")
			task.wait()
			local vfs = req(gamedata:FindFirstChild("vfs"))
			task.wait()
			local progs = req(gamedata:FindFirstChild("progs"))
			task.wait()
			local csprogs = req(gamedata:FindFirstChild("csprogs"))
			task.wait()
			local render = req(renderModule)
			local textures = req(renderModule:FindFirstChild("texture_assets"))
			local draw2d = req(renderModule:FindFirstChild("draw2d"))
			local gamegen = xonotic:FindFirstChild("game") :: Instance
			local fonts = req(gamegen:FindFirstChild("fonts"))
			task.wait()
			local picsizes = req(gamegen:FindFirstChild("picsizes"))
			task.wait()
			local soundinfo = req(gamegen:FindFirstChild("soundinfo"))
			local soundFolder = platform:FindFirstChild("sound") :: Instance
			local soundModule = req(soundFolder)
			local audioAssets = req(soundFolder:FindFirstChild("audio_assets"))
			local particlesModule = req(renderModule:FindFirstChild("particles"))
			task.wait()
			local cam = workspace.CurrentCamera
			local vp = cam.ViewportSize
			ClientMatch.boot({
				engine = eng,
				progs = progs,
				csprogs = csprogs,
				vfs = vfs,
				yield = task.wait,
				clock = os.clock,
				map = if opts and opts.map then opts.map else "stormkeep",
				bots = if opts and opts.bots then opts.bots else 4,
				vidwidth = math.max(1, math.floor(vp.X)),
				vidheight = math.max(1, math.floor(vp.Y)),
				updateScreen = "host",
				spectate = opts ~= nil and opts.spectate == true,
				installBackends = function(engine: any)
					-- platform/render and draw2d before Host_Init: its CL_Init and the model loaders use them
					Run.backend = render.install({
						engine = function(n: string): any
							local okm, m = pcall(engine, n)
							return if okm then m else nil
						end,
						roblox = {
							workspace = workspace,
							AssetService = AssetService,
							Instance = Instance,
							CFrame = CFrame,
							Vector3 = Vector3,
							Vector2 = Vector2,
							Color3 = Color3,
							Content = Content,
							Enum = Enum,
						},
						textures = textures,
						spawn = task.spawn,
						yield = task.wait,
						clock = os.clock,
					})
					Run.backend.scene.drivecamera = not (opts and opts.camera == false)
					if opts and opts.maxAnimatedVertices then
						Run.backend.scene.maxAnimatedVertices = opts.maxAnimatedVertices
					end
					-- platform/render/particles (cl_particles' draw list -> dynamic EditableMeshes under
					-- XonoticScene.Particles; after render.install, which clears XonoticScene)
					Run.particles = particlesModule.install({
						engine = function(n: string): any
							local okm, m = pcall(engine, n)
							return if okm then m else nil
						end,
						roblox = {
							workspace = workspace,
							AssetService = AssetService,
							Instance = Instance,
							CFrame = CFrame,
							Vector3 = Vector3,
							Vector2 = Vector2,
							Color3 = Color3,
							Content = Content,
							Enum = Enum,
						},
						textures = textures,
						spawn = task.spawn,
						clock = os.clock,
						composeAlpha = not (opts and opts.composeAlpha == false),
					})
					-- platform/sound (engine/snd_main.luau's backend: the Audio API graph under SoundService.XonoticAudio)
					local oldaudio = game:GetService("SoundService"):FindFirstChild("XonoticAudio")
					if oldaudio then
						oldaudio:Destroy()
					end
					Run.sound = soundModule.install(soundModule.robloxEnv(soundinfo, audioAssets, {
						Instance = Instance,
						NumberRange = NumberRange,
						Enum = Enum,
						game = game,
					}))
					-- the 2D backend (platform/render/draw2d.luau): a full-window canvas in a ScreenGui under
					-- StarterGui (shown in the edit-mode viewport)
					-- (in a running client the gui must sit in the player's PlayerGui to be shown)
					local localplayer = if RunService:IsRunning() and RunService:IsClient()
						then game:GetService("Players").LocalPlayer
						else nil
					local StarterGui: Instance = if localplayer
						then localplayer:WaitForChild("PlayerGui")
						else game:GetService("StarterGui")
					local old = StarterGui:FindFirstChild("XonoticHUD")
					if old then
						old:Destroy()
					end
					local gui = Instance.new("ScreenGui")
					gui.Name = "XonoticHUD"
					gui.IgnoreGuiInset = true
					gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
					gui.ResetOnSpawn = false
					local canvas = Instance.new("Frame")
					canvas.Name = "Canvas"
					canvas.Size = UDim2.fromScale(1, 1)
					canvas.BackgroundTransparency = 1
					canvas.BorderSizePixel = 0
					canvas.Parent = gui
					gui.Parent = StarterGui
					Run.draw2d = draw2d.install({
						root = canvas,
						new = function(class: string): Instance
							return Instance.new(class)
						end,
						viewport = function(): (number, number)
							local s = canvas.AbsoluteSize
							return s.X, s.Y
						end,
						udim2 = UDim2.new,
						vector2 = Vector2.new,
						color3 = Color3.new,
						imageId = function(tex: any): string?
							local id = textures[tex.name]
							return if id then "rbxassetid://" .. tostring(id) else nil
						end,
						picsizes = picsizes,
						fonts = fonts,
						font = Font.fromEnum(Enum.Font.Gotham),
						log = print,
					})
				end,
				onHostReady = function(engine: any)
					if opts and opts.input then
						-- platform/input (opt-in): in Studio, UserInputService events only fire while the viewport has
						-- focus, and in EDIT mode keyboard input may go to Studio's own shortcuts (W / E / R tools, ...);
						-- off by default so the automated view runs untouched
						Run.input = inputModule.install({
							UserInputService = game:GetService("UserInputService"),
							Enum = Enum,
							keys = engine("keys"),
							vid_shared = engine("vid_shared"),
							clock = os.clock,
						})
					end
				end,
			})
			folder:SetAttribute("BootSeconds", os.clock() - t0)
			-- lightmaps are not drawn yet (M1-LMAP): flat light instead
			local Lighting = game:GetService("Lighting")
			Lighting.Ambient = Color3.fromRGB(200, 200, 200)
			Lighting.OutdoorAmbient = Color3.fromRGB(200, 200, 200)
			Lighting.GlobalShadows = false
			folder:SetAttribute("Status", "running")
			local busy = false
			local total, n = 0, 0
			local lastanim = 0
			local gl_draw = eng("gl_draw")
			local last2d = table.clone(gl_draw.stats)
			local lastwrites = Run.draw2d.writes
			conn = RunService.Heartbeat:Connect(function(dt: number)
				if busy or not Run.running then
					return
				end
				busy = true
				local t1 = os.clock()
				local okf, e = xpcall(function()
					local v = workspace.CurrentCamera.ViewportSize
					ClientMatch.vidwidth = math.max(1, math.floor(v.X))
					ClientMatch.vidheight = math.max(1, math.floor(v.Y))
					if Run.input then
						Run.input.step() -- key auto-repeat, mouse lock
					end
					ClientMatch.frame(math.min(dt, 0.1))
				end, debug.traceback)
				total += os.clock() - t1
				n += 1
				if n == 30 then
					folder:SetAttribute("HostFrameMs", total / n * 1000)
					folder:SetAttribute("Frames", ClientMatch.frames)
					local c = Run.backend.scene.counters
					folder:SetAttribute("AnimatedVerticesPerFrame", (c.AnimatedVerticesTotal - lastanim) / n)
					lastanim = c.AnimatedVerticesTotal
					-- the 2D side per frame: engine/gl_draw.luau's primitive counts and draw2d's property writes
					local st = gl_draw.stats
					folder:SetAttribute("Draw2DPicsPerFrame", (st.pics + st.rotpics - last2d.pics - last2d.rotpics) / n)
					folder:SetAttribute(
						"Draw2DGlyphsPerFrame",
						(st.glyphs + st.oldglyphs - last2d.glyphs - last2d.oldglyphs) / n
					)
					folder:SetAttribute("Draw2DFillsPerFrame", (st.fills - last2d.fills) / n)
					folder:SetAttribute("Draw2DStringsPerFrame", (st.strings - last2d.strings) / n)
					folder:SetAttribute("Draw2DLinesPerFrame", (st.lines - last2d.lines) / n)
					folder:SetAttribute("Draw2DWritesPerFrame", (Run.draw2d.writes - lastwrites) / n)
					last2d = table.clone(st)
					lastwrites = Run.draw2d.writes
					total, n = 0, 0
				end
				busy = false
				if not okf then
					folder:SetAttribute("Error", string.sub(tostring(e), 1, 1500))
					folder:SetAttribute("Status", "stopped on an error")
					Run.stop()
				end
			end)
		end, debug.traceback)
		if not ok then
			folder:SetAttribute("Error", string.sub(tostring(err), 1, 1500))
			folder:SetAttribute("Status", "stopped on an error")
			Run.running = false
		end
	end)
end

return Run
