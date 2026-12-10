-- stalker2/vr_wheel_ui.lua - the VR selection wheel's rings (phase 3: inner + outer ring).
--
-- One host UserWidget (libs/widget.lua, W_Image_C host - same as vr_tutorial.lua) with a CanvasPanel:
-- an inner ring (the six weapon slots), an outer ring (quickslots, tools, guitar) and a centre label.
-- It is a VIEWPORT widget at the screen centre; stalker2/vr_wheel.lua has the UEVR backend lift its rectangle
-- out of the finished UI into an OpenXR quad layer at the hand ("UI_Panels"). Not a world-space
-- WidgetComponent: that goes through the scene's exposure / tonemapping and came out black (2026-12-09).
-- The whole ring must fit the backend's 1024 px tall panel atlas (vr_wheel.lua caps the rectangle).
-- Icons are the game's own icon MIDs / textures, read from the vanilla wheel and HUD by stalker2/vr_wheel.lua.

local uevrUtils = require("libs/uevr_utils")
local widgetModule = require("libs/widget")

local M = {}

local Z_ORDER = 200                 -- above the (invisible) vanilla wheel and the HUD
local RINGS = {
    inner = { radius = 145, icon = 100 },
    outer = { radius = 270, icon = 72 },
}
-- thin circles: between the rings and around the outside (inside the panel rectangle, vr_wheel.lua RING_HALF 340)
local SEPARATORS = { 222, 326 }
local SEPARATOR_SEGMENTS = 96
local SEPARATOR_WIDTH = 2
local SEPARATOR_COLOR = "#FFFFFF55"
local HOVER_SCALE = 1.28
local COLOR_IDLE = "#C8C8C8FF"
local COLOR_HOVER = "#FFFFFFFF"
local COLOR_DISABLED = "#50505080"
local VIS_VISIBLE_NO_HIT = 3        -- ESlateVisibility::HitTestInvisible
local VIS_COLLAPSED = 1

-- Same host as the VR tutorial (W_Image_C: no Blueprint graph; style manager / default icon switched off).
widgetModule.setHostWidgetClass(
    "WidgetBlueprintGeneratedClass /Game/GameLite/FPS_Game/UIRemaster/CommonWidgets/W_Image.W_Image_C",
    function(host)
        pcall(function() host.bEnableStyleManager = false end)
        pcall(function() host.bSetDefaultIcon = false end)
    end)

local separators = {}     -- widgetModule.Image segments of the separator circles
local separatorColor = SEPARATOR_COLOR
local host = nil          -- UserWidget in the viewport
local images = { inner = {}, outer = {} }   -- [ring][i] = widgetModule.Image
local entries = { inner = {}, outer = {} }  -- [ring][i] = { texture, material, label, enabled }
local label = nil         -- widgetModule.Text
local hoveredRing, hoveredIndex = nil, nil
local shown = false

local function alive(obj)
    if obj == nil then return false end
    local ok, exists = pcall(function() return UEVR_UObjectHook.exists(obj) end)
    return ok and exists == true
end

local function forget()
    separators = {}
    host = nil
    images = { inner = {}, outer = {} }
    label = nil
    hoveredRing, hoveredIndex = nil, nil
    shown = false
end

local function ensureWidget()
    if alive(host) then return true end
    forget()
    host = widgetModule.createHostWidget()
    if host == nil then return false end
    host:AddToViewport(Z_ORDER)
    pcall(function() host:SetVisibility(VIS_COLLAPSED) end)
    -- the host borrows a game widget class: keep libs/ui from treating it as that game widget
    pcall(function() require("libs/ui").ignoreWidget(host) end)
    label = widgetModule.Text.new("")
    label:setColor("#F0F0F0FF")
    label:setFontSize(20)
    label:addToWidget(host, { align = widgetModule.Text.ALIGN.CENTER })
    -- separator circles: short solid segments (colour-only Images) along the circle, each turned along it
    for _, radius in ipairs(SEPARATORS) do
        local length = 2 * math.pi * radius / SEPARATOR_SEGMENTS * 1.15 -- a little overlap: no gaps
        for s = 0, SEPARATOR_SEGMENTS - 1 do
            local deg = s * 360 / SEPARATOR_SEGMENTS
            local a = math.rad(deg)
            local seg = widgetModule.Image.new(math.ceil(length))
            seg:setColor(separatorColor)
            separators[#separators + 1] = seg
            seg:setSize(uevrUtils.vector2D(length, SEPARATOR_WIDTH))
            seg:addToWidget(host, { align = widgetModule.Image.ALIGN.CENTER,
                offset = uevrUtils.vector2D(math.sin(a) * radius, -math.cos(a) * radius), zOrder = 10 })
            pcall(function() seg.image:SetRenderTransformAngle(deg) end)
        end
    end
    return true
end

-- ring slot positions: index i of n, 0 = top, clockwise
local function ringOffset(ring, i, n)
    local a = math.rad((i - 1) * 360 / n)
    local r = RINGS[ring].radius
    return uevrUtils.vector2D(math.sin(a) * r, -math.cos(a) * r)
end

local function styleEntry(ring, i)
    local img = images[ring][i]
    local e = entries[ring][i]
    if img == nil or e == nil then return end
    local base = tonumber(e.scale) or 1.0 -- per-icon size (Config.vrWheel.iconScale)
    if not e.enabled then
        img:setColor(COLOR_DISABLED)
        img:setRenderScale(base)
    elseif ring == hoveredRing and i == hoveredIndex then
        img:setColor(COLOR_HOVER)
        img:setRenderScale(base * HOVER_SCALE)
    else
        img:setColor(COLOR_IDLE)
        img:setRenderScale(base)
    end
end

local function rebuildRing(ring, list)
    for _, img in pairs(images[ring]) do pcall(function() img:remove() end) end -- pairs: may have holes
    images[ring] = {}
    entries[ring] = list or {}
    for i, e in ipairs(entries[ring]) do
        -- no picture (e.g. an empty quickslot): leave the place empty rather than draw a plain square
        if e.texture ~= nil or e.material ~= nil then
            local img = widgetModule.Image.new(RINGS[ring].icon)
            if e.texture ~= nil then img:setTextureObject(e.texture) end
            img:addToWidget(host, { align = widgetModule.Image.ALIGN.CENTER, offset = ringOffset(ring, i, #entries[ring]) })
            -- draw through the game's own icon MID, as the vanilla wheel / HUD do; the size stays the one
            -- setTextureObject worked out from the texture's aspect
            if e.material ~= nil and img.image ~= nil then
                pcall(function()
                    img.image:SetBrushFromMaterial(e.material)
                    img:setSize(img.drawSize)
                end)
            end
            images[ring][i] = img
            styleEntry(ring, i)
        end
    end
end

-- Public -----------------------------------------------------------------------------------

-- inner / outer: { { texture = Texture2D|nil, material = MID|nil, label = string, enabled = bool }, ... }
-- (ring order, 0 = top, clockwise)
function M.show(inner, outer)
    if not ensureWidget() then return false end
    hoveredRing, hoveredIndex = nil, nil
    rebuildRing("inner", inner)
    rebuildRing("outer", outer)
    label:setText("")
    pcall(function() host:SetVisibility(VIS_VISIBLE_NO_HIT) end)
    shown = true
    return true
end

-- ring = "inner" / "outer", index into that ring's list; nil, nil = nothing
function M.setHovered(ring, index)
    if not shown or (ring == hoveredRing and index == hoveredIndex) then return end
    local oldRing, oldIndex = hoveredRing, hoveredIndex
    hoveredRing, hoveredIndex = ring, index
    if oldRing ~= nil then styleEntry(oldRing, oldIndex) end
    if ring ~= nil then styleEntry(ring, index) end
    local e = ring ~= nil and entries[ring][index] or nil
    label:setText(e ~= nil and (e.label or "") or "")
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

-- "#RRGGBBAA" for the separator circles; applied at once (cheap no-op when unchanged)
function M.setSeparatorColor(hex)
    if hex == nil or hex == separatorColor then return end
    separatorColor = hex
    for _, seg in ipairs(separators) do pcall(function() seg:setColor(hex) end) end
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
    forget()
end

function M.destroy()
    if alive(host) then pcall(function() host:RemoveFromParent() end) end
    forget()
end

return M
