--[[
    GesturePresetsLH.lua
    Left-handed gesture presets using the GripGesture base class
]]--

require("Config.CONFIG")
local GripGesture = require("stalker2.gripgesture")
local TwoHandedAimGesture = require("stalker2.twohandedaim")

local BodyZonesSitting = require("gestures.bodyzonesitting")
local BodyZonesStanding =  require("gestures.bodyzone")
local WeaponZones = require("gestures.weaponzones")
local motionControllers = require("gestures.motioncontrollergestures")
local gameState = require("stalker2.gamestate")
local GestureSet = require("gestures.gestureset")
local uevrUtils = require("libs/uevr_utils")

-- Key delivery (minimum hold, primer tap, verified weapon-slot retry) lives in one shared module.
local GestureKeys = require("stalker2.gesturekeys")
local ptmReload = require("stalker2.ptm_manual_reload")

local function createKeyPresExecutionCB(key, gesture_config_key)
    return GestureKeys.createKeyPressCB(key, gesture_config_key)
end

-- Chest grenade draw (stalker2/physical_throw.lua): tells the throw module that the grip held from here on is a
-- draw, so its release throws the grenade (queued until the game has it in hand). hand: 0 left, 1 right controller.
local function withThrowDraw(callback, hand)
    return function(gesture, context)
        if gesture:JustActivated() and Config.gestures.grenade and _G.physicalThrowNoteDraw ~= nil then
            pcall(_G.physicalThrowNoteDraw, hand)
        end
        return callback(gesture, context)
    end
end

local function createKeyHoldExecutionCB(key, hold_duration, gesture_config_key)
    return function(gesture, context)
        if gesture:JustActivated() then
            -- Activation-only config gate (see createKeyPresExecutionCB above).
            if gesture_config_key and not Config.gestures[gesture_config_key] then
                return
            end
            gameState:SendKeyDown(key)
            gesture.gripGesture:Lock()
            -- Auto-release after duration if it's a simulated long press
            if hold_duration and hold_duration > 0 then
                uevrUtils.setTimeout(hold_duration, function()
                    gameState:SendKeyUp(key)
                    gesture.gripGesture:Unlock()
                end)
            end
        elseif gesture:JustDeactivated() then
            if not hold_duration or hold_duration == 0 then
                gameState:SendKeyUp(key)
                gesture.gripGesture:Unlock()
            end
        end
    end
end

-- Legacy-mode reload gesture (Config.enableManualReload = false): spoofs a short X press via
-- the reload module instead of sending 'R' (which forced Keyboard/Mouse mode -> ghost inputs).
-- spoofNativeReload is a no-op while manual reload is enabled.
local function reloadSpoofCB(gesture, context)
    if gesture:JustActivated() and Config.gestures.reload then
        ptmReload.spoofNativeReload()
    end
end

local function twoHandedAimingCB(gesture, context)
    if gesture:JustActivated() then
        if gameState.leftHandFitting then return end -- a weapon part is in that hand (stalker2/fit_parts.lua)
        if gameState.leftHandOnSwitch then return end -- the hand is at the fire mode switch (stalker2/fire_switch.lua)
        TwoHandedStateActive = true
        gameState.isTwoHanding = true
        gesture.leftGripGesture:Lock()
    elseif gesture:JustDeactivated() then
        TwoHandedStateActive = false
        gameState.isTwoHanding = false
        gesture.leftGripGesture:Unlock()
    end
end

local function createPreset(bodyZones, weaponZones, sittingExperience)
    -- Create left-hand gesture instances
    local nightVisionGestureLH = GripGesture:new({
        name = "Night Vision Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = bodyZones.headZoneLH
    })

    local flashlightGestureRH = GripGesture:new({
        name = "Flashlight Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.headZoneRH
    })

    local primaryWeaponGestureRH = GripGesture:new({
        name = "Primary Weapon Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.rightShoulderZoneRH
    })

    local secondaryWeaponGestureRH = GripGesture:new({
        name = "Secondary Weapon Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.leftShoulderZoneRH
    })

    local sidearmWeaponGestureRH = GripGesture:new({
        name = "Sidearm Weapon Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.rightHipZoneRH
    })

    local meleeWeaponGestureLH = GripGesture:new({
        name = "Melee Weapon Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = bodyZones.leftHipZoneLH
    })

    -- the knife (2026-12-26): right hand across to the left hip; the left hand's mag pouch is at the same hip
    local knifeGestureRH = GripGesture:new({
        name = "Knife Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.leftHipZoneRH
    })

    local boltActionGestureRH = GripGesture:new({
        name = "Bolt Action Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.rightChestZoneRH
    })

    local grenadeGestureRH = GripGesture:new({
        name = "Grenade Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.leftChestZoneRH,
        noThrowDefer = true -- draw + throw in one motion: fires on the press, the grip release is the throw
    })

    local inventoryGestureLH = GripGesture:new({
        name = "Inventory Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        zone = bodyZones.rightShoulderZoneLH
    })

    local dpadLeftGestureLH = GripGesture:new({
        name = "D-Pad Left Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        zone = bodyZones.leftShoulderZoneLH
    })

    local scannerGestureLH = GripGesture:new({
        name = "Scanner Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        zone = bodyZones.rightChestZoneLH
    })

    local pdaGestureLH = GripGesture:new({
        name = "PDA Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        zone = bodyZones.leftChestZoneLH
    })

    local reloadGestureRH = GripGesture:new({
        name = "Reload Gesture (RH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = weaponZones.reloadZoneRH
    })

    local modeSwitchZoneRH = GripGesture:new({
        name = "Mode Switch Gesture (RH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = weaponZones.modeSwitchZoneRH
    })

    local twoHandedAimGestureRH = TwoHandedAimGesture:new({
        name = "Two-Handed Aim Gesture (RH)",
        leftGripGesture = motionControllers.LeftGripAction,
        rightGripGesture = motionControllers.RightGripAction,
        zone = weaponZones.barrelZoneRH
    })

    -- Weapon Customization: left hand to own left shoulder + left grip = long press T
    -- Opens the weapon attachment/upgrade menu (same as holding T on keyboard)
    local weaponCustomizationGestureLH = GripGesture:new({
        name = "Weapon Customization Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = bodyZones.leftShoulderZoneLH
    })

    nightVisionGestureLH:SetExecutionCallback(createKeyHoldExecutionCB('L', 1000, 'nightVision'))
    flashlightGestureRH:SetExecutionCallback(GestureKeys.flashlightCB)
    primaryWeaponGestureRH:SetExecutionCallback(createKeyPresExecutionCB('3', 'primaryWeapon'))
    secondaryWeaponGestureRH:SetExecutionCallback(createKeyPresExecutionCB('4', 'secondaryWeapon'))
    sidearmWeaponGestureRH:SetExecutionCallback(createKeyPresExecutionCB('2', 'sidearmWeapon'))
    -- meleeWeaponGestureLH callback removed: left hip zone is now used exclusively
    -- for the PTM manual reload mag-grab. Zone still evaluates (leftHipZoneLH.isActive).
    -- meleeWeaponGestureLH:SetExecutionCallback(createKeyPresExecutionCB('1', 'meleeWeapon'))
    -- (not while the left hand brings a mag / shell to the gun: the gun is often held at this hip for that)
    local knifeCB = createKeyPresExecutionCB('1', 'meleeWeapon')
    knifeGestureRH:SetExecutionCallback(function(gesture, context)
        if gesture:JustActivated() and ptmReload.isHolding() then return end
        return knifeCB(gesture, context)
    end)
    boltActionGestureRH:SetExecutionCallback(createKeyPresExecutionCB('6', 'boltAction'))
    grenadeGestureRH:SetExecutionCallback(withThrowDraw(createKeyPresExecutionCB('5', 'grenade'), 1))

    inventoryGestureLH:SetExecutionCallback(createKeyPresExecutionCB('I', 'inventory'))
    -- dpadLeftGestureLH:SetExecutionCallback(createKeyPresExecutionCB('D'))
    scannerGestureLH:SetExecutionCallback(createKeyPresExecutionCB('7', 'scanner'))
    pdaGestureLH:SetExecutionCallback(createKeyPresExecutionCB('M', 'pda'))
    -- reloadGestureRH:SetExecutionCallback(createKeyPresExecutionCB('R', 'reload'))
    reloadGestureRH:SetExecutionCallback(reloadSpoofCB)
    -- (not with a gun whose switch the hand itself works: stalker2/fire_switch.lua)
    local modeSwitchCB = createKeyPresExecutionCB('B', 'modeSwitch')
    modeSwitchZoneRH:SetExecutionCallback(function(gesture, context)
        if gesture:JustActivated() and require("stalker2.gamestate").fireSwitchByHand then return end
        return modeSwitchCB(gesture, context)
    end)

    twoHandedAimGestureRH:SetExecutionCallback(twoHandedAimingCB)
    weaponCustomizationGestureLH:SetExecutionCallback(createKeyPresExecutionCB('T', 'weaponCustomization'))
    if sittingExperience then
        return  GestureSet:new(
            {
                -- Initialize the gesture set with the flashlight and primary weapon gestures for both hands
                rootGestures = {
                    twoHandedAimGestureRH,
                    nightVisionGestureLH,
                    flashlightGestureRH,
                    primaryWeaponGestureRH,
                    secondaryWeaponGestureRH,
                    sidearmWeaponGestureRH,
                    knifeGestureRH,
                    meleeWeaponGestureLH,
                    boltActionGestureRH,
                    grenadeGestureRH,
                    inventoryGestureLH,
                    scannerGestureLH,
                    pdaGestureLH,
                    reloadGestureRH,
                    modeSwitchZoneRH,
                    weaponCustomizationGestureLH
                }
            }
        )
    else
        return GestureSet:new(
            {
                -- Initialize the gesture set with the flashlight and primary weapon gestures for both hands
                rootGestures = {
                    twoHandedAimGestureRH,
                    nightVisionGestureLH,
                    flashlightGestureRH,
                    primaryWeaponGestureRH,
                    secondaryWeaponGestureRH,
                    sidearmWeaponGestureRH,
                    knifeGestureRH,
                    meleeWeaponGestureLH,
                    boltActionGestureRH,
                    grenadeGestureRH,
                    inventoryGestureLH,
                    scannerGestureLH,
                    pdaGestureLH,
                    reloadGestureRH,
                    modeSwitchZoneRH,
                    weaponCustomizationGestureLH
                }
            }
        )
    end
end

local SitmodeSetRH =  createPreset(BodyZonesSitting, WeaponZones, true)
local StandModeSetRH = createPreset(BodyZonesStanding, WeaponZones, false)

return {
    SitmodeSetRH = SitmodeSetRH,
    StandModeSetRH = StandModeSetRH
}