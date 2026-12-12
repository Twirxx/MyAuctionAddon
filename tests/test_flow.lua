--[[
  Simulates the Search -> Buy -> Confirm flow with a fake Auction House, and checks that
  every successful purchase lands in the log with the right prices.
  Run from the project folder:   lua tests/test_flow.lua
]]

-- Fake WoW --------------------------------------------------------------------
local onEvent -- the addon's event handler, captured from its event frame
function CreateFrame()
    return {
        RegisterEvent = function() end,
        SetScript = function(_, _, fn) onEvent = fn end,
    }
end
function CopyTable(t) local c = {} for k, v in pairs(t) do c[k] = v end return c end
function GetItemInfo(id) return "Linen Cloth" end
SlashCmdList = {}
time = os.time
date = os.date
print = function() end -- keep test output clean

local now = 0
function GetTime() return now end
local function wait(seconds) now = now + seconds end

local timers = {}
C_Timer = { After = function(sec, fn) table.insert(timers, { at = now + sec, fn = fn }) end }
local function runTimers()
    for i = #timers, 1, -1 do
        local t = timers[i]
        if t.at <= now then table.remove(timers, i); t.fn() end
    end
end

local money = 1000000
function GetMoney() return money end

Enum = { AuctionHouseSortOrder = { Price = 0 } }

local ITEM = 2589
local listings -- fake commodity listings: { {unitPrice, quantity}, ... }
local calls = {}
C_AuctionHouse = {
    IsThrottledMessageSystemReady = function() return true end,
    MakeItemKey = function(id) return { itemID = id } end,
    SendSearchQuery = function() table.insert(calls, "search") end,
    GetNumCommoditySearchResults = function() return #listings end,
    GetCommoditySearchResultInfo = function(_, i)
        return { unitPrice = listings[i][1], quantity = listings[i][2], numOwnerItems = 0 }
    end,
    StartCommoditiesPurchase = function(_, qty) table.insert(calls, "start " .. qty) end,
    ConfirmCommoditiesPurchase = function(_, qty) table.insert(calls, "confirm " .. qty) end,
    CancelCommoditiesPurchase = function() table.insert(calls, "cancel") end,
}

local function fire(event, ...) onEvent(nil, event, ...) end

-- Load the addon ---------------------------------------------------------------
local ns = {}
local folder = (arg[0]:match("^(.*)[/\\]tests[/\\]") or ".") .. "/MyAuctionAddon/"
for _, file in ipairs({ "Core.lua", "Logic.lua", "Search.lua", "Purchase.lua" }) do
    assert(loadfile(folder .. file))("MyAuctionAddon", ns)
end
fire("ADDON_LOADED", "MyAuctionAddon")

local passed, failed = 0, 0
local function check(name, got, expected)
    if got == expected then passed = passed + 1
    else failed = failed + 1
        io.stdout:write(("FAIL  %s: expected %s, got %s\n"):format(name, tostring(expected), tostring(got)))
    end
end

local g, s = 10000, 100
MyAuctionAddonCharDB.selected = { itemID = ITEM }
local limits = ns:GetLimits(ITEM)
limits.maxUnitPrice, limits.maxQuantity, limits.maxTotalPrice = 1 * g + 60 * s, 40, 0

local Flow = ns.Flow
local function click() wait(1); Flow:Click() end

-- Scenarios 1-5 test the step-by-step flow (fast mode off); fast mode is tested afterwards.
MyAuctionAddonDB.fastMode = false

-- 1. Normal purchase: success message arrives, gold goes down -----------------
listings = { { 1 * g + 20 * s, 5 }, { 1 * g + 60 * s, 20 }, { 2 * g, 100 } }
click()                                   -- Search
check("searching", Flow.state, "searching")
fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
check("ready after results", Flow.state, "ready")
check("plan: only the 25 under the price", Flow.plan.quantity, 25)
local searchTotal = 5 * (1 * g + 20 * s) + 20 * (1 * g + 60 * s)

click()                                   -- Buy
check("asked server for 25", calls[#calls], "start 25")
fire("COMMODITY_PRICE_UPDATED", 0, searchTotal - 50) -- quote 50 copper cheaper than the search
check("confirm offered", Flow.state, "confirm")

click()                                   -- Confirm
check("confirm sent", calls[#calls], "confirm 25")
money = money - (searchTotal - 50)
fire("PLAYER_MONEY")
fire("COMMODITY_PURCHASE_SUCCEEDED")
check("back to search", Flow.state, "idle")

local log = MyAuctionAddonDB.log
check("1 entry in log", #log, 1)
check("log: quantity", log[1].quantity, 25)
check("log: search price", log[1].searchCost, searchTotal)
check("log: accepted price", log[1].acceptedCost, searchTotal - 50)
check("log: paid price", log[1].paidCost, searchTotal - 50)

-- 2. Gold changes AFTER the success message ------------------------------------
click(); fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
click(); fire("COMMODITY_PRICE_UPDATED", 0, searchTotal)
click()
fire("COMMODITY_PURCHASE_SUCCEEDED")
check("2 entries", #log, 2)
check("paid unknown until gold changes", log[1].paidCost, nil)
money = money - searchTotal
fire("PLAYER_MONEY")
check("paid filled in afterwards", log[1].paidCost, searchTotal)

-- 3. No success message at all, but the gold is gone ---------------------------
click(); fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
click(); fire("COMMODITY_PRICE_UPDATED", 0, searchTotal)
click()
money = money - searchTotal
fire("PLAYER_MONEY")
wait(10); runTimers()
check("logged by the safety net", #log, 3)
check("safety net: paid", log[1].paidCost, searchTotal)
check("safety net: back to search", Flow.state, "idle")

-- 4. No success message and no gold change: NOT logged -------------------------
click(); fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
click(); fire("COMMODITY_PRICE_UPDATED", 0, searchTotal)
click()
wait(10); runTimers()
check("nothing bought -> not logged", #log, 3)

-- 5. Price went up between search and Buy: cancelled, not logged ---------------
click(); fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
click(); fire("COMMODITY_PRICE_UPDATED", 0, searchTotal + 1)
check("price up -> cancelled", calls[#calls], "cancel")
check("price up -> not logged", #log, 3)
-- others took 1 cheap unit (the +1 copper quote): offers the 24 still at or under the max
check("fast mode off -> smaller amount on the Buy button", Flow.state, "ready")
check("fast mode off -> 24 instead of 25", Flow.plan.quantity, 24)
check("fast mode off -> no new search", calls[#calls], "cancel")
Flow:Done()

-- 6. Fast mode: price check starts by itself, straight from Search to CONFIRM -----
MyAuctionAddonDB.fastMode = nil -- default = on
click()                                    -- Search (your click)
fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
check("fast: price check started by itself", calls[#calls], "start 25")
check("fast: quoting", Flow.state, "quoting")
fire("COMMODITY_PRICE_UPDATED", 0, searchTotal)
check("fast: confirm offered after one click", Flow.state, "confirm")
click()                                    -- CONFIRM (your click)
check("fast: confirm sent", calls[#calls], "confirm 25")
money = money - searchTotal
fire("PLAYER_MONEY"); fire("COMMODITY_PURCHASE_SUCCEEDED")
check("fast: logged", #log, 4)

-- 7. Fast mode: someone was faster -> tries a smaller amount by itself, never buys alone ----
local function countCalls(pattern)
    local n = 0
    for _, c in ipairs(calls) do if c:find(pattern) then n = n + 1 end end
    return n
end
local confirmsBefore = countCalls("^confirm")
click()
fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
local searches = countCalls("^search$")
-- Others bought the 5 cheapest (1g 20s): the 25 would now need 5 units at 2g.
fire("COMMODITY_PRICE_UPDATED", 0, 20 * (1 * g + 60 * s) + 5 * 2 * g)
check("fast: smaller amount asked by itself", calls[#calls], "start 20")
check("fast: no new search for that", countCalls("^search$"), searches)
check("fast: checking the smaller amount", Flow.state, "quoting")
fire("COMMODITY_PRICE_UPDATED", 0, 20 * (1 * g + 60 * s))
check("fast: smaller amount -> CONFIRM", Flow.state, "confirm")
Flow:Cancel()
-- Keeps losing the race (a price far too high every time): stops after MAX_RETRIES (5).
click()
for _ = 1, 20 do
    if Flow.state == "searching" then fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
    elseif Flow.state == "quoting" then fire("COMMODITY_PRICE_UPDATED", 0, 10 ^ 9) end
end
check("fast: gives up after the retries", Flow.state, "idle")
local confirmsAfter = 0
for _, c in ipairs(calls) do if c:find("^confirm") then confirmsAfter = confirmsAfter + 1 end end
check("fast: never confirmed without a click", confirmsAfter, confirmsBefore)
check("fast: nothing logged", #log, 4)

-- 8. Fast mode: automatic price check gets no answer -> falls back to Buy button ---
click()
fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
wait(4); runTimers()
check("fast: no answer -> Buy button", Flow.state, "ready")
click()                                    -- Buy (your click) asks again
check("fast: manual price check", calls[#calls], "start 25")
fire("COMMODITY_PRICE_UPDATED", 0, searchTotal)
check("fast: confirm after manual check", Flow.state, "confirm")
Flow:Cancel()

-- two failures in a row (no success in between) switch fast mode off
click()                                    -- Search
fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
wait(4); runTimers()                       -- failure 1 (the success above reset the count)
check("fast: still on after one failure", MyAuctionAddonDB.fastMode, nil)
Flow:Done()                                -- back to Search without buying
click()                                    -- Search
fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
wait(4); runTimers()                       -- failure 2
check("fast: off after two failures in a row", MyAuctionAddonDB.fastMode, false)
check("fast: falls back to Buy button", Flow.state, "ready")

-- 9. Price rose but every unit is still under the max -> still offered -------------
MyAuctionAddonDB.fastMode = nil
Flow.autoQuoteFailures = 0
Flow:Done()
local boughtBefore = ns.Stats.bought
fire("AUCTION_HOUSE_SHOW")
check("counter kept when the AH opens", ns.Stats.bought, boughtBefore)
check("counter is the saved table", ns.Stats, MyAuctionAddonDB.stats)
ns:ResetStats()                            -- the Reset button
check("Reset clears the counter", ns.Stats.bought, 0)
limits.maxQuantity = 10                    -- 25 listed at or under 1g 60s, we want 10
local cheap10 = 5 * (1 * g + 20 * s) + 5 * (1 * g + 60 * s)   -- what the search shows
local allowed10 = 10 * (1 * g + 60 * s)                       -- all 10 at 1g 60s
click(); fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
check("rise: price check for 10", calls[#calls], "start 10")
fire("COMMODITY_PRICE_UPDATED", 0, cheap10 + 3 * 40 * s)   -- someone bought 3 of the cheap ones
check("rise within limits -> CONFIRM", Flow.state, "confirm")
fire("COMMODITY_PRICE_UPDATED", 0, allowed10)              -- all 5 cheap ones gone now
check("update during CONFIRM within limits -> still CONFIRM", Flow.state, "confirm")
check("update during CONFIRM -> new price", Flow.plan.totalCost, allowed10)
check("no price-up counted", ns.Stats.priceRose, 0)
fire("COMMODITY_PRICE_UPDATED", 0, allowed10 + 1)          -- one unit would be above 1g 60s
check("update during CONFIRM above limits -> smaller amount", calls[#calls], "start 9")
check("price-up counted", ns.Stats.priceRose, 1)
Flow:Cancel()

-- 10. "Purchase failed" after CONFIRM -> searches and checks the price again by itself ---
click(); fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
fire("COMMODITY_PRICE_UPDATED", 0, cheap10)
click()                                                    -- CONFIRM (your click)
check("buying", Flow.state, "buying")
fire("UI_ERROR_MESSAGE", 0, "The price has changed")
fire("COMMODITY_PURCHASE_FAILED")
check("failed counted", ns.Stats.failed, 1)
check("server message kept", ns.Stats.lastError, "The price has changed")
check("failed -> searching again by itself", Flow.state, "searching")
fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
fire("COMMODITY_PRICE_UPDATED", 0, cheap10)
check("failed -> next click is CONFIRM again", Flow.state, "confirm")
click()
money = money - cheap10
fire("PLAYER_MONEY"); fire("COMMODITY_PURCHASE_SUCCEEDED")
check("bought counted", ns.Stats.bought, 1)
check("bought -> back to Search", Flow.state, "idle")

-- 11. "Buy less when many are found": 25 under the price, setting 10 / 50% -> buy 12 ----
limits.maxQuantity = 40
MyAuctionAddonDB.reduce = { enabled = true, threshold = 10, percent = 50 }
click(); fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
check("buy less: price check for 12 of 25", calls[#calls], "start 12")
-- cheapest 12 = 5 @ 1g20 + 7 @ 1g60. Others buy 10 cheap ones: the 12 now all cost 1g60,
-- still under the max thanks to the cushion -> still offered.
fire("COMMODITY_PRICE_UPDATED", 0, 12 * (1 * g + 60 * s))
check("buy less: rise inside the cushion -> CONFIRM", Flow.state, "confirm")
Flow:Cancel()
MyAuctionAddonDB.reduce.enabled = false
click(); fire("COMMODITY_SEARCH_RESULTS_UPDATED", ITEM)
check("buy less off: all 25", calls[#calls], "start 25")
Flow:Cancel()

io.stdout:write(("%d passed, %d failed\n"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
