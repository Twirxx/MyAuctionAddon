--[[
  Purchase.lua: the "flow" behind the big button.

  The big button is ONE button that always sits in the same spot. What it does depends on
  the current step ("state"):

    idle       -> shows "Search"           click: search the AH for the selected item
    searching  -> "Searching..."           (disabled, waiting for results)
    ready      -> "Buy 37 for 45g"         click: ask the server for the exact price
    quoting    -> "Checking price..."      (disabled, waiting for the server)
    confirm    -> "CONFIRM 37 for 45g"     click: actually buy
    buying     -> "Buying..."              (disabled, waiting for the result)

  Fast mode (on by default, /maa fast toggles it), for stackable goods:
    - the exact price is requested automatically as soon as the search finds something,
      so you go straight from Search to CONFIRM (one click less)
    - if someone else was faster and the price went up, it searches again by itself
      (up to MAX_RETRIES times), so you just keep your mouse on the button
  Asking for a price and searching are not buying. The purchase itself still only happens
  when YOU click CONFIRM.
]]
local _, ns = ...

local Flow = {
    state = "idle",
    rows = nil,     -- last search results
    kind = nil,     -- "commodity" or "item"
    plan = nil,     -- what we'd buy (from Logic.lua)
    status = "",    -- text shown above the button
}
ns.Flow = Flow

-- No artificial delay between clicks: the button reacts the moment it is enabled.
-- (While we wait for the Auction House, the button is disabled, so clicks then do nothing.)
local BUY_TIMEOUT = 8
local QUOTE_TIMEOUT = 3   -- seconds to wait for an automatic price check
local MAX_RETRIES = 5     -- automatic retries (smaller amount or new search) per Search click

local function FastMode()
    return MyAuctionAddonDB.fastMode ~= false -- on unless switched off
end

-- Counts state changes. A timeout remembers the number it started with, so it can tell
-- whether the flow has moved on in the meantime (then the timeout is outdated and does nothing).
local lastChange = 0

local function SetState(state, status)
    Flow.state = state
    if status then Flow.status = status end
    lastChange = lastChange + 1
    if ns.UI then ns.UI:Refresh() end
end

local function SelectedItemKey()
    local sel = MyAuctionAddonCharDB and MyAuctionAddonCharDB.selected
    if not sel then return nil end
    return C_AuctionHouse.MakeItemKey(sel.itemID, sel.itemLevel or 0, sel.itemSuffix or 0, sel.battlePetSpeciesID or 0)
end

local function SelectedLimits()
    local sel = MyAuctionAddonCharDB.selected
    return sel and ns:GetLimits(sel.itemID)
end

-------------------------------------------------------------------------------
-- Building the plan from results + limits
-------------------------------------------------------------------------------
-- capQuantity (optional): buy at most this many (used by TrySmaller after "price went up").
function Flow:RecomputePlan(capQuantity)
    -- Only while not in the middle of buying.
    if self.state ~= "idle" and self.state ~= "ready" then return end

    local limits = SelectedLimits()
    self.plan = nil
    local eligible, buyLimits, reducedByRule = 0, limits, false
    if self.rows and limits then
        -- "Buy less when many are found": maybe a smaller max amount for this buy.
        eligible = ns.CountEligible(self.rows, limits)
        buyLimits = ns.ReducedLimits(limits, eligible, MyAuctionAddonDB.reduce)
        reducedByRule = buyLimits ~= limits
        if capQuantity and capQuantity < buyLimits.maxQuantity then
            local capped = {}
            for k, v in pairs(buyLimits) do capped[k] = v end
            capped.maxQuantity = capQuantity
            buyLimits = capped
        end
        if self.kind == "commodity" then
            self.plan = ns.BuildCommodityPlan(self.rows, buyLimits)
        elseif self.kind == "item" then
            self.plan = ns.BuildItemPlan(self.rows, buyLimits)
            if self.plan then self.plan.index = 1 end
        end
    end

    if self.plan then
        local plan = self.plan
        plan.searchCost = plan.totalCost -- remembered for the log; totalCost may change after the quote
        if plan.kind == "commodity" then
            -- The highest server price we still accept (see Logic.lua). Uses your REAL limits,
            -- so the cushion left by "buy less" also lets a slightly higher price through.
            plan.allowedTotal = ns.CommodityAllowedTotal(self.rows, limits, plan.quantity)
        end
        local how = plan.kind == "commodity" and "stackable"
            or ("%d auction(s), bought whole"):format(#plan.auctions)
        local amount = tostring(plan.quantity)
        if reducedByRule then
            local r = MyAuctionAddonDB.reduce
            amount = ("%d of %d (buying less: %d / %d%%)"):format(plan.quantity, eligible, r.threshold, r.percent)
        end
        SetState("ready", ("%s item(s) at or under your price, highest %s each (%s)."):format(
            amount, ns.FormatMoney(plan.highestUnitPrice), how))
    elseif self.rows then
        local status
        if not limits or limits.maxUnitPrice <= 0 then
            status = "Set a max price per item first."
        elseif #self.rows == 0 then
            status = "No auctions found."
        else
            local cheapest
            for _, row in ipairs(self.rows) do
                if row.unitPrice and (not cheapest or row.unitPrice < cheapest) then cheapest = row.unitPrice end
            end
            status = cheapest and ("Cheapest is " .. ns.FormatMoney(cheapest) .. " each, above your limit.")
                or "No buyout auctions found."
        end
        SetState("idle", status)
    else
        SetState("idle")
    end
end

-- Called when the selected item changes: forget the old results.
function Flow:Reset(status)
    if self.state == "quoting" or self.state == "confirm" then
        if self.kind == "commodity" then C_AuctionHouse.CancelCommoditiesPurchase() end
    end
    ns.Search:Cancel()
    self.rows, self.kind, self.plan = nil, nil, nil
    SetState("idle", status or "")
end

-------------------------------------------------------------------------------
-- Searching
-------------------------------------------------------------------------------
function Flow:StartSearch()
    local itemKey = SelectedItemKey()
    if not itemKey then
        SetState("idle", "Choose an item first.")
        return
    end

    local result = ns.Search:ForItem(itemKey, function(kind, rows)
        self.kind, self.rows = kind, rows
        self.state = "idle" -- allow RecomputePlan to run
        self:RecomputePlan()
        -- Fast mode: ask for the exact price right away instead of waiting for a Buy click.
        if FastMode() and self.state == "ready" and self.plan.kind == "commodity" then
            self:RequestQuote(true)
        end
    end)

    if result == "waiting" then
        SetState("searching", "The Auction House is busy, searching in a moment...")
    else
        self:OnSearchSent()
    end
end

function Flow:OnSearchSent()
    SetState("searching", "Searching...")
end

-------------------------------------------------------------------------------
-- Buying (every function here runs only from your click)
-------------------------------------------------------------------------------
local function CurrentAuction()
    return Flow.plan.auctions[Flow.plan.index]
end

-- Ask the server for the exact total. The answer arrives as COMMODITY_PRICE_UPDATED.
-- auto = true when fast mode asks by itself (not from your click).
function Flow:RequestQuote(auto)
    local plan, sel = self.plan, MyAuctionAddonCharDB.selected
    C_AuctionHouse.StartCommoditiesPurchase(sel.itemID, plan.quantity)
    SetState("quoting", "Checking the current price...")

    if auto then
        -- If the game doesn't allow the automatic price check (or doesn't answer),
        -- fall back to the normal Buy button.
        local started = lastChange
        C_Timer.After(QUOTE_TIMEOUT, function()
            if self.state == "quoting" and lastChange == started then
                C_AuctionHouse.CancelCommoditiesPurchase()
                self:AutoQuoteFailed()
            end
        end)
    end
end

function Flow:AutoQuoteFailed()
    ns:Count("noAnswer")
    self.autoQuoteFailures = (self.autoQuoteFailures or 0) + 1
    if self.autoQuoteFailures >= 2 then
        MyAuctionAddonDB.fastMode = false
        ns.Print("The automatic price check doesn't work here, so fast mode is now off. (/maa fast turns it back on)")
    end
    SetState("ready", "Price check didn't answer. Click Buy.")
end

-- If the game blocks the automatic price check, turn fast mode off straight away.
ns:On("ADDON_ACTION_BLOCKED", function(addon, func)
    if addon == "MyAuctionAddon" and tostring(func):find("StartCommoditiesPurchase") then
        Flow.autoQuoteFailures = 1
        if Flow.state == "quoting" then Flow:AutoQuoteFailed() end
    end
end)

-- After "price went up" or "auctions gone": search again by itself, a few times.
function Flow:RetryOrStop(reason)
    self:Done() -- cancels the pending price check
    self.retries = (self.retries or 0) + 1
    if FastMode() and self.retries <= MAX_RETRIES then
        self:StartSearch()
        self.status = ("%s Searching again (%d/%d)..."):format(reason, self.retries, MAX_RETRIES)
        if ns.UI then ns.UI:Refresh() end
    else
        SetState("idle", reason .. " Search again.")
    end
end

-- After "price went up" or "auctions gone": others bought some of the cheap units. Instead
-- of searching again, work out how many they took (from the server's price) and ask the price
-- for what's left at or under your max. No new search, so it's faster. In fast mode the price
-- check starts by itself: your next click is CONFIRM, just for a smaller amount.
-- quoteTotal: the server's (too high) price, or nil if it gave none (then: half the amount).
function Flow:TrySmaller(reason, quoteTotal)
    local plan, rows = self.plan, self.rows
    if not (plan and plan.kind == "commodity" and rows) or (self.retries or 0) >= MAX_RETRIES then
        return self:RetryOrStop(reason)
    end
    self.retries = (self.retries or 0) + 1

    local oldQuantity = plan.quantity
    local taken = quoteTotal and ns.EstimateTaken(rows, oldQuantity, quoteTotal) or 0
    self:Done() -- cancels the pending price check
    self.rows = ns.RemoveCheapest(rows, taken)
    -- Always really smaller; if we couldn't tell how many were taken, try half.
    self:RecomputePlan(taken > 0 and oldQuantity - 1 or math.floor(oldQuantity / 2))

    if not self.plan then
        -- Nothing at your price left in what we saw: search again for fresh listings.
        self.retries = self.retries - 1
        return self:RetryOrStop(reason)
    end
    local status = ("%s Trying %d instead (%d/%d)..."):format(reason, self.plan.quantity, self.retries, MAX_RETRIES)
    if FastMode() and self.plan.kind == "commodity" then
        self:RequestQuote(true)
    end
    self.status = status
    if ns.UI then ns.UI:Refresh() end
end

function Flow:ClickBuy()
    local plan = self.plan
    if plan.kind == "commodity" then
        self:RequestQuote(false)
    else
        local auction = CurrentAuction()
        SetState("confirm", ("Buy %d for %s?"):format(auction.quantity, ns.FormatMoney(auction.buyout)))
    end
end

function Flow:ClickConfirm()
    local plan, sel = self.plan, MyAuctionAddonCharDB.selected
    -- Note your gold right before buying, to work out later what was actually paid.
    self.moneyBefore = GetMoney()
    self.pendingEntry = nil
    if plan.kind == "commodity" then
        self.purchase = { quantity = plan.quantity, searchCost = plan.searchCost, acceptedCost = plan.totalCost }
        C_AuctionHouse.ConfirmCommoditiesPurchase(sel.itemID, plan.quantity)
    else
        local auction = CurrentAuction()
        -- (For whole auctions, the search price and the confirmed price are the same buyout.)
        self.purchase = { quantity = auction.quantity, searchCost = auction.buyout, acceptedCost = auction.buyout }
        C_AuctionHouse.PlaceBid(auction.auctionID, auction.buyout)
    end
    SetState("buying", "Buying...")

    -- Safety net in case the game never reports back.
    local started = lastChange
    C_Timer.After(BUY_TIMEOUT, function()
        if self.state == "buying" and lastChange == started then
            local spent = self.moneyBefore and (self.moneyBefore - GetMoney()) or 0
            if spent > 0 then
                -- No "succeeded" message, but the gold is gone: it was bought. Log it anyway.
                ns.Debug("No success event, but gold went down by " .. spent .. " copper: logging it")
                ns:Count("bought")
                self:LogPurchase()
                self:Done(("|cff00ff00Bought|r (paid %s)."):format(ns.FormatMoney(spent)))
            else
                ns:Count("noAnswer")
                self:Done("No answer from the server. Search again to check.")
            end
        end
    end)
end

function Flow:Cancel()
    if self.state == "quoting" or self.state == "confirm" then
        self:Done("Cancelled.")
    end
end

-- Back to "Search". The old results are cleared: after a purchase they're out of date, and
-- keeping them could offer auctions that are already gone. Press Search for fresh ones.
function Flow:Done(status)
    if (self.state == "quoting" or self.state == "confirm") and self.plan and self.plan.kind == "commodity" then
        C_AuctionHouse.CancelCommoditiesPurchase()
    end
    self.plan = nil
    self.rows = nil
    SetState("idle", status)
end

-- The one entry point for the big button.
function Flow:Click()
    if self.state == "idle" then
        self.retries = 0
        -- Remember it for the "recently searched" list (only your own presses, not retries).
        local itemKey = SelectedItemKey()
        if itemKey then
            ns:AddRecent(itemKey)
            if ns.UI and ns.UI.OnRecentChanged then ns.UI:OnRecentChanged() end
        end
        self:StartSearch()
    elseif self.state == "ready" then
        self:ClickBuy()
    elseif self.state == "confirm" then
        self:ClickConfirm()
    end
end

-------------------------------------------------------------------------------
-- Server answers
-------------------------------------------------------------------------------
-- The exact price for the commodity amount we asked for. It arrives after our price check
-- ("quoting"), and the server may send a new one while CONFIRM is showing if the price changes.
ns:On("COMMODITY_PRICE_UPDATED", function(unitPrice, totalPrice)
    if Flow.state ~= "quoting" and Flow.state ~= "confirm" then return end
    local plan = Flow.plan
    -- Someone else bought so many cheap ones that our amount now needs units above
    -- your max price (or above your max total): don't offer it.
    local allowed = plan.allowedTotal or plan.searchCost
    if totalPrice > allowed then
        ns.Debug(("Quote %d > allowed %d copper"):format(totalPrice, allowed))
        ns:Count("priceRose")
        Flow:TrySmaller("Price went up (someone was faster).", totalPrice)
        return
    end
    local changed = Flow.state == "confirm" and totalPrice ~= plan.totalCost
    plan.totalCost = totalPrice
    Flow.autoQuoteFailures = 0
    if changed then
        SetState("confirm", ("Price changed to %s, still within your limits."):format(ns.FormatMoney(totalPrice)))
    else
        SetState("confirm", ("Buy %d for %s?"):format(plan.quantity, ns.FormatMoney(totalPrice)))
    end
end)

ns:On("COMMODITY_PRICE_UNAVAILABLE", function()
    if Flow.state == "quoting" or Flow.state == "confirm" then
        ns:Count("gone")
        Flow:TrySmaller("Not enough left (someone was faster).")
    end
end)

-------------------------------------------------------------------------------
-- Logging a purchase with what you actually paid
-------------------------------------------------------------------------------
-- The gold change can arrive just before or just after the "purchase succeeded" message,
-- so we handle both orders: the paid amount is filled into the log entry when it's known.
local function MoneySpent()
    if not Flow.moneyBefore then return nil end
    local spent = Flow.moneyBefore - GetMoney()
    return spent > 0 and spent or nil
end

-- Logs the purchase you just confirmed (Flow.purchase, set in ClickConfirm). Runs once per Confirm.
function Flow:LogPurchase()
    local p = self.purchase
    if not p then return end
    self.purchase = nil
    local entry = ns:AddLogEntry({
        itemID = MyAuctionAddonCharDB.selected.itemID,
        quantity = p.quantity,
        searchCost = p.searchCost,
        acceptedCost = p.acceptedCost,
        paidCost = MoneySpent(), -- nil if the gold hasn't changed yet
    })
    ns.Debug(("Logged purchase: %d items, accepted %s"):format(p.quantity, ns.FormatMoneyPlain(p.acceptedCost)))
    if entry.paidCost then
        Flow.moneyBefore = nil
    else
        Flow.pendingEntry = entry -- PLAYER_MONEY below fills it in
        -- If no gold change ever arrives, stop waiting (it stays "?" in the log).
        C_Timer.After(5, function()
            if Flow.pendingEntry == entry then
                Flow.pendingEntry, Flow.moneyBefore = nil, nil
            end
        end)
    end
end

ns:On("PLAYER_MONEY", function()
    local entry = Flow.pendingEntry
    if not entry then return end
    entry.paidCost = MoneySpent()
    if entry.paidCost then
        Flow.pendingEntry, Flow.moneyBefore = nil, nil
        if ns.UI then ns.UI:ShowLog() end
    end
end)

ns:On("COMMODITY_PURCHASE_SUCCEEDED", function()
    if Flow.state == "buying" then
        ns:Count("bought")
        -- totalCost is the exact price the server quoted before you confirmed.
        Flow:LogPurchase()
        Flow:Done(("|cff00ff00Bought %d for %s.|r"):format(Flow.plan.quantity, ns.FormatMoney(Flow.plan.totalCost)))
    end
end)

-- The server refused the purchase: usually someone else bought some of the cheap units
-- between the price check and your CONFIRM, so it would have cost more than the quote.
-- Nothing was bought, so in fast mode we search and check the price again right away:
-- your next click is a CONFIRM again.
ns:On("COMMODITY_PURCHASE_FAILED", function()
    if Flow.state == "buying" then
        ns:Count("failed")
        Flow.moneyBefore, Flow.purchase = nil, nil
        Flow:RetryOrStop("|cffff3333Purchase failed|r (someone was faster).")
    end
end)

-- Error messages from the server. The text is kept for the counter's tooltip.
-- AUCTION_HOUSE_SHOW_ERROR gives a number; Enum.AuctionHouseError tells us its name.
local function ErrorName(code)
    for name, value in pairs((Enum and Enum.AuctionHouseError) or {}) do
        if value == code then return name end
    end
    return "error " .. tostring(code)
end

ns:On("AUCTION_HOUSE_SHOW_ERROR", function(code)
    if Flow.state == "idle" then return end
    ns:NoteError(ErrorName(code))
    -- A normal item auction couldn't be bought (e.g. already sold): don't wait for the timeout.
    if Flow.state == "buying" and Flow.plan and Flow.plan.kind == "item" then
        ns:Count("failed")
        Flow.moneyBefore, Flow.purchase = nil, nil
        Flow:Done("|cffff3333Purchase failed|r (auction gone?). Search again.")
    end
end)

ns:On("UI_ERROR_MESSAGE", function(_, message)
    if Flow.state ~= "idle" and message then ns:NoteError(message) end
end)

-- A normal item auction was bought. If the plan has more auctions, offer the next one.
ns:On("AUCTION_HOUSE_PURCHASE_COMPLETED", function(auctionID)
    if Flow.state ~= "buying" or not Flow.plan or Flow.plan.kind ~= "item" then return end
    local plan = Flow.plan
    local bought = CurrentAuction()
    if bought.auctionID ~= auctionID then return end
    ns:Count("bought")
    -- Each auction you confirm is one transaction in the log.
    Flow:LogPurchase()

    plan.index = plan.index + 1
    if plan.index <= #plan.auctions then
        local left = 0
        for i = plan.index, #plan.auctions do left = left + plan.auctions[i].quantity end
        SetState("ready", ("|cff00ff00Bought!|r %d more within your limits."):format(left))
    else
        Flow:Done(("|cff00ff00Bought %d for %s.|r"):format(plan.quantity, ns.FormatMoney(plan.totalCost)))
    end
end)

ns:On("AUCTION_HOUSE_CLOSED", function()
    Flow:Reset()
end)

-- With /maa debug on, print every purchase-related message the game sends, so we can see
-- which ones WoW: Forever actually uses.
for _, event in ipairs({
    "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE", "COMMODITY_PURCHASE_SUCCEEDED",
    "COMMODITY_PURCHASE_FAILED", "AUCTION_HOUSE_PURCHASE_COMPLETED", "AUCTION_HOUSE_SHOW_ERROR",
    "AUCTION_HOUSE_SHOW_NOTIFICATION", "PLAYER_MONEY",
}) do
    ns:On(event, function(...)
        local args = {}
        for i = 1, select("#", ...) do args[i] = tostring((select(i, ...))) end
        ns.Debug(("event %s (%s) state=%s"):format(event, table.concat(args, ", "), Flow.state))
    end)
end
