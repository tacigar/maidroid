------------------------------------------------------------
-- Copyright (c) 2026 tacigar. All rights reserved.
-- https://github.com/tacigar/maidroid
------------------------------------------------------------

-- A mod can't listen for connections, so that this takes commands from the MCP
-- server by long polling.

local http = ...

local RETRY_INTERVAL = 2
local POLL_TIMEOUT = 30 -- longer than the time the MCP server holds a request.

local url = (minetest.settings:get("maidroid_agent_url") or "http://127.0.0.1:8765")
	:gsub("/+$", "")

-- lets the MCP server know that commands sent before are lost by a restart.
local session = tostring(math.random(1, 2 ^ 30)) .. "-" .. tostring(os.time())

local function send_result(id, result)
	http.fetch({
		url = url .. "/result",
		method = "POST",
		data = minetest.write_json{id = id, result = result},
		extra_headers = {"Content-Type: application/json"},
	}, function(response)
		if response.code ~= 200 then
			minetest.log("warning", "[maidroid_agent] couldn't send a result")
		end
	end)
end

local function handle(command)
	if type(command) ~= "table" or type(command.id) ~= "string" then
		return
	end
	if command.op == "cancel" then
		maidroid_agent.cancel(command.id)
	else
		maidroid_agent.execute(command, function(result)
			send_result(command.id, result)
		end)
	end
end

local is_connected = nil

local function set_connected(connected)
	if connected ~= is_connected then
		is_connected = connected
		minetest.log("action", "[maidroid_agent] "
			.. (connected and "connected to " or "waiting for ") .. url)
	end
end

local function poll()
	http.fetch({
		url = url .. "/poll?session=" .. session,
		timeout = POLL_TIMEOUT,
		quiet = true,
	}, function(response)
		if response.code == 200 or response.code == 204 then
			set_connected(true)
			if response.code == 200 then
				handle(minetest.parse_json(response.data))
			end
			poll()
		else
			set_connected(false)
			minetest.after(RETRY_INTERVAL, poll)
		end
	end)
end

minetest.after(0, poll)
