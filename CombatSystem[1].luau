--[[
    CombatSystem.luau
    Server-side combat manager.

    Architecture:
      - All state transitions are validated server-side.
      - Clients send requests; the server decides if they're legal.
      - Hitboxes are owned and resolved by the server only.
      - Signals notify other systems (UI, animations, audio) without tight coupling.

    States: Idle → Windup → Active → Recovery → (Stunned at any point from incoming hit)
--]]

local Players        = game:GetService("Players")
local RunService     = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Signal = require(ReplicatedStorage.Packages.Signal)  -- any signal library works

-- ─── Constants ───────────────────────────────────────────────────────────────

local HITBOX_SIZE     = Vector3.new(5, 5, 4)   -- studs in front of the character
local WINDUP_DURATION = 0.3                     -- seconds before the hit window opens
local ACTIVE_DURATION = 0.15                    -- seconds the hitbox is live
local RECOVERY_DURATION = 0.45                  -- seconds before another attack is legal
local STUN_DURATION   = 0.6                     -- seconds a hit target is locked out
local BASE_DAMAGE     = 18

-- ─── State enum ──────────────────────────────────────────────────────────────

local State = {
    Idle     = "Idle",
    Windup   = "Windup",
    Active   = "Active",
    Recovery = "Recovery",
    Stunned  = "Stunned",
}

-- Legal transitions: State → list of states it may move to
local VALID_TRANSITIONS = {
    [State.Idle]     = { State.Windup },
    [State.Windup]   = { State.Active, State.Idle },   -- Idle = cancelled
    [State.Active]   = { State.Recovery },
    [State.Recovery] = { State.Idle, State.Stunned },
    [State.Stunned]  = { State.Idle },
}

-- ─── Module ──────────────────────────────────────────────────────────────────

local CombatSystem = {}
CombatSystem.__index = CombatSystem

-- Signals other systems can subscribe to
CombatSystem.StateChanged = Signal.new()   -- (player, newState)
CombatSystem.HitLanded    = Signal.new()   -- (attacker, victim, damage)

-- Per-player state table  { [userId] = State }
local playerStates: { [number]: string } = {}


-- ─── Helpers ─────────────────────────────────────────────────────────────────

local function getState(player: Player): string
    return playerStates[player.UserId] or State.Idle
end

local function isValidTransition(from: string, to: string): boolean
    local allowed = VALID_TRANSITIONS[from]
    if not allowed then return false end
    for _, v in ipairs(allowed) do
        if v == to then return true end
    end
    return false
end

-- Apply a state transition. Returns (success, reason).
local function transition(player: Player, toState: string): (boolean, string?)
    local current = getState(player)
    if not isValidTransition(current, toState) then
        return false, ("illegal transition: %s → %s"):format(current, toState)
    end
    playerStates[player.UserId] = toState
    CombatSystem.StateChanged:Fire(player, toState)
    return true
end

-- Resolve a server-side hitbox and deal damage to valid targets.
local function resolveHitbox(attacker: Player): { Player }
    local character = attacker.Character
    if not character then return {} end

    local root = character:FindFirstChild("HumanoidRootPart") :: BasePart
    if not root then return {} end

    local hitboxCFrame = root.CFrame * CFrame.new(0, 0, -(HITBOX_SIZE.Z / 2 + 1))
    local hitParts = workspace:GetPartBoundsInBox(hitboxCFrame, HITBOX_SIZE)

    local hit: { Player } = {}
    local alreadyHit: { [Player]: boolean } = {}

    for _, part in ipairs(hitParts) do
        local model = part:FindFirstAncestorOfClass("Model")
        if not model then continue end

        local humanoid = model:FindFirstChildOfClass("Humanoid") :: Humanoid
        if not humanoid or humanoid.Health <= 0 then continue end

        local victim = Players:GetPlayerFromCharacter(model)
        if not victim or victim == attacker or alreadyHit[victim] then continue end

        alreadyHit[victim] = true
        humanoid:TakeDamage(BASE_DAMAGE)
        table.insert(hit, victim)
        CombatSystem.HitLanded:Fire(attacker, victim, BASE_DAMAGE)

        -- Stun the victim
        task.spawn(function()
            transition(victim, State.Stunned)
            task.wait(STUN_DURATION)
            -- Only clear stun if still stunned (another hit may have extended it)
            if getState(victim) == State.Stunned then
                transition(victim, State.Idle)
            end
        end)
    end

    return hit
end


-- ─── Public API ──────────────────────────────────────────────────────────────

-- Called when a client requests to attack. Returns (success, reason).
function CombatSystem.requestAttack(player: Player): (boolean, string?)
    local ok, reason = transition(player, State.Windup)
    if not ok then return false, reason end

    task.spawn(function()
        -- Windup — wait before the hit window opens
        task.wait(WINDUP_DURATION)
        if getState(player) ~= State.Windup then return end  -- cancelled

        -- Active — hit window is live; resolve hitbox immediately on server
        transition(player, State.Active)
        resolveHitbox(player)

        task.wait(ACTIVE_DURATION)
        if getState(player) ~= State.Active then return end

        -- Recovery — locked out from attacking again
        transition(player, State.Recovery)

        task.wait(RECOVERY_DURATION)
        if getState(player) ~= State.Recovery then return end

        transition(player, State.Idle)
    end)

    return true
end

-- Force a player back to Idle (e.g. on respawn or round reset).
function CombatSystem.reset(player: Player)
    playerStates[player.UserId] = State.Idle
    CombatSystem.StateChanged:Fire(player, State.Idle)
end

function CombatSystem.getState(player: Player): string
    return getState(player)
end


-- ─── Lifecycle ───────────────────────────────────────────────────────────────

Players.PlayerRemoving:Connect(function(player)
    playerStates[player.UserId] = nil
end)


-- ─── RemoteEvent wiring ──────────────────────────────────────────────────────
-- Wire up via a RemoteEvent in ReplicatedStorage.

local AttackRemote = ReplicatedStorage:WaitForChild("AttackRequest") :: RemoteEvent

AttackRemote.OnServerEvent:Connect(function(player: Player)
    local ok, reason = CombatSystem.requestAttack(player)
    if not ok then
        -- Optionally notify the client the request was rejected
        warn(("[Combat] Rejected attack from %s: %s"):format(player.Name, reason or "unknown"))
    end
end)


return CombatSystem
