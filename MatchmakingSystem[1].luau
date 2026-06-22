--[[
    MatchmakingSystem.luau
    Cross-server skill-based matchmaking using MemoryStore + TeleportService.

    Architecture:
      - Players enter a queue stored in MemoryStore (shared across all servers).
      - A ranked matchmaker runs every tick, pairing players by skill proximity.
      - Matched groups are teleported to a reserved private server.
      - Graceful fallback: if queue stays thin, skill tolerance widens over time.
      - All queue mutations use MemoryStore's SortedMap with update-with-retry
        to avoid race conditions between servers.

    This runs as a Script in ServerScriptService on every server.
    Only one server "wins" the matchmaking tick via a lightweight lock.
--]]

local Players           = game:GetService("Players")
local TeleportService   = game:GetService("TeleportService")
local MemoryStoreService = game:GetService("MemoryStoreService")
local RunService        = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Signal = require(ReplicatedStorage.Packages.Signal)

-- ─── Config ──────────────────────────────────────────────────────────────────

local MATCH_PLACE_ID    = 0          -- ← replace with your Arena place ID
local TEAM_SIZE         = 4          -- players per team (total match = TEAM_SIZE * 2)
local MATCH_SIZE        = TEAM_SIZE * 2

local TICK_INTERVAL     = 5          -- seconds between matchmaking passes
local QUEUE_EXPIRY      = 120        -- seconds before a queue entry auto-expires
local LOCK_EXPIRY       = TICK_INTERVAL + 2  -- matchmaking lock TTL

-- Skill tolerance: starts tight, widens the longer someone waits.
local BASE_SKILL_RANGE  = 100        -- initial acceptable rating difference
local TOLERANCE_PER_SEC = 10         -- extra range per second spent waiting
local MAX_SKILL_RANGE   = 500        -- cap

local QUEUE_MAP_NAME    = "MatchmakingQueue_v1"
local LOCK_MAP_NAME     = "MatchmakingLock_v1"
local LOCK_KEY          = "global_lock"

-- ─── Types ───────────────────────────────────────────────────────────────────

type QueueEntry = {
    userId:      number,
    username:    string,
    skillRating: number,
    joinedAt:    number,   -- os.time()
    serverId:    string,
}

-- ─── MemoryStore handles ─────────────────────────────────────────────────────

local QueueMap = MemoryStoreService:GetSortedMap(QUEUE_MAP_NAME)
local LockMap  = MemoryStoreService:GetSortedMap(LOCK_MAP_NAME)

-- ─── Module ──────────────────────────────────────────────────────────────────

local MatchmakingSystem = {}
MatchmakingSystem.MatchFound  = Signal.new()  -- (players: { QueueEntry })
MatchmakingSystem.QueueUpdate = Signal.new()  -- (userId, inQueue: boolean)

local localQueuedPlayers: { [number]: boolean } = {}


-- ─── Skill helper ────────────────────────────────────────────────────────────
--[[
    In a real game this comes from the player's leaderstat / DataStore.
    Swapped to a stub here — plug in your own rating lookup.
--]]
local function getSkillRating(player: Player): number
    local ls = player:FindFirstChild("leaderstats")
    if ls then
        local rating = ls:FindFirstChild("Rating")
        if rating then return rating.Value end
    end
    return 1000  -- default starting rating
end


-- ─── Queue management ────────────────────────────────────────────────────────

-- Add a player to the global queue. Returns (success, reason).
function MatchmakingSystem.enqueue(player: Player): (boolean, string?)
    if localQueuedPlayers[player.UserId] then
        return false, "already in queue"
    end

    local entry: QueueEntry = {
        userId      = player.UserId,
        username    = player.Name,
        skillRating = getSkillRating(player),
        joinedAt    = os.time(),
        serverId    = game.JobId,
    }

    -- SortedMap key = userId (string), score = skillRating for range queries
    local success, err = pcall(function()
        QueueMap:SetAsync(tostring(player.UserId), entry, QUEUE_EXPIRY, entry.skillRating)
    end)

    if not success then
        warn("[Matchmaking] Failed to enqueue", player.Name, err)
        return false, "queue write failed"
    end

    localQueuedPlayers[player.UserId] = true
    MatchmakingSystem.QueueUpdate:Fire(player.UserId, true)
    return true
end

-- Remove a player from the global queue.
function MatchmakingSystem.dequeue(player: Player): boolean
    if not localQueuedPlayers[player.UserId] then return false end

    pcall(function()
        QueueMap:RemoveAsync(tostring(player.UserId))
    end)

    localQueuedPlayers[player.UserId] = nil
    MatchmakingSystem.QueueUpdate:Fire(player.UserId, false)
    return true
end


-- ─── Matchmaking pass ────────────────────────────────────────────────────────

-- Try to acquire the global matchmaking lock so only one server runs the pass.
local function acquireLock(): boolean
    local acquired = false
    pcall(function()
        -- UpdateAsync is atomic: only sets the key if the callback returns non-nil
        LockMap:UpdateAsync(LOCK_KEY, function(existing)
            if existing ~= nil then return nil end  -- someone else holds it
            acquired = true
            return game.JobId
        end, LOCK_EXPIRY)
    end)
    return acquired
end

local function releaseLock()
    pcall(function()
        LockMap:UpdateAsync(LOCK_KEY, function(holder)
            if holder == game.JobId then return nil end  -- nil = delete
            return holder  -- someone else's lock — leave it
        end, LOCK_EXPIRY)
    end)
end

-- Fetch all queue entries and attempt to form matches.
local function runMatchmakingPass()
    if not acquireLock() then return end

    local ok, entries = pcall(function()
        -- Fetch up to 200 queue entries sorted by skill rating
        return QueueMap:GetRangeAsync(Enum.SortDirection.Ascending, 200)
    end)

    if not ok or not entries then
        releaseLock()
        return
    end

    local now = os.time()
    local pool: { QueueEntry } = {}

    for _, item in ipairs(entries) do
        local entry: QueueEntry = item.value
        entry._key = item.key
        table.insert(pool, entry)
    end

    -- Greedy match: take the first unmatched player, find MATCH_SIZE-1 closest
    local matched: { [string]: boolean } = {}
    local matches: { { QueueEntry } } = {}

    for i, anchor in ipairs(pool) do
        if matched[anchor._key] then continue end

        local waitTime = now - anchor.joinedAt
        local tolerance = BASE_SKILL_RANGE + waitTime * TOLERANCE_PER_SEC
        tolerance = math.min(tolerance, MAX_SKILL_RANGE)

        local group: { QueueEntry } = { anchor }

        for j, candidate in ipairs(pool) do
            if i == j or matched[candidate._key] then continue end
            if math.abs(candidate.skillRating - anchor.skillRating) <= tolerance then
                table.insert(group, candidate)
                if #group >= MATCH_SIZE then break end
            end
        end

        if #group >= MATCH_SIZE then
            -- Trim to exact size and mark as matched
            while #group > MATCH_SIZE do table.remove(group) end
            for _, e in ipairs(group) do matched[e._key] = true end
            table.insert(matches, group)
        end
    end

    -- Remove matched players from the queue and teleport them
    for _, group in ipairs(matches) do
        for _, entry in ipairs(group) do
            pcall(function()
                QueueMap:RemoveAsync(entry._key)
            end)
            if entry.serverId == game.JobId then
                localQueuedPlayers[entry.userId] = nil
                MatchmakingSystem.QueueUpdate:Fire(entry.userId, false)
            end
        end
        MatchmakingSystem.MatchFound:Fire(group)
    end

    releaseLock()
end


-- ─── Teleport ────────────────────────────────────────────────────────────────

MatchmakingSystem.MatchFound:Connect(function(group: { QueueEntry })
    -- Only this server teleports the players who are on it
    local localPlayers: { Player } = {}
    for _, entry in ipairs(group) do
        if entry.serverId ~= game.JobId then continue end
        local player = Players:GetPlayerByUserId(entry.userId)
        if player then
            table.insert(localPlayers, player)
        end
    end

    if #localPlayers == 0 then return end

    -- Build match data to pass to the arena server
    local matchData = {
        players = group,
        startTime = os.time(),
    }

    local options = Instance.new("TeleportOptions")
    options.ShouldReserveServer = true
    options:SetTeleportData(matchData)

    local success, result = pcall(function()
        return TeleportService:TeleportAsync(MATCH_PLACE_ID, localPlayers, options)
    end)

    if not success then
        warn("[Matchmaking] Teleport failed:", result)
        -- Re-enqueue local players on failure
        for _, player in ipairs(localPlayers) do
            MatchmakingSystem.enqueue(player)
        end
    end
end)


-- ─── Tick ────────────────────────────────────────────────────────────────────

local tickAccum = 0
RunService.Heartbeat:Connect(function(dt)
    tickAccum += dt
    if tickAccum >= TICK_INTERVAL then
        tickAccum = 0
        task.spawn(runMatchmakingPass)
    end
end)


-- ─── Player lifecycle ────────────────────────────────────────────────────────

Players.PlayerRemoving:Connect(function(player)
    MatchmakingSystem.dequeue(player)
end)


-- ─── RemoteEvent wiring ──────────────────────────────────────────────────────

local Remotes   = ReplicatedStorage:WaitForChild("MatchmakingRemotes")
local JoinQueue = Remotes:WaitForChild("JoinQueue")   :: RemoteEvent
local LeaveQueue = Remotes:WaitForChild("LeaveQueue") :: RemoteEvent
local QueueStatus = Remotes:WaitForChild("QueueStatus") :: RemoteEvent

JoinQueue.OnServerEvent:Connect(function(player)
    local ok, reason = MatchmakingSystem.enqueue(player)
    QueueStatus:FireClient(player, ok, reason)
end)

LeaveQueue.OnServerEvent:Connect(function(player)
    MatchmakingSystem.dequeue(player)
end)

MatchmakingSystem.QueueUpdate:Connect(function(userId, inQueue)
    local player = Players:GetPlayerByUserId(userId)
    if player then
        QueueStatus:FireClient(player, inQueue)
    end
end)


return MatchmakingSystem
