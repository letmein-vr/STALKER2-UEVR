local utils = require("common.utils")
local uevrUtils = require("libs/uevr_utils")

local GameStateManager = {
    -- State tracking
    inMenu = false,
    isInventoryPDA = false,
    initialized = false,
    last_level = nil,
    StaticMeshC = nil,
    isReloading = false,
    isTwoHanding = false,
    isDetectorEquipped = false,
    isMontageAttached = false,
    isClimbing = false,
    isConversation = false,
    isGuitarEquipped = false,
    isWeaponModMontageActive = false,
    isInCutscene = false,
    isWildcardMontageActive = false,
    isAnimMontagePlaying = false, -- Specifically for "AnimMontage" in name
    isGrenadeThrowMontageActive = false, -- Set by Entry.lua montage callback
    isAiming = false, -- New state to track ADS
    -- Cache for conversation camera optimization
    lastPawnAddress = nil,
    cachedConversationCamera = nil,
    -- UIManagerEx cache (for OpenViews-based menu detection)
    uiManager = nil,
    uiManagerClass = nil,
    -- Tick counters for throttling
    climbingTick = 0,
    inventoryTick = 0,
    guitarTick = 0,
    montageTick = 0,
    convTick = 0,
    cutsceneTick = 0,
    aimTick = 0,
    -- API reference
    api = nil
}

-- Initialize the GameStateManager
function GameStateManager:Init()
    self.api = uevr.api
    self.inMenu = false
    self.isInventoryPDA = false
    self.last_level = nil
    self.isDetectorEquipped = false
    self.isMontageAttached = false
    self.isClimbing = false
    self.isConversation = false
    self.isGuitarEquipped = false
    self.isInCutscene = false
    self.isGrenadeThrowMontageActive = false
    self.isWildcardMontageActive = false
    self.isAiming = false
    self.lastPawnAddress = nil
    self.cachedConversationCamera = nil
    self.uiManager = nil
    self.uiManagerClass = nil
    self.climbingTick = 0
    self.inventoryTick = 0
    self.guitarTick = 0
    self.montageTick = 0
    self.convTick = 0
    self.cutsceneTick = 0
    self.aimTick = 0
    self.conversationEndTicks = 0
    self.weaponCache = {} -- Cache for weapon details (Name, Scope)
    self.initialized = true
    self.StaticMeshC = utils.find_required_object("Class /Script/Engine.StaticMeshComponent")
    -- print("GameStateManager initialized")
end

-- Get Cached Weapon Info (Name, Scope)
function GameStateManager:GetWeaponCache(weaponMesh)
    if not weaponMesh then return nil end
    local address = weaponMesh:get_address()

    -- Stalker 2 RECYCLES a single WeaponInHandsMesh component across weapon switches,
    -- swapping only its SkeletalMesh property. The component address is therefore NOT a
    -- unique per-weapon key: caching on it alone pins .name to the first weapon ever held
    -- (e.g. reporting "sk_gauss" while actually holding the UDP), which silently breaks every
    -- downstream per-weapon lookup — hand poses, grip animation, reload profiles, accessories.
    -- Verify the SkeletalMesh still matches and rebuild the entry if the component was reused.
    local currentSkeletalMeshAddress = nil
    if weaponMesh.SkeletalMesh then
        currentSkeletalMeshAddress = weaponMesh.SkeletalMesh:get_address()
    end
    if self.weaponCache[address] and self.weaponCache[address].skeletalMeshAddress ~= currentSkeletalMeshAddress then
        self.weaponCache[address] = nil
    end

    -- Ensure info table exists
    if not self.weaponCache[address] then
        self.weaponCache[address] = {}
        self.weaponCache[address].skeletalMeshAddress = currentSkeletalMeshAddress

        -- 1. Get Name (recomputed whenever the component is recycled onto a different mesh)
        if weaponMesh.SkeletalMesh then
             self.weaponCache[address].name = uevrUtils.getShortName(weaponMesh.SkeletalMesh)
        else
            local owner = weaponMesh:GetOwner()
            if owner then
                self.weaponCache[address].name = uevrUtils.getShortName(owner)
            end
        end
        -- 2. Cache Two-Handed Status
        self.weaponCache[address].isTwoHanded = true -- default
        if weaponMesh.AnimScriptInstance then
            local cl = weaponMesh.AnimScriptInstance:get_class()
            if cl then
                local className = cl:get_full_name()
                if className and string.find(className, "/Weapons/pt/", 1, true) then
                    self.weaponCache[address].isTwoHanded = false
                end
            end
        end
    end
    
    -- 3. Dynamically Update Scope (MUST check every time because attachments swap dynamically)
    local current_scope = self:get_scope_mesh(weaponMesh)
    self.weaponCache[address].scope = current_scope

    return self.weaponCache[address]
end

-- Reset the GameStateManager state
function GameStateManager:Reset()
    self:Init()
    self.climbingTick = 0
    -- print("GameStateManager reset")
end

-- Update function to be called on engine tick
function GameStateManager:Update()
    -- Resolve pawn and weapon ONCE per tick and cache them.
    -- All sub-functions read self._framePawn / self._frameWeapon instead of
    -- making their own C++ bridge calls, halving total round-trips per tick.
    self._framePawn   = self:GetLocalPawn()
    self._frameWeapon = self:GetEquippedWeapon()

    self:CheckMenuState()
    self:CheckInventoryPDAState()
    self:CheckClimbingState()
    self:CheckConversationState()
    self:CheckGuitarState()
    self:CheckAimingState() -- Check ADS state
    -- Throttled: Only re-check isInCutscene every 10 ticks (~100ms)
    self.cutsceneTick = self.cutsceneTick + 1
    if self.cutsceneTick % 10 == 0 then
        self.isInCutscene = uevrUtils.isInCutscene()
    end

    -- Failsafe: Cleanup wildcard state if no montage is playing
    -- Throttled to every 10 ticks to avoid per-frame string allocs
    self.montageTick = self.montageTick + 1
    if (self.isWildcardMontageActive or self.isAnimMontagePlaying) and self.montageTick % 10 == 0 then
        local p = self._framePawn  -- use cached pawn
        local currentMontage = (p and p.GetCurrentMontage) and p:GetCurrentMontage() or nil

        if not currentMontage then
            self.isWildcardMontageActive = false
            self.isAnimMontagePlaying = false
        else
            local mName = uevrUtils.getShortName(currentMontage)
            if mName and string.find(string.lower(mName), "animmontage") then
                self.isAnimMontagePlaying = true
            else
                self.isAnimMontagePlaying = false
            end
        end
    end
end

-- Check if the player is in a menu (pause menu, main menu, or loading screen).
-- Uses two instant signals via UIManagerEx.OpenViews and pawn presence:
--   1. OpenViews contains W_PauseMenuMainView_C  → pause menu
--   2. No active player pawn                     → main menu / loading screen
local function viewClassName(view)
    return view:get_class():get_fname():to_string()
end

-- One walk of UIManagerEx.OpenViews per tick (2026-12-06): CheckMenuState and CheckInventoryPDAState each walked
-- it (with a closure per view); both now read the flags this sets.
function GameStateManager:ScanOpenViews()
    local uiMgr = self:GetUIManager()
    local pause, inventory = false, false
    if uiMgr then
        local openViews = uiMgr.OpenViews
        if openViews then
            for _, view in ipairs(openViews) do
                local ok, cls = pcall(viewClassName, view)
                if ok and cls then
                    if cls == "W_PauseMenuMainView_C" then
                        pause = true
                    elseif cls == "W_Inventory_C"   -- Player backpack, storage box, stash
                        or cls == "W_PDABookView_C" -- PDA / Journal
                        or cls == "W_Trade_C" then  -- Trader menu
                        inventory = true
                    end
                end
            end
        end
    end
    self._uiManagerFound = uiMgr ~= nil
    self._viewPauseMenu = pause
    self._viewInventory = inventory
end

function GameStateManager:CheckMenuState()
    self:ScanOpenViews()
    local hasPauseMenu = self._viewPauseMenu == true

    -- 0. Engine pause flag (2026-09-21). Scan-free and independent of UIManagerEx: on the
    -- joeyhodge/AFW backend get_objects_by_class only sees ADOPTED objects, so GetUIManager()
    -- above returns nil for the whole session and neither OpenViews check ever fired - the
    -- gameplay gamepad remap then kept running inside menus (only LT "worked", as LB).
    -- Verified live: GameplayStatics:IsGamePaused is true while W_PauseMenuMainView_C is open.
    -- NOTE: do NOT enumerate widgets here (WidgetBlueprintLibrary.GetAllWidgetsOfClass via
    -- plugin.lua was tried the same day): polling it while a level streams in hung the game
    -- thread permanently on load.
    local enginePaused = false
    pcall(function()
        local world = uevrUtils.get_world()
        if world ~= nil and Statics ~= nil then
            enginePaused = Statics:IsGamePaused(world) == true
        end
    end)
    if enginePaused then
        self.inMenu = true
        return
    end

    -- 1. Pause menu
    if hasPauseMenu then
        self.inMenu = true
        return
    end

    -- 2. Main menu / loading screen: no active player pawn exists
    if not self._framePawn then
        self.inMenu = true
        return
    end

    self.inMenu = false
end

-- UEVR only knows objects made after it was injected, or shown to it once. The UI manager is made at game start and no
-- property or function leads to it, so it was never found: the trade screen (and any screen opened with a weapon in the
-- hands) was no menu to the scripts and hung on the head (2026-12-29). Here the game's own object list is gone through once,
-- a slice per tick (it sits near the start: number 38,004 of some 450,000), and the manager is shown to UEVR. It lives as
-- long as the game does.
local uiSearch = { at = 0, tries = 0, nextAt = 0, startedAt = nil }
local UI_SEARCH_SLICE_S = 0.0007
local UI_SEARCH_TRIES, UI_SEARCH_PAUSE_S = 5, 10
local function searchUIManager(class)
    if uiSearch.tries >= UI_SEARCH_TRIES or os.clock() < uiSearch.nextAt then return nil end
    local started = os.clock()
    uiSearch.startedAt = uiSearch.startedAt or started
    local found = nil
    local ok, err = pcall(function()
        local objects = uevr.api:get_uobject_array()
        local count = objects:get_object_count()
        local wanted = class:get_address()
        local default = class:get_class_default_object()
        default = default ~= nil and default:get_address() or 0
        while uiSearch.at < count and found == nil and os.clock() - started < UI_SEARCH_SLICE_S do
            for i = uiSearch.at, math.min(uiSearch.at + 63, count - 1) do
                local object = objects:get_object(i)
                local c = object ~= nil and object:get_class() or nil
                if c ~= nil and c:get_address() == wanted and object:get_address() ~= default then
                    found = object
                    break
                end
            end
            uiSearch.at = uiSearch.at + 64
        end
        if found == nil and uiSearch.at >= count then
            uiSearch.at, uiSearch.tries, uiSearch.nextAt = 0, uiSearch.tries + 1, os.clock() + UI_SEARCH_PAUSE_S
            uevr.params.functions.log_info("[Menu] UI manager not found among " .. count .. " objects")
        end
    end)
    if not ok then
        uiSearch.tries = UI_SEARCH_TRIES
        uevr.params.functions.log_info("[Menu] UI manager search failed: " .. tostring(err))
        return nil
    end
    if found == nil or not UEVR_UObjectHook.exists(found) then return nil end
    uevr.params.functions.log_info(string.format("[Menu] UI manager found within %.1f s", os.clock() - uiSearch.startedAt))
    return found
end

-- Get or find the live UIManagerEx instance (cached per session)
function GameStateManager:GetUIManager()
    -- Return cached instance if still valid
    if self.uiManager and utils.validate_object(self.uiManager) then
        return self.uiManager
    end
    self.uiManager = nil
    -- Find class once
    if not self.uiManagerClass then
        self.uiManagerClass = uevr.api:find_uobject("Class /Script/Stalker2.UIManagerEx")
    end
    if not self.uiManagerClass then return nil end
    -- Iterate instances, skip CDO
    local instances = UEVR_UObjectHook.get_objects_by_class(self.uiManagerClass, false)
    for _, inst in ipairs(instances) do
        if not string.find(inst:get_full_name(), "Default__") then
            self.uiManager = inst
            return inst
        end
    end
    self.uiManager = searchUIManager(self.uiManagerClass)
    return self.uiManager
end

-- Check if player is in inventory, PDA, storage/stash, or trader menu
-- Primary: UIManagerEx.OpenViews (covers W_Inventory_C, W_PDABookView_C, W_Trade_C)
-- Fallback: HandItemData triple-flag (original method, if UIManagerEx unavailable)
-- Optimized: Runs every 2 ticks (approx 20ms) to ensure instantaneous detection
function GameStateManager:CheckInventoryPDAState()
    self.inventoryTick = self.inventoryTick + 1
    if self.inventoryTick % 2 ~= 0 then
        return -- Skip check, maintain previous state
    end

    -- Primary: UIManagerEx.OpenViews
    -- Covers: player backpack, storage box/stash (W_Inventory_C),
    --         PDA/Journal (W_PDABookView_C), Trader (W_Trade_C)
    -- (walked once this tick by ScanOpenViews from CheckMenuState, which Update() runs first)
    if self._uiManagerFound then
        self.isInventoryPDA = self._viewInventory == true
        return
    end

    -- Fallback: HandItemData triple-flag (used when UIManagerEx is unavailable)
    -- Guard: any equipped weapon trips all three flags simultaneously → false positive
    local weaponMesh = self._frameWeapon  -- use cached weapon (resolved once in Update)
    if weaponMesh then
        self.isInventoryPDA = false
        return
    end

    local pawn = self._framePawn  -- use cached pawn
    if pawn and pawn.Mesh and pawn.Mesh.AnimScriptInstance and
       pawn.Mesh.AnimScriptInstance.HandItemData then
        local check1 = pawn.Mesh.AnimScriptInstance.HandItemData.bHasItemInHands
        local check2 = pawn.Mesh.AnimScriptInstance.HandItemData.bIsUsesLeftHand
        local check3 = pawn.Mesh.AnimScriptInstance.HandItemData.bIsUsesRightHand
        if check1 and check2 and check3 then
            self.isInventoryPDA = true
        else
            self.isInventoryPDA = false
        end
    end
end
 
-- Check if player is aiming (ADS)
-- Throttled to every 3 ticks: ADS transitions are input-driven (slow), sub-frame precision not needed
function GameStateManager:CheckAimingState()
    self.aimTick = self.aimTick + 1
    if self.aimTick % 3 ~= 0 then return end
    local pawn = self._framePawn  -- use cached pawn
    if pawn and pawn.Mesh and pawn.Mesh.AnimScriptInstance and 
       pawn.Mesh.AnimScriptInstance.WeaponData and 
       pawn.Mesh.AnimScriptInstance.WeaponData.AimingData then
        self.isAiming = pawn.Mesh.AnimScriptInstance.WeaponData.AimingData.bAiming or false
    else
        self.isAiming = false
    end
end

-- Check if player is climbing a ladder
-- Optimized: Runs every 10 ticks (approx 100ms)
function GameStateManager:CheckClimbingState()
    self.climbingTick = self.climbingTick + 1
    if self.climbingTick % 10 ~= 0 then
        return -- Skip check, maintain previous state
    end

    self.isClimbing = false
    local pawn = self._framePawn  -- use cached pawn
    if pawn and pawn.Mesh and pawn.Mesh.AnimScriptInstance then
        local animInstance = pawn.Mesh.AnimScriptInstance
        
        -- Attempt to access ClimbingData via reflection
        local climbingData = animInstance["ClimbingData"]
        if climbingData then
            -- bAnimClimbStarted is a boolean property in this struct
            if climbingData["bAnimClimbStarted"] == true then
                self.isClimbing = true
            end
        end
    end
end

-- Check if guitar is equipped
-- Throttled to every 30 ticks (~300ms): guitar equip/unequip is slow, sub-frame precision not needed
function GameStateManager:CheckGuitarState()
    self.guitarTick = self.guitarTick + 1
    if self.guitarTick % 30 ~= 0 then return end
    -- 1. Check standard weapon path (uses cached weapon)
    local weaponMesh = self._frameWeapon
    if weaponMesh then
        local wInfo = self:GetWeaponCache(weaponMesh)
        if wInfo and wInfo.name and string.find(string.lower(wInfo.name), "guitar") then
            -- if not self.isGuitarEquipped then print("[GameState] Guitar detected via WeaponData") end
            self.isGuitarEquipped = true
            return
        end
    end

    -- 2. Check "In Hands" mesh (Detectors, Guitars, etc) — pass cached pawn to avoid re-fetch
    local handMesh = self:GetWeaponInHandsMesh(self._framePawn)
    if handMesh then
        local wInfo = self:GetWeaponCache(handMesh)
        if wInfo and wInfo.name and string.find(string.lower(wInfo.name), "guitar") then
            -- if not self.isGuitarEquipped then print("[GameState] Guitar detected via HandItemData") end
            self.isGuitarEquipped = true
            return
        end
    end
    
    -- 3. Check for "Guitar" component path (fallback)
    local pawn = self._framePawn  -- use cached pawn
    if pawn then
        -- Collect all potential meshes
        local components = {}
        if pawn.Mesh then table.insert(components, pawn.Mesh) end
        
        -- Add all child components of Mesh and Root
        local pMesh = pawn.Mesh
        if pMesh and pMesh.AttachChildren then
            for _, child in ipairs(pMesh.AttachChildren) do table.insert(components, child) end
        end
        local pRoot = pawn.RootComponent
        if pRoot and pRoot.AttachChildren then
            for _, child in ipairs(pRoot.AttachChildren) do table.insert(components, child) end
        end
        
        -- Scan names AND asset paths
        for _, comp in ipairs(components) do
            local name = comp:get_fname():to_string()
            local lowerName = string.lower(name)
            
            -- Check 1: Component name contains "guitar" or "WeaponInHandsMesh"
            local isPotentiallyGuitar = string.find(lowerName, "guitar") or string.find(lowerName, "weaponinhandsmesh")
            
            if isPotentiallyGuitar then
                -- Check 2: Verify underlying asset path for "guitar"
                local assetPath = ""
                if comp.SkeletalMesh then
                    assetPath = string.lower(comp.SkeletalMesh:get_full_name())
                elseif comp.StaticMesh then
                    assetPath = string.lower(comp.StaticMesh:get_full_name())
                end

                if string.find(assetPath, "guitar") then
                    -- if not self.isGuitarEquipped then print("[GameState] Guitar detected via Asset Path: " .. assetPath .. " (Comp: " .. name .. ")") end
                    self.isGuitarEquipped = true
                    return
                end
            end
        end

        -- 3. Check Attached Actors
        -- (This is a bit more expensive/complex in LuaVR/UEVR sometimes)
        -- But let's try searching children for Actor wrappers if they exist
    end

    if self.isGuitarEquipped then print("[GameState] Guitar lost") end
    self.isGuitarEquipped = false
end

-- Check if player is in a conversation (zoomed FOV)
-- Optimized with caching to avoid per-frame component scanning
-- Throttled to every 5 ticks (~50ms): fast enough to feel instant, reduces FOV bridge calls
function GameStateManager:CheckConversationState()
    -- Config guard FIRST: ensures isConversation is always reset when feature is disabled,
    -- even on skipped ticks (prevents aim method getting stuck in wrong state)
    if not Config.enableConversationFix then
        self.isConversation = false
        return
    end
    self.convTick = self.convTick + 1
    if self.convTick % 5 ~= 0 then return end

    -- Use frame-cached weapon/pawn resolved once at the top of Update() to avoid
    -- redundant C++ bridge calls (GetEquippedWeapon calls GetLocalPawn internally).
    local throwableMesh = self._frameWeapon
    if throwableMesh then
        local tInfo = self:GetWeaponCache(throwableMesh)
        if tInfo and tInfo.name then
            local n = string.lower(tInfo.name)
            if n:find("bolt") or n:find("knife") or n:find("sk_f1") or n:find("sk_rgd") or n:find("grenade") then
                self.isConversation = false
                self.conversationEndTicks = 31
                return
            end
        end
    end

    local pawn = self._framePawn
    if not pawn then
        self.isConversation = false
        self.cachedConversationCamera = nil
        self.lastPawnAddress = nil
        return
    end


    -- Check if pawn identity changed (respawn, load, etc.)
    local pawnAddress = pawn:get_address()
    if pawnAddress ~= self.lastPawnAddress then
        self.cachedConversationCamera = nil
        self.lastPawnAddress = pawnAddress
        self.conversationEndTicks = 0
        -- print("[UEVR] Pawn changed, invalidated conversation camera cache")
    end

    -- 1. Try PlayerCameraManager (Recommended for UE5)
    local playerController = pawn.Controller
    if playerController ~= nil then
        local cameraManager = playerController.PlayerCameraManager
        if cameraManager ~= nil then
             local fov = cameraManager.FOVAngle
             if fov and type(fov) == "number" and fov > 0 then
                 local threshold = Config.conversationFOVThreshold or 71.0
                 -- IGNORE FOV drop if player is aiming (ADS)
                 if self.isAiming then 
                     self.isConversation = false
                     self.conversationEndTicks = 31 -- reset end ticks
                     return
                 end
                 -- IGNORE FOV drop during grenade throw (arming zooms camera below threshold)
                 if self.isGrenadeThrowMontageActive then
                     self.isConversation = false
                     self.conversationEndTicks = 31
                     return
                 end

                 if fov < threshold then
                     self.isConversation = true
                     self.conversationEndTicks = 0
                 else
                     -- Hysteresis: wait ~0.5s before assuming conversation ended
                     self.conversationEndTicks = (self.conversationEndTicks or 0) + 1
                     if self.conversationEndTicks > 30 then
                         self.isConversation = false
                     end
                 end
                 return -- Using PCM is usually sufficient and more reliable
             end
        end
    end

    -- 2. Fallback: Try Cached Camera
    if self.cachedConversationCamera then
        local fov = self.cachedConversationCamera["FieldOfView"]
        if fov and type(fov) == "number" then
            local threshold = Config.conversationFOVThreshold or 71.0
            if fov < threshold then
                self.isConversation = true
                self.conversationEndTicks = 0
            else
                self.conversationEndTicks = (self.conversationEndTicks or 0) + 1
                if self.conversationEndTicks > 30 then
                    self.isConversation = false
                end
            end
            return -- Success, skip scan
        else
            -- Cache invalid (component destroyed?), force rescan
            self.cachedConversationCamera = nil
        end
    end
    
    -- 3. Scan for Camera (if cache empty or invalid)
    if pawn.Mesh then
        -- Helper to check a component and populate cache if found
        local function checkComp(comp)
            if not comp then return false end
            local name = comp:get_fname():to_string()
            
            if string.find(name, "Camera") then
                 local fov = comp["FieldOfView"]
                 if fov and type(fov) == "number" then
                     -- Found a valid camera, cache it!
                     self.cachedConversationCamera = comp
                     
                     local threshold = Config.conversationFOVThreshold or 71.0
                     -- print("Found Camera: " .. name .. " | FOV: " .. tostring(fov) .. " | Thresh: " .. tostring(threshold))
                     if fov < threshold then
                         return true
                     end
                 end
            end
            return false
        end

        local foundCamera = false

        -- Scan RootComponent Children
        if pawn.RootComponent and pawn.RootComponent.AttachChildren then
            for _, child in ipairs(pawn.RootComponent.AttachChildren) do
                if checkComp(child) then
                    self.isConversation = true
                    foundCamera = true
                    return
                end
            end
        end
        
        -- Scan Mesh Attach Children
        if not foundCamera and pawn.Mesh and pawn.Mesh.AttachChildren then
             for _, child in ipairs(pawn.Mesh.AttachChildren) do
                if checkComp(child) then
                    self.isConversation = true
                    foundCamera = true
                    return
                end
            end
        end
        
        -- Direct Reflection fallback
        if not foundCamera then
             local camComp = pawn["Camera"]
             if checkComp(camComp) then
                 self.isConversation = true
                 return
             end
        end
    end
    
    self.isConversation = false
end


-- True while the weapon in the hands has a scope / sight fitted.
-- Until 2026-12-18 this read byte 0xA8 of pawn.PlayerOpticScopeComponent as a "scope active" flag. That byte is not a
-- flag: 0xA8 is a weak reference to the player pawn itself (object index + serial; PlayerInteractionComponent has
-- the same 8 bytes at the same place, and they equal the pawn's own index - read live). So the answer was "the low
-- byte of the pawn's object index is not zero": true in 255 of 256 loads whatever was in the hands, and false for
-- one WHOLE load in 256 - then no PiP scope came up on any weapon until the next save load (reported 2026-12-17).
-- Never read raw offsets of game objects for state; this uses the same scope lookup as the rest of the profile.
function GameStateManager:is_scope_active(pawn)
    if not pawn then return false end
    local weapon = self:GetEquippedWeapon()
    if weapon and self:get_scope_mesh(weapon) then return true end
    local hands = self:GetWeaponInHandsMesh()
    return hands ~= nil and self:get_scope_mesh(hands) ~= nil
end

-- Per-frame memo for get_scope_mesh (2026-12-06). The same weapon tree was walked 3-4 times per tick (Entry
-- GetWeaponCache, Base/basic.lua is_using_two_handed_w, Base/scope.lua, the conversation / guitar checks), each
-- walk = AttachChildren reads + an FName string per child + DoesSocketExist calls. The answer is remembered for the
-- current frame only: _frameSerial is bumped by this module's own pre-engine-tick callback, registered when Entry.lua
-- first requires this file - before Base/basic.lua and Base/scope.lua register theirs - so every consumer of one
-- frame shares one walk and no answer outlives its frame (unlike the rejected 150 ms TTL memo).
GameStateManager._frameSerial = 0
GameStateManager._scopeMemo = { frame = -1 }
uevr.sdk.callbacks.on_pre_engine_tick(function()
    GameStateManager._frameSerial = GameStateManager._frameSerial + 1
end)

function GameStateManager:get_scope_mesh(parent_mesh)
    if not parent_mesh then return nil end
    local memo = GameStateManager._scopeMemo
    if memo.frame ~= GameStateManager._frameSerial then
        memo = { frame = GameStateManager._frameSerial }
        GameStateManager._scopeMemo = memo
    end
    local okAddr, key = pcall(parent_mesh.get_address, parent_mesh)
    if okAddr and key ~= nil then
        local cached = memo[key]
        if cached ~= nil then
            if cached == false then return nil end
            return cached
        end
        local result = self:find_scope_mesh_uncached(parent_mesh)
        memo[key] = result or false
        return result
    end
    return self:find_scope_mesh_uncached(parent_mesh)
end

function GameStateManager:find_scope_mesh_uncached(parent_mesh)
    if not parent_mesh then return nil end

    local child_components = parent_mesh.AttachChildren
    if not child_components then return nil end
    
    local sm_class = self.StaticMeshC
    if not sm_class then
        local utils = require("common.utils")
        sm_class = utils.find_required_object("Class /Script/Engine.StaticMeshComponent")
    end

    -- Single-pass: prefer component with OpticCutoutSocket, fall back to first scope found
    -- Bug D fix: search grandchildren too so nested scopes (on rails) are found.
    local fallback = nil
    for _, component in ipairs(child_components) do
        -- a sight still in the player's hand (stalker2/fit_parts.lua): the hidden one on the gun does not count yet
        if self.pendingPartAddr ~= nil and component and component:get_address() == self.pendingPartAddr then goto nextComponent end
        -- Case-insensitive (2026-09-08): DLC attachments use mixed-case component names
        -- ("WeaponAttachmentSM_Wpn_Gp3a_Scope_01...") and were never detected before.
        if sm_class and component:is_a(sm_class) and string.find(component:get_fname():to_string():lower(), "scope", 1, true) then
            if component:DoesSocketExist("OpticCutoutSocket") then
                return component  -- best match, return immediately
            elseif not fallback then
                fallback = component  -- keep first scope as fallback
            end
        end
        -- Search one level deeper (grandchildren) — handles scopes on rails/silencers
        if component and component.AttachChildren then
            for _, grandchild in ipairs(component.AttachChildren) do
                if sm_class and grandchild:is_a(sm_class) and string.find(grandchild:get_fname():to_string():lower(), "scope", 1, true) then
                    if grandchild:DoesSocketExist("OpticCutoutSocket") then
                        return grandchild
                    elseif not fallback then
                        fallback = grandchild
                    end
                end
            end
        end
        ::nextComponent::
    end
    return fallback
end

function GameStateManager:get_all_scope_meshes(parent_mesh)
    local scope_meshes = {}
    if not parent_mesh then return scope_meshes end

    local child_components = parent_mesh.AttachChildren
    if not child_components then return scope_meshes end
    
    local sm_class = self.StaticMeshC
    if not sm_class then
        local utils = require("common.utils")
        sm_class = utils.find_required_object("Class /Script/Engine.StaticMeshComponent")
    end

    for _, component in ipairs(child_components) do
        if sm_class and component:is_a(sm_class) and string.find(component:get_fname():to_string():lower(), "scope", 1, true) then
            table.insert(scope_meshes, component)
        end
        -- One level of grandchildren too (2026-09-08), mirroring get_scope_mesh so the glass-hide
        -- and material-parameter passes see the same nested (rail-mounted) scopes the PiP attach does.
        if component and component.AttachChildren then
            for _, grandchild in ipairs(component.AttachChildren) do
                if sm_class and grandchild:is_a(sm_class) and string.find(grandchild:get_fname():to_string():lower(), "scope", 1, true) then
                    table.insert(scope_meshes, grandchild)
                end
            end
        end
    end

    return scope_meshes
end

function GameStateManager:get_weapon_attachment_mesh(pawn)
    if not pawn then return nil end

    -- Inline helper: check one component against attachment name/socket criteria
    local function checkComp(component)
        local compName = component:get_fname():to_string()
        -- Check 1: Name-based (transient silencer/sight meshes carry WeaponAttachment in name)
        if string.find(compName, "WeaponAttachment") and
           (string.find(compName, "silen") or string.find(compName, "sight") or string.find(compName, "scope")) then
            -- print("[Debug] Found Attachment Mesh by Name: " .. compName)
            return component
        end
        -- Check 2: Socket-based fallback
        if component:is_a(self.StaticMeshC) and component.AttachSocketName then
            local socketName = component.AttachSocketName:to_string()
            if socketName == "jnt_l_weapon" then
                -- print("[Debug] Found Attachment Mesh by Socket: " .. compName)
                return component
            end
        end
        return nil
    end

    -- Scan RootComponent children directly (no intermediate table)
    if pawn.RootComponent and pawn.RootComponent.AttachChildren then
        for _, comp in ipairs(pawn.RootComponent.AttachChildren) do
            local result = checkComp(comp)
            if result then return result end
        end
    end

    -- Scan Mesh children directly
    if pawn.Mesh and pawn.Mesh.AttachChildren then
        for _, comp in ipairs(pawn.Mesh.AttachChildren) do
            local result = checkComp(comp)
            if result then return result end
        end
    end

    return nil
end

-- Get current world time
function GameStateManager:GetWorldTime()
    local engine = self.api:get_engine()
    if engine and engine.GameViewport and engine.GameViewport.World and
       engine.GameViewport.World.GameState then
        return engine.GameViewport.World.GameState.ReplicatedWorldTimeSeconds
    end
    return 0
end

-- Get local player pawn
function GameStateManager:GetLocalPawn()
    return self.api:get_local_pawn(0)
end

-- Edge detector: true exactly once per PersistentLevel change, PER CONSUMER.
-- This singleton is polled from two pre-engine-tick callbacks (Base/scope.lua, registered
-- first, and Entry.lua). With a single shared last_level the first caller consumed the edge
-- and the second NEVER saw a level change: Entry.lua's whole level-change handler (key
-- release, gesture reset, motion-controller actor rebuild, aim-method hold) was dead code,
-- so after an in-game save load the gesture layer kept its old-world actors (2026-10-12).
-- Callers that own a level-change handler pass their own `consumer` key.
function GameStateManager:IsLevelChanged(engine, consumer)
    local viewport = engine.GameViewport
    if viewport then
        local world = viewport.World
        if world then
            local level = world.PersistentLevel
            if consumer ~= nil then
                self._lastLevelByConsumer = self._lastLevelByConsumer or {}
                if level ~= nil and self._lastLevelByConsumer[consumer] ~= level then
                    self._lastLevelByConsumer[consumer] = level
                    return true
                end
                return false
            end
            if self.last_level ~= level then
                self.last_level = level
                return true
            end
        end
    end
    return false
end

-- Send a key press (down or up)
function GameStateManager:SendKeyPress(key_value, key_up)
    local key_up_string = "down"
    if key_up == true then
        key_up_string = "up"
    end

    -- Track which keys we currently hold DOWN so they can be force-released later
    -- (see ReleaseAllKeys). A key we send 'down' and never send 'up' for stays
    -- actuated inside UE's EnhancedInput forever, and every time a new
    -- InputMappingContext is pushed (e.g. opening the weapon wheel, which adds
    -- IMC_ItemSelector) UE rebuilds action instances and re-evaluates that still-held
    -- key as a BRAND NEW press - firing whatever the new context maps it to, once per
    -- context switch. That is how a single stuck key shows up as "the flashlight
    -- toggles every time I open the weapon wheel".
    self._heldKeys = self._heldKeys or {}

    -- Specialized handling for Reload: Pulse the key once to the game, but keep state for hand attachment
    if key_value == 'R' then
        if not key_up then
            -- Trigger once (Pulse)
            self.api:dispatch_custom_event(key_value, "down")
            self.api:dispatch_custom_event(key_value, "up")
            self.isReloading = true
        else
            -- Release internal state only
            self.isReloading = false
        end
        return -- Handled
    end

    if key_up then
        self._heldKeys[key_value] = nil
    else
        self._heldKeys[key_value] = true
    end

    self.api:dispatch_custom_event(key_value, key_up_string)
end

-- Force-release every key this module currently believes is held DOWN.
-- MUST be called from any path that discards gesture state without letting the
-- gestures observe their own deactivation - specifically currentPreset:Reset(),
-- which zeroes wasActive so JustDeactivated() can never fire again and the
-- matching SendKeyUp is silently lost.
function GameStateManager:ReleaseAllKeys()
    if not self._heldKeys then return {} end
    local released = {}
    for k in pairs(self._heldKeys) do released[#released + 1] = k end
    self._heldKeys = {}
    for _, k in ipairs(released) do
        pcall(function() self.api:dispatch_custom_event(k, "up") end)
    end
    if #released > 0 then
        print("[GameState] ReleaseAllKeys: force-released stuck key(s): " .. table.concat(released, ", "))
    end
    return released
end

-- Send key down
function GameStateManager:SendKeyDown(key_value)
    self:SendKeyPress(key_value, false)
end

-- Send key up
function GameStateManager:SendKeyUp(key_value)
    self:SendKeyPress(key_value, true)
end

-- Pulse R to the game WITHOUT setting isReloading.
-- Used by the physical X-button → R mapping so the game gets its reload key
-- but the VR hand attachment logic is NOT triggered. Hand attachment only fires
-- when a genuine mag-gesture reload sets isReloading via SendKeyDown('R').
function GameStateManager:SendReloadKey()
    self.api:dispatch_custom_event('R', 'down')
    self.api:dispatch_custom_event('R', 'up')
    -- isReloading intentionally NOT set here.
end

-- Get current equipped weapon
function GameStateManager:GetEquippedWeapon()
    local pawn = self:GetLocalPawn()
    if not pawn then return nil end
    local sk_mesh = pawn.Mesh
    if not sk_mesh then return nil end
    local anim_instance = sk_mesh.AnimScriptInstance
    if not anim_instance then return nil end
    -- Guard WeaponData: can be nil during cutscenes, death, or level transitions
    local weapon_data = anim_instance.WeaponData
    if not weapon_data then return nil end
    local weapon_mesh = weapon_data.WeaponMesh
    return weapon_mesh
end

-- Get current weapon in hands mesh (for items like guitar/detector)
-- Optional cachedPawn: pass self._framePawn to avoid a redundant GetLocalPawn() bridge call
function GameStateManager:GetWeaponInHandsMesh(cachedPawn)
    local pawn = cachedPawn or self:GetLocalPawn()
    if not pawn then return nil end
    local sk_mesh = pawn.Mesh
    if not sk_mesh then return nil end
    local anim_instance = sk_mesh.AnimScriptInstance
    if not anim_instance then return nil end
    
    -- ItemMesh in HandItemData struct
    if anim_instance.HandItemData and anim_instance.HandItemData.WeaponMesh then
        return anim_instance.HandItemData.WeaponMesh
    end
    return nil

end

-- Get game engine
function GameStateManager:GetEngine()
    return self.api:get_engine()
end

-- Create a new instance
function GameStateManager:new()
    local instance = {}
    setmetatable(instance, self)
    self.__index = self
    instance:Init()
    return instance
end

return GameStateManager
