-- Tells stalker2_uevr.dll whether the player's shots use the weapon's aimed spread and skip the gamepad aim assist
-- (Config.aimedShots, on by default). Both are done in the plugin (src/Plugin.cpp, "Aimed shots"); without this file the
-- plugin leaves both on.
--
-- Sent when it changes, and again when the plugin says it has (re)started.
local Config = require("Config.CONFIG")

local sent = nil

uevr.sdk.callbacks.on_pre_engine_tick(function()
	local on = Config.aimedShots ~= false
	if on == sent then return end
	sent = on
	pcall(function() uevr.api:dispatch_custom_event("Stalker2.AimedShots", on and "1" or "0") end)
end)

uevr.sdk.callbacks.on_lua_event(function(name)
	if name == "Stalker2.PluginReady" then sent = nil end
end)

return {}
