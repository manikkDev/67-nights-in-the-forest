--[[
    @file    MatchFlowService.luau
    @author  manik
    @date    2025

    @summary
    Server-authoritative isolated teleporter queues and match intro flow.

    @description
    Teleporter1/2/3 are independent queues. Each queue owns its capacity,
    roster, host migration, countdown, and party identity. Parties start
    their run on this same server (single-place architecture); a second
    queue that finishes while a run is live is relocated to a fresh
    reserved server of this same place (SessionRoutingService:RelocateParty).

    @exports
    - MatchFlowService:EnterWaiting(player, queueId) -> boolean
    - MatchFlowService:GetState(player) -> FlowState
    - Knit Remote: GetSnapshot()
    - Knit Remote: RequestStart()
    - Knit Remote: RequestLeave()
    - Knit Remote: RequestSetCapacity(capacity)
    - Knit Signal: FlowStateChanged (client)
    - Knit Signal: Countdown (client)
    - Knit Signal: RosterChanged (client)
    - Knit Signal: SessionChanged (client)
]]

-- // VARIABLES // --

-- | Services | --
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")

-- | Modules | --
local Knit = require(ReplicatedStorage.Packages.Knit)
local Constants = require(ReplicatedStorage.Shared.Constants)

-- | Objects | --
local MatchFlowService = Knit.CreateService({
	Name = "MatchFlowService",
	Client = {
		-- client -> server remote: () — queue for/launch a run
		RequestStart = Knit.CreateSignal(),
		-- client -> server remote: () — leave the queue/session
		RequestLeave = Knit.CreateSignal(),
		-- client -> server remote: (capacity) — host sets party size cap
		RequestSetCapacity = Knit.CreateSignal(),
		-- (state) — flow state transition (Waiting, Countdown, ...)
		FlowStateChanged = Knit.CreateSignal(),
		-- (payload) — countdown tick for the lobby UI
		Countdown = Knit.CreateSignal(),
		-- (roster) — session member list changed
		RosterChanged = Knit.CreateSignal(),
		-- (snapshot) — per-player session view changed
		SessionChanged = Knit.CreateSignal(),
		-- (payload { state }) — party is being relocated to a fresh server
		-- because a run is already live here ("relocating" | "failed")
		Relocating = Knit.CreateSignal(),
	},
})

-- Session lifecycle — Lobby (idle) to Waiting (party forming),
-- then Countdown to Story to Day1 reveal to InGame.
export type FlowState = "Lobby" | "Waiting" | "Countdown" | "Story" | "Day1" | "InGame"

-- The queued party run — its members, timing, and routing state.
type Session = {
	queueId: string,
	partyId: string,
	state: FlowState,
	host: Player,
	players: { [Player]: boolean },
	memberOrder: { Player },
	capacity: number,
	endsAt: number,
	duration: number,
	relocating: boolean,
	timerThread: thread?,
	routing: boolean,
}

-- | Configuration | --
-- Lobby-to-game flow timing — shared Constants values with fallbacks.
local COUNTDOWN_SECONDS = Constants.MATCH_COUNTDOWN_SECONDS or 5
local STORY_FADE_SECONDS = Constants.MATCH_STORY_FADE_SECONDS or 1.2
local STORY_HOLD_SECONDS = Constants.MATCH_STORY_HOLD_SECONDS or 5
local DAY1_HOLD_SECONDS = Constants.MATCH_DAY1_HOLD_SECONDS or 2
local RELOCATE_ALERT_SECONDS = Constants.RELOCATE_ALERT_SECONDS or 4
-- Party size limits plus the remote request rate limit.
local MIN_PARTY = Constants.PARTY_MIN_PLAYERS or 1
local MAX_PARTY = Constants.PARTY_MAX_PLAYERS or 5
local REQUEST_COOLDOWN = Constants.PARTY_REQUEST_COOLDOWN or 0.35

-- | State Management | --
-- KnitStart-resolved sibling service handles — spawn, time, run state, session routing.
local spawnService: any = nil
local timeService: any = nil
local runStateService: any = nil
local sessionRoutingService: any = nil
-- Session lookup indexes — by member, by queue pad — plus the request rate limit.
local sessionsByPlayer: { [Player]: Session } = {}
local sessionsByQueue: { [string]: Session } = {}
local lastRequestAt: { [Player]: number } = {}

-- // FUNCTIONS // --

-- | Session Snapshots | --
--[[
    @summary  Whether a value is one of Constants.PARTY_QUEUE_IDS.
    @param    queueId  any
    @returns  boolean
]]
local function isQueueId(queueId: any): boolean
	if typeof(queueId) ~= "string" then
		return false
	end
	for _, allowed in ipairs(Constants.PARTY_QUEUE_IDS or {}) do
		if queueId == allowed then
			return true
		end
	end
	return false
end

--[[
    @summary  Workspace:GetServerTimeNow shorthand for timer math.
    @returns  number
]]
local function getServerNow(): number
	return workspace:GetServerTimeNow()
end

--[[
    @summary  Build the member roster array (userId, display name,
              username, isHost) in join order.
    @param    session  Session
    @returns  { { userId: number, name: string, username: string, isHost: boolean } }
]]
local function rosterFor(session: Session): { { userId: number, name: string, username: string, isHost: boolean } }
	local roster = {}
	for _, player in ipairs(session.memberOrder) do
		if session.players[player] and player.Parent == Players then
			table.insert(roster, {
				userId = player.UserId,
				name = player.DisplayName,
				username = player.Name,
				isHost = player == session.host,
			})
		end
	end
	return roster
end

--[[
    @summary  Build the per-viewer session snapshot sent over
              SessionChanged (state, capacity, roster, timer, isHost).
    @param    session  Session
    @param    viewer   Player
    @returns  { [string]: any }
]]
local function snapshotFor(session: Session, viewer: Player): { [string]: any }
	return {
		state = session.state,
		queueId = session.queueId,
		partyId = session.partyId,
		hostUserId = session.host.UserId,
		isHost = session.host == viewer,
		capacity = session.capacity,
		roster = rosterFor(session),
		endsAt = session.endsAt,
		duration = session.duration,
	}
end

--[[
    @summary  Fire a Knit signal to every connected session member.
    @param    session  Session
    @param    signal   Knit signal
    @param    ...      forwarded payload
]]
local function fireToSession(session: Session, signal, ...)
	for player in pairs(session.players) do
		if player.Parent == Players then
			signal:Fire(player, ...)
		end
	end
end

--[[
    @summary  Push RosterChanged + SessionChanged to every member.
    @param    session  Session
]]
local function broadcastSession(session: Session)
	local roster = rosterFor(session)
	for player in pairs(session.players) do
		if player.Parent == Players then
			MatchFlowService.Client.RosterChanged:Fire(player, roster)
			MatchFlowService.Client.SessionChanged:Fire(player, snapshotFor(session, player))
		end
	end
end

--[[
    @summary  Per-player REQUEST_COOLDOWN gate for client remotes.
    @param    player  Player
    @returns  boolean  -- true when the request should be dropped
]]
local function rateLimited(player: Player): boolean
	local now = os.clock()
	local previous = lastRequestAt[player] or 0
	if now - previous < REQUEST_COOLDOWN then
		return true
	end
	lastRequestAt[player] = now
	return false
end

-- | Queue Lifecycle | --
--[[
    @summary  Cancel the session's countdown timer thread if running.
    @param    session  Session
]]
local function cancelTimer(session: Session)
	if session.timerThread then
		pcall(task.cancel, session.timerThread)
		session.timerThread = nil
	end
end

--[[
    @summary  Set the session flow state and broadcast it plus fresh
              snapshots to all members.
    @param    session  Session
    @param    state    FlowState
]]
local function setState(session: Session, state: FlowState)
	session.state = state
	fireToSession(session, MatchFlowService.Client.FlowStateChanged, state)
	broadcastSession(session)
end

--[[
    @summary  Pick the next connected member in join order as host.
    @param    session  Session
    @returns  Player?  -- nil when the session is empty
]]
local function selectNextHost(session: Session): Player?
	for _, candidate in ipairs(session.memberOrder) do
		if session.players[candidate] and candidate.Parent == Players then
			return candidate
		end
	end
	return nil
end

--[[
    @summary  Remove a player from their session — dissolves an empty
              session, migrates host, optionally returns the player to
              the lobby queue.
    @param    player         Player
    @param    returnToLobby  boolean?
]]
local function removePlayerFromSession(player: Player, returnToLobby: boolean?)
	local session = sessionsByPlayer[player]
	if not session then
		return
	end
	sessionsByPlayer[player] = nil
	session.players[player] = nil
	if not next(session.players) then
		cancelTimer(session)
		sessionsByQueue[session.queueId] = nil
	else
		if session.host == player then
			session.host = selectNextHost(session) :: Player
		end
		for i, member in ipairs(session.memberOrder) do
			if member == player then
				table.remove(session.memberOrder, i)
				break
			end
		end
		broadcastSession(session)
	end
	if player.Parent == Players then
		MatchFlowService.Client.FlowStateChanged:Fire(player, "Lobby")
		MatchFlowService.Client.SessionChanged:Fire(player, { state = "Lobby" })
		if returnToLobby and spawnService then
			spawnService:ReturnToLobby(player)
		end
	end
end

--[[
    @summary  Connected member list for starting a run.
    @param    session  Session
    @returns  { Player }
]]
local function participantsFor(session: Session): { Player }
	local participants = {}
	for _, player in ipairs(session.memberOrder) do
		if session.players[player] and player.Parent == Players then
			table.insert(participants, player)
		end
	end
	return participants
end

-- | Run Start | --
--[[
    @summary  Hand participants to RunStateService:StartRun; on failure
              restores the session to Countdown.
    @param    participants  { Player }
    @param    metadata      { [string]: any }
    @param    session       Session?
    @returns  boolean
]]
local function startRun(participants: { Player }, metadata: { [string]: any }, session: Session?): boolean
	-- Single-place servers host one shared run map — one live run per server.
	-- server, since StartRun would force-clean an active run.  When a run
	-- is live, relocate the whole session to a fresh reserved server of
	-- this same place so they can play without waiting.  If the live run
	-- ends during the alert window, they simply start here instead.
	if runStateService and runStateService:GetPhase() ~= "Lobby" then
		if not session or session.state ~= "Story" then
			return false
		end
		session.relocating = true
		fireToSession(session, MatchFlowService.Client.Relocating, { state = "relocating" })
		task.delay(RELOCATE_ALERT_SECONDS, function()
			if session.state ~= "Story" then
				return
			end
			if not runStateService or runStateService:GetPhase() == "Lobby" then
				session.routing = false
				session.relocating = false
				startRun(participantsFor(session), metadata, session)
				return
			end
			local moved = sessionRoutingService
				and sessionRoutingService:RelocateParty(session.partyId, participantsFor(session))
			if not moved then
				-- Teleport refused (e.g. Studio playtests) — bounce back
				-- Waiting first so the failure alert lands after the UI reset.
				session.routing = false
				session.relocating = false
				setState(session, "Waiting")
				fireToSession(session, MatchFlowService.Client.Relocating, { state = "failed" })
			end
			-- On success Roblox removes the players — PlayerRemoving
			-- dissolves the session.  Per-player teleport failures surface
			-- via TeleportInitFailed -> PartyTeleportFailed, which bounces
			-- the remaining members back to Waiting.
		end)
		return true
	end
	local startedRunId = runStateService and runStateService:StartRun(participants, metadata) or nil
	if not startedRunId then
		warn("[MatchFlowService] startRun failed: RunStateService:StartRun returned nil")
		if session then
			session.routing = false
			setState(session, "Countdown")
		end
		return false
	end

	if session then
		for _, player in ipairs(participants) do
			sessionsByPlayer[player] = session
		end
	end
	if spawnService then
		spawnService:SpawnParty(participants)
	end
	if timeService then
		timeService:StartMatch()
	end

	if session then
		setState(session, "Day1")
	else
		for _, player in ipairs(participants) do
			MatchFlowService.Client.FlowStateChanged:Fire(player, "Day1")
		end
	end
	task.delay(DAY1_HOLD_SECONDS, function()
		if not runStateService or not runStateService:IsCurrentRun(startedRunId) then
			return
		end
		if session then
			setState(session, "InGame")
		else
			for _, player in ipairs(participants) do
				if player.Parent == Players and runStateService:IsMember(player) then
					MatchFlowService.Client.FlowStateChanged:Fire(player, "InGame")
				end
			end
		end
	end)
	return true
end

--[[
    @summary  Move a Countdown session into Story, then route players
              into the run after the story fade+hold delay.
    @param    session  Session
]]
local function beginStory(session: Session)
	if session.state ~= "Countdown" then
		return
	end
	cancelTimer(session)
	setState(session, "Story")
	task.delay(STORY_FADE_SECONDS + STORY_HOLD_SECONDS, function()
		if (session.state :: string) ~= "Story" or session.routing then
			return
		end
		local participants = participantsFor(session)
		if #participants == 0 then
			return
		end
		session.routing = true
		local accepted = sessionRoutingService
			and sessionRoutingService:RouteParty(session.partyId, session.host.UserId, participants)
		if not accepted then
			warn("[MatchFlowService] beginStory failed: RouteParty returned false")
			session.routing = false
			setState(session, "Countdown")
		end
	end)
end

--[[
    @summary  (Re)schedule the countdown thread to call beginStory at
              session.endsAt.
    @param    session  Session
]]
local function scheduleTimer(session: Session)
	cancelTimer(session)
	session.timerThread = task.delay(math.max(0, session.endsAt - getServerNow()), function()
		session.timerThread = nil
		beginStory(session)
	end)
end

--[[
    @summary  Shorten a running countdown to newSeconds (never
              lengthens); reschedules and rebroadcasts.
    @param    session     Session
    @param    newSeconds  number
]]
local function fastForwardTimer(session: Session, newSeconds: number)
	if session.state ~= "Countdown" then return end
	local currentLeft = session.endsAt - getServerNow()
	if currentLeft > newSeconds then
		session.endsAt = getServerNow() + newSeconds
		session.duration = newSeconds
		scheduleTimer(session)
		fireToSession(session, MatchFlowService.Client.Countdown, {
			endsAt = session.endsAt,
			duration = session.duration,
		})
		broadcastSession(session)
	end
end

--[[
    @summary  Add a player to a teleporter queue, creating the session if needed.
    @desc     If the player is already in a session their client is resynced
              and the call returns false. Joining a Countdown session when
              the roster reaches capacity fast-forwards its timer.
    @param    player   Player
    @param    queueId  string  -- "Teleporter1" | "Teleporter2" | "Teleporter3"
    @returns  boolean  -- false when already spawned or session is full/closed
]]
function MatchFlowService:EnterWaiting(player: Player, queueId: string): boolean
	if not player or player.Parent ~= Players or not isQueueId(queueId) then
		return false
	end
	local existing = sessionsByPlayer[player]
	if existing then
		MatchFlowService.Client.FlowStateChanged:Fire(player, existing.state)
		MatchFlowService.Client.SessionChanged:Fire(player, snapshotFor(existing, player))
		MatchFlowService.Client.RosterChanged:Fire(player, rosterFor(existing))
		return false
	end
	if spawnService and spawnService:IsPlayerSpawned(player) then
		return false
	end

	local session = sessionsByQueue[queueId]
	if session then
		if session.state ~= "Countdown" or #rosterFor(session) >= session.capacity then
			return false
		end
		session.players[player] = true
		table.insert(session.memberOrder, player)
		sessionsByPlayer[player] = session
		
		if #rosterFor(session) >= session.capacity then
			fastForwardTimer(session, Constants.MATCH_FASTFORWARD_SECONDS or 3)
		end
	else
		session = {
			queueId = queueId,
			partyId = HttpService:GenerateGUID(false),
			state = "Waiting",
			host = player,
			players = { [player] = true },
			memberOrder = { player },
			capacity = MAX_PARTY,
			endsAt = 0,
			duration = 0,
			timerThread = nil,
			routing = false,
			relocating = false,
		}
		sessionsByQueue[queueId] = session
		sessionsByPlayer[player] = session
	end
	MatchFlowService.Client.FlowStateChanged:Fire(player, session.state)
	broadcastSession(session)
	return true
end

--[[
    @summary  Returns the queue flow state for a player.
    @param    player  Player
    @returns  FlowState  -- "Lobby" when the player is in no session
]]
function MatchFlowService:GetState(player: Player): FlowState
	local session = sessionsByPlayer[player]
	return if session then session.state else "Lobby"
end

--[[
    @summary  Client-facing remote returning the player's session snapshot.
    @param    player  Player
    @returns  table  -- session snapshot, or { state = "Lobby" }
]]
function MatchFlowService.Client:GetSnapshot(player: Player): { [string]: any }
	local session = sessionsByPlayer[player]
	return if session then snapshotFor(session, player) else { state = "Lobby" }
end

-- // INITIALIZATION // --

--[[
    @summary  Knit lifecycle init — defensively creates the Client
              signals via KnitComm when this Knit build hasn't
              converted the marker fields yet.
]]
function MatchFlowService:KnitInit()
	-- Preserve compatibility with this project Knit build when signal markers.
	-- have not yet been converted during service construction.
	local comm = self.KnitComm
	if typeof(self.Client.RequestStart) ~= "table" then
		self.Client.RequestStart = comm:CreateSignal("RequestStart", false)
		self.Client.RequestLeave = comm:CreateSignal("RequestLeave", false)
		self.Client.RequestSetCapacity = comm:CreateSignal("RequestSetCapacity", false)
		self.Client.FlowStateChanged = comm:CreateSignal("FlowStateChanged", false)
		self.Client.Countdown = comm:CreateSignal("Countdown", false)
		self.Client.RosterChanged = comm:CreateSignal("RosterChanged", false)
		self.Client.SessionChanged = comm:CreateSignal("SessionChanged", false)
		self.Client.Relocating = comm:CreateSignal("Relocating", false)
	end
end

--[[
    @summary  Knit lifecycle start — resolves services and wires the
              RequestSetCapacity / RequestStart / RequestLeave remotes.
]]
function MatchFlowService:KnitStart()
	spawnService = Knit.GetService("SpawnService")
	timeService = Knit.GetService("TimeService")
	runStateService = Knit.GetService("RunStateService")
	sessionRoutingService = Knit.GetService("SessionRoutingService")

	self.Client.RequestSetCapacity:Connect(function(player: Player, requested: any)
		if rateLimited(player) or typeof(requested) ~= "number" then
			return
		end
		local session = sessionsByPlayer[player]
		local capacity = math.floor(requested)
		-- Only allow capacity changes during setup (Waiting); once the lobby is open
		-- (Countdown), the team size is locked so no one can resize after teammates join.
		if not session or session.host ~= player or session.state ~= "Waiting"
			or capacity < MIN_PARTY or capacity > MAX_PARTY or capacity < #rosterFor(session)
		then
			return
		end
		session.capacity = capacity
		broadcastSession(session)
	end)

	self.Client.RequestLeave:Connect(function(player: Player)
		if not rateLimited(player) then
			removePlayerFromSession(player, true)
		end
	end)

	self.Client.RequestStart:Connect(function(player: Player)
		if rateLimited(player) then
			return
		end
		local session = sessionsByPlayer[player]
		if not session or session.host ~= player or session.routing then
			return
		end
		local count = #rosterFor(session)
		if count < MIN_PARTY or count > session.capacity then
			return
		end
		
		if session.state == "Waiting" then
			session.state = "Countdown"
			session.endsAt = getServerNow() + COUNTDOWN_SECONDS
			session.duration = COUNTDOWN_SECONDS
			scheduleTimer(session)
			fireToSession(session, MatchFlowService.Client.FlowStateChanged, "Countdown")
			fireToSession(session, MatchFlowService.Client.Countdown, {
				endsAt = session.endsAt,
				duration = session.duration,
			})
			broadcastSession(session)
			
			if #rosterFor(session) >= session.capacity then
				fastForwardTimer(session, Constants.MATCH_FASTFORWARD_SECONDS or 3)
			end
		elseif session.state == "Countdown" then
			fastForwardTimer(session, Constants.MATCH_FASTFORWARD_SECONDS or 3)
		end
	end)

	sessionRoutingService.LocalPartyReady:Connect(function(participants, metadata)
		local session = sessionsByQueue[metadata.queueId or ""]
		if not session then
			for _, candidate in pairs(sessionsByQueue) do
				if candidate.partyId == metadata.partyId then
					session = candidate
					break
				end
			end
		end
		startRun(participants, metadata, session)
	end)

	sessionRoutingService.DestinationReady:Connect(function(participants, metadata)
		startRun(participants, metadata, nil)
	end)

	sessionRoutingService.PartyTeleportFailed:Connect(function(partyId)
		for _, session in pairs(sessionsByQueue) do
			if session.partyId == partyId and session.state == "Story" then
				local wasRelocating = session.relocating
				session.routing = false
				session.relocating = false
				setState(session, "Waiting")
				-- Only failed relocations show the alert — the profile-timeout.
				-- path never showed one, so flashing it there would confuse.
				if wasRelocating then
					fireToSession(session, MatchFlowService.Client.Relocating, { state = "failed" })
				end
				break
			end
		end
	end)

	runStateService.RunCleaned:Connect(function()
		local unique = {}
		for _, session in pairs(sessionsByQueue) do
			if not unique[session] then
				unique[session] = true
				cancelTimer(session)
			end
		end
		sessionsByPlayer = {}
		sessionsByQueue = {}
		for _, player in ipairs(Players:GetPlayers()) do
			MatchFlowService.Client.FlowStateChanged:Fire(player, "Lobby")
			MatchFlowService.Client.SessionChanged:Fire(player, { state = "Lobby" })
		end
	end)
end

Players.PlayerRemoving:Connect(function(player)
	lastRequestAt[player] = nil
	removePlayerFromSession(player, false)
end)

return MatchFlowService
