--[[
    @file    SessionRoutingService.luau
    @author  manik
    @date    2025

    @summary
    Routes formed lobby parties into a run on the same server.

    @description
    Single-place architecture: the lobby map and run map live in one
    place, so RouteParty validates the party, waits for every member's
    profile to load, and fires LocalPartyReady — no cross-place
    teleporting. The reserved-server destination machinery below is
    dormant legacy code kept for reference (IsReservedRunServer can
    never be true on the main place).

    @exports
    - SessionRoutingService:WriteReconnectTicket(partyId, userId, accessCode) -> boolean
    - SessionRoutingService:GetReconnectTicket(partyId, userId) -> table?
    - SessionRoutingService:ConsumeReconnectTicket(partyId, userId)
    - SessionRoutingService:IsReservedRunServer() -> boolean
    - SessionRoutingService:RouteParty(partyId, hostUserId, players) -> boolean
]]

-- // VARIABLES // --

-- | Services | --
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TeleportService = game:GetService("TeleportService")
local MemoryStoreService = game:GetService("MemoryStoreService")
local HttpService = game:GetService("HttpService")

-- | Modules | --
local Knit = require(ReplicatedStorage.Packages.Knit)
local Signal = require(ReplicatedStorage.Packages.Signal)
local Constants = require(ReplicatedStorage.Shared.Constants)

-- | Objects | --
local SessionRoutingService = Knit.CreateService({
	Name = "SessionRoutingService",
	Client = {},
})

-- Server-side routing signals consumed by other services.
SessionRoutingService.LocalPartyReady = Signal.new()       -- (livePlayers, metadata)
SessionRoutingService.DestinationReady = Signal.new()      -- (participants, destinationMetadata)
SessionRoutingService.PartyTeleportFailed = Signal.new()   -- (partyId, players, reason)

-- | Configuration | --
-- Cross-server party teleport tuning (shared Constants with fallbacks).
local DATA_VERSION = Constants.PARTY_TELEPORT_DATA_VERSION or 1
local MAX_DATA_AGE = Constants.PARTY_TELEPORT_DATA_MAX_AGE or 120
local DESTINATION_WAIT = Constants.PARTY_DESTINATION_WAIT_SECONDS or 30
local TICKET_TTL = Constants.PARTY_RECONNECT_TICKET_SECONDS or 120
local MIN_PARTY = Constants.PARTY_MIN_PLAYERS or 1
local MAX_PARTY = Constants.PARTY_MAX_PLAYERS or 5
local TICKET_MAP = MemoryStoreService:GetHashMap("ForestRunReconnectTicketsV1")

-- | State Management | --
local playerDataService: any = nil
-- Destination-server assembly bookkeeping for in-flight party teleports and reconnects
local destinationStarted = false
local destinationMetadata: { [string]: any }? = nil
local destinationPlayers: { [number]: Player } = {}
local pendingTeleports: { [Player]: string } = {}

-- // FUNCTIONS // --

-- | Validation | --
--[[
    @summary  Sorted UserId array for a player list (stable comparison).
    @param    players  { Player }
    @returns  { number }
]]
local function copyUserIds(players: { Player }): { number }
	local ids = {}
	for _, player in ipairs(players) do
		table.insert(ids, player.UserId)
	end
	table.sort(ids)
	return ids
end

--[[
    @summary  Shape-check teleport metadata — requires the current
              DATA_VERSION plus partyId, hostUserId, initialPartySize,
              expectedUserIds, and issuedAt.
    @param    data  any
    @returns  boolean
]]
local function validMetadata(data: any): boolean
	if typeof(data) ~= "table"
		or data.version ~= DATA_VERSION
		or typeof(data.partyId) ~= "string"
		or #data.partyId < 8
		or typeof(data.hostUserId) ~= "number"
		or typeof(data.initialPartySize) ~= "number"
		or typeof(data.expectedUserIds) ~= "table"
		or typeof(data.issuedAt) ~= "number"
	then
		return false
	end
	if data.initialPartySize < MIN_PARTY or data.initialPartySize > MAX_PARTY then
		return false
	end
	if #data.expectedUserIds ~= data.initialPartySize or math.abs(os.time() - data.issuedAt) > MAX_DATA_AGE then
		return false
	end
	local seen = {}
	local hostFound = false
	for _, userId in ipairs(data.expectedUserIds) do
		if typeof(userId) ~= "number" or seen[userId] then
			return false
		end
		seen[userId] = true
		hostFound = hostFound or userId == data.hostUserId
	end
	return hostFound
end

--[[
    @summary  Whether two metadata payloads describe the same party —
              equal partyId/hostUserId and identical expectedUserIds sets.
    @param    a  { [string]: any }
    @param    b  { [string]: any }
    @returns  boolean
]]
local function metadataMatches(a: { [string]: any }, b: { [string]: any }): boolean
	if a.partyId ~= b.partyId or a.hostUserId ~= b.hostUserId or #a.expectedUserIds ~= #b.expectedUserIds then
		return false
	end
	local expected = {}
	for _, userId in ipairs(a.expectedUserIds) do
		expected[userId] = true
	end
	for _, userId in ipairs(b.expectedUserIds) do
		if not expected[userId] then
			return false
		end
	end
	return true
end

--[[
    @summary  Whether a userId is listed in the metadata's
              expectedUserIds.
    @param    data    { [string]: any }
    @param    userId  number
    @returns  boolean
]]
local function isExpected(data: { [string]: any }, userId: number): boolean
	for _, expectedId in ipairs(data.expectedUserIds) do
		if expectedId == userId then
			return true
		end
	end
	return false
end

-- | Reconnect Tickets | --
--[[
    @summary  Persist a reconnect ticket (partyId+userId+accessCode) to
              the ticket MemoryStore map with TICKET_TTL expiry.
    @param    partyId     string
    @param    userId      number
    @param    accessCode  string
    @returns  boolean  -- false when SetAsync failed
]]
function SessionRoutingService:WriteReconnectTicket(partyId: string, userId: number, accessCode: string): boolean
	local ok = pcall(function()
		TICKET_MAP:SetAsync(('%s:%d'):format(partyId, userId), {
			partyId = partyId,
			userId = userId,
			accessCode = accessCode,
			expiresAt = os.time() + TICKET_TTL,
		}, TICKET_TTL)
	end)
	return ok
end

--[[
    @summary  Read a reconnect ticket from the ticket DataStore map.
    @desc     Returns nil when the ticket is missing, belongs to a
              different party/user, or is past its expiry.
    @param    partyId  string
    @param    userId   number
    @returns  table?
]]
function SessionRoutingService:GetReconnectTicket(partyId: string, userId: number): { [string]: any }?
	local ok, ticket = pcall(function()
		return TICKET_MAP:GetAsync(('%s:%d'):format(partyId, userId))
	end)
	if not ok or typeof(ticket) ~= "table" or ticket.userId ~= userId or ticket.partyId ~= partyId then
		return nil
	end
	if typeof(ticket.expiresAt) ~= "number" or ticket.expiresAt < os.time() then
		return nil
	end
	return ticket
end

--[[
    @summary  Delete a reconnect ticket after a successful rejoin.
    @desc     DataStore failures are swallowed — a stale ticket is
              harmless because GetReconnectTicket rejects expired ones.
    @param    partyId  string
    @param    userId   number
]]
function SessionRoutingService:ConsumeReconnectTicket(partyId: string, userId: number)
	pcall(function()
		TICKET_MAP:RemoveAsync(('%s:%d'):format(partyId, userId))
	end)
end

-- | Routing | --
--[[
    @summary  Whether this server is a reserved run server.
    @desc     Single-place architecture: every server of this place —
              public or reserved — is a normal unified server.  Relocated
              parties land on fresh reserved servers as regular lobby
              players, so this must stay false or arrivals would be
              rejected by the legacy destination checks.
    @returns  boolean
]]
function SessionRoutingService:IsReservedRunServer(): boolean
	return false
end

--[[
    @summary  Route a formed party into a run on this server.
    @desc     Validates party size bounds and that every member is still
              connected, builds signed party metadata, waits for profiles
              to load, then fires LocalPartyReady — runs always start on
              the same server in the single-place architecture.
    @param    partyId     string
    @param    hostUserId  number
    @param    players     { Player }
    @returns  boolean
]]
function SessionRoutingService:RouteParty(partyId: string, hostUserId: number, players: { Player }): boolean
	if typeof(partyId) ~= "string" or #players < MIN_PARTY or #players > MAX_PARTY then
		return false
	end
	local livePlayers = {}
	for _, player in ipairs(players) do
		if player.Parent == Players then
			table.insert(livePlayers, player)
		end
	end
	if #livePlayers ~= #players then
		return false
	end
	local metadata = {
		version = DATA_VERSION,
		partyId = partyId,
		hostUserId = hostUserId,
		initialPartySize = #livePlayers,
		expectedUserIds = copyUserIds(livePlayers),
		issuedAt = os.time(),
		sourceJobId = game.JobId,
		nonce = HttpService:GenerateGUID(false),
	}
	if not validMetadata(metadata) then
		return false
	end

	-- Single-place routing: runs start on this same server, so the party
	-- never teleports between places. Wait for every member's profile to
	-- load, then hand the party to MatchFlowService via LocalPartyReady.
	task.spawn(function()
		local deadline = os.clock() + DESTINATION_WAIT
		while os.clock() < deadline do
			local ready = playerDataService ~= nil
			for _, player in ipairs(livePlayers) do
				if player.Parent ~= Players or not ready or not playerDataService:GetData(player) then
					ready = false
					break
				end
			end
			if ready then
				SessionRoutingService.LocalPartyReady:Fire(livePlayers, metadata)
				return
			end
			task.wait(0.25)
		end
		SessionRoutingService.PartyTeleportFailed:Fire(partyId, livePlayers, "Profiles were not ready")
	end)
	return true
end

--[[
    @summary  Teleport a waiting party to a fresh reserved server of this
              same place so they can start their own run there.
    @desc     Used when a run is already live here — one shared map means
              one run per server.  ShouldReserveServer guarantees a new
              empty instance; a plain same-place teleport could matchmake
              the party straight back into this busy server.  Members who
              leave mid-flight are skipped; per-player failures surface
              through TeleportInitFailed -> PartyTeleportFailed.
    @param    partyId  string
    @param    players  { Player }
    @returns  boolean  -- false when the teleport call itself failed
]]
function SessionRoutingService:RelocateParty(partyId: string, players: { Player }): boolean
	local livePlayers = {}
	for _, player in ipairs(players) do
		if player.Parent == Players then
			table.insert(livePlayers, player)
		end
	end
	if #livePlayers == 0 then
		return false
	end
	for _, player in ipairs(livePlayers) do
		pendingTeleports[player] = partyId
	end
	local ok, err = pcall(function()
		local options = Instance.new("TeleportOptions")
		options.ShouldReserveServer = true
		TeleportService:TeleportAsync(game.PlaceId, livePlayers, options)
	end)
	if not ok then
		for _, player in ipairs(livePlayers) do
			pendingTeleports[player] = nil
		end
		warn(("[SessionRoutingService] RelocateParty failed: %s"):format(tostring(err)))
	end
	return ok
end

-- | Destination Assembly | --
--[[
    @summary  Kick a player whose reserved-server arrival failed
              validation.
    @param    player  Player
    @param    reason  string  -- logged for diagnostics
]]
local function rejectArrival(player: Player, reason: string)
	warn(("[SessionRoutingService] Rejected %s: %s"):format(player.Name, reason))
	player:Kick("This reserved run invitation is invalid or expired.")
end

--[[
    @summary  Validate a joining player's teleport metadata on the
              destination server and track them for assembly.
    @desc     Rejects late arrivals and players whose metadata is
              invalid or not in expectedUserIds.
    @param    player  Player
]]
local function registerDestinationPlayer(player: Player)
	if destinationStarted then
		rejectArrival(player, "run already started")
		return
	end
	local joinData = player:GetJoinData()
	local metadata = joinData and joinData.TeleportData
	if not validMetadata(metadata) or not isExpected(metadata, player.UserId) then
		rejectArrival(player, "invalid party metadata")
		return
	end
	if destinationMetadata and not metadataMatches(destinationMetadata, metadata) then
		rejectArrival(player, "party metadata mismatch")
		return
	end
	destinationMetadata = destinationMetadata or metadata
	destinationPlayers[player.UserId] = player
	SessionRoutingService:ConsumeReconnectTicket(metadata.partyId, player.UserId)
end

--[[
    @summary  Wait up to DESTINATION_WAIT for every expected player to
              arrive with a loaded data profile, then start the run.
]]
local function assembleDestination()
	local deadline = os.clock() + DESTINATION_WAIT
	while not destinationStarted and os.clock() < deadline do
		local metadata = destinationMetadata
		if metadata then
			local allReady = true
			for _, userId in ipairs(metadata.expectedUserIds) do
				local player = destinationPlayers[userId]
				if not player or player.Parent ~= Players or not playerDataService or not playerDataService:GetData(player) then
					allReady = false
					break
				end
			end
			if allReady then
				break
			end
		end
		task.wait(0.25)
	end
	if destinationStarted or not destinationMetadata then
		return
	end
	local participants = {}
	for _, userId in ipairs(destinationMetadata.expectedUserIds) do
		local player = destinationPlayers[userId]
		if player and player.Parent == Players and playerDataService and playerDataService:GetData(player) then
			table.insert(participants, player)
		end
	end
	if #participants == 0 then
		return
	end
	destinationStarted = true
	SessionRoutingService.DestinationReady:Fire(participants, destinationMetadata)
end

-- // INITIALIZATION // --

--[[
    @summary  Knit lifecycle start — resolves PlayerDataService, wires
              TeleportInitFailed reporting, and registers destination
              players on reserved run servers.
]]
function SessionRoutingService:KnitStart()
	playerDataService = Knit.GetService("PlayerDataService")

	TeleportService.TeleportInitFailed:Connect(function(player, result, message)
		local partyId = pendingTeleports[player]
		if not partyId then
			return
		end
		pendingTeleports[player] = nil
		SessionRoutingService.PartyTeleportFailed:Fire(partyId, { player }, ("%s: %s"):format(result.Name, message))
	end)

	if self:IsReservedRunServer() then
		Players.PlayerAdded:Connect(registerDestinationPlayer)
		for _, player in ipairs(Players:GetPlayers()) do
			registerDestinationPlayer(player)
		end
		task.spawn(assembleDestination)
	end
end

Players.PlayerRemoving:Connect(function(player)
	pendingTeleports[player] = nil
	destinationPlayers[player.UserId] = nil
end)

return SessionRoutingService
