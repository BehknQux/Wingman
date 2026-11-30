-- Wingman v1.0.0 (guide flock): when a map waypoint is active, a symmetric V-formation of birds flies ahead along the GPS route.
-- At forks they take the right branch; they circle overhead when you stop or when they reach the destination.
-- Settings: F7 -> Scripts -> Wingman.lua -> Script's menu (saved to RedLua\Wingman_settings.txt).
-- Hotkeys: F8 toggle on/off, F9 cycle bird species.
local t = { mode = 'guide' }

local STEP_DIST = 10            -- distance between route sample points (meters); pts[k] ~ (k-1)*STEP_DIST m ahead
local RAY_COUNT = 16            -- directions sampled around each circle step
local ROUTE_STEPS = 16          -- sample route ~150 m ahead (covers max distance setting)
local GUIDE_INTERVAL_MS = 400   -- how often (ms) new flight targets are issued
local FLY_SPEED = 3.0           -- flight task move blend ratio (1 slow, 3 fastest) for wing animation
local FLAP_RATE = 1.5           -- wing flap speed multiplier
local SPEED_MARGIN = 15         -- max speed advantage over player (m/s)
local MIN_SPEED = 2             -- min speed so birds do not stall mid-air (m/s)
local FLY_AWAY_MS = 5000        -- delay (ms) before deleting dismissed birds
local NOTICE_MS = 2500          -- duration (ms) for on-screen setting change feedback
local V_HEIGHT_STEP = 0.2       -- subtle height stagger per rank to prevent wing overlap (m)
local V_LOCK_GAIN = 1.2         -- soft spring keeping wingmen in V-formation naturally
local VEL_SMOOTH = 3.2          -- exponential velocity smoothing rate (1/s) for organic banking/transitions
local HDG_SMOOTH = 4.5          -- exponential heading turn rate (1/s)
local VDIR_SMOOTH = 2.5         -- formation axis turn rate (1/s)
local ARRIVE_DIST = 22          -- distance from waypoint (m) to start circling overhead
local CIRCLE_RADIUS = 6.5       -- airborne circling radius at destination or while waiting (m)
local CIRCLE_PERIOD_S = 6.0     -- seconds per full revolution while circling
local IDLE_ENTER_SPD = 1.0      -- player speed below this triggers waiting circle
local IDLE_EXIT_SPD = 1.8       -- player speed above this resumes V-formation
local RETREAT_MARGIN = 15       -- pull flock back if it gets more than this (m) past desired distance
local RESPAWN_DIST = 260        -- if player fast-travels/teleports farther than this, respawn flock nearby
local HIGH_ENTRY_ALT = 22       -- extra spawn altitude (m) when High-Altitude Entry is enabled
local WAVE_MIN_GAP_MS = 2500    -- min quiet time between random thermal waves per bird
local WAVE_MAX_GAP_MS = 7500    -- max quiet time between random thermal waves per bird
local WAVE_MIN_DUR_MS = 2200    -- min duration of a single wave arc
local WAVE_MAX_DUR_MS = 3600    -- max duration of a single wave arc
local DRIFT_SIDE_AMP = 0.25     -- subtle lateral breathing amplitude (m)
local DRIFT_BACK_AMP = 0.20     -- subtle fore-aft breathing amplitude (m)
local BIRDS = {
	'A_C_EAGLE_01', 'A_C_VULTURE_01', 'A_C_EGRET_01', 'A_C_HAWK_01',
	'A_C_CROW_01', 'A_C_OWL_01', 'A_C_RAVEN_01', 'A_C_GOOSECANADA_01',
}
local LANTERN_MODELS = { 'p_lantern05x', 'p_lantern04x', 'p_lantern07x', 'p_lantern09x' }
local LANTERN_OFFSET = { 0.0, -0.35, -0.18 } -- rear/tail underside of bird (x, y, z)
local BIRD_NAMES = {
	A_C_EAGLE_01 = 'Eagle',
	A_C_VULTURE_01 = 'Vulture',
	A_C_EGRET_01 = 'Egret',
	A_C_HAWK_01 = 'Hawk',
	A_C_CROW_01 = 'Crow',
	A_C_OWL_01 = 'Owl',
	A_C_RAVEN_01 = 'Raven',
	A_C_GOOSECANADA_01 = 'Canada Goose',
}
local NIGHT_HOURS = { 20, 6 }   -- hours considered nighttime
local LIGHT_COLOR = { 255, 190, 110 }
local LIGHT_RANGE = 3.5         -- tight radius so the birds themselves glow without flooding the ground
local SETTINGS_FILE = 'RedLua\\Wingman_settings.txt'

-- Configurable settings. Leader speed each frame: player_speed + (target_dist - current_ahead) * catchup.
local DEFAULTS = {
	enabled = true,
	bird = 'A_C_OWL_01',
	auto_species = false, -- auto-switch to Owl at night (disabled by default)
	bird_count = 3,       -- flock size in V-formation (odd = 1 at tip, even = 2 at tip)
	spacing = 3.5,        -- spacing between birds in formation (m)
	distance = 50,        -- lead distance ahead of player (m)
	lead_time = 2,        -- optional extra lead time at speed: speed * lead_time (0 = fixed distance)
	height = 20,          -- height above route ground (m)
	catchup = 0.5,        -- fraction of distance error closed per second
	lantern = true,       -- attach a lantern to each bird's rear
	light = false,        -- warm glow on the birds at night
	light_intensity = 16,
	organic = true,       -- [Experimental] desynced wing flaps & subtle soaring bob
	high_entry = true,    -- [Experimental] swoop in from high altitude on spawn
}
local LIMITS = {
	bird_count = { 1, 7 },
	spacing = { 1.0, 8.0 },
	distance = { 20, 140 },
	lead_time = { 0, 10 },
	height = { 1, 20 },
	catchup = { 0.1, 2 },
	light_intensity = { 0, 40 },
}
local cfg = {}
for k, v in pairs(DEFAULTS) do cfg[k] = v end

local vout = native.new('Vector3', 1)

-- RedLua corrupts plain Lua numbers passed to Hash parameters; box them in native.new('Hash', 1).
local function hash_box(h)
	local ok, box = pcall(function()
		local o = native.new('Hash', 1)
		o[0] = h
		return o
	end)
	if ok then return box end
	t.box_error = 'hash_box failed: ' .. tostring(box)
	return h
end

local function closest_route_point(x, y, z)
	if MAP:_FIND_CLOSEST_GPS_POSITION(x, y, z, vout) then return vout.x, vout.y, vout.z end
end

local function dist2(a, b) return (a[1] - b[1]) ^ 2 + (a[2] - b[2]) ^ 2 end

-- Points where the GPS route intersects the circle of radius STEP_DIST around c
local function intersections(c)
	local pts = {}
	for i = 0, RAY_COUNT - 1 do
		local a = i / RAY_COUNT * 2 * math.pi
		local rx, ry, rz = closest_route_point(c[1] + STEP_DIST * math.cos(a), c[2] + STEP_DIST * math.sin(a), c[3])
		if rx and math.abs(math.sqrt(dist2({ rx, ry }, c)) - STEP_DIST) < STEP_DIST * 0.3 then
			pts[#pts + 1] = { rx, ry, rz }
		end
	end
	return pts
end

-- Pick next route point: first step picks the end closer to waypoint, subsequent steps pick farthest from previous
-- (rejects backtracking so the trace stops cleanly at the end of the GPS route instead of ping-ponging)
local function pick_next(candidates, prev, target)
	local min_prev_d2 = (STEP_DIST * 1.2) ^ 2
	local best, best_val
	for _, s in ipairs(candidates) do
		local d = prev and dist2(s, prev) or -dist2(s, target)
		if (not prev or d >= min_prev_d2) and (not best_val or d > best_val) then
			best, best_val = s, d
		end
	end
	return best
end

-- Append straight-line points every STEP_DIST from a to b (excluding a, up to max_pts total in pts)
local function append_line(pts, a, b, max_pts)
	local dx, dy, dz = b[1] - a[1], b[2] - a[2], b[3] - a[3]
	local dist = math.sqrt(dx * dx + dy * dy)
	if dist < STEP_DIST * 0.5 then return end
	local steps = math.max(1, math.floor(dist / STEP_DIST + 0.5))
	for i = 1, steps do
		if #pts >= max_pts then break end
		local u = i / steps
		pts[#pts + 1] = { a[1] + dx * u, a[2] + dy * u, a[3] + dz * u }
	end
end

-- Trace route forward in STEP_DIST increments, including straight-line connectors
-- when the player is off-road and/or when the destination is off-road (matching the radar).
local function trace_route(px, py, pz, target, count)
	local max_pts = count + 1
	local nx, ny, nz = closest_route_point(px, py, pz)
	if not nx then
		local pts = { { px, py, pz } }
		append_line(pts, pts[1], { target[1], target[2], pz }, max_pts)
		return #pts >= 2 and pts or nil
	end

	local pts
	local gps_start
	if dist2({ px, py }, { nx, ny }) > STEP_DIST * STEP_DIST then
		-- Player is off-road: lead straight to the nearest GPS road entry first
		pts = { { px, py, pz } }
		append_line(pts, pts[1], { nx, ny, nz }, max_pts)
		gps_start = #pts
	else
		pts = { { nx, ny, nz } }
		gps_start = 1
	end

	-- Follow the GPS road from gps_start onward
	local k = gps_start
	while #pts < max_pts do
		local prev = (k > gps_start) and pts[k - 1] or nil
		local s = pick_next(intersections(pts[k]), prev, target)
		if not s then break end
		pts[#pts + 1] = s
		k = k + 1
	end

	-- If GPS road ended before an off-road destination, extend straight to the waypoint
	if #pts < max_pts and dist2(pts[#pts], target) > STEP_DIST * STEP_DIST then
		append_line(pts, pts[#pts], { target[1], target[2], pts[#pts][3] }, max_pts)
	end
	return pts
end

-- Heading from a to b in game degrees (0 = north, counter-clockwise)
local function heading(a, b) return math.deg(math.atan2(b[2] - a[2], b[1] - a[1])) - 90 end

local function desired_distance(speed) return math.max(cfg.distance, speed * cfg.lead_time) end

-- Route point index where the flock front should be positioned for a given player speed
local function lead_index(speed)
	return math.floor(desired_distance(speed) / STEP_DIST + 0.999) + 1
end

-- Desired leader speed: player speed plus proportional correction for distance error
local function bird_speed(player_speed, ahead)
	local s = player_speed + cfg.catchup * (desired_distance(player_speed) - ahead)
	return math.max(MIN_SPEED, math.min(s, player_speed + SPEED_MARGIN))
end

-- Target route index for leader: at least min_idx, always at least one step ahead of leader's nearest point
local function forward_target(pts, bird_pos, min_idx)
	local best_i, best_d = 1, nil
	for i, c in ipairs(pts) do
		local d = dist2(c, bird_pos)
		if not best_d or d < best_d then best_i, best_d = i, d end
	end
	return math.min(math.max(min_idx, best_i + 1), #pts)
end

-- Symmetric V-formation local offset (side, back, height) for bird i out of n:
-- Odd n: 1 bird at the tip (0, 0), pairs trailing left/right.
-- Even n: 2 birds side-by-side at the tip (-0.5s, +0.5s), pairs trailing symmetrically.
local function formation_offset(i, n, sp)
	sp = sp or cfg.spacing
	if n % 2 == 1 then
		if i <= 1 then return 0, 0, 0 end
		local rank = math.floor(i / 2)
		local sign = (i % 2 == 0) and -1 or 1
		return sign * rank * sp, -rank * sp, rank * V_HEIGHT_STEP
	else
		local rank = math.floor((i - 1) / 2)
		local sign = (i % 2 == 1) and -1 or 1
		return sign * (rank + 0.5) * sp, -rank * sp, rank * V_HEIGHT_STEP
	end
end

-- Convert local V-formation offset into world (dx, dy, dz) given unit forward vector (fx, fy)
local function world_offset(i, n, fx, fy)
	local side, back, dz = formation_offset(i, n)
	local rx, ry = fy, -fx -- right vector perpendicular to (fx, fy)
	return rx * side + fx * back, ry * side + fy * back, dz
end

local function is_night(hour) return hour >= NIGHT_HOURS[1] or hour < NIGHT_HOURS[2] end

---------------------------------------------------------------- settings persistence
local function save_settings()
	pcall(function()
		local f = assert(io.open(SETTINGS_FILE, 'w'))
		for k in pairs(DEFAULTS) do f:write(k, '=', tostring(cfg[k]), '\n') end
		f:close()
	end)
end

-- Parse "key=value" lines; unknown keys, invalid types, and out-of-range values are ignored or clamped
local function parse_settings(text)
	local out = {}
	for k, v in text:gmatch('([%w_]+)=([^\n\r]*)') do
		local def = DEFAULTS[k]
		if type(def) == 'boolean' and (v == 'true' or v == 'false') then
			out[k] = (v == 'true')
		elseif type(def) == 'number' and tonumber(v) then
			local lim = LIMITS[k]
			local val = math.max(lim[1], math.min(lim[2], tonumber(v)))
			if k == 'bird_count' then val = math.floor(val + 0.5) end
			out[k] = val
		elseif type(def) == 'string' and BIRD_NAMES[v] then
			out[k] = v
		end
	end
	return out
end

local function load_settings()
	pcall(function()
		local f = io.open(SETTINGS_FILE, 'r')
		if not f then return end
		local text = f:read('*a')
		f:close()
		for k, v in pairs(parse_settings(text)) do cfg[k] = v end
	end)
end

---------------------------------------------------------------- on-screen notice
local function show_notice(msg)
	t.notice = msg
	local ok, now = pcall(function() return MISC:GET_GAME_TIMER() end)
	t.notice_until = (ok and now or 0) + NOTICE_MS
end

local function draw_notice(now)
	if not t.notice or now >= (t.notice_until or 0) then
		t.notice = nil
		return
	end
	HUD:_SET_TEXT_COLOR(255, 240, 200, 255)
	HUD:_DISPLAY_TEXT(MISC:VAR_STRING(10, 'LITERAL_STRING', '[Wingman] ' .. t.notice), 0.02, 0.90)
end

---------------------------------------------------------------- guide flock
local function delete_entry_lantern(entry)
	if entry and entry.lantern then
		OBJECT:DELETE_OBJECT(entry.lantern)
		entry.lantern = nil
	end
end

local function attach_lantern(entry)
	if not cfg.lantern or not t.lantern_model or not entry or not entry.ped then return end
	if not STREAMING:HAS_MODEL_LOADED(t.lantern_model.box) then
		STREAMING:REQUEST_MODEL(t.lantern_model.box, false)
		return
	end
	local b = ENTITY:GET_ENTITY_COORDS(entry.ped, true, true)
	local obj = OBJECT:CREATE_OBJECT(t.lantern_model.box, b.x, b.y, b.z, false, false, false, false, false)
	ENTITY:SET_ENTITY_COLLISION(obj, false, false)
	ENTITY:ATTACH_ENTITY_TO_ENTITY(
		obj, entry.ped, 0,
		LANTERN_OFFSET[1], LANTERN_OFFSET[2], LANTERN_OFFSET[3],
		0.0, 0.0, 0.0,
		false, false, false, false, 2, true, false, false
	)
	entry.lantern = obj
end

local function delete_entry(entry)
	if not entry then return end
	delete_entry_lantern(entry)
	if entry.ped then PED:DELETE_PED(entry.ped) end
end

local function dismiss_entry(entry)
	if not entry or not entry.ped then return end
	TASK:TASK_FLY_AWAY(entry.ped, PLAYER:PLAYER_PED_ID())
	t.departing[#t.departing + 1] = { entry.ped, MISC:GET_GAME_TIMER() + FLY_AWAY_MS, entry.lantern }
end

local function fly_away_all()
	for i = #t.birds, 1, -1 do
		dismiss_entry(t.birds[i])
		t.birds[i] = nil
	end
	t.target, t.ahead, t.vdir, t.circle, t.retreating = nil, nil, nil, nil, nil
end

local function trim_flock()
	while #t.birds > cfg.bird_count do
		dismiss_entry(t.birds[#t.birds])
		t.birds[#t.birds] = nil
	end
end

local function active_bird_name()
	if cfg.auto_species then
		if is_night(CLOCK:GET_CLOCK_HOURS()) then
			for _, m in ipairs(t.models) do if m.name == 'A_C_OWL_01' then return 'A_C_OWL_01' end end
			return 'A_C_CROW_01'
		elseif cfg.bird == 'A_C_OWL_01' then
			return 'A_C_EAGLE_01'
		end
	end
	return cfg.bird
end

local function selected_model()
	local target_name = active_bird_name()
	for _, m in ipairs(t.models) do if m.name == target_name then return m end end
	return t.models[1]
end

local function is_bird_ok(ped)
	if not ped or not ENTITY:DOES_ENTITY_EXIST(ped) then return false end
	if ENTITY:IS_ENTITY_DEAD(ped) or PED:IS_PED_RAGDOLL(ped) or PED:IS_PED_INJURED(ped) then return false end
	return true
end

local function spawn_member(slot_idx, total, base_pos, look_at, fx, fy)
	local model = selected_model()
	if not STREAMING:HAS_MODEL_LOADED(model.box) then
		STREAMING:REQUEST_MODEL(model.box, false)
		t.status = model.name .. ' loading'
		return nil
	end
	local ox, oy, oz = world_offset(slot_idx, total, fx, fy)
	local entry_alt = cfg.high_entry and HIGH_ENTRY_ALT or 0
	local hdg = heading(base_pos, look_at) % 360
	local ped = PED:CREATE_PED(
		model.box,
		base_pos[1] + ox, base_pos[2] + oy, base_pos[3] + cfg.height + oz + entry_alt,
		hdg,
		false, false, false, false
	)
	PED:_SET_RANDOM_OUTFIT_VARIATION(ped, true) -- required in RDR2 or scripted peds remain invisible
	ENTITY:SET_ENTITY_INVINCIBLE(ped, true) -- prevent crashing into trees/cliffs from incapacitating birds
	PED:SET_PED_CAN_RAGDOLL(ped, false)
	PED:SET_BLOCKING_OF_NON_TEMPORARY_EVENTS(ped, true) -- prevent fleeing from player
	PED:SET_PED_FLEE_ATTRIBUTES(ped, 0, false)
	PED:SET_PED_KEEP_TASK(ped, true)
	PED:SET_PED_MAX_MOVE_BLEND_RATIO(ped, FLY_SPEED)
	local flap = cfg.organic and (FLAP_RATE + ((slot_idx % 3) - 1) * 0.14) or FLAP_RATE
	PED:SET_PED_MOVE_RATE_OVERRIDE(ped, flap)
	local entry = {
		ped = ped,
		lantern = nil,
		model = model.name,
		phase = (slot_idx - 1) * 1.37,
		vx = fx * MIN_SPEED,
		vy = fy * MIN_SPEED,
		vz = cfg.high_entry and -2.5 or 0,
		hdg = hdg,
	}
	pcall(attach_lantern, entry)
	t.spawn_count = t.spawn_count + 1
	return entry
end

local function mount_speed(ped)
	return ENTITY:GET_ENTITY_SPEED(PED:IS_PED_ON_MOUNT(ped) and PED:GET_MOUNT(ped) or ped)
end

local function draw_flock_lights()
	if not (cfg.light and cfg.light_intensity > 0 and is_night(CLOCK:GET_CLOCK_HOURS())) then return end
	for i = 1, #t.birds do
		local entry = t.birds[i]
		if entry and entry.ped then
			local lp = (entry.lantern and ENTITY:DOES_ENTITY_EXIST(entry.lantern))
				and ENTITY:GET_ENTITY_COORDS(entry.lantern, true, true)
				or ENTITY:GET_ENTITY_COORDS(entry.ped, true, true)
			GRAPHICS:DRAW_LIGHT_WITH_RANGE(lp.x, lp.y, lp.z, LIGHT_COLOR[1], LIGHT_COLOR[2], LIGHT_COLOR[3], LIGHT_RANGE, cfg.light_intensity)
		end
	end
end

-- Random intermittent thermal wave + subtle breathing micro-drift per bird (only when Organic Motion is enabled)
local function organic_offset(entry, now)
	if not cfg.organic or not entry then return 0, 0, 0 end
	local dz = 0
	if not entry.wave_next then
		-- Stagger initial wave start across birds so they don't all rise together
		entry.wave_next = now + math.random(500, WAVE_MAX_GAP_MS)
	end
	if entry.wave_start then
		local u = (now - entry.wave_start) / entry.wave_dur
		if u >= 1 then
			entry.wave_start = nil
			entry.wave_next = now + math.random(WAVE_MIN_GAP_MS, WAVE_MAX_GAP_MS)
		elseif u > 0 then
			local bell = math.sin(u * math.pi)
			dz = entry.wave_amp * (bell * bell) -- C1-smooth rise and settle
		end
	elseif now >= entry.wave_next then
		entry.wave_start = now
		entry.wave_dur = math.random(WAVE_MIN_DUR_MS, WAVE_MAX_DUR_MS)
		if math.random() < 0.75 or cfg.height <= 2 then
			-- Upward thermal lift (+0.45 to +1.05 m)
			entry.wave_amp = 0.45 + math.random() * 0.60
		else
			-- Occasional gentle dip (-0.15 to -0.30 m)
			entry.wave_amp = -(0.15 + math.random() * 0.15)
		end
	end
	local ph = entry.phase or 0
	local sec = now / 1000
	local dside = math.sin(sec * 0.55 + ph * 1.7) * DRIFT_SIDE_AMP
	local dback = math.cos(sec * 0.43 + ph * 2.3) * DRIFT_BACK_AMP
	return dside, dback, dz
end

-- Smoothly steer a single bird's velocity and heading so every transition arcs naturally with inertia
local function steer_bird(entry, des_vx, des_vy, des_vz, dt)
	local av = 1 - math.exp(-VEL_SMOOTH * dt)
	entry.vx = (entry.vx or des_vx) + (des_vx - (entry.vx or des_vx)) * av
	entry.vy = (entry.vy or des_vy) + (des_vy - (entry.vy or des_vy)) * av
	entry.vz = (entry.vz or des_vz) + (des_vz - (entry.vz or des_vz)) * av
	ENTITY:SET_ENTITY_VELOCITY(entry.ped, entry.vx, entry.vy, entry.vz)

	local hspd = math.sqrt(entry.vx * entry.vx + entry.vy * entry.vy)
	if hspd > 0.3 then
		local target_hdg = (math.deg(math.atan2(entry.vy, entry.vx)) - 90) % 360
		local cur = entry.hdg or target_hdg
		local diff = (target_hdg - cur + 540) % 360 - 180
		local ah = 1 - math.exp(-HDG_SMOOTH * dt)
		entry.hdg = (cur + diff * ah) % 360
		ENTITY:SET_ENTITY_HEADING(entry.ped, entry.hdg)
	end
end

-- Continuous airborne circling (used both at destination and while waiting for a stationary player)
local function update_circle_velocity(now, dt)
	local cir = t.circle
	local n = #t.birds
	if not cir or n == 0 then return end
	local omega = 2 * math.pi / CIRCLE_PERIOD_S
	local elapsed = (now - cir.start) / 1000
	local rad = math.max(CIRCLE_RADIUS, cfg.spacing * 1.5)
	local tang_spd = rad * omega
	local base_ang = cir.base_ang or 0

	for i = 1, n do
		local entry = t.birds[i]
		if entry and is_bird_ok(entry.ped) then
			local ang = base_ang - (i - 1) / n * 2 * math.pi + elapsed * omega
			local _, _, bob = organic_offset(entry, now)
			local sx = cir.x + rad * math.cos(ang)
			local sy = cir.y + rad * math.sin(ang)
			local sz = cir.z + cfg.height + bob
			local b = ENTITY:GET_ENTITY_COORDS(entry.ped, true, true)
			local tx, ty = -math.sin(ang), math.cos(ang)
			local vx = tx * tang_spd + (sx - b.x) * 1.2
			local vy = ty * tang_spd + (sy - b.y) * 1.2
			local vz = (sz - b.z) * 1.2
			local spd = math.sqrt(vx * vx + vy * vy + vz * vz)
			if spd > 12 then
				local sc = 12 / spd
				vx, vy, vz = vx * sc, vy * sc, vz * sc
			end
			steer_bird(entry, vx, vy, vz, dt)
		end
	end
	draw_flock_lights()
end

-- Every frame: steer flock in symmetric V-formation or airborne circle, draw night light on each bird
local function update_velocity(now)
	local dt = t.last_vel_time and math.min(0.1, math.max(0.001, (now - t.last_vel_time) / 1000)) or 0.016
	t.last_vel_time = now
	if t.circle then update_circle_velocity(now, dt); return end
	local leader = t.birds[1]
	if not leader or not is_bird_ok(leader.ped) or not t.target or not t.forward then return end
	local n = #t.birds
	local ped = PLAYER:PLAYER_PED_ID()
	local p = ENTITY:GET_ENTITY_COORDS(ped, true, true)
	local lb = ENTITY:GET_ENTITY_COORDS(leader.ped, true, true)
	local fx, fy = t.forward[1], t.forward[2]
	t.ahead = (lb.x - p.x) * fx + (lb.y - p.y) * fy

	local vfx0, vfy0 = (t.vdir and t.vdir[1]) or fx, (t.vdir and t.vdir[2]) or fy
	local lox, loy, loz = world_offset(1, n, vfx0, vfy0)
	local _, _, lbob = organic_offset(leader, now)
	local dx = (t.target[1] + lox) - lb.x
	local dy = (t.target[2] + loy) - lb.y
	local dz = (t.target[3] + loz + lbob) - lb.z
	local len = math.sqrt(dx * dx + dy * dy + dz * dz)
	local pspd = mount_speed(ped)
	local des_lvx, des_lvy, des_lvz = 0, 0, 0
	if len >= 1.5 then
		local spd
		if t.retreating then
			-- Player is riding away from destination: match pace and pull back to desired distance on destination side
			local excess = math.max(0, t.ahead - desired_distance(pspd))
			spd = math.max(MIN_SPEED, math.min(pspd + SPEED_MARGIN, pspd + cfg.catchup * excess))
		else
			spd = bird_speed(pspd, t.ahead)
		end
		des_lvx, des_lvy, des_lvz = dx / len * spd, dy / len * spd, dz / len * spd
	elseif t.vdir then
		des_lvx, des_lvy, des_lvz = t.vdir[1] * MIN_SPEED, t.vdir[2] * MIN_SPEED, 0
	end
	steer_bird(leader, des_lvx, des_lvy, des_lvz, dt)
	local lvx, lvy, lvz = leader.vx, leader.vy, leader.vz

	-- Orient the V-formation smoothly along the leader's actual smoothed velocity direction
	local hlen = math.sqrt(lvx * lvx + lvy * lvy)
	if hlen > 0.3 then
		local nx, ny = lvx / hlen, lvy / hlen
		if t.vdir then
			local ad = 1 - math.exp(-VDIR_SMOOTH * dt)
			local bx, by = t.vdir[1] + (nx - t.vdir[1]) * ad, t.vdir[2] + (ny - t.vdir[2]) * ad
			local bl = math.sqrt(bx * bx + by * by)
			if bl > 0.01 then t.vdir = { bx / bl, by / bl } else t.vdir = { nx, ny } end
		else
			t.vdir = { nx, ny }
		end
	end
	local vfx, vfy = (t.vdir and t.vdir[1]) or fx, (t.vdir and t.vdir[2]) or fy
	local max_wing_spd = pspd + SPEED_MARGIN + 4

	-- Anchor every wingman relative to leader's offset so even counts (2 at tip) stay centered on the route
	local o1x, o1y, o1z = world_offset(1, n, vfx, vfy)
	for i = 2, n do
		local entry = t.birds[i]
		if entry and is_bird_ok(entry.ped) then
			local wb = ENTITY:GET_ENTITY_COORDS(entry.ped, true, true)
			local ox, oy, oz = world_offset(i, n, vfx, vfy)
			local dside, dback, wbob = organic_offset(entry, now)
			local rx, ry = vfy, -vfx
			local sx = lb.x + (ox - o1x) + rx * dside + vfx * dback
			local sy = lb.y + (oy - o1y) + ry * dside + vfy * dback
			local sz = lb.z + (oz - o1z) + wbob
			local vx = lvx + (sx - wb.x) * V_LOCK_GAIN
			local vy = lvy + (sy - wb.y) * V_LOCK_GAIN
			local vz = lvz + (sz - wb.z) * V_LOCK_GAIN
			local wspd = math.sqrt(vx * vx + vy * vy + vz * vz)
			if wspd > max_wing_spd then
				local scale = max_wing_spd / wspd
				vx, vy, vz = vx * scale, vy * scale, vz * scale
			end
			steer_bird(entry, vx, vy, vz, dt)
		end
	end

	draw_flock_lights()
end

local function update_guide(now)
	if not cfg.enabled then return end
	if not MAP:IS_WAYPOINT_ACTIVE() then
		if #t.birds > 0 then fly_away_all() end
		t.status = 'No active waypoint'
		return
	end
	local ped = PLAYER:PLAYER_PED_ID()
	local p = ENTITY:GET_ENTITY_COORDS(ped, true, true)
	local pspd = mount_speed(ped)
	local w = MAP:_GET_WAYPOINT_COORDS()

	-- If Auto Day/Night species is enabled and time-of-day species changed, smoothly swap flock
	if cfg.auto_species and t.birds[1] and t.birds[1].model ~= active_bird_name() then
		fly_away_all()
	end

	-- Remove any missing, dead, or incapacitated birds (detach lantern & let them drop naturally before cleanup)
	for i = #t.birds, 1, -1 do
		local entry = t.birds[i]
		if not is_bird_ok(entry.ped) then
			delete_entry_lantern(entry)
			if entry.ped and ENTITY:DOES_ENTITY_EXIST(entry.ped) then
				t.departing[#t.departing + 1] = { entry.ped, now + FLY_AWAY_MS, nil }
			end
			table.remove(t.birds, i)
		end
	end
	trim_flock()

	-- If player teleported / rode far away from the flock (e.g. fast travel), cleanly respawn nearby
	if t.birds[1] then
		local lb0 = ENTITY:GET_ENTITY_COORDS(t.birds[1].ped, true, true)
		if dist2({ lb0.x, lb0.y }, { p.x, p.y }) > RESPAWN_DIST * RESPAWN_DIST then
			for i = #t.birds, 1, -1 do
				delete_entry(t.birds[i])
				t.birds[i] = nil
			end
			t.target, t.ahead, t.vdir, t.circle, t.retreating = nil, nil, nil, nil, nil
		end
	end

	-- Exit destination circle if waypoint moved significantly or player rode far away from destination
	if t.circle and t.circle.kind == 'arrive' then
		local far_from_dest = dist2({ p.x, p.y }, { w.x, w.y }) > (ARRIVE_DIST + cfg.distance + 20) ^ 2
		if dist2({ t.circle.wx, t.circle.wy }, { w.x, w.y }) > 30 * 30 or far_from_dest then
			t.circle = nil
		end
	end
	-- Exit waiting circle once player starts moving again
	if t.circle and t.circle.kind == 'idle' and pspd > IDLE_EXIT_SPD then
		t.circle = nil
	end

	-- Enter destination circle if leader reached waypoint (always centered on exact w.x, w.y — even off-road)
	if t.birds[1] and (not t.circle or t.circle.kind ~= 'arrive') then
		local lb = ENTITY:GET_ENTITY_COORDS(t.birds[1].ped, true, true)
		if dist2({ lb.x, lb.y }, { w.x, w.y }) < ARRIVE_DIST * ARRIVE_DIST then
			local gx, gy, gz = closest_route_point(w.x, w.y, lb.z)
			local cz
			if w.z and math.abs(w.z) > 1 then
				cz = w.z
			elseif gx and dist2({ w.x, w.y }, { gx, gy }) < 15 * 15 then
				cz = gz
			else
				cz = lb.z - cfg.height
			end
			local base_ang = math.atan2(lb.y - w.y, lb.x - w.x)
			t.circle = { kind = 'arrive', x = w.x, y = w.y, z = cz, wx = w.x, wy = w.y, start = now, base_ang = base_ang }
		end
	end

	-- Enter waiting circle if player stopped moving and flock is roughly at desired distance ahead
	if t.birds[1] and not t.circle and pspd < IDLE_ENTER_SPD then
		local ah = t.ahead or 0
		if ah >= cfg.distance - 5 and ah <= cfg.distance + RETREAT_MARGIN then
			local lb = ENTITY:GET_ENTITY_COORDS(t.birds[1].ped, true, true)
			local gx, gy, gz = closest_route_point(lb.x, lb.y, lb.z)
			local cz = (gx and dist2({ lb.x, lb.y }, { gx, gy }) < 15 * 15) and gz or (lb.z - cfg.height)
			local base_ang = math.atan2(lb.y - p.y, lb.x - p.x)
			t.circle = { kind = 'idle', x = lb.x, y = lb.y, z = cz, start = now, base_ang = base_ang }
		end
	end

	-- Keep circling (destination or waiting for player)
	if t.circle then
		local n = #t.birds
		local omega = 2 * math.pi / CIRCLE_PERIOD_S
		local elapsed = (now - t.circle.start) / 1000
		local rad = math.max(CIRCLE_RADIUS, cfg.spacing * 1.5)
		local base_ang = t.circle.base_ang or 0
		for i = 1, n do
			local ang = base_ang - (i - 1) / n * 2 * math.pi + elapsed * omega + 0.4
			TASK:TASK_FLY_TO_COORD(t.birds[i].ped, 2.0, t.circle.x + rad * math.cos(ang), t.circle.y + rad * math.sin(ang), t.circle.z + cfg.height, false, false)
		end
		t.status = t.circle.kind == 'arrive' and 'Circling destination' or 'Waiting overhead'
		return
	end

	local pts = trace_route(p.x, p.y, p.z, { w.x, w.y }, ROUTE_STEPS)
	if not pts or #pts < 2 then t.status = 'Route unavailable'; return end
	local idx = math.min(lead_index(pspd), #pts - 1)
	local ix, iy = pts[2][1] - pts[1][1], pts[2][2] - pts[1][2]
	local len = math.sqrt(ix * ix + iy * iy)
	t.forward = { ix / len, iy / len }

	-- Spawn missing flock members
	if #t.birds < cfg.bird_count then
		local base = pts[idx]
		local look = pts[idx + 1]
		local sfx, sfy = look[1] - base[1], look[2] - base[2]
		local slen = math.sqrt(sfx * sfx + sfy * sfy)
		if slen > 0.01 then sfx, sfy = sfx / slen, sfy / slen else sfx, sfy = t.forward[1], t.forward[2] end
		if t.birds[1] then
			local lb = ENTITY:GET_ENTITY_COORDS(t.birds[1].ped, true, true)
			sfx, sfy = (t.vdir and t.vdir[1]) or sfx, (t.vdir and t.vdir[2]) or sfy
			base = { lb.x, lb.y, lb.z - cfg.height }
			look = { lb.x + sfx * STEP_DIST, lb.y + sfy * STEP_DIST, lb.z - cfg.height }
		end
		local spawned_any = false
		while #t.birds < cfg.bird_count do
			local entry = spawn_member(#t.birds + 1, cfg.bird_count, base, look, sfx, sfy)
			if not entry then return end
			t.birds[#t.birds + 1] = entry
			spawned_any = true
		end
		if spawned_any then
			t.vdir = t.vdir or { sfx, sfy }
			t.status = string.format('%s x%d spawned', cfg.bird, #t.birds)
		end
	end

	-- Ensure lanterns are attached if enabled
	if cfg.lantern then
		for i = 1, #t.birds do
			local entry = t.birds[i]
			if not entry.lantern or not ENTITY:DOES_ENTITY_EXIST(entry.lantern) then
				entry.lantern = nil
				pcall(attach_lantern, entry)
			end
		end
	end

	local leader = t.birds[1]
	if not leader then return end
	local n = #t.birds
	if t.ahead then t.status = string.format('Flock (%d) %d m ahead', n, math.floor(t.ahead / 10 + 0.5) * 10) end
	local lb = ENTITY:GET_ENTITY_COORDS(leader.ped, true, true)
	local want_dist = desired_distance(pspd)
	local ahead_now = (lb.x - p.x) * t.forward[1] + (lb.y - p.y) * t.forward[2]
	-- Hysteresis: if player rides away and flock falls too far ahead, pull back to pts[idx] (destination side)
	if ahead_now > want_dist + RETREAT_MARGIN then
		t.retreating = true
	elseif ahead_now <= want_dist + 4 then
		t.retreating = false
	end

	local last_pt = pts[#pts]
	if t.retreating then
		local slot = pts[idx]
		t.target = { slot[1], slot[2], slot[3] + cfg.height }
	else
		local tgt_idx = forward_target(pts, { lb.x, lb.y }, idx + 1)
		-- Near the end of the GPS road (or off-road waypoint), fly straight toward the waypoint so birds never jitter
		if (tgt_idx >= #pts and dist2({ lb.x, lb.y }, last_pt) < (STEP_DIST * 2.5) ^ 2)
			or dist2({ lb.x, lb.y }, { w.x, w.y }) < (ARRIVE_DIST + 25) ^ 2 then
			t.target = { w.x, w.y, last_pt[3] + cfg.height }
		else
			local tgt = pts[tgt_idx]
			t.target = { tgt[1], tgt[2], tgt[3] + cfg.height }
		end
	end
	local dfx, dfy = (t.vdir and t.vdir[1]) or t.forward[1], (t.vdir and t.vdir[2]) or t.forward[2]
	for i = 1, n do
		local ox, oy, oz = world_offset(i, n, dfx, dfy)
		TASK:TASK_FLY_TO_COORD(t.birds[i].ped, FLY_SPEED, t.target[1] + ox, t.target[2] + oy, t.target[3] + oz, false, false)
	end
end

local function cleanup_departing(now, force_all)
	for i = #t.departing, 1, -1 do
		if force_all or now > t.departing[i][2] then
			if t.departing[i][3] then OBJECT:DELETE_OBJECT(t.departing[i][3]) end
			PED:DELETE_PED(t.departing[i][1])
			table.remove(t.departing, i)
		end
	end
end

---------------------------------------------------------------- menu (F7 -> Scripts -> Wingman.lua -> Script's menu)
-- NOTE: RedLua's menu.set() must ONLY be called when OnTick(build_menu) passes true.
-- Calling menu.set() again later causes GC of the old MenuLua to clear MY_MENU_CLASS (erasing the menu)
-- and frees menus still held by MenuController. Static titles + on-screen notices avoid that completely.
local function set_bird(name)
	cfg.bird = name
	pcall(fly_away_all)
	save_settings()
	show_notice('Bird: ' .. (BIRD_NAMES[name] or name))
end

local function adjust_number(key, delta, label, unit)
	local lim = LIMITS[key]
	local val = math.max(lim[1], math.min(lim[2], math.floor((cfg[key] + delta) * 10 + 0.5) / 10))
	if key == 'bird_count' then val = math.floor(val + 0.5) end
	cfg[key] = val
	if key == 'bird_count' then pcall(trim_flock) end
	save_settings()
	show_notice(string.format('%s: %s%s', label, tostring(cfg[key]), unit))
end

local function number_submenu(label, key, step, unit)
	return {
		type = LUAMENU_ITEM_MENU,
		title = string.format('%s (+/- %s%s)', label, tostring(step), unit),
		menu = {
			title = label,
			items = {
				{ type = LUAMENU_ITEM_BUTTON, title = string.format('+ %s%s', tostring(step), unit),
					onclick = function() adjust_number(key, step, label, unit) end },
				{ type = LUAMENU_ITEM_BUTTON, title = string.format('- %s%s', tostring(step), unit),
					onclick = function() adjust_number(key, -step, label, unit) end },
				{ type = LUAMENU_ITEM_BUTTON, title = 'Show current value',
					onclick = function() show_notice(string.format('%s: %s%s', label, tostring(cfg[key]), unit)) end },
			},
		},
	}
end

local function build_menu()
	local bird_items = {}
	for _, m in ipairs(t.models) do
		bird_items[#bird_items + 1] = {
			type = LUAMENU_ITEM_BUTTON,
			title = BIRD_NAMES[m.name] or m.name,
			onclick = function() set_bird(m.name) end,
		}
	end
	return {
		title = 'Wingman',
		items = {
			{
				type = LUAMENU_ITEM_SWITCHABLE,
				title = 'Guide Flock',
				initial = cfg.enabled,
				onclick = function()
					cfg.enabled = not cfg.enabled
					if not cfg.enabled then pcall(fly_away_all) end
					save_settings()
					show_notice('Guide Flock: ' .. (cfg.enabled and 'ON' or 'OFF'))
					return cfg.enabled
				end,
			},
			{
				type = LUAMENU_ITEM_MENU,
				title = 'Bird Species',
				menu = { title = 'Bird Species', items = bird_items },
			},
			{
				type = LUAMENU_ITEM_SWITCHABLE,
				title = 'Auto Species (Night Owl)',
				initial = cfg.auto_species,
				onclick = function()
					cfg.auto_species = not cfg.auto_species
					pcall(fly_away_all)
					save_settings()
					show_notice('Auto Species: ' .. (cfg.auto_species and 'ON' or 'OFF'))
					return cfg.auto_species
				end,
			},
			number_submenu('Bird Count (V-Shape)', 'bird_count', 1, ''),
			number_submenu('Formation Spacing', 'spacing', 0.5, ' m'),
			number_submenu('Distance', 'distance', 10, ' m'),
			number_submenu('Gallop Lead Time', 'lead_time', 1, ' s'),
			number_submenu('Flight Height', 'height', 1, ' m'),
			number_submenu('Catch-up Rate', 'catchup', 0.1, ''),
			{
				type = LUAMENU_ITEM_SWITCHABLE,
				title = 'Bird Lantern',
				initial = cfg.lantern,
				onclick = function()
					cfg.lantern = not cfg.lantern
					if cfg.lantern then
						for i = 1, #t.birds do pcall(attach_lantern, t.birds[i]) end
					else
						for i = 1, #t.birds do pcall(delete_entry_lantern, t.birds[i]) end
					end
					save_settings()
					show_notice('Bird Lantern: ' .. (cfg.lantern and 'ON' or 'OFF'))
					return cfg.lantern
				end,
			},
			{
				type = LUAMENU_ITEM_SWITCHABLE,
				title = 'Night Light',
				initial = cfg.light,
				onclick = function()
					cfg.light = not cfg.light
					save_settings()
					show_notice('Night Light: ' .. (cfg.light and 'ON' or 'OFF'))
					return cfg.light
				end,
			},
			number_submenu('Light Intensity', 'light_intensity', 2, ''),
			{
				type = LUAMENU_ITEM_MENU,
				title = 'Experimental',
				menu = {
					title = 'Experimental',
					items = {
						{
							type = LUAMENU_ITEM_SWITCHABLE,
							title = 'Organic Motion (Bob & Flap)',
							initial = cfg.organic,
							onclick = function()
								cfg.organic = not cfg.organic
								save_settings()
								show_notice('Organic Motion: ' .. (cfg.organic and 'ON' or 'OFF'))
								return cfg.organic
							end,
						},
						{
							type = LUAMENU_ITEM_SWITCHABLE,
							title = 'High-Altitude Entry',
							initial = cfg.high_entry,
							onclick = function()
								cfg.high_entry = not cfg.high_entry
								save_settings()
								show_notice('High-Altitude Entry: ' .. (cfg.high_entry and 'ON' or 'OFF'))
								return cfg.high_entry
							end,
						},
					},
				},
			},
			{
				type = LUAMENU_ITEM_BUTTON,
				title = 'Reset to Defaults',
				onclick = function()
					for k, v in pairs(DEFAULTS) do cfg[k] = v end
					pcall(fly_away_all)
					save_settings()
					show_notice('Settings reset to defaults')
				end,
			},
		},
	}
end

local function write_log()
	-- Only log errors to RedLua\Run.log (avoid routine distance spam in release)
	local err = t.box_error or (t.status and t.status:find('ERROR:', 1, true) and t.status) or nil
	if err and err ~= t.last_log then
		print('[Wingman] ' .. err)
		t.last_log = err
	end
end

function t.OnLoad()
	-- Self-checks run with fixed test values (independent of DEFAULTS), then defaults are restored
	cfg.distance, cfg.lead_time, cfg.catchup = 60, 0, 0.5
	local back, fwd = { 0, -10 }, { 0, 10 }
	assert(pick_next({ back, fwd }, nil, { 0, 500 }) == fwd)
	assert(pick_next({ back, fwd }, { 0, -10 }, { 0, 500 }) == fwd)
	assert(pick_next({ back }, { 0, -10 }, { 0, 500 }) == nil)
	assert(pick_next({}, nil, { 0, 0 }) == nil)
	assert(math.abs(heading({ 0, 0 }, { 0, 10 })) < 0.01 and math.abs(heading({ 0, 0 }, { 10, 0 }) + 90) < 0.01)
	assert(lead_index(1) == 7 and lead_index(15) == 7)
	assert(bird_speed(12, 60) == 12)
	assert(bird_speed(12, 40) > 12 and bird_speed(12, 80) < 12)
	assert(bird_speed(12, -500) == 12 + SPEED_MARGIN and bird_speed(0, 500) == MIN_SPEED)
	assert(is_night(23) and is_night(3) and not is_night(12) and not is_night(6) and is_night(20))
	-- Odd V-formation (5 birds: 1 tip, 2 rank-1, 2 rank-2)
	local s1, b1 = formation_offset(1, 5, 2.5)
	local s2, b2 = formation_offset(2, 5, 2.5)
	local s3, b3 = formation_offset(3, 5, 2.5)
	assert(s1 == 0 and b1 == 0 and s2 == -2.5 and b2 == -2.5 and s3 == 2.5 and b3 == -2.5)
	-- Even V-formation (4 birds: 2 at front tip, 2 trailing symmetrically)
	local e1, eb1 = formation_offset(1, 4, 2.0)
	local e2, eb2 = formation_offset(2, 4, 2.0)
	local e3, eb3 = formation_offset(3, 4, 2.0)
	local e4, eb4 = formation_offset(4, 4, 2.0)
	assert(e1 == -1.0 and eb1 == 0 and e2 == 1.0 and eb2 == 0)
	assert(e3 == -3.0 and eb3 == -2.0 and e4 == 3.0 and eb4 == -2.0)
	local straight = { { 0, 0 }, { 0, 10 }, { 0, 20 }, { 0, 30 }, { 0, 40 } }
	assert(forward_target(straight, { 0, 5 }, 3) == 3)
	assert(forward_target(straight, { 0, 29 }, 3) == 5)
	assert(forward_target(straight, { 0, 45 }, 3) == 5)
	local parsed = parse_settings('distance=80\nenabled=false\nbird=A_C_CROW_01\nbird_count=4\nspacing=3.5\nheight=999\nlead_time=abc\nunknown=3\n')
	assert(parsed.distance == 80 and parsed.enabled == false and parsed.bird == 'A_C_CROW_01' and parsed.bird_count == 4 and parsed.spacing == 3.5 and parsed.height == LIMITS.height[2])
	assert(parsed.lead_time == nil and parsed.unknown == nil)
	assert(parse_settings('bird=A_C_FAKE_01').bird == nil)

	for k, v in pairs(DEFAULTS) do cfg[k] = v end
	load_settings()
	t.status, t.birds, t.departing, t.last_guide, t.spawn_count = '...', {}, {}, 0, 0
	t.models = {}
	for _, name in ipairs(BIRDS) do
		local box = hash_box(MISC:GET_HASH_KEY(name))
		if STREAMING:IS_MODEL_VALID(box) then
			t.models[#t.models + 1] = { name = name, box = box }
			STREAMING:REQUEST_MODEL(box, false)
		end
	end
	if #t.models == 0 then cfg.enabled, t.status = false, 'No valid bird models found' end
	t.lantern_model = nil
	for _, name in ipairs(LANTERN_MODELS) do
		local box = hash_box(MISC:GET_HASH_KEY(name))
		if STREAMING:IS_MODEL_VALID(box) then
			t.lantern_model = { name = name, box = box }
			STREAMING:REQUEST_MODEL(box, false)
			break
		end
	end
	print('Wingman loaded | ' .. #t.models .. ' birds | count ' .. cfg.bird_count .. ' | spacing ' .. cfg.spacing .. ' m | lantern ' .. (t.lantern_model and t.lantern_model.name or 'none'))
end

function t.OnTick(should_build_menu)
	if should_build_menu and #t.models > 0 then
		local ok, err = pcall(menu.set, build_menu())
		if not ok then t.status = 'MENU ERROR: ' .. tostring(err) end
	end
	local now = MISC:GET_GAME_TIMER()
	local ok, err = pcall(cleanup_departing, now)
	if not ok then t.status = 'CLEANUP ERROR: ' .. tostring(err) end
	if misc.iskeyjustup(VK_F8, true) and #t.models > 0 then
		cfg.enabled = not cfg.enabled
		if not cfg.enabled then pcall(fly_away_all) end
		save_settings()
		show_notice('Guide Flock: ' .. (cfg.enabled and 'ON' or 'OFF'))
		t.status = cfg.enabled and 'Guide enabled' or 'Guide disabled'
	end
	if misc.iskeyjustup(VK_F9, true) and #t.models > 0 then
		local idx = 1
		for i, m in ipairs(t.models) do if m.name == cfg.bird then idx = i end end
		set_bird(t.models[idx % #t.models + 1].name)
		t.status = 'Selected bird: ' .. cfg.bird
	end
	local ok3, err3 = pcall(update_velocity, now)
	if not ok3 then t.status = 'SPEED ERROR: ' .. tostring(err3) end
	if now - t.last_guide > GUIDE_INTERVAL_MS then
		t.last_guide = now
		local ok2, err2 = pcall(update_guide, now)
		if not ok2 then t.status = 'GUIDE ERROR: ' .. tostring(err2) end
		write_log()
	end
	pcall(draw_notice, now)
end

function t.OnStop()
	pcall(fly_away_all)
	pcall(cleanup_departing, 0, true)
	pcall(menu.remove)
end
t.OnReload = t.OnStop

return t
