# TurboAuction

Quick-buy addon for the World of Warcraft: Forever Auction House. Pick one item, set your limits, press **Search**. If auctions are within your limits, the same button turns into **Buy** and then **Confirm**, so you never have to move the mouse.
You click every purchase yourself; the addon never buys anything on its own.

## Install (one time)
1. Find your game folder, e.g. `C:\Program Files (x86)\World of Warcraft\_forever_\` (the exact `_xxx_` name may differ).
2. Open **Command Prompt** (not PowerShell) and link the addon folder into the game:
   ```
   mklink /J "C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns\TurboAuction" "C:\Users\Schne\RiderProjects\TurboAuction\TurboAuction"
   ```
   Every file you save in the project is now also seen by the game. Type `/reload` in game to load your changes.
3. At character select, open **AddOns**, enable TurboAuction, and tick **Load out of date AddOns** (just for the first run).
4. In game, type `/ta api`. Copy the "Interface number" it prints onto the `## Interface:` line of `TurboAuction.toc`.
   If it says C_AuctionHouse = NO, this client uses the old AH system, and the search and buy code has to be adapted.

### Coming from the old name (MyAuctionAddon)
To keep your limits, log, counter and recent list: with the game closed, go to
`WTF\Account\<account>\SavedVariables\` and copy `MyAuctionAddon.lua` to `TurboAuction.lua`.
For the selected item, do the same in each `WTF\Account\<account>\<realm>\<character>\SavedVariables\`.
Then delete the old `Interface\AddOns\MyAuctionAddon` folder. The addon takes the old settings over on the next login.

Recommended: install **BugGrabber + BugSack**, which show Lua errors in a readable window.

## Use
1. Open the Auction House and click the **Quick Buy** tab at the bottom.
2. Choose the item: drag it from your bags onto the square, or type a name and press **Find**, then click it in the list.
3. Set the limits (press Enter to save):
   - **Max price per item**, e.g. `1g 20s` (required)
   - **Max amount per buy**: how many items at most
   - **Max total per buy**: the most gold per purchase (leave empty for no limit)
4. Keep your mouse on the big button: **Search**, then **Buy …**, then **CONFIRM**, then **Search** again…

Green rows in the auction list are at or below your max price per item.
For stackable goods the addon asks the server for the exact price before showing CONFIRM. If the price went up because someone else was faster, it cancels and asks you to search again.

## Files
| File | What it does |
|---|---|
| `TurboAuction.toc` | Tells WoW the addon's name and which files to load |
| `Core.lua` | Events, saved settings, money formatting, `/ta` command |
| `Logic.lua` | Pure math: which auctions fit your limits |
| `Search.lua` | Sends AH searches, reads the results |
| `Purchase.lua` | The Search → Buy → Confirm steps of the big button |
| `UI.lua` | The tab, panel, lists and buttons |
