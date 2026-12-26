-- stalker2/prepare_ahead.lua - work that used to come all at once at the first use, done ahead of it (2026-12-26).
--
-- The VR wheel's picture (84 widgets, some pictures from disk) was built in the one tick the wheel opened in, after
-- every load and every pause; the input actions behind the body zones were looked up at the first grab. Both are done
-- here in play instead, one small step per tick, a moment after a load or a pause. What is not ready yet when it is
-- needed is done at that moment, as before.
local gameState = require("stalker2.gamestate")

local M = {}

local QUIET_S = 1.5      -- in play for so long before the first step
local AFTER_LOAD_S = 4.0 -- the same after a level change: the game has its own loading to do
local GAP_S = 0.5        -- not called for so long: there was a menu, a pause or a load

local startAt, lastAt = nil, -1000.0
local jobs = nil -- what is left; nil = begin again

local function log(text)
    pcall(function() uevr.params.functions.log_info("[PrepareAhead] " .. text) end)
end

-- every gameplay tick (not in menus). Each job: { name, step }, step() -> true when there is nothing left to do.
function M.update(list)
    local now = os.clock()
    if now - lastAt > GAP_S or gameState.isInventoryPDA then
        startAt = math.max(startAt or 0, now + QUIET_S)
        jobs = nil
    end
    lastAt = now
    if startAt == nil or now < startAt then return end
    if jobs == nil then
        jobs = {}
        for i, job in ipairs(list) do jobs[i] = job end
    end
    local job = jobs[1]
    if job == nil then return end
    local ok, done = pcall(job.step)
    if not ok then log(job.name .. ": " .. tostring(done)) end
    if not ok or done then table.remove(jobs, 1) end
end

function M.onLevelChange()
    startAt = os.clock() + AFTER_LOAD_S
    jobs = nil
end

return M
