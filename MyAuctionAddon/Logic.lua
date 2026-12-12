--[[
  Logic.lua: works out WHAT you would buy. No UI, no game calls, just math.
  This makes it easy to read and to reason about: given the auctions and your limits,
  which auctions fit?

  Limits (see Core.lua):
    maxUnitPrice   highest price you accept per single item (must be > 0)
    maxQuantity    most items to buy in one buy action (must be > 0)
    maxTotalPrice  most copper to spend in one buy action (0 = no limit)
]]
local _, ns = ...

local function LimitsUsable(limits)
    return limits and (limits.maxUnitPrice or 0) > 0 and (limits.maxQuantity or 0) > 0
end

--[[
  Commodities (stackable goods like cloth or herbs): you buy an AMOUNT, and the server
  takes the cheapest units first. So we walk the price levels from cheapest upward.

  rows: { {unitPrice = copper, quantity = n}, ... } sorted cheapest first
  returns nil (nothing to buy) or { kind = "commodity", quantity = n, totalCost = copper }
]]
function ns.BuildCommodityPlan(rows, limits)
    if not LimitsUsable(limits) then return nil end

    local quantity, cost, highest = 0, 0, 0
    for _, row in ipairs(rows) do
        if row.unitPrice > limits.maxUnitPrice then
            break -- every row after this is even more expensive
        end

        local take = math.min(row.quantity, limits.maxQuantity - quantity)

        if limits.maxTotalPrice > 0 then
            local affordable = math.floor((limits.maxTotalPrice - cost) / row.unitPrice)
            take = math.min(take, affordable)
        end

        if take <= 0 then break end
        quantity = quantity + take
        cost = cost + take * row.unitPrice
        highest = row.unitPrice
    end

    if quantity == 0 then return nil end
    return { kind = "commodity", quantity = quantity, totalCost = cost, highestUnitPrice = highest }
end

--[[
  "Buy less when many are found".

  CountEligible: how many units are listed at or under your max price.
  For whole-item auctions only those with a buyout count.
]]
function ns.CountEligible(rows, limits)
    local count = 0
    for _, row in ipairs(rows) do
        local buyable = row.unitPrice and (row.auctionID == nil or (row.buyout and row.buyout > 0))
        if buyable and row.unitPrice <= limits.maxUnitPrice then
            count = count + row.quantity
        end
    end
    return count
end

--[[
  ReducedLimits: if the setting is on and MORE than `threshold` units are eligible, returns a
  copy of the limits with a smaller max amount: `percent` % of the eligible units, but never
  fewer than `threshold` and never more than your own max amount.
    10 / 50%:  30 found -> 15,  12 found -> 10,  8 found -> 8 (no change)
  The units left behind are a cushion: others can buy them before our price goes over the max.
  Returns the limits unchanged (same table) when nothing is reduced.
]]
function ns.ReducedLimits(limits, eligible, reduce)
    if not reduce or not reduce.enabled or eligible <= reduce.threshold then
        return limits
    end
    local amount = math.max(reduce.threshold, math.floor(eligible * reduce.percent / 100))
    if amount >= limits.maxQuantity then return limits end
    local reduced = {}
    for k, v in pairs(limits) do reduced[k] = v end
    reduced.maxQuantity = amount
    return reduced
end

--[[
  The highest server price we still accept for `quantity` commodity units.

  Between the search and the server's price check, other players may buy some of the cheap
  units. The server then fills our amount a little further up the price list, so the total
  rises, even though every unit may still be at or under your max price.

  Other buyers always get the CHEAPEST units first. So the most our amount can cost while
  every unit is still at or under your max price is: the `quantity` MOST EXPENSIVE units
  among those at or under the max. If the server had to use even one unit above your max,
  the total would be higher than that, and we refuse it.
  Also capped by your max total price (if set).

  rows: the search rows, sorted cheapest first. Returns copper.
]]
function ns.CommodityAllowedTotal(rows, limits, quantity)
    local allowed, need = 0, quantity
    -- Walk from the most expensive row at or under the max downwards.
    for i = #rows, 1, -1 do
        local row = rows[i]
        if row.unitPrice <= limits.maxUnitPrice and need > 0 then
            local take = math.min(row.quantity, need)
            allowed = allowed + take * row.unitPrice
            need = need - take
        end
    end
    if limits.maxTotalPrice > 0 then
        allowed = math.min(allowed, limits.maxTotalPrice)
    end
    return allowed
end

--[[
  "Price went up": how many of the cheapest units did others buy in the meantime?

  Others always get the cheapest units first. If they bought k units, the server's price for
  our amount is the price of the units k+1 .. k+quantity of the list we searched. We look
  for the smallest k whose units cost at least the server's price.
  If even the end of the list isn't enough, everything we saw is gone: returns the total.

  rows: search rows, cheapest first. Returns k (a number of units).
]]
function ns.EstimateTaken(rows, quantity, quoteTotal)
    -- All units as one flat list of prices, cheapest first.
    local units = {}
    for _, row in ipairs(rows) do
        for _ = 1, row.quantity do units[#units + 1] = row.unitPrice end
    end
    if quantity > #units then return #units end

    -- Cost of the window "units k+1 .. k+quantity", moved up one unit at a time.
    local window = 0
    for i = 1, quantity do window = window + units[i] end
    for k = 0, #units - quantity do
        if window >= quoteTotal then return k end
        if k + quantity + 1 <= #units then
            window = window - units[k + 1] + units[k + quantity + 1]
        end
    end
    return #units
end

-- A copy of the rows without the `k` cheapest units (what's left after others bought them).
function ns.RemoveCheapest(rows, k)
    local left = {}
    for _, row in ipairs(rows) do
        local remove = math.min(k, row.quantity)
        k = k - remove
        if row.quantity > remove then
            local copy = {}
            for key, v in pairs(row) do copy[key] = v end
            copy.quantity = row.quantity - remove
            table.insert(left, copy)
        end
    end
    return left
end

--[[
  Normal items (gear etc.): each auction is bought whole, by its auctionID.
  An auction may be a stack, so we compare the price per item.

  rows: { {auctionID = id, buyout = copper or nil, quantity = n, unitPrice = copper or nil}, ... }
  returns nil or { kind = "item", auctions = { row, row, ... }, quantity = n, totalCost = copper }
]]
function ns.BuildItemPlan(rows, limits)
    if not LimitsUsable(limits) then return nil end

    -- Only auctions with a buyout price can be bought instantly.
    local candidates = {}
    for _, row in ipairs(rows) do
        if row.buyout and row.buyout > 0 and row.unitPrice <= limits.maxUnitPrice then
            table.insert(candidates, row)
        end
    end
    table.sort(candidates, function(a, b) return a.unitPrice < b.unitPrice end)

    local picked, quantity, cost, highest = {}, 0, 0, 0
    for _, row in ipairs(candidates) do
        local fitsQuantity = quantity + row.quantity <= limits.maxQuantity
        local fitsTotal = limits.maxTotalPrice == 0 or cost + row.buyout <= limits.maxTotalPrice
        -- If a big stack doesn't fit we keep looking: a smaller one later might.
        if fitsQuantity and fitsTotal then
            table.insert(picked, row)
            quantity = quantity + row.quantity
            cost = cost + row.buyout
            highest = math.max(highest, row.unitPrice)
        end
    end

    if #picked == 0 then return nil end
    return { kind = "item", auctions = picked, quantity = quantity, totalCost = cost, highestUnitPrice = highest }
end
