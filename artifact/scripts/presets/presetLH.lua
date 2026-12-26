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
        TwoHandedStateActive = true
        gameState.isTwoHanding = true
        gesture.rightGripGesture:Lock()
    elseif gesture:JustDeactivated() then
        TwoHandedStateActive = false
        gameState.isTwoHanding = false
        gesture.rightGripGesture:Unlock()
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

    local primaryWeaponGestureLH = GripGesture:new({
        name = "Primary Weapon Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = bodyZones.leftShoulderZoneLH
    })

    local secondaryWeaponGestureLH = GripGesture:new({
        name = "Secondary Weapon Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = bodyZones.rightShoulderZoneLH
    })

    local sidearmWeaponGestureLH = GripGesture:new({
        name = "Sidearm Weapon Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = bodyZones.leftHipZoneLH
    })

    local meleeWeaponGestureRH = GripGesture:new({
        name = "Melee Weapon Gesture (LH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.rightHipZoneRH
    })

    local boltActionGestureLH = GripGesture:new({
        name = "Bolt Action Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = bodyZones.leftChestZoneLH
    })

    local grenadeGestureLH = GripGesture:new({
        name = "Grenade Gesture (LH)",
        gripGesture = motionControllers.LeftGripAction,
        excludeAction = motionControllers.LeftTriggerAction,
        zone = bodyZones.rightChestZoneLH,
        noThrowDefer = true -- draw + throw in one motion: fires on the press, the grip release is the throw
    })

    local inventoryGestureRH = GripGesture:new({
        name = "Inventory Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.leftShoulderZoneRH
    })

    local dpadLeftGestureRH = GripGesture:new({
        name = "D-Pad Left Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.rightShoulderZoneRH
    })

    local scannerGestureRH = GripGesture:new({
        name = "Scanner Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.leftChestZoneRH
    })

    local pdaGestureRH = GripGesture:new({
        name = "PDA Gesture (RH)",
        gripGesture = motionControllers.RightGripAction,
        zone = bodyZones.rightChestZoneRH
    })

    local reloadGestureLH = GripGesture:new({
        name = "Reload Gesture (LH)",
        gripGesture = motionControllers.RightGripAction,
        zone = weaponZones.reloadZoneLH
    })

    local modeSwitchZoneLH = GripGesture:new({
        name = "Mode Switch Gesture (LH)",
        gripGesture = motionControllers.RightGripAction,
        zone = weaponZones.modeSwitchZoneLH
    })

    local twoHandedAimGestureLH = TwoHandedAimGesture:new({
        name = "Two-Handed Aim Gesture (LH)",
        leftGripGesture = motionControllers.LeftGripAction,
        rightGripGesture = motionControllers.RightGripAction,
        zone = weaponZones.barrelZoneLH
    })

    nightVisionGestureLH:SetExecutionCallback(createKeyHoldExecutionCB('L', 1000, 'nightVision'))
    flashlightGestureRH:SetExecutionCallback(GestureKeys.flashlightCB)
    primaryWeaponGestureLH:SetExecutionCallback(createKeyPresExecutionCB('3', 'primaryWeapon'))
    secondaryWeaponGestureLH:SetExecutionCallback(createKeyPresExecutionCB('4', 'secondaryWeapon'))
    -- sidearmWeaponGestureLH callback removed: left hip zone is now used exclusively
    -- for the PTM manual reload mag-grab. Zone still evaluates (leftHipZoneLH.isActive).
    -- sidearmWeaponGestureLH:SetExecutionCallback(createKeyPresExecutionCB('2', 'sidearmWeapon'))
    meleeWeaponGestureRH:SetExecutionCallback(createKeyPresExecutionCB('1', 'meleeWeapon'))
    boltActionGestureLH:SetExecutionCallback(createKeyPresExecutionCB('6', 'boltAction'))
    grenadeGestureLH:SetExecutionCallback(withThrowDraw(createKeyPresExecutionCB('5', 'grenade'), 0))

    inventoryGestureRH:SetExecutionCallback(createKeyPresExecutionCB('I', 'inventory'))
    -- dpadLeftGestureRH:SetExecutionCallback(createKeyPresExecutionCB('D'))
    scannerGestureRH:SetExecutionCallback(createKeyPresExecutionCB('7', 'scanner'))
    pdaGestureRH:SetExecutionCallback(createKeyPresExecutionCB('M', 'pda'))
    -- reloadGestureLH:SetExecutionCallback(createKeyPresExecutionCB('R', 'reload'))
    reloadGestureLH:SetExecutionCallback(reloadSpoofCB)
    modeSwitchZoneLH:SetExecutionCallback(createKeyPresExecutionCB('B', 'modeSwitch'))

    twoHandedAimGestureLH:SetExecutionCallback(twoHandedAimingCB)

    if sittingExperience then
        return GestureSet:new({
            rootGestures = {
                twoHandedAimGestureLH,
                nightVisionGestureLH,
                flashlightGestureRH,
                primaryWeaponGestureLH,
                secondaryWeaponGestureLH,
                sidearmWeaponGestureLH,
                meleeWeaponGestureRH,
                boltActionGestureLH,
                grenadeGestureLH,
                inventoryGestureRH,
                scannerGestureRH,
                pdaGestureRH,
                reloadGestureLH,
                modeSwitchZoneLH
            }
        })
    else
        return GestureSet:new({
            rootGestures = {
                twoHandedAimGestureLH,
                nightVisionGestureLH,
                flashlightGestureRH,
                primaryWeaponGestureLH,
                secondaryWeaponGestureLH,
                sidearmWeaponGestureLH,
                meleeWeaponGestureRH,
                boltActionGestureLH,
                grenadeGestureLH,
                inventoryGestureRH,
                scannerGestureRH,
                pdaGestureRH,
                reloadGestureLH,
                modeSwitchZoneLH
            }
        })
    end
end

local SitModeSetLH = createPreset(BodyZonesSitting, WeaponZones, true)
local StandModeSetLH = createPreset(BodyZonesStanding, WeaponZones, false)

return {
    SitModeSetLH = SitModeSetLH,
    StandModeSetLH = StandModeSetLH
}
