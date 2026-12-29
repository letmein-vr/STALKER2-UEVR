-- manual_pump.lua
-- Manual pump for pump-action shotguns (2026-12-02).
--
-- Game facts (MCP 2026-12-02, M860 = SK_m86000): the pump (fore-end) is the rig joint jnt_bolt_action, a child of
-- jnt_offset; the fore-end mesh SM_shg_m86000_grip_long and the action bars SM_wpn_m86000_SM_bolt_action hang on it.
-- After every shot the game's own animation drives that joint back and forward (and the game's left-hand target,
-- rig jnt_l_hand, rides along). Nothing about ammo is touched here: the game still fires and chambers by itself.
-- The spent shell is NOT a Niagara casing in first person (in-mod recording 2026-12-02: no Niagara component appears
-- after a shot): it is the static mesh SM_amm_m86000_SM_bullet_shell on the rig joint jnt_bullet_shell (child of
-- jnt_offset), which the game animates out of the ejection port with the pump - from (17.7, ~1, 7) in jnt_offset to
-- (22, 43, 11) in 0.2 s, ~320 deg of yaw tumble - then snaps it back inside the gun.
--
-- What this module does (option Config.manualShotgunPump):
--   * learns per rig (data/manual_pump.json): the pump joint's rest and stroke from the game's own post-shot pump, and
--     confirms it is a PUMP (the game's left-hand target travels with it; a semi-auto bolt does not take the hand).
--     The first shot with a new shotgun plays natively and teaches it. The first shell ejection the game animates also
--     teaches the ejection port pose and the shell's eject velocity / tumble (eject).
--   * a shot = the game starting its pump (joint > 1.5 cm behind rest, no reload / montage). From then until the player
--     pumps, the trigger is held back (and once more until released, so a held trigger never fires on completion).
--   * the pump parts (every static mesh on the pump joint) are held where the player's hand puts them: the game's own
--     pump motion is cancelled (rel X = base + (rest - live) - d) in post-stereo view 0, like rack_slide.lua.
--   * the pump is worked while two-handing (left hand on the fore-end): d = left controller travel back along the
--     receiver axis, 0..stroke; back past 90 % then forward to 12 % = chambered (haptics at both ends).
--   * the spent shell: the game's animated shell part is hidden while the option runs; when the player's pump passes
--     EJECT_FRACTION of the stroke, a copy of the shell mesh is thrown from the ejection port with the learned velocity
--     (+ a little lift, + the gun's own velocity) and simulated here: gravity, tumble, a line trace per frame, bounces
--     off what it hits (restitution / friction), comes to rest lying on its side, and is removed after SHELL_REST_S.
--   * game_left_grip.lua anchors the two-handed left hand on the fore-end part (handAnchor), so the hand rides it.
--
-- API (Entry.lua): update(ctx) pre-engine tick, on_xinput_get_state(state), anchorKey(), handAnchor(weaponMesh),
-- statusText(), forgetLearned(), onLevelChange().

local uevrUtils = require("libs/uevr_utils")
local assets = require("stalker2.assets")
local controllers = require("libs/controllers")
local Config = require("Config.CONFIG") -- dot-form: see ptm_manual_reload.lua
local gameState = require("stalker2.gamestate")
local gunKick = require("stalker2.gun_kick")

local M = {}

local DATA_FILE = "manual_pump.json"
local VERSION = 1
local RECEIVER_JOINT = "jnt_offset"
local HAND_JOINT = "jnt_l_hand"
local SHELL_JOINT = "jnt_bullet_shell"
-- exact name first, then substrings. SPSA (SK_spsa00, 2026-12-02 MCP): the fore-end joint is "jnt_pomp_action"
local PUMP_JOINT_KEYS = { "jnt_bolt_action", "pump", "pomp", "forend", "fore_end" }
local RTS_WORLD, RTS_COMPONENT, RTS_PARENT_BONE = 0, 2, 3
local MIN_STROKE_CM = 3.0       -- learned travel below this: not a pump
local HAND_FOLLOW_FRACTION = 0.5 -- the game's left-hand target must travel at least this share of the stroke
local SHOT_CM = 1.5             -- the game's pump this far behind rest = a shot was fired
local HOME_CM = 0.3             -- the game's pump this close to rest = home (shot detection re-armed)
local FULL_BACK_FRACTION = 0.9
local CLOSED_FRACTION = 0.12
local EQUIP_SETTLE_S = 1.0
local TRIGGER_RAW_HELD = 30
local SAVE_DELAY_S = 2.0

-- spent shell
local EJECT_FRACTION = 0.55     -- the shell leaves the port once the player's pump passes this share of the stroke
local EJECT_LEARN_S = 0.4       -- window after a shot in which the game's animated ejection is sampled
local EJECT_LEARN_MIN_CM = 1.0  -- the shell joint this far sideways = it has left the chamber
local EJECT_LEARN_DT = 0.08     -- velocity sampled over this long
local EJECT_LIFT_CMS = 70.0     -- extra upward kick (cm/s): the animated arc is flat, a real shell pops up
local EJECT_JITTER = 0.15       -- +- share of random variation in speed / spin
local GRAVITY = -980.0          -- cm/s^2
local RESTITUTION = 0.35
local FRICTION = 0.55           -- tangential speed kept per bounce
local REST_SPEED = 40.0         -- below this after a bounce on a floor-like surface: lie still
local SHELL_RADIUS = 1.2        -- cm, keeps the shell out of the surface it lies on
local SHELL_REST_S = 20.0       -- a shell on the ground disappears after this
local SHELL_FLIGHT_MAX_S = 5.0  -- never landed (fell off the world): removed
local SHELL_MAX = 12
local SHELL_SOUND = true        -- the game's SFX_Shell_Collision on the first bounce (switched off on any error)

local learned = nil             -- [rig asset name] = { joint, rest, min, handMax, handMin, pump, stroke, eject, v }
local dirtyAt = nil
local cur = nil                 -- the held weapon: { wm, addr, asset, joint, parts, handPart, shellPart, shellMesh, since }
local state = "ready"           -- "ready" | "needPump"
local d = 0                     -- pump travel the player has put in (cm, toward the stock)
local grabStart = nil           -- pull distance at which d was 0 for the current grab
local fullBack = false
local armed = false             -- shot detection live (the game's pump joint has been home since the last shot)
local triggerLatch = false
local pumpWanted = false        -- this frame: option on, learned pump, not busy (drives the overrides)
local ejected = false           -- this cycle's shell has left the gun
local ejectLearn = nil          -- { since, p0, r0, t0 } while sampling the game's ejection
local shells = {}               -- flying / resting shell copies
local gunPrev = nil             -- { x, y, z, t } receiver world location last post-stereo frame (gun velocity)
local gunVel = { X = 0, Y = 0, Z = 0 }
local lastSimAt = nil

local function log(msg)
    pcall(function() uevr.params.functions.log_info("[ManualPump] " .. msg) end)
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

local function enabled() return Config.manualShotgunPump == true end

local function haptic(hand, duration, amplitude)
    pcall(function() uevrUtils.triggerHapticVibration(hand, 0, duration, 1000, amplitude) end)
end

local function jitter() return 1 + (math.random() * 2 - 1) * EJECT_JITTER end

-- ---------------------------------------------------------------------------------------
-- Persistence
-- ---------------------------------------------------------------------------------------
local function load()
    if learned ~= nil then return end
    learned = {}
    pcall(function()
        local t = json.load_file(DATA_FILE)
        if type(t) == "table" and type(t.rigs) == "table" then learned = t.rigs end
    end)
end

local function saveSoon() dirtyAt = dirtyAt or os.clock() end

local function saveNow()
    dirtyAt = nil
    pcall(function() json.dump_file(DATA_FILE, { version = VERSION, rigs = learned }, 1) end)
end

-- ---------------------------------------------------------------------------------------
-- Weapon / parts
-- ---------------------------------------------------------------------------------------
local function assetName(wm)
    local name = nil
    pcall(function() name = wm.SkeletalMesh:get_fname():to_string() end)
    return name
end

local function findPumpJoint(wm)
    local names = {}
    pcall(function()
        local n = wm:GetNumBones()
        for i = 0, n - 1 do table.insert(names, wm:GetBoneName(i):to_string()) end
    end)
    for _, key in ipairs(PUMP_JOINT_KEYS) do
        for _, name in ipairs(names) do
            if name == key then return name end
        end
    end
    for i = 2, #PUMP_JOINT_KEYS do
        for _, name in ipairs(names) do
            if string.find(string.lower(name), PUMP_JOINT_KEYS[i], 1, true) then return name end
        end
    end
    return nil
end

local function jointX(wm, joint)
    local x = nil
    pcall(function() x = wm:GetSocketTransform(fname(joint), RTS_PARENT_BONE).Translation.X end)
    return x
end

-- every static mesh on the pump joint (with its untouched relative transform), the hand part among them, and the
-- spent-shell part on jnt_bullet_shell
local function scanParts(wm, joint)
    local parts, handPart, shellPart, shellMesh = {}, nil, nil, nil
    pcall(function()
        for _, child in ipairs(wm.AttachChildren or {}) do
            local socket = nil
            pcall(function() socket = child.AttachSocketName:to_string() end)
            local mesh = nil
            pcall(function() mesh = child.StaticMesh end)
            if socket == SHELL_JOINT and mesh ~= nil then
                shellPart, shellMesh = child, mesh
            elseif socket == joint and mesh ~= nil then
                local l, r = child.RelativeLocation, child.RelativeRotation
                local part = { component = child, base = { x = l.X, y = l.Y, z = l.Z }, rot = { r.Pitch, r.Yaw, r.Roll } }
                table.insert(parts, part)
                local meshName = ""
                pcall(function() meshName = string.lower(mesh:get_fname():to_string()) end)
                local preferred = string.find(meshName, "grip", 1, true) ~= nil or string.find(meshName, "pump", 1, true) ~= nil
                    or string.find(meshName, "pomp", 1, true) ~= nil or string.find(meshName, "forend", 1, true) ~= nil
                if handPart == nil or (preferred and not handPart.preferred) then
                    handPart = part
                    handPart.preferred = preferred
                end
            end
        end
    end)
    return parts, handPart, shellPart, shellMesh
end

local function applyParts(offset)
    if cur == nil then return end
    for _, part in ipairs(cur.parts) do
        pcall(function()
            part.component:K2_SetRelativeLocation(uevrUtils.vector(part.base.x + offset, part.base.y, part.base.z),
                false, reusable_hit_result, false)
        end)
    end
    cur.offsetApplied = offset ~= 0
end

-- The game's animated shell part: hidden for as long as the option runs on a learned pump (re-asserted every tick -
-- a cached flag let it come back: a second shell sometimes showed, 2026-12-02), shown again only when the option is
-- off / the weapon changes.
local function setGameShellHidden(hidden)
    if cur == nil or cur.shellPart == nil then return end
    if not hidden and not cur.shellHidden then return end
    pcall(function()
        if cur.shellPart:IsVisible() == hidden then cur.shellPart:SetVisibility(not hidden, false) end
    end)
    cur.shellHidden = hidden
end

local function restoreParts()
    if cur ~= nil and cur.offsetApplied then applyParts(0) end
end

local function resetPump()
    state, d, grabStart, fullBack, armed, ejected = "ready", 0, nil, false, false, false
end

local function learnedFor(asset)
    load()
    local L = asset and learned[asset] or nil
    if type(L) ~= "table" or L.v ~= VERSION then return nil end
    return L
end

-- ---------------------------------------------------------------------------------------
-- Learning (every non-busy tick on a shotgun with a pump joint, until confirmed)
-- ---------------------------------------------------------------------------------------
local function learnTick(wm, asset, joint)
    local L = learnedFor(asset)
    if L ~= nil and L.pump ~= nil then return end -- decided (pump = true / false)
    local x, hx = jointX(wm, joint), jointX(wm, HAND_JOINT)
    if x == nil or hx == nil then return end
    if L == nil then
        L = { joint = joint, rest = x, min = x, handMax = hx, handMin = hx, v = VERSION }
        learned[asset] = L
    end
    if x > L.rest then L.rest = x end
    if x < L.min then L.min = x end
    if hx > L.handMax then L.handMax = hx end
    if hx < L.handMin then L.handMin = hx end
    local stroke = L.rest - L.min
    if stroke >= MIN_STROKE_CM and x >= L.rest - 0.2 then
        -- a full cycle has been seen and the joint is home again: decide
        local handTravel = L.handMax - L.handMin
        L.stroke = stroke
        L.pump = handTravel >= stroke * HAND_FOLLOW_FRACTION
        log(string.format("%s: %s, joint %s stroke %.1f cm, game left hand travel %.1f cm", asset,
            L.pump and "PUMP learned" or "not a pump (the game's left hand stays put)", joint, stroke, handTravel))
        saveSoon()
    end
end

-- the game's own animated ejection after a shot: port pose (jnt_offset frame) + shell velocity and yaw tumble
local function ejectLearnTick(now, wm, L)
    if ejectLearn == nil then return end
    if now - ejectLearn.since > EJECT_LEARN_S or L.eject ~= nil then ejectLearn = nil return end
    pcall(function()
        local t = wm:GetSocketTransform(fname(SHELL_JOINT), RTS_PARENT_BONE)
        local p = t.Translation
        local r = kismet_math_library:Quat_Rotator(t.Rotation)
        if ejectLearn.p0 == nil then
            if math.abs(p.Y) >= EJECT_LEARN_MIN_CM then
                ejectLearn.p0 = { p.X, p.Y, p.Z }
                ejectLearn.r0 = { r.Pitch, r.Yaw, r.Roll }
                ejectLearn.t0 = now
            end
        elseif now - ejectLearn.t0 >= EJECT_LEARN_DT then
            local dt = now - ejectLearn.t0
            local p0, r0 = ejectLearn.p0, ejectLearn.r0
            local yawRate = (((r.Yaw - r0[2]) + 180) % 360 - 180) / dt
            L.eject = { loc = p0, rot = r0, vel = { (p.X - p0[1]) / dt, (p.Y - p0[2]) / dt, (p.Z - p0[3]) / dt },
                yawRate = yawRate }
            log(string.format("%s: shell ejection learned, port (%.1f %.1f %.1f), velocity (%.0f %.0f %.0f) cm/s, tumble %.0f deg/s",
                cur.asset, p0[1], p0[2], p0[3], L.eject.vel[1], L.eject.vel[2], L.eject.vel[3], yawRate))
            saveSoon()
            ejectLearn = nil
        end
    end)
end

-- ---------------------------------------------------------------------------------------
-- Spent shells: thrown copies of the game's shell mesh, simulated here
-- ---------------------------------------------------------------------------------------
local smClass, akStatics = nil, nil
local SHELL_SOUND_ASSET = "AkAudioEvent /Game/_STALKER2/Audio/WwiseAudio/Events/Weapons/Weapon_Related/Bullets/SFX_Shell_Collision.SFX_Shell_Collision"

local function destroyShell(s)
    if s.destroy ~= nil then pcall(s.destroy) return end -- dropComponent: the owner knows its parts
    pcall(function() s.comp:K2_DestroyComponent(s.comp) end)
end

local function playShellSound(loc)
    if not SHELL_SOUND then return end
    local ok, err = pcall(function()
        if akStatics == nil then
            akStatics = uevrUtils.find_default_instance("Class /Script/AkAudio.AkGameplayStatics") or false
        end
        if akStatics == false or not assets.quick() then return end
        -- Asked for every time, never kept (2026-12-29): the game unloads it, e.g. with a save load, and the first casing
        -- after that made the game read a freed object - a fault in the middle of the game's code, caught by UEVR.
        local shellSound = assets.find(SHELL_SOUND_ASSET)
        if shellSound == nil then return end
        akStatics:PostEventAtLocation(shellSound, uevrUtils.vector(loc.X, loc.Y, loc.Z), uevrUtils.rotator(0, 0, 0),
            uevrUtils.get_world())
    end)
    if not ok then
        SHELL_SOUND = false -- wrong call shape for this Wwise version: stay silent from now on
        log("shell sound off: " .. tostring(err))
    end
end

-- wm: the gun it leaves, mesh: the casing, e = { loc, rot, vel, yawRate } in the receiver's frame, gv: the gun's velocity
local function throwShell(wm, shellMesh, e, gv)
    local ok, err = pcall(function()
        local pawn = uevr.api:get_local_pawn(0)
        if pawn == nil then return end
        if smClass == nil then smClass = uevrUtils.get_class("Class /Script/Engine.StaticMeshComponent") end
        local comp = uevr.api:add_component_by_class(pawn, smClass)
        if comp == nil then return end
        comp:SetStaticMesh(shellMesh)
        comp:SetCollisionEnabled(0)
        comp:SetAbsolute(true, true, true) -- world space: never dragged along by the pawn
        pcall(function() uevrUtils.fixMeshFOV(comp, "ForegroundFOVEnabled", 0.0, false, false, false) end)

        local offT = wm:GetSocketTransform(fname(RECEIVER_JOINT), RTS_WORLD)
        local localT = kismet_math_library:MakeTransform(uevrUtils.vector(e.loc[1], e.loc[2], e.loc[3]),
            uevrUtils.rotator(e.rot[1], e.rot[2], e.rot[3]), uevrUtils.vector(1, 1, 1))
        local w = kismet_math_library:ComposeTransforms(localT, offT)
        local k = jitter()
        local v = kismet_math_library:TransformDirection(offT, uevrUtils.vector(e.vel[1] * k, e.vel[2] * k, e.vel[3] * k))
        local r = kismet_math_library:Quat_Rotator(w.Rotation)
        -- the shell's traces ignore the player and the shotgun's own actor (it starts at the ejection port)
        local ignore = { pawn }
        pcall(function()
            local owner = wm:GetOwner()
            if owner ~= nil and owner:get_address() ~= pawn:get_address() then ignore[#ignore + 1] = owner end
        end)
        local s = {
            ignore = ignore,
            comp = comp,
            pos = { X = w.Translation.X, Y = w.Translation.Y, Z = w.Translation.Z },
            vel = { X = v.X + gv.X, Y = v.Y + gv.Y, Z = v.Z + gv.Z + EJECT_LIFT_CMS * jitter() },
            rot = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll },
            spin = { Pitch = (math.random() * 2 - 1) * 400, Yaw = (e.yawRate or 0) * 0.8 * jitter(), Roll = (math.random() * 2 - 1) * 200 },
            t0 = os.clock(), restAt = nil, bounces = 0,
        }
        comp:K2_SetWorldLocationAndRotation(uevrUtils.vector(s.pos.X, s.pos.Y, s.pos.Z),
            uevrUtils.rotator(s.rot.Pitch, s.rot.Yaw, s.rot.Roll), false, reusable_hit_result, true)
        table.insert(shells, s)
        while #shells > SHELL_MAX do
            destroyShell(shells[1])
            table.remove(shells, 1)
        end
    end)
    if not ok then log("spawn shell: " .. tostring(err)) end
end

local function spawnShell(L)
    if L.eject == nil or cur == nil or cur.shellMesh == nil or not isAlive(cur.wm) then return end
    throwShell(cur.wm, cur.shellMesh, L.eject, gunVel)
end

-- the same thrown casing for other hand-worked actions (manual_bolt.lua)
function M.throwShell(wm, shellMesh, eject)
    if wm == nil or shellMesh == nil or eject == nil then return end
    throwShell(wm, shellMesh, eject, { X = 0, Y = 0, Z = 0 })
end

-- a round let go of by the hand (ptm_manual_reload.lua dropShell): the same fall, from loc / rot with velocity vel (cm/s)
function M.dropRound(wm, mesh, loc, rot, vel)
    local ok, err = pcall(function()
        local pawn = uevr.api:get_local_pawn(0)
        if pawn == nil or mesh == nil then return end
        if smClass == nil then smClass = uevrUtils.get_class("Class /Script/Engine.StaticMeshComponent") end
        local comp = uevr.api:add_component_by_class(pawn, smClass)
        if comp == nil then return end
        comp:SetStaticMesh(mesh)
        comp:SetCollisionEnabled(0)
        comp:SetAbsolute(true, true, true)
        pcall(function() uevrUtils.fixMeshFOV(comp, "ForegroundFOVEnabled", 0.0, false, false, false) end)
        local ignore = { pawn }
        pcall(function()
            local owner = wm and wm:GetOwner()
            if owner ~= nil and owner:get_address() ~= pawn:get_address() then ignore[#ignore + 1] = owner end
        end)
        local radius = nil
        pcall(function()
            local b = mesh:GetBounds().BoxExtent
            radius = math.max(0.4, math.min(6, b.X, b.Y, b.Z))
        end)
        local function rnd(k) return (math.random() * 2 - 1) * k end
        local s = {
            ignore = ignore, comp = comp, radius = radius, flat = true,
            pos = { X = loc.X, Y = loc.Y, Z = loc.Z }, vel = { X = vel.X, Y = vel.Y, Z = vel.Z },
            rot = { Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = rot.Roll },
            spin = { Pitch = rnd(120), Yaw = rnd(90), Roll = rnd(120) },
            t0 = os.clock(), restAt = nil, bounces = 0,
        }
        comp:K2_SetWorldLocationAndRotation(uevrUtils.vector(s.pos.X, s.pos.Y, s.pos.Z),
            uevrUtils.rotator(s.rot.Pitch, s.rot.Yaw, s.rot.Roll), false, reusable_hit_result, true)
        table.insert(shells, s)
        while #shells > SHELL_MAX do
            destroyShell(shells[1])
            table.remove(shells, 1)
        end
    end)
    if not ok then log("drop round: " .. tostring(err)) end
end

-- A magazine let go of by the hand that the engine cannot simulate (ptm_manual_reload.lua dropHeldMag): the held
-- component itself, parts attached to it included, takes the same fall and ends up on its side. destroy() removes it
-- after the fall. False = not taken over, the caller still owns it.
function M.dropComponent(wm, comp, vel, destroy)
    local ok, err = pcall(function()
        local pawn = uevr.api:get_local_pawn(0)
        if pawn == nil or comp == nil then error("no pawn / component") end
        comp:K2_DetachFromComponent(1, 1, 1, true)
        local loc, rot = comp:K2_GetComponentLocation(), comp:K2_GetComponentRotation()
        comp:SetAbsolute(true, true, true)
        local ignore = { pawn }
        pcall(function()
            local owner = wm and wm:GetOwner()
            if owner ~= nil and owner:get_address() ~= pawn:get_address() then ignore[#ignore + 1] = owner end
        end)
        local radius = 3
        pcall(function()
            local b = comp.StaticMesh:GetBounds().BoxExtent
            radius = math.max(0.4, math.min(6, b.X, b.Y, b.Z))
        end)
        local function rnd(k) return (math.random() * 2 - 1) * k end
        local s = {
            ignore = ignore, comp = comp, radius = radius, flat = "side", destroy = destroy,
            pos = { X = loc.X, Y = loc.Y, Z = loc.Z }, vel = { X = vel.X, Y = vel.Y, Z = vel.Z },
            rot = { Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = rot.Roll },
            spin = { Pitch = rnd(60), Yaw = rnd(45), Roll = rnd(60) },
            t0 = os.clock(), restAt = nil, bounces = 0,
        }
        comp:K2_SetWorldLocationAndRotation(uevrUtils.vector(s.pos.X, s.pos.Y, s.pos.Z),
            uevrUtils.rotator(s.rot.Pitch, s.rot.Yaw, s.rot.Roll), false, reusable_hit_result, true)
        table.insert(shells, s)
        while #shells > SHELL_MAX do
            destroyShell(shells[1])
            table.remove(shells, 1)
        end
    end)
    if not ok then log("drop component: " .. tostring(err)) end
    return ok
end

-- a dropped round that came to rest tips over onto its side (its axis is the mesh's X or Y, both level at 0 / 180;
-- flat = "side", a magazine: its long axis is the mesh's Z, level at roll 90 / -90)
local FLAT_S = 0.12
local function layFlat(s, now)
    if s.flatDone then return end
    if s.flatFrom == nil then
        local function level(a) return math.floor(a / 180 + 0.5) * 180 end
        s.flatFrom = { p = s.rot.Pitch, r = s.rot.Roll }
        s.flatTo = { p = level(s.rot.Pitch), r = level(s.rot.Roll) }
        if s.flat == "side" then s.flatTo.r = level(s.rot.Roll - 90) + 90 end
    end
    local t = math.min((now - s.restAt) / FLAT_S, 1)
    s.rot.Pitch = s.flatFrom.p + (s.flatTo.p - s.flatFrom.p) * t
    s.rot.Roll = s.flatFrom.r + (s.flatTo.r - s.flatFrom.r) * t
    if t >= 1 then s.flatDone = true end
    pcall(function()
        s.comp:K2_SetWorldLocationAndRotation(uevrUtils.vector(s.pos.X, s.pos.Y, s.pos.Z),
            uevrUtils.rotator(s.rot.Pitch, s.rot.Yaw, s.rot.Roll), false, reusable_hit_result, true)
    end)
end

local function stepShell(s, now, dt, pawn)
    local v = s.vel
    local radius = s.radius or SHELL_RADIUS
    v.Z = v.Z + GRAVITY * dt
    local np = { X = s.pos.X + v.X * dt, Y = s.pos.Y + v.Y * dt, Z = s.pos.Z + v.Z * dt }
    local dx, dy, dz = np.X - s.pos.X, np.Y - s.pos.Y, np.Z - s.pos.Z
    local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
    if dist > 0.01 then
        local hit = nil
        pcall(function()
            -- (until 2026-12-15 this trace silently never hit: uevrUtils.getLineTraceHitResult threw on these
            -- uevrUtils.vector() arguments - fixed in the library - so the shell never bounced)
            local h = uevrUtils.getLineTraceHitResult(uevrUtils.vector(s.pos.X, s.pos.Y, s.pos.Z),
                uevrUtils.vector(dx / dist, dy / dist, dz / dist), 0, false, s.ignore or { pawn }, nil, dist + radius)
            if h ~= nil then
                hit = { loc = { X = h.Location.X, Y = h.Location.Y, Z = h.Location.Z },
                    n = { X = h.ImpactNormal.X, Y = h.ImpactNormal.Y, Z = h.ImpactNormal.Z } }
            end
        end)
        if hit ~= nil then
            local n = hit.n
            np = { X = hit.loc.X + n.X * radius, Y = hit.loc.Y + n.Y * radius, Z = hit.loc.Z + n.Z * radius }
            local vn = v.X * n.X + v.Y * n.Y + v.Z * n.Z
            if vn < 0 then
                -- split into normal / tangential, bounce the normal part, drag the tangential part
                local tx, ty, tz = v.X - n.X * vn, v.Y - n.Y * vn, v.Z - n.Z * vn
                v.X = tx * FRICTION - n.X * vn * RESTITUTION
                v.Y = ty * FRICTION - n.Y * vn * RESTITUTION
                v.Z = tz * FRICTION - n.Z * vn * RESTITUTION
            end
            s.spin.Pitch = s.spin.Pitch * 0.5 + (math.random() * 2 - 1) * 150
            s.spin.Yaw = s.spin.Yaw * 0.5
            s.spin.Roll = s.spin.Roll * 0.5 + (math.random() * 2 - 1) * 150
            s.bounces = s.bounces + 1
            if s.bounces == 1 then playShellSound(hit.loc) end
            local speed = math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z)
            if speed < REST_SPEED and n.Z > 0.6 then
                -- lie still on its side
                s.restAt = now
                if not s.flat then
                    s.rot.Pitch = 0
                    s.rot.Roll = (math.random() < 0.5) and 90 or -90
                end
            end
        end
    end
    s.pos = np
    if s.restAt == nil then
        s.rot.Pitch = s.rot.Pitch + s.spin.Pitch * dt
        s.rot.Yaw = s.rot.Yaw + s.spin.Yaw * dt
        s.rot.Roll = s.rot.Roll + s.spin.Roll * dt
    end
    pcall(function()
        s.comp:K2_SetWorldLocationAndRotation(uevrUtils.vector(s.pos.X, s.pos.Y, s.pos.Z),
            uevrUtils.rotator(s.rot.Pitch, s.rot.Yaw, s.rot.Roll), false, reusable_hit_result, true)
    end)
end

local function simulateShells(now)
    local dt = lastSimAt and (now - lastSimAt) or 0
    lastSimAt = now
    if #shells == 0 then return end
    if dt > 0.05 then dt = 0.05 end -- hitch: never tunnel through the floor
    local pawn = uevr.api:get_local_pawn(0)
    for i = #shells, 1, -1 do
        local s = shells[i]
        if not isAlive(s.comp) then
            table.remove(shells, i)
        elseif s.restAt ~= nil then
            if now - s.restAt > SHELL_REST_S then
                destroyShell(s)
                table.remove(shells, i)
            elseif s.flat then
                layFlat(s, now)
            end
        elseif now - s.t0 > SHELL_FLIGHT_MAX_S then
            destroyShell(s)
            table.remove(shells, i)
        elseif dt > 0 then
            stepShell(s, now, dt, pawn)
        end
    end
end

-- ---------------------------------------------------------------------------------------
-- The game's own Niagara casing: the shoot montages also carry AnimNotify_SpawnParticle (C++, MG_m860_fp_shoot at
-- 0.77 s: NS_Shell_12x70_M860 at jnt_bullet_shell, with collision) - suspected second shell (2026-12-02: still
-- there with the animated part hidden every tick). While the option runs, the shell systems of the shotgun SHOOT
-- notifies are cleared (ParticlePFX = nil) and put back when it is off. Keyed and re-checked by full name: asset
-- addresses are reused after unloads in this game.
-- ---------------------------------------------------------------------------------------
local SPAWN_PARTICLE_CLASS = "Class /Script/Stalker2.AnimNotify_SpawnParticle"
local strippedCasings = {} -- [notify full name] = { notify, pfx, pfxName }

local function stripGameCasings()
    local ok, err = pcall(function()
        local cls = uevrUtils.get_class(SPAWN_PARTICLE_CLASS)
        if cls == nil then return end
        local n = 0
        for _, nt in ipairs(UEVR_UObjectHook.get_objects_by_class(cls, false) or {}) do
            local full = nt:get_full_name()
            local lower = string.lower(full)
            if strippedCasings[full] == nil and string.find(lower, "/animations/weapons/shg/", 1, true)
                and string.find(lower, "/shoot/", 1, true) then
                local pfx = nt.ParticlePFX
                if pfx ~= nil then
                    local pfxName = pfx:get_full_name()
                    if string.find(string.lower(pfxName), "shell", 1, true) then
                        strippedCasings[full] = { notify = nt, pfx = pfx, pfxName = pfxName }
                        nt.ParticlePFX = nil
                        n = n + 1
                    end
                end
            end
        end
        if n > 0 then log(string.format("game Niagara shell casing off on %d shotgun shoot notifies", n)) end
    end)
    if not ok then log("strip casings: " .. tostring(err)) end
end

local function restoreGameCasings()
    for full, s in pairs(strippedCasings) do
        pcall(function()
            if isAlive(s.notify) and s.notify:get_full_name() == full and isAlive(s.pfx) and s.pfx:get_full_name() == s.pfxName then
                s.notify.ParticlePFX = s.pfx
            end
        end)
    end
    strippedCasings = {}
end

-- ---------------------------------------------------------------------------------------
-- Pump sounds (2026-12-02: the pump sounds play on the player's pump)
-- The shoot montages (MG_m860_fp_shoot, _aim, _aim_scope_* ...) carry Wwise notifies AnimNotify_AkEvent_C attached at
-- the pump joint (M860: _0 at 0.373 s, _4 0.410, _1 0.507, _3 0.932). That class is a Blueprint, its Received_Notify
-- is a script function: a pre-hook swallows exactly those (our weapon mesh, a *shoot* animation, Attach Name = the pump
-- joint, option running) and queues them; they are replayed by calling the same notify's Received_Notify again, so
-- the game itself posts its event on its AkComponent at the pump joint. Grouping by when the game fired them:
-- within PUMP_SOUND_BACK_S of the cycle's first = the back stroke (played when the player starts pulling back), the
-- rest = the forward stroke (played when the pump closes, keeping their spacing from the first of them).
-- ---------------------------------------------------------------------------------------
local AK_NOTIFY_CLASS = "BlueprintGeneratedClass /Wwise/AnimNotify_AkEvent.AnimNotify_AkEvent_C"
local PUMP_SOUND_BACK_S = 0.06
local PUMP_SOUND_CYCLE_S = 1.5   -- a notify this long after the cycle's first starts a new cycle
local BACK_SOUND_FRACTION = 0.15 -- the back sounds play once the pump has moved this share of the stroke
local soundHooked = false
local replaying = false
local soundCycle = nil           -- { first, back = {entries}, fwd = {entries}, fwdBase, backAt, fwdAt }
local soundQueue = {}            -- { entry, at }
local eventRef = nil

local function resetPumpSounds()
    soundCycle, soundQueue = nil, {}
end

local function queueSound(entry, at)
    table.insert(soundQueue, { entry = entry, at = at })
end

local function onPumpSoundBlocked(notify, mesh, anim)
    local now = os.clock()
    if soundCycle == nil or now - soundCycle.first > PUMP_SOUND_CYCLE_S then
        soundCycle = { first = now, back = {}, fwd = {} }
    end
    local c = soundCycle
    local entry = { notify = notify, mesh = mesh, anim = anim, rel = now - c.first }
    if entry.rel < PUMP_SOUND_BACK_S then
        if c.backAt ~= nil then queueSound(entry, math.max(now, c.backAt + entry.rel)) else table.insert(c.back, entry) end
    else
        c.fwdBase = c.fwdBase or entry.rel
        if c.fwdAt ~= nil then
            queueSound(entry, math.max(now, c.fwdAt + entry.rel - c.fwdBase))
        else
            table.insert(c.fwd, entry)
        end
    end
end

local function triggerPumpSounds(group)
    local c = soundCycle
    if c == nil then return end
    local now = os.clock()
    if group == "back" and c.backAt == nil then
        c.backAt = now
        for _, e in ipairs(c.back) do queueSound(e, now + e.rel) end
        c.back = {}
    elseif group == "fwd" and c.fwdAt == nil then
        if c.backAt == nil then triggerPumpSounds("back") end
        c.fwdAt = now
        for _, e in ipairs(c.fwd) do queueSound(e, now + e.rel - (c.fwdBase or e.rel)) end
        c.fwd = {}
    end
end

local function replaySound(e)
    if not (e.fresh or isAlive(e.notify)) or not isAlive(e.mesh) then return end
    if eventRef == nil then
        eventRef = uevrUtils.get_struct_object("ScriptStruct /Script/Engine.AnimNotifyEventReference")
    end
    replaying = true
    local ok, err = pcall(function() e.notify:Received_Notify(e.mesh, e.anim, eventRef) end)
    replaying = false
    if not ok then log("pump sound replay: " .. tostring(err)) end
end

local function processSoundQueue(now)
    if #soundQueue == 0 then return end
    for i = #soundQueue, 1, -1 do
        local q = soundQueue[i]
        if now >= q.at then
            table.remove(soundQueue, i)
            replaySound(q.entry)
        end
    end
end

-- Other modules' say in which Wwise notifies are swallowed (manual_bolt.lua): fn(notify, locals) -> true = swallow
local notifyFilters = {}
function M.addNotifyFilter(fn) table.insert(notifyFilters, fn) end

-- fresh = true: made a moment ago by the caller (not known to UObjectHook)
function M.replayNotify(notify, mesh, anim, fresh) replaySound({ notify = notify, mesh = mesh, anim = anim, fresh = fresh }) end

local function hookPumpSounds()
    if soundHooked then return end
    soundHooked = true -- once per script load, whether or not it worked
    local ok, err = pcall(function()
        local cls = uevr.api:find_uobject(AK_NOTIFY_CLASS)
        local fn = cls and cls:find_function("Received_Notify") or nil
        if fn == nil then
            log("pump sounds: " .. AK_NOTIFY_CLASS .. ".Received_Notify not found - game timing kept")
            return
        end
        -- runs for every Wwise anim notify in the game: the held-weapon check comes first and is cheap
        fn:hook_ptr(function(f, obj, locals, result)
            if replaying then return true end
            for _, filter in ipairs(notifyFilters) do
                local okF, swallow = pcall(filter, obj, locals)
                if okF and swallow then return false end
            end
            if not pumpWanted or cur == nil or cur.joint == nil then return true end
            local block = false
            pcall(function()
                local mesh = locals.MeshComp
                if mesh == nil or mesh:get_address() ~= cur.addr then return end
                local anim = locals.Animation
                if anim == nil or not string.find(string.lower(anim:get_fname():to_string()), "shoot", 1, true) then return end
                -- the pump joint; an FString read keeps its NUL terminator ("jnt_bolt_action\0" never compared equal)
                local attach = string.gsub(tostring(obj["Attach Name"]), "%c", "")
                if attach ~= cur.joint then return end
                block = true
                onPumpSoundBlocked(obj, mesh, anim)
            end)
            if block then return false end
            return true
        end, nil)
        log("pump sounds: hooked " .. AK_NOTIFY_CLASS .. ".Received_Notify")
    end)
    if not ok then log("pump sounds: hook failed: " .. tostring(err)) end
end
M.hookNotifies = hookPumpSounds

-- ---------------------------------------------------------------------------------------
-- Per tick (Entry.lua, pre-engine tick): ctx = { weaponName, weaponMesh, busy }
-- ---------------------------------------------------------------------------------------
function M.update(ctx)
    local now = os.clock()
    if dirtyAt ~= nil and now - dirtyAt >= SAVE_DELAY_S then saveNow() end
    if not enabled() and next(strippedCasings) ~= nil then restoreGameCasings() end

    local wm = ctx and ctx.weaponMesh or nil
    if ctx == nil or ctx.weaponName == nil or not isAlive(wm) then
        restoreParts()
        setGameShellHidden(false)
        cur, pumpWanted, triggerLatch, ejectLearn = nil, false, false, nil
        resetPump()
        resetPumpSounds()
        return
    end
    local addr = wm:get_address()
    local asset = assetName(wm)
    if cur == nil or cur.addr ~= addr or cur.asset ~= asset then
        restoreParts()
        setGameShellHidden(false)
        resetPumpSounds()
        cur = nil
        resetPump()
        triggerLatch, ejectLearn = false, nil
        local joint = (asset ~= nil and string.find(string.lower(asset), "^sk_")) and findPumpJoint(wm) or nil
        if joint == nil then
            cur = { wm = wm, addr = addr, asset = asset, joint = nil, parts = {}, since = now }
        else
            local parts, handPart, shellPart, shellMesh = scanParts(wm, joint)
            cur = { wm = wm, addr = addr, asset = asset, joint = joint, parts = parts, handPart = handPart,
                shellPart = shellPart, shellMesh = shellMesh, since = now }
        end
    end
    if cur.joint == nil then pumpWanted = false return end

    local busy = ctx.busy or (now - cur.since) < EQUIP_SETTLE_S
    if not busy and enabled() then learnTick(wm, asset, cur.joint) end
    local L = learnedFor(asset)

    -- the game's shell is shown only by our thrown copies (once its ejection is known: until then it teaches it), and
    -- kept hidden through busy moments too, so a flickering busy flag around a shot never lets the animated one out
    setGameShellHidden(enabled() and L ~= nil and L.pump == true and L.eject ~= nil)

    local wasWanted = pumpWanted
    pumpWanted = enabled() and L ~= nil and L.pump == true and not busy
    if not pumpWanted then
        if wasWanted then restoreParts() end
        armed, ejectLearn = false, nil -- reload / equip / menu: re-arm only after the game's pump is home again
        if not enabled() or L == nil or L.pump ~= true then resetPump() triggerLatch = false resetPumpSounds() end
        return
    end
    hookPumpSounds()
    if not cur.casingsStripped then -- once per equip (scope / attachment variants load their own montages)
        cur.casingsStripped = true
        stripGameCasings()
    end
    ejectLearnTick(now, wm, L)

    -- a shot: the game has started its pump. Armed only once the game's joint is home again, so a pump the player
    -- finishes before the game's own animation does (or a reload / equip animation tail) is not taken for a new shot.
    if state == "ready" then
        local x = jointX(wm, cur.joint)
        if x ~= nil then
            if not armed then
                if x >= L.rest - HOME_CM then armed = true end
            elseif x < L.rest - SHOT_CM then
                state, d, grabStart, fullBack, armed, ejected = "needPump", 0, nil, false, false, false
                if L.eject == nil and cur.shellPart ~= nil then ejectLearn = { since = now } end
            end
        end
    end
end

-- ---------------------------------------------------------------------------------------
-- Post-stereo view 0: the left controller and the weapon hold this frame's poses; the joint is animated
-- ---------------------------------------------------------------------------------------
local function pullDistance(wm)
    local ctrl = controllers.getControllerLocation(Handed.Left)
    if ctrl == nil then return nil end
    ctrl = gunKick.withGun(wm, ctrl) -- the gun kicking back is not the hand working the pump
    local dist = nil
    pcall(function()
        local l = wm:GetSocketLocation(fname(RECEIVER_JOINT))
        local fwd = kismet_math_library:GetForwardVector(wm:GetSocketRotation(fname(RECEIVER_JOINT)))
        -- toward the stock = -X of the receiver
        dist = -((ctrl.X - l.X) * fwd.X + (ctrl.Y - l.Y) * fwd.Y + (ctrl.Z - l.Z) * fwd.Z)
    end)
    return dist
end

local function trackGunVelocity(now)
    pcall(function()
        local l = cur.wm:GetSocketLocation(fname(RECEIVER_JOINT))
        if gunPrev ~= nil and now > gunPrev.t then
            local dt = now - gunPrev.t
            if dt < 0.1 then
                gunVel = { X = (l.X - gunPrev.x) / dt, Y = (l.Y - gunPrev.y) / dt, Z = (l.Z - gunPrev.z) / dt }
            end
        end
        gunPrev = { x = l.X, y = l.Y, z = l.Z, t = now }
    end)
end

uevrUtils.registerPostCalculateStereoViewCallback(function(device, view_index)
    if view_index ~= 0 then return end
    local now = os.clock()
    simulateShells(now) -- thrown shells keep falling whatever the gun does
    processSoundQueue(now)
    if not pumpWanted or cur == nil or cur.joint == nil then gunPrev = nil return end
    local L = learnedFor(cur.asset)
    if L == nil or not isAlive(cur.wm) then return end
    local stroke = L.stroke or (L.rest - L.min)
    trackGunVelocity(now)

    if state == "needPump" then
        if gameState.isTwoHanding then
            local dist = pullDistance(cur.wm)
            if dist ~= nil then
                if grabStart == nil then grabStart = dist - d end -- keep the pump where it was left
                local nd = dist - grabStart
                if nd < 0 then nd = 0 elseif nd > stroke then nd = stroke end
                d = nd
                if d >= stroke * BACK_SOUND_FRACTION then triggerPumpSounds("back") end
                if not ejected and d >= stroke * EJECT_FRACTION then
                    ejected = true
                    spawnShell(L)
                end
                if not fullBack and d >= stroke * FULL_BACK_FRACTION then
                    fullBack = true
                    haptic(Handed.Left, 0.04, 0.8)
                elseif fullBack and d <= stroke * CLOSED_FRACTION then
                    triggerPumpSounds("fwd")
                    state, d, grabStart, fullBack, armed = "ready", 0, nil, false, false
                    triggerLatch = true
                    haptic(Handed.Left, 0.05, 1.0)
                    haptic(Handed.Right, 0.03, 0.5)
                end
            end
        else
            grabStart = nil -- let go: the pump stays where it is
        end
    end

    -- cancel the game's own pump motion and put the parts at the player's travel
    local x = jointX(cur.wm, cur.joint)
    if x == nil then return end
    applyParts((L.rest - x) - d)
end)

-- ---------------------------------------------------------------------------------------
-- Trigger: held back until pumped, then until released once
-- ---------------------------------------------------------------------------------------
function M.on_xinput_get_state(xstate)
    if not pumpWanted then return end
    local raw = (xstate.Gamepad.bRightTrigger or 0) > TRIGGER_RAW_HELD
    if state == "needPump" then
        xstate.Gamepad.bRightTrigger = 0
        return
    end
    if triggerLatch then
        if raw then
            xstate.Gamepad.bRightTrigger = 0
        else
            triggerLatch = false
        end
    end
end

-- ---------------------------------------------------------------------------------------
-- Left hand anchor for game_left_grip.lua
-- ---------------------------------------------------------------------------------------
-- changes whenever the anchor for the held weapon switches between the fore-end part and the game's grip
function M.anchorKey()
    if not pumpWanted or cur == nil or cur.handPart == nil then return "game" end
    return "pump:" .. tostring(cur.addr)
end

-- fore-end part component + the game's grip relative to it (a transform), or nil
function M.handAnchor(weaponMesh)
    if not pumpWanted or cur == nil or cur.handPart == nil or not isAlive(weaponMesh) then return nil end
    local ok, addr = pcall(function() return weaponMesh:get_address() end)
    if not ok or addr ~= cur.addr then return nil end
    local part, gripT = cur.handPart, nil
    pcall(function()
        -- the game's left-hand target rides the pump joint: its pose relative to the joint, carried onto the part's
        -- untouched relative transform
        local inJoint = kismet_math_library:MakeRelativeTransform(
            weaponMesh:GetSocketTransform(fname(HAND_JOINT), RTS_COMPONENT),
            weaponMesh:GetSocketTransform(fname(cur.joint), RTS_COMPONENT))
        local base = kismet_math_library:MakeTransform(uevrUtils.vector(part.base.x, part.base.y, part.base.z),
            uevrUtils.rotator(part.rot[1], part.rot[2], part.rot[3]), uevrUtils.vector(1, 1, 1))
        gripT = kismet_math_library:MakeRelativeTransform(inJoint, base)
    end)
    if gripT == nil then return nil end
    return part.component, gripT
end

function M.statusText()
    if not enabled() then return "off" end
    if cur == nil or cur.asset == nil then return "no weapon" end
    if cur.joint == nil then return "not a pump weapon" end
    local L = learnedFor(cur.asset)
    if L == nil or L.pump == nil then return "learning - fire one shot (" .. cur.asset .. ")" end
    if not L.pump then return "not a pump weapon (" .. cur.asset .. ")" end
    return string.format("%s: stroke %.1f cm%s - %s", cur.asset, L.stroke or 0, L.eject == nil and ", shell: learning" or "",
        state == "needPump" and string.format("PUMP (%.1f cm%s)", d, fullBack and ", back" or "") or "chambered")
end

function M.forgetLearned()
    load()
    learned = {}
    saveNow()
    restoreParts()
    setGameShellHidden(false)
    resetPump()
    resetPumpSounds()
    triggerLatch = false
end

function M.onLevelChange()
    -- old-world components: forget, never touch
    cur, pumpWanted, triggerLatch, ejectLearn, gunPrev = nil, false, false, nil, nil
    shells = {}
    strippedCasings = {} -- the notify assets may be unloaded with the old level; fresh loads have their systems
    resetPump()
    resetPumpSounds()
end

uevr.params.sdk.callbacks.on_script_reset(function()
    restoreParts()
    setGameShellHidden(false)
    restoreGameCasings()
    for _, s in ipairs(shells) do destroyShell(s) end
    shells = {}
    if dirtyAt ~= nil then saveNow() end
end)

return M
