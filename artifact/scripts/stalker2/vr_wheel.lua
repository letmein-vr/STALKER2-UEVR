-- stalker2/vr_wheel.lua - VR selection wheel: hidden vanilla wheel + its data + our own wheel at the hand + actions.
--
-- The VR wheel rides on the game's own wheel (W_ItemSelectorView_C):
--   * the view is created on the first wheel open of a session and then persists (collapsed when closed);
--   * it refreshes its slots ONLY when it opens;
--   * SetRenderOpacity(0) keeps it invisible while open, the game never resets it, and its slow-mo still runs.
-- So: hold the wheel button as today (VR trigger -> pad LB), keep the vanilla view at opacity 0, and read
-- its slots (plus the HUD quick panel and a few pawn getters) a moment after each open.
-- While the wheel button is held, all pad input except LB is taken away from the game (so the vanilla
-- wheel's own stick / trigger selection never moves) and the selection stick drives our ring
-- (stalker2/vr_wheel_ui.lua, drawn like the flat wheel since 2026-12-17; "inner" = its wedges, "outer" = its
-- plates; fire mode / ammo type sit in the centre, on the A / B buttons). On release the hovered slot is equipped with its game key after the vanilla
-- wheel has closed. The data log goes to data/vr_wheel_log.txt. Probe notes: memory
-- stalker2-vr-selection-wheel; plan: %APPDATA%\UnrealVRMod\Stalker2 VR Wheel - Implementation Plan.md.

local uevrUtils = require("libs/uevr_utils")
local ui = require("stalker2.vr_wheel_ui")
local gestureKeys = require("stalker2.gesturekeys")
local haptics = require("stalker2.haptics")
local gameState = require("stalker2.gamestate")
local assets = require("stalker2.assets")
local grenadeType = require("stalker2.grenade_type")

local M = {}

local XINPUT_LB = 0x0100
local STICK_HOVER = 0.5        -- selection stick deflection (0..1) that hovers an entry; the hover then sticks

-- EMainHandEquipmentType -> game key (IMC_Exploration) and ring label
local SLOT_KEYS = { [1] = "2", [2] = "3", [3] = "4", [4] = "1", [5] = "5", [6] = "6" }
local SLOT_NAMES = { [1] = "Sidearm", [2] = "Primary", [3] = "Secondary", [4] = "Knife", [5] = "Grenade", [6] = "Bolt" }
-- per-icon size keys (Config.vrWheel.iconSize) by EMainHandEquipmentType
local SLOT_SIZE_KEYS = { [1] = "sidearm", [2] = "primary", [3] = "secondary", [4] = "knife", [5] = "grenade", [6] = "bolt" }
-- EFireType (GetEnumeratorName, 2026-12-08)
local FIRE_NAMES = { [1] = "Single", [2] = "Burst", [3] = "Auto", [4] = "Double" }

local LOOKUP_RETRY_S = 0.0     -- view search every tick while LB is held and the view is not known yet:
                               -- the game creates it on the first open, so every tick of delay = flat wheel on screen
local READ_DELAY_S = 0.10      -- the game fills the slots when the view opens; read a moment later
-- no widget enumeration right after a level change. gamestate.lua's hang came from enumerating EVERY tick
-- while a level streamed in; here it only runs while the wheel button is held in gameplay and stops once
-- found, so a short settle is enough. Entry.lua also reports a level change on the first tick after a
-- script reset, so a long value = flat wheel visible for that long (10 s was, 2026-12-09).
local LEVEL_SETTLE_S = 2.0
local LOG_LINES = 400

-- ---------------------------------------------------------------------------------------
-- Config / log
-- ---------------------------------------------------------------------------------------
local function cfg()
    local c = Config.vrWheel
    if type(c) ~= "table" then
        c = {}
        Config.vrWheel = c
    end
    return c
end

local function isEnabled() return cfg().enabled ~= false end
local function logEnabled() return cfg().debugLog == true end -- off unless switched on (dev panel)

local logLines = {}
local function log(text)
    if not logEnabled() then return end
    table.insert(logLines, string.format("%.3f %s", os.clock(), tostring(text)))
    while #logLines > LOG_LINES do table.remove(logLines, 1) end
    pcall(function() fs.write("vr_wheel_log.txt", table.concat(logLines, "\n") .. "\n") end)
end

-- how long an open takes, always in UEVR's log.txt (one line each)
local function timing(text)
    pcall(function() uevr.params.functions.log_info("[VR wheel] " .. text) end)
end

-- ---------------------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------------------
local view = nil              -- W_ItemSelectorView_C (persistent after the first open)
local quickPanel = nil        -- HUD QuickPanel (W_QuickPanelHUD_C, not the inventory one)
local viewClass, quickPanelClass = nil, nil
local iconParameter = nil
local lbDown = false          -- pad LB as the game receives it (after the profile's remap)
local nextLookupAt = 0
local levelChangedAt = -1000.0 -- settle only after a level change, not after a script load in gameplay
local isOpen = false
local readAt = nil            -- os.clock() at which to read the freshly opened view
local opacityApplied = nil    -- last opacity we set (nil = never touched)
local lastData = nil          -- the last read, for later phases
-- W_BackgroundBlurView_C: a separate top-level view the game shows behind the wheel (the "vignette square"
-- on the VR UI quad; confirmed live 2026-12-09 - NOT W_GameHUD_C.BackgroundBlur, which stays collapsed).
-- Render opacity 0 removes it. Held at 0 only while the wheel button is down / the wheel is open, then
-- restored, because other menus probably use the same blur view.
local blur = nil
local blurHidden = false
local nextBlurLookupAt = 0
-- selection
local stickX, stickY = 0, 0   -- selection stick, -1..1 (Y up)
local ringSlots = nil         -- { inner = {entries}, outer = {entries} } shown this open (index = ring position)
local hoveredRing, hoveredIndex = nil, nil -- "inner" / "outer", index in that ring
local choice = nil            -- slot entry chosen on LB release, equipped once the vanilla wheel has closed

local function alive(obj)
    if obj == nil then return false end
    local ok, exists = pcall(function() return UEVR_UObjectHook.exists(obj) end)
    return ok and exists == true
end

-- ---------------------------------------------------------------------------------------
-- Readers (each one pcall-guarded by the caller)
-- ---------------------------------------------------------------------------------------
local function textureName(texture)
    if texture == nil then return nil end
    return texture:get_fname():to_string()
end

-- icon texture of a W_Image_C (ImageObj brush = MID of the game's UI icon material, texture param "Icon")
local function readImageTexture(image)
    if image == nil then return nil end
    local imageObj = image.ImageObj
    local material = imageObj and imageObj.Brush and imageObj.Brush.ResourceObject or nil
    if material == nil or material.K2_GetTextureParameterValue == nil then return nil end
    if iconParameter == nil then iconParameter = uevrUtils.fname_from_string("Icon") end
    return material:K2_GetTextureParameterValue(iconParameter)
end

local function readImageIcon(image)
    return textureName(readImageTexture(image))
end

local function isVisible(widget)
    if widget == nil then return false end
    local ok, v = pcall(function() return widget:IsVisible() end)
    return ok and v == true
end

-- text of a W_Text_C (CommonTextObj) or a plain TextBlock; nil when unreadable.
-- Native UEVR Lua cannot marshal FText (libs/widget.lua SetText note), so this goes through the
-- uevr_utils.dll bridge (libs/core/plugin.lua).
local plugin = nil
local function readText(widget)
    if widget == nil then return nil end
    if plugin == nil then plugin = require("libs/core/plugin") end
    local textBlock = widget
    pcall(function() if widget.CommonTextObj ~= nil then textBlock = widget.CommonTextObj end end)
    local result = plugin.executeFunctionWithOutputs(textBlock, "GetText", { "ReturnValue" }) -- {ReturnValue = "15"}
    if type(result) ~= "table" then return nil end
    local v = result.ReturnValue
    if type(v) == "string" then return v end
    if type(v) == "number" then return tostring(v) end
    return nil
end

local function enumValue(v)
    if type(v) == "number" then return v end
    if type(v) == "userdata" or type(v) == "table" then
        local ok, n = pcall(function() return v.value end)
        if ok and n ~= nil then return n end
    end
    return v
end

local SIDE_SLOTS = {
    { key = "detector",   field = "SideSlotDetector" },
    { key = "flashlight", field = "SideSlotFlashlight" },
    { key = "nvg",        field = "SideSlotNightVisionGoggles" },
    { key = "binoculars", field = "SideSlotBinoculars" },
    { key = "unarmed",    field = "SideSlotUnarmed" },
    { key = "launcher",   field = "SideSlotLauncher" },
}

-- the weapon part of the view (the flat wheel's centre): calibre, fire mode, their pictures. Also read again after
-- a fire mode / ammo change while the wheel stays open.
local function readWeaponPart(data)
    data.ammoTexture, data.ammoMaterial, data.fireTexture, data.fireMaterial = nil, nil, nil, nil
    pcall(function() data.ammoIcon = readImageIcon(view.AmmoIcon) end)
    pcall(function()
        data.ammoTexture = readImageTexture(view.AmmoIcon)
        data.ammoMaterial = view.AmmoIcon.ImageObj.Brush.ResourceObject
    end)
    pcall(function()
        data.fireTexture = readImageTexture(view.FireTypeIcon)
        data.fireMaterial = view.FireTypeIcon.ImageObj.Brush.ResourceObject
    end)
    if data.fireTexture == nil and data.fireMaterial == nil then
        -- FireTypeIcon may be a plain Image: its brush holds the texture (or a material) directly
        pcall(function()
            local res = view.FireTypeIcon.Brush.ResourceObject
            if res ~= nil and res:is_a(uevrUtils.get_class("Class /Script/Engine.Texture2D")) then
                data.fireTexture = res
            else
                data.fireMaterial = res
            end
        end)
    end
    pcall(function() data.ammoText = readText(view.TextAmmoType) end)
    pcall(function() data.fireText = readText(view.TextShutType) end)
end

local function readView()
    local data = { slots = {}, side = {} }
    for i = 0, 5 do
        local entry = { index = i }
        pcall(function()
            local slot = view["W_ItemSelectorSlot" .. i]
            if slot == nil then entry.missing = true return end
            entry.type = enumValue(slot.DisplaySlotType)
            entry.texture = readImageTexture(slot.WeaponIcon) -- held by the vanilla wheel's MID while it is open
            -- the game draws the icon through this MID (MI_ItemIcon); the raw texture alone is a black silhouette
            pcall(function() entry.material = slot.WeaponIcon.ImageObj.Brush.ResourceObject end)
            entry.icon = textureName(entry.texture)
            entry.angle = slot.SlotAngle -- logged, to match the vanilla ring order later
            entry.iconVisible = isVisible(slot.WeaponIcon)
            entry.blocked = slot.bSlotBlocked
            entry.ammo = readText(slot.AmmoText)
            entry.ammoMax = readText(slot.AmmoTextMax)
            entry.ubAmmo = readText(slot.UnderbarrelAmmoText)
            entry.grenades = readText(slot.GrenadeText)
        end)
        data.slots[#data.slots + 1] = entry
    end
    for _, s in ipairs(SIDE_SLOTS) do
        local entry = { key = s.key }
        pcall(function()
            local w = view[s.field]
            if w == nil then entry.missing = true return end
            entry.available = w.bIsAvailable
            entry.texture = readImageTexture(w.WeaponIcon)
            entry.icon = textureName(entry.texture)
            pcall(function() entry.material = w.WeaponIcon.ImageObj.Brush.ResourceObject end)
        end)
        data.side[#data.side + 1] = entry
    end
    readWeaponPart(data)
    pcall(function() data.guitar = isVisible(view.HintUseGuitar) end)
    -- the guitar hint's own picture (a plain Texture2D, T_guitar_Skin_1, MCP 2026-12-09)
    pcall(function() data.guitarTexture = view.HintUseGuitar.Image_263.Brush.ResourceObject end)
    pcall(function()
        local h = view.HoveredSlot
        data.hovered = h ~= nil and h:get_fname():to_string() or "none"
        local s = view.SelectedSlot
        data.selected = s ~= nil and s:get_fname():to_string() or "none"
    end)
    pcall(function() data.opacity = view:GetRenderOpacity() end)
    return data
end

local function findQuickPanel()
    if alive(quickPanel) then return quickPanel end
    quickPanel = nil
    if WidgetBlueprintLibrary == nil then return nil end
    if quickPanelClass == nil then quickPanelClass = uevrUtils.get_class("Class /Script/Stalker2.QuickPanel") end
    local world = uevrUtils.get_world()
    if quickPanelClass == nil or world == nil then return nil end
    local found = {}
    WidgetBlueprintLibrary:GetAllWidgetsOfClass(world, found, quickPanelClass, false)
    for _, panel in ipairs(found) do
        local inventory = false
        pcall(function() inventory = panel.bInventoryQuickPanel == true end)
        if not inventory then
            quickPanel = panel
            return panel
        end
    end
    return nil
end

local function readQuickSlots()
    local list = {}
    local panel = findQuickPanel()
    if panel == nil then return list end
    for i = 1, 4 do
        local entry = { index = i }
        pcall(function()
            local slot = panel["QuickSlot" .. i]
            if slot == nil then entry.missing = true return end
            entry.slotIndex = slot.SlotIndex
            entry.texture = readImageTexture(slot.Icon)
            entry.icon = textureName(entry.texture)
            pcall(function() entry.material = slot.Icon.ImageObj.Brush.ResourceObject end)
            entry.iconVisible = isVisible(slot.Icon)
            entry.count = readText(slot.ItemCountText)
        end)
        list[#list + 1] = entry
    end
    return list
end

-- The weapon getters are called ONLY with a firearm in the hands (EMainHandEquipmentType 1-3: sidearm / primary /
-- secondary). With the grenade in hand GetCurrentWeaponNextFireType faults INSIDE THE GAME (read at -1,
-- exe+0x4da58c - log.txt "FirstChance ... Stalker2-Win64-Shipping.exe+0x4da58c"); UEVR catches it and the pcall
-- below only sees a nil. 2026-12-10: every pause-menu-load wheel jam caught with full logs came after a wheel open
-- with the grenade in hand (= this fault), the clean sessions had none; after this fix: no fault, 3 clean loads with
-- grenade / knife in hand (memory stalker2-vr-selection-wheel).
-- A fault inside a game function aborts it half way, so never call a getter for an item it is not made for.
local FIREARM_EQUIP = { [1] = true, [2] = true, [3] = true }
local function readPawn()
    local p = {}
    local pawn = uevr.api:get_local_pawn(0)
    if pawn == nil then return p end
    pcall(function() p.equip = enumValue(pawn:GetMainHandEquipType()) end)
    pcall(function() p.flashlight = pawn:IsEnabledFlashlight() end)
    if not FIREARM_EQUIP[p.equip] then return p end
    pcall(function() p.ammo = pawn:GetAmmoCountInWeapon() end)
    pcall(function() p.nextFire = enumValue(pawn:GetCurrentWeaponNextFireType()) end)
    pcall(function() p.attach = enumValue(pawn:GetWeaponAttachMeshType()) end)
    return p
end

local function fmt(v)
    if v == nil then return "-" end
    if type(v) == "string" then return v ~= "" and v or "''" end
    return tostring(v)
end

local function logData(d)
    log(string.format("OPEN  opacity=%s hovered=%s selected=%s guitar=%s ammoIcon=%s ammoText=%s fireText=%s",
        fmt(d.view.opacity), fmt(d.view.hovered), fmt(d.view.selected), fmt(d.view.guitar),
        fmt(d.view.ammoIcon), fmt(d.view.ammoText), fmt(d.view.fireText)))
    for _, s in ipairs(d.view.slots) do
        log(string.format("  slot%d type=%s angle=%s icon=%s vis=%s blocked=%s ammo=%s/%s ub=%s gren=%s%s",
            s.index, fmt(s.type), fmt(s.angle), fmt(s.icon), fmt(s.iconVisible), fmt(s.blocked),
            fmt(s.ammo), fmt(s.ammoMax), fmt(s.ubAmmo), fmt(s.grenades), s.missing and " MISSING" or ""))
    end
    for _, s in ipairs(d.view.side) do
        log(string.format("  side %-10s available=%s icon=%s%s", s.key, fmt(s.available), fmt(s.icon),
            s.missing and " MISSING" or ""))
    end
    for _, q in ipairs(d.quick) do
        log(string.format("  quick%d slotIndex=%s icon=%s vis=%s count=%s%s", q.index, fmt(q.slotIndex),
            fmt(q.icon), fmt(q.iconVisible), fmt(q.count), q.missing and " MISSING" or ""))
    end
    log(string.format("  pawn equip=%s ammo=%s nextFire=%s flashlight=%s attach=%s",
        fmt(d.pawn.equip), fmt(d.pawn.ammo), fmt(d.pawn.nextFire), fmt(d.pawn.flashlight), fmt(d.pawn.attach)))
end

-- ---------------------------------------------------------------------------------------
-- Vanilla view: find, hide
-- ---------------------------------------------------------------------------------------
local function setOpacity(value)
    if view == nil then return end
    local ok = pcall(function() view:SetRenderOpacity(value) end)
    if ok then opacityApplied = value end
end

local function findView()
    if WidgetBlueprintLibrary == nil then return nil end
    if viewClass == nil then viewClass = uevrUtils.get_class("Class /Script/Stalker2.ItemSelectorView") end
    local world = uevrUtils.get_world()
    if viewClass == nil or world == nil then return nil end
    local found = {}
    WidgetBlueprintLibrary:GetAllWidgetsOfClass(world, found, viewClass, false)
    for _, w in ipairs(found) do
        local name = ""
        pcall(function() name = w:get_full_name() end)
        -- the live one sits under the game engine; the WidgetTree template copy never opens
        if string.find(name, "/Engine/Transient", 1, true) ~= nil then return w end
    end
    return found[1]
end

local BLUR_VIEW_CLASS = "WidgetBlueprintGeneratedClass /Game/GameLite/FPS_Game/UIRemaster/View/W_BackgroundBlurView.W_BackgroundBlurView_C"
local blurViewClass = nil

local function findBlur()
    if alive(blur) then return blur end
    blur = nil
    if os.clock() < nextBlurLookupAt then return nil end
    -- not in memory yet, and known without a search: ask again soon
    if blurViewClass == nil and assets.isLoaded(BLUR_VIEW_CLASS) == false then
        nextBlurLookupAt = os.clock() + 0.1
        return nil
    end
    -- a class / widget miss is retried at most every 2 s (a /Game class lookup miss costs ~400 ms)
    nextBlurLookupAt = os.clock() + 2.0
    if WidgetBlueprintLibrary == nil then return nil end
    if blurViewClass == nil then blurViewClass = uevrUtils.get_class(BLUR_VIEW_CLASS) end
    local world = uevrUtils.get_world()
    if blurViewClass == nil or world == nil then return nil end
    local found = {}
    WidgetBlueprintLibrary:GetAllWidgetsOfClass(world, found, blurViewClass, false)
    for _, w in ipairs(found) do
        local name = ""
        pcall(function() name = w:get_full_name() end)
        if string.find(name, "/Engine/Transient", 1, true) ~= nil then blur = w break end
    end
    if blur ~= nil then log("blur view found: " .. fmt(blur:get_full_name())) end
    return blur
end

local function setBlurHidden(hidden)
    if hidden == blurHidden then return end
    local b = findBlur()
    if b == nil then return end
    if pcall(function() b:SetRenderOpacity(hidden and 0.0 or 1.0) end) then blurHidden = hidden end
end

-- ---------------------------------------------------------------------------------------
-- Public
-- ---------------------------------------------------------------------------------------

local function rightHanded() return Config.dominantHand ~= 0 end

-- ---------------------------------------------------------------------------------------
-- Hand panel: the ring as an OpenXR quad layer at the hand (UEVR backend "UI_Panels")
-- ---------------------------------------------------------------------------------------
-- The ring is a viewport widget at the screen centre (vr_wheel_ui.lua). A world-space widget goes black
-- under Stalker's auto-exposure, and the plain UEVR UI layer is head-locked (cropped, faded). So the
-- backend copies the ring's rectangle out of the finished UI image (exact colours, after the tonemapper)
-- into its own OpenXR quad layer, erases it from the flat UI, and places that quad at the wheel hand.
-- UI_Panels value (Borderlands4HudPanels.hpp, any game, inactive unless refreshed within 0.5 s):
--   "1;x,y,w,h,anchor,attach,fwd,right,up,pitch,yaw,roll,width_cm,face_head,latch"
--   anchor 3 = x,y,w,h are fractions of the UI texture; attach 0/1 = left/right controller (aim pose);
--   latch > 0 = the controller pose is taken once per latch value, so the ring stays put in the play
--   space while the hand moves to select (a new value per open).
-- Needs the UEVR backend with UI_Panels (2026-12-09+); an older backend ignores the value (no ring).
local controllers = require("libs/controllers")
-- The picture's rectangle must fit the backend's 2048 x 1024 px panel atlas (a bigger one is silently dropped), in
-- pixels of the UI texture - whatever the game's resolution is (a fixed 60 % of the height was too tall at 4K).
local ATLAS_MAX_W, ATLAS_MAX_H = 2040, 1016
local MAX_UI_PART = 0.98
local anchor = nil              -- { pos, right, up, rect } for movement selection and the panel string
local latchId = 0

-- the hand the ring opens at: the one holding the wheel button (right-hand dominant: left trigger -> left hand),
-- or the other one with Config.vrWheel.hand = "other". 0 = left, 1 = right.
-- 0 = left hand, 1 = right. Config.vrWheel.hand: "left" / "right" (main config panel, 2026-12-10); the older
-- dev-panel values "button" (the wheel-button hand: left when right-handed) / "other" still work.
local function wheelHand()
    local h = cfg().hand
    if h == "left" then return 0 end
    if h == "right" then return 1 end
    local buttonHand = rightHanded() and 0 or 1
    if h == "other" then return 1 - buttonHand end
    return buttonHand
end

local function setPanels(value)
    pcall(function() uevr.params.vr.set_mod_value("UI_Panels", value) end)
end

-- the picture's rectangle as fractions of the viewport (= the UI texture), and the slate units per design unit
-- (vr_wheel_ui.lua) that make the picture fill it
local function wheelLayout()
    local rect, unit = nil, nil
    pcall(function()
        local world = uevrUtils.get_world()
        local viewport = WidgetLayoutLibrary:GetViewportSize(world)
        local scale = WidgetLayoutLibrary:GetViewportScale(world)
        if viewport == nil or scale == nil or scale <= 0 or viewport.X <= 0 or viewport.Y <= 0 then return end
        -- the UI texture normally has the viewport's size; go by the larger one so the atlas limit always holds
        local w, h = viewport.X, viewport.Y
        pcall(function()
            w = math.max(w, uevr.params.vr.get_ui_width())
            h = math.max(h, uevr.params.vr.get_ui_height())
        end)
        local px = math.min(ATLAS_MAX_W / ui.WIDTH, ATLAS_MAX_H / ui.HEIGHT,
            w * MAX_UI_PART / ui.WIDTH, h * MAX_UI_PART / ui.HEIGHT) -- UI pixels per design unit
        local rw, rh = px * ui.WIDTH / w, px * ui.HEIGHT / h
        rect = { x = 0.5 - rw * 0.5, y = 0.5 - rh * 0.5, w = rw, h = rh }
        unit = px * (viewport.Y / h) / scale
    end)
    return rect, unit
end

-- Every other top-level widget is hidden while the wheel is open (2026-12-10, reported: "ring at my controller but
-- also in the centre of the HUD", rare). The backend only cuts the ring's rect out of the flat UI when no other UI
-- pixel crosses the rect's 2 px edge; otherwise it keeps the hand panel's last image AND leaves the rect on the
-- flat UI. Logged at every open: the only other visible top-level widget is W_WaterElement_C, the game's
-- water-on-screen overlay - transparent until rain / a splash puts drops on screen, which then cross the edge.
-- Same treatment as the HUD (render opacity 0, restored on close); also catches anything that appears mid-open.
local KEEP_TOP_LEVEL = { W_Image_C = true, W_ItemSelectorView_C = true, W_BackgroundBlurView_C = true } -- ours / handled
local userWidgetClass = nil
local hiddenTopLevel = {}   -- [address] = {w = widget, op = its opacity before}
local function hideOtherTopLevel(tag)
    if WidgetBlueprintLibrary == nil then return end
    pcall(function()
        userWidgetClass = userWidgetClass or uevrUtils.get_class("Class /Script/UMG.UserWidget")
        local world = uevrUtils.get_world()
        if userWidgetClass == nil or world == nil then return end
        local found = {}
        WidgetBlueprintLibrary:GetAllWidgetsOfClass(world, found, userWidgetClass, true)
        for _, w in ipairs(found) do
            local addr = nil
            pcall(function() addr = w:get_address() end)
            if addr ~= nil and hiddenTopLevel[addr] == nil then
                local vis, op, name = nil, nil, "?"
                pcall(function() vis = w:GetVisibility() end)
                pcall(function() op = w:GetRenderOpacity() end)
                pcall(function() name = w:get_class():get_fname():to_string() end)
                -- 1 Collapsed, 2 Hidden: never drawn
                if not KEEP_TOP_LEVEL[name] and vis ~= 1 and vis ~= 2 and op ~= nil and op > 0.001 then
                    if pcall(function() w:SetRenderOpacity(0.0) end) then
                        hiddenTopLevel[addr] = {w = w, op = op}
                        log("hid " .. name .. " (" .. tag .. ")")
                    end
                end
            end
        end
    end)
end

local function restoreOtherTopLevel()
    for _, e in pairs(hiddenTopLevel) do
        if alive(e.w) then pcall(function() e.w:SetRenderOpacity(e.op) end) end
    end
    hiddenTopLevel = {}
end

local setHudHidden -- defined below (hides the game HUD while the wheel is open)
local function openAnchor()
    anchor = nil
    local hand = controllers.getControllerLocation(wheelHand())
    local hmdRot = controllers.getControllerRotation(2)
    local rect = wheelLayout()
    if hand == nil or hmdRot == nil or rect == nil then
        log("no hand panel: hand / HMD / viewport unknown")
        return
    end
    latchId = latchId % 1000000 + 1
    anchor = {
        pos = uevrUtils.vector(hand.X, hand.Y, hand.Z),
        right = kismet_math_library:GetRightVector(hmdRot),
        up = kismet_math_library:GetUpVector(hmdRot),
        rect = rect,
    }
    log(string.format("hand panel: %s hand, rect %.3f,%.3f %.3fx%.3f, latch %d",
        wheelHand() == 0 and "left" or "right", rect.x, rect.y, rect.w, rect.h, latchId))
    pcall(setHudHidden, true)
    hideOtherTopLevel("at open")
end

-- refreshed every tick while open (the backend drops the value after 0.5 s without an update)
local nextTopLevelLog = 0
local function placeRing()
    if anchor == nil then return end
    if os.clock() >= nextTopLevelLog then
        nextTopLevelLog = os.clock() + 0.5
        hideOtherTopLevel("while open")
    end
    local c = cfg()
    -- per-icon sizes from the dev-panel sliders (live)
    local scales = type(c.iconSize) == "table" and c.iconSize or {}
    ui.setScales(function(key)
        local v = tonumber(key and scales[key]) or 1.0
        return math.max(0.5, math.min(1.6, v))
    end)
    local r = anchor.rect
    -- the dev-panel preview follows the hand live (latch 0); the real wheel stays where it opened
    -- panelWidthCm is the picture's HEIGHT (the old ring was a square, so a saved size keeps the wheel as tall as
    -- before); the wheel's centre, not the picture's middle, goes to the configured place
    local heightCm = math.min(tonumber(c.panelWidthCm) or 35.1, 100 / (ui.WIDTH / ui.HEIGHT))
    setPanels(string.format("1;%.5f,%.5f,%.5f,%.5f,3,%d,%.1f,%.1f,%.1f,0,0,0,%.1f,1,%d",
        r.x, r.y, r.w, r.h, wheelHand(),
        tonumber(c.panelForwardCm) or 3.4, tonumber(c.panelRightCm) or 0,
        (tonumber(c.panelUpCm) or -5.4) - heightCm * ui.CENTRE_ABOVE_MIDDLE,
        heightCm * ui.WIDTH / ui.HEIGHT, anchor.live and 0 or latchId))
end

-- The backend only moves a panel rectangle whose 2 px edge is free of other UI (else something else crosses it,
-- it stays on the flat UI and the panel shows nothing). The ring's big centre rectangle crosses the game HUD
-- (quickslots / health bar, first quad-layer test 2026-12-09), so the HUD (W_GameHUD_C = the quick panel's
-- outer widget) is at opacity 0 while the wheel is open - the flat wheel covered it anyway - and restored on close.
local hudWidget = nil
local hudHidden = false

setHudHidden = function(hidden)
    if hidden == hudHidden then return end
    if hidden then
        hudWidget = nil
        pcall(function()
            local panel = findQuickPanel()
            if panel ~= nil then hudWidget = panel:get_outer():get_outer() end
        end)
        if hudWidget == nil or not alive(hudWidget) then
            log("game HUD not found: not hidden")
            return
        end
        if pcall(function() hudWidget:SetRenderOpacity(0.0) end) then hudHidden = true end
    else
        if hudWidget ~= nil and alive(hudWidget) then pcall(function() hudWidget:SetRenderOpacity(1.0) end) end
        hudHidden = false
        hudWidget = nil
    end
end

local function closeAnchor()
    if anchor ~= nil then setPanels("0") end
    anchor = nil
    setHudHidden(false)
    restoreOtherTopLevel()
end

-- (2026-12-10) Log-only diagnostic hook_ptr hooks on ViewBase.UIClose / PreCloseUpdateView were removed here. They
-- were blamed for the pause-menu-load wheel jam, wrongly (it recurred without them; it is the old game-side jam,
-- memory stalker2-save-reload-menu-freeze, cause still open). Still: avoid hooking the game's UI framework functions.

-- How long LB is kept down for the game after the button is released on an in-wheel entry (the vanilla wheel
-- must still be open when its action runs); then it is let go and the vanilla wheel closes.
local IN_WHEEL_HOLD_S = 0.6
local holdLbUntil = 0          -- os.clock() until which LB is forced down
local MIN_LB_HOLD_S = 0.5      -- shortest LB the game may see: below ~0.3-0.42 s it toggles its wheel open (see below)
local lbPressAt = -1000
local userLbWasDown = false
local pendingInWheel = nil     -- entry whose in-wheel action runs on the next update

-- The game's active input device (GSCInputDeviceSubsystem, native fields; found 2026-12-10).
-- The profile's keys reach the game as real OS keyboard input (luakey.dll SendInput): every wheel equip (keys
-- 1-6), gesture, holster or reload key flips the game into keyboard mode. The next pad press then has to switch
-- it back first, which takes the game ~0.2 s (a 0.1 s switch timer + frames) and eats that press; LB held across
-- that switch makes the game's wheel open late, then close / reopen every ~0.1-0.25 s for the whole hold (and can
-- leave it stuck open on release). So when LB goes down while the game is in keyboard mode, the device is set to
-- gamepad at once, exactly as the game's own switch leaves it: same end state, no lag. Measured: forced
-- -> opens in 0.09 s, steady; not forced -> late open + flicker, every time.
-- Layout (Stalker 2 1.x): +0xA1 last-input device, +0xA2 current device, +0xA3 previous device
-- (1 = keyboard/mouse, 2 = gamepad), +0xA4 "has switched" flag, +0xB8 switch pending, +0xBC switch timer.
-- Guarded by the reflected layout (InputDeviceSwitchingThreshold at +0x3C, bSwitchToOtherDeviceOnConnect at
-- +0x40): a game patch that moves the class turns this off rather than writing to the wrong bytes.
local DEV_KEYBOARD, DEV_GAMEPAD = 1, 2
local inputDevSub = nil        -- resolved on the game thread (update), used from the xinput callback
local inputDevLayoutOk = nil   -- nil = not checked yet
local inputDevNextTry = 0

local function resolveInputDeviceSubsystem()
    if inputDevLayoutOk == false then return end
    if inputDevSub ~= nil and UEVR_UObjectHook.exists(inputDevSub) then return end
    inputDevSub = nil
    local now = os.clock()
    if now < inputDevNextTry then return end
    inputDevNextTry = now + 2
    pcall(function()
        local cls = uevr.api:find_uobject("Class /Script/Stalker2.GSCInputDeviceSubsystem")
        local lib = uevr.api:find_uobject("Class /Script/Engine.SubsystemBlueprintLibrary")
        local pc = uevr.api:get_player_controller(0)
        if cls == nil or lib == nil or pc == nil then return end
        if inputDevLayoutOk == nil then
            local p1 = cls:find_property("InputDeviceSwitchingThreshold")
            local p2 = cls:find_property("bSwitchToOtherDeviceOnConnect")
            inputDevLayoutOk = p1 ~= nil and p2 ~= nil and p1:get_offset() == 0x3C and p2:get_offset() == 0x40
            log("input device subsystem layout " .. (inputDevLayoutOk and "OK" or "CHANGED - device fix off"))
            if not inputDevLayoutOk then return end
        end
        local sub = lib:get_class_default_object():GetLocalPlayerSubSystemFromPlayerController(pc, cls)
        if sub ~= nil and UEVR_UObjectHook.exists(sub) then inputDevSub = sub end
    end)
end

-- called from the xinput callback on the LB press, before the game processes that press
local function ensureGamepadDevice()
    local sub = inputDevSub
    if sub == nil then return end
    pcall(function()
        local cur = sub:read_byte(0xA2)
        if cur ~= DEV_KEYBOARD then return end
        sub:write_byte(0xA1, DEV_GAMEPAD)
        sub:write_byte(0xA3, cur)
        sub:write_byte(0xA2, DEV_GAMEPAD)
        sub:write_byte(0xA4, 1)
        sub:write_dword(0xB8, 0)     -- no switch pending
        sub:write_dword(0xBC, 0)     -- switch timer
    end)
end

-- A / B while the wheel is open = fire mode / ammo type (the centre of the wheel). Taken from the pad at the very top
-- of Entry.lua's on_xinput_get_state, before the X / B swap and before anything else of the profile sees them (with
-- the swap on, B would otherwise reach the manual reload as X). A button pressed in the wheel stays hidden from the
-- game until it is let go, also when the wheel closes first (else A = jump).
-- The ammo / grenade-type button is the one that reaches the game as pad X after Entry.lua's X <-> B swap - the flat
-- wheel's own ChangeAmmoType button (IMC_ItemSelector: Gamepad_FaceButton_Left). Raw (before the swap) that is
-- 0x2000 with "Swap X and B" on and 0x4000 with it off; the physical button is X / B. Shown on the wheel by
-- M.ammoButton() (2026-12-20: the hint used to show B while X did it, swap on).
local CENTRE_BUTTONS = { { bit = 0x1000, what = "fire" }, { bit = 0x2000, what = "ammo", swapped = true } }
local function ammoBit() return Config.swapXandB and 0x2000 or 0x4000 end
function M.ammoButton() return Config.swapXandB and "X" or "B" end
local CENTRE_REPEAT_S = 0.25
local centrePress = nil        -- "fire" / "ammo" waiting for the next update
local nextCentrePressAt = 0
function M.takeButtons(state)
    if state == nil then return end
    local pad = state.Gamepad
    local wheelUp = isOpen and lbDown and ringSlots ~= nil and isEnabled()
    for _, b in ipairs(CENTRE_BUTTONS) do
        if b.swapped then
            local bit = ammoBit()
            if bit ~= b.bit then b.bit, b.wasDown, b.hidden = bit, false, false end -- option changed
        end
        local down = (pad.wButtons & b.bit) ~= 0
        if down and not b.wasDown and wheelUp then
            b.hidden = true
            centrePress = b.what
        elseif not down then
            b.hidden = false
        end
        b.wasDown = down
        if b.hidden or wheelUp then pad.wButtons = pad.wButtons & ~b.bit end
    end
end

local function hoveredEntry()
    if ringSlots == nil or hoveredRing == nil then return nil end
    local list = ringSlots[hoveredRing]
    return list and list[hoveredIndex] or nil
end

-- on_xinput_get_state, LAST (after the profile's pad remap): what the game is about to receive.
-- While the wheel button is held, every input except LB is taken away from the game: the vanilla wheel's
-- stick / trigger selection must never move (its release would equip whatever it hovers) and no other action
-- may fire under the wheel. Releasing the button on an in-wheel entry (binoculars, NVG, launcher, unarmed,
-- guitar) keeps LB down for the game a little longer: the game closes its wheel in the same frame it sees LB
-- go up, so this is decided here, at the release, not in the next tick.
function M.on_xinput_get_state(state)
    if state == nil then return end
    local pad = state.Gamepad
    lbDown = (pad.wButtons & XINPUT_LB) ~= 0
    if userLbWasDown and not lbDown and isEnabled() and isOpen then
        local e = hoveredEntry()
        if e ~= nil and e.enabled and e.action.mode == "inwheel" then
            pendingInWheel = e
            holdLbUntil = os.clock() + IN_WHEEL_HOLD_S
        end
    end
    -- The game's wheel button is a TOGGLE on a tap: a press shorter than ~0.3-0.42 s opens the wheel and leaves it
    -- open (measured 2026-12-10 with injected presses: 0.11 / 0.3 s stay open until the next tap, 0.42 / 0.5 s
    -- close on release). In VR that wheel is invisible (opacity 0) and our ring never showed (released first), so
    -- a quick pull left the game in an invisible wheel with slow-mo - "stuck". LB therefore reaches the game for
    -- at least MIN_LB_HOLD_S: an early release is held on until then, so the game always sees a hold and closes on
    -- release. Not in conversations / cutscenes (LB = dialogue there).
    if lbDown and not userLbWasDown then
        lbPressAt = os.clock()
        ensureGamepadDevice() -- the game's own wheel needs this too, so also when the VR wheel is off
        -- hide the vanilla wheel before the game opens it on this press (it is at opacity 1 while shut)
        if isEnabled() and view ~= nil and opacityApplied ~= 0.0 then setOpacity(0.0) end
    elseif userLbWasDown and not lbDown and isEnabled() then
        local gs = gameState
        if not (gs.isConversation or gs.isInCutscene or gs.isAnimMontagePlaying) then
            holdLbUntil = math.max(holdLbUntil, lbPressAt + MIN_LB_HOLD_S)
        end
    end
    userLbWasDown = lbDown
    local forcing = os.clock() < holdLbUntil
    if not isEnabled() or not (lbDown or forcing) then return end
    -- LB is not always the wheel: in conversations the left grip is mapped to LB for the dialogue
    -- (gamepad.lua UpdateConversation), and cutscenes take raw input. Take the pad over there only when the
    -- game's wheel really is open.
    if not isOpen and not forcing then
        local gs = gameState
        if gs.isConversation or gs.isInCutscene or gs.isAnimMontagePlaying then return end
    end
    pad.wButtons = XINPUT_LB
    pad.sThumbLX, pad.sThumbLY, pad.sThumbRX, pad.sThumbRY = 0, 0, 0, 0
    pad.bLeftTrigger, pad.bRightTrigger = 0, 0
end

-- The weapon's name for the ring label. Neither the game wheel nor the HUD carries item names (MCP 2026-12-09:
-- only ammo / fire-mode texts), so the id in the game's own icon name (T_inv_w_ak74_body -> ak74,
-- T_inv_SM_gre_rgd5 -> rgd5; the same ids as the weapon rigs, SK_<id>) is looked up in:
--   1. Config.vrWheelNames (settings.json, { id = "Name" }): the player's own corrections / additions win;
--   2. WEAPON_NAMES below: the in-game names known for sure, written from knowledge of the game (not read from
--      it - no localization source without MCP, 2026-12-09). Unsure ids are left out on purpose;
--   3. the id itself in capitals.
-- Anything else (bolt, knife) keeps the slot name.
local WEAPON_NAMES = {
    -- pistols
    pm = "PTM", udp = "UDP Compact", apb = "APSB", kora = "Kora-919", rhino = "Rhino",
    -- SMGs
    viper = "Viper-5", vip = "Viper-5", bucket = "Buket", zubr = "Zubr-19",
    -- assault rifles
    ak74 = "AKM-74S", aku = "AKM-74U", m16 = "AR416", gvintar = "Gvintar", gvi = "Gvintar", dnipro = "Dnipro",
    lavina = "Lavina", lav = "Lavina", gp37 = "GP37", integral = "Integral-A", integ = "Integral-A",
    fora = "Fora-221", kharod = "Kharod",
    -- shotguns
    d12 = "Saiga D-12", spsa = "SPSA-14", m860 = "M860 Cracker", toz34 = "TOZ-34", obrez = "Obrez", ram2 = "Ram-2",
    -- marksman / sniper
    m701 = "M701 Super", svdm = "SVDM-2", svu = "SVU-MK3", mark = "Mark I EMR", threeline = "Three-Line Rifle",
    gauss = "Gauss Rifle",
    -- heavy
    pkp = "PKP", rpg7 = "RPG-7U",
    -- names confirmed in game (2026-12-09)
    skp = "SKP", gp3a = "GP3A", arev = "ARev", m10 = "M10 Gordon", m1000 = "M10 Gordon", svm = "SVDM-2",
    grim = "Grim S-15", fora230 = "Fora-230", krivenko = "The Gambit", sledgehammer = "Sledgehammer SPSA-14",
    sotnyk = "Sotnyk",
    -- grenades
    rgd5 = "RGD-5", f1 = "F1",
}

local function itemName(icon, fallback)
    if type(icon) ~= "string" then return fallback end
    local id = string.match(icon, "^T_inv_w_(.-)_body$") or string.match(icon, "^T_inv_SM_gre_(.+)$")
    if id == nil or id == "" then return fallback end
    local key = string.lower(id)
    local own = type(Config.vrWheelNames) == "table" and Config.vrWheelNames[key] or nil
    if type(own) == "string" and own ~= "" then return own end
    if WEAPON_NAMES[key] then return WEAPON_NAMES[key] end
    -- unknown id: each word capitalised (viper_monolith -> Viper Monolith, deadeye -> Deadeye; 2026-12-10)
    local words = {}
    for w in string.gmatch(key, "[^_%s]+") do
        words[#words + 1] = string.upper(string.sub(w, 1, 1)) .. string.sub(w, 2)
    end
    return #words > 0 and table.concat(words, " ") or fallback
end

-- Wedges ("inner") = the six vanilla wheel slots at the flat wheel's own angles (SlotAngle, degrees clockwise).
-- Plates ("outer", by sizeKey) = quickslots 1-4, flashlight, NVG, detector, binoculars, grenade launcher, unarmed,
-- guitar. Fire mode / ammo type are in the centre (centreInfo). action.mode: "after" = key once the vanilla wheel has
-- closed, "hold" = key held, "inwheel" = the vanilla wheel's own function (or key) while it is still open.
local SLOT_ANGLES = { [0] = 60, [1] = 0, [2] = 300, [3] = 240, [4] = 180, [5] = 120 } -- as seen live, if unreadable
local function buildRing(d)
    local inner, outer = {}, {}
    local equip = d.pawn and d.pawn.equip or nil
    for _, s in ipairs(d.view.slots) do
        if not s.missing then
            local enabled = s.iconVisible == true and s.blocked ~= true and SLOT_KEYS[s.type] ~= nil
            local name = itemName(s.icon, SLOT_NAMES[s.type] or "?")
            -- only the slot's own count: the game leaves stale ammo texts in the knife / bolt slots
            local text = ""
            if FIREARM_EQUIP[s.type] and s.ammo ~= nil and s.ammo ~= "" then
                text = s.ammo .. (s.ammoMax and s.ammoMax ~= "" and (" / " .. s.ammoMax) or "")
            elseif s.type == 5 then
                text = s.grenades or ""
            end
            if not enabled then text = "" end
            inner[#inner + 1] = { kind = "slot", type = s.type, slotIndex = s.index, enabled = enabled, label = name, name = name, text = text,
                sizeKey = SLOT_SIZE_KEYS[s.type], angle = (tonumber(s.angle) or SLOT_ANGLES[s.index]) % 360,
                current = enabled and equip ~= nil and s.type == equip,
                texture = s.iconVisible == true and s.texture or nil, material = s.iconVisible == true and s.material or nil,
                action = { mode = "after", key = SLOT_KEYS[s.type] } }
        end
    end
    local quick = d.quick or {}
    local QUICK_ACTIONS = {
        { mode = "after", key = "Q" }, { mode = "hold", key = "Q", seconds = 0.8 },
        { mode = "after", key = "E" }, { mode = "hold", key = "E", seconds = 0.8 },
    }
    for i = 1, 4 do
        local q = quick[i] or { missing = true }
        local enabled = not q.missing and q.iconVisible == true and q.texture ~= nil and q.count ~= nil
            and q.count ~= "" and q.count ~= "0"
        outer[#outer + 1] = { kind = "quick", enabled = enabled, label = "Quickslot " .. i, name = "Quickslot " .. i,
            text = enabled and q.count or "", sizeKey = "quick" .. i,
            texture = q.texture, material = q.material, action = QUICK_ACTIONS[i] }
    end
    local side = {}
    for _, s in ipairs(d.view.side or {}) do side[s.key] = s end
    local SIDE = {
        { key = "flashlight", label = "Flashlight", action = { mode = "flashlight" } },
        { key = "nvg",        label = "Night vision", action = { mode = "inwheel", fn = "UIItemSelectorNightVisionGoggles" } },
        { key = "detector",   label = "Detector", action = { mode = "after", key = "7" } },
        { key = "binoculars", label = "Binoculars", action = { mode = "inwheel", fn = "UIItemSelectorBinoculars" } },
        { key = "launcher",   label = "Grenade launcher", action = { mode = "inwheel", fn = "UIItemSelectorGrenadeLauncher" } },
        { key = "unarmed",    label = "Bare hands", action = { mode = "inwheel", fn = "UIItemSelectorUnarm" } },
    }
    -- SideSlot bIsAvailable is NOT item ownership: it read false for NVG / binoculars / launcher while the player had
    -- all three equipped (2026-12-09; true for unarmed / flashlight / detector). So every side entry stays
    -- selectable and the game's own function / key decides (nothing happens when the item is really missing).
    local active = { flashlight = d.pawn and d.pawn.flashlight == true, binoculars = equip == 7, unarmed = equip == 0 }
    for _, s in ipairs(SIDE) do
        local v = side[s.key] or { missing = true }
        outer[#outer + 1] = { kind = "side", enabled = not v.missing, label = s.label, name = s.label, sizeKey = s.key,
            active = active[s.key] == true,
            texture = v.texture, material = v.material, action = s.action }
    end
    outer[#outer + 1] = { kind = "guitar", enabled = d.view.guitar == true and d.view.guitarTexture ~= nil,
        label = "Guitar", name = "Guitar", sizeKey = "guitar", texture = d.view.guitarTexture, action = { mode = "inwheel", key = "G" } }
    for _, e in ipairs(outer) do e.angle = ui.plateAngle(e.sizeKey) end
    return { inner = inner, outer = outer }
end

-- The centre of the wheel: the weapon in the hands. One step per button press, with the vanilla wheel's own
-- ChangeFireType / ChangeAmmoType. An ammo change reloads by itself, past the manual reload (chosen 2026-12-08).
local CENTRE_ACTIONS = {
    fire = { label = "Fire mode", action = { mode = "inwheel", fn = "ChangeFireType" } },
    ammo = { label = "Ammo type", action = { mode = "inwheel", fn = "ChangeAmmoType", nativeReload = true } },
}
local function centreInfo(d)
    local equip = d.pawn and d.pawn.equip or nil
    local name = ""
    for _, s in ipairs(d.view.slots) do
        if s.type == equip and s.iconVisible == true then name = itemName(s.icon, SLOT_NAMES[s.type] or "") end
    end
    return { gun = FIREARM_EQUIP[equip] == true, name = name, calibre = d.view.ammoText, fire = d.view.fireText,
        ammoButton = M.ammoButton(), -- X or B, after the X <-> B swap option
        fireIcon = { texture = d.view.fireTexture, material = d.view.fireMaterial },
        ammoIcon = { texture = d.view.ammoTexture, material = d.view.ammoMaterial } }
end

local function showWheel(d)
    ringSlots = buildRing(d)
    hoveredRing, hoveredIndex = nil, nil
    local _, unit = wheelLayout()
    return ui.show(ringSlots.inner, ringSlots.outer, centreInfo(d), unit)
end

-- The selection stick, read from the VR controller itself. NOT from the XInput state: by the time it
-- reaches on_xinput_get_state other layers may have zeroed sThumbRY (firing, gesture keys, scope
-- brightness, UEVR) - in the first phase-2 test only left / right ever arrived (2026-12-09).
-- right-hand dominant: the wheel button is the left trigger, so the right thumb selects (and vice versa)
local axis = nil
local function readStick()
    local vr = uevr.params.vr
    if axis == nil then axis = UEVR_Vector2f.new() end
    local source = rightHanded() and vr.get_right_joystick_source() or vr.get_left_joystick_source()
    vr.get_joystick_axis(source, axis)
    stickX, stickY = axis.x or axis.X or 0, axis.y or axis.Y or 0
end

-- The entry nearest to the direction x, y. A plate needs the hand to point at it (within PLATE_TOLERANCE); between
-- the plates, e.g. straight up, a far movement still means the wedge.
local PLATE_TOLERANCE = 24
local function nearestEntry(ring, angle, tolerance)
    local best, bestOff = nil, tolerance
    for i, e in ipairs(ringSlots[ring] or {}) do
        if e.angle ~= nil then
            local off = math.abs((angle - e.angle + 180) % 360 - 180)
            if off <= bestOff then best, bestOff = i, off end
        end
    end
    return best
end

local function hoverDirection(ring, x, y, hapticHand)
    local angle = math.deg(math.atan(x, y)) % 360 -- 0 = up, clockwise
    local index = nil
    if ring == "outer" then index = nearestEntry("outer", angle, PLATE_TOLERANCE) end
    if index == nil then
        ring = "inner"
        index = nearestEntry("inner", angle, 180)
    end
    if index == nil or not ringSlots[ring][index].enabled then return end
    if ring == hoveredRing and index == hoveredIndex then return end
    hoveredRing, hoveredIndex = ring, index
    ui.setHovered(ring, index)
    haptics.pulse(hapticHand, 0.0, 0.02, 0.35)
end

-- Hover: the wheel hand's movement since the open, in the view plane at open time. From Config.vrWheel.moveCm
-- on it picks a wedge, from outerCm on a plate (if the hand points at one). The selection
-- stick also works: part way = inner ring, fully out = outer ring. The hover sticks once set.
local function updateHover()
    if ringSlots == nil then return end
    readStick()
    local mag = math.sqrt(stickX * stickX + stickY * stickY)
    if mag >= STICK_HOVER then
        hoverDirection(mag >= 0.92 and "outer" or "inner", stickX, stickY, rightHanded() and 1 or 0)
        return
    end
    if anchor == nil then return end
    local hand = controllers.getControllerLocation(wheelHand())
    if hand == nil then return end
    local d = uevrUtils.vector(hand.X - anchor.pos.X, hand.Y - anchor.pos.Y, hand.Z - anchor.pos.Z)
    local dx = d.X * anchor.right.X + d.Y * anchor.right.Y + d.Z * anchor.right.Z
    local dy = d.X * anchor.up.X + d.Y * anchor.up.Y + d.Z * anchor.up.Z
    local dist = math.sqrt(dx * dx + dy * dy)
    local c = cfg()
    if dist < (tonumber(c.moveCm) or 0.71) then return end -- 6 cm was too far (2026-12-09)
    hoverDirection(dist >= (tonumber(c.outerCm) or 2.68) and "outer" or "inner", dx, dy, wheelHand())
end

-- an "after" / "hold" choice, once the vanilla wheel has closed (the keys act on the gameplay bindings)
local function performAfterClose(entry)
    local action = entry.action
    if entry.kind == "slot" then
        local current = nil
        pcall(function() current = enumValue(uevr.api:get_local_pawn(0):GetMainHandEquipType()) end)
        if current == entry.type then
            log("choice = current slot type " .. fmt(entry.type) .. ", nothing to do")
            return
        end
        log("equip slot type " .. fmt(entry.type) .. " with key " .. action.key .. " (was " .. fmt(current) .. ")")
        gestureKeys.sendKey(action.key)
    elseif action.mode == "hold" then
        log(entry.label .. ": key " .. action.key .. " held " .. action.seconds .. " s")
        gestureKeys.sendKeyHeld(action.key, action.seconds)
    elseif action.mode == "after" then
        log(entry.label .. ": key " .. action.key)
        gestureKeys.sendKey(action.key)
    elseif action.mode == "flashlight" then
        gestureKeys.toggleFlashlight()
    end
end

local NATIVE_RELOAD_S = 6
local ammoReloadPending = false -- an ammo change was made in this opening and its reload has not started yet

-- an "inwheel" choice: the vanilla wheel's own function (or key) while LB is still held for it
local function performInWheel(entry)
    local action = entry.action
    if action.nativeReload then
        -- the ammo change starts the game's reload: let it play natively (chosen 2026-12-08)
        pcall(function() require("stalker2.ptm_manual_reload").allowNextNativeReload(NATIVE_RELOAD_S) end)
        ammoReloadPending = true
    end
    if action.fn ~= nil then
        local ok, err = pcall(function() view[action.fn](view) end)
        log(entry.label .. ": " .. action.fn .. (ok and "" or (" FAILED " .. tostring(err))))
    elseif action.key ~= nil then
        log(entry.label .. ": in-wheel key " .. action.key)
        gestureKeys.sendKey(action.key)
    end
end

-- Grenade type: the flat wheel swaps it with pad X (= IA_UI_ItemSelector_ChangeAmmoType, the same action as our B)
-- while the grenade slot is HOVERED - ChangeAmmoType acts on the view's HoveredSlot (MCP 2026-12-20: IMC_ItemSelector
-- maps Gamepad_FaceButton_Left / N to ChangeAmmoType; HoveredSlot = W_ItemSelectorSlot3, IsGrenadeSlot true, after a
-- flat swap). The VR wheel withholds the stick, so the game's hover never gets there: B on the hovered grenade wedge
-- sets HoveredSlot to the grenade slot itself, calls ChangeAmmoType, and puts the old hover back once the swap has
-- been read (so a later B on the centre is the weapon's ammo again). The hover stays on the wedge for more presses.
-- That changes only what the game's wheel shows: once it is shut the old type is back, whatever is hovered or selected
-- (2026-12-29). stalker2/grenade_type.lua makes it so afterwards; `grenadeWanted` = the type the wedge was left on.
local grenadeAtOpen, grenadeWanted = nil, nil -- icon names
local grenadeReadAt = {}       -- os.clock() times at which to read the grenade wedge again
local grenadeEntryIndex = nil  -- index of the swapped wedge in ringSlots.inner
local savedHover = nil         -- { slot = previous HoveredSlot } while ours is set

local function restoreHover()
    if savedHover == nil then return end
    local prev = savedHover.slot
    savedHover = nil
    pcall(function() if view ~= nil then view.HoveredSlot = prev end end)
end

local function hoveredGrenadeWedge()
    if hoveredRing ~= "inner" then return nil end
    local e = hoveredEntry()
    if e ~= nil and e.kind == "slot" and e.type == 5 and e.enabled and e.slotIndex ~= nil then return e, hoveredIndex end
    return nil
end

local function swapGrenade(e, index, now)
    local slot = view["W_ItemSelectorSlot" .. e.slotIndex]
    if slot == nil then log("grenade type: no slot " .. tostring(e.slotIndex)) return end
    if grenadeAtOpen == nil then grenadeAtOpen = textureName(e.texture) end
    if savedHover == nil then savedHover = { slot = view.HoveredSlot } end
    view.HoveredSlot = slot
    local ok, err = pcall(function() view:ChangeAmmoType() end)
    log("grenade type: ChangeAmmoType" .. (ok and "" or (" FAILED " .. tostring(err))))
    grenadeEntryIndex = index
    grenadeReadAt = { now + 0.05, now + 0.35 }
end

local function readGrenadeWedge(last)
    local e = ringSlots ~= nil and grenadeEntryIndex ~= nil and ringSlots.inner[grenadeEntryIndex] or nil
    if e == nil then return end
    pcall(function()
        local slot = view["W_ItemSelectorSlot" .. e.slotIndex]
        e.texture = readImageTexture(slot.WeaponIcon)
        pcall(function() e.material = slot.WeaponIcon.ImageObj.Brush.ResourceObject end)
        e.name = itemName(textureName(e.texture), SLOT_NAMES[5])
        e.label = e.name
        e.text = readText(slot.GrenadeText) or ""
        grenadeWanted = textureName(e.texture)
    end)
    ui.refreshInner(grenadeEntryIndex)
    if last then
        log("grenade type now: " .. fmt(e.name) .. " " .. fmt(e.text))
        restoreHover()
    end
end

-- fire mode / ammo type: runs at once, the wheel stays open and its centre is read again a moment later
local centreReadAt = {}        -- os.clock() times at which to read the centre again
local function updateCentre(now)
    local what = centrePress
    centrePress = nil
    if what == "ammo" and now >= nextCentrePressAt and view ~= nil then
        local ge, gi = hoveredGrenadeWedge()
        if ge ~= nil then
            nextCentrePressAt = now + CENTRE_REPEAT_S
            pcall(swapGrenade, ge, gi, now)
            holdLbUntil = math.max(holdLbUntil, now + IN_WHEEL_HOLD_S)
            haptics.pulse(rightHanded() and 1 or 0, 0.0, 0.03, 0.5)
            what = nil -- handled: the hover stays on the grenade wedge for the next press
        end
    end
    if grenadeReadAt[1] ~= nil and now >= grenadeReadAt[1] then
        table.remove(grenadeReadAt, 1)
        readGrenadeWedge(grenadeReadAt[1] == nil)
    end
    if what ~= nil and now >= nextCentrePressAt and lastData ~= nil and FIREARM_EQUIP[lastData.pawn.equip] then
        restoreHover() -- the weapon's ammo, not the grenade's
        nextCentrePressAt = now + CENTRE_REPEAT_S
        pcall(performInWheel, CENTRE_ACTIONS[what])
        holdLbUntil = math.max(holdLbUntil, now + IN_WHEEL_HOLD_S) -- the game's wheel must outlive its action
        centreReadAt = { now + 0.05, now + 0.3 } -- the game may swap its text / icon during a short animation
        haptics.pulse(rightHanded() and 1 or 0, 0.0, 0.03, 0.5)
        -- pressing moves the hand: drop what was hovered and start measuring from here, so that letting go of the
        -- wheel button now does not also equip something
        hoveredRing, hoveredIndex = nil, nil
        ui.setHovered(nil, nil)
        local hand = anchor ~= nil and controllers.getControllerLocation(wheelHand()) or nil
        if hand ~= nil then anchor.pos = uevrUtils.vector(hand.X, hand.Y, hand.Z) end
    end
    if centreReadAt[1] ~= nil and now >= centreReadAt[1] then
        table.remove(centreReadAt, 1)
        readWeaponPart(lastData.view)
        log("centre: " .. fmt(lastData.view.ammoText) .. " / " .. fmt(lastData.view.fireText) .. " / " .. fmt(lastData.view.ammoIcon))
        ui.setCentre(centreInfo(lastData))
    end
    -- the reload of an ammo change may only start once the wheel is shut: keep its permission alive until then
    if ammoReloadPending then
        pcall(function()
            local reload = require("stalker2.ptm_manual_reload")
            if reload.nativeReloadAllowed() then reload.allowNextNativeReload(NATIVE_RELOAD_S) else ammoReloadPending = false end
        end)
    end
end

local function closeRing()
    if grenadeReadAt[1] ~= nil then pcall(readGrenadeWedge, false) end -- let go right after the press
    restoreHover()
    ringSlots = nil
    grenadeReadAt, grenadeEntryIndex = {}, nil
    centrePress, centreReadAt, ammoReloadPending = nil, {}, false
    hoveredRing, hoveredIndex = nil, nil
    ui.hide()
    closeAnchor()
end

-- Dev-panel preview (Debug Dev Config > VR Selection Wheel): the ring from the last open, shown on the hand and
-- following it live, so placement / size sliders can be tuned without holding the wheel button.
local preview = false
local previewShown = false

local function updatePreview()
    if isOpen then
        previewShown = false -- the real wheel owns the ring
        return
    end
    if preview and isEnabled() and lastData ~= nil then
        -- a pause takes the ring widget away (vr_wheel_ui): rebuild the preview afterwards
        if previewShown and not ui.isShown() then previewShown = false end
        if not previewShown then
            local ok, shown = pcall(showWheel, lastData)
            if ok and shown then
                pcall(openAnchor)
                if anchor ~= nil then anchor.live = true end
                previewShown = true
            end
        end
        pcall(placeRing)
    elseif previewShown then
        previewShown = false
        closeRing()
    end
end

function M.setPreview(on) preview = on == true end
function M.isPreview() return preview end
function M.wheelHand() return wheelHand() end -- 0 left, 1 right (config panel)
function M.hasData() return lastData ~= nil end

-- gameplay pre-engine tick (not in menus)
function M.update()
    local now = os.clock()
    if now - levelChangedAt < LEVEL_SETTLE_S then return end

    updatePreview()
    resolveInputDeviceSubsystem()
    grenadeType.update()

    -- HUD blur behind the wheel: off while the button is held or the wheel is open
    if isEnabled() then setBlurHidden(lbDown or isOpen) elseif blurHidden then setBlurHidden(false) end

    if view ~= nil and not alive(view) then
        log("view lost")
        view = nil
        isOpen = false
        readAt = nil
        opacityApplied = nil
    end

    if view == nil then
        -- the view only exists after the first open: look for it only while the wheel button is held
        if not lbDown or now < nextLookupAt then return end
        nextLookupAt = now + LOOKUP_RETRY_S
        local ok, found = pcall(findView)
        if not ok then log("view search error: " .. tostring(found)) end
        if not ok or found == nil then return end
        view = found
        log("view found: " .. fmt(view:get_full_name()))
        if isEnabled() then setOpacity(0.0) end
    end

    -- The vanilla wheel is invisible (opacity 0) only while it is in use, and back at 1 the moment it is shut
    -- (2026-12-10): a shut view is left exactly as the game has it. (This was first done for the pause-menu-load
    -- wheel jam; it did NOT fix it - the jam recurred with it, see readPawn: the jam came from a game fault in a getter.)
    -- The press itself hides it in on_xinput_get_state, before the game shows it.
    local inUse = lbDown or isOpen or os.clock() < holdLbUntil
    local want = (isEnabled() and inUse) and 0.0 or 1.0
    if opacityApplied ~= want and (opacityApplied ~= nil or want == 0.0) then setOpacity(want) end

    -- released on an in-wheel entry (on_xinput_get_state): run it while the vanilla wheel is still open
    if pendingInWheel ~= nil then
        local e = pendingInWheel
        pendingInWheel = nil
        if isOpen then
            e.done = true
            choice = e
            pcall(performInWheel, e)
        else
            log(e.label .. ": the wheel closed before its in-wheel action could run")
        end
        closeRing()
    end

    local open = isVisible(view)
    if open and not isOpen then
        if previewShown then closeRing() previewShown = false end
        isOpen = true
        choice = nil
        grenadeAtOpen, grenadeWanted = nil, nil
        grenadeType.cancel() -- the wheel shows the type there is
        readAt = now + READ_DELAY_S
    elseif not open and isOpen then
        isOpen = false
        readAt = nil
        holdLbUntil = 0
        -- the game may shut the view in the same tick the button is released: take the hover here too
        if choice == nil and lbDown == false then choice = hoveredEntry() end
        closeRing()
        log("CLOSE" .. (choice and (" choice " .. fmt(choice.label)) or ""))
        -- the vanilla wheel is shut: now the keys act on the normal gameplay bindings
        if choice ~= nil and not choice.done and isEnabled() then
            if choice.kind == "slot" and choice.type == 5 and grenadeWanted ~= nil and grenadeWanted ~= grenadeAtOpen then
                grenadeType.want(grenadeWanted, true)
                grenadeWanted = nil
            elseif choice.action.mode == "inwheel" then
                log(choice.label .. ": missed (the wheel closed with the button)")
            else
                pcall(performAfterClose, choice)
            end
        end
        -- something else was chosen after the change: with the next grenade
        if grenadeWanted ~= nil and grenadeWanted ~= grenadeAtOpen then grenadeType.want(grenadeWanted, false) end
        grenadeAtOpen, grenadeWanted = nil, nil
        choice = nil
    end

    if readAt ~= nil and now >= readAt then
        readAt = nil
        local ready = ui.isBuilt()
        local d = { view = readView(), quick = readQuickSlots(), pawn = readPawn() }
        lastData = d
        local readDone = os.clock()
        if logEnabled() then logData(d) end
        if isEnabled() and lbDown then
            local ok, shown = pcall(showWheel, d)
            if not ok or not shown then log("ring show failed: " .. tostring(shown)) end
            local okA, errA = pcall(openAnchor)
            if not okA then log("hand panel failed: " .. tostring(errA)) end
            if anchor == nil then log("no hand panel: ring only on the flat UI") end
            timing(string.format("opened (%s): read %.0f ms, shown %.0f ms", ready and "built ahead" or "built now",
                (readDone - now) * 1000, (os.clock() - readDone) * 1000))
        end
    end

    if isOpen and ringSlots ~= nil then
        pcall(placeRing)
        if lbDown then
            pcall(updateCentre, now)
            updateHover()
        elseif choice == nil then
            -- button released: remember the hovered entry, run it once the vanilla wheel has closed
            choice = hoveredEntry()
            closeRing()
        end
    end
end

function M.isOpen() return isOpen end

-- The next step of what the first open needs, ahead of it (stalker2/prepare_ahead.lua). true: nothing left to do.
local classesReady = false
function M.prepare()
    if not isEnabled() then return true end
    if lbDown or isOpen or previewShown then return false end -- later
    if not classesReady then
        classesReady = true
        if viewClass == nil then viewClass = uevrUtils.get_class("Class /Script/Stalker2.ItemSelectorView") end
        if quickPanelClass == nil then quickPanelClass = uevrUtils.get_class("Class /Script/Stalker2.QuickPanel") end
        if assets.isLoaded(BLUR_VIEW_CLASS) then blurViewClass = uevrUtils.get_class(BLUR_VIEW_CLASS) end
        return false
    end
    if ui.isBuilt() then return true end
    local done = ui.prepare(function()
        local _, unit = wheelLayout()
        return unit
    end, M.ammoButton())
    if done then
        local built, missing = ui.isBuilt()
        timing(built and ("built ahead, " .. missing .. " parts wait for the game's wheel") or "not built ahead")
    end
    return done
end
function M.getData() return lastData end

-- level change / save load: never touch old references
function M.onLevelChange()
    grenadeType.cancel()
    grenadeAtOpen, grenadeWanted = nil, nil
    view = nil
    quickPanel = nil
    blur = nil
    blurHidden = false
    blurViewClass = nil -- /Game class: may be freed with the level
    classesReady = false
    isOpen = false
    readAt = nil
    opacityApplied = nil
    ringSlots, hoveredRing, hoveredIndex, choice, pendingInWheel = nil, nil, nil, nil, nil
    holdLbUntil = 0
    pcall(closeAnchor) -- UEVR UI settings back
    pcall(ui.onLevelChange)
    levelChangedAt = os.clock()
end

-- script reset: give the flat wheel its opacity back
function M.destroy()
    if view ~= nil and opacityApplied ~= nil and opacityApplied ~= 1.0 and alive(view) then
        pcall(function() view:SetRenderOpacity(1.0) end)
    end
    if blurHidden and alive(blur) then pcall(function() blur:SetRenderOpacity(1.0) end) end
    blur = nil
    blurHidden = false
    view = nil
    quickPanel = nil
    isOpen = false
    readAt = nil
    opacityApplied = nil
    ringSlots, hoveredRing, hoveredIndex, choice, pendingInWheel = nil, nil, nil, nil, nil
    holdLbUntil = 0
    pcall(closeAnchor) -- UEVR UI settings back
    pcall(ui.destroy)
end

return M
