-- stalker2/vr_wheel_ui.lua - the VR selection wheel's picture, laid out like the game's flat wheel (2026-12-17).
--
--   * six wedges (the weapon slots) with an arc at their inner end: black, orange = in the hands, tan = hovered;
--   * a centre disc: name of the hovered item, calibre, and fire mode / ammo type with their buttons (A / B);
--   * plates on both sides (quickslots at the top, tools below) and the guitar plate at the bottom.
--
-- The wedge, disc and plates are the game's own textures (the flat wheel's, UITextures/ItemSelector/itr2), used by
-- path: the flat wheel keeps them loaded and it is always open when this shows. Only the arc and the bar under a hovered
-- plate are ours (data/wheel/arc.png, bar.png: white, tinted here): the game cuts its arc out with a material.
--
-- One host UserWidget (libs/widget.lua, W_Image_C host - same as vr_tutorial.lua) with a CanvasPanel, at the screen
-- centre. stalker2/vr_wheel.lua has the UEVR backend lift its rectangle out of the finished UI into an OpenXR quad
-- layer at the hand ("UI_Panels"). Not a world-space WidgetComponent: that goes through the scene's exposure /
-- tonemapping and came out black (2026-12-09).
--
-- All sizes below are design units: the whole picture is M.WIDTH x M.HEIGHT and its wheel centre lies CENTRE_Y from
-- the top. vr_wheel.lua works out how many slate units one design unit is (M.show's unit), so that the picture fits
-- the backend's panel atlas at any UI resolution. Nothing may reach the outer 2 pixels (backend edge test).

local uevrUtils = require("libs/uevr_utils")
local widgetModule = require("libs/widget")

local M = {}

M.WIDTH, M.HEIGHT = 1310, 1000
local CENTRE_Y = 446
M.CENTRE_ABOVE_MIDDLE = (M.HEIGHT * 0.5 - CENTRE_Y) / M.HEIGHT -- wheel centre above the picture's middle, x height

local Z_ORDER = 200                 -- above the (invisible) vanilla wheel and the HUD
local Z_PLATE, Z_ARC, Z_ICON, Z_TEXT = 1, 2, 10, 20
local VIS_VISIBLE_NO_HIT = 3        -- ESlateVisibility::HitTestInvisible
local VIS_COLLAPSED = 1

local UI_TEXTURES = "Texture2D /Game/GameLite/FPS_Game/UIRemaster/UITextures/"
local function selectorTexture(name) return UI_TEXTURES .. "ItemSelector/itr2/" .. name .. "." .. name end
local TEX_WEDGE = selectorTexture("T_itemselector_item_bg_normal")
local TEX_CENTRE = selectorTexture("T_itemselector_center")
local TEX_PLATE = selectorTexture("T_itemselector_additional_bg")
local TEX_PLATE_ON = selectorTexture("T_itemselector_additional_bg_active")
local TEX_GUITAR = selectorTexture("T_guitar_slot")
local TEX_GLOW = UI_TEXTURES .. "ItemSelector/ItemSelectorEquipSlot_Hightlight.ItemSelectorEquipSlot_Hightlight"
local TEX_SMALL_CIRCLE = UI_TEXTURES .. "HUD/Ammo/AmmoTypeIcons/T_ItemSelector_AmmoType_BG.T_ItemSelector_AmmoType_BG"
local FONT = "Font /Game/GameLite/FPS_Game/UIRemaster/Fonts/Rubik.Rubik"

-- wedges: one texture pointing up, turned to the slot's angle (degrees clockwise from the top)
local WEDGE_SIZE, WEDGE_RADIUS = 394, 282
local ARC_W, ARC_H, ARC_RADIUS = 184, 74, 163
local SLOT_ICON_RADIUS = 299
local SLOT_TEXT_OFFSET = 84         -- ammo text above the icon, below it in the lower wedges
local CENTRE_SIZE = 250
-- icon boxes by EMainHandEquipmentType (the icon keeps its aspect; MAX_ICON_SCALE x its own pixels at most)
local SLOT_ICON_BOX = { [1] = { 125, 75 }, [2] = { 212, 92 }, [3] = { 212, 92 }, [4] = { 125, 80 }, [5] = { 88, 88 }, [6] = { 82, 82 } }
local MAX_ICON_SCALE = 0.75

-- plates: centre offset from the wheel centre (x right, y down)
local PLATE_W, PLATE_H = 200, 77
local PLATES = {
    quick1     = { x = -384, y = -365 },
    quick2     = { x = -513, y = -182 },
    detector   = { x = -536, y = 0 },
    unarmed    = { x = -513, y = 182 },
    binoculars = { x = -384, y = 365 },
    quick3     = { x = 384, y = -365 },
    quick4     = { x = 513, y = -182 },
    flashlight = { x = 536, y = 0 },
    launcher   = { x = 513, y = 182 },
    nvg        = { x = 384, y = 365 },
    guitar     = { x = 0, y = 498, w = 194, h = 79, icon = { 112, 62 } },
}
local PLATE_ICON_BOX = { 74, 62 }
local GLOW_H = 56                  -- a hovered plate: soft light from below + a bar along its lower edge
local BAR_W, BAR_H = 176, 14

local HOVER_SCALE = 1.14
local COLOR_ICON = "#FFFFFFFF"
local COLOR_DISABLED = "#FFFFFF40"
local COLOR_ARC_IDLE = "#060606FF"
local COLOR_ARC_CURRENT = "#F39A3DFF"
local COLOR_ARC_HOVER = "#C4B8A6FF"
local COLOR_TEXT = "#DCDCD6FF"
local COLOR_TEXT_CURRENT = "#F0A03CFF"
local COLOR_TEXT_DIM = "#A8A8A2FF"
local COLOR_TEXT_FAINT = "#85857DFF"
local NAME_SIZE, NAME_WIDTH = 21, 188 -- the hovered name shrinks to fit the disc

-- Same host as the VR tutorial (W_Image_C: no Blueprint graph; style manager / default icon switched off).
widgetModule.setHostWidgetClass(
    "WidgetBlueprintGeneratedClass /Game/GameLite/FPS_Game/UIRemaster/CommonWidgets/W_Image.W_Image_C",
    function(host)
        pcall(function() host.bEnableStyleManager = false end)
        pcall(function() host.bSetDefaultIcon = false end)
    end)

local host = nil          -- UserWidget in the viewport
local unit = 0.67         -- slate units per design unit the host was built with
local wedges = {}         -- [i] = { arc, icon, text } of the inner entries, rebuilt when their angles change
local wedgeKey = nil      -- the angles the wedges were built for
local plates = {}         -- [plate key] = { bg, glow, icon, text }
local centre = nil        -- { name, calibre, fire, fireIcon, ammoIcon, ... }
local entries = { inner = {}, outer = {} }
local centreInfo = {}
local hoveredRing, hoveredIndex = nil, nil
local shown = false

local function alive(obj)
    if obj == nil then return false end
    local ok, exists = pcall(function() return UEVR_UObjectHook.exists(obj) end)
    return ok and exists == true
end

local function forget()
    host = nil
    wedges, wedgeKey = {}, nil
    plates = {}
    centre = nil
    hoveredRing, hoveredIndex = nil, nil
    shown = false
end

-- ---------------------------------------------------------------------------------------
-- Building blocks
-- ---------------------------------------------------------------------------------------

-- Slate takes linear colours; the hex values here are what should be seen on screen
local function tint(hex)
    local out = "#"
    for i = 2, 6, 2 do
        local c = tonumber(hex:sub(i, i + 1), 16) / 255
        c = c <= 0.04045 and c / 12.92 or ((c + 0.055) / 1.055) ^ 2.4
        out = out .. string.format("%02X", math.floor(c * 255 + 0.5))
    end
    return out .. hex:sub(8, 9)
end

local function setColor(part, hex)
    if part.shownColor == hex then return end
    part.shownColor = hex
    part:setColor(tint(hex))
end

local function setText(part, text)
    text = text or ""
    if part.text ~= text then part:setText(text) end
end

-- a game asset by path. Normally loaded already (hard references of the flat wheel); a missing one is loaded once.
-- getLoadedAsset's own return value is not reliable here (libs/collision.lua), so it is looked up again after it.
local missingAssets = {}
local function gameAsset(path)
    if missingAssets[path] then return nil end
    local found = nil
    pcall(function() found = uevr.api:find_uobject(path) end)
    if found == nil then
        pcall(function() uevrUtils.getLoadedAsset(path) end)
        pcall(function() found = uevr.api:find_uobject(path) end)
    end
    if found == nil then
        missingAssets[path] = true -- a lookup miss is slow: don't repeat it (cleared on a level change)
        print("[VR wheel] game asset not found: " .. path)
    end
    return found
end

local function offset(x, y)
    return uevrUtils.vector2D(x * unit, (y + CENTRE_Y - M.HEIGHT * 0.5) * unit)
end

-- an image of w x h design units centred at x, y from the wheel centre
local function addImage(texture, x, y, w, h, z, angle)
    local img = widgetModule.Image.new(math.ceil(math.max(w, h) * unit))
    if texture ~= nil then img:setTextureObject(texture) end
    img:setSize(uevrUtils.vector2D(w * unit, h * unit))
    img:addToWidget(host, { align = widgetModule.Image.ALIGN.CENTER, offset = offset(x, y), zOrder = z })
    if angle ~= nil and angle ~= 0 and img.image ~= nil then
        pcall(function() img.image:SetRenderTransformAngle(angle) end)
    end
    if texture == nil then img:setVisible(false) end
    return img
end

local fontObject = nil
local function applyFont(part, size, typeface)
    part.fontPx = size
    pcall(function()
        local font = part.textBlock.Font or part.textBlock.font
        local points = math.max(1, math.floor(size * unit * 0.75 + 0.5)) -- slate font sizes are points (96 / 72)
        if font.Size ~= nil then font.Size = points else font.size = points end
        if fontObject ~= nil then
            font.FontObject = fontObject
            font.TypefaceFontName = uevrUtils.fname_from_string(typeface or "Bold")
        end
        part.textBlock:SetFont(font)
    end)
end

local function addText(x, y, size, color, typeface)
    local part = widgetModule.Text.new("")
    part:setColor(tint(color))
    part.shownColor = color
    part:addToWidget(host, { align = widgetModule.Text.ALIGN.CENTER, offset = offset(x, y), zOrder = Z_TEXT })
    applyFont(part, size, typeface)
    return part
end

-- a game item icon: its texture gives the aspect, the game's own icon MID draws it (as the flat wheel / HUD do)
local function setIcon(img, e, box)
    if e == nil or (e.texture == nil and e.material == nil) then
        img:setVisible(false) -- e.g. an empty quickslot: leave the place empty
        return
    end
    local w, h = box[1], box[2]
    if e.texture ~= nil and img:setTextureObject(e.texture) then
        pcall(function()
            local tw, th = e.texture:Blueprint_GetSizeX(), e.texture:Blueprint_GetSizeY()
            if tw > 0 and th > 0 then
                local s = math.min(w / tw, h / th, MAX_ICON_SCALE)
                w, h = tw * s, th * s
            end
        end)
    end
    if e.material ~= nil and img.image ~= nil then
        pcall(function() img.image:SetBrushFromMaterial(e.material) end)
    end
    img:setSize(uevrUtils.vector2D(w * unit, h * unit))
    setColor(img, COLOR_ICON) -- also counts as content for an icon that only has a material
    img:setVisible(true)
end

-- ---------------------------------------------------------------------------------------
-- The wheel
-- ---------------------------------------------------------------------------------------
local arcTexture, barTexture = nil, nil -- imported for each host

local function buildWedges(list)
    local key = {}
    for i, e in ipairs(list) do key[i] = tostring(e.angle) end
    key = table.concat(key, ",")
    if key == wedgeKey then return end
    for _, w in ipairs(wedges) do
        for _, part in pairs(w) do pcall(function() part:remove() end) end
    end
    wedges, wedgeKey = {}, key
    local wedgeTexture = gameAsset(TEX_WEDGE)
    for i, e in ipairs(list) do
        local a = math.rad(e.angle)
        local sx, sy = math.sin(a), -math.cos(a)
        local ix, iy = sx * SLOT_ICON_RADIUS, sy * SLOT_ICON_RADIUS
        local w = {}
        w.bg = addImage(wedgeTexture, sx * WEDGE_RADIUS, sy * WEDGE_RADIUS, WEDGE_SIZE, WEDGE_SIZE, Z_PLATE, e.angle)
        w.arc = addImage(arcTexture, sx * ARC_RADIUS, sy * ARC_RADIUS, ARC_W, ARC_H, Z_ARC, e.angle)
        w.icon = addImage(nil, ix, iy, 64, 64, Z_ICON)
        w.text = addText(ix, iy + (sy > 0.1 and SLOT_TEXT_OFFSET or -SLOT_TEXT_OFFSET), 20, COLOR_TEXT)
        wedges[i] = w
    end
end

local function buildPlates()
    local plain, on, guitar, glow = gameAsset(TEX_PLATE), gameAsset(TEX_PLATE_ON), gameAsset(TEX_GUITAR), gameAsset(TEX_GLOW)
    for key, p in pairs(PLATES) do
        local w, h = p.w or PLATE_W, p.h or PLATE_H
        local part = { plain = key == "guitar" and guitar or plain, on = key ~= "guitar" and on or nil, isOn = false }
        part.bg = addImage(part.plain, p.x, p.y, w, h, Z_PLATE)
        -- the plate's rough end points away from the wheel: the texture has it on the left
        if p.x > 0 and part.bg.image ~= nil then
            pcall(function() part.bg.image:SetRenderScale(uevrUtils.vector2D(-1, 1)) end)
        end
        part.glow = addImage(glow, p.x, p.y + h * 0.5 - GLOW_H * 0.5 - 4, w * 0.88, GLOW_H, Z_ARC)
        setColor(part.glow, COLOR_ARC_HOVER)
        part.glow:setVisible(false)
        part.bar = addImage(barTexture, p.x, p.y + h * 0.5 - BAR_H * 0.5 - 1, BAR_W * w / PLATE_W, BAR_H, Z_ARC + 1)
        setColor(part.bar, COLOR_ARC_HOVER)
        part.bar:setVisible(false)
        part.icon = addImage(nil, p.x, p.y, 64, 64, Z_ICON)
        if string.find(key, "quick", 1, true) == 1 then
            part.icon:setLayout({ align = widgetModule.Image.ALIGN.CENTER, offset = offset(p.x - 22, p.y), zOrder = Z_ICON })
            part.text = addText(p.x + 38, p.y, 20, COLOR_TEXT)
        end
        plates[key] = part
    end
end

-- button pictures from the tutorial art, one per button name, loaded once per host
local buttonTextures = {}
local function buttonTexture(name)
    if buttonTextures[name] == nil then buttonTextures[name] = widgetModule.loadTexture("btn_" .. name .. ".png", "tutorial/buttons/") end
    return buttonTextures[name]
end

-- the ammo / grenade-type button follows the X <-> B swap option (centreInfo.ammoButton from vr_wheel.lua)
local function setAmmoButton(part)
    local tex = buttonTexture(centreInfo.ammoButton == "X" and "X" or "B")
    if tex ~= nil and part.texture ~= tex then
        local size = part.drawSize
        part:setTextureObject(tex)
        if size ~= nil then part:setSize(size) end
    end
end

local function buildCentre()
    buttonTextures = {} -- a new host: import the pictures again
    centre = {}
    centre.bg = addImage(gameAsset(TEX_CENTRE), 0, 0, CENTRE_SIZE, CENTRE_SIZE, Z_ARC)
    centre.name = addText(0, -74, NAME_SIZE, COLOR_TEXT)
    centre.calibre = addText(0, -45, 19, COLOR_TEXT_DIM)
    centre.fire = addText(0, -24, 13, COLOR_TEXT_FAINT, "Medium")
    local circle = gameAsset(TEX_SMALL_CIRCLE)
    centre.gunOnly = {
        addImage(circle, -47, 18, 54, 54, Z_ARC + 1),
        addImage(circle, 47, 18, 54, 54, Z_ARC + 1),
        addImage(widgetModule.loadTexture("btn_A.png", "tutorial/buttons/"), -47, 68, 30, 30, Z_ICON),
        addImage(buttonTexture("B"), 47, 68, 30, 30, Z_ICON), -- the ammo button: X / B (applyCentreMode)
    }
    centre.fireIcon = addImage(nil, -47, 18, 32, 32, Z_ICON)
    centre.ammoIcon = addImage(nil, 47, 18, 48, 48, Z_ICON)
    -- shown instead of the gun's fire / ammo while the grenade wedge is hovered: B swaps the grenade type
    centre.grenadeBtn = addImage(buttonTexture("B"), 0, 40, 36, 36, Z_ICON)
    centre.grenadeText = addText(0, 4, 15, COLOR_TEXT, "Medium")
    centre.grenadeBtn:setVisible(false)
end

local function ensureWidget(newUnit)
    if alive(host) and math.abs(newUnit - unit) < 0.001 then return true end
    if alive(host) then pcall(function() host:RemoveFromParent() end) end -- the UI resolution changed
    forget()
    unit = newUnit
    host = widgetModule.createHostWidget()
    if host == nil then return false end
    host:AddToViewport(Z_ORDER)
    pcall(function() host:SetVisibility(VIS_COLLAPSED) end)
    -- the host borrows a game widget class: keep libs/ui from treating it as that game widget
    pcall(function() require("libs/ui").ignoreWidget(host) end)
    fontObject = gameAsset(FONT)
    arcTexture = widgetModule.loadTexture("arc.png", "wheel/")
    barTexture = widgetModule.loadTexture("bar.png", "wheel/")
    buildPlates()
    buildCentre()
    return true
end

-- ---------------------------------------------------------------------------------------
-- Contents
-- ---------------------------------------------------------------------------------------
local function styleEntry(ring, i)
    local e = entries[ring][i]
    if e == nil then return end
    local hovered = ring == hoveredRing and i == hoveredIndex
    local part = nil
    if ring == "inner" then
        part = wedges[i]
        if part == nil then return end
        setColor(part.arc, hovered and COLOR_ARC_HOVER or (e.current and COLOR_ARC_CURRENT or COLOR_ARC_IDLE))
        setColor(part.text, e.current and COLOR_TEXT_CURRENT or COLOR_TEXT)
    else
        part = plates[e.sizeKey]
        if part == nil then return end
        part.glow:setVisible(hovered and part.glow.texture ~= nil)
        part.bar:setVisible(hovered and part.bar.texture ~= nil)
        local on = e.active == true and part.on ~= nil
        if on ~= part.isOn then
            part.isOn = on
            local size = part.bg.drawSize
            part.bg:setTextureObject(on and part.on or part.plain)
            part.bg:setSize(size)
        end
        if part.text ~= nil then setColor(part.text, e.enabled and COLOR_TEXT or COLOR_TEXT_FAINT) end
    end
    setColor(part.icon, e.enabled and COLOR_ICON or COLOR_DISABLED)
    local scale = (tonumber(e.scale) or 1.0) * (hovered and HOVER_SCALE or 1.0)
    if part.icon.renderScale ~= scale then part.icon:setRenderScale(scale) end
end

local function setName(text)
    text = text or ""
    if centre == nil or centre.name.text == text then return end
    local size = math.min(NAME_SIZE, NAME_WIDTH / math.max(1, #text * 0.57))
    if math.abs(size - (centre.name.fontPx or 0)) > 0.5 then applyFont(centre.name, size) end
    centre.name:setText(text)
end

-- the centre's lower half: the gun's fire mode / ammo type (A / B), or "B: change type" on the hovered grenade wedge
local centreMode = nil -- last applied lower half ("grenade" / "gun" / "none"); nil = apply again
local function applyCentreMode()
    if centre == nil or centre.grenadeBtn == nil then return end
    local e = hoveredRing == "inner" and entries.inner[hoveredIndex] or nil
    local grenade = e ~= nil and e.type == 5 and e.enabled == true
    local gun = not grenade and centreInfo.gun == true
    local mode = grenade and "grenade" or (gun and "gun" or "none")
    if mode == centreMode then return end
    centreMode = mode
    setText(centre.calibre, gun and centreInfo.calibre or "")
    setText(centre.fire, gun and string.upper(centreInfo.fire or "") or "")
    setIcon(centre.fireIcon, gun and centreInfo.fireIcon or nil, { 30, 34 })
    setIcon(centre.ammoIcon, gun and centreInfo.ammoIcon or nil, { 50, 40 })
    setAmmoButton(centre.gunOnly[4])
    setAmmoButton(centre.grenadeBtn)
    for _, part in ipairs(centre.gunOnly) do part:setVisible(gun and part.texture ~= nil) end
    centre.grenadeBtn:setVisible(grenade and centre.grenadeBtn.texture ~= nil)
    setText(centre.grenadeText, grenade and "CHANGE TYPE" or "")
end

local function showName()
    local e = hoveredRing ~= nil and entries[hoveredRing][hoveredIndex] or nil
    setName(e ~= nil and e.name or centreInfo.name)
    applyCentreMode()
end

-- Public -----------------------------------------------------------------------------------

-- degrees clockwise from the top at which a plate lies, seen from the wheel centre (nil = no such plate)
function M.plateAngle(key)
    local p = PLATES[key]
    return p ~= nil and math.deg(math.atan(p.x, -p.y)) % 360 or nil
end

-- the centre disc: { gun = bool, name, calibre, fire = texts, fireIcon / ammoIcon = { texture, material } }
function M.setCentre(info)
    centreInfo = info or {}
    centreMode = nil -- new data (incl. the ammo button X / B): redraw the lower half
    if centre == nil then return end
    showName() -- name + the lower half (gun controls, or the grenade hint while that wedge is hovered)
end

-- inner: { { angle, type, texture, material, name, text (ammo), enabled, current, sizeKey }, ... }
-- outer: { { sizeKey (= plate), texture, material, name, text (count), enabled, active }, ... }
-- slateUnit: slate units per design unit
function M.show(inner, outer, centreData, slateUnit)
    if not ensureWidget(slateUnit or unit) then return false end
    hoveredRing, hoveredIndex = nil, nil
    entries = { inner = inner or {}, outer = outer or {} }
    buildWedges(entries.inner)
    for i, e in ipairs(entries.inner) do
        setIcon(wedges[i].icon, e, SLOT_ICON_BOX[e.type] or SLOT_ICON_BOX[6])
        setText(wedges[i].text, e.text)
        styleEntry("inner", i)
    end
    for i, e in ipairs(entries.outer) do
        local part = plates[e.sizeKey]
        if part ~= nil then
            setIcon(part.icon, e, PLATES[e.sizeKey].icon or PLATE_ICON_BOX)
            if part.text ~= nil then setText(part.text, e.text) end
            styleEntry("outer", i)
        end
    end
    M.setCentre(centreData)
    pcall(function() host:SetVisibility(VIS_VISIBLE_NO_HIT) end)
    shown = true
    return true
end

-- one inner entry changed in place (e.g. the grenade type swapped with B): its icon, count and name again
function M.refreshInner(i)
    local e = shown and entries.inner[i] or nil
    if e == nil or wedges[i] == nil then return end
    setIcon(wedges[i].icon, e, SLOT_ICON_BOX[e.type] or SLOT_ICON_BOX[6])
    setText(wedges[i].text, e.text)
    styleEntry("inner", i)
    if hoveredRing == "inner" and hoveredIndex == i then showName() end
end

-- ring = "inner" / "outer", index into that ring's list; nil, nil = nothing
function M.setHovered(ring, index)
    if not shown or (ring == hoveredRing and index == hoveredIndex) then return end
    local oldRing, oldIndex = hoveredRing, hoveredIndex
    hoveredRing, hoveredIndex = ring, index
    if oldRing ~= nil then styleEntry(oldRing, oldIndex) end
    if ring ~= nil then styleEntry(ring, index) end
    showName()
end

-- per-icon size: scaleOf(entry.sizeKey) -> multiplier; restyles only the icons whose size changed (live sliders)
function M.setScales(scaleOf)
    if not shown then return end
    for _, ring in ipairs({ "inner", "outer" }) do
        for i, e in ipairs(entries[ring]) do
            local s = scaleOf(e.sizeKey)
            if s ~= e.scale then
                e.scale = s
                styleEntry(ring, i)
            end
        end
    end
end

function M.hide()
    if not shown then return end
    shown = false
    if alive(host) then pcall(function() host:SetVisibility(VIS_COLLAPSED) end) end
end

function M.isShown() return shown end

-- The host is taken out of the game's viewport whenever the game pauses (2026-12-10). onLevelChange below only
-- forgets it (by then the old world may be freed - never touch it), so before this every load left the old host,
-- a game widget class (W_Image_C) of the torn-down world, parked in the game's viewport, and the next open added a
-- second one. (First suspected for the pause-menu-load wheel jam; it did NOT fix it - kept because a dead world's
-- widget parked in the viewport is wrong either way.) The pause menu is the way into a load and the host is
-- still alive while paused; the next open builds a fresh one.
uevrUtils.registerGamePausedCallback(function(isPaused)
    if not isPaused then return end
    if alive(host) then pcall(function() host:RemoveFromParent() end) end
    forget()
end)

-- level change: widget.lua destroys its images itself; never touch the old host
function M.onLevelChange()
    missingAssets = {}
    fontObject, arcTexture, barTexture = nil, nil, nil
    forget()
end

function M.destroy()
    if alive(host) then pcall(function() host:RemoveFromParent() end) end
    forget()
end

return M
