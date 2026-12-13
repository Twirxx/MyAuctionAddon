--[[
  Tests for Logic.lua (which auctions fit your limits) and the money helpers in Core.lua.
  Runs outside the game:   lua tests/test_logic.lua   (from the project folder)

  WoW provides some functions that plain Lua doesn't have, so we fake the few that
  Core.lua uses while loading.
]]

-- Fake WoW functions ---------------------------------------------------------
function CreateFrame()
    return { RegisterEvent = function() end, SetScript = function() end }
end
function CopyTable(t)
    local copy = {}
    for k, v in pairs(t) do copy[k] = v end
    return copy
end
SlashCmdList = {}
time = os.time -- WoW has time() as a global; plain Lua keeps it in os

-- Load the addon files the way WoW does: (addonName, sharedTable) -----------
local ns = {}
local folder = (arg[0]:match("^(.*)[/\\]tests[/\\]") or ".") .. "/MyAuctionAddon/"
for _, file in ipairs({ "Core.lua", "Logic.lua" }) do
    assert(loadfile(folder .. file))("MyAuctionAddon", ns)
end

-- Tiny test helpers ----------------------------------------------------------
local passed, failed = 0, 0
local function check(name, got, expected)
    if got == expected then
        passed = passed + 1
    else
        failed = failed + 1
        print(("FAIL  %s: expected %s, got %s"):format(name, tostring(expected), tostring(got)))
    end
end

local g, s = 10000, 100 -- copper per gold / silver

local function limits(unit, qty, total)
    return { maxUnitPrice = unit, maxQuantity = qty, maxTotalPrice = total or 0 }
end

-- Money parsing --------------------------------------------------------------
check("parse 12g 50s 3c", ns.ParseMoney("12g 50s 3c"), 12 * g + 50 * s + 3)
check("parse 12g50s", ns.ParseMoney("12g50s"), 12 * g + 50 * s)
check("parse plain number = gold", ns.ParseMoney("1.5"), 15000)
check("parse empty = 0", ns.ParseMoney(""), 0)
check("parse 75s", ns.ParseMoney("75s"), 75 * s)
check("parse upper case", ns.ParseMoney("2G 5S"), 2 * g + 5 * s)
check("parse garbage = nil", ns.ParseMoney("abc"), nil)
check("parse 1.5g = nil", ns.ParseMoney("1.5g"), nil)
check("format", ns.FormatMoneyPlain(12 * g + 50 * s + 3), "12g 50s 3c")
check("format zero", ns.FormatMoneyPlain(0), "0c")
check("format round trip", ns.ParseMoney(ns.FormatMoneyPlain(98765)), 98765)

-- Commodities ----------------------------------------------------------------
local market = {
    { unitPrice = 1 * g, quantity = 10 },
    { unitPrice = 2 * g, quantity = 10 },
    { unitPrice = 5 * g, quantity = 100 },
}

local plan = ns.BuildCommodityPlan(market, limits(2 * g, 100))
check("unit limit: quantity", plan.quantity, 20)
check("unit limit: cost", plan.totalCost, 30 * g)

check("unit limit: highest price", plan.highestUnitPrice, 2 * g)

-- Your example: 1g 60s max, 40 max. Only 25 are listed at or under 1g 60s -> buy 25, not 40.
local example = {
    { unitPrice = 1 * g + 20 * s, quantity = 5 },
    { unitPrice = 1 * g + 60 * s, quantity = 20 },
    { unitPrice = 1 * g + 61 * s, quantity = 500 },
}
plan = ns.BuildCommodityPlan(example, limits(1 * g + 60 * s, 40))
check("example: only what's under the price", plan.quantity, 25)
check("example: never above the price", plan.highestUnitPrice <= 1 * g + 60 * s, true)

plan = ns.BuildCommodityPlan(market, limits(5 * g, 15))
check("quantity limit: quantity", plan.quantity, 15)
check("quantity limit: cost", plan.totalCost, 10 * g + 5 * 2 * g)

plan = ns.BuildCommodityPlan(market, limits(5 * g, 100, 15 * g))
check("total limit: quantity", plan.quantity, 12)        -- 10 x 1g + 2 x 2g = 14g, a 13th would cost 16g
check("total limit: cost", plan.totalCost, 14 * g)

check("too expensive -> nothing", ns.BuildCommodityPlan(market, limits(99 * s, 100)), nil)
check("no price limit set -> nothing", ns.BuildCommodityPlan(market, limits(0, 100)), nil)
check("no auctions -> nothing", ns.BuildCommodityPlan({}, limits(5 * g, 100)), nil)
check("total too small for 1 -> nothing", ns.BuildCommodityPlan(market, limits(5 * g, 100, 50 * s)), nil)

-- Never over any limit, for many random markets and limits.
math.randomseed(42)
local broken = 0
for _ = 1, 5000 do
    local rows, price = {}, 0
    for _ = 1, math.random(0, 8) do
        price = price + math.random(1, 3 * g)
        table.insert(rows, { unitPrice = price, quantity = math.random(1, 200) })
    end
    local l = limits(math.random(0, 10 * g), math.random(0, 300), math.random(0, 1) * math.random(0, 500 * g))
    local p = ns.BuildCommodityPlan(rows, l)
    if p then
        -- Count how many units are listed at or under the price: the plan may never exceed that.
        local available = 0
        for _, r in ipairs(rows) do
            if r.unitPrice <= l.maxUnitPrice then available = available + r.quantity end
        end
        if p.quantity > l.maxQuantity or (l.maxTotalPrice > 0 and p.totalCost > l.maxTotalPrice)
            or p.quantity <= 0 or l.maxUnitPrice <= 0 or p.quantity > available
            or p.highestUnitPrice > l.maxUnitPrice then
            broken = broken + 1
        end
    end
end
check("random commodity markets never break limits", broken, 0)

-- "Buy less when many are found" (ReducedLimits) -----------------------------------
do
    local on = { enabled = true, threshold = 10, percent = 50 }
    local l = limits(1 * g + 60 * s, 40)
    check("buy less: 30 found -> 15", ns.ReducedLimits(l, 30, on).maxQuantity, 15)
    check("buy less: 12 found -> never below 10", ns.ReducedLimits(l, 12, on).maxQuantity, 10)
    check("buy less: 10 found -> unchanged", ns.ReducedLimits(l, 10, on), l)
    check("buy less: 8 found -> unchanged", ns.ReducedLimits(l, 8, on), l)
    check("buy less: 100 found -> capped by max amount 40", ns.ReducedLimits(l, 100, on).maxQuantity, 40)
    check("buy less: off -> unchanged", ns.ReducedLimits(l, 30, { enabled = false, threshold = 10, percent = 50 }), l)
    check("buy less: original limits untouched", l.maxQuantity, 40)

    local rows = { { unitPrice = 1 * g + 20 * s, quantity = 5 }, { unitPrice = 1 * g + 60 * s, quantity = 25 },
                   { unitPrice = 2 * g, quantity = 100 } }
    local eligible = ns.CountEligible(rows, l)
    check("eligible: units at or under max", eligible, 30)
    check("buy less: plan buys 15 of 30", ns.BuildCommodityPlan(rows, ns.ReducedLimits(l, eligible, on)).quantity, 15)
    local itemRows = { { auctionID = 1, buyout = 3 * g, quantity = 2, unitPrice = 1 * g + 50 * s },
                       { auctionID = 2, buyout = nil, quantity = 5, unitPrice = nil },
                       { auctionID = 3, buyout = 9 * g, quantity = 3, unitPrice = 3 * g } }
    check("eligible items: buyout at or under max only", ns.CountEligible(itemRows, l), 2)
end

-- Highest accepted server price (CommodityAllowedTotal) --------------------------
do
    -- 1g 60s max, 10 wanted. Listed: 5 @ 1g 20s, 20 @ 1g 60s, 100 @ 2g.
    local rows = { { unitPrice = 1 * g + 20 * s, quantity = 5 }, { unitPrice = 1 * g + 60 * s, quantity = 20 },
                   { unitPrice = 2 * g, quantity = 100 } }
    -- Search price: 5 @ 1g20 + 5 @ 1g60. Allowed: 10 @ 1g60 (others bought the 5 cheap ones).
    check("allowed: 10 most expensive under max", ns.CommodityAllowedTotal(rows, limits(1 * g + 60 * s, 10), 10),
        10 * (1 * g + 60 * s))
    check("allowed: capped by max total", ns.CommodityAllowedTotal(rows, limits(1 * g + 60 * s, 10, 15 * g), 10),
        15 * g)
end

-- Random markets: other players buy the cheapest k units first. Whenever the server's price
-- for our amount is accepted, no unit in it may be above the max; and every fill whose units
-- are all at or under the max must be accepted.
do
    local wronglyAccepted, wronglyRefused = 0, 0
    for _ = 1, 3000 do
        local rows, price = {}, math.random(1, g)
        for _ = 1, math.random(1, 6) do
            price = price + math.random(0, 2) * math.random(1, g)
            table.insert(rows, { unitPrice = price, quantity = math.random(1, 30) })
        end
        -- merge equal prices (the AH shows one row per price)
        local merged = {}
        for _, r in ipairs(rows) do
            local last = merged[#merged]
            if last and last.unitPrice == r.unitPrice then last.quantity = last.quantity + r.quantity
            else table.insert(merged, { unitPrice = r.unitPrice, quantity = r.quantity }) end
        end
        rows = merged
        local l = limits(math.random(1, price + g), math.random(1, 60), math.random(0, 1) * math.random(1, 100 * g))
        local plan = ns.BuildCommodityPlan(rows, l)
        if plan then
            local allowed = ns.CommodityAllowedTotal(rows, l, plan.quantity)
            -- all units as a flat list, cheapest first
            local units = {}
            for _, r in ipairs(rows) do for _ = 1, r.quantity do table.insert(units, r.unitPrice) end end
            for k = 0, #units - plan.quantity do
                local total, highest = 0, 0
                for i = k + 1, k + plan.quantity do
                    total = total + units[i]
                    highest = math.max(highest, units[i])
                end
                local accepted = total <= allowed
                local withinLimits = highest <= l.maxUnitPrice and (l.maxTotalPrice == 0 or total <= l.maxTotalPrice)
                if accepted and highest > l.maxUnitPrice then wronglyAccepted = wronglyAccepted + 1 end
                if withinLimits and not accepted then wronglyRefused = wronglyRefused + 1 end
            end
        end
    end
    check("never accepts a unit above max (others buy cheapest first)", wronglyAccepted, 0)
    check("never refuses a fill that is within limits", wronglyRefused, 0)
end

-- "Price went up": how many did others take (EstimateTaken, RemoveCheapest) ---------
do
    local rows = { { unitPrice = 100, quantity = 5 }, { unitPrice = 160, quantity = 20 },
                   { unitPrice = 200, quantity = 100 } }
    local q = 25
    local search = 5 * 100 + 20 * 160
    check("estimate: price unchanged -> none taken", ns.EstimateTaken(rows, q, search), 0)
    check("estimate: 3 taken", ns.EstimateTaken(rows, q, 2 * 100 + 20 * 160 + 3 * 200), 3)
    check("estimate: between levels -> rounds up", ns.EstimateTaken(rows, q, search + 1), 1)
    check("estimate: beyond the list -> all", ns.EstimateTaken(rows, q, 10 ^ 9), 125)
    local left = ns.RemoveCheapest(rows, 7)
    check("remove 7: first row gone", #left, 2)
    check("remove 7: 18 left at 160", left[1].quantity, 18)
    check("remove 7: original untouched", rows[2].quantity, 20)

    -- Random markets: others take the k cheapest; we estimate k from the server price and plan
    -- again on what's left. The new plan must never include a unit above the max, and its
    -- price must be exactly what the server would charge (if our estimate of k is right or high).
    local bad = 0
    for _ = 1, 3000 do
        local book, price = {}, math.random(1, 100)
        for _ = 1, math.random(1, 6) do
            price = price + math.random(1, 100)
            table.insert(book, { unitPrice = price, quantity = math.random(1, 30) })
        end
        local l = limits(math.random(1, price + 50), math.random(1, 60))
        local plan = ns.BuildCommodityPlan(book, l)
        if plan then
            local total = 0
            for _, r in ipairs(book) do total = total + r.quantity end
            local realTaken = math.random(0, total - plan.quantity)
            -- the server's price for our amount after others took realTaken
            local after = ns.RemoveCheapest(book, realTaken)
            local quote = ns.BuildCommodityPlan(after, limits(10 ^ 9, plan.quantity)).totalCost
            local k = ns.EstimateTaken(book, plan.quantity, quote)
            if k < realTaken and quote > ns.BuildCommodityPlan(ns.RemoveCheapest(book, k),
                    limits(10 ^ 9, plan.quantity)).totalCost then
                bad = bad + 1 -- underestimated so much that the new price check would fail again
            end
            local newPlan = ns.BuildCommodityPlan(ns.RemoveCheapest(book, k), l)
            if newPlan and newPlan.highestUnitPrice > l.maxUnitPrice then bad = bad + 1 end
        end
    end
    check("estimate: never plans a unit above max, never underestimates", bad, 0)
end

-- Normal items (whole auctions) -----------------------------------------------
local auctions = {
    { auctionID = 1, buyout = 30 * g, quantity = 1, unitPrice = 30 * g },
    { auctionID = 2, buyout = 10 * g, quantity = 1, unitPrice = 10 * g },
    { auctionID = 3, buyout = nil, quantity = 1, unitPrice = nil },           -- bid only
    { auctionID = 4, buyout = 50 * g, quantity = 5, unitPrice = 10 * g },     -- stack of 5
    { auctionID = 5, buyout = 12 * g, quantity = 1, unitPrice = 12 * g },
}

plan = ns.BuildItemPlan(auctions, limits(12 * g, 3))
check("items: skips stack that doesn't fit, count", #plan.auctions, 2)
check("items: cheapest first", plan.auctions[1].auctionID, 2)
check("items: then next cheapest that fits", plan.auctions[2].auctionID, 5)
check("items: quantity", plan.quantity, 2)
check("items: cost", plan.totalCost, 22 * g)

plan = ns.BuildItemPlan(auctions, limits(12 * g, 10))
check("items: stack fits when quantity allows", plan.quantity, 7)

plan = ns.BuildItemPlan(auctions, limits(40 * g, 10, 25 * g))
check("items: total limit", plan.totalCost, 22 * g)

-- A stack of 3 for 4g 80s 01c is a tiny bit over 1g 60s each (Search.lua rounds up).
local stack = { auctionID = 9, buyout = 4 * g + 80 * s + 1, quantity = 3,
                unitPrice = math.ceil((4 * g + 80 * s + 1) / 3) }
check("items: stack just over the price is not bought", ns.BuildItemPlan({ stack }, limits(1 * g + 60 * s, 40)), nil)

check("items: bid-only never bought", ns.BuildItemPlan({ auctions[3] }, limits(99 * g, 10)), nil)
check("items: too expensive -> nothing", ns.BuildItemPlan(auctions, limits(5 * g, 10)), nil)

-- Purchase log ----------------------------------------------------------------
function GetItemInfo(itemID) return "Test Item " .. itemID end
MyAuctionAddonDB = { items = {}, log = {} }

for i = 1, 13 do
    ns:AddLogEntry({ itemID = 100 + i, quantity = i, searchCost = i * g, acceptedCost = i * g })
end
check("log keeps only the last 10", #MyAuctionAddonDB.log, 10)
check("log newest first", MyAuctionAddonDB.log[1].itemID, 113)
check("log oldest kept", MyAuctionAddonDB.log[10].itemID, 104)
check("log stores name", MyAuctionAddonDB.log[1].name, "Test Item 113")

local e = { quantity = 25, searchCost = 40 * g, acceptedCost = 38 * g, paidCost = 38 * g }
check("average accepted: 25 for 38g = 1g 52s", ns.AveragePrice(e, "acceptedCost"), 1 * g + 52 * s)
check("average search: 25 for 40g = 1g 60s", ns.AveragePrice(e, "searchCost"), 1 * g + 60 * s)
check("average paid", ns.AveragePrice(e, "paidCost"), 1 * g + 52 * s)
check("paid unknown -> nil", ns.AveragePrice({ quantity = 5, acceptedCost = 10 }, "paidCost"), nil)
check("old log entries (totalCost) still work", ns.AveragePrice({ quantity = 4, totalCost = 4 * g }, "acceptedCost"), 1 * g)
check("average rounds to nearest copper", ns.AveragePrice({ quantity = 3, acceptedCost = 10 }, "acceptedCost"), 3)

-- Recently searched list ------------------------------------------------------
MyAuctionAddonDB.recent = {}
local function key(id, level) return { itemID = id, itemLevel = level or 0, itemSuffix = 0, battlePetSpeciesID = 0 } end
ns:AddRecent(key(1)); ns:AddRecent(key(2)); ns:AddRecent(key(3))
check("recent newest first", MyAuctionAddonDB.recent[1].itemID, 3)
ns:AddRecent(key(1))
check("recent duplicate moves to front", MyAuctionAddonDB.recent[1].itemID, 1)
check("recent no duplicate kept", #MyAuctionAddonDB.recent, 3)
ns:AddRecent(key(1, 200))
check("recent other item level = other entry", #MyAuctionAddonDB.recent, 4)
for id = 10, 30 do ns:AddRecent(key(id)) end
check("recent capped at 10", #MyAuctionAddonDB.recent, 10)
check("recent cap keeps newest", MyAuctionAddonDB.recent[1].itemID, 30)
check("recent cap drops oldest", MyAuctionAddonDB.recent[10].itemID, 21)
ns:RemoveRecent(key(30))
check("recent remove", MyAuctionAddonDB.recent[1].itemID, 29)

-- Result ----------------------------------------------------------------------
print(("%d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
