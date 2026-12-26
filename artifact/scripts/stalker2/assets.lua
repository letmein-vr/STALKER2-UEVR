-- stalker2/assets.lua - finds the game's own assets by path without searching for them (2026-12-26).
--
-- uevr.api:find_uobject knows an object only after it found it once: the first time, and every time the object is not in
-- memory, it goes through all of the game's objects (about 450,000) - a visible hitch. The engine has a table of them by
-- name. The asset registry's helper functions ask that table: IsAssetLoaded does not load anything, and GetAsset of a
-- loaded asset only hands it over. An asset that is not in memory costs next to nothing to ask for.
--
-- The way there (a struct filled from Lua) is proven once with an object that is there and one that is not; if that
-- fails, everything here is find_uobject as before. Only for /Game assets: "Class /Game/Folder/Name.Name".
local uevrUtils = require("libs/uevr_utils")

local M = {}

local helpers = nil
local quickWorks = nil -- nil = not tried yet

local function log(text)
    pcall(function() uevr.params.functions.log_info("[Assets] " .. text) end)
end

local function isGameAsset(path)
    return type(path) == "string" and string.find(path, "^%S+ /Game/[^%.:]+%.[^%.:]+$") ~= nil
end

-- the object with this full name, when it is in memory (load = true: or once it is loaded)
local function ask(path, load)
    local data = uevrUtils.getAssetDataFromPath(path)
    if data == nil then return nil end
    if not load and helpers:IsAssetLoaded(data) ~= true then return nil end
    local object = helpers:GetAsset(data)
    if object == nil or string.lower(object:get_full_name()) ~= string.lower(path) then return nil end
    return object
end

local function prove()
    local pawn = uevr.api:get_local_pawn(0)
    if pawn == nil then return end -- (later)
    local class = pawn:get_class()
    local path = class:get_full_name()
    if not isGameAsset(path) then return end
    local ok, err = pcall(function()
        helpers = uevrUtils.find_default_instance("Class /Script/AssetRegistry.AssetRegistryHelpers")
        if helpers == nil then error("no helper functions") end
        local found = ask(path)
        if found == nil or found:get_address() ~= class:get_address() then error("did not find " .. path) end
        if helpers:IsAssetLoaded(uevrUtils.getAssetDataFromPath(path .. "_none")) ~= false then error("found what is not there") end
    end)
    quickWorks = ok
    log(ok and "quick lookup works" or ("quick lookup not possible, searching as before: " .. tostring(err)))
end

-- true: asking for an asset costs next to nothing, whether it is there or not
function M.quick()
    if quickWorks == nil then pcall(prove) end
    return quickWorks == true
end

-- true / false: in memory or not; nil: not known without a search
function M.isLoaded(path)
    if not isGameAsset(path) or not M.quick() then return nil end
    local ok, object = pcall(ask, path)
    if not ok then return nil end
    return object ~= nil
end

-- the asset, when it is in memory
function M.find(path)
    if isGameAsset(path) and M.quick() then
        local ok, object = pcall(ask, path)
        if ok then return object end
    end
    local ok, object = pcall(function() return uevr.api:find_uobject(path) end)
    return ok and object or nil
end

-- the asset, loaded now when it is not in memory (a stall: only where it is needed at once)
function M.load(path)
    local object = M.find(path)
    if object ~= nil then return object end
    if isGameAsset(path) and M.quick() then
        local ok, loaded = pcall(ask, path, true)
        if ok and loaded ~= nil then return loaded end
    end
    -- getLoadedAsset's own return value is not reliable here (libs/collision.lua), so it is looked up again after it
    pcall(function() uevrUtils.getLoadedAsset(path) end)
    local ok, found = pcall(function() return uevr.api:find_uobject(path) end)
    return ok and found or nil
end

return M
