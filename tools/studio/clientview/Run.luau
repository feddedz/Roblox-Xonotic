--!strict
--[[
	Debug harness (not part of the port): the ported server AND the ported client in one VM inside Roblox Studio,
	the client's 3D view drawn by platform/render (the real backend, not a debug view).
	Place: studio-clientview.project.json (rojo build, open the .rbxl). In Studio, edit mode is enough; in the
	command bar:
	    require(game.ReplicatedStorage.ClientView.Run).start()
	    require(game.ReplicatedStorage.ClientView.Run).stop()
	Options: start({ map = "stormkeep", bots = 4, camera = true, maxAnimatedVertices = math.huge }).
	ClientMatch.luau boots (server, map, bots, CL_Init, connect local:1, signon) with yields; then every Heartbeat
	runs one host frame (server + client) and the screen update, which calls the backend's R_RenderView.
	Attributes of Workspace.XonoticScene:
	  Status, Error, BootSeconds, Frames, HostFrameMs (whole frame: server + client + backend, mean of 30),
	  AnimatedVerticesPerFrame (mean of 30 frames), and the backend's own counters (written each R_RenderView):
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

local function req(inst: Instance?): any
	return (require :: any)(inst)
end

function Run.stop()
	if conn then
		conn:Disconnect()
		conn = nil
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

function Run.start(opts: { map: string?, bots: number?, camera: boolean?, maxAnimatedVertices: number? }?)
	if Run.running then
		return
	end
	Run.running = true
	local root = script.Parent :: Instance
	local xonotic = ReplicatedStorage:FindFirstChild("Xonotic") :: Instance
	local engineFolder = xonotic:FindFirstChild("engine") :: Instance
	local platform = xonotic:FindFirstChild("platform") :: Instance
	local gamedata = ServerStorage:FindFirstChild("XonoticGame") :: Instance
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
				updateScreen = "self",
				onHostReady = function(engine: any)
					-- platform/render before the map loads: the model loaders get their skin frames from it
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
