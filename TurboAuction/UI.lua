--[[
  UI.lua: everything you see.

  We add a "Quick Buy" tab to the Auction House window. Clicking it shows our panel on top of
  Blizzard's content. The panel has three columns:
    1. Choose item   (drag an item in, shift-click a link, or search by name)
    2. Limits        (max price per item, max amount, max total)
    3. Auctions      (what's listed, green = within your price limit)
  ...and the big button at the bottom right, which is the ONE spot you click.

  Frames 101: CreateFrame(type, globalName, parent, template) makes a UI element.
  :SetPoint(point, relativeTo, relativePoint, x, y) places it relative to another frame.
  Negative y moves DOWN.
]]
local _, ns = ...

local UI = {}
ns.UI = UI

local NUM_BROWSE_ROWS = 10 -- (12 before; 2 rows made room for the "buy less" setting)
local NUM_RESULT_ROWS = 14
local ROW_HEIGHT = 18

-- Bottom area, measured in pixels UP from the bottom edge of the panel. Everything here is
-- anchored to the bottom, so the log and the status line can never overlap:
--   big button:  20 .. 68
--   status line: top at STATUS_TOP, room for 2 lines below it (down to just above the button)
--   one empty line
--   log:         last row ends at LOG_BOTTOM, the other rows stack upwards
local BIG_BUTTON_BOTTOM, BIG_BUTTON_HEIGHT = 20, 48
local STATUS_TOP = BIG_BUTTON_BOTTOM + BIG_BUTTON_HEIGHT + 36
local LOG_ROW_HEIGHT = 15
local LOG_BOTTOM = STATUS_TOP + LOG_ROW_HEIGHT -- one line of space above the status line
local COL2_X = 300

-- Some item functions moved into C_Item in newer clients; use whichever exists.
local GetItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetItemIcon = (C_Item and C_Item.GetItemIconByID) or GetItemIcon
local GetDetailedItemLevelInfo = (C_Item and C_Item.GetDetailedItemLevelInfo) or GetDetailedItemLevelInfo

-------------------------------------------------------------------------------
-- Small building blocks
-------------------------------------------------------------------------------
local function Label(parent, text, font)
    local fs = parent:CreateFontString(nil, "OVERLAY", font or "GameFontNormal")
    fs:SetText(text)
    fs:SetJustifyH("LEFT")
    return fs
end

-- Puts a tiling texture on `tex`; if the file doesn't exist in this client, a plain colour
-- (grey level `fallback`, transparency `alpha`) is used instead.
local function TiledTexture(tex, file, fallback, alpha)
    if tex:SetTexture(file, "REPEAT", "REPEAT") then
        if tex.SetHorizTile then tex:SetHorizTile(true); tex:SetVertTile(true) end
        tex:SetAlpha(alpha)
    else
        tex:SetColorTexture(fallback, fallback, fallback, alpha)
    end
end

-- A framed box drawn on the panel itself (textures, not a separate frame, so the panel's
-- texts stay on top of it): darker stone inside, a grey line with a dark line inside it, and
-- a darker header strip at the top for the column title.
-- x/top: top-left corner from the panel's top-left (or, if fromRight, x from the right edge).
-- rightPoint/right: the right edge, from the panel's TOPLEFT or TOPRIGHT. bottom: up from the bottom.
local function Box(p, x, top, rightPoint, right, bottom, fromRight)
    local function Place(tex)
        tex:SetPoint("TOPLEFT", p, fromRight and "TOPRIGHT" or "TOPLEFT", x, top)
        tex:SetPoint("BOTTOMRIGHT", p, rightPoint == "TOPRIGHT" and "BOTTOMRIGHT" or "BOTTOMLEFT", right, bottom)
    end
    local fill = p:CreateTexture(nil, "BACKGROUND", nil, 1)
    Place(fill)
    TiledTexture(fill, "Interface\\FrameGeneral\\UI-Background-Marble", 0.12, 1)
    fill:SetVertexColor(0.55, 0.55, 0.55)

    local frame = CreateFrame("Frame", nil, p) -- invisible; only used to anchor the lines
    Place(frame)
    local function Line(r, g, b, a, inset, side)
        local t = p:CreateTexture(nil, "BORDER", nil, inset)
        t:SetColorTexture(r, g, b, a)
        if side == "TOP" or side == "BOTTOM" then
            t:SetPoint(side .. "LEFT", frame, side .. "LEFT", inset, side == "TOP" and -inset or inset)
            t:SetPoint(side .. "RIGHT", frame, side .. "RIGHT", -inset, side == "TOP" and -inset or inset)
            t:SetHeight(1)
        else
            t:SetPoint("TOP" .. side, frame, "TOP" .. side, side == "LEFT" and inset or -inset, -inset)
            t:SetPoint("BOTTOM" .. side, frame, "BOTTOM" .. side, side == "LEFT" and inset or -inset, inset)
            t:SetWidth(1)
        end
    end
    for _, side in ipairs({ "TOP", "BOTTOM", "LEFT", "RIGHT" }) do
        Line(0.45, 0.43, 0.40, 1, 0, side) -- outer grey line
        Line(0, 0, 0, 0.9, 1, side)        -- inner dark line
    end

    local header = p:CreateTexture(nil, "BACKGROUND", nil, 2)
    header:SetPoint("TOPLEFT", frame, "TOPLEFT", 2, -2)
    header:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -2, -2)
    header:SetHeight(24)
    header:SetColorTexture(0, 0, 0, 0.45)
    local headerLine = p:CreateTexture(nil, "BORDER", nil, 2)
    headerLine:SetPoint("TOPLEFT", header, "BOTTOMLEFT")
    headerLine:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT")
    headerLine:SetHeight(1)
    headerLine:SetColorTexture(0.45, 0.43, 0.40, 0.6)
end

local function EditBox(parent, width)
    local box = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    box:SetSize(width, 20)
    box:SetAutoFocus(false)
    box:SetScript("OnEscapePressed", box.ClearFocus)
    return box
end

local function Button(parent, text, width, height)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(width, height or 22)
    b:SetText(text)
    return b
end

-------------------------------------------------------------------------------
-- Selecting an item
-------------------------------------------------------------------------------
-- sel = { itemID, itemLevel, itemSuffix, battlePetSpeciesID } (the parts of an AH "itemKey")
function UI:SelectItem(sel)
    TurboAuctionCharDB.selected = sel
    ns.Flow:Reset("Item selected. Set your limits, then press Search.")
    self:ShowSelectedItem()
    self:LoadLimits()
    -- Item found: put the recently searched list back instead of the Find results.
    if self.panel.browseMode ~= "recent" then
        self.panel.nameBox:SetText("")
        self:ShowRecent()
    end
end

function UI:SelectItemFromLink(link)
    local itemID = link and tonumber(link:match("item:(%d+)"))
    if not itemID then return end

    -- Gear is listed per item level, so it needs the level in its key. Other items use 0.
    local itemLevel = 0
    local equipLoc = select(9, GetItemInfo(link))
    if equipLoc and equipLoc ~= "" and GetDetailedItemLevelInfo then
        itemLevel = GetDetailedItemLevelInfo(link) or 0
    end
    self:SelectItem({ itemID = itemID, itemLevel = itemLevel, itemSuffix = 0, battlePetSpeciesID = 0 })
end

-- Shows icon and name. Item names may not be loaded yet; then we wait for them.
function UI:ShowSelectedItem()
    local sel = TurboAuctionCharDB.selected
    local p = self.panel
    if not sel then
        p.itemIcon:SetTexture(nil)
        p.itemName:SetText("|cff888888No item selected|r")
        return
    end
    p.itemIcon:SetTexture(GetItemIcon(sel.itemID))
    local name, _, quality = GetItemInfo(sel.itemID)
    if name then
        local color = ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality]
        p.itemName:SetText(color and color.hex and (color.hex .. name .. "|r") or name)
    else
        p.itemName:SetText("Loading...")
        if Item and Item.CreateFromItemID then
            Item:CreateFromItemID(sel.itemID):ContinueOnItemLoad(function() self:ShowSelectedItem() end)
        end
    end
end

-- Taking an item that is held on the mouse cursor (dragged from your bags).
local function TakeCursorItem()
    local kind, _, link = GetCursorInfo()
    if kind == "item" and link then
        ClearCursor()
        UI:SelectItemFromLink(link)
    end
end

-------------------------------------------------------------------------------
-- Limits
-------------------------------------------------------------------------------
function UI:LoadLimits()
    local p = self.panel
    local sel = TurboAuctionCharDB.selected
    local enabled = sel ~= nil
    for _, box in ipairs({ p.unitBox, p.qtyBox, p.totalBox }) do
        box:SetEnabled(enabled)
        if not enabled then box:SetText("") end
    end
    if not sel then return end

    local limits = ns:GetLimits(sel.itemID)
    p.unitBox:SetText(limits.maxUnitPrice > 0 and ns.FormatMoneyPlain(limits.maxUnitPrice) or "")
    p.qtyBox:SetText(tostring(limits.maxQuantity))
    p.totalBox:SetText(limits.maxTotalPrice > 0 and ns.FormatMoneyPlain(limits.maxTotalPrice) or "")
end

-- Reads the three boxes, saves valid values, and puts back the old value for invalid input.
function UI:SaveLimits()
    local p = self.panel
    local sel = TurboAuctionCharDB.selected
    if not sel then return end
    local limits = ns:GetLimits(sel.itemID)

    local unit = ns.ParseMoney(p.unitBox:GetText())
    if unit then limits.maxUnitPrice = unit end

    local qty = tonumber(p.qtyBox:GetText())
    if qty and qty >= 1 then limits.maxQuantity = math.floor(qty) end

    local total = ns.ParseMoney(p.totalBox:GetText())
    if total then limits.maxTotalPrice = total end

    self:LoadLimits()      -- show the cleaned-up values
    ns.Flow:RecomputePlan() -- and re-check the current results against them
end

-- anchorIsBox: the previous row's edit box is indented 6px, so step back to line up.
local function LimitBox(parent, labelText, hint, anchor, anchorIsBox)
    local label = Label(parent, labelText)
    label:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", anchorIsBox and -6 or 0, -10)
    local box = EditBox(parent, 120)
    box:SetPoint("TOPLEFT", label, "BOTTOMLEFT", 6, -4)
    local hintText = Label(parent, hint, "GameFontDisableSmall")
    hintText:SetPoint("LEFT", box, "RIGHT", 8, 0)
    box:SetScript("OnEnterPressed", function(b) b:ClearFocus() end)
    box:SetScript("OnEditFocusLost", function() UI:SaveLimits() end)
    return box, box -- second value: anchor for the next row
end

-------------------------------------------------------------------------------
-- Browse (find item by name) list
-------------------------------------------------------------------------------
-- New search results: show them from the top.
function UI:SetBrowseResults(results)
    self.panel.browseMode = "find"
    self.panel.browseOffset = 0
    self:ShowBrowseResults(results)
end

-- Shows the recently searched items in the same list (they look like Find results).
function UI:ShowRecent()
    local p = self.panel
    if not p then return end
    local results = {}
    for _, key in ipairs(TurboAuctionDB.recent or {}) do
        table.insert(results, { itemKey = key })
    end
    p.browseMode = "recent"
    p.browseOffset = 0
    self:ShowBrowseResults(results)
end

-- Called after an item was added to the list: refresh it if it's what's on screen.
function UI:OnRecentChanged()
    if self.panel and self.panel.browseMode == "recent" then self:ShowRecent() end
end

-- Scroll the list by `delta` rows (mouse wheel: +1 = up, -1 = down).
function UI:ScrollBrowse(delta)
    local p = self.panel
    if not p.browseResults then return end
    local maxOffset = math.max(0, #p.browseResults - NUM_BROWSE_ROWS)
    p.browseOffset = math.min(maxOffset, math.max(0, (p.browseOffset or 0) - delta))
    self:ShowBrowseResults(p.browseResults)
end

-- Shows the rows starting at p.browseOffset (how far the list is scrolled down).
function UI:ShowBrowseResults(results)
    local p = self.panel
    p.browseResults = results
    local offset = p.browseOffset or 0

    -- Scroll bar: only shown when there are more results than rows.
    local maxOffset = math.max(0, #results - NUM_BROWSE_ROWS)
    p.browseScroll:SetShown(maxOffset > 0)
    p.browseScroll:SetMinMaxValues(0, maxOffset)
    p.browseScroll.updating = true -- SetValue below must not trigger another refresh
    p.browseScroll:SetValue(offset)
    p.browseScroll.updating = nil

    for i, row in ipairs(p.browseRows) do
        local result = results[offset + i]
        if result then
            local info = C_AuctionHouse.GetItemKeyInfo(result.itemKey)
            local name = info and info.itemName or GetItemInfo(result.itemKey.itemID) or "Loading..."
            row.text:SetText(name)
            row.icon:SetTexture(info and info.iconFileID or GetItemIcon(result.itemKey.itemID))
            row.itemKey = result.itemKey
            row:Show()
        else
            row:Hide()
        end
    end
    if p.browseMode == "recent" then
        p.browseHint:SetText(#results == 0 and "No recent searches yet."
            or "Recently searched (click to select):")
    elseif #results == 0 then
        p.browseHint:SetText("Nothing found.")
    elseif #results > NUM_BROWSE_ROWS then
        p.browseHint:SetText(("%d found (%d-%d). Scroll for more:"):format(#results, offset + 1,
            math.min(offset + NUM_BROWSE_ROWS, #results)))
    else
        p.browseHint:SetText("Click an item to select it:")
    end
end

-- Item names arrive a bit later; refresh the list when one does.
ns:On("ITEM_KEY_ITEM_INFO_RECEIVED", function()
    if UI.panel and UI.panel.browseResults then
        UI:ShowBrowseResults(UI.panel.browseResults)
    end
end)

-------------------------------------------------------------------------------
-- Auctions list (right column)
-------------------------------------------------------------------------------
function UI:ShowResults()
    local p = self.panel
    local rows = ns.Flow.rows or {}
    local sel = TurboAuctionCharDB.selected
    local maxUnit = sel and ns:GetLimits(sel.itemID).maxUnitPrice or 0

    -- Show cheapest first.
    local sorted = {}
    for _, r in ipairs(rows) do table.insert(sorted, r) end
    table.sort(sorted, function(a, b) return (a.unitPrice or math.huge) < (b.unitPrice or math.huge) end)

    for i, line in ipairs(p.resultRows) do
        local r = sorted[i]
        if r then
            line.qty:SetText(r.quantity .. " x")
            if r.unitPrice then
                line.price:SetText(ns.FormatMoney(r.unitPrice))
                local good = r.unitPrice <= maxUnit
                line.bg:SetColorTexture(good and 0 or 0.3, good and 0.4 or 0.3, 0, good and 0.35 or 0.15)
            else
                line.price:SetText("|cff888888bid only|r")
                line.bg:SetColorTexture(0.2, 0.2, 0.2, 0.15)
            end
            line:Show()
        else
            line:Hide()
        end
    end
    p.resultsFooter:SetText(#sorted > NUM_RESULT_ROWS and ("+ %d more"):format(#sorted - NUM_RESULT_ROWS) or "")
end

-------------------------------------------------------------------------------
-- Purchase log (middle column, under the limits)
-------------------------------------------------------------------------------
function UI:ShowLog()
    local p = self.panel
    if not p then return end
    local log = TurboAuctionDB.log
    for i, row in ipairs(p.logRows) do
        local e = log[i]
        row.entry = e
        if e then
            row.icon:SetTexture(GetItemIcon(e.itemID))
            row.time:SetText(date(ns.LOG_TIME_FORMAT, e.time))
            row.qty:SetText(e.quantity .. " x")
            -- Plain "1g 52s 30c" text: coin icons would not fit both prices in the column.
            local accepted = ns.AveragePrice(e, "acceptedCost")
            local paid = ns.AveragePrice(e, "paidCost")
            row.accepted:SetText(ns.FormatMoneyPlain(accepted))
            row.paid:SetText(paid and ns.FormatMoneyPlain(paid) or "?")
            -- Paid colour: white = same as accepted, red = more, green = less, grey = unknown.
            local paidTotal, acceptedTotal = e.paidCost, e.acceptedCost or e.totalCost
            if not paidTotal then
                row.paid:SetTextColor(0.5, 0.5, 0.5)
            elseif paidTotal > acceptedTotal then
                row.paid:SetTextColor(1, 0.3, 0.3)
            elseif paidTotal < acceptedTotal then
                row.paid:SetTextColor(0.3, 1, 0.3)
            else
                row.paid:SetTextColor(1, 1, 1)
            end
            row:Show()
        else
            row:Hide()
        end
    end
    p.logEmpty:SetShown(#log == 0)
end

-------------------------------------------------------------------------------
-- The big button: same spot for Search, Buy and Confirm
-------------------------------------------------------------------------------
function UI:Refresh()
    if not self.panel then return end
    local p, flow = self.panel, ns.Flow
    local b = p.bigButton
    local state = flow.state

    p.status:SetText(flow.status or "")
    p.cancelButton:SetShown(state == "quoting" or state == "confirm")

    if state == "idle" then
        b:SetText("Search")
        b:SetEnabled(TurboAuctionCharDB.selected ~= nil)
    elseif state == "searching" then
        b:SetText("Searching...")
        b:Disable()
    elseif state == "ready" then
        local plan = flow.plan
        local qty, cost = plan.quantity, plan.totalCost
        if plan.kind == "item" then
            local a = plan.auctions[plan.index]
            qty, cost = a.quantity, a.buyout
        end
        b:SetText(("|cff00ff00Buy %d for|r %s"):format(qty, ns.FormatMoney(cost)))
        b:Enable()
    elseif state == "quoting" then
        b:SetText("Checking price...")
        b:Disable()
    elseif state == "confirm" then
        local plan = flow.plan
        local qty, cost = plan.quantity, plan.totalCost
        if plan.kind == "item" then
            local a = plan.auctions[plan.index]
            qty, cost = a.quantity, a.buyout
        end
        b:SetText(("|cffffd100CONFIRM %d for|r %s"):format(qty, ns.FormatMoney(cost)))
        b:Enable()
    elseif state == "buying" then
        b:SetText("Buying...")
        b:Disable()
    end

    self:ShowResults()
end

-------------------------------------------------------------------------------
-- Building the panel
-------------------------------------------------------------------------------
function UI:CreatePanel()
    local p = CreateFrame("Frame", "TurboAuctionPanel", AuctionHouseFrame)
    self.panel = p
    -- Cover Blizzard's content area (below the title and tabs area, above the bottom tabs).
    p:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPLEFT", 6, -26)
    p:SetPoint("BOTTOMRIGHT", AuctionHouseFrame, "BOTTOMRIGHT", -6, 4)
    p:SetFrameStrata("HIGH") -- see UI:ShowPanel
    p:EnableMouse(true) -- so clicks don't fall through to Blizzard's frames underneath
    p:Hide()

    -- Background: fully opaque (nothing from other tabs shows through), with the same dark
    -- stone texture as Blizzard's and Auctionator's windows on top.
    local base = p:CreateTexture(nil, "BACKGROUND", nil, -8)
    base:SetAllPoints()
    base:SetColorTexture(0, 0, 0, 1)
    local bg = p:CreateTexture(nil, "BACKGROUND", nil, -7)
    bg:SetAllPoints()
    TiledTexture(bg, "Interface\\FrameGeneral\\UI-Background-Rock", 0.09, 1)

    -- Framed boxes around the three columns, like Auctionator's lists.
    -- (The title "Quick Buy" goes in the window's title bar, see UI:ShowPanel.)
    Box(p, 8, -32, "TOPLEFT", 290, BIG_BUTTON_BOTTOM + 24)   -- 1. item + settings (counter below it)
    Box(p, 294, -32, "TOPRIGHT", -215, LOG_BOTTOM - 8)       -- 2. limits + log
    Box(p, -211, -32, "TOPRIGHT", -8, LOG_BOTTOM - 8, true)  -- 3. auctions

    ---------------------------------------------------------------- column 1: item
    local col1 = Label(p, "1. Choose item")
    col1:SetPoint("TOPLEFT", 16, -40)

    local itemButton = CreateFrame("Button", nil, p)
    itemButton:SetSize(40, 40)
    itemButton:SetPoint("TOPLEFT", col1, "BOTTOMLEFT", 0, -8)
    local slotBg = itemButton:CreateTexture(nil, "BACKGROUND")
    slotBg:SetAllPoints()
    slotBg:SetColorTexture(0.2, 0.2, 0.2, 1)
    p.itemIcon = itemButton:CreateTexture(nil, "ARTWORK")
    p.itemIcon:SetAllPoints()
    itemButton:SetScript("OnReceiveDrag", TakeCursorItem)
    itemButton:SetScript("OnClick", TakeCursorItem)
    itemButton:SetScript("OnEnter", function(btn)
        local sel = TurboAuctionCharDB.selected
        GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
        if sel then
            GameTooltip:SetItemByID(sel.itemID)
        else
            GameTooltip:SetText("Drag an item from your bags here")
        end
        GameTooltip:Show()
    end)
    itemButton:SetScript("OnLeave", function() GameTooltip:Hide() end)

    p.itemName = Label(p, "", "GameFontHighlightLarge")
    p.itemName:SetPoint("LEFT", itemButton, "RIGHT", 10, 0)
    p.itemName:SetWidth(230)

    local findHint = Label(p, "Drag an item onto the square, shift-click\na link into the box, or search by name:", "GameFontHighlightSmall")
    findHint:SetPoint("TOPLEFT", itemButton, "BOTTOMLEFT", 0, -10)

    local nameBox = EditBox(p, 190)
    nameBox:SetPoint("TOPLEFT", findHint, "BOTTOMLEFT", 6, -6)
    p.nameBox = nameBox
    local findButton = Button(p, "Find", 70)
    findButton:SetPoint("LEFT", nameBox, "RIGHT", 6, 0)

    local function DoFind()
        local text = nameBox:GetText()
        nameBox:ClearFocus()
        if text == "" then
            UI:ShowRecent() -- empty box: bring the recently searched list back
            return
        end
        p.browseHint:SetText("Searching...")
        ns.Search:ByName(text, function(results) UI:SetBrowseResults(results) end)
    end
    nameBox:SetScript("OnEnterPressed", DoFind)
    findButton:SetScript("OnClick", DoFind)

    p.browseHint = Label(p, "", "GameFontDisableSmall")
    p.browseHint:SetPoint("TOPLEFT", nameBox, "BOTTOMLEFT", -6, -8)

    p.browseRows = {}
    for i = 1, NUM_BROWSE_ROWS do
        local row = CreateFrame("Button", nil, p)
        row:SetSize(254, ROW_HEIGHT) -- leaves room for the scroll bar on the right
        row:SetPoint("TOPLEFT", p.browseHint, "BOTTOMLEFT", 0, -4 - (i - 1) * ROW_HEIGHT)
        row:EnableMouseWheel(true)
        row:SetScript("OnMouseWheel", function(_, delta) UI:ScrollBrowse(delta) end)
        row.icon = row:CreateTexture(nil, "ARTWORK")
        row.icon:SetSize(16, 16)
        row.icon:SetPoint("LEFT")
        row.text = Label(row, "", "GameFontHighlightSmall")
        row.text:SetPoint("LEFT", row.icon, "RIGHT", 4, 0)
        row.text:SetWidth(230)
        row.text:SetWordWrap(false)
        row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        row:SetScript("OnClick", function(r, button)
            local k = r.itemKey
            if button == "RightButton" then
                -- Right-click in the recent list: remove that item from it.
                if p.browseMode == "recent" then
                    ns:RemoveRecent(k)
                    GameTooltip:Hide()
                    local offset = p.browseOffset
                    UI:ShowRecent()
                    UI:ScrollBrowse(-offset) -- stay roughly where you were
                end
                return
            end
            UI:SelectItem({ itemID = k.itemID, itemLevel = k.itemLevel, itemSuffix = k.itemSuffix,
                            battlePetSpeciesID = k.battlePetSpeciesID })
        end)
        row:SetScript("OnEnter", function(r)
            if p.browseMode ~= "recent" then return end
            GameTooltip:SetOwner(r, "ANCHOR_RIGHT")
            GameTooltip:SetText("Click: select this item")
            GameTooltip:AddLine("Right-click: remove from the list", 1, 1, 1)
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        row:Hide()
        p.browseRows[i] = row
    end

    -- Scroll bar right of the list: drag the handle, click the track, or use the mouse wheel
    -- anywhere over the list. Its value is how many rows are scrolled past at the top.
    local scroll = CreateFrame("Slider", nil, p)
    scroll:SetOrientation("VERTICAL")
    scroll:SetWidth(10)
    scroll:SetPoint("TOPLEFT", p.browseRows[1], "TOPRIGHT", 4, 0)
    scroll:SetPoint("BOTTOMLEFT", p.browseRows[NUM_BROWSE_ROWS], "BOTTOMRIGHT", 4, 0)
    local track = scroll:CreateTexture(nil, "BACKGROUND")
    track:SetAllPoints()
    track:SetColorTexture(0.15, 0.15, 0.15, 1)
    local thumb = scroll:CreateTexture(nil, "OVERLAY")
    thumb:SetColorTexture(0.6, 0.6, 0.6, 1)
    thumb:SetSize(10, 24)
    scroll:SetThumbTexture(thumb)
    scroll:SetValueStep(1)
    if scroll.SetObeyStepOnDrag then scroll:SetObeyStepOnDrag(true) end
    scroll:SetMinMaxValues(0, 0)
    scroll:SetValue(0)
    scroll:EnableMouseWheel(true)
    scroll:SetScript("OnMouseWheel", function(_, delta) UI:ScrollBrowse(delta) end)
    scroll:SetScript("OnValueChanged", function(s, value)
        if s.updating or not p.browseResults then return end
        p.browseOffset = math.floor(value + 0.5)
        UI:ShowBrowseResults(p.browseResults)
    end)
    scroll:Hide()
    p.browseScroll = scroll

    ---------------------------------------------------------------- column 2: limits
    -- (The "press Enter to save" hint is in the title, to leave room for the log below.)
    local col2 = Label(p, "2. Limits per item |cff888888(Enter saves)|r")
    col2:SetPoint("TOPLEFT", COL2_X, -40)

    local anchor
    p.unitBox, anchor = LimitBox(p, "Max price per item", "e.g. 1g 20s", col2)
    p.qtyBox, anchor = LimitBox(p, "Max amount per buy", "items", anchor, true)
    p.totalBox, anchor = LimitBox(p, "Max total per buy", "empty = no limit", anchor, true)

    ---------------------------------------------------------------- purchase log (under the limits)
    -- Built from the bottom up (see LOG_BOTTOM at the top of this file).
    local logTop = LOG_BOTTOM + ns.LOG_SIZE * LOG_ROW_HEIGHT -- top edge of the first row

    -- Columns (x position inside a row): icon | time | amount | accepted per piece | paid per piece
    local COL_TIME, COL_QTY, COL_ACCEPTED, COL_PAID = 17, 106, 150, 212
    local function HeaderLabel(text, x)
        local h = Label(p, text, "GameFontDisableSmall")
        h:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", COL2_X + x, logTop + 2)
        return h
    end
    HeaderLabel("time", COL_TIME)
    HeaderLabel("amount", COL_QTY)
    HeaderLabel("accepted", COL_ACCEPTED)
    HeaderLabel("paid (each)", COL_PAID)

    local logTitle = Label(p, ("Last %d purchases"):format(ns.LOG_SIZE))
    logTitle:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", COL2_X, logTop + 16)

    p.logRows = {}
    for i = 1, ns.LOG_SIZE do
        local row = CreateFrame("Frame", nil, p)
        row:SetSize(275, LOG_ROW_HEIGHT)
        -- Row 1 (newest) at the top, row LOG_SIZE ends at LOG_BOTTOM.
        row:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", COL2_X, LOG_BOTTOM + (ns.LOG_SIZE - i) * LOG_ROW_HEIGHT)
        row:EnableMouse(true)
        row.icon = row:CreateTexture(nil, "ARTWORK")
        row.icon:SetSize(13, 13)
        row.icon:SetPoint("LEFT")
        row.time = Label(row, "", "GameFontHighlightSmall")
        row.time:SetPoint("LEFT", COL_TIME, 0)
        row.qty = Label(row, "", "GameFontHighlightSmall")
        row.qty:SetPoint("LEFT", COL_QTY, 0)
        row.qty:SetWidth(36)
        row.qty:SetJustifyH("RIGHT")
        row.accepted = Label(row, "", "GameFontHighlightSmall")
        row.accepted:SetPoint("LEFT", COL_ACCEPTED, 0)
        row.paid = Label(row, "", "GameFontHighlightSmall")
        row.paid:SetPoint("LEFT", COL_PAID, 0)
        -- Hover for the full details.
        row:SetScript("OnEnter", function(r)
            local e = r.entry
            if not e then return end
            GameTooltip:SetOwner(r, "ANCHOR_RIGHT")
            GameTooltip:AddLine(e.name)
            GameTooltip:AddLine(date("%d.%m.%Y  %H:%M:%S", e.time), 0.7, 0.7, 0.7)
            GameTooltip:AddDoubleLine("Items bought", e.quantity, 1, 1, 1, 1, 1, 1)
            GameTooltip:AddLine(" ")
            GameTooltip:AddDoubleLine("", "per piece / total", 1, 1, 1, 0.7, 0.7, 0.7)
            local function PriceLine(label, field)
                local avg = ns.AveragePrice(e, field)
                local total = e[field] or (field == "acceptedCost" and e.totalCost)
                GameTooltip:AddDoubleLine(label,
                    avg and (ns.FormatMoney(avg) .. "  /  " .. ns.FormatMoney(total)) or "unknown",
                    1, 1, 1, 1, 1, 1)
            end
            if e.searchCost then PriceLine("Search result", "searchCost") end
            PriceLine("Accepted (confirmed)", "acceptedCost")
            PriceLine("Actually paid", "paidCost")
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        p.logRows[i] = row
    end

    p.logEmpty = Label(p, "No purchases yet.", "GameFontDisableSmall")
    p.logEmpty:SetPoint("TOPLEFT", p, "BOTTOMLEFT", COL2_X, logTop - 2)

    ---------------------------------------------------------------- column 3: auctions
    local col3 = Label(p, "3. Auctions (cheapest first)")
    col3:SetPoint("TOPLEFT", p, "TOPRIGHT", -205, -40)

    p.resultRows = {}
    for i = 1, NUM_RESULT_ROWS do
        local line = CreateFrame("Frame", nil, p)
        line:SetSize(190, ROW_HEIGHT)
        line:SetPoint("TOPLEFT", col3, "BOTTOMLEFT", 0, -6 - (i - 1) * ROW_HEIGHT)
        line.bg = line:CreateTexture(nil, "BACKGROUND")
        line.bg:SetAllPoints()
        line.qty = Label(line, "", "GameFontHighlightSmall")
        line.qty:SetPoint("LEFT", 4, 0)
        line.qty:SetWidth(50)
        line.qty:SetJustifyH("RIGHT")
        line.price = Label(line, "", "GameFontHighlightSmall")
        line.price:SetPoint("LEFT", line.qty, "RIGHT", 8, 0)
        line:Hide()
        p.resultRows[i] = line
    end
    p.resultsFooter = Label(p, "", "GameFontDisableSmall")
    p.resultsFooter:SetPoint("TOPLEFT", col3, "BOTTOMLEFT", 4, -10 - NUM_RESULT_ROWS * ROW_HEIGHT)

    ---------------------------------------------------------------- the click spot
    -- One big button. It never moves; only its text and action change.
    -- It has a global name so the hotkey can press it (key bindings find buttons by name).
    local big = CreateFrame("Button", "TurboAuctionBigButton", p, "UIPanelButtonTemplate")
    big:SetSize(240, 48)
    big:SetText("Search")
    big:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", -20, BIG_BUTTON_BOTTOM)
    big:SetNormalFontObject("GameFontNormalLarge")
    big:SetHighlightFontObject("GameFontHighlightLarge")
    big:SetDisabledFontObject("GameFontDisableLarge")
    -- React when the mouse button goes DOWN instead of when it is released:
    -- saves the time your finger needs to let go (still a real click, as Blizzard requires).
    big:RegisterForClicks("LeftButtonDown")
    big:SetScript("OnClick", function() ns.Flow:Click() end)
    p.bigButton = big

    -- Cancel sits to the LEFT, away from the click spot, so you can't hit it by accident.
    local cancel = Button(p, "Cancel", 90, 26)
    cancel:SetPoint("RIGHT", big, "LEFT", -16, 0)
    cancel:SetScript("OnClick", function() ns.Flow:Cancel() end)
    p.cancelButton = cancel

    p.status = Label(p, "", "GameFontHighlight")
    -- Fixed top edge; a long message wraps DOWN (max 2 lines), never up into the log.
    p.status:SetPoint("TOPRIGHT", p, "BOTTOMRIGHT", -20, STATUS_TOP)
    p.status:SetJustifyH("RIGHT")
    p.status:SetJustifyV("TOP")
    p.status:SetWidth(460)
    p.status:SetHeight(STATUS_TOP - BIG_BUTTON_BOTTOM - BIG_BUTTON_HEIGHT - 4)
    if p.status.SetMaxLines then p.status:SetMaxLines(2) end

    -- Outcome counter: one short line bottom-left; hover it for the explanation.
    local stats = CreateFrame("Frame", nil, p)
    stats:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", 16, BIG_BUTTON_BOTTOM)
    stats:SetSize(300, 18)
    stats:EnableMouse(true)
    stats.text = Label(stats, "", "GameFontHighlightSmall")
    stats.text:SetPoint("LEFT")
    stats:SetScript("OnEnter", function(f) UI:ShowStatsTooltip(f) end)
    stats:SetScript("OnLeave", function() GameTooltip:Hide() end)
    p.stats = stats
    local reset = Button(p, "Reset", 50, 18)
    reset:SetNormalFontObject("GameFontNormalSmall")
    reset:SetHighlightFontObject("GameFontHighlightSmall")
    reset:SetPoint("LEFT", stats.text, "RIGHT", 8, 0) -- right after the text, however long it is
    reset:SetScript("OnClick", function() ns:ResetStats() end)
    self:ShowStats()

    self:CreateReduceSetting(stats)

    self:ShowSelectedItem()
    self:LoadLimits()
    self:ShowLog()
    self:Refresh()
end

-------------------------------------------------------------------------------
-- The tab
-------------------------------------------------------------------------------
-- Blizzard's AH tabs (Buy / Sell / Auctions).
-- Careful: the tab template adds OUR tab to AuctionHouseFrame.Tabs as well, so we
-- return a copy of that list without our own tab.
local function BlizzardTabs()
    local tabs = {}
    for _, tab in ipairs(AuctionHouseFrame.Tabs or {}) do
        if tab ~= UI.tab and tab:GetName() ~= "TurboAuctionTab" then
            table.insert(tabs, tab)
        end
    end
    if #tabs == 0 then
        -- Fallback: the tabs' global names in the modern AH window.
        for _, name in ipairs({ "AuctionHouseFrameBuyTab", "AuctionHouseFrameSellTab", "AuctionHouseFrameAuctionsTab" }) do
            if _G[name] then table.insert(tabs, _G[name]) end
        end
    end
    return tabs
end

local function FindTabTemplate()
    local candidates = { "AuctionHouseFrameTabTemplate", "PanelTabButtonTemplate", "CharacterFrameTabButtonTemplate" }
    if C_XMLUtil and C_XMLUtil.GetTemplateInfo then
        for _, name in ipairs(candidates) do
            if C_XMLUtil.GetTemplateInfo(name) then return name end
        end
    end
    return "PanelTabButtonTemplate"
end

function UI:ShowPanel()
    PanelTemplates_SelectTab(self.tab)
    local p = self.panel
    -- One drawing layer ("strata") above the AH window, so none of Blizzard's AH parts can
    -- cover it. (On the same layer, some of them were drawn on top of our panel.)
    p:SetFrameStrata("HIGH")
    p:Show()
    p:Raise()
    self:HookOtherTabs() -- catch tabs other addons added since last time
    self:DeselectOtherTabs()
    self:ShowLog()
    self:Refresh()
    self:Diagnose("after opening")
    self:SetWindowTitle(true)
end

-- The AH window's title bar shows the open tab's name (Auctionator writes e.g. "Auctionator -
-- Shopping" there). Show "Quick Buy" while our tab is open and put the old title back after.
local OUR_TITLE = "Quick Buy"
function UI:SetWindowTitle(ours)
    local ah = AuctionHouseFrame
    if not (ah.SetTitle and ah.GetTitleText) then return end
    pcall(function()
        local current = ah:GetTitleText():GetText()
        if ours then
            if current ~= OUR_TITLE then self.oldTitle = current end
            ah:SetTitle(OUR_TITLE)
        elseif current == OUR_TITLE then
            -- Only if nobody changed it in the meantime (Auctionator sets its own title when
            -- you click one of its tabs; that one must stay).
            ah:SetTitle(self.oldTitle or "")
        end
    end)
end

-------------------------------------------------------------------------------
-- Outcome counter (numbers come from ns.Stats in Core.lua)
-------------------------------------------------------------------------------
local STAT_INFO = {
    -- key, short label, color, explanation for the tooltip
    { "bought", "Bought", "00ff00", "Purchases that went through." },
    { "failed", "Failed", "ff3333", "You clicked CONFIRM, but the server refused: by then someone else had "
        .. "bought some of the cheap units, so your amount would have cost more than the price you confirmed. "
        .. "Nothing was bought. Smaller amounts per buy fail less often." },
    { "priceRose", "Price up", "ff9900", "Before CONFIRM appeared, others had bought some of the cheap items, so "
        .. "your full amount would have included items above your max price (or max total). Nothing was "
        .. "bought at a wrong price: the addon then asks right away for a smaller amount (what's still at "
        .. "or under your max), or searches again if nothing is left." },
    { "gone", "Gone", "ff9900", "Before CONFIRM appeared, the server said your amount is no longer available. "
        .. "The addon then tries a smaller amount, or searches again." },
    { "noAnswer", "No answer", "ff9900", "The server didn't answer the price check or the purchase in time." },
}

function UI:ShowStats()
    local p = self.panel
    if not p or not p.stats then return end
    local parts = {}
    for _, info in ipairs(STAT_INFO) do
        local n = ns.Stats[info[1]] or 0
        local color = n > 0 and info[3] or "777777"
        table.insert(parts, ("|cff%s%s %d|r"):format(color, info[2], n))
    end
    p.stats.text:SetText(table.concat(parts, "  |cff555555·|r  "))
    p.stats:SetWidth(p.stats.text:GetStringWidth() + 4)
    -- If the tooltip is open, refresh it too.
    if GameTooltip:IsOwned(p.stats) then self:ShowStatsTooltip(p.stats) end
end

function UI:ShowStatsTooltip(owner)
    GameTooltip:SetOwner(owner, "ANCHOR_TOPLEFT")
    GameTooltip:SetText(("Buy attempts since %s"):format(date("%d/%m %H:%M", ns.Stats.since)))
    GameTooltip:AddLine("Saved until you click Reset.", 0.6, 0.6, 0.6)
    for _, info in ipairs(STAT_INFO) do
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine(("|cff%s%s: %d|r"):format(info[3], info[2], ns.Stats[info[1]] or 0))
        GameTooltip:AddLine(info[4], 0.9, 0.9, 0.9, true)
    end
    GameTooltip:AddLine(" ")
    local s = ns.Stats
    if s.lastError then
        GameTooltip:AddLine(("Last message from the server (%s):"):format(date("%H:%M:%S", s.lastErrorTime)))
        GameTooltip:AddLine(s.lastError, 1, 0.5, 0.5, true)
    else
        GameTooltip:AddLine("No error messages from the server yet.", 0.6, 0.6, 0.6)
    end
    GameTooltip:Show()
end

-------------------------------------------------------------------------------
-- "Buy less when many are found" (setting stored in TurboAuctionDB.reduce, logic in
-- Logic.lua ReducedLimits). Sits in the left column, just above the counter line.
-------------------------------------------------------------------------------
local function ShowReduceTooltip(owner)
    local r = TurboAuctionDB.reduce
    GameTooltip:SetOwner(owner, "ANCHOR_TOPLEFT")
    GameTooltip:SetText("Buy less when many are found")
    GameTooltip:AddLine("Why buys fail:", 1, 0.82, 0)
    GameTooltip:AddLine("Between the price check and your CONFIRM click, other players buy some of the "
        .. "cheap units. Your amount would then cost more than the price you confirmed, so the "
        .. "server refuses the purchase (\"Failed\" in the counter).", 0.9, 0.9, 0.9, true)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("What this setting does:", 1, 0.82, 0)
    GameTooltip:AddLine(("If more than %d units are found at or under your max price, only %d%% of "
        .. "them are bought (never fewer than %d, never more than your max amount). The units you "
        .. "leave behind are a cushion: others can buy those first, and your purchase still fits "
        .. "within your max price."):format(r.threshold, r.percent, r.threshold), 0.9, 0.9, 0.9, true)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Example with 10 / 50%:", 1, 0.82, 0)
    GameTooltip:AddLine("30 found: buy 15.   12 found: buy 10.   8 found: buy all 8.", 0.9, 0.9, 0.9, true)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Stackable goods are always sold cheapest first by the server; the addon "
        .. "can only choose how many.", 0.6, 0.6, 0.6, true)
    GameTooltip:Show()
end

local function WithReduceTooltip(frame)
    frame:SetScript("OnEnter", ShowReduceTooltip)
    frame:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

function UI:LoadReduce()
    local p, r = self.panel, TurboAuctionDB.reduce
    p.reduceCheck:SetChecked(r.enabled)
    p.thresholdBox:SetText(tostring(r.threshold))
    p.percentBox:SetText(tostring(r.percent))
end

-- Saves valid values; invalid input is replaced by the old value.
function UI:SaveReduce()
    local p, r = self.panel, TurboAuctionDB.reduce
    r.enabled = p.reduceCheck:GetChecked() and true or false
    local threshold = tonumber(p.thresholdBox:GetText())
    if threshold and threshold >= 0 then r.threshold = math.floor(threshold) end
    local percent = tonumber(p.percentBox:GetText())
    if percent and percent >= 1 and percent <= 100 then r.percent = math.floor(percent) end
    self:LoadReduce()
    ns.Flow:RecomputePlan()
end

function UI:CreateReduceSetting(below)
    local p = self.panel

    -- Row 2: "If more than [10] found, buy [50] %"
    local ifText = Label(p, "If more than", "GameFontHighlightSmall")
    ifText:SetPoint("BOTTOMLEFT", below, "TOPLEFT", 4, 12)
    local thresholdBox = EditBox(p, 36)
    thresholdBox:SetPoint("LEFT", ifText, "RIGHT", 8, 0)
    thresholdBox:SetNumeric(true)
    local buyText = Label(p, "found, buy", "GameFontHighlightSmall")
    buyText:SetPoint("LEFT", thresholdBox, "RIGHT", 4, 0)
    local percentBox = EditBox(p, 30)
    percentBox:SetPoint("LEFT", buyText, "RIGHT", 8, 0)
    percentBox:SetNumeric(true)
    percentBox:SetMaxLetters(3)
    local pctText = Label(p, "%", "GameFontHighlightSmall")
    pctText:SetPoint("LEFT", percentBox, "RIGHT", 2, 0)

    -- Row 1: checkbox
    local check = CreateFrame("CheckButton", nil, p, "UICheckButtonTemplate")
    check:SetSize(24, 24)
    check:SetPoint("BOTTOMLEFT", ifText, "TOPLEFT", -6, 4)
    local checkText = Label(p, "Buy less when many are found")
    checkText:SetPoint("LEFT", check, "RIGHT", 2, 0)
    check:SetScript("OnClick", function() UI:SaveReduce() end)

    -- The explanation appears when hovering any part of the setting.
    WithReduceTooltip(check)
    for _, box in ipairs({ thresholdBox, percentBox }) do
        WithReduceTooltip(box)
        box:SetScript("OnEnterPressed", function(b) b:ClearFocus() end)
        box:SetScript("OnEditFocusLost", function() UI:SaveReduce() end)
    end
    -- A label can't be hovered by itself, so an invisible frame over the label catches the mouse.
    local labelHover = CreateFrame("Frame", nil, p)
    labelHover:SetAllPoints(checkText)
    labelHover:EnableMouse(true)
    WithReduceTooltip(labelHover)

    p.reduceCheck, p.thresholdBox, p.percentBox = check, thresholdBox, percentBox
    self:LoadReduce()

    self:CreateHotkeySetting(check)
end

-------------------------------------------------------------------------------
-- Hotkey: a key that presses the big button for you (Search / Buy / CONFIRM).
-- A key press counts as "you did it" just like a mouse click: one press = one action.
-- The key only does this while the Quick Buy tab is open; elsewhere it keeps its normal use.
-------------------------------------------------------------------------------
local MODIFIER_KEYS = { LSHIFT = true, RSHIFT = true, LCTRL = true, RCTRL = true, LALT = true, RALT = true,
                        LMETA = true, RMETA = true }

-- Puts the hotkey on the big button (while the panel is shown) or takes it off again.
function UI:ApplyHotkey()
    local p = self.panel
    if not p or not SetOverrideBindingClick then return end
    if InCombatLockdown and InCombatLockdown() then return end -- key bindings can't change in combat
    ClearOverrideBindings(p)
    local key = TurboAuctionDB.hotkey
    if key and p:IsVisible() then -- (IsVisible: also false when the whole AH window closes)
        -- "true" = takes priority over your normal key bindings while the tab is open.
        SetOverrideBindingClick(p, true, key, "TurboAuctionBigButton", "LeftButton")
    end
end

function UI:ShowHotkey()
    local b = self.panel.hotkeyButton
    if b.listening then
        b:SetText("|cffffd100Press a key...|r")
    else
        b:SetText(TurboAuctionDB.hotkey or "|cff888888none|r")
    end
end

function UI:CreateHotkeySetting(below)
    local p = self.panel
    local label = Label(p, "Hotkey for the big button:")
    label:SetPoint("BOTTOMLEFT", below, "TOPLEFT", 6, 10)

    local b = Button(p, "", 100, 22)
    b:SetPoint("LEFT", label, "RIGHT", 8, 0)
    b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    p.hotkeyButton = b

    -- Left-click: wait for a key. Right-click: remove the hotkey.
    b:SetScript("OnClick", function(btn, mouse)
        if mouse == "RightButton" then
            TurboAuctionDB.hotkey = nil
            btn.listening = false
            btn:EnableKeyboard(false)
            UI:ApplyHotkey()
        else
            btn.listening = true
            btn:EnableKeyboard(true) -- catch the next key press
        end
        UI:ShowHotkey()
    end)

    b:SetScript("OnKeyDown", function(btn, key)
        if not btn.listening then return end
        if MODIFIER_KEYS[key] then return end -- wait for the real key (Shift etc. are added below)
        if key ~= "ESCAPE" then -- Escape cancels without changing anything
            local combo = (IsAltKeyDown() and "ALT-" or "") .. (IsControlKeyDown() and "CTRL-" or "")
                .. (IsShiftKeyDown() and "SHIFT-" or "") .. key
            TurboAuctionDB.hotkey = combo
        end
        btn.listening = false
        btn:EnableKeyboard(false)
        UI:ApplyHotkey()
        UI:ShowHotkey()
    end)
    -- Setting an OnKeyDown script switches keyboard input ON for the button, and then it eats
    -- every key press while the panel is shown, including the hotkey. Only listen after a click.
    b:EnableKeyboard(false)

    b:SetScript("OnEnter", function(btn)
        GameTooltip:SetOwner(btn, "ANCHOR_TOPLEFT")
        GameTooltip:SetText("Hotkey for the big button")
        GameTooltip:AddLine("Left-click, then press a key (Shift, Ctrl or Alt combinations work too). "
            .. "Escape cancels. Right-click removes the hotkey.", 0.9, 0.9, 0.9, true)
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Pressing the key does exactly what clicking the big button does: Search, "
            .. "Buy or CONFIRM. One press = one action; nothing is bought without you pressing it.",
            0.9, 0.9, 0.9, true)
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Only active while the Quick Buy tab is open. Elsewhere the key keeps its "
            .. "normal use. It doesn't work while you're typing in a box.", 0.6, 0.6, 0.6, true)
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)

    -- The key is active only while the panel is open.
    p:HookScript("OnShow", function() UI:ApplyHotkey() end)
    p:HookScript("OnHide", function()
        b.listening = false
        b:EnableKeyboard(false)
        UI:ShowHotkey()
        UI:ApplyHotkey()
    end)
    self:ShowHotkey()
end

-- Diagnostics: where the panel and tabs are. Only shown with /ta debug on.
local hookedTabs = {} -- other tabs that already close our panel (see UI:HookOtherTabs)
local numHooked = 0

function UI:Diagnose(when)
    local p, t, ah = self.panel, self.tab, AuctionHouseFrame
    ns.Debug(("%s: panel shown=%s visible=%s size=%dx%d strata=%s level=%d alpha=%.2f"):format(
        when, tostring(p:IsShown()), tostring(p:IsVisible()), p:GetWidth() or 0, p:GetHeight() or 0,
        p:GetFrameStrata(), p:GetFrameLevel(), p:GetEffectiveAlpha()))
    ns.Debug(("AH window: strata=%s level=%d size=%dx%d | Blizzard tabs found: %d"):format(
        ah:GetFrameStrata(), ah:GetFrameLevel(), ah:GetWidth(), ah:GetHeight(), #BlizzardTabs()))
    if t then
        ns.Debug(("Quick Buy tab: level=%d enabled=%s mouse=%s"):format(
            t:GetFrameLevel(), tostring(t:IsEnabled()), tostring(t:IsMouseEnabled())))
    end
    ns.Debug(("other tabs that close Quick Buy: %d"):format(numHooked))
end

function UI:HidePanel()
    self.panel:Hide()
    PanelTemplates_DeselectTab(self.tab)
    self:SetWindowTitle(false)
end

-- Makes every other tab of the AH window hide our panel when clicked: Blizzard's tabs AND
-- tabs added by other addons (e.g. Auctionator). Those addons may create their tabs after
-- ours, so this runs again each time our panel opens and hooks any tab it hasn't seen yet.
local function HookTab(tab)
    if tab == UI.tab or hookedTabs[tab] or not tab.HookScript then return end
    hookedTabs[tab] = true
    numHooked = numHooked + 1
    tab:HookScript("OnClick", function() UI:HidePanel() end)
end

-- Is this frame part of our own panel/tab? (Those must never close the panel.)
local function IsOurs(frame)
    while frame do
        if frame == UI.panel or frame == UI.tab then return true end
        frame = frame:GetParent()
    end
    return false
end

-- Does this frame belong to the AH window? True if one of its parents is the AH window,
-- or if it is attached (anchored) to the AH window, directly or through other frames.
-- Auctionator's tabs (from the library "LibAHTab") are NOT children of the AH window,
-- they are only anchored to it, so checking the parents alone is not enough.
local function BelongsToAH(frame)
    local f = frame
    while f do
        if f == AuctionHouseFrame then return true end
        f = f:GetParent()
    end
    f = frame
    for _ = 1, 15 do -- follow the anchor chain (tab -> previous tab -> ... -> AH window)
        if not f.GetPoint or (f.GetNumPoints and f:GetNumPoints() == 0) then return false end
        local _, relativeTo = f:GetPoint(1)
        if relativeTo == AuctionHouseFrame then return true end
        if not relativeTo or relativeTo == f then return false end
        f = relativeTo
    end
    return false
end

-- Is this a tab button of the AH window that isn't ours and isn't hooked yet?
local function IsOtherAHTab(frame)
    if hookedTabs[frame] or not frame:IsObjectType("Button") then return false end
    local name = frame:GetName()
    if type(name) ~= "string" or not name:find("Tab") then return false end
    return not IsOurs(frame) and BelongsToAH(frame)
end

function UI:HookOtherTabs()
    -- Tabs registered in the AH window's tab list (Blizzard's, and addons using its template).
    for _, tab in ipairs(AuctionHouseFrame.Tabs or {}) do
        HookTab(tab)
    end
    -- Any other named button with "Tab" in its name that belongs to the AH window
    -- (e.g. "LibAHFrame-1.0-AuctionatorTabs_Shopping"). EnumerateFrames walks every frame.
    if not EnumerateFrames then return end
    local frame = EnumerateFrames()
    while frame do
        -- pcall: other addons sometimes replace standard frame functions with their own
        -- (e.g. a damage meter whose GetName() returns a text object, not a name).
        -- Such a frame is simply skipped instead of breaking the whole loop.
        local ok, isTab = pcall(IsOtherAHTab, frame)
        if ok and isTab then HookTab(frame) end
        frame = EnumerateFrames(frame)
    end
end

-- Shows every other tab of the AH window as not selected. Important for addon tabs like
-- Auctionator's: a selected tab is also DISABLED (that's how WoW's tab templates work), and
-- Auctionator only re-enables it when you click another Auctionator or Blizzard tab. Without
-- this, the Auctionator tab you were on before Quick Buy couldn't be clicked to go back.
-- Only real tab buttons (they have the tab's "Left" border texture): hookedTabs also holds
-- other buttons with "Tab" in their name, e.g. Auctionator's
-- "AuctionatorShoppingTabItemFrameCloseButton", which Blizzard's deselect function can't handle.
local function Deselect(tab)
    if tab.Left then pcall(PanelTemplates_DeselectTab, tab) end
end

function UI:DeselectOtherTabs()
    for _, tab in ipairs(BlizzardTabs()) do Deselect(tab) end
    for tab in pairs(hookedTabs) do Deselect(tab) end
end

function UI:CreateTab()
    local tabs = BlizzardTabs()
    local lastTab = tabs[#tabs]

    local tab = CreateFrame("Button", "TurboAuctionTab", AuctionHouseFrame, FindTabTemplate())
    tab:SetText("Quick Buy")
    if lastTab then
        tab:SetPoint("LEFT", lastTab, "RIGHT", 3, 0)
    else
        tab:SetPoint("TOPLEFT", AuctionHouseFrame, "BOTTOMLEFT", 20, 2)
    end
    if PanelTemplates_TabResize then PanelTemplates_TabResize(tab, 0) end
    PanelTemplates_DeselectTab(tab)
    -- Make sure it reacts to left clicks and sits above anything overlapping it.
    tab:RegisterForClicks("LeftButtonUp")
    tab:SetFrameLevel(AuctionHouseFrame:GetFrameLevel() + 20)
    -- Replace whatever the template does on click with our own handler.
    tab:SetScript("OnClick", function()
        ns.Debug("Quick Buy tab clicked")
        UI:ShowPanel()
    end)
    self.tab = tab

    -- When you click any other tab, our panel steps aside.
    self:HookOtherTabs()
    -- And it's hidden whenever the AH window closes.
    AuctionHouseFrame:HookScript("OnHide", function() UI:HidePanel() end)
end

-------------------------------------------------------------------------------
-- Setup: Blizzard's AH window is only loaded when you first open the AH.
-------------------------------------------------------------------------------
local function TrySetup()
    if UI.panel then
        UI:ShowRecent() -- every time the AH opens: start with the recently searched items
        return
    end
    if not AuctionHouseFrame or not C_AuctionHouse then
        ns.Print("|cffff3333This client doesn't have the modern Auction House window.|r Type /ta api and tell me the output.")
        return
    end
    UI:CreatePanel()
    UI:CreateTab()
    UI:ShowRecent()
    ns.Debug("Quick Buy tab created")
end

ns:On("AUCTION_HOUSE_SHOW", TrySetup)

-- Shift-clicking an item link while our name box is focused selects that item.
local function OnInsertLink(link)
    if UI.panel and UI.panel.nameBox:HasFocus() and link and link:find("item:") then
        UI.panel.nameBox:ClearFocus()
        UI:SelectItemFromLink(link)
    end
end
if ChatEdit_InsertLink then hooksecurefunc("ChatEdit_InsertLink", OnInsertLink) end
if ChatFrameUtil and ChatFrameUtil.InsertLink then hooksecurefunc(ChatFrameUtil, "InsertLink", OnInsertLink) end
