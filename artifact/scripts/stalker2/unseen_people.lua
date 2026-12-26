-- People nobody can see do less work. (From optimumbox's STALKER2-UEVR fork; keeps each person's own update rate and
-- measures its own cost.)
--
-- In a town about 40 people run their full update every frame, although most stand behind walls or behind you. For those
-- not drawn for a while (shadows count as drawn) and not close by, walking is updated 20 times a second and their hair
-- not at all. The first look at them puts everything back. Anyone in view keeps every frame, at any distance.
--
-- The list of people is fetched anew each time and nothing of theirs is kept: the game removes people whenever it likes,
-- and touching one that is gone can stop the game.
local Config = require("Config.CONFIG")

local M = {}

M.EVERY_S = 0.05     -- how soon someone who comes into view is back to normal
M.UNSEEN_S = 0.5     -- not drawn for this long
M.NEAR_CM = 1500     -- closer people always stay as they are: they can touch you
M.WALK_S = 0.05
M.PER_LOOK = 2       -- how many are slowed at a time, so that turning around costs nothing
M.STATS_S = 5.0      -- the cost shown in the menu is the average over this long

local slowed = {}    -- address of the person -> { interval = their own, hair = { address -> true } }
local next_look = 0
local character, groom, statics
local stats = { people = 0, slowed = 0, ms = nil }
local window = { at = nil, spent = 0, looks = 0 }

local function lookup()
	if character ~= nil then return groom ~= nil and statics ~= nil end
	character = uevr.api:find_uobject("Class /Script/Engine.Character")
	groom = uevr.api:find_uobject("Class /Script/HairStrandsCore.GroomComponent")
	local class = uevr.api:find_uobject("Class /Script/Engine.GameplayStatics")
	statics = class and class:get_class_default_object() or nil
	return groom ~= nil and statics ~= nil
end

function M.slow(person)
	local walking = person.CharacterMovement
	local own = walking:GetComponentTickInterval() or 0
	local was = { hair = {} }
	if own < M.WALK_S then -- the game may already run a far one more slowly
		was.interval = own
		walking:SetComponentTickIntervalAndCooldown(M.WALK_S)
	end
	for _, hair in ipairs(person:K2_GetComponentsByClass(groom) or {}) do
		if hair:IsComponentTickEnabled() then
			hair:SetComponentTickEnabled(false)
			was.hair[hair:get_address()] = true
		end
	end
	return was
end

function M.normal(person, was)
	if was.interval ~= nil then person.CharacterMovement:SetComponentTickIntervalAndCooldown(was.interval) end
	if next(was.hair) == nil then return end
	for _, hair in ipairs(person:K2_GetComponentsByClass(groom) or {}) do
		if was.hair[hair:get_address()] then hair:SetComponentTickEnabled(true) end
	end
end

function M.look(all_normal)
	if not lookup() then return end
	local me = uevr.api:get_local_pawn(0)
	if me == nil then slowed = {} return end
	local people = {}
	statics:GetAllActorsOfClass(me, character, people)
	local here, left, count = {}, M.PER_LOOK, 0
	for _, person in ipairs(people) do
		if person ~= me then
			local id = person:get_address()
			local was = slowed[id]
			pcall(function()
				if person.CharacterMovement == nil or person.Mesh == nil then return end
				local seen = all_normal or person.Mesh:WasRecentlyRendered(M.UNSEEN_S) or person:GetDistanceTo(me) < M.NEAR_CM
				if seen and was then
					M.normal(person, was)
					was = nil
				elseif not seen and not was and left > 0 then
					left = left - 1
					was = M.slow(person)
				end
			end)
			here[id] = was
			count = count + 1
		end
	end
	slowed = here
	stats.people = count
end

function M.count()
	local n = 0
	for _ in pairs(slowed) do n = n + 1 end
	return n
end

-- os.clock() only counts whole milliseconds here, so single looks read 0 or 1; the average over many is right.
local function measure(now, spent)
	window.at = window.at or now
	window.spent, window.looks = window.spent + spent, window.looks + 1
	if now - window.at < M.STATS_S then return end
	stats.ms = window.spent / window.looks * 1000
	window = { at = now, spent = 0, looks = 0 }
end

function M.statusText()
	if Config.easyUnseenPeople ~= true then return "off" end
	return string.format("%d of %d people slowed, a look costs %s (20 a second)", M.count(), stats.people,
		stats.ms and string.format("%.2f ms", stats.ms) or "...")
end

uevr.sdk.callbacks.on_pre_engine_tick(function()
	local now = os.clock()
	if now < next_look then return end
	next_look = now + M.EVERY_S
	if Config.easyUnseenPeople ~= true then
		if next(slowed) ~= nil then pcall(M.look, true) end
		window, stats.ms = { at = nil, spent = 0, looks = 0 }, nil
		return
	end
	pcall(M.look, false)
	measure(now, os.clock() - now)
end)

uevr.sdk.callbacks.on_script_reset(function() pcall(M.look, true) end)

return M
