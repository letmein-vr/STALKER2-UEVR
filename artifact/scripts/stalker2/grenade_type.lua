-- The grenade type picked in the VR wheel (2026-12-29).
--
-- ItemSelectorView.ChangeAmmoType on the grenade slot changes the wheel's picture only: with the wheel shut the next
-- grenade is the old type again (tried with the hover left on the slot, put back and cleared). What does change it is the
-- player's own TryEquipNextGrenadeType: the next type comes into the hand and stays the type - also from bare hands, and
-- also after it has been put away and taken again (the equip key only takes it out and puts it away). So: next type until
-- the one from the wheel is in the hand.
local gestureKeys = require("stalker2.gesturekeys")

local M = {}

local GRENADE = 5            -- EMainHandEquipmentType
local KEY = "5"
local MAX_STEPS = 5          -- more types than the game has
local STEP_TIMEOUT_S = 3.0
local SETTLE_S = 0.15        -- the item in the hand and no montage for so long
local SETTLE_MAX_S = 1.5
local LOOK_EVERY = 6         -- ticks, while waiting for the next grenade

local wish = nil             -- { id, active, steps, first, askedAt, before, seen, seenAt, tick }

local function log(text)
    pcall(function() uevr.params.functions.log_info("[GrenadeType] " .. text) end)
end

-- T_inv_SM_gre_rgd5 / SK_RGD5 -> rgd5
local function idOf(name)
    if type(name) ~= "string" then return nil end
    local id = string.lower(name):gsub("^t_inv_sm_gre_", ""):gsub("^sk_", ""):gsub("[^%w]", "")
    return id ~= "" and id or nil
end

local function same(a, b)
    return a ~= nil and b ~= nil and (a == b or string.find(a, b, 1, true) ~= nil or string.find(b, a, 1, true) ~= nil)
end

local function number(v)
    if type(v) == "number" or v == nil then return v end
    local ok, n = pcall(function() return v.value end)
    return ok and n or tonumber(tostring(v))
end

-- id of the grenade in the hand, nil: none
local function held(pawn)
    if number(pawn:GetMainHandEquipType()) ~= GRENADE then return nil end
    local mesh = pawn.ItemAppearanceComponent.WeaponMeshInHands
    local asset = mesh ~= nil and mesh.SkeletalMesh or nil
    return asset ~= nil and idOf(asset:get_fname():to_string()) or nil
end

-- icon: name of the type's picture in the wheel. now = false: only once the player takes a grenade
function M.want(icon, now)
    local id = idOf(icon)
    if id == nil then return end
    wish = { id = id, active = now == true, steps = 0, tick = 0 }
    log("wanted: " .. id .. (now and "" or ", with the next grenade"))
end

function M.cancel() wish = nil end

local function finish(text)
    log(text)
    wish = nil
end

local function step(pawn, inHand, now)
    if wish.steps >= MAX_STEPS then return finish("not found: " .. wish.id .. ", in the hand: " .. tostring(inHand)) end
    wish.steps = wish.steps + 1
    wish.askedAt, wish.before, wish.seen, wish.seenAt = now, inHand, nil, nil
    if inHand == nil then gestureKeys.asked(KEY) end -- comes out like with the key: faster, its copy on the body goes
    pawn:TryEquipNextGrenadeType()
end

local function look()
    wish.tick = wish.tick + 1
    if not wish.active and wish.tick % LOOK_EVERY ~= 0 then return end
    local pawn = uevr.api:get_local_pawn(0)
    if pawn == nil then return end
    local now, inHand = os.clock(), held(pawn)
    if not wish.active then
        if inHand == nil then return end
        wish.active = true
    end
    if wish.askedAt ~= nil and (inHand == nil or inHand == wish.before) then
        -- (a type of which there is nothing left to change to: the same one stays)
        if now - wish.askedAt > STEP_TIMEOUT_S then finish("no change from " .. tostring(wish.before)) end
        return
    end
    if inHand == nil then return step(pawn, nil, now) end
    if same(inHand, wish.id) then return finish("in the hand: " .. inHand) end
    if wish.seen ~= inHand then wish.seen, wish.seenAt, wish.since = inHand, now, now end
    if pawn:GetCurrentMontage() ~= nil then wish.seenAt = now end
    if now - wish.seenAt >= SETTLE_S or now - wish.since >= SETTLE_MAX_S then step(pawn, inHand, now) end
end

-- every gameplay tick (stalker2/vr_wheel.lua)
function M.update()
    if wish == nil then return end
    local ok, err = pcall(look)
    if not ok then finish("failed: " .. tostring(err)) end
end

return M
