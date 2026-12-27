-- stalker2/melee_view.lua - the view stays still while the player hits with a gun, in Hands mode (2026-12-27).
--
-- The game's camera hangs on the arms' jnt_camera, which the melee animations of the guns (MG_fp_pm_melee ...) swing. In
-- Hands mode the headset follows it (not with IK arms), so it is parked on the body from the start of the animation until
-- the arms are back at rest, as for a throw (stalker2/physical_throw.lua). The shake that comes with a hit is
-- stalker2/damage_shake.lua's. The knife is not touched: its animation is over in a moment (stalker2/knife_melee.lua).
local uevrUtils = require("libs/uevr_utils")
local hands = require("libs/hands")
local physicalThrow = require("stalker2.physical_throw")

local M = {}

local SETTLE_S = 0.4 -- s the camera stays parked after the animation (the arms blend back to idle)

local view = nil      -- the parked camera
local viewEndAt = nil -- os.clock() when it is given back

local function isGunMelee(name)
    if type(name) ~= "string" then return false end
    local n = string.lower(name)
    return string.find(n, "melee", 1, true) ~= nil and string.find(n, "knife", 1, true) == nil
end

-- Entry.lua's registerMontageChangeCallback forwards every change here.
function M.onMontageChange(montageName)
    if view ~= nil or not isGunMelee(montageName) or hands.isIKMode() then return end
    view, viewEndAt = physicalThrow.holdView(), nil
end

local function release(immediate)
    local v = view
    view, viewEndAt = nil, nil
    if v ~= nil then pcall(physicalThrow.releaseView, v, immediate) end
end

-- every gameplay tick; idle = one compare
function M.update()
    if view == nil then return end
    local ok, playing = pcall(function()
        local m = uevr.api:get_local_pawn(0):GetCurrentMontage()
        return m ~= nil and isGunMelee(uevrUtils.getShortName(m))
    end)
    if ok and playing then viewEndAt = nil return end
    local now = os.clock()
    viewEndAt = viewEndAt or now + SETTLE_S
    if now >= viewEndAt then release(false) end
end

-- Old-world components: forget, never touch.
function M.onLevelChange() view, viewEndAt = nil, nil end

function M.reset() release(true) end

return M
