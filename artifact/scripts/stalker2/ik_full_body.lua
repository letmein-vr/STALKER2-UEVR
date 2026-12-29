-- IK Arms mode: my body and legs (rewritten 2026-12-29 after the Outer Worlds 2 / Avowed / Cronos bodies).
--
-- The first version (2026-10-05) showed the game's own animated Pawn.Mesh under the IK arms and pinned the arms to its
-- collarbones. That pose is made for a flat screen (measured 2026-12-29, pistol in hand, standing): hips 29 cm behind
-- the capsule and 19 degrees to the side, chest twisted, left collarbone turned by 75 degrees, everything bobbing.
--
-- The IK arm rig (libs/ik.lua) is a PoseableMesh copy of the WHOLE character, its body only scaled away. So no second mesh
-- is needed as in the other games: the rig keeps its full size and its body bones are posed here every tick, before the
-- arms are solved. One mesh, no seam at the shoulders, and the finger poses stay (only body bones are written).
--   * rig: stands on the floor, turned like the capsule; its shoulders hang below a neck point that is worked out from
--     the headset (looking down swings the eyes ~14 cm forward around the neck, the shoulders must not come along)
--   * spine: upright from the hips to the shoulders. Shoulders lower than the hips allow (really crouching): the hips
--     go down and back, the spine leans, the knees bend
--   * hips: always over the same spot; height and rotation from the game's animation, squared while standing
--   * legs: the game's animation, solved again from the moved hips onto the animated feet
--   * neck and head scaled away (the head is the camera)
-- Pawn.Mesh stays hidden as in plain IK Arms and is only read; while the rig is hidden (climbing, guitar) it is shown
-- instead, arms included, without its head.
-- The body also carries the frame for the gesture zones and the items on it (stalker2/body_frame.lua).

local uevrUtils = require('libs/uevr_utils')
local controllers = require('libs/controllers')
-- dot-form requires, see ptm_manual_reload.lua
local ik = require('libs/ik')
local Config = require('Config.CONFIG')
local bodyFrame = require('stalker2.body_frame')
local suitPlaces = require('stalker2.suit_places')

local M = {}

local HANDS_MODE_IK = 2
local PRIORITY = 100          -- pawn.lua callbacks
local TICK_PRIORITY = 1100    -- before ik_weapon_sync.lua reads the rig (1000) and the arms are solved (0)

local HIPS, CHEST, NECK = "jnt_hips", "jnt_spine_03", "jnt_neck"
local SPINE = { "jnt_spine_01", "jnt_spine_02", "jnt_spine_03" } -- parents before children
local CLAVICLES = { "jnt_l_shoulder", "jnt_r_shoulder" }
local LEGS = { -- hip, knee, ankle, toes, and the helper that turns with the thigh
    { "jnt_l_up_leg", "jnt_l_leg", "jnt_l_foot", "jnt_l_toe_base", "jnt_l_up_leg_roll" },
    { "jnt_r_up_leg", "jnt_r_leg", "jnt_r_foot", "jnt_r_toe_base", "jnt_r_up_leg_roll" },
}

local RTS_COMPONENT = 2
local ALWAYS_TICK_POSE_AND_REFRESH_BONES = 0
-- eyes -> neck point, cm (forward, up)
local NECK_BACK, NECK_DOWN = 8.0, 11.0
-- shoulders relative to the eyes looking straight ahead: the fit of the plain IK arms (ik_parameters / input_parameters)
local SHOULDERS_X, SHOULDERS_Z = -14.6, -22.3
local SPINE_MIN, SPINE_MAX = 0.8, 1.2   -- height of the spine relative to its length
local LEAN_MAX = 25.0                   -- cm, hips behind the shoulders
local HIPS_MIN_Z = 25.0
local HIPS_TURN_MAX = math.rad(15)     -- animated hips, walking (the items on them stay in place)
local KNEE_TOE_PULL = 8.0               -- cm: a straight leg has no knee direction of its own, its toes give it
local WALK_SPEED = 15.0                 -- cm/s
local STANCE_RATE = 5.0                 -- 1/s, squared (standing) <-> animated (walking) hips

local function isAlive(object)
    if object == nil then return false end
    local ok, name = pcall(function() return object:get_full_name() end)
    return ok and name ~= nil
end

local function addressOf(object)
    local ok, address = pcall(function() return object:get_address() end)
    return ok and address or nil
end

local function log(text)
    pcall(function() uevr.params.functions.log_info("[IKFullBody] " .. text) end)
end

local fnames = {}
local function fname(s)
    if fnames[s] == nil then fnames[s] = uevrUtils.fname_from_string(s) end
    return fnames[s]
end

-- ---------------------------------------------------------------------------------------------
-- Vectors { x, y, z } and quaternions { x, y, z, w } as plain tables
-- ---------------------------------------------------------------------------------------------
local function vec(x, y, z) return { x = x, y = y, z = z } end
local function add(a, b) return vec(a.x + b.x, a.y + b.y, a.z + b.z) end
local function sub(a, b) return vec(a.x - b.x, a.y - b.y, a.z - b.z) end
local function scale(a, s) return vec(a.x * s, a.y * s, a.z * s) end
local function dot(a, b) return a.x * b.x + a.y * b.y + a.z * b.z end
local function cross(a, b) return vec(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x) end
local function len(a) return math.sqrt(dot(a, a)) end
local function normalize(a)
    local l = len(a)
    if l < 0.0001 then return nil end
    return scale(a, 1 / l)
end
local function qmul(a, b) -- b first, then a (UE order)
    return { x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
             y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
             z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
             w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z }
end
local function qinv(q) return { x = -q.x, y = -q.y, z = -q.z, w = q.w } end
local function qnorm(q)
    local l = math.sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w)
    return { x = q.x / l, y = q.y / l, z = q.z / l, w = q.w / l }
end
local function qrot(q, v)
    local t = scale(cross(q, v), 2)
    return add(add(v, scale(t, q.w)), cross(q, t))
end
local function qaxis(x, y, z, angle)
    local s = math.sin(angle / 2)
    return { x = x * s, y = y * s, z = z * s, w = math.cos(angle / 2) }
end
local function yawOf(q) return math.atan(2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z)) end
local function qpart(q, t) -- part t (0..1) of a rotation
    local s = q.w < 0 and -1 or 1
    return qnorm({ x = q.x * s * t, y = q.y * s * t, z = q.z * s * t, w = q.w * s * t + (1 - t) })
end
local function qbetween(a, b) -- smallest rotation from direction a to direction b
    local na, nb = normalize(a), normalize(b)
    if na == nil or nb == nil or dot(na, nb) < -0.9999 then return { x = 0, y = 0, z = 0, w = 1 } end
    local c = cross(na, nb)
    return qnorm({ x = c.x, y = c.y, z = c.z, w = 1 + dot(na, nb) })
end
local function readTransform(t)
    local r, p = t.Rotation, t.Translation
    return { q = { x = r.X, y = r.Y, z = r.Z, w = r.W }, p = vec(p.X, p.Y, p.Z) }
end

-- ---------------------------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------------------------
local active = false
local source = nil          -- { address, comp, asset, tickOption }: the live Pawn.Mesh
local ref = nil             -- [bone] = { q, p }: reference pose in component space
local unsupported = nil     -- mesh asset address without the expected bones
local rigInstance = nil     -- libs/ik.lua Rig
local square = 1            -- 1 = squared hips (standing), 0 = as animated
local frameOffset = nil     -- { x, chest, hips, lean }: the body frame in the rig's component space; lean = hips this far back
local posedAt = 0
local headHiddenOn = nil    -- address of the Pawn.Mesh whose head was hidden

local function getBodyMesh()
    local p = uevr.api:get_local_pawn(0)
    if p == nil then return nil, nil end
    -- straight off the pawn: UObjectHook.exists() can reject freshly loaded pawn parts on this backend
    local ok, mesh = pcall(function() return p.Mesh end)
    if ok and isAlive(mesh) then return mesh, p end
    return nil, nil
end

local function isWanted()
    return Config.ikFullBody == true and _G.getHandsMode ~= nil and _G.getHandsMode() == HANDS_MODE_IK
end

local function isRigHidden()
    return uevrUtils.executeUEVRCallbacksWithPriorityBooleanResult("is_hands_hidden") == true
end

function M.isActive() return active end

-- Rig hidden: the game's own body with its arms. Otherwise the answers of plain IK Arms (everything hidden).
for _, name in ipairs({ "is_pawn_body_hidden", "is_pawn_arms_hidden", "is_arms_bones_hidden" }) do
    uevrUtils.registerUEVRCallback(name, function()
        if active and isRigHidden() then return false, PRIORITY end
        return nil, 0
    end)
end

-- ---------------------------------------------------------------------------------------------
-- The rig keeps its body
-- ---------------------------------------------------------------------------------------------
local ONE, TINY = nil, nil

local function showWholeRig(rig)
    if ONE == nil then ONE, TINY = uevrUtils.vector(1, 1, 1), uevrUtils.vector(0.001, 0.001, 0.001) end
    for _, mesh in ipairs(rig.meshList or {}) do
        for _, bone in ipairs({ mesh:GetBoneName(0), fname(CHEST), fname(CLAVICLES[1]), fname(CLAVICLES[2]) }) do
            mesh:SetBoneScaleByName(bone, ONE, EBoneSpaces.ComponentSpace)
        end
        mesh:SetBoneScaleByName(fname(NECK), TINY, EBoneSpaces.ComponentSpace)
    end
end

-- libs/ik.lua scales the body away here, on creation and a few times while the new mesh settles
ik.registerOnMeshCreatedCallback(function(meshList, rig)
    if rig == nil or rig.updateBonesVisibility == nil then return end
    rigInstance = rig
    local original = rig.updateBonesVisibility
    rawset(rig, "updateBonesVisibility", function(self)
        if active then return showWholeRig(self) end
        return original(self)
    end)
    if active then showWholeRig(rig) end
end)
ik.registerOnDestroyCallback(function(rig)
    if rig == nil or rig == rigInstance then rigInstance, frameOffset = nil, nil end
end)

-- ---------------------------------------------------------------------------------------------
-- Reference pose
-- ---------------------------------------------------------------------------------------------
local function readReference(comp)
    local result = {}
    local function get(bone)
        if result[bone] ~= nil then return result[bone] end
        local index = comp:GetBoneIndex(fname(bone))
        if index < 0 then return nil end
        local t = readTransform(comp:GetRefPoseTransform(index))
        if index > 0 then
            local parent = get(comp:GetParentBone(fname(bone)):to_string())
            if parent == nil then return nil end
            t = { q = qnorm(qmul(parent.q, t.q)), p = add(parent.p, qrot(parent.q, t.p)) }
        end
        result[bone] = t
        return t
    end
    local ok = get(HIPS) ~= nil and get(NECK) ~= nil
    for _, list in ipairs({ SPINE, CLAVICLES, LEGS[1], LEGS[2] }) do
        for _, bone in ipairs(list) do ok = get(bone) ~= nil and ok end
    end
    return ok and result or nil
end

-- ---------------------------------------------------------------------------------------------
-- Posing
-- ---------------------------------------------------------------------------------------------
local boneTransform = nil

local function setBone(rigMesh, bone, q, p)
    if boneTransform == nil then boneTransform = uevrUtils.get_transform() end
    local r = boneTransform.Rotation
    r.X, r.Y, r.Z, r.W = q.x, q.y, q.z, q.w
    boneTransform.Translation = uevrUtils.vector(p.x, p.y, p.z)
    rigMesh:SetBoneTransformByName(fname(bone), boneTransform, EBoneSpaces.ComponentSpace)
end

-- The middle between the shoulders relative to the capsule, in the body's own directions
local function shouldersFromHead(root, yaw)
    local eye, rot = controllers.getControllerLocation(2), controllers.getControllerRotation(2)
    if eye == nil or rot == nil then return nil end
    local base = root:K2_GetComponentLocation()
    local p, y, r = math.rad(rot.Pitch), math.rad(rot.Yaw) - yaw, math.rad(rot.Roll)
    local sp, cp, sy, cy, sr, cr = math.sin(p), math.cos(p), math.sin(y), math.cos(y), math.sin(r), math.cos(r)
    local headX = vec(cp * cy, cp * sy, sp)
    local headZ = vec(-(cr * sp * cy + sr * sy), cy * sr - cr * sp * sy, cr * cp)
    local dx, dy, c, s = eye.X - base.X, eye.Y - base.Y, math.cos(yaw), math.sin(yaw)
    local e = vec(dx * c + dy * s, -dx * s + dy * c, eye.Z - base.Z)
    if math.abs(e.x) > 80 or math.abs(e.y) > 80 or math.abs(e.z) > 200 then return nil end -- not tracked yet
    local neck = sub(sub(e, scale(headX, NECK_BACK)), scale(headZ, NECK_DOWN))
    return vec(neck.x + NECK_BACK + SHOULDERS_X + (tonumber(Config.ikBodyForward) or 0), neck.y,
               neck.z + NECK_DOWN + SHOULDERS_Z + (tonumber(Config.ikBodyUp) or 0))
end

-- One leg from its moved hip back onto the foot position `target`. A bent knee keeps its side, a straight one follows the toes.
local function solveLeg(rigMesh, bones, thigh, calf, foot, toes, roll, target)
    local a, b = len(sub(calf.p, thigh.p)), len(sub(foot.p, calf.p))
    local line = sub(target, thigh.p)
    local dir = normalize(line)
    if dir == nil then return end
    local distance = math.max(math.abs(a - b) + 1, math.min(len(line), (a + b) * 0.998))
    local ahead = normalize(vec(toes.p.x - foot.p.x, toes.p.y - foot.p.y, 0))
    if ahead == nil or ahead.x <= 0 then ahead = vec(1, 0, 0) end -- a trailing foot points down / back
    local swing = qbetween(sub(foot.p, thigh.p), line) -- the whole leg first, so that the knee bends the same way
    local bend = qrot(swing, sub(calf.p, thigh.p))
    bend = add(sub(bend, scale(dir, dot(bend, dir))), scale(qrot(swing, ahead), KNEE_TOE_PULL))
    local pole = normalize(sub(bend, scale(dir, dot(bend, dir))))
    if pole == nil then return end
    local along = (a * a + distance * distance - b * b) / (2 * distance)
    local out = math.sqrt(math.max(0, a * a - along * along))
    local knee = add(thigh.p, add(scale(dir, along), scale(pole, out)))
    local ankle = add(thigh.p, scale(dir, distance))
    local turn = qmul(qbetween(qrot(swing, sub(calf.p, thigh.p)), sub(knee, thigh.p)), swing)
    setBone(rigMesh, bones[1], qmul(turn, thigh.q), thigh.p)
    setBone(rigMesh, bones[5], qmul(turn, roll.q), add(thigh.p, qrot(turn, sub(roll.p, thigh.p))))
    setBone(rigMesh, bones[2], qmul(qbetween(qrot(turn, sub(foot.p, calf.p)), sub(ankle, knee)), qmul(turn, calf.q)), knee)
    setBone(rigMesh, bones[3], foot.q, ankle)
    setBone(rigMesh, bones[4], toes.q, add(ankle, sub(toes.p, foot.p)))
end

local function pose(pawn, comp, rigMesh, delta)
    local root = pawn.RootComponent
    local shoulders = shouldersFromHead(root, math.rad(root:K2_GetComponentRotation().Yaw))
    if shoulders == nil then return false end
    local refClavicle = ref[CLAVICLES[1]].p

    -- the rig: on the floor, its reference shoulders under the player's
    local floorZ = comp:K2_GetComponentLocation().Z - root:K2_GetComponentLocation().Z
    local x, y = shoulders.x - refClavicle.x, shoulders.y
    if rigInstance ~= nil then -- its own tick writes the height again, from this
        rigInstance.meshLocationOffset = uevrUtils.vector(x, y, floorZ - (root.CapsuleHalfHeight or 0))
    end
    rigMesh:K2_SetRelativeLocationAndRotation(uevrUtils.vector(x, y, floorZ), uevrUtils.rotator(0, 0, 0), false, reusable_hit_result, false)

    -- hips: height from the animation as far as the spine allows, over the same spot, leaning back when it is short
    local anim = readTransform(comp:GetSocketTransform(fname(HIPS), RTS_COMPONENT))
    local refHips, refChest = ref[HIPS], ref[CHEST]
    local spineLength = refChest.p.z - refHips.p.z
    local chestZ = math.max(40, shoulders.z - floorZ - (refClavicle.z - refChest.p.z))
    local hipsZ = math.max(chestZ - spineLength * SPINE_MAX, math.min(anim.p.z, chestZ - spineLength * SPINE_MIN))
    hipsZ = math.max(HIPS_MIN_Z, math.min(hipsZ, math.max(anim.p.z, refHips.p.z)))
    local lean = math.min(LEAN_MAX, 3 * math.max(0, spineLength * 0.97 - (chestZ - hipsZ)))
    local leanAngle = math.atan(lean, math.max(1, chestZ - hipsZ))

    local v = pawn.CharacterMovement.Velocity
    local walking = v.X * v.X + v.Y * v.Y > WALK_SPEED * WALK_SPEED
    square = square + ((walking and 0 or 1) - square) * math.min(1, delta * STANCE_RATE)
    local animYaw = yawOf(qmul(anim.q, qinv(refHips.q)))
    local turn = qaxis(0, 0, 1, math.max(-HIPS_TURN_MAX, math.min(HIPS_TURN_MAX, animYaw)) * (1 - square) - animYaw)
    local hipsTurned = qnorm(qmul(turn, anim.q))
    local hipsP = vec(refHips.p.x - lean, refHips.p.y, hipsZ)
    setBone(rigMesh, HIPS, qnorm(qmul(qaxis(0, 1, 0, leanAngle * 0.7), hipsTurned)), hipsP)

    -- spine: the turn of the hips fades out on the way up, the lean too (upright chest: its items stay on it)
    local hipDelta = qmul(hipsTurned, qinv(refHips.q))
    for _, bone in ipairs(SPINE) do
        local b = ref[bone]
        local f = (b.p.z - refHips.p.z) / spineLength
        local q = qmul(qaxis(0, 1, 0, leanAngle * (1 - f)), qmul(qpart(hipDelta, 1 - f), b.q))
        setBone(rigMesh, bone, qnorm(q), vec(b.p.x - lean * (1 - f), b.p.y, hipsZ + f * (chestZ - hipsZ)))
    end
    local lift = chestZ - refChest.p.z
    for _, bone in ipairs(CLAVICLES) do
        local b = ref[bone]
        setBone(rigMesh, bone, b.q, vec(b.p.x, b.p.y, b.p.z + lift))
    end

    -- legs: turned with the hips about the spot the hips stand over, feet at their animated height
    local spot = vec(refHips.p.x, refHips.p.y, 0)
    local animSpot = vec(anim.p.x, anim.p.y, 0)
    for _, bones in ipairs(LEGS) do
        local moved = {}
        for i, bone in ipairs(bones) do
            local t = readTransform(comp:GetSocketTransform(fname(bone), RTS_COMPONENT))
            moved[i] = { q = qnorm(qmul(turn, t.q)), p = add(spot, qrot(turn, sub(t.p, animSpot))) }
        end
        local target = moved[3].p
        local shift = vec(-lean, 0, hipsZ - anim.p.z) -- of the hips; the foot stays
        for i = 1, #moved do moved[i].p = add(moved[i].p, shift) end
        solveLeg(rigMesh, bones, moved[1], moved[2], moved[3], moved[4], moved[5], target)
    end

    frameOffset = { x = refClavicle.x - SHOULDERS_X, chest = refClavicle.z + lift - SHOULDERS_Z,
                    hips = hipsZ + (refClavicle.z - SHOULDERS_Z - refHips.p.z), lean = lean }
    posedAt = os.clock()
    return true
end

-- ---------------------------------------------------------------------------------------------
-- The body as the frame of the gesture zones and items (stalker2/body_frame.lua)
-- ---------------------------------------------------------------------------------------------
local points = nil -- places of the items relative to the frame, for the suit worn
local function readPoints(meshName)
    points = {}
    local eyeX, eyeZ = ref[CLAVICLES[1]].p.x - SHOULDERS_X, ref[CLAVICLES[1]].p.z - SHOULDERS_Z
    local places, known = suitPlaces.places(meshName)
    for slot, p in pairs(places) do points[slot] = { p[1] - eyeX, p[2], p[3] - eyeZ } end
    if not known then log(meshName .. " is not in suit_places.lua: items at an average distance") end
end

bodyFrame.setProvider(function()
    if not active or frameOffset == nil or points == nil or os.clock() - posedAt > 0.5 then return nil end
    local rigMesh = ik.getCurrentMesh()
    if not isAlive(rigMesh) then return nil end
    local loc, yawDeg = rigMesh:K2_GetComponentLocation(), rigMesh:K2_GetComponentRotation().Yaw
    local yaw = math.rad(yawDeg)
    local now = {}
    for slot, p in pairs(points) do
        now[slot] = suitPlaces.ON_HIPS[slot] and { p[1] - frameOffset.lean, p[2], p[3] } or p
    end
    return { x = loc.X + math.cos(yaw) * frameOffset.x, y = loc.Y + math.sin(yaw) * frameOffset.x, yaw = yawDeg,
             chest = loc.Z + frameOffset.chest, hips = loc.Z + frameOffset.hips, points = now }
end)

-- ---------------------------------------------------------------------------------------------
-- On / off
-- ---------------------------------------------------------------------------------------------
local function setHeadHidden(mesh, hidden)
    local address = addressOf(mesh)
    if hidden and headHiddenOn ~= address then
        if pcall(function() mesh:HideBoneByName(fname(NECK), 0) end) then headHiddenOn = address end
    elseif not hidden and headHiddenOn == address then
        pcall(function() mesh:UnHideBoneByName(fname(NECK)) end)
        headHiddenOn = nil
    end
end

local function forgetSource()
    if source ~= nil and isAlive(source.comp) and source.tickOption ~= nil then
        pcall(function() source.comp.VisibilityBasedAnimTickOption = source.tickOption end)
    end
    source, ref, points = nil, nil, nil
end

local function deactivate()
    if not active then return end
    active, frameOffset = false, nil
    local mesh = getBodyMesh()
    if mesh ~= nil then setHeadHidden(mesh, false) end
    headHiddenOn = nil
    forgetSource()
    if ik.exists() then ik.destroyAll() end -- rebuilt without a body within ~1 s
    log("off")
end

local function update(delta)
    if not isWanted() then deactivate() return end
    local comp, pawn = getBodyMesh()
    if comp == nil then return end
    local asset = comp.SkeletalMesh
    if asset == nil then return end
    local assetAddress = addressOf(asset)
    if source == nil or source.address ~= addressOf(comp) or source.asset ~= assetAddress then -- new pawn or suit
        if assetAddress == unsupported then deactivate() return end
        source, ref = nil, readReference(comp)
        if ref == nil then
            unsupported = assetAddress
            log("no body: this character's skeleton is not supported (" .. asset:get_full_name() .. ")")
            deactivate()
            return
        end
        source = { address = addressOf(comp), comp = comp, asset = assetAddress, tickOption = comp.VisibilityBasedAnimTickOption }
        readPoints(asset:get_fname():to_string())
        log("body: " .. asset:get_full_name())
    end
    if comp.VisibilityBasedAnimTickOption ~= ALWAYS_TICK_POSE_AND_REFRESH_BONES then -- hidden, its bones would freeze
        comp.VisibilityBasedAnimTickOption = ALWAYS_TICK_POSE_AND_REFRESH_BONES
    end
    setHeadHidden(comp, true)
    if not active then
        active, square = true, 1
        if rigInstance ~= nil then pcall(showWholeRig, rigInstance) end
        log("on")
    end
    local rigMesh = ik.getCurrentMesh()
    if not isAlive(rigMesh) or isRigHidden() then return end
    pose(pawn, comp, rigMesh, delta)
end

local lastError = nil
uevrUtils.registerPreEngineTickCallback(function(engine, delta)
    local ok, err = pcall(update, delta or 0.014)
    if not ok and lastError ~= tostring(err) then
        lastError = tostring(err)
        log("ERROR " .. lastError)
    end
end, TICK_PRIORITY)

uevrUtils.registerPreLevelChangeCallback(function()
    -- the level takes the pawn and its mesh with it
    source, ref, points, headHiddenOn, frameOffset = nil, nil, nil, nil, nil
end)

uevr.sdk.callbacks.on_script_reset(function()
    pcall(function()
        local mesh = getBodyMesh()
        if mesh ~= nil then setHeadHidden(mesh, false) end
        forgetSource()
    end)
end)

return M
