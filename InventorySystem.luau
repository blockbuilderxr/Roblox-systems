--[[
    InventorySystem.luau
    Server-side inventory and item management.

    Architecture:
      - Session-locked profiles prevent duplicate saves during server overlap.
      - Items are defined as attribute tables (no hardcoded if/elseif chains).
      - The client never writes inventory data — it only receives replicated state.
      - Equip/unequip is validated server-side before any visual change fires.

    Integrates with ProfileService (or swap for DataStore2 — same interface below).
--]]

local Players           = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService        = game:GetService("RunService")

local Signal       = require(ReplicatedStorage.Packages.Signal)
local ProfileService = require(ReplicatedStorage.Packages.ProfileService)

-- ─── Item Registry ───────────────────────────────────────────────────────────
--[[
    Define all items here. No logic lives in the item table — items are
    data only. Systems (combat, stats) read item attributes and act on them.
--]]

type ItemDef = {
    id:          string,
    displayName: string,
    category:    "Weapon" | "Consumable" | "Armor",
    stackable:   boolean,
    maxStack:    number,
    attributes:  { [string]: any },
}

local ITEM_REGISTRY: { [string]: ItemDef } = {
    iron_sword = {
        id = "iron_sword",
        displayName = "Iron Sword",
        category = "Weapon",
        stackable = false,
        maxStack = 1,
        attributes = {
            damage       = 20,
            attackSpeed  = 1.0,
            range        = 5,
        },
    },
    health_potion = {
        id = "health_potion",
        displayName = "Health Potion",
        category = "Consumable",
        stackable = true,
        maxStack = 10,
        attributes = {
            healAmount = 50,
            cooldown   = 10,
        },
    },
    leather_chestplate = {
        id = "leather_chestplate",
        displayName = "Leather Chestplate",
        category = "Armor",
        stackable = false,
        maxStack = 1,
        attributes = {
            defense    = 8,
            slot       = "Chest",
        },
    },
}

-- ─── Profile Template ─────────────────────────────────────────────────────────

type InventorySlot = {
    itemId:   string,
    quantity: number,
}

type ProfileData = {
    inventory: { InventorySlot },   -- ordered list of slots
    equipped:  { [string]: string },-- slot name → item id  e.g. { Chest = "leather_chestplate" }
    gold:      number,
}

local PROFILE_TEMPLATE: ProfileData = {
    inventory = {},
    equipped  = {},
    gold      = 0,
}

local ProfileStore = ProfileService.GetProfileStore("PlayerInventory_v1", PROFILE_TEMPLATE)

-- ─── Module ──────────────────────────────────────────────────────────────────

local InventorySystem = {}
InventorySystem.__index = InventorySystem

InventorySystem.InventoryChanged = Signal.new()  -- (player, inventory)
InventorySystem.ItemEquipped     = Signal.new()  -- (player, slot, itemId)
InventorySystem.ItemUnequipped   = Signal.new()  -- (player, slot)

local profiles: { [number]: any } = {}   -- userId → Profile


-- ─── Internal helpers ────────────────────────────────────────────────────────

local function getProfile(player: Player)
    return profiles[player.UserId]
end

-- Find first slot containing itemId. Returns (slotIndex, slot) or nil.
local function findSlot(inventory: { InventorySlot }, itemId: string): (number?, InventorySlot?)
    for i, slot in ipairs(inventory) do
        if slot.itemId == itemId then
            return i, slot
        end
    end
    return nil, nil
end

-- Replicate the current inventory to the owning client.
local function replicateInventory(player: Player)
    local profile = getProfile(player)
    if not profile then return end
    InventorySystem.InventoryChanged:Fire(player, profile.Data.inventory)
    -- (wire this to a RemoteEvent to send to the client — see bottom of file)
end


-- ─── Public API ──────────────────────────────────────────────────────────────

-- Add items to a player's inventory. Returns (success, reason).
function InventorySystem.addItem(player: Player, itemId: string, quantity: number): (boolean, string?)
    quantity = quantity or 1
    local def = ITEM_REGISTRY[itemId]
    if not def then
        return false, ("unknown item: %s"):format(itemId)
    end

    local profile = getProfile(player)
    if not profile then return false, "profile not loaded" end

    local inventory = profile.Data.inventory

    if def.stackable then
        local _, existing = findSlot(inventory, itemId)
        if existing then
            local space = def.maxStack - existing.quantity
            local toAdd = math.min(quantity, space)
            existing.quantity += toAdd
            quantity -= toAdd
        end
        -- Any overflow goes into new stacks
        while quantity > 0 do
            local toAdd = math.min(quantity, def.maxStack)
            table.insert(inventory, { itemId = itemId, quantity = toAdd })
            quantity -= toAdd
        end
    else
        for _ = 1, quantity do
            table.insert(inventory, { itemId = itemId, quantity = 1 })
        end
    end

    replicateInventory(player)
    return true
end

-- Remove items. Returns (success, reason).
function InventorySystem.removeItem(player: Player, itemId: string, quantity: number): (boolean, string?)
    quantity = quantity or 1
    local profile = getProfile(player)
    if not profile then return false, "profile not loaded" end

    local inventory = profile.Data.inventory

    -- Count total available
    local total = 0
    for _, slot in ipairs(inventory) do
        if slot.itemId == itemId then total += slot.quantity end
    end

    if total < quantity then
        return false, ("not enough %s (have %d, need %d)"):format(itemId, total, quantity)
    end

    local remaining = quantity
    local toRemove = {}

    for i, slot in ipairs(inventory) do
        if slot.itemId == itemId and remaining > 0 then
            local take = math.min(slot.quantity, remaining)
            slot.quantity -= take
            remaining -= take
            if slot.quantity <= 0 then
                table.insert(toRemove, 1, i)  -- prepend so we remove back-to-front
            end
        end
    end

    for _, idx in ipairs(toRemove) do
        table.remove(inventory, idx)
    end

    replicateInventory(player)
    return true
end

-- Equip an item into its category slot. Returns (success, reason).
function InventorySystem.equipItem(player: Player, itemId: string): (boolean, string?)
    local def = ITEM_REGISTRY[itemId]
    if not def then return false, "unknown item" end

    local profile = getProfile(player)
    if not profile then return false, "profile not loaded" end

    local slotIndex = findSlot(profile.Data.inventory, itemId)
    if not slotIndex then return false, "item not in inventory" end

    if def.stackable then
        return false, "consumables cannot be equipped"
    end

    local slot = def.attributes.slot or def.category  -- e.g. "Chest", or "Weapon"
    profile.Data.equipped[slot] = itemId
    InventorySystem.ItemEquipped:Fire(player, slot, itemId)
    return true
end

-- Unequip a slot. Returns (success, reason).
function InventorySystem.unequipSlot(player: Player, slot: string): (boolean, string?)
    local profile = getProfile(player)
    if not profile then return false, "profile not loaded" end

    if not profile.Data.equipped[slot] then
        return false, ("slot %s is already empty"):format(slot)
    end

    local itemId = profile.Data.equipped[slot]
    profile.Data.equipped[slot] = nil
    InventorySystem.ItemUnequipped:Fire(player, slot)
    return true
end

function InventorySystem.getInventory(player: Player): { InventorySlot }?
    local profile = getProfile(player)
    if not profile then return nil end
    return profile.Data.inventory
end

function InventorySystem.getEquipped(player: Player): { [string]: string }?
    local profile = getProfile(player)
    if not profile then return nil end
    return profile.Data.equipped
end

function InventorySystem.getItemDef(itemId: string): ItemDef?
    return ITEM_REGISTRY[itemId]
end


-- ─── Lifecycle ───────────────────────────────────────────────────────────────

local function onPlayerAdded(player: Player)
    local profile = ProfileStore:LoadProfileAsync("Player_" .. player.UserId)

    if not profile then
        -- ProfileService couldn't load — kick the player to avoid data loss
        player:Kick("Failed to load your data. Please rejoin.")
        return
    end

    -- Session-lock: if this profile is already loaded elsewhere, kick
    profile:AddUserId(player.UserId)
    profile:Reconcile()  -- fill in missing keys from template

    profile:ListenToRelease(function()
        profiles[player.UserId] = nil
        player:Kick("Your session was released. Please rejoin.")
    end)

    if player.Parent == Players then
        profiles[player.UserId] = profile
        replicateInventory(player)
    else
        -- Player left before profile loaded
        profile:Release()
    end
end

local function onPlayerRemoving(player: Player)
    local profile = profiles[player.UserId]
    if profile then
        profile:Release()
        profiles[player.UserId] = nil
    end
end

Players.PlayerAdded:Connect(onPlayerAdded)
Players.PlayerRemoving:Connect(onPlayerRemoving)

-- Handle players who joined before this script ran (e.g. during Studio testing)
for _, player in ipairs(Players:GetPlayers()) do
    task.spawn(onPlayerAdded, player)
end


-- ─── RemoteEvent wiring ──────────────────────────────────────────────────────

local Remotes = ReplicatedStorage:WaitForChild("InventoryRemotes")

local RequestEquip   = Remotes:WaitForChild("RequestEquip")   :: RemoteEvent
local RequestUnequip = Remotes:WaitForChild("RequestUnequip") :: RemoteEvent
local SyncInventory  = Remotes:WaitForChild("SyncInventory")  :: RemoteEvent

RequestEquip.OnServerEvent:Connect(function(player, itemId)
    if typeof(itemId) ~= "string" then return end
    InventorySystem.equipItem(player, itemId)
end)

RequestUnequip.OnServerEvent:Connect(function(player, slot)
    if typeof(slot) ~= "string" then return end
    InventorySystem.unequipSlot(player, slot)
end)

InventorySystem.InventoryChanged:Connect(function(player, inventory)
    SyncInventory:FireClient(player, inventory)
end)


return InventorySystem
