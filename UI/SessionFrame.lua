local ADDON_NAME, PLC = ...

local L = LibStub("AceLocale-3.0"):GetLocale(ADDON_NAME)
local Primitives = PLC.UI.Widgets.Primitives
local ButtonWidget = PLC.UI.Widgets.Button
local DropdownWidget = PLC.UI.Widgets.Dropdown
local DataTable = PLC.UI.Widgets.DataTable
local Theme = PLC.UI.Theme

-- The single ML-facing window (header+content, no PanelLayout sidebar-nav -- spec §4.3, this is
-- a different kind of sidebar, see below): master-detail, RCLootCouncil-style -- a narrow
-- left-hand strip of item icons (status shown via border color + a tooltip, no room for inline
-- text at this width), click one to load its full candidate/response/Award grid
-- (UI/VotingFrame.lua, embedded, not its own window) into the content area on the right. A
-- session-wide Enchanter picker (who disenchanted items get staged to) sits in its own toolbar
-- row between the header and this master-detail area -- see ensureFrame's enchanterRow.
--
-- Items accumulate in Data/Session.lua's PLC.Session.items from the moment they're silently
-- self-looted (Session:CollectDetectedItems), long before any review pass -- the icon list
-- always reflects that directly, not a separate pre-Start() "curation of the live loot window"
-- step (that step doesn't exist anymore under the bagged-item workflow: by the time anyone could
-- react to an item it's already bagged).
local SessionFrame = {}
PLC.UI.SessionFrame = SessionFrame

local frame
local header
local enchanterRow
local enchanterDropdown
local content
local itemListContainer
local dataTable
local detailArea
local detailItemLabel
local detailItemHover
local detailRemoveButton
local detailVoteCountText
local detailDisenchantButton
local detailBankButton
local detailAwardNowButton -- awards the shown item on its own when its trade time runs low
local detailContainer
local detailNotice
local votingPanel
local startButton
local endButton
local awardAllButton
local removeAllButton
local selectedIdx -- which session item's response grid is currently shown in the detail area
local refresh -- forward-declared: onRemoveClick (defined before it) calls it
local updateAwardNow -- forward-declared: the ticker (defined before it) calls it
local showDetailFor -- forward-declared: iconColumn's OnClick (defined before it) calls it
local lookingBackIdx -- the item the user clicked, kept selected even once it's awarded
local tickerHandle

-- Item name plus its trade status ("Tradable for 1h 52m", Loot/BagTracker.lua) in the detail header.
local function setDetailLabel(item)
	local tradeText, tradeColor = PLC.Loot.BagTracker:StatusText(item)
	detailItemHover.tradeText, detailItemHover.tradeColor = tradeText, tradeColor
	if tradeText then
		local r, g, b = Primitives.color(tradeColor)
		detailItemLabel:SetText(string.format("%s  |cff%02x%02x%02x%s|r", item.link or "?",
			math.floor(r * 255), math.floor(g * 255), math.floor(b * 255), tradeText))
	else
		detailItemLabel:SetText(item.link or "?")
	end
end

-- Mirrors UI/LootFrame.lua's ticker -- this window has no per-second updates driving it
-- otherwise (unlike LootFrame, nothing re-renders it on a timer), so without this the sidebar's
-- depleting bars and the tooltip's remaining-time line would only ever update on the next
-- item/award/click event, not while someone's just watching the clock run down.
local function startTicker()
	if tickerHandle then
		return
	end
	tickerHandle = PLC:ScheduleRepeatingTimer(function()
		if dataTable then
			dataTable:Refresh()
		end
		SessionFrame:UpdateSending()
		local item = selectedIdx and PLC.Session.items[selectedIdx]
		if item and detailItemLabel then
			setDetailLabel(item)
			if detailAwardNowButton and updateAwardNow(item) then
				showDetailFor(selectedIdx) -- the row's layout changes with it
			end
		end
	end, 1)
end

function SessionFrame:UpdateSending()
	if not header or not header.sending or not (PLC.Comms and PLC.Comms.Protocol and PLC.Comms.Protocol.Pending) then
		return
	end
	local session, bulk = PLC.Comms.Protocol:Pending()
	local waiting = session + bulk
	header.sending:SetText(waiting > 0 and string.format(L["SESSIONFRAME_SENDING"], waiting) or "")
	header.sending:SetShown(waiting > 0)
end

local function stopTicker()
	if tickerHandle then
		PLC:CancelTimer(tickerHandle)
		tickerHandle = nil
	end
end

-- Only worth ticking while there's an unawarded item still actively counting down -- an
-- all-awarded or all-expired session has nothing left that changes second to second.
local function hasLiveCountdown(rows)
	local now = time()
	for _, row in ipairs(rows) do
		if not row.awarded and row.deadlineAt and now < row.deadlineAt then
			return true
		end
		-- Trade-window timers (Loot/BagTracker.lua) count down too.
		local item = PLC.Session.items[row.idx]
		if item and item.tradeExpiresAt and now < item.tradeExpiresAt then
			return true
		end
	end
	return false
end

-- Remaining trade time on an icon: "1h 52m" / "45m" (colored by urgency), "BoE", or "exp".
local function applyTradeBadge(holder, item)
	local BagTracker = PLC.Loot.BagTracker
	local left = BagTracker:SecondsLeft(item)
	if left == 0 then
		holder.tradeBadge:SetText(L["TRADETIME_SHORT_EXPIRED"])
		holder.tradeBadge:SetTextColor(Primitives.color("warning", 1))
	elseif left then
		local text = left >= 3600 and string.format("%dh", math.floor(left / 3600)) or BagTracker.FormatShort(left)
		holder.tradeBadge:SetText(text)
		holder.tradeBadge:SetTextColor(Primitives.color(BagTracker.ColorFor(left)))
	elseif item and item.boe then
		holder.tradeBadge:SetText(L["TRADETIME_SHORT_BOE"])
		holder.tradeBadge:SetTextColor(Primitives.color("dim"))
	else
		holder.tradeBadge:SetText("")
	end
end

-- Several icons per sidebar row (ICONS_PER_ROW) instead of one -- a raid can easily bag a dozen+ items over a few
-- hours, and a single-wide column meant a lot of scrolling for not much payoff at this narrow a
-- width. Status is shown via the icon's border color (no room for inline text at this width)
-- plus a tooltip naming the item and its status on hover; a depleting bar directly under each
-- icon is its own per-item countdown visual (see docs/SPECIFICATION.md's bagged-item workflow
-- notes for the Awarded > Pre-awarded > Expired > Pending status priority).
local ICON_SIZE = 30
local ICON_GAP = 2 -- between the icon columns -- kept tight on purpose, see user feedback
-- Four a row: with two, a raid's worth of loot made the window very tall.
local ICONS_PER_ROW = 4
-- The window's margin, all around: the toolbar, the bottom buttons and the right edge of the
-- buttons and the candidate grid. It's the width of a scrollbar's strip plus the 1px border, so the
-- icons have as much room on their left as the sidebar's scrollbar strip leaves on their right, and
-- the grid's scrollbar strip fits in the margin on the right.
local MARGIN = PLC.UI.Widgets.ScrollFrame.RESERVED_WIDTH + 1
local DETAIL_GAP = 8 -- the divider to the item details
local BAR_GAP = 1
local BAR_HEIGHT = 3
local ICON_CELL_HEIGHT = ICON_SIZE + BAR_GAP + BAR_HEIGHT
-- No added slack -- DataTable centers each cell vertically within its row (see
-- UI/Widgets/DataTable.lua:Layout's `cell:SetPoint("LEFT", row, "LEFT", x, 0)`), so a row any
-- taller than the cell itself shows up as unwanted top/bottom padding on every icon.
local ICON_ROW_HEIGHT = ICON_CELL_HEIGHT
-- The icon columns, plus UI/Widgets/ScrollFrame.lua's own reserved strip for the scrollbar
-- (it carves that out of whatever width it's given, rather than needing extra room outside it --
-- see ScrollFrame.lua for why), so the icon columns still get their full width and the scrollbar
-- still fits, both within this one container.
local ICON_SIDEBAR_WIDTH = ICON_SIZE * ICONS_PER_ROW + ICON_GAP * (ICONS_PER_ROW - 1) + PLC.UI.Widgets.ScrollFrame.RESERVED_WIDTH

-- Recomputes just the depleting bar from whatever update() last stashed on the holder
-- (holder.deadlineAt/holder.awardedState) -- factored out so it can run both from update() (for
-- immediate correctness whenever the underlying data actually changes) and from a per-frame
-- OnUpdate (see iconColumn below) for smooth continuous motion in between. Driving the bar purely
-- from the once-a-second ticker made it visibly step/jump instead of sliding.
local function applyIconTimerVisual(holder)
	if holder.awardedState or not holder.deadlineAt or time() >= holder.deadlineAt then
		holder.timerTrack:Hide()
		holder.timerBar:Hide()
		return
	end
	local remaining = holder.deadlineAt - time()
	local total = math.max(1, PLC.Session.responseTimeoutSeconds)
	local colorName = remaining <= 10 and "warning" or "accent"
	local r, g, b = Primitives.color(colorName)
	holder.timerTrack:Show()
	holder.timerBar:Show()
	holder.timerBar:SetWidth(math.max(0.5, ICON_SIZE * math.min(1, remaining / total)))
	holder.timerBar:SetColorTexture(r, g, b, 1)
end

-- Each DataTable row holds up to two items (see pairItemRows below) -- `suffix` ("1"/"2") picks
-- which half of the row this particular column reads/writes, so the same builder serves both
-- columns. Each icon is its own clickable Button (not a generic DataTable row click, which only
-- ever gets ONE data item per row) with its own hover tooltip and selection highlight.
local function iconColumn(suffix)
	return {
		width = tonumber(suffix) < ICONS_PER_ROW and (ICON_SIZE + ICON_GAP) or ICON_SIZE,
		isWidget = true,
		create = function(row)
			local holder = CreateFrame("Button", nil, row)
			holder:SetSize(ICON_SIZE, ICON_CELL_HEIGHT)

			holder.iconFrame = CreateFrame("Frame", nil, holder)
			holder.iconFrame:SetSize(ICON_SIZE, ICON_SIZE)
			-- TOPLEFT, not TOP -- every column but the last has a holder ICON_GAP wider than the icon itself (the
			-- gap reserved between the columns), and centering would have split that gap
			-- evenly on both sides of the icon instead of putting all of it on the right, between
			-- the icons, which read as an unwanted left-edge padding on every single icon.
			holder.iconFrame:SetPoint("TOPLEFT")

			holder.texture = holder.iconFrame:CreateTexture(nil, "ARTWORK")
			holder.texture:SetPoint("TOPLEFT", 1, -1)
			holder.texture:SetPoint("BOTTOMRIGHT", -1, 1)
			holder.border = Primitives.createBorder(holder.iconFrame)

			holder.selectionGlow = Primitives.createTexture(holder.iconFrame, "OVERLAY", "accent", 0.35)
			holder.selectionGlow:SetAllPoints()
			holder.selectionGlow:Hide()

			-- Remaining trade time, bottom-right on the icon (see applyTradeBadge). Its own frame
			-- level above the icon so the text draws over the texture.
			local badgeFrame = CreateFrame("Frame", nil, holder.iconFrame)
			badgeFrame:SetAllPoints()
			badgeFrame:SetFrameLevel(holder.iconFrame:GetFrameLevel() + 2)
			holder.tradeBadge = Primitives.createText(badgeFrame, "", 10)
			holder.tradeBadge:SetPoint("BOTTOMRIGHT", -1, 1)
			holder.tradeBadge:SetShadowColor(0, 0, 0, 1)
			holder.tradeBadge:SetShadowOffset(1, -1)

			-- Depleting bar directly beneath the icon -- a full-strength colored fill on its own
			-- small track reads far more clearly at a glance than a faint tint behind an icon that
			-- already covers almost the entire cell (the previous row-background approach).
			holder.timerTrack = Primitives.createTexture(holder, "BACKGROUND", "scroll")
			holder.timerTrack:SetPoint("TOPLEFT", holder.iconFrame, "BOTTOMLEFT", 0, -BAR_GAP)
			holder.timerTrack:SetSize(ICON_SIZE, BAR_HEIGHT)
			holder.timerTrack:Hide()

			holder.timerBar = holder:CreateTexture(nil, "ARTWORK")
			holder.timerBar:SetPoint("TOPLEFT", holder.timerTrack, "TOPLEFT")
			holder.timerBar:SetHeight(BAR_HEIGHT)
			holder.timerBar:Hide()

			-- Only a Frame/Button can run OnUpdate (plain Texture regions can't -- there's no
			-- `texture:SetScript`), which is why this lives on `holder` itself rather than on the
			-- bar texture directly. WoW already skips OnUpdate for hidden frames, so this costs
			-- nothing while the row is scrolled out of view.
			holder:SetScript("OnUpdate", function()
				applyIconTimerVisual(holder)
			end)

			holder:SetScript("OnEnter", function(self)
				GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
				GameTooltip:SetText(holder.tooltipName or "?")
				if holder.tooltipStatus then
					GameTooltip:AddLine(holder.tooltipStatus, 1, 1, 1)
				end
				if holder.tooltipRemaining then
					GameTooltip:AddLine(holder.tooltipRemaining, 0.6, 0.6, 0.6)
				end
				local item = holder.itemIdx and PLC.Session.items[holder.itemIdx]
				local tradeText, tradeColor = PLC.Loot.BagTracker:StatusText(item)
				if tradeText then
					local r, g, b = Primitives.color(tradeColor)
					GameTooltip:AddLine(tradeText, r, g, b)
				end
				-- Who already received this item (UI/HistoryFrame.lua).
				PLC.UI.HistoryFrame.AddItemLines(GameTooltip, item and item.link)
				GameTooltip:Show()
			end)
			holder:SetScript("OnLeave", function()
				GameTooltip:Hide()
			end)
			holder:SetScript("OnClick", function()
				if holder.itemIdx then
					SessionFrame:SelectItem(holder.itemIdx)
				end
			end)

			return holder
		end,
		update = function(holder, rowData)
			local idx = rowData["idx" .. suffix]
			holder.itemIdx = idx
			if not idx then
				holder:Hide()
				return
			end
			holder:Show()

			local link = rowData["link" .. suffix]
			local icon = rowData["icon" .. suffix]
			local awarded = rowData["awarded" .. suffix]
			local awardReason = rowData["awardReason" .. suffix]
			local preAwardGuid = rowData["preAwardGuid" .. suffix]
			local preAwardReason = rowData["preAwardReason" .. suffix]
			local deadlineAt = rowData["deadlineAt" .. suffix]

			holder.texture:SetTexture(icon or "Interface\\Icons\\INV_Misc_QuestionMark")
			holder.tooltipName = link or "?"
			holder.selectionGlow:SetShown(selectedIdx == idx)

			local borderColor
			holder.tooltipRemaining = nil
			if awarded then
				if awardReason == "disenchant" then
					holder.tooltipStatus = L["SESSIONFRAME_DISENCHANTED"]
				elseif awardReason == "bank" then
					holder.tooltipStatus = L["SESSIONFRAME_BANKED"]
				else
					local entry = PLC.Roster:Get(awarded)
					holder.tooltipStatus = string.format(L["SESSIONFRAME_AWARDED_TO"], PLC.Roster:ShortName(entry and entry.name) or "?")
				end
				-- Green, not the dim gray this used to be -- that was nearly indistinguishable
				-- from a plain pending icon, so clicking Award looked like it did nothing (the
				-- auto-advance to the next pending item made it worse, since the view moves away
				-- immediately). Distinct from the accent/orange "Staged" pre-award color on
				-- purpose -- Awarded is final, staged isn't. Disenchant isn't a third visual
				-- state, just different tooltip wording on these same two border colors.
				borderColor = "success"
			elseif preAwardGuid then
				if preAwardReason == "disenchant" then
					local entry = PLC.Roster:Get(preAwardGuid)
					holder.tooltipStatus = string.format(L["SESSIONFRAME_STAGED_DISENCHANT"], PLC.Roster:ShortName(entry and entry.name) or "?")
				elseif preAwardReason == "bank" then
					holder.tooltipStatus = L["VOTINGFRAME_STAGED_BANKING"]
				else
					local entry = PLC.Roster:Get(preAwardGuid)
					holder.tooltipStatus = string.format(L["SESSIONFRAME_PREAWARDED_TO"], PLC.Roster:ShortName(entry and entry.name) or "?")
				end
				borderColor = "accent"
			elseif deadlineAt and time() > deadlineAt then
				holder.tooltipStatus = L["SESSIONFRAME_EXPIRED"]
				borderColor = "warning"
			else
				holder.tooltipStatus = L["SESSIONFRAME_PENDING"]
				borderColor = "border"
			end
			Primitives.setBorderColor(holder.border, borderColor)

			-- Not just an "expired" check -- awarded/pre-awarded items keep their own deadline in
			-- the background too (CollectDetectedItems/AddManualItem never clear it just because a
			-- decision was staged), so the bar/tooltip line only show while still actually counting
			-- down for someone to respond to.
			local item = PLC.Session.items[idx]
			applyTradeBadge(holder, item)
			if item and (item.untradable or PLC.Loot.BagTracker:SecondsLeft(item) == 0) and not awarded then
				Primitives.setBorderColor(holder.border, "warning")
			end

			holder.deadlineAt = deadlineAt
			holder.awardedState = awarded
			if not awarded and deadlineAt and time() < deadlineAt then
				holder.tooltipRemaining = string.format(L["SESSIONFRAME_TIME_LEFT"], math.ceil(deadlineAt - time()))
			end
			applyIconTimerVisual(holder)
		end,
	}
end

local ICON_COLUMNS = {}
for i = 1, ICONS_PER_ROW do
	ICON_COLUMNS[i] = iconColumn(tostring(i))
end

local function flatItemRows()
	local rows = {}
	for idx, item in pairs(PLC.Session.items) do
		-- Awarded items stay listed, after the ones still to decide, so the council can look back at
		-- their votes, until the master looter removes them (Session:End). A new review pass only
		-- puts up what isn't awarded.
		do
			table.insert(rows, {
				idx = idx,
				link = item.link,
				icon = item.icon,
				awarded = item.awarded,
				awardReason = item.awardReason,
				preAwardGuid = item.preAwardGuid,
				preAwardReason = item.preAwardReason,
				deadlineAt = item.deadlineAt,
			})
		end
	end
	table.sort(rows, function(a, b)
		if (a.awarded ~= nil) ~= (b.awarded ~= nil) then
			return b.awarded ~= nil
		end
		return a.idx < b.idx
	end)
	return rows
end

-- Packs the flat, sorted item list into rows of ICONS_PER_ROW, the shape ICON_COLUMNS expects --
-- row.idx3/link3/etc. are simply absent (not nil-filled) past the last item, which iconColumn's
-- update() reads as "nothing in this cell" and hides it.
local function packItemRows(flat)
	local rows = {}
	for i = 1, #flat, ICONS_PER_ROW do
		local row = {}
		for column = 1, ICONS_PER_ROW do
			local item = flat[i + column - 1]
			if item then
				row["idx" .. column], row["link" .. column], row["icon" .. column] = item.idx, item.link, item.icon
				row["awarded" .. column], row["awardReason" .. column] = item.awarded, item.awardReason
				row["preAwardGuid" .. column], row["preAwardReason" .. column] = item.preAwardGuid, item.preAwardReason
				row["deadlineAt" .. column] = item.deadlineAt
			end
		end
		table.insert(rows, row)
	end
	return rows
end

local function firstPendingIdx(rows)
	for _, row in ipairs(rows) do
		if not row.awarded then
			return row.idx
		end
	end
	return nil
end

-- Session:RemoveItem already triggers notifySessionFrame -> OnSessionUpdated -> refresh() on
-- success, but stays silent on its (defensive, shouldn't-happen-given-the-button's-own-visibility-
-- rule) no-op paths -- the explicit refresh() call after this keeps selectedIdx consistent with
-- reality either way, not just in the success case.
local function onRemoveClick()
	if not selectedIdx then
		return
	end
	PLC.Session:RemoveItem(selectedIdx)
	selectedIdx = nil
	refresh()
end

-- Remove and Disenchant+Banking+vote-count share the same top-right slot (see ensureFrame) rather than
-- needing separate rows -- they're never both meaningful at once: Remove only applies outside an
-- active review (Session:IsHolder() itself requires state == "active", so Session:SetPreAward/
-- SetEnchanter are no-ops the whole time Remove would be shown anyway), so showing one always
-- means hiding the other, never both or neither.
--
-- The item name gets the row up to whatever else is on it:
--   "buttons"  the holder: the vote count sits left of Banking and Disenchant
--   "count"    a council member, who has no buttons and needs the room: their count also has to
--              fit what's staged
--   "remove"   the Remove button
--   nil        nothing, the whole row
local function layoutDetailHeader(rowContent)
	detailVoteCountText:ClearAllPoints()
	if rowContent == "buttons" and detailAwardNowButton:IsShown() then
		detailVoteCountText:SetPoint("RIGHT", detailAwardNowButton, "LEFT", -10, 0)
	elseif rowContent == "buttons" then
		detailVoteCountText:SetPoint("RIGHT", detailBankButton, "LEFT", -10, 0)
	else
		detailVoteCountText:SetPoint("RIGHT", detailDisenchantButton, "RIGHT", 0, 0)
	end

	detailItemHover:ClearAllPoints()
	detailItemHover:SetPoint("TOPLEFT")
	if rowContent == "buttons" or rowContent == "count" then
		detailItemHover:SetPoint("RIGHT", detailVoteCountText, "LEFT", -10, 0)
	elseif rowContent == "remove" then
		detailItemHover:SetPoint("RIGHT", detailRemoveButton, "LEFT", -10, 0)
	else
		detailItemHover:SetPoint("RIGHT", detailDisenchantButton, "RIGHT")
	end
end

-- Award now: for the holder, on an item still to decide in the running pass, once its trade time is
-- running out (Loot/BagTracker.lua's LOW_TRADE_SECONDS). Checked every second by the ticker too, so
-- it appears as the time drops. Returns whether that changed.
local function wantsAwardNow(item)
	if not item or item.awarded or PLC.Session.state ~= "active" or not PLC.Session:IsHolder() then
		return false
	end
	local left = PLC.Loot.BagTracker:SecondsLeft(item)
	return left ~= nil and left > 0 and left <= PLC.Loot.BagTracker.LOW_TRADE_SECONDS
end

function updateAwardNow(item)
	local want = wantsAwardNow(item)
	if want == detailAwardNowButton:IsShown() then
		return false
	end
	detailAwardNowButton:SetShown(want)
	return true
end

-- An item picked on purpose, by clicking its icon: an awarded one stays selected, to look back at
-- its votes (see refresh).
function SessionFrame:SelectItem(idx)
	lookingBackIdx = idx
	showDetailFor(idx)
	if dataTable then
		dataTable:Refresh()
	end
end

function showDetailFor(idx)
	selectedIdx = idx
	local item = idx and PLC.Session.items[idx]
	-- Only the council sees the voting grid (responses, staged picks); only the holder gets the
	-- controls (Disenchant and Banking here, Award in the grid -- see UI/VotingFrame.lua). Everyone else sees
	-- the item list and a short notice.
	local isCouncil = PLC.Session:IsCouncilMember() or PLC.Session:IsHolder()
	detailNotice:SetShown(item ~= nil and not isCouncil)
	if item and not isCouncil then
		setDetailLabel(item)
		detailItemHover.itemLink = item.link
		detailRemoveButton:Hide()
		detailDisenchantButton:Hide()
		detailBankButton:Hide()
		detailAwardNowButton:Hide()
		detailVoteCountText:Hide()
		detailContainer:Hide()
		layoutDetailHeader(nil)
	elseif item then
		setDetailLabel(item)
		detailItemHover.itemLink = item.link
		local active = PLC.Session.state == "active"
		-- Awarded and handed over, it's finished, and can go; awarded and not, Loot Trades needs it.
		local canRemove = not active and (not item.awarded or item.traded) and PLC.Session:CanManage()
		detailRemoveButton:SetShown(canRemove)
		local isHolder = PLC.Session:IsHolder()
		local decided = item.awarded ~= nil
		-- Awarded and not handed over yet: whoever ran the pass can still send it to the Enchanter
		-- or the bank instead (UI/VotingFrame.lua:CanReAward), in a pass or after it.
		local reaward = decided and not item.traded and PLC.Session:IsOwner()
		local buttons = (active and isHolder and not decided) or reaward
		detailDisenchantButton:SetShown(buttons)
		detailBankButton:SetShown(buttons)
		updateAwardNow(item)
		layoutDetailHeader((buttons and "buttons") or (active and "count") or (canRemove and "remove") or nil)
		detailVoteCountText:SetShown(active or buttons)
		detailContainer:Show()
		votingPanel:ShowItem(idx)
	else
		detailItemLabel:SetText(L["SESSIONFRAME_NO_ITEMS"])
		detailItemHover.itemLink = nil
		detailRemoveButton:Hide()
		detailDisenchantButton:Hide()
		detailBankButton:Hide()
		detailAwardNowButton:Hide()
		detailVoteCountText:Hide()
		detailContainer:Hide()
		layoutDetailHeader(nil)
	end
end

-- Start: whoever may start a review pass (the master looter -- Session:CanStart). End / Award
-- All: only the holder of the running session. Remove All: whoever manages the item list.
local function updateButtons(flat)
	local isHolder = PLC.Session:IsHolder()
	startButton:SetShown(PLC.Session.state ~= "active" and PLC.Session:CanStart())
	endButton:SetShown(isHolder)
	awardAllButton:SetShown(isHolder)
	removeAllButton:SetShown(#flat > 0 and PLC.Session:CanManage())
end

-- Shows who holds the current review pass directly in the window's own title bar (previously
-- only a one-time chat line on session start, easy to miss/scroll past) -- hidden entirely
-- outside an active session, since there's no "holder" otherwise.
local function updateHeaderOwner()
	if not header then
		return
	end
	if PLC.Session.state == "active" and PLC.Session.owner then
		local text = string.format(L["STARTED_BY_LABEL"], PLC.Roster:ShortName(PLC.Session.owner.name) or "?")
		header.ownerLabel:SetText(PLC.Session.preview and (text .. "  " .. L["PREVIEW_LABEL"]) or text)
		header.ownerLabel:Show()
	else
		header.ownerLabel:Hide()
	end
end

-- Rebuilds the Enchanter dropdown's display text + entry list -- called from refresh() so it
-- stays live across roster changes, profession syncs, and holder picks alike. Hard-filtered to
-- roster members Data/Professions.lua currently shows as actually having Enchanting trained --
-- NOT "everyone, with enchanters just highlighted green" like an earlier round of this had it.
-- That softer version is exactly what let a non-enchanter get picked (by the alphabetical default,
-- or by a holder clicking the wrong name in a long list) in the first place; hard-filtering closes
-- it at the source instead of trying to make the wrong option merely less likely. Entries are
-- sorted alphabetically by short name (PLC.Roster:ShortName), `checked` (not `selected` -- see
-- UI/Widgets/PopupMenu.lua's Render, which only ever reads `checked` for its checkmark) matches
-- Session:GetEnchanterGuid()'s current pick. When the list is empty (nobody's Enchanting has
-- synced yet) the dropdown shows a placeholder and opens to an empty popup rather than silently
-- falling back to someone without Enchanting.
local function updateEnchanterDropdown()
	if not enchanterDropdown then
		return
	end
	local list = {}
	for guid, entry in PLC.Roster:IterateGroup() do
		if PLC.Professions:HasProfession(guid, PLC.Professions.ENCHANTING_KEY) then
			table.insert(list, { guid = guid, name = PLC.Roster:ShortName(entry.name) })
		end
	end
	table.sort(list, function(a, b) return a.name < b.name end)

	local currentGuid = PLC.Session:GetEnchanterGuid()
	local displayText = L["SESSIONFRAME_NO_ENCHANTER"]
	local entries = {}
	for _, candidate in ipairs(list) do
		local checked = candidate.guid == currentGuid
		if checked then
			displayText = candidate.name
		end
		table.insert(entries, {
			text = candidate.name,
			checked = checked,
			onClick = function()
				PLC.Session:SetEnchanter(candidate.guid)
			end,
		})
	end
	-- Read-only for everyone but the holder (Session:SetEnchanter is holder-only anyway).
	local canEdit = PLC.Session:IsHolder()
	DropdownWidget.setEntries(enchanterDropdown, displayText, canEdit and entries or nil)
	enchanterDropdown:EnableMouse(canEdit)
	enchanterDropdown.arrow:SetShown(canEdit)
end

-- Rebuilds the icon list, keeps/advances the selection, and updates the bottom button row --
-- called whenever the frame is (re)shown, after Start()/End()/Award All/Remove, and from
-- Session's notifySessionFrame forward-hook whenever the item set or an award/pre-award changes
-- while this window is open. Assigns to the forward-declared local above (not `local function`
-- again here) since onRemoveClick, defined earlier in the file, already calls it.
function refresh()
	if not dataTable then
		return
	end

	local flat = flatItemRows()

	-- Auto-selects the first not-yet-awarded item, and auto-advances off whatever was selected
	-- once it gets awarded -- never auto-advances AWAY from an item the user deliberately picked:
	-- one still pending, or an awarded one clicked to look back at its votes (lookingBackIdx).
	-- With nothing left to decide, the selection stays, or goes to the first item, so the window
	-- never goes blank while there's something to look at. Resolved before SetRows below, since
	-- icon cells read `selectedIdx` directly (a closed-over upvalue, not a parameter) while rendering.
	local selected = selectedIdx and PLC.Session.items[selectedIdx]
	if not selected then
		selectedIdx, lookingBackIdx = nil, nil
	end
	if not selected or (selected.awarded and selectedIdx ~= lookingBackIdx) then
		selectedIdx = firstPendingIdx(flat) or selectedIdx or (flat[1] and flat[1].idx)
	end

	dataTable:SetRows(packItemRows(flat))
	showDetailFor(selectedIdx)

	updateButtons(flat)
	updateHeaderOwner()
	updateEnchanterDropdown()

	if hasLiveCountdown(flat) then
		startTicker()
	else
		stopTicker()
	end
end

-- Exposed for UI/VotingFrame.lua's Award/Disenchant buttons -- both only ever stage a pick
-- (Session:SetPreAward), never commit directly, then call this to move the sidebar on to the
-- next item automatically. Walks the same flat, index-sorted list refresh() builds; a staged-but-
-- not-yet-final item is still a valid stop (that's the whole point of the stage-everything flow)
-- -- only a truly finished (awarded) item is skipped. No-ops at the end of the list (stays put
-- rather than wrapping or clearing the selection) -- the holder presses Award All from there.
function SessionFrame:AdvanceToNextItem()
	if not dataTable then
		return
	end
	local flat = flatItemRows()
	local currentPos
	for i, row in ipairs(flat) do
		if row.idx == selectedIdx then
			currentPos = i
			break
		end
	end
	if not currentPos then
		return
	end
	for i = currentPos + 1, #flat do
		if not flat[i].awarded then
			selectedIdx = flat[i].idx
			refresh()
			return
		end
	end
end

local function onStartClick()
	PLC.Session:Start()
	refresh()
end

local function onEndClick()
	PLC.Session:End()
	refresh()
end

StaticPopupDialogs["PIXLLOOTCOUNCIL_REMOVE_ALL"] = {
	text = L["SESSIONFRAME_REMOVE_ALL_CONFIRM"],
	button1 = YES,
	button2 = NO,
	OnAccept = function()
		PLC.Session:RemoveAllItems()
		refresh()
	end,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
}

-- Everything but what's awarded and still to hand over (Session:RemoveAllItems).
local function onRemoveAllClick()
	local count = 0
	for _, item in pairs(PLC.Session.items) do
		if not item.awarded or item.traded then
			count = count + 1
		end
	end
	if count > 0 then
		StaticPopup_Show("PIXLLOOTCOUNCIL_REMOVE_ALL", count)
	end
end

local function onAwardAllClick()
	PLC.Session:AwardAllPreAwarded()
	refresh()
end

-- The corner grip: sideways scales the whole window (profile.sessionScale), so everything in it gets
-- bigger or smaller together; down and up change its height, for more or fewer items at once. The
-- top-left corner stays where it is.
local SCALE_RANGE = { 0.7, 1.6 }
local HEIGHT_RANGE = { 390, 830 }
local SCREEN_EDGE = 8 -- pixels the window keeps from the bottom of the screen while resizing

local function makeScalable(window, width)
	local grip = Primitives.makeResizable(window, width, HEIGHT_RANGE[1], width, HEIGHT_RANGE[2])
	local start
	local function follow()
		local x, y = GetCursorPosition()
		local profile = PLC.db.profile
		local widthPx = width * start.effective
		local scale = start.own * (widthPx + x - start.x) / widthPx
		profile.sessionScale = math.max(SCALE_RANGE[1], math.min(SCALE_RANGE[2], scale))
		Primitives.applyScale(window)
		local effective = window:GetEffectiveScale()
		local heightPx = start.height * start.effective + (start.y - y)
		-- Never past the bottom of the screen.
		local tallest = math.min(HEIGHT_RANGE[2], (start.top - SCREEN_EDGE) / effective)
		window:SetHeight(math.max(HEIGHT_RANGE[1], math.min(tallest, heightPx / effective)))
		window:ClearAllPoints()
		window:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", start.left / effective, start.top / effective)
	end
	local function stop()
		start = nil
		grip:SetScript("OnUpdate", nil)
	end
	grip:SetScript("OnMouseDown", function()
		local x, y = GetCursorPosition()
		local effective = window:GetEffectiveScale()
		start = {
			x = x, y = y,
			own = PLC.db.profile.sessionScale or 1,
			effective = effective,
			height = window:GetHeight(),
			left = window:GetLeft() * effective,
			top = window:GetTop() * effective,
		}
		grip:SetScript("OnUpdate", follow)
	end)
	grip:SetScript("OnMouseUp", stop)
	grip:SetScript("OnHide", stop)
	return grip
end

local function ensureFrame()
	if frame then
		return frame
	end

	frame = CreateFrame("Frame", "PixlLootCouncilSessionFrame", UIParent)
	Primitives.makeWindow(frame)
	-- Its own scale on top of the addon's, set by dragging the corner sideways (see makeScalable).
	Primitives.makeScaled(frame, function()
		return PLC.db.profile.sessionScale or 1
	end)
	-- Width is fixed (set at the very end of this function, once VotingFrame.GRID_WIDTH is known
	-- -- see the comment down there) but every child below positions itself via relative anchors,
	-- not absolute pixel coordinates, so building them before the frame has a final size is fine;
	-- WoW only resolves actual pixel positions at render time, well after ensureFrame() returns.
	frame:SetPoint("CENTER", 0, 50)
	frame:SetMovable(true)
	frame:EnableMouse(true)
	frame:RegisterForDrag("LeftButton")
	frame:SetScript("OnDragStart", frame.StartMoving)
	frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
	tinsert(UISpecialFrames, "PixlLootCouncilSessionFrame")
	-- Covers every way the window can close -- the header's own close button, Escape (via
	-- UISpecialFrames), or a future caller just calling frame:Hide() directly -- without needing
	-- to duplicate stopTicker() at each of those call sites.
	frame:SetScript("OnHide", function()
		stopTicker()
	end)

	frame.bg = Primitives.createTexture(frame, "BACKGROUND", "frame")
	frame.bg:SetAllPoints()
	frame.border = Primitives.createBorder(frame)

	header = CreateFrame("Frame", nil, frame)
	header:SetHeight(Theme.LAYOUT.headerHeight)
	header:SetPoint("TOPLEFT")
	header:SetPoint("TOPRIGHT")
	header.bg = Primitives.createTexture(header, "BACKGROUND", "header")
	header.bg:SetAllPoints()

	header.logo = Primitives.createLogo(header, 20)
	header.logo:SetPoint("LEFT", 10, 0)

	-- Bigger than before, and centered on the logo same as always. The subtitle below is already
	-- at Primitives.createText's hard minimum render size (11 floors to the same 9px as a
	-- smaller value would -- there's no more room to shrink it), so widening the gap to make it
	-- read as "smaller in comparison" means growing the title instead.
	header.title = Primitives.createText(header, L["SESSIONFRAME_TITLE"], 18, "title")
	-- The -2 is an empirical nudge, not 0 like every other "LEFT"-anchored pairing in this
	-- codebase: a FontString's "LEFT" anchor centers its full ascent+descent line box, not the
	-- actual rendered glyphs -- most fonts give more room below the baseline (for descenders)
	-- than above the cap-height, so the visible text sits a bit above true center once the box
	-- is tightly auto-fit with no slack for WoW's own layout to correct for that. Barely
	-- noticeable at the old 14pt size; visibly "too high" once bumped to 18pt, since the
	-- asymmetry scales with font size.
	header.title:SetPoint("LEFT", header.logo, "RIGHT", 8, -2)

	-- Anchored BOTTOMLEFT-to-BOTTOMRIGHT (baseline-ish), not the LEFT-to-RIGHT (box-center)
	-- anchor every other text pairing in this codebase uses -- box-centering a much smaller
	-- subtitle against a much bigger title left it looking like it was sitting too low, since
	-- the two texts' vertical centers matched but their baselines didn't. The +1 is a small
	-- empirical nudge for the smaller font's own baseline sitting a touch higher in its line box.
	header.ownerLabel = Primitives.createText(header, "", 11, "dim")
	header.ownerLabel:SetPoint("BOTTOMLEFT", header.title, "BOTTOMRIGHT", 10, 1)
	header.ownerLabel:Hide()

	header.close = Primitives.createCloseButton(header, 20)
	header.close:SetPoint("RIGHT", -6, 0)
	header.close:SetScript("OnClick", function()
		frame:Hide()
	end)

	header.minimize = Primitives.createMinimizeButton(header, 20)
	header.minimize:SetPoint("RIGHT", header.close, "LEFT", -2, 0)
	header.minimize:SetScript("OnClick", function()
		SessionFrame:Minimize()
	end)
	header.minimize:HookScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:SetText(L["SESSIONFRAME_MINIMIZE_TIP"])
		GameTooltip:Show()
	end)
	header.minimize:HookScript("OnLeave", function()
		GameTooltip:Hide()
	end)

	-- What's still on its way to the raid (Comms/Protocol.lua:Pending): the server lets an addon send
	-- 1 message a second after the first 10, so a busy moment can take a while, and this says so.
	header.sending = Primitives.createText(header, "", 11, "accent")
	header.sending:SetPoint("RIGHT", header.minimize, "LEFT", -10, 0)
	header.sending:Hide()

	Primitives.createSeparator(frame, -Theme.LAYOUT.headerHeight)

	-- New toolbar row for the Enchanter picker, between the header and the icon-sidebar+detail
	-- content area -- not inside `content` itself, since it's a session-wide setting rather than
	-- part of the per-item master-detail layout below it.
	enchanterRow = CreateFrame("Frame", nil, frame)
	enchanterRow:SetPoint("TOPLEFT", header, "BOTTOMLEFT", MARGIN, -8)
	enchanterRow:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", -MARGIN, -8)
	enchanterRow:SetHeight(Theme.LAYOUT.fieldHeight)

	enchanterRow.label = Primitives.createText(enchanterRow, L["SESSIONFRAME_ENCHANTER_LABEL"], 12, "white")
	enchanterRow.label:SetPoint("LEFT")

	-- Resized down from Dropdown.createDropdownButton's 260px default -- this window's width is
	-- derived from the detail grid below (see the end of this function) and isn't wide enough to
	-- spare for a full-size dropdown on top of the sidebar/grid it already has to fit.
	enchanterDropdown = DropdownWidget.createDropdownButton(enchanterRow)
	enchanterDropdown:SetSize(180, Theme.LAYOUT.fieldHeight)
	enchanterDropdown:SetPoint("LEFT", enchanterRow.label, "RIGHT", 8, 0)

	-- Shortcuts to every other window, right-aligned in the same toolbar row (built right to left).
	-- Each window's own Open() prints a short note instead when there's nothing to show. Fixed
	-- widths, not label-sized: on a cold start the font may not be loaded yet when this is built, so
	-- measuring the label would come out too narrow (see Primitives.RefreshFonts).
	local shortcuts = {
		{ L["SESSIONFRAME_OPEN_OPTIONS"], 66, function() PLC.UI.OptionsFrame:Open() end },
		{ L["SESSIONFRAME_OPEN_HISTORY"], 66, function() PLC.UI.HistoryFrame:Open() end },
		{ L["SESSIONFRAME_OPEN_TRADES"], 62, function() PLC.UI.TradeFrame:OpenOrNotify() end },
		{ L["SESSIONFRAME_OPEN_LOOT"], 50, function() PLC.UI.LootFrame:Open() end },
	}
	local anchor
	for _, shortcut in ipairs(shortcuts) do
		local button = ButtonWidget.createButton(enchanterRow, shortcut[1], shortcut[2])
		button:SetHeight(Theme.LAYOUT.fieldHeight)
		if anchor then
			button:SetPoint("RIGHT", anchor, "LEFT", -4, 0)
		else
			button:SetPoint("RIGHT")
		end
		button:SetScript("OnClick", shortcut[3])
		anchor = button
	end

	startButton = ButtonWidget.createButton(frame, L["SESSIONFRAME_START"], 160)
	startButton:SetPoint("BOTTOM", 0, MARGIN)
	startButton:SetScript("OnClick", onStartClick)

	endButton = ButtonWidget.createButton(frame, L["SESSIONFRAME_END"], 140)
	-- Bottom-right, ending in line with the buttons above it.
	endButton:SetPoint("BOTTOMRIGHT", -MARGIN, MARGIN)
	endButton:SetScript("OnClick", onEndClick)

	awardAllButton = ButtonWidget.createButton(frame, L["SESSIONFRAME_AWARDALL"], 140)
	awardAllButton:SetPoint("BOTTOM", -90, MARGIN)
	awardAllButton:SetScript("OnClick", onAwardAllClick)

	-- Bottom-left, away from the main actions: clears every not-yet-awarded item (confirmed first).
	removeAllButton = ButtonWidget.createButton(frame, L["SESSIONFRAME_REMOVE_ALL"], 100)
	removeAllButton:SetPoint("BOTTOMLEFT", MARGIN, MARGIN)
	removeAllButton:SetScript("OnClick", onRemoveAllClick)

	-- Anchored to frame's actual corners, not a button's position -- see git history for why
	-- this matters (a prior version anchored to a centered button's TOPRIGHT and silently
	-- clipped everything past ~half the window's real width). It starts at the margin on the left,
	-- with the icons, and on the right ends inside the border: the grid's scrollbar strip is the
	-- right margin (see MARGIN).
	content = CreateFrame("Frame", nil, frame)
	content:SetPoint("TOPLEFT", enchanterRow, "BOTTOMLEFT", 0, -10)
	content:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -(MARGIN - PLC.UI.Widgets.ScrollFrame.RESERVED_WIDTH), 50)

	itemListContainer = CreateFrame("Frame", nil, content)
	itemListContainer:SetPoint("TOPLEFT", content, "TOPLEFT")
	itemListContainer:SetPoint("BOTTOMLEFT", content, "BOTTOMLEFT")
	itemListContainer:SetWidth(ICON_SIDEBAR_WIDTH)

	-- No scroll:SetAllPoints() here -- UI/Widgets/ScrollFrame.lua anchors it to itemListContainer
	-- itself now, reserving its own room for the scrollbar inside that (see ICON_SIDEBAR_WIDTH
	-- above), so the icon columns and the scrollbar both fit within the sidebar's own bounds.
	dataTable = DataTable.Create(itemListContainer, ICON_ROW_HEIGHT)
	dataTable:SetColumns(ICON_COLUMNS)

	local divider = Primitives.createTexture(content, "ARTWORK", "borderDim")
	divider:SetPoint("TOPLEFT", itemListContainer, "TOPRIGHT")
	divider:SetPoint("BOTTOMLEFT", itemListContainer, "BOTTOMRIGHT")
	divider:SetWidth(1)

	detailArea = CreateFrame("Frame", nil, content)
	detailArea:SetPoint("TOPLEFT", itemListContainer, "TOPRIGHT", DETAIL_GAP, 0)
	detailArea:SetPoint("BOTTOMRIGHT", content, "BOTTOMRIGHT")

	-- One compact header bar: item name (left) and, sharing the same top-right slot (see
	-- showDetailFor), either the Remove button (outside an active review) or the vote count +
	-- Banking and Disenchant buttons (during one) -- previously two stacked rows (item name+Remove, then the
	-- embedded panel's own "N of M voted"+Disenchant row below a second separator), which ate
	-- extra vertical space for no reason once Disenchant existed. Both buttons' final TOPRIGHT
	-- anchor is set further below, once VotingFrame.GRID_WIDTH is known (set by CreatePanel) --
	-- they line up with the embedded grid's own right edge, not detailArea's full width, which is
	-- wider than the grid's fixed-width columns actually fill (see frame:SetSize's width comment).

	-- Only ever meaningful pre-Start()/post-End() for a not-yet-awarded item -- there's no wire
	-- command to retract an item once it's been broadcast (Session:RemoveItem enforces the same
	-- rule independently); showDetailFor keeps this hidden the rest of the time.
	detailRemoveButton = ButtonWidget.createButton(detailArea, L["SESSIONFRAME_REMOVE"], 70)
	detailRemoveButton:SetScript("OnClick", onRemoveClick)

	-- Same top-right slot as detailRemoveButton -- showDetailFor shows exactly one of the two,
	-- never both (see its own comment for why that's always safe).
	-- Both are just wide enough for their labels: the item name and the vote count share this row.
	detailDisenchantButton = ButtonWidget.createButton(detailArea, L["VOTINGFRAME_DISENCHANT"], 78)
	detailBankButton = ButtonWidget.createButton(detailArea, L["VOTINGFRAME_BANKING"], 62)
	detailBankButton:SetPoint("RIGHT", detailDisenchantButton, "LEFT", -4, 0)

	-- Award now: this one item, without waiting for Award All, once its trade time runs low. It
	-- needs a pick first (Award on a row, Disenchant or Banking), and says so otherwise.
	detailAwardNowButton = ButtonWidget.createButton(detailArea, L["SESSIONFRAME_AWARD_NOW"], 92)
	detailAwardNowButton:SetPoint("RIGHT", detailBankButton, "LEFT", -4, 0)
	detailAwardNowButton.label:SetTextColor(Primitives.color("warning"))
	detailAwardNowButton:Hide()
	detailAwardNowButton:SetScript("OnClick", function()
		local item = selectedIdx and PLC.Session.items[selectedIdx]
		if not item then
			return
		end
		if not item.preAwardGuid then
			print(L["CHAT_PREFIX"] .. L["SESSIONFRAME_AWARD_NOW_PICK"])
			return
		end
		if PLC.Session:AwardNow(selectedIdx) then
			-- On to the next item still to decide (refresh picks it), not staying on this one.
			selectedIdx, lookingBackIdx = nil, nil
			refresh()
		end
	end)
	detailAwardNowButton:HookScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:SetText(L["SESSIONFRAME_AWARD_NOW"])
		GameTooltip:AddLine(L["TIP_AWARD_NOW"], 1, 1, 1, true)
		GameTooltip:Show()
	end)
	detailAwardNowButton:HookScript("OnLeave", function()
		GameTooltip:Hide()
	end)

	detailVoteCountText = Primitives.createText(detailArea, "", 11, "dim")

	-- A Frame wrapping the label, not the label itself -- a FontString has no SetScript, so
	-- showing a tooltip on hover needs an actual Frame to own OnEnter/OnLeave. Its right edge is
	-- up to layoutDetailHeader, and the label stops at the same edge, so anything too long is cut
	-- short instead of running into what's next to it: hovering shows all of it.
	detailItemHover = CreateFrame("Frame", nil, detailArea)
	-- As tall as the buttons beside it, so the name sits level with their labels.
	detailItemHover:SetHeight(Theme.LAYOUT.buttonHeight)
	layoutDetailHeader(nil)
	Primitives.attachItemTooltip(detailItemHover)
	-- An item's own tooltip has its whole name. Below that go what the label may have lost to being
	-- cut, the trade time, and "who already received this item" (UI/HistoryFrame.lua). Anything
	-- else only needs a tooltip if it really was cut.
	detailItemHover:HookScript("OnEnter", function(self)
		if self.itemLink then
			if self.tradeText then
				local r, g, b = Primitives.color(self.tradeColor)
				GameTooltip:AddLine(self.tradeText, r, g, b)
			end
			PLC.UI.HistoryFrame.AddItemLines(GameTooltip, self.itemLink)
			GameTooltip:Show()
		elseif detailItemLabel:IsTruncated() then
			GameTooltip:SetOwner(self, "ANCHOR_TOPLEFT")
			GameTooltip:SetText(detailItemLabel:GetText(), 1, 1, 1, 1, true)
			GameTooltip:Show()
		end
	end)

	detailItemLabel = Primitives.createText(detailItemHover, "", 13, "white")
	detailItemLabel:SetPoint("LEFT")
	detailItemLabel:SetPoint("RIGHT")
	detailItemLabel:SetJustifyH("LEFT")
	detailItemLabel:SetWordWrap(false)

	Primitives.createSeparator(detailArea, -28)

	detailContainer = CreateFrame("Frame", nil, detailArea)
	detailContainer:SetPoint("TOPLEFT", 0, -36)
	detailContainer:SetPoint("BOTTOMRIGHT")

	detailNotice = Primitives.createText(detailArea, L["SESSIONFRAME_COUNCIL_ONLY"], 12, "dim")
	detailNotice:SetPoint("TOPLEFT", 0, -48)
	detailNotice:SetPoint("RIGHT", detailArea, "RIGHT", -10, 0)
	detailNotice:SetJustifyH("LEFT")
	detailNotice:SetWordWrap(true)
	detailNotice:Hide()

	votingPanel = PLC.UI.VotingFrame.CreatePanel(detailContainer, detailVoteCountText, detailDisenchantButton, detailBankButton)

	-- Only now does VotingFrame.GRID_WIDTH exist (CreatePanel just set it) -- both buttons' right
	-- edge lands exactly on the grid's own right edge (the Award column's), measured from
	-- detailArea's LEFT since the grid itself starts flush with detailArea's left edge too.
	detailDisenchantButton:SetPoint("TOPRIGHT", detailArea, "TOPLEFT", PLC.UI.VotingFrame.GRID_WIDTH, 0)
	detailRemoveButton:SetPoint("TOPRIGHT", detailArea, "TOPLEFT", PLC.UI.VotingFrame.GRID_WIDTH, 0)

	-- The window's own width is derived from the grid's real content width instead of a
	-- hand-picked number -- a hardcoded width (630, from before this round) drifted out of sync
	-- with an earlier column-narrowing pass and left a growing stripe of genuinely unused space
	-- between the grid/buttons and the window's right border. Deriving it means it can't drift
	-- again the same way if a column width ever changes: detailArea needs to fit the grid's
	-- content (GRID_WIDTH) plus the grid's own scrollbar strip (ScrollFrame.RESERVED_WIDTH); frame
	-- width then adds the margin on the left, the icon sidebar and the gap after it, and the 1px
	-- border on the right. That strip and the border make up the right margin, so the grid and its
	-- buttons end MARGIN from the window's edge, level with the toolbar above.
	local detailAreaWidth = PLC.UI.VotingFrame.GRID_WIDTH + PLC.UI.Widgets.ScrollFrame.RESERVED_WIDTH
	local frameWidth = MARGIN + ICON_SIDEBAR_WIDTH + DETAIL_GAP + detailAreaWidth
		+ (MARGIN - PLC.UI.Widgets.ScrollFrame.RESERVED_WIDTH)

	-- Height stays freely resizable -- a taller window genuinely shows more item icons in the
	-- sidebar. +30 over the pre-Enchanter-row baseline, to compensate for the toolbar row below
	-- the header without shrinking the visible item list.
	frame:SetSize(frameWidth, 530)
	makeScalable(frame, frameWidth)

	frame:Hide()
	return frame
end

-- Forward-hook target from Data/Session.lua whenever the item set or an award/pre-award status
-- changes -- only does anything while this window is actually open, same guard style as every
-- other UI forward-hook in this codebase.
function SessionFrame:OnSessionUpdated()
	if not frame or not frame:IsShown() then
		return
	end
	refresh()
end

local function showFullWindow()
	local f = ensureFrame()
	refresh()
	f:Show()
	Primitives.bringToFront(f)
	PLC.UI.LootTimersFrame:Hide()
end

-- Plain `/plc` and auto-start -- the main entry point, in whichever view was used last. This full
-- window never pops up on loot by itself (UI/LootTimersFrame.lua's small list does that, see
-- Loot/Detection.lua); any council member, not just the live ML, can use this to check progress or
-- reach the controls for a running session.
function SessionFrame:Open()
	if PLC.db.profile.sessionMinimized and PLC.UI.LootTimersFrame:HasItems() then
		PLC.UI.LootTimersFrame:Show()
	else
		showFullWindow()
	end
end

-- Swaps to the small Loot Timers view and remembers that choice.
function SessionFrame:Minimize()
	PLC.db.profile.sessionMinimized = true
	frame:Hide()
	PLC.UI.LootTimersFrame:Show()
end

-- Back from the Loot Timers view to this window.
function SessionFrame:Expand()
	PLC.db.profile.sessionMinimized = false
	showFullWindow()
end

function SessionFrame:IsShown()
	return frame ~= nil and frame:IsShown()
end

PLC:SetDefaultSlashHandler(function()
	SessionFrame:Open()
end)
