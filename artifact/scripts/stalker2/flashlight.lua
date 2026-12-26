-- Switches the player's flashlight by the game's own functions, not by its key. (From optimumbox's STALKER2-UEVR fork.)
--
-- The key (L) goes through the game's choice between keyboard and gamepad and its tap or hold (held = night vision), and most of
-- the presses were lost there: 104 in one session, few of them seen. ForceTurnOn/OffFlashlight go straight to the player's
-- flashlight component, the one the key ends at. The key is only sent if the light did not change.
local uevrUtils = require("libs/uevr_utils")

local M = {}

local AGAIN_S = 0.25
local LET_GO_S = 0.2   -- so long must the grip be open before a squeeze is a new one
local PAUSE_S = 0.5    -- not asked for so long (a menu): start afresh
local CHECK_MS = 300
local switched_at = -1
local used, open_since, asked_at = false, nil, -1

local function is_on()
	local on = nil
	pcall(function() on = uevr.api:get_local_pawn(0):IsEnabledFlashlight() end)
	return on
end

-- Is this squeeze a new one? The Index grip is a force: a relaxed hold wavers around the threshold and arrives as
-- several squeezes, which switched the light on and off again. Call each tick; `fired`: the gesture has just fired.
function M.new_squeeze(held, fired)
	local now = os.clock()
	if now - asked_at > PAUSE_S then used, open_since = false, nil end
	asked_at = now
	if held then
		open_since = nil
	else
		open_since = open_since or now
		if now - open_since >= LET_GO_S then used = false end
	end
	if not fired or used then return false end
	used = true
	return true
end

-- `press_key`: the old way, for when this one fails.
function M.toggle(press_key)
	local now = os.clock()
	if now - switched_at < AGAIN_S then return end
	switched_at = now
	local before = is_on()
	local ok = before ~= nil and pcall(function()
		local pawn = uevr.api:get_local_pawn(0)
		if before then pawn:ForceTurnOffFlashlight() else pawn:ForceTurnOnFlashlight() end
	end)
	if not ok then
		print("[flashlight] not switched directly: key")
		press_key()
		return
	end
	uevrUtils.setTimeout(CHECK_MS, function()
		if switched_at ~= now then return end
		if is_on() == before then
			print("[flashlight] did not change: key")
			press_key()
		else
			print("[flashlight] " .. (before and "off" or "on"))
		end
	end)
end

return M
