------------------------------------------------------------
-- Copyright (c) 2016 tacigar. All rights reserved.
-- https://github.com/tacigar/maidroid
------------------------------------------------------------

local formspec = "size[4,1.25]"
			.. "button_exit[3,0.25;1,0.875;apply_name;Apply]"
			.. "field[0.5,0.5;2.75,1;name;name;%s]"

local maidroid_buf = {} -- for buffer of target maidroids.

minetest.register_craftitem("maidroid_tool:nametag", {
	description      = "maidroid tool : nametag",
	inventory_image  = "maidroid_tool_nametag.png",
	stack_max        = 1,

	on_use = function(itemstack, user, pointed_thing)
		if pointed_thing.type ~= "object" then
			return nil
		end

		local obj = pointed_thing.ref
		local luaentity = obj:get_luaentity()

		if not obj:is_player() and luaentity then
			local name = luaentity.name

			if maidroid.is_maidroid(name) then
				if not luaentity:is_operable_by(user) then
					return nil
				end

				local player_name = user:get_player_name()
				local nametag = minetest.formspec_escape(luaentity.nametag or "")

				maidroid_buf[player_name] = obj
				minetest.show_formspec(player_name, "maidroid_tool:nametag", formspec:format(nametag))
			end
		end
		return nil
	end,
})

minetest.register_on_player_receive_fields(function(player, formname, fields)
	if formname ~= "maidroid_tool:nametag" then
		return
	end

	local player_name = player:get_player_name()
	local object = maidroid_buf[player_name]
	maidroid_buf[player_name] = nil

	if object == nil or fields.name == nil then
		return
	end

	-- the maidroid may be gone, and the player may wield another item now.
	local luaentity = object:get_luaentity()
	local itemstack = player:get_wielded_item()
	if luaentity and luaentity:is_operable_by(player)
	and itemstack:get_name() == "maidroid_tool:nametag" then
		luaentity.nametag = fields.name
		object:set_nametag_attributes{text = fields.name}

		itemstack:take_item()
		player:set_wielded_item(itemstack)
	end
end)

minetest.register_on_leaveplayer(function(player)
	maidroid_buf[player:get_player_name()] = nil
end)
