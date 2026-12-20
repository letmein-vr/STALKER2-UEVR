-- stalker2/game_fingers.lua - the game's own finger pose on a VR hand (2026-12-20), Hands AND IK modes.
--
-- The game keeps animating its hidden first-person arms (pawn.Mesh, the same SK_pla_ban_06 skeleton as the VR hands)
-- with the held item's own animation, whatever the mod does with the item. While a copy is active, every bone below
-- the hand bone (jnt_r_hand / jnt_l_hand) is copied from pawn.Mesh onto that hand's VR glove(s) / the IK rig each
-- post-engine tick (after all pose / input-lerp work of the tick), in the hand bone's frame, so only the fingers take
-- the game's shape and the hand itself stays where the mod put it. On release the fingers go back to the local
-- transforms they had before the copy began. Same method as stalker2/game_left_grip.lua's two-handed left fingers.
--
-- Used for: the right hand on the binoculars (Entry.lua, binoculars held).
--
-- API: local fingers = require("stalker2.game_fingers").new(Handed.Right, "jnt_r_hand", "binoculars")
--      fingers.setActive(bool) every tick; fingers.isActive(); fingers.onLevelChange().

local uevrUtils = require("libs/uevr_utils")
local animation = require("libs/animation")
local hands = require("libs/hands")
local ik = require("libs/ik")

local M = {}

local RTS_COMPONENT = 2
local BONE_SPACE_COMPONENT = 1

local fnames = {}
local function fname(s)
    if fnames[s] == nil then fnames[s] = uevrUtils.fname_from_string(s) end
    return fnames[s]
end

local function isAlive(obj)
    if obj == nil then return false end
    local ok, v = pcall(function() return UEVR_UObjectHook.exists(obj) end)
    return ok and v == true
end

local function addressOf(obj)
    local ok, addr = pcall(obj.get_address, obj)
    return ok and addr or nil
end

local function getArms()
    local arms = nil
    pcall(function() arms = uevr.api:get_local_pawn(0).Mesh end)
    return isAlive(arms) and arms or nil
end

-- Hand placement on the game's own grip: the item's rig has a bone for each hand (jnt_r_hand / jnt_l_hand) and the
-- game IKs its arms' hand bone exactly onto it. Attaching the VR hand to that rig bone with the glove offset
-- G = HB^-1 (HB = the hand bone in the glove component: Hands = read live, IK = ik_arms' own HB, which its
-- L = E^-1 * HB * G conversion expects) puts the glove's hand bone exactly on it. Same as game_left_grip.lua's
-- getAttach with a zero grip. Returns socket, {pitch,yaw,roll}, {x,y,z}, or nil (no such bone / no hand yet).
function M.gripAttach(hand, handBone, mesh)
    if not isAlive(mesh) then return nil end
    local socket, rot, loc = nil, nil, nil
    local ok, err = pcall(function()
        if not mesh:DoesSocketExist(fname(handBone)) then return end
        local hb = nil
        if hands.isIKMode() then
            local ikArms = require("stalker2.ik_arms")
            if ikArms.getGloveHandTransform ~= nil then hb = ikArms.getGloveHandTransform(hand) end
        else
            local glove = hands.getHandComponent(hand)
            if isAlive(glove) then hb = glove:GetSocketTransform(fname(handBone), RTS_COMPONENT) end
        end
        if hb == nil then return end
        local g = kismet_math_library:InvertTransform(hb)
        local r = kismet_math_library:Quat_Rotator(g.Rotation)
        socket = handBone
        rot = { r.Pitch, r.Yaw, r.Roll }
        loc = { g.Translation.X, g.Translation.Y, g.Translation.Z }
    end)
    if not ok then pcall(function() uevr.params.functions.log_info("[GameFingers] gripAttach: " .. tostring(err)) end) end
    return socket, rot, loc
end

local instances = {}

function M.new(hand, handBone, label)
    local self = {}
    local tag = "[GameFingers:" .. tostring(label) .. "] "
    local function log(msg) pcall(function() uevr.params.functions.log_info(tag .. msg) end) end

    local wantActive = false
    local copy = { active = false }
    local boneLists = {} -- [source mesh address] = { names, fnames }

    local function sourceBones(arms)
        local key = arms:get_address()
        if boneLists[key] == nil then
            local names = animation.getDescendantBones(arms, handBone, false) or {}
            local list = {}
            for i, name in ipairs(names) do list[i] = fname(name) end
            boneLists[key] = { names = names, fnames = list }
        end
        return boneLists[key]
    end

    local function targets()
        local list = {}
        if hands.isIKMode() then
            local rig = ik.getCurrentMesh()
            if isAlive(rig) then table.insert(list, rig) end
        else
            for _, components in pairs(hands.getHandComponents() or {}) do
                local c = components[hand]
                if isAlive(c) then table.insert(list, c) end
            end
        end
        return list
    end

    local function sameTargets(addrs, list)
        if addrs == nil or #addrs ~= #list then return false end
        for i = 1, #list do
            if addressOf(list[i]) ~= addrs[i] then return false end
        end
        return true
    end

    local function snapshot(target, names)
        local saved = {}
        for _, name in ipairs(names) do
            local f = fname(name)
            local rot, loc, scale = animation.getBoneSpaceLocalTransform(target, f)
            if rot ~= nil and loc ~= nil and scale ~= nil then
                table.insert(saved, { fname = f, rot = uevrUtils.rotator(rot.Pitch, rot.Yaw, rot.Roll),
                    loc = uevrUtils.vector(loc.X, loc.Y, loc.Z), scale = uevrUtils.vector(scale.X, scale.Y, scale.Z) })
            end
        end
        return saved
    end

    local function restore()
        local list, snaps = copy.targets, copy.snapshots
        copy = { active = false }
        if list == nil then return end
        local ok, err = pcall(function()
            for i, target in ipairs(list) do
                if isAlive(target) then
                    for _, b in ipairs(snaps[i] or {}) do
                        animation.setBoneSpaceLocalTransform(target, b.fname, kismet_math_library:MakeTransform(b.loc, b.rot, b.scale))
                    end
                end
            end
        end)
        if not ok then log("restore: " .. tostring(err)) end
        -- the hand pose throttle must not keep skipping a re-apply of the pose it thinks is still on the hand
        pcall(hands.invalidatePoseCache, hand)
    end

    local function copyOnto(arms, target, list)
        local rootF = fname(handBone)
        local srcRoot = arms:GetSocketTransform(rootF, RTS_COMPONENT)
        local dstRoot = target:GetBoneTransformByName(rootF, BONE_SPACE_COMPONENT)
        if srcRoot == nil or dstRoot == nil then return end
        local srcToDst = kismet_math_library:ComposeTransforms(kismet_math_library:InvertTransform(srcRoot), dstRoot)
        for i = 1, #list do
            local f = list[i]
            local t = arms:GetSocketTransform(f, RTS_COMPONENT)
            if t ~= nil then
                target:SetBoneTransformByName(f, kismet_math_library:ComposeTransforms(t, srcToDst), BONE_SPACE_COMPONENT)
            end
        end
    end

    -- every tick from Entry.lua: true while the game's fingers should be on this hand; false restores at once
    function self.setActive(active)
        active = active == true
        if not active and copy.active then restore() end
        if active ~= wantActive then log(active and "on" or "off") end
        wantActive = active
    end

    function self.isActive() return wantActive end

    function self.tick()
        if not wantActive then
            if copy.active then restore() end
            return
        end
        local ok, err = pcall(function()
            local arms = getArms()
            if arms == nil then return end
            local list = targets()
            if #list == 0 then return end
            if copy.active and not sameTargets(copy.addrs, list) then restore() end -- mode switch / rebuilt hands
            local bones = sourceBones(arms)
            if #bones.names == 0 then return end
            if not copy.active then
                local snaps, addrs = {}, {}
                for i, target in ipairs(list) do
                    snaps[i] = snapshot(target, bones.names)
                    addrs[i] = addressOf(target)
                end
                copy = { targets = list, addrs = addrs, snapshots = snaps, active = true }
            end
            for _, target in ipairs(list) do copyOnto(arms, target, bones.fnames) end
        end)
        if not ok then
            log("copy: " .. tostring(err))
            copy = { active = false }
        end
    end

    -- old-world components: forget them, never touch
    function self.onLevelChange()
        wantActive = false
        copy = { active = false }
        boneLists = {}
    end

    function self.reset()
        wantActive = false
        copy = { active = false }
        boneLists = {}
    end

    table.insert(instances, self)
    return self
end

uevr.sdk.callbacks.on_post_engine_tick(function(engine, delta)
    for _, inst in ipairs(instances) do inst.tick() end
end)

uevr.params.sdk.callbacks.on_script_reset(function()
    for _, inst in ipairs(instances) do inst.reset() end
end)

return M
