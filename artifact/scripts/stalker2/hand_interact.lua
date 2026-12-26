-- Things are used by the hand that touches them, not by looking at them (src/HandReach.cpp does the finding, in the game's own terms).
--
-- A hand near something that can be used makes it the game's target, with the game's prompt; the Interact button uses it, and so does
-- a squeeze of that hand's grip. Loose items under the LEFT grip stay with physical_pickup.lua: there the grip takes them in the hand.
-- With no hand near anything, looking works as before (Config.handInteractLook).
-- The controllers are the hands in both modes (gloves and IK Arms), so nothing here depends on the mode.
-- (From optimumbox's STALKER2-UEVR fork; here a squeeze that uses something is kept from the holsters, two-handing, the
-- manual reload and the pickup, which read the grip from the controller and not from the pad.)
local uevrUtils = require("libs/uevr_utils")
local controllers = require("libs/controllers")
local Config = require("Config.CONFIG")
local gameState = require("stalker2.gamestate")
local GripGesture = require("stalker2.gripgesture")
local mc = require("gestures.motioncontrollergestures")
local magReload = require("stalker2.mag_reload")

local M = {}

local EVERY_S = 0.045
local REPEAT_S = 2.0         -- the same said again; the plugin forgets the hands after 5 s
local MIN_PRESS_S = 0.12     -- the game must see the button at least this long
local LEFT, RIGHT = 1, 2
local BUTTON = { XINPUT_GAMEPAD_LEFT_SHOULDER, XINPUT_GAMEPAD_RIGHT_SHOULDER } -- how the grips arrive
local INTERACT = XINPUT_GAMEPAD_X
local GRIP = { mc.LeftGripAction, mc.RightGripAction }

local next_at, sent, said, said_at = 0, false, nil, 0
local target_hand, target_item = nil, false
local owner = nil                  -- the pad with a grip down: the game asks for several
local was = { false, false }       -- each grip a moment ago
local pressing, pressed_at = nil, 0 -- the hand whose squeeze is the Interact button now

local function idle()
	return Config.handInteract == false or gameState.inMenu or gameState.isInventoryPDA or gameState.isConversation or gameState.isAnimMontagePlaying
end

local function carrying()
	for _, held in pairs(_G.PickupHeldMeshGetters or {}) do
		local ok, mesh = pcall(held)
		if ok and mesh ~= nil then return true end
	end
	return false
end

-- Both hands on the gun, or the off hand at work on it.
local function on_gun(hand)
	if gameState.isTwoHanding then return true end
	local off = Config.dominantHand == 1 and LEFT or RIGHT
	return hand == off and _G.ptmBlocksTwoHanding ~= nil and _G.ptmBlocksTwoHanding() == true
end

local function off()
	if sent then uevr.api:dispatch_custom_event("Stalker2.Hands", "off") end
	sent, said = false, nil
end

local function report()
	local function part(hand, id)
		if on_gun(hand) or (hand == LEFT and carrying()) then return 0 end
		local controller = controllers.getController(id, true)
		return controller ~= nil and controller:get_address() or 0
	end
	-- Every message is written to the log by every plugin: only the news, not where the hands are.
	local say = string.format("%.1f %d %d %d", tonumber(Config.handInteractReach) or 20.0, Config.handInteractLook == false and 0 or 1, part(LEFT, Handed.Left), part(RIGHT, Handed.Right))
	local now = os.clock()
	if say == said and now - said_at < REPEAT_S then return end
	said, said_at = say, now
	uevr.api:dispatch_custom_event("Stalker2.Hands", say)
end

uevrUtils.registerPreEngineTickCallback(function()
	local now = os.clock()
	if now < next_at then return end
	next_at = now + EVERY_S
	if idle() then
		off()
		return
	end
	sent = pcall(report)
end)

local function buzz(hand)
	if Config.hapticFeedback == false then return end
	pcall(function()
		local vr = uevr.params.vr
		vr.trigger_haptic_vibration(0.0, 0.03, 120.0, 0.5, hand == LEFT and vr.get_left_joystick_source() or vr.get_right_joystick_source())
	end)
end

-- "left item", "right thing", "none": what the game has taken as its target.
function M.onTarget(what)
	local hand, kind = tostring(what):match("^(%a+) (%a+)$")
	local before = target_hand
	target_hand = hand == "left" and LEFT or hand == "right" and RIGHT or nil
	target_item = kind == "item"
	if target_hand ~= nil and target_hand ~= before then buzz(target_hand) end
end
uevr.sdk.callbacks.on_lua_event(function(name, data)
	if name == "Stalker2.HandTarget" then M.onTarget(data) end
end)

-- May a squeeze of this hand, starting now, use what the hand touches?
local function takes(hand)
	if target_hand ~= hand or on_gun(hand) then return false end
	if hand == LEFT and (target_item or carrying()) then return false end
	if GRIP[hand]:IsLocked() then return false end -- another gesture has this squeeze
	if GripGesture.inZone(GRIP[hand]) then return false end -- a holster, a pouch, the head, the fore-end
	if hand == LEFT and magReload.isHandOverlappingMag() then return false end -- the magazine
	return not (_G.physicalThrowDefersGrip ~= nil and _G.physicalThrowDefersGrip(GRIP[hand]))
end

local function let_go()
	if pressing ~= nil then GRIP[pressing]:Unlock() end
	pressing = nil
end

-- physical_pickup.lua: this left squeeze uses a door or a body, it does not also take an item lying nearby.
_G.handInteractTakesLeftGrip = function()
	return pressing == LEFT or (Config.handInteract ~= false and not idle() and takes(LEFT))
end

-- The pad as it comes: a squeeze that uses something is not a grip for anyone else.
function M.onGrips(state, user_index)
	if state == nil or (owner ~= nil and user_index ~= owner) then return end
	local pad = state.Gamepad
	if owner == nil and (pad.wButtons & (BUTTON[LEFT] | BUTTON[RIGHT])) == 0 then return end
	owner = user_index
	local now = os.clock()
	for hand = LEFT, RIGHT do
		local down = (pad.wButtons & BUTTON[hand]) ~= 0
		if down and not was[hand] and pressing == nil and not idle() and takes(hand) then
			pressing, pressed_at = hand, now
			GRIP[hand]:Lock() -- no holster and no two-handing from the same squeeze
		end
		was[hand] = down
		if pressing == hand then
			if down then pad.wButtons = pad.wButtons & ~BUTTON[hand]
			elseif now - pressed_at >= MIN_PRESS_S then let_go() end
		end
	end
	if pressing == nil and not was[LEFT] and not was[RIGHT] then owner = nil end
end

-- The pad as it goes to the game.
function M.onInput(state, user_index)
	if state == nil or pressing == nil or user_index ~= owner then return end
	if idle() then let_go() return end
	state.Gamepad.wButtons = state.Gamepad.wButtons | INTERACT
end

function M.reset()
	off()
	let_go()
	target_hand, target_item, owner, was = nil, false, nil, { false, false }
end
uevr.sdk.callbacks.on_script_reset(M.reset)
uevrUtils.registerPreLevelChangeCallback(M.reset)

return M
