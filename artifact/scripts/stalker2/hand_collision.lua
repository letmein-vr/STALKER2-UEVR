-- Empty hands stop at walls, tables and doors instead of passing through, and push loose things (cans, boxes) about.
--
-- A small sphere follows the palm with swept moves: where it stops, the hand stops, sliding along the surface. Three
-- more places (fingertips, both sides of the knuckles) are then swept from the palm, so that the whole hand keeps out.
-- The controllers are left alone: grabbing, holsters, reloads and swings work from the real hand as before; only what is
-- drawn moves (gloves: hands.setControllerOffset, IK Arms: ik.setControllerTargetFilter, the arm bends after it).
-- A hand that holds something, works on the gun or is left far behind a wall is not stopped.
-- Loose props are frozen until something wakes them: the push does (BP_DestructibleObject and its movable kinds).
local uevrUtils = require("libs/uevr_utils")
local controllers = require("libs/controllers")
local hands = require("libs/hands")
local ik = require("libs/ik")
local Config = require("Config.CONFIG")
local gameState = require("stalker2.gamestate")

local M = {}

local RADIUS = 2.0           -- cm, about half the thickness of the gloved hand
local LEAVE_BEHIND = 28.0    -- the controller this far past the surface: the hand goes back to it
local JUMP = 60.0            -- moved this far in one frame: a snap turn or teleport
local RETRY_S = 0.15         -- a hand not known to be free: how often that is looked at again
local PLACES_S = 0.1         -- how often the fingers are looked at (a fist is shorter than an open hand)
local EASE = 14.0            -- 1/s, back to the controller after leaving a surface behind
local PUSH_FROM = 12.0       -- cm/s towards the thing; slower only rests on it
local PUSH_MAX = 350.0       -- cm/s
local ARM_KG = 6.0           -- what the hand puts behind a push: lighter things move with it, heavier ones slower
local TOO_HEAVY_KG = 120.0

local WORLD_STATIC, WORLD_DYNAMIC, VEHICLE, DESTRUCTIBLE = 0, 1, 6, 7
local PUSHABLE = {
	BP_DestructibleObject_C = true, BP_DestructibleObject_Small_C = true, BP_DestructibleObject_NoVaulting_C = true,
	BP_DestructibleObject_Small_Nevaliashka_C = true, BP_DestructibleObject_Small_FireExtiguisher_C = true,
}

-- from the controller, in its axes, until the hand's own bones have been read
local PLACES = {
	[Handed.Left] = { palm = {-3, -1, -2}, {5, -1, -2}, {-3, -1, 1}, {-4, -1, -6} },
	[Handed.Right] = { palm = {-3, 1, -2}, {5, 1, -2}, {-3, 1, 1}, {-4, 1, -6} },
}
local BONES = { "middle_03", "index_01", "pinky_01" }

local collider, collider_pawn, made_at = nil, nil, 0
local weapon = nil           -- Entry.lua's currentWeaponName; nil with bare hands
local tick, frame_dt = 0, 0.011
local stepped = false        -- gloves: the view callback runs once per eye
local none_name = nil
local props = {}             -- [component address] = { can, kg, at }
local errors = 0

local function new_state()
	return { free = false, retry = 0, ease = {0, 0, 0}, off = {0, 0, 0}, places_at = 0, tick = -1, shown = false }
end
local state = { [Handed.Left] = new_state(), [Handed.Right] = new_state() }

local function log(text) uevr.params.functions.log_info("[HandCollision] " .. text) end

-- ---------------------------------------------------------------------------------------------------------------------
-- Plain vectors {x, y, z}
-- ---------------------------------------------------------------------------------------------------------------------
local function add(a, b, k) k = k or 1 return { a[1] + b[1] * k, a[2] + b[2] * k, a[3] + b[3] * k } end
local function sub(a, b) return { a[1] - b[1], a[2] - b[2], a[3] - b[3] } end
local function dot(a, b) return a[1] * b[1] + a[2] * b[2] + a[3] * b[3] end
local function len(a) return math.sqrt(dot(a, a)) end
local function of(v) return { v.X, v.Y, v.Z } end

-- The axes of an FRotator
local function axes(r)
	local p, y, l = math.rad(r.Pitch), math.rad(r.Yaw), math.rad(r.Roll)
	local sp, cp, sy, cy, sr, cr = math.sin(p), math.cos(p), math.sin(y), math.cos(y), math.sin(l), math.cos(l)
	return { cp * cy, cp * sy, sp },
		{ sr * sp * cy - cr * sy, sr * sp * sy + cr * cy, -sr * cp },
		{ -(cr * sp * cy + sr * sy), cy * sr - cr * sp * sy, cr * cp }
end
local function to_world(v, fx, fy, fz) return add(add({ fx[1] * v[1], fx[2] * v[1], fx[3] * v[1] }, fy, v[2]), fz, v[3]) end
local function to_local(v, fx, fy, fz) return { dot(v, fx), dot(v, fy), dot(v, fz) } end

-- ---------------------------------------------------------------------------------------------------------------------
-- The sphere
-- ---------------------------------------------------------------------------------------------------------------------
local function drop_collider()
	local c = collider
	collider, collider_pawn = nil, nil
	if c ~= nil then pcall(function() if UEVR_UObjectHook.exists(c) then c:K2_DestroyComponent(c) end end) end
end

-- On the player's own actor: its moves then ignore the player's body and what belongs to it.
local function get_collider()
	if pawn == nil then return nil end
	local address = pawn:get_address()
	if collider ~= nil and collider_pawn == address and (os.clock() - made_at < 3 or uevrUtils.getValid(collider) ~= nil) then return collider end
	if os.clock() - made_at < 1 then return nil end
	drop_collider()
	made_at = os.clock()
	local c = uevrUtils.create_component_of_class("Class /Script/Engine.SphereComponent", true, nil, false, pawn)
	if c == nil then return nil end
	c:SetVisibility(false, false)
	c:SetSphereRadius(RADIUS, false)
	c.bGenerateOverlapEvents = false
	c:SetCollisionObjectType(WORLD_DYNAMIC)
	c:SetCollisionResponseToAllChannels(0)
	for _, channel in ipairs({ WORLD_STATIC, WORLD_DYNAMIC, VEHICLE, DESTRUCTIBLE }) do c:SetCollisionResponseToChannel(channel, 2) end
	c:SetCollisionEnabled(1) -- found and swept only, nothing bumps into it
	collider, collider_pawn = c, address
	log("ready")
	return c
end

-- Moves the sphere from a to b. Returns where it got to, and what was in the way: { n = normal, deep = cm inside it }.
local function sweep(a, b)
	collider:K2_SetWorldLocation(uevrUtils.vector(a[1], a[2], a[3]), false, reusable_hit_result, true)
	if len(sub(b, a)) < 0.01 then return b, nil end
	collider:K2_SetWorldLocation(uevrUtils.vector(b[1], b[2], b[3]), true, reusable_hit_result, false)
	local at = of(collider:K2_GetComponentLocation())
	if len(sub(at, b)) < 0.05 then return b, nil end
	local n = of(reusable_hit_result.ImpactNormal)
	local deep = nil
	if reusable_hit_result.bStartPenetrating == true then
		n = of(reusable_hit_result.Normal)
		deep = reusable_hit_result.PenetrationDepth or 0
	end
	local l = len(n)
	if l < 0.5 then return at, { n = nil } end
	return at, { n = { n[1] / l, n[2] / l, n[3] / l }, deep = deep }
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Pushing
-- ---------------------------------------------------------------------------------------------------------------------
local function what_was_hit()
	local r = {}
	for i = 1, 18 do r[i] = {} end -- all of them: one short and the call throws
	Statics:BreakHitResult(reusable_hit_result, table.unpack(r))
	return r[10].result, r[11].result, r[6].result -- actor, component, point
end

local logged, logged_at = {}, 0
local function log_touch(actor, component, prop)
	local now = os.clock()
	local name = component ~= nil and component:get_full_name() or "?"
	if logged[name] or now - logged_at < 0.5 then return end
	logged[name], logged_at = true, now
	log(string.format("touches %s of %s%s", name:match("[^%.]+$") or name, actor ~= nil and actor:get_class():get_fname():to_string() or "?",
		prop ~= nil and prop.can and string.format(", loose, %.1f kg", prop.kg) or ""))
end

local function get_prop(actor, component)
	if actor == nil or component == nil then return nil end
	local key, now = component:get_address(), os.clock()
	local prop = props[key]
	if prop ~= nil and now - prop.at < 5 then return prop end
	prop = { can = false, kg = 0, at = now }
	props[key] = prop
	if PUSHABLE[actor:get_class():get_fname():to_string()] and component.SetSimulatePhysics ~= nil then
		prop.kg = component:GetMass()
		prop.can = prop.kg > 0 and prop.kg <= TOO_HEAVY_KG
	end
	return prop
end

-- Right after a sweep that was stopped (its hit is still in reusable_hit_result). speed: the hand's, cm/s.
local function touch(s, hit, speed)
	if s.touched_tick == tick then return end
	s.touched_tick = tick
	local ok, err = pcall(function()
		local actor, component, point = what_was_hit()
		local prop = get_prop(actor, component)
		log_touch(actor, component, prop)
		if Config.handPushObjects == false or prop == nil or not prop.can or hit.n == nil then return end
		local towards = -dot(speed, hit.n)
		if towards < PUSH_FROM then return end
		if none_name == nil then none_name = uevrUtils.fname_from_string("None") end
		if component:IsSimulatingPhysics(none_name) ~= true then
			component:SetEnableGravity(true)
			component:SetSimulatePhysics(true)
			if component:IsSimulatingPhysics(none_name) ~= true then -- a shape the physics cannot move
				component:SetSimulatePhysics(false)
				prop.can = false
				log("cannot be moved: " .. component:get_full_name())
				return
			end
		end
		component:WakeAllRigidBodies()
		-- only as much as brings it to the hand's speed: it is asked again every frame they still touch
		local away = -dot(of(component:GetPhysicsLinearVelocity(none_name)), hit.n)
		local missing = math.min(towards, PUSH_MAX) - away
		if missing <= 0 then return end
		local k = -missing * math.min(prop.kg, ARM_KG * (tonumber(Config.handPushStrength) or 1.0))
		component:AddImpulseAtLocation(uevrUtils.vector(hit.n[1] * k, hit.n[2] * k, hit.n[3] * k),
			point ~= nil and uevrUtils.vector(point.X, point.Y, point.Z) or component:K2_GetComponentLocation(), none_name)
	end)
	if not ok and not logged[tostring(err)] then
		logged[tostring(err)] = true
		log("touch failed: " .. tostring(err))
	end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- When
-- ---------------------------------------------------------------------------------------------------------------------
local function dominant() return Config.dominantHand == 1 and Handed.Right or Handed.Left end

local function carrying()
	for _, held in pairs(_G.PickupHeldMeshGetters or {}) do
		local ok, mesh = pcall(held)
		if ok and mesh ~= nil then return true end
	end
	return false
end

local function is_empty(hand)
	if Config.handCollision == false or pawn == nil then return false end
	if gameState.inMenu or gameState.isInventoryPDA or gameState.isConversation or gameState.isInCutscene or gameState.isClimbing
		or gameState.isAnimMontagePlaying or gameState.isGuitarEquipped or gameState.isMontageAttached or gameState.isWeaponModMontageActive then return false end
	if hand == dominant() then
		if weapon ~= nil then return false end
	elseif gameState.isTwoHanding or (_G.ptmBlocksTwoHanding ~= nil and _G.ptmBlocksTwoHanding() == true) then
		return false
	end
	if hand == Handed.Left and (gameState.isDetectorEquipped or carrying()) then return false end
	if hands.isIKActive() then return ik.getAccessoryStatus(hand) == nil end
	return hands.isOnController(hand)
end

-- ---------------------------------------------------------------------------------------------------------------------
-- One hand, once a frame. at, r: the controller. Returns how far the hand is kept from it (world, cm).
-- ---------------------------------------------------------------------------------------------------------------------
local function read_places(hand, s, base, fx, fy, fz)
	local now = os.clock()
	if base == nil or now < s.places_at then return end
	s.places_at = now + PLACES_S
	pcall(function()
		local mesh = hands.getHandComponent(hand)
		if uevrUtils.getValid(mesh) == nil then return end
		local side = hand == Handed.Left and "l" or "r"
		local found = {}
		for i, bone in ipairs(BONES) do
			local v = to_local(sub(of(mesh:GetSocketLocation(uevrUtils.fname_from_string("jnt_" .. side .. "_hand_" .. bone))), base), fx, fy, fz)
			if len(v) > 22 then return end
			found[i] = v
		end
		found.palm = add({ (found[2][1] + found[3][1]) / 2, (found[2][2] + found[3][2]) / 2, (found[2][3] + found[3][3]) / 2 }, { -2, 0, 0 })
		s.places = found
	end)
end

local function release(s)
	s.ease = add(s.off, s.ease)
	s.off = { 0, 0, 0 }
	s.free = false
	s.at = nil
	s.retry = os.clock() + RETRY_S
end

local function solve(hand, s, at, fx, fy, fz)
	local places = s.places or PLACES[hand]
	local palm = add(at, to_world(places.palm, fx, fy, fz))
	local before = s.palm
	s.palm = palm
	if before == nil or len(sub(palm, before)) > JUMP then
		if s.free then release(s) end
		return
	end
	local speed = sub(palm, before)
	local k = 1 / math.max(frame_dt, 0.004)
	speed = { speed[1] * k, speed[2] * k, speed[3] * k }

	if not s.free then
		-- free once nothing is between the head and the hand
		if os.clock() < s.retry then return end
		s.retry = os.clock() + RETRY_S
		local head = controllers.getControllerLocation(2)
		if head == nil then return end
		local _, hit = sweep(of(head), palm)
		if hit ~= nil then return end
		s.free, s.at = true, palm
		return
	end

	-- the palm: as far as it goes, then along the surface
	local here, goal = s.at, palm
	for i = 1, 3 do
		local hit
		here, hit = sweep(here, goal)
		if hit == nil then break end
		touch(s, hit, speed)
		if hit.n == nil then break end
		if hit.deep ~= nil then
			here = add(here, hit.n, math.min(hit.deep, 5) + 0.1)
		end
		local past = dot(sub(goal, here), hit.n)
		if past < 0 then goal = add(goal, hit.n, -past + 0.02) end
	end

	-- the rest of the hand
	for i = 1, #BONES do
		local place = add(here, to_world(sub(places[i], places.palm), fx, fy, fz))
		local got, hit = sweep(here, place)
		if hit ~= nil and hit.n ~= nil then
			touch(s, hit, speed)
			local past = -dot(sub(place, got), hit.n)
			if past > 0 then here = sweep(here, add(here, hit.n, past)) end
		end
	end

	s.at = here
	s.off = sub(here, palm)
	if len(s.off) > LEAVE_BEHIND then release(s) end
end

local spent, spent_n = 0, 0
local function step(hand, at, r, base, base_r)
	local s = state[hand]
	if s.tick == tick then return s.sum end
	s.tick = tick
	local on = is_empty(hand)
	if on and get_collider() ~= nil then
		local from = os.clock()
		read_places(hand, s, base, axes(base_r or r))
		solve(hand, s, at, axes(r))
		spent, spent_n = spent + os.clock() - from, spent_n + 1
		if spent_n == 3000 then log(string.format("%.3f ms per hand and frame", spent * 1000 / spent_n)) end
	elseif s.free or s.at ~= nil then
		release(s)
	end
	if not on then s.palm = nil end
	local k = math.exp(-frame_dt * EASE)
	s.ease = { s.ease[1] * k, s.ease[2] * k, s.ease[3] * k }
	if len(s.ease) < 0.05 then s.ease = { 0, 0, 0 } end
	s.sum = add(s.off, s.ease)
	return s.sum
end

-- A fault must never take the hands away.
local function safely(f, ...)
	if errors >= 5 then return nil end
	local ok, result = pcall(f, ...)
	if ok then return result end
	errors = errors + 1
	log("error: " .. tostring(result))
	state = { [Handed.Left] = new_state(), [Handed.Right] = new_state() }
	return nil
end

-- IK Arms: asked for by the solver
ik.setControllerTargetFilter(function(hand, loc, rot)
	local s = state[hand]
	if s == nil then return end
	local fresh = s.tick >= tick - 1 -- else the arm was on something else and is not where it was last sent
	local sum = safely(step, hand, of(loc), rot, fresh and s.last or nil, s.last_rot)
	s = state[hand]
	if sum == nil then return end
	if len(sum) > 0 then loc.X, loc.Y, loc.Z = loc.X + sum[1], loc.Y + sum[2], loc.Z + sum[3] end
	s.last = of(loc)
	s.last_rot = { Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = rot.Roll }
end)

-- Gloves: where the controllers are at their real pose
local function glove(hand)
	local controller = controllers.getController(hand, true)
	if controller == nil then return end
	local at, rot = of(controller:K2_GetComponentLocation()), controller:K2_GetComponentRotation()
	local s = state[hand]
	local sum = step(hand, at, rot, add(at, s.shown and s.sum or { 0, 0, 0 }), rot)
	if len(sum) > 0 then
		local v = to_local(sum, axes(rot))
		s.shown = hands.setControllerOffset(hand, v[1], v[2], v[3])
	elseif s.shown then
		hands.setControllerOffset(hand, 0, 0, 0)
		s.shown = false
	end
end

uevrUtils.registerPostCalculateStereoViewCallback(function(device, view_index)
	if stepped then return end
	stepped = true
	if hands.isIKActive() then return end
	safely(glove, Handed.Left)
	safely(glove, Handed.Right)
end)

-- before the arm solver's own tick
uevrUtils.registerPreEngineTickCallback(function(engine, delta)
	tick = tick + 1
	stepped = false
	frame_dt = math.min(math.max(delta or 0.011, 0.001), 0.1)
end, 1000)

-- Entry.lua, every tick of gameplay: what the dominant hand has
function M.setWeapon(name) weapon = name end

local function forget()
	drop_collider()
	props, logged = {}, {}
	state = { [Handed.Left] = new_state(), [Handed.Right] = new_state() }
end
uevrUtils.registerPreLevelChangeCallback(forget)
uevr.params.sdk.callbacks.on_script_reset(forget)

return M
