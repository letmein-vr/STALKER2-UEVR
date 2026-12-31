require("common.assetloader")
require("Config.CONFIG")
local utils = require("common.utils")
local GameState = require("stalker2.gamestate")
local controllers = require("libs/controllers")  -- cached at module level (was inside hot function)
local uevrUtils = require("libs/uevr_utils")
local scopeHaze = require("stalker2.scope_haze")
local api = uevr.api

-- Record the moment this script was loaded (or reloaded after inject).
-- Used to detect the post-injection settling window: SceneCaptureComponent2D
-- creation triggers D3D12 PSO recompilation that races with UEVR's
-- FFakeStereoRenderingHook when the renderer is still being patched.
-- Within the first 10 seconds of EITHER script lifetime OR the last level change
-- we use a much longer defer (300 frames) to outlast the renderer settle window.
local scriptLoadTime      = os.clock()
local lastLevelChangeTime = os.clock()  -- Reset on every level change; see level-change handler below

-- Widget3DPassThrough BlendMode guard: only mutate the shared engine material asset ONCE per
-- session. Repeated writes on the game thread while the render thread reads the asset cause
-- EXCEPTION_ACCESS_VIOLATION crashes (PSO state torn mid-render).
local widget3d_blendmode_set = false

local function diag(_) end  -- diagnostic logging removed
local EMPTY_PROFILE = {} -- read-only "no per-scope profile" (update_scope_state used to allocate one per frame)

-- Scope picture exposure (2026-12-16, Config.scopeWorldExposure, default on). The picture is an EMISSIVE surface in
-- the world (scope glass / PiP cylinder), so the main view's auto-exposure scales it like everything else. Stalker 2
-- lights in physical units: a tonemapped 0..1 capture (FinalColorHDR) was thousands of times dimmer than the daylit
-- world around it and far too bright indoors, so no fixed brightness multiplier could ever fit (saved values had
-- climbed to the slider's 100 and were still dark outdoors). On: the capture outputs raw scene light
-- (SceneColorHDRNoAlpha) at a fixed exposure, so it carries the world's own units and the main exposure treats it
-- exactly like the world - multiplier ~1 everywhere. Live-tested: fixed exposure matched the wall around the scope.
local function world_exposure()
    return Config.scopeWorldExposure ~= false
end

-- Emissive gain for the picture: brightness x 2^bias. With world exposure the capture's own exposure is fixed, so the
-- exposure bias (stops) acts here instead of on the capture.
local function picture_gain(brightness)
    local b = tonumber(brightness or Config.scopeBrightnessAmplifier) or 1.0
    if world_exposure() then
        b = b * 2 ^ (tonumber(Config.scopeExposureBias) or 0.0)
    end
    return b
end
-- Scope camera lifecycle log (2026-10-17): one line per create / destroy with the reason, to find why a single
-- scope raise created and destroyed extra cameras. print() never reaches log.txt on this build; log_info does.
local function scc_log(msg)
    pcall(function() uevr.params.functions.log_info(string.format("[ScopeSCC] %.2f %s", os.clock(), tostring(msg))) end)
end

-- Warmup sphere state.
-- A tiny StaticMeshComponent (Sphere) is spawned immediately when the pawn becomes
-- ready after every level load. It exercises FScene::AddPrimitive on the render
-- thread, which populates the null FD3D12PipelineState* left in UEVR's FRenderTarget
-- double-hook chain. Without this warmup, creating our own SceneCaptureComponent2D
-- (or even the cylinder) as the FIRST new scene primitive after a level load causes
-- an access violation at 0x000000000000000c.
-- This is exactly what equipping a reflex sight weapon first was doing accidentally:
-- its reticule sphere went through FScene::AddPrimitive and cleared the null pointer.
local warmupSphereActor  = nil  -- Actor hosting the warmup sphere component
local warmupSphereDone   = true -- true = warmup completed (safe to proceed); false = in progress
                                -- Starts true so mid-session script reloads don't block unnecessarily
local warmupSphereTick   = 0   -- plain Lua counter (cannot set fields on UObject proxies)

-- Eager warmup SCC + RT created on pawn-ready to initialise the UEVR hook chain.
-- Stored SEPARATELY from scope_controller.scene_capture_component so the deferred
-- creation block always creates the REAL scope SCC (bCaptureEveryFrame=1,
-- Config.scopeTextureSize RT). These are hook-keepers only — never the active scope SCC.
local warmupSCC = nil
local warmupRT  = nil

local emissive_mesh_material_name = "Material /Engine/EngineMaterials/EmissiveMeshMaterial.EmissiveMeshMaterial"
local reticule_template_material = "Material /Engine/EngineMaterials/DefaultWhiteMaterial.DefaultWhiteMaterial"


local ScopeController = {
    ftransform_c = nil,
    flinearColor_c = nil,
    fvector_c = nil,
    hitresult_c = nil,
    game_engine_class = nil,
    Statics = nil,
    Kismet = nil,
    KismetMaterialLibrary = nil,
    KismetMathLibrary = nil,
    AssetRegistryHelpers = nil,
    actor_c = nil,
    staic_mesh_component_c = nil,
    staic_mesh_c = nil,
    scene_capture_component_c = nil,
    MeshC = nil,
    StaticMeshC = nil,
    CameraManager_c = nil,

    -- Instance variables
    scope_actor = nil,
    scope_plane_component = nil,
    pip_reticule_component = nil,   -- Red dot sphere child of the PiP cylinder
    pip_reticule_material = nil,    -- DMI on the red dot sphere
    scene_capture_component = nil,
    render_target = nil,
    reusable_hit_result = nil,
    temp_vec3 = Vector3d.new(0, 0, 0),
    temp_vec3f = Vector3f.new(0, 0, 0),
    zero_color = nil,
    zero_transform = nil,

    -- state variables
    current_weapon = nil,
    scope_mesh = nil,
    scope_material = nil,
    left_view_location = Vector3f.new(0, 0, 0),
    right_view_location = Vector3f.new(0, 0, 0),
    material_fix_retry_timer = 0, -- Counter to retry material fixes
    reticule_actor = nil,
    reticule_mesh_component = nil,
    is_reflex_sight = false,
}

function ScopeController:new()
    local instance = {}
    setmetatable(instance, self)
    self.__index = self
    self:InitStatic()
    -- Deep Optimization Phase 2: Init Polling Variables
    instance.scopeInternalTick = 0
    instance.last_activation_result = false
    instance.pipDeferFrames = 0  -- countdown before SceneCaptureComponent2D is created
    return instance
end

function ScopeController:InitStatic()
    -- Try to initialize all required objects
    self.ftransform_c = utils.find_required_object("ScriptStruct /Script/CoreUObject.Transform")
    if not self.ftransform_c then return false end

    self.fvector_c = utils.find_required_object("ScriptStruct /Script/CoreUObject.Vector")
    if not self.fvector_c then return false end

    self.flinearColor_c = utils.find_required_object("ScriptStruct /Script/CoreUObject.LinearColor")
    if not self.flinearColor_c then return false end

    self.hitresult_c = utils.find_required_object("ScriptStruct /Script/Engine.HitResult")
    if not self.hitresult_c then return false end

    self.game_engine_class = utils.find_required_object("Class /Script/Engine.GameEngine")
    if not self.game_engine_class then return false end

    self.Statics = utils.find_static_class("Class /Script/Engine.GameplayStatics")
    if not self.Statics then return false end

    self.Kismet = utils.find_static_class("Class /Script/Engine.KismetRenderingLibrary")
    if not self.Kismet then return false end

    self.KismetMaterialLibrary = utils.find_static_class("Class /Script/Engine.KismetMaterialLibrary")
    if not self.KismetMaterialLibrary then return false end

    self.KismetMathLibrary = utils.find_static_class("Class /Script/Engine.KismetMathLibrary")
    if not self.KismetMathLibrary then return false end

    self.AssetRegistryHelpers = utils.find_static_class("Class /Script/AssetRegistry.AssetRegistryHelpers")
    if not self.AssetRegistryHelpers then return false end

    self.actor_c = utils.find_required_object("Class /Script/Engine.Actor")
    if not self.actor_c then return false end

    self.staic_mesh_component_c = utils.find_required_object("Class /Script/Engine.StaticMeshComponent")
    if not self.staic_mesh_component_c then return false end

    self.staic_mesh_c = utils.find_required_object("Class /Script/Engine.StaticMesh")
    if not self.staic_mesh_c then return false end

    self.scene_capture_component_c = utils.find_required_object("Class /Script/Engine.SceneCaptureComponent2D")
    if not self.scene_capture_component_c then return false end

    self.MeshC = utils.find_required_object("Class /Script/Engine.SkeletalMeshComponent")
    if not self.MeshC then return false end

    self.StaticMeshC = utils.find_required_object("Class /Script/Engine.StaticMeshComponent")
    if not self.StaticMeshC then return false end

    self.CameraManager_c = utils.find_required_object("Class /Script/Stalker2.CameraManager")
    if not self.CameraManager_c then return false end

    -- Initialize reusable objects
    self.reusable_hit_result = StructObject.new(self.hitresult_c)
    if not self.reusable_hit_result then return false end

    self.zero_color = StructObject.new(self.flinearColor_c)
    if not self.zero_color then return false end

    self.zero_transform = StructObject.new(self.ftransform_c)
    if not self.zero_transform then return false end
    self.zero_transform.Rotation.W = 1.0
    self.zero_transform.Scale3D = self.temp_vec3:set(1.0, 1.0, 1.0)

    return true
end

function ScopeController:ResetStatic()
    self.ftransform_c = nil
    self.flinearColor_c = nil
    self.fvector_c = nil
    self.hitresult_c = nil
    self.game_engine_class = nil
    self.Statics = nil
    self.Kismet = nil
    self.KismetMaterialLibrary = nil
    self.KismetMathLibrary = nil
    self.AssetRegistryHelpers = nil
    self.actor_c = nil
    self.staic_mesh_component_c = nil
    self.staic_mesh_c = nil
    self.scene_capture_component_c = nil
    self.MeshC = nil
    self.StaticMeshC = nil
    self.CameraManager_c = nil
    self.reusable_hit_result = nil
    self.zero_color = nil
    self.zero_transform = nil
end


function ScopeController:get_render_target(world)
    self.render_target = utils.validate_object(self.render_target)
    if self.render_target == nil then
        -- Use uevrUtils.createRenderTarget2D - this goes through uevr.api's safe path and does NOT
        -- trigger D3D12 pipeline state recompilations that raced with UEVR's FFakeStereoRenderingHook.
        -- The old Kismet:CreateRenderTarget2D(world, ...) path caused "Failed to create PipelineState"
        -- x60+ errors and a null pointer crash in UEVR's stereo hook on first inject.
        self.render_target = uevrUtils.createRenderTarget2D({
            width  = Config.scopeTextureSize,
            height = Config.scopeTextureSize,
            format = 6, -- ETextureRenderTargetFormat.RTF_RGBA16f
        })
    end
    return self.render_target
end

function ScopeController:spawn_scope_plane(world, owner, pos, rt)
    self:invalidate_vis_cache() -- a new component: the write-on-change visibility must write it
    -- Force load the Cylinder asset if it's not already in memory
    pcall(function() uevrUtils.getLoadedAsset("StaticMesh /Engine/BasicShapes/Cylinder.Cylinder") end)

    self.scope_plane_component = uevrUtils.createStaticMeshComponent("StaticMesh /Engine/BasicShapes/Cylinder.Cylinder", {visible=false, collisionEnabled=false})
    if self.scope_plane_component == nil then
        print("[Scope] Failed to spawn scope plane component")
        return
    end
    -- TranslucencySortPriority=100: renders our cylinder after the scope glass lens (priority=0)
    -- in the translucent pass. Used together with the deferred glass-hide DMI.
    self.scope_plane_component.TranslucencySortPriority = 100

    local wanted_mat = utils.find_required_object("Material /Engine/EngineMaterials/EmissiveMeshMaterial.EmissiveMeshMaterial")
    if wanted_mat then
        -- BlendMode MUST be 0 (Opaque) on this engine build. The old code wrote 7, which on
        -- UE 5.1-5.3 was BLEND_MAX (harmless fallback) but in UE 5.5 is
        -- BLEND_TranslucentColoredTransmittance - a real translucent mode with no cooked
        -- shader permutation for EmissiveMeshMaterial, so every mesh using it (this
        -- cylinder, the glass-hide DMI, the warmup sphere) silently drew NOTHING.
        -- Confirmed live 2026-09-08: same cylinder became visible the moment the parent
        -- material was switched to Opaque via MCP. Never write any other value here.
        wanted_mat.BlendMode = 0
        wanted_mat.TwoSided = 0
        self.scope_material = self.scope_plane_component:CreateDynamicMaterialInstance(0, wanted_mat, "scope_material")
        if self.scope_material then
            local okTex, errTex = pcall(function() self.scope_material:SetTextureParameterValue("LinearColor", rt) end)
            if not okTex then print("[Scope] SetTextureParameterValue(LinearColor) failed: " .. tostring(errTex)) end
            local color = StructObject.new(self.flinearColor_c)
            local initIntensity = picture_gain()
            color.R = initIntensity
            color.G = initIntensity
            color.B = initIntensity
            color.A = 1.0
            pcall(function() self.scope_material:SetVectorParameterValue("Color", color) end)
        end
    end
end

-- Spawn a red dot sphere and attach it to the current scope mesh.
-- Position and scale are updated every frame from Config sliders.
function ScopeController:spawn_pip_reticule()
    self:invalidate_vis_cache() -- a new component: the write-on-change visibility must write it
    if not utils.validate_object(self.scope_mesh) then
        print("[PipReticule] Scope mesh not ready")
        return
    end

    local ok, err = pcall(function()
        -- 1. Create sphere SMC (identical to reflex sight)
        local comp = uevrUtils.createStaticMeshComponent(
            "StaticMesh /Engine/EngineMeshes/Sphere.Sphere")
        if not comp then
            print("[PipReticule] SMC creation failed")
            return
        end
        comp:SetCollisionEnabled(0)
        comp.BoundsScale = 10

        -- 2. Material with Additive blend (identical to reflex sight)
        local mat = utils.find_required_object(
            "Material /Engine/EngineMaterials/Widget3DPassThrough.Widget3DPassThrough")
        if mat then
            if not widget3d_blendmode_set then
                mat.BlendMode = 1           -- Additive (write once — render-thread safe)
                widget3d_blendmode_set = true
            end
            local dmi = comp:CreateDynamicMaterialInstance(
                0, mat, uevrUtils.fname_from_string("PipDotDMI"))
            if dmi then
                local color = StructObject.new(self.flinearColor_c)
                local b  = Config.pipDotBrightness or 150.0
                local cr = (Config.pipDotColorR or 1.0) * b
                local cg = (Config.pipDotColorG or 0.0) * b
                local cb = (Config.pipDotColorB or 0.0) * b
                color.R = cr; color.G = cg; color.B = cb; color.A = 1.0
                dmi:SetVectorParameterValue("EmissiveColor",       color)
                dmi:SetVectorParameterValue("Color",               color)
                dmi:SetVectorParameterValue("BaseColor",           color)
                dmi:SetVectorParameterValue("Tint",                color)
                dmi:SetVectorParameterValue("TintColorAndOpacity", color)
                self.pip_reticule_material = dmi
            end
        end

        -- 3. Initial scale
        local sx = Config.pipDotScaleX or 0.000010
        local sy = Config.pipDotScaleY or 0.0002
        local sz = Config.pipDotScaleZ or 0.0002
        comp:SetWorldScale3D(uevrUtils.vector(sx, sy, sz))

        -- 4. Attach to scope mesh (same as reflex sight)
        comp:K2_AttachToComponent(
            self.scope_mesh,
            uevrUtils.fname_from_string(""),
            2, 2, 1, true)

        -- 5. Initial offset
        local ox = Config.pipDotOffsetX or -13.0
        local oy = Config.pipDotOffsetY or 0.8
        local oz = Config.pipDotOffsetZ or 8.3
        comp:K2_SetRelativeLocation(
            uevrUtils.vector(ox, oy, oz), false, self.reusable_hit_result, false)

        comp:SetVisibility(false)
        comp:SetHiddenInGame(true)
        self.pip_reticule_component = comp
        print("[PipReticule] Spawned and attached to scope mesh")
    end)
    if not ok then
        print("[PipReticule] Spawn error: " .. tostring(err))
    end
end

-- Destroy the PiP reticule sphere SMC cleanly.
function ScopeController:destroy_pip_reticule()
    if self.pip_reticule_component and uevrUtils.validate_object(self.pip_reticule_component) then
        pcall(function()
            self.pip_reticule_component:K2_DestroyComponent(self.pip_reticule_component)
        end)
    end
    self.pip_reticule_component = nil
    self.pip_reticule_material = nil
end


function ScopeController:destroy_reticule_actor()
    if self.reticule_mesh_component then
        if uevrUtils.validate_object(self.reticule_mesh_component) then
            print("[DEBUG] Destroying Reticule Component and its Actor Host...")
            local host_actor = self.reticule_mesh_component:GetOwner()
            if uevrUtils.validate_object(host_actor) then
                uevrUtils.destroy_actor(host_actor)
            else
                -- Fallback to component destruction if owner is somehow gone or not an actor
                pcall(function() self.reticule_mesh_component:K2_DestroyComponent(self.reticule_mesh_component) end)
            end
        end
        self.reticule_mesh_component = nil
    end
    -- self.reticule_actor is redundant if we destroy via GetOwner, but kept for legacy safety
    if self.reticule_actor then
        uevrUtils.destroy_actor(self.reticule_actor)
        self.reticule_actor = nil
    end
end

function ScopeController:get_or_create_reticule_component(weapon_mesh)
    if not weapon_mesh or not uevrUtils.validate_object(weapon_mesh) then return nil end
    local weapon_actor = weapon_mesh:GetOwner()
    if not weapon_actor or not uevrUtils.validate_object(weapon_actor) then return nil end

    -- ONE-TIME REFRESH: Destroy the "grey checked" bugged version once
    if uevrUtils.validate_object(self.reticule_mesh_component) and self.force_refresh_fix ~= true then
        self:destroy_reticule_actor()
        self.force_refresh_fix = true -- Only do this once per script load
    end

    -- Check if component exists and is valid
    if not uevrUtils.validate_object(self.reticule_mesh_component) then

        self.reticule_mesh_component = uevrUtils.createStaticMeshComponent("StaticMesh /Engine/EngineMeshes/Sphere.Sphere")

        if self.reticule_mesh_component then
            -- Spawn succeeded — clear any previous failure flag
            self.reticule_spawn_failed = nil

            self.reticule_mesh_component:SetCollisionEnabled(0)
            self.reticule_mesh_component.BoundsScale = 10
            
            -- Set Scale 
            local rx = Config.redDotScaleX or Config.redDotSize or 0.007
            local ry = Config.redDotScaleY or Config.redDotSize or 0.007
            local rz = Config.redDotScaleZ or Config.redDotSize or 0.007
            local scale_vec = uevrUtils.vector(rx, ry, rz)
            self.reticule_mesh_component:SetWorldScale3D(scale_vec)

            -- Set Material (ONCE)
            -- Widget3DPassThrough is the only engine material confirmed to render a visible
            -- coloured dot without requiring a texture. It responds to one of the vector
            -- parameters below (exact name uncertain — full set kept for safety).
            local wanted_mat = utils.find_required_object("Material /Engine/EngineMaterials/Widget3DPassThrough.Widget3DPassThrough")
            if not wanted_mat then
                wanted_mat = utils.find_required_object("Material /Engine/EngineMaterials/DefaultMaterial.DefaultMaterial")
            end

            if wanted_mat then
                -- Additive blend: dot colour adds to the scene, never washed out in daylight
                -- BlendMode is set at most once per session (shared asset — render-thread safety)
                if not widget3d_blendmode_set then
                    wanted_mat.BlendMode = 1
                    widget3d_blendmode_set = true
                end
                self.reticule_material = self.reticule_mesh_component:CreateDynamicMaterialInstance(0, wanted_mat, uevrUtils.fname_from_string("ReticuleDMI"))
                if self.reticule_material then
                    local color = StructObject.new(self.flinearColor_c)
                    local initIntensity = Config.redDotBrightness or 150.0
                    color.R = initIntensity
                    color.G = 0.0
                    color.B = 0.0
                    color.A = 1.0
                    self.reticule_material:SetVectorParameterValue("EmissiveColor", color)
                    self.reticule_material:SetVectorParameterValue("BaseColor", color)
                    self.reticule_material:SetVectorParameterValue("Color", color)
                    self.reticule_material:SetVectorParameterValue("Tint", color)
                    self.reticule_material:SetVectorParameterValue("TintColor", color)
                    self.reticule_material:SetVectorParameterValue("LinearColor", color)
                    self.reticule_material:SetVectorParameterValue("Emissive", color)
                    self.reticule_material:SetVectorParameterValue("TintColorAndOpacity", color)
                end
            end
        else
            -- Bug B fix: Sphere.Sphere wasn't loaded yet (can happen on certain maps at load time).
            -- Flag it so Update() invalidates current_weapon on the next SECOND, forcing a retry.
            print("[Scope] Red dot spawn failed (Sphere mesh not ready) — will retry.")
            self.reticule_spawn_failed = true
        end
    end

    -- Handle Attachment (only re-attach if parent changed)
    if self.reticule_mesh_component then
        local target_parent = self.scope_mesh or weapon_mesh
        if self.reticule_mesh_component:GetAttachParent() ~= target_parent then
            local parent_mesh = target_parent
            local socket_name = "" -- Root of scope or weapon
            -- Move it 10cm forward and 7cm up to be undeniable
            local relative_offset = uevrUtils.vector(10.0, 0.0, 7.0) 
            
            if not self.scope_mesh then
                socket_name = "Muzzle"
                relative_offset = uevrUtils.vector(-35.0, 0, 8.0)
                if not weapon_mesh:DoesSocketExist(uevrUtils.fname_from_string(socket_name)) then
                    socket_name = "jnt_muzzle"
                    if not weapon_mesh:DoesSocketExist(uevrUtils.fname_from_string(socket_name)) then
                        socket_name = "" 
                    end
                end
            end

            self.reticule_mesh_component:K2_AttachToComponent(
                parent_mesh,
                uevrUtils.fname_from_string(socket_name),
                2, -- SnapToTarget Location
                2, -- SnapToTarget Rotation
                1, -- KeepWorld Scale
                true
            )
            
            self:UpdateReticulePosition()
        end
        
        self.reticule_mesh_component:SetVisibility(true)
        self.reticule_mesh_component:SetHiddenInGame(false)
    end

    return self.reticule_mesh_component
end

function ScopeController:UpdateReticulePosition(scopeName)
    if self.reticule_mesh_component and uevrUtils.validate_object(self.reticule_mesh_component) then
        if not scopeName and self.scope_mesh then
            if self.scope_mesh.SkeletalMesh then
                scopeName = uevrUtils.getShortName(self.scope_mesh.SkeletalMesh)
            elseif self.scope_mesh.StaticMesh then
                scopeName = uevrUtils.getShortName(self.scope_mesh.StaticMesh)
            else
                scopeName = uevrUtils.getShortName(self.scope_mesh)
            end
        end
        
        local currentProf = scopeName and Config.redDotProfiles and Config.redDotProfiles[scopeName] or {}
        local rx = currentProf.scaleX or currentProf.size or Config.redDotScaleX or Config.redDotSize or 0.007
        local ry = currentProf.scaleY or currentProf.size or Config.redDotScaleY or Config.redDotSize or 0.007
        local rz = currentProf.scaleZ or currentProf.size or Config.redDotScaleZ or Config.redDotSize or 0.007
        local scale_vec = uevrUtils.vector(rx, ry, rz)
        self.reticule_mesh_component:SetWorldScale3D(scale_vec)
        
        local offset_vec = uevrUtils.vector(currentProf.offsetX or Config.redDotOffsetX or 0.0, currentProf.offsetY or Config.redDotOffsetY or 0.0, currentProf.offsetZ or Config.redDotOffsetZ or 0.0)
        self.reticule_mesh_component:K2_SetRelativeLocation(offset_vec, false, self.reusable_hit_result, false)
        
        -- Apply Brightness dynamically
        if self.reticule_material then
            local currentBrightness = currentProf.brightness or Config.redDotBrightness or 150.0
            local color = StructObject.new(self.flinearColor_c)
            color.R = currentBrightness
            color.G = 0.0
            color.B = 0.0
            color.A = 1.0
            -- EmissiveMeshMaterial exposes "Color" as its vector parameter
            self.reticule_material:SetVectorParameterValue("Color", color)
            self.reticule_material:SetVectorParameterValue("EmissiveColor", color)
            self.reticule_material:SetVectorParameterValue("BaseColor", color)
            self.reticule_material:SetVectorParameterValue("Tint", color)
            self.reticule_material:SetVectorParameterValue("TintColor", color)
            self.reticule_material:SetVectorParameterValue("LinearColor", color)
            self.reticule_material:SetVectorParameterValue("Emissive", color)
            self.reticule_material:SetVectorParameterValue("TintColorAndOpacity", color)
        end
    end
end

-- Computes and applies the parallax-corrected position for the red dot every frame.
-- Performs a ray-plane intersection: casts a ray from the HMD eye position along the
-- weapon bore axis, finds where it hits the sight glass plane, and places the dot sphere
-- at that local 2D position. This makes the sight behave like a parallax-free reflex sight:
-- the dot always indicates the correct aiming direction regardless of eye angle.
-- Per-scope profile offsets (X/Y/Z) are additive fine-tuning on top.
function ScopeController:UpdateParallaxCorrection()
    if not self.scope_mesh or not self.reticule_mesh_component then return end
    if not uevrUtils.validate_object(self.scope_mesh) then return end
    if not uevrUtils.validate_object(self.reticule_mesh_component) then return end
    if not self.KismetMathLibrary or not self.fvector_c then return end

    -- 1. HMD eye position
    local eye_pos = controllers.getControllerLocation(2)
    if not eye_pos then return end

    -- 2. Sight glass centre: scope mesh world origin (the plane anchor)
    local sight_pos = self.scope_mesh:K2_GetComponentLocation()
    if not sight_pos then return end

    -- 3. Bore forward axis = scope mesh local X axis rotated to world space
    local scope_transform = self.scope_mesh:K2_GetComponentToWorld()
    if not scope_transform then return end
    local local_fwd = StructObject.new(self.fvector_c)
    local_fwd.X = 1.0; local_fwd.Y = 0.0; local_fwd.Z = 0.0
    local bore_fwd = self.KismetMathLibrary:Quat_RotateVector(scope_transform.Rotation, local_fwd)
    if not bore_fwd then return end

    -- 4. Ray-plane intersection parameter:
    --    Ray: P = eye_pos + t * bore_fwd
    --    Plane: (P - sight_pos) · bore_fwd = 0  →  t = (sight_pos - eye_pos) · bore_fwd
    local t = (sight_pos.X - eye_pos.X) * bore_fwd.X
            + (sight_pos.Y - eye_pos.Y) * bore_fwd.Y
            + (sight_pos.Z - eye_pos.Z) * bore_fwd.Z

    -- 5. Hit point in world space, expressed relative to scope mesh origin, for inverse rotation
    local loc_diff = StructObject.new(self.fvector_c)
    loc_diff.X = eye_pos.X + bore_fwd.X * t - scope_transform.Translation.X
    loc_diff.Y = eye_pos.Y + bore_fwd.Y * t - scope_transform.Translation.Y
    loc_diff.Z = eye_pos.Z + bore_fwd.Z * t - scope_transform.Translation.Z

    -- 6. Rotate into scope mesh component space via inverse quaternion
    local inv_q = self.KismetMathLibrary:Quat_Inversed(scope_transform.Rotation)
    local local_hit = self.KismetMathLibrary:Quat_RotateVector(inv_q, loc_diff)
    if not local_hit then return end

    -- 7. Look up per-scope profile — needed for both aperture cull and final offset
    local scopeName = nil
    if self.scope_mesh.SkeletalMesh then
        scopeName = uevrUtils.getShortName(self.scope_mesh.SkeletalMesh)
    elseif self.scope_mesh.StaticMesh then
        scopeName = uevrUtils.getShortName(self.scope_mesh.StaticMesh)
    end
    local prof = (scopeName and Config.redDotProfiles and Config.redDotProfiles[scopeName]) or {}

    -- 8. Aperture cull with shape auto-detection.
    --    Shape is auto-detected from scope name. Per-profile 'apertureShape' overrides this.
    --    "rectangle": abs(dy)>1 OR abs(dz)>1 — each axis is an independent hard limit.
    --    "ellipse":   dy²+dz²>1 — unit-circle test, cuts corners.
    --    colimscope_mini MUST be checked before colimscope (it's a substring).
    local SCOPE_SHAPES = {
        { "colimscope_mini", "ellipse"    },
        { "colimscope",      "rectangle"  },
        { "deadeye_scope",   "rectangle"  },
        { "goloscope",       "rectangle"  },
        { "margach_scope",   "ellipse"    },
    }
    local shape = prof.apertureShape  -- per-profile manual override
    if not shape and scopeName then
        local sn = scopeName:lower()
        for _, entry in ipairs(SCOPE_SHAPES) do
            if sn:find(entry[1], 1, true) then
                shape = entry[2]; break
            end
        end
    end
    shape = shape or "ellipse"  -- safe default

    local legacyR   = prof.apertureRadius or Config.redDotApertureRadius or 5.0
    local apertureY = prof.apertureY  or Config.redDotApertureY  or legacyR
    local apertureZ = prof.apertureZ  or Config.redDotApertureZ  or legacyR
    local centreY   = prof.apertureCentreY or Config.redDotApertureCentreY or 0.0
    local centreZ   = prof.apertureCentreZ or Config.redDotApertureCentreZ or 0.0
    local dy = (local_hit.Y - centreY) / apertureY
    local dz = (local_hit.Z - centreZ) / apertureZ
    local outside
    if shape == "rectangle" then
        outside = math.abs(dy) > 1.0 or math.abs(dz) > 1.0
    else
        outside = (dy * dy + dz * dz) > 1.0
    end
    if outside then
        -- Eye is outside the glass aperture — hide dot
        if self.reticule_visible ~= false then
            self.reticule_visible = false
            self.reticule_mesh_component:SetVisibility(false)
        end
        return
    end
    -- Eye is inside the glass aperture — ensure dot is visible
    if self.reticule_visible ~= true then
        self.reticule_visible = true
        self.reticule_mesh_component:SetVisibility(true)
        self.reticule_mesh_component:SetHiddenInGame(false)
    end

    -- 9. Apply: X = user bore-depth offset (keeps dot on glass face)
    --            Y/Z = parallax correction + user lateral fine-tuning
    self.reticule_mesh_component:K2_SetRelativeLocation(
        self.temp_vec3:set(
            prof.offsetX or Config.redDotOffsetX or 0.0,
            local_hit.Y + (prof.offsetY or Config.redDotOffsetY or 0.0),
            local_hit.Z + (prof.offsetZ or Config.redDotOffsetZ or 0.0)
        ),
        false, self.reusable_hit_result, false
    )
end



function ScopeController:SetScopeBrightness(value)
    if self.scope_material then
        local color = StructObject.new(self.flinearColor_c)
        value = picture_gain(value)
        color.R = value
        color.G = value
        color.B = value
        color.A = 1.0
        self.scope_material:SetVectorParameterValue("Color", color)
    end
end

-- Distance-Based Scope Activation
-- Checks if scope is within activation distance of HMD
function ScopeController:IsWithinActivationDistance()
    if not self.scope_plane_component then return false end
    if not self.scope_plane_component.K2_GetComponentLocation then return false end
    
    -- Deep Optimization Phase 2: Adaptive Polling
    self.scopeInternalTick = (self.scopeInternalTick or 0) + 1
    
    -- If scope was NOT active, throttle checks to save CPU (10Hz check is sufficient for activation)
    if not self.last_activation_result and (self.scopeInternalTick % 10 ~= 0) then
        return false
    end

    -- Get HMD location using controllers library
    -- Auto-create HMD controller if missing: after mid-game injection the level-change
    -- callback that normally creates it never fires, so actors[2] stays nil and
    -- getControllerLocation(2) always returns nil until a manual workaround is done.
    local controllers_lib = controllers  -- use module-level cached require
    if not controllers_lib.hmdControllerExists() then
        controllers_lib.createHMDController()
    end
    local head_location = controllers_lib.getControllerLocation(2)  -- 2 = HMD controller
    if not head_location then return false end
    
    -- Get scope world location from the NATIVE scope mesh.
    -- Indiana-style: query the real game mesh (always has correct world coords),
    -- NOT the dynamically spawned cylinder which returns relative-space coords.
    local scope_location = nil
    if self.scope_mesh and UEVR_UObjectHook.exists(self.scope_mesh) then
        scope_location = self.scope_mesh:K2_GetComponentLocation()
    elseif self.current_weapon and UEVR_UObjectHook.exists(self.current_weapon) then
        scope_location = self.current_weapon:K2_GetComponentLocation()
    end
    if not scope_location then return false end
    
    -- Calculate distance (in cm)
    local dx = head_location.X - scope_location.X
    local dy = head_location.Y - scope_location.Y
    local dz = head_location.Z - scope_location.Z
    local distance = math.sqrt(dx*dx + dy*dy + dz*dz)
    
    -- Check if within activation distance
    local threshold = Config.scopeActivationDistance or 15.0
    local result = distance < threshold
    
    self.last_activation_result = result
    return result
end


-- Guarded property write. On the joeyhodge backend / UE 5.5.4 assigning a UPROPERTY that
-- does not exist on the class (e.g. bCacheVolumetricCloudsShadowMaps, gone from
-- SceneCaptureComponent2D) throws a Lua error straight out of the caller. Before this
-- guard existed that throw escaped spawn_scene_capture_component AFTER the component was
-- created but BEFORE it was stored in self.scene_capture_component, so every deferred
-- fire leaked a fresh SceneCaptureComponent2D with bCaptureEveryFrame still at its
-- default (true) and a live TextureTarget: dozens of orphan captures per frame and no
-- scope image ever shown (confirmed via MCP object search, 2026-09-08).
local function setp(obj, name, value)
    local ok, err = pcall(function() obj[name] = value end)
    if not ok then
        print("[Scope] property write skipped: " .. tostring(name) .. " (" .. tostring(err) .. ")")
    end
    return ok
end

local function setpp(obj, name, value)
    local ok, err = pcall(function() obj.PostProcessSettings[name] = value end)
    if not ok then
        print("[Scope] PostProcessSettings write skipped: " .. tostring(name) .. " (" .. tostring(err) .. ")")
    end
    return ok
end

-- Capture source + exposure for the scope picture. Applied at spawn and again on the live capture when the dev
-- option (Config.scopeWorldExposure) or the exposure bias changes.
local function apply_capture_exposure(comp)
    if world_exposure() then
        -- SCS_SceneColorHDRNoAlpha (1): raw scene light before the capture's post-process chain, at a FIXED exposure
        -- (manual, bias 0, no physical camera), so it keeps the world's light units and the main view's exposure +
        -- tonemapper treat the picture like the world around it. The fixed exposure is the key part: the earlier
        -- use of this source (dropped 2026-09-08 as "blown out in daylight, black at night") ran the capture's own
        -- auto-exposure. Live-tested 2026-12-16: correct colours (FinalColorHDR with the tone curve off went cyan).
        setp(comp, "CaptureSource", 1)
        setpp(comp, "bOverride_AutoExposureMethod", true)
        setpp(comp, "AutoExposureMethod", 2) -- AEM_Manual
        setpp(comp, "bOverride_AutoExposureApplyPhysicalCameraExposure", true)
        setpp(comp, "AutoExposureApplyPhysicalCameraExposure", false)
        setpp(comp, "bOverride_AutoExposureBias", true)
        setpp(comp, "AutoExposureBias", 0.0) -- the bias acts on the picture gain instead (picture_gain)
    else
        -- SCS_FinalColorHDR (8): capture AFTER the post-process chain, with the scope's own auto-exposure (history
        -- kept alive by bAlwaysPersistRenderingState), tonemapper and colour grading. Tonemapped 0..1 output, so the
        -- brightness multiplier has to make up the gap to the world's exposure (the pre-2026-12-16 behaviour).
        setp(comp, "CaptureSource", 8)
        setpp(comp, "bOverride_AutoExposureMethod", false)
        setpp(comp, "bOverride_AutoExposureApplyPhysicalCameraExposure", false)
        setpp(comp, "bOverride_AutoExposureBias", true)
        setpp(comp, "AutoExposureBias", tonumber(Config.scopeExposureBias) or 0.0)
    end
end

function ScopeController:spawn_scene_capture_component(world, owner, pos, fov, rt)
    self:invalidate_vis_cache() -- a new component: the write-on-change visibility must write it
    diag("[Scope-Diag] spawn_scene_capture_component: ENTER")
    -- Use uevrUtils.createSceneCaptureComponent - stable uevr.api path, no D3D12 crash.
    -- Old code used scope_actor:AddComponentByClass which triggered pipeline recompilations.
    local comp = uevrUtils.createSceneCaptureComponent({visible=false, collisionEnabled=false})
    diag("[Scope-Diag] after createSceneCaptureComponent -> " .. tostring(comp ~= nil))
    if comp == nil then
        print("[Scope] Failed to spawn scene capture component")
        return
    end

    -- Order matters: disable per-frame capture FIRST so a failure part-way through
    -- configuration can never leave an actively-capturing orphan behind.
    setp(comp, "bCaptureEveryFrame", false)
    setp(comp, "bCaptureOnMovement", false)

    diag("[Scope-Diag] before TextureTarget = rt")
    setp(comp, "TextureTarget", rt)
    diag("[Scope-Diag] after TextureTarget = rt")
    setp(comp, "FOVAngle", fov)
    -- Removed in UE 5.5: bCacheVolumetricCloudsShadowMaps (write used to throw here).
    setp(comp, "bUseRayTracingIfEnabled", false)
    setp(comp, "bAlwaysPersistRenderingState", true)
    setp(comp, "bEnableVolumetricCloudsCapture", false)
    -- Capture source + exposure: world-referred picture by default (see world_exposure at the top of the file).
    apply_capture_exposure(comp)

    -- post processing (every override is a plain UPROPERTY on FPostProcessSettings)
    setpp(comp, "bOverride_MotionBlurAmount", true)
    setpp(comp, "MotionBlurAmount", 0.0)
    setpp(comp, "bOverride_ScreenSpaceReflectionIntensity", true)
    setpp(comp, "ScreenSpaceReflectionIntensity", 0.0)
    setpp(comp, "bOverride_AmbientOcclusionIntensity", true)
    setpp(comp, "AmbientOcclusionIntensity", 0.0)
    setpp(comp, "bOverride_BloomIntensity", true)
    setpp(comp, "BloomIntensity", 0.0)
    setpp(comp, "bOverride_LensFlareIntensity", true)
    setpp(comp, "LensFlareIntensity", 0.0)
    setpp(comp, "bOverride_VignetteIntensity", true)
    setpp(comp, "VignetteIntensity", 0.0)

    -- Internal resolution scale for the capture (2026-09-08). Verified live that the override is
    -- accepted on this build (read back 75 / true). Cheaper than a full 512x512 render; at this
    -- disc size the softening is barely visible. NOTE: per-capture ShowFlagSettings (shadows,
    -- fog) can NOT be set from Lua - the array-of-struct parameter is rejected by both the
    -- plugin bridge and the Lua binding - so this is the only capture-side cost lever available.
    local sp = tonumber(Config.scopeCaptureScreenPercentage) or 100.0
    sp = math.max(25.0, math.min(100.0, sp))
    if sp < 100.0 then
        setpp(comp, "bOverride_ScreenPercentage", true)
        setpp(comp, "ScreenPercentage", sp)
    end

    -- Disable Lumen GI and Lumen Reflections in the secondary (PIP) render pass.
    -- DynamicGlobalIlluminationMethod: 0=None, 1=SSGI, 2=Plugin, 3=Lumen
    -- ReflectionMethod:                0=None, 1=SSR,  2=Lumen
    setpp(comp, "bOverride_DynamicGlobalIlluminationMethod", true)
    setpp(comp, "DynamicGlobalIlluminationMethod", 0)
    setpp(comp, "bOverride_ReflectionMethod", true)
    setpp(comp, "ReflectionMethod", 0)

    pcall(function() comp:SetAbsolute(false, false, false) end)
    setp(comp, "bUsePawnControlRotation", false)

    pcall(function() comp:SetVisibility(false) end)
    -- Store BEFORE enabling capture so the lifecycle code in update_scope_state owns it
    -- from the first captured frame onward.
    self.scene_capture_component = comp
    self.scc_capture_state = nil  -- let update_scope_state apply the correct capture flags
    self.scc_inactive_frames = 0  -- a new camera starts its own idle count (the old one ran on while none existed)
    setp(comp, "bCaptureOnMovement", true) -- not "every frame", see update_scope_state
    scc_log("created")
    diag("[Scope-Diag] spawn_scene_capture_component: EXIT")
end

-- Live update after the exposure bias (Config.scopeExposureBias, stops) or the world-exposure option changed.
-- World exposure: the bias is part of the picture gain (glass DMI re-applies itself on the changed gain; the
-- cylinder is set here). Otherwise it is the capture's AutoExposureBias. Defined after setpp (a file-local).
function ScopeController:SetScopeExposureBias(value)
    if value ~= nil then Config.scopeExposureBias = tonumber(value) or 0.0 end
    if self.scene_capture_component and utils.validate_object(self.scene_capture_component) then
        apply_capture_exposure(self.scene_capture_component)
    end
    self:SetScopeBrightness(Config.scopeBrightnessAmplifier)
    self.glass_pic_key = nil
end
function ScopeController:spawn_scope(game_engine, pawn)
    local viewport = game_engine.GameViewport
    if viewport == nil then
        print("Viewport is nil")
        return
    end

    local world = viewport.World
    if world == nil then
        print("World is nil")
        return
    end

    if not pawn then
        return
    end

    -- Guard: only create PIP components if a scope is actually mounted on the weapon.
    -- Without this, the cylinder and SceneCaptureComponent2D spawn for every weapon
    -- equip (including scopeless pistols/shotguns) because spawn_scope() fires on every
    -- weapon_changed event with no scope-presence check.
    -- Check weapon_mesh first, then WeaponInHandsMesh (where scope attachments actually live).
    local weapon_mesh_for_check = GameState:GetEquippedWeapon()
    local scope_present = false
    -- Binoculars (2026-09-22): handled by stalker2/binoculars.lua with its own capture + lens
    -- discs. Never let the scope pipeline (cylinder, capture, glass-hide scan) touch that mesh.
    if weapon_mesh_for_check and self:is_binoculars(weapon_mesh_for_check) then
        weapon_mesh_for_check = nil
    end
    if weapon_mesh_for_check then
        scope_present = (GameState:get_scope_mesh(weapon_mesh_for_check) ~= nil)
        if not scope_present then
            local hands = GameState:GetWeaponInHandsMesh()
            if hands then
                scope_present = (GameState:get_scope_mesh(hands) ~= nil)
            end
        end
    end
    if not scope_present then
        -- No scope attached — ensure defer ticker stays dormant.
        self.pipDeferFrames = 0
        return
    end

    -- PiP scopes entirely disabled: tear down any existing components and bail out.
    -- Checked here (after scope_present) so we don't Reset on every scopeless weapon equip.
    if Config.pipScopesEnabled == false then
        self:Reset()
        return
    end

    local pawn_pos = pawn:K2_GetActorLocation()

    -- Defer ALL GPU work (render target, cylinder, SceneCaptureComponent2D) to the
    -- per-frame ticker in Update(). All three register GPU resources with D3D12 and
    -- can trigger PSO recompilation that races with UEVR's FFakeStereoRenderingHook
    -- during the renderer-settle window after injection OR after a level change.
    -- Crash signature: 0x000000000000000c (null FD3D12PipelineState dereference).
    -- Nothing GPU-related may be created synchronously on the weapon-equip frame.
    local anyMissing = not utils.validate_object(self.render_target)
                    or not utils.validate_object(self.scene_capture_component)
                    or not utils.validate_object(self.scope_plane_component)
    if anyMissing then
        if self.pipDeferFrames == 0 then
            -- Use whichever settle reference is more recent: initial script injection
            -- or the last level change.  lastLevelChangeTime is reset by the level-change
            -- handler each time IsLevelChanged() fires, so the first PIP scope equip
            -- after ANY level load always uses the long 300-frame defer (~3.3s at 90fps)
            -- regardless of how long the scripts have been running overall.
            local now = os.clock()
            local timeSinceSettle = math.min(now - scriptLoadTime, now - lastLevelChangeTime)
            local deferFrames = timeSinceSettle < 10.0 and 300 or 30
            self.pipDeferFrames = deferFrames
            print(string.format("[Scope] GPU creation deferred -- ticker armed (%d frames, %.1fs since settle)", deferFrames, timeSinceSettle))
        end
        -- Skip ALL GPU work here; both cylinder and SceneCaptureComponent2D
        -- are created in the per-frame ticker in Update() when the countdown fires.
        return
    else
        -- Both components already exist: reset defer counter.
        self.pipDeferFrames = 0
    end

end



-- Helper to reset material to original state (BlendMode 0, Opaque) for standard scopes
function ScopeController:reset_material_to_standard()
    local wanted_mat = utils.find_required_object(emissive_mesh_material_name)
    if wanted_mat then
        wanted_mat.BlendMode = 0 -- Opaque (7 is a translucent mode on UE 5.5 - see spawn_scope_plane)
        wanted_mat.TwoSided = 0
    end
end

-- Glass on a scope that is not the eyepiece keeps the game's own material (2026-12-31): the 4x scope
-- SM_as02_en_x4scope_1 has a light strip on top of its body (..._glass_top) and a separate front lens
-- (..._glass_front), and the PiP picture showed on both. Every other scope has a single glass material.
local function is_eyepiece_glass(material_name)
    local nm = material_name:lower()
    if not nm:find("glass", 1, true) then return false end
    return not (nm:find("glass_top", 1, true) or nm:find("glass_front", 1, true))
end

-- Hide the scope glass lens by replacing its material slot with an invisible DMI.
-- Must be called AFTER the SCC is fully initialised (i.e. after the deferred fire fires,
-- or on weapon-swap when the SCC already exists). Safe to call multiple times — skips
-- slots that already carry our ScopeGlassHideDMI.
function ScopeController:hide_scope_glass(weapon_mesh)
    -- FIX (2026-09-08): never hide the glass on a reflex sight. The opaque black DMI is only
    -- meant for PiP scopes (the cylinder sits in front of it); on a goloscope/colimscope it
    -- blacks out the whole sight. The deferred PiP fire used to call this unconditionally.
    if self.is_reflex_sight then return end
    local emissive_mat = utils.find_required_object(emissive_mesh_material_name)
    if not emissive_mat then
        print("[Scope] hide_scope_glass: emissive_mat not found")
        return
    end
    -- Do NOT change BlendMode here. EmissiveMeshMaterial is SHARED with the PiP cylinder's
    -- DMI; switching the parent to Translucent (2) on UE 5.5 selects a shader permutation that
    -- was never cooked and makes the cylinder vanish along with the glass. An opaque black
    -- emissive DMI on the glass slot is enough: the cylinder sits in front of it at the
    -- OpticCutoutSocket, and while inactive the scope simply shows a dark lens.
    local glass_meshes = GameState:get_all_scope_meshes(weapon_mesh)
    if not glass_meshes then return end
    for _, smesh in ipairs(glass_meshes) do
        -- FIX (2026-09-08): belt-and-braces name guard - never black out a reflex sight's
        -- glass even if is_reflex_sight is stale for some reason.
        local mesh_nm = smesh:get_fname():to_string():lower()
        local is_reflex_named = mesh_nm:find("goloscope") or mesh_nm:find("colimscope")
                             or mesh_nm:find("deadeye_scope") or mesh_nm:find("margach_scope")
        local snm = is_reflex_named and 0 or smesh:GetNumMaterials()
        for ss = 0, snm - 1 do
            local sm = smesh:GetMaterial(ss)
            if sm then
                -- Skip slots already carrying our hide / picture DMI
                local sm_name = sm:get_fname():to_string()
                local already = sm_name:find("ScopeGlassHideDMI") or sm_name:find("ScopeGlassPicDMI")
                if not already then
                    local par_ok, par = pcall(function() return sm.Parent end)
                    local par_name = (par_ok and par and uevrUtils.validate_object(par)) and par:get_fname():to_string() or ""
                    if is_eyepiece_glass(par_name) then
                        -- Keep the game's own glass material ALIVE before replacing it (2026-10-17). The game's
                        -- optic code keeps writing its ADS switches into it; once the slot no longer references
                        -- it the GC frees it, and the next ADS wrote into freed memory -> "FMallocBinned2 Attempt to
                        -- realloc an unrecognized pointer" fatal error (user report, ADS with the scope up). PiP Scopes
                        -- (Nexus 3022) documents the same trap. Restored to the slot in release_glass_keepalive.
                        self:keep_glass_alive(smesh, ss, sm)
                        -- Picture on the glass (2026-10-17, Config.pipOnGlass): the same emissive material as the
                        -- PiP cylinder, showing the PiP render target on the scope's own lens (confirmed live: the
                        -- glass surface displays it in VR). It stays black (Color 0) while the PiP is inactive;
                        -- update_glass_picture drives it and hides the cylinder. Off = the old black lens.
                        local on_glass = Config.pipOnGlass ~= false
                        local dmi_name = uevrUtils.fname_from_string(on_glass and "ScopeGlassPicDMI" or "ScopeGlassHideDMI")
                        local ok_dmi, dmi = pcall(function()
                            return smesh:CreateDynamicMaterialInstance(ss, emissive_mat, dmi_name)
                        end)
                        if ok_dmi and dmi then
                            local zero_color = StructObject.new(self.flinearColor_c)
                            zero_color.R = 0.0; zero_color.G = 0.0; zero_color.B = 0.0; zero_color.A = 0.0
                            pcall(function() dmi:SetVectorParameterValue("Color", zero_color) end)
                            if on_glass then
                                if utils.validate_object(self.render_target) then
                                    pcall(function() dmi:SetTextureParameterValue("LinearColor", self.render_target) end)
                                end
                                self.glass_pic_dmis = self.glass_pic_dmis or {}
                                table.insert(self.glass_pic_dmis, { mesh = smesh, dmi = dmi })
                                self.glass_pic_key = nil
                                print("[Scope] Glass lens shows the PiP picture (slot " .. ss .. ")")
                            else
                                print("[Scope] Glass lens hidden (slot " .. ss .. ")")
                            end
                        else
                            print("[Scope] WARNING: glass DMI creation failed on slot " .. ss)
                        end
                    end
                end
            end
        end
    end
end

-- "ColimScope" family (2026-10-20, live-tested on SM_Wpn_ColimScope_Ru_02_01): a separate, simple case -
-- the lens made see-through and a plain red dot fixed at it, whatever Config.reflexEnabled says. No parallax, no
-- aperture culling. The lens is a mini-PiP in flat play: its glass slots show the game's optic picture, so the tube
-- behind is closed by an inner body section; slots 1 + 4 = glass, 2 = inner tube (same material NAME as the outer
-- body in slot 0, hence by index), 5 = "mark" (native reticle plate, renders as a textured disc in VR).
local COLIM_HIDE_SLOTS = {
    ["SM_Wpn_ColimScope_Ru_02_01"] = { 1, 2, 4, 5 },
}
local colimTransparentRT = nil
local colimDumpedAsset = nil -- the last ColimScope asset whose material slots went to log.txt

local function colim_log(msg)
    pcall(function() uevr.params.functions.log_info("[ColimDot] " .. tostring(msg)) end)
end

-- 4x4 render target cleared to (0,0,0,0): the translucent widget material takes its opacity from this texture.
-- Created through uevrUtils.createRenderTarget2D (see get_render_target) and only after the post-load warmup.
local function colimTransparentTexture()
    if colimTransparentRT ~= nil and uevrUtils.validate_object(colimTransparentRT) ~= nil then return colimTransparentRT end
    colimTransparentRT = nil
    pcall(function() colimTransparentRT = uevrUtils.createRenderTarget2D({ width = 4, height = 4, format = 2 }) end)
    return colimTransparentRT
end

-- Each slot gets a Widget3DPassThrough_Translucent DMI (BlendMode Translucent BAKED into that engine instance - a
-- runtime BlendMode write on a cooked material is not honoured: it drew opaque black) fed the transparent texture.
-- The game's own material is kept alive first (keep_glass_alive) and put back by release_glass_keepalive on weapon /
-- scope change and Reset. Idempotent per slot. true = every slot is ours.
function ScopeController:hide_reflex_glass(mesh)
    local mat = utils.find_required_object("MaterialInstanceConstant /Engine/EngineMaterials/Widget3DPassThrough_Translucent.Widget3DPassThrough_Translucent")
    local tex = colimTransparentTexture()
    if not mat or not tex then return false end
    local asset = mesh.StaticMesh and mesh.StaticMesh:get_fname():to_string() or ""
    local slots = COLIM_HIDE_SLOTS[asset]
    if slots == nil then
        -- another ColimScope variant (the same sight on another weapon: _02_03 on the Val / Lavina, ...). Every variant
        -- logged so far has _02_01's layout - 0 body, 1 glass, 2 inner tube, 3 Mount_xx, 4 glass, 5 mark - so: glass,
        -- lens and mark slots by material name, plus the inner tube, a later slot with the body's (slot 0) material.
        -- The game's materials there are dynamic instances with a numeric suffix (MID_MI_Wpn_ColimScope_Ru_02_2147454122),
        -- so names are compared without it. The mount (..._Mount_03_...) keeps its own name and stays.
        slots = {}
        local function base(nm) return (nm:gsub("_%d+$", "")) end
        local s0 = mesh:GetMaterial(0)
        local bodyName = s0 and base(s0:get_fname():to_string()) or nil
        for slot = 0, mesh:GetNumMaterials() - 1 do
            local sm = mesh:GetMaterial(slot)
            local raw = sm and sm:get_fname():to_string() or ""
            local nm = raw:lower()
            if nm:find("glass", 1, true) or nm:find("lens", 1, true) or nm:find("mark", 1, true)
               or (slot > 0 and bodyName ~= nil and base(raw) == bodyName) then
                table.insert(slots, slot)
            end
        end
    end
    if colimDumpedAsset ~= asset then
        colimDumpedAsset = asset
        local parts = {}
        for slot = 0, mesh:GetNumMaterials() - 1 do
            local sm = mesh:GetMaterial(slot)
            parts[#parts + 1] = slot .. "=" .. (sm and sm:get_fname():to_string() or "nil")
        end
        colim_log(asset .. " material slots: " .. table.concat(parts, ", ") .. "; hiding slots " .. table.concat(slots, ","))
    end
    local clear = StructObject.new(self.flinearColor_c)
    clear.R = 1.0; clear.G = 1.0; clear.B = 1.0; clear.A = 0.0
    local all = true
    for _, slot in ipairs(slots) do
        local sm = mesh:GetMaterial(slot)
        if sm and not sm:get_fname():to_string():find("ReflexHideDMI", 1, true) then
            self:keep_glass_alive(mesh, slot, sm)
            -- unique name per slot: re-using one name in the same outer threw on the game thread (live test)
            local dmi = mesh:CreateDynamicMaterialInstance(slot, mat, uevrUtils.fname_from_string("ReflexHideDMI_" .. slot))
            if dmi then
                pcall(function() dmi:SetTextureParameterValue("SlateUI", tex) end)
                pcall(function() dmi:SetScalarParameterValue("OpacityFromTexture", 1.0) end)
                pcall(function() dmi:SetVectorParameterValue("TintColorAndOpacity", clear) end)
            else
                all = false
            end
        end
    end
    return all
end

-- Parallax-free dot (2026-12-14, contributed by a player; Config.colimDotNoParallax, on by default since 2026-12-16:
-- Debug Dev Config > Red Dot Sight Settings). It needs both eyes' views: under AFW (view 0 only) the dot stays fixed on the glass, see
-- COLIM_VIEW1_STALE_S. A dot fixed on the glass works like an
-- aperture sight: where it sits on the target depends on where the eye is. A real collimator's dot is an image at
-- infinity: the eye that looks through the tube sees it along the sight line wherever that eye is in the tube, and
-- the other eye does not see it. Here, every frame, the dot is put on the line from the eye that looks through the
-- tube, parallel to the sight line, deep in the tube near its front end. That eye sees it exactly along the sight
-- line; the other eye, outside the tube, has the tube's wall in the way. The eye positions are UEVR's own per-eye view
-- locations (on_post_calculate_stereo_view_offset), and the dot is placed in that callback after the right eye's
-- view, when the weapon has its final place for the frame (the callback is registered on first use, so it runs after
-- the ones registered at load, basic.lua's weapon move among them). The sight line runs from the old dot's place on
-- the glass to the point COLIM_ZERO_CM down the bore (the Muzzle socket's X axis, the axis the PiP scope camera looks
-- along): the sight is zeroed there. Config.colimDotNoParallax = false brings back the dot fixed on the glass.
-- (An earlier version put the dot on the target with a line trace: both eyes saw it, and next to a wall the tube
-- hid it. It also showed that uevrUtils.getLineTraceHitResult fails on uevrUtils.vector() arguments.)
local COLIM_REF_CM        = 15.0    -- the profile's dot scale is the size seen from this far (cm), as on the glass
local COLIM_ZERO_CM       = 5000.0  -- the sight line crosses the bore this far out (zeroed at 50 m)
local COLIM_APERTURE_CM   = 1.5     -- an eye farther off the sight line sees no dot (about the tube's inner radius)
local COLIM_EYE_MAX_CM    = 60.0    -- an eye farther behind the glass sees no dot
local COLIM_FRONT_GAP_CM  = 1.5     -- the dot this far behind the front of the sight's bounding box
local COLIM_DEPTH_DEFAULT = 6.0     -- cm ahead of the old dot when the sight's bounds give nothing usable
local COLIM_LOG_S         = 3.0     -- seconds between diagnostic lines in log.txt
local COLIM_STALE_S       = 0.5     -- the callback leaves the dot alone when Update has not refreshed it for this long
local COLIM_VIEW1_STALE_S = 1.0     -- no right-eye view for this long (AFW: view 0 only) = the dot stays fixed on the glass

local colimActive = nil        -- the ScopeController whose ColimScope dot follows the eyes (nil: none)
local colimEyes = {}           -- [0] left, [1] right: the latest view locations
local colimCallbackSet = false
local colimLastRightView = -100.0 -- os.clock() of the latest right-eye view (view_index 1)

local function cv_new(x, y, z) return { X = x, Y = y, Z = z } end
local function cv_sub(a, b) return cv_new(a.X - b.X, a.Y - b.Y, a.Z - b.Z) end
local function cv_dot(a, b) return a.X * b.X + a.Y * b.Y + a.Z * b.Z end
local function cv_len(a) return math.sqrt(cv_dot(a, a)) end
local function cv_mad(a, b, s) return cv_new(a.X + b.X * s, a.Y + b.Y * s, a.Z + b.Z * s) end

-- How far (cm) an eye is from the line through o along z; nil when it is not behind o within reach.
local function colim_eye_offset(eye, o, z)
    local v = cv_sub(eye, o)
    local along = cv_dot(v, z)
    if along > 0 or along < -COLIM_EYE_MAX_CM then return nil end
    return cv_len(cv_mad(v, z, -along))
end

local function colim_view_callback(device, view_index, world_to_meters, position, rotation, is_double)
    if view_index ~= 0 and view_index ~= 1 then return end
    colimEyes[view_index] = cv_new(position.x, position.y, position.z)
    if view_index == 1 then colimLastRightView = os.clock() end
    if view_index == 1 and colimActive ~= nil then
        local ctl = colimActive
        local ok, err = pcall(function() ctl:place_colim_dot() end)
        if not ok then ctl:colim_error(err) end
    end
end

function ScopeController:colim_error(msg)
    if (self.colim_err_time or 0) + COLIM_LOG_S <= os.clock() then
        self.colim_err_time = os.clock()
        colim_log("error: " .. tostring(msg))
    end
end

function ScopeController:set_colim_dot_shown(shown)
    if self.colim_dot_shown == shown then return end
    self.colim_dot_shown = shown
    self.colim_dot:SetVisibility(shown)
    if shown then self.colim_dot:SetHiddenInGame(false) end
end

-- cm from o along z to just behind the front of the sight mesh's bounding box (once per sight mesh)
function ScopeController:colim_front_depth(mesh, o, z)
    local addr = mesh:get_address()
    if self.colim_depth_addr == addr and self.colim_depth ~= nil then return self.colim_depth end
    local front = nil
    pcall(function()
        local box = mesh.StaticMesh:GetBoundingBox()
        local c = mesh:K2_GetComponentLocation()
        local f, r, u = mesh:GetForwardVector(), mesh:GetRightVector(), mesh:GetUpVector()
        for _, x in ipairs({ box.Min.X, box.Max.X }) do
            for _, y in ipairs({ box.Min.Y, box.Max.Y }) do
                for _, w in ipairs({ box.Min.Z, box.Max.Z }) do
                    local pt = cv_new(c.X + f.X * x + r.X * y + u.X * w,
                                      c.Y + f.Y * x + r.Y * y + u.Y * w,
                                      c.Z + f.Z * x + r.Z * y + u.Z * w)
                    local s = cv_dot(cv_sub(pt, o), z)
                    if front == nil or s > front then front = s end
                end
            end
        end
    end)
    local depth = front and (front - COLIM_FRONT_GAP_CM) or nil
    if depth == nil or depth < 2.0 or depth > 30.0 then depth = COLIM_DEPTH_DEFAULT end
    self.colim_depth_addr = addr
    self.colim_depth = depth
    colim_log(string.format("front of the sight's bounds %s cm ahead of the old dot; the dot goes %.1f cm ahead",
        front and string.format("%.1f", front) or "unknown", depth))
    return depth
end

-- One frame of the parallax-free dot (from colim_view_callback, after the right eye's view).
function ScopeController:place_colim_dot()
    if (self.colim_update_clock or 0) + COLIM_STALE_S < os.clock() then return end
    local dot, mesh, weapon_mesh, c = self.colim_dot, self.scope_mesh, self.colim_weapon_mesh, self.colim_params
    if c == nil or not uevrUtils.validate_object(dot) or not uevrUtils.validate_object(mesh) then return end
    local km = self.KismetMathLibrary
    local eyeL, eyeR = colimEyes[0], colimEyes[1]
    if km == nil or eyeL == nil or eyeR == nil then return end

    -- the old dot's place on the glass: the sight line starts there
    local sn = uevrUtils.fname_from_string(self.colim_dot_socket or "")
    local sl = mesh:GetSocketLocation(sn)
    local sr = mesh:GetSocketRotation(sn)
    local fx, ry, uz = km:GetForwardVector(sr), km:GetRightVector(sr), km:GetUpVector(sr)
    local o = cv_new(sl.X + fx.X * c.ox + ry.X * c.oy + uz.X * c.oz,
                     sl.Y + fx.Y * c.ox + ry.Y * c.oy + uz.Y * c.oz,
                     sl.Z + fx.Z * c.ox + ry.Z * c.oy + uz.Z * c.oz)

    -- the bore: the weapon mesh's Muzzle socket (looked up once per weapon mesh); without it the sight's own X axis
    if weapon_mesh ~= nil and not uevrUtils.validate_object(weapon_mesh) then weapon_mesh = nil end
    local addr = weapon_mesh and weapon_mesh:get_address() or nil
    if addr ~= self.colim_muzzle_addr then
        self.colim_muzzle_addr = addr
        self.colim_has_muzzle = false
        pcall(function()
            self.colim_has_muzzle = weapon_mesh:DoesSocketExist(uevrUtils.fname_from_string("Muzzle")) == true
        end)
        colim_log("weapon mesh " .. tostring(addr) .. ": Muzzle socket " .. (self.colim_has_muzzle and "found" or "missing, the sight's X axis is used"))
    end
    local m, a = o, cv_new(fx.X, fx.Y, fx.Z)
    if self.colim_has_muzzle then
        local mn = uevrUtils.fname_from_string("Muzzle")
        local ml = weapon_mesh:GetSocketLocation(mn)
        local mf = km:GetForwardVector(weapon_mesh:GetSocketRotation(mn))
        m, a = cv_new(ml.X, ml.Y, ml.Z), cv_new(mf.X, mf.Y, mf.Z)
    end
    -- the sight line, zeroed: from o to the bore COLIM_ZERO_CM out
    local zv = cv_sub(cv_mad(m, a, COLIM_ZERO_CM), o)
    local zl = cv_len(zv)
    if zl < 1.0 then return end
    local z = cv_new(zv.X / zl, zv.Y / zl, zv.Z / zl)

    -- the eye that looks through the tube: the one nearer the sight line, if near enough
    local offL = colim_eye_offset(eyeL, o, z)
    local offR = colim_eye_offset(eyeR, o, z)
    local eye, off = nil, nil
    if offL ~= nil and (offR == nil or offL <= offR) then
        eye, off = eyeL, offL
    elseif offR ~= nil then
        eye, off = eyeR, offR
    end
    local see = off ~= nil and off <= c.aperture

    local depth, t = nil, nil
    if see then
        local userDepth = Config.colimDotDepth or 0.0
        depth = userDepth > 0.0 and userDepth or self:colim_front_depth(mesh, o, z)
        -- across the sight line `depth` ahead of o; the dot where that eye's line along the sight line meets it
        t = cv_dot(cv_sub(o, eye), z) + depth
        local pos = cv_mad(eye, z, t)
        local k = t / COLIM_REF_CM
        if self.colim_scale_vec == nil then self.colim_scale_vec = Vector3d.new(0, 0, 0) end
        dot:SetWorldScale3D(self.colim_scale_vec:set(c.sx * k, c.sy * k, c.sz * k))
        dot:K2_SetWorldLocation(self.temp_vec3:set(pos.X, pos.Y, pos.Z), false, self.reusable_hit_result, false)
    end
    self:set_colim_dot_shown(see)
end

-- The plain dot: a small sphere on the sight's OpticCutoutSocket (its root if the socket is missing), offsets / size /
-- brightness from Config.redDotProfiles[<asset>] (Debug Dev Config > Red Dot Sight Settings). With
-- Config.colimDotNoParallax on (and right-eye views coming) place_colim_dot puts it every frame from the stereo view
-- callback; otherwise it stays on the glass, always visible.
function ScopeController:update_colim_dot(weapon_mesh)
    local mesh = self.scope_mesh
    if not uevrUtils.validate_object(self.colim_dot) then
        self.colim_dot = uevrUtils.createStaticMeshComponent("StaticMesh /Engine/EngineMeshes/Sphere.Sphere")
        if not self.colim_dot then return end
        self.colim_dot:SetCollisionEnabled(0)
        self.colim_dot.BoundsScale = 10
        local mat = utils.find_required_object("Material /Engine/EngineMaterials/Widget3DPassThrough.Widget3DPassThrough")
        if mat then
            self.colim_dot_material = self.colim_dot:CreateDynamicMaterialInstance(0, mat, uevrUtils.fname_from_string("ColimDotDMI"))
        end
        self.colim_dot_parent = nil
        self.colim_dot_key = nil
    end
    if self.colim_dot_parent ~= mesh then
        local socket = mesh:DoesSocketExist(uevrUtils.fname_from_string("OpticCutoutSocket")) and "OpticCutoutSocket" or ""
        self.colim_dot:K2_AttachToComponent(mesh, uevrUtils.fname_from_string(socket), 2, 2, 1, true)
        self.colim_dot:SetVisibility(true)
        self.colim_dot:SetHiddenInGame(false)
        self.colim_dot_shown = true
        self.colim_dot_socket = socket
        self.colim_dot_parent = mesh
        self.colim_dot_key = nil
        self.colim_depth_addr = nil
        colim_log(string.format("attached to %s, socket '%s', dot without parallax %s",
            mesh.StaticMesh and uevrUtils.getShortName(mesh.StaticMesh) or "?", socket, tostring(Config.colimDotNoParallax == true)))
    end
    local name = mesh.StaticMesh and uevrUtils.getShortName(mesh.StaticMesh) or ""
    local profiles = Config.redDotProfiles or {}
    local p = profiles[name]
    if p == nil and name:find("ColimScope_Ru_02", 1, true) then
        -- the same sight on another weapon (_02_03 on the Val / Lavina): the tuned _02_01 dot, not the 10x global size
        p = profiles["SM_Wpn_ColimScope_Ru_02_01"]
    end
    p = p or {}
    local sx = p.scaleX or p.size or Config.redDotSize or 0.007
    local sy = p.scaleY or p.size or Config.redDotSize or 0.007
    local sz = p.scaleZ or p.size or Config.redDotSize or 0.007
    local ox, oy, oz = p.offsetX or 0.0, p.offsetY or 0.0, p.offsetZ or 0.0
    local b = p.brightness or Config.redDotBrightness or 150.0
    -- The parallax-free dot is placed after the right eye's view. Under AFW only view 0 comes, so it would never be
    -- placed: the dot stays fixed on the glass until right-eye views arrive (also for the first frame after switching
    -- the option on). The callback is registered as soon as the option is on, so those views can be seen.
    local wanted = Config.colimDotNoParallax == true
    if wanted and not colimCallbackSet then
        colimCallbackSet = true
        uevr.sdk.callbacks.on_post_calculate_stereo_view_offset(colim_view_callback)
        colim_log("stereo view callback registered")
    end
    local noParallax = wanted and (os.clock() - colimLastRightView) < COLIM_VIEW1_STALE_S
    local key = string.format("%s|%g|%g|%g|%g|%g|%g|%g", tostring(noParallax), sx, sy, sz, ox, oy, oz, b)
    if key ~= self.colim_dot_key then
        self.colim_dot_key = key
        if not noParallax then
            self.colim_dot:SetWorldScale3D(uevrUtils.vector(sx, sy, sz))
            self.colim_dot:K2_SetRelativeLocation(uevrUtils.vector(ox, oy, oz), false, self.reusable_hit_result, false)
            self:set_colim_dot_shown(true)
        end
        if self.colim_dot_material then
            local c = StructObject.new(self.flinearColor_c)
            c.R = b; c.G = 0.0; c.B = 0.0; c.A = 1.0
            for _, pn in ipairs({ "EmissiveColor", "Color", "BaseColor", "Tint", "TintColorAndOpacity" }) do
                pcall(function() self.colim_dot_material:SetVectorParameterValue(pn, c) end)
            end
        end
    end
    if noParallax then
        local c = self.colim_params or {}
        c.sx, c.sy, c.sz, c.ox, c.oy, c.oz = sx, sy, sz, ox, oy, oz
        c.aperture = p.targetAperture or COLIM_APERTURE_CM
        self.colim_params = c
        self.colim_weapon_mesh = weapon_mesh
        self.colim_update_clock = os.clock()
        colimActive = self
    elseif colimActive == self then
        colimActive = nil
    end
end

function ScopeController:destroy_colim_dot()
    if colimActive == self then colimActive = nil end
    if self.colim_dot and uevrUtils.validate_object(self.colim_dot) then
        pcall(function() self.colim_dot:K2_DestroyComponent(self.colim_dot) end)
    end
    self.colim_dot = nil
    self.colim_dot_material = nil
    self.colim_dot_parent = nil
    self.colim_dot_key = nil
    self.colim_dot_shown = nil
    self.colim_dot_socket = nil
    self.colim_muzzle_addr = nil
    self.colim_depth_addr = nil
    self.colim_weapon_mesh = nil
end

-- Holds the game's original glass material of a slot we replace: an invisible component of ours carries it in its
-- material slot, so the GC never frees it while the game's optic code may still write into it (see hide_scope_glass).
function ScopeController:keep_glass_alive(mesh, slot, original)
    if original == nil then return end
    local holder = nil
    pcall(function()
        holder = uevrUtils.createStaticMeshComponent("StaticMesh /Engine/BasicShapes/Cylinder.Cylinder",
            { visible = false, collisionEnabled = false })
    end)
    if holder == nil then
        print("[Scope] WARNING: could not create the glass keep-alive holder")
        return
    end
    pcall(function()
        holder:SetHiddenInGame(true)
        holder:SetVisibility(false)
        holder:SetMaterial(0, original)
    end)
    self.glass_keepalive = self.glass_keepalive or {}
    table.insert(self.glass_keepalive, { mesh = mesh, slot = slot, original = original, holder = holder })
end

-- Puts the game's own glass back on every slot we replaced (while the scope mesh still exists), then drops the
-- holders. Called on weapon / scope change and Reset.
function ScopeController:release_glass_keepalive()
    local list = self.glass_keepalive
    self.glass_keepalive = nil
    if list == nil then return end
    for _, e in ipairs(list) do
        if utils.validate_object(e.mesh) and utils.validate_object(e.original) then
            pcall(function() e.mesh:SetMaterial(e.slot, e.original) end)
        end
        if e.holder ~= nil and utils.validate_object(e.holder) then
            local owner = nil
            pcall(function() owner = e.holder:GetOwner() end)
            if owner ~= nil and utils.validate_object(owner) then
                pcall(function() uevrUtils.destroy_actor(owner) end)
            else
                pcall(function() e.holder:K2_DestroyComponent(e.holder) end)
            end
        end
    end
end

-- Picture on the glass (Config.pipOnGlass): keeps the glass DMIs that hide_scope_glass made bound to the live render
-- target, at the scope brightness while the PiP is active and black otherwise. Returns true while the glass carries
-- the picture - the PiP cylinder is hidden then (it stays alive: activation, FOV and offsets still use it).
function ScopeController:update_glass_picture(active)
    local list = self.glass_pic_dmis
    if Config.pipOnGlass == false or list == nil or #list == 0 then return false end
    -- 2026-12-06: no new table / format string per frame - the list is only rebuilt when an entry died, and the
    -- "what was applied" key is kept as plain fields (glass_pic_key = nil still forces a re-apply).
    local liveCount, allLive = 0, true
    for _, e in ipairs(list) do
        if utils.validate_object(e.mesh) and utils.validate_object(e.dmi) then
            liveCount = liveCount + 1
        else
            allLive = false
        end
    end
    if liveCount == 0 then
        self.glass_pic_dmis = nil
        return false
    end
    local live = list
    if not allLive then
        live = {}
        for _, e in ipairs(list) do
            if utils.validate_object(e.mesh) and utils.validate_object(e.dmi) then live[#live + 1] = e end
        end
        self.glass_pic_dmis = live
    end
    local rt = utils.validate_object(self.render_target) and self.render_target or nil
    local rt_addr = nil
    if rt then
        local okA, a = pcall(rt.get_address, rt)
        if okA then rt_addr = a end
    end
    local b = active and picture_gain() or 0.0
    local bq = math.floor(b * 10000 + 0.5) -- the old key's %.4f resolution
    if self.glass_pic_key == nil or self.glass_pic_rt ~= rt_addr or self.glass_pic_b ~= bq or self.glass_pic_n ~= #live then
        self.glass_pic_key = true
        self.glass_pic_rt, self.glass_pic_b, self.glass_pic_n = rt_addr, bq, #live
        for _, e in ipairs(live) do
            pcall(function()
                if rt then e.dmi:SetTextureParameterValue("LinearColor", rt) end
                local c = StructObject.new(self.flinearColor_c)
                c.R = b; c.G = b; c.B = b; c.A = 1.0
                e.dmi:SetVectorParameterValue("Color", c)
            end)
        end
    end
    return true
end

-- Roll of the scope camera around its view axis: the cylinder's UV layout needs 90, the scope glass's 90 less
-- (picture on the glass came out turned 90 degrees, 2026-10-17); Config.pipGlassCaptureRoll trims it per setup.
-- Goes by what carries the picture, not by the setting alone: a scope without usable glass falls back to the cylinder,
-- and its picture lay on its side (2026-12-30, from optimumbox/STALKER2-UEVR).
function ScopeController:capture_roll()
    if Config.pipOnGlass ~= false and self.on_glass ~= false then return tonumber(Config.pipGlassCaptureRoll) or 0.0 end
    return 90.0
end

-- New Standalone Function: Scans weapon and applies material fixes INDEPENDENTLY of PIP
-- True when the equipped WeaponInHandsMesh currently carries the binoculars skeletal asset.
-- Keyed on the ASSET name: the component itself is recycled across every weapon.
function ScopeController:is_binoculars(weapon_mesh)
    if not weapon_mesh or not UEVR_UObjectHook.exists(weapon_mesh) then return false end
    local name = nil
    pcall(function()
        local asset = weapon_mesh.SkeletalMesh or weapon_mesh.SkinnedAsset
        if asset then name = uevrUtils.getShortName(asset) end
    end)
    return name ~= nil and string.find(string.lower(name), "binocular", 1, true) ~= nil
end

function ScopeController:scan_and_fix_materials(weapon_mesh)
    if not weapon_mesh then return end
    if self:is_binoculars(weapon_mesh) then return false end -- see is_binoculars / stalker2/binoculars.lua

    local found_any = false

    -- Helper to process a mesh
    local function process_mesh(mesh)
        if not mesh or not UEVR_UObjectHook.exists(mesh) then return false end
        
        -- Bug C fix: prefer the StaticMesh ASSET name (stable across saves),
        -- fall back to the component instance FName only if no asset is found.
        local name = nil
        local raw_name = nil
        if mesh.StaticMesh and UEVR_UObjectHook.exists(mesh.StaticMesh) then
            raw_name = mesh.StaticMesh:get_fname():to_string()
            name = raw_name:lower()
        end
        -- Fallback to component FName
        if not name or name == "" or name == "none" then
            name = mesh:get_fname():to_string():lower()
        end

        if name:find("deadeye_scope") or name:find("goloscope") or name:find("colimscope") or name:find("margach_scope") then  
             
             local min_index = 1
             if name:find("goloscope") then min_index = 2 
             elseif name:find("colimscope_mini") then min_index = 1
             elseif name:find("colimscope") then min_index = 2
             elseif name:find("deadeye_scope") then min_index = 1
             elseif name:find("margach_scope") then min_index = 2 end
             
             -- Apply the transparency fix and shadow suppression only when enabled.
             -- is_reflex_sight is still set (see below) so PIP scope never activates on reflex sights.
             local mesh_addr = mesh:get_address()
             -- "ColimScope" family (case-sensitive; SM_Wpn_ColimScope_Ru_02_01 / _02_03, 2026-10-20): its own simple
             -- case - lens hidden + plain dot, whatever reflexEnabled says (see hide_reflex_glass / update_colim_dot,
             -- driven per frame from Update). Never the apply_transparency_fix path (wrong slots, shared BlendMode).
             if raw_name and raw_name:find("ColimScope", 1, true) then
                 self.force_reflex_dot = true
             elseif Config.reflexEnabled ~= false then
                 if mesh_addr ~= self.transparency_fix_applied_addr then
                     -- Dump materials once for diagnostics
                     if not self.has_dumped_scope_mats then
                         self.has_dumped_scope_mats = true
                         print("\n[DEBUG-MAT] --- DUMPING SCOPE MATERIALS FOR: " .. name .. " ---")
                         local num_mats2 = mesh:GetNumMaterials()
                         for mi = 0, num_mats2 - 1 do
                             local mat2 = mesh:GetMaterial(mi)
                             if mat2 then
                                 print(string.format("[DEBUG-MAT] [%d]: %s", mi, mat2:get_fname():to_string()))
                             else
                                 print(string.format("[DEBUG-MAT] [%d]: NIL", mi))
                             end
                         end
                         print("[DEBUG-MAT] --- END MATERIAL DUMP ---\n")
                     end
                     pcall(function() self:apply_transparency_fix(mesh, min_index) end)
                     pcall(function()
                           mesh:SetCastShadow(false)
                           mesh:SetRenderCustomDepth(false)
                     end)
                     self.transparency_fix_applied_addr = mesh_addr
                     print("[DEBUG] Reflex Sight Detected (transparency fix applied): " .. name)
                 end
             else
                 -- Material fix disabled: reset addr so fix re-runs when re-enabled
                 self.transparency_fix_applied_addr = nil
             end
             
            -- Flag as reflex sight for red dot logic
             self.is_reflex_sight = true
             self.scope_mesh = mesh
             return true
        end
        return false
    end
    
    self.is_reflex_sight = false -- Reset before scan
    self.force_reflex_dot = false
    
    -- ROOT CAUSE FIX (confirmed via MCP live inspection):
    -- Scope attachments (goloscope, colimscope, etc.) are children of WeaponInHandsMesh,
    -- NOT of WeaponData.WeaponMesh (what weapon_mesh is). We must scan WeaponInHandsMesh too.
    local weapon_in_hands = GameState:GetWeaponInHandsMesh()
    
    -- Helper: scan a mesh's direct children and one level of grandchildren
    local function scan_mesh_children(parent_mesh)
        if not parent_mesh then return end
        local children = parent_mesh.AttachChildren
        if not children then return end
        for i = 1, #children do
            local child = children[i]
            if child and UEVR_UObjectHook.exists(child) then
                if process_mesh(child) then
                    print("[DEBUG] FOUND FIX TARGET: " .. child:get_fname():to_string())
                    found_any = true
                end
                if child.AttachChildren then
                    for j = 1, #child.AttachChildren do
                        local gc = child.AttachChildren[j]
                        if gc and UEVR_UObjectHook.exists(gc) then
                            if process_mesh(gc) then
                                print("[DEBUG] FOUND FIX TARGET (Nested): " .. gc:get_fname():to_string())
                                found_any = true
                            end
                        end
                    end
                end
            end
        end
    end

    -- 1. Primary scan: WeaponInHandsMesh (where scope SMCs actually live)
    if weapon_in_hands then
        scan_mesh_children(weapon_in_hands)
    end

    -- 2. Also check Main Scope Mesh via GameState cache (fallback for non-HandsOnly weapons)
    if not found_any then
        local main_scope = GameState:get_scope_mesh(weapon_mesh)
        if main_scope then
            if process_mesh(main_scope) then found_any = true end
        end
    end

    -- 3. Fallback: scan weapon_mesh children (WeaponData.WeaponMesh path, legacy)
    if not found_any then
        scan_mesh_children(weapon_mesh)
    end
    
    if not found_any then
         -- Always reset to standard if no target scope is found
         -- print("DEBUG: No transparent scope found. Resetting material.")
         self:reset_material_to_standard()
    end
    
    return found_any
end

function ScopeController:attach_components_to_weapon(weapon_mesh)
    if not weapon_mesh then return end
    self:invalidate_vis_cache() -- this sets the cylinder / capture visibility itself (SetVisibility(false) below)
    if self:is_binoculars(weapon_mesh) then return end -- binoculars have their own module

    -- Run the material fix logic first (Decoupled)
    local is_transparent_scope = self:scan_and_fix_materials(weapon_mesh)

    -- Detect and destroy scene capture if it's a transparency scope
    -- Detect and destroy scene capture if it's a transparency scope
    if is_transparent_scope then
         if self.scene_capture_component then
             -- Safety Check: Ensure component is valid before accessing
             if UEVR_UObjectHook.exists(self.scene_capture_component) then
                 if self.scene_capture_component.K2_DestroyComponent then
                     pcall(function() self.scene_capture_component:K2_DestroyComponent(self.scene_capture_component) end)
                     scc_log("destroyed: scope classified as reflex / transparent")
                 else
                     pcall(function() 
                        self.scene_capture_component:DetachFromParent(true, true)
                        self.scene_capture_component:SetVisibility(false)
                     end)
                 end
             end
             self.scene_capture_component = nil 
         end
         -- The lens disc goes too (2026-12-18). A PiP scope swapped for a reflex sight left it alive: the weapon-change
         -- teardown only destroys it when NO sight is fitted. The engine had moved it from the removed scope onto the
         -- weapon root (same relative offset), and update_scope_state showed it there whenever the reflex sight came
         -- near the eye - a small disc by the gun. Going back to a PiP scope is a scope change: spawn_scope finds the
         -- disc missing and arms its creation again.
         if self.scope_plane_component ~= nil then
             if UEVR_UObjectHook.exists(self.scope_plane_component) then
                 pcall(function()
                     self.scope_plane_component:SetVisibility(false)
                     self.scope_plane_component:SetHiddenInGame(true)
                     self.scope_plane_component:K2_DestroyComponent(self.scope_plane_component)
                 end)
             end
             self.scope_plane_component = nil
             self.scope_material = nil
             self.render_target = nil
             self:invalidate_vis_cache()
         end
         -- Return early to skip PIP attachment
         return
    end

    -- Find scope mesh first -- both components attach to it (Indiana-style)
    self.scope_mesh = GameState:get_scope_mesh(weapon_mesh)
    if not self.scope_mesh then
        local hands_mesh = GameState:GetWeaponInHandsMesh()
        if hands_mesh then
            self.scope_mesh = GameState:get_scope_mesh(hands_mesh)
        end
    end

    local parent_mesh = self.scope_mesh
    if parent_mesh == nil then
        -- print("[Scope] WARNING: Scope Mesh not found! Falling back to Weapon Mesh")
        parent_mesh = weapon_mesh
    end

    -- Set material parameters and hide glass-named components for PIP scopes.
    -- We cannot use CreateDynamicMaterialInstance on PIP scope glass slots (crashes the
    -- game's PIP render pipeline). Instead, hide components whose name contains "glass"
    -- or "lens" — these are dedicated glass components, separate from the scope body mesh.
    -- Set material parameters on all scope meshes.
    -- Glass DMI creation is intentionally deferred to the pipDeferFrames fire (~30 frames
    -- after weapon equip) to avoid racing with the game's own PIP SCC initialization.
    local all_scope_meshes = GameState:get_all_scope_meshes(weapon_mesh)
    if all_scope_meshes then
        for _, mesh in ipairs(all_scope_meshes) do
            mesh:SetScalarParameterValueOnMaterials("SightMaskScale", 0.0)
            mesh:SetScalarParameterValueOnMaterials("Deactivate_RT", 0.0)
        end
    end



    -- Attach SceneCapture to weapon Muzzle socket (objective/front lens end, naturally forward-facing)
    -- Guard: only attach the SCC when the cylinder (scope_plane_component) is ALSO ready.
    -- If we attach the SCC before the cylinder exists (e.g. when called from the weapon-change
    -- handler before the deferred fire), K2_AttachToComponent queues a render command that
    -- modifies the FPrimitiveSceneProxy while UEVR's hook chain is in an unsafe state →
    -- crash at 0x0C on the render thread ~30 frames later.
    -- The deferred fire always calls attach_components_to_weapon AFTER creating both
    -- scope_plane_component AND scene_capture_component, so the attach is safe there.
    local plane_ready = utils.validate_object(self.scope_plane_component)
    if self.scene_capture_component ~= nil and plane_ready then
        local wm_ok = UEVR_UObjectHook.exists(weapon_mesh)
        local wm_registered = wm_ok and pcall(function()
            local reg = weapon_mesh.bRegistered
            return reg
        end)
        if wm_ok and wm_registered then
            local socketName = "Muzzle"
            if not weapon_mesh:DoesSocketExist(socketName) then
                socketName = nil
            end
            pcall(function()
                self.scene_capture_component:K2_AttachToComponent(
                    weapon_mesh,
                    socketName,
                    2,    -- SnapToTarget (position at socket)
                    2,    -- SnapToTarget (rotation from socket)
                    0,    -- KeepRelative scale
                    false -- no weld
                )
            end)
            self.scene_capture_component:K2_SetRelativeRotation(self.temp_vec3:set(0, 0, self:capture_roll()), false, self.reusable_hit_result, false)
            self.capture_roll_applied = self:capture_roll()
            self.scene_capture_component:K2_SetRelativeLocation(self.temp_vec3:set(0, 0, 0), false, self.reusable_hit_result, false)
            self.scene_capture_component:SetVisibility(false)
            print("[Scope] SceneCapture attached to Muzzle socket (objective lens end)")
        else
            print("[Scope] WARNING: weapon_mesh not registered -- skipping SceneCapture attach (will retry next heartbeat)")
        end
    elseif self.scene_capture_component ~= nil and not plane_ready then
        -- Cylinder not ready yet (called from weapon-change handler before deferred fire).
        -- Skip the attach now; the deferred fire will call attach_components_to_weapon
        -- again once the cylinder exists and both will be attached together safely.
        diag("[Scope-Diag] attach: SCC exists but cylinder not ready -- deferring SCC attach to deferred fire")
    end

    -- Belt-and-braces (2026-09-08): a live DMI was observed with an EMPTY parameter set after a
    -- weapon swap (its LinearColor/Color writes had silently not stuck), which shows the
    -- engine's grey DefaultTexture grid on the lens. Re-apply both parameters here, on
    -- every attach, so the lens always points at the live render target.
    if utils.validate_object(self.scope_material) and utils.validate_object(self.render_target) then
        pcall(function() self.scope_material:SetTextureParameterValue("LinearColor", self.render_target) end)
        pcall(function()
            local c = StructObject.new(self.flinearColor_c)
            local b = picture_gain()
            c.R = b; c.G = b; c.B = b; c.A = 1.0
            self.scope_material:SetVectorParameterValue("Color", c)
        end)
    end

    -- Attach ocular lens cylinder to scope mesh (Indiana-style: KeepRelative, no socket, no weld)
    -- Guard: verify parent_mesh is still registered before attaching.
    if self.scope_plane_component then
        local pm_ok = UEVR_UObjectHook.exists(parent_mesh)
        local pm_registered = pm_ok and pcall(function()
            local reg = parent_mesh.bRegistered
            return reg
        end)
        if pm_ok and pm_registered then
            pcall(function()
                self.scope_plane_component:K2_AttachToComponent(
                    parent_mesh,
                    "OpticCutoutSocket",  -- attach to the scope's optic cutout socket
                    0,   -- KeepRelative
                    0,   -- KeepRelative
                    0,   -- KeepRelative
                    false -- no weld
                )
            end)
            local ocl_loc = Config.ocularLensLocation or {Config.cylinderDepth, Config.cylinderOffsetY or 0.0, Config.cylinderOffsetZ or 0.0}
            pcall(function() self.scope_plane_component:SetAbsolute(false, false, false) end)
            pcall(function() self.scope_plane_component.bUsePawnControlRotation = false end)
            self.scope_plane_component:K2_SetRelativeRotation(self.temp_vec3:set(0, 90, 90), false, self.reusable_hit_result, false)
            self.scope_plane_component:K2_SetRelativeLocation(self.temp_vec3:set(ocl_loc[1], ocl_loc[2], ocl_loc[3]), false, self.reusable_hit_result, false)
            local tubeDepth = Config.cylinderTubeDepth or 0.001
            uevrUtils.set_component_relative_scale(self.scope_plane_component, {Config.scopeDiameter, Config.scopeDiameter, tubeDepth})
            self.scope_plane_component:SetVisibility(false)
            print("[Scope] Ocular lens cylinder attached to scope mesh (KeepRelative)")
        else
            print("[Scope] WARNING: parent_mesh not registered -- skipping cylinder attach (will retry next heartbeat)")
        end
    end
end

-- Helper function moved to outer scope
function ScopeController:apply_transparency_fix(mesh, min_material_index)
    if not mesh then return end
    
    local num_materials = mesh:GetNumMaterials()
    
    local wanted_mat = utils.find_required_object(emissive_mesh_material_name)
    if not wanted_mat then 
        print("[Scope] Failed to find Translucent Template Material")
        return 
    end
    
    -- Force Translucent for the scope fix
    wanted_mat.BlendMode = 2 -- Translucent
    wanted_mat.TwoSided = 0
    wanted_mat.MaterialDomain = 0 -- Surface
    
     for i = min_material_index, num_materials - 1 do
        -- CHECK: Is the material already fixed?
        local current_mat = mesh:GetMaterial(i)
        local needs_fix = true
        
        if current_mat then
            local mat_name = current_mat:get_fname():to_string()
            if mat_name:find("ScopeFixDMI") then
                needs_fix = false  
                -- print("DEBUG: Material " .. i .. " is already fixed: " .. mat_name)
            else
                print("DEBUG: Material " .. i .. " needs fix. Current: " .. mat_name)
            end
        else
            print("DEBUG: Material " .. i .. " is nil")
        end
        
        if needs_fix then
            print("[ScopeFix] Applying transparency to material index " .. i .. " on " .. mesh:get_fname():to_string())
            local dmi_name = uevrUtils.fname_from_string("ScopeFixDMI_" .. tostring(i))
            local dmi = mesh:CreateDynamicMaterialInstance(i, wanted_mat, dmi_name)
            if dmi then
                local zero_color = StructObject.new(self.flinearColor_c)
                zero_color.R = 0.0
                zero_color.G = 0.0
                zero_color.B = 0.0
                zero_color.A = 0.0 -- Invisible
                dmi:SetVectorParameterValue("Color", zero_color)
            else
                print("DEBUG: Failed to create DMI for index " .. i)
            end
        end
    end
end


function ScopeController:update_scope_state(pawn, weapon_mesh)
    -- Robust Time-Based Heartbeat (Runs once per second)
    local current_time = os.clock()
    if not self.last_scan_time or (current_time - self.last_scan_time > 1.0) then
         self.last_scan_time = current_time
         if weapon_mesh then
             -- PERF: Skip the expensive full re-scan if we already know this is a reflex sight
             -- and the scope mesh is still alive. Only re-scan if:
             --   a) scope not yet detected (is_reflex_sight=false)
             --   b) scope_mesh was invalidated
             --   c) safety re-scan every 30 seconds (catches hot-swaps that bypass weapon_changed)
             local scope_confirmed = self.is_reflex_sight
                 and self.scope_mesh
                 and UEVR_UObjectHook.exists(self.scope_mesh)
             local needs_rescan = not scope_confirmed
             if not needs_rescan then
                 self.heartbeat_rescan_tick = (self.heartbeat_rescan_tick or 0) + 1
                 if self.heartbeat_rescan_tick >= 30 then
                     self.heartbeat_rescan_tick = 0
                     needs_rescan = true  -- safety net: re-check every 30 seconds
                 end
             end
             if needs_rescan then
                 self:attach_components_to_weapon(weapon_mesh)
             end
         end -- if weapon_mesh
    end -- heartbeat

    -- Distance-based activation: Scope only renders when close to HMD (ADS is kept out by the crash guard below).
    -- (2026-12-18) There used to be a second condition here, GameState:is_scope_active(pawn) - "the game's own
    -- optic flag". It never was one (see gamestate.lua): constant per load, true in 255 loads of 256, and in the
    -- remaining one no scope picture came up on any weapon until the next save load. Removed.
    local within_distance = self:IsWithinActivationDistance()
    local current_scope_state = within_distance
    -- the deferred spawn block only creates the scope camera while this is true (see there)
    self.scope_view_active = current_scope_state
    -- remembered for the lifecycle log: which check turned the scope off
    if current_scope_state then
        self.scc_off_reason = nil
    elseif self.scc_off_reason == nil then
        self.scc_off_reason = (not within_distance) and "eye beyond activation distance" or "game scope-active flag off"
    end

    -- ADS CRASH GUARD (2026-09-08): the game's own ADS scope rendering must never overlap
    -- our SceneCaptureComponent2D. With the SCC alive, pressing ADS on a scoped weapon
    -- crashed the game thread inside a UEVRBackend hook (EXCEPTION_ACCESS_VIOLATION,
    -- UEVRBackend+0x2461ed, dump UECC-...1794EB02). The old 30-frame inactivity teardown
    -- assumed ADS moves the scope away from the HMD; in VR it does not. Read the aim flag
    -- EVERY tick (GameState.isAiming is throttled to every 3 ticks - too slow) and tear the
    -- SCC down the same frame ADS starts; hold recreation for 30 frames after ADS ends.
    local aiming = false
    pcall(function()
        local ai = pawn.Mesh.AnimScriptInstance
        local ad = ai.WeaponData.AimingData
        aiming = (ad.bAiming == true) or ((ad.AimAlpha or 0) > 0.001)
    end)
    if aiming then
        self.adsGuardFrames = 30
    elseif (self.adsGuardFrames or 0) > 0 then
        self.adsGuardFrames = self.adsGuardFrames - 1
    end
    local adsBlocked = (self.adsGuardFrames or 0) > 0
    if adsBlocked then
        current_scope_state = false
        if self.scene_capture_component ~= nil then
            pcall(function()
                if UEVR_UObjectHook.exists(self.scene_capture_component) then
                    self.scene_capture_component.bCaptureEveryFrame = false
                    self.scene_capture_component.bCaptureOnMovement = false
                    self.scene_capture_component:K2_DestroyComponent(self.scene_capture_component)
                end
            end)
            self.scene_capture_component = nil
            self.scc_capture_state = nil
            self.scc_inactive_frames = 0
            self.scc_active_confirm = 0
            scc_log("destroyed: ADS crash guard (aiming flag / AimAlpha)")
        end
        -- Cancel a pending camera RE-creation (the raise path arms a new one after ADS). But never the FIRST
        -- creation after an equip, the one that also makes the cylinder (2026-12-18): nothing re-arms that one -
        -- the raise path needs the cylinder for its distance check - so an ADS press inside the start-up delay (30
        -- frames, 300 after a load = ~10 s at 30 fps) left the scope black until the weapon was changed. It stays
        -- armed; the deferred block does not count down while the guard is on.
        if utils.validate_object(self.scope_plane_component) then
            self.pipDeferFrames = 0
        end
    end
    self:report_if_stuck()
    
    if current_scope_state then
        -- Throttle FOV update to every 3 ticks: FOV only changes during ADS transitions (slow)
        if self.scopeInternalTick % 3 == 0 then
            self:Recalculate_FOV(pawn)
        end
    end
    -- SCC LIFECYCLE: destroy the SceneCaptureComponent2D after sustained inactivity so
    -- it cannot issue GPU draw calls while UEVR's stereo hook is mid-frame during ADS.
    -- SetVisibility/CaptureEveryFrame are insufficient — the SCC still holds GPU
    -- resources that UEVR's render-thread hook can race against.
    --
    -- Destroy threshold : 30 frames (~330 ms at 90 fps) of continuous inactivity.
    --   → Absorbs brief look-aways without destroying/recreating.
    --   → ADS press → weapon raises → scope leaves HMD distance → 30 frames elapses
    --     → SCC destroyed cleanly before any render conflict can occur.
    --
    -- Re-create threshold: 5 frames of continuous confirmed-active state.
    --   → Arms pipDeferFrames=5 → existing deferred-spawn block recreates the SCC.
    --   → scope_plane_component and render_target are still alive; only SCC is missing.
    if current_scope_state then
        self.scc_inactive_frames = 0
        if not utils.validate_object(self.scene_capture_component) then
            -- SCC is gone — count confirmed-active frames before re-arming the spawn
            self.scc_active_confirm = (self.scc_active_confirm or 0) + 1
            if self.scc_active_confirm >= 5 and self.pipDeferFrames == 0 then
                self.scc_active_confirm = 0
                self.pipDeferFrames = 5   -- deferred-spawn block will recreate SCC
                -- print("[Scope] SCC recreate armed (5-frame defer) after scope reactivation")
            end
        else
            self.scc_active_confirm = 0
            -- SCC exists and scope is active: ensure it is capturing
            if self.scc_capture_state ~= true then
                self.scc_capture_state = true
                pcall(function()
                    -- Property names carry the 'b' prefix (the unprefixed spelling used here until
                    -- 2026-09-23 was a silent no-op inside pcall).
                    -- "Every frame" stays off (2026-12-30, from optimumbox/STALKER2-UEVR): it follows the component's
                    -- tick, which the game slows down (optimumbox measured ten a second), and while it is on the engine
                    -- ignores the movement flag. The camera moves with the gun, so movement means every frame.
                    self.scene_capture_component.bCaptureEveryFrame = false
                    self.scene_capture_component.bCaptureOnMovement  = true
                end)
            end
        end
    else
        self.scc_active_confirm = 0
        self.scc_inactive_frames = (self.scc_inactive_frames or 0) + 1

        if self.scene_capture_component ~= nil
           and UEVR_UObjectHook.exists(self.scene_capture_component) then
            -- Immediately stop GPU captures on the first inactive frame
            if self.scc_capture_state ~= false then
                self.scc_capture_state = false
                pcall(function()
                    self.scene_capture_component.bCaptureEveryFrame = false
                    self.scene_capture_component.bCaptureOnMovement  = false
                end)
            end
            -- After 30 continuous inactive frames: destroy the SCC entirely
            if self.scc_inactive_frames >= 30 then
                pcall(function()
                    self.scene_capture_component:K2_DestroyComponent(self.scene_capture_component)
                end)
                self.scene_capture_component = nil
                self.scc_capture_state = nil
                self.scc_inactive_frames = 0
                scc_log("destroyed: 30 inactive frames (" .. tostring(self.scc_off_reason) .. ")")
            end
        end
    end

    -- picture on the scope glass: drives the glass and hides the cylinder (one visibility write per frame, no toggling)
    local okGlass, glassShown = pcall(function() return self:update_glass_picture(current_scope_state) end)
    glassShown = okGlass and glassShown == true
    if current_scope_state then
        self.on_glass = glassShown -- what carries the picture, for capture_roll
        if utils.validate_object(self.scene_capture_component) then scopeHaze.keep() end
    end
    if self.scope_plane_component ~= nil then
        local cylinderShown = current_scope_state and not glassShown
        self:set_shown_cached("cylinder", self.scope_plane_component, cylinderShown)
    end
    if self.scene_capture_component ~= nil then
        self:set_shown_cached("scc", self.scene_capture_component, current_scope_state)
        -- the capture roll follows what carries the picture (panel changes apply live)
        local roll = self:capture_roll()
        if self.capture_roll_applied ~= nil and self.capture_roll_applied ~= roll then
            self.capture_roll_applied = roll
            pcall(function()
                self.scene_capture_component:K2_SetRelativeRotation(self.temp_vec3:set(0, 0, roll), false, self.reusable_hit_result, false)
            end)
        end
    end
    -- Per-scope profile (mesh ASSET name, matches currentScopeName in the Entry.lua UI), only while shown.
    -- The asset name is remembered per scope component (2026-12-06: was a closure + FName string every frame).
    local sProf = EMPTY_PROFILE
    if current_scope_state and self.scope_mesh then
        local okA, addr = pcall(self.scope_mesh.get_address, self.scope_mesh)
        local sName = nil
        if okA and addr ~= nil and addr == self.sprof_name_addr then
            sName = self.sprof_name
        else
            pcall(function()
                if self.scope_mesh.SkeletalMesh then
                    sName = uevrUtils.getShortName(self.scope_mesh.SkeletalMesh)
                elseif self.scope_mesh.StaticMesh then
                    sName = uevrUtils.getShortName(self.scope_mesh.StaticMesh)
                else
                    sName = uevrUtils.getShortName(self.scope_mesh)
                end
            end)
            if okA then
                self.sprof_name_addr = addr
                self.sprof_name = sName
            end
        end
        sProf = (sName and Config.scopeProfiles and Config.scopeProfiles[sName]) or EMPTY_PROFILE
    end
    -- PiP reticule dot: show/hide + offset and scale (identical pattern to reflex UpdateReticulePosition).
    -- 2026-12-06: written when they change (plus a 1 s safety re-apply) instead of 4 UFunction calls + 2 new
    -- vector structs every frame.
    if self.pip_reticule_component ~= nil and utils.validate_object(self.pip_reticule_component) then
        local dotShown = current_scope_state
        self:set_shown_cached("pipdot", self.pip_reticule_component, dotShown)
        if dotShown then
            -- Offset (relative to attached scope mesh root)
            local ox = sProf.pipDotOffsetX or Config.pipDotOffsetX or -13.0
            local oy = sProf.pipDotOffsetY or Config.pipDotOffsetY or   0.8
            local oz = sProf.pipDotOffsetZ or Config.pipDotOffsetZ or   8.3
            -- Scale
            local sx = sProf.pipDotScaleX or Config.pipDotScaleX or 0.000010
            local sy = sProf.pipDotScaleY or Config.pipDotScaleY or 0.0002
            local sz = sProf.pipDotScaleZ or Config.pipDotScaleZ or 0.0002
            local d = self.pipdot_applied
            local now = os.clock()
            local okP, pAddr = pcall(self.pip_reticule_component.get_address, self.pip_reticule_component)
            if d == nil or not okP or d.addr ~= pAddr or d.ox ~= ox or d.oy ~= oy or d.oz ~= oz
               or d.sx ~= sx or d.sy ~= sy or d.sz ~= sz or now - d.at > 1.0 then
                self.pip_reticule_component:K2_SetRelativeLocation(
                    uevrUtils.vector(ox, oy, oz), false, self.reusable_hit_result, false)
                self.pip_reticule_component:SetWorldScale3D(uevrUtils.vector(sx, sy, sz))
                d = d or {}
                d.addr, d.ox, d.oy, d.oz, d.sx, d.sy, d.sz, d.at = (okP and pAddr or nil), ox, oy, oz, sx, sy, sz, now
                self.pipdot_applied = d
            end
        else
            self.pipdot_applied = nil -- re-apply on the next show
        end
    end
end

-- Stuck-scope report (2026-12-18): one log.txt line when a PiP scope has been at the eye for 3 s and there still is
-- no scope camera, with every condition that can hold it back. Checked twice a second and only while there is no
-- camera. A black lens used to leave no trace at all (no [ScopeSCC] line = nothing to go on).
function ScopeController:report_if_stuck()
    local now = os.clock()
    if now < (self.stuck_next_check or 0) then return end
    self.stuck_next_check = now + 0.5
    local dist = nil
    if not self.is_reflex_sight and Config.pipScopesEnabled ~= false and not GameState.inMenu
       and self.scope_mesh and UEVR_UObjectHook.exists(self.scope_mesh)
       and not utils.validate_object(self.scene_capture_component) then
        pcall(function()
            local head = controllers.getControllerLocation(2)
            local loc = self.scope_mesh:K2_GetComponentLocation()
            if head and loc then
                local dx, dy, dz = head.X - loc.X, head.Y - loc.Y, head.Z - loc.Z
                dist = math.sqrt(dx * dx + dy * dy + dz * dz)
            end
        end)
    end
    if dist == nil or dist >= (Config.scopeActivationDistance or 15.0) then
        self.stuck_since, self.stuck_logged = nil, nil
        return
    end
    self.stuck_since = self.stuck_since or now
    if not self.stuck_logged and now - self.stuck_since >= 3.0 then
        self.stuck_logged = true
        scc_log(string.format("no scope camera after 3 s at the eye (%.0f cm): cylinder=%s target=%s startDelay=%s warmup=%s adsGuard=%s viewActive=%s",
            dist, tostring(utils.validate_object(self.scope_plane_component) ~= nil),
            tostring(utils.validate_object(self.render_target) ~= nil), tostring(self.pipDeferFrames),
            tostring(warmupSphereDone), tostring(self.adsGuardFrames), tostring(self.scope_view_active)))
    end
end

-- Write-on-change visibility for the PiP components (2026-12-06): update_scope_state used to issue SetVisibility +
-- SetHiddenInGame on the cylinder, the capture and the dot EVERY frame while a scoped weapon is held. Keyed on the
-- component address, re-applied at least once a second as a safety net, and cleared wherever other code in this
-- file sets these components' visibility itself (spawns, attach_components_to_weapon, Reset).
function ScopeController:set_shown_cached(slot, comp, shown)
    local okA, addr = pcall(comp.get_address, comp)
    if not okA then addr = nil end
    self.vis_cache = self.vis_cache or {}
    local c = self.vis_cache[slot]
    local now = os.clock()
    if c ~= nil and addr ~= nil and c.addr == addr and c.shown == shown and now - c.at <= 1.0 then return end
    comp:SetVisibility(shown)
    comp:SetHiddenInGame(not shown)
    if c == nil then
        c = {}
        self.vis_cache[slot] = c
    end
    c.addr, c.shown, c.at = addr, shown, now
end

function ScopeController:invalidate_vis_cache()
    self.vis_cache = nil
    self.pipdot_applied = nil
end

function ScopeController:GetRelativeLocation(component, point)
    local pomponent_transform = component:K2_GetComponentToWorld()
    local pomponent_rotation_inv_q = self.KismetMathLibrary:Quat_Inversed(pomponent_transform.Rotation)
    local location_diff = StructObject.new(self.fvector_c)
    location_diff.X = point.X - pomponent_transform.Translation.X
    location_diff.Y = point.Y - pomponent_transform.Translation.Y
    location_diff.Z = point.Z - pomponent_transform.Translation.Z
    local relative_location = self.KismetMathLibrary:Quat_RotateVector(pomponent_rotation_inv_q, location_diff)
    return relative_location
end

function ScopeController:UpdateIndoorMode(indoor)
    if self.scene_capture_component then
        self.scene_capture_component.CaptureSource = indoor and 8 or 0
    end
end

-- function ScopeController:CalcActorScreenSizeSqUE(actor, eye)
--     if motionControllerActors:GetHMD() == nil then
--         return 1.0
--     end
--     local projection_matrix = UEVR_Matrix4x4f.new()
--     uevr.params.vr.get_ue_projection_matrix(eye, projection_matrix)
--     -- col is zero indexed, row is one indexed....
--     local ScreenMultiple = math.max(0.5 * projection_matrix[0][1], 0.5 * projection_matrix[1][2]);
--     -- local origin = StructObject.new(self.fvector_c)
--     local boxextent = StructObject.new(self.fvector_c)
--     local origin = self.scope_plane_component:K2_GetComponentLocation()
--     actor:GetActorBounds(false, origin, boxextent, false)
--     local radius = math.max(boxextent.X, boxextent.Y, boxextent.Z)
--     -- local radius = 100.0 * 0.025 * 0.5
--     local hmd_component= motionControllerActors:GetHMD()
--     local relative_location = self:GetRelativeLocation(hmd_component, origin)
--     local distance = math.max(0.01, relative_location.X)
--     local distance_squared = math.max(0.1, distance * distance * projection_matrix[2][4])
--     local screen_radius_squared = (ScreenMultiple * radius * ScreenMultiple * radius) / distance_squared
--     return screen_radius_squared
-- end

-- local function distance(from, to)
--     local dx = from.X - to.X
--     local dy = from.Y - to.Y
--     local dz = from.Z - to.Z
--     return math.sqrt(dx * dx + dy * dy + dz * dz)
-- end

-- function ScopeController:GetViewDistance(eye)
--     local origin = self.scope_plane_component:K2_GetComponentLocation()
--     return distance(origin, eye == 0 and self.left_view_location or self.right_view_location)
-- end

-- function ScopeController:CalcActorScreenSizeSq(actor, eye)
--     if motionControllerActors:GetHMD() == nil then
--         return 1.0
--     end
--     local projection_matrix = UEVR_Matrix4x4f.new()
--     uevr.params.vr.get_ue_projection_matrix(eye, projection_matrix)
--     -- col is zero indexed, row is one indexed....
--     local tanFov = 2.0 / projection_matrix[0][1];
--     -- local tanHalfFov = math.tan(math.atan(tanFov) * 0.5);
--     local origin = StructObject.new(self.fvector_c)
--     local boxextent = StructObject.new(self.fvector_c)
--     actor:GetActorBounds(false, origin, boxextent, false)
--     -- local origin = self.scope_plane_component:K2_GetComponentLocation()
--     local hmd_component= motionControllerActors:GetHMD()
--     local relative_location = self:GetRelativeLocation(hmd_component, origin)
--     local radius = math.max(boxextent.X, boxextent.Y, boxextent.Z)
--     -- local radius = 100.0 * Config.scopeDiameter * 0.5
--     local distance = relative_location.X  -- - projection_matrix[2][4]
--     local distance = math.max(0.01, distance)
--     -- local distance_squared = distance * distance  * projection_matrix[2][4]
--     local screen_radius_squared = (2.0 * radius) / (tanFov * distance)
--     return screen_radius_squared -- 1.5 is magic number which does not make any sense
-- end


function ScopeController:Recalculate_FOV(c_pawn)
    if self.scene_capture_component == nil then return end

    local disc_radius_cm = Config.scopeDiameter * 50.0  -- cylinder base radius = 50 UU at scale 1
    local captured_fov = nil

    if Config.scopeExpandingFOV and self.scope_plane_component
    and UEVR_UObjectHook.exists(self.scope_plane_component) then
        -- EXPANDING FOV MODE:
        -- capture_FOV tracks the disc's live angular size from the HMD.
        -- Effect: closer eye → wider scope view, but every object in the scope stays
        -- the same apparent size (magnification = 1/scopeMagnifier, constant with distance).
        local head_loc = controllers.getControllerLocation(2)
        local scope_loc = nil
        pcall(function() scope_loc = self.scope_plane_component:K2_GetComponentLocation() end)
        if head_loc and scope_loc then
            local dx = head_loc.X - scope_loc.X
            local dy = head_loc.Y - scope_loc.Y
            local dz = head_loc.Z - scope_loc.Z
            local dist = math.max(math.sqrt(dx*dx + dy*dy + dz*dz), 0.1)
            local disc_fov_deg = math.deg(math.atan(disc_radius_cm / dist)) * 2.0
            captured_fov = math.max(1.0, math.min(170.0, disc_fov_deg * Config.scopeMagnifier))
        end
    end

    if captured_fov == nil then
        -- FIXED CONTENT MODE (default):
        -- capture_FOV is locked to the disc's angular size at the activation distance.
        -- Same world content is framed regardless of HMD distance.
        -- Objects inside appear larger as you lean in (the disc physically fills more of your view).
        local ref_dist = math.max(Config.scopeActivationDistance or 15.0, 0.5)
        local disc_fov_at_ref = math.deg(math.atan(disc_radius_cm / ref_dist)) * 2.0
        captured_fov = math.max(1.0, math.min(170.0, disc_fov_at_ref * Config.scopeMagnifier))
    end

    self.scene_capture_component.FOVAngle = captured_fov
end


function ScopeController:Update(engine)
    -- Self-healing: if ResetStatic() was called without a matching InitStatic()
    -- (e.g. after on_script_reset when the require cache keeps the old instance),
    -- re-initialise here so Update() doesn't silently fail inside pcall.
    if not self.Statics then
        if not self:InitStatic() then return end
    end
    local c_pawn = api:get_local_pawn(0)
    local weapon_mesh = GameState:GetEquippedWeapon()
    if weapon_mesh then
        -- Bug B fix: if a previous reticule spawn failed (Sphere mesh not loaded yet),
        -- invalidate current_weapon once per ~second so weapon_changed fires and retries the spawn.
        if self.reticule_spawn_failed then
            self.reticule_spawn_retry_tick = (self.reticule_spawn_retry_tick or 0) + 1
            if self.reticule_spawn_retry_tick % 60 == 0 then
                self.current_weapon = nil  -- force weapon_changed = true next tick
            end
        end

        -- fix_materials(weapon_mesh)
        local weapon_changed = not self.current_weapon or weapon_mesh.AnimScriptInstance ~= self.current_weapon.AnimScriptInstance
        -- Check for a live scope swap (user detached one and attached another)
        -- Capture whether we had NO scope before this detection runs.
        -- Used below to distinguish scope ADD (nil->scope, always refresh)
        -- from scope SWAP (A->B, keep ADS gate so we don't force-spawn while idle).
        local had_no_scope = (self.tracked_main_mesh_addr == nil)
        -- Search weapon_mesh children first, then WeaponInHandsMesh (where x8scope etc. live).
        local current_true_scope = GameState:get_scope_mesh(weapon_mesh)
        if not current_true_scope then
            local hands_mesh = GameState:GetWeaponInHandsMesh()
            if hands_mesh then
                current_true_scope = GameState:get_scope_mesh(hands_mesh)
            end
        end
        local was_scope_swapped = false
        if current_true_scope then
            local scope_addr = current_true_scope:get_address()
            if self.tracked_main_mesh_addr ~= scope_addr then
                was_scope_swapped = true
                self.tracked_main_mesh_addr = scope_addr
                self:destroy_reticule_actor()
            end
        elseif self.tracked_main_mesh_addr ~= nil then
            was_scope_swapped = true
            self.tracked_main_mesh_addr = nil
            self:destroy_reticule_actor()
        end

        -- Bug E fix: get_scope_mesh may return nil for nested scopes (on rails), but
        -- scan_and_fix_materials() may already have set self.scope_mesh from its deeper scan.
        if not current_true_scope and self.scope_mesh and UEVR_UObjectHook.exists(self.scope_mesh) then
            local deep_addr = self.scope_mesh:get_address()
            -- (not a sight that is still in the player's hand: stalker2/fit_parts.lua)
            if self.tracked_main_mesh_addr ~= deep_addr and deep_addr ~= GameState.pendingPartAddr then
                was_scope_swapped = true
                had_no_scope = true
                self.tracked_main_mesh_addr = deep_addr
                self:destroy_reticule_actor()
            end
        end

        -- Scope ADD (no scope -> scope): always refresh regardless of ADS state.
        -- (the old "and (had_no_scope or is_scope_active)" was always true in a working load - see gamestate.lua)
        local scope_changed = was_scope_swapped
        if weapon_changed or scope_changed then

            -- Update current weapon reference
            self.current_weapon = weapon_mesh

            -- Clear transparency addr so apply_transparency_fix always runs fresh on weapon change
            -- (needed for save loads where scope addr may be identical to previous session)
            self.transparency_fix_applied_addr = nil
            self.heartbeat_rescan_tick = 0  -- reset safety rescan counter
            self.pipDeferFrames = 0  -- reset PSO defer countdown for new equip cycle
            self.glass_hide_applied = false  -- re-apply glass hide for new scope mesh
            self.scc_capture_state = nil    -- re-arm CaptureEveryFrame dirty-check for new scope
            self.sprof_name_addr = nil      -- per-scope profile name: look it up again for the new scope

            -- Teardown stale PIP components when switching to a scopeless weapon.
            -- Without this, the cylinder and SceneCaptureComponent2D persist from the
            -- previous scoped weapon and silently re-attach to pistols/shotguns etc.
            local new_scope = GameState:get_scope_mesh(weapon_mesh)
            if not new_scope then
                local hands_check = GameState:GetWeaponInHandsMesh()
                if hands_check then new_scope = GameState:get_scope_mesh(hands_check) end
            end
            -- Always destroy the PiP reticule dot on any weapon/scope change.
            -- If we only destroy it in the scopeless branch, switching PIP→reflex leaves
            -- the old pip_reticule_component alive. On return to PIP scope,
            -- validate_object() returns true for the stale component and the deferred
            -- guard blocks re-spawning it, so the dot never reappears.
            self:destroy_pip_reticule()
            self.glass_pic_dmis = nil -- the old scope's glass materials (picture on the glass) are no longer ours to drive
            self.glass_pic_key = nil
            self:release_glass_keepalive() -- the game's own glass back on the old scope (if it still exists)
            self.colim_hidden_addr = nil   -- ColimScope lens: hide again on whatever sight comes next
            if not new_scope then
                -- No scope on new weapon — destroy lingering components now.
                if self.scene_capture_component and UEVR_UObjectHook.exists(self.scene_capture_component) then
                    pcall(function() self.scene_capture_component:K2_DestroyComponent(self.scene_capture_component) end)
                    scc_log("destroyed: weapon changed to one without a scope")
                end
                self.scene_capture_component = nil
                if self.scope_plane_component and UEVR_UObjectHook.exists(self.scope_plane_component) then
                    pcall(function() self.scope_plane_component:K2_DestroyComponent(self.scope_plane_component) end)
                end
                self.scope_plane_component = nil
                self.scope_material = nil
                self.render_target = nil
                print("[Scope] Scopeless weapon equipped -- PIP components destroyed")
            end

            -- Attempt to attach components (spawn_scope will guard itself if no scope present)
            self:spawn_scope(engine, c_pawn)
            self:attach_components_to_weapon(weapon_mesh)
            -- H4: invalidate reticule visibility cache on weapon/scope change
            self.reticule_visible = nil
            
            -- PERF: Only run the material retry loop for non-reflex scopes.
            -- For reflex sights, scope detection is done inside scan_and_fix_materials;
            -- the retry loop calls get_all_scope_meshes on WeaponData.WeaponMesh which is
            -- the WRONG mesh (scopes live on WeaponInHandsMesh) and causes 6 redundant
            -- UE bridge traversals over 60 frames.
            if not self.is_reflex_sight then
                self.material_fix_retry_timer = 60
            else
                self.material_fix_retry_timer = 0
            end
        end
        
        -- H3 perf: pass weapon_mesh into update_scope_state to avoid redundant GetEquippedWeapon()
        self:update_scope_state(c_pawn, weapon_mesh)

        -- FIX (2026-09-08): spawn_scope() runs BEFORE scan_and_fix_materials() on a weapon
        -- change, and its scope-presence check matches any "*scope*" component - including
        -- reflex sights (goloscope, colimscope...). So it armed the PiP deferral for reflex
        -- sights too; the deferred fire then built a cylinder + SceneCapture (immediately
        -- torn down again by attach_components_to_weapon's reflex early-return) and called
        -- hide_scope_glass, blacking out the sight glass. Disarm the deferral once the scan
        -- has identified a reflex sight.
        if self.is_reflex_sight and self.pipDeferFrames and self.pipDeferFrames > 0 then
            self.pipDeferFrames = 0
        end

        -- Per-frame deferred creation ticker.
        -- spawn_scope() is only called once (on weapon-change) and only arms the countdown.
        -- This block runs every frame and does the actual countdown + GPU primitive creation.
        -- Both the cylinder (scope_plane_component) and SceneCaptureComponent2D are created
        -- here so that neither registers an FPrimitiveSceneProxy during the D3D12 settle window.
        if self.pipDeferFrames and self.pipDeferFrames > 0 and Config.pipScopesEnabled ~= false then
            local bothReady = utils.validate_object(self.render_target)
                          and utils.validate_object(self.scene_capture_component)
                          and utils.validate_object(self.scope_plane_component)
            if bothReady then
                -- All GPU resources exist (created externally or by a previous pass).
                self.pipDeferFrames = 0
            else
                -- UEVR FRenderTarget HOOK-SAFE GATE
                -- On every level load UEVR re-creates its SceneCaptureComponent2D and
                -- re-hooks the FRenderTarget vtable. Due to a UEVR bug the vtable is
                -- always double-hooked at this point, leaving a stale null
                -- FD3D12PipelineState* in the hook chain. Any new StaticMeshComponent
                -- or SceneCaptureComponent2D created as the FIRST new scene primitive
                -- after a level load crashes at 0x000000000000000c.
                --
                -- Fix: a warmup sphere StaticMeshComponent is spawned the moment the
                -- pawn becomes ready after each level load (see pawn-ready block in the
                -- tick callback below). It goes through FScene::AddPrimitive, which
                -- populates the null pointer. After 2 ticks it is destroyed and
                -- warmupSphereDone is set true. We block the countdown until then.
                if not warmupSphereDone then
                    -- Warmup still in progress — keep countdown frozen.
                elseif (self.adsGuardFrames or 0) > 0 then
                    -- ADS active or just ended: never create a SceneCapture now (crash guard).
                elseif GameState.inMenu then
                    -- World is frozen (loading/transition) — don't count down.
                else
                    self.pipDeferFrames = self.pipDeferFrames - 1
                end

                if self.pipDeferFrames <= 0 then
                    self.pipDeferFrames = 0
                    if not warmupSphereDone then
                        self.pipDeferFrames = 10  -- Re-arm; warmup should finish imminently
                    else
                        -- print("[Scope] PSO defer elapsed -- creating cylinder + SceneCaptureComponent2D now")
                        local viewport = engine.GameViewport
                        local world = viewport and viewport.World
                        if world and c_pawn then
                            local pawn_pos = c_pawn:K2_GetActorLocation()
                            local rt = self:get_render_target(world)
                            if rt then
                                if not utils.validate_object(self.scope_plane_component) then
                                    self:spawn_scope_plane(world, nil, pawn_pos, rt)
                                end
                                -- Spawn PiP reticule dot — only for PIP scopes, not reflex sights
                                if not utils.validate_object(self.pip_reticule_component) then
                                    local scopeName = self.scope_mesh and uevrUtils.getShortName(self.scope_mesh) or ""
                                    local isReflex = scopeName:find("colimscope") or scopeName:find("deadeye_scope")
                                                  or scopeName:find("goloscope")  or scopeName:find("margach_scope")
                                    if not isReflex then
                                        self:spawn_pip_reticule()
                                    end
                                end
                                -- The camera only while the scope view is actually up (2026-10-17). Created on
                                -- equip / script reset with the scope away from the eye, it was destroyed the
                                -- next frame ("30 inactive frames" - the counter had run on while no view was up)
                                -- and created again on the raise: two cameras per raise. update_scope_state's
                                -- re-arm path creates it once the view is active.
                                if not utils.validate_object(self.scene_capture_component) and self.scope_view_active then
                                    local fov = (c_pawn.Camera and c_pawn.Camera.FieldOfView) or 90.0
                                    self:spawn_scene_capture_component(world, nil, pawn_pos, fov, rt)
                                end
                                self:attach_components_to_weapon(weapon_mesh)
                                -- Apply glass hide now that SCC is fully initialised
                                self:hide_scope_glass(weapon_mesh)
                                self.glass_hide_applied = true

                            end
                        end
                    end
                end
            end
        end

        -- Glass hide: independent of the defer block so it fires on weapon-swap too.
        -- On weapon-swap, pipDeferFrames is already 0 and the SCC is still valid
        -- (was created for the previous scoped weapon). The weapon-changed block sets
        -- glass_hide_applied=false, so this check immediately re-applies the hide for
        -- the new scope mesh without waiting for another defer countdown.
        if not self.glass_hide_applied
           and not self.is_reflex_sight
           and not (self.pipDeferFrames and self.pipDeferFrames > 0)
           and utils.validate_object(self.scene_capture_component)
           and weapon_mesh
        then
            self:hide_scope_glass(weapon_mesh)
            self.glass_hide_applied = true
        end

        -- PiP reticule respawn: independent of the defer block, same pattern as
        -- glass_hide_applied above.  The deferred block only fires when GPU components
        -- are missing (anyMissing=true in spawn_scope).  On a PIP→PIP weapon swap the
        -- scope_plane_component is still valid so pipDeferFrames stays 0 and the
        -- deferred fire never executes — yet pip_reticule_component was just destroyed
        -- by destroy_pip_reticule() in the weapon-changed branch.
        -- This independent check catches that case (and PIP→no-scope→PIP) every frame.
        if not self.is_reflex_sight
           and Config.pipScopesEnabled ~= false
           and not (self.pipDeferFrames and self.pipDeferFrames > 0)
           and utils.validate_object(self.scope_mesh)
           and not utils.validate_object(self.pip_reticule_component)
        then
            local scopeName = uevrUtils.getShortName(self.scope_mesh) or ""
            local isReflex = scopeName:find("colimscope") or scopeName:find("deadeye_scope")
                          or scopeName:find("goloscope")  or scopeName:find("margach_scope")
            if not isReflex then
                self:spawn_pip_reticule()
            end
        end

        -- "ColimScope" family: its own simple case (lens hidden once per sight after the post-load warmup, plain dot
        -- always shown) - never the parallax / aperture reticule below.
        if self.force_reflex_dot and self.scope_mesh and uevrUtils.validate_object(self.scope_mesh) then
            local addr = self.scope_mesh:get_address()
            if self.colim_hidden_addr ~= addr and warmupSphereDone and not GameState.inMenu then
                local ok, done = pcall(function() return self:hide_reflex_glass(self.scope_mesh) end)
                if ok and done then self.colim_hidden_addr = addr end
            end
            pcall(function() self:update_colim_dot(weapon_mesh) end)
        elseif self.colim_dot ~= nil then
            self:destroy_colim_dot()
            self.colim_hidden_addr = nil
        end

        if self.is_reflex_sight and self.scope_mesh and Config.reflexEnabled ~= false and not self.force_reflex_dot then
            self:get_or_create_reticule_component(weapon_mesh)
            
            if self.reticule_mesh_component then
                -- H4 perf: dirty-check — only call bridge when visibility state changes
                if self.reticule_visible ~= true then
                    self.reticule_visible = true
                    self.reticule_mesh_component:SetVisibility(true)
                    self.reticule_mesh_component:SetHiddenInGame(false)
                end

                -- Parallax correction: reposition dot every frame so it indicates the
                -- correct aim point regardless of HMD angle relative to the bore axis
                self:UpdateParallaxCorrection()

                -- Status verification (Parallax Info)
                if self.scopeInternalTick % 120 == 0 then
                    local loc = self.reticule_mesh_component:K2_GetComponentLocation()
                    local parent = self.reticule_mesh_component:GetAttachParent()
                    local hmd_pos = controllers.getControllerLocation(2)
                    local dist = hmd_pos and uevrUtils.distanceBetween(loc, hmd_pos) or -1
                end
            end
        else
            -- Reticule disabled mid-session: destroy existing sphere so it doesn't persist
            if self.reticule_mesh_component and (Config.reflexEnabled == false or self.force_reflex_dot) then
                self:destroy_reticule_actor()
            end
            -- Hide if not a reflex sight
            if self.reticule_mesh_component then
                -- H4 perf: dirty-check — only call bridge when visibility state changes
                if self.reticule_visible ~= false then
                    self.reticule_visible = false
                    self.reticule_mesh_component:SetVisibility(false)
                end
            end
        end
        -- Continuous Material Fix Retry
        -- PERF: Skipped entirely for reflex sights (material_fix_retry_timer forced to 0 above).
        -- The retry loop uses get_all_scope_meshes(weapon_mesh) which scans the wrong mesh for
        -- reflex sights; scopes live on WeaponInHandsMesh, not WeaponData.WeaponMesh.
        if self.material_fix_retry_timer and self.material_fix_retry_timer > 0 then
             self.material_fix_retry_timer = self.material_fix_retry_timer - 1
             if self.material_fix_retry_timer % 10 == 0 then -- Check every 10 frames
                 if self.current_weapon then
                      local all_scope_meshes = GameState:get_all_scope_meshes(self.current_weapon)
                      if all_scope_meshes then
                          for _, mesh in ipairs(all_scope_meshes) do
                              local name = mesh:get_fname():to_string():lower()
                              if name:find("holo") or name:find("deadeye_scope") or name:find("colimator") or name:find("goloscope") then
                                   pcall(function()
                                        mesh:SetScalarParameterValueOnMaterials("Refraction", 0.0)
                                        mesh:SetScalarParameterValueOnMaterials("Specular", 0.0)
                                        mesh:SetScalarParameterValueOnMaterials("Roughness", 0.0)
                                        mesh:SetScalarParameterValueOnMaterials("Metallic", 0.0)
                                        mesh:SetScalarParameterValueOnMaterials("SightMaskScale", 0.0)
                                   end)
                              end
                          end
                      end
                 end
             end
        else
            -- Low frequency check (every 100 frames ~ 1 sec) to catch settings changes (e.g. DLSS toggle)
            -- Not for reflex sights (2026-12-06): the weapon-change block disables this loop for them (it scans
            -- WeaponData.WeaponMesh, the wrong mesh for reflex sights), but this pulse re-armed it every 100 frames.
            if not self.is_reflex_sight and self.scopeInternalTick % 100 == 0 then
                self.material_fix_retry_timer = 2 -- Pulse the fixer briefly
            end
        end
    else
        -- Weapon was removed/unequipped
        if self.current_weapon then
            self.current_weapon = nil
            self.scope_mesh = nil
            self.tracked_main_mesh_addr = nil -- Flush address tracking
            self:destroy_reticule_actor()    -- Kill the ball immediately
        end
    end
    -- No weapon in hand: still run the state update once so any lingering components get
    -- hidden. When a weapon IS in hand this already ran inside the branch above - calling it
    -- a second time per tick doubled scopeInternalTick and the SCC inactive/active frame
    -- counters (halving every threshold) and issued every SetVisibility twice per frame.
    if not weapon_mesh then
        self:update_scope_state(c_pawn, nil)
    end
end

-- world_gone = true: the level-change caller, where the old world takes its components with it.
-- Every other caller (script reset, "Enable PiP Scopes" switched off) destroys the lens disc and the capture here.
-- Until 2026-12-18 Reset only dropped the references: both are components of their own actors, so they stayed in
-- the world with nothing managing them - the disc still attached to the scope, and after the scope was taken off,
-- to the weapon itself, where it showed as a small disc by the gun (found live: a disc created three script resets
-- earlier, on the weapon root, no scope fitted).
function ScopeController:Reset(world_gone)
    self:invalidate_vis_cache()
    self.sprof_name_addr = nil
    self.sprof_name = nil
    self.scope_actor = utils.destroy_actor(self.scope_actor)
    self:destroy_reticule_actor()
    if not world_gone then
        local plane, capture = self.scope_plane_component, self.scene_capture_component
        if capture ~= nil and UEVR_UObjectHook.exists(capture) then
            pcall(function()
                capture.bCaptureEveryFrame = false
                capture.bCaptureOnMovement = false
                capture:K2_DestroyComponent(capture)
            end)
            scc_log("destroyed: reset")
        end
        if plane ~= nil and UEVR_UObjectHook.exists(plane) then
            pcall(function()
                plane:SetVisibility(false)
                plane:SetHiddenInGame(true)
                plane:K2_DestroyComponent(plane)
            end)
        end
    end
    self.scope_plane_component = nil
    self:destroy_pip_reticule()
    self.glass_pic_dmis = nil
    self.glass_pic_key = nil
    self:release_glass_keepalive()
    self.capture_roll_applied = nil
    self.on_glass = nil
    self.scene_capture_component = nil
    self.render_target = nil
    self.pipDeferFrames = 0     -- Ensure a fresh defer is computed on the next equip cycle
    self.scope_mesh = nil
    self.current_weapon = nil
    self.scope_material = nil
    self.is_reflex_sight = false
    self.force_reflex_dot = false
    self:destroy_colim_dot()
    self.colim_hidden_addr = nil
    -- Clear detection / dirty-check state so the next Update() treats everything as new
    self.tracked_main_mesh_addr = nil
    self.reticule_visible = nil
    self.force_refresh_fix = nil
    self.heartbeatTick = 0
    self.has_dumped_scope_mats = nil
    -- Clear spawn-retry state (Bug B fix)
    self.reticule_spawn_failed = nil
    self.reticule_spawn_retry_tick = nil
    -- Clear perf-gate state
    self.transparency_fix_applied_addr = nil
    self.heartbeat_rescan_tick = nil
end

function ScopeController:SetScopePlaneScale(depth)
    if self.scope_plane_component and uevrUtils.validate_object(self.scope_plane_component) then
        local y = Config.cylinderOffsetY or 0.0
        local z = Config.cylinderOffsetZ or 0.0
        self.scope_plane_component:K2_SetRelativeLocation(self.temp_vec3:set(Config.cylinderDepth, y, z), false, self.reusable_hit_result, false)
        local tubeDepth = Config.cylinderTubeDepth or 0.001
        uevrUtils.set_component_relative_scale(self.scope_plane_component, {Config.scopeDiameter, Config.scopeDiameter, tubeDepth})
    end
end

local scope_controller = ScopeController:new()

local callback_tick = 0
uevr.sdk.callbacks.on_pre_engine_tick(
	function(engine, delta)
        -- callback_tick = callback_tick + 1
        -- if callback_tick % 120 == 0 then -- reduced frequency to 2s
        --     print("[DEBUG] Scope Tick Callback Alive: " .. callback_tick)
        -- end

        local success, err = pcall(function()
            if GameState:IsLevelChanged(engine) then
                -- print("[DEBUG] Level Changed - Resetting Logic")
                -- Mark that we are waiting for the pawn to become valid on the new level.
                -- lastLevelChangeTime will be updated a second time when the pawn is first
                -- seen after the load completes (see pawn-ready guard below).
                lastLevelChangeTime = os.clock()  -- Pessimistic early stamp (transition start)
                -- Reset warmup gate so a fresh warmup sphere is spawned when pawn appears
                warmupSphereDone  = false
                if warmupSphereActor and UEVR_UObjectHook.exists(warmupSphereActor) then
                    pcall(function() uevrUtils.destroy_actor(warmupSphereActor) end)
                end
                warmupSphereActor = nil
                scope_controller.pawnReadyAfterLoad = false
                scope_controller:Reset(true) -- the old world takes the components with it
            end
            -- Pawn-ready guard: once the pawn becomes valid after a level change, stamp the
            -- REAL settle time. IsLevelChanged fires at transition START (PersistentLevel swap),
            -- but UEVR's FFakeStereoRenderingHook only becomes stable after the level fully
            -- loads and the pawn exists. Using the pawn-ready moment means the 10-second
            -- window (and the 300-frame defer) are measured from when the renderer is actually
            -- stable, not from when the loading screen appeared.
            -- pawnReadyAfterLoad is nil on first script load (before any level change).
            -- It is set to false by the IsLevelChanged handler. In both cases we want
            -- to spawn the warmup sphere as soon as the pawn is valid.
            if scope_controller.pawnReadyAfterLoad ~= true then
                local pawn = api:get_local_pawn(0)
                if pawn and UEVR_UObjectHook.exists(pawn) then
                    lastLevelChangeTime = os.clock()  -- Definitive stamp: level fully loaded
                    scope_controller.pawnReadyAfterLoad = true
                    scope_controller.pipDeferFrames = 0  -- Discard any countdown started before pawn was ready
                    print("[Scope] Pawn ready after level load -- settle window restarted")

                    -- One-shot sweep (2026-09-08): neutralise SceneCaptureComponent2Ds leaked by
                    -- earlier script loads (the pre-fix spawn threw mid-configuration and left
                    -- always-capturing orphans behind; they survive a script reset). They are
                    -- NOT destroyed - UEVR hooks per-instance vtables and tearing them down
                    -- risks the dangling-hook crash the warmup keeper exists to avoid - just
                    -- stopped from capturing. Only mod-created components are adopted, so
                    -- find_all_of sees exactly these (plus UEVR's own, skipped by RT size).
                    if not scope_controller.leakSweepDone then
                        scope_controller.leakSweepDone = true
                        pcall(function()
                            local sccs = uevrUtils.find_all_of("Class /Script/Engine.SceneCaptureComponent2D", false) or {}
                            local n = 0
                            for _, c in ipairs(sccs) do
                                pcall(function()
                                    if c == scope_controller.scene_capture_component or c == warmupSCC then return end
                                    local rt = c.TextureTarget
                                    if rt == nil then return end
                                    local sx = rt.SizeX
                                    if sx == Config.scopeTextureSize or sx == 64 then
                                        c.bCaptureEveryFrame = false
                                        c.bCaptureOnMovement = false
                                        c.TextureTarget = nil
                                        n = n + 1
                                    end
                                end)
                            end
                            if n > 0 then
                                print("[Scope] Neutralised " .. n .. " leaked SceneCaptureComponent2D(s) from earlier loads")
                                pcall(function() uevr.params.functions.log_info("[Scope] Neutralised " .. n .. " leaked SceneCaptureComponent2D(s)") end)
                            end
                        end)
                    end

                    -- Spawn warmup sphere to exercise the EmissiveMeshMaterial Translucent PSO
                    -- before the scope cylinder creates a DMI from it.
                    --
                    -- ROOT CAUSE: apply_transparency_fix() sets EmissiveMeshMaterial to
                    -- BlendMode=2 (Translucent) and calls CreateDynamicMaterialInstance on
                    -- it. This compiles the Translucent D3D12 PSO. Without a reflex sight
                    -- being equipped first, the cylinder's spawn_scope_plane() is the FIRST
                    -- Translucent DMI creation after a level load, and it crashes reading a
                    -- null FD3D12PipelineState* at offset 0xC.
                    -- FScene::AddPrimitive alone (from our previous invisible sphere) does
                    -- NOT compile PSOs -- only a VISIBLE mesh with the target material does.
                    warmupSphereDone = false
                    warmupSphereTick = 0
                    local ok, result = pcall(function()
                        local comp = uevrUtils.createStaticMeshComponent(
                            "StaticMesh /Engine/EngineMeshes/Sphere.Sphere",
                            {visible = true, collisionEnabled = false}  -- MUST be visible to compile PSO
                        )
                        if comp then
                            -- Apply EmissiveMeshMaterial in Translucent mode.
                            -- This compiles the exact D3D12 PSO that spawn_scope_plane()
                            -- needs when it calls CreateDynamicMaterialInstance later.
                            local emissiveMat = utils.find_required_object(emissive_mesh_material_name)
                            if emissiveMat then
                                emissiveMat.BlendMode = 2  -- Translucent (same as apply_transparency_fix)
                                emissiveMat.TwoSided = 0
                                comp:CreateDynamicMaterialInstance(0, emissiveMat, uevrUtils.fname_from_string("WarmupDMI"))
                            end
                            -- Scale to microscopic so it is invisible to the player
                            comp:SetWorldScale3D(uevrUtils.vector(0.0001, 0.0001, 0.0001))
                        end
                        return comp
                    end)
                    if ok and result then
                        warmupSphereActor = result:GetOwner()
                        print("[Scope] Warmup sphere spawned -- waiting 2 ticks before destroying")
                    else
                        -- Sphere mesh not ready yet (rare); skip warmup, unblock immediately
                        warmupSphereDone = true
                        print("[Scope] Warmup sphere creation failed -- skipping warmup")
                    end
                end
            end

            -- Warmup sphere lifecycle: mark done after 2 ticks so deferred ticker can start,
            -- but do NOT destroy the sphere -- keep it alive permanently as a "hook keeper".
            -- UEVR hooks StaticMeshComponent vtables per-instance. Destroying the sphere
            -- leaves a dangling pointer in UEVR's hook chain. When the game later registers
            -- the PIP scope's own SMC, UEVR traverses the broken chain → crash at 0x0C.
            -- The reflex sight reticule sphere fixed this accidentally by staying alive.
            if not warmupSphereDone then
                if warmupSphereActor and UEVR_UObjectHook.exists(warmupSphereActor) then
                    warmupSphereTick = warmupSphereTick + 1
                    if warmupSphereTick >= 2 then
                        -- Restore material state but KEEP the sphere alive
                        pcall(function()
                            local emissiveMat = utils.find_required_object(emissive_mesh_material_name)
                            if emissiveMat then emissiveMat.BlendMode = 0 end  -- Opaque (see spawn_scope_plane)
                        end)
                        warmupSphereDone = true
                        diag("[Scope-Diag] warmup sphere kept alive as hook keeper -- SMC hook chain now valid")

                        -- ── EAGER SCC WARMUP ─────────────────────────────────────────
                        local viewport = engine.GameViewport
                        local world = viewport and viewport.World
                        -- Create a tiny hook-keeper SCC + RT to initialise the UEVR SCC
                        -- hook chain. Stored in warmupSCC/warmupRT — NOT in
                        -- scope_controller.scene_capture_component/render_target — so the
                        -- deferred creation block always makes the real scope SCC fresh
                        -- (bCaptureEveryFrame=1, Config.scopeTextureSize resolution).
                        if world and not utils.validate_object(warmupSCC) then
                            diag("[Scope-Diag] warmup: creating hook-keeper SCC + RT (separate from scope SCC)")
                            pcall(function()
                                if not utils.validate_object(warmupRT) then
                                    warmupRT = uevrUtils.createRenderTarget2D({
                                        width  = 64,
                                        height = 64,
                                        format = 6,
                                    })
                                    diag("[Scope-Diag] warmup: hook-keeper RT created -> " .. tostring(warmupRT ~= nil))
                                end
                                local comp = uevrUtils.createSceneCaptureComponent({visible=false, collisionEnabled=false})
                                diag("[Scope-Diag] warmup: hook-keeper SCC created -> " .. tostring(comp ~= nil))
                                if comp and warmupRT then
                                    -- Guarded writes: bCacheVolumetricCloudsShadowMaps no longer exists in
                                    -- UE 5.5 and the raw assignment threw, aborting this pcall before
                                    -- bCaptureEveryFrame was cleared (leaked an always-capturing keeper).
                                    setp(comp, "bCaptureEveryFrame", false)  -- hook-keeper: no per-frame cost
                                    setp(comp, "bCaptureOnMovement", false)
                                    setp(comp, "TextureTarget", warmupRT)
                                    setp(comp, "bUseRayTracingIfEnabled", false)
                                    setp(comp, "bEnableVolumetricCloudsCapture", false)
                                    setp(comp, "bAlwaysPersistRenderingState", true)
                                    pcall(function() comp:SetAbsolute(false, false, false) end)
                                    pcall(function() comp.bUsePawnControlRotation = false end)
                                    comp:SetVisibility(false)
                                    warmupSCC = comp  -- hook-keeper only; NOT the active scope SCC
                                    diag("[Scope-Diag] warmup: hook-keeper SCC stored (scope_controller.scene_capture_component left nil)")
                                end
                            end)
                        end
                    end
                else
                    -- Actor gone (GC/level teardown) — unblock without a sphere
                    warmupSphereActor = nil
                    warmupSphereDone  = true
                end
            end
            -- print("[DEBUG] Calling Update (InternalTick: " .. tostring(scope_controller.scopeInternalTick) .. ")")
            scope_controller:Update(engine)
        end)
        
        if not success then
            print("[Scope] tick error: " .. tostring(err))
            -- Also surface in UEVR log.txt (Lua print() does not reach it) so silent per-frame
            -- failures inside Update() are visible without a probe script.
            pcall(function() uevr.params.functions.log_error("[Scope] tick error: " .. tostring(err)) end)
        end
    end
)

-- (Previously contained a now-removed on_post_calculate_stereo_view_offset callback
--  that attempted to gate SCC creation on stereo health. That approach was incorrect
--  because the callback fires even during UEVR's broken double-hook state. The actual
--  gate is now the UObject pool check for a pre-existing SceneCaptureComponent2D.)



uevr.sdk.callbacks.on_script_reset(function()
    scope_controller:Reset()
    scope_controller:ResetStatic()
    scope_controller:InitStatic()
    -- Keep warmupSphereActor alive -- it is a permanent hook keeper.
    -- Destroying it would leave UEVR's SMC hook chain dangling.
    -- Just nil the Lua reference so the pawn-ready block can spawn a fresh
    -- one if needed (level change will have torn down the old actor anyway).
    warmupSphereActor = nil
    warmupSphereTick  = 0
    warmupSphereDone  = true  -- Mid-session reload: assume warm
    warmupSCC = nil  -- Keep hook-keeper alive in engine; just nil the Lua reference
    warmupRT  = nil
 end)


return scope_controller
