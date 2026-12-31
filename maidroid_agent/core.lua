------------------------------------------------------------
-- Copyright (c) 2026 tacigar. All rights reserved.
-- https://github.com/tacigar/maidroid
------------------------------------------------------------

local CORE_NAME = "maidroid_agent:core"

-- jobs of a maidroid are done one by one. self.agent_jobs[1] is the current one.
-- job = {id = string, op = string, args = table, reply = function(result)}

local function finish_job(self, result)
	table.remove(self.agent_jobs, 1).reply(result)
end

local function cancel_all(self, reason)
	local jobs = self.agent_jobs or {}
	self.agent_jobs = {}
	for _, job in ipairs(jobs) do
		job.reply{error = reason}
	end
end

local function stand_still(self)
	self.object:set_velocity{x = 0, y = self.object:get_velocity().y, z = 0}
	self:set_animation(maidroid.animation_frames.STAND)
end

local function on_start(self)
	self.agent_jobs = self.agent_jobs or {}
	self.object:set_acceleration{x = 0, y = -10, z = 0}
	stand_still(self)
end

local function on_pause(self)
	cancel_all(self, "the maidroid was paused, or the owner left")
	stand_still(self)
end

local function on_stop(self)
	cancel_all(self, "the agent core was removed")
	stand_still(self)
end

local function on_step(self, dtime)
	local job = self.agent_jobs[1]
	if not job then
		return
	end

	local action = maidroid_agent.actions[job.op]
	local ok, result
	if job.started then
		ok, result = pcall(action.step, self, job, dtime)
	else
		job.started = true
		ok, result = pcall(action.start, self, job)
	end

	if not ok then -- a mistake of an agent must not stop the game.
		minetest.log("error", "[maidroid_agent] " .. job.op .. ": " .. tostring(result))
		stand_still(self)
		result = {error = "internal error, see the log of the game"}
	end
	-- the action may have removed the job, for example by unloading the maidroid.
	if result and self.agent_jobs[1] == job then
		finish_job(self, result)
	end
end

maidroid.register_core(CORE_NAME, {
	description      = "maidroid core : agent",
	inventory_image  = "maidroid_agent_core.png",
	on_start         = on_start,
	on_stop          = on_stop,
	on_resume        = on_start,
	on_pause         = on_pause,
	on_step          = on_step,
})

minetest.register_craft{
	type = "shapeless",
	output = CORE_NAME,
	recipe = {"maidroid_core:empty", "default:mese_crystal"},
}

---------------------------------------------------------------------

-- get_maidroids returns loaded maidroids that have the agent core.
local function get_maidroids()
	local maidroids = {}
	for _, entity in pairs(minetest.luaentities) do
		if maidroid.is_maidroid(entity.name) and entity.object:get_pos()
		and entity:get_core_name() == CORE_NAME then
			maidroids[#maidroids + 1] = entity
		end
	end
	return maidroids
end

local function get_status(self)
	if self.pause then
		return "paused"
	elseif not self:get_owner() then
		return "owner offline"
	elseif not self.running then
		return "starting"
	end
	return #self.agent_jobs > 0 and "busy" or "ready"
end

local function list_maids()
	local list = {}
	for _, self in ipairs(get_maidroids()) do
		local pos = self.object:get_pos()
		list[#list + 1] = {
			id = self.inventory_name,
			name = self:is_named() and self.nametag or nil,
			owner = self.owner_name,
			status = get_status(self),
			pos = {math.floor(pos.x + 0.5), math.floor(pos.y + 0.5), math.floor(pos.z + 0.5)},
		}
	end
	if #list == 0 then
		return {error = "no loaded maidroid has the agent core"}
	end
	return {maids = list}
end

-- find_maidroid finds a maidroid by the ID or the name. It can be omitted if
-- there is only one.
local function find_maidroid(key)
	local found = {}
	for _, self in ipairs(get_maidroids()) do
		if self.inventory_name == key then
			return self
		elseif key == nil or self.nametag == key then
			found[#found + 1] = self
		end
	end
	if #found == 1 then
		return found[1]
	elseif #found == 0 then
		return nil, "no such maidroid, see list_maids"
	end
	return nil, "there are several maidroids, give the id from list_maids as maid"
end

-- jobs that aren't finished yet, by the ID.
local active_jobs = {}

-- maidroid_agent.execute executes a command, and calls reply(result) once.
function maidroid_agent.execute(command, reply)
	local args = type(command.args) == "table" and command.args or {}
	if command.op == "list_maids" then
		return reply(list_maids())
	elseif not maidroid_agent.actions[command.op] then
		return reply{error = "unknown command"}
	end

	local self, err = find_maidroid(args.maid)
	if not self then
		return reply{error = err}
	end
	local status = get_status(self)
	if status ~= "ready" and status ~= "busy" then
		return reply{error = "the maidroid can't work: " .. status}
	end

	local job = {id = command.id, op = command.op, args = args}
	active_jobs[job.id] = {self = self, job = job}
	job.reply = function(result)
		active_jobs[job.id] = nil
		reply(result)
	end
	table.insert(self.agent_jobs, job)
end

-- maidroid_agent.cancel stops a job that nobody waits for any more.
function maidroid_agent.cancel(id)
	local active = active_jobs[id]
	if not active then
		return
	end
	for i, job in ipairs(active.self.agent_jobs) do
		if job == active.job then
			table.remove(active.self.agent_jobs, i)
			if job.started and active.self.object:get_pos() then
				stand_still(active.self)
			end
			break
		end
	end
	active.job.reply{error = "canceled"}
end

-- cores aren't told that the maidroid was unloaded, captured or killed.
minetest.register_globalstep(function()
	for _, active in pairs(table.copy(active_jobs)) do
		if not active.self.object:get_pos() then
			cancel_all(active.self, "the maidroid was unloaded, captured or killed")
		end
	end
end)
