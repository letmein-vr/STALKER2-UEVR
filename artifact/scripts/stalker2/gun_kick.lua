-- The gun kicks in the hand with each shot, and the headset view stays still.
-- (Idea and the kick's source: optimumbox's STALKER2-UEVR fork; reworked for IK Arms and the manual pump.)
--
-- The game animates recoil on the character's head, on which its camera sits: with each shot the view's pitch rises
-- above the aim by about half a degree and falls back, more for heavier guns. UEVR keeps that out of the headset;
-- here the same curve, enlarged, moves the gun instead.
--
-- Only the DRAWN gun moves. The game's own tick sees it where the hand holds it, so shots go where they always went.
--   * Hands mode: the gun is moved after it has been placed for the frame (post stereo) and put back before the next
--     engine tick. The glove is a child of the gun and rides along.
--   * IK Arms: the gun is drawn where the solved arm holds it (stalker2/ik_weapon_sync.lua), so moving only the gun
--     would pull it out of the hand. There the arm is solved against the kicked gun (forRig, called from libs/ik.lua)
--     and ik_weapon_sync records the kicked pose: hand and gun kick together, one frame later.
local uevrUtils = require("libs/uevr_utils")
local Config = require("Config.CONFIG")

local M = {}

local RISE = 6.0           -- degrees of muzzle rise for each degree of the game's
local BACK_CM = 3.0        -- cm back for each degree of the game's
local MAX_RISE = 8.0
local MAX_BACK_CM = 4.0
local HALF_LIFE_S = 0.011  -- the kick follows the game's curve with this half-life: no jump when firing ends
local REST_S = 0.5         -- how slowly the resting difference between view and aim is followed
local RESTORE_PRIORITY = 1100 -- engine tick: before ik_weapon_sync.lua (1000) puts the true pose back
local SAME_EPSILON = 0.0005

local wanted, shown = 0, 0
local kick = nil           -- { rise, back } for the coming frame, nil = none
local drawn = nil          -- the kick the gun is drawn with right now, nil = it stands where the hand holds it
local moved = nil          -- Hands mode: { address, true pose, drawn pose } while the gun is drawn elsewhere
local rigGun = nil         -- address of the gun while the IK arm carries the kick
local rest, viewAt, placedAt = nil, nil, nil

local function angle(a) return (a + 180) % 360 - 180 end

local function readPose(component)
	local loc, rot = component:K2_GetComponentLocation(), component:K2_GetComponentRotation()
	return { X = loc.X, Y = loc.Y, Z = loc.Z, Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = rot.Roll }
end
local function writePose(component, p)
	component:K2_SetWorldLocationAndRotation(uevrUtils.vector(p.X, p.Y, p.Z), uevrUtils.rotator(p.Pitch, p.Yaw, p.Roll),
		false, reusable_hit_result, false)
end
local function samePose(a, b)
	for _, k in ipairs({ "X", "Y", "Z", "Pitch", "Yaw", "Roll" }) do
		if math.abs(a[k] - b[k]) >= SAME_EPSILON then return false end
	end
	return true
end
local function transformOf(p)
	return kismet_math_library:MakeTransform(uevrUtils.vector(p.X, p.Y, p.Z), uevrUtils.rotator(p.Pitch, p.Yaw, p.Roll),
		uevrUtils.vector(1, 1, 1))
end
-- the kick in the gun's own axes: back along the barrel, muzzle up
local function kickTransform(k) return transformOf({ X = -k.back, Y = 0, Z = 0, Pitch = k.rise, Yaw = 0, Roll = 0 }) end

-- The kick being shown this frame (nil = none).
function M.amount() return kick end

-- A pose of the gun with this frame's kick on it.
function M.kicked(pose)
	if kick == nil or pose == nil then return pose end
	local t = transformOf(pose)
	local loc = kismet_math_library:TransformLocation(t, uevrUtils.vector(-kick.back, 0, 0))
	local rot = kismet_math_library:TransformRotation(t, uevrUtils.rotator(kick.rise, 0, 0))
	return { X = loc.X, Y = loc.Y, Z = loc.Z, Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = rot.Roll }
end

-- ik_weapon_sync.lua has drawn the gun with this kick.
function M.setDrawn(k) drawn = k end

-- Early stereo callback (Base/basic.lua): the game's view, before the headset is added. firing: the game's pushback
-- animation is running (never for knives, bolts and grenades).
function M.onGameView(pitch, firing)
	wanted = 0
	if Config.gunKick == false or Config.recoil then rest = nil return end
	pcall(function()
		local controller = uevr.api:get_player_controller(0)
		if controller == nil then return end
		local above = angle(pitch - controller.ControlRotation.Pitch)
		local now = os.clock()
		if firing then
			wanted = math.max(0, above - (rest or 0))
		elseif rest == nil then
			rest = above
		else
			rest = rest + (above - rest) * math.min(1, math.max(0, now - (viewAt or now)) / REST_S)
		end
		viewAt = now
	end)
end

-- Post stereo, once the gun is where the hand holds it. viaRig: ik_weapon_sync.lua draws it at the IK arm.
function M.onWeaponPlaced(weapon, viaRig)
	local now = os.clock()
	local dt = math.min(0.1, math.max(0, now - (placedAt or now)))
	placedAt = now
	shown = shown + (wanted - shown) * (1 - 0.5 ^ (dt / HALF_LIFE_S))
	if shown < 0.005 then
		shown, kick, rigGun = 0, nil, nil
		return
	end
	kick = { rise = math.min(shown * RISE, MAX_RISE), back = math.min(shown * BACK_CM, MAX_BACK_CM) }
	local address = weapon:get_address()
	rigGun = viaRig and address or nil
	if viaRig then return end
	local pose = readPose(weapon)
	-- called again in the same frame and UEVR has not placed the gun anew: this is our own drawn pose
	if moved ~= nil and moved.address == address and samePose(pose, moved.drawn) then return end
	local to = M.kicked(pose)
	writePose(weapon, to)
	moved = { address = address, true_pose = pose, drawn = to }
	drawn = kick
end

-- Back in the hand before the game's own tick.
uevrUtils.registerPreEngineTickCallback(function()
	local was = moved
	moved, drawn = nil, nil
	if was == nil then return end
	pcall(function()
		local weapon = uevr.api:get_local_pawn(0).Mesh.AnimScriptInstance.WeaponData.WeaponMesh
		if weapon == nil or weapon:get_address() ~= was.address then return end
		writePose(weapon, was.true_pose)
	end)
end, RESTORE_PRIORITY)

local function onGun(component)
	for _ = 1, 4 do
		if component == nil then return false end
		if component:get_address() == rigGun then return true end
		component = component.AttachParent
	end
	return false
end

-- IK Arms, while the rig solves: a hand target on the gun (or on a part of it) goes where the kicked gun has it.
-- Returns nil when there is nothing to do. The location is written into the engine's own vector: the solver needs that
-- (see getAccessoryBlendTarget in libs/ik.lua).
function M.forRig(parent, loc, rot)
	if kick == nil or rigGun == nil or loc == nil or rot == nil then return nil end
	local ok, newRot = pcall(function()
		if not onGun(parent) then return nil end
		local weapon = uevr.api:get_local_pawn(0).Mesh.AnimScriptInstance.WeaponData.WeaponMesh
		if weapon == nil or weapon:get_address() ~= rigGun then return nil end
		local gun, k = transformOf(readPose(weapon)), kickTransform(kick)
		local l = kismet_math_library:InverseTransformLocation(gun, loc)
		l = kismet_math_library:TransformLocation(gun, kismet_math_library:TransformLocation(k, l))
		local r = kismet_math_library:InverseTransformRotation(gun, rot)
		r = kismet_math_library:TransformRotation(gun, kismet_math_library:TransformRotation(k, r))
		loc.X, loc.Y, loc.Z = l.X, l.Y, l.Z
		return r
	end)
	if not ok or newRot == nil then return nil end
	return loc, newRot
end

-- A point in the world (a controller) carried along with the drawn kick, so that measuring it against the drawn gun
-- gives what it would be without the kick. manual_pump.lua: the gun moving 4 cm back is not the hand working the pump.
function M.withGun(weapon, point)
	if drawn == nil or point == nil then return point end
	local ok, result = pcall(function()
		local gun = transformOf(readPose(weapon))
		local l = kismet_math_library:InverseTransformLocation(gun, uevrUtils.vector(point.X, point.Y, point.Z))
		return kismet_math_library:TransformLocation(gun, kismet_math_library:TransformLocation(kickTransform(drawn), l))
	end)
	return ok and result or point
end

uevrUtils.registerPreLevelChangeCallback(function()
	wanted, shown, kick, drawn, moved, rigGun, rest = 0, 0, nil, nil, nil, nil, nil
end)

return M
