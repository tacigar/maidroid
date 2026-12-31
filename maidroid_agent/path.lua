------------------------------------------------------------
-- Copyright (c) 2026 tacigar. All rights reserved.
-- https://github.com/tacigar/maidroid
------------------------------------------------------------

-- Path finding for a maidroid, which is a bit higher than one node.
-- minetest.find_path isn't used because it ignores the headroom and liquids.

maidroid_agent.path = {}

local MAX_DROP = 3
local MAX_VISITED = 3000
local VISITED_PER_STEP = 100

local hash = minetest.hash_node_position

-- survey returns a function that reports the kind of the node at a position and
-- the height of its top relative to the center. The kinds are:
--   open: can be walked through   low: covers at most the lower half (slabs, snow)
--   high: a normal block          bad: must be neither entered nor stood on
local function survey()
	local cache = {}

	local function classify(pos)
		local node = minetest.get_node(pos)
		local def = minetest.registered_nodes[node.name]
		if not def or node.name == "ignore" or (def.damage_per_second or 0) > 0
		or (def.liquidtype or "none") ~= "none" then
			return {"bad"}
		elseif not def.walkable then
			return {"open"}
		end

		local top = -0.5
		for _, box in ipairs(minetest.get_node_boxes("collision_box", pos, node)) do
			top = math.max(top, box[2], box[5])
		end
		if top <= 0.01 then
			return {"low", top}
		elseif top <= 0.51 then
			return {"high", top}
		end
		return {"bad"} -- too high to jump over.
	end

	return function(pos)
		local key = hash(pos)
		if not cache[key] then
			cache[key] = classify(pos)
		end
		return cache[key][1], cache[key][2]
	end
end

-- get_floor returns the height of the floor if a maidroid can stand in the
-- node position, or nil.
local function get_floor(kind_of, pos)
	if kind_of(vector.offset(pos, 0, 1, 0)) ~= "open" then
		return nil
	end
	local kind, top = kind_of(pos)
	if kind == "low" then
		return pos.y + top
	elseif kind == "open" then
		local below, below_top = kind_of(vector.offset(pos, 0, -1, 0))
		if below == "high" then
			return pos.y - 1 + below_top
		end
	end
	return nil
end

-- find_start returns the node position that a maidroid stands in.
local function find_start(kind_of, pos)
	local base = vector.round(vector.offset(pos, 0, 0.1, 0))
	for y = 0, -MAX_DROP, -1 do -- it may be falling.
		local start = vector.offset(base, 0, y, 0)
		if get_floor(kind_of, start) then
			return start
		end
	end

	-- it may stand on the edge of a block.
	local nearest, min_distance = nil, math.huge
	for x = -1, 1 do for y = -1, 1 do for z = -1, 1 do
		local start = vector.offset(base, x, y, z)
		local distance = vector.distance(start, pos)
		if distance < min_distance and get_floor(kind_of, start) then
			nearest, min_distance = start, distance
		end
	end end end
	return nearest
end

-- each_step calls func(next_position, cost) for positions reachable by one step.
local function each_step(kind_of, pos, func)
	local side_is_free = {}
	local dirs = {{1, 0}, {0, 1}, {-1, 0}, {0, -1}}

	for i, dir in ipairs(dirs) do
		local side = vector.offset(pos, dir[1], 0, dir[2])
		if get_floor(kind_of, side) then
			side_is_free[i] = true
			func(side, 1)
		elseif kind_of(side) == "open" then
			if kind_of(vector.offset(side, 0, 1, 0)) == "open" then
				for drop = 1, MAX_DROP do
					local down = vector.offset(side, 0, -drop, 0)
					if get_floor(kind_of, down) then
						func(down, 1 + drop / 2)
						break
					elseif kind_of(down) ~= "open" then
						break
					end
				end
			end
		elseif kind_of(vector.offset(pos, 0, 2, 0)) == "open" then
			local up = vector.offset(side, 0, 1, 0)
			if get_floor(kind_of, up) then
				func(up, 2)
			end
		end
	end

	for i, dir in ipairs(dirs) do
		local next_dir = dirs[i % 4 + 1]
		if side_is_free[i] and side_is_free[i % 4 + 1] then
			local corner = vector.offset(pos, dir[1] + next_dir[1], 0, dir[2] + next_dir[2])
			if get_floor(kind_of, corner) then
				func(corner, 1.414)
			end
		end
	end
end

-- a binary heap of {priority, value}.
local function push(heap, item)
	local i = #heap + 1
	while i > 1 do
		local parent = math.floor(i / 2)
		if heap[parent][1] <= item[1] then
			break
		end
		heap[i] = heap[parent]
		i = parent
	end
	heap[i] = item
end

local function pop(heap)
	local top, last = heap[1], table.remove(heap)
	local size = #heap
	if size == 0 then
		return top
	end
	local i = 1
	while i * 2 <= size do
		local child = i * 2
		if child < size and heap[child + 1][1] < heap[child][1] then
			child = child + 1
		end
		if last[1] <= heap[child][1] then
			break
		end
		heap[i] = heap[child]
		i = child
	end
	heap[i] = last
	return top
end

-- maidroid_agent.path.find returns a list of points on the floor that leads to
-- within `range` of the destination. If there is no way, it returns nil and
-- the reachable node position that is the nearest to the destination.
-- It must be called in a coroutine, and yields to spread the work over steps.
function maidroid_agent.path.find(from, destination, range)
	local kind_of = survey()
	local start = find_start(kind_of, from)
	if not start then
		return nil, nil
	end

	local function remaining(pos)
		return math.max(0, vector.distance(pos, destination) - range)
	end

	local start_entry = {pos = start, cost = 0}
	local entries = {[hash(start)] = start_entry}
	local heap = {}
	push(heap, {remaining(start), start_entry})
	local nearest, visited = start_entry, 0

	while #heap > 0 and visited < MAX_VISITED do
		local entry = pop(heap)[2]
		if not entry.closed then
			entry.closed = true
			visited = visited + 1
			if visited % VISITED_PER_STEP == 0 then
				coroutine.yield()
			end

			local left = remaining(entry.pos)
			if left < remaining(nearest.pos) then
				nearest = entry
			end
			if left < 0.01 then
				local points = {}
				while entry do
					local pos = entry.pos
					table.insert(points, 1,
						{x = pos.x, y = get_floor(kind_of, pos), z = pos.z})
					entry = entry.parent
				end
				return points
			end

			each_step(kind_of, entry.pos, function(pos, step_cost)
				local cost = entry.cost + step_cost
				local known = entries[hash(pos)]
				if known and (known.closed or known.cost <= cost) then
					return
				end
				local new_entry = {pos = pos, cost = cost, parent = entry}
				entries[hash(pos)] = new_entry
				push(heap, {cost + remaining(pos), new_entry})
			end)
		end
	end
	return nil, nearest.pos
end
