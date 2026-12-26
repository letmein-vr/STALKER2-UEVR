-- The game's own input actions, triggered without a key (2026-12-26).
--
-- A key from the profile is a real keyboard key: the game changes to keyboard mode for it, and with a stick moving it
-- changes straight back and loses the key. So the sticks were zeroed while a key was on its way (gesturekeys.lua), and
-- the player stopped running at every weapon taken from the body. Enhanced Input takes an action's value directly
-- (InjectInputVectorForAction): no device, no key, nothing to wait for - what follows is what follows the key.
--
-- (Never pawn:ChangeMainHandWeapon: it only plays the old gun's unequip animation, the gun stays the same, and the game
-- crashed in its own tick some minutes after it was tried.)
-- The actions here are on / off ones. Most have no triggers of their own (their keys have "pressed"): a value for one tick
-- is one press. The quickslots do: 1 and 3 a tap - a value for one tick is one as well - 2 and 4 a hold, which wants the
-- value every tick for as long (M.hold, M.update).
local uevrUtils = require("libs/uevr_utils")
local assets = require("stalker2.assets")

local M = {}

local PATH = "InputAction /Game/_Stalker_2/data/input/InputActions/"
-- by the key each has in IMC_Exploration
local ACTIONS = {
    ["1"] = "Delayable/IA_MainHandEquipKnife",
    ["2"] = "Delayable/IA_MainHandEquipPistol",
    ["3"] = "Delayable/IA_MainHandEquipPrimaryWeapon",
    ["4"] = "Delayable/IA_MainHandEquipSecondaryWeapon",
    ["5"] = "Delayable/IA_MainHandEquipGrenade",
    ["6"] = "Delayable/IA_MainHandEquipBolt",
    ["7"] = "Delayable/IA_MainHandEquipDetector",
    ["I"] = "IA_Inventory",
    ["M"] = "IA_WorldMap",
    ["Q"] = "Delayable/IA_QuickSlot1",
    ["E"] = "Delayable/IA_QuickSlot3",
    ["Q held"] = "Delayable/IA_QuickSlot2",
    ["E held"] = "Delayable/IA_QuickSlot4",
}
local HOLD_GAP_S = 0.3 -- not asked for so long (a menu, a hitch): the hold is over
local RETRY_S = 10.0 -- a lookup that failed is slow: not again before this

local subsystem, inject = nil, nil
local actions = {}
local notBefore = 0
local held = nil -- { key, till, at }
local skipped = {} -- [key]: not found ahead of its use (M.prepare)

local function nameOf(key) return string.match(ACTIONS[key], "[^/]*$") end

local function log(text)
    pcall(function() uevr.params.functions.log_info("[InputActions] " .. text) end)
end

local function exists(o)
    if o == nil then return false end
    local ok, r = pcall(function() return UEVR_UObjectHook.exists(o) end)
    return ok and r == true
end

-- ahead = true: before it is needed, so never with a search
local function resolve(key, ahead)
    if inject == nil then
        local interface = uevr.api:find_uobject("Class /Script/EnhancedInput.EnhancedInputSubsystemInterface")
        inject = interface ~= nil and interface:find_function("InjectInputVectorForAction") or nil
        if inject == nil then return "no function" end
    end
    if not exists(subsystem) then
        subsystem = nil
        local cls = uevr.api:find_uobject("Class /Script/EnhancedInput.EnhancedInputLocalPlayerSubsystem")
        local lib = uevr.api:find_uobject("Class /Script/Engine.SubsystemBlueprintLibrary")
        local pc = uevr.api:get_player_controller(0)
        if cls == nil or lib == nil or pc == nil then return "no subsystem class" end
        subsystem = lib:get_class_default_object():GetLocalPlayerSubSystemFromPlayerController(pc, cls)
        if not exists(subsystem) then return "no subsystem" end
    end
    if not exists(actions[key]) then
        local path = PATH .. ACTIONS[key] .. "." .. nameOf(key)
        actions[key] = assets.find(path)
        if actions[key] == nil and not ahead then actions[key] = uevr.api:find_uobject(path) end
        if not exists(actions[key]) then return "no action " .. nameOf(key) end
    end
    return nil
end

-- One press of the action this key has. false: not possible, send the key.
function M.press(key)
    key = tostring(key)
    if ACTIONS[key] == nil or os.clock() < notBefore then return false end
    local ok, why = pcall(resolve, key)
    if not ok or why ~= nil then
        notBefore = os.clock() + RETRY_S
        log("not available: " .. tostring(why))
        return false
    end
    log("press " .. nameOf(key)) -- before the call: the last line there is, should the game not survive it
    local done, err = pcall(function() inject(subsystem, actions[key], uevrUtils.vector(1, 0, 0), {}, {}) end)
    if not done then
        notBefore = os.clock() + RETRY_S
        log(nameOf(key) .. ": " .. tostring(err))
        return false
    end
    return true
end

-- The action this key has when it is held, for so long. false: not possible, hold the key.
function M.hold(key, seconds)
    key = tostring(key) .. " held"
    if not M.press(key) then return false end
    local now = os.clock()
    held = { key = key, till = now + seconds, at = now }
    return true
end

-- every gameplay tick
function M.update()
    if held == nil then return end
    local now = os.clock()
    if now >= held.till or now - held.at > HOLD_GAP_S or not exists(subsystem) or not exists(actions[held.key]) then
        held = nil
        return
    end
    held.at = now
    if not pcall(function() inject(subsystem, actions[held.key], uevrUtils.vector(1, 0, 0), {}, {}) end) then held = nil end
end

-- One action looked up ahead of its first use (stalker2/prepare_ahead.lua). true: nothing left to do.
function M.prepare()
    if not assets.quick() then return true end
    for key in pairs(ACTIONS) do
        if actions[key] == nil and not skipped[key] then
            local ok, why = pcall(resolve, key, true)
            if not ok or why ~= nil then skipped[key] = true end
            return false
        end
    end
    return true
end

function M.onLevelChange()
    subsystem, actions, notBefore, held, skipped = nil, {}, 0, nil, {}
end

return M
