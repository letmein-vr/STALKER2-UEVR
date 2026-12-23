-- manual_bolt.lua
-- Hand-worked bolt for bolt-action rifles (2026-12-23, Three-Line / SK_ThreeLine).
--
-- The left hand takes the bolt knob (left grip near it) and works it like the real one: lift the handle, pull back,
-- push forward, turn down. The bolt stays wherever it is let go.
--   * after every shot (Config.manualBoltCycle) the bolt stays shut and the trigger is dead until it was worked; the
--     spent case rides out with the bolt and is thrown at the end of the pull (as fast as the pull was);
--   * let go with the bolt back = the game's reload is started unseen and rounds go in one by one from the hip
--     (ptm_manual_reload.lua, shell by shell);
--   * with a round in and the bolt home and turned down the reload is ended and the rifle fires. The trigger no longer
--     closes the bolt by itself (Config.manualBolt).
-- A round taken at the hip with the bolt shut still opens it with the game's own animation.
--
-- Rig facts (MCP, live 2026-12-23), all relative to the receiver bone jnt_offset, X = muzzle, Y = right, Z = up:
--   jnt_guide_bar (parent jnt_offset) slides from x 12.530 (shut) to 1.380 (back); the first 0.567 cm come from the
--   handle's cam while it turns. jnt_bolt (parent jnt_guide_bar, x +1.813) turns 0 -> 90 deg about X. jnt_hammer rides
--   on jnt_guide_bar. The chambered round / spent case sit 12.702 ahead of the guide bar. Bolt mesh bounds: x -6.0..8.5,
--   y ..4.1, z -6.1..: a bent handle, its knob right and down when shut, right and up when open.
--   Shot montages MG_threeline_fp_shoot*: recoil 0-0.467 s, then the game's own bolt work in section "End" (0.467,
--   sounds from 0.479, casing 0.761, AnimNotify_ChangeWeaponIdle 1.046-1.050) or, on the last round, in the section
--   at 1.667 (the same + 1.2 s, idle notify 2.206-2.251). In it the rig's right hand leaves the grip.
--   While bNoSkeletonUpdate holds the gun's bones its montage clock stands still (tested), so a shot cannot be frozen:
--   the bolt work is skipped by moving the montage's position over it (no notify in between fires).
--
-- The parts are static meshes hanging on those bones; each frame they are placed relative to whatever pose the bones
-- have at that moment, so the game's own bolt motion never shows while the player has the bolt.
--
-- Driven by ptm_manual_reload.lua through M.host; tick() per engine tick, on_xinput_pre() before its input handling.

local uevrUtils = require("libs/uevr_utils")
local controllers = require("libs/controllers")
local quat = require("libs/core/quat_math")
local Config = require("Config.CONFIG") -- dot-form: see ptm_manual_reload.lua
local pump = require("stalker2.manual_pump") -- thrown casing + Wwise notify hook

local M = { host = nil }

local SHOOT = "/Game/_STALKER2/Animations/Weapons/sr/ThreeLine/AnimSequences/fp/Shoot/MG_threeline_fp_shoot.MG_threeline_fp_shoot"
local RIGS = {
    ["sk_threeline"] = {
        joints = { guide = "jnt_guide_bar", bolt = "jnt_bolt", hammer = "jnt_hammer", shell = "jnt_shell", round = "jnt_bullet" },
        shutX = 12.5298, boltX = 1.8126, hammerX = -6.1098, axisZ = 7.2089, stroke = 11.15, cam = 0.5673,
        knob = { x = -0.1, y = 3.15, z = -5.05 },  -- its centre from the bolt bone, handle down (mesh vertices, radius 1 cm)
        chamberX = 12.7019,                        -- round / case ahead of the guide bar
        magTop = { x = 15.02, y = 0.0, z = 6.545 }, -- top round in the magazine
        eject = { loc = { 14.5, 0.8, 7.6 }, rot = { 0, 0, 0 }, vel = { -35, 120, 60 }, yawRate = -800 },
        skipFrom = 0.4667, skipTo = 1.04, lastFrom = 1.6667, lastTo = 2.185,
        shootMontage = "AnimMontage " .. SHOOT,
        sounds = { lift = { 0, 1 }, pull = { 14 }, push = { 2 }, lock = { 5 } }, -- ..AnimNotify_AkEvent_C_<n>
        soundName = "AnimNotify_AkEvent_C " .. SHOOT .. ".AnimNotify_AkEvent_C_%d",
    },
}

local LEFT_GRIP = 0x0100          -- XINPUT_GAMEPAD_LEFT_SHOULDER
local TRIGGER_RAW = 30
local OPEN_DEG = 90
local DETENT_DEG = 7              -- hand travel before the handle leaves its shut position ...
local TOP_DEG = 80                -- ... and at which it is fully up
local DROP_DEG = 30               -- let go below this: the handle falls shut
local KNOB_SLACK_CM = 1.0         -- along the bolt, for the grab distance
local SKIP_S = 0.12               -- the gun settles from the recoil to the end of the game's bolt work in this time
local RELEASE_S = 0.25            -- bolt back and let go this long = rounds are wanted
local GRAB_BLEND_S = 0.1
local FRICTION_CM = 1.2
local FINGERS_CLOSE_S = 0.5       -- after the grab the fingers take the grip pose: the knob is kept between them meanwhile
-- the knob sits in the middle of these
local GRIP_BONES = { "jnt_l_hand_index_01", "jnt_l_hand_index_02", "jnt_l_hand_index_03", "jnt_l_hand_thumb_02", "jnt_l_hand_thumb_03" }
local MISS_RETRY_S = 30.0

local cur = nil        -- held rifle: { wm, addr, name, R, parts = { guide = { comp, addr, base = {q,t}, visible } ... } }
local st = nil         -- bolt state, see newState()
local grip = nil       -- scene component on the receiver the hand hangs on while it has the knob
local handOn = false
local shot = nil       -- { m, addr, phase, from, to, at, rate }
local lastMontage, lastMontageShoot, lastPos = nil, false, 0
local near, wasNear = false, false
local gripWas, gripMine, grabWanted, releaseWanted = false, false, false, false
local latch, dryTold = false, false
local scanAt = 0
local soundMiss = {}

local function newState()
    return {
        s = 0, th = 0, region = "turn",   -- cm back from shut, handle deg, which of the two is moving
        driving = false,                  -- the parts are placed here
        needCycle = false, sawBack = false, caseIn = false, live = false,
        grab = nil,                       -- { off, q = knob from the controller and its rotation at the grab, hand = see attachHand }
        releasedAt = nil, asked = false, closeUntil = nil, closing = false,
        lifted = false, armed = { lift = true }, frictionAt = 0, speed = 0, lastS = 0, lastAt = 0,
    }
end
st = newState()

local function log(fmt, ...)
    local msg = string.format(fmt, ...)
    pcall(function() uevr.params.functions.log_info("[ManualBolt] " .. msg) end)
end

local fnames = {}
local function fname(s)
    if fnames[s] == nil then fnames[s] = uevrUtils.fname_from_string(s) end
    return fnames[s]
end

local function addrOf(o)
    if o == nil then return nil end
    local ok, a = pcall(function() return o:get_address() end)
    return ok and a or nil
end

local function haptic(hand, duration, amplitude)
    pcall(function() uevrUtils.triggerHapticVibration(hand, 0, duration, 1000, amplitude) end)
end

local function clamp(v, a, b) return v < a and a or (v > b and b or v) end

function M.enabled()
    return Config.manualBolt ~= false and M.host ~= nil and M.host.enabled()
end

-- the held weapon's bolt is worked by hand
function M.wanted() return cur ~= nil and M.enabled() end
function M.isOpen() return M.wanted() and st.driving and st.s > cur.R.stroke * 0.5 end
function M.isGripping() return st.grab ~= nil end
-- from the grip press on (the knob itself is taken a moment later, with the frame's poses)
function M.ownsHand() return st.grab ~= nil or grabWanted end
-- The free hand's grip curl has to be off before the press that takes the knob: its input handler sees the raw pad first
-- and curls from the open hand, against the grip pose (visible flick). A hand that comes near already closed keeps it.
function M.locksFingers() return M.wanted() and (M.ownsHand() or (near and not gripWas)) end
local function isShut() return st.s <= 0.001 and st.th <= 0.001 end
local function isBlocked() return st.needCycle or (st.driving and not isShut()) or st.grab ~= nil end

-- ---------------------------------------------------------------------------------------
-- Rigid transforms { q, t }, UE order: compose(a, b) = a, then b (see rack_slide.lua)
-- ---------------------------------------------------------------------------------------
local IDENT = { w = 1, x = 0, y = 0, z = 0 }

local function compose(a, b)
    local r = quat.rotate(b.q, a.t.x, a.t.y, a.t.z)
    return { q = quat.mul(b.q, a.q), t = { x = r.x + b.t.x, y = r.y + b.t.y, z = r.z + b.t.z } }
end

local function inverse(a)
    local qi = quat.inv(a.q)
    local r = quat.rotate(qi, a.t.x, a.t.y, a.t.z)
    return { q = qi, t = { x = -r.x, y = -r.y, z = -r.z } }
end

local function fromLocRot(l, r)
    return { q = quat.fromRotator(r.Pitch, r.Yaw, r.Roll), t = { x = l.X, y = l.Y, z = l.Z } }
end

local function worldOf(comp, socket)
    if socket then return fromLocRot(comp:GetSocketLocation(fname(socket)), comp:GetSocketRotation(fname(socket))) end
    return fromLocRot(comp:K2_GetComponentLocation(), comp:K2_GetComponentRotation())
end

local function jointLocal(wm, joint) -- relative to its parent bone
    local tr = wm:GetSocketTransform(fname(joint), 3)
    local q, t = tr.Rotation, tr.Translation
    return { q = { w = q.W, x = q.X, y = q.Y, z = q.Z }, t = { x = t.X, y = t.Y, z = t.Z } }
end

local function setRelative(comp, T)
    local p, y, r = quat.toRotator(T.q)
    comp:K2_SetRelativeLocationAndRotation(uevrUtils.vector(T.t.x, T.t.y, T.t.z), uevrUtils.rotator(p, y, r),
        false, reusable_hit_result, false)
end

-- ---------------------------------------------------------------------------------------
-- The bolt's path (no engine calls: also run by the offline test)
-- ---------------------------------------------------------------------------------------
-- the knob in the receiver's frame
function M.knobAt(R, s, th)
    local a = math.rad(th)
    local c, n = math.cos(a), math.sin(a)
    return { x = R.shutX - s + R.boltX + R.knob.x, y = R.knob.y * c - R.knob.z * n, z = R.axisZ + R.knob.y * n + R.knob.z * c }
end

-- where the hand wants the knob -> bolt travel, handle angle, region
function M.solve(R, region, s, th, target)
    local dy, dz = target.y, target.z - R.axisZ
    local hand
    if dy * dy + dz * dz < 1 then
        hand = th -- on the bolt's axis: no direction to read
    else
        hand = math.deg(math.atan(dz, dy) - math.atan(R.knob.z, R.knob.y))
        hand = (hand - 45 + 180) % 360 - 180 + 45
    end
    local angle = clamp((hand - DETENT_DEG) * OPEN_DEG / (TOP_DEG - DETENT_DEG), 0, OPEN_DEG)
    local back = R.shutX + R.boltX + R.knob.x - target.x
    if region == "slide" then
        s = clamp(back, R.cam, R.stroke)
        if s > R.cam + 0.05 or angle >= OPEN_DEG then return s, OPEN_DEG, "slide" end
    end
    if angle >= OPEN_DEG and back > R.cam + 0.4 then return clamp(back, R.cam, R.stroke), OPEN_DEG, "slide" end
    return R.cam * angle / OPEN_DEG, angle, "turn"
end

-- ---------------------------------------------------------------------------------------
-- Sounds: the game's own bolt sounds, taken from the shot montage and played with the hand's bolt
-- ---------------------------------------------------------------------------------------
local function find(name)
    if (soundMiss[name] or 0) > os.clock() then return nil end
    local ok, o = pcall(function() return uevr.api:find_uobject(name) end) -- a hit is a hash lookup; a miss is slow
    if ok and o ~= nil then return o end
    soundMiss[name] = os.clock() + MISS_RETRY_S
    return nil
end

local function play(kind)
    if cur == nil then return end
    local montage = find(cur.R.shootMontage)
    if montage == nil then return end
    for _, n in ipairs(cur.R.sounds[kind] or {}) do
        local notify = find(string.format(cur.R.soundName, n))
        if notify ~= nil then pump.replayNotify(notify, cur.wm, montage) end
    end
end

-- Wwise notifies of the game's own bolt work are swallowed (manual_pump.lua owns the hook)
local function blocksNotify(_, locals)
    if cur == nil or not M.enabled() then return false end
    local mesh, anim = locals.MeshComp, locals.Animation
    if mesh == nil or anim == nil or mesh:get_address() ~= cur.addr then return false end
    local name = string.lower(anim:get_fname():to_string())
    if string.find(name, "shoot", 1, true) then return Config.manualBoltCycle ~= false end
    if st.driving and string.find(name, "reload", 1, true) then
        local phase = M.host.phase()
        return phase == "opening" or phase == "tail"
    end
    return false
end
pump.addNotifyFilter(blocksNotify)

-- ---------------------------------------------------------------------------------------
-- Parts
-- ---------------------------------------------------------------------------------------
-- (all of them sit on their bone without an offset and are always visible: read live, so nothing has to be remembered)
local function scan(wm, R)
    local parts, n = {}, 0
    pcall(function()
        for _, child in ipairs(wm.AttachChildren or {}) do
            pcall(function()
                if child.StaticMesh == nil then return end
                local socket = child.AttachSocketName:to_string()
                for key, joint in pairs(R.joints) do
                    -- "WeaponAttachment...": the game's own parts, never a round of ours gliding in
                    if socket == joint and parts[key] == nil
                       and string.find(string.lower(child:get_full_name()), "weaponattachment", 1, true) then
                        parts[key] = { comp = child, addr = addrOf(child) }
                        n = n + 1
                    end
                end
            end)
        end
    end)
    if parts.guide == nil or parts.bolt == nil then return nil end
    return parts
end

-- the parts still hang on the held rifle (the game recycles them on a swap; never touch an old one)
local function partsAlive(wm)
    local live = {}
    local ok = pcall(function()
        for _, child in ipairs(wm.AttachChildren or {}) do live[child:get_address()] = true end
    end)
    if not ok then return false end
    for _, part in pairs(cur.parts) do
        if not live[part.addr] then return false end
    end
    return true
end

-- the held weapon still is this rifle with these parts: they may be put back
local function touchable()
    local wm = cur ~= nil and M.host ~= nil and M.host.mesh() or nil
    return wm ~= nil and addrOf(wm) == cur.addr and partsAlive(wm)
end

local function show(part, on)
    if part == nil or part.shown == on then return end
    part.shown = on
    pcall(function()
        part.comp:SetVisibility(on, false)
        part.comp:SetHiddenInGame(not on, false)
    end)
end

local function restoreParts()
    if cur == nil then return end
    for _, part in pairs(cur.parts) do
        pcall(setRelative, part.comp, { q = IDENT, t = { x = 0, y = 0, z = 0 } })
        if part.shown == false then show(part, true) end
        part.shown = nil
    end
end

-- part at D (receiver frame), whatever its bone C (receiver frame) does
local function place(part, D, C)
    if part ~= nil then setRelative(part.comp, compose(D, inverse(C))) end
end

local function applyParts()
    local R, wm, P = cur.R, cur.wm, cur.parts
    local J = R.joints
    local gx = R.shutX - st.s
    local a = math.rad(st.th) / 2
    local guideC = jointLocal(wm, J.guide)
    local boltC = compose(jointLocal(wm, J.bolt), guideC)
    place(P.guide, { q = IDENT, t = { x = gx, y = 0, z = R.axisZ } }, guideC)
    place(P.bolt, { q = { w = math.cos(a), x = math.sin(a), y = 0, z = 0 }, t = { x = gx + R.boltX, y = 0, z = R.axisZ } }, boltC)
    if P.hammer ~= nil then
        place(P.hammer, { q = IDENT, t = { x = gx + R.hammerX, y = 0, z = R.axisZ } }, compose(jointLocal(wm, J.hammer), guideC))
    end
    local faceX = gx + R.chamberX
    if P.shell ~= nil then
        show(P.shell, st.caseIn)
        if st.caseIn then place(P.shell, { q = IDENT, t = { x = faceX, y = 0, z = R.axisZ } }, jointLocal(wm, J.shell)) end
    end
    if P.round ~= nil then
        -- top round in the magazine, taken along by the bolt on its way forward
        show(P.round, st.rounds == true)
        local x, z = R.magTop.x, R.magTop.z
        if st.live and faceX > x then
            z = z + (R.axisZ - z) * math.min(1, (faceX - x) / 3)
            x = faceX
        end
        place(P.round, { q = IDENT, t = { x = x, y = R.magTop.y, z = z } }, jointLocal(wm, J.round))
    end
end

local function gameBoltShut()
    local ok, shut = pcall(function()
        local g, b = jointLocal(cur.wm, cur.R.joints.guide), jointLocal(cur.wm, cur.R.joints.bolt)
        return math.abs(g.t.x - cur.R.shutX) < 0.03 and math.abs(b.q.x) < 0.01
    end)
    return ok and shut
end

-- ---------------------------------------------------------------------------------------
-- Left hand on the knob: locked to the handle as it was when it took hold, turning and sliding with the bolt and nothing
-- else (2026-12-23: with the controller's own rotation it kept turning on the knob). It hangs on a scene component
-- on the receiver, so that the knob can be kept between the fingers while they close.
-- ---------------------------------------------------------------------------------------
local function gripComponent()
    if grip ~= nil then
        local ok, alive = pcall(function() return UEVR_UObjectHook.exists(grip) end)
        if ok and alive then return grip end
        grip = nil
    end
    pcall(function()
        grip = uevr.api:add_component_by_class(uevr.api:get_local_pawn(0), uevrUtils.get_class("Class /Script/Engine.SceneComponent"))
    end)
    return grip
end

local function rollX(deg)
    local a = math.rad(deg) / 2
    return { w = math.cos(a), x = math.sin(a), y = 0, z = 0 }
end

-- the middle of the closed fingers, in the frame the hand is attached by (a matter of the finger pose only)
local function gripPoint(hands, anchor)
    local sum, n = { x = 0, y = 0, z = 0 }, 0
    local mesh = hands.getHandComponent(Handed.Left)
    for _, bone in ipairs(GRIP_BONES) do
        if mesh ~= nil and mesh:DoesSocketExist(fname(bone)) then
            local l = mesh:GetSocketLocation(fname(bone))
            sum.x, sum.y, sum.z, n = sum.x + l.X, sum.y + l.Y, sum.z + l.Z, n + 1
        end
    end
    if n == 0 then return { x = 0, y = 0, z = 0 } end
    local A = worldOf(anchor)
    return quat.rotate(quat.inv(A.q), sum.x / n - A.t.x, sum.y / n - A.t.y, sum.z / n - A.t.z)
end

-- gloves: anything else that takes the hand off the knob shows up in log.txt (once per grab)
local function checkHand()
    local h = st.grab.hand
    if h == nil or h.checked or os.clock() < h.closeUntil then return end
    pcall(function()
        local hands = require("libs/hands")
        if hands.isIKMode() then h.checked = true return end
        local parent = hands.getHandComponent(Handed.Left).AttachParent
        if addrOf(parent) ~= addrOf(grip) then
            h.checked = true
            log("the hand was taken off the knob, now on %s", parent ~= nil and parent:get_full_name() or "nothing")
        end
    end)
end

-- the hand's component for the bolt as it stands now
local function placeHand()
    local h = st.grab ~= nil and st.grab.hand or nil
    if h == nil or grip == nil then return end
    if os.clock() < h.closeUntil then
        pcall(function()
            local hands = require("libs/hands")
            local anchor = hands.getHandAttachParent(Handed.Left)
            if anchor == nil then return end
            local p = gripPoint(hands, anchor)
            local r = quat.rotate(h.q, p.x, p.y, p.z)
            -- eased: the pose is taken in one step
            h.shift.x = h.shift.x + (-(r.x + h.t.x) - h.shift.x) * 0.2
            h.shift.y = h.shift.y + (-(r.y + h.t.y) - h.shift.y) * 0.2
            h.shift.z = h.shift.z + (-(r.z + h.t.z) - h.shift.z) * 0.2
        end)
    end
    local q = quat.mul(rollX(st.th), h.onHandle)
    local k = M.knobAt(cur.R, st.s, st.th)
    local d = quat.rotate(q, h.shift.x, h.shift.y, h.shift.z)
    setRelative(grip, { q = q, t = { x = k.x + d.x, y = k.y + d.y, z = k.z + d.z } })
end

-- st.grab.hand: q, t = the hand on its component; onHandle = the component's rotation on the handle; shift = finger closing
local function attachHand(receiver)
    local ok, err = pcall(function()
        local hands = require("libs/hands")
        local comp = gripComponent()
        if comp == nil then return end
        local h = st.grab.hand
        if h == nil then
            local anchor = hands.getHandAttachParent(Handed.Left)
            if anchor == nil then return end
            local A = compose(worldOf(anchor), inverse(receiver)) -- the hand as it is drawn now
            local p = gripPoint(hands, anchor)
            h = { q = IDENT, t = { x = -p.x, y = -p.y, z = -p.z }, onHandle = quat.mul(rollX(-st.th), A.q),
                shift = { x = 0, y = 0, z = 0 }, closeUntil = os.clock() + FINGERS_CLOSE_S }
            st.grab.hand = h
        end
        comp:K2_AttachToComponent(cur.wm, fname("jnt_offset"), 2, 2, 2, false)
        placeHand()
        hands.attachHandToMeshBlended(Handed.Left, comp, "None", { 0, 0, 0 }, { h.t.x, h.t.y, h.t.z }, GRAB_BLEND_S)
        handOn = true
    end)
    if not ok then log("hand not on the bolt: %s", tostring(err)) end
end

local function detachHand(now)
    if not handOn then return end
    handOn = false
    pcall(function()
        local hands = require("libs/hands")
        if now then hands.attachHandToController(Handed.Left)
        else hands.attachHandToControllerBlended(Handed.Left, Config.supportHandBlendTime) end
    end)
end

-- ---------------------------------------------------------------------------------------
-- What happens along the way
-- ---------------------------------------------------------------------------------------
local function shutNow()
    st.s, st.th, st.region = 0, 0, "turn"
    st.armed = { lift = true }
    st.lifted, st.live = false, false
    play("lock")
    haptic(Handed.Left, 0.05, 1.0)
    haptic(Handed.Right, 0.03, 0.5)
    if st.needCycle and st.sawBack then st.needCycle = false end
    local phase = M.host.phase()
    if phase ~= nil then
        st.closing = true
        M.host.close()
    elseif os.clock() - (st.askedAt or -10) < 1.0 then
        st.closeUntil = os.clock() + 1.0 -- the reload asked for may only be starting now
    end
    log("bolt shut%s%s", phase and (", reload ended (" .. phase .. ")") or "", st.needCycle and ", not cycled yet" or "")
    st.sawBack, st.asked, st.releasedAt = false, false, nil
end

local function moved(R, wasS, wasTh)
    local s, th = st.s, st.th
    local now = os.clock()
    if now > st.lastAt then
        local v = (s - st.lastS) / math.max(now - st.lastAt, 0.001)
        st.speed = st.speed * 0.5 + v * 0.5
        st.lastS, st.lastAt = s, now
    end
    if th > 25 and st.armed.lift then st.armed.lift = nil play("lift") end
    if th > 45 then st.lifted = true end
    if th >= OPEN_DEG and wasTh < OPEN_DEG then haptic(Handed.Left, 0.03, 0.6) end
    if s <= R.cam + 0.3 then st.armed.pull = true end
    if s > 1.5 and st.armed.pull then st.armed.pull = nil play("pull") end
    if s > R.stroke * 0.7 then st.armed.push = true end
    if s < R.stroke * 0.5 and st.armed.push then st.armed.push = nil play("push") end
    if math.abs(s - st.frictionAt) >= FRICTION_CM then
        st.frictionAt = s
        haptic(Handed.Left, 0.01, 0.12)
    end
    if st.caseIn and s >= R.stroke * 0.85 then
        st.caseIn = false
        local k = clamp(st.speed / 80, 0.35, 1.4)
        local e = R.eject
        pump.throwShell(cur.wm, cur.parts.shell and cur.parts.shell.comp.StaticMesh or nil,
            { loc = e.loc, rot = e.rot, vel = { e.vel[1] * k, e.vel[2] * k, e.vel[3] * k }, yawRate = e.yawRate * k })
    end
    if s >= R.stroke - 0.3 then
        if wasS < R.stroke - 0.3 then haptic(Handed.Left, 0.04, 0.8) end
        st.sawBack = true
    end
    if s <= R.cam + 0.05 and wasS > R.cam + 0.05 then haptic(Handed.Left, 0.04, 0.7) end
    if th <= 0 and st.lifted then shutNow() end
end

local function release()
    st.grab = nil
    st.releasedAt = os.clock()
    detachHand(false)
    haptic(Handed.Left, 0.01, 0.2)
    if st.region == "turn" and st.th > 0 and st.th <= DROP_DEG then
        if st.lifted then shutNow() else st.s, st.th = 0, 0 st.armed = { lift = true } end
    end
end

-- everything back to the game's own bolt
local function stopDriving()
    st.driving = false
    restoreParts()
end

local function shotOver()
    if shot ~= nil and shot.phase == "skip" and cur ~= nil then
        pcall(function() cur.wm.AnimScriptInstance:Montage_SetPlayRate(shot.m, shot.rate) end)
    end
    shot = nil
end

-- touch = false: the parts may already belong to another weapon / an old level
local function drop(touch)
    if touch then shotOver() end
    shot, lastMontage, lastPos = nil, nil, 0
    st.grab = nil
    detachHand(true)
    if touch and st.driving then restoreParts() end
    cur, near, wasNear = nil, false, false
    grabWanted, releaseWanted = false, false
    scanAt = 0
    st = newState()
end

-- ---------------------------------------------------------------------------------------
-- The game's shot: found by its montage on the rifle
-- ---------------------------------------------------------------------------------------
local function watchShots(now)
    local ai = cur.wm.AnimScriptInstance
    local m = ai ~= nil and ai:GetCurrentActiveMontage() or nil
    local addr = addrOf(m)
    if addr ~= lastMontage then
        lastMontageShoot = m ~= nil and string.find(string.lower(m:get_fname():to_string()), "shoot", 1, true) ~= nil
    end
    if m == nil or not lastMontageShoot then
        lastMontage, lastPos, shot = addr, 0, nil
        return
    end
    local pos = ai:Montage_GetPosition(m)
    -- (from its start: another shot montage may still run out below the one that just ended)
    if (addr ~= lastMontage or pos < lastPos - 0.2) and pos < cur.R.skipFrom and M.host.phase() == nil then
        shot = { m = m, addr = addr, phase = "recoil" }
        st.needCycle, st.caseIn, st.sawBack, st.driving = true, true, false, true
        st.live, st.asked, st.releasedAt = false, false, nil
        M.host.shot(addr)
        log("shot, the bolt waits for the hand (%s loaded)", tostring(M.host.ammo()))
    end
    lastMontage, lastPos = addr, pos
    if shot == nil then return end
    shot.m = m
    local R = cur.R
    if shot.phase == "recoil" and pos >= R.skipFrom then
        shot.from, shot.to = pos, pos >= R.lastFrom and R.lastTo or R.skipTo
        shot.at, shot.phase = now, "rest"
        if pos < shot.to then
            shot.phase, shot.rate = "skip", ai:Montage_GetPlayRate(m)
            ai:Montage_SetPlayRate(m, 0.0)
        end
    elseif shot.phase == "skip" then
        local k = math.min(1, (now - shot.at) / SKIP_S)
        lastPos = shot.from + (shot.to - shot.from) * k
        ai:Montage_SetPosition(m, lastPos)
        if k >= 1 then
            ai:Montage_SetPlayRate(m, shot.rate)
            shot.phase = "rest"
        end
    end
end

-- ---------------------------------------------------------------------------------------
-- Per engine tick. name = the held weapon's name, wm = its mesh (nil: no such rifle in hand)
-- ---------------------------------------------------------------------------------------
local function tick(wm, name)
    local now = os.clock()
    local R = nil
    if wm ~= nil and name ~= nil and M.enabled() then
        for key, rig in pairs(RIGS) do
            if string.sub(string.lower(name), 1, #key) == key then R = rig end
        end
    end
    if R == nil then
        if cur ~= nil then drop(touchable()) end
        return
    end
    local addr = addrOf(wm)
    if cur ~= nil and (cur.addr ~= addr or cur.name ~= name or not partsAlive(wm)) then drop(false) end
    if cur == nil then
        if now < scanAt then return end
        scanAt = now + 1.0
        local parts = scan(wm, R)
        if parts == nil then return end
        cur = { wm = wm, addr = addr, name = name, R = R, parts = parts }
        pump.hookNotifies()
        log("%s: bolt found", name)
    end
    cur.wm = wm

    if Config.manualBoltCycle ~= false then
        watchShots(now)
    elseif st.needCycle then
        st.needCycle, st.caseIn = false, false
    end

    local host = M.host
    local phase = host.phase()
    if phase == nil then st.closing = false end
    if st.closeUntil ~= nil then
        if now > st.closeUntil then
            st.closeUntil = nil
        elseif phase ~= nil then
            st.closeUntil, st.closing = nil, true
            host.close()
        end
    end
    -- a reload that was not opened by hand: the game opens the bolt in view, then it is the player's
    if phase ~= nil and not st.closing and not st.asked and st.grab == nil and st.s < R.stroke * 0.5 then
        if phase == "opening" then
            st.needCycle, st.caseIn = false, false
            if st.driving then stopDriving() end
        elseif phase == "parked" or phase == "feed" then
            st.s, st.th, st.region = R.stroke, OPEN_DEG, "slide"
            st.armed, st.lifted, st.sawBack = { push = true }, true, true
            st.needCycle, st.caseIn, st.driving, st.asked = false, false, true, true
            log("the reload opened the bolt")
        end
    end
    if phase ~= nil and st.driving and not isShut() then st.asked = true end

    local ammo = host.ammo() or 0
    if st.driving then
        if cur.parts.round ~= nil and host.takeRound(cur.parts.round.addr) then cur.parts.round.shown = nil end
        st.rounds = ammo > 0
        if st.s > R.stroke * 0.9 then st.live = ammo > 0 and not st.caseIn end
        if st.live and ammo == 0 then st.live = false end
    end

    if st.grab == nil and st.driving then
        if isShut() then
            if not st.needCycle and phase == nil and shot == nil and gameBoltShut() then stopDriving() end
        elseif phase == nil and not st.asked and st.s > R.stroke * 0.6 and st.releasedAt ~= nil
               and now - st.releasedAt > RELEASE_S and host.idle() then
            st.asked, st.askedAt = true, now
            log("bolt left open - reload")
            host.startReload()
        end
    end
end

function M.tick(wm, name)
    local ok, err = pcall(tick, wm, name)
    if not ok then
        log("tick: %s", tostring(err))
        local okT, touch = pcall(touchable)
        pcall(drop, okT and touch)
    end
end

-- ---------------------------------------------------------------------------------------
-- Per frame, post-stereo view 0: the controller and the rifle hold this frame's poses
-- ---------------------------------------------------------------------------------------
local function frame()
    local R = cur.R
    local loc, rot = controllers.getControllerLocation(Handed.Left), controllers.getControllerRotation(Handed.Left)
    if loc ~= nil and rot ~= nil then
        local receiver = worldOf(cur.wm, "jnt_offset")
        local c = compose(fromLocRot(loc, rot), inverse(receiver)) -- the controller in the receiver's frame
        local knob = M.knobAt(R, st.s, st.th)

        if st.grab == nil then
            local dx = math.max(0, math.abs(c.t.x - knob.x) - KNOB_SLACK_CM)
            local dy, dz = c.t.y - knob.y, c.t.z - knob.z
            near = math.sqrt(dx * dx + dy * dy + dz * dz) <= (Config.rackGrabRadius or 12.0) and M.host.idle()
            if near and not wasNear and isBlocked() then haptic(Handed.Left, 0.01, 0.2) end
            wasNear = near
            if grabWanted and near then
                if not st.driving then -- the game's own shut bolt, taken over as it is
                    st.driving, st.live = true, (M.host.ammo() or 0) > 0
                end
                st.grab = { off = { x = knob.x - c.t.x, y = knob.y - c.t.y, z = knob.z - c.t.z }, q = c.q }
                st.lastS, st.lastAt, st.speed, st.releasedAt = st.s, os.clock(), 0, nil
                attachHand(receiver)
                haptic(Handed.Left, 0.02, 0.4)
            end
            grabWanted = false
        else
            -- the hand's way since the grab, and of its turning only the roll about the bolt (the wrist lifting the handle)
            local turn = quat.mul(c.q, quat.inv(st.grab.q))
            local roll = math.deg(2 * math.atan(turn.x, turn.w))
            local o = quat.rotate(rollX(roll), st.grab.off.x, st.grab.off.y, st.grab.off.z)
            local wasS, wasTh = st.s, st.th
            st.s, st.th, st.region = M.solve(R, st.region, st.s, st.th, { x = c.t.x + o.x, y = c.t.y + o.y, z = c.t.z + o.z })
            moved(R, wasS, wasTh)
            if handOn then
                placeHand()
                checkHand()
            end
        end
    end
    if releaseWanted then
        releaseWanted = false
        if st.grab ~= nil then release() end
    end
    if st.driving then applyParts() end
end

uevrUtils.registerPostCalculateStereoViewCallback(function(device, view_index)
    if view_index ~= 0 or not M.wanted() then return end
    local ok, err = pcall(frame)
    if not ok then
        log("frame: %s", tostring(err))
        local okT, touch = pcall(touchable)
        pcall(drop, okT and touch)
    end
end)

-- ---------------------------------------------------------------------------------------
-- Input, before the manual reload reads it: the grip on the knob and a trigger on an open / uncycled bolt are ours
-- ---------------------------------------------------------------------------------------
function M.on_xinput_pre(xstate)
    local pad = xstate.Gamepad
    local down = (pad.wButtons & LEFT_GRIP) ~= 0
    local pressed = down and not gripWas
    gripWas = down
    if not M.wanted() then
        gripMine, latch = false, false
        return
    end
    if pressed and near and st.grab == nil and M.host.idle() then
        grabWanted, releaseWanted, gripMine = true, false, true
    elseif not down then
        if st.grab ~= nil or grabWanted then releaseWanted, grabWanted = st.grab ~= nil, false end
        gripMine = false
    end
    if gripMine then pad.wButtons = pad.wButtons & ~LEFT_GRIP end

    local pull = (pad.bRightTrigger or 0) > TRIGGER_RAW
    if isBlocked() then
        latch = pull -- a pull held through the closing does not fire: let go first
        if pull and not dryTold and shot == nil then haptic(Handed.Right, 0.02, 0.3) end
        dryTold = pull
        pad.bRightTrigger = 0
    elseif latch then
        if pull then pad.bRightTrigger = 0 else latch = false end
    end
end

-- ---------------------------------------------------------------------------------------
-- Weapon change / level change / script reset
-- ---------------------------------------------------------------------------------------
function M.onEquip()
    if cur ~= nil then drop(touchable()) end
end

function M.onLevelChange()
    -- old-world objects: forget, never touch
    cur, shot, grip, handOn = nil, nil, nil, false
    lastMontage, lastPos, scanAt = nil, 0, 0
    near, wasNear, grabWanted, releaseWanted, latch = false, false, false, false, false
    soundMiss = {}
    st = newState()
end

function M.statusText()
    if not M.enabled() then return "off" end
    if cur == nil then return "no bolt-action rifle in hand" end
    return string.format("%s: %s, %.1f cm back, handle %.0f deg%s", cur.name, isShut() and "shut" or "open", st.s, st.th,
        st.needCycle and " - WORK THE BOLT" or "")
end

uevr.params.sdk.callbacks.on_script_reset(function()
    pcall(function()
        drop(touchable())
        if grip ~= nil then uevrUtils.detachAndDestroyComponent(grip, false, false) end
    end)
end)

return M
