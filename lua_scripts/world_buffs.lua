-- world_buffs_group.lua
-- AzerothCore (Eluna) — GM command to grant/refresh world buffs.
-- Player self-service with gold cost, confirmation step, and safe roster rebuild on confirm.

local EVENT_ON_COMMAND = 42

-- === Config ===
local REFRESH_EXISTING = true         -- default: refresh/renew existing auras
local GOLD_PRICE_PER_PLAYER = 20      -- 20 gold per player
local REQUIRE_SAME_MAP = false        -- if true, only buff members in same map/instance (affects cost & roster)
local CONFIRM_TIMEOUT_SEC = 60        -- confirmation expires after N seconds

-- World Buff spell IDs
local WORLD_BUFFS = {
    22888, -- Rallying Cry of the Dragonslayer
    24425, -- Spirit of Zandalar
    16609, -- Warchief's Blessing
    15366, -- Songflower Serenade
    22817, -- Mol'dar's Moxie (DM Tribute)
    22818, -- Fengus' Ferocity (DM Tribute)
    22820, -- Slip'kik's Savvy (DM Tribute)
}

-- === Helpers ===
local function copper(g, s, c) return (g or 0) * 10000 + (s or 0) * 100 + (c or 0) end
local PRICE_PER_PLAYER_COPPER = copper(GOLD_PRICE_PER_PLAYER, 0, 0)

local function formatMoney(copperAmount)
    local g = math.floor(copperAmount / 10000)
    local s = math.floor((copperAmount % 10000) / 100)
    local c = copperAmount % 100
    return string.format("%dg %ds %dc", g, s, c)
end

local function ApplyWorldBuffsToPlayer(plr, refreshExisting)
    local added, refreshed = 0, 0
    for _, spellId in ipairs(WORLD_BUFFS) do
        if plr:HasAura(spellId) then
            if refreshExisting then
                plr:RemoveAura(spellId)
                plr:AddAura(spellId, plr)
                refreshed = refreshed + 1
            end
        else
            plr:AddAura(spellId, plr)
            added = added + 1
        end
    end
    return added, refreshed
end

-- Build a fresh roster of Player objects at the moment of action.
local function BuildRosterFromTarget(target)
    local roster = {}
    local group = target:GetGroup()

    if group then
        local tbl = group:GetMembers() -- table of Player objects (current snapshot)
        if tbl then
            for _, m in pairs(tbl) do
                if m and m:IsInWorld() and m:IsAlive()
                   and (not REQUIRE_SAME_MAP or (m:GetMapId() == target:GetMapId())) then
                    table.insert(roster, m)
                end
            end
        end
        if #roster == 0 and target and target:IsInWorld() and target:IsAlive() then
            table.insert(roster, target)
        end
    else
        if target and target:IsInWorld() and target:IsAlive() then
            table.insert(roster, target)
        end
    end

    return roster
end

local function ApplyBuffsToRoster(roster, refreshExisting)
    local totalPlayers, totalAdded, totalRefreshed = 0, 0, 0
    for _, member in ipairs(roster) do
        if member and member:IsInWorld() then
            local added, refreshed = ApplyWorldBuffsToPlayer(member, refreshExisting)
            totalPlayers  = totalPlayers  + 1
            totalAdded    = totalAdded    + added
            totalRefreshed= totalRefreshed+ refreshed
        end
    end
    return totalPlayers, totalAdded, totalRefreshed
end

local function ResolveTarget(invoker)
    local sel = invoker:GetSelection()
    if sel and sel:IsPlayer() then
        return sel:ToPlayer()
    end
    return invoker
end

-- Track pending confirmations: [guidLow] = { count=<int>, refresh=<bool>, ts=<os.time()> }
local pendingConfirm = {}

-- === Core ===
local function HandleWorldBuffsCommand(player, args)
    local argsLower = (args or ""):lower()
    local refresh = REFRESH_EXISTING
    if argsLower:find("norefresh") then
        refresh = false
    end

    local invokerIsGM = player:IsGM()
    local target = invokerIsGM and ResolveTarget(player) or player
    if not target then
        player:SendBroadcastMessage("|cffff0000No valid target.|r")
        return false
    end

    if invokerIsGM then
        -- GM: instant, free, can target anyone
        local roster = BuildRosterFromTarget(target)
        if #roster == 0 then
            player:SendBroadcastMessage("|cffff0000No eligible players to buff.|r")
            return false
        end
        local players, added, refreshed = ApplyBuffsToRoster(roster, refresh)
        player:SendBroadcastMessage(string.format("|cff00ff00[GM] Buffed %d player(s): %d new, %d refreshed.|r", players, added, refreshed))
        if target ~= player then
            target:SendBroadcastMessage("|cff00ff00A GM has granted/refreshed world buffs for you and your group.|r")
        end
        return false
    end

    -- Non-GM: only self & own group; requires confirmation & payment
    if target ~= player then
        player:SendBroadcastMessage("|cffff0000You can only buff yourself and your own group.|r")
        return false
    end

    local guid = player:GetGUIDLow()

    -- Preview step (no args): show cost and store expected count
    if argsLower == "" then
        local roster = BuildRosterFromTarget(player)
        local count = #roster
        if count == 0 then
            player:SendBroadcastMessage("|cffff0000No eligible players to buff.|r")
            return false
        end
        local totalCost = PRICE_PER_PLAYER_COPPER * count
        pendingConfirm[guid] = { count = count, refresh = refresh, ts = os.time() }

        player:SendBroadcastMessage(string.format("|cffffff00World Buffs: %d group member(s) detected.|r", count))
        player:SendBroadcastMessage(string.format("|cffffff00Cost: %s. Type '|cff00ff00.wbb confirm|r' to proceed (expires in %ds).|r",
            formatMoney(totalCost), CONFIRM_TIMEOUT_SEC))
        if not refresh then
            player:SendBroadcastMessage("|cffffff00Note: 'norefresh' active — existing auras will be kept.|r")
        end
        return false
    end

    -- Confirm step
    if argsLower:find("confirm") then
        local entry = pendingConfirm[guid]
        if not entry then
            player:SendBroadcastMessage("|cffff0000No pending purchase. Use |cff00ff00.wbb|r first.|r")
            return false
        end
        if os.time() - entry.ts > CONFIRM_TIMEOUT_SEC then
            pendingConfirm[guid] = nil
            player:SendBroadcastMessage("|cffff0000Confirmation expired. Use |cff00ff00.wbb|r again.|r")
            return false
        end

        -- Rebuild roster fresh; if size changed, require reconfirm
        local roster = BuildRosterFromTarget(player)
        local newCount = #roster
        if newCount == 0 then
            pendingConfirm[guid] = nil
            player:SendBroadcastMessage("|cffff0000No eligible players to buff.|r")
            return false
        end

        if newCount ~= entry.count then
            local newCost = PRICE_PER_PLAYER_COPPER * newCount
            entry.count = newCount
            entry.ts = os.time() -- reset timer with new preview
            player:SendBroadcastMessage("|cffff8800Group changed since preview. Updated totals shown below.|r")
            player:SendBroadcastMessage(string.format("|cffffff00World Buffs: %d group member(s). Cost: %s.|r Type '|cff00ff00.wbb confirm|r' to proceed.",
                newCount, formatMoney(newCost)))
            return false
        end

        local totalCost = PRICE_PER_PLAYER_COPPER * entry.count
        if player:GetCoinage() < totalCost then
            pendingConfirm[guid] = nil
            player:SendBroadcastMessage(string.format("|cffff0000Insufficient funds. Need: %s.|r", formatMoney(totalCost)))
            return false
        end

        -- Final charge + apply
        player:ModifyMoney(-totalCost)
        local players, added, refreshed = ApplyBuffsToRoster(roster, entry.refresh)
        player:SendBroadcastMessage(string.format("|cff00ff00Buffed %d player(s): %d new, %d refreshed.|r Cost: %s",
            players, added, refreshed, formatMoney(totalCost)))
        for _, m in ipairs(roster) do
            if m ~= player then
                m:SendBroadcastMessage(string.format("|cff00ff00%s purchased world buffs for your group.|r", player:GetName()))
            end
        end

        pendingConfirm[guid] = nil
        return false
    end

    return true
end

local function OnCommand(event, player, command)
    local cmdLower = command:lower()
    if cmdLower == "wbb" or cmdLower == ".wbb" or cmdLower == "worldbuffs" or cmdLower == ".worldbuffs" then
        return HandleWorldBuffsCommand(player, "")
    end
    if cmdLower:match("^%.?wbb%s+") or cmdLower:match("^%.?worldbuffs%s+") then
        local args = command:match("^%.?%w+%s+(.+)$") or ""
        return HandleWorldBuffsCommand(player, args)
    end
    return true
end

RegisterPlayerEvent(EVENT_ON_COMMAND, OnCommand)
