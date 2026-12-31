------------------------------------------------------------
-- Copyright (c) 2026 tacigar. All rights reserved.
-- https://github.com/tacigar/maidroid
------------------------------------------------------------

maidroid_agent = {}

maidroid_agent.modname = "maidroid_agent"
maidroid_agent.modpath = minetest.get_modpath(maidroid_agent.modname)

-- the HTTP API is only given to the main scope of an allowed mod.
local http = minetest.request_http_api()

if http then
	dofile(maidroid_agent.modpath .. "/path.lua")
	dofile(maidroid_agent.modpath .. "/actions.lua")
	dofile(maidroid_agent.modpath .. "/core.lua")
	loadfile(maidroid_agent.modpath .. "/client.lua")(http)
else
	minetest.log("warning", "[maidroid_agent] disabled: add maidroid_agent to "
		.. "secure.http_mods (and use a build with cURL) to enable it.")
end
