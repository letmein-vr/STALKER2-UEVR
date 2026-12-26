require("Config.CONFIG")
local BodyZonesSitting = require("gestures.bodyzonesitting")
local BodyZonesStanding = require("gestures.bodyzone")
local WeaponZones = require("gestures.weaponzones")

local function HapticLeftCB(gesture, context)
    if gesture:JustActivated() then
        local leftController = uevr.params.vr.get_left_joystick_source()
        uevr.params.vr.trigger_haptic_vibration(0.0, 0.1, 1.0, 100.0, leftController)
    end
    -- if gesture.isActive then
    --     local location = gesture.locationGesture.location
    --     print("[BodyZones] " .. gesture.name .. " is active [" .. location.x .. ", " .. location.y .. ", " .. location.z .. "]")
    -- end
end


local function HapticRightCB(gesture, context)
    if gesture:JustActivated() then
        local rightController = uevr.params.vr.get_right_joystick_source()
        uevr.params.vr.trigger_haptic_vibration(0.0, 0.1, 1.0, 100.0, rightController)
    end
    -- if gesture.isActive then
    --     local location = gesture.locationGesture.location
    --     print("[BodyZones] " .. gesture.name .. " is active [" .. location.x .. ", " .. location.y .. ", " .. location.z .. "]")
    -- end
end


-- the old fire mode zone: silent with a gun whose switch the hand itself works (stalker2/fire_switch.lua)
local function modeSwitchHaptic(callback)
    if callback == nil then return nil end
    return function(gesture, context)
        if not require("stalker2.gamestate").fireSwitchByHand then callback(gesture, context) end
    end
end

local function toggleHaptic(bodyZones, weaponZones, enabled)
    local hapticFeedbackLH = enabled and HapticLeftCB or nil
    local hapticFeedbackRH = enabled and HapticRightCB or nil
    bodyZones.headZoneLH:SetExecutionCallback(hapticFeedbackLH)
    bodyZones.leftShoulderZoneLH:SetExecutionCallback(hapticFeedbackLH)
    bodyZones.rightShoulderZoneLH:SetExecutionCallback(hapticFeedbackLH)
    bodyZones.rightHipZoneLH:SetExecutionCallback(hapticFeedbackLH)
    bodyZones.leftHipZoneLH:SetExecutionCallback(hapticFeedbackLH)
    bodyZones.leftChestZoneLH:SetExecutionCallback(hapticFeedbackLH)
    bodyZones.rightChestZoneLH:SetExecutionCallback(hapticFeedbackLH)
    weaponZones.reloadZoneLH:SetExecutionCallback(hapticFeedbackLH)
    weaponZones.modeSwitchZoneLH:SetExecutionCallback(modeSwitchHaptic(hapticFeedbackLH))

    bodyZones.headZoneRH:SetExecutionCallback(hapticFeedbackRH)
    bodyZones.leftShoulderZoneRH:SetExecutionCallback(hapticFeedbackRH)
    bodyZones.rightShoulderZoneRH:SetExecutionCallback(hapticFeedbackRH)
    bodyZones.rightHipZoneRH:SetExecutionCallback(hapticFeedbackRH)
    bodyZones.leftHipZoneRH:SetExecutionCallback(hapticFeedbackRH)
    bodyZones.leftChestZoneRH:SetExecutionCallback(hapticFeedbackRH)
    bodyZones.rightChestZoneRH:SetExecutionCallback(hapticFeedbackRH)
    weaponZones.reloadZoneRH:SetExecutionCallback(hapticFeedbackRH)
    weaponZones.modeSwitchZoneRH:SetExecutionCallback(modeSwitchHaptic(hapticFeedbackRH))
end

local function updateHapticFeedback(enabled)
    toggleHaptic(BodyZonesSitting, WeaponZones, enabled)
    toggleHaptic(BodyZonesStanding, WeaponZones, enabled)
end

updateHapticFeedback(Config.hapticFeedback)

-- One pulse on a controller (0 = left, 1 = right), uevr_utils.triggerHapticVibration's scale: amplitude 0..1,
-- frequency 1000. Used by stalker2/physical_throw.lua (thrown / queued / refused / ready).
local function pulse(controllerIndex, delay, duration, amplitude)
    pcall(function()
        local source = controllerIndex == 0 and uevr.params.vr.get_left_joystick_source()
            or uevr.params.vr.get_right_joystick_source()
        uevr.params.vr.trigger_haptic_vibration(delay or 0.0, duration or 0.03, 1000.0, amplitude or 0.5, source)
    end)
end

return {
    updateHapticFeedback = updateHapticFeedback,
    pulse = pulse
}

