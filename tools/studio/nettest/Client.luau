--!strict
--[[
	Debug tool (not part of the port, not the ported client): the client half of the platform/net Studio harness.
	StarterPlayerScripts.NetTestClient calls start(): engine/lhnet.luau (the client's own copy) gets the client end of
	platform/net as lhnet.backend, an INET4 socket is opened through LHNET_OpenSocket_Connectionless, and
	SignonClient.luau (the scripted client tests/integration/platform_net_signon.test.luau checks under Lune) signs
	on to 10.0.0.1:26000 and sends clc_move every Heartbeat once in game (no clc_ackframe: this client does not
	parse svc_entities). Retries getchallenge / connect every 2 s, so it may start before the server has booted.
	Attributes of Workspace.NetTestClient (a client-side Folder; not replicated): State, ChallengeOk, Accepted,
	ServerinfoBytes, Signon, Packets, MaxPacket, Datagrams, DatagramsPerSecond, InGameDatagrams, DroppedDatagrams,
	Reliables, Resends, Moves, ServerTime, FiresIn, FiresOut, Malformed, Expired, LastError.
]]
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Client = {}

local conn: RBXScriptConnection? = nil
Client.running = false
Client.client = nil :: any

local function req(inst: Instance?): any
	return (require :: any)(inst)
end

function Client.stop()
	if conn then
		conn:Disconnect()
		conn = nil
	end
	Client.running = false
end

function Client.start()
	if Client.running then
		return
	end
	Client.running = true
	local folder = workspace:FindFirstChild("NetTestClient") or Instance.new("Folder")
	folder.Name = "NetTestClient"
	folder.Parent = workspace
	folder:SetAttribute("State", "starting")
	local ok, err = xpcall(function()
		local xonotic = ReplicatedStorage:WaitForChild("Xonotic")
		local lhnet = req(xonotic:WaitForChild("engine"):WaitForChild("lhnet"))
		local netmod = xonotic:WaitForChild("platform"):WaitForChild("net")
		local net = req(netmod)
		local SignonClient = req((script.Parent :: Instance):WaitForChild("SignonClient"))
		folder:SetAttribute("State", "waiting for XonoticNet")
		local endpoint = net.install(lhnet, req(netmod:WaitForChild("roblox"))())
		lhnet.LHNET_Init()
		local local4 = lhnet.LHNETADDRESS_New()
		lhnet.LHNETADDRESS_FromPort(local4, lhnet.LHNETADDRESSTYPE_INET4, 0)
		local sock = lhnet.LHNET_OpenSocket_Connectionless(local4)
		if not sock then
			error("LHNET_OpenSocket_Connectionless failed")
		end
		local svaddr = lhnet.LHNETADDRESS_New()
		lhnet.LHNETADDRESS_FromString(svaddr, net.SERVER_IP .. ":26000", 26000)
		local from = lhnet.LHNETADDRESS_New()
		local client = SignonClient.new({
			io = {
				write = function(b: buffer, n: number): number
					return lhnet.LHNET_Write(sock, b, n, svaddr)
				end,
				read = function(b: buffer, maxlen: number): number
					while true do
						local n = lhnet.LHNET_Read(sock, b, maxlen, from)
						if n <= 0 or lhnet.LHNETADDRESS_Compare(from, svaddr) == 0 then
							return n
						end
					end
				end,
			},
			clock = os.clock,
			name = "nettest",
		})
		Client.client = client
		local st = client.stats
		local lastpub, lastdatagrams = os.clock(), 0
		conn = RunService.Heartbeat:Connect(function()
			if not Client.running then
				return
			end
			local okf, e = pcall(client.step)
			if not okf then
				st.lastError = string.sub(tostring(e), 1, 500)
			end
			local now = os.clock()
			if now - lastpub >= 0.5 then
				folder:SetAttribute("State", st.state)
				folder:SetAttribute("ChallengeOk", st.challengeOk)
				folder:SetAttribute("Accepted", st.accepted)
				folder:SetAttribute("ServerinfoBytes", st.serverinfoBytes)
				folder:SetAttribute("Signon", st.signon)
				folder:SetAttribute("Packets", st.packets)
				folder:SetAttribute("MaxPacket", st.maxpacket)
				folder:SetAttribute("Datagrams", st.datagrams)
				folder:SetAttribute("DatagramsPerSecond", (st.datagrams - lastdatagrams) / (now - lastpub))
				folder:SetAttribute("InGameDatagrams", st.ingameDatagrams)
				folder:SetAttribute("DroppedDatagrams", st.droppedDatagrams)
				folder:SetAttribute("Reliables", st.reliables)
				folder:SetAttribute("Resends", st.resends)
				folder:SetAttribute("Moves", st.moves)
				folder:SetAttribute("ServerTime", st.servertime)
				folder:SetAttribute("FiresIn", endpoint.stats.firesIn)
				folder:SetAttribute("FiresOut", endpoint.stats.firesOut)
				folder:SetAttribute("Malformed", endpoint.stats.malformed)
				folder:SetAttribute("Expired", endpoint.stats.expired)
				folder:SetAttribute("LastError", st.lastError)
				lastpub, lastdatagrams = now, st.datagrams
			end
		end)
	end, debug.traceback)
	if not ok then
		folder:SetAttribute("State", "stopped on an error")
		folder:SetAttribute("LastError", string.sub(tostring(err), 1, 1500))
		Client.running = false
	end
end

return Client
