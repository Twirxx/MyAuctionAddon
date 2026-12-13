--[[
  Core.lua: the foundation every other file builds on.

  Every .lua file in an addon receives two values through "...":
    1. the addon's folder name ("TurboAuction")
    2. a private table shared by all files of this addon (we call it "ns", short for namespace)
  Putting our functions on "ns" (instead of global variables) keeps them from clashing with other addons.
]]
local addonName, ns = ...

-------------------------------------------------------------------------------
-- Event system
-- WoW tells addons about things that happen ("events") through a frame.
-- ns:On("EVENT_NAME", function(...) end) lets any file listen for an event.
-------------------------------------------------------------------------------
local eventFrame = CreateFrame("Frame")
local handlers = {}

function ns:On(event, fn)
    if not handlers[event] then
        handlers[event] = {}
        -- pcall = "protected call": if this game version doesn't know the event,
        -- we skip it instead of throwing an error.
        local ok = pcall(eventFrame.RegisterEvent, eventFrame, event)
        if not ok then
            ns.Debug("Event not available in this client: " .. event)
        end
    end
    table.insert(handlers[event], fn)
end

eventFrame:SetScript("OnEvent", function(_, event, ...)
    for _, fn in ipairs(handlers[event] or {}) do
        fn(...)
    end
end)

-------------------------------------------------------------------------------
-- Chat output
-------------------------------------------------------------------------------
function ns.Print(msg)
    print("|cff33ccffTurboAuction:|r " .. tostring(msg))
end

function ns.Debug(msg)
    if TurboAuctionDB and TurboAuctionDB.debug then
        print("|cff888888TA debug:|r " .. tostring(msg))
    end
end

-------------------------------------------------------------------------------
-- Money helpers. WoW stores money as copper: 1g = 100s = 10000c.
-------------------------------------------------------------------------------

-- Pretty money string with coin icons, for labels.
function ns.FormatMoney(copper)
    copper = math.floor(copper or 0)
    if GetMoneyString then
        return GetMoneyString(copper, true)
    end
    return ns.FormatMoneyPlain(copper)
end

-- Plain text like "12g 50s 3c", for edit boxes (no icons).
function ns.FormatMoneyPlain(copper)
    copper = math.floor(copper or 0)
    local g = math.floor(copper / 10000)
    local s = math.floor((copper % 10000) / 100)
    local c = copper % 100
    local parts = {}
    if g > 0 then table.insert(parts, g .. "g") end
    if s > 0 then table.insert(parts, s .. "s") end
    if c > 0 or #parts == 0 then table.insert(parts, c .. "c") end
    return table.concat(parts, " ")
end

-- Reads what the player typed. Accepts "12g 50s 3c", "12g50s", "1.5" (= 1g 50s) or "" (= 0).
-- Returns copper, or nil if the text makes no sense.
function ns.ParseMoney(text)
    text = (text or ""):lower():gsub("%s+", "")
    if text == "" then return 0 end

    -- A plain number means gold.
    local plain = tonumber(text)
    if plain then
        return math.floor(plain * 10000 + 0.5)
    end

    local g = tonumber(text:match("(%d+)g")) or 0
    local s = tonumber(text:match("(%d+)s")) or 0
    local c = tonumber(text:match("(%d+)c")) or 0
    -- Reject text that has none of g/s/c in it, or that contains other characters.
    if not text:find("[gsc]") or text:find("[^%dgsc]") then
        return nil
    end
    return g * 10000 + s * 100 + c
end

-------------------------------------------------------------------------------
-- Saved settings
-- TurboAuctionDB (whole account): limits per item, keyed by itemID.
-- TurboAuctionCharDB (this character): which item is currently selected.
-- WoW writes these to disk on logout / /reload; they exist after ADDON_LOADED.
-------------------------------------------------------------------------------
local DEFAULT_LIMITS = {
    maxUnitPrice = 0,   -- copper; 0 means "not set yet" -> nothing will be offered for purchase
    maxQuantity = 20,   -- items per buy action
    maxTotalPrice = 0,  -- copper per buy action; 0 = no total limit
}

function ns:GetLimits(itemID)
    local items = TurboAuctionDB.items
    if not items[itemID] then
        items[itemID] = CopyTable(DEFAULT_LIMITS)
    end
    return items[itemID]
end

-------------------------------------------------------------------------------
-- Purchase log: the last LOG_SIZE successful purchases, newest first.
-- Each entry (all prices are totals in copper for the whole purchase):
--   time, itemID, name, quantity
--   searchCost    what the search results said it would cost (shown on the Buy button)
--   acceptedCost  the price you clicked CONFIRM on (the server's quote)
--   paidCost      how much gold actually left your bags (nil until known)
-------------------------------------------------------------------------------
ns.LOG_SIZE = 10
-- Timestamp in the log: day/month - hours:minutes:seconds, 24-hour clock (%H = 00-23).
ns.LOG_TIME_FORMAT = "%d/%m - %H:%M:%S"

-- entry: a table with itemID, quantity, searchCost, acceptedCost and (optionally) paidCost.
-- The same table is stored, so paidCost can be filled in later when the money change arrives.
function ns:AddLogEntry(entry)
    local name = ((C_Item and C_Item.GetItemInfo) or GetItemInfo)(entry.itemID)
    entry.time = time()
    entry.name = name or ("item " .. entry.itemID)
    table.insert(TurboAuctionDB.log, 1, entry)
    while #TurboAuctionDB.log > ns.LOG_SIZE do
        table.remove(TurboAuctionDB.log)
    end
    if ns.UI then ns.UI:ShowLog() end
    return entry
end

-- Average price per piece for one of the three prices ("searchCost", "acceptedCost",
-- "paidCost"), rounded to whole copper. Returns nil if that price isn't known.
function ns.AveragePrice(entry, field)
    local total = entry[field]
    if field == "acceptedCost" then
        total = total or entry.totalCost -- entries logged by the first version of the log
    end
    if not total then return nil end
    return math.floor(total / entry.quantity + 0.5)
end

-------------------------------------------------------------------------------
-- Outcome counter: how did each buy attempt end? Saved (TurboAuctionDB.stats) until
-- you press its Reset button.
-------------------------------------------------------------------------------
ns.STAT_KEYS = { "bought", "failed", "priceRose", "gone", "noAnswer" }
ns.Stats = {} -- replaced by the saved table at ADDON_LOADED

-- Adds any missing counts (e.g. a counter added in a newer version) as 0.
local function FillStats(stats)
    for _, key in ipairs(ns.STAT_KEYS) do stats[key] = stats[key] or 0 end
    stats.since = stats.since or time()
    return stats
end

function ns:ResetStats()
    for _, key in ipairs(ns.STAT_KEYS) do ns.Stats[key] = 0 end
    ns.Stats.lastError, ns.Stats.lastErrorTime = nil, nil
    ns.Stats.since = time()
    if ns.UI and ns.UI.ShowStats then ns.UI:ShowStats() end
end
FillStats(ns.Stats)

function ns:Count(key)
    ns.Stats[key] = ns.Stats[key] + 1
    if ns.UI and ns.UI.ShowStats then ns.UI:ShowStats() end
end

-- Remembers the last error message from the server (shown in the counter's tooltip).
function ns:NoteError(text)
    ns.Stats.lastError, ns.Stats.lastErrorTime = tostring(text), time()
    if ns.UI and ns.UI.ShowStats then ns.UI:ShowStats() end
end

-------------------------------------------------------------------------------
-- "Buy less when many are found" (one setting for all items, see Logic.lua ReducedLimits):
-- if more than `threshold` units are at or under your max price, buy only `percent` % of them.
-------------------------------------------------------------------------------
local DEFAULT_REDUCE = { enabled = false, threshold = 10, percent = 50 }

-------------------------------------------------------------------------------
-- Recently searched items (TurboAuctionDB.recent), newest first. Shown in the item
-- chooser when the AH opens. An item is added when you press the big Search button.
-------------------------------------------------------------------------------
ns.MAX_RECENT = 10

local function SameKey(a, b)
    return a.itemID == b.itemID and (a.itemLevel or 0) == (b.itemLevel or 0)
        and (a.itemSuffix or 0) == (b.itemSuffix or 0)
        and (a.battlePetSpeciesID or 0) == (b.battlePetSpeciesID or 0)
end

function ns:AddRecent(itemKey)
    if not itemKey or not itemKey.itemID then return end
    local list = TurboAuctionDB.recent
    -- Remove an older entry of the same item, so it isn't listed twice.
    for i = #list, 1, -1 do
        if SameKey(list[i], itemKey) then table.remove(list, i) end
    end
    table.insert(list, 1, {
        itemID = itemKey.itemID,
        itemLevel = itemKey.itemLevel or 0,
        itemSuffix = itemKey.itemSuffix or 0,
        battlePetSpeciesID = itemKey.battlePetSpeciesID or 0,
    })
    while #list > ns.MAX_RECENT do table.remove(list) end
end

function ns:RemoveRecent(itemKey)
    local list = TurboAuctionDB.recent
    for i = #list, 1, -1 do
        if SameKey(list[i], itemKey) then table.remove(list, i) end
    end
end

ns:On("ADDON_LOADED", function(loadedName)
    if loadedName ~= addonName then return end
    -- Settings from the old name (MyAuctionAddon): take them over once, then forget the old ones.
    -- (They are only there if you copied the old saved-variables files, see README.)
    if not TurboAuctionDB and MyAuctionAddonDB then TurboAuctionDB = MyAuctionAddonDB end
    if not TurboAuctionCharDB and MyAuctionAddonCharDB then TurboAuctionCharDB = MyAuctionAddonCharDB end
    MyAuctionAddonDB, MyAuctionAddonCharDB = nil, nil
    TurboAuctionDB = TurboAuctionDB or {}
    TurboAuctionDB.items = TurboAuctionDB.items or {}
    TurboAuctionDB.log = TurboAuctionDB.log or {}
    TurboAuctionDB.stats = FillStats(TurboAuctionDB.stats or {})
    ns.Stats = TurboAuctionDB.stats
    TurboAuctionDB.reduce = TurboAuctionDB.reduce or CopyTable(DEFAULT_REDUCE)
    TurboAuctionDB.recent = TurboAuctionDB.recent or {}
    TurboAuctionCharDB = TurboAuctionCharDB or {}
end)

-------------------------------------------------------------------------------
-- Slash command: /ta
-------------------------------------------------------------------------------
SLASH_TURBOAUCTION1 = "/ta"
SLASH_TURBOAUCTION2 = "/turbo"
SlashCmdList.TURBOAUCTION = function(msg)
    msg = (msg or ""):lower():match("^%s*(.-)%s*$")

    if msg == "api" then
        -- Step 0 of the plan: tells us what this game client supports.
        local version, build, _, interface = GetBuildInfo()
        ns.Print(("Game version %s (build %s), Interface number: |cffffff00%s|r"):format(version, build, interface))
        ns.Print("Put that number on the '## Interface:' line of TurboAuction.toc")
        ns.Print("C_AuctionHouse (modern AH API): " .. (C_AuctionHouse and "|cff00ff00yes|r" or "|cffff0000NO|r"))
        ns.Print("AuctionHouseFrame (modern AH window, open the AH first): "
            .. (AuctionHouseFrame and "|cff00ff00yes|r" or "|cffff0000no / not loaded yet|r"))
    elseif msg == "show" then
        -- Opens the panel without the tab (for testing).
        if ns.UI and ns.UI.panel then
            ns.UI:ShowPanel()
        else
            ns.Print("Open the Auction House first.")
        end
    elseif msg == "log" then
        -- Prints the saved purchase log to chat.
        local log = TurboAuctionDB.log
        if #log == 0 then
            ns.Print("The purchase log is empty.")
        end
        for i, e in ipairs(log) do
            local paid = ns.AveragePrice(e, "paidCost")
            ns.Print(("%d. %s  %s  %d x  accepted %s  paid %s each"):format(i, date(ns.LOG_TIME_FORMAT, e.time), e.name,
                e.quantity, ns.FormatMoneyPlain(ns.AveragePrice(e, "acceptedCost")),
                paid and ns.FormatMoneyPlain(paid) or "?"))
        end
    elseif msg == "stats" then
        local s = ns.Stats
        ns.Print(("Since %s: bought %d, failed %d, price up %d, gone %d, no answer %d"):format(
            date("%d/%m %H:%M", s.since), s.bought, s.failed, s.priceRose, s.gone, s.noAnswer))
        if s.lastError then
            ns.Print(("Last error (%s): %s"):format(date("%H:%M:%S", s.lastErrorTime), s.lastError))
        end
    elseif msg == "fast" then
        TurboAuctionDB.fastMode = (TurboAuctionDB.fastMode == false)
        ns.Print("Fast mode " .. (TurboAuctionDB.fastMode and "on: price check and re-search happen by themselves"
            or "off: click Buy to check the price"))
    elseif msg == "debug" then
        TurboAuctionDB.debug = not TurboAuctionDB.debug
        ns.Print("Debug messages " .. (TurboAuctionDB.debug and "on" or "off"))
    else
        ns.Print("Open the Auction House and click the 'Quick Buy' tab.")
        ns.Print("/ta api   - show interface number and AH API support")
        ns.Print("/ta log   - print the last purchases to chat")
        ns.Print("/ta stats - print how your buy attempts ended")
        ns.Print("/ta fast  - toggle fast mode (automatic price check and re-search)")
        ns.Print("/ta debug - toggle debug messages")
    end
end
