--!strict
--[[
	platform/net/roblox: the real env for platform/net (init.luau), the only file of platform/net that touches
	Roblox services. One UnreliableRemoteEvent, ReplicatedStorage.XonoticNet, carries every datagram chunk in
	both directions (no RemoteEvent is needed: UDP has no reliable channel; netconn does its own resends).
	The server creates the remote; the client waits for it.
	    local env = require(<platform.net.roblox>)()
	    require(<platform.net>).install(lhnet, env)
]]

local REMOTE_NAME = "XonoticNet"

return function(): any
	local RunService = game:GetService("RunService")
	local ReplicatedStorage = game:GetService("ReplicatedStorage")
	local isServer = RunService:IsServer()
	local remote: UnreliableRemoteEvent
	if isServer then
		local existing = ReplicatedStorage:FindFirstChild(REMOTE_NAME)
		if existing and existing:IsA("UnreliableRemoteEvent") then
			remote = existing
		else
			remote = Instance.new("UnreliableRemoteEvent")
			remote.Name = REMOTE_NAME
			remote.Parent = ReplicatedStorage
		end
	else
		remote = ReplicatedStorage:WaitForChild(REMOTE_NAME) :: UnreliableRemoteEvent
	end
	local env = {
		isServer = isServer,
		clock = os.clock,
		send = if isServer
			then function(peer: any, payload: buffer)
				remote:FireClient(peer :: Player, payload)
			end
			else function(_peer: any, payload: buffer)
				remote:FireServer(payload)
			end,
		listen = function(onPacket: (any, any) -> (), onPeerRemoved: (any) -> ()): () -> ()
			local conns: { RBXScriptConnection } = {}
			if isServer then
				table.insert(
					conns,
					remote.OnServerEvent:Connect(function(player: Player, payload: any)
						onPacket(player, payload)
					end)
				)
				table.insert(
					conns,
					game:GetService("Players").PlayerRemoving:Connect(function(player: Player)
						onPeerRemoved(player)
					end)
				)
			else
				table.insert(
					conns,
					remote.OnClientEvent:Connect(function(payload: any)
						onPacket(nil, payload)
					end)
				)
			end
			return function()
				for _, c in conns do
					c:Disconnect()
				end
			end
		end,
	}
	return env
end
