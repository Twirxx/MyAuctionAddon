--[[
  Search.lua: asks the Auction House server for listings and reads the answers.

  Talking to the AH is asynchronous: we SEND a query, and some time later the game fires
  an event when the results have arrived. So nothing here returns results directly:
  results are handed to a callback once they're in.

  Two kinds of searches:
    - ns.Search:ForItem(itemKey, callback)  every auction of ONE item (used for buying)
    - ns.Search:ByName(text, callback)      find items by name (used to pick the item)
]]
local _, ns = ...

local Search = {}
ns.Search = Search

local SEARCH_TIMEOUT = 6 -- seconds before we give up waiting for an answer

local PRICE_SORT = {
    -- (the "or 0" keeps the file from erroring on clients without the modern AH API)
    { sortOrder = Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price or 0, reverseSort = false },
}

-- The AH lets you send only so many queries at a time ("throttling").
local function ServerReady()
    return C_AuctionHouse.IsThrottledMessageSystemReady()
end

-------------------------------------------------------------------------------
-- Searching one item
-------------------------------------------------------------------------------
-- Every search gets a number, so a late answer to an old search can be recognised and ignored.
local searchCounter = 0

function Search:ForItem(itemKey, callback)
    if not ServerReady() then
        -- Remember it and send it as soon as the server says it's ready again.
        self.waiting = { itemKey = itemKey, callback = callback }
        return "waiting"
    end
    self.waiting = nil

    searchCounter = searchCounter + 1
    local myNumber = searchCounter
    self.current = { itemKey = itemKey, callback = callback, number = myNumber }

    C_AuctionHouse.SendSearchQuery(itemKey, PRICE_SORT, true)
    ns.Debug("Search sent for itemID " .. itemKey.itemID)

    -- Safety net: if no answer arrives, report "no results" instead of hanging forever.
    C_Timer.After(SEARCH_TIMEOUT, function()
        if self.current and self.current.number == myNumber then
            ns.Debug("Search timed out")
            self:Finish("unknown", {})
        end
    end)
    return "sent"
end

function Search:Finish(kind, rows)
    local current = self.current
    self.current = nil
    if current then
        current.callback(kind, rows)
    end
end

function Search:Cancel()
    self.current = nil
    self.waiting = nil
end

-- Answer for stackable goods (commodities).
ns:On("COMMODITY_SEARCH_RESULTS_UPDATED", function(itemID)
    local current = Search.current
    if not current or current.itemKey.itemID ~= itemID then return end

    local rows = {}
    for i = 1, C_AuctionHouse.GetNumCommoditySearchResults(itemID) do
        local info = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
        if info then
            -- You can't buy your own auctions, so leave those units out.
            local buyable = info.quantity - (info.numOwnerItems or 0)
            if buyable > 0 then
                table.insert(rows, { unitPrice = info.unitPrice, quantity = buyable })
            end
        end
    end
    Search:Finish("commodity", rows)
end)

-- Answer for normal items (gear etc.).
ns:On("ITEM_SEARCH_RESULTS_UPDATED", function(itemKey)
    local current = Search.current
    if not current or not itemKey or current.itemKey.itemID ~= itemKey.itemID then return end

    local rows = {}
    for i = 1, C_AuctionHouse.GetNumItemSearchResults(current.itemKey) do
        local info = C_AuctionHouse.GetItemSearchResultInfo(current.itemKey, i)
        if info and not info.containsOwnerItem then
            local quantity = info.quantity or 1
            local buyout = info.buyoutAmount
            table.insert(rows, {
                auctionID = info.auctionID,
                buyout = buyout,
                quantity = quantity,
                -- Round UP: a stack of 3 for 4g 80s 01c costs a bit MORE than 1g 60s each,
                -- so it must not count as "1g 60s each" when checking your limit.
                unitPrice = buyout and math.ceil(buyout / quantity) or nil,
                bid = info.bidAmount or info.minBid,
            })
        end
    end
    Search:Finish("item", rows)
end)

ns:On("AUCTION_HOUSE_THROTTLED_SYSTEM_READY", function()
    local waiting = Search.waiting
    if waiting then
        Search:ForItem(waiting.itemKey, waiting.callback)
        if ns.Flow then ns.Flow:OnSearchSent() end
    elseif Search.waitingBrowse then
        local w = Search.waitingBrowse
        Search:ByName(w.text, w.callback)
    end
end)

-------------------------------------------------------------------------------
-- Searching by name (to pick the item)
-------------------------------------------------------------------------------
function Search:ByName(text, callback)
    if not ServerReady() then
        self.waitingBrowse = { text = text, callback = callback }
        return
    end
    self.waitingBrowse = nil
    self.browseCallback = callback
    C_AuctionHouse.SendBrowseQuery({
        searchString = text,
        sorts = PRICE_SORT,
        filters = {},
        itemClassFilters = {},
    })
end

ns:On("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", function()
    local callback = Search.browseCallback
    if not callback then return end -- this browse was started by Blizzard's own UI
    Search.browseCallback = nil
    callback(C_AuctionHouse.GetBrowseResults() or {})
end)
