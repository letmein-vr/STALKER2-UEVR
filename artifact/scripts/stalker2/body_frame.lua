-- Where the visible body is (IK Arms + body and legs, stalker2/ik_full_body.lua).
--
-- The gesture zones and the items on the body are laid out in a frame at the head (X forward, Y right, Z up, cm, yaw only).
-- That frame turns with every look: fine without a body, but with one the holsters slid around the visible hips. While
-- the body is shown the same frame is taken from it instead: the point where the eyes are when looking straight ahead,
-- turned like the body. Two heights, because the hips do not go down as far as the head when the player crouches:
--   "chest" - chest and shoulder zones, "hips" - hip and lower back zones.
-- get() = { x, y, yaw, chest = z, hips = z, points = { [name] = { x, y, z } } }, or nil: use the head as before.
-- Required in dot form everywhere: there has to be one instance.
local M = {}

local provider = nil
function M.setProvider(fn) provider = fn end

function M.get()
    if provider == nil then return nil end
    local ok, frame = pcall(provider)
    return ok and frame or nil
end

-- "Right Hip Zone (RH)" -> "hips"; nil for the head zones, which stay on the head
function M.regionOf(zoneName)
    local name = string.lower(tostring(zoneName))
    if name:find("head", 1, true) then return nil end
    if name:find("hip", 1, true) or name:find("lower back", 1, true) then return "hips" end
    return "chest"
end

-- a world position in the frame of one region
function M.toLocal(frame, region, x, y, z)
    local rad = math.rad(frame.yaw)
    local c, s = math.cos(rad), math.sin(rad)
    local dx, dy = x - frame.x, y - frame.y
    return dx * c + dy * s, -dx * s + dy * c, z - frame[region]
end

return M
