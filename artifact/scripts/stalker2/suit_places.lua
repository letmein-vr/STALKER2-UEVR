-- How far the outside of each suit is from the body's middle where the items hang (cm), and the places themselves.
-- Used by stalker2/ik_full_body.lua for the items on the visible body. The game has nothing at runtime that knows the
-- surface (one physics asset for all suits, the bag bones are inside the vests: the chest items were 10 cm deep in the
-- ban_06 vest), so it was measured from the meshes in the game files (2026-12-29): the outermost points of the reference
-- pose behind each item, arms left out. Component space of the player meshes: X forward, Y right, Z up from the floor.
local M = {}

local ORDER = { "grenade", "detector", "bolt", "sidearm", "knife", "ammo" }

-- x, y, z = place of the item's origin; axis = the one the surface was measured on (its value is filled in),
-- side = its direction, back = how far the item reaches behind its origin
local PLACES = {
    grenade  = { y = -9.0, z = 125.0, axis = "x", side = 1, back = 2.8 },
    detector = { y = 9.0, z = 122.0, axis = "x", side = 1, back = 1.2 },
    bolt     = { y = 9.0, z = 107.0, axis = "x", side = 1, back = 1.6 },
    sidearm  = { x = -6.4, z = 94.4, axis = "y", side = 1, back = 1.6 },
    knife    = { x = 4.6, z = 94.4, axis = "y", side = -1, back = 1.5 },
    ammo     = { x = -8.5, z = 92.0, axis = "y", side = -1, back = 1.5 },
}
-- these follow the hips, the others the chest
M.ON_HIPS = { sidearm = true, knife = true, ammo = true }

local UNKNOWN = { 10.9, 10.0, 8.9, 25.2, 23.2, 26.6 } -- a suit that is not in the list: the middle of all
local SUITS = {
    SK_pla_ban_01      = { 8.8, 9.1, 10.1, 20.2, 19.5, 20.5 },
    SK_pla_ban_06      = { 16.3, 16.2, 16.3, 22.8, 21.5, 23.1 },
    SK_pla_ban_10      = { 12.0, 11.9, 10.3, 21.3, 19.3, 20.7 },
    SK_pla_dol_01      = { 7.3, 8.0, 6.9, 25.7, 26.6, 29.2 },
    SK_pla_dol_03      = { 13.9, 14.0, 12.9, 28.1, 25.6, 26.3 },
    SK_pla_dol_04      = { 8.9, 9.0, 9.0, 27.3, 25.6, 27.4 },
    SK_pla_kaymanov_01 = { 8.3, 8.1, 8.6, 20.9, 19.9, 21.6 },
    SK_pla_kaymanov_02 = { 7.9, 8.6, 10.5, 24.4, 22.0, 24.0 },
    SK_pla_mer_01      = { 14.0, 13.4, 8.9, 29.0, 26.6, 29.4 },
    SK_pla_mil_01      = { 13.1, 13.2, 9.0, 23.4, 27.7, 27.8 },
    SK_pla_mil_04      = { 14.6, 14.3, 8.9, 24.3, 24.5, 26.2 },
    SK_pla_mon_01      = { 7.2, 7.4, 10.4, 27.0, 25.2, 26.7 },
    SK_pla_mon_03      = { 12.2, 12.1, 9.2, 23.7, 22.6, 23.6 },
    SK_pla_mon_04      = { 11.3, 11.3, 8.2, 25.4, 23.6, 26.7 },
    SK_pla_mon_05      = { 11.3, 11.4, 8.2, 27.3, 19.6, 27.3 },
    SK_pla_sci_17      = { 14.1, 19.6, 8.7, 22.0, 21.3, 22.0 },
    SK_pla_sci_18      = { 13.5, 13.4, 7.4, 25.2, 23.2, 25.7 },
    SK_pla_sci_19      = { 16.3, 11.0, 9.1, 23.7, 22.6, 23.3 },
    SK_pla_sel_07      = { 7.7, 7.5, 7.6, 20.8, 18.6, 20.6 },
    SK_pla_skif_01     = { 6.9, 6.8, 6.2, 21.1, 19.7, 20.6 },
    SK_pla_skif_03     = { 13.4, 13.7, 8.5, 26.7, 28.1, 29.2 },
    SK_pla_sta_01      = { 10.9, 8.6, 14.2, 24.2, 26.1, 23.0 },
    SK_pla_sta_03      = { 9.3, 9.3, 8.5, 26.7, 28.4, 29.1 },
    SK_pla_sta_04      = { 10.0, 10.0, 9.2, 23.7, 22.6, 23.6 },
    SK_pla_sta_05      = { 9.1, 9.3, 9.2, 27.4, 20.8, 27.2 },
    SK_pla_sta_09      = { 7.7, 7.9, 8.1, 21.3, 18.6, 20.6 },
    SK_pla_sta_22      = { 7.8, 7.7, 6.6, 23.2, 21.8, 22.2 },
    SK_pla_strelok_01  = { 7.3, 8.0, 6.3, 25.9, 26.7, 29.2 },
    SK_pla_strelok_02  = { 7.3, 8.0, 6.3, 25.9, 26.7, 29.2 },
    SK_pla_strelok_03  = { 7.3, 8.0, 6.3, 25.9, 26.7, 29.2 },
    SK_pla_strelok_04  = { 7.3, 8.0, 6.3, 25.9, 26.7, 29.2 },
    SK_pla_svo_01      = { 7.9, 7.8, 7.6, 23.3, 20.7, 22.1 },
    SK_pla_svo_02      = { 11.3, 11.4, 11.6, 25.1, 25.9, 26.9 },
    SK_pla_svo_03      = { 11.3, 11.4, 11.6, 27.4, 20.6, 27.3 },
    SK_pla_war_01      = { 14.6, 14.7, 14.0, 28.4, 25.5, 26.6 },
    SK_pla_war_02      = { 15.4, 15.4, 14.7, 27.2, 19.3, 27.2 },
}

-- places(mesh name) -> { [slot] = { x, y, z } }, whether the suit is known
function M.places(meshName)
    local surface = SUITS[meshName]
    local result = {}
    for i, slot in ipairs(ORDER) do
        local p = PLACES[slot]
        local out = ((surface or UNKNOWN)[i] + p.back) * p.side
        result[slot] = { p.axis == "x" and out or p.x, p.axis == "y" and out or p.y, p.z }
    end
    return result, surface ~= nil
end

return M
