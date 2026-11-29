--!strict
-- studio-nettest.project.json: starts the server half of the platform/net harness (tools/studio/nettest/Server.luau)
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Server = (require :: any)(ReplicatedStorage:WaitForChild("NetTest"):WaitForChild("Server"))
Server.start()
