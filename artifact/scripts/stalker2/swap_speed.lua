-- Fast weapon swaps (2026-12-23).
--
-- A holster gesture (or a VR wheel choice) sends the game's weapon-slot key; the game then plays the old item's
-- unequip montage to the end before the new item exists, and the new item's equip montage after it. Measured at 1x:
-- 0.84 s from the gesture to the new gun in the hand, 1.56 s to the end of the draw - at 6x 0.34 / 0.48 s, at 10x
-- 0.29 / 0.44 s. Both held up in the headset; 6x is the default because the rest of the wait (primer + key,
-- stalker2/gesturekeys.lua) does not shrink with it, and because throws lost their projectile at ~20x.
--
-- gesturekeys.lua calls M.arm(key) when a slot key goes down. From then on the character mesh and the item mesh run
-- at Config.swapSpeed.animRate, but ONLY while an equip / unequip montage is the pawn's current one. The rate is
-- also used by reloads, throws and the knife: a mesh whose rate is neither 1.0 nor ours belongs to one of them and
-- is left alone, both when setting and when restoring.
require("Config.CONFIG")

local M = {}

local SLOT_KEYS   = { ["1"] = true, ["2"] = true, ["3"] = true, ["4"] = true, ["5"] = true, ["6"] = true }
local START_WAIT  = 1.0    -- s after the key for the first equip / unequip montage to show up
local GAP_WAIT    = 0.12   -- s without one before the swap counts as over (unequip and equip can be a tick apart)
local MAX_SECONDS = 4.0    -- hard cap for one swap
local MAX_RATE    = 10.0   -- highest rate tested

local armedAt   = nil      -- os.clock() of the slot key, nil = idle
local lastSeen  = nil      -- os.clock() an equip / unequip montage was last playing
local rateSet   = nil      -- the rate written during this swap (the slider may move meanwhile)
local itemMesh  = nil      -- the item component it was written to
local recheck   = nil      -- a level change cut a swap short: the rate to look for on the new pawn

local function cfg()
    local c = Config.swapSpeed
    if type(c) ~= "table" then
        c = {}
        Config.swapSpeed = c
    end
    return c
end

function M.isEnabled()
    return cfg().enabled ~= false
end

local function wantedRate()
    return math.max(1.0, math.min(MAX_RATE, tonumber(cfg().animRate) or 6.0))
end

local function same(a, b)
    return type(a) == "number" and type(b) == "number" and math.abs(a - b) < 0.01
end

local function resolveMeshes(pawn)
    local cm = pawn and pawn.Mesh or nil
    local ai = cm and cm.AnimScriptInstance or nil
    local wm = ai and ai.WeaponData and ai.WeaponData.WeaponMesh or nil
    return cm, wm
end

-- "swap" / "other" / nil (no montage)
local function montageKind(pawn)
    local m = pawn:GetCurrentMontage()
    if m == nil then return nil end
    local n = string.lower(m:get_fname():to_string())
    if string.find(n, "equip", 1, true) or string.find(n, "left_hand", 1, true) then return "swap" end
    return "other"
end

local function setRate(mesh, rate)
    if mesh == nil then return end
    local now = mesh.GlobalAnimRateScale
    if same(now, 1.0) or same(now, rateSet) then
        if not same(now, rate) then mesh.GlobalAnimRateScale = rate end
    end
end

local function clearRate(mesh, rate)
    if mesh ~= nil and same(mesh.GlobalAnimRateScale, rate) then mesh.GlobalAnimRateScale = 1.0 end
end

-- The item put away: normally destroyed with the swap, but the game can also keep its component for the next item.
local function releaseItem(rate)
    local mesh = itemMesh
    itemMesh = nil
    if mesh == nil then return end
    pcall(function()
        if UEVR_UObjectHook.exists(mesh) then clearRate(mesh, rate) end
    end)
end

local function finish()
    local rate = rateSet
    armedAt, lastSeen, rateSet = nil, nil, nil
    if rate == nil then itemMesh = nil return end
    releaseItem(rate)
    pcall(function()
        local cm, wm = resolveMeshes(uevr.api:get_local_pawn(0))
        clearRate(cm, rate)
        clearRate(wm, rate)
    end)
end

-- A weapon-slot key went down.
function M.arm(key)
    if not SLOT_KEYS[tostring(key)] or not M.isEnabled() or wantedRate() <= 1.0 then return end
    if rateSet ~= nil then finish() end -- a second grab mid-swap: back to 1.0 until its own montage plays
    armedAt = os.clock()
    lastSeen = nil
end

-- Every gameplay tick (Entry.lua); idle = two compares.
function M.update()
    if recheck ~= nil then
        local rate = recheck
        recheck = nil
        pcall(function()
            local cm, wm = resolveMeshes(uevr.api:get_local_pawn(0))
            clearRate(cm, rate)
            clearRate(wm, rate)
        end)
    end
    if armedAt == nil then return end

    local now = os.clock()
    if not M.isEnabled() or now - armedAt > MAX_SECONDS then finish() return end

    local ok, over = pcall(function()
        local pawn = uevr.api:get_local_pawn(0)
        if pawn == nil then return true end
        local kind = montageKind(pawn)
        if kind ~= "swap" then
            if lastSeen == nil then return now - armedAt > START_WAIT end
            return kind == "other" or now - lastSeen > GAP_WAIT
        end
        lastSeen = now
        local cm, wm = resolveMeshes(pawn)
        if itemMesh ~= nil and (wm == nil or wm:get_address() ~= itemMesh:get_address()) then
            releaseItem(rateSet)
        end
        local rate = wantedRate()
        setRate(cm, rate)
        setRate(wm, rate)
        rateSet, itemMesh = rate, wm
        return false
    end)
    if not ok or over then finish() end
end

-- Old-world components: forget, never touch.
function M.onLevelChange()
    recheck = rateSet or recheck
    armedAt, lastSeen, rateSet, itemMesh = nil, nil, nil, nil
end

function M.reset()
    finish()
end

return M
