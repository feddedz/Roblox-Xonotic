--!strict
--[[
	Debug tool (not part of the port): the server half of the platform/net Studio harness.
	Place: studio-nettest.project.json (rojo build, open the .rbxl, press Play). ServerScriptService.NetTestServer
	calls start(): platform/net (ReplicatedStorage.Xonotic.platform.net + .roblox) is installed as lhnet.backend
	FIRST (that creates ReplicatedStorage.XonoticNet, the UnreliableRemoteEvent clients wait for), then the bot
	match boots through tools/studio/botmatch/BotMatch.luau (time-sliced), so `map` binds 0.0.0.0:26000 on it, and
	BotMatch.frame(dt) runs on Heartbeat. Real players' test clients (Client.luau) connect as INET peers
	10.64.0.n:40000.
	Attributes of Workspace.NetTest: Status, Error, BootSeconds, Frames, FrameMs, Listening (the server socket
	addresses), Clients (network clients with a slot), ClientInfo ("slot address name begun" per client),
	FiresIn, FiresOut, BytesIn, BytesOut, DatagramsIn, DatagramsOut, Malformed, BudgetDrops, QueueDrops,
	Expired, NoSocket, Unroutable, SendErrors, Peers.
]]
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerStorage = game:GetService("ServerStorage")

local Server = {}

local conn: RBXScriptConnection? = nil
Server.running = false
Server.endpoint = nil :: any

local function req(inst: Instance?): any
	return (require :: any)(inst)
end

function Server.stop()
	if conn then
		conn:Disconnect()
		conn = nil
	end
	Server.running = false
end

function Server.start(opts: { map: string?, bots: number? }?)
	if Server.running then
		return
	end
	Server.running = true
	local folder = workspace:FindFirstChild("NetTest") or Instance.new("Folder")
	folder.Name = "NetTest"
	folder.Parent = workspace
	local xonotic = ReplicatedStorage:WaitForChild("Xonotic")
	local engine = xonotic:WaitForChild("engine")
	local platform = xonotic:WaitForChild("platform")
	local netmod = platform:WaitForChild("net")
	local function eng(name: string): any
		local inst: Instance? = engine
		for seg in string.gmatch(name, "[^/]+") do
			inst = (inst :: Instance):FindFirstChild(seg)
		end
		return req(inst)
	end
	local lhnet = eng("lhnet")
	local net = req(netmod)
	local endpoint = net.install(lhnet, req(netmod:WaitForChild("roblox"))())
	Server.endpoint = endpoint
	folder:SetAttribute("Status", "net installed")

	local function publishNet()
		local s = endpoint.stats
		folder:SetAttribute("FiresIn", s.firesIn)
		folder:SetAttribute("FiresOut", s.firesOut)
		folder:SetAttribute("BytesIn", s.bytesIn)
		folder:SetAttribute("BytesOut", s.bytesOut)
		folder:SetAttribute("DatagramsIn", s.datagramsIn)
		folder:SetAttribute("DatagramsOut", s.datagramsOut)
		folder:SetAttribute("Malformed", s.malformed)
		folder:SetAttribute("BudgetDrops", s.budgetDrops)
		folder:SetAttribute("QueueDrops", s.queueDrops)
		folder:SetAttribute("Expired", s.expired)
		folder:SetAttribute("NoSocket", s.noSocket)
		folder:SetAttribute("Unroutable", s.unroutable)
		folder:SetAttribute("SendErrors", s.sendErrors)
		folder:SetAttribute("Peers", s.peers)
	end

	task.spawn(function()
		local ok, err = xpcall(function()
			local t0 = os.clock()
			local botmatchFolder = ReplicatedStorage:WaitForChild("BotMatch")
			local BotMatch = req(botmatchFolder:FindFirstChild("BotMatch"))
			local gamedata = ServerStorage:WaitForChild("XonoticGame")
			BotMatch.onStatus = function(text: string)
				folder:SetAttribute("Status", text)
			end
			folder:SetAttribute("Status", "loading game data")
			task.wait()
			local vfs = req(gamedata:FindFirstChild("vfs"))
			task.wait()
			local progs = req(gamedata:FindFirstChild("progs"))
			task.wait()
			BotMatch.boot({
				engine = eng,
				progs = progs,
				vfs = vfs,
				yield = task.wait,
				clock = os.clock,
				map = if opts and opts.map then opts.map else "stormkeep",
				bots = if opts and opts.bots then opts.bots else 4,
			})
			folder:SetAttribute("BootSeconds", os.clock() - t0)
			local listening = {}
			for _, s in endpoint.sockets() do
				table.insert(listening, (if s.family == 2 then "0.0.0.0:" else "[::]:") .. tostring(s.port))
			end
			folder:SetAttribute("Listening", table.concat(listening, " "))
			folder:SetAttribute("Status", "running")
			local host_cmd = eng("host_cmd")
			local busy = false
			local total, n = 0, 0
			conn = RunService.Heartbeat:Connect(function(dt: number)
				if busy or not Server.running then
					return
				end
				busy = true
				local t1 = os.clock()
				local okf, e = xpcall(function()
					BotMatch.frame(math.min(dt, 0.1))
				end, debug.traceback)
				total += os.clock() - t1
				n += 1
				if n == 30 then
					folder:SetAttribute("FrameMs", total / n * 1000)
					folder:SetAttribute("Frames", BotMatch.frames)
					total, n = 0, 0
					local svs = host_cmd.svs :: any
					local count, info = 0, {}
					for i = 0, svs.maxclients - 1 do
						local c = svs.clients[i]
						if c and c.active and c.netconnection then
							count += 1
							table.insert(
								info,
								string.format(
									"%d %s %s %s",
									i,
									tostring(c.netconnection.address),
									tostring(c.name and c.name.str or ""),
									if c.begun then "begun" elseif c.spawned then "spawned" else "signon"
								)
							)
						end
					end
					folder:SetAttribute("Clients", count)
					folder:SetAttribute("ClientInfo", table.concat(info, "; "))
					publishNet()
				end
				busy = false
				if not okf then
					folder:SetAttribute("Error", string.sub(tostring(e), 1, 1500))
					folder:SetAttribute("Status", "stopped on an error")
					Server.stop()
				end
			end)
		end, debug.traceback)
		if not ok then
			folder:SetAttribute("Error", string.sub(tostring(err), 1, 1500))
			folder:SetAttribute("Status", "stopped on an error")
			publishNet()
			Server.running = false
		end
	end)
end

return Server
