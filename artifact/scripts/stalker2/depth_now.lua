-- depth_now.lua
-- The game's first-person materials are drawn with their own field of view and depth (ForegroundFOVEnabled = 1). Entry.lua
-- takes that away when a weapon is equipped and every 30 ticks after it; whatever came onto the gun in between (skin
-- pieces, magazines, sights) was seen at the wrong depth until then. Here the gun and what hangs on it are compared once a
-- frame, before it is drawn, and Entry.lua's fix is run at once when something is new. The 30 tick pass stays: it also
-- finds what the game has written back.
-- The same for the game's own arms (2026-12-26): hidden in VR, they are drawn while something is eaten, drunk or applied
-- from a quickslot, with the item on them - half of their materials and all of the item's at the game's depth.
require("Config.CONFIG")
local uevrUtils = require("libs/uevr_utils")
local gameState = require("stalker2.gamestate")

local M = {}

local AGAIN = { [2] = true, [10] = true } -- frames after a change: materials the game sets a little later

local apply = nil
local last, count = {}, 0   -- addresses: gun, its mesh, its children (compared only, never used as objects)
local sinceChange = nil     -- frames

local function look()
    local pawn = uevr.api:get_local_pawn(0)
    local items = pawn ~= nil and pawn.ItemAppearanceComponent or nil
    local gun = items ~= nil and items.WeaponMeshInHands or nil
    local mesh = gun ~= nil and gun.SkeletalMesh or nil
    if mesh == nil then count, sinceChange = 0, nil return nil end
    local n, changed = 2, false
    local function note(i, object)
        local a = object:get_address()
        if last[i] ~= a then last[i], changed = a, true end
    end
    note(1, gun)
    note(2, mesh)
    for _, child in ipairs(gun.AttachChildren or {}) do
        n = n + 1
        note(n, child)
    end
    if n ~= count then
        changed = changed or n > count -- (something taken off needs nothing)
        count = n
    end
    return gun, changed
end

-- The arms and all that hangs on them, for as long as they are drawn
local ARMS_AGAIN = 30 -- frames
local MAX_DEPTH = 4
local meshClass = nil
local seen = {}         -- addresses of the last look (compared only)
local armsFrames = nil  -- since the last change; nil: not drawn

local function walk(comp, depth, skip, list)
    list[#list + 1] = comp
    if depth >= MAX_DEPTH then return end
    for _, child in ipairs(comp.AttachChildren or {}) do
        if child ~= nil and (skip == nil or child:get_address() ~= skip) then walk(child, depth + 1, skip, list) end
    end
end

local function log(msg)
    pcall(function() uevr.params.functions.log_info("[DepthNow] " .. msg) end)
end

local function arms()
    local pawn = uevr.api:get_local_pawn(0)
    local mesh = pawn ~= nil and pawn.Mesh or nil
    if mesh == nil or mesh.bRenderInMainPass ~= true or gameState.isInCutscene then
        armsFrames = nil
        return
    end
    -- with the full body on they are always drawn: the gun on them has its own look above
    local fullBody = Config.ikFullBody == true
    local items = pawn.ItemAppearanceComponent
    local gun = fullBody and items ~= nil and items.WeaponMeshInHands or nil
    local list = {}
    walk(mesh, 0, gun ~= nil and gun:get_address() or nil, list)
    local second = items ~= nil and items.SecondaryItemInHands or nil
    if second ~= nil and second.AttachChildren ~= nil then walk(second, 0, nil, list) end

    if meshClass == nil then meshClass = uevrUtils.get_class("Class /Script/Engine.MeshComponent") end
    local now, new = {}, armsFrames == nil
    local meshes, names = {}, {}
    for _, comp in ipairs(list) do
        if comp:is_a(meshClass) then -- (not the sounds, the camera, ...)
            local a = comp:get_address()
            local m = comp.SkeletalMesh or comp.StaticMesh
            now[a] = m ~= nil and m:get_address() or 0 -- (one component can be given another mesh)
            if seen[a] ~= now[a] then new = true end
            meshes[#meshes + 1] = comp
            if m ~= nil then names[#names + 1] = m end
        end
    end
    seen = now
    armsFrames = new and 0 or armsFrames + 1
    if not (new or AGAIN[armsFrames] or armsFrames % ARMS_AGAIN == 0) then return end

    for _, comp in ipairs(meshes) do
        pcall(uevrUtils.fixMeshFOV, comp, "ForegroundFOVEnabled", 0.0, false, false, false)
    end
    if new and not fullBody then
        for i, m in ipairs(names) do names[i] = m:get_fname():to_string() end
        log("game arms drawn: " .. table.concat(names, ", "))
    end
end
local armsFailed = false

-- fix(gun): Entry.lua's pass over gun, parts and hands
function M.start(fix)
    apply = fix
    -- once per frame, by the first eye that is asked for (not eye 0: with alternating eyes that is every other frame)
    local done = false
    uevrUtils.registerPreEngineTickCallback(function() done = false end)
    uevrUtils.registerPostCalculateStereoViewCallback(function(device, view_index)
        if done then return end
        done = true
        local armsOk, err = pcall(arms)
        if not armsOk and not armsFailed then
            armsFailed = true
            log("arms: " .. tostring(err))
        end
        local ok, gun, changed = pcall(look)
        if not ok or gun == nil then return end
        if changed then sinceChange = 0 elseif sinceChange ~= nil then sinceChange = sinceChange + 1 end
        if changed or AGAIN[sinceChange] then pcall(apply, gun) end
        if sinceChange ~= nil and sinceChange > 10 then sinceChange = nil end
    end)
end

return M
