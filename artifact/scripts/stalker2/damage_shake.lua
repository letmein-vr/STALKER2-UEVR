-- stalker2/damage_shake.lua - no camera shake when the player is hit or hits with a gun, in Hands mode (2026-12-27).
--
-- A hit is a camera shake of its own class: bullets (1 degree left and right at 7 Hz for 0.3 s), mutants (three
-- strengths), explosions, and the player's own blow with a gun (CS_ButtStroke). How far it swings is in the shake itself (LegacyCameraShake: RotOscillation /
-- LocOscillation). The amplitudes are set to 0 on the class's default object, so every shake made from it is still, and on
-- the ones made before: the camera uses finished shakes again. Shots (CS_Shoot_*), running, emissions and all other
-- shakes have their own classes and stay as they are.
--
-- The game loads such a class with the first hit, which would still shake. So they are loaded here a moment after a
-- level load, and one shake of each is started at scale 0: the camera keeps it for the next time, and with it the class.
-- Every CHECK_S one of them is looked at: freed and loaded again it has the game's values. Needs the quick lookup of
-- stalker2/assets.lua; without it this module does nothing.
local uevrUtils = require("libs/uevr_utils")
local assets = require("stalker2.assets")
local hands = require("libs/hands")

local M = {}

local FOLDER = "/Game/GameLite/Resources/CameraShake/"
local NAMES = { "CS_ProjectileHit", "CamShakeMutantAttack", "CamShakeMutantAttackMedium", "CamShakeMutantAttackStrong",
    "CamShakeConcussion", "CamShakeConcussion_2", "CS_ButtStroke" }
local FIELDS = { { "RotOscillation", "Pitch" }, { "RotOscillation", "Yaw" }, { "RotOscillation", "Roll" },
    { "LocOscillation", "X" }, { "LocOscillation", "Y" }, { "LocOscillation", "Z" } }
local CHECK_S = 0.25
local AFTER_LOAD_S = 5.0

local nextAt, index = 0, 0
local original = {}   -- [name] = the game's six amplitudes
local seen = {}       -- [name] = its shakes made earlier were done as well (this script run, this level)
local notThere = {}   -- [name] = could not be loaded: not tried again on this level

local function log(text)
    pcall(function() uevr.params.functions.log_info("[DamageShake] " .. text) end)
end

local function read(shake)
    local values, any = {}, false
    for i, f in ipairs(FIELDS) do
        values[i] = shake[f[1]][f[2]].Amplitude
        any = any or values[i] ~= 0
    end
    return values, any
end

local function write(shake, values)
    for i, f in ipairs(FIELDS) do shake[f[1]][f[2]].Amplitude = values ~= nil and values[i] or 0.0 end
end

local function keep(class)
    local manager = uevr.api:get_player_controller(0).PlayerCameraManager
    manager:StartCameraShake(class, 0.0, 0, uevrUtils.rotator(0, 0, 0)) -- 0 = CameraLocal
end

local function apply(name, still)
    local path = "BlueprintGeneratedClass " .. FOLDER .. name .. "." .. name .. "_C"
    local class, loaded = assets.find(path), false
    if class == nil then
        if not still or notThere[name] then return end
        class, loaded = assets.load(path), true
        if class == nil then
            notThere[name] = true
            log(name .. ": could not be loaded")
            return
        end
    end
    class = class:as_class()
    local default = class:get_class_default_object()
    local values, any = read(default)
    if still and (any or not seen[name]) then
        if any then original[name] = values end
        write(default, nil)
        local others = UEVR_UObjectHook.get_objects_by_class(class, false) or {}
        for _, shake in ipairs(others) do write(shake, nil) end
        local _, left = read(default)
        seen[name] = true
        keep(class)
        if any then
            log(string.format("%s: pitch %.2f yaw %.2f roll %.2f, x %.2f y %.2f z %.2f -> %s (%s, %d made earlier)", name, values[1],
                values[2], values[3], values[4], values[5], values[6], left and "NOT 0" or "0", loaded and "loaded" or "was loaded", #others))
        end
    elseif not still and not any and original[name] ~= nil then
        write(default, original[name])
        for _, shake in ipairs(UEVR_UObjectHook.get_objects_by_class(class, false) or {}) do write(shake, original[name]) end
        seen[name] = nil
    end
end

-- every gameplay tick
function M.update()
    local now = os.clock()
    if now < nextAt then return end
    nextAt = now + CHECK_S
    if not assets.quick() then return end
    index = index % #NAMES + 1
    local name = NAMES[index]
    local ok, err = pcall(apply, name, not hands.isIKMode())
    if not ok and not notThere[name] then
        notThere[name] = true
        log(name .. ": " .. tostring(err))
    end
end

function M.onLevelChange()
    nextAt = os.clock() + AFTER_LOAD_S
    seen, notThere = {}, {}
end

-- script reset: the game's values back
function M.reset()
    if not assets.quick() then return end
    for _, name in ipairs(NAMES) do
        if original[name] ~= nil then pcall(apply, name, false) end
    end
end

return M
