-- Test harness: runs a RedLua script in a simulated RDR2 world using LuaJIT.
-- Usage: luajit test/run_tests.lua <script.lua> [bird_speed] [no_vel]
-- Validates every native call against RedLua's argument rules (src/native/call.hpp)
-- and RedLua's menu lifecycle rules (src/luamenu.cpp).
local NATIVES = dofile((arg[0]:match('^(.*[/\\])') or '') .. 'natives.lua')
local script_path = assert(arg[1], 'provide script path')
local SIM_BIRD_SPEED = tonumber(arg[2]) or 15

-- Expectations follow the script's own DEFAULTS table, so changing defaults does not break the harness
local SCRIPT_SRC = (function() local f = io.open(script_path, 'r'); local s = f and f:read('*a') or ''; if f then f:close() end; return s end)()
local function script_default(key)
	local v = SCRIPT_SRC:match('local DEFAULTS = {.-[\n\t ]' .. key .. '%s*=%s*([%w_%.\']+)')
	if v == 'true' then return true elseif v == 'false' then return false end
	return tonumber(v) or v
end
local DEF_DISTANCE = script_default('distance') or 60
local DEF_COUNT = script_default('bird_count') or 5
local DEF_LIGHT = script_default('light') ~= false
local DEF_LANTERN = script_default('lantern') ~= false
-- leader "ahead" band: the harness flies birds in 2D only, so it reads a bit short of the target; allow 20 m below
local AHEAD_MIN, AHEAD_MAX = DEF_DISTANCE - 20, DEF_DISTANCE + 70

local issues, warnings = {}, {}
local function add_issue(s) if not issues[s] then issues[s] = true; issues[#issues + 1] = s end end
local function add_warning(s) if not warnings[s] then warnings[s] = true; warnings[#warnings + 1] = s end end

---------------------------------------------------------------- fake NativeObject
local NO = {}
NO.__index = function(o, k)
	if k == 'topointer' then return function() return nil end end
	if k == 0 then return o.val end
	return rawget(o, '_fields')[k]
end
NO.__newindex = function(o, k, v) if k == 0 then rawset(o, 'val', v) else rawget(o, '_fields')[k] = v end end
local function make_obj(kind, fields) return setmetatable({ _kind = kind, _fields = fields or {} }, NO) end
local function is_obj(v) return type(v) == 'table' and getmetatable(v) == NO end

local HANDLES = { Entity = true, Ped = true, Vehicle = true, Object = true, Player = true }

---------------------------------------------------------------- RedLua type rules
local function parse_type(p)
	local is_ptr = p:find('%*') ~= nil
	local base = p:gsub('const', ''):gsub('%*', ''):gsub('%s', '')
	return base, is_ptr
end

local function check_arg(name, idx, v, p)
	local base, is_ptr = parse_type(p)
	local tv = type(v)
	local function fail()
		error(string.format("bad argument #%d to '%s' (%s%s expected, got %s)", idx, name, base, is_ptr and '*' or '', is_obj(v) and v._kind or tv), 0)
	end
	if tv == 'nil' then if not is_ptr then fail() end
	elseif tv == 'boolean' then if base ~= 'BOOL' or is_ptr then fail() end
	elseif tv == 'number' then
		if is_ptr or not (base == 'float' or base == 'int' or base == 'Hash') then fail() end
		if base == 'Hash' then add_issue(name .. ': #' .. idx .. " Hash passed as plain number; box with native.new('Hash', 1)") end
		if base ~= 'float' and (v >= 2 ^ 31 or v < -2 ^ 31) then
			add_issue(string.format('%s: #%d value %s overflows signed 32-bit int in RedLua (pass %d)', name, idx, string.format('0x%X', v), v - 2 ^ 32))
		end
	elseif tv == 'string' then
		if not (base == 'char' and is_ptr) then fail() end
		if v == '' then add_issue(name .. ': #' .. idx .. ' received empty string (crashes RedLua in-game)') end
	elseif is_obj(v) then
		local ok = v._kind == base or (HANDLES[v._kind] and HANDLES[base])
		if not ok then fail() end
	elseif tv == 'cdata' or tv == 'userdata' then if not is_ptr then fail() end
	else fail() end
end

---------------------------------------------------------------- simulated world
local world = {
	time = 0,
	player = { 0, -5, 100 }, forward = { 0, 1 },
	-- Y-fork: straight north 100 m, then slight left (~17 deg)
	route = { { 0, -50 }, { 0, 100 }, { -30, 200 }, { -60, 300 }, { -90, 400 }, { -120, 500 } },
	waypoint = { -120, 500, 100 },
	fork = { 0, 100 },
	other_branch = { { 0, 100 }, { 0, 400 } },
	speed = 12,
	f8_frame = 250,
	f9_frame = 150,
	f10_frame = 80,
	texts = {}, all_texts = {}, peds = {}, objects = {},
	can_build_menu = false,
}

local function closest_on_segment(x, y, a, b)
	local dx, dy = b[1] - a[1], b[2] - a[2]
	local u = math.max(0, math.min(1, ((x - a[1]) * dx + (y - a[2]) * dy) / (dx * dx + dy * dy)))
	return a[1] + dx * u, a[2] + dy * u
end

local function closest_on_route(x, y)
	local bx, by, bd
	for i = 1, #world.route - 1 do
		local cx, cy = closest_on_segment(x, y, world.route[i], world.route[i + 1])
		local d = (cx - x) ^ 2 + (cy - y) ^ 2
		if not bd or d < bd then bx, by, bd = cx, cy, d end
	end
	return bx, by, math.sqrt(bd)
end

local function v3(x, y, z) return make_obj('Vector3', { x = x, y = y, z = z }) end

local MOCKS = {
	['PLAYER.PLAYER_PED_ID'] = function() return make_obj('Ped') end,
	['PLAYER.PLAYER_ID'] = function() return make_obj('Player') end,
	['PLAYER.GET_PLAYER_PED'] = function() return make_obj('Ped') end,
	['ENTITY.GET_ENTITY_COORDS'] = function(e)
		if e and e._fields and e._fields.obj_id then
			local o = world.objects[e._fields.obj_id]
			local parent = o and o.attached_to and world.peds[o.attached_to]
			if parent then return v3(parent.x, parent.y, 100) end
			if o then return v3(o.x, o.y, o.z) end
		end
		local p = e and e._fields and e._fields.id and world.peds[e._fields.id]
		if p then return v3(p.x, p.y, 100) end
		local pl = world.player; return v3(pl[1], pl[2], pl[3])
	end,
	['ENTITY.GET_ENTITY_FORWARD_VECTOR'] = function() return v3(world.forward[1], world.forward[2], 0) end,
	['MAP.IS_WAYPOINT_ACTIVE'] = function() return true end,
	['MAP._GET_WAYPOINT_COORDS'] = function() local w = world.waypoint; return v3(w[1], w[2], w[3]) end,
	['MAP._FIND_CLOSEST_GPS_POSITION'] = function(x, y, z, out)
		local rx, ry = closest_on_route(x, y)
		out.x, out.y, out.z = rx, ry, 100
		return true
	end,
	['MISC.GET_GROUND_Z_FOR_3D_COORD'] = function(x, y, z, out) out[0] = 99.8; return true end,
	['MISC.GET_GAME_TIMER'] = function() return world.time end,
	['ENTITY.GET_ENTITY_SPEED'] = function() return world.speed end,
	['PED.IS_PED_ON_MOUNT'] = function() return true end,
	['PED.GET_MOUNT'] = function() return make_obj('Ped') end,
	['MISC.GET_HASH_KEY'] = function(s) return #s end,
	['MISC.VAR_STRING'] = function(_, _, s) return make_obj('char', { text = s }) end,
	['HUD._SET_TEXT_COLOR'] = function() end,
	['HUD._DISPLAY_TEXT'] = function(s)
		world.texts[#world.texts + 1] = s._fields.text
		world.all_texts[#world.all_texts + 1] = s._fields.text
	end,
	['STREAMING.IS_MODEL_VALID'] = function() return true end,
	['STREAMING.REQUEST_MODEL'] = function() world.model_requested = true end,
	['STREAMING.HAS_MODEL_LOADED'] = function()
		world.model_checks = (world.model_checks or 0) + 1
		return world.model_requested and world.model_checks > 1
	end,
	['PED.CREATE_PED'] = function(_, x, y, z, hdg)
		local id = #world.peds + 1
		world.peds[id] = {
			x = x, y = y, sx = x, sy = y, hdg = hdg, spawned_at = world.time,
			player_at_spawn = { world.player[1], world.player[2] },
			tasks = 0, max_dev = 0,
		}
		return make_obj('Ped', { id = id })
	end,
	['PED._SET_RANDOM_OUTFIT_VARIATION'] = function(p) world.peds[p._fields.id].outfit = true end,
	['PED.SET_BLOCKING_OF_NON_TEMPORARY_EVENTS'] = function() end,
	['PED.SET_PED_FLEE_ATTRIBUTES'] = function() end,
	['PED.SET_PED_KEEP_TASK'] = function() end,
	['PED.SET_PED_CAN_RAGDOLL'] = function() end,
	['PED.IS_PED_RAGDOLL'] = function() return false end,
	['PED.IS_PED_INJURED'] = function() return false end,
	['PED.SET_PED_MAX_MOVE_BLEND_RATIO'] = function() end,
	['PED.SET_PED_MOVE_RATE_OVERRIDE'] = function() end,
	['TASK.TASK_FLY_TO_COORD'] = function(p, _, x, y, z)
		local c = world.peds[p._fields.id]
		c.target, c.tasks = { x, y, z }, c.tasks + 1
		c.first_target = c.first_target or c.target
	end,
	['ENTITY.DOES_ENTITY_EXIST'] = function(e)
		if e and e._fields and e._fields.obj_id then
			local o = world.objects[e._fields.obj_id]
			return o ~= nil and not o.deleted
		end
		local c = e and e._fields and e._fields.id and world.peds[e._fields.id]
		return c ~= nil and not c.deleted
	end,
	['ENTITY.SET_ENTITY_INVINCIBLE'] = function() end,
	['ENTITY.IS_ENTITY_DEAD'] = function() return false end,
	['OBJECT.CREATE_OBJECT'] = function(_, x, y, z)
		local id = #world.objects + 1
		world.objects[id] = { x = x, y = y, z = z, collision = true }
		return make_obj('Object', { obj_id = id })
	end,
	['OBJECT.DELETE_OBJECT'] = function(o)
		local obj = o and o._fields and o._fields.obj_id and world.objects[o._fields.obj_id]
		if not obj then add_issue('deleted unknown object') return end
		if obj.deleted then add_issue('object ' .. o._fields.obj_id .. ' deleted twice') end
		obj.deleted = world.time
	end,
	['ENTITY.SET_ENTITY_COLLISION'] = function(e, toggle)
		if e and e._fields and e._fields.obj_id then
			world.objects[e._fields.obj_id].collision = toggle
		end
	end,
	['ENTITY.ATTACH_ENTITY_TO_ENTITY'] = function(e1, e2)
		if e1 and e1._fields and e1._fields.obj_id and e2 and e2._fields and e2._fields.id then
			world.objects[e1._fields.obj_id].attached_to = e2._fields.id
		end
	end,
	['ENTITY.SET_ENTITY_VELOCITY'] = function(e, vx, vy)
		local c = e._fields.id and world.peds[e._fields.id]
		if c and arg[3] ~= 'no_vel' then c.vel = { vx, vy } end
	end,
	['ENTITY.SET_ENTITY_HEADING'] = function(e, hdg)
		local c = e and e._fields and e._fields.id and world.peds[e._fields.id]
		if c then c.cur_hdg = hdg end
	end,
	['ENTITY.FREEZE_ENTITY_POSITION'] = function(e, toggle)
		local c = e and e._fields and e._fields.id and world.peds[e._fields.id]
		if c then c.frozen = toggle end
	end,
	['CLOCK.GET_CLOCK_HOURS'] = function() return 22 end, -- simulate night
	['GRAPHICS.DRAW_LIGHT_WITH_RANGE'] = function(x, y)
		for _, c in ipairs(world.peds) do
			if not c.deleted and (c.x - x) ^ 2 + (c.y - y) ^ 2 < 4 then world.light_frames = (world.light_frames or 0) + 1; return end
		end
		add_issue('light drawn away from any active bird')
	end,
	['TASK.TASK_FLY_AWAY'] = function(p) local c = world.peds[p._fields.id]; c.target, c.fled_at = nil, world.time end,
	['TASK.CLEAR_PED_TASKS'] = function(p) local c = world.peds[p._fields.id]; c.target = nil end,
	['TASK.TASK_STAND_STILL'] = function(p) local c = world.peds[p._fields.id]; c.landed = true end,
	['PED.DELETE_PED'] = function(p)
		local c = world.peds[p._fields.id]
		if c.deleted then add_issue('ped ' .. p._fields.id .. ' deleted twice') end
		c.deleted = world.time
	end,
}

local function default_return(r)
	local base = parse_type(r)
	if base == 'BOOL' then return false end
	if base == 'void' then return end
	if base == 'Vector3' then return v3(0, 0, 0) end
	if HANDLES[base] or base == 'char' then return make_obj(base) end
	return 0
end

local CRASHERS = {
	['PLAYER._REGISTER_EAGLE_EYE_TRAILS_FOR_ENTITY'] = 'crashes RedLua with empty Any box',
}

local function call_native(ns, name, ...)
	if CRASHERS[ns .. '.' .. name] then add_issue(ns .. '.' .. name .. ' called: ' .. CRASHERS[ns .. '.' .. name]) end
	local def = NATIVES[ns] and NATIVES[ns][name]
	if not def then error(string.format("native '%s.%s' does not exist", ns, name), 0) end
	local n = select('#', ...)
	for i, p in ipairs(def.p) do
		if p == '' or p:find('%.%.%.') then break end
		if i > n then error(string.format('insufficient arguments (%d expected, got %d) to %s', #def.p, n, name), 0) end
		check_arg(name, i, (select(i, ...)), p)
	end
	local f = MOCKS[ns .. '.' .. name]
	if not f then add_warning(ns .. '.' .. name .. ' not mocked, returned default'); return default_return(def.r) end
	return f(...)
end

---------------------------------------------------------------- RedLua environment
for ns in pairs(NATIVES) do
	_G[ns] = setmetatable({}, { __index = function(_, name) return function(_, ...) return call_native(ns, name, ...) end end })
end
native = {
	call = call_native,
	new = function(kind, n)
		assert(type(n) == 'number', 'native.new: count required')
		local tested = { Vector3 = true, Hash = true, Any = true }
		if not tested[kind] then add_warning("native.new('" .. kind .. "') untested in-game") end
		if kind == 'Vector3' then return make_obj('Vector3', { x = 0, y = 0, z = 0 }) end
		return make_obj(kind)
	end,
	info = function() end,
}
misc = {
	iskeyjustup = function(k)
		return (k == 0x77 and world.frame == world.f8_frame)
			or (k == 0x78 and world.frame == world.f9_frame)
			or (k == 0x79 and world.frame == world.f10_frame)
	end,
	iskeydown = function() return false end,
	iskeydownlong = function() return false end,
	resetkey = function() end,
	gamever = function() return 1491, 'rdr3' end,
	libver = function() return 64 end,
}

local TEST_DIR = (arg[0]:match('^(.*[/\\])') or '')
local real_open = io.open
io.open = function(path, mode)
	if type(path) == 'string' and path:match('^RedLua[\\/]') then
		path = TEST_DIR .. 'test_' .. path:gsub('^RedLua[\\/]', '')
	end
	return real_open(path, mode)
end
-- settings file name follows the script name (Wingman.lua -> test_Wingman_settings.txt)
local SETTINGS_TEST_FILE = TEST_DIR .. 'test_' .. script_path:match('([^/\\]+)%.lua$') .. '_settings.txt'
os.remove(SETTINGS_TEST_FILE)

-- RedLua menu rules (src/luamenu.cpp): 0 submenu, 1 button, 2 switchable
LUAMENU_ITEM_MENU, LUAMENU_ITEM_BUTTON, LUAMENU_ITEM_SWITCHABLE = 0, 1, 2
local function validate_menu(m, path)
	if type(m) ~= 'table' or type(m.title) ~= 'string' or type(m.items) ~= 'table' then
		error('Menu creation error: ' .. path .. ' missing title or items', 0)
	end
	for i, item in ipairs(m.items) do
		local p = path .. '/' .. tostring(item.title)
		if type(item.title) ~= 'string' then error('Menu creation error: ' .. path .. ' #' .. i .. ' missing title', 0) end
		if item.type == 0 then validate_menu(item.menu, p)
		elseif item.type == 1 then if item.onclick ~= nil and type(item.onclick) ~= 'function' then error('Menu creation error: ' .. p, 0) end
		elseif item.type == 2 then if type(item.onclick) ~= 'function' then error('Menu creation error: ' .. p .. ' switchable missing onclick', 0) end
		else error('Menu creation error: ' .. p .. ' unknown type ' .. tostring(item.type), 0) end
	end
end
menu = {
	set = function(m)
		if not world.can_build_menu then
			add_issue('menu.set() called when OnTick(build_menu) was false (breaks RedLua menu via ~MenuLua GC bug)')
		end
		validate_menu(m, m and m.title or '?')
		world.menu = m
		world.menu_builds = (world.menu_builds or 0) + 1
	end,
	remove = function() world.menu = nil end,
}
local function find_menu_item(m, prefix)
	for _, item in ipairs(m and m.items or {}) do
		if item.title:sub(1, #prefix) == prefix then return item end
	end
end

local VK = { VK_F8 = 0x77, VK_F9 = 0x78, VK_F10 = 0x79 }
setmetatable(_G, { __index = function(_, k) if type(k) == 'string' and k:match('^VK_') then return VK[k] or 0 end end })

---------------------------------------------------------------- run simulation
local t = dofile(script_path)
assert(type(t) == 'table', 'script must return a table')
local ok, err = pcall(t.OnLoad)
if not ok then add_issue('OnLoad error: ' .. tostring(err)) end

local real_pcall = pcall
pcall = function(f, ...)
	local r = { real_pcall(f, ...) }
	if not r[1] then add_issue('caught error inside script: ' .. tostring(r[2])) end
	return unpack(r)
end

local FPS = 10
for frame = 1, 30 * FPS do
	world.time, world.frame = frame * 1000 / FPS, frame
	world.texts = {}
	local p = world.player
	local rx, ry = closest_on_route(p[1], p[2] + 0.5)
	local dx, dy = rx - p[1], ry - p[2]
	local len = math.sqrt(dx * dx + dy * dy)
	if len > 0 then world.forward = { dx / len, dy / len } end
	p[1], p[2] = p[1] + world.forward[1] * world.speed / FPS, p[2] + world.forward[2] * world.speed / FPS

	for id, c in ipairs(world.peds) do
		if c.target and not c.deleted then
			local ox, oy = c.x, c.y
			if c.vel then
				c.x, c.y, c.vel = c.x + c.vel[1] / FPS, c.y + c.vel[2] / FPS, nil
			else
				local tdx, tdy = c.target[1] - c.x, c.target[2] - c.y
				local tl = math.sqrt(tdx * tdx + tdy * tdy)
				local step = math.min(tl, SIM_BIRD_SPEED / FPS)
				if tl > 0 then c.x, c.y = c.x + tdx / tl * step, c.y + tdy / tl * step end
			end
			local _, _, dev = closest_on_route(c.x, c.y)
			c.max_dev = math.max(c.max_dev, dev)
			if (c.x - ox) ^ 2 + (c.y - oy) ^ 2 > 25 then add_issue(string.format('ped %d teleported (frame %d)', id, frame)) end
		end
	end

	if t.OnTick then
		world.can_build_menu = (frame == 1)
		local tok, terr = real_pcall(t.OnTick, frame == 1)
		world.can_build_menu = false
		if not tok then add_issue('OnTick error: ' .. tostring(terr)) end
	end

	-- Menu test: at frame 120 click "+ 10 m" inside Distance submenu
	if frame == 120 and world.menu then
		local item = find_menu_item(world.menu, 'Distance')
		if not item then add_issue('Distance submenu missing from menu')
		else item.menu.items[1].onclick() end
	end

	if t.mode == 'guide' and t.birds and t.birds[1] and t.birds[1].ped and frame > 3 * FPS then
		local c = world.peds[t.birds[1].ped._fields.id]
		local ahead = (c.x - p[1]) * world.forward[1] + (c.y - p[2]) * world.forward[2]
		world.guide_samples = (world.guide_samples or 0) + 1
		if ahead >= AHEAD_MIN and ahead <= AHEAD_MAX then world.guide_good = (world.guide_good or 0) + 1 end
		world.guide_min = math.min(world.guide_min or 1e9, ahead)
		world.guide_max = math.max(world.guide_max or -1e9, ahead)
	end
end
pcall = real_pcall

local still_alive = {}
for id, c in ipairs(world.peds) do
	local _, _, dev = closest_on_route(c.sx, c.sy)
	if dev > 10 then add_issue(string.format('ped %d spawned %.1f m off route', id, dev)) end
	if c.player_at_spawn[2] > c.sy then add_issue('ped ' .. id .. ' spawned behind player') end
	local dist_from_player = math.sqrt((c.sx - c.player_at_spawn[1]) ^ 2 + (c.sy - c.player_at_spawn[2]) ^ 2)
	if dist_from_player < 25 then add_issue(string.format('ped %d spawned only %.0f m ahead', id, dist_from_player)) end
	if not c.outfit then add_issue('ped ' .. id .. ' missing outfit variation (invisible in-game)') end
	if not c.first_target then add_issue('ped ' .. id .. ' never received a flight target')
	else
		if c.max_dev > 12 then add_issue(string.format('ped %d drifted %.1f m off route', id, c.max_dev)) end
		local expected = math.deg(math.atan2(c.first_target[2] - c.sy, c.first_target[1] - c.sx)) - 90
		if math.abs((c.hdg - expected + 180) % 360 - 180) > 45 then add_issue('ped ' .. id .. ' facing wrong way at spawn') end
	end
	if not c.deleted then still_alive[#still_alive + 1] = id
	elseif c.fled_at and c.deleted - c.fled_at > 7000 then
		add_issue(string.format('ped %d deleted %.1f s after flying away', id, (c.deleted - c.fled_at) / 1000))
	end
end

if t.mode == 'guide' then
	if (world.menu_builds or 0) ~= 1 then
		add_issue('menu.set() should be called exactly once (got ' .. tostring(world.menu_builds or 0) .. ')')
	end
	local f = real_open(SETTINGS_TEST_FILE, 'r')
	local saved = f and f:read('*a') or ''
	if f then f:close() end
	-- expected value = script's own default distance + the "+10" click
	local want = tostring(DEF_DISTANCE + 10)
	if not saved:find('distance=' .. want) then add_issue('menu change was not persisted to settings file') end

	local saw_notice = false
	for _, txt in ipairs(world.all_texts) do
		if txt:find('Distance: ' .. want .. ' m', 1, true) then saw_notice = true; break end
	end
	if not saw_notice then add_issue('on-screen notice for Distance: ' .. want .. ' m was not displayed') end

	local samples, good = world.guide_samples or 0, world.guide_good or 0
	print(string.format('Guide: %d spawns (%d lanterns), %d/%d samples in %d-%d m ahead (min %.0f, max %.0f m)',
		t.spawn_count or 0, #world.objects, good, samples, AHEAD_MIN, AHEAD_MAX, world.guide_min or 0, world.guide_max or 0))
	if samples == 0 then add_issue('guide flock never flew')
	elseif good < samples * 0.9 then add_issue(string.format('guide leader out of range %d%% of the time', math.floor(100 - good / samples * 100))) end
	local want_spawns = DEF_COUNT * 2 -- initial flock + full respawn on F9
	if (t.spawn_count or 0) ~= want_spawns then
		add_issue(string.format('expected %d bird spawns (%d initial + %d on F9), got %s', want_spawns, DEF_COUNT, DEF_COUNT, tostring(t.spawn_count)))
	end
	if DEF_LIGHT and (world.light_frames or 0) == 0 then add_issue('night light never rendered on birds') end
	if not DEF_LIGHT and (world.light_frames or 0) > 0 then add_issue('night light rendered although it is off by default') end
	if DEF_LANTERN and #world.objects < want_spawns then add_issue(string.format('expected at least %d lanterns spawned, got %d', want_spawns, #world.objects)) end
	for id, o in ipairs(world.objects) do
		if o.collision then add_issue('lantern ' .. id .. ' still has collision enabled') end
		if not o.attached_to then add_issue('lantern ' .. id .. ' was never attached to a bird') end
	end
end

if t.OnStop then t.OnStop() end
for _, id in ipairs(still_alive) do
	if not world.peds[id].deleted then add_issue('ped ' .. id .. ' not deleted on OnStop') end
end
for id, o in ipairs(world.objects) do
	if not o.deleted then add_issue('lantern ' .. id .. ' not deleted on OnStop') end
end

for _, w in ipairs(warnings) do print('WARNING: ' .. w) end
if #issues == 0 then print('RESULT: PASS (0 issues)') os.exit(0) end
for _, s in ipairs(issues) do print('ISSUE: ' .. s) end
print('RESULT: FAIL (' .. #issues .. ' issues)') os.exit(1)
