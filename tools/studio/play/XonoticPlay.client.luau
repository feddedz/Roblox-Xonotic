--!strict
-- Play-button entry (studio-play.project.json): runs the whole game (server + client in one VM, as
-- tools/studio/clientview does in edit mode) on the Roblox CLIENT, with keyboard / mouse and sound on.
-- A test rig, not the shipped architecture (that is server + clients over platform/net).
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Run = (require :: any)(ReplicatedStorage:WaitForChild("ClientView"):WaitForChild("Run"))
Run.start({ input = true })
