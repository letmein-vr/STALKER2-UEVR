-- The gun's body stands still in the hand while a short animation of the gun has to run (2026-12-26; fire_switch.lua:
-- the game changes the fire mode on a notify of the gun's own montage, so its bones cannot be frozen).
--
-- The gun hangs in the hand by its component; the montage moves the body's bone (jnt_offset) in it by some mm and degrees.
-- Until it is back at rest
--   * Base/basic.lua keeps the offset it had (it reads that bone and would follow one frame late), and
--   * the DRAWN gun is moved so that the body stands where it would at rest. As in gun_kick.lua the game's own tick sees
--     the gun where the hand holds it.
-- Things on jnt_offset stand still with it. In IK Arms the hands are solved against the gun before it is moved: there
-- they have to hang on the component, at rest(wm).
local uevrUtils = require("libs/uevr_utils")
local quat = require("libs/core/quat_math")
local learn = require("stalker2.reload_learn")

local M = {}

local compose, inverse, relative = learn.compose, learn.inverse, learn.relative

local RESTORE_PRIORITY = 1200 -- engine tick: before gun_kick.lua (1100) and ik_weapon_sync.lua (1000) put theirs back
local NEAR_CM, NEAR_DEG = 0.02, 0.05
local GIVE_UP_S = 1.0         -- after release(): it stays where it is then
local MAX_S = 6.0             -- never released

local held = nil              -- { address, rest = the body in the component, since, releasedAt, peak }
local moved = nil             -- { address, component, own = pose the hand holds it at, drawn }

local fnames = {}
local function fname(s)
    if fnames[s] == nil then fnames[s] = uevrUtils.fname_from_string(s) end
    return fnames[s]
end

local function bodyOf(wm)
    local tr = wm:GetSocketTransform(fname("jnt_offset"), 2) -- component space
    local q, t = tr.Rotation, tr.Translation
    return { q = { w = q.W, x = q.X, y = q.Y, z = q.Z }, t = { x = t.X, y = t.Y, z = t.Z } }
end

local function poseOf(component)
    local l, r = component:K2_GetComponentLocation(), component:K2_GetComponentRotation()
    return { q = quat.fromRotator(r.Pitch, r.Yaw, r.Roll), t = { x = l.X, y = l.Y, z = l.Z } }
end

local function writePose(component, T)
    local p, y, r = quat.toRotator(T.q)
    component:K2_SetWorldLocationAndRotation(uevrUtils.vector(T.t.x, T.t.y, T.t.z), uevrUtils.rotator(p, y, r),
        false, reusable_hit_result, false)
end

local function apart(a, b) -- cm, degrees
    local D = relative(a, b)
    return math.sqrt(D.t.x * D.t.x + D.t.y * D.t.y + D.t.z * D.t.z), math.deg(2 * math.asin(math.min(1,
        math.sqrt(D.q.x * D.q.x + D.q.y * D.q.y + D.q.z * D.q.z))))
end

-- C = the component's pose, body / rest = the body in it now / at rest -> the pose at which the body stands as at rest
function M.corrected(C, body, rest)
    return compose(inverse(body), compose(rest, C))
end

-- The gun is at rest now: from here on it stays so.
function M.hold(wm)
    local address = wm:get_address()
    if held ~= nil and held.address == address then
        held.releasedAt, held.since = nil, os.clock()
        return
    end
    held = { address = address, rest = bodyOf(wm), since = os.clock(), peakCm = 0, peakDeg = 0 }
end

-- The animation is over: held on until the body is back by itself.
function M.release()
    if held ~= nil then held.releasedAt = held.releasedAt or os.clock() end
end

function M.isHeld(wm)
    return held ~= nil and wm ~= nil and wm:get_address() == held.address
end

-- the body in the component, at rest
function M.body(wm)
    if M.isHeld(wm) then return held.rest end
    return bodyOf(wm)
end

-- the pose the hand holds the gun at (whether or not the gun is drawn elsewhere now)
function M.poseInHand(wm)
    if moved ~= nil and moved.address == wm:get_address() then return moved.own end
    return poseOf(wm)
end

local function putBack()
    local was = moved
    moved = nil
    if was == nil then return end
    pcall(function()
        if not UEVR_UObjectHook.exists(was.component) then return end
        -- (UEVR may have placed it anew since)
        local cm, deg = apart(poseOf(was.component), was.drawn)
        if cm < 0.01 and deg < 0.05 then writePose(was.component, was.own) end
    end)
end

-- Base/basic.lua, around everything else that places the gun for the frame
function M.beforePlaced() if moved ~= nil then putBack() end end

function M.onWeaponPlaced(weapon)
    if held == nil then return end
    local ok, err = pcall(function()
        local now = os.clock()
        if weapon:get_address() ~= held.address or now - held.since > MAX_S then held = nil return end
        local body = bodyOf(weapon)
        local cm, deg = apart(body, held.rest)
        held.peakCm, held.peakDeg = math.max(held.peakCm, cm), math.max(held.peakDeg, deg)
        local still = cm < NEAR_CM and deg < NEAR_DEG
        if held.releasedAt ~= nil and (now - held.releasedAt > GIVE_UP_S or (still and now - held.releasedAt > 0.05)) then
            uevr.params.functions.log_info(string.format("[StillGun] held %.2f s, its animation moved it %.2f cm, %.1f deg%s",
                now - held.since, held.peakCm, held.peakDeg, still and "" or ", not back at rest"))
            held = nil
            return
        end
        if still then return end
        local own = poseOf(weapon)
        local to = M.corrected(own, body, held.rest)
        writePose(weapon, to)
        moved = { address = held.address, component = weapon, own = own, drawn = to }
    end)
    if not ok then
        held = nil
        pcall(function() uevr.params.functions.log_info("[StillGun] " .. tostring(err)) end)
    end
end

uevrUtils.registerPreEngineTickCallback(putBack, RESTORE_PRIORITY)

uevrUtils.registerPreLevelChangeCallback(function() held, moved = nil, nil end)

uevr.params.sdk.callbacks.on_script_reset(function()
    putBack()
    held = nil
end)

return M
