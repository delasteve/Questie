-- The orders available for the quests inside one tracker group.
---@class QuestSort
local QuestSort = QuestieLoader:CreateModule("QuestSort")

---@type QuestieLib
local QuestieLib = QuestieLoader:ImportModule("QuestieLib")
---@type HBD
local HBD = QuestieLoader:ImportModule("HBD")

---@class QuestSortDefinition
---@field compare fun(a: QuestSortDetails, b: QuestSortDetails): boolean Whether quest a is listed above quest b.
---@field usesPlayerPosition boolean? The sort reads `distance` and `isOnPlayerContinent`, which are only set for these sorts.
---@field prepare fun(questDetails: table<QuestId, QuestSortDetails>)? Runs once before the groups are sorted.

-- "By Proximity (Steady)" sorts again only after the player moved this far, in yards, from where it last sorted.
-- Plain proximity re-sorts every few seconds and flips two quests when the player walks along the line between them.
-- Measured on recorded play (LAZY_TRACKER.md, "Order inside your zone"): at 200 yards it re-sorts about every 2.4
-- minutes of moving, never right after quest progress, and lists the quest being worked on first 73% of the time.
local STEADY_RESORT_YARDS = 200

---Quest type, then quest ID: the order of quests that share a level.
---@param a QuestSortDetails
---@param b QuestSortDetails
---@return boolean
local function _CompareByTypeAndId(a, b)
    local typePriorityA = QuestieLib.GetQuestTypeSuffixPriority(a.quest.Id)
    local typePriorityB = QuestieLib.GetQuestTypeSuffixPriority(b.quest.Id)
    if typePriorityA == typePriorityB then
        return a.quest.Id < b.quest.Id
    end
    return typePriorityA < typePriorityB
end

---Lowest level first. The other sorts fall back to this order for quests they rank equal.
---@param a QuestSortDetails
---@param b QuestSortDetails
---@return boolean
local function _CompareByLevel(a, b)
    if a.quest.level == b.quest.level then
        return _CompareByTypeAndId(a, b)
    end
    return a.quest.level < b.quest.level
end

---Quests on the player's continent first. On either side the nearest quest first, and quests without a known location last.
---@param a QuestSortDetails
---@param b QuestSortDetails
---@return boolean
local function _CompareByProximity(a, b)
    if a.isOnPlayerContinent ~= b.isOnPlayerContinent then
        return a.isOnPlayerContinent
    end
    if a.distance == b.distance then
        return _CompareByLevel(a, b)
    end
    if not a.distance then
        return false
    elseif not b.distance then
        return true
    end
    return a.distance < b.distance
end

-- The order "By Proximity (Steady)" keeps between two sorts: a rank per quest, and where and on which map it sorted.
---@type table<QuestId, number>
local steadyRanks = {}
local steadyX, steadyY, steadyInstance, steadyMap

---Sorts by proximity when the player has moved far enough or changed map since the last time, and otherwise
---keeps the ranks. A quest that is new since then goes in before the first ranked quest that is farther away,
---without moving the others.
---@param questDetails table<QuestId, QuestSortDetails>
local function _PrepareSteadyRanks(questDetails)
    local x, y, instance = HBD:GetPlayerWorldPosition()
    local map = C_Map.GetBestMapForUnit("player")
    local moved = (not steadyX) or (not x) or instance ~= steadyInstance or map ~= steadyMap
        or (x - steadyX) ^ 2 + (y - steadyY) ^ 2 >= STEADY_RESORT_YARDS ^ 2
    -- A flight passes quests the player cannot stop for, and the tracker is read on the way, so the order holds
    -- until landing, when the player has moved far enough anyway. Without an order yet, as after a reload during
    -- a flight, it sorts once.
    local holdsOrder = UnitOnTaxi("player") and next(steadyRanks) ~= nil

    if moved and (not holdsOrder) then
        local questIds = {}
        for questId in pairs(questDetails) do
            questIds[#questIds + 1] = questId
        end
        table.sort(questIds, function(a, b)
            return _CompareByProximity(questDetails[a], questDetails[b])
        end)
        steadyRanks = {}
        for rank, questId in ipairs(questIds) do
            steadyRanks[questId] = rank
        end
        steadyX, steadyY, steadyInstance, steadyMap = x, y, instance, map
        return
    end

    local lastRank = 0
    for _, rank in pairs(steadyRanks) do
        lastRank = math.max(lastRank, rank)
    end
    for questId, details in pairs(questDetails) do
        if not steadyRanks[questId] then
            local rank = lastRank + 1
            for otherId, otherRank in pairs(steadyRanks) do
                local other = questDetails[otherId]
                if other and otherRank % 1 == 0 and _CompareByProximity(details, other) then
                    rank = math.min(rank, otherRank - 0.5)
                end
            end
            steadyRanks[questId] = rank
        end
    end
end

---By the kept ranks; quests that share one by proximity.
---@param a QuestSortDetails
---@param b QuestSortDetails
---@return boolean
local function _CompareBySteadyRank(a, b)
    local rankA, rankB = steadyRanks[a.quest.Id], steadyRanks[b.quest.Id]
    if rankA and rankB and rankA ~= rankB then
        return rankA < rankB
    end
    return _CompareByProximity(a, b)
end

-- Each sort in both directions, by the value of the trackerQuestSort setting.
---@type table<string, {forward: QuestSortDefinition, reversed: QuestSortDefinition}>
local sorts = {
    level = {
        forward = {compare = _CompareByLevel},

        -- Only the level is reversed: quests that share a level keep the order by type and ID.
        reversed = {
            compare = function(a, b)
                if a.quest.level == b.quest.level then
                    return _CompareByTypeAndId(a, b)
                end
                return a.quest.level > b.quest.level
            end,
        },
    },

    complete = {
        -- Most complete first.
        forward = {
            compare = function(a, b)
                if a.questCompletePercent == b.questCompletePercent then
                    return _CompareByLevel(a, b)
                end
                return a.questCompletePercent > b.questCompletePercent
            end,
        },

        -- Least complete first. Equally complete quests are still listed lowest level first.
        reversed = {
            compare = function(a, b)
                if a.questCompletePercent == b.questCompletePercent then
                    return _CompareByLevel(a, b)
                end
                return a.questCompletePercent < b.questCompletePercent
            end,
        },
    },

    proximity = {
        forward = {compare = _CompareByProximity, usesPlayerPosition = true},

        -- The exact mirror of forward: quests without a known location come first.
        reversed = {
            compare = function(a, b)
                return _CompareByProximity(b, a)
            end,
            usesPlayerPosition = true,
        },
    },

    proximitySteady = {
        forward = {compare = _CompareBySteadyRank, usesPlayerPosition = true, prepare = _PrepareSteadyRanks},
        reversed = {
            compare = function(a, b)
                return _CompareBySteadyRank(b, a)
            end,
            usesPlayerPosition = true,
            prepare = _PrepareSteadyRanks,
        },
    },
}

---@param sortName string Value of the trackerQuestSort setting.
---@param reversed boolean? Value of the trackerQuestSortReversed setting.
---@return QuestSortDefinition? questSort Nil when this version does not know the name, for example one saved by a newer Questie.
function QuestSort.Get(sortName, reversed)
    local sort = sorts[sortName]
    if not sort then
        return nil
    end

    return reversed and sort.reversed or sort.forward
end
