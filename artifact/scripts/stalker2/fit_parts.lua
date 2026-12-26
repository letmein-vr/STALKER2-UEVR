-- fit_parts.lua
-- Weapon parts fitted by hand (2026-12-26): a silencer or sight picked in the game's quick selector comes into the left
-- hand, held the way the game holds it. A silencer is brought to the muzzle and turned on, a sight is put on its rail, an
-- under-barrel launcher (grenade launcher, Holemaker) is brought under the barrel and pushed up until it locks.
--
-- What the game does (recorded live 2026-12-26, UDP + Kharod): arms montage "..._attach", gun montage of the same name.
--   * The real part is on the gun from the first frame, at its final place, hidden. A copy of it is hung on the arms'
--     jnt_l_weapon (AnimNotify_AttachItem, action 1, at 0 s). At 1.3-1.5 s the second AttachItem notify (action 2) shows
--     the real one and drops the copy. AnimNotify_WeaponAction (0.50 s) belongs to it too.
--   * The copy stands still in the game's left hand from 0.1-0.3 s on.
--   * The gun's own montage only moves the gun about (up to 24 cm / 79 deg) and plays sounds.
-- So: the gun's montage is held at its start (the gun stays put in the right hand), the arms' montage runs until the
-- game's hand has the part, is read (grip, fingers) and held there. When the part is on, the arms' montage is run to its
-- end quickly, so that everything the game wants to do happens; the gun's montage is moved to its end.
-- At a part's seat its frame is the socket's, X = along the barrel, towards the muzzle.
-- Launchers are different: one skinned mesh, on the gun and in view from the start, brought in by its own animation
-- (5 s, bone jnt_offset; the component never moves); at 4.2-4.7 s AttachItem action 5. So the real one is hidden and a
-- copy without animation is held: in that pose its origin is jnt_offset. The grip is that bone in the gun rig's own
-- jnt_l_hand (the arms' hand is on it exactly) while the game carries it. It can only be read with the gun's animation
-- running, so it is known beforehand: LAUNCHERS, or learned from the one time the game's animation plays (learnFrame).
--
-- Before every fitting, and to take a part off, the game puts the gun away and (when taken off) draws it again: montages
-- "..._unequip" / "..._equip", which swing the gun and the hand on it. The gun is held still through all of it (holdGun).
--
-- Nothing here may leave the meshes paused: every way out goes through finish() or drop().

local uevrUtils = require("libs/uevr_utils")
local controllers = require("libs/controllers")
local hands = require("libs/hands")
local quat = require("libs/core/quat_math")
local learn = require("stalker2.reload_learn")
local gameState = require("stalker2.gamestate")
local pump = require("stalker2.manual_pump") -- Wwise notify hook
local swapSpeed = require("stalker2.swap_speed")
local Config = require("Config.CONFIG") -- dot-form: see ptm_manual_reload.lua

local M = { onGiveUp = nil } -- onGiveUp: the game's own animation goes on after all (Entry.lua)

local compose, inverse, relative = learn.compose, learn.inverse, learn.relative
local IDENT = { w = 1, x = 0, y = 0, z = 0 }

local LEFT_GRIP = 0x0100          -- XINPUT_GAMEPAD_LEFT_SHOULDER
local DPAD = 0x000F
local TRIGGER_RAW = 30
local LEARN_FROM_S = 0.30         -- montage time from which the game's hand is taken to have the part ...
local LEARN_TO_S = 0.45           -- ... and the latest; before the game's WeaponAction at 0.50
local LEARN_RATE = 4.0            -- the arms get there this much faster
local FINISH_RATE = 15.0          -- as in ptm_manual_reload.lua
local FINISH_MAX_S = 3.0
local STEADY_CM, STEADY_DEG = 0.3, 2.0
local THREAD_CM = 1.5             -- a silencer goes this far in while it is turned
local AIM_SILENCER_DEG = 40       -- how far off the barrel's line it may be held to catch
local AIM_SIGHT_DEG = 35
local AIM_LAUNCHER_DEG = 45
local PUSH_CM, PUSH_MAX_CM = 2.0, 5.0 -- a launcher is pushed up at least / at most this far
local PUSH_DONE_CM = 0.2
local LEAVE_CM = 12.0             -- hand this far from where the silencer caught: it comes off again
local CATCH_S = 0.10              -- glide onto the thread / the rail
local TURN_START_DEG = 6          -- the hand's turn that sets the direction
local TURN_SLACK_DEG = 2          -- turning back this far and on again counts anew (the grip is shifted)
local TICK_DEG = 15
local HAND_BACK_S = 0.15
local REST_EVERY_S = 0.25         -- how often the right hand's place on the idle gun is noted
local PIN_NEAR_CM, PIN_NEAR_DEG, PIN_MAX_S = 0.3, 2.0, 2.0 -- the hand bone is back on the grip / waited for at most
local REST_QUIET_S = 0.5          -- ... once no animation has played for this long
local HOLD_GAP_S = 0.12           -- between two of the game's animations of one change
local HOLD_MAX_S = 2.5            -- the gun held still without a part in the hand, at most
local HOLD_AFTER_S = 0.10         -- ... after a fitting
local DPAD_RECENT_S = 3.0         -- a part was picked in the selector this short a time ago
local SEAT_STILL_S = 0.15         -- a launcher standing still this long is at its place
local VIEW_SETTLE_S = 0.40        -- the arms blend back to idle this long after the animation; the camera is held until then

-- The game's own sounds, played when the hand does it (package paths, read from the attach animations' notifies)
local SND = "/Game/_STALKER2/Audio/WwiseAudio/Events/Weapons/Weapon_Attachments/"
local SOUNDS = {
    silencer = { catch = SND .. "Silencer/SFX_Silencer_Collision", turn = SND .. "Silencer/SFX_Silencer_Screw",
                 lock = SND .. "Silencer/SFX_Silencer_Pin" },
    sight = { catch = SND .. "Sight_Golo_SU/SFX_SightGolo_Collision", lock = SND .. "Sight_Golo_SU/SFX_SightGolo_Pin" },
    launcher = { catch = SND .. "Underbarrel/SFX_Underbarrel_Collision", lock = SND .. "Underbarrel/SFX_Underbarrel_Pin",
                 after = SND .. "Underbarrel/SFX_Underbarrel_Screw" },
    sk_gla = { catch = SND .. "M203/SFX_M203_Collision", lock = SND .. "M203/SFX_M203_Pin", after = SND .. "M203/SFX_M203_Screw" },
}
local AK_NOTIFY = "BlueprintGeneratedClass /Wwise/AnimNotify_AkEvent.AnimNotify_AkEvent_C"
local AFTER_S = 0.25              -- the launcher's screw after its lock
local SCREW_EVERY_TICKS = 4

-- A silencer the first time it is held: the menu's correction starts from here (the middle of four set by hand)
local SILENCER_ADJUST = { x = -5.4, y = 0.4, z = -6.7, pitch = -56, curl = -3.5 }

-- By the launcher's skeletal mesh, lowercase. grip = jnt_offset in the left hand bone, seat = jnt_offset in the component
-- once fitted (t, q), fingers = parent-relative (pitch, yaw, roll). Measured on the Kharod, 2026-12-26.
local LAUNCHERS = {
    ["sk_gla"] = {
        grip = { t = { x = 3.058, y = -12.224, z = -7.036 }, q = { w = 0.38591, x = 0.10043, y = -0.60455, z = 0.68956 } },
        seat = { t = { x = 16.447, y = 0.0, z = 1.365 }, q = { w = 1, x = 0, y = 0, z = 0 } },
        fingers = {
            jnt_l_hand_thumb_01 = { -46.3, 49.1, -128.9 }, jnt_l_hand_thumb_02 = { 0, 26.8, 0 }, jnt_l_hand_thumb_03 = { 0.3, 16.9, 0 },
            jnt_l_hand_index_01 = { -12.8, 11.5, 6.5 }, jnt_l_hand_index_02 = { 0, 51.9, 0 }, jnt_l_hand_index_03 = { 0, 32.8, 0 },
            jnt_l_hand_middle_01 = { -0.5, 45.7, 1.3 }, jnt_l_hand_middle_02 = { 0, 63.2, 0 }, jnt_l_hand_middle_03 = { 0, 8.9, 0 },
            jnt_l_hand_ring_01 = { 0.2, 41.6, -1.2 }, jnt_l_hand_ring_02 = { 0, 70.0, 0 }, jnt_l_hand_ring_03 = { 0, 6.0, 0 },
            jnt_l_hand_pinky_01 = { 0, 50.6, 0 }, jnt_l_hand_pinky_02 = { 0, 46.2, 0 }, jnt_l_hand_pinky_03 = { 0, 19.8, 0 },
        },
    },
    ["sk_gl02_bucklaunch"] = {
        grip = { t = { x = -3.031, y = -10.481, z = -4.032 }, q = { w = 0.42252, x = -0.14066, y = -0.74657, z = 0.49429 } },
        seat = { t = { x = 16.026, y = 0.04, z = -1.5 }, q = { w = 1, x = 0, y = 0, z = 0 } },
        fingers = {
            jnt_l_hand_thumb_01 = { -28.5, 31.9, -113.5 }, jnt_l_hand_thumb_02 = { 0, 34.4, 0 }, jnt_l_hand_thumb_03 = { 0, -12.4, 0 },
            jnt_l_hand_index_01 = { 4.4, 8.7, 6.9 }, jnt_l_hand_index_02 = { 0, 63.4, 0 }, jnt_l_hand_index_03 = { 0, 5.2, 0 },
            jnt_l_hand_middle_01 = { 12.2, 47.2, 17.4 }, jnt_l_hand_middle_02 = { 0, 42.8, 0 }, jnt_l_hand_middle_03 = { 0, -15.2, 0 },
            jnt_l_hand_ring_01 = { 10.4, 22.2, 5.3 }, jnt_l_hand_ring_02 = { 0, 43.5, 0 }, jnt_l_hand_ring_03 = { 0, -30.1, 0 },
            jnt_l_hand_pinky_01 = { 0, 36.7, 0 }, jnt_l_hand_pinky_02 = { 0, -0.3, 0 }, jnt_l_hand_pinky_03 = { 0, -10.6, 0 },
        },
    },
}
-- rounds the launcher's rig carries; an empty one is held (bones as in ptm_manual_reload.lua)
local ROUND_BONES = { "jnt_m406_charge", "jnt_m406_shell", "jnt_vog25_charge", "jnt_bullet" }
local LEARN_FILE = "fit_parts.json"
local learned = nil    -- launchers[mesh] = the same, parts[montage|mesh] = { held, fingers }: from this player's own fittings
local seen, early = nil, nil -- the montage the view callback saw last / started on before Entry.lua's callback: { addr, taken }
local learning = nil   -- the game's animation of an unknown launcher being watched

-- cur: { phase, kind, name, m, arms, armsAddr, wm, wmAddr, copy, real, held (part in jnt_l_hand), fingers, ... }
-- phase: "catch" (the game's hand takes the part) -> "hold" -> "thread" (silencer on the muzzle) -> "seat" (glide)
--        -> "finish" (the game's montage runs out)
local cur = nil
local carrier = nil    -- scene component on the gun's socket: part and hand hang on it while the part is on the gun
local gripWas, dpadWas, trigLatch, endWanted = false, 0, false, nil
local inputLocked = false
local lastText = "nothing in hand"
local later = nil      -- { at, fn }: the sound that follows the lock
local view = nil       -- the camera held while a part is fitted (Hands mode), see holdView
local viewEndAt = nil  -- when it is given back
local rest = nil       -- the idle gun: { wm, rig (addresses), at, hand = right hand bone in jnt_offset }
local quietSince = nil -- no montage on the arms since
local still = nil      -- the gun held still: { wm, rig, since, quietAt, fitted }
local playing = nil    -- the arms' montage: "equip" (put away / drawn), "fit", "other", nil
local dpadAt = nil     -- d-pad last pressed
local handPin = nil    -- the right hand on the gun's body instead of its bone: { wm, rig, hand, T, since }
local pace = nil       -- longest frame around the end of a fitting, for the log

local function log(fmt, ...)
    local msg = string.format(fmt, ...)
    pcall(function() uevr.params.functions.log_info("[FitParts] " .. msg) end)
end

local function fname(s) return uevrUtils.fname_from_string(s) end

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

function M.enabled() return Config.fitPartsByHand ~= false and Config.dominantHand == 1 end
function M.isActive() return cur ~= nil end
-- the left hand has a part (no two-handed hold, no free-hand fingers)
function M.ownsHand() return cur ~= nil and cur.phase ~= "finish" end
-- ... and hangs on the gun with it
function M.handOnGun() return cur ~= nil and cur.handOn == true end

-- ---------------------------------------------------------------------------------------
-- Pure part (also run by the offline test)
-- ---------------------------------------------------------------------------------------
local function rollX(deg)
    local a = math.rad(deg) / 2
    return { w = math.cos(a), x = math.sin(a), y = 0, z = 0 }
end

-- the turn about X in q, -180..180
local function rollOf(q)
    local a = math.deg(2 * math.atan(q.x, q.w))
    return (a + 180) % 360 - 180
end

local function length(t) return math.sqrt(t.x * t.x + t.y * t.y + t.z * t.z) end

local function angleOf(q)
    return math.deg(2 * math.acos(math.min(1, math.abs(q.w))))
end

local function blend(a, b, k)
    local s = (a.q.w * b.q.w + a.q.x * b.q.x + a.q.y * b.q.y + a.q.z * b.q.z) < 0 and -1 or 1
    local q = { w = a.q.w + (s * b.q.w - a.q.w) * k, x = a.q.x + (s * b.q.x - a.q.x) * k,
                y = a.q.y + (s * b.q.y - a.q.y) * k, z = a.q.z + (s * b.q.z - a.q.z) * k }
    local n = math.sqrt(q.w * q.w + q.x * q.x + q.y * q.y + q.z * q.z)
    q.w, q.x, q.y, q.z = q.w / n, q.x / n, q.y / n, q.z / n
    return { q = q, t = { x = a.t.x + (b.t.x - a.t.x) * k, y = a.t.y + (b.t.y - a.t.y) * k, z = a.t.z + (b.t.z - a.t.z) * k } }
end

-- P = the held part from its seat: near enough and held about right?
function M.catches(kind, P, radius)
    if length(P.t) > radius then return false end
    if kind == "silencer" then
        local x = quat.rotate(P.q, 1, 0, 0).x -- its own axis along the barrel; turned about it is fine
        return math.deg(math.acos(math.max(-1, math.min(1, x)))) <= AIM_SILENCER_DEG
    end
    return angleOf(P.q) <= (kind == "launcher" and AIM_LAUNCHER_DEG or AIM_SIGHT_DEG)
end

function M.newTurn() return { sum = 0, dir = nil, peak = 0, done = 0 } end

-- turn: the hand's turn about the barrel since the last frame. Only one way counts - the one it starts with; turned back,
-- the hand just takes a new hold (a wrist cannot do it in one go).
function M.addTurn(tw, d)
    tw.sum = tw.sum + d
    if tw.dir == nil then
        if math.abs(tw.sum) < TURN_START_DEG then return tw.done end
        tw.dir = tw.sum > 0 and 1 or -1
    end
    local p = tw.sum * tw.dir
    if p > tw.peak then
        tw.done = tw.done + (p - tw.peak)
        tw.peak = p
    elseif p < tw.peak - TURN_SLACK_DEG then
        tw.peak = p + TURN_SLACK_DEG
    end
    return tw.done
end

function M.kindOf(montageName)
    local n = montageName and string.lower(montageName) or ""
    if not string.find(n, "attach", 1, true) or string.find(n, "mag", 1, true) then return nil end
    if string.find(n, "silen", 1, true) or string.find(n, "suppress", 1, true) then return "silencer" end
    if string.find(n, "sight", 1, true) or string.find(n, "scope", 1, true) then return "sight" end
    if string.find(n, "launch", 1, true) then return "launcher" end
    return nil
end

-- How far below its place a launcher is: from = where it was offered up, lift = the hand's way up since
function M.pushAt(from, lift)
    return math.min(0, math.max(-PUSH_MAX_CM, math.min(-PUSH_CM, from)) + lift)
end

-- The longest stretch in which the launcher stands still in the hand. samples = { { at, grip } }; returns first, last index
function M.steadyStretch(samples)
    local bestA, bestB = nil, nil
    local a = 1
    while a <= #samples do
        local b = a
        while b < #samples do
            local d = relative(samples[b + 1].grip, samples[a].grip)
            if length(d.t) > 0.8 or angleOf(d.q) > 5 then break end
            b = b + 1
        end
        if bestA == nil or samples[b].at - samples[a].at > samples[bestB].at - samples[bestA].at then bestA, bestB = a, b end
        a = b + 1
    end
    if bestA == nil or samples[bestB].at - samples[bestA].at < 0.25 then return nil end
    return bestA, bestB
end

M._test = { rollOf = rollOf, blend = blend, rollX = rollX }

-- ---------------------------------------------------------------------------------------
-- Engine helpers
-- ---------------------------------------------------------------------------------------
local function fromLocRot(l, r)
    return { q = quat.fromRotator(r.Pitch, r.Yaw, r.Roll), t = { x = l.X, y = l.Y, z = l.Z } }
end

local function worldOf(comp, socket)
    if socket ~= nil then return fromLocRot(comp:GetSocketLocation(fname(socket)), comp:GetSocketRotation(fname(socket))) end
    return fromLocRot(comp:K2_GetComponentLocation(), comp:K2_GetComponentRotation())
end

local function socketIn(comp, socket, space)
    local tr = comp:GetSocketTransform(fname(socket), space)
    local q, t = tr.Rotation, tr.Translation
    return { q = { w = q.W, x = q.X, y = q.Y, z = q.Z }, t = { x = t.X, y = t.Y, z = t.Z } }
end

local function setRelative(comp, T)
    local p, y, r = quat.toRotator(T.q)
    comp:K2_SetRelativeLocationAndRotation(uevrUtils.vector(T.t.x, T.t.y, T.t.z), uevrUtils.rotator(p, y, r),
        false, reusable_hit_result, false)
end

local function carrierComponent()
    if alive(carrier) then return carrier end
    carrier = uevr.api:add_component_by_class(uevr.api:get_local_pawn(0), uevrUtils.get_class("Class /Script/Engine.SceneComponent"))
    return carrier
end

-- One of the game's Wwise notifies, made for this one sound: it holds the event by name and loads it itself.
-- (Neither the event assets nor the animation's own notifies can be found from Lua: not loaded, not tracked.)
local function playPath(path, mesh, anim)
    local ok, err = pcall(function()
        if not alive(mesh) then return end
        local notify = uevrUtils.spawn_object(AK_NOTIFY, mesh)
        if notify == nil then log("no sound: no notify") return end
        local scratch = carrierComponent() -- (a name's number: through a name field of our own component)
        local field = scratch:get_class():find_property("AttachSocketName"):get_offset()
        local function nameNumbers(text)
            local a, b = scratch:read_dword(field), scratch:read_dword(field + 4)
            scratch.AttachSocketName = fname(text)
            local index, number = scratch:read_dword(field), scratch:read_dword(field + 4)
            scratch:write_dword(field, a)
            scratch:write_dword(field + 4, b)
            return index, number
        end
        -- soft reference: weak pointer (8), package name, asset name, sub path
        local at = notify:get_class():find_property("Event"):get_offset()
        for i, text in ipairs({ path, string.match(path, "([^/]*)$") }) do
            local index, number = nameNumbers(text)
            notify:write_dword(at + 8 * i, index)
            notify:write_dword(at + 8 * i + 4, number)
        end
        notify.Follow = true
        pump.replayNotify(notify, mesh, anim or (cur ~= nil and cur.m) or nil, true)
        log("sound %s (%s)", string.match(path, "([^/]*)$"), notify:read_dword(at + 4) ~= 0 and "loaded" or "not loaded")
    end)
    if not ok then log("sound: %s", tostring(err)) end
end

local function play(which)
    if cur == nil then return end
    local path = (SOUNDS[cur.mesh] or SOUNDS[cur.kind])[which]
    if path ~= nil then playPath(path, cur.wm) end
end

-- the game plays them on its own time, long before the hand has done anything: swallowed while a part is being fitted
pump.addNotifyFilter(function(_, locals)
    if cur == nil then return false end
    local mesh = addrOf(locals.MeshComp)
    return mesh ~= nil and (mesh == cur.wmAddr or (cur.kind == "launcher" and mesh == cur.realAddr))
end)

local function heldGun()
    local pawn = uevr.api:get_local_pawn(0)
    if pawn == nil then return nil, nil end
    local ok, wm = pcall(function() return pawn.ItemAppearanceComponent.WeaponMeshInHands end)
    return pawn.Mesh, ok and wm or nil
end

local function isPart(c)
    return c.StaticMesh ~= nil and string.find(c:get_fname():to_string(), "WeaponAttachment", 1, true) ~= nil
end

local PART_WORDS = { silencer = { "silen", "suppr" }, sight = { "scope", "sight" } }
local function looksLike(kind, c)
    local n = string.lower(c:get_fname():to_string())
    for _, w in ipairs(PART_WORDS[kind]) do if string.find(n, w, 1, true) then return true end end
    return false
end

-- the real part: hidden on the gun (mesh: the copy's, once known)
local function findReal(wm, kind, mesh)
    for _, c in ipairs(wm.AttachChildren or {}) do
        local ok, hit = pcall(function()
            if not isPart(c) or c.bHiddenInGame ~= true then return false end
            if mesh ~= nil then return addrOf(c.StaticMesh) == mesh end
            return looksLike(kind, c)
        end)
        if ok and hit then return c end
    end
    return nil
end

local function findCopy(arms)
    for _, c in ipairs(arms.AttachChildren or {}) do
        local ok, hit = pcall(function() return isPart(c) and c.AttachSocketName:to_string() == "jnt_l_weapon" end)
        if ok and hit then return c end
    end
    return nil
end

-- the launcher on the gun, and its mesh's name
local function findLauncher(wm)
    for _, c in ipairs(wm.AttachChildren or {}) do
        local ok, name = pcall(function()
            if string.find(c:get_fname():to_string(), "WeaponAttachment", 1, true) == nil then return nil end
            local mesh = c.SkeletalMesh or c.SkinnedAsset
            return mesh ~= nil and string.lower(mesh:get_fname():to_string()) or nil
        end)
        if ok and name ~= nil and string.find(name, "launch", 1, true) or name == "sk_gla" then return c, name end
    end
    return nil, nil
end

local function known()
    if learned == nil then
        learned = { launchers = {}, parts = {}, adjust = {}, seats = {} }
        pcall(function()
            local t = json.load_file(LEARN_FILE)
            if type(t) ~= "table" then return end
            if type(t.launchers) == "table" then learned.launchers = t.launchers end
            if type(t.parts) == "table" then learned.parts = t.parts end
            if type(t.adjust) == "table" then learned.adjust = t.adjust end
            if type(t.seats) == "table" then learned.seats = t.seats end
        end)
    end
    return learned
end

local function saveKnown()
    pcall(function() json.dump_file(LEARN_FILE, { version = 1, launchers = learned.launchers, parts = learned.parts,
        adjust = learned.adjust, seats = learned.seats }, 1) end)
end

local function launcherData(name)
    return name ~= nil and (LAUNCHERS[name] or known().launchers[name]) or nil
end

-- A new part comes with the flat game's own field of view and depth in its materials. Entry.lua takes that away every
-- 30 ticks, which shows as a jump: here at once.
local function fixDepth(comp)
    pcall(function() uevrUtils.fixMeshFOV(comp, "ForegroundFOVEnabled", 0.0, false, false, false) end)
end

-- the launcher in the hand: the same mesh and materials, no animation, no round
local function buildLauncher(real)
    local comp = nil
    local ok, err = pcall(function()
        local pawn = uevr.api:get_local_pawn(0)
        comp = uevr.api:add_component_by_class(pawn, uevrUtils.get_class("Class /Script/Engine.SkeletalMeshComponent"))
        local mesh = real.SkeletalMesh or real.SkinnedAsset
        if comp.SetSkinnedAssetAndUpdate ~= nil then comp:SetSkinnedAssetAndUpdate(mesh, true) else comp:SetSkeletalMesh(mesh, true) end
        comp:SetCollisionEnabled(0)
        for i = 0, comp:GetNumMaterials() - 1 do
            local mat = real:GetMaterial(i)
            if mat ~= nil then comp:SetMaterial(i, mat) end
        end
        for _, b in ipairs(ROUND_BONES) do
            if comp:GetBoneIndex(fname(b)) >= 0 then comp:HideBoneByName(fname(b), 0) end
        end
        comp:SetHiddenInGame(false, false)
    end)
    if ok then return comp end
    log("launcher copy: %s", tostring(err))
    if comp ~= nil then pcall(function() comp:K2_DestroyComponent(comp) end) end
    return nil
end

local function showLauncher(on)
    if cur.kind == "launcher" and cur.real ~= nil then
        pcall(function() if alive(cur.real) then cur.real:SetHiddenInGame(not on, false) end end)
    end
end

-- the scope code leaves a sight alone until it is on the gun (gamestate.lua)
local function setPending(comp) gameState.pendingPartAddr = addrOf(comp) end

local function lockFingers(on)
    if on then
        inputLocked = true
        if not hands.isInputLocked(Handed.Left) then hands.setInputLocked(Handed.Left, true) end
    elseif inputLocked then
        inputLocked = false
        hands.setInputLocked(Handed.Left, false)
    end
end

local function handBack(now)
    pcall(function()
        if now then hands.attachHandToController(Handed.Left)
        else hands.attachHandToControllerBlended(Handed.Left, HAND_BACK_S) end
    end)
    if cur ~= nil then cur.handOn = false end
end

-- the part in the VR hand, as the game's hand has it
local function toHand()
    local mesh = hands.getHandComponent(Handed.Left)
    if mesh == nil then return false end
    cur.copy:K2_AttachToComponent(mesh, fname("jnt_l_hand"), 2, 2, 2, false)
    setRelative(cur.copy, cur.held)
    return true
end

-- The game's camera hangs on the arms' jnt_camera, which the attach animation moves - run out at 15x it swings the view.
-- In Hands mode the headset follows it (not with IK arms): parked on the body meanwhile, as for a throw.
local function holdView()
    viewEndAt = nil
    if view ~= nil or hands.isIKMode() then return end
    local ok, v = pcall(function() return require("stalker2.physical_throw").holdView() end)
    if ok then view = v else log("camera: %s", tostring(v)) end
end

local function releaseView(immediate)
    viewEndAt = nil
    if view == nil then return end
    local v = view
    view = nil
    pcall(function() require("stalker2.physical_throw").releaseView(v, immediate) end)
end

-- The right hand hangs on the gun rig's hand bone, and the attach animation takes that off the grip: up to 3 cm at its very
-- first frame, and again while the gun goes back to idle. Meanwhile the hand is on the gun's body (jnt_offset, the bone's
-- parent), where it was on the idle gun. (Same as the shell by shell reload in ptm_manual_reload.lua.)
local function handInBody(wm)
    local bone = Config.weaponSocketName
    if type(bone) ~= "string" or bone == "" or bone == "jnt_offset" then return nil end
    if not wm:DoesSocketExist(fname(bone)) or not wm:DoesSocketExist(fname("jnt_offset")) then return nil end
    return relative(socketIn(wm, bone, 2), socketIn(wm, "jnt_offset", 2))
end

local function gunMontage(wm)
    local ai = wm.AnimScriptInstance
    return ai ~= nil and ai:GetCurrentActiveMontage() or nil
end

local function noteRest()
    if cur ~= nil or handPin ~= nil or still ~= nil then return end
    local now = os.clock()
    if quietSince == nil or now - quietSince < REST_QUIET_S or (rest ~= nil and now - rest.at < REST_EVERY_S) then return end
    local _, wm = heldGun()
    if wm == nil or wm.SkeletalMesh == nil or gunMontage(wm) ~= nil then return end
    rest = { wm = addrOf(wm), rig = addrOf(wm.SkeletalMesh), at = os.clock(), hand = handInBody(wm) }
end

-- The gun's bones stand still (bNoSkeletonUpdate); its montage's clock does too
local function holdGun(wm)
    local a, rig = addrOf(wm), addrOf(wm.SkeletalMesh)
    if still ~= nil and still.wm == a and still.rig == rig then still.quietAt = nil return end
    wm.bNoSkeletonUpdate = true
    still = { wm = a, rig = rig, since = os.clock() }
end

local function letGunGo(wm, why)
    local s = still
    still = nil
    if s == nil or wm == nil or addrOf(wm) ~= s.wm then return end
    pcall(function()
        -- putting away / drawing stood still with the gun and would be played now (never a fitting or a magazine: those
        -- are the game's when they come here)
        local m = gunMontage(wm)
        if m ~= nil and string.find(string.lower(m:get_fname():to_string()), "equip", 1, true) then
            wm.AnimScriptInstance:Montage_Stop(0.0, m)
        end
    end)
    wm.bNoSkeletonUpdate = false
    log("gun held still for %.2f s (%s)", os.clock() - s.since, why)
end

-- every frame while it is held
local function stillTick()
    local _, wm = heldGun()
    if wm == nil then return end -- (put away: the component can come back with the next gun, still held)
    if addrOf(wm) ~= still.wm or addrOf(wm.SkeletalMesh) ~= still.rig then
        if addrOf(wm) == still.wm then
            wm.bNoSkeletonUpdate = false -- the same component with another gun
            still = nil
        elseif addrOf(wm.SkeletalMesh) == still.rig and playing == "equip" then
            -- the same gun, made anew: no pose to hold yet, so its animation goes instead
            local m = gunMontage(wm)
            if m ~= nil then wm.AnimScriptInstance:Montage_Stop(0.0, m) end
            log("gun made anew while it was held, its animation stopped")
            still = nil
        else
            still = nil
        end
        return
    end
    local now = os.clock()
    if cur ~= nil then
        still.fitted, still.quietAt = true, nil
        return
    end
    if playing == "equip" and now - still.since < HOLD_MAX_S then still.quietAt = nil return end
    if playing ~= nil then return letGunGo(wm, "another animation") end
    still.quietAt = still.quietAt or now
    if now - still.quietAt >= (still.fitted and HOLD_AFTER_S or HOLD_GAP_S) then letGunGo(wm, still.fitted and "fitted" or "over") end
end

local function attachPinned(wm)
    local T = handPin.body ~= nil and compose(handPin.T, handPin.body) or handPin.T
    local p, y, r = quat.toRotator(T.q)
    local t = T.t
    hands.attachHandToMesh(Handed.Right, wm, handPin.body ~= nil and "None" or "jnt_offset", { p, y, r }, { t.x, t.y, t.z })
end

local function pinHand(wm)
    local ok, err = pcall(function()
        local a, rig = addrOf(wm), addrOf(wm.SkeletalMesh)
        if handPin ~= nil and handPin.wm == a and handPin.rig == rig then handPin.since = nil return end
        local hand = rest ~= nil and rest.wm == a and rest.rig == rig and rest.hand or handInBody(wm)
        if hand == nil then return end
        local l, r = Config.weaponHandLocation or {}, Config.weaponHandRotation or {}
        local grip = { q = quat.fromRotator(r[1] or 0, r[2] or 0, r[3] or 0), t = { x = l[1] or 0, y = l[2] or 0, z = l[3] or 0 } }
        handPin = { wm = a, rig = rig, hand = hand, T = compose(grip, hand) }
        attachPinned(wm)
    end)
    if not ok then log("right hand not pinned: %s", tostring(err)) end
end

M.playSound = playPath

-- for fire_switch.lua: a short animation of the gun is to leave the hand where it is
-- body: jnt_offset in the gun's component; the hand hangs on the component then (IK Arms, see still_gun.lua)
function M.pinRightHand(wm, seconds, body)
    pinHand(wm)
    if handPin == nil then return end
    handPin.keepUntil = os.clock() + seconds
    if body ~= nil and handPin.body == nil then
        handPin.body = body
        attachPinned(wm)
    end
end

local function unpinHand(wm)
    handPin = nil
    hands.attachHandToMesh(Handed.Right, wm, Config.weaponSocketName, Config.weaponHandRotation, Config.weaponHandLocation)
end

-- every frame while it is pinned
local function pinTick()
    local arms, wm = heldGun()
    if wm == nil or addrOf(wm) ~= handPin.wm or addrOf(wm.SkeletalMesh) ~= handPin.rig then
        handPin = nil -- another weapon: Entry.lua has put the hand on it
        return
    end
    if cur ~= nil then
        -- Entry.lua puts the hand back on the bone at the end of any montage
        local glove = not hands.isIKMode() and hands.getHandComponent(Handed.Right) or nil
        if glove == nil or glove.AttachSocketName:to_string() ~= "jnt_offset" then attachPinned(wm) end
        return
    end
    if still ~= nil then return end -- (the bone stands still with the gun)
    if handPin.keepUntil ~= nil and os.clock() < handPin.keepUntil then
        handPin.since = nil
        return
    end
    handPin.since = handPin.since or os.clock()
    local ai = arms ~= nil and arms.AnimScriptInstance or nil
    local busy = ai ~= nil and ai:GetCurrentActiveMontage() ~= nil -- a reload, a shot ...: as it always was
    local now = handInBody(wm)
    local off = now ~= nil and relative(now, handPin.hand) or nil
    local back = off == nil or (gunMontage(wm) == nil and length(off.t) < PIN_NEAR_CM and angleOf(off.q) < PIN_NEAR_DEG)
    if back or busy or os.clock() - handPin.since > PIN_MAX_S then
        log("right hand back on its bone after %.2f s, %.1f cm off", os.clock() - handPin.since, off ~= nil and length(off.t) or -1)
        unpinHand(wm)
    else
        local glove = not hands.isIKMode() and hands.getHandComponent(Handed.Right) or nil
        if glove == nil or glove.AttachSocketName:to_string() ~= "jnt_offset" then attachPinned(wm) end
    end
end

-- ---------------------------------------------------------------------------------------
-- Ways out
-- ---------------------------------------------------------------------------------------
local function release()
    lockFingers(false)
    if view ~= nil then viewEndAt = os.clock() + VIEW_SETTLE_S end
    gameState.pendingPartAddr = nil
    gameState.leftHandFitting = false
    cur = nil
end

local function resumeGun(toEnd)
    pcall(function()
        if addrOf(cur.wm) ~= cur.wmAddr then return end
        local ai = cur.wm.AnimScriptInstance
        local m = ai ~= nil and ai:GetCurrentActiveMontage() or nil
        if m ~= nil and string.find(string.lower(m:get_fname():to_string()), "attach", 1, true) then
            if toEnd then
                ai:Montage_Stop(0.0, m) -- straight to idle: its last pose is up to 8 degrees off that
            else
                local at = cur.arms.AnimScriptInstance:Montage_GetPosition(cur.m)
                if at > 0 then ai:Montage_SetPosition(m, at) end
            end
        end
        cur.wm.bPauseAnims = false
    end)
end

local function resumeArms(rate)
    pcall(function()
        cur.arms.bPauseAnims = false
        cur.arms.GlobalAnimRateScale = rate
    end)
end

-- the copy, unless the game has already taken it away
local function dropCopy()
    showLauncher(true)
    if cur.copy == nil then return end
    pcall(function()
        if alive(cur.copy) then cur.copy:K2_DestroyComponent(cur.copy) end
    end)
    cur.copy = nil
end

-- the game does the rest: from wherever the part is
local function finish(why)
    if cur == nil or cur.phase == "finish" then return end
    log("%s: %s", cur.name, why)
    lastText = why
    if cur.handOn or cur.phase ~= "seat" then handBack(false) end
    cur.phase, cur.finishAt = "finish", os.clock()
    pace = { from = os.clock(), worst = 0 }
    lockFingers(false)
    pcall(hands.updateAnimationState, Handed.Left)
    resumeArms(FINISH_RATE)
end

-- touch = false: the objects may be gone or belong to something else by now
local function drop(why, touch)
    if cur == nil then return end
    log("%s: dropped, %s", cur.name, why)
    lastText = why
    if touch then
        resumeArms(1.0)
        resumeGun(true)
        dropCopy()
    end
    handBack(true)
    release()
    pcall(hands.updateAnimationState, Handed.Left)
end

-- the part was not found: the game's animation goes on as it would without this module
local function giveUp(why)
    log("%s: left to the game, %s", cur.name, why)
    lastText = "left to the game: " .. why
    pcall(function() if alive(cur.copy) then cur.copy:SetHiddenInGame(false, false) end end)
    resumeArms(1.0)
    resumeGun(false)
    release()
    if M.onGiveUp ~= nil then pcall(M.onGiveUp) end
end

-- ---------------------------------------------------------------------------------------
-- Start (Entry.lua, montage change). true = taken over
-- ---------------------------------------------------------------------------------------
local function start(montage, name)
    local kind = M.kindOf(name)
    if kind == nil or montage == nil or not M.enabled() then return false end
    if gameState.isDetectorEquipped then log("%s: detector in the left hand, left to the game", name) return false end
    local arms, wm = heldGun()
    if arms == nil or wm == nil or arms.AnimScriptInstance == nil then return false end
    if cur ~= nil then drop("another part", true) end
    cur = { phase = "catch", kind = kind, name = name, m = montage, mAddr = addrOf(montage), at = os.clock(),
            arms = arms, armsAddr = addrOf(arms), wm = wm, wmAddr = addrOf(wm), rig = addrOf(wm.SkeletalMesh) }
    if kind == "launcher" then
        local real, mesh = findLauncher(wm)
        if real ~= nil and launcherData(mesh) == nil then
            log("%s: %s is new, the game's animation is watched to learn its grip", name, mesh)
            learning = { real = real, realAddr = addrOf(real), mesh = mesh, wm = wm, wmAddr = cur.wmAddr, arms = arms,
                m = montage, mAddr = cur.mAddr, samples = {}, fingers = {} }
            cur = nil
            return false
        end
    else
        cur.real = findReal(wm, kind, nil)
        setPending(cur.real)
    end
    wm.bPauseAnims = true
    holdGun(wm)
    pinHand(wm)
    arms.GlobalAnimRateScale = LEARN_RATE
    endWanted, trigLatch, dpadWas = nil, true, DPAD -- what is still pressed from the selector does not count
    gameState.leftHandFitting = true
    if gameState.isTwoHanding then
        gameState.isTwoHanding = false
        TwoHandedStateActive = false
    end
    hands.attachHandToController(Handed.Left)
    hands.setHoldingAttachment(Handed.Left, false)
    hands.updateAnimationState(Handed.Left)
    lockFingers(true)
    pump.hookNotifies()
    holdView()
    log("%s: %s for the left hand", name, kind)
    return true
end

function M.onMontage(montage, name)
    seen = addrOf(montage)
    if early ~= nil and early.addr == seen then return early.taken and cur ~= nil end
    local ok, taken = pcall(start, montage, name)
    if ok then return taken == true end
    log("start: %s", tostring(taken))
    if cur ~= nil then pcall(drop, "error", true) end
    return false
end

-- ---------------------------------------------------------------------------------------
-- Per engine tick
-- ---------------------------------------------------------------------------------------
local function readFingers()
    local out = {}
    for _, b in ipairs(learn.leftFingerBones) do
        local p, y, r = quat.toRotator(socketIn(cur.arms, b, 3).q)
        out[b] = { p, y, r }
    end
    return out
end

-- The menu's correction of a part's grip: adjust[key] = { x, y, z (cm, the hand's axes), pitch, yaw, roll (about the
-- part's own origin), curl (degrees, the four fingers' first two joints) }
local function adjusted()
    local a = known().adjust[cur.key]
    cur.held, cur.fingers = cur.baseHeld, cur.baseFingers
    if a == nil then return end
    local T = compose({ q = quat.fromRotator(a.pitch or 0, a.yaw or 0, a.roll or 0), t = { x = 0, y = 0, z = 0 } }, cur.baseHeld)
    cur.held = { q = T.q, t = { x = T.t.x + (a.x or 0), y = T.t.y + (a.y or 0), z = T.t.z + (a.z or 0) } }
    if (a.curl or 0) ~= 0 then
        cur.fingers = {}
        for b, v in pairs(cur.baseFingers) do
            local bends = not string.find(b, "thumb", 1, true) and not string.find(b, "_03", 1, true)
            cur.fingers[b] = { v[1], v[2] + (bends and a.curl or 0), v[3] }
        end
    end
end

local function catchLauncher()
    local real, mesh = findLauncher(cur.wm)
    local data = launcherData(mesh)
    if real == nil or data == nil then
        if os.clock() - cur.at > 0.3 then giveUp("launcher " .. tostring(mesh) .. " not found or not known") end
        return
    end
    cur.real, cur.realAddr, cur.mesh = real, addrOf(real), mesh
    fixDepth(real) -- (the copy gets the same materials)
    cur.copy = buildLauncher(real)
    if cur.copy == nil then return giveUp("no copy of the launcher") end
    showLauncher(false)
    cur.socket = real.AttachSocketName:to_string()
    -- where it sits differs from gun to gun: measured after the first fitting (finishTick)
    cur.seatKey = mesh .. "|" .. string.lower(cur.wm.SkeletalMesh:get_fname():to_string())
    cur.seat = compose(known().seats[cur.seatKey] or data.seat, fromLocRot(real.RelativeLocation, real.RelativeRotation))
    cur.key, cur.baseHeld, cur.baseFingers = mesh, data.grip, data.fingers
    adjusted()
    if not toHand() then
        dropCopy()
        return giveUp("no left hand")
    end
    cur.arms.bPauseAnims = true
    cur.arms.GlobalAnimRateScale = 1.0
    cur.phase, cur.heldAt = "hold", os.clock()
    pcall(hands.setHandPose, Handed.Left, cur.fingers)
    haptic(Handed.Left, 0.03, 0.4)
    log("in hand: %s, seat %s", mesh, cur.socket)
end

-- The part is in the hand, as the game holds it: the arms stop here
local function partInHand(how)
    cur.baseHeld, cur.baseFingers = cur.held, cur.fingers
    adjusted()
    if not toHand() then return giveUp("no left hand") end
    cur.copy:SetHiddenInGame(false, false)
    cur.arms.bPauseAnims = true
    cur.arms.GlobalAnimRateScale = 1.0
    cur.phase, cur.heldAt = "hold", os.clock()
    pcall(hands.setHandPose, Handed.Left, cur.fingers)
    haptic(Handed.Left, 0.03, 0.4)
    log("in hand after %.0f ms (%s): %.1f %.1f %.1f, seat %s", (os.clock() - cur.at) * 1000, how,
        cur.held.t.x, cur.held.t.y, cur.held.t.z, cur.socket)
end

-- once a frame, before it is drawn: the game's copy is never seen where the game has it
local function catchTick()
    if cur.kind == "launcher" then return catchLauncher() end
    local ai = cur.arms.AnimScriptInstance
    local pos = ai:Montage_GetPosition(cur.m)
    if cur.copy == nil then
        local copy = findCopy(cur.arms)
        if copy ~= nil then
            local real = findReal(cur.wm, cur.kind, addrOf(copy.StaticMesh))
            if real ~= nil then
                cur.copy, cur.real, cur.meshAddr = copy, real, addrOf(copy.StaticMesh)
                cur.socket = real.AttachSocketName:to_string()
                cur.seat = fromLocRot(real.RelativeLocation, real.RelativeRotation) -- in the socket
                cur.onJoint = fromLocRot(copy.RelativeLocation, copy.RelativeRotation) -- read before it is moved
                setPending(real)
                fixDepth(real)
                fixDepth(copy)
                cur.key = string.lower(cur.name) .. "|" .. string.lower(copy.StaticMesh:get_fname():to_string())
                local part = known().parts[cur.key]
                if part ~= nil then
                    cur.held, cur.fingers = part.held, part.fingers
                    return partInHand("known")
                end
                copy:SetHiddenInGame(true, false) -- until the game's hand has it
            end
        end
    end
    if cur.copy ~= nil then
        local held = compose(cur.onJoint, relative(socketIn(cur.arms, "jnt_l_weapon", 2), socketIn(cur.arms, "jnt_l_hand", 2)))
        local steady = false
        if cur.held ~= nil then
            local d = relative(held, cur.held)
            steady = length(d.t) < STEADY_CM and angleOf(d.q) < STEADY_DEG
        end
        cur.held = held
        if (pos >= LEARN_FROM_S and steady) or pos >= LEARN_TO_S then
            cur.fingers = readFingers()
            if cur.kind == "silencer" and known().parts[cur.key] == nil and known().adjust[cur.key] == nil then
                local a = {}
                for k, v in pairs(SILENCER_ADJUST) do a[k] = v end
                known().adjust[cur.key] = a
            end
            known().parts[cur.key] = { held = held, fingers = cur.fingers }
            saveKnown()
            partInHand(steady and "learned" or "not steady")
        end
    elseif pos >= LEARN_TO_S or os.clock() - cur.at > 2.0 then
        giveUp("part not found")
    end
end

-- the game shows the real part at some point of the run out: from then on the copy is one too many
local function hideCopyWhenShown()
    if cur.copyHidden or cur.copy == nil or cur.kind == "launcher" then return end
    for _, c in ipairs(cur.wm.AttachChildren or {}) do
        local ok, shown = pcall(function() return isPart(c) and addrOf(c.StaticMesh) == cur.meshAddr and c.bHiddenInGame ~= true end)
        if ok and shown then
            cur.copyHidden = true
            fixDepth(c)
            pcall(function() if alive(cur.copy) then cur.copy:SetHiddenInGame(true, false) end end)
            return
        end
    end
end

local function finishTick()
    local ai = cur.arms.AnimScriptInstance
    local m = ai ~= nil and ai:GetCurrentActiveMontage() or nil
    local over = addrOf(m) ~= cur.mAddr
    if not over and os.clock() - cur.finishAt < FINISH_MAX_S then return end
    if cur.kind == "launcher" and cur.overAt == nil then
        if not over then log("%s: the game's animation did not end", cur.name) end
        -- the real one's own animation to its end; it is shown once it stands at its place
        cur.overAt = os.clock()
        resumeArms(1.0)
        resumeGun(true)
        pcall(function()
            local lai = cur.real.AnimScriptInstance
            local lm = lai ~= nil and lai:GetCurrentActiveMontage() or nil
            if lm ~= nil then lai:Montage_SetPosition(lm, lm:GetPlayLength() - 0.05) end
        end)
        return
    end
    if cur.kind == "launcher" then
        local d, turned, now = nil, 0, os.clock()
        pcall(function()
            local inReal = socketIn(cur.real, "jnt_offset", 2)
            local off = relative(compose(inReal, fromLocRot(cur.real.RelativeLocation, cur.real.RelativeRotation)), cur.seat)
            d, turned = length(off.t), angleOf(off.q)
            local lai = cur.real.AnimScriptInstance
            local still = lai ~= nil and lai:GetCurrentActiveMontage() == nil and cur.stood ~= nil
                and length(relative(inReal, cur.stood).t) < 0.02 and angleOf(relative(inReal, cur.stood).q) < 0.1
            if not still then cur.stood, cur.stoodAt = inReal, now end
        end)
        local near = d ~= nil and d <= 0.5 and turned <= 2
        local settled = cur.stood ~= nil and now - cur.stoodAt >= SEAT_STILL_S
        if not near and not settled and now - cur.overAt < 1.5 then return end
        if not near and settled and d ~= nil and d < 30 then
            known().seats[cur.seatKey] = cur.stood
            saveKnown()
            log("%s: its place on this gun noted (%.1f cm, %.0f deg from the expected one)", cur.seatKey, d, turned)
        end
        log("%s: real launcher %.1f cm from its place after %.2f s", cur.name, d or -1, os.clock() - cur.overAt)
        cur.copyHidden = true
        fixDepth(cur.real)
    else
        if not over then log("%s: the game's animation did not end", cur.name) end
        resumeArms(1.0)
        resumeGun(true)
    end
    hideCopyWhenShown()
    if not cur.copyHidden then log("%s: the game has not shown the part on the gun", cur.name) end
    dropCopy()
    release()
end

local function tick(inMenu)
    if cur == nil then return end
    local arms, wm = heldGun()
    if addrOf(arms) ~= cur.armsAddr then return drop("another body", false) end
    if wm == nil or addrOf(wm) ~= cur.wmAddr or addrOf(wm.SkeletalMesh) ~= cur.rig then return drop("another weapon", true) end
    cur.arms, cur.wm = arms, wm
    if cur.phase == "finish" then return finishTick() end
    local ai = arms.AnimScriptInstance
    if ai == nil or addrOf(ai:GetCurrentActiveMontage()) ~= cur.mAddr then return drop("the game stopped its animation", true) end
    if cur.phase == "catch" then return end -- (frame)
    if not alive(cur.copy) then return finish("the part is gone") end
    -- held still, whatever else sets these
    arms.bPauseAnims, wm.bPauseAnims = true, true
    if cur.phase ~= "seat" then -- (there the hand is free again)
        lockFingers(true)
        hands.setHandPose(Handed.Left, cur.fingers)
    end
    if cur.seated then return finish("fitted by hand") end
    if not inMenu then cur.menuShut = true -- (the selector itself may still be closing)
    elseif cur.menuShut then return finish("menu opened, fitted by the game") end
    if endWanted ~= nil and cur.phase ~= "seat" then return finish(endWanted .. ", fitted by the game") end
end

function M.tick(inMenu)
    if cur == nil then return end
    local ok, err = pcall(tick, inMenu)
    if not ok then
        log("tick: %s", tostring(err))
        if not pcall(drop, "error", true) then cur = nil end
    end
end

-- ---------------------------------------------------------------------------------------
-- Per frame, post-stereo view 0: hand, gun and part hold this frame's poses
-- ---------------------------------------------------------------------------------------
-- part at P (from its seat), the hand with it
local function place(P)
    cur.P = P
    setRelative(carrier, compose(cur.handOnPart, compose(P, cur.seat)))
end

-- from the hand onto the gun; the hand hangs on the part from now on
local function onGun(P)
    local anchor = hands.getHandAttachParent(Handed.Left)
    local comp = carrierComponent()
    if anchor == nil or comp == nil then return false end
    cur.handOnPart = relative(worldOf(anchor), worldOf(cur.copy))
    comp:K2_AttachToComponent(cur.wm, fname(cur.socket), 2, 2, 2, false)
    place(P)
    cur.copy:K2_AttachToComponent(comp, fname("None"), 2, 2, 2, false)
    setRelative(cur.copy, inverse(cur.handOnPart))
    return true
end

local function radius()
    if cur.kind == "sight" then return Config.fitPartsSightRadius or 3.0 end
    if cur.kind == "launcher" then return (Config.fitPartsRadius or 6.0) + 2.0 end
    return Config.fitPartsRadius or 6.0
end

local function backToHand()
    handBack(false)
    toHand()
    cur.phase, cur.away = "hold", false
    haptic(Handed.Left, 0.02, 0.3)
end

local function farFrom(a, b) return length({ x = a.x - b.x, y = a.y - b.y, z = a.z - b.z }) > LEAVE_CM end

local function frame()
    if cur.phase == "finish" then return hideCopyWhenShown() end
    if cur.phase == "catch" then return catchTick() end
    if cur.copy == nil or cur.seated then return end
    local now = os.clock()
    local seat = compose(cur.seat, worldOf(cur.wm, cur.socket))

    if cur.phase == "hold" then
        local P = relative(worldOf(cur.copy), seat)
        if cur.away ~= true then -- (after coming off the thread it has to be moved away first)
            if length(P.t) > radius() then cur.away = true end
        end
        if not cur.away or now - cur.heldAt < 0.2 or not M.catches(cur.kind, P, radius()) then return end
        if not onGun(P) then return end
        cur.from, cur.catchAt = P, now
        play("catch")
        haptic(Handed.Left, 0.04, 0.7)
        haptic(Handed.Right, 0.02, 0.4)
        if cur.kind == "silencer" then
            hands.attachHandToMeshBlended(Handed.Left, carrier, "None", { 0, 0, 0 }, { 0, 0, 0 }, CATCH_S)
            cur.handOn, cur.phase = true, "thread"
            cur.roll0, cur.turn, cur.ticks = rollOf(P.q), M.newTurn(), 0
            cur.ctrl, cur.ctrlAt = nil, nil
        elseif cur.kind == "launcher" then
            hands.attachHandToMeshBlended(Handed.Left, carrier, "None", { 0, 0, 0 }, { 0, 0, 0 }, CATCH_S)
            cur.handOn, cur.phase = true, "push"
            cur.ctrlAt = nil
        else
            cur.phase, cur.glide = "seat", { from = P, at = now }
            handBack(false)
            lockFingers(false)
        end
        return
    end

    if cur.phase == "thread" then
        local l, r = controllers.getControllerLocation(Handed.Left), controllers.getControllerRotation(Handed.Left)
        if l == nil or r == nil then return end
        local c = relative(fromLocRot(l, r), seat)
        if cur.ctrl ~= nil then
            M.addTurn(cur.turn, rollOf(quat.mul(c.q, quat.inv(cur.ctrl))))
        else
            cur.ctrlAt = c.t
        end
        cur.ctrl = c.q
        local need = Config.fitPartsTurn or 120
        local done = math.min(cur.turn.done / need, 1)
        local goal = { q = rollX(cur.roll0 + cur.turn.done * (cur.turn.dir or 1)), t = { x = THREAD_CM * (1 - done), y = 0, z = 0 } }
        local k = math.min(1, (now - cur.catchAt) / CATCH_S)
        place(k < 1 and blend(cur.from, goal, k) or goal)

        local n = math.floor(cur.turn.done / TICK_DEG)
        if n > cur.ticks then
            if cur.ticks % SCREW_EVERY_TICKS == 0 then play("turn") end
            cur.ticks = n
            haptic(Handed.Left, 0.015, 0.25 + 0.35 * done)
        end
        if done >= 1 then
            play("lock")
            haptic(Handed.Left, 0.06, 1.0)
            haptic(Handed.Right, 0.03, 0.5)
            cur.seated = true
            return
        end
        if farFrom(c.t, cur.ctrlAt) then backToHand() end
        return
    end

    if cur.phase == "push" then
        local l, r = controllers.getControllerLocation(Handed.Left), controllers.getControllerRotation(Handed.Left)
        if l == nil or r == nil then return end
        local c = relative(fromLocRot(l, r), seat)
        cur.ctrlAt = cur.ctrlAt or c.t
        local z = M.pushAt(cur.from.t.z, c.t.z - cur.ctrlAt.z)
        if z >= -PUSH_DONE_CM and now - cur.catchAt >= CATCH_S then z = 0 end
        local goal = { q = IDENT, t = { x = 0, y = 0, z = z } }
        local k = math.min(1, (now - cur.catchAt) / CATCH_S)
        place(k < 1 and blend(cur.from, goal, k) or goal)
        if z == 0 and k >= 1 then
            play("lock")
            local path, wm = (SOUNDS[cur.mesh] or SOUNDS.launcher).after, cur.wm
            later = { at = now + AFTER_S, fn = function() playPath(path, wm) end }
            haptic(Handed.Left, 0.08, 1.0)
            haptic(Handed.Right, 0.05, 0.7)
            cur.seated = true
        elseif farFrom(c.t, cur.ctrlAt) then
            backToHand()
        end
        return
    end

    if cur.phase == "seat" then
        local k = math.min(1, (now - cur.glide.at) / CATCH_S)
        place(blend(cur.glide.from, { q = IDENT, t = { x = 0, y = 0, z = 0 } }, k))
        if k >= 1 then
            play("lock")
            haptic(Handed.Left, 0.05, 1.0)
            haptic(Handed.Right, 0.03, 0.5)
            cur.seated = true
        end
    end
end

-- An unknown launcher, the game's own animation running: where it is in the gun rig's left hand
local function learnFrame()
    local L = learning
    local arms, wm = heldGun()
    if addrOf(wm) ~= L.wmAddr then learning = nil return end
    local ai = arms.AnimScriptInstance
    if ai ~= nil and addrOf(ai:GetCurrentActiveMontage()) == L.mAddr then
        if not alive(L.real) then learning = nil return end
        local bone, hand = worldOf(L.real, "jnt_offset"), worldOf(wm, "jnt_l_hand")
        L.last = socketIn(L.real, "jnt_offset", 2)
        local pos = ai:Montage_GetPosition(L.m)
        if pos > 0.1 then
            table.insert(L.samples, { at = pos, grip = relative(bone, hand) })
            cur = { arms = arms } -- (readFingers)
            L.fingers[#L.samples] = readFingers()
            cur = nil
        end
        return
    end
    learning = nil
    local a, b = M.steadyStretch(L.samples)
    if a == nil or L.last == nil then log("%s: no steady grip seen, not learned", L.mesh) return end
    local mid = math.floor((a + b) / 2)
    known().launchers[L.mesh] = { grip = L.samples[mid].grip, seat = L.last, fingers = L.fingers[mid] }
    saveKnown()
    log("%s: grip learned from %.2f-%.2f s, by hand from now on", L.mesh, L.samples[a].at, L.samples[b].at)
end

local function watchPace()
    local now = os.clock()
    if pace.last ~= nil then pace.worst = math.max(pace.worst, now - pace.last) end
    pace.last = now
    if now - pace.from > 1.5 then
        log("longest frame in the 1.5 s after fitting: %.0f ms", pace.worst * 1000)
        pace = nil
    end
end

-- Entry.lua hears of a new montage a tick later, with one frame drawn in between: looked for here as well
local function watchMontage()
    local pawn = uevr.api:get_local_pawn(0)
    local montage = pawn ~= nil and pawn.GetCurrentMontage ~= nil and pawn:GetCurrentMontage() or nil
    local a = addrOf(montage)
    if a == nil then
        quietSince = quietSince or os.clock()
        noteRest()
    else
        quietSince = nil
    end
    if a == seen and (a == nil) == (playing == nil) then return end
    local again = a == seen -- (Entry.lua's callback was first: only what is playing is missing)
    seen = a
    if not again then early = nil end
    if a == nil then playing = nil return end
    local name = montage:get_fname():to_string()
    local lower = string.lower(name)
    playing = M.kindOf(name) ~= nil and "fit" or string.find(lower, "equip", 1, true) and "equip" or "other"
    if again then return end
    if string.find(lower, "unequip", 1, true) and M.enabled() and not swapSpeed.isArmed() then
        local _, wm = heldGun()
        if wm ~= nil and wm.SkeletalMesh ~= nil then
            holdGun(wm)
            local ago = dpadAt ~= nil and os.clock() - dpadAt or nil
            if ago ~= nil and ago < DPAD_RECENT_S then swapSpeed.armPart() end
            log("%s: gun held still (d-pad %s)", name, ago ~= nil and string.format("%.1f s ago", ago) or "not used")
        end
    end
    if playing ~= "fit" then return end
    early = { addr = a, taken = false }
    local ok, taken = pcall(start, montage, name)
    early.taken = ok and taken == true
    if not ok then
        log("start: %s", tostring(taken))
        if cur ~= nil then pcall(drop, "error", true) end
    end
end

uevrUtils.registerPostCalculateStereoViewCallback(function(device, view_index)
    if view_index ~= 0 then return end
    if Config.fitPartsByHand ~= false then pcall(watchMontage) end
    if still ~= nil then
        local okS, errS = pcall(stillTick)
        if not okS then
            log("holding the gun: %s", tostring(errS))
            pcall(function()
                local _, wm = heldGun()
                if wm ~= nil then wm.bNoSkeletonUpdate = false end
            end)
            still = nil
        end
    end
    if handPin ~= nil then
        local okP, errP = pcall(pinTick)
        if not okP then
            log("right hand: %s", tostring(errP))
            handPin = nil
        end
    end
    if later ~= nil and os.clock() >= later.at then
        local fn = later.fn
        later = nil
        pcall(fn)
    end
    if viewEndAt ~= nil and os.clock() >= viewEndAt then releaseView(false) end
    if pace ~= nil then watchPace() end
    if learning ~= nil then
        local okL, errL = pcall(learnFrame)
        if not okL then
            log("learning: %s", tostring(errL))
            learning, cur = nil, nil
        end
    end
    if cur == nil then return end
    local ok, err = pcall(frame)
    if not ok then
        log("frame: %s", tostring(err))
        if not pcall(finish, "error") then pcall(drop, "error", true) end
    end
end)

-- ---------------------------------------------------------------------------------------
-- Input, before the manual reload reads it. The part stays in the hand without a button. The trigger or the d-pad (the
-- selector, a weapon slot) lets the game fit it at once: a fight does not wait for a silencer.
-- ---------------------------------------------------------------------------------------
function M.on_xinput(state, user_index)
    if state == nil or (user_index or 0) ~= 0 then return end
    local pad = state.Gamepad
    if (pad.wButtons & DPAD) ~= 0 then dpadAt = os.clock() end
    if cur == nil and not trigLatch and not gripWas then return end
    local pull = (pad.bRightTrigger or 0) > TRIGGER_RAW
    local grip = (pad.wButtons & LEFT_GRIP) ~= 0
    if cur ~= nil then
        local dpad = pad.wButtons & DPAD
        if cur.phase ~= "catch" and cur.phase ~= "finish" then
            -- (not while the UEVR menu is open: the grip is being set there)
            local menu = uevr.params.functions.is_drawing_ui ~= nil and uevr.params.functions.is_drawing_ui()
            if pull and not trigLatch and not menu then endWanted = "trigger" end
            if (dpad & ~dpadWas) ~= 0 and not menu then endWanted = "d-pad" end
        end
        dpadWas = dpad
        trigLatch = pull
        gripWas = grip
    else
        -- what is still held from the fitting does not fire / take hold: let go first
        trigLatch = trigLatch and pull
        gripWas = gripWas and grip
    end
    if trigLatch then pad.bRightTrigger = 0 end
    if gripWas then pad.wButtons = pad.wButtons & ~LEFT_GRIP end
end

-- ---------------------------------------------------------------------------------------
-- Level change / script reset / menu
-- ---------------------------------------------------------------------------------------
function M.onLevelChange()
    -- old-world objects: forget, never touch
    carrier, cur, endWanted, learning, later, view, viewEndAt = nil, nil, nil, nil, nil, nil, nil
    seen, early, rest, handPin = nil, nil, nil, nil
    still, playing, quietSince = nil, nil, nil
    gameState.pendingPartAddr = nil
    gameState.leftHandFitting = false
    pcall(lockFingers, false)
end

-- Entry.lua's menu: the grip of the part that is in the hand
local GRIP_SLIDERS = {
    { "x", "Grip X (cm)", 30 }, { "y", "Grip Y (cm)", 30 }, { "z", "Grip Z (cm)", 30 },
    { "pitch", "Grip Pitch", 180 }, { "yaw", "Grip Yaw", 180 }, { "roll", "Grip Roll", 180 }, { "curl", "Finger Curl", 90 },
}
local gripDirty = false
function M.drawGripTuning()
    if cur == nil or cur.phase ~= "hold" or cur.key == nil then
        if gripDirty then
            gripDirty = false
            saveKnown()
        end
        imgui.text("  Grip: pick a part in the selector and hold it, its grip can be set here then")
        return
    end
    imgui.text("  Grip of " .. cur.key)
    local a, changed = known().adjust[cur.key] or {}, false
    for _, s in ipairs(GRIP_SLIDERS) do
        local c, v = imgui.slider_float("  " .. s[2] .. "##fitgrip", a[s[1]] or 0.0, -s[3], s[3])
        if c then a[s[1]], changed = v, true end
    end
    if imgui.button("Reset this grip##fitgrip") then a, changed = nil, true end
    if changed then
        known().adjust[cur.key] = a
        gripDirty = true
        adjusted()
        pcall(setRelative, cur.copy, cur.held)
    end
    if gripDirty and imgui.button("Save this grip##fitgrip") then
        gripDirty = false
        saveKnown()
        log("grip saved: %s", cur.key)
    end
end

function M.statusText()
    if not M.enabled() then return "off" end
    if cur == nil then return "last: " .. lastText end
    return string.format("%s, %s%s", cur.kind, cur.phase,
        cur.phase == "thread" and string.format(" %.0f / %.0f deg", cur.turn.done, Config.fitPartsTurn or 120) or "")
end

uevr.params.sdk.callbacks.on_script_reset(function()
    pcall(function()
        releaseView(true)
        if cur ~= nil then drop("script reset", true) end
        if still ~= nil then
            local _, wm = heldGun()
            letGunGo(wm, "script reset")
        end
        if handPin ~= nil then
            local _, wm = heldGun()
            if wm ~= nil and addrOf(wm) == handPin.wm then unpinHand(wm) end
        end
        if alive(carrier) then uevrUtils.detachAndDestroyComponent(carrier, false, false) end
    end)
end)

return M
