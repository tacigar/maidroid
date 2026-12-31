------------------------------------------------------------
-- Copyright (c) 2026 tacigar. All rights reserved.
-- https://github.com/tacigar/maidroid
------------------------------------------------------------

-- maidroid_agent.actions contains what an agent can order a maidroid to do.
-- start(self, job) and step(self, job, dtime) return a result to finish the job.
-- A result is a table that is sent to the agent, {error = ...} means a failure.
maidroid_agent.actions = {}
local actions = maidroid_agent.actions

local REACH = 4
local WALK_SPEED = 2
local JUMP_SPEED = 5
local FOOT = 0.375 -- distance from the origin of a maidroid to its foot.

local MAX_WALK_DISTANCE = 64
local MAX_WALK_TIME = 45
local STUCK_TIME = 3
local MAX_REPLANS = 3

local MAX_VIEW_RADIUS = 8
local MAX_FIND_RADIUS = 16
local MAX_LISTED_NODES = 250
local MAX_DIG_TIME = 30
local MAX_MESSAGE_LENGTH = 500

local NEIGHBORS = { -- the best place to put a node on comes first.
	{x = 0, y = -1, z = 0}, {x = 1, y = 0, z = 0}, {x = -1, y = 0, z = 0},
	{x = 0, y = 0, z = 1}, {x = 0, y = 0, z = -1}, {x = 0, y = 1, z = 0},
}

local function round_number(number)
	return math.floor(number * 10 + 0.5) / 10
end

-- to_array returns a compact form of a position for agents.
local function to_array(pos)
	return {round_number(pos.x), round_number(pos.y), round_number(pos.z)}
end

local function get_number(args, name, default, min, max)
	local value = args[name]
	if value == nil then
		value = default
	end
	if type(value) ~= "number" or value ~= value or value < min or value > max then
		return nil, ("%s must be a number from %d to %d"):format(name, min, max)
	end
	return value
end

-- get_target returns the node position given by the arguments x, y and z.
local function get_target(args)
	local pos = {}
	for _, axis in ipairs{"x", "y", "z"} do
		local value, err = get_number(args, axis, nil, -31000, 31000)
		if not value then
			return nil, err
		end
		pos[axis] = value
	end
	return vector.round(pos)
end

-- get_node_in_reach returns the target position and node if the maidroid can
-- operate it on behalf of the owner.
local function get_node_in_reach(self, args)
	local pos, err = get_target(args)
	if not pos then
		return nil, nil, err
	end
	local distance = vector.distance(self.object:get_pos(), pos)
	if distance > REACH then
		return nil, nil, ("too far: the distance is %.1f and the reach is %d, "
			.. "use move_to with a range first"):format(distance, REACH)
	end
	local node = minetest.get_node(pos)
	if node.name == "ignore" then
		return nil, nil, "the position isn't loaded"
	end
	if minetest.is_protected(pos, self.owner_name) then
		minetest.record_protection_violation(pos, self.owner_name)
		return nil, nil, "the position is protected"
	end
	return pos, node
end

local function stop_walking(self)
	self.object:set_velocity{x = 0, y = self.object:get_velocity().y, z = 0}
	self:set_animation(maidroid.animation_frames.STAND)
end

local function look_at(self, pos)
	local direction = vector.subtract(pos, self.object:get_pos())
	if math.abs(direction.x) > 0.01 or math.abs(direction.z) > 0.01 then
		self:set_yaw_by_direction(direction)
	end
end

-- is_exposed reports whether a node can be seen from somewhere, so that agents
-- can't find ores in the ground.
local function is_exposed(pos)
	for _, direction in ipairs(NEIGHBORS) do
		local name = minetest.get_node(vector.add(pos, direction)).name
		local def = minetest.registered_nodes[name]
		if def and name ~= "ignore" and def.drawtype ~= "normal" then
			return true
		end
	end
	return false
end

---------------------------------------------------------------------

local function get_items(self)
	local counts = {}
	for _, list_name in ipairs{"main", "wield_item"} do
		for _, stack in ipairs(self:get_inventory():get_list(list_name)) do
			if not stack:is_empty() then
				local name = stack:get_name()
				counts[name] = (counts[name] or 0) + stack:get_count()
			end
		end
	end
	return counts
end

local function get_nodes_around(center, radius)
	local positions = {}
	for x = -radius, radius do
		for y = -radius, radius do
			for z = -radius, radius do
				local pos = vector.offset(center, x, y, z)
				local name = minetest.get_node(pos).name
				if name ~= "air" and name ~= "ignore" then
					positions[#positions + 1] = pos
				end
			end
		end
	end
	return positions
end

-- list_nodes groups the nearest exposed nodes by the name.
local function list_nodes(center, positions)
	table.sort(positions, function(a, b)
		return vector.distance(center, a) < vector.distance(center, b)
	end)

	local nodes, count = {}, 0
	for _, pos in ipairs(positions) do
		if is_exposed(pos) then
			if count == MAX_LISTED_NODES then
				return nodes, true
			end
			count = count + 1
			local name = minetest.get_node(pos).name
			nodes[name] = nodes[name] or {}
			table.insert(nodes[name], {pos.x, pos.y, pos.z})
		end
	end
	return nodes, false
end

local function list_objects(self, radius)
	local objects = {}
	local pos = self.object:get_pos()
	for _, object in ipairs(minetest.get_objects_inside_radius(pos, radius)) do
		local entity = object:get_luaentity()
		local info
		if object:is_player() then
			info = {player = object:get_player_name()}
		elseif entity and entity.name == "__builtin:item" then
			info = {item = entity.itemstring}
		elseif entity and entity ~= self and entity.name ~= "maidroid:dummy_item" then
			info = {entity = entity.name}
		end
		if info then
			info.pos = to_array(object:get_pos())
			objects[#objects + 1] = info
		end
	end
	return #objects > 0 and objects or nil
end

actions.observe = {
	start = function(self, job)
		local find = job.args.find
		if find ~= nil and type(find) ~= "string" then
			return {error = "find must be a string"}
		end
		local radius, err = get_number(job.args, "radius", find and MAX_FIND_RADIUS or 4,
			1, find and MAX_FIND_RADIUS or MAX_VIEW_RADIUS)
		if not radius then
			return {error = err}
		end
		radius = math.floor(radius)

		local pos = self.object:get_pos()
		local center = vector.round(pos)
		local positions
		if find then
			positions = minetest.find_nodes_in_area(
				vector.offset(center, -radius, -radius, -radius),
				vector.offset(center, radius, radius, radius), find)
		else
			positions = get_nodes_around(center, radius)
		end
		local nodes, truncated = list_nodes(center, positions)

		return {
			pos = to_array(pos),
			owner = self.owner_name,
			owner_pos = to_array(self:get_owner():get_pos()),
			inventory = get_items(self),
			nodes = nodes,
			nodes_truncated = truncated or nil,
			objects = list_objects(self, radius),
			time_of_day = round_number((minetest.get_timeofday() or 0) * 24),
		}
	end,
}

---------------------------------------------------------------------

local function start_planning(self, job)
	stop_walking(self)
	job.path = nil
	job.planner = coroutine.create(maidroid_agent.path.find)
end

-- continue_planning sets job.path when it is found, or returns a failure.
local function continue_planning(self, job)
	local ok, path, nearest = coroutine.resume(
		job.planner, self.object:get_pos(), job.destination, job.range)
	if not ok then
		error(path)
	elseif coroutine.status(job.planner) ~= "dead" then
		return nil
	elseif path then
		job.path = path
		job.next_point = 1
		job.point_time = 0
		self:set_animation(maidroid.animation_frames.WALK)
		return nil
	end
	return {
		error = "unreachable",
		pos = to_array(self.object:get_pos()),
		nearest_reachable = nearest and to_array(nearest),
	}
end

actions.move_to = {
	start = function(self, job)
		local err
		job.destination, err = get_target(job.args)
		if not job.destination then
			return {error = err}
		end
		job.range, err = get_number(job.args, "range", 0, 0, MAX_WALK_DISTANCE)
		if not job.range then
			return {error = err}
		end
		if vector.distance(self.object:get_pos(), job.destination) > MAX_WALK_DISTANCE then
			return {error = "too far: move at most " .. MAX_WALK_DISTANCE .. " nodes at once"}
		end

		job.time = 0
		job.replans = 0
		start_planning(self, job)
	end,

	step = function(self, job, dtime)
		job.time = job.time + dtime
		local pos = self.object:get_pos()
		if job.time > MAX_WALK_TIME then
			stop_walking(self)
			return {error = "timeout: call move_to again to continue", pos = to_array(pos)}
		end

		if not job.path then
			return continue_planning(self, job)
		end
		job.point_time = job.point_time + dtime

		local point = job.path[job.next_point]
		local direction = {x = point.x - pos.x, y = 0, z = point.z - pos.z}
		local distance = vector.length(direction)
		local height = point.y - (pos.y - FOOT)

		if distance < 0.15 and math.abs(height) < 0.3 then
			job.next_point = job.next_point + 1
			job.point_time = 0
			if job.next_point > #job.path then
				stop_walking(self)
				return {arrived = true, pos = to_array(pos)}
			end
			return nil
		end

		if job.point_time > STUCK_TIME then
			job.replans = job.replans + 1
			if job.replans > MAX_REPLANS then
				stop_walking(self)
				return {error = "stuck: something blocks the way", pos = to_array(pos)}
			end
			start_planning(self, job)
			return nil
		end

		-- slow down in the last step in order not to pass the point.
		local speed = math.min(WALK_SPEED, distance / math.max(dtime, 0.05))
		local velocity = vector.multiply(vector.normalize(direction), speed)
		velocity.y = self.object:get_velocity().y
		if height > 0.1 and velocity.y == 0 then
			velocity.y = JUMP_SPEED
		end
		self.object:set_velocity(velocity)
		if distance > 0.15 then
			self:set_yaw_by_direction(direction)
		end
	end,
}

---------------------------------------------------------------------

-- find_tool returns the list name, the index and the parameters of the item
-- that digs the node fastest. The list name is nil for the bare hand.
local function find_tool(self, groups)
	local hand = ItemStack("")
	local best = {params = minetest.get_dig_params(groups, hand:get_tool_capabilities())}
	for _, list_name in ipairs{"wield_item", "main"} do
		for index, stack in ipairs(self:get_inventory():get_list(list_name)) do
			if not stack:is_empty() then
				local params = minetest.get_dig_params(
					groups, stack:get_tool_capabilities(), stack:get_wear())
				if params.diggable
				and (not best.params.diggable or params.time < best.params.time) then
					best = {list_name = list_name, index = index, params = params}
				end
			end
		end
	end
	return best
end

-- wield moves an item in the main list to the hand.
local function wield(self, index)
	local inv = self:get_inventory()
	local stack = inv:get_stack("main", index)
	inv:set_stack("main", index, inv:get_stack("wield_item", 1))
	inv:set_stack("wield_item", 1, stack)
end

-- check_diggable returns an error message if a node can't be dug.
local function check_diggable(self, pos, node)
	local def = minetest.registered_nodes[node.name]
	if not def or node.name == "air" then
		return "there is nothing to dig"
	elseif not def.pointable or not def.diggable
	or (def.can_dig and not def.can_dig(pos, self:get_owner())) then
		return node.name .. " can't be dug (or isn't empty)"
	elseif def.on_dig and def.on_dig ~= minetest.nodedef_default.on_dig then
		return node.name .. " needs to be dug by a player"
	elseif not is_exposed(pos) then
		return "the node is behind other nodes"
	end
end

-- dig_node does what minetest.node_dig does for a player, but uses the
-- inventory of the maidroid.
local function dig_node(self, pos, node)
	local owner = self:get_owner()
	local def = minetest.registered_nodes[node.name]
	local tool = self:get_wield_item_stack()
	local drops = {}
	for i, drop in ipairs(minetest.get_node_drops(node, tool:get_name(), ItemStack(tool),
			owner, vector.copy(pos))) do
		drops[i] = ItemStack(drop)
	end

	if not tool:is_empty() and not minetest.is_creative_enabled(self.owner_name) then
		local params = minetest.get_dig_params(
			def.groups, tool:get_tool_capabilities(), tool:get_wear())
		if params.diggable then
			tool:add_wear(params.wear)
			self:set_wield_item_stack(tool)
		end
	end

	local old_meta = minetest.get_meta(pos):to_table()
	if def.preserve_metadata then
		def.preserve_metadata(vector.copy(pos), table.copy(node),
			table.copy(old_meta.fields), drops)
	end

	minetest.log("action", ("[maidroid_agent] a maidroid of %s digs %s at %s"):format(
		self.owner_name, node.name, minetest.pos_to_string(pos)))
	minetest.remove_node(pos)
	if def.sounds and def.sounds.dug then
		minetest.sound_play(def.sounds.dug, {pos = pos}, true)
	end

	local got = {}
	for _, stack in ipairs(drops) do
		if not stack:is_empty() then
			got[#got + 1] = stack:get_name() .. " " .. stack:get_count()
			local leftover = self:add_item_to_main(stack)
			if not leftover:is_empty() then
				minetest.add_item(pos, leftover)
			end
		end
	end

	if def.after_dig_node then
		def.after_dig_node(vector.copy(pos), table.copy(node), old_meta, owner)
	end
	for _, callback in ipairs(minetest.registered_on_dignodes) do
		callback(vector.copy(pos), table.copy(node), owner)
	end
	return got
end

actions.dig = {
	start = function(self, job)
		local pos, node, err = get_node_in_reach(self, job.args)
		err = err or check_diggable(self, pos, node)
		if err then
			return {error = err}
		end

		local tool = find_tool(self, minetest.registered_nodes[node.name].groups)
		if not tool.params.diggable then
			return {error = "no tool in the inventory can dig " .. node.name}
		end
		if tool.list_name == "main" then
			wield(self, tool.index)
		end

		job.pos = pos
		job.node_name = node.name
		job.time_left = math.min(tool.params.time, MAX_DIG_TIME)
		look_at(self, pos)
		self:set_animation(maidroid.animation_frames.MINE)
	end,

	step = function(self, job, dtime)
		job.time_left = job.time_left - dtime
		if job.time_left > 0 then
			return nil
		end
		self:set_animation(maidroid.animation_frames.STAND)

		-- the world may have changed while digging.
		local pos, node, err = get_node_in_reach(self, job.args)
		err = err or check_diggable(self, pos, node)
		if not err and node.name ~= job.node_name then
			err = "the node changed to " .. node.name
		end
		if err then
			return {error = err}
		end
		return {dug = node.name, got = dig_node(self, pos, node)}
	end,
}

---------------------------------------------------------------------

-- find_support returns a neighboring position that a node can be put on.
local function find_support(pos)
	for _, direction in ipairs(NEIGHBORS) do
		local under = vector.add(pos, direction)
		local def = minetest.registered_nodes[minetest.get_node(under).name]
		-- on_rightclick would be called instead of placing the node.
		if def and def.pointable and not def.buildable_to and not def.on_rightclick then
			return under
		end
	end
	return nil
end

actions.place = {
	start = function(self, job)
		local pos, node, err = get_node_in_reach(self, job.args)
		if err then
			return {error = err}
		end

		local item = job.args.item
		if type(item) ~= "string" then
			return {error = "item must be a string"}
		end
		local def = minetest.registered_nodes[node.name]
		if not def or not def.buildable_to then
			return {error = "the position is occupied by " .. node.name}
		end
		for _, object in ipairs(minetest.get_objects_inside_radius(pos, 2)) do
			local entity = object:get_luaentity()
			if object:is_player() or (entity and maidroid.is_maidroid(entity.name)) then
				local foot = object:get_pos()
				if entity then
					foot.y = foot.y - FOOT
				end
				if math.abs(foot.x - pos.x) < 0.75 and math.abs(foot.z - pos.z) < 0.75
				and foot.y < pos.y + 0.45 and foot.y + 1.1 > pos.y - 0.5 then
					return {error = "somebody stands there"}
				end
			end
		end
		local under = find_support(pos)
		if not under then
			return {error = "there is no node next to the position to put it on"}
		end

		local function is_item(name)
			return name == item
		end
		if self:get_wield_item_stack():get_name() ~= item
		and not self:move_main_to_wield(is_item) then
			return {error = "the inventory has no " .. item}
		end

		local stack = self:get_wield_item_stack()
		look_at(self, pos)
		minetest.log("action", ("[maidroid_agent] a maidroid of %s places %s at %s"):format(
			self.owner_name, item, minetest.pos_to_string(pos)))
		local on_place = stack:get_definition().on_place or minetest.item_place
		local leftover = on_place(ItemStack(stack), self:get_owner(),
			{type = "node", under = under, above = pos})
		if leftover then
			self:set_wield_item_stack(leftover)
		end

		local placed = minetest.get_node(pos).name
		if placed == node.name then
			return {error = item .. " can't be placed there"}
		end
		return {placed = placed}
	end,
}

---------------------------------------------------------------------

actions.say = {
	start = function(self, job)
		local message = job.args.message
		if type(message) ~= "string" or message == "" then
			return {error = "message must be a string"}
		end
		if #message > MAX_MESSAGE_LENGTH then
			return {error = "message must be at most " .. MAX_MESSAGE_LENGTH .. " bytes"}
		end
		-- a message must not look like messages of others.
		message = message:gsub("%c", " ")
		local name = self:is_named() and self.nametag or "maidroid"
		minetest.chat_send_player(self.owner_name, "[" .. name .. "] " .. message)
		return {said = message}
	end,
}
