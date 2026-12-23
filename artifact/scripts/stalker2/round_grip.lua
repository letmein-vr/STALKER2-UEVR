-- round_grip.lua
-- How the left hand holds ONE round taken from the pouch (shell-by-shell guns, ptm_manual_reload.lua): between the
-- pads of thumb, index and middle finger, ring and little finger folded away.
--
-- Not learned from the game's reloads like the magazine grips: there the RIGHT hand carries these rounds (several at
-- once on the Three-Line, in a fist that differs between the empty and the tactical reload; the RAM-2's empty reload
-- even learned the fore-end as its "item"). Mirrored onto the left hand the round floated beside the fingers.
--
-- 2026-12-23: fitted offline, finger bones of the left hand mesh (lengths / meta bones read live) against the round
-- meshes measured from the paks: all three pads on the round's surface, thumb opposite the two fingers, no finger
-- segment inside the round, joints within a natural bend. The nose points to the thumb side.
--   loc / rot = the round on bone jnt_l_hand (cm, {pitch, yaw, roll}); fingers = hands.setHandPose format.

local FOLDED = {
    jnt_l_hand_ring_01 = {3.42, 85.68, 4.41}, jnt_l_hand_ring_02 = {1.03, 76.4, -1.32}, jnt_l_hand_ring_03 = {1.14, 62.88, -1.34},
    jnt_l_hand_pinky_01 = {4.27, 89.09, 1.02}, jnt_l_hand_pinky_02 = {1.14, 64.45, -1.34}, jnt_l_hand_pinky_03 = {1.15, 69.9, -1.34},
}
local function pose(t)
    for bone, rot in pairs(FOLDED) do t[bone] = rot end
    return t
end

return {
    -- rifle cartridge, SM_ThreeLine_SM_bullet: axis X, base -2.6, nose +5.1, radius 0.6
    cartridge = {
        loc = {-10.527, -3.933, 2.030}, rot = {67.884, 149.177, -29.273},
        fingers = pose({
            jnt_l_hand_thumb_01 = {-25.13, 10.26, -80.48}, jnt_l_hand_thumb_02 = {3.38, 44.38, 9.25}, jnt_l_hand_thumb_03 = {4.71, 27.22, 6.16},
            jnt_l_hand_index_01 = {-2.43, 52.46, 3}, jnt_l_hand_index_02 = {0, 42.06, 0}, jnt_l_hand_index_03 = {0, 26.39, 0},
            jnt_l_hand_middle_01 = {2.65, 51.96, 3}, jnt_l_hand_middle_02 = {0, 58.03, 0}, jnt_l_hand_middle_03 = {0, 35.13, 0},
        }),
    },
    -- 12 gauge, SM_amm_spsa00 / m86000 / ram2_SM_bullet: axis Y, base about -3, front about +3.1, radius 1.1
    shell12 = {
        loc = {-10.586, -2.844, 3.125}, rot = {9.395, 87.916, -59.060},
        fingers = pose({
            jnt_l_hand_thumb_01 = {-36.31, 3.69, -88.43}, jnt_l_hand_thumb_02 = {3.38, 46.95, 9.25}, jnt_l_hand_thumb_03 = {4.71, 29.34, 6.16},
            jnt_l_hand_index_01 = {-1.97, 45.57, 3}, jnt_l_hand_index_02 = {0, 50.47, 0}, jnt_l_hand_index_03 = {0, 27, 0},
            jnt_l_hand_middle_01 = {-1.5, 42.83, 3}, jnt_l_hand_middle_02 = {0, 77.7, 0}, jnt_l_hand_middle_03 = {0, 34.26, 0},
        }),
    },
}
