-- Where the gun sits in the hand: moved, turned and tilted by the player, for one gun or for all of them.
--
-- For a controller in a rifle stock, whose angle and height never quite match the game's guns. Set from the menu
-- ("Weapon Alignment"), either with numbers or by hand ("Adjust with the controllers"):
--   left stick   up / down: height            left / right: turn
--   right stick  up / down: muzzle up / down  left / right: sideways
--   A held       left stick up / down: forward / back, left / right: lean
--   left trigger held: the gun stays where it is while the controller moves; let go and it is held like that
--   B: done
-- The gun itself is moved, not only its picture, so shots, sights and the hand on the grip go along, in Hands mode (the
-- glove rides the gun) and in IK Arms (the arm is solved to the gun's grip).
-- (From optimumbox's STALKER2-UEVR fork; reworked for IK Arms and two-handed aiming, see Base/basic.lua finishWeapon.)
--
-- A place is { forward, right, up (cm), pitch, yaw, roll (degrees) }, turned about the hand. Everything here is in the
-- axes of UEVR's hand offsets: x right, y up, z back. World places are brought into the same axes (Y, Z, -X).
local M = {}

local CM_PER_S, DEG_PER_S = 4.0, 12.0 -- at a full push
local DEAD = 0.2
local MAX_CM, MAX_DEG = 30.0, 90.0
local A, DONE = 0x1000, 0x2000 | 0x4000 -- B, or X: they trade places with the mod's swap setting

local gun_name, is_melee = nil, false
local adjusting, armed = false, false   -- armed: the buttons were seen released since the mode began
local modifier, freeze = false, false
local letting_go = false                -- done, but the button that said so is still down: the game must not see it (it crouches)
local push = { 0, 0, 0, 0 }             -- left x, y, right x, y
local held = nil                        -- where the gun stood in the world when the trigger was pulled
local now, before = nil, nil            -- { turn, offset, grip }: given to UEVR last, and the time before
local touched = {}                      -- states this file has turned, by address of the gun
local dirty = false
local one_hand = nil                    -- while held: the gun's turn from the main hand alone, before two-handed aiming
local applied_at = -1                   -- last time there was a gun to place
local GONE_S = 1.0

-- ---- quaternions {w, x, y, z} and vectors {x, y, z} ----
local function mul(a, b)
	return { a[1]*b[1] - a[2]*b[2] - a[3]*b[3] - a[4]*b[4], a[1]*b[2] + a[2]*b[1] + a[3]*b[4] - a[4]*b[3],
		a[1]*b[3] - a[2]*b[4] + a[3]*b[1] + a[4]*b[2], a[1]*b[4] + a[2]*b[3] - a[3]*b[2] + a[4]*b[1] }
end
local function inv(q) return { q[1], -q[2], -q[3], -q[4] } end
local function turn(q, v)
	local r = mul(mul(q, { 0, v[1], v[2], v[3] }), inv(q))
	return { r[2], r[3], r[4] }
end
local function add(a, b) return { a[1] + b[1], a[2] + b[2], a[3] + b[3] } end
local function sub(a, b) return { a[1] - b[1], a[2] - b[2], a[3] - b[3] } end
-- Unreal's rotator: pitch up, yaw right, roll to the right.
local function from_angles(pitch, yaw, roll)
	local p, y, r = math.rad(pitch) / 2, math.rad(-yaw) / 2, math.rad(-roll) / 2
	return mul(mul({ math.cos(y), 0, math.sin(y), 0 }, { math.cos(p), math.sin(p), 0, 0 }), { math.cos(r), 0, 0, math.sin(r) })
end
local function to_angles(q)
	local f = turn(q, { 0, 0, -1 })
	local pitch, yaw = math.deg(math.asin(math.max(-1, math.min(1, f[2])))), math.deg(math.atan(f[1], -f[3]))
	local up = turn(mul(inv(from_angles(pitch, yaw, 0)), q), { 0, 1, 0 })
	return pitch, yaw, math.deg(math.atan(up[1], up[2]))
end
M.math = { mul = mul, inv = inv, turn = turn, from_angles = from_angles, to_angles = to_angles }

local function limited(place)
	for i = 1, 6 do local most = i <= 3 and MAX_CM or MAX_DEG; place[i] = math.max(-most, math.min(most, place[i])) end
	return place
end

-- ---- the place in use: the gun's own if it has one, else the one for all guns ----
local function own()
	local profile = gun_name and Config.weaponProfiles[gun_name]
	local place = profile and profile.align
	return type(place) == "table" and #place == 6 and place or nil
end
local function current() return own() or Config.gunAlign end
local function store(place)
	local target = current()
	for i = 1, 6 do target[i] = place[i] end
	dirty = true
end
local function save()
	if dirty then dirty = false; Config:markDirty(); Config:requestSave() end
end

function M.setGun(name, melee)
	-- `now` too: the game reuses one component for every gun, and Entry.lua clears its turn on a change
	if name ~= gun_name then held, freeze, before, now, one_hand = nil, false, nil, nil, nil end
	gun_name, is_melee = name, melee == true
end
function M.isAdjusting() return adjusting end

local function buzz(length)
	pcall(function()
		local vr = uevr.params.vr
		local hand = Config.dominantHand == 1 and vr.get_right_joystick_source() or vr.get_left_joystick_source()
		vr.trigger_haptic_vibration(0.0, length, 150.0, 1.0, hand)
	end)
end
function M.start() applied_at = os.clock(); adjusting, armed, held, freeze, modifier = true, false, nil, false, false; push = { 0, 0, 0, 0 } end
function M.stop()
	if not adjusting then return end
	adjusting, held, freeze = false, nil, false
	save()
	pcall(function() Config:flushDeferredSave() end) -- To disk at once: it is seldom done, and a crash must not lose it.
	buzz(0.15)
end

-- What the sticks do to a place in `dt` seconds. The stronger axis of each stick alone.
function M.pushed(place, sticks, second, dt)
	local function drive(v, per_s)
		local size = math.abs(v)
		if size <= DEAD then return 0 end
		return (v < 0 and -1 or 1) * (size - DEAD) / (1 - DEAD) * per_s * dt
	end
	local out = { table.unpack(place) }
	local lx, ly, rx, ry = table.unpack(sticks)
	if math.abs(ly) >= math.abs(lx) then
		local i = second and 1 or 3; out[i] = out[i] + drive(ly, CM_PER_S)
	else
		local i = second and 6 or 5; out[i] = out[i] + drive(lx, DEG_PER_S)
	end
	if math.abs(ry) >= math.abs(rx) then out[4] = out[4] + drive(ry, DEG_PER_S) else out[2] = out[2] + drive(rx, CM_PER_S) end
	return limited(out)
end

-- UEVR's offsets for a place: the gun's turn is the hand's times the inverse of `turn`, and the offset leads from the gun to
-- the hand, in the gun's own axes. `grip` is the offset that puts the gun's grip in the hand.
function M.offsets(place, grip)
	local gun = from_angles(place[4], place[5], place[6])
	local back = inv(gun)
	return back, sub(grip, turn(back, { place[2], place[3], -place[1] }))
end
-- The place that has the gun stand at `at`, `rotation` for a hand at `hand_at`, `hand_rotation`. `aim_rotation`: what the
-- gun's turn is measured from while two hands aim it (the line between the hands), else the hand itself.
function M.place_for(hand_at, hand_rotation, at, rotation, grip, aim_rotation)
	local gun = mul(inv(aim_rotation or hand_rotation), rotation)
	local move = add(turn(inv(hand_rotation), sub(at, hand_at)), turn(gun, grip))
	return limited({ -move[3], move[1], move[2], to_angles(gun) })
end

-- Takes the turn back out of a gun this file has turned (a knife in the same part, the virtual gunstock).
function M.undo(weapon, state)
	before, now = nil, nil
	local address = weapon:get_address()
	if not touched[address] then return end
	touched[address] = nil
	state:set_rotation_offset(Vector4f.new(1, 0, 0, 0))
end

-- Each frame, before UEVR's offsets are written. grip: x right, y up, z back, in cm.
function M.apply(weapon, state, x, y, z, delta)
	applied_at = os.clock()
	if is_melee or gun_name == nil then M.undo(weapon, state); return x, y, z end
	if adjusting and not freeze and delta > 0 then
		local place = M.pushed(current(), push, modifier, math.min(delta, 0.1))
		for i = 1, 6 do if place[i] ~= current()[i] then store(place); break end end
	end
	local place = current()
	local plain = true
	for i = 1, 6 do if place[i] ~= 0 then plain = false end end
	local address = weapon:get_address()
	before = now
	local grip = { x, y, z }
	if plain and not touched[address] then
		now = { turn = { 1, 0, 0, 0 }, offset = grip, grip = grip }
		return x, y, z
	end
	local back, offset = M.offsets(place, grip)
	state:set_rotation_offset(Vector4f.new(back[1], back[2], back[3], back[4]))
	touched[address] = not plain or nil
	now = { turn = back, offset = offset, grip = grip }
	return offset[1], offset[2], offset[3]
end

local function turn_of(weapon)
	local r = weapon:K2_GetComponentRotation()
	return from_angles(r.Pitch, r.Yaw, r.Roll), r
end

-- UEVR has put the gun in the main hand, two-handed aiming has not turned it yet.
function M.onHandPlaced(weapon)
	one_hand = nil
	if adjusting and freeze and not is_melee and before ~= nil then one_hand = turn_of(weapon) end
end

-- The up direction two-handed aiming rolls the gun by: the hand's, without this file's turn. Taken from the gun as it
-- stands, a lean would count twice. `up`: the gun's own up vector, changed in place.
function M.handUp(weapon, up)
	if before == nil or not touched[weapon:get_address()] then return up end
	local hand = turn(mul(turn_of(weapon), before.turn), { 0, 1, 0 })
	up.X, up.Y, up.Z = -hand[3], hand[1], hand[2]
	return up
end

-- The gun has its pose for this frame (one or two hands), and IK Arms has not yet moved it to the drawn arm: while the
-- trigger is held it stays where it was, and its place follows from that.
function M.onWeaponPlaced(weapon)
	if not adjusting or not freeze or is_melee or before == nil or one_hand == nil then held = nil; return end
	local l = weapon:K2_GetComponentLocation()
	local rotation, r = turn_of(weapon)
	local at = { l.Y, l.Z, -l.X }
	if held == nil then
		held = { at = at, rotation = rotation, x = l.X, y = l.Y, z = l.Z, pitch = r.Pitch, yaw = r.Yaw, roll = r.Roll }
		buzz(0.05)
		return
	end
	local hand_rotation, aim_rotation = mul(one_hand, before.turn), mul(rotation, before.turn)
	local hand_at = add(at, turn(one_hand, before.offset))
	store(M.place_for(hand_at, hand_rotation, held.at, held.rotation, before.grip, aim_rotation))
	local uevrUtils = require("libs/uevr_utils")
	weapon:K2_SetWorldLocationAndRotation(uevrUtils.vector(held.x, held.y, held.z), uevrUtils.rotator(held.pitch, held.yaw, held.roll), false, reusable_hit_result, false)
end

-- The pad, before anyone else. True: the sticks and buttons are ours, only the right trigger goes on to the game.
function M.onInput(state)
	if state == nil then return false end
	local pad = state.Gamepad
	local buttons = pad.wButtons
	if letting_go then
		if (buttons & DONE) == 0 then letting_go = false else pad.wButtons = buttons & ~DONE end
	end
	if not adjusting then return false end
	-- the gun was put away: the sticks belong to the player again
	if gun_name == nil or is_melee or os.clock() - applied_at > GONE_S then M.stop(); return false end
	local menu = uevr.params.functions.is_drawing_ui ~= nil and uevr.params.functions.is_drawing_ui()
	if menu then armed = false end
	if not menu and not armed and (buttons & (A | DONE)) == 0 and pad.bLeftTrigger < 60 then armed = true end
	if armed then
		if (buttons & DONE) ~= 0 then M.stop(); letting_go = true end
		modifier = (buttons & A) ~= 0
		local pulled = pad.bLeftTrigger > (freeze and 60 or 130)
		if freeze and not pulled then buzz(0.05) end
		freeze = pulled and adjusting
		push = { pad.sThumbLX / 32768, pad.sThumbLY / 32768, pad.sThumbRX / 32768, pad.sThumbRY / 32768 }
	else
		push, freeze = { 0, 0, 0, 0 }, false
	end
	pad.wButtons, pad.bLeftTrigger = 0, 0
	pad.sThumbLX, pad.sThumbLY, pad.sThumbRX, pad.sThumbRY = 0, 0, 0, 0
	return true
end

local LABELS = { "Forward (cm)", "Right (cm)", "Height (cm)", "Muzzle up (degrees)", "Turn right (degrees)", "Lean right (degrees)" }
function M.drawMenu()
	if not imgui.tree_node("Weapon Alignment (move, turn, height)") then return end
	if gun_name == nil or is_melee then
		imgui.text("Take a gun in your hand to adjust it.")
	elseif Config.virtualGunstock then
		imgui.text("Not used while Virtual Gunstock is on: that one holds the gun to your head.")
	else
		imgui.text("In your hand: " .. tostring(gun_name))
		local changed, on = imgui.checkbox("Adjust with the controllers", adjusting)
		if changed then if on then M.start() else M.stop() end end
		if adjusting then
			imgui.text("Close this menu, then:")
			imgui.text("Hold LEFT TRIGGER: the gun stays still. Shoulder your stock, let go.")
			imgui.text("Left stick: height / turn.  Right stick: muzzle up, down / sideways.")
			imgui.text("Hold RIGHT A + left stick: forward, back / lean.  RIGHT B: done.")
		end
		local single, only = imgui.checkbox("Only this gun (otherwise all guns)", own() ~= nil)
		if single then
			if Config.weaponProfiles[gun_name] == nil then Config.weaponProfiles[gun_name] = {} end
			Config.weaponProfiles[gun_name].align = only and { table.unpack(Config.gunAlign) } or nil
			dirty = true
		end
		local place, moved = { table.unpack(current()) }, false
		for i = 1, 6 do
			local most = i <= 3 and MAX_CM or MAX_DEG
			local c, v = imgui.drag_float(LABELS[i] .. "##gunalign", place[i], i <= 3 and 0.05 or 0.1, -most, most)
			if c then place[i] = v; moved = true end
		end
		if imgui.button("Reset##gunalign") then place, moved = { 0, 0, 0, 0, 0, 0 }, true end
		if moved then store(limited(place)) end
		if not adjusting then save() end
	end
	imgui.tree_pop()
end

return M
