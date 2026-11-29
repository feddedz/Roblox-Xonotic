--!strict
--[[
	DarkPlaces client.h (client_static_t cls, client_state_t cl), GPLv2 or later (see engine/cvar.luau).
]]
--[[
	The client state the ported client code reads and write: `client.cls` (kept across maps) and `client.cl`
	(wiped on every server change by CL_ClearState). SKELETON: fields are added with their users (cl_main.c,
	cl_parse.c, cl_input.c, protocol.c readers ...), with the C names and a client.h line reference.
	A module that needs a field which is not created here yet creates it on first use (as zeroed C memory) and
	its author lists it, so it can be moved here.
]]
local client = {}

-- cactive_t (client.h): the connection state of cls.state
client.ca_uninitialized, client.ca_dedicated, client.ca_disconnected, client.ca_connected = 0, 1, 2, 3

client.SIGNONS = 4 -- client.h: signon messages to receive before connected

-- client_static_t cls (client.h): a dedicated server keeps state = ca_dedicated
client.cls = { state = client.ca_dedicated, signon = 0 } :: any

-- client_state_t cl (client.h)
client.cl = {} :: any

return client
