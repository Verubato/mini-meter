local addonName, addon = ...
local eventsFrame
---@type MiniFramework
local mini = addon.Framework
---@type ConfigModule
local config = addon.Config
local draggable
local text
local ticker
local lastWidth, lastHeight
local resizeQueued = false
-- The last string written to the fontstring, so an unchanged tick skips the write.
local lastMessage
-- Cached durability, and whether the client has said it moved.
local durabilityPercent
local durabilityStale = true
---@type Db
local db
-- The edge that holds still for each grow direction. The frame is resized to the text on every
-- update, so the edge its anchor point names is the only part that stays where it was.
local growEdges = {
	LEFT = "RIGHT",
	CENTER = "",
	RIGHT = "LEFT",
}

local libQTip = LibStub("LibQTip-1.0")
local tooltip
local cellProvider, cellPrototype = libQTip:CreateCellProvider()

-- A panel opened from addon code is tainted and breaks on secret values, so each row clicks a micro button.
local menuItems = {
	{ Label = "Character Info", Buttons = { "CharacterMicroButton" } },
	{ Label = "Professions", Icon = "Interface\\ICONS\\Trade_BlackSmithing", Buttons = { "ProfessionMicroButton" } },
	{
		Label = "Talents & Spellbook",
		Icon = "Interface\\ICONS\\Ability_Marksmanship",
		Buttons = { "PlayerSpellsMicroButton", "TalentMicroButton", "SpellbookMicroButton" },
	},
	{
		Label = "Achievements",
		Icon = "Interface\\ICONS\\Achievement_Quests_Completed_07",
		Buttons = { "AchievementMicroButton" },
	},
	{ Label = "Quest Log", Icon = "Interface\\GossipFrame\\ActiveQuestIcon", Buttons = { "QuestLogMicroButton" } },
	{ Label = "Housing Dashboard", Icon = "Interface\\ICONS\\Misc_RNRPaintButtonUp", Buttons = { "HousingMicroButton" } },
	{
		Label = "Guild & Communities",
		Icon = "Interface\\ICONS\\INV_Shirt_GuildTabard_01",
		Buttons = { "GuildMicroButton", "SocialsMicroButton" },
	},
	{ Label = "Group Finder", Icon = "Interface\\ICONS\\INV_Misc_Eye_02", Buttons = { "LFDMicroButton", "LFGMicroButton" } },
	{
		Label = "Warband Collections",
		Icon = "Interface\\ICONS\\MountJournalPortrait",
		Buttons = { "CollectionsMicroButton", "CompanionsMicroButton" },
	},
	-- WoW Forever keeps the button but not the toggle its click calls.
	{
		Label = "Adventure Guide",
		Icon = "Interface\\ICONS\\INV_Misc_Book_07",
		Buttons = { "EJMicroButton" },
		Requires = "ToggleEncounterJournal",
	},
}

-- Secure buttons laid over the menu rows, reused by row position.
local overlays = {}

function cellPrototype:InitializeCell()
	self.texture = self:CreateTexture()
	self.texture:SetAllPoints(self)
end

function cellPrototype:SetupCell(_, value, _, _, iconCoords, unitID)
	local tex = self.texture
	tex:SetWidth(18)
	tex:SetHeight(18)

	if unitID then
		SetPortraitTexture(tex, unitID)
		if iconCoords then
			---@diagnostic disable-next-line: deprecated
			tex:SetTexCoord(unpack(iconCoords))
		end
	else
		tex:SetTexture(value)
		-- Apply standard cropping to all icons to ensure consistent sizing
		tex:SetTexCoord(0.07, 0.93, 0.07, 0.93)
	end

	return tex:GetWidth(), tex:GetHeight()
end

function cellPrototype:ReleaseCell()
	-- required for prototype
end

local function UpdatePlaceholders(format, value)
	return string.gsub(format or "", "$value", value)
end

local function ReadPlayerDurabilityPercent()
	local curTotal, maxTotal = 0, 0

	for slot = 1, 19 do
		-- 4 = shirt (no durability)
		if slot ~= 4 then
			local cur, max = GetInventoryItemDurability(slot)
			if cur and max and max > 0 then
				curTotal = curTotal + cur
				maxTotal = maxTotal + max
			end
		end
	end

	if maxTotal == 0 then
		return nil -- nothing with durability equipped
	end

	return curTotal / maxTotal
end

---Durability moves when you take a hit, repair, or change gear, none of which happen on a
---clock, so the nineteen slot reads happen when the client says something moved.
local function GetPlayerDurabilityPercent()
	if durabilityStale then
		durabilityStale = false
		durabilityPercent = ReadPlayerDurabilityPercent()
	end

	return durabilityPercent
end

local function ResizeDraggableToText()
	-- Cleared before the early return below, otherwise a tick whose text changed without
	-- changing size leaves the queue latched shut and the frame never resizes again.
	resizeQueued = false

	local width = text:GetUnboundedStringWidth() or 0
	local height = text:GetStringHeight() or 0

	if width < 1 then
		width = 1
	end

	if height < 1 then
		height = 1
	end

	-- might help reduce flicker/noise
	if width == lastWidth and height == lastHeight then
		return
	end

	draggable:SetSize(width, height)

	lastWidth = width
	lastHeight = height
end

local function QueueResizeDraggable()
	if resizeQueued then
		return
	end

	resizeQueued = true

	-- wait for the font string to have updated it's rendered width/height before we compute it
	C_Timer.After(0, ResizeDraggableToText)
end

---Pins the text to the same edge the frame is anchored by, so a longer string runs away from
---that edge instead of spreading either side of the frame's centre. Without this the text sits
---wherever the frame's last measured size put it, which lags a tick behind the string.
local function AnchorText()
	local point = draggable:GetPoint(1) or "CENTER"

	text:ClearAllPoints()
	text:SetPoint(point, draggable, point, 0, 0)
end

local function FpsColour(fps)
	if not db.Colors.Enabled then
		return db.Colors.Default
	end

	if fps <= db.Fps.Thresholds.Low then
		return db.Colors.Bad
	elseif fps <= db.Fps.Thresholds.Medium then
		return db.Colors.Ok
	end

	return db.Colors.Good
end

local function LatencyColour(fps)
	if not db.Colors.Enabled then
		return db.Colors.Default
	end

	if fps <= db.Latency.Thresholds.Low then
		return db.Colors.Good
	elseif fps <= db.Latency.Thresholds.Medium then
		return db.Colors.Ok
	end

	return db.Colors.Bad
end

local function DurabilityColour(durability)
	if not db.Colors.Enabled then
		return db.Colors.Default
	end

	if durability <= db.Durability.Thresholds.Low then
		return db.Colors.Bad
	elseif durability <= db.Durability.Thresholds.Medium then
		return db.Colors.Ok
	end

	return db.Colors.Good
end

local function RgbNumber(r, g, b, value)
	return string.format("|cFF%02x%02x%02x%d|r", r, g, b, value)
end

local function UpdateFont()
	text:SetFont(db.Font.File, db.Font.Size, db.Font.Flags)

	-- The string is unchanged but its measured size is not, so let the next UpdateText through
	-- to re-measure the draggable.
	lastMessage = nil
end

local function UpdateText()
	local parts = {}

	if db.Fps.Enabled then
		local fps = GetFramerate()
		local colour = FpsColour(fps)
		local coloured = RgbNumber(colour.R, colour.G, colour.B, math.floor(fps))
		local part = UpdatePlaceholders(db.Fps.Format, coloured)
		parts[#parts + 1] = part
	end

	if db.Latency.Enabled then
		local _, _, _, worldLatency = GetNetStats()
		local colour = LatencyColour(worldLatency)
		local coloured = RgbNumber(colour.R, colour.G, colour.B, math.floor(worldLatency))
		local part = UpdatePlaceholders(db.Latency.Format, coloured)
		parts[#parts + 1] = part
	end

	if db.Durability.Enabled then
		local durability = GetPlayerDurabilityPercent()

		if durability then
			local colour = DurabilityColour(durability)
			local coloured = RgbNumber(colour.R, colour.G, colour.B, math.floor(durability * 100))

			local part = UpdatePlaceholders(db.Durability.Format, coloured)
			parts[#parts + 1] = part
		end
	end

	local message = table.concat(parts, " ")

	-- SetText re-lays out the fontstring and the resize below measures it, so an unchanged
	-- string has nothing left to do. UpdateFont clears this when the metrics move.
	if message == lastMessage then
		return
	end

	lastMessage = message
	text:SetText(message)

	QueueResizeDraggable()
end

local function OnTick()
	UpdateText()
end

local function StartTicker()
	if ticker then
		return
	end

	ticker = C_Timer.NewTicker(db.UpdateInterval, OnTick)
end

local function HideOverlays()
	for _, overlay in ipairs(overlays) do
		overlay:ClearAllPoints()
		overlay:Hide()
	end
end

local function ReleaseMenu()
	if tooltip then
		libQTip:Release(tooltip)
		tooltip = nil
	end
end

---@param index number
---@return table
local function GetOverlay(index)
	local overlay = overlays[index]

	if overlay then
		return overlay
	end

	overlay = CreateFrame("Button", addonName .. "MenuRow" .. index, UIParent, "SecureActionButtonTemplate")
	-- A client that ignores useOnKeyDown fires on whichever press ActionButtonUseKeyDown names.
	overlay:RegisterForClicks("LeftButtonDown", "LeftButtonUp")
	overlay:SetAttribute("type", "click")
	-- Mouse clicks must fire on release even when ActionButtonUseKeyDown is set.
	overlay:SetAttribute("useOnKeyDown", false)
	overlay:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
	overlay:SetScript("PostClick", function(_, _, down)
		-- Releasing on the press would hide the button before the release it acts on.
		if not down then
			ReleaseMenu()
		end
	end)
	overlays[index] = overlay

	return overlay
end

---@param names string[]
---@return table?
local function FindMicroButton(names)
	local disabled

	for _, name in ipairs(names) do
		local button = _G[name]

		-- The client hides a button it has no use for, like talents before level 10.
		-- IsVisible would drop every row when a bar addon hides the micro menu.
		if button and button:IsShown() then
			if button:IsEnabled() then
				return button
			end

			disabled = disabled or button
		end
	end

	return disabled
end

local function ShowMicroMenu()
	if InCombatLockdown() then
		return
	end

	ReleaseMenu()

	tooltip = libQTip:Acquire("MiniMeterTooltip", 2, "LEFT", "LEFT")
	tooltip:Clear()
	-- A secure button can only be hidden out of combat, and the menu is only ever released then.
	tooltip.OnRelease = HideOverlays

	local rows = {}

	for _, item in ipairs(menuItems) do
		local button = FindMicroButton(item.Buttons)

		if button and (not item.Requires or _G[item.Requires]) then
			local y = tooltip:AddLine()

			if item.Icon then
				tooltip:SetCell(y, 1, item.Icon, cellProvider)
			else
				tooltip:SetCell(y, 1, "", cellProvider, { 0.2, 0.8, 0.2, 0.8 }, "player")
			end

			tooltip:SetCell(y, 2, item.Label)

			-- A level-gated button is disabled, so its row is greyed out with nothing to click.
			if button:IsEnabled() then
				rows[#rows + 1] = { Line = y, Button = button }
			else
				tooltip:SetCellTextColor(y, 2, GRAY_FONT_COLOR.r, GRAY_FONT_COLOR.g, GRAY_FONT_COLOR.b)
			end
		end
	end

	tooltip:SetAutoHideDelay(0.1, draggable)
	tooltip:SmartAnchorTo(draggable)
	tooltip:Show()

	for index, row in ipairs(rows) do
		local line = tooltip.lines[row.Line]
		local overlay = GetOverlay(index)

		overlay:SetAttribute("clickbutton", row.Button)
		overlay:SetFrameStrata(tooltip:GetFrameStrata())
		overlay:SetFrameLevel(line:GetFrameLevel() + 10)
		overlay:SetAllPoints(line)
		overlay:Show()
	end
end

local function OnEvent(_, event)
	-- The last moment the menu's secure buttons can still be hidden.
	if event == "PLAYER_REGEN_DISABLED" then
		ReleaseMenu()
		return
	end

	-- Equipping a fresh item moves the total without any item's durability changing, so both
	-- events matter. They arrive in bursts, and the ticker is soon enough for a durability
	-- readout, so this only marks the value stale.
	if event == "UPDATE_INVENTORY_DURABILITY" or event == "PLAYER_EQUIPMENT_CHANGED" then
		durabilityStale = true
		return
	end

	mini:ApplyPosition(draggable, db, config.DbDefaults)
	AnchorText()
	UpdateText()
end

local function ApplyLockState()
	draggable:SetMovable(not db.Locked)

	-- Only movability is locked, never mouse input - the micro menu is a hover handler on the
	-- same frame and has to keep working while the bar is locked in place.
	draggable:EnableMouse(true)
end

local function IsLocked()
	return db.Locked and true or false
end

---The saved anchor point with its horizontal half replaced by the one the grow direction wants.
local function GrowPoint(point)
	local vertical = point:match("^TOP") or point:match("^BOTTOM") or ""
	local wanted = vertical .. (growEdges[db.Grow] or "")

	return wanted ~= "" and wanted or "CENTER"
end

---Distance from the frame's left edge to the given anchor point.
local function PointOffset(point, width)
	if point:find("LEFT") then
		return 0
	end

	if point:find("RIGHT") then
		return width
	end

	return width / 2
end

---Re-anchors the frame to the edge the grow direction keeps still, leaving it exactly where it
---sits on screen. Only runs when the user drags or picks a direction: the new offset is worked
---out from the width at that moment, so doing it on every update would drift the frame rather
---than hold it.
local function ApplyGrowAnchor()
	local point, relativeTo, relativePoint, x, y = draggable:GetPoint(1)

	if not point then
		return
	end

	local wanted = GrowPoint(point)

	if wanted == point then
		return
	end

	local width = draggable:GetWidth() or 0
	local shift = PointOffset(wanted, width) - PointOffset(point, width)

	draggable:ClearAllPoints()
	draggable:SetPoint(wanted, relativeTo or UIParent, relativePoint or point, x + shift, y)
	mini:SavePosition(draggable, db)
	AnchorText()
end

local function Init()
	config:Init()

	db = mini:GetSavedVars()

	-- might need to wait a bit later for frames to be created before applying our position
	eventsFrame = CreateFrame("Frame")
	eventsFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
	eventsFrame:RegisterEvent("UPDATE_INVENTORY_DURABILITY")
	eventsFrame:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
	eventsFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
	eventsFrame:SetScript("OnEvent", OnEvent)

	draggable = CreateFrame("Frame", addonName .. "Frame", UIParent)
	draggable:Show()

	mini:MakeMovable(draggable, db, { IsLocked = IsLocked, OnMoved = ApplyGrowAnchor })

	-- Add hover scripts for micro menu (using LibQTip)
	-- LibQTip handles auto-hide, so don't need OnLeave
	draggable:SetScript("OnEnter", function()
		if db.MicroMenuEnabled then
			ShowMicroMenu()
		end
	end)

	text = UIParent:CreateFontString(nil, "ARTWORK", "GameFontWhiteLarge")
	text:SetWordWrap(false)
	text:SetNonSpaceWrap(false)

	AnchorText()

	UpdateFont()
	UpdateText()
	QueueResizeDraggable()
	StartTicker()
	ApplyLockState()
end

local function OnAddonLoaded()
	Init()
end

function addon:Refresh()
	-- The reset restores the default anchor, and nothing else re-applies it until the next event.
	mini:ApplyPosition(draggable, db, config.DbDefaults)
	AnchorText()
	UpdateFont()
	UpdateText()
	ApplyLockState()
end

---Called when the grow direction changes, to move the anchor onto the new edge.
function addon:ApplyGrow()
	ApplyGrowAnchor()
end

mini:WaitForAddonLoad(OnAddonLoaded)
