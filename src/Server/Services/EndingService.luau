--[[
    @file    EndingService.luau
    @author  manik
    @date    2025

    @summary
    One-shot Day 67 victory or team-defeat transition, threat pause,
    result construction, idempotent lifetime records, and lobby return.

    @description
    When the run reaches Day 67 — or the whole team is downed — this
    service pauses hostile threats, assembles the victory/defeat
    result payload with per-player stats, and writes lifetime records
    idempotently so duplicate triggers cannot double-count. It fires
    EndingStarted, then ResultsReady for the client presentation, and
    returns the party to the lobby map via local cleanup on request.

    @exports
    - Knit Signal: EndingStarted (client)
    - Knit Signal: ResultsReady (client)
    - Knit Remote: RequestEarlyReturn()
]]

-- // VARIABLES // --

-- | Services | --
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")

-- | Modules | --
local Knit = require(ReplicatedStorage.Packages.Knit)
local RunConfig = require(ReplicatedStorage.Shared.RunConfig)

-- | Objects | --
local EndingService = Knit.CreateService({
	Name = "EndingService",
	Client = {
		-- (presentation) — win/lose sequence begins; client plays the intro
		EndingStarted = Knit.CreateSignal(),
		-- (result) — final stats payload for the results screen
		ResultsReady = Knit.CreateSignal(),
		-- () — client remote to skip the ending presentation and return to lobby
		RequestEarlyReturn = Knit.CreateSignal(),
	},
})

-- | State Management | --
-- KnitStart-resolved sibling service handles: run state, time, player data, player life, rescue, animal AI, deer, owl
local runStateService: any = nil
local timeService: any = nil
local playerDataService: any = nil
local playerLifeService: any = nil
local rescueService: any = nil
local animalAIService: any = nil
local deerService: any = nil
local owlService: any = nil
-- Run id being finalized plus the member set that acknowledged the results screen shown.
local endingRunId = ""
-- Return-to-lobby acts as an acknowledgement — results stay up until every member acks.
-- connected member clicks (or ResultsDisplaySeconds elapses server-side).
local returnAcks: { [Player]: boolean } = {}

-- // FUNCTIONS // --

--[[
    @summary  Return a player's finalized result and persistence payload.
    @param    player      Player
    @param    reason      string
    @param    endingData  table
    @returns  table
]]
local function buildPlayerResult(player: Player, reason: string, endingData): { [string]: any }
	local data = playerDataService:GetData(player)
	local stats = data and data.Stats or {}
	local displayedDay = timeService:GetDisplayedDay()
	local cycleIndex = timeService:GetCycleIndex()
	local victory = reason == "DAY_67"
	return {
		runId = endingRunId,
		reason = reason,
		victory = victory,
		displayedDay = displayedDay,
		goalDay = RunConfig.GoalDay,
		cycleIndex = cycleIndex,
		elapsedSeconds = endingData.elapsedSeconds or runStateService:GetElapsedSeconds(),
		multiplier = runStateService:GetMultiplier(),
		multiplierSources = runStateService:GetMultiplierSources(),
		childrenRescued = stats.ChildrenRescued or rescueService:GetRescuedCount(),
		structuresBuilt = stats.StructuresBuilt or 0,
		treesChopped = stats.TreesChopped or 0,
		wolvesKilled = stats.WolvesKilled or 0,
		cultistsKilled = stats.CultistsKilled or 0,
		revives = stats.Revives or 0,
		downs = stats.Downs or 0,
		deaths = if playerLifeService:GetLifeState(player) == "Eliminated" then 1 else 0,
	}
end

--[[
    @summary  Persist and deliver final results to every run member.
    @param    reason  string
    @param    data    table
]]
local function finalizeResults(reason: string, data)
	local members = runStateService:GetMembers()
	-- The defeat screen lists each member's final life state — it is the final summary.
	-- same for all recipients, so build it once and share it.
	local memberStates = {}
	for _, member in ipairs(members) do
		memberStates[tostring(member.UserId)] = {
			state = playerLifeService:GetLifeState(member),
			displayName = member.DisplayName,
		}
	end
	for _, player in ipairs(members) do
		local result = buildPlayerResult(player, reason, data)
		result.memberStates = memberStates
		result.memberCount = #members
		local saved, saveCode = playerDataService:ApplyRunRecords(player, endingRunId, result)
		result.recordSaved = saved
		result.recordSaveCode = saveCode
		EndingService.Client.ResultsReady:Fire(player, result)
	end
end

--[[
    @summary  Pause active threats and begin the shared result sequence.
    @param    reason  string
    @param    data    table
]]
local function onRunEnding(reason: string, data)
	local currentRunId = runStateService:GetRunId()
	if currentRunId == "" or endingRunId == currentRunId then
		return
	end
	endingRunId = currentRunId
	returnAcks = {}
	timeService:Pause()
	animalAIService:CleanupAll()
	deerService:ResetForRun()
	owlService:ResetForRun()

	local presentation = {
		reason = reason,
		victory = reason == "DAY_67",
		displayedDay = timeService:GetDisplayedDay(),
		cycleIndex = timeService:GetCycleIndex(),
		goalDay = RunConfig.GoalDay,
		elapsedSeconds = data.elapsedSeconds or runStateService:GetElapsedSeconds(),
	}
	for _, player in ipairs(runStateService:GetMembers()) do
		EndingService.Client.EndingStarted:Fire(player, presentation)
	end
	finalizeResults(reason, data)

	local capturedRunId = endingRunId
	task.delay(RunConfig.ResultsDisplaySeconds, function()
		if runStateService:GetRunId() == capturedRunId then
			runStateService:CleanupRun(reason)
			endingRunId = ""
		end
	end)
end

-- // INITIALIZATION // --

--[[
    @summary  Knit lifecycle start — resolves the services needed to
              assemble end-of-run results and threat pausing.
]]
function EndingService:KnitStart()
	runStateService = Knit.GetService("RunStateService")
	timeService = Knit.GetService("TimeService")
	playerDataService = Knit.GetService("PlayerDataService")
	playerLifeService = Knit.GetService("PlayerLifeService")
	rescueService = Knit.GetService("RescueService")
	animalAIService = Knit.GetService("AnimalAIService")
	deerService = Knit.GetService("DeerService")
	owlService = Knit.GetService("OwlService")

	timeService:OnDawn(function(payload)
		if payload.reachedGoal == true then
			runStateService:BeginEnding("DAY_67", payload)
		end
	end)
	runStateService.RunEnding:Connect(onRunEnding)

	-- Let players skip the results display and return to lobby early if they want..
	EndingService.Client.RequestEarlyReturn:Connect(function(player)
		if endingRunId == "" then
			return
		end
		if not runStateService:IsMember(player) then
			return
		end
		returnAcks[player] = true
		-- Clean up once every connected member has acknowledged it..
		local allAcked = true
		for _, member in ipairs(runStateService:GetMembers()) do
			if member.Parent == Players and not returnAcks[member] then
				allAcked = false
				break
			end
		end
		local capturedRunId = endingRunId
		if allAcked and runStateService:GetRunId() == capturedRunId then
			runStateService:CleanupRun("EARLY_RETURN")
			endingRunId = ""
		end
	end)
end

return EndingService
