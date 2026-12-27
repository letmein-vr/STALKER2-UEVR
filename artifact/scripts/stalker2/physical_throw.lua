-- Physical throws for grenades and bolts (2026-10-12; method from the Hellraiser profile's throwables.lua).
--
-- While a grenade (F1 / RGD-5) or the bolt is equipped and the option is on:
--   * the throwing hand's trigger (Right Trigger right-handed, Left Trigger left-handed) is kept from the game while
--     it is held (no aiming arc, no throw);
--   * the player swings the hand and lets go of the trigger: the hand's velocity at the release (relative to the
--     head, so walking / turning does not count) becomes the throw. The trigger is then pressed for the game until
--     its throw montage runs (sped up, so the delay is short) and the game spawns its own projectile;
--   * the spawned projectile is moved to where the throw has got to and given the swing's velocity.
-- A release with the hand (almost) still throws nothing - that is the way to change your mind.
-- The throwing hand's grip (the game's underarm / weak throw) works the same way: hold it, swing, let go.
--
-- 2026-12-06 rework (review of the "grenades have issues, bolts are fine" report):
--   * the game refuses a throw while it plays an equip / throw montage (every grenade is re-equipped after a throw,
--     the bolt is not). Releases that land in such a montage are QUEUED (velocity kept, trigger held back) and sent
--     when it clears - bounded by queueMaxS, never fired after the cap - and the animation stays sped up through
--     the throw and the next equip (cap RATE_MAX_S), so the window is short;
--   * a grenade drawn from the chest (grip gesture) and thrown in one motion: the grip release is the throw, queued
--     until the grenade is in hand (drawQueueMaxS);
--   * the trigger press for the game is held until the game's throw montage has run TAP_MIN_S (was 3 polls);
--   * trigger hysteresis; gesture keys that zero the analog values (stalker2/gesturekeys.lua) are not a release;
--   * a swing whose fastest motion points backward is not thrown; snap turns are dropped from the samples;
--   * the projectile must be ours (owner / instigator, else close to the head); class lookups are cached;
--   * velocity forced for forceHoldS after the launch (the game ADDS its own impulse a tick or two later);
--   * a copy of the held item flies from the hand along the throw until the real projectile takes its place.
--
-- 2026-12-15 (a player's test log):
--   * every trace here had silently failed (uevrUtils.getLineTraceHitResult threw on uevrUtils.vector() arguments,
--     fixed in the library): the flight never stopped at the ground, so a short throw put the real grenade under the
--     terrain. The flight now bounces off what it hits (restitution / friction) and comes to rest on the floor; the
--     real projectile takes over at the copy's exact place and velocity, so it rolls on from there;
--   * the animation speed-up is now throwAnimRate (default 3): at ~20x the game never spawned the underarm grenade
--     (0 of 14) and dropped a quarter of the overarm ones; at 1x and 3x every throw came out. 20x saved only ~0.1 s;
--   * the copy tumbles (spinDegS) and the real projectile keeps that spin instead of having it zeroed;
--   * the grenade in the hand is hidden from the release until the game has thrown it (hideHeldItem), so it leaves
--     the hand at once instead of staying there while its copy flies.
--
-- Game facts (MCP, 2026-10-12):
--   * thrown objects are native actors spawned by the throw montage: Class /Script/Stalker2.Grenade (root
--     StaticMeshComponent, GrenadeExplosionComponent, TimeToExplosion) and Class /Script/Stalker2.Bolt
--     (BoltComponent); spawned as BP_Grenade_C / BP_Bolt_C, physics bodies.
--   * the throw input is native on the pawn (Class /Script/Stalker2.PC); on the pad RT = strong throw, LT = weak /
--     underarm throw. stalker2/gamepad.lua turns the right grip (RB) into LT afterwards; while a throwable is held
--     it takes LT only from this module (_G.physicalThrowWeakLT).
--   * native classes: no Blueprint BeginPlay to hook, and freshly spawned actors are invisible to
--     get_objects_by_class. The projectile is found with SphereOverlapActors (class filter) around the hand,
--     against a baseline taken when the press for the game starts.
require("Config.CONFIG")
local controllers = require("libs/controllers")
local uevrUtils   = require("libs/uevr_utils")
local plugin      = require("libs/core/plugin")   -- TArray-capable engine calls (SphereOverlapActors)
local mc          = require("gestures.motioncontrollergestures")
local okHaptics, haptics    = pcall(require, "stalker2.haptics")
local okKeys, gestureKeys   = pcall(require, "stalker2.gesturekeys")
local okHandsLib, handsLib  = pcall(require, "libs/hands") -- the same instance Entry uses

local M = {}

local TRIGGER_ARM       = 150     -- 0..255: the trigger counts as held above this ...
local TRIGGER_RELEASE   = 60      -- ... and as let go below this (hysteresis)
local RIGHT_GRIP_BUTTON = 0x0200  -- XINPUT_GAMEPAD_RIGHT_SHOULDER
local LEFT_GRIP_BUTTON  = 0x0100  -- XINPUT_GAMEPAD_LEFT_SHOULDER
local TAP_MAX_HOLD      = 0.35    -- seconds: hard cap on the injected press
local SAMPLE_WINDOW_S   = 0.05    -- hand velocity = motion over this window
local PEAK_WINDOW_S     = 0.12    -- the fastest windowed velocity this long before the release counts
local AVERAGE_WINDOW_S  = 0.04    -- velocities this close to the peak are averaged
local SPAWN_WAIT_S      = 2.0     -- give up looking for the projectile this long after the press started
local SEARCH_RADIUS     = 250.0   -- cm around the throwing hand
local CATCHUP_MAX_S     = 0.15    -- without the flying copy: never start further along the path than this (+ queue)
local RATE_MAX_S        = 1.5     -- unconditional restore deadline for the animation speed
local HOLD_S            = 0.2     -- after the forced window: put ours back if the game writes its own
local GRAVITY_Z         = -980.0
local TICK_STALE_S      = 0.25    -- no gameplay tick for this long (menu, pause): input passes through
local STABILIZE_AFTER_S = 0.6     -- camera stays held this long after the projectile was launched
local STABILIZE_MAX_S   = 3.0     -- unconditional end of the camera window
local EQUIP_LATCH_S     = 1.5     -- "a throwable is equipped" stays true this long after a throw (item swap gap)
local YAW_JUMP_DEG      = 20.0    -- head yaw change in one tick above this = snap turn: samples dropped
local CLASS_RETRY_S     = 30.0    -- a missed class lookup is retried at most this often (find misses cost ~400 ms)
local DRAW_NOTE_MAX_S   = 5.0     -- a chest draw counts for a grip release this long
local READY_WAIT_S      = 3.0     -- "next item ready" tick: give up after this
local OURS_MAX_DIST     = 150.0   -- cm: an unowned projectile must be this close to the head / hand to be ours
local FLIGHT_MAX_S      = 3.0
local PROXY_BOUNDS_CM   = 30.0
-- the flight (the copy's path, and where the real projectile starts) off the world's surfaces
local BOUNCE_RESTITUTION = 0.3    -- share of the speed into the surface kept (bounced back)
local BOUNCE_FRICTION    = 0.6    -- share of the speed along the surface kept
local REST_SPEED         = 60.0   -- cm/s: slower than this after hitting a floor = lying still
local MAX_BOUNCES        = 6
local ITEM_RADIUS        = 4.0    -- cm: the item is kept this far off the surface it hit
local FIRST_HIT_MIN_CM   = 6.0    -- the first trace from the hand ignores hits closer than this (the hand / item)
local HELD_SHOW_AFTER_S  = 0.25   -- the hidden held item is shown again this long after the launch (or a new equip)
local HELD_SHOW_MAX_S    = 3.0    -- ... and never hidden longer than this

-- Defaults of the options added 2026-12-06. They live here (Config/CONFIG.lua has no entry for them, so its loader
-- would drop them from settings.json): persisted in data/physical_throw_options.json by drawExtraTuningUI.
local DEFAULTS = {
    queueRelease        = true,   -- a release during an equip / throw montage waits for it (else: sent, game refuses)
    queueMaxS           = 0.5,    -- seconds a queued release waits at most
    drawQueueMaxS       = 1.5,    -- same for a chest draw + throw (the swap takes longer)
    tapMinS             = 0.08,   -- the press for the game lasts until its throw montage has run this long
    forwardMinDot       = -0.2,   -- swing direction vs gaze below this = backward = not thrown
    grenadeMaxSpeed     = 2000.0, -- cm/s
    boltMaxSpeed        = 2500.0, -- cm/s (the old "maxSpeed")
    strengthExponent    = 1.15,   -- throw speed grows with (hand speed / strengthRefSpeed) ^ (this - 1)
    strengthRefSpeed    = 600.0,  -- cm/s
    inheritPawnVelocity = false,  -- add the player's own movement to the throw
    aimAssist           = false,  -- solve the arc to the gaze target when the throw points within the cone
    aimAssistConeDeg    = 6.0,
    aimAssistRange      = 3000.0, -- cm
    showProxy           = true,   -- a copy of the held item flies from the hand until the real one takes over
    hideHeldItem        = true,   -- the item in the hand is hidden while its flying copy is out
    freeHandOnThrow     = true,   -- the throwing hand leaves the item (on its controller) until the next one is ready
    spinDegS            = 540.0,  -- deg/s tumble of an overarm throw at 1500 cm/s (underarm: 0.6x, backspin); 0 = none
    haptics             = true,   -- pulses: thrown / queued / refused / next item ready
    forceHoldS          = 0.08,   -- seconds our velocity is forced every tick after the launch
}
local OPTION_FILE = "physical_throw_options.json"

local function cfg()
    local c = Config.physicalThrow
    if type(c) ~= "table" then
        c = {}
        Config.physicalThrow = c
    end
    return c
end

local function num(key, default)
    local v = tonumber(cfg()[key])
    if v == nil then
        if default == nil then default = DEFAULTS[key] end
        return default
    end
    return v
end

local function flag(key)
    local v = cfg()[key]
    if v == nil then return DEFAULTS[key] == true end
    return v == true
end

-- new options: read once at load (settings.json cannot carry them, see DEFAULTS)
pcall(function()
    local loaded = json.load_file(OPTION_FILE)
    if type(loaded) == "table" then
        local c = cfg()
        for key in pairs(DEFAULTS) do
            if loaded[key] ~= nil then c[key] = loaded[key] end
        end
    end
end)

local optionsDirty, optionsWrittenAt = false, 0
local function saveOptions(force)
    if not optionsDirty then return end
    if not force and os.clock() - optionsWrittenAt < 0.5 then return end
    optionsDirty, optionsWrittenAt = false, os.clock()
    local t, c = {}, cfg()
    for key, default in pairs(DEFAULTS) do
        local v = c[key]
        if v == nil then v = default end
        t[key] = v
    end
    pcall(function() json.dump_file(OPTION_FILE, t, 4) end)
end

function M.isEnabled()
    return cfg().enabled ~= false
end

-- data/physical_throw_log.txt (last 200 lines), while "debugLog" is on. Off by default.
local logLines = {}
local function log(text)
    if cfg().debugLog ~= true then return end
    table.insert(logLines, string.format("%.3f %s", os.clock(), tostring(text)))
    while #logLines > 200 do table.remove(logLines, 1) end
    pcall(function() fs.write("physical_throw_log.txt", table.concat(logLines, "\n") .. "\n") end)
end

local function vlen(v) return math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z) end
local function vdot(a, b) return a.X * b.X + a.Y * b.Y + a.Z * b.Z end

-- the throwing hand: controller index (0 left, 1 right) = Config.dominantHand
local function throwHand()
    if Config.dominantHand == 0 then return 0 end
    return 1
end

local function throwGripAction()
    if throwHand() == 0 then return mc.LeftGripAction end
    return mc.RightGripAction
end

-- the throwing hand's trigger / grip on the pad, BEFORE stalker2/gamepad.lua remaps it (Entry calls this module first)
local function readPad(pad)
    if throwHand() == 0 then
        return pad.bLeftTrigger, (pad.wButtons & LEFT_GRIP_BUTTON) ~= 0
    end
    return pad.bRightTrigger, (pad.wButtons & RIGHT_GRIP_BUTTON) ~= 0
end

local function writePad(pad, trigger, grip)
    local button = RIGHT_GRIP_BUTTON
    if throwHand() == 0 then
        pad.bLeftTrigger = trigger
        button = LEFT_GRIP_BUTTON
    else
        pad.bRightTrigger = trigger
    end
    if grip then pad.wButtons = pad.wButtons | button else pad.wButtons = pad.wButtons & ~button end
end

local function analogSuppressed()
    if not okKeys or type(gestureKeys) ~= "table" or gestureKeys.isAnalogSuppressed == nil then return false end
    local ok, v = pcall(gestureKeys.isAnalogSuppressed)
    return ok and v == true
end

local function pulse(kind)
    if not flag("haptics") or not okHaptics or type(haptics) ~= "table" or haptics.pulse == nil then return end
    local h = throwHand()
    pcall(function()
        if kind == "accept" then
            haptics.pulse(h, 0.0, 0.03, 0.6)
        elseif kind == "queued" then
            haptics.pulse(h, 0.0, 0.02, 0.35)
            haptics.pulse(h, 0.07, 0.02, 0.35)
        elseif kind == "refused" then
            haptics.pulse(h, 0.0, 0.08, 1.0)
            haptics.pulse(h, 0.15, 0.08, 1.0)
        elseif kind == "ready" then
            haptics.pulse(h, 0.0, 0.015, 0.25)
        end
    end)
end

-- ---------------------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------------------
local equipped         = false   -- a throwable is in hand (or was, within EQUIP_LATCH_S of a throw)
local equippedName     = nil     -- last throwable mesh name seen
local currentName      = nil     -- the weapon name this tick
local nameThrowable    = false   -- currentName is a throwable
local nameOtherWeapon  = false   -- currentName is a different real weapon (no latch)
local lastWeaponName   = false   -- false = never checked (nil is a valid "bare hands" value)
local equipLatchUntil  = 0
local lastTickAt       = 0
local rtHeld           = false   -- the throwing trigger, as the player holds it (with hysteresis)
local gripHeld         = false   -- the throwing hand's grip
local waitAllUp        = false   -- a release was taken: trigger and grip must both come up before the next one
local releaseRequested = false   -- "over" / "under" / "draw": set by the input callback, consumed by the tick
local drawNote         = nil     -- { at }: a chest grenade draw by the throwing hand, grip still held
local drawNoteFrom     = nil     -- the item in hand when that draw happened
local tapActive, tapKind, tapStartAt, tapDeadline, tapThrowSeenAt = false, "over", 0, 0, nil
local pending          = nil     -- the throw from the release until the projectile is launched (see handleRelease)
local corrected        = nil     -- { actor, comp, vel, gameVel, at, reapplied, forceS }
local readyState       = nil     -- { since, sawBlock }: waiting for the next item to be ready (haptic tick)
local lastThrow        = { text = "none yet", at = 0 }
function M.getLastThrow() return lastThrow end
function M.isThrowableEquipped() return equipped end

local function setLast(text)
    lastThrow.text, lastThrow.at = text, os.clock()
end

local function isThrowableName(name)
    if type(name) ~= "string" then return false end
    local n = string.lower(name)
    return string.find(n, "bolt", 1, true) ~= nil or string.find(n, "sk_f1", 1, true) ~= nil
        or string.find(n, "sk_rgd", 1, true) ~= nil or string.find(n, "grenade", 1, true) ~= nil
end

local function isBoltName(name)
    return type(name) == "string" and string.find(string.lower(name), "bolt", 1, true) ~= nil
end

-- ---------------------------------------------------------------------------------------
-- Hand velocity (relative to the head)
-- ---------------------------------------------------------------------------------------
local samples  = {}   -- { t, X, Y, Z } of hand - head, newest last
local vels     = {}   -- { t, X, Y, Z } windowed velocities, newest last
local lastHand = nil  -- world position of the hand at the newest sample
local lastGaze = nil  -- head forward at the newest sample
local lastYaw  = nil

local function clearSamples()
    if #samples > 0 or #vels > 0 or lastHand ~= nil then
        samples, vels, lastHand, lastGaze, lastYaw = {}, {}, nil, nil, nil
    end
end

local function sampleHand()
    local hp = controllers.getControllerLocation(throwHand())
    local hd = controllers.getControllerLocation(2)
    local hr = controllers.getControllerRotation(2)
    if hp == nil or hd == nil or hr == nil then clearSamples() return end
    local now = os.clock()
    local newest = samples[#samples]
    if newest ~= nil and now - newest.t > 0.1 then clearSamples() end
    -- snap turn / big head yaw jump in one tick: the head-relative hand vector jumps with it (knife_melee.lua)
    local yaw = hr.Yaw
    if lastYaw ~= nil then
        local dYaw = math.abs(yaw - lastYaw) % 360
        if dYaw > 180 then dYaw = 360 - dYaw end
        if dYaw > YAW_JUMP_DEG then clearSamples() end
    end
    lastYaw = yaw
    lastHand = { X = hp.X, Y = hp.Y, Z = hp.Z }
    local g = kismet_math_library:GetForwardVector(hr)
    lastGaze = { X = g.X, Y = g.Y, Z = g.Z }
    table.insert(samples, { t = now, X = hp.X - hd.X, Y = hp.Y - hd.Y, Z = hp.Z - hd.Z })
    while #samples > 1 and now - samples[1].t > 0.3 do table.remove(samples, 1) end
    while #vels > 0 and now - vels[1].t > 0.3 do table.remove(vels, 1) end

    local cur = samples[#samples]
    local old = nil
    for i = #samples - 1, 1, -1 do
        old = samples[i]
        if cur.t - old.t >= SAMPLE_WINDOW_S then break end
    end
    if old == nil or cur.t - old.t < 0.005 then return end
    local dt = cur.t - old.t
    table.insert(vels, { t = now, X = (cur.X - old.X) / dt, Y = (cur.Y - old.Y) / dt, Z = (cur.Z - old.Z) / dt })
end

-- The swing velocity: the fastest FORWARD windowed velocity of the last PEAK_WINDOW_S, averaged with the forward
-- ones within AVERAGE_WINDOW_S around it. Returns vel or nil, and whether the fastest motion pointed backward.
local function peakVelocity(now)
    local gaze = lastGaze
    local minDot = num("forwardMinDot")
    local best, bestSpeed, backSpeed = nil, 0, 0
    local function forward(v, s)
        if gaze == nil then return true end
        return vdot(v, gaze) / s >= minDot
    end
    for i = #vels, 1, -1 do
        local v = vels[i]
        if now - v.t > PEAK_WINDOW_S then break end
        local s = vlen(v)
        if s > 0.001 then
            if forward(v, s) then
                if s > bestSpeed then best, bestSpeed = v, s end
            elseif s > backSpeed then
                backSpeed = s
            end
        end
    end
    if best == nil then return nil, backSpeed >= num("minSpeed", 120.0) end
    local sx, sy, sz, n = 0, 0, 0, 0
    for i = #vels, 1, -1 do
        local v = vels[i]
        if now - v.t > PEAK_WINDOW_S + AVERAGE_WINDOW_S then break end
        if math.abs(v.t - best.t) <= AVERAGE_WINDOW_S * 0.5 then
            local s = vlen(v)
            if s > 0.001 and forward(v, s) then
                sx, sy, sz, n = sx + v.X, sy + v.Y, sz + v.Z, n + 1
            end
        end
    end
    if n == 0 then return { t = best.t, X = best.X, Y = best.Y, Z = best.Z }, false end
    return { t = best.t, X = sx / n, Y = sy / n, Z = sz / n }, false
end

-- ---------------------------------------------------------------------------------------
-- Montages: the game refuses a throw while an equip / throw montage plays
-- ---------------------------------------------------------------------------------------
local function charMontageName()
    local name = nil
    pcall(function()
        local m = uevr.api:get_local_pawn(0):GetCurrentMontage()
        if m ~= nil then name = m:get_fname():to_string() end
    end)
    return name
end

-- nil (none) / "throw" / "equip" (also unequip, remove / return_left_hand) / "cancel" / "other"
local function montageKind(name)
    if name == nil or name == "" then return nil end
    local n = string.lower(name)
    if string.find(n, "cancel", 1, true) then return "cancel" end
    if string.find(n, "throw", 1, true) then return "throw" end
    if string.find(n, "equip", 1, true) or string.find(n, "left_hand", 1, true) then return "equip" end
    return "other"
end

local function blocking(kind)
    return kind == "throw" or kind == "equip" or kind == "cancel"
end

-- ---------------------------------------------------------------------------------------
-- Animation speed: from the release through the throw montage and the next item's equip, character mesh and the
-- item mesh(es) run faster. Exactly the components that were sped up are restored.
-- ---------------------------------------------------------------------------------------
local rateActive, rateAt = false, 0
local rateComps = {}   -- [address] = component set to the fast rate

-- throwAnimRate (2026-12-15, was animRate 20): the game's throw has a real-time part the rate does not shorten
-- (release -> projectile ~1.15 s at 1x, ~0.47 s at 3x, ~0.35 s at 20x), and at ~20x the game skipped every underarm
-- throw's spawn (3x: none lost; the limit in between is not measured). The flying copy covers the wait.
local function throwAnimRate() return num("throwAnimRate", 3.0) end

local function applyRates()
    local rate = throwAnimRate()
    pcall(function()
        local pawn = uevr.api:get_local_pawn(0)
        local cm = pawn and pawn.Mesh or nil
        local ai = cm and cm.AnimScriptInstance or nil
        local wm = ai and ai.WeaponData and ai.WeaponData.WeaponMesh or nil
        for _, comp in ipairs({ cm, wm }) do
            if comp ~= nil then
                rateComps[comp:get_address()] = comp
                if comp.GlobalAnimRateScale ~= rate then comp.GlobalAnimRateScale = rate end
            end
        end
    end)
end

local function restoreRate()
    if not rateActive then return end
    rateActive = false
    for _, comp in pairs(rateComps) do
        pcall(function()
            if UEVR_UObjectHook.exists(comp) then comp.GlobalAnimRateScale = 1.0 end
        end)
    end
    rateComps = {}
end

local function startRate()
    if throwAnimRate() <= 1.0 then return end
    rateActive, rateAt = true, os.clock()
    applyRates()
end

-- ---------------------------------------------------------------------------------------
-- Camera: the pawn's Camera component hangs on the character mesh's jnt_camera bone, which the throw montage
-- animates (second headset run 2026-10-12). For the window the camera is parked on the capsule, exactly where it
-- is at the release, and goes back onto the bone afterwards (eased). Shake modifiers are switched off as well.
-- ---------------------------------------------------------------------------------------
local STABILIZE_CLASSES = { CameraModifier_CameraShake = true, CameraAnimationCameraModifier = true }
local stabilize = nil   -- { startedAt, endAt, modifiers = { modifier, ... }, manager, shakesSeen, camera }
-- One hold can begin while another is on (a throw, a fitted part, a swap, a reload): the camera and the modifiers go
-- back with the last of them.
local parkedCamera = nil  -- { component, parent, socket, loc, rot, users }
local modifierUsers = {}  -- [address] = holds that need it off

local function holdCamera(st)
    pcall(function()
        local pawn = uevr.api:get_local_pawn(0)
        local camera, mesh, root = pawn.Camera, pawn.Mesh, pawn.RootComponent
        if camera == nil or mesh == nil or root == nil then return end
        if parkedCamera ~= nil and parkedCamera.component:get_address() == camera:get_address() then
            parkedCamera.users = parkedCamera.users + 1
            st.camera = parkedCamera
            return
        end
        local parent = camera.AttachParent
        if parent == nil or parent:get_address() ~= mesh:get_address() then return end -- not on the bone: leave it
        local rl, rr = camera.RelativeLocation, camera.RelativeRotation
        st.camera = { component = camera, parent = mesh, socket = camera.AttachSocketName, users = 1,
            loc = { X = rl.X, Y = rl.Y, Z = rl.Z }, rot = { Pitch = rr.Pitch, Yaw = rr.Yaw, Roll = rr.Roll } }
        parkedCamera = st.camera
        camera:K2_AttachTo(root, uevrUtils.fname_from_string("None"), 1, false) -- 1 = KeepWorldPosition
    end)
end

local CAMERA_BLEND_S = 0.25
local cameraBlend = nil   -- { component, from = {loc, rot}, to = {loc, rot}, startedAt }

local function setCameraRelative(component, loc, rot)
    component:K2_SetRelativeLocationAndRotation(uevrUtils.vector(loc.X, loc.Y, loc.Z),
        uevrUtils.rotator(rot.Pitch, rot.Yaw, rot.Roll), false, reusable_hit_result, false)
end

local function angleStep(from, to, alpha)
    local d = (to - from) % 360
    if d > 180 then d = d - 360 end
    return from + d * alpha
end

local function updateCameraBlend()
    local b = cameraBlend
    if b == nil then return end
    local alpha = math.min((os.clock() - b.startedAt) / CAMERA_BLEND_S, 1)
    local eased = alpha * alpha * (3 - 2 * alpha) -- smoothstep
    local ok = pcall(function()
        setCameraRelative(b.component,
            { X = b.from.loc.X + (b.to.loc.X - b.from.loc.X) * eased, Y = b.from.loc.Y + (b.to.loc.Y - b.from.loc.Y) * eased,
              Z = b.from.loc.Z + (b.to.loc.Z - b.from.loc.Z) * eased },
            { Pitch = angleStep(b.from.rot.Pitch, b.to.rot.Pitch, eased), Yaw = angleStep(b.from.rot.Yaw, b.to.rot.Yaw, eased),
              Roll = angleStep(b.from.rot.Roll, b.to.rot.Roll, eased) })
    end)
    if alpha >= 1 or not ok then cameraBlend = nil end
end

-- immediate = true: straight onto the original relative transform (script reset)
local function releaseCamera(st, immediate)
    local held = st.camera
    st.camera = nil
    if held == nil then return false end
    held.users = held.users - 1
    if held.users > 0 then return true end -- still parked for another
    if parkedCamera == held then parkedCamera = nil end
    return pcall(function()
        if immediate then
            held.component:K2_AttachTo(held.parent, held.socket, 0, false) -- 0 = KeepRelativeOffset
            setCameraRelative(held.component, held.loc, held.rot)
            return
        end
        held.component:K2_AttachTo(held.parent, held.socket, 1, false) -- 1 = KeepWorldPosition
        local rl, rr = held.component.RelativeLocation, held.component.RelativeRotation
        cameraBlend = { component = held.component, startedAt = os.clock(),
            from = { loc = { X = rl.X, Y = rl.Y, Z = rl.Z }, rot = { Pitch = rr.Pitch, Yaw = rr.Yaw, Roll = rr.Roll } },
            to = { loc = held.loc, rot = held.rot } }
    end)
end

local function finishCameraBlend()
    local b = cameraBlend
    cameraBlend = nil
    if b ~= nil then pcall(setCameraRelative, b.component, b.to.loc, b.to.rot) end
end

local function releaseView(st, immediate)
    for _, modifier in ipairs(st.modifiers) do
        pcall(function()
            local addr = modifier:get_address()
            local users = (modifierUsers[addr] or 1) - 1
            modifierUsers[addr] = users > 0 and users or nil
            if users <= 0 then modifier:EnableModifier() end
        end)
    end
    return releaseCamera(st, immediate)
end

local function endStabilize(immediate)
    local st = stabilize
    stabilize = nil
    if st == nil then return end
    local hadCamera = st.camera ~= nil
    local cameraBack = releaseView(st, immediate)
    log(string.format("camera window ended after %.0f ms: %d modifier(s) re-enabled, most active shakes seen %d, camera %s",
        (os.clock() - st.startedAt) * 1000, #st.modifiers, st.shakesSeen,
        hadCamera and (cameraBack and "back on its bone" or "FAILED to re-attach") or "was not held"))
end

local function holdView(now)
    finishCameraBlend()
    local st = { startedAt = now, endAt = now + STABILIZE_MAX_S, modifiers = {}, shakesSeen = 0 }
    pcall(function()
        local pc = uevr.api:get_player_controller(0)
        local manager = pc and pc.PlayerCameraManager or nil
        if manager == nil then return end
        st.manager = manager
        local list = manager.ModifierList
        for i = 1, #list do
            local modifier = list[i]
            if modifier ~= nil and STABILIZE_CLASSES[modifier:get_class():get_fname():to_string()] then
                local wasDisabled = false
                pcall(function() wasDisabled = modifier:IsDisabled() end)
                local addr = modifier:get_address()
                if not wasDisabled or modifierUsers[addr] ~= nil then -- one somebody else switched off stays off
                    if not wasDisabled then modifier:DisableModifier(true) end
                    modifierUsers[addr] = (modifierUsers[addr] or 0) + 1
                    table.insert(st.modifiers, modifier)
                end
            end
        end
        manager:StopAllCameraShakes(true)
    end)
    holdCamera(st)
    return st
end
-- the same hold for another module (fit_parts.lua, swap_speed.lua, ptm_manual_reload.lua): it keeps what holdView returns and gives it back; the way
-- back onto the bone is eased by this module's tick
M.holdView = function() return holdView(os.clock()) end
M.releaseView = releaseView
M.isViewHeld = function() return stabilize ~= nil end

local function startStabilize()
    if cfg().stabilizeCamera == false then return end
    local now = os.clock()
    if stabilize ~= nil then
        -- a window is still open (quick follow-up throw): extend it instead of snapping the camera back and forth
        stabilize.startedAt, stabilize.endAt = now, now + STABILIZE_MAX_S
        if stabilize.camera == nil then holdCamera(stabilize) end
        return
    end
    stabilize = holdView(now)
end

-- kind = the character montage this tick. A montage that is not a throw / equip (hit reaction, death ...) ends the
-- window at once: its camera animation is the game's to play.
local function updateStabilize(now, kind)
    local st = stabilize
    if st == nil then return end
    if kind == "other" and (pending == nil or pending.tapAt ~= nil) then endStabilize() return end
    if now >= st.endAt then
        if not blocking(kind) or now - st.startedAt >= STABILIZE_MAX_S then endStabilize() return end
    end
    if now - st.startedAt >= STABILIZE_MAX_S then endStabilize() return end
    if st.manager == nil then return end
    pcall(function() -- diagnostic only
        local shake = st.manager.CachedCameraShakeMod
        local active = shake and shake.ActiveShakes or nil
        if active ~= nil and #active > st.shakesSeen then st.shakesSeen = #active end
    end)
    pcall(function() st.manager:StopAllCameraShakes(true) end)
end

-- ---------------------------------------------------------------------------------------
-- Finding the spawned projectile
-- ---------------------------------------------------------------------------------------
local grenadeClass, boltClass, pawnClass, skelCompClass, primitiveClass = nil, nil, nil, nil, nil
local overlapActorsBroken = false
local classTriedAt = -1e9
local OVERLAP_OBJECT_TYPES = {}
for i = 0, 23 do OVERLAP_OBJECT_TYPES[#OVERLAP_OBJECT_TYPES + 1] = i end

-- a missed lookup is not repeated every tick (find_uobject misses cost ~400 ms each)
local function ensureClasses()
    if (grenadeClass == nil or boltClass == nil or pawnClass == nil) and os.clock() - classTriedAt > CLASS_RETRY_S then
        classTriedAt = os.clock()
        if grenadeClass == nil then grenadeClass = uevrUtils.get_class("Class /Script/Stalker2.Grenade") end
        if boltClass == nil then boltClass = uevrUtils.get_class("Class /Script/Stalker2.Bolt") end
        if pawnClass == nil then pawnClass = uevrUtils.get_class("Class /Script/Engine.Pawn") end
    end
    return grenadeClass ~= nil or boltClass ~= nil
end

-- projectile actors of `cls` around the throwing hand: { [address] = actor }, plus the count
local function scanProjectiles(cls)
    local found = {}
    if cls == nil or kismet_system_library == nil then return found, -1 end
    local world = uevrUtils.get_world()
    local center = controllers.getControllerLocation(throwHand()) or controllers.getControllerLocation(2)
    if world == nil or center == nil then return found, -1 end
    local pawn = uevr.api:get_local_pawn(0)
    local result = nil
    if not overlapActorsBroken then
        local ok = pcall(function()
            result = plugin.executeFunction(kismet_system_library, "SphereOverlapActors",
                world, center, SEARCH_RADIUS, OVERLAP_OBJECT_TYPES, cls, { pawn }, {})
        end)
        if ok and result ~= nil and result.OutActors ~= nil then
            local actors = result.OutActors
            for i = 1, #actors do
                pcall(function()
                    local actor = actors[i]
                    if actor ~= nil then found[actor:get_address()] = actor end
                end)
            end
            return found, #actors
        end
        overlapActorsBroken = true
        log("SphereOverlapActors unavailable - falling back to SphereOverlapComponents")
    end
    -- fallback (the call the first version used): every component, filtered by its owner's class here
    if primitiveClass == nil then primitiveClass = uevrUtils.get_class("Class /Script/Engine.PrimitiveComponent") end
    if primitiveClass == nil then return found, -1 end
    local ok = pcall(function()
        result = plugin.executeFunction(kismet_system_library, "SphereOverlapComponents",
            world, center, SEARCH_RADIUS, OVERLAP_OBJECT_TYPES, primitiveClass, { pawn }, {})
    end)
    if not ok or result == nil then return found, -1 end
    local comps = result.OutComponents or {}
    for i = 1, #comps do
        pcall(function()
            local actor = comps[i]:GetOwner()
            if actor ~= nil and actor:is_a(cls) then found[actor:get_address()] = actor end
        end)
    end
    return found, #comps
end

-- ours: owned / instigated by the player (directly or through its item). Owned by another pawn = an NPC's
-- grenade. Nothing known: only when it is close to the head or hand.
local function isOurs(actor, pawn)
    local pawnAddr = pawn and pawn:get_address() or nil
    local foreign = false
    local function check(obj)
        if obj == nil then return false end
        if pawnAddr ~= nil and obj:get_address() == pawnAddr then return true end
        if pawnClass ~= nil and obj:is_a(pawnClass) then foreign = true end
        return false
    end
    local owner, ownerOwner, instigator = nil, nil, nil
    pcall(function() owner = actor:GetOwner() end)
    if owner ~= nil then pcall(function() ownerOwner = owner:GetOwner() end) end
    pcall(function() instigator = actor:GetInstigator() end)
    local okA, a = pcall(check, owner)
    local okB, b = pcall(check, ownerOwner)
    local okC, c = pcall(check, instigator)
    if (okA and a) or (okB and b) or (okC and c) then return true, "owner" end
    if foreign then return false, "another pawn's" end
    local at = actor:K2_GetActorLocation()
    for _, idx in ipairs({ 2, throwHand() }) do
        local p = controllers.getControllerLocation(idx)
        if p ~= nil and vlen({ X = at.X - p.X, Y = at.Y - p.Y, Z = at.Z - p.Z }) <= OURS_MAX_DIST then return true, "near" end
    end
    return false, "unowned and far"
end

local function projectileBody(actor)
    local comp = nil
    pcall(function() comp = actor.StaticMeshComponent end)   -- Grenade
    if comp == nil then pcall(function() comp = actor.BoltComponent end) end
    if comp == nil then pcall(function() comp = actor.RootComponent end) end
    return comp
end

local noneName = nil
local function none()
    if noneName == nil then noneName = uevrUtils.fname_from_string("None") end
    return noneName
end

local function getBodyVelocity(comp)
    local v = comp:GetPhysicsLinearVelocity(none())
    return { X = v.X, Y = v.Y, Z = v.Z }
end

local function setBodyVelocity(comp, vel)
    comp:SetPhysicsLinearVelocity(uevrUtils.vector(vel.X, vel.Y, vel.Z), false, none())
end

-- spin = { X, Y, Z } deg/s (nil = none)
local function setSpin(comp, spin)
    local w = spin or { X = 0, Y = 0, Z = 0 }
    local ok = pcall(function() comp:SetPhysicsAngularVelocityInDegrees(uevrUtils.vector(w.X, w.Y, w.Z), false, none()) end)
    if not ok then
        local r = math.pi / 180.0
        pcall(function() comp:SetPhysicsAngularVelocity(uevrUtils.vector(w.X * r, w.Y * r, w.Z * r), false, none()) end)
    end
end

-- what a throw's traces ignore: the player, and the actor carrying the held item when that is not the player
local function throwIgnoreList(held)
    local pawn = uevr.api:get_local_pawn(0)
    local list = { pawn }
    pcall(function()
        local owner = held and held:GetOwner() or nil
        if owner ~= nil and (pawn == nil or owner:get_address() ~= pawn:get_address()) then list[#list + 1] = owner end
    end)
    return list
end

-- first blocking hit on the segment from -> to: hit distance, direction, length and the surface normal at the hit
-- (or nil, direction, length). ignore = actors to ignore (default: the player); minHit = hits closer to `from` than
-- this are ignored (the hand / item itself on the first trace from the hand).
local function traceSegment(from, to, ignore, minHit)
    local d = { X = to.X - from.X, Y = to.Y - from.Y, Z = to.Z - from.Z }
    local dist = vlen(d)
    if dist < 1 then return nil, d, dist end
    local n = { X = d.X / dist, Y = d.Y / dist, Z = d.Z / dist }
    local loc, normal = nil, nil
    pcall(function()
        local h = uevrUtils.getLineTraceHitResult(uevrUtils.vector(from.X, from.Y, from.Z), uevrUtils.vector(n.X, n.Y, n.Z),
            0, false, ignore or { uevr.api:get_local_pawn(0) }, minHit, dist)
        if h ~= nil then
            loc = { X = h.Location.X, Y = h.Location.Y, Z = h.Location.Z }
            normal = { X = h.ImpactNormal.X, Y = h.ImpactNormal.Y, Z = h.ImpactNormal.Z }
        end
    end)
    if loc == nil then return nil, n, dist end
    local hd = vlen({ X = loc.X - from.X, Y = loc.Y - from.Y, Z = loc.Z - from.Z })
    if hd >= dist - 1 then return nil, n, dist end
    if normal ~= nil and vlen(normal) < 0.5 then normal = nil end
    return hd, n, dist, normal
end

-- a start point the head can see: a hand pushed through a wall / door does not put the throw on the other side
local function safeStart(pos, ignore)
    local head = controllers.getControllerLocation(2)
    if head == nil then return pos end
    local from = { X = head.X, Y = head.Y, Z = head.Z }
    local hd, n = traceSegment(from, pos, ignore)
    if hd == nil then return pos end
    local back = math.max(hd - 10, 0)
    return { X = from.X + n.X * back, Y = from.Y + n.Y * back, Z = from.Z + n.Z * back }
end

-- ---------------------------------------------------------------------------------------
-- The flying copy of the held item (and the throw's path without it)
-- ---------------------------------------------------------------------------------------
local function heldItemMesh()
    local wm = nil
    pcall(function()
        local ai = uevr.api:get_local_pawn(0).Mesh.AnimScriptInstance
        wm = ai.WeaponData.WeaponMesh
    end)
    return wm
end

local function destroyProxy(p)
    if p == nil or p.proxy == nil then return end
    local proxy = p.proxy
    p.proxy = nil
    pcall(function() proxy:K2_DestroyComponent(proxy) end)
end

-- The item in the hand is hidden while its flying copy is out (hideHeldItem), so it leaves the hand at the release
-- and not when the game gets round to its throw. Only the item's own component (a grenade / bolt is one mesh), shown
-- again shortly after the launch (the game has thrown it by then), on a drop / reset, and after HELD_SHOW_MAX_S.
local heldHidden = nil   -- { comp, showAt }

local function showHeld()
    local h = heldHidden
    heldHidden = nil
    if h == nil then return end
    pcall(function()
        if UEVR_UObjectHook.exists(h.comp) then h.comp:SetVisibility(true, false) end
    end)
end

local function hideHeld(held, now)
    if held == nil or not flag("hideHeldItem") then return end
    showHeld()
    local visible = nil
    pcall(function() visible = held:IsVisible() end)
    if visible == nil then pcall(function() visible = held.bVisible end) end
    if visible ~= true then return end -- hidden already (or unreadable): not ours to show again later
    if pcall(function() held:SetVisibility(false, false) end) then
        heldHidden = { comp = held, showAt = now + HELD_SHOW_MAX_S }
    end
end

-- show the held item again HELD_SHOW_AFTER_S from now at the latest
local function showHeldSoon(now)
    if heldHidden ~= nil then heldHidden.showAt = math.min(heldHidden.showAt, now + HELD_SHOW_AFTER_S) end
end

-- The throwing hand off the item while it is thrown (freeHandOnThrow, 2026-12-16). Entry hangs the dominant hand on
-- the item rig's jnt_r_hand bone (Config.weaponSocketName), and the game's throw / re-equip animation moves that bone
-- (basic.lua only keeps the item's jnt_offset on the controller) - so the game's sped-up throw played on the VR hand /
-- IK arm. From the release until the next item is ready the hand is on its controller (its own relaxed pose: Entry
-- skips the static grip while _G.physicalThrowHandFreed() is true), then it goes back on the item. libs/hands sends
-- both calls to the IK rig in IK mode.
local HAND_FREE_BLEND_S = 0.1
local HAND_BACK_BLEND_S = 0.15
local HAND_FREE_MAX_S   = 4.0
local HAND_BACK_MIN_S   = 0.15
local handFreed = nil   -- { since }

local function freeHand(now)
    if not flag("freeHandOnThrow") or not okHandsLib or type(handsLib) ~= "table" then return end
    if handFreed == nil then
        local ok, err = pcall(handsLib.attachHandToControllerBlended, Config.dominantHand, HAND_FREE_BLEND_S)
        if not ok then
            log("hand not freed: " .. tostring(err))
            return
        end
    end
    handFreed = { since = now }
end

-- the hand back on the item in the hand (only while that is a throwable: another item = Entry attached the hand to it),
-- and that item shown: with the hand free it stays hidden through the game's re-equip too (no sped-up equip seen)
local function restoreHand()
    if handFreed == nil then return end
    handFreed = nil
    showHeld()
    if not nameThrowable or not okHandsLib or type(handsLib) ~= "table" then return end
    local mesh = heldItemMesh()
    if mesh == nil then return end
    local ok, err = pcall(handsLib.attachHandToMeshBlended, Config.dominantHand, mesh, Config.weaponSocketName,
        Config.weaponHandRotation, Config.weaponHandLocation, HAND_BACK_BLEND_S)
    if not ok then log("hand not put back on the item: " .. tostring(err)) end
end

_G.physicalThrowHandFreed = function() return handFreed ~= nil end

-- (The finger-curl lock for a held throwable is in Entry.lua, staticGripLock: it covers the knife too and reads
-- physicalThrowHandFreed.)

-- The item's visible point: its jnt_offset bone (Stalker item rigs carry the body there; basic.lua pins that bone to
-- the controller), else the hand bone, else nil = the component origin. An item rig's origin can sit far from what is
-- seen: the bolt flew out of the body (2026-12-16), and the F1's origin is ~26 cm from the grenade.
local function itemBone(held)
    if held == nil then return nil end
    for _, bone in ipairs({ "jnt_offset", Config.weaponSocketName }) do
        if type(bone) == "string" and bone ~= "" then
            local ok, exists = pcall(function() return held:DoesSocketExist(uevrUtils.fname_from_string(bone)) end)
            if ok and exists == true then return bone end
        end
    end
    return nil
end

-- the held item's visible point (world) and that bone's world rotation (the component's without such a bone)
local function itemPoint(held, bone)
    local point, rot = nil, nil
    pcall(function()
        local l, r
        if bone ~= nil then
            local fn = uevrUtils.fname_from_string(bone)
            l, r = held:GetSocketLocation(fn), held:GetSocketRotation(fn)
        else
            l, r = held:K2_GetComponentLocation(), held:K2_GetComponentRotation()
        end
        point, rot = { X = l.X, Y = l.Y, Z = l.Z }, { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll }
    end)
    return point, rot
end

-- The flying copy: the held item's mesh, created where the held one is. With `bone`, also returns the inverse of that
-- bone's transform relative to the copy (reference pose): placeProxy puts the bone on the flight and the copy around
-- it, so what flies is the item itself, not the rig's origin.
local function createProxy(held, bone)
    if held == nil then return nil end
    if skelCompClass == nil then skelCompClass = uevrUtils.get_class("Class /Script/Engine.SkeletalMeshComponent") end
    if skelCompClass == nil then return nil end
    local pawn = uevr.api:get_local_pawn(0)
    local proxy = nil
    local ok, err = pcall(function()
        local asset = held.SkeletalMesh
        if asset == nil then error("held item has no mesh") end
        proxy = uevr.api:add_component_by_class(pawn, skelCompClass)
        if proxy.SetSkeletalMeshAsset ~= nil then proxy:SetSkeletalMeshAsset(asset) else proxy:SetSkeletalMesh(asset) end
        pcall(function()
            local count = held:GetNumMaterials()
            for i = 0, count - 1 do
                local material = held:GetMaterial(i)
                if material ~= nil then proxy:SetMaterial(i, material) end
            end
        end)
        proxy:SetCollisionEnabled(0)
        pcall(function() proxy:SetCastShadow(false) end)
        -- weapon mesh assets ship with tiny placeholder bounds (body_items.lua): scale them up or it is culled
        local boundsScale = 8.0
        pcall(function()
            local radius = asset.ExtendedBounds.SphereRadius
            if type(radius) == "number" and radius < PROXY_BOUNDS_CM / 8.0 then
                boundsScale = math.min(PROXY_BOUNDS_CM / math.max(radius, 0.01), 2000.0)
            end
        end)
        if proxy.SetBoundsScale ~= nil then proxy:SetBoundsScale(boundsScale) else proxy.BoundsScale = boundsScale end
        pcall(function() proxy:K2_DetachFromComponent(1, 1, 1, false) end) -- KeepWorld: it is placed every tick
        local loc, rot = held:K2_GetComponentLocation(), held:K2_GetComponentRotation()
        proxy:K2_SetWorldLocationAndRotation(loc, rot, false, reusable_hit_result, true)
    end)
    if not ok then
        if proxy ~= nil then pcall(function() proxy:K2_DestroyComponent(proxy) end) end
        log("flying copy not created: " .. tostring(err))
        return nil
    end
    local jointInv = nil
    if bone ~= nil then
        pcall(function()
            local fn = uevrUtils.fname_from_string(bone)
            local joint = proxy:GetSocketTransform(fn, 0) -- RTS_World
            jointInv = kismet_math_library:InvertTransform(
                kismet_math_library:MakeRelativeTransform(joint, proxy:K2_GetComponentToWorld()))
        end)
    end
    return proxy, jointInv
end

local function componentRotation(comp)
    local r = nil
    pcall(function()
        local rot = comp:K2_GetComponentRotation()
        r = { Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = rot.Roll }
    end)
    return r
end

-- The throw's tumble: around the axis to the right of the flight (overarm: top over forward; underarm: backspin,
-- slower), faster for faster throws. Nil when off.
local function throwSpin(vel, under)
    local base = num("spinDegS")
    local speed = vlen(vel)
    if base <= 0 or speed < 1 then return nil end
    local axis = { X = -vel.Y, Y = vel.X, Z = 0 } -- up x direction = the flight's right
    local len = vlen(axis)
    if len < 1 then
        if lastGaze == nil then return nil end
        axis, len = { X = -lastGaze.Y, Y = lastGaze.X, Z = 0 }, math.sqrt(lastGaze.X * lastGaze.X + lastGaze.Y * lastGaze.Y)
        if len < 0.01 then return nil end
    end
    axis = { X = axis.X / len, Y = axis.Y / len, Z = 0 }
    local rate = base * math.min(math.max(speed / 1500.0, 0.4), 1.2)
    if under then rate = -0.6 * rate end
    return { axis = axis, rate = rate }
end

-- f = { start, maxT, t, arcT, arcPos, arcVel, pos, vel, bounces, rest, spinRate, spinAngle, spinT, axis, rot0,
--       jointInv, ignore }
-- t / arcT / spinT are seconds after start; the current arc runs from arcPos with arcVel from arcT on (a bounce starts
-- a new one). spinRate deg/s around axis, from the start rotation rot0: the item bone's world rotation when jointInv
-- (see createProxy) is set, else the copy component's.
local function newFlight(pos, vel, t0, maxT, spin, ignore, rot0, jointInv)
    return { start = t0, maxT = maxT, t = 0, arcT = 0, arcPos = pos, arcVel = vel, pos = pos, vel = vel,
        bounces = 0, rest = false, spinRate = spin and spin.rate or 0, axis = spin and spin.axis or nil,
        spinAngle = 0, spinT = 0, rot0 = rot0, jointInv = jointInv, ignore = ignore }
end

-- velocity after hitting a surface: the part into it bounced back (restitution), the part along it slowed
-- (friction). normal = the surface normal (nil: against the direction of travel n).
local function bounceOff(hv, normal, n)
    local nrm = normal or { X = -n.X, Y = -n.Y, Z = -n.Z }
    local vn = vdot(hv, nrm)
    if vn >= 0 then return hv, nrm end -- grazing / moving away already
    return { X = (hv.X - nrm.X * vn) * BOUNCE_FRICTION - nrm.X * vn * BOUNCE_RESTITUTION,
             Y = (hv.Y - nrm.Y * vn) * BOUNCE_FRICTION - nrm.Y * vn * BOUNCE_RESTITUTION,
             Z = (hv.Z - nrm.Z * vn) * BOUNCE_FRICTION - nrm.Z * vn * BOUNCE_RESTITUTION }, nrm
end

local function placeProxy(p, f)
    local proxy = p.proxy
    if proxy == nil then return end
    local dt = f.t - f.spinT
    f.spinT = f.t
    if dt > 0 and f.spinRate ~= 0 then f.spinAngle = (f.spinAngle + f.spinRate * dt) % 360.0 end
    local ok = false
    if f.rot0 ~= nil then
        ok = pcall(function()
            local rot = uevrUtils.rotator(f.rot0.Pitch, f.rot0.Yaw, f.rot0.Roll)
            if f.axis ~= nil and f.spinAngle ~= 0 then
                local spinRot = kismet_math_library:RotatorFromAxisAndAngle(uevrUtils.vector(f.axis.X, f.axis.Y, f.axis.Z), f.spinAngle)
                rot = kismet_math_library:ComposeRotators(rot, spinRot)
            end
            local loc = uevrUtils.vector(f.pos.X, f.pos.Y, f.pos.Z)
            if f.jointInv ~= nil then
                -- the item's bone on the flight (tumbling around it), the copy placed around that bone
                local joint = kismet_math_library:MakeTransform(loc, rot, uevrUtils.vector(1, 1, 1))
                proxy:K2_SetWorldTransform(kismet_math_library:ComposeTransforms(f.jointInv, joint), false, reusable_hit_result, true)
            else
                proxy:K2_SetWorldLocationAndRotation(loc, rot, false, reusable_hit_result, true)
            end
        end)
        if not ok then
            f.rot0, f.jointInv = nil, nil -- the transform calls failed: this copy flies by its origin, no tumble
            log("flying copy: placement by the item bone / tumble off (transform call failed)")
        end
    end
    if not ok then
        ok = pcall(function()
            proxy:K2_SetWorldLocation(uevrUtils.vector(f.pos.X, f.pos.Y, f.pos.Z), false, reusable_hit_result, true)
        end)
    end
    if not ok then destroyProxy(p) end
end

-- Moves the flight to now (capped at maxT): along the current arc, off every surface it meets (up to MAX_BOUNCES),
-- lying still on a floor once slow. The copy follows.
local function advanceFlight(p, now)
    local f = p.flight
    if f == nil then return end
    local target = math.min(now - f.start, f.maxT)
    if not f.rest and target > f.t then
        for _ = 0, MAX_BOUNCES do
            local ta = target - f.arcT
            local np = { X = f.arcPos.X + f.arcVel.X * ta, Y = f.arcPos.Y + f.arcVel.Y * ta,
                         Z = f.arcPos.Z + f.arcVel.Z * ta + 0.5 * GRAVITY_Z * ta * ta }
            local minHit = (f.t == 0 and f.bounces == 0) and FIRST_HIT_MIN_CM or nil
            local hd, n, dist, normal = traceSegment(f.pos, np, f.ignore, minHit)
            if hd == nil then
                f.pos, f.vel, f.t = np, { X = f.arcVel.X, Y = f.arcVel.Y, Z = f.arcVel.Z + GRAVITY_Z * ta }, target
                break
            end
            -- the hit: its time from the share of this segment; the item kept just off the surface
            local th = f.t + (target - f.t) * (hd / math.max(dist, 0.001))
            local tha = th - f.arcT
            local bv, nrm = bounceOff({ X = f.arcVel.X, Y = f.arcVel.Y, Z = f.arcVel.Z + GRAVITY_Z * tha }, normal, n)
            f.pos = { X = f.pos.X + n.X * hd + nrm.X * ITEM_RADIUS, Y = f.pos.Y + n.Y * hd + nrm.Y * ITEM_RADIUS,
                      Z = f.pos.Z + n.Z * hd + nrm.Z * ITEM_RADIUS }
            f.t = th
            f.bounces = f.bounces + 1
            f.spinRate = f.spinRate * 0.5
            local speed = vlen(bv)
            if f.bounces >= MAX_BOUNCES or (speed < REST_SPEED and nrm.Z > 0.5) then
                f.rest, f.vel, f.spinRate = true, { X = 0, Y = 0, Z = 0 }, 0
                break
            end
            if speed < REST_SPEED then
                -- slow against a wall / ceiling: pushed off it, then it falls
                bv = { X = bv.X + nrm.X * REST_SPEED, Y = bv.Y + nrm.Y * REST_SPEED, Z = bv.Z + nrm.Z * REST_SPEED }
            end
            f.arcPos, f.arcVel, f.arcT, f.vel = f.pos, bv, th, bv
        end
    end
    placeProxy(p, f)
end

-- ---------------------------------------------------------------------------------------
-- Launch + holding our velocity
-- ---------------------------------------------------------------------------------------
local function launch(actor, p, now)
    local comp = projectileBody(actor)
    if comp == nil then
        log("projectile without a body component: " .. actor:get_full_name())
        setLast("projectile found but it has no mesh")
        return
    end
    local className = actor:get_class():get_fname():to_string()
    local simulating, gameVel, at = nil, { X = 0, Y = 0, Z = 0 }, actor:K2_GetActorLocation()
    pcall(function() simulating = comp:IsSimulatingPhysics(none()) end)
    pcall(function() gameVel = getBodyVelocity(comp) end)
    local fuse = nil
    pcall(function() fuse = actor.TimeToExplosion end)

    -- the real projectile takes over exactly where the flight (the copy) is: same place, same velocity (bounced /
    -- lying still included), same tumble
    advanceFlight(p, now)
    local f = p.flight
    local pos, vel = f.pos, f.vel
    local spin = nil
    if f.axis ~= nil and f.spinRate ~= 0 then
        spin = { X = f.axis.X * f.spinRate, Y = f.axis.Y * f.spinRate, Z = f.axis.Z * f.spinRate }
    end

    local rot = actor:K2_GetActorRotation()
    actor:K2_SetActorLocationAndRotation(uevrUtils.vector(pos.X, pos.Y, pos.Z), rot, false, reusable_hit_result, true)
    local ok, err = pcall(setBodyVelocity, comp, vel)
    setSpin(comp, spin)
    corrected = { actor = actor, comp = comp, vel = vel, gameVel = gameVel, at = now, reapplied = 0,
        forceS = num("forceHoldS"), rest = f.rest, spin = spin }
    destroyProxy(p)
    -- the next item comes up through the game's equip animation: with the hand free it stays hidden until the hand
    -- goes back on it (restoreHand); otherwise it is shown shortly
    if handFreed == nil then showHeldSoon(now) end
    if stabilize ~= nil then stabilize.endAt = now + STABILIZE_AFTER_S end
    readyState = { since = now, sawBlock = false }

    local speed = vlen(vel)
    setLast(string.format("%s: hand %.0f -> %.0f cm/s, game took %.0f ms%s", className, p.handSpeed, speed,
        (now - p.at) * 1000, p.queuedFor and string.format(" (queued %.0f ms)", p.queuedFor * 1000) or ""))
    log(string.format("%s body %s simulating=%s setVelocity=%s; release->found %.0f ms (press->found %.0f ms); TimeToExplosion %s; game vel (%.0f %.0f %.0f) = %.0f cm/s at (%.0f %.0f %.0f) -> vel (%.0f %.0f %.0f) at (%.0f %.0f %.0f), flight %.0f ms%s",
        className, comp:get_fname():to_string(), tostring(simulating), ok and "ok" or tostring(err), (now - p.at) * 1000,
        (now - (p.tapAt or now)) * 1000, tostring(fuse),
        gameVel.X, gameVel.Y, gameVel.Z, vlen(gameVel), at.X, at.Y, at.Z, vel.X, vel.Y, vel.Z, pos.X, pos.Y, pos.Z,
        f.t * 1000, string.format(", %d bounce(s)%s", f.bounces, f.rest and ", lying still" or "")))
end

-- The game ADDS its own impulse a tick or two after the spawn (first headset run). For forceS our velocity (and
-- tumble) is set every tick; afterwards, until HOLD_S, a jump that looks like the game's push is put back. A
-- velocity turned against ours = it bounced off something: left alone. A projectile handed over lying still is
-- held still (no falling velocity pushed into the floor it lies on).
local function holdVelocity(now)
    local c = corrected
    if c == nil then return end
    local t = now - c.at
    if t > HOLD_S or c.reapplied >= 2 then corrected = nil return end
    local v = getBodyVelocity(c.comp)
    local expected = c.rest and { X = 0, Y = 0, Z = 0 } or { X = c.vel.X, Y = c.vel.Y, Z = c.vel.Z + GRAVITY_Z * t }
    if not c.rest and vdot(v, expected) < 0 then corrected = nil return end
    if t <= c.forceS then
        setBodyVelocity(c.comp, expected)
        setSpin(c.comp, c.spin)
        return
    end
    local off = vlen({ X = v.X - expected.X, Y = v.Y - expected.Y, Z = v.Z - expected.Z })
    if off < math.max(150.0, vlen(expected) * 0.25) then return end
    local gameSpeed = vlen(c.gameVel)
    -- The game's own push makes the item FASTER than ours; slower or turned = it touched something (floor, wall) and
    -- is left alone. (Until 2026-12-15 a game spawn speed of 0 - always the case - counted every change as the game's
    -- push: the logs showed those "pushes" were the item landing, and putting ours back pushed it into the floor.)
    local likeGame = vlen(v) > vlen(expected) + 150.0
    if not likeGame and gameSpeed >= 50 then
        local d = vlen({ X = v.X - c.gameVel.X, Y = v.Y - c.gameVel.Y, Z = v.Z - (c.gameVel.Z + GRAVITY_Z * t) })
        likeGame = d < gameSpeed * 0.25
    end
    if likeGame then
        setBodyVelocity(c.comp, expected)
        c.reapplied = c.reapplied + 1
        log(string.format("game velocity (%.0f %.0f %.0f) appeared %.0f ms after the launch - ours put back", v.X, v.Y, v.Z, t * 1000))
    else
        corrected = nil
    end
end

-- ---------------------------------------------------------------------------------------
-- Pending throw: queued -> pressed for the game -> projectile found -> launched
-- ---------------------------------------------------------------------------------------
local function dropPending(text, refused)
    local p = pending
    pending = nil
    if p ~= nil then destroyProxy(p) end
    showHeld() -- nothing was thrown: the item is still in the hand
    restoreHand()
    restoreRate()
    endStabilize()
    setLast(text)
    log(text .. (p ~= nil and (" (montages: " .. table.concat(p.montageList, " ") .. ")") or ""))
    if refused then pulse("refused") end
end

local function beginTap(p, now)
    p.tapAt = now
    if p.queuedAt ~= nil then p.queuedFor = now - p.queuedAt end
    ensureClasses()
    p.isBolt = isBoltName(currentName)
    p.cls = p.isBolt and boltClass or grenadeClass
    local known, count = scanProjectiles(p.cls)
    p.known, p.lastCount = {}, count
    for address in pairs(known) do p.known[address] = true end
    if p.flight == nil then
        -- a chest draw: the item was not in hand at the release - the throw starts now, where it was let go
        -- (relative to the head, so walking meanwhile does not matter)
        local head = controllers.getControllerLocation(2)
        local start = p.relStart
        if head ~= nil then start = { X = head.X + p.relStart.X, Y = head.Y + p.relStart.Y, Z = head.Z + p.relStart.Z } end
        local held = heldItemMesh()
        local ignore = throwIgnoreList(held)
        start = safeStart(start, ignore)
        local rot0, jointInv = nil, nil
        if flag("showProxy") then
            local bone = itemBone(held)
            local _, boneRot = itemPoint(held, bone)
            p.proxy, jointInv = createProxy(held, bone)
            if p.proxy ~= nil then
                rot0 = (jointInv ~= nil) and boneRot or componentRotation(p.proxy)
                hideHeld(held, now)
                freeHand(now)
            end
        end
        local maxT = (p.proxy ~= nil) and FLIGHT_MAX_S or ((cfg().catchUp ~= false) and CATCHUP_MAX_S or 0)
        p.flight = newFlight(start, p.vel, now, maxT, throwSpin(p.vel, p.kind == "under"), ignore, rot0, jointInv)
        placeProxy(p, p.flight)
    elseif p.proxy == nil then
        -- no flying copy: start the projectile at most CATCHUP_MAX_S (+ the queued time) along its path
        p.flight.maxT = (cfg().catchUp ~= false) and (CATCHUP_MAX_S + (p.queuedFor or 0)) or 0
    end
    tapActive, tapKind, tapStartAt, tapDeadline, tapThrowSeenAt = true, (p.kind == "under") and "under" or "over", now, now + TAP_MAX_HOLD, nil
    equipLatchUntil = now + EQUIP_LATCH_S
    startRate()
    pulse("accept")
    log(string.format("press for the game (%s, %s) %.0f ms after the release; baseline scan %s actors",
        tostring(currentName), tapKind == "under" and "underarm" or "overarm", (now - p.at) * 1000, tostring(count)))
end

-- the injected press ends once the game's throw montage has run tapMinS (bounded by TAP_MAX_HOLD)
local function updateTap(now, kind)
    if not tapActive then return end
    if kind == "throw" and tapThrowSeenAt == nil then tapThrowSeenAt = now end
    local minS = num("tapMinS")
    if now > tapDeadline or (tapThrowSeenAt ~= nil and now - tapThrowSeenAt >= minS and now - tapStartAt >= minS) then
        tapActive = false
    end
end

-- One scan for our projectile; launches it when found. `where` ("tick" / "view") goes to the log.
local function findAndLaunch(p, now, where)
    local found, count = scanProjectiles(p.cls)
    p.lastCount = count
    local pawn = uevr.api:get_local_pawn(0)
    for address, actor in pairs(found) do
        if not p.known[address] then
            p.known[address] = true
            local okOurs, ours, why = pcall(isOurs, actor, pawn)
            if okOurs and ours then
                pending = nil
                log("projectile accepted (" .. tostring(why) .. ", found at " .. tostring(where) .. " time)")
                local ok, err = pcall(launch, actor, p, now)
                if not ok then
                    destroyProxy(p)
                    log("launch failed: " .. tostring(err))
                    setLast("launch failed: " .. tostring(err))
                end
                return true
            end
            log("projectile skipped: " .. tostring(okOurs and why or ours))
        end
    end
    return false
end

local function updatePending(now, name, kind)
    local p = pending
    if p == nil then return end
    local short = name or "-"
    if p.montages[short] == nil then
        p.montages[short] = true
        table.insert(p.montageList, string.format("%s@%.0fms", short, (now - p.at) * 1000))
    end
    if kind == "cancel" and not p.cancelLogged then
        p.cancelLogged = true
        log("the game played a cancel montage (" .. short .. ") after the press - the press was too short or refused")
    end
    if kind == "equip" then p.sawEquip = true end
    if p.flight ~= nil then advanceFlight(p, now) end

    if p.queued then
        local cap = (p.kind == "draw") and num("drawQueueMaxS") or num("queueMaxS")
        if now - p.queuedAt > cap then
            dropPending(string.format("still busy (%s) %.2f s after the release - throw dropped", short, now - p.queuedAt), true)
            return
        end
        if nameThrowable and not blocking(kind) then
            if p.kind == "draw" and currentName == p.drawFrom and not p.sawEquip and not (isThrowableName(p.drawFrom) and not isBoltName(p.drawFrom)) then
                dropPending("no grenade came out of the draw - nothing thrown", true)
                return
            end
            p.queued = false
            beginTap(p, now)
        end
        return
    end

    if now - p.tapAt > SPAWN_WAIT_S then
        dropPending(string.format("no projectile within %.1f s of the press (last scan: %s actors)", SPAWN_WAIT_S, tostring(p.lastCount)), true)
        return
    end
    findAndLaunch(p, now, "tick")
end

-- Projectile pick-up in the frame it spawned in (2026-12-16): the game spawns it during its tick at its own spawn
-- point (up to ~1.5 m from the flying copy). Found on the next pre-engine tick, it had been drawn there for one frame:
-- a flicker of a second grenade / bolt after the throw. The stereo view callback runs after the game's tick and before
-- the frame's transforms go to the renderer (basic.lua moves the weapon there for the same reason), so it is looked
-- for there first, once per frame (AFW calls it with view 0 only, native stereo with 0 and 1); the tick check above
-- stays as the fallback.
local frameIndex, viewScanFrame = 0, -1
uevr.sdk.callbacks.on_post_calculate_stereo_view_offset(function(device, view_index, world_to_meters, position, rotation, is_double)
    local p = pending
    if p == nil or p.tapAt == nil or p.queued or p.cls == nil or frameIndex == viewScanFrame then return end
    viewScanFrame = frameIndex
    local ok, err = pcall(findAndLaunch, p, os.clock(), "view")
    if not ok then log("view-time projectile check: " .. tostring(err)) end
end)

-- the animation stays fast while the throw / equip montages play; a different montage (hit reaction, death) or
-- none left after the launch ends it
local function updateRate(now, kind)
    if not rateActive then return end
    if now - rateAt > RATE_MAX_S then restoreRate() return end
    if kind == "other" and (pending == nil or pending.tapAt ~= nil) then restoreRate() return end
    if pending == nil and not blocking(kind) then restoreRate() return end
    applyRates()
end

-- a light tick on the hand when the next item is ready to throw
local function updateReady(now, kind)
    local r = readyState
    if r == nil then return end
    if now - r.since > READY_WAIT_S or pending ~= nil then readyState = nil return end
    if blocking(kind) then r.sawBlock = true return end
    if r.sawBlock and nameThrowable then
        readyState = nil
        pulse("ready")
    end
end

-- ---------------------------------------------------------------------------------------
-- Release
-- ---------------------------------------------------------------------------------------
local function applyAimAssist(start, dir, speed)
    if not flag("aimAssist") or lastGaze == nil then return dir, false end
    local head = controllers.getControllerLocation(2)
    if head == nil then return dir, false end
    local target = nil
    pcall(function()
        target = uevrUtils.getTargetLocation(head, uevrUtils.vector(lastGaze.X, lastGaze.Y, lastGaze.Z), 0,
            { uevr.api:get_local_pawn(0) }, false, 0, num("aimAssistRange"))
    end)
    if target == nil then return dir, false end
    local to = { X = target.X - start.X, Y = target.Y - start.Y, Z = target.Z - start.Z }
    local x = math.sqrt(to.X * to.X + to.Y * to.Y)
    local dh = math.sqrt(dir.X * dir.X + dir.Y * dir.Y)
    if x < 50 or dh < 0.01 then return dir, false end
    local cosYaw = (dir.X * to.X + dir.Y * to.Y) / (dh * x)
    if cosYaw < math.cos(math.rad(num("aimAssistConeDeg"))) then return dir, false end
    -- low arc reaching the target at this speed
    local g, v2, y = -GRAVITY_Z, speed * speed, to.Z
    local disc = v2 * v2 - g * (g * x * x + 2 * y * v2)
    if disc < 0 then return dir, false end -- out of reach: the player's own direction
    local theta = math.atan((v2 - math.sqrt(disc)) / (g * x))
    local c, s = math.cos(theta), math.sin(theta)
    return { X = to.X / x * c, Y = to.Y / x * c, Z = s }, true
end

local function handleRelease(now, kind, releaseKind)
    if pending ~= nil then
        -- the previous throw is still on its way (queued / pressed / projectile not found yet): one at a time
        setLast("previous throw still in progress - nothing thrown")
        log("release while the previous throw is still pending: refused")
        pulse("refused")
        return
    end
    local v, backward = peakVelocity(now)
    if v == nil or lastHand == nil then
        if backward then
            setLast("swing pointed backward - nothing thrown")
            log("release: the fastest motion pointed away from the gaze, nothing thrown")
            pulse("refused")
        else
            setLast("no hand motion measured - nothing thrown")
        end
        return
    end
    local handSpeed = vlen(v)
    if handSpeed < num("minSpeed", 120.0) then
        setLast(string.format("hand too slow (%.0f cm/s) - nothing thrown", handSpeed))
        log(string.format("release at %.0f cm/s: below the minimum, nothing thrown", handSpeed))
        return
    end
    local under = releaseKind == "under"
    -- a chest draw throws a grenade; otherwise the item in hand decides the cap
    local isBolt = releaseKind ~= "draw" and isBoltName(equippedName)
    local scale = under and num("underSpeedScale", 2.0) or num("speedScale", 3.5)
    local floor = under and num("underFloorSpeed", 250.0) or num("floorSpeed", 600.0)
    local maxSpeed = isBolt and num("boltMaxSpeed", num("maxSpeed", 2500.0)) or num("grenadeMaxSpeed")
    local exponent, ref = num("strengthExponent"), math.max(num("strengthRefSpeed"), 1)
    local shaped = handSpeed * (handSpeed / ref) ^ (exponent - 1)
    local speed = math.min(math.max(shaped * scale, floor), maxSpeed)
    -- direction: the hand's, pulled toward the gaze (a late release bends the swing down / sideways), then raised
    local d = { X = v.X / handSpeed, Y = v.Y / handSpeed, Z = v.Z / handSpeed }
    local a = num("assist", 0.5)
    if lastGaze ~= nil and a > 0 then
        d = { X = d.X + (lastGaze.X - d.X) * a, Y = d.Y + (lastGaze.Y - d.Y) * a, Z = d.Z + (lastGaze.Z - d.Z) * a }
    end
    if vlen(d) < 0.05 then d = { X = lastGaze.X, Y = lastGaze.Y, Z = lastGaze.Z } end
    local r = kismet_math_library:Conv_VectorToRotator(uevrUtils.vector(d.X, d.Y, d.Z))
    local fv = kismet_math_library:GetForwardVector(uevrUtils.rotator(math.min(r.Pitch + num("arc", 8.0), 89.0), r.Yaw, 0))
    local f = { X = fv.X, Y = fv.Y, Z = fv.Z }

    -- start: the held item (when it is a throwable), else a little ahead of the hand; never past what the head sees
    local held = nameThrowable and heldItemMesh() or nil
    local ignore = throwIgnoreList(held)
    -- the throw starts at the item itself (its visible point), not at its rig's origin
    local bone = itemBone(held)
    local start, boneRot = nil, nil
    if held ~= nil then start, boneRot = itemPoint(held, bone) end
    if start == nil then
        local dist = num("spawnDist", 20.0)
        start = { X = lastHand.X + f.X * dist, Y = lastHand.Y + f.Y * dist, Z = lastHand.Z + f.Z * dist }
    end
    start = safeStart(start, ignore)
    local assisted = false
    f, assisted = applyAimAssist(start, f, speed)
    local vel = { X = f.X * speed, Y = f.Y * speed, Z = f.Z * speed }
    if flag("inheritPawnVelocity") then
        pcall(function()
            local pv = uevr.api:get_local_pawn(0):GetVelocity()
            vel = { X = vel.X + pv.X, Y = vel.Y + pv.Y, Z = vel.Z + pv.Z }
        end)
    end

    local p = { kind = releaseKind, vel = vel, at = now, handSpeed = handSpeed, montages = {}, montageList = {},
        known = {}, lastCount = -1, drawFrom = (releaseKind == "draw") and drawNoteFrom or nil }
    if releaseKind == "draw" and not nameThrowable then
        local head = controllers.getControllerLocation(2)
        p.relStart = head and { X = start.X - head.X, Y = start.Y - head.Y, Z = start.Z - head.Z } or { X = 0, Y = 0, Z = 0 }
    else
        local rot0, jointInv = nil, nil
        if held ~= nil and flag("showProxy") then
            p.proxy, jointInv = createProxy(held, bone)
            if p.proxy ~= nil then
                rot0 = (jointInv ~= nil) and boneRot or componentRotation(p.proxy)
                hideHeld(held, now)
                freeHand(now)
            end
        end
        p.flight = newFlight(start, vel, now, (p.proxy ~= nil) and FLIGHT_MAX_S or ((cfg().catchUp ~= false) and CATCHUP_MAX_S or 0),
            throwSpin(vel, under), ignore, rot0, jointInv)
        placeProxy(p, p.flight)
    end
    pending = p
    startStabilize()
    log(string.format("release (%s, %s): hand %.0f cm/s -> throw %.0f cm/s%s, montage %s",
        tostring(currentName), releaseKind, handSpeed, speed, assisted and " (aim assist)" or "", tostring(kind)))

    local busy = blocking(kind) or not nameThrowable
    if busy and (flag("queueRelease") or releaseKind == "draw") then
        p.queued, p.queuedAt = true, now
        startRate() -- the equip / throw montage in the way runs fast, so the wait is short
        pulse("queued")
        log("queued: " .. (nameThrowable and ("the game is busy with " .. tostring(kind)) or "the item is not in hand yet"))
    elseif not nameThrowable then
        dropPending("no throwable in hand - nothing thrown", true)
    else
        beginTap(p, now)
    end
end

-- ---------------------------------------------------------------------------------------
-- Frame / input hooks
-- ---------------------------------------------------------------------------------------
local function updateEquipped(weaponName, now)
    if weaponName ~= lastWeaponName then
        lastWeaponName = weaponName
        currentName = weaponName
        -- A real weapon now: shown, and Entry attaches the hand to it (this tick, after this call). Another throwable
        -- while the hand is free: it stays hidden and the hand free (Entry skips its attach) until it is ready, then
        -- restoreHand puts the hand on it and shows it. Otherwise: shown at once, never left hidden.
        if not (handFreed ~= nil and isThrowableName(weaponName)) then
            handFreed = nil
            showHeld()
        end
        nameThrowable = isThrowableName(weaponName)
        local n = type(weaponName) == "string" and string.lower(weaponName) or ""
        nameOtherWeapon = not nameThrowable and string.sub(n, 1, 3) == "sk_"
        if nameThrowable then equippedName = weaponName end
    end
    -- right after a throw the game swaps the item (next grenade / previous weapon): keep holding the input back
    -- through that gap, unless a different real weapon is already in hand
    local latched = (pending ~= nil or now < equipLatchUntil) and not nameOtherWeapon
    local isNow = nameThrowable or latched
    if isNow ~= equipped then
        equipped = isNow
        if not equipped then
            if releaseRequested ~= "draw" then releaseRequested = false end
            clearSamples()
        end
    end
end

local function drawActive(now)
    return drawNote ~= nil and now - drawNote.at <= DRAW_NOTE_MAX_S
end

-- while the game was paused (menu) no tick ran: every running timer moves on by the gap
local function shiftTimers(gap)
    local p = pending
    if p ~= nil then
        p.at = p.at + gap
        if p.queuedAt then p.queuedAt = p.queuedAt + gap end
        if p.tapAt then p.tapAt = p.tapAt + gap end
        if p.flight then p.flight.start = p.flight.start + gap end
    end
    if heldHidden ~= nil then heldHidden.showAt = heldHidden.showAt + gap end
    if handFreed ~= nil then handFreed.since = handFreed.since + gap end
    if tapActive then
        tapStartAt, tapDeadline = tapStartAt + gap, tapDeadline + gap
        if tapThrowSeenAt then tapThrowSeenAt = tapThrowSeenAt + gap end
    end
    rateAt = rateAt + gap
    equipLatchUntil = equipLatchUntil + gap
    if stabilize ~= nil then stabilize.startedAt, stabilize.endAt = stabilize.startedAt + gap, stabilize.endAt + gap end
    if corrected ~= nil then corrected.at = corrected.at + gap end
    if readyState ~= nil then readyState.since = readyState.since + gap end
    if drawNote ~= nil then drawNote.at = drawNote.at + gap end
    if cameraBlend ~= nil then cameraBlend.startedAt = cameraBlend.startedAt + gap end
    clearSamples()
end

-- Called from Entry.lua's on_pre_engine_tick (gameplay only). weaponName = Entry's currentWeaponName.
function M.on_pre_engine_tick(delta, weaponName)
    local now = os.clock()
    if lastTickAt > 0 and now - lastTickAt > TICK_STALE_S then shiftTimers(now - lastTickAt) end
    lastTickAt = now
    frameIndex = frameIndex + 1 -- one view-time projectile check per frame
    updateEquipped(weaponName, now)

    local name, kind = nil, nil
    if pending ~= nil or rateActive or stabilize ~= nil or tapActive or readyState ~= nil or releaseRequested or handFreed ~= nil then
        name = charMontageName()
        kind = montageKind(name)
    end

    if pending ~= nil then
        local ok, err = pcall(updatePending, now, name, kind)
        if not ok then
            log("pending throw failed: " .. tostring(err))
            local p = pending
            pending = nil
            if p ~= nil then destroyProxy(p) end
            showHeld()
            restoreHand()
            restoreRate()
        end
    end
    updateTap(now, kind)
    if corrected ~= nil then
        local ok = pcall(holdVelocity, now)
        if not ok then corrected = nil end
    end
    if heldHidden ~= nil and now >= heldHidden.showAt then showHeld() end
    -- the hand back on the item once the throw is over and the next item is ready (no throw / equip animation left)
    if handFreed ~= nil then
        local age = now - handFreed.since
        if age > HAND_FREE_MAX_S or (pending == nil and not blocking(kind) and age >= HAND_BACK_MIN_S) then
            restoreHand()
        end
    end
    updateRate(now, kind)
    updateStabilize(now, kind)
    updateCameraBlend()
    updateReady(now, kind)
    saveOptions(false)

    local release = releaseRequested
    releaseRequested = false
    local sampling = M.isEnabled() and (equipped or drawActive(now) or release == "draw")
    if not sampling then
        clearSamples()
        return
    end
    local ok, err = pcall(function()
        sampleHand()
        if release then handleRelease(now, kind, release) end
    end)
    if not ok then log("tick: " .. tostring(err)) end
end

local function onXInput(state)
    local pad = state.Gamepad
    local now = os.clock()
    local trigger, gripDown = readPad(pad)
    -- a gesture key in flight zeroes the analog values (gesturekeys.lua): the trigger reading is not the player's
    local triggerValid = not analogSuppressed()
    local down
    if not triggerValid then
        down = rtHeld
    elseif rtHeld then
        down = trigger >= TRIGGER_RELEASE
    else
        down = trigger > TRIGGER_ARM
    end

    if tapActive then
        if now > tapDeadline then
            tapActive = false
        else
            if tapKind == "under" then writePad(pad, 0, true) else writePad(pad, 255, false) end
            rtHeld, gripHeld = down, gripDown
            return
        end
    end

    local owns = equipped and M.isEnabled() and now - lastTickAt <= TICK_STALE_S
    if not owns then
        -- a chest draw (gesture holds the grip) with another weapon still in hand: the grip release is the throw
        if drawActive(now) and M.isEnabled() and gripHeld and not gripDown then
            releaseRequested = "draw"
            drawNote = nil
        end
        rtHeld, gripHeld, waitAllUp = down, gripDown, false
        return
    end
    -- one throw per hold: after a release (thrown or not) both inputs must come up before the next one arms
    if waitAllUp then
        if not down and not gripDown then waitAllUp = false end
    elseif rtHeld and not down then
        releaseRequested, waitAllUp = "over", gripDown
    elseif gripHeld and not gripDown then
        if drawActive(now) then
            releaseRequested = "draw"
            drawNote = nil
        else
            -- a grip that a body-zone gesture claimed (holster etc.) is taken off the pad by the gesture code:
            -- that is not the player letting go
            local claimed = false
            pcall(function() claimed = throwGripAction():IsLocked() end)
            if not claimed then releaseRequested = "under" end
        end
        waitAllUp = down
    end
    rtHeld, gripHeld = down, gripDown
    writePad(pad, 0, false)
end

-- Called from Entry.lua's on_xinput_get_state after the other input modules (and before stalker2/gamepad.lua's
-- remap). Never throws: Entry calls it without pcall and the rest of its input chain must still run.
function M.on_xinput_get_state(state)
    if state == nil then return end
    local ok, err = pcall(onXInput, state)
    if not ok then log("input: " .. tostring(err)) end
end

-- stalker2/gripgesture.lua: grip body-zone gestures on the throwing hand wait for the grip release while the grip
-- is a throw input, and are dropped when that release was a swing.
_G.physicalThrowDefersGrip = function(gripAction)
    if not (equipped and M.isEnabled() and os.clock() - lastTickAt <= TICK_STALE_S) then return false end
    if gripAction == nil then return throwHand() == 1 end
    return gripAction == throwGripAction()
end
_G.physicalThrowWasSwing = function()
    local v = peakVelocity(os.clock())
    return v ~= nil and vlen(v) >= num("minSpeed", 120.0)
end
-- presets: the chest grenade gesture fired with the throwing hand (0 left, 1 right): its grip release is a throw
_G.physicalThrowNoteDraw = function(hand)
    if not M.isEnabled() or hand ~= throwHand() then return end
    drawNote = { at = os.clock() }
    drawNoteFrom = currentName
end
-- stalker2/gamepad.lua: while a throwable is held the game's LT (weak / underarm throw) comes only from here.
-- nil = not ours (normal mapping).
_G.physicalThrowWeakLT = function()
    if tapActive and tapKind == "under" and os.clock() <= tapDeadline then return 255 end
    if equipped and M.isEnabled() and os.clock() - lastTickAt <= TICK_STALE_S then return 0 end
    return nil
end

-- World references die with the level (save load, death): forget them, never touch them.
function M.onLevelChange()
    pending, corrected, releaseRequested = nil, nil, false
    heldHidden, handFreed = nil, nil
    tapActive, drawNote, readyState = false, nil, nil
    rtHeld, gripHeld, waitAllUp = false, false, false
    stabilize, cameraBlend = nil, nil
    parkedCamera, modifierUsers = nil, {}
    rateActive, rateComps = false, {}
    equipLatchUntil = 0
    clearSamples()
end

function M.reset()
    local p = pending
    pending, corrected, releaseRequested = nil, nil, false
    tapActive, drawNote, readyState = false, nil, nil
    rtHeld, gripHeld, waitAllUp = false, false, false
    if p ~= nil then destroyProxy(p) end
    showHeld()
    restoreHand()
    clearSamples()
    restoreRate()
    endStabilize(true)
    finishCameraBlend()
    saveOptions(true)
end

-- ---------------------------------------------------------------------------------------
-- Tuning UI (called by Entry.lua inside its "Physical Throws" tree). Returns true when something changed.
-- ---------------------------------------------------------------------------------------
function M.drawExtraTuningUI()
    if imgui == nil then return false end
    local c = cfg()
    local changed = false
    local function checkbox(label, key)
        local ch, v = imgui.checkbox(label, flag(key))
        if ch then c[key] = v; changed = true end
    end
    local function slider(label, key, lo, hi)
        local ch, v = imgui.slider_float(label, num(key), lo, hi)
        if ch then c[key] = v; changed = true end
    end
    imgui.text("Timing")
    checkbox("Queue releases during equip / throw animations##pt", "queueRelease")
    slider("Queue wait max (s)##pt", "queueMaxS", 0.1, 1.0)
    slider("Chest draw + throw wait max (s)##pt", "drawQueueMaxS", 0.3, 2.5)
    slider("Game press min after throw anim starts (s)##pt", "tapMinS", 0.03, 0.2)
    imgui.text("Strength")
    slider("Grenade max speed (cm/s)##pt", "grenadeMaxSpeed", 500.0, 4000.0)
    slider("Bolt max speed (cm/s)##pt", "boltMaxSpeed", 500.0, 4000.0)
    slider("Strength curve exponent##pt", "strengthExponent", 0.7, 1.6)
    slider("Strength curve reference hand speed (cm/s)##pt", "strengthRefSpeed", 200.0, 1200.0)
    checkbox("Add player movement to the throw##pt", "inheritPawnVelocity")
    slider("Backward limit (swing vs gaze, -1..0.5)##pt", "forwardMinDot", -1.0, 0.5)
    slider("Velocity forced after launch (s)##pt", "forceHoldS", 0.0, 0.2)
    imgui.text("Aim")
    checkbox("Aim assist (arc to the gaze target)##pt", "aimAssist")
    slider("Aim assist cone (deg)##pt", "aimAssistConeDeg", 2.0, 12.0)
    slider("Aim assist range (cm)##pt", "aimAssistRange", 500.0, 6000.0)
    imgui.text("Feedback")
    checkbox("Flying copy of the item from the hand##pt", "showProxy")
    checkbox("Hide the item in the hand while its copy flies##pt", "hideHeldItem")
    checkbox("Hand off the item while it is thrown (no game throw animation on the hand)##pt", "freeHandOnThrow")
    slider("Tumble of the thrown item (deg/s, 0 = none)##pt", "spinDegS", 0.0, 1440.0)
    checkbox("Haptics (thrown / queued / refused / ready)##pt", "haptics")
    if changed then
        optionsDirty = true
        saveOptions(false)
    end
    return changed
end

return M
