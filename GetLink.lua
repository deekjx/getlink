--[[ Get Link - WoW Forever port
Search the item database and share links in any chat.

Commands:
  /gl [text]      search the database from the chat line
  /glgui          open the search window
  /gldev status   show build state
  /gldev purge    wipe the database and rebuild immediately

Design notes (why this is not the retail port any more):
  * The index is stored as ONE compact string in SavedVariables, not a 30k-row
    table. A single string serializes in milliseconds on /reload; a huge table
    is what crashed the client.
  * The build is split: a cheap synchronous scan (C_Item.GetItemInfoInstant,
    which reads the client's item table without queueing a load) plus a small,
    time-budgeted queue of async name loads. It never floods the client's
    item-load queue the way the old 4000 IDs/sec loop did.
    DoesItemExistByID is NOT usable as the gate on Forever: it answers true for
    ~99.7% of 1..300000, which queued 299k loads for items that never resolve.
  * GET_ITEM_INFO_RECEIVED is only registered while building and is removed the
    moment the build finishes, so normal play pays zero cost.
  * The build runs at most once; once GLData.done is set it never scans again.
]]

local ADDON_NAME = ...

local nTopID = 300000      -- Classic (1-25863) + Forever-new (264xxx-285xxx) with headroom.
local nVersion = 9         -- Bump to force a full rebuild for everyone.
local SCAN_CHUNK = 2000    -- Existence checks per tick (cheap, synchronous).
local LOAD_PER_TICK = 100  -- Max name requests issued per tick.
local MAX_PENDING = 150    -- Backpressure: never keep more than this many item loads outstanding.
local QUEUE_MAX = 8000     -- Hard cap on the pending queue: bounds memory and makes a
                           -- misbehaving existence gate fail fast instead of queueing 300k ids.
local STALL_TIMEOUT = 20   -- Seconds with no progress before finishing anyway.
local LOAD_TIMEOUT = 10    -- Seconds to wait for one async load before dropping it.
local TICK = 0.25          -- Seconds between build ticks.
local MAX_CHAT_RESULTS = 30
local MAX_GUI_RESULTS = 50

---------------------------------------------------------------------------
-- storage
---------------------------------------------------------------------------

-- GLData (SavedVariables): { v = version, done = bool, blob = "..." }
-- In-memory index (rebuilt from blob on load, filled during build):
local rec = {}        -- id(string) -> "RRGGBB"..name
local pay = {}        -- id(string) -> the client's own item-link payload
local bBuilding = false
local nCurrentID = 0
local loadQueue = {}  -- ids that exist but whose name is not yet resolved
local qHead, qTail = 1, 0  -- explicit indices: # on a table with holes is unreliable
local requested = {}  -- id -> GetTime() while an async name load is outstanding
local nPending = 0    -- count of outstanding async loads
local nAccum = 0
local nStall = 0      -- seconds without any progress
local nIndexed = 0    -- entries currently in rec
local nResolved = 0   -- async answers consumed (progress counter)
local nLastProgress = 0
local nTicks = 0
local frame = CreateFrame("Frame")

local function QLen() return qTail - qHead + 1 end
local function QPush(id) qTail = qTail + 1; loadQueue[qTail] = id end
local function QPop()
	local id = loadQueue[qHead]
	loadQueue[qHead] = nil
	qHead = qHead + 1
	if qHead > qTail then loadQueue = {}; qHead, qTail = 1, 0 end
	return id
end
local function QReset() loadQueue = {}; qHead, qTail = 1, 0 end

local function ResetIndex()
	rec = {}
	pay = {}
	nIndexed = 0
end

local ItemInfo = (C_Item and C_Item.GetItemInfo) or _G.GetItemInfo

-- Synchronous existence test: returns the item's static row (id, class, ...)
-- for real items and nil for ids that are not items. Unlike GetItemInfo it
-- never queues an async load, so scanning the whole id range is cheap.
local ItemInstant = (C_Item and C_Item.GetItemInfoInstant) or _G.GetItemInfoInstant
if not ItemInstant then
	ItemInstant = function(id) return select(2, ItemInfo(id)) ~= nil end
end
local function Exists(id)
	-- Real items return the id as the first value; the client also hands back
	-- 0 for some invalid ids (same check Auctionator does).
	local row = select(1, ItemInstant(id))
	return row ~= nil and row ~= 0
end

local function EscapeMagic(s)
	return (s:gsub("[%(%)%.%%%+%-%*%?%[%]%^%$]", "%%%1"))
end

local function ParseBlob(blob)
	ResetIndex()
	if not blob then return end
	for id, hex, name in blob:gmatch("(%d+) (%x%x%x%x%x%x)([^\n]*)") do
		rec[id] = hex .. name
		nIndexed = nIndexed + 1
	end
end

-- The payload is the part between "|Hitem:" and "|h" in the link the client
-- itself generates (e.g. "5:0:0:0:0:0:0:70"). A hand-built "|Hitem:<id>|h"
-- link is REJECTED by the server: it looks like the message sent, but nothing
-- arrives. Only the client's own payload passes validation, so it is captured
-- here and persisted next to the name index.
local function ExtractPayload(link)
	if not link then return nil end
	local p = link:match("|Hitem:([^|]*)|h")
	if p and p ~= "" then return p end
	return nil
end

local function ParsePay(blob)
	if not blob then return end
	for id, p in blob:gmatch("(%d+) ([^\n]*)") do
		pay[id] = p
	end
end

local function SerializePay()
	local parts = {}
	for id, p in pairs(pay) do
		parts[#parts + 1] = id .. " " .. p
	end
	return table.concat(parts, "\n")
end

local function SerializeBlob()
	local parts = {}
	for id, stored in pairs(rec) do
		parts[#parts + 1] = id .. " " .. stored:sub(1, 6) .. stored:sub(7)
	end
	return table.concat(parts, "\n")
end

---------------------------------------------------------------------------
-- database build
---------------------------------------------------------------------------

-- Quality index (from GetItemInfo's 3rd return) -> color hex. Forever's
-- GetItemInfo returns an UNCOLORED link, so the quality index is the only
-- reliable source for the rarity color.
local QUALITY_HEX = {
	[0] = "9d9d9d", [1] = "ffffff", [2] = "1eff00", [3] = "0070dd",
	[4] = "a335ee", [5] = "ff8000", [6] = "e6cc80", [7] = "c41f3b",
}

local function StoreItem(idnum, name, link, quality)
	local hex = QUALITY_HEX[quality]
		or (link and link:match("|c%x%x(%x%x%x%x%x%x)"))
		or "ffffff"
	local key = tostring(idnum)
	if not rec[key] then nIndexed = nIndexed + 1 end
	rec[key] = hex .. name
	-- A real payload always wins over an earlier empty capture.
	local p = ExtractPayload(link)
	if p then pay[key] = p
	elseif not pay[key] then pay[key] = "" end
end

local function FinishBuild()
	bBuilding = false
	frame:SetScript("OnUpdate", nil)
	frame:UnregisterEvent("GET_ITEM_INFO_RECEIVED")
	requested = {}
	nPending = 0
	QReset()
	GLData.blob = SerializeBlob()
	GLData.pay = SerializePay()
	GLData.done = true
	collectgarbage("collect")
	print("Get Link: The database has been updated. Use /gl [text] or /glgui to search.")
end

local function BuildTick(self, elapsed)
	nAccum = nAccum + elapsed
	if nAccum < TICK then return end
	nAccum = 0

	local t0 = debugprofilestop and debugprofilestop() or 0

	-- 1. Synchronous scan: GetItemInfoInstant reads the client's item table
	-- directly and returns nil for ids that are not items, so only REAL items
	-- enter the load queue. (DoesItemExistByID answered true for ~99.7% of the
	-- range on Forever and queued 299k loads for items that never resolve.)
	local scanned = 0
	while nCurrentID > 0 and scanned < SCAN_CHUNK and QLen() < QUEUE_MAX do
		if Exists(nCurrentID) and not rec[tostring(nCurrentID)] and not requested[nCurrentID] then
			QPush(nCurrentID)
		end
		nCurrentID = nCurrentID - 1
		scanned = scanned + 1
		if debugprofilestop and (debugprofilestop() - t0) >= 2 then break end
	end

	-- 2. Expire loads the client never answers. Some ids exist in the item
	-- table (pass GetItemInfoInstant) but are legacy/removed entries the
	-- client will never resolve; without an expiry they permanently occupy
	-- the pending slots and the pipeline jams at the queue cap forever.
	local now = GetTime()
	for id, t in pairs(requested) do
		if now - t >= LOAD_TIMEOUT then
			requested[id] = nil
			nPending = nPending - 1
		end
	end

	-- 3. Issue name requests with backpressure: if the client still has more
	-- than MAX_PENDING loads outstanding from us, wait instead of flooding it.
	-- This is what keeps the frame rate healthy during the build.
	if nPending < MAX_PENDING then
		local budget = math.min(LOAD_PER_TICK, MAX_PENDING - nPending)
		local t0b = debugprofilestop and debugprofilestop() or 0
		while QLen() > 0 and budget > 0 do
			local id = QPop()
			local ok, name, link, quality = pcall(ItemInfo, id)
			if ok and name then
				StoreItem(id, name, link, quality)  -- already cached: instant
			else
				requested[id] = now               -- async: GET_ITEM_INFO_RECEIVED will fill it
				nPending = nPending + 1
			end
			budget = budget - 1
			if debugprofilestop and (debugprofilestop() - t0b) >= 2 then break end
		end
	end

	-- A mid-build reload restarts the scan from the top and skips everything
	-- already resolved via the rec check. The scan is the cheap synchronous
	-- part, so re-scanning is far simpler - and safer - than checkpointing ids
	-- that are queued but not yet resolved.
	-- Flush the resolved index to SavedVariables every 30 s so a mid-build reload
	-- keeps everything already found (the blob is one string: serializes in ms).
	nTicks = nTicks + 1
	if nTicks % 120 == 0 then
		GLData.blob = SerializeBlob()
		GLData.pay = SerializePay()
	end

	-- The stall timer only arms when the pipeline is genuinely clogged: the
	-- scan is finished, or the scan is paused at the queue cap with every
	-- MAX_PENDING load outstanding. During a normal scan there are long
	-- empty-id stretches with no async resolutions (e.g. the 238k gap between
	-- classic and Forever item ranges); those must NOT look like a stall.
	local clogged = nCurrentID <= 0
		or (QLen() >= QUEUE_MAX and nPending >= MAX_PENDING)
	if not clogged then return end
	if QLen() == 0 and nPending == 0 then
		FinishBuild()
		return
	end
	local progress = nIndexed + nResolved
	if progress ~= nLastProgress then
		nLastProgress = progress
		nStall = 0
	else
		nStall = nStall + TICK
		if nStall >= STALL_TIMEOUT then FinishBuild() end
	end
end

local function StartBuild()
	bBuilding = true
	nCurrentID = nTopID
	nAccum = 0
	nStall = 0
	nPending = 0
	nResolved = 0
	nLastProgress = nIndexed
	nTicks = 0
	QReset()
	requested = {}
	GLData.done = false
	frame:RegisterEvent("GET_ITEM_INFO_RECEIVED")
	frame:SetScript("OnUpdate", BuildTick)
	print("Get Link: Building the item database in the background. You can keep playing.")
end

---------------------------------------------------------------------------
-- search
---------------------------------------------------------------------------

local function Search(msg, maxResults)
	local pat = string.lower(EscapeMagic(msg))
	local results = {}
	for id, stored in pairs(rec) do
		if string.find(string.lower(stored), pat, 7) then
			results[#results + 1] = { id = id, hex = stored:sub(1, 6), name = stored:sub(7) }
			if #results >= maxResults then break end
		end
	end
	table.sort(results, function(a, b)
		if #a.name ~= #b.name then return #a.name < #b.name end
		return a.name < b.name
	end)
	return results
end

-- Rebuild the link from the payload the client itself produced for this item,
-- so the server accepts it exactly like a link made by shift-clicking the
-- item in the bag. Falls back to the bare id only if no payload was captured.
local function MakeLink(r)
	local p = pay[r.id]
	if not p or p == "" then p = r.id end
	return string.format("|cff%s|Hitem:%s|h[%s]|h|r", r.hex, p, r.name)
end

---------------------------------------------------------------------------
-- chat commands
---------------------------------------------------------------------------

function GetLink_Command(msg)
	if msg:len() < 3 then
		if bBuilding then
			print(string.format("Get Link: building... %d%% (%d queued). Keep playing.",
				math.floor(100 * (1 - (nCurrentID / nTopID))), QLen()))
		else
			print("The query is too short.")
		end
		return
	end
	-- Search works during the build too: the index is filled incrementally.
	local results = Search(msg, MAX_CHAT_RESULTS + 1)
	if #results == 0 then
		if bBuilding then
			print(string.format("No matches yet - the database is still building (%d%%).",
				math.floor(100 * (1 - (nCurrentID / nTopID)))))
		else
			print("No matches.")
		end
		return
	end
	for i = 1, math.min(#results, MAX_CHAT_RESULTS) do
		print(MakeLink(results[i]))
	end
	if #results > MAX_CHAT_RESULTS then
		print("Showing the first " .. MAX_CHAT_RESULTS .. " matches, refine your search for more.")
	else
		print("End of results.")
	end
	if bBuilding then
		print(string.format("(Database still building... %d%%)", math.floor(100 * (1 - (nCurrentID / nTopID)))))
	end
end

SLASH_GetLink1 = "/gl"
SLASH_GetLink2 = "/getlink"
SLASH_DevLink1 = "/gldev"
SLASH_GuiLink1 = "/glgui"

SlashCmdList["GetLink"] = function(msg) GetLink_Command(msg) end
SlashCmdList["GuiLink"] = function() GetLink_ToggleGUI() end
SlashCmdList["DevLink"] = function(msg)
	if msg == "purge" then
		ResetIndex()
		GLData = { v = nVersion }
		StartBuild()
	elseif msg == "status" then
		local nPay = 0
		for _, p in pairs(pay) do
			if p ~= "" then nPay = nPay + 1 end
		end
		print(string.format("GetLink: v%d done=%s items=%d links=%d scanAt=%d queue=%d pending=%d",
			nVersion, tostring(GLData and GLData.done), nIndexed,
			nPay, nCurrentID, QLen(), nPending))
	elseif msg == "chatbox" then
		if GetLink_DiagChatBox then GetLink_DiagChatBox() end
	else
		print("'purge' wipes and rebuilds. 'status' shows build state. 'chatbox' diagnoses the chat input box.")
	end
end

---------------------------------------------------------------------------
-- GUI
---------------------------------------------------------------------------

local gui

-- Store the window's offset from screen centre so it reopens where the player
-- left it. Centre-relative avoids depending on GetPoint's relativeTo return,
-- which differs across client versions.
local function SaveFramePos(f)
	if not GLData then return end
	local x, y = f:GetCenter()
	local uw, uh = UIParent:GetWidth(), UIParent:GetHeight()
	if x and y and uw and uw > 0 and uh and uh > 0 then
		GLData.pos = { x = math.floor(x - uw / 2 + 0.5), y = math.floor(y - uh / 2 + 0.5) }
	end
end

local function RestoreFramePos(f)
	local p = GLData and GLData.pos
	if p and type(p.x) == "number" and type(p.y) == "number" then
		f:SetPoint("CENTER", UIParent, "CENTER", p.x, p.y)
	else
		f:SetPoint("CENTER")
	end
end

-- The chat input box global differs between 3.3.5-era and modernised
-- clients; find whichever one this client actually has and shows. Prefer the
-- box the player is currently typing in so a "/g " prefix is preserved.
local function ChatEditBox()
	if ChatEdit_GetActiveEditBox then
		local eb = ChatEdit_GetActiveEditBox()
		if eb and eb.Insert then return eb end
	end
	local list = { ChatEditCoreEditBox, ChatEdit_TopEdit, ChatFrameEditBox,
		ChatFrame1 and ChatFrame1.editBox }
	-- table.maxn, not #: leading nils (boxes this client lacks) make #list 0.
	for i = 1, table.maxn(list) do
		local eb = list[i]
		if eb and eb.Insert and (not eb.IsVisible or eb:IsVisible()) then
			return eb
		end
	end
	return nil
end

-- Insert the link into the chat input box as a REAL link (clipboard markup
-- pastes as inert text, so the box route is the only one that stays
-- clickable). EditBox:Insert drops it at the cursor preserving any "/g " the
-- player typed, then we focus the box so a single Enter sends it.
local function PutInChatBox(link)
	local eb = ChatEditBox()
	if not eb then
		print("Get Link: could not find the chat input box. Try /gldev chatbox.")
		return false
	end
	eb:Insert(link)
	eb:SetFocus()
	return true
end

-- Forever strips item links from addon-originated SendChatMessage calls
-- (taint), so a direct send silently drops. The player's own Enter key is
-- secure: clicking a result puts the raw link in the chat input box and
-- hides the window so the player can see it and press Enter. Type /g, /p,
-- /w Name etc. in front of the link to route it to another channel.
local function SendLink(r)
	if PutInChatBox(MakeLink(r)) and gui then gui:Hide() end
end

local function RefreshResults()
	local text = gui.search:GetText() or ""
	local rows = gui.rows
	for i = 1, #rows do rows[i]:Hide() end
	gui.more:SetText("")
	if text:len() < 2 then return end
	local results = Search(text, MAX_GUI_RESULTS + 1)
	local n = math.min(#results, MAX_GUI_RESULTS)
	for i = 1, n do
		local r = results[i]
		local row = rows[i]
		row.data = r
		row.label:SetText(MakeLink(r))
		row:Show()
	end
	if #results > MAX_GUI_RESULTS then
		gui.more:SetText("More matches exist, refine your search.")
	end
end

local function ScheduleRefresh()
	if gui.pending then return end
	gui.pending = true
	C_Timer.After(0.15, function()
		gui.pending = nil
		RefreshResults()
	end)
end

local function CreateGUI()
	local f = CreateFrame("Frame", "GetLinkFrame", UIParent, "BackdropTemplate")
	if not f.SetBackdrop and BackdropTemplateMixin then Mixin(f, BackdropTemplateMixin) end
	if f.SetBackdrop then
		f:SetBackdrop({
			bgFile = "BLACK", edgeFile = "WHITE", edgeSize = 1,
			insets = { left = 1, right = 1, top = 1, bottom = 1 },
		})
		f:SetBackdropColor(0.08, 0.08, 0.1, 0.95)
		f:SetBackdropBorderColor(0.5, 0.5, 0.55, 1)
	end
	-- BackdropTemplate does not exist on 3.3.5-era clients: guarantee an
	-- opaque background with a plain texture regardless.
	local bg = f:CreateTexture(nil, "BACKGROUND")
	bg:SetAllPoints()
	bg:SetColorTexture(0.07, 0.07, 0.09, 0.97)
	f:SetSize(460, 520)
	RestoreFramePos(f)
	f:EnableMouse(true)
	f:SetMovable(true)
	f:SetClampedToScreen(true)
	f:SetToplevel(true)
	-- Alt-drag anywhere on the window repositions it; plain clicks stay free
	-- for the widgets. OnDragStop (not OnMouseUp) is what fires after a move.
	f:RegisterForDrag("LeftButton")
	f:SetScript("OnDragStart", function(self, btn)
		if btn == "LeftButton" and IsAltKeyDown and IsAltKeyDown() then self:StartMoving() end
	end)
	f:SetScript("OnDragStop", function(self)
		-- No IsMoving() guard: it is missing on some clients, and calling it
		-- there errors the handler so the frame stays glued to the cursor.
		self:StopMovingOrSizing()
		SaveFramePos(self)
	end)
	f:Hide()
	if UISpecialFrames then tinsert(UISpecialFrames, f:GetName()) end

	local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
	title:SetPoint("TOPLEFT", 16, -14)
	title:SetText("Get Link")

	local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
	close:SetPoint("TOPRIGHT", -8, -8)

	local search = CreateFrame("EditBox", "GetLinkSearchBox", f, "InputBoxTemplate")
	search:SetSize(300, 26)
	search:SetPoint("TOPLEFT", 16, -44)
	search:SetAutoFocus(false)
	search:SetFontObject("GameFontNormalLarge")
	search:SetScript("OnEnterPressed", function(self) self:ClearFocus() RefreshResults() end)
	search:SetScript("OnTextChanged", ScheduleRefresh)
	f.search = search

	local hint = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	hint:SetPoint("TOPLEFT", 16, -78)
	hint:SetText("Click a result to put its link in the chat box, then press Enter. Type /g, /p, /w Name before it to route. Alt-drag to move. Shift-click inserts and keeps the window open.")
	hint:SetTextColor(0.7, 0.7, 0.7)
	hint:SetWidth(428)
	hint:SetJustifyH("LEFT")

	local scroll = CreateFrame("ScrollFrame", "GetLinkScroll", f, "UIPanelScrollFrameTemplate")
	scroll:SetPoint("TOPLEFT", 16, -100)
	scroll:SetPoint("BOTTOMRIGHT", -32, 34)
	local content = CreateFrame("Frame", nil, scroll)
	content:SetWidth(395)
	scroll:SetScrollChild(content)
	f.content = content

	f.rows = {}
	local prev
	for i = 1, MAX_GUI_RESULTS do
		local row = CreateFrame("Button", nil, content)
		row:SetSize(395, 20)
		if prev then row:SetPoint("TOPLEFT", prev, "BOTTOMLEFT", 0, -2)
		else row:SetPoint("TOPLEFT", content, "TOPLEFT", 0, 0) end
		prev = row
		local hl = row:CreateTexture(nil, "BACKGROUND")
		hl:SetAllPoints()
		hl:SetColorTexture(0.3, 0.5, 0.9, 0.25)
		hl:Hide()
		row:SetHighlightTexture(hl)
		local label = row:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
		label:SetPoint("LEFT", 4, 0)
		label:SetJustifyH("LEFT")
		row.label = label
		row:RegisterForClicks("LeftButtonUp")
		row:SetScript("OnClick", function(self, btn)
			if btn == "LeftButton" and IsShiftKeyDown() then
				-- Shift-click: insert the link but keep the window open so
				-- you can grab several results before pressing Enter.
				PutInChatBox(MakeLink(self.data))
			else
				SendLink(self.data)
			end
		end)
		-- Rows swallow clicks, so let Alt-drag start from them too. The drag
		-- gesture began on the row, so OnDragStop fires on the ROW, not on the
		-- frame that is moving - without this handler the frame never drops.
		row:RegisterForDrag("LeftButton")
		row:SetScript("OnDragStart", function(self, btn)
			if btn == "LeftButton" and IsAltKeyDown and IsAltKeyDown() then
				f:StartMoving()
			end
		end)
		row:SetScript("OnDragStop", function(self)
			f:StopMovingOrSizing()
			SaveFramePos(f)
		end)
		row:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:SetHyperlink("item:" .. self.data.id)
			GameTooltip:Show()
		end)
		row:SetScript("OnLeave", function() GameTooltip:Hide() end)
		row:Hide()
		f.rows[i] = row
	end
	content:SetHeight(MAX_GUI_RESULTS * 22)

	local more = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	more:SetPoint("BOTTOMLEFT", 16, 16)
	f.more = more

	local status = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	status:SetPoint("BOTTOMRIGHT", -16, 16)
	f.status = status

	f:SetScript("OnShow", function(self)
		search:SetText("")
		search:SetFocus()
		RefreshResults()
	end)
	f:SetScript("OnUpdate", function(self, elapsed)
		if bBuilding then
			status:SetText(string.format("Building... %d%%", math.floor(100 * (1 - (nCurrentID / nTopID)))))
		else
			status:SetText("")
		end
	end)

	gui = f
end

function GetLink_DiagChatBox()
	local eb = ChatEditBox()
	local name = eb and (eb.GetName and eb:GetName())
	print("Get Link: chat edit box = " .. tostring(name or eb)
		.. "; ChatEdit_InsertLink = " .. tostring(ChatEdit_InsertLink ~= nil))
end

function GetLink_ToggleGUI()
	if not gui then CreateGUI() end
	gui:SetShown(not gui:IsShown())
end

---------------------------------------------------------------------------
-- events
---------------------------------------------------------------------------

function GetLink_EventHandler(self, event, arg1)
	if event == "ADDON_LOADED" and arg1 == ADDON_NAME then
		if type(GLData) ~= "table" or GLData.v ~= nVersion then
			GLData = { v = nVersion }
			ResetIndex()
			StartBuild()
		else
			ParseBlob(GLData.blob)
			ParsePay(GLData.pay)
			if not GLData.done then
				StartBuild()
			end
		end
	elseif event == "GET_ITEM_INFO_RECEIVED" then
		-- Only registered while building. Store any real item that resolves:
		-- one of our outstanding loads, one that expired and arrived late, or
		-- one the client loaded for its own reasons - all are valid index data.
		local key = arg1 and tostring(arg1)
		if key and not rec[key] then
			local ok, name, link, quality = pcall(ItemInfo, arg1)
			if ok and name then
				StoreItem(arg1, name, link, quality)
				if requested[arg1] then
					requested[arg1] = nil
					nPending = nPending - 1
				end
				nResolved = nResolved + 1
			end
		end
	end
end

frame:RegisterEvent("ADDON_LOADED")
frame:SetScript("OnEvent", GetLink_EventHandler)
