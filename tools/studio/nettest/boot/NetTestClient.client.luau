--!strict
-- studio-nettest.project.json: starts the client half of the platform/net harness (tools/studio/nettest/Client.luau)
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Client = (require :: any)(ReplicatedStorage:WaitForChild("NetTest"):WaitForChild("Client"))
Client.start()
