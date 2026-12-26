-- fire_switch.lua
-- The gun's own fire mode switch worked by the left hand (2026-12-26): left grip at the lever takes it between the
-- fingers, moving the hand turns it, it clicks from mode to mode and the game's fire mode follows.
--
-- Game facts (measured live with the Viper and from the change_level animations of all guns, 2026-12-26):
--   * the lever is a static mesh on a bone under jnt_offset, turning about Y only: one angle per fire mode (RIGS).
--     The idle pose holds the angle of the current mode.
--   * pawn:OnChangeFireType() goes one step on (single -> burst -> auto -> single). It plays "change_level" montages on
--     the arms and on the gun; the mode changes on a notify of the GUN's montage (~0.4 s in). The arms' one can be
--     stopped at once; with the gun's bones frozen the mode never changes.
--   * GetCurrentWeaponNextFireType() = the mode the next step leads to (only with a firearm in the hands: vr_wheel.lua);
--     the current one is the one before it (M.before). AnimScriptInstance.WeaponData.FirearmData.FireTypes on the arms is
--     only set by a change: after another gun was taken in hand it still has the last one's mode, and the game puts the
--     lever where that says. It is then drawn here, as it really is (cur.odd). On its own the angle does not tell either: the GP3A plays "SingleToAuto" when it goes to single, its lever stands the wrong way round (learnAngles).
--   * with newer guns (Arev) the gun's montage starts a moment after the arms' and not without it.
-- So a click plays the sound at once, stops the arms' montage and runs the gun's at 15x (< 0.1 s) with the right hand
-- pinned to the gun's body meanwhile (fit_parts.lua) and the body held still (still_gun.lua). A lever turned back needs more than one step.
--
-- API (Entry.lua): tick(busy) per engine tick, on_xinput(state, user_index), statusText(), onLevelChange().

local uevrUtils = require("libs/uevr_utils")
local controllers = require("libs/controllers")
local hands = require("libs/hands")
local quat = require("libs/core/quat_math")
local learn = require("stalker2.reload_learn")
local gameState = require("stalker2.gamestate")
local pump = require("stalker2.manual_pump") -- Wwise notify hook
local fitParts = require("stalker2.fit_parts") -- right hand pin, sounds
local stillGun = require("stalker2.still_gun") -- the gun's body meanwhile
local motionControllers = require("gestures.motioncontrollergestures")
local Config = require("Config.CONFIG") -- dot-form: see ptm_manual_reload.lua

local M = {}

local compose, inverse, relative = learn.compose, learn.inverse, learn.relative
local IDENT = { w = 1, x = 0, y = 0, z = 0 }

local SINGLE, BURST, AUTO = 1, 2, 3 -- EFireType
local SND = "/Game/_STALKER2/Audio/WwiseAudio/Events/Weapons/Change_Level/"
local AR, SMG = SND .. "SFX_AR_ChangeLevel", SND .. "SFX_SMG_ChangeLevel"

-- By the gun's skeletal mesh, lowercase. modes: degrees about Y; tip = where the lever is held, from its bone (x, z with
-- the bone at 0 degrees, y = from .. to; measured on the meshes, 0.5 cm in from its end; a side without an end has 0). own: the game does not move the lever, it is turned here.
local RIGS = {
    sk_vip       = { bones = { "jnt_level_selector" }, sound = SMG, modes = { [SINGLE] = 0, [BURST] = -34, [AUTO] = -74 }, tip = { -1.9, -2.5, 2.5, 1.5 } },
    sk_integ     = { bones = { "jnt_selector_level" }, sound = SMG, modes = { [SINGLE] = 0, [BURST] = -45, [AUTO] = -90 }, tip = { -1.7, -2.6, 2.6, -0.4 } },
    sk_bucket0   = { bones = { "jnt_selector" }, sound = SMG, modes = { [SINGLE] = 16.7, [AUTO] = 57.4 }, tip = { 1.65, -2.4, 0, 1.75 } },
    sk_zubr0     = { bones = { "jnt_selector_plate" }, sound = SMG, modes = { [SINGLE] = 23.0, [AUTO] = 12.6 }, tip = { 8.7, 1.6, 2.4, 1.45 } },
    sk_aku       = { bones = { "jnt_selector" }, sound = SMG, modes = { [SINGLE] = 19.0, [AUTO] = 12.5 }, tip = { 9.6, 1.7, 2.3, 1.65 } },
    sk_fora230   = { bones = { "jnt_safety" }, sound = SMG, modes = { [SINGLE] = -51.7, [AUTO] = -22.0 }, tip = { -1.5, -2.6, 2.6, 0.55 } },
    sk_gp3a      = { bones = { "jnt_safety" }, sound = AR, modes = { [SINGLE] = 0, [AUTO] = -45 }, tip = { -2.45, -2.4, 0, 0.1 } },
    sk_d1200     = { bones = { "jnt_safety" }, sound = AR, modes = { [SINGLE] = 0, [AUTO] = 15.8 }, tip = { 10.25, 1.7, 2.4, 1.85 } },
    sk_fora0     = { bones = { "jnt_selector_level" }, sound = AR, modes = { [SINGLE] = 0, [AUTO] = -90 }, tip = { -1.3, -2.0, 2.0, 0 } },
    sk_arev      = { bones = { "jnt_safety" }, sound = AR, modes = { [SINGLE] = -45, [AUTO] = -90 }, tip = { -1.6, -2.0, 2.0, -0.05 } },
    sk_kharod000 = { bones = { "jnt_selector_level", "jnt_safety" }, sound = AR, modes = { [SINGLE] = -45, [AUTO] = -90 }, tip = { -1.45, -1.9, 1.9, 0 } },
    sk_ak74      = { bones = { "jnt_selector_plate" }, sound = AR, modes = { [SINGLE] = 7.4, [AUTO] = 0 }, tip = { 9.7, 1.8, 2.5, -0.65 } },
    sk_m160      = { bones = { "jnt_selector_level" }, sound = AR, modes = { [SINGLE] = -90, [AUTO] = -180 }, tip = { -1.35, -1.9, 2.0, 0 } },
    sk_dnipro    = { bones = { "jnt_selector_level" }, sound = AR, modes = { [SINGLE] = 39.6, [AUTO] = 0 }, tip = { 2.5, -2.6, 2.7, -0.05 } },
    sk_grim0     = { bones = { "jnt_selector_level" }, sound = AR, modes = { [SINGLE] = 23.9, [AUTO] = 14.6 }, tip = { 9.65, -0.4, 0.4, 1.25 } },
    sk_gp37      = { bones = { "jnt_selector_plate" }, sound = AR, modes = { [SINGLE] = 0, [BURST] = -40, [AUTO] = -90 }, tip = { -2.05, -2.6, 2.6, -0.4 } },
    sk_lav       = { bones = { "jnt_selector_plate" }, sound = AR, modes = { [SINGLE] = 16.8, [AUTO] = 7.8 }, tip = { 5.8, 1.5, 2.1, 1.4 }, own = true },
    sk_gvi       = { bones = { "jnt_selector_plate" }, sound = AR, modes = { [SINGLE] = 16.8, [AUTO] = 7.8 }, tip = { 5.8, 1.5, 2.1, 1.4 }, own = true },
}

local MODE_NAMES = { [SINGLE] = "single", [BURST] = "burst", [AUTO] = "auto" }
local LEFT_GRIP = 0x0100          -- XINPUT_GAMEPAD_LEFT_SHOULDER
local FAR_CM = 35.0               -- controller farther than this from the lever: nothing to look at
local MIN_ARM_CM = 3.5            -- a shorter lever is followed as if it were this long (a hand is not that fine)
local MIN_STEP_CM = 1.5           -- ... and at least this much way from mode to mode
local CLICK_AT = 0.6              -- this share of the way: it jumps to the next mode
local STIFF = 0.55                -- how far it gives before that
local END_PLAY_DEG = 2.0
local EASE = 30.0                 -- 1/s, the lever's own movement
local RATE = 15.0
local START_WAIT_S = 0.80         -- the game has begun the change by then, or it does not want to
local CHANGE_MAX_S = 1.5
local PIN_S = 0.30                -- the right hand stays on the gun's body this long after a change was asked for
local LEAVE_CM = 14.0             -- hand this far from where it took the lever: let go
local GRAB_BLEND_S = 0.12
local FINGERS_CLOSE_S = 0.12
local READY_S = 0.15
local REACH_LEAVE_CM = 1.5        -- in reach ends this much farther out than it starts
local HAND_SLACK_DEG = 25         -- the pinch may stand this far off the lever's faces (else the hand is turned)
local HAND_REACH_DEG = 40         -- ... and its fingers point this far off the line onto the gun's side
local HAND_EASE = 18.0            -- 1/s
local HAND_BACK_S = 0.15
local EARLY_S = 0.5               -- a grip closed this long before the hand gets to the lever still takes it
local FREE_S = 0.5                -- the hand is back at the controller this long after something else had it
local MISS_CM = 15.0              -- squeezes this near that did not take it are logged
local READ_EVERY_S = 0.25
local SCAN_EVERY_S = 1.0

-- A lever's flat end between the pads of thumb and index finger, the others folded away. Fitted offline with the finger
-- bones of the left hand mesh (as round_grip.lua): pads 1.9 cm apart (0.4 plate + the pads) and turned to each other
-- (a pad is on the side its joints bend to, about Z of their bones).
local function pose(thumb1, index1, index2)
    return {
        jnt_l_hand_thumb_01 = thumb1, jnt_l_hand_thumb_02 = {3, 0, 4}, jnt_l_hand_thumb_03 = {1, -5, 0},
        jnt_l_hand_index_01 = {0.38, index1, 3}, jnt_l_hand_index_02 = {0, index2, 0}, jnt_l_hand_index_03 = {0, 2.44, 0},
        jnt_l_hand_middle_01 = {2.6, 80, 3}, jnt_l_hand_middle_02 = {0, 76, 0}, jnt_l_hand_middle_03 = {0, 52, 0},
        jnt_l_hand_ring_01 = {3.42, 85.68, 4.41}, jnt_l_hand_ring_02 = {1.03, 76.4, -1.32}, jnt_l_hand_ring_03 = {1.14, 62.88, -1.34},
        jnt_l_hand_pinky_01 = {4.27, 89.09, 1.02}, jnt_l_hand_pinky_02 = {1.14, 64.45, -1.34}, jnt_l_hand_pinky_03 = {1.15, 69.9, -1.34},
    }
end
local PINCH = pose({-5.27, 31.77, -111.31}, 66.7, 36.17)
local READY = pose({-15, 24, -105}, 55, 28) -- in reach: the same, 4 cm open
-- of PINCH, on bone jnt_l_hand: between the pads (cm), thumb -> index, where the fingers point
local PADS = { x = -10.514, y = -5.403, z = 3.093 }
local ACROSS = { x = -0.782, y = 0.211, z = -0.586 }
local FORWARD = { x = -0.370, y = -0.915, z = 0.164 }

-- cur = the held gun: { wm, addr, rig, R, comps = { {comp, addr, bone, base} }, list = { {mode, a} } (by angle), mode }
local cur = nil
local at, shown = nil, nil   -- the lever's detent (index in cur.list) and drawn angle while it is ours
local grab = nil             -- { y, side, tip, off, H, ctrlQ, hand = { q, onCtrl, across, forward, sign } }
local drive = nil            -- a change under way: { since, from, step, m, montageSeen }
local want = nil             -- the mode the player has set
local steps = 0
local carrier, handOn = nil, false
local near, busy = false, true
local gripWas, gripMine, grabWanted, releaseWanted = false, false, false, false
local fingersLocked, gripLocked, ready = false, false, false
local readAt, scanAt, lastFrameAt = 0, 0, 0
local lastText = "-"
local pressAt, pressSeen = -100, true -- the left grip's last press; looked at by frame()
local releaseWhy = nil       -- (for the log)
local freeAt = 0             -- since when nothing else has the left hand
local onCtrl = nil           -- the pads in the controller's frame: { ik, x, y, z }

local function log(fmt, ...)
    local msg = string.format(fmt, ...)
    pcall(function() uevr.params.functions.log_info("[FireSwitch] " .. msg) end)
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

local function alive(o)
    if o == nil then return false end
    local ok, r = pcall(function() return UEVR_UObjectHook.exists(o) end)
    return ok and r == true
end

local function haptic(hand, duration, amplitude)
    pcall(function() uevrUtils.triggerHapticVibration(hand, 0, duration, 1000, amplitude) end)
end

local function clamp(v, a, b) return v < a and a or (v > b and b or v) end

local function enumValue(v)
    if type(v) == "number" then return v end
    local ok, n = pcall(function() return v.value end)
    return ok and n or nil
end

function M.enabled() return Config.fireSwitchByHand ~= false and Config.dominantHand == 1 end
function M.ownsHand() return grab ~= nil or grabWanted end
function M.handOnGun() return handOn end

-- ---------------------------------------------------------------------------------------
-- Pure part (also run by the offline test)
-- ---------------------------------------------------------------------------------------
local function rotY(deg)
    local a = math.rad(deg) / 2
    return { w = math.cos(a), x = 0, y = math.sin(a), z = 0 }
end
M.rotY = rotY

local function degY(q)
    local a = math.deg(2 * math.atan(q.y, q.w))
    return (a + 180) % 360 - 180
end

-- b nearest to a, the full turns aside (the M16's auto is 180 = -180)
local function nearTo(b, a) return a + (b - a + 180) % 360 - 180 end
M.nearTo = nearTo

function M.sorted(modes)
    local list = {}
    for mode, a in pairs(modes) do table.insert(list, { mode = mode, a = a }) end
    table.sort(list, function(x, y) return x.a < y.a end)
    return list
end

function M.indexOf(list, mode)
    for i, e in ipairs(list) do if e.mode == mode then return i end end
    return nil
end

-- the mode the gun is in when its next one is this (single -> burst -> auto -> single, those it has)
function M.before(list, nx)
    if M.indexOf(list, nx) == nil then return nil end
    local below, top = nil, nil
    for _, e in ipairs(list) do
        if e.mode < nx and (below == nil or e.mode > below) then below = e.mode end
        if top == nil or e.mode > top then top = e.mode end
    end
    return below or top
end

-- the mode whose angle the lever has
function M.modeAt(list, a)
    local best, dist = nil, nil
    for _, e in ipairs(list) do
        local d = math.abs(nearTo(a, e.a) - e.a)
        if dist == nil or d < dist then best, dist = e.mode, d end
    end
    return best, dist
end

-- the lever's detents: h = where the hand wants it -> detent, angle to draw
function M.detent(list, i, h)
    while true do
        local d = h - list[i].a
        local n = list[i + (d > 0 and 1 or -1)]
        if n == nil then return i, list[i].a + clamp(d * STIFF, -END_PLAY_DEG, END_PLAY_DEG) end
        if math.abs(d) < CLICK_AT * math.abs(n.a - list[i].a) then return i, list[i].a + d * STIFF end
        i = i + (d > 0 and 1 or -1)
    end
end

-- the hand's hold on the lever: tip = { x, y from, y to, z }, a = the lever's angle
function M.hold(R, list, a)
    local r = quat.rotate(rotY(a), R.tip[1], 0, R.tip[4])
    local n = math.sqrt(r.x * r.x + r.z * r.z)
    local arm = math.max(n, MIN_ARM_CM)
    local step = nil
    for i = 2, #list do
        local s = math.rad(list[i].a - list[i - 1].a) * arm
        step = step == nil and s or math.min(step, s)
    end
    return { x = r.x / n * arm, z = r.z / n * arm, a = a, gain = math.min(1, (step or MIN_STEP_CM) / MIN_STEP_CM) }
end

-- The lever's end and the pinch: across the lever's flat faces, from outside. h = { across, forward (hand frame), sign },
-- n = the lever's face, side = the gun's side (-1 left, 1 right, nil: any way)
local function dot(a, b) return a.x * b.x + a.y * b.y + a.z * b.z end

-- a (unit) turned towards b until it is within max degrees of it
local function within(a, b, max)
    local x = { x = a.y * b.z - a.z * b.y, y = a.z * b.x - a.x * b.z, z = a.x * b.y - a.y * b.x }
    local s, c = math.sqrt(dot(x, x)), dot(a, b)
    local over = math.deg(math.atan(s, c)) - max
    if over <= 0 or s < 1e-4 then return IDENT end
    local k = math.sin(math.rad(over) / 2) / s
    return { w = math.cos(math.rad(over) / 2), x = x.x * k, y = x.y * k, z = x.z * k }
end

function M.settle(q, h, n, side)
    for _ = 1, 4 do
        if side ~= nil then
            q = quat.mul(within(quat.rotate(q, h.forward.x, h.forward.y, h.forward.z), { x = 0, y = -side, z = 0 }, HAND_REACH_DEG), q)
        end
        local a = quat.rotate(q, h.across.x, h.across.y, h.across.z)
        q = quat.mul(within({ x = a.x * h.sign, y = a.y * h.sign, z = a.z * h.sign }, n, HAND_SLACK_DEG), q)
    end
    return q
end

function M.faceOf(R, a)
    local r = quat.rotate(rotY(a), R.tip[1], 0, R.tip[4])
    local n = math.sqrt(r.x * r.x + r.z * r.z)
    return { x = -r.z / n, y = 0, z = r.x / n }
end

function M.toward(a, b, k)
    local s = (a.w * b.w + a.x * b.x + a.y * b.y + a.z * b.z) < 0 and -1 or 1
    local q = { w = a.w + (s * b.w - a.w) * k, x = a.x + (s * b.x - a.x) * k, y = a.y + (s * b.y - a.y) * k, z = a.z + (s * b.z - a.z) * k }
    local n = math.sqrt(q.w * q.w + q.x * q.x + q.y * q.y + q.z * q.z)
    return { w = q.w / n, x = q.x / n, y = q.y / n, z = q.z / n }
end

-- the lever's outer ends: y, side the fingers come from (a lever on one side only is reached around the gun: any way)
function M.endsOf(R)
    if R.tip[2] < -1 and R.tip[3] > 1 then return { { R.tip[2], -1 }, { R.tip[3], 1 } } end
    if R.tip[2] < -1 then return { { R.tip[2], -1 } } end
    return { { R.tip[3], nil } }
end

-- moved = the hand's way since then (receiver frame) -> the angle it wants
function M.follow(H, moved)
    local x, z = H.x + moved.x, H.z + moved.z
    if x * x + z * z < 0.8 then return nil end -- on the lever's axis: no direction to read
    local d = math.deg(math.atan(z, x) - math.atan(H.z, H.x))
    d = (d + 180) % 360 - 180
    return H.a - d * H.gain -- (about +Y the way from Z to X is the positive one)
end

-- ---------------------------------------------------------------------------------------
-- Gun
-- ---------------------------------------------------------------------------------------
local function fromLocRot(l, r)
    return { q = quat.fromRotator(r.Pitch, r.Yaw, r.Roll), t = { x = l.X, y = l.Y, z = l.Z } }
end

local function worldOf(comp, socket)
    if socket ~= nil then return fromLocRot(comp:GetSocketLocation(fname(socket)), comp:GetSocketRotation(fname(socket))) end
    return fromLocRot(comp:K2_GetComponentLocation(), comp:K2_GetComponentRotation())
end

local function boneLocal(wm, bone)
    local tr = wm:GetSocketTransform(fname(bone), 3)
    local q, t = tr.Rotation, tr.Translation
    return { q = { w = q.W, x = q.X, y = q.Y, z = q.Z }, t = { x = t.X, y = t.Y, z = t.Z } }
end

local function setRelative(comp, T)
    local p, y, r = quat.toRotator(T.q)
    comp:K2_SetRelativeLocationAndRotation(uevrUtils.vector(T.t.x, T.t.y, T.t.z), uevrUtils.rotator(p, y, r),
        false, reusable_hit_result, false)
end

local function heldGun()
    local pawn = uevr.api:get_local_pawn(0)
    if pawn == nil then return nil, nil end
    local ok, wm = pcall(function() return pawn.ItemAppearanceComponent.WeaponMeshInHands end)
    return pawn, ok and wm or nil
end

local function nextMode(pawn)
    local equip = enumValue(pawn:GetMainHandEquipType())
    if equip ~= 1 and equip ~= 2 and equip ~= 3 then return nil end
    return enumValue(pawn:GetCurrentWeaponNextFireType())
end

local function gunMontage(wm)
    local ai = wm.AnimScriptInstance
    return ai ~= nil and ai:GetCurrentActiveMontage() or nil
end

local function scan(wm, R)
    local comps = {}
    for _, child in ipairs(wm.AttachChildren or {}) do
        pcall(function()
            if child.StaticMesh == nil then return end
            local socket = child.AttachSocketName:to_string()
            for _, bone in ipairs(R.bones) do
                if socket == bone and string.find(string.lower(child:get_full_name()), "weaponattachment", 1, true) then
                    table.insert(comps, { comp = child, addr = addrOf(child), bone = bone,
                        base = fromLocRot(child.RelativeLocation, child.RelativeRotation) })
                end
            end
        end)
    end
    return comps
end

local function partsAlive(wm)
    local live = {}
    local ok = pcall(function()
        for _, child in ipairs(wm.AttachChildren or {}) do live[child:get_address()] = true end
    end)
    if not ok then return false end
    for _, c in ipairs(cur.comps) do if not live[c.addr] then return false end end
    return true
end

local function touchable()
    if cur == nil then return false end
    local _, wm = heldGun()
    return wm ~= nil and addrOf(wm) == cur.addr and addrOf(wm.SkeletalMesh) == cur.rigAddr and partsAlive(wm)
end

local function restoreLever()
    for _, c in ipairs(cur.comps) do pcall(setRelative, c.comp, c.base) end
end

-- the lever at this angle, whatever its bone does
local function drawLever(a)
    for _, c in ipairs(cur.comps) do
        local turn = rotY(a - degY(boneLocal(cur.wm, c.bone).q))
        local t = quat.rotate(turn, c.base.t.x, c.base.t.y, c.base.t.z)
        setRelative(c.comp, { q = quat.mul(turn, c.base.q), t = t })
    end
end

-- What else has the left hand or the gun.
local function busyWith()
    if fitParts.isActive() then return "fitting a part" end
    if gameState.isTwoHanding == true then return "two-handing" end
    if gameState.isDetectorEquipped == true then return "detector" end
    if gameState.isReloading == true then return "reload" end
    return nil
end

-- what the game puts the lever by: another gun's mode until this one's was changed
local function armsMode(pawn)
    return enumValue(pawn.Mesh.AnimScriptInstance.WeaponData.FirearmData.FireTypes)
end

-- The lever's bone rests at the angle of another mode than the game puts it by, twice in a row: the two are swapped.
local function learnAngles(arms)
    if cur.R.own or grab ~= nil or M.indexOf(cur.list, arms) == nil then cur.oddAt = nil return end
    local there, off = M.modeAt(cur.list, degY(boneLocal(cur.wm, cur.R.bones[1]).q))
    if there == arms or off > 5 then cur.oddAt = nil return end
    local i, j = M.indexOf(cur.list, there), M.indexOf(cur.list, arms)
    if cur.oddAt == nil then cur.oddAt = os.clock() return end
    if os.clock() - cur.oddAt < 0.4 then return end
    cur.oddAt = nil
    cur.list[i].mode, cur.list[j].mode = arms, there
    cur.R.modes[arms], cur.R.modes[there] = cur.list[i].a, cur.list[j].a
    log("%s: its lever stands for %s at %.0f deg", cur.rig, MODE_NAMES[arms] or "?", cur.list[i].a)
end

-- the mode the gun is in; only while nothing plays on it
local function readMode(pawn)
    local nx = nextMode(pawn)
    if nx == nil then cur.mode, cur.fixed = nil, true return end
    cur.mode = M.before(cur.list, nx)
    cur.fixed = cur.mode == nil or (cur.failed or 0) >= 2 -- one mode only: it does not begin a change
    if not cur.told then
        cur.told = true
        log("%s: %s (next %s, the arms say %s, lever at %.1f deg)", cur.rig, MODE_NAMES[cur.mode] or "no mode", tostring(nx),
            tostring(armsMode(pawn)), degY(boneLocal(cur.wm, cur.R.bones[1]).q))
    end
    local arms = armsMode(pawn)
    if not cur.fixed then learnAngles(arms) end
    cur.odd = not cur.fixed and cur.oddAt == nil and arms ~= cur.mode and M.indexOf(cur.list, arms) ~= nil
end

-- ---------------------------------------------------------------------------------------
-- Left hand on the lever (as on the rifle's bolt, manual_bolt.lua): on a scene component on the receiver
-- ---------------------------------------------------------------------------------------
local function lockFingers(on)
    if on and not fingersLocked then
        if hands.isInputLocked(Handed.Left) then return end -- another module's
        fingersLocked = true
        hands.setInputLocked(Handed.Left, true)
    elseif not on and fingersLocked then
        fingersLocked = false
        hands.setInputLocked(Handed.Left, false)
    end
end

local function lockGrip(on)
    if on == gripLocked then return end
    gripLocked = on
    pcall(function() -- no holster from the same squeeze
        if on then motionControllers.LeftGripAction:Lock() else motionControllers.LeftGripAction:Unlock() end
    end)
end

-- where the pads meet when the fingers close, world
local function pinchPoint()
    local mesh = hands.getHandComponent(Handed.Left)
    if mesh == nil then return nil end
    local W = worldOf(mesh, "jnt_l_hand")
    local p = quat.rotate(W.q, PADS.x, PADS.y, PADS.z)
    return { x = W.t.x + p.x, y = W.t.y + p.y, z = W.t.z + p.z }
end

-- where the lever is held now, receiver frame
local function tipAt(a, y)
    local b = boneLocal(cur.wm, cur.R.bones[1]).t
    local r = quat.rotate(rotY(a), cur.R.tip[1], y, cur.R.tip[4])
    return { x = b.x + r.x, y = b.y + r.y, z = b.z + r.z }
end

local function placeHand(dt)
    local h = grab ~= nil and grab.hand or nil
    if h == nil or not alive(carrier) then return end
    if grab.ctrlQ ~= nil then -- the hand as the controller turns it, as far as the pinch lets it
        local q = M.settle(quat.mul(grab.ctrlQ, h.onCtrl), h, M.faceOf(cur.R, shown), grab.side)
        h.q = M.toward(h.q, q, 1 - math.exp(-HAND_EASE * (dt or 0)))
    end
    -- (menu: the pads farther out on the lever / away from the gun)
    local k = tipAt(shown, grab.y + (grab.side or 1) * (Config.fireSwitchOut or 0))
    local f, along = M.faceOf(cur.R, shown), Config.fireSwitchAlong or 0
    local T = { q = h.q, t = { x = k.x + f.z * along, y = k.y, z = k.z - f.x * along } }
    setRelative(carrier, h.onComponent and compose(T, stillGun.body(cur.wm)) or T)
end

local function attachHand(receiver, c)
    if not alive(carrier) then
        carrier = uevr.api:add_component_by_class(uevr.api:get_local_pawn(0), uevrUtils.get_class("Class /Script/Engine.SceneComponent"))
    end
    local anchor, mesh = hands.getHandAttachParent(Handed.Left), hands.getHandComponent(Handed.Left)
    if carrier == nil or anchor == nil or mesh == nil then return end
    -- the pinch in the frame the hand is attached by
    local A = worldOf(anchor)
    local B = compose(worldOf(mesh, "jnt_l_hand"), inverse(A))
    local p = quat.rotate(B.q, PADS.x, PADS.y, PADS.z)
    p = { x = p.x + B.t.x, y = p.y + B.t.y, z = p.z + B.t.z }
    local q = compose(A, inverse(receiver)).q
    local h = { onCtrl = quat.mul(quat.inv(c.q), q), across = quat.rotate(B.q, ACROSS.x, ACROSS.y, ACROSS.z),
        forward = quat.rotate(B.q, FORWARD.x, FORWARD.y, FORWARD.z) }
    -- the thumb takes the face it is nearer to
    local n, w = M.faceOf(cur.R, shown), quat.rotate(q, h.across.x, h.across.y, h.across.z)
    h.sign = (n.x * w.x + n.y * w.y + n.z * w.z) < 0 and -1 or 1
    h.q = M.settle(q, h, n, grab.side)
    h.onComponent = hands.isIKMode() -- (see still_gun.lua)
    grab.hand = h
    log("taken%s, hand turned %.0f deg for the pinch", h.onComponent and " (IK)" or "", math.deg(2 * math.acos(math.min(1, math.abs(q.w * h.q.w + q.x * h.q.x + q.y * h.q.y + q.z * h.q.z)))))
    hands.blendFingerPose(Handed.Left, FINGERS_CLOSE_S, function() hands.setHandPose(Handed.Left, PINCH) end, PINCH, true)
    carrier:K2_AttachToComponent(cur.wm, fname(h.onComponent and "None" or "jnt_offset"), 2, 2, 2, false)
    placeHand()
    hands.attachHandToMeshBlended(Handed.Left, carrier, "None", { 0, 0, 0 }, { -p.x, -p.y, -p.z }, GRAB_BLEND_S)
    handOn, ready = true, false
end

-- in reach: thumb and index finger open around the lever's end
local function setReady(on)
    if on == ready then return end
    if on then
        if not fingersLocked then return end -- (the fingers are another module's)
        ready = true
        hands.blendFingerPose(Handed.Left, READY_S, function() hands.setHandPose(Handed.Left, READY) end, READY, true)
    else
        ready = false
        lockFingers(false)
        hands.blendFingerPose(Handed.Left, READY_S, function()
            hands.setInitialTransform(Handed.Left)
            hands.updateAnimationState(Handed.Left)
        end, nil, true)
    end
end

-- What the hand did with the lever (a grab without a change is not an error to the code, but it is to the player).
local function logGrab(now)
    local w = grab.watch
    if w == nil then return end
    local way = "-"
    for _, i in ipairs({ -1, 1 }) do
        local n = cur ~= nil and cur.list[w.at + i] or nil
        if n ~= nil then way = string.format("%s %+.0f", way == "-" and "" or way .. " or", CLICK_AT * (n.a - cur.list[w.at].a)) end
    end
    log("let go after %.2f s (%s): %d click(s); from %s the hand turned it %+.0f..%+.0f deg, a click takes%s; way %.1f %.1f %.1f cm, most %.1f%s",
        os.clock() - w.since, now and "gun gone" or releaseWhy or "grip opened", w.clicks, w.mode, w.lo, w.hi, way,
        w.x, w.y, w.z, w.far, w.lost > 0 and string.format(", %d frames on the axis", w.lost) or "")
end

local function letGo(now)
    if grab ~= nil then pcall(logGrab, now) end
    releaseWhy = nil
    grab = nil
    if ready then pcall(setReady, false) end
    lockFingers(false)
    lockGrip(false)
    if not handOn then return end
    handOn = false
    pcall(function()
        if now then hands.attachHandToController(Handed.Left)
        else hands.attachHandToControllerBlended(Handed.Left, HAND_BACK_S) end
        hands.updateAnimationState(Handed.Left)
    end)
end

local function lockAsNeeded()
    local mine = near or grab ~= nil
    if not mine then pcall(setReady, false) end
    lockFingers(mine)
    lockGrip(near or gripMine)
    if near then pcall(setReady, true) end
end

-- ---------------------------------------------------------------------------------------
-- The game's change of mode
-- ---------------------------------------------------------------------------------------
local function setRate(wm, from, to)
    if math.abs((wm.GlobalAnimRateScale or 0) - from) < 0.01 then wm.GlobalAnimRateScale = to end
end

-- its sounds are played with the hand's click
pump.addNotifyFilter(function(_, locals)
    if drive == nil or cur == nil then return false end
    local mesh, anim = locals.MeshComp, locals.Animation
    if mesh == nil or anim == nil then return false end
    local name = string.lower(anim:get_fname():to_string())
    return string.find(name, "change_level", 1, true) ~= nil or string.find(name, "firetype", 1, true) ~= nil
end)

local function endDrive()
    if drive == nil then return end
    drive = nil
    stillGun.release()
    if alive(cur.wm) then pcall(setRate, cur.wm, RATE, 1.0) end
    cur.setAt = os.clock()
    readAt = cur.setAt + READ_EVERY_S -- (the bone is there a little later)
end

local function stopArms(pawn)
    local ai = pawn.Mesh.AnimScriptInstance
    local m = ai ~= nil and ai:GetCurrentActiveMontage() or nil
    if m == nil then return end
    local name = string.lower(m:get_fname():to_string())
    if string.find(name, "change_level", 1, true) or string.find(name, "firetype", 1, true) then ai:Montage_Stop(0.0, m) end
end

-- the mode cannot be had: the lever does not go there on this gun
local function refuse(why)
    log("%s: %s not reached, %s (the arms say %s, next %s)", cur.rig, MODE_NAMES[want] or tostring(want), why,
        tostring(armsMode(uevr.api:get_local_pawn(0))), tostring(nextMode(uevr.api:get_local_pawn(0))))
    want, steps = nil, 0
    cur.waitFrom = nil
    readMode(uevr.api:get_local_pawn(0))
    at = M.indexOf(cur.list, cur.mode) or 1
    if grab ~= nil then releaseWanted = true end
    haptic(Handed.Left, 0.03, 0.4)
end

local function startStep(pawn)
    local nx = nextMode(pawn)
    if nx == nil then refuse("no gun in the hands") return end
    if steps >= 3 then
        local i = M.indexOf(cur.list, want)
        if i ~= nil and #cur.list > 2 then table.remove(cur.list, i) end -- (until it is taken in hand anew)
        at = 1
        refuse("the gun does not have it")
        return
    end
    steps = steps + 1
    drive = { since = os.clock(), from = nx }
    stillGun.hold(cur.wm)
    fitParts.pinRightHand(cur.wm, PIN_S, hands.isIKMode() and stillGun.body(cur.wm) or nil)
    pawn:OnChangeFireType()
    setRate(cur.wm, 1.0, RATE)
    -- only the gun's own animation is needed, once it runs; the arms' would move the hand and the view
    if gunMontage(cur.wm) ~= nil then stopArms(pawn) end
end

local function driveTick(pawn)
    local now = os.clock()
    if drive ~= nil then
        local m = gunMontage(cur.wm)
        if m ~= nil then drive.seen = true end
        if drive.seen then stopArms(pawn) end
        local nx = nextMode(pawn)
        if nx == nil then
            endDrive()
            refuse("no gun in the hands")
            return
        end
        if drive.changedAt == nil and nx ~= drive.from then
            stopArms(pawn)
            drive.changedAt = now
            if m ~= nil then cur.wm.AnimScriptInstance:Montage_Stop(0.0, m) end
            m = nil
        end
        if drive.changedAt ~= nil then
            if m ~= nil or now - drive.changedAt < 0.04 then return end -- (the pose of the new mode)
            local took = now - drive.since
            cur.mode, cur.failed = drive.from, 0 -- the mode the step led to
            endDrive()
            log("%s: %s after %.2f s", cur.rig, MODE_NAMES[cur.mode] or tostring(cur.mode), took)
        elseif not drive.seen and now - drive.since > START_WAIT_S then
            endDrive()
            cur.setAt, cur.failed = nil, (cur.failed or 0) + 1
            refuse("the game did not start it")
            return
        elseif now - drive.since > CHANGE_MAX_S then
            endDrive()
            refuse("the game did not finish it")
            return
        else
            return
        end
    end
    if want == nil then return end
    if cur.mode == want then want, steps = nil, 0 return end
    if gunMontage(cur.wm) ~= nil then -- a shot still running out
        cur.waitFrom = cur.waitFrom or now
        if now - cur.waitFrom > CHANGE_MAX_S then refuse("the gun is busy") end
        return
    end
    cur.waitFrom = nil
    startStep(pawn)
end

-- ---------------------------------------------------------------------------------------
-- Per engine tick
-- ---------------------------------------------------------------------------------------
-- touch = false: the parts may already belong to another gun
local function drop(touch)
    if cur ~= nil then
        pcall(endDrive)
        if touch then restoreLever() end
    end
    near, gameState.leftHandOnSwitch = false, false
    drive, want, steps = nil, nil, 0
    letGo(true)
    cur, at, shown = nil, nil, nil
    grabWanted, releaseWanted, scanAt = false, false, 0
end

local function tick(isBusy)
    local pawn, wm = heldGun()
    local rigAsset = wm ~= nil and wm.SkeletalMesh or nil
    local a, r = addrOf(wm), addrOf(rigAsset)
    if cur ~= nil and (cur.addr ~= a or cur.rigAddr ~= r or not M.enabled()) then drop(cur.addr == a and cur.rigAddr == r) end
    local now = os.clock()
    if cur == nil then
        gameState.fireSwitchByHand = false
        busy = true
        if rigAsset == nil or not M.enabled() or now < scanAt then return end
        scanAt = now + SCAN_EVERY_S
        local rig = string.lower(rigAsset:get_fname():to_string())
        local R = RIGS[rig]
        if R == nil or not wm:DoesSocketExist(fname(R.bones[1])) then return end
        local comps = scan(wm, R)
        if #comps == 0 then return end -- (its parts may still be on their way)
        cur = { wm = wm, addr = a, rig = rig, rigAddr = r, R = R, comps = comps, list = M.sorted(R.modes) }
        readAt = 0
        pump.hookNotifies()
        log("%s: switch found (%d part%s)%s", rig, #comps, #comps == 1 and "" or "s",
            now - pressAt < 2.0 and string.format(", squeezed %.1f s before that", now - pressAt) or "")
    end
    cur.wm = wm
    busy = isBusy or busyWith() ~= nil
    if busy or grab ~= nil then freeAt = now end
    if busy and grab ~= nil then releaseWanted, releaseWhy = true, "busy: " .. (busyWith() or "reload / menu") end
    if drive == nil and want == nil and now >= readAt then
        readAt = now + READ_EVERY_S
        if not partsAlive(wm) then drop(false) return end
        if gunMontage(wm) == nil then readMode(pawn) end
    end
    gameState.fireSwitchByHand = not cur.fixed
    driveTick(pawn)
end

function M.tick(isBusy)
    local ok, err = pcall(tick, isBusy)
    if not ok then
        log("tick: %s", tostring(err))
        local okT, touch = pcall(touchable)
        pcall(drop, okT and touch)
    end
end

-- ---------------------------------------------------------------------------------------
-- Per frame, post-stereo view 0: the controller and the gun hold this frame's poses
-- ---------------------------------------------------------------------------------------
local function takeLever(receiver, c, y, side)
    at = M.indexOf(cur.list, cur.mode)
    if at == nil then return end
    if shown == nil then shown = cur.list[at].a end
    local tip = tipAt(shown, y)
    -- the point between the fingers, carried by the controller from here on
    grab = { y = y, side = side, tip = tip, off = quat.rotate(quat.inv(c.q), tip.x - c.t.x, tip.y - c.t.y, tip.z - c.t.z),
        H = M.hold(cur.R, cur.list, cur.list[at].a),
        watch = { since = os.clock(), at = at, mode = MODE_NAMES[cur.mode] or "?", clicks = 0, lo = 0, hi = 0, far = 0, lost = 0,
            x = 0, y = 0, z = 0 } }
    lockFingers(true)
    attachHand(receiver, c)
    haptic(Handed.Left, 0.02, 0.4)
end

local function click()
    fitParts.playSound(cur.R.sound, cur.wm, gunMontage(cur.wm))
    haptic(Handed.Left, 0.04, 0.9)
    haptic(Handed.Right, 0.02, 0.35)
    lastText = MODE_NAMES[cur.list[at].mode] or "?"
    want, steps = cur.list[at].mode, 0
end

local function frame()
    local now = os.clock()
    local dt = clamp(now - lastFrameAt, 0.001, 0.05)
    lastFrameAt = now
    local goal = nil
    if busy and grab == nil and shown == nil and not cur.R.own and not cur.odd and pressSeen then
        near, grabWanted = false, false
        lockAsNeeded()
        return
    end
    local _, wm = heldGun()
    if wm == nil or addrOf(wm) ~= cur.addr or addrOf(wm.SkeletalMesh) ~= cur.rigAddr then return end -- (tick lets go of it)
    for _, c in ipairs(cur.comps) do if not alive(c.comp) then return end end

    local loc, rot = controllers.getControllerLocation(Handed.Left), controllers.getControllerRotation(Handed.Left)
    if loc ~= nil and rot ~= nil and not cur.fixed and cur.mode ~= nil then
        local receiver = compose(stillGun.body(cur.wm), stillGun.poseInHand(cur.wm))
        local c = compose(fromLocRot(loc, rot), inverse(receiver))
        if grab == nil then
            local was, y, side = near, nil, nil
            near = false
            local i = M.indexOf(cur.list, cur.mode)
            local early = gripWas and not gripMine and now - pressAt < EARLY_S and not motionControllers.LeftGripAction:IsLocked()
            local best = nil
            if i ~= nil then
                local t = tipAt(cur.list[i].a, 0)
                local dx, dy, dz = c.t.x - t.x, c.t.y - t.y, c.t.z - t.z
                if dx * dx + dy * dy + dz * dz < FAR_CM * FAR_CM then
                    -- the pads of the drawn hand, or where the controller has them: the drawn hand may still be on its way
                    -- back from the fore-end, and the IK arm trails the controller
                    local pads, ikMode = {}, hands.isIKMode()
                    local w = pinchPoint()
                    if w ~= nil then
                        local p = quat.rotate(quat.inv(receiver.q), w.x - receiver.t.x, w.y - receiver.t.y, w.z - receiver.t.z)
                        pads[1] = p
                        if now - freeAt > FREE_S then
                            local r = quat.rotate(quat.inv(c.q), p.x - c.t.x, p.y - c.t.y, p.z - c.t.z)
                            if onCtrl == nil or onCtrl.ik ~= ikMode then
                                onCtrl = { ik = ikMode, x = r.x, y = r.y, z = r.z }
                            else
                                for _, k in ipairs({ "x", "y", "z" }) do onCtrl[k] = onCtrl[k] + (r[k] - onCtrl[k]) * 0.05 end
                            end
                        end
                    end
                    if onCtrl ~= nil and onCtrl.ik == ikMode then
                        local p = quat.rotate(c.q, onCtrl.x, onCtrl.y, onCtrl.z)
                        table.insert(pads, { x = p.x + c.t.x, y = p.y + c.t.y, z = p.z + c.t.z })
                    end
                    for _, e in ipairs(M.endsOf(cur.R)) do -- the end that is nearer
                        for _, p in pairs(pads) do
                            dx, dy, dz = p.x - t.x, p.y - t.y - e[1], p.z - t.z
                            local d = math.sqrt(dx * dx + dy * dy + dz * dz)
                            if best == nil or d < best then best, y, side = d, e[1], e[2] end
                        end
                    end
                    -- (a grip that was already closed elsewhere is not for the lever)
                    near = not busy and best ~= nil and (not gripWas or grabWanted or early)
                        and best <= (Config.fireSwitchRadius or 6.5) + (was and REACH_LEAVE_CM or 0)
                    if near and early and not grabWanted then
                        grabWanted, gripMine = true, true
                        log("squeezed %.2f s before the lever, taken", now - pressAt)
                    end
                end
            end
            if near then
                if not was then haptic(Handed.Left, 0.01, 0.2) end
                if grabWanted then
                    takeLever(receiver, c, y, side)
                    near = false
                end
            end
            if not pressSeen and not grabWanted and best ~= nil and best < MISS_CM then
                log("squeeze not on the lever: %.1f cm away%s%s", best, busy and ", busy: " .. (busyWith() or "reload / menu") or "",
                    hands.isIKMode() and " (IK)" or "")
            end
            pressSeen, grabWanted = true, false
        else
            pressSeen = true
            grab.ctrlQ = c.q
            local o = quat.rotate(c.q, grab.off.x, grab.off.y, grab.off.z)
            local moved = { x = c.t.x + o.x - grab.tip.x, y = c.t.y + o.y - grab.tip.y, z = c.t.z + o.z - grab.tip.z }
            local h = M.follow(grab.H, moved)
            local w = grab.watch
            w.x, w.y, w.z = moved.x, moved.y, moved.z
            w.far = math.max(w.far, math.sqrt(moved.x * moved.x + moved.y * moved.y + moved.z * moved.z))
            if h == nil then w.lost = w.lost + 1
            else w.lo, w.hi = math.min(w.lo, h - grab.H.a), math.max(w.hi, h - grab.H.a) end
            if h ~= nil then
                local wasAt = at
                at, goal = M.detent(cur.list, at, h)
                if at ~= wasAt then
                    w.clicks = w.clicks + 1
                    click()
                end
            else
                goal = shown
            end
            if moved.x * moved.x + moved.y * moved.y + moved.z * moved.z > LEAVE_CM * LEAVE_CM then
                releaseWanted, releaseWhy = true, "hand too far"
            end
        end
    else
        if not pressSeen then
            log("squeeze not looked at: %s", (loc == nil or rot == nil) and "no controller" or cur.mode == nil and "mode not known"
                or string.format("one mode only (is %s, next %s)", tostring(cur.mode), tostring(nextMode(uevr.api:get_local_pawn(0)))))
        end
        near = false
        grabWanted, pressSeen = false, true
    end
    if releaseWanted then
        releaseWanted = false
        if grab ~= nil then letGo(false) end
    end
    lockAsNeeded()

    -- the lever: the hand's, or on its way to its detent, or (own) always drawn here
    if shown == nil then
        if not (cur.R.own or cur.odd) or cur.mode == nil then return end
        local i = M.indexOf(cur.list, cur.mode)
        if i == nil then return end
        shown = cur.list[i].a
    end
    if grab == nil then
        if want == nil and drive == nil then at = M.indexOf(cur.list, cur.mode) or at end
        goal = at ~= nil and cur.list[at].a or shown
    end
    shown = shown + ((goal or shown) - shown) * (1 - math.exp(-EASE * dt))
    if grab == nil and want == nil and drive == nil and not cur.R.own and not cur.odd and math.abs(goal - shown) < 0.3
       and gunMontage(cur.wm) == nil
       and (now - (cur.setAt or 0) > 1.0 or math.abs(nearTo(degY(boneLocal(cur.wm, cur.R.bones[1]).q), goal) - goal) < 1.0) then
        restoreLever()
        shown, at = nil, nil
        return
    end
    drawLever(shown)
    if handOn then placeHand(dt) end
end

uevrUtils.registerPostCalculateStereoViewCallback(function(device, view_index)
    if view_index ~= 0 or cur == nil then return end
    local ok, err = pcall(frame)
    if not ok then
        log("frame: %s", tostring(err))
        local okT, touch = pcall(touchable)
        pcall(drop, okT and touch)
        scanAt = os.clock() + 5.0
    end
    gameState.leftHandOnSwitch = near or grab ~= nil
end)

-- ---------------------------------------------------------------------------------------
-- Input, before the manual reload reads it
-- ---------------------------------------------------------------------------------------
function M.on_xinput(state, user_index)
    if state == nil or (user_index or 0) ~= 0 then return end
    local pad = state.Gamepad
    local down = (pad.wButtons & LEFT_GRIP) ~= 0
    local pressed = down and not gripWas
    gripWas = down
    if pressed then pressAt, pressSeen = os.clock(), false end
    if pressed and near and grab == nil and cur ~= nil then
        grabWanted, releaseWanted, gripMine = true, false, true
    elseif not down then
        if grab ~= nil then releaseWanted = true end
        grabWanted, gripMine = false, false
        lockGrip(near)
    end
    if gripMine then pad.wButtons = pad.wButtons & ~LEFT_GRIP end
end

function M.onLevelChange()
    -- old-world objects: forget, never touch
    cur, at, shown, grab, drive, want, steps = nil, nil, nil, nil, nil, nil, 0
    carrier, handOn, near, busy, scanAt, ready = nil, false, false, true, 0, false
    grabWanted, releaseWanted, gripMine, onCtrl = false, false, false, nil
    gameState.fireSwitchByHand, gameState.leftHandOnSwitch = false, false
    pcall(lockFingers, false)
    lockGrip(false)
end

function M.statusText()
    if not M.enabled() then return "off" end
    if cur == nil then return "no gun with a switch in hand" end
    if cur.fixed then return cur.rig .. ": one fire mode only" end
    return string.format("%s: %s%s", cur.rig, MODE_NAMES[cur.mode] or "?", grab ~= nil and ", in the hand" or near and ", in reach" or "")
end

uevr.params.sdk.callbacks.on_script_reset(function()
    pcall(function()
        drop(touchable())
        if alive(carrier) then uevrUtils.detachAndDestroyComponent(carrier, false, false) end
    end)
end)

return M
