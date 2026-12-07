-- game_left_grip.lua
-- Two-handing on the game's own left grip (OW2 / Hellraiser port, 2026-12-02), Hands AND IK modes.
--
-- MCP 2026-12-02 (AK74, UDP, AR416 with and without foregrip, held idle in VR): the game keeps IK-ing its hidden arms
-- (pawn.Mesh, the same SK_pla_ban_06 skeleton as the VR hands) onto the weapon rig's own jnt_l_hand / jnt_r_hand bones,
-- wherever the mod puts the gun: arms jnt_l_hand == rig jnt_l_hand in world space, position AND rotation. The UDP is
-- held cupped (left hand ~9 cm off the right), the AK on the handguard (24.2, -4.2, 0.1) in jnt_offset.
-- Attachments move the game's grip: the AR416 (one mesh, SK_m160) with the SM_gp01_en_grip_2 foregrip holds the left
-- hand 5.5 cm / 42 deg away from the bare AR416. Underbarrel attachments do the same. So a profile is keyed by the weapon
-- mesh name PLUS every attached mesh from /weapons/attachments/ (grips, underbarrels, scopes, muzzles ...): each
-- combination measures on its own; ones that do not move the hand just measure the same grip again.
--
-- Measure (once per key, OW2 rules: settled 1 s, steady 0.75 s at 1 cm / 3 deg, no montage, not aiming, < 20 cm/s):
-- the arms' jnt_l_hand relative to the arms' jnt_r_hand, mapped through the rig's jnt_r_hand, expressed in the rig's
-- jnt_offset (the gun body, the frame Base/basic.lua and the reload analyzer use). Component-space reads only, so where
-- UObjectHook put the weapon this frame does not matter. Saved in data/two_hand_game_left.json:
-- [key] = { loc, rot, frame, v } or { none = true, v } (the game's left hand is not on the gun).
-- A key with no saved measurement yet is measured instantly at the grab (not saved), so a new combination never falls
-- back to the tuned reload offsets; the settled measurement replaces it as soon as it lands.
-- Use: the off hand is attached to the rig's own jnt_l_hand bone (LIVE: it follows the shotgun pump and whatever else
-- the game animates on its left-hand target; 2026-12-02) with the glove offset G = HB^-1 * grip, grip = the
-- measured hand-on-target offset (~0, rigLoc/rigRot; identity for older profiles). A rig without jnt_l_hand uses the
-- static grip in `frame`. Either way the glove's jnt_l_hand bone lands exactly on the game's grip. HB = the hand bone in the glove component (Hands: read live; IK:
-- ik_arms' own HB, so its L = E^-1 * HB * G conversion gives the IK target E^-1 * grip exactly).
-- Fingers: every bone below jnt_l_hand is copied from pawn.Mesh onto the left glove / IK rig each post-engine tick while
-- active, and restored to the pre-copy local transforms on release.
--
-- API (Entry.lua): update(ctx) every pre-engine tick (key + probe); gripState() -> false | version (changes whenever the
-- grip for the held weapon changes: other attachments, a new measurement); getAttach(weaponMesh) -> socket, rot, loc |
-- nil; setActive(bool); statusText(); remeasure(); onLevelChange().

local uevrUtils = require("libs/uevr_utils")
local animation = require("libs/animation")
local hands = require("libs/hands")
local ik = require("libs/ik")
local Config = require("Config.CONFIG") -- dot-form: see ptm_manual_reload.lua
local manualPump = require("stalker2.manual_pump") -- manual shotgun pump: the hand rides the fore-end part

local M = {}

local DATA_FILE = "two_hand_game_left.json"
local VERSION = 1
local HAND_BONE = "jnt_l_hand"
local RIGHT_BONE = "jnt_r_hand"
local FRAME_BONE = "jnt_offset"
local ATTACHMENT_PATH = "/weapons/attachments/"
local RTS_COMPONENT = 2
local BONE_SPACE_COMPONENT = 1
local SETTLE_S, STABLE_S = 1.0, 0.75
local STABLE_CM, STABLE_DEG = 1.0, 3.0
local MAX_SPEED = 20.0          -- cm/s horizontal: moving / sprinting holds the gun differently
local MAX_ON_GUN_CM = 60.0      -- the grip must be this close to the gun body origin
local RIG_MISMATCH_CM = 3.0     -- logged (diagnostic only) when the measured grip is off the rig's own jnt_l_hand
local SIGNATURE_RESCAN_TICKS = 60 -- full attachment rescan (same-count swaps); a child count change rescans at once

local profiles = nil            -- [key] = { loc = {x,y,z}, rot = {p,y,r}, frame, v } | { none = true, v }
local probe = { key = nil, since = 0, last = nil, stableSince = nil }
local status = nil              -- transient label text (re-measuring ...)
-- the held weapon: name, component address, child count, attachment list, profile key, grip version
local held = { name = nil, mesh = nil, address = nil, count = -1, ticks = 0, attachments = "", key = nil }
local gripVersion = 0

local function log(msg)
    pcall(function() uevr.params.functions.log_info("[GameLeftGrip] " .. msg) end)
end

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

local function enabled() return Config.twoHandGameLeftGrip ~= false end
local function rightHanded() return (1 - Config.dominantHand) == Handed.Left end

-- ---------------------------------------------------------------------------------------
-- Persistence (own file: settings.json is ~350 KB, rewriting it on the game thread costs a hitch)
-- ---------------------------------------------------------------------------------------
local function load()
    if profiles ~= nil then return end
    profiles = {}
    pcall(function()
        local t = json.load_file(DATA_FILE)
        if type(t) == "table" and type(t.profiles) == "table" then profiles = t.profiles end
    end)
end

local function save()
    pcall(function() json.dump_file(DATA_FILE, { version = VERSION, profiles = profiles }, 1) end)
end

local function getProfile(key)
    if key == nil then return nil end
    load()
    local p = profiles[key]
    if type(p) ~= "table" or p.v ~= VERSION then return nil end
    return p
end

-- ---------------------------------------------------------------------------------------
-- Profile key: weapon mesh name + attached /weapons/attachments/ meshes (sorted, unique)
-- ---------------------------------------------------------------------------------------
local function childCount(wm)
    local n = -1
    pcall(function() n = wm:GetNumChildrenComponents() end)
    return n
end

local function attachmentList(wm)
    local names, seen = {}, {}
    pcall(function()
        for _, child in ipairs(wm.AttachChildren or {}) do
            local path = nil
            pcall(function() path = child.StaticMesh:get_full_name() end)
            if path == nil then pcall(function() path = child.SkeletalMesh:get_full_name() end) end
            if path ~= nil and string.find(string.lower(path), ATTACHMENT_PATH, 1, true) then
                local short = string.match(path, "([^%./]+)$") or path
                if not seen[short] then
                    seen[short] = true
                    table.insert(names, short)
                end
            end
        end
    end)
    table.sort(names)
    return table.concat(names, "+")
end

local function bumpVersion() gripVersion = gripVersion + 1 end

local function refreshHeld(weaponName, wm)
    if weaponName == nil or not isAlive(wm) then
        if held.key ~= nil then bumpVersion() end
        held = { name = nil, mesh = nil, address = nil, count = -1, ticks = 0, attachments = "", key = nil }
        return
    end
    local address = wm:get_address()
    local count = childCount(wm)
    held.ticks = held.ticks + 1
    if held.name == weaponName and held.address == address and held.count == count and held.ticks < SIGNATURE_RESCAN_TICKS then
        held.mesh = wm
        return
    end
    local attachments = attachmentList(wm)
    local key = attachments ~= "" and (weaponName .. "|" .. attachments) or weaponName
    if key ~= held.key then bumpVersion() end
    held = { name = weaponName, mesh = wm, address = address, count = count, ticks = 0, attachments = attachments, key = key }
end

-- ---------------------------------------------------------------------------------------
-- Measurement
-- ---------------------------------------------------------------------------------------
local function angleDelta(a, b) return math.abs((a - b + 180) % 360 - 180) end

local function gripsClose(a, b)
    local dx, dy, dz = a.loc[1] - b.loc[1], a.loc[2] - b.loc[2], a.loc[3] - b.loc[3]
    return a.onGun == b.onGun and a.frame == b.frame and math.sqrt(dx * dx + dy * dy + dz * dz) <= STABLE_CM
        and angleDelta(a.rot[1], b.rot[1]) <= STABLE_DEG and angleDelta(a.rot[2], b.rot[2]) <= STABLE_DEG
        and angleDelta(a.rot[3], b.rot[3]) <= STABLE_DEG
end

-- {x,y,z}, {pitch,yaw,roll} of a transform
local function parts(t)
    local r = kismet_math_library:Quat_Rotator(t.Rotation)
    return { t.Translation.X, t.Translation.Y, t.Translation.Z }, { r.Pitch, r.Yaw, r.Roll }
end

local function getArms()
    local arms = nil
    pcall(function() arms = uevr.api:get_local_pawn(0).Mesh end)
    return isAlive(arms) and arms or nil
end

local function measure(arms, wm)
    local grip = nil
    local ok, err = pcall(function()
        local frame = wm:DoesSocketExist(fname(FRAME_BONE)) and FRAME_BONE or ""
        local frameT = frame ~= "" and wm:GetSocketTransform(fname(FRAME_BONE), RTS_COMPONENT)
            or kismet_math_library:MakeTransform(uevrUtils.vector(0, 0, 0), uevrUtils.rotator(0, 0, 0), uevrUtils.vector(1, 1, 1))
        local rigL = wm:DoesSocketExist(fname(HAND_BONE)) and wm:GetSocketTransform(fname(HAND_BONE), RTS_COMPONENT) or nil
        local handT, how = nil, nil
        if wm:DoesSocketExist(fname(RIGHT_BONE)) then
            -- arms left-in-right, carried onto the rig's right hand target
            local armsL = arms:GetSocketTransform(fname(HAND_BONE), RTS_COMPONENT)
            local armsR = arms:GetSocketTransform(fname(RIGHT_BONE), RTS_COMPONENT)
            local rigR = wm:GetSocketTransform(fname(RIGHT_BONE), RTS_COMPONENT)
            handT = kismet_math_library:ComposeTransforms(kismet_math_library:MakeRelativeTransform(armsL, armsR), rigR)
            how = "arms"
        elseif rigL ~= nil then
            handT, how = rigL, "rig" -- no right-hand target on this rig: the rig's own left-hand target
        else
            return
        end
        local rel = kismet_math_library:MakeRelativeTransform(handT, frameT)
        local loc, rot = parts(rel)
        local dist = math.sqrt(loc[1] * loc[1] + loc[2] * loc[2] + loc[3] * loc[3])
        local rigOff, rigLoc, rigRot = nil, nil, nil
        if rigL ~= nil then
            local onRig = kismet_math_library:MakeRelativeTransform(handT, rigL)
            rigLoc, rigRot = parts(onRig)
            rigOff = math.sqrt(rigLoc[1] * rigLoc[1] + rigLoc[2] * rigLoc[2] + rigLoc[3] * rigLoc[3])
        end
        grip = { loc = loc, rot = rot, frame = frame, onGun = dist <= MAX_ON_GUN_CM, how = how, rigOff = rigOff,
            rigLoc = rigLoc, rigRot = rigRot }
    end)
    if not ok then log("measure: " .. tostring(err)) end
    return grip
end

-- the game arms show the plain hold: no montage, not aiming, standing still
local function armsSettled(arms)
    local settled = false
    pcall(function()
        local anim = arms:GetAnimInstance()
        if anim ~= nil and anim:IsAnyMontagePlaying() == true then return end
        local aiming = false
        pcall(function() aiming = arms.AnimScriptInstance.WeaponData.AimingData.bAiming == true end)
        if aiming then return end
        local v = uevr.api:get_local_pawn(0):GetVelocity()
        if math.sqrt(v.X * v.X + v.Y * v.Y) > MAX_SPEED then return end
        settled = true
    end)
    return settled
end

local function resetProbe() probe = { key = nil, since = 0, last = nil, stableSince = nil } end

-- ctx = { weaponName, weaponMesh, busy } ; busy = reload / montage / menu / manual reload
local lastPumpAnchor = nil
function M.update(ctx)
    refreshHeld(ctx and ctx.weaponName or nil, ctx and ctx.weaponMesh or nil)
    -- the manual pump switching the hand anchor (fore-end part <-> game grip) re-seats the hand
    local pumpAnchor = manualPump.anchorKey()
    if pumpAnchor ~= lastPumpAnchor then
        lastPumpAnchor = pumpAnchor
        bumpVersion()
    end
    local key = held.key
    if not enabled() or key == nil then resetProbe() return end
    if getProfile(key) ~= nil then return end
    local now = os.clock()
    if probe.key ~= key then probe = { key = key, since = now, last = nil, stableSince = nil } end
    if ctx.busy then probe.since, probe.last, probe.stableSince = now, nil, nil return end
    if now - probe.since < SETTLE_S then return end
    local arms = getArms()
    if arms == nil then return end
    local grip = armsSettled(arms) and measure(arms, held.mesh) or nil
    if grip == nil then probe.last, probe.stableSince = nil, nil return end
    if probe.last ~= nil and gripsClose(grip, probe.last) then
        probe.stableSince = probe.stableSince or now
    else
        probe.stableSince = nil
    end
    probe.last = grip
    if probe.stableSince == nil or now - probe.stableSince < STABLE_S then return end

    if grip.onGun then
        profiles[key] = { loc = grip.loc, rot = grip.rot, frame = grip.frame, rigLoc = grip.rigLoc, rigRot = grip.rigRot,
            v = VERSION }
        log(string.format("game LEFT grip %s (%s, frame %s): (%.1f %.1f %.1f) / (%.1f %.1f %.1f)%s", key,
            grip.how, grip.frame ~= "" and grip.frame or "root", grip.loc[1], grip.loc[2], grip.loc[3],
            grip.rot[1], grip.rot[2], grip.rot[3],
            grip.rigOff ~= nil and string.format(", %.1f cm off the rig jnt_l_hand", grip.rigOff) or ""))
        if grip.rigOff ~= nil and grip.rigOff > RIG_MISMATCH_CM then
            log("note: the arms' left hand is not on the rig's jnt_l_hand for " .. key)
        end
    else
        profiles[key] = { none = true, v = VERSION }
        log(string.format("game LEFT grip %s: the game's left hand is off the gun (%.1f %.1f %.1f) - tuned offsets used",
            key, grip.loc[1], grip.loc[2], grip.loc[3]))
    end
    status = nil
    resetProbe()
    save()
    bumpVersion()
end

function M.remeasure()
    local key = held.key
    if key == nil then return end
    load()
    profiles[key] = nil
    save()
    resetProbe()
    bumpVersion()
    status = "re-measuring - stand still, don't aim"
end

function M.statusText()
    if not enabled() then return "off" end
    if held.key == nil then return "no weapon" end
    local what = held.attachments ~= "" and (" [" .. held.attachments .. "]") or ""
    if status ~= nil then return status .. what end
    local p = getProfile(held.key)
    if p == nil then return "not measured yet (stand still, don't aim)" .. what end
    if p.none then return "the game holds this weapon one-handed (tuned offsets used)" .. what end
    return string.format("(%.1f %.1f %.1f) / (%.1f %.1f %.1f) in %s%s", p.loc[1], p.loc[2], p.loc[3],
        p.rot[1], p.rot[2], p.rot[3], (p.frame ~= nil and p.frame ~= "") and p.frame or "root", what)
end

-- ---------------------------------------------------------------------------------------
-- Placement: socket + glove offsets (G = HB^-1 * grip) for hands.attachHandToMesh*
-- ---------------------------------------------------------------------------------------
-- false, or the grip version (a number) when the held weapon gets the game grip: a saved on-gun measurement, or none
-- yet (measured instantly at the grab). Entry compares it per tick, so any change re-seats the hand.
function M.gripState()
    if not enabled() or not rightHanded() or held.key == nil then return false end
    local p = getProfile(held.key)
    if p ~= nil and p.none then return false end
    return gripVersion
end

local function gloveHandBone()
    if hands.isIKMode() then
        local ikArms = require("stalker2.ik_arms")
        return ikArms.getGloveHandTransform ~= nil and ikArms.getGloveHandTransform(Handed.Left) or nil
    end
    local glove = hands.getHandComponent(Handed.Left)
    if not isAlive(glove) then return nil end
    return glove:GetSocketTransform(fname(HAND_BONE), RTS_COMPONENT)
end

-- parent mesh, socket, {pitch,yaw,roll}, {x,y,z} or nil (off the gun / disabled / left-handed play / not measurable)
function M.getAttach(weaponMesh)
    if M.gripState() == false or not isAlive(weaponMesh) then return nil end
    -- manual shotgun pump: the hand rides the fore-end part the player drives (stalker2/manual_pump.lua)
    local pumpPart, pumpGrip = manualPump.handAnchor(weaponMesh)
    if pumpPart ~= nil then
        local rot, loc = nil, nil
        local ok, err = pcall(function()
            local hb = gloveHandBone()
            if hb == nil then return end
            loc, rot = parts(kismet_math_library:ComposeTransforms(kismet_math_library:InvertTransform(hb), pumpGrip))
        end)
        if not ok then log("getAttach (pump): " .. tostring(err)) end
        if loc ~= nil then return pumpPart, "", rot, loc end
    end
    local p = getProfile(held.key)
    if p == nil then
        -- no settled measurement for this weapon + attachments yet: the game's grip right now
        local arms = getArms()
        local grip = arms ~= nil and measure(arms, weaponMesh) or nil
        if grip == nil or not grip.onGun then return nil end
        p = { loc = grip.loc, rot = grip.rot, frame = grip.frame, rigLoc = grip.rigLoc, rigRot = grip.rigRot }
    end
    -- Anchor: the rig's own jnt_l_hand, LIVE, so the hand follows everything the game animates on its left-hand target
    -- (shotgun pump, ...). The measured hand-on-target offset is ~0 on every weapon (the game IKs its arms onto it);
    -- older profiles without it use identity. A rig without jnt_l_hand: the static grip in jnt_offset.
    local socket, gripLoc, gripRot = nil, nil, nil
    local okRig, hasRig = pcall(function() return weaponMesh:DoesSocketExist(fname(HAND_BONE)) end)
    if okRig and hasRig then
        socket, gripLoc, gripRot = HAND_BONE, p.rigLoc or { 0, 0, 0 }, p.rigRot or { 0, 0, 0 }
    else
        local frame = p.frame or FRAME_BONE
        if frame ~= "" then
            local ok, has = pcall(function() return weaponMesh:DoesSocketExist(fname(frame)) end)
            if not ok or not has then return nil end
        end
        socket, gripLoc, gripRot = frame, p.loc, p.rot
    end
    local rot, loc = nil, nil
    local ok, err = pcall(function()
        local hb = gloveHandBone()
        if hb == nil then return end
        local gripT = kismet_math_library:MakeTransform(uevrUtils.vector(gripLoc[1], gripLoc[2], gripLoc[3]),
            uevrUtils.rotator(gripRot[1], gripRot[2], gripRot[3]), uevrUtils.vector(1, 1, 1))
        local g = kismet_math_library:ComposeTransforms(kismet_math_library:InvertTransform(hb), gripT)
        loc, rot = parts(g)
    end)
    if loc == nil then socket = nil end
    if not ok then log("getAttach: " .. tostring(err)) end
    if socket == nil then return nil end
    return weaponMesh, socket, rot, loc
end

-- ---------------------------------------------------------------------------------------
-- Live finger copy (pawn.Mesh -> left glove / IK rig, every bone below jnt_l_hand)
-- ---------------------------------------------------------------------------------------
local wantActive = false
local copy = { targets = nil, snapshots = nil, active = false }
local boneLists = {} -- [source mesh address] = { names, fnames }

-- names, and their FNames resolved once (copyOnto runs every frame for every finger bone)
local function sourceBones(arms)
    local key = arms:get_address()
    if boneLists[key] == nil then
        local names = animation.getDescendantBones(arms, HAND_BONE, false) or {}
        local fnameList = {}
        for i, name in ipairs(names) do fnameList[i] = fname(name) end
        boneLists[key] = { names = names, fnames = fnameList }
    end
    return boneLists[key]
end

local function copyTargets()
    local list = {}
    if hands.isIKMode() then
        local rig = ik.getCurrentMesh()
        if isAlive(rig) then table.insert(list, rig) end
    else
        for _, components in pairs(hands.getHandComponents() or {}) do
            local c = components[Handed.Left]
            if isAlive(c) then table.insert(list, c) end
        end
    end
    return list
end

local function addressOf(obj)
    local ok, addr = pcall(obj.get_address, obj)
    return ok and addr or nil
end

-- addrs: the addresses of the targets the copy was set up on
local function sameTargets(addrs, b)
    if addrs == nil or b == nil or #addrs ~= #b then return false end
    for i = 1, #b do
        if addressOf(b[i]) ~= addrs[i] then return false end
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
    local targets, snaps = copy.targets, copy.snapshots
    copy = { targets = nil, snapshots = nil, active = false }
    if targets == nil then return end
    local ok, err = pcall(function()
        for i, target in ipairs(targets) do
            if isAlive(target) then
                for _, b in ipairs(snaps[i] or {}) do
                    animation.setBoneSpaceLocalTransform(target, b.fname, kismet_math_library:MakeTransform(b.loc, b.rot, b.scale))
                end
            end
        end
    end)
    if not ok then log("finger restore: " .. tostring(err)) end
end

local function copyOnto(arms, target, fnames)
    local rootF = fname(HAND_BONE)
    local srcRoot = arms:GetSocketTransform(rootF, RTS_COMPONENT)
    local dstRoot = target:GetBoneTransformByName(rootF, BONE_SPACE_COMPONENT)
    if srcRoot == nil or dstRoot == nil then return end
    local srcToDst = kismet_math_library:ComposeTransforms(kismet_math_library:InvertTransform(srcRoot), dstRoot)
    for i = 1, #fnames do
        local f = fnames[i]
        local t = arms:GetSocketTransform(f, RTS_COMPONENT)
        if t ~= nil then
            target:SetBoneTransformByName(f, kismet_math_library:ComposeTransforms(t, srcToDst), BONE_SPACE_COMPONENT)
        end
    end
end

-- Entry.lua, every pre-engine tick: true while the off hand is on the game grip. false restores the fingers at once,
-- before Entry re-poses the hand.
function M.setActive(active)
    active = active == true
    if not active and copy.active then restore() end
    wantActive = active
end

function M.isActive() return wantActive end

uevr.sdk.callbacks.on_post_engine_tick(function(engine, delta)
    if not wantActive then
        if copy.active then restore() end
        return
    end
    local ok, err = pcall(function()
        local arms = getArms()
        if arms == nil then return end
        local targets = copyTargets()
        if #targets == 0 then return end
        if copy.active and not sameTargets(copy.addrs, targets) then restore() end -- mode switch / rebuilt hands
        local bones = sourceBones(arms)
        if #bones.names == 0 then return end
        if not copy.active then
            local snaps, addrs = {}, {}
            for i, target in ipairs(targets) do
                snaps[i] = snapshot(target, bones.names)
                addrs[i] = addressOf(target)
            end
            copy = { targets = targets, addrs = addrs, snapshots = snaps, active = true }
        end
        for _, target in ipairs(targets) do copyOnto(arms, target, bones.fnames) end
    end)
    if not ok then
        log("finger copy: " .. tostring(err))
        copy = { targets = nil, snapshots = nil, active = false }
    end
end)

function M.onLevelChange()
    -- old-world components: forget, never touch
    wantActive = false
    copy = { targets = nil, snapshots = nil, active = false }
    boneLists = {}
    held = { name = nil, mesh = nil, address = nil, count = -1, ticks = 0, attachments = "", key = nil }
    bumpVersion()
    resetProbe()
end

uevr.params.sdk.callbacks.on_script_reset(function()
    wantActive = false
    copy = { targets = nil, snapshots = nil, active = false }
    boneLists = {}
end)

return M
