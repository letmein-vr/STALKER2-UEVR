-- IK Arms mode: walk where the head looks, and how the body turns after it (2026-12-29).
--
-- libs/input.lua turns the capsule (and with it the arms and the body) after the head with a dead zone: it stood still until
-- the head was 50 degrees off. The game walks relative to the CAPSULE, so with the head 15 degrees to the right "forward"
-- went 15 degrees to the left of the view (measured: velocity = capsule yaw to 0.1 degree). Two parts:
--   * the left stick is turned by the angle between head and capsule, so forward is always where the head points;
--   * the body turns to the head quickly while walking. Standing, it keeps still for looks to the side, then follows, and
--     also catches up after a while with a smaller angle (the player has really turned). Looking down it holds still
--     longer, so that something can be taken off the body.
-- Hands mode is untouched: libs/input.lua is disabled there.
require("Config.CONFIG")
local uevrUtils = require('libs/uevr_utils')
local input = require('libs/input')
local gameState = require("stalker2.gamestate")

local HANDS_MODE_IK = 2
local STICK_MOVING    = 8000   -- of 32767
local WALK_TAU_S      = 0.15   -- how fast the body turns to the head while walking
local TURN_TAU_S      = 0.18   -- ... and once it has started to turn while standing
local FREE_LOOK_DEG   = 50     -- standing: looks up to this far to the side do not move the body
local FREE_LOOK_DOWN_DEG = 75  -- ... while looking down
local DOWN_PITCH_DEG  = -30
local CATCH_UP_DEG    = 15     -- a smaller angle than the free look is taken over ...
local CATCH_UP_S      = 1.5    -- ... after this long
local DONE_DEG        = 2

local function angleDiff(a, b)
    return (a - b + 180) % 360 - 180
end

-- Heading of the head in degrees. A plain yaw flips around when looking steeply down (at one's own body); there the
-- direction of the top of the head takes over.
local function headingOf(rot)
    local p, y, r = math.rad(rot.Pitch), math.rad(rot.Yaw), math.rad(rot.Roll)
    local sp, cp, sy, cy, sr, cr = math.sin(p), math.cos(p), math.sin(y), math.cos(y), math.sin(r), math.cos(r)
    local fx = cp * cy + sp * (cr * sp * cy + sr * sy)
    local fy = cp * sy - sp * (cy * sr - cr * sp * sy)
    return math.deg(math.atan(fy, fx))
end

local stickMoving = false
local turning = false
local offSince = nil

-- libs/input.lua SIMPLE body mode: world yaw of the body now -> world yaw of the body this tick
input.setBodyYawFunction(function(bodyYaw, headRotator, delta)
    local diff = angleDiff(headingOf(headRotator), bodyYaw)
    local off = math.abs(diff)
    delta = math.min(delta or 0.014, 0.1)
    if stickMoving then
        turning, offSince = false, nil
        return bodyYaw + diff * (1 - math.exp(-delta / WALK_TAU_S))
    end
    local lookingDown = headRotator.Pitch < DOWN_PITCH_DEG
    if turning then
        if off < DONE_DEG then turning = false end
    elseif off > (lookingDown and FREE_LOOK_DOWN_DEG or FREE_LOOK_DEG) then
        turning = true
    elseif off > CATCH_UP_DEG and not lookingDown then
        offSince = offSince or os.clock()
        if os.clock() - offSince > CATCH_UP_S then turning = true end
    else
        offSince = nil
    end
    if not turning then return bodyYaw end
    offSince = nil
    return bodyYaw + diff * (1 - math.exp(-delta / TURN_TAU_S))
end)

local function isWalking()
    return _G.getHandsMode ~= nil and _G.getHandsMode() == HANDS_MODE_IK and not input.isDisabled()
        and not gameState.inMenu and not gameState.isInventoryPDA and not gameState.isConversation
end

local function turnStick(state)
    local pad = state.Gamepad
    local x, y = pad.sThumbLX, pad.sThumbLY
    stickMoving = false
    if x == 0 and y == 0 then return end
    local head, body = input.getHeadRotator(), input.getBodyWorldYaw()
    if body == nil or not isWalking() then return end
    stickMoving = x * x + y * y > STICK_MOVING * STICK_MOVING
    local angle = math.rad(angleDiff(headingOf(head), body))
    local c, s = math.cos(angle), math.sin(angle)
    local nx, ny = x * c + y * s, y * c - x * s
    local over = math.max(math.abs(nx), math.abs(ny)) / 32767
    if over > 1 then nx, ny = nx / over, ny / over end
    pad.sThumbLX, pad.sThumbLY = math.floor(nx + 0.5), math.floor(ny + 0.5)
end

-- Registered on the first tick: it has to run after everything else that reads or swaps the sticks
local registered = false
uevrUtils.registerPreEngineTickCallback(function()
    if registered then return end
    registered = true
    uevr.sdk.callbacks.on_xinput_get_state(function(retval, user_index, state)
        if user_index == 0 then pcall(turnStick, state) end
    end)
end)
