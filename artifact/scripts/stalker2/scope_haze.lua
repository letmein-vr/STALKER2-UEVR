-- Clears the milky veil from the pictures in scopes and binoculars. Ported 2026-12-30 from optimumbox/STALKER2-UEVR.
--
-- The world's fog is lit by the sky. In the player's own view Lumen works out how much of the sky's light reaches a place.
-- The camera of a scope runs without Lumen, so its fog got the sky's full light everywhere: a pale veil. The sky light has a
-- share for just this kind of fog, which views with Lumen do not read. optimumbox compared the two in four directions: the
-- fog looks right at 0.41 to 0.59 of the game's own value.
local uevrUtils = require("libs/uevr_utils")
require("Config.CONFIG")

local M = {}

local LOOK_S = 2.0
local weatherClass, statics, system = nil, nil, nil
local searched = false -- find_uobject is slow for a name that does not exist: ask once
local light, usual, given = nil, nil, nil
local nextLook = 0

local function lookUp()
    if searched then return end
    searched = true
    weatherClass = uevr.api:find_uobject("Class /Script/Stalker2.WeatherController")
    local g = uevr.api:find_uobject("Class /Script/Engine.GameplayStatics")
    local k = uevr.api:find_uobject("Class /Script/Engine.KismetSystemLibrary")
    statics = g and g:get_class_default_object() or nil
    system = k and k:get_class_default_object() or nil
    if weatherClass == nil or statics == nil or system == nil then print("[ScopeHaze] classes not found, the fog stays as it is") end
end

local function findLight()
    local world = uevrUtils.get_world()
    if world == nil then return nil end
    local weather = statics:GetActorOfClass(world, weatherClass)
    return weather ~= nil and weather.SkyLight or nil
end

local function forget() light, usual, given = nil, nil, nil end

local function giveBack()
    if light ~= nil and given ~= nil and uevrUtils.validate_object(light) then light:SetVolumetricScatteringIntensity(usual) end
    forget()
end

local function look()
    lookUp()
    if weatherClass == nil or statics == nil or system == nil then return end
    if light ~= nil and not uevrUtils.validate_object(light) then forget() end
    local share = tonumber(Config.scopeHaze) or 0.45
    -- Without Lumen (1) the player's own fog reads this value as well: hands off then. Asked through the engine, as UEVR's
    -- own list of console variables can hang the game (see Entry.lua).
    if share >= 1.0 or system:GetConsoleVariableIntValue("r.DynamicGlobalIlluminationMethod") ~= 1 then
        giveBack()
        return
    end
    light = light or findLight()
    if light == nil then return end
    local value = light.VolumetricScatteringIntensity
    if value == nil then return end
    -- Not what was given last: the game's own value, also after it has set it anew.
    if given == nil or math.abs(value - given) > 0.001 then usual = value end
    local want = usual * math.max(share, 0.0)
    if math.abs(value - want) > 0.001 then
        if given == nil then print(string.format("[ScopeHaze] fog light %.3f -> %.3f", usual, want)) end
        light:SetVolumetricScatteringIntensity(want)
    end
    given = want
end

-- Call while such a picture is shown, as often as you like.
function M.keep()
    local now = os.clock()
    if now < nextLook then return end
    nextLook = now + LOOK_S
    local ok, err = pcall(look)
    if not ok and not M.failed then M.failed = true print("[ScopeHaze] " .. tostring(err)) end
end

uevrUtils.registerPreLevelChangeCallback(function() forget() nextLook = 0 end)
uevr.sdk.callbacks.on_script_reset(function() pcall(giveBack) end)

return M
