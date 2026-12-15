-- SpellReplay (MoP Classic / TBC Anniversary / Classic Era compatibility)

local unpack = _G.unpack or table.unpack
local abs = _G.abs or math.abs
local strfind = _G.strfind or string.find
local select = select
local type = type
local GetTime = GetTime
local UnitGUID = UnitGUID
local UnitCastingInfo = UnitCastingInfo
local UnitChannelInfo = UnitChannelInfo
local CombatLogGetCurrentEventInfo = _G.CombatLogGetCurrentEventInfo

-- Classic Era / early TBC compat: GetNumGroupMembers does not exist on 1.x/2.x clients.
-- Fall back to the old GetNumPartyMembers + GetNumRaidMembers pair.
if not _G.GetNumGroupMembers then
	_G.GetNumGroupMembers = function()
		local raid = (_G.GetNumRaidMembers and _G.GetNumRaidMembers()) or 0
		if raid > 0 then return raid end
		return (_G.GetNumPartyMembers and _G.GetNumPartyMembers()) or 0
	end
end

local LibSharedMedia
do
	local libStub = _G.LibStub
	if type(libStub) == "table" and type(libStub.GetLibrary) == "function" then
		LibSharedMedia = libStub:GetLibrary("LibSharedMedia-3.0", true)
	elseif type(libStub) == "function" then
		local ok, lib = pcall(libStub, "LibSharedMedia-3.0")
		if ok then
			LibSharedMedia = lib
		end
	end
end

if not LibSharedMedia then
	if _G.DEFAULT_CHAT_FRAME and _G.DEFAULT_CHAT_FRAME.AddMessage then
		_G.DEFAULT_CHAT_FRAME:AddMessage("|cffff0000SpellReplay: missing LibSharedMedia-3.0.|r")
	end
	return
end

local ReplayFrame = CreateFrame("Frame", "ReplayFrame", UIParent)
ReplayFrame:SetPoint("CENTER")
ReplayFrame:SetWidth(40)
ReplayFrame:SetHeight(40)
ReplayFrame:SetClampedToScreen(true)
ReplayFrame:SetMovable(true)

local ReplayBackground = ReplayFrame:CreateTexture(nil, "BACKGROUND")
ReplayBackground:SetAllPoints()
ReplayBackground:SetColorTexture(0, 0, 0, 0.15)
ReplayFrame.ReplayBackground = ReplayBackground

-- spellTable[i + 1] and timestampTable[i + 1] are the spell and time shown by replayTexture[i] and its labels.
-- spellTableMax counts the entries: a spell name can be nil, and table.maxn walks every key on each call.
local replayTexture = {}
local replayRank = {}
local replayDamage = {}
local replayFont = {}
local replayFailTexture = {}
local replayUpperTexture = {}
local replayUpperFailTexture = {}
local spellTable = {}
local timestampTable = {}
local spellTableMax = 0
-- No icon is live below this index, so a search for an icon stops here instead of walking the whole history.
local oldestIcon = 0

-- Scrolls the icons. It is hidden while no icon is live, which stops its OnUpdate.
local ReplayUpdateFrame = CreateFrame("Frame")

-- The client never frees a texture or font string, so a new one per cast would pile up on ReplayFrame for
-- the whole session. Released ones are reset to the state Create* returns them in and reused.
local artworkTextures, overlayTextures, labelFontStrings = {}, {}, {}

local function AcquireTexture(pool, layer)
	local n = #pool
	if n == 0 then
		return ReplayFrame:CreateTexture(nil, layer)
	end
	local texture = pool[n]
	pool[n] = nil
	texture:Show()
	return texture
end

local function ReleaseTexture(pool, texture)
	texture:Hide()
	texture:ClearAllPoints()
	texture:SetTexture(nil)
	texture:SetTexCoord(0, 1, 0, 1)
	texture:SetAlpha(1)
	pool[#pool + 1] = texture
end

local function AcquireFontString()
	local n = #labelFontStrings
	if n == 0 then
		return ReplayFrame:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	end
	local fontString = labelFontStrings[n]
	labelFontStrings[n] = nil
	fontString:Show()
	return fontString
end

local function ReleaseFontString(fontString)
	fontString:Hide()
	fontString:ClearAllPoints()
	fontString:SetText("")
	fontString:SetFontObject(GameFontNormal)
	fontString:SetAlpha(1)
	labelFontStrings[#labelFontStrings + 1] = fontString
end

-- i is the replayTexture index the result is stored at; oldestIcon must not lie above a live icon.
local function NewIconTexture(i)
	if i < oldestIcon then
		oldestIcon = i
	end
	ReplayUpdateFrame:Show()
	return AcquireTexture(artworkTextures, "ARTWORK")
end

local function NewArtworkTexture()
	return AcquireTexture(artworkTextures, "ARTWORK")
end

local function NewOverlayTexture()
	return AcquireTexture(overlayTextures, "OVERLAY")
end

local function NewLabel()
	return AcquireFontString()
end

local function ClearIconSlot(i)
	if replayRank[i] ~= nil then
		ReleaseFontString(replayRank[i])
		replayRank[i] = nil
	end
	if replayDamage[i] ~= nil then
		ReleaseFontString(replayDamage[i])
		replayDamage[i] = nil
	end
	if replayFont[i] ~= nil then
		ReleaseFontString(replayFont[i])
		replayFont[i] = nil
	end
	if replayFailTexture[i] ~= nil then
		ReleaseTexture(overlayTextures, replayFailTexture[i])
		replayFailTexture[i] = nil
	end
	if replayUpperFailTexture[i] ~= nil then
		ReleaseTexture(overlayTextures, replayUpperFailTexture[i])
		replayUpperFailTexture[i] = nil
	end
	if replayUpperTexture[i] ~= nil then
		ReleaseTexture(artworkTextures, replayUpperTexture[i])
		replayUpperTexture[i] = nil
	end
	if replayTexture[i] ~= nil then
		ReleaseTexture(artworkTextures, replayTexture[i])
		replayTexture[i] = nil
	end
end

local function ResetSpellHistory()
	spellTableMax = 0
	oldestIcon = 0
	for k in pairs(spellTable) do spellTable[k] = nil end
	for k in pairs(timestampTable) do timestampTable[k] = nil end
end

-- Once the last icon has scrolled out, nothing reads the history again: a new cast is placed exactly as it
-- would be after the old entries, and scrolling out takes over 0.5 s even at the fastest speed settings, so
-- the newest entry is too old for the 0.5 s repeat check.
local function ReleaseIcon(i)
	ClearIconSlot(i)
	if i == oldestIcon then
		local k = i + 1
		while k < spellTableMax and replayTexture[k] == nil do
			k = k + 1
		end
		oldestIcon = k
		if k >= spellTableMax then
			ResetSpellHistory()
		end
	end
end

local spellReplaySettingsCategory

local function SpellReplay_GetLibrary(name)
	local libStub = _G.LibStub
	if type(libStub) == "table" and type(libStub.GetLibrary) == "function" then
		return libStub:GetLibrary(name, true)
	end
	if type(libStub) == "function" then
		local ok, lib = pcall(libStub, name, true)
		if ok then
			return lib
		end
	end
	return nil
end

local AceConfig = SpellReplay_GetLibrary("AceConfig-3.0")
local AceConfigDialog = SpellReplay_GetLibrary("AceConfigDialog-3.0")

local spellReplayUseAceConfig = (AceConfig ~= nil and AceConfigDialog ~= nil)
local spellReplayAcePanel

local function SpellReplay_OpenOptions()
	if spellReplayUseAceConfig and spellReplayAcePanel then
		if type(_G.InterfaceOptionsFrame_OpenToCategory) == "function" then
			pcall(_G.InterfaceOptionsFrame_OpenToCategory, spellReplayAcePanel)
			pcall(_G.InterfaceOptionsFrame_OpenToCategory, spellReplayAcePanel)
			return
		end
		if AceConfigDialog and type(AceConfigDialog.Open) == "function" then
			pcall(AceConfigDialog.Open, AceConfigDialog, "SpellReplay")
			return
		end
	end

	if _G.Settings and type(_G.Settings.OpenToCategory) == "function" and spellReplaySettingsCategory then
		local id = (spellReplaySettingsCategory.GetID and spellReplaySettingsCategory:GetID())
			or spellReplaySettingsCategory.ID
			or "SpellReplay"
		pcall(_G.Settings.OpenToCategory, id)
		return
	end

	if type(_G.InterfaceOptionsFrame_OpenToCategory) == "function" then
		pcall(_G.InterfaceOptionsFrame_OpenToCategory, _G.ReplaySettingsGeneralPanel or _G.ReplaySettingsPanel)
		pcall(_G.InterfaceOptionsFrame_OpenToCategory, _G.ReplaySettingsGeneralPanel or _G.ReplaySettingsPanel)
		return
	end

	if type(_G.InterfaceOptionsFrame_OpenToFrame) == "function" then
		pcall(_G.InterfaceOptionsFrame_OpenToFrame, _G.ReplaySettingsGeneralPanel or _G.ReplaySettingsPanel)
	end
end

local function SpellReplay_EnsureDefaults()
	if replaySavedSettings == nil or replaySavedSettings[1] ~= nil then
		replaySavedSettings = {}
	end
	local s = replaySavedSettings
	s[25] = s[25] or "Arial Narrow"
	s[11] = s[11] or 1
	s[12] = s[12] or 0
	s[13] = s[13] or 1
	s[14] = s[14] or 1
	s[15] = s[15] or 1
	s[16] = s[16] or 1
	s[17] = s[17] or 100
	s[18] = s[18] or 30
	s[19] = s[19] or 30
	s[20] = s[20] or 4
	s[21] = s[21] or 1
	s[22] = s[22] or 1
	s[23] = s[23] or 1
	s[24] = s[24] or 1
	s[31] = s[31] or 2
	s[32] = s[32] or 2
	s[33] = s[33] or 1
	s[34] = s[34] or 1
	s[35] = s[35] or 1
	s[36] = s[36] or 1
	if displayToPartyTable == nil then
		displayToPartyTable = {}
	end
	return s
end

local function SpellReplay_ApplyCoreSettings()
	local s = SpellReplay_EnsureDefaults()
	systemFont = s[25]
	ReplayFrame:SetScale(s[14])
	if s[11] == 1 then
		ReplayFrame:Show()
	else
		ReplayFrame:Hide()
	end
	if ReplayFrame.ReplayBackground then
		if s[13] == 1 then
			ReplayFrame.ReplayBackground:Show()
		else
			ReplayFrame.ReplayBackground:Hide()
		end
	end
end

local function SpellReplay_ClearActiveIcons()
	for i=spellTableMax-1,oldestIcon,-1 do
		ClearIconSlot(i)
	end
	ResetSpellHistory()
end

local ReplayButton = CreateFrame("Button", "ReplayButton", ReplayFrame)
ReplayButton:SetAllPoints()
ReplayButton:SetScript("OnMouseDown", function(self, button)
	if replaySavedSettings[12] == 0 then
		if button == "RightButton" and (not _G.GameMenuFrame or not _G.GameMenuFrame:IsShown()) then
			if _G.InterfaceOptionsFrame and _G.InterfaceOptionsFrame:IsShown() then
				_G.InterfaceOptionsFrame:Hide()
			else
				SpellReplay_OpenOptions()
			end
		else
			ReplayFrame:StartMoving()
		end
	end
end)
ReplayButton:SetScript("OnMouseUp", function(self, button) if replaySavedSettings[12] == 0 then ReplayFrame:StopMovingOrSizing() end end)
ReplayButton:SetScript("OnEnter", function() if replaySavedSettings[13] == 0 then ReplayBackground:Show() end end)
ReplayButton:SetScript("OnLeave", function() if replaySavedSettings[13] == 0 then ReplayBackground:Hide() end end)

-- Caches GetSpellInfo() results. Unknown spells are not cached, since their data may load later, and share
-- one empty result instead of a new table per lookup.
local noSpellInfo = {}
local spellcache = setmetatable({}, {__index=function(t, v)
	if GetSpellInfo(v) == nil then
		return noSpellInfo
	end
	local info = {GetSpellInfo(v)}
	t[v] = info
	return info
end})
local function GetSpellInfo(a)
		return unpack(spellcache[a])
end

local function SpellReplay_GetSpellSubtext(spellID)
	if type(_G.GetSpellSubtext) == "function" then
		return _G.GetSpellSubtext(spellID)
	end
	if type(_G.GetSpellInfo) == "function" then
		local _, subtext = _G.GetSpellInfo(spellID)
		return subtext
	end
	return nil
end

local function SpellReplay_TooltipHide()
	if _G.GameTooltip_Hide then
		_G.GameTooltip_Hide()
	elseif _G.GameTooltip and _G.GameTooltip.Hide then
		_G.GameTooltip:Hide()
	end
end

if spellReplayUseAceConfig then
	local function getFontValues()
		local values = {}
		local fonts = LibSharedMedia and LibSharedMedia.List and LibSharedMedia:List("font")
		if fonts then
			for _, fontName in ipairs(fonts) do
				values[fontName] = fontName
			end
		end
		if next(values) == nil then
			values["Arial Narrow"] = "Arial Narrow"
		end
		return values
	end

	local function getOption(info)
		local s = SpellReplay_EnsureDefaults()
		local key = info[#info]
		if key == "enabled" then return s[11] == 1 end
		if key == "lock" then return s[12] == 1 end
		if key == "background" then return s[13] == 1 end
		if key == "scale" then return s[14] end
		if key == "direction" then return (s[15] == 2) and "left" or "right" end
		if key == "crop" then return s[16] == 1 end
		if key == "push" then return s[17] end
		if key == "base" then return s[18] end
		if key == "cast" then return s[19] end
		if key == "num" then return s[20] end
		if key == "resists" then return s[21] == 1 end
		if key == "resistsFrame" then return s[22] == 1 end
		if key == "resistsChat" then return s[23] == 1 end
		if key == "resistsParty" then return s[24] == 1 end
		if key == "pet" then return s[36] == 1 end
		if key == "font" then return s[25] end
		return nil
	end

	local function setOption(info, value)
		local s = SpellReplay_EnsureDefaults()
		local key = info[#info]
		if key == "enabled" then s[11] = value and 1 or 0; SpellReplay_ApplyCoreSettings(); return end
		if key == "lock" then s[12] = value and 1 or 0; return end
		if key == "background" then s[13] = value and 1 or 0; SpellReplay_ApplyCoreSettings(); return end
		if key == "scale" then s[14] = value; SpellReplay_ApplyCoreSettings(); return end
		if key == "direction" then
			s[15] = (value == "left") and 2 or 1
			SpellReplay_ClearActiveIcons()
			return
		end
		if key == "crop" then s[16] = value and 1 or 0; return end
		if key == "push" then s[17] = value; return end
		if key == "base" then s[18] = value; return end
		if key == "cast" then s[19] = value; return end
		if key == "num" then s[20] = value; return end
		if key == "resists" then s[21] = value and 1 or 0; return end
		if key == "resistsFrame" then s[22] = value and 1 or 0; return end
		if key == "resistsChat" then s[23] = value and 1 or 0; return end
		if key == "resistsParty" then s[24] = value and 1 or 0; return end
		if key == "pet" then s[36] = value and 1 or 0; return end
		if key == "font" then s[25] = value; SpellReplay_ApplyCoreSettings(); return end
	end

	local options = {
		type = "group",
		name = "SpellReplay",
		get = getOption,
		set = setOption,
		args = {
			general = {
				type = "group",
				name = "General",
				order = 1,
				args = {
					enabled = { type = "toggle", name = "Enable", order = 1 },
					lock = { type = "toggle", name = "Lock position", order = 2 },
					background = { type = "toggle", name = "Show background", order = 3 },
					scale = { type = "range", name = "Frame scaling", order = 4, min = 0.8, max = 1.5, step = 0.05, bigStep = 0.05 },
					direction = { type = "select", name = "Scrolling direction", order = 5, values = { right = "Right", left = "Left" } },
					crop = { type = "toggle", name = "Crop spell borders", order = 6 },
					font = { type = "select", name = "Font", order = 7, values = getFontValues },
				},
			},
			speed = {
				type = "group",
				name = "Speed",
				order = 2,
				args = {
					push = { type = "range", name = "Push speed", order = 1, min = 30, max = 150, step = 5, bigStep = 5 },
					base = { type = "range", name = "Base speed", order = 2, min = 0, max = 100, step = 5, bigStep = 5 },
					cast = { type = "range", name = "Casting speed", order = 3, min = 0, max = 100, step = 5, bigStep = 5 },
					num = { type = "range", name = "Displayed spells", order = 4, min = 2, max = 6, step = 1, bigStep = 1 },
				},
			},
			optional = {
				type = "group",
				name = "Optional",
				order = 3,
				args = {
					pet = { type = "toggle", name = "Display pet spells", order = 1 },
					resists = { type = "toggle", name = "Display resists", order = 2 },
					resistsFrame = { type = "toggle", name = "Resists on frame", order = 3, disabled = function() return replaySavedSettings == nil or replaySavedSettings[21] ~= 1 end },
					resistsChat = { type = "toggle", name = "Resists in chat", order = 4, disabled = function() return replaySavedSettings == nil or replaySavedSettings[21] ~= 1 end },
					resistsParty = { type = "toggle", name = "Resists in party", order = 5, disabled = function() return replaySavedSettings == nil or replaySavedSettings[21] ~= 1 end },
				},
			},
		},
	}

	AceConfig:RegisterOptionsTable("SpellReplay", options)
	spellReplayAcePanel = AceConfigDialog:AddToBlizOptions("SpellReplay", "SpellReplay")
	AceConfigDialog:AddToBlizOptions("SpellReplay", "General", "SpellReplay", "general")
	AceConfigDialog:AddToBlizOptions("SpellReplay", "Speed", "SpellReplay", "speed")
	AceConfigDialog:AddToBlizOptions("SpellReplay", "Optional", "SpellReplay", "optional")

	SLASH_SPELLREPLAY1 = "/spellreplay"
	SLASH_SPELLREPLAY2 = "/sr"
	SlashCmdList["SPELLREPLAY"] = function()
		SpellReplay_OpenOptions()
	end
end

local function SpellReplay_AddOptionsCategory(panel, parentCategory)
	if _G.Settings and type(_G.Settings.RegisterCanvasLayoutCategory) == "function" and type(_G.Settings.RegisterAddOnCategory) == "function" then
		if parentCategory then
			if type(_G.Settings.RegisterCanvasLayoutSubcategory) == "function" then
				return _G.Settings.RegisterCanvasLayoutSubcategory(parentCategory, panel, panel.name or "")
			end
			return nil
		end
		local category = _G.Settings.RegisterCanvasLayoutCategory(panel, panel.name or "SpellReplay")
		_G.Settings.RegisterAddOnCategory(category)
		spellReplaySettingsCategory = category
		return category
	end

	if type(_G.InterfaceOptions_AddCategory) == "function" then
		_G.InterfaceOptions_AddCategory(panel)
	end
	return nil
end

local movSpeed = 0
local endPos = 0

if not spellReplayUseAceConfig then
local replaySettings = {}
replaySettings.panel = CreateFrame("Frame", "ReplaySettingsPanel", UIParent)
replaySettings.panel.name = "SpellReplay"
local spellReplayMainCategory = SpellReplay_AddOptionsCategory(replaySettings.panel)
replaySettings.childpanel = CreateFrame( "Frame", "ReplaySettingsGeneralPanel", replaySettings.panel)
replaySettings.childpanel.name = "General settings"
replaySettings.childpanel.parent = replaySettings.panel.name
SpellReplay_AddOptionsCategory(replaySettings.childpanel, spellReplayMainCategory)
replaySettings.childpanel = CreateFrame( "Frame", "ReplaySettingsResistsPanel", replaySettings.panel)
replaySettings.childpanel.name = "Resists settings"
replaySettings.childpanel.parent = replaySettings.panel.name
SpellReplay_AddOptionsCategory(replaySettings.childpanel, spellReplayMainCategory)
replaySettings.childpanel = CreateFrame( "Frame", "ReplaySettingsOptionalPanel", replaySettings.panel)
replaySettings.childpanel.name = "Optional settings"
replaySettings.childpanel.parent = replaySettings.panel.name
SpellReplay_AddOptionsCategory(replaySettings.childpanel, spellReplayMainCategory)
replaySettings = nil

ReplaySettingsPanel:SetScript("OnShow", function() -- fixing ugly panel/childpanels behaviour
	for i=1,50 do
		local button = _G["InterfaceOptionsFrameAddOnsButton"..i]
		if not button or type(button.GetText) ~= "function" then
			break
		end
		if button:GetText() == "SpellReplay" then
			local nextButton = _G["InterfaceOptionsFrameAddOnsButton"..(i+1)]
			if nextButton and type(nextButton.GetText) == "function" and nextButton:GetText() == "General settings" then
				if ReplaySettingsPanel:IsShown() and type(nextButton.Click) == "function" then
					nextButton:Click()
				end
			else
				local toggle = _G["InterfaceOptionsFrameAddOnsButton"..i.."Toggle"]
				if toggle and type(toggle.Click) == "function" then
					toggle:Click()
				end
				if nextButton and type(nextButton.Click) == "function" then
					nextButton:Click()
				end
			end
			break
		end
	end
	if ReplayResetButton and type(ReplayResetButton.Show) == "function" then
		ReplayResetButton:Show()
	end
end)
ReplaySettingsPanel:SetScript("OnHide", function()
	if _G.InterfaceOptionsFrame and _G.InterfaceOptionsFrame:IsShown() then
		ReplaySettingsPanel:Hide()
	end
	if ReplayResetButton and type(ReplayResetButton.Hide) == "function" then
		ReplayResetButton:Hide()
	end
end)
ReplaySettingsGeneralPanel:SetScript("OnShow", function()
	for i=1,50 do
		local button = _G["InterfaceOptionsFrameAddOnsButton"..i]
		if not button or type(button.GetText) ~= "function" then
			break
		end
		if button:GetText() == "SpellReplay" then
			local nextButton = _G["InterfaceOptionsFrameAddOnsButton"..(i+1)]
			if nextButton and type(nextButton.GetText) == "function" and nextButton:GetText() == "General settings" and type(nextButton.IsShown) == "function" and nextButton:IsShown() and type(nextButton.Click) == "function" then
				nextButton:Click()
			else
				local toggle = _G["InterfaceOptionsFrameAddOnsButton"..i.."Toggle"]
				if toggle and type(toggle.Click) == "function" then
					toggle:Click()
				end
			end
			break
		end
	end
	if ReplayResetButton and type(ReplayResetButton.Show) == "function" then
		ReplayResetButton:Show()
	end
end)
ReplaySettingsGeneralPanel:SetScript("OnHide", function()
	if _G.InterfaceOptionsFrame and _G.InterfaceOptionsFrame:IsShown() then
		ReplaySettingsGeneralPanel:Hide()
	end
	if ReplayResetButton and type(ReplayResetButton.Hide) == "function" then
		ReplayResetButton:Hide()
	end
end)
ReplaySettingsResistsPanel:SetScript("OnShow", function() ReplayResetButton:Show() end)
ReplaySettingsResistsPanel:SetScript("OnHide", function() ReplayResetButton:Hide() end)
ReplaySettingsOptionalPanel:SetScript("OnShow", function() ReplayResetButton:Show() end)
ReplaySettingsOptionalPanel:SetScript("OnHide", function() ReplayResetButton:Hide() end)

--

local SettingsGeneralTitle = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal") -- General settings
SettingsGeneralTitle:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 15, -15)
SettingsGeneralTitle:SetFont("Fonts\\FRIZQT__.TTF", 17)
SettingsGeneralTitle:SetText("SpellReplay")

local SettingsGeneralSubtitle = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsGeneralSubtitle:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 15, -40)
SettingsGeneralSubtitle:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsGeneralSubtitle:SetTextColor(1, 1, 1)
SettingsGeneralSubtitle:SetText("General settings")

local SettingsEnableButton = CreateFrame("CheckButton", nil, ReplaySettingsGeneralPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsEnableButton:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 25, -60)
SettingsEnableButton:SetHitRectInsets(0, -45, 0, 0)
SettingsEnableButton:SetWidth(25)
SettingsEnableButton:SetHeight(25)
SettingsEnableButton:SetScript("OnClick", function()
	if SettingsEnableButton:GetChecked() then
		replaySavedSettings[11] = 1
		if not ReplayFrame:IsShown() then
			ReplayFrame:Show()
		end
	else
		replaySavedSettings[11] = 0
		if ReplayFrame:IsShown() then
			ReplayFrame:Hide()
		end
	end
end)

local SettingsEnableFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsEnableFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 50, -65)
SettingsEnableFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsEnableFont:SetTextColor(1, 1, 1)
SettingsEnableFont:SetText("Enable")

local SettingsLockButton = CreateFrame("CheckButton", nil, ReplaySettingsGeneralPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsLockButton:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 25, -90)
SettingsLockButton:SetHitRectInsets(0, -90, 0, 0)
SettingsLockButton:SetWidth(25)
SettingsLockButton:SetHeight(25)
SettingsLockButton:SetScript("OnClick", function()
	if SettingsLockButton:GetChecked() then
		replaySavedSettings[12] = 1
	else
		replaySavedSettings[12] = 0
	end
end)

local SettingsLockFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsLockFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 50, -95)
SettingsLockFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsLockFont:SetTextColor(1, 1, 1)
SettingsLockFont:SetText("Lock position")

local SettingsBackgroundButton = CreateFrame("CheckButton", "SettingsBackgroundButton", ReplaySettingsGeneralPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsBackgroundButton:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 25, -120)
SettingsBackgroundButton:SetHitRectInsets(0, -120, 0, 0)
SettingsBackgroundButton:SetWidth(25)
SettingsBackgroundButton:SetHeight(25)
SettingsBackgroundButton:SetScript("OnClick", function()
	if SettingsBackgroundButton:GetChecked() then
		replaySavedSettings[13] = 1
		ReplayBackground:Show()
	else
		replaySavedSettings[13] = 0
		ReplayBackground:Hide()
	end
end)

local SettingsBackgroundFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsBackgroundFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 50, -125)
SettingsBackgroundFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsBackgroundFont:SetTextColor(1, 1, 1)
SettingsBackgroundFont:SetText("Show background")

local SettingsScalingFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsScalingFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 230, -50)
SettingsScalingFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsScalingFont:SetText("Frame scaling")

local SettingsScalingSlider = CreateFrame("Slider", "SettingsScalingSlider", ReplaySettingsGeneralPanel, "OptionsSliderTemplate")
SettingsScalingSlider:ClearAllPoints()
SettingsScalingSlider:SetPoint("TOPLEFT", 200, -65)
SettingsScalingSlider:SetMinMaxValues(0, 7)
SettingsScalingSlider:SetWidth(150)
SettingsScalingSliderLow:SetText(" |cffffffff0.8")
SettingsScalingSliderHigh:SetText("|cffffffff1.5 ")
SettingsScalingSlider:SetValueStep(1)
SettingsScalingSlider:SetObeyStepOnDrag(true)
SettingsScalingSlider:SetHitRectInsets(0, 0, -5, -5)
SettingsScalingSlider:SetScript("OnMouseUp", function(self, button)
	if SettingsScalingSlider:GetValue() > 0 then
		replaySavedSettings[14] = 0.8 + SettingsScalingSlider:GetValue() / 10
	else
		replaySavedSettings[14] = 0.8
	end
	ReplayFrame:SetScale(replaySavedSettings[14])
end)
SettingsScalingSlider:SetScript("OnValueChanged", function()
	if SettingsScalingSlider:GetValue() > 0 then
		replaySavedSettings[14] = 0.8 + SettingsScalingSlider:GetValue() / 10
	else
		replaySavedSettings[14] = 0.8
	end
	ReplayFrame:SetScale(replaySavedSettings[14])
	GameTooltip:SetOwner(SettingsScalingSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Scaling: x"..replaySavedSettings[14])
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)
SettingsScalingSlider:SetScript("OnEnter", function()
	if SettingsScalingSlider:GetValue() > 0 then
		replaySavedSettings[14] = 0.8 + SettingsScalingSlider:GetValue() / 10
	else
		replaySavedSettings[14] = 0.8
	end
	ReplayFrame:SetScale(replaySavedSettings[14])
	GameTooltip:SetOwner(SettingsScalingSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Scaling: x"..replaySavedSettings[14])
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)

local SettingsDirectionFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsDirectionFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 200, -105)
SettingsDirectionFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsDirectionFont:SetText("Scrolling direction")

local SettingsDirectionMenu = CreateFrame("Button", "SettingsDirectionMenu", ReplaySettingsGeneralPanel, "UIDropDownMenuTemplate")
SettingsDirectionMenu:ClearAllPoints()
SettingsDirectionMenu:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 180, -120)
UIDropDownMenu_SetWidth(SettingsDirectionMenu, 140)
UIDropDownMenu_JustifyText(SettingsDirectionMenu, "CENTER")

--- Opts:
---     name (string): Name of the dropdown (lowercase)
---     parent (Frame): Parent frame of the dropdown.
---     items (Table): String table of the dropdown options.
---     defaultVal (String): String value for the dropdown to default to (empty otherwise).
---     changeFunc (Function): A custom function to be called, after selecting a dropdown option.
local function createDropdown(opts)
    local dropdown_name = '$parent_' .. opts['name'] .. '_dropdown'
    local menu_items = opts['items'] or {}
    local title_text = opts['title'] or ''
    local dropdown_width = 0
    local default_val = opts['defaultVal'] or ''
    local change_func = opts['changeFunc'] or function (dropdown_val) end

    local dropdown = CreateFrame("Frame", dropdown_name, opts['parent'], 'UIDropDownMenuTemplate')
    local dd_title = dropdown:CreateFontString(dropdown, 'OVERLAY', 'GameFontNormal')
    dd_title:SetPoint("TOPLEFT", 20, 10)

    for _, item in pairs(menu_items) do -- Sets the dropdown width to the largest item string width.
        dd_title:SetText(item)
        local text_width = dd_title:GetStringWidth() + 20
        if text_width > dropdown_width then
            dropdown_width = text_width
        end
    end

    UIDropDownMenu_SetWidth(dropdown, dropdown_width)
    UIDropDownMenu_SetText(dropdown, default_val)
    dd_title:SetText(title_text)

    UIDropDownMenu_Initialize(dropdown, function(self, level, _)
        local info = UIDropDownMenu_CreateInfo()
        for key, val in pairs(menu_items) do
            info.text = val;
            info.checked = false
            info.menuList= key
            info.hasArrow = false
            info.func = function(b)
                UIDropDownMenu_SetSelectedValue(dropdown, b.value, b.value)
                UIDropDownMenu_SetText(dropdown, b.value)
                b.checked = true
                change_func(dropdown, b.value)
            end
            UIDropDownMenu_AddButton(info)
        end
    end)

    return dropdown
end


local fonts, newFonts = LibSharedMedia:List("font"), {}
for k, v in pairs(fonts) do
	newFonts[v] = v
end

local directionInitMenu = {}
UIDropDownMenu_Initialize(SettingsDirectionMenu, function()
	directionInitMenu.checked = nil
	directionInitMenu.func = nil
	directionInitMenu.text = "Right"
	directionInitMenu.checked = function()
		if replaySavedSettings ~= nil and replaySavedSettings[15] == 1 then
			return true
		else
			return nil
		end
	end
	directionInitMenu.func = function()
		if replaySavedSettings ~= nil and replaySavedSettings[15] ~= 1 then
			replaySavedSettings[15] = 1
			UIDropDownMenu_SetText(SettingsDirectionMenu, "Right")
			SpellReplay_ClearActiveIcons()
		end
	end
	UIDropDownMenu_AddButton(directionInitMenu)
	directionInitMenu.text = "Left"
	directionInitMenu.checked = function()
		if replaySavedSettings ~= nil and replaySavedSettings[15] == 2 then
			return true
		else
			return nil
		end
	end
	directionInitMenu.func = function()
		if replaySavedSettings ~= nil and replaySavedSettings[15] ~= 2 then
			replaySavedSettings[15] = 2
			UIDropDownMenu_SetText(SettingsDirectionMenu, "Left")
			SpellReplay_ClearActiveIcons()
		end
	end
	UIDropDownMenu_AddButton(directionInitMenu)
end)

local SettingsCropTexButton = CreateFrame("CheckButton", "SettingsCropTexButton", ReplaySettingsGeneralPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsCropTexButton:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 25, -150)
SettingsCropTexButton:SetHitRectInsets(0, -120, 0, 0)
SettingsCropTexButton:SetWidth(25)
SettingsCropTexButton:SetHeight(25)
SettingsCropTexButton:SetScript("OnClick", function()
	if SettingsCropTexButton:GetChecked() then
		replaySavedSettings[16] = 1
		for i=spellTableMax-1,0,-1 do
			if replayTexture[i] ~= nil then
				replayTexture[i]:SetTexCoord(0.06, 0.94, 0.06, 0.94)
			else
				break
			end
		end
	else
		replaySavedSettings[16] = 0
		for i=spellTableMax-1,0,-1 do
			if replayTexture[i] ~= nil then
				replayTexture[i]:SetTexCoord(0, 1, 0, 1)
			else
				break
			end
		end
	end
end)

local SettingsCropTexFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsCropTexFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 50, -155)
SettingsCropTexFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsCropTexFont:SetTextColor(1, 1, 1)
SettingsCropTexFont:SetText("Crop spell borders")

local SettingsSpeedSubtitle = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsSpeedSubtitle:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 15, -210)
SettingsSpeedSubtitle:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsSpeedSubtitle:SetTextColor(1, 1, 1)
SettingsSpeedSubtitle:SetText("Scrolling speed settings")

local SettingsPushSpeedFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsPushSpeedFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 60, -235)
SettingsPushSpeedFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsPushSpeedFont:SetText("Push speed |cffffffff(i)")

local SettingsPushSpeedInfoFrame = CreateFrame("Frame", "SettingsPushSpeedInfoFrame", ReplaySettingsGeneralPanel)
SettingsPushSpeedInfoFrame:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 136, -235)
SettingsPushSpeedInfoFrame:SetWidth(15)
SettingsPushSpeedInfoFrame:SetHeight(15)
SettingsPushSpeedInfoFrame:EnableMouse(true)
SettingsPushSpeedInfoFrame:SetScript("OnEnter", function()
	GameTooltip:SetOwner(SettingsPushSpeedInfoFrame, "ANCHOR_RIGHT", 10, -10)
	GameTooltip:SetText("high amount of spells in quick succession")
	GameTooltip:Show()
end)
SettingsPushSpeedInfoFrame:SetScript("OnLeave", function()
	GameTooltip:Hide()
end)

local SettingsPushSpeedSlider = CreateFrame("Slider", "SettingsPushSpeedSlider", ReplaySettingsGeneralPanel, "OptionsSliderTemplate")
SettingsPushSpeedSlider:ClearAllPoints()
SettingsPushSpeedSlider:SetPoint("TOPLEFT", 20, -250)
SettingsPushSpeedSlider:SetMinMaxValues(0, 24)
SettingsPushSpeedSlider:SetWidth(150)
SettingsPushSpeedSliderLow:SetText(" |cffffffff30")
SettingsPushSpeedSliderHigh:SetText("|cffffffff150 ")
SettingsPushSpeedSlider:SetValueStep(1)
SettingsPushSpeedSlider:SetObeyStepOnDrag(true)
SettingsPushSpeedSlider:SetHitRectInsets(0, 0, -5, -5)
SettingsPushSpeedSlider:SetScript("OnMouseUp", function(self, button)
	replaySavedSettings[17] = 30 + SettingsPushSpeedSlider:GetValue() * 5
end)
SettingsPushSpeedSlider:SetScript("OnValueChanged", function()
	replaySavedSettings[17] = 30 + SettingsPushSpeedSlider:GetValue() * 5
	GameTooltip:SetOwner(SettingsPushSpeedSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Push speed: "..replaySavedSettings[17])
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)
SettingsPushSpeedSlider:SetScript("OnEnter", function()
	replaySavedSettings[17] = 30 + SettingsPushSpeedSlider:GetValue() * 5
	GameTooltip:SetOwner(SettingsPushSpeedSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Push speed: "..replaySavedSettings[17])
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)

local SettingsBaseSpeedFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsBaseSpeedFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 60, -285)
SettingsBaseSpeedFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsBaseSpeedFont:SetText("Base speed")

local SettingsBaseSpeedSlider = CreateFrame("Slider", "SettingsBaseSpeedSlider", ReplaySettingsGeneralPanel, "OptionsSliderTemplate")
SettingsBaseSpeedSlider:ClearAllPoints()
SettingsBaseSpeedSlider:SetPoint("TOPLEFT", 20, -300)
SettingsBaseSpeedSlider:SetMinMaxValues(0, 20)
SettingsBaseSpeedSlider:SetWidth(150)
SettingsBaseSpeedSliderLow:SetText("  |cffffffff0")
SettingsBaseSpeedSliderHigh:SetText("|cffffffff100 ")
SettingsBaseSpeedSlider:SetValueStep(1)
SettingsBaseSpeedSlider:SetObeyStepOnDrag(true)
SettingsBaseSpeedSlider:SetHitRectInsets(0, 0, -5, -5)
SettingsBaseSpeedSlider:SetScript("OnMouseUp", function(self, button)
	replaySavedSettings[18] = SettingsBaseSpeedSlider:GetValue() * 5
end)
SettingsBaseSpeedSlider:SetScript("OnValueChanged", function()
	replaySavedSettings[18] = SettingsBaseSpeedSlider:GetValue() * 5
	GameTooltip:SetOwner(SettingsBaseSpeedSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Base speed "..replaySavedSettings[18])
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)
SettingsBaseSpeedSlider:SetScript("OnEnter", function()
	replaySavedSettings[18] = SettingsBaseSpeedSlider:GetValue() * 5
	GameTooltip:SetOwner(SettingsBaseSpeedSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Base speed: "..replaySavedSettings[18])
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)

local SettingsCastingSpeedFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsCastingSpeedFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 51, -335)
SettingsCastingSpeedFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsCastingSpeedFont:SetText("Casting speed")

local SettingsCastingSpeedSlider = CreateFrame("Slider", "SettingsCastingSpeedSlider", ReplaySettingsGeneralPanel, "OptionsSliderTemplate")
SettingsCastingSpeedSlider:ClearAllPoints()
SettingsCastingSpeedSlider:SetPoint("TOPLEFT", 20, -350)
SettingsCastingSpeedSlider:SetMinMaxValues(0, 20)
SettingsCastingSpeedSlider:SetWidth(150)
SettingsCastingSpeedSliderLow:SetText("  |cffffffff0")
SettingsCastingSpeedSliderHigh:SetText("|cffffffff100 ")
SettingsCastingSpeedSlider:SetValueStep(1)
SettingsCastingSpeedSlider:SetObeyStepOnDrag(true)
SettingsCastingSpeedSlider:SetHitRectInsets(0, 0, -5, -5)
SettingsCastingSpeedSlider:SetScript("OnMouseUp", function(self, button)
	replaySavedSettings[19] = SettingsCastingSpeedSlider:GetValue() * 5
end)
SettingsCastingSpeedSlider:SetScript("OnValueChanged", function()
	replaySavedSettings[19] = SettingsCastingSpeedSlider:GetValue() * 5
	GameTooltip:SetOwner(SettingsCastingSpeedSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Casting speed: "..replaySavedSettings[19])
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)
SettingsCastingSpeedSlider:SetScript("OnEnter", function()
	replaySavedSettings[19] = SettingsCastingSpeedSlider:GetValue() * 5
	GameTooltip:SetOwner(SettingsCastingSpeedSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Casting speed: "..replaySavedSettings[19])
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)

local SettingsSpellNbFont = ReplaySettingsGeneralPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsSpellNbFont:SetPoint("TOPLEFT", ReplaySettingsGeneralPanel, 202, -165)
SettingsSpellNbFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsSpellNbFont:SetText("Nb. of spells to display")

local SettingsSpellNbSlider = CreateFrame("Slider", "SettingsSpellNbSlider", ReplaySettingsGeneralPanel, "OptionsSliderTemplate")
SettingsSpellNbSlider:ClearAllPoints()
SettingsSpellNbSlider:SetPoint("TOPLEFT", 200, -180)
SettingsSpellNbSlider:SetMinMaxValues(0, 4)
SettingsSpellNbSlider:SetWidth(150)
SettingsSpellNbSliderLow:SetText("  |cffffffff2")
SettingsSpellNbSliderHigh:SetText("|cffffffff6  ")
SettingsSpellNbSlider:SetValueStep(1)
SettingsSpellNbSlider:SetObeyStepOnDrag(true)
SettingsSpellNbSlider:SetHitRectInsets(0, 0, -5, -5)
SettingsSpellNbSlider:SetScript("OnMouseUp", function(self, button)
	replaySavedSettings[20] = SettingsSpellNbSlider:GetValue() + 2
end)
SettingsSpellNbSlider:SetScript("OnValueChanged", function()
	replaySavedSettings[20] = SettingsSpellNbSlider:GetValue() + 2
	GameTooltip:SetOwner(SettingsSpellNbSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Displayed: "..replaySavedSettings[20].." spells")
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)
SettingsSpellNbSlider:SetScript("OnEnter", function()
	replaySavedSettings[20] = SettingsSpellNbSlider:GetValue() + 2
	GameTooltip:SetOwner(SettingsSpellNbSlider, "ANCHOR_TOP", 120, 20)
	GameTooltip:SetText("Displayed: "..replaySavedSettings[20].." spells")
	GameTooltip:Show()
	SpellReplay_TooltipHide()
end)

--

local SettingsResistsTitle = ReplaySettingsResistsPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal") -- Resists settings
SettingsResistsTitle:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 15, -15)
SettingsResistsTitle:SetFont("Fonts\\FRIZQT__.TTF", 17)
SettingsResistsTitle:SetText("SpellReplay")

local SettingsResistsSubtitle = ReplaySettingsResistsPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsResistsSubtitle:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 15, -40)
SettingsResistsSubtitle:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsResistsSubtitle:SetTextColor(1, 1, 1)
SettingsResistsSubtitle:SetText("Resists settings")

local SettingsDisplayResistsButton = CreateFrame("CheckButton", nil, ReplaySettingsResistsPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsDisplayResistsButton:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 25, -60)
SettingsDisplayResistsButton:SetHitRectInsets(0, -100, 0, 0)
SettingsDisplayResistsButton:SetWidth(25)
SettingsDisplayResistsButton:SetHeight(25)
SettingsDisplayResistsButton:SetScript("OnClick", function()
	if SettingsDisplayResistsButton:GetChecked() then
		replaySavedSettings[21] = 1
		SettingsResistsOnFrameButton:Enable()
		SettingsResistsOnFrameFont:SetTextColor(1, 1, 1)
		SettingsResistsOnChatFrameButton:Enable()
		SettingsResistsOnChatFrameFont:SetTextColor(1, 1, 1)
		SettingsResistsOnPartyButton:Enable()
		SettingsResistsOnPartyFont:SetTextColor(1, 1, 1)
		if SettingsResistsOnPartyButton:GetChecked() then
			DisplayToPartyAddButton:Enable()
			DisplayToPartyDelButton:Enable()
			for i,value in pairs(displayToPartyTable) do
				if _G["SettingsListContentButton"..i] ~= nil then
					_G["SettingsListContentButton"..i]:Enable()
					_G["SettingsListContentFont"..i]:SetTextColor(1, 1, 1)
				end
			end
		end
	else
		replaySavedSettings[21] = 0
		SettingsResistsOnFrameButton:Disable()
		SettingsResistsOnFrameFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsResistsOnChatFrameButton:Disable()
		SettingsResistsOnChatFrameFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsResistsOnPartyButton:Disable()
		SettingsResistsOnPartyFont:SetTextColor(0.5, 0.5, 0.5)
		DisplayToPartyAddButton:Disable()
		DisplayToPartyDelButton:Disable()
		for i,value in pairs(displayToPartyTable) do
			if _G["SettingsListContentButton"..i] ~= nil then
				_G["SettingsListContentFont"..i]:SetTextColor(0.5, 0.5, 0.5)
				_G["SettingsListContentButton"..i]:Disable()
			end
		end
	end
end)

local SettingsDisplayResistsFont = ReplaySettingsResistsPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsDisplayResistsFont:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 50, -65)
SettingsDisplayResistsFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsDisplayResistsFont:SetTextColor(1, 1, 1)
SettingsDisplayResistsFont:SetText("Display resists")

local SettingsResistsOnFrameButton = CreateFrame("CheckButton", "SettingsResistsOnFrameButton", ReplaySettingsResistsPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsResistsOnFrameButton:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 40, -85)
SettingsResistsOnFrameButton:SetHitRectInsets(0, -80, 0, 0)
SettingsResistsOnFrameButton:SetWidth(25)
SettingsResistsOnFrameButton:SetHeight(25)
SettingsResistsOnFrameButton:SetScript("OnClick", function()
	if SettingsResistsOnFrameButton:GetChecked() then
		replaySavedSettings[22] = 1
	else
		replaySavedSettings[22] = 0
	end
end)

local SettingsResistsOnFrameFont = ReplaySettingsResistsPanel:CreateFontString("SettingsResistsOnFrameFont", "ARTWORK", "GameFontNormal")
SettingsResistsOnFrameFont:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 65, -90)
SettingsResistsOnFrameFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsResistsOnFrameFont:SetTextColor(1, 1, 1)
SettingsResistsOnFrameFont:SetText("On the frame")

local SettingsResistsOnChatFrameButton = CreateFrame("CheckButton", "SettingsResistsOnChatFrameButton", ReplaySettingsResistsPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsResistsOnChatFrameButton:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 40, -105)
SettingsResistsOnChatFrameButton:SetHitRectInsets(0, -105, 0, 0)
SettingsResistsOnChatFrameButton:SetWidth(25)
SettingsResistsOnChatFrameButton:SetHeight(25)
SettingsResistsOnChatFrameButton:SetScript("OnClick", function()
	if SettingsResistsOnChatFrameButton:GetChecked() then
		replaySavedSettings[23] = 1
	else
		replaySavedSettings[23] = 0
	end
end)

local SettingsResistsOnChatFrameFont = ReplaySettingsResistsPanel:CreateFontString("SettingsResistsOnChatFrameFont", "ARTWORK", "GameFontNormal")
SettingsResistsOnChatFrameFont:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 65, -110)
SettingsResistsOnChatFrameFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsResistsOnChatFrameFont:SetTextColor(1, 1, 1)
SettingsResistsOnChatFrameFont:SetText("On the chat")

local SettingsResistsOnPartyButton = CreateFrame("CheckButton", "SettingsResistsOnPartyButton", ReplaySettingsResistsPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsResistsOnPartyButton:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 40, -125)
SettingsResistsOnPartyButton:SetHitRectInsets(0, -130, 0, 0)
SettingsResistsOnPartyButton:SetWidth(25)
SettingsResistsOnPartyButton:SetHeight(25)
SettingsResistsOnPartyButton:SetScript("OnClick", function()
	if SettingsResistsOnPartyButton:GetChecked() then
		replaySavedSettings[24] = 1
		DisplayToPartyAddButton:Enable()
		DisplayToPartyDelButton:Enable()
		for i,value in pairs(displayToPartyTable) do
			if _G["SettingsListContentButton"..i] ~= nil then
				_G["SettingsListContentButton"..i]:Enable()
				_G["SettingsListContentFont"..i]:SetTextColor(1, 1, 1)
			end
		end
	else
		replaySavedSettings[24] = 0
		DisplayToPartyAddButton:Disable()
		DisplayToPartyDelButton:Disable()
		for i,value in pairs(displayToPartyTable) do
			if _G["SettingsListContentButton"..i] ~= nil then
				_G["SettingsListContentFont"..i]:SetTextColor(0.5, 0.5, 0.5)
				_G["SettingsListContentButton"..i]:Disable()
			end
		end
	end
end)

local SettingsResistsOnPartyFont = ReplaySettingsResistsPanel:CreateFontString("SettingsResistsOnPartyFont", "ARTWORK", "GameFontNormal")
SettingsResistsOnPartyFont:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 65, -130)
SettingsResistsOnPartyFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsResistsOnPartyFont:SetTextColor(1, 1, 1)
SettingsResistsOnPartyFont:SetText("On /party for the spells listed below:")

local SettingsListBorder = CreateFrame("Frame", "SettingsListBorder", ReplaySettingsResistsPanel)
SettingsListBorder:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 80, -150)
SettingsListBorder:SetWidth(160)
SettingsListBorder:SetHeight(150)


local SettingsListFrame = CreateFrame("Frame", nil, SettingsListBorder)
SettingsListFrame:SetPoint("CENTER")
SettingsListFrame:SetWidth(160)
SettingsListFrame:SetHeight(150)

local SettingsListTexture = SettingsListFrame:CreateTexture()
SettingsListTexture:SetWidth(156)
SettingsListTexture:SetHeight(146)
SettingsListTexture:SetPoint("CENTER")
SettingsListTexture:SetColorTexture(0, 0, 0, 0.5)

local SettingsListScrollFrame = CreateFrame("ScrollFrame", "SettingsListScrollFrame", SettingsListFrame)
SettingsListScrollFrame:SetPoint("TOPLEFT", 4, -5)
SettingsListScrollFrame:SetPoint("BOTTOMRIGHT", 4, 4)
SettingsListScrollFrame:SetWidth(160)
SettingsListScrollFrame:SetHeight(150)

local SettingsListScrollBar = CreateFrame("Slider", nil, SettingsListScrollFrame, "UIPanelScrollBarTemplate")
SettingsListScrollBar:SetPoint("TOPRIGHT", SettingsListFrame, "TOPRIGHT", -4, -20)
SettingsListScrollBar:SetPoint("BOTTOMRIGHT", SettingsListFrame, "BOTTOMRIGHT", -4, 19)
SettingsListScrollBar:SetMinMaxValues(0, 0)
SettingsListScrollBar:SetValueStep(20)
SettingsListScrollBar:SetObeyStepOnDrag(true)
SettingsListScrollBar.scrollStep = 1
SettingsListScrollBar:SetValue(0)
SettingsListScrollBar:SetWidth(16)
SettingsListScrollBar:SetScript("OnValueChanged", function(self, value)
	local scrollBarMin, scrollBarMax = SettingsListScrollBar:GetMinMaxValues()
	if SettingsListScrollBar:GetValue() == scrollBarMin then
		SettingsListScrollFrameScrollUpButton:Disable()
	elseif SettingsListScrollFrameScrollUpButton:IsEnabled() == 0 then
		SettingsListScrollFrameScrollUpButton:Enable()
	end
	if SettingsListScrollBar:GetValue() == scrollBarMax then
		SettingsListScrollFrameScrollDownButton:Disable()
	elseif SettingsListScrollFrameScrollDownButton:IsEnabled() == 0 then
		SettingsListScrollFrameScrollDownButton:Enable()
	end
	self:GetParent():SetVerticalScroll(value)
end)
SettingsListScrollFrameScrollUpButton:Disable()
SettingsListScrollFrameScrollUpButton:SetScript("OnClick", function()
	SettingsListScrollBar:SetValue(SettingsListScrollBar:GetValue() - 20)
end)
SettingsListScrollFrameScrollDownButton:Disable()
SettingsListScrollFrameScrollDownButton:SetScript("OnClick", function()
	SettingsListScrollBar:SetValue(SettingsListScrollBar:GetValue() + 20)
end)
SettingsListScrollFrame.SettingsListScrollBar = SettingsListScrollBar

local SettingsListScrollBarBackground = SettingsListScrollBar:CreateTexture(nil,"BACKGROUND")
SettingsListScrollBarBackground:SetAllPoints()
SettingsListScrollBarBackground:SetColorTexture(0,0,0,0.6)

local SettingsListContentFrame = CreateFrame("Frame", nil, SettingsListScrollFrame)
SettingsListContentFrame:SetWidth(160)
SettingsListContentFrame:SetHeight(150)

SettingsListScrollFrame.SettingsListContentFrame = SettingsListContentFrame
SettingsListScrollFrame:SetScrollChild(SettingsListContentFrame)

SettingsListScrollFrame:EnableMouseWheel(true)
SettingsListScrollFrame:SetScript("OnMouseWheel", function(self, delta)
	local scrollBarMin, scrollBarMax = SettingsListScrollBar:GetMinMaxValues()
	if delta < 0 and SettingsListScrollBar:GetValue() < scrollBarMax then
		SettingsListScrollBar:SetValue(SettingsListScrollBar:GetValue() + 20)
	elseif delta > 0 and SettingsListScrollBar:GetValue() > scrollBarMin then
		SettingsListScrollBar:SetValue(SettingsListScrollBar:GetValue() - 20)
	end
end)

local displayToPartySelection = 0
local function DisplayToPartyListing()
	for i,value in pairs(displayToPartyTable) do
		if _G["SettingsListContentButton"..i] == nil then
			_G["SettingsListContentButton"..i] = CreateFrame("Button", "SettingsListContentButton"..i, SettingsListContentFrame, "FriendsFrameIgnoreButtonTemplate")
			_G["SettingsListContentButton"..i]:SetPoint("TOPLEFT", 0, -20 * (i-1))
			_G["SettingsListContentButton"..i]:SetWidth(140)
			_G["SettingsListContentButton"..i]:SetHeight(20)
			_G["SettingsListContentFont"..i] = SettingsListContentFrame:CreateFontString(nil, "ARTWORK", "GameFontNormal")
			_G["SettingsListContentFont"..i]:SetPoint("LEFT", _G["SettingsListContentButton"..i], 12, 0)
			_G["SettingsListContentFont"..i]:SetTextColor(1, 1, 1)
			_G["SettingsListContentButton"..i]:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight")
			_G["SettingsListContentButton"..i]:SetScript("OnClick", function()
				for k=1,#displayToPartyTable do
					if k == tonumber(select(3, strfind(_G["SettingsListContentButton"..i]:GetName(), "(%d+)"))) then
						_G["SettingsListContentButton"..i]:LockHighlight()
						displayToPartySelection = i
					else
						_G["SettingsListContentButton"..k]:UnlockHighlight()
					end
				end
			end)
		end
		_G["SettingsListContentFont"..i]:SetText(value)
		_G["SettingsListContentButton"..i]:Show()
		if i == #displayToPartyTable then
			SettingsListScrollBar:SetMinMaxValues(0, max(0,(i-7)*20))
			if i > 7 then
				SettingsListScrollFrameScrollDownButton:Enable()
			else
				SettingsListScrollFrameScrollDownButton:Disable()
			end
		end
	end
end

local DisplayToPartyAddButton = CreateFrame("Button", "DisplayToPartyAddButton", ReplaySettingsResistsPanel, "UIPanelButtonTemplate")
DisplayToPartyAddButton:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 85, -300)
DisplayToPartyAddButton:SetWidth(75)
DisplayToPartyAddButton:SetHeight(25)
DisplayToPartyAddButton:SetText("Add new")
DisplayToPartyAddButton:SetScript("OnClick", function()
	StaticPopupDialogs["ADDPARTYSPELL_POPUP"] = {
		text = "Type the name of the spell you want to add\n(Capital letters are important)",
		button1 = "Add",
		button2 = "Cancel",
		OnShow = function()
			StaticPopup1EditBox:SetText("")
		end,
		OnAccept = function()
			if StaticPopup1EditBox:GetText() ~= "" then
				tinsert(displayToPartyTable, StaticPopup1EditBox:GetText())
				sort(displayToPartyTable)
				DisplayToPartyListing()
			end
		end,
		EditBoxOnEnterPressed = function()
			if StaticPopup1EditBox:GetText() ~= "" then
				tinsert(displayToPartyTable, StaticPopup1EditBox:GetText())
				sort(displayToPartyTable)
				DisplayToPartyListing()
				StaticPopup_Hide("ADDPARTYSPELL_POPUP")
			end
		end,
		EditBoxOnEscapePressed = function()
			StaticPopup_Hide("ADDPARTYSPELL_POPUP")
		end,
		exclusive = 1,
		hasEditBox = 1,
		hideOnEscape = 1,
		timeout = 0,
		whileDead = 1,
	}
	StaticPopup_Show ("ADDPARTYSPELL_POPUP")
end)

local DisplayToPartyDelButton = CreateFrame("Button", "DisplayToPartyDelButton", ReplaySettingsResistsPanel, "UIPanelButtonTemplate")
DisplayToPartyDelButton:SetPoint("TOPLEFT", ReplaySettingsResistsPanel, 160, -300)
DisplayToPartyDelButton:SetWidth(75)
DisplayToPartyDelButton:SetHeight(25)
DisplayToPartyDelButton:SetText("Delete")
DisplayToPartyDelButton:SetScript("OnClick", function()
	if displayToPartySelection ~= 0 and displayToPartyTable[displayToPartySelection] ~= nil then
		_G["SettingsListContentButton"..displayToPartySelection]:UnlockHighlight()
		for i,value in pairs(displayToPartyTable) do
			_G["SettingsListContentFont"..i]:SetText("")
			_G["SettingsListContentButton"..i]:Hide()
		end
		tremove(displayToPartyTable, displayToPartySelection)
		sort(displayToPartyTable)
		displayToPartySelection = 0
		DisplayToPartyListing()
	end
end)

--

local SettingsOptionalTitle = ReplaySettingsOptionalPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsOptionalTitle:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 15, -15)
SettingsOptionalTitle:SetFont("Fonts\\FRIZQT__.TTF", 17)
SettingsOptionalTitle:SetText("SpellReplay")

local SettingsOptionalSubtitle = ReplaySettingsOptionalPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsOptionalSubtitle:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 15, -40)
SettingsOptionalSubtitle:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsOptionalSubtitle:SetTextColor(1, 1, 1)
SettingsOptionalSubtitle:SetText("Optional settings")

local SettingsRanksButton = CreateFrame("CheckButton", nil, ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate") -- Optional settings
SettingsRanksButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 25, -60)
SettingsRanksButton:SetHitRectInsets(0, -100, 0, 0)
SettingsRanksButton:SetWidth(25)
SettingsRanksButton:SetHeight(25)
SettingsRanksButton:SetScript("OnClick", function()
	if SettingsRanksButton:GetChecked() then
		SettingsAllRanksButton:Enable()
		SettingsAllRanksFont:SetTextColor(1, 1, 1)
		SettingsRankOneButton:Enable()
		SettingsRankOneFont:SetTextColor(1, 1, 1)
		if SettingsAllRanksButton:GetChecked() then
			replaySavedSettings[31] = 1
		else
			SettingsRankOneButton:SetChecked(true)
			replaySavedSettings[31] = 2
		end
	else
		replaySavedSettings[31] = 0
		SettingsAllRanksButton:Disable()
		SettingsAllRanksFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsRankOneButton:Disable()
		SettingsRankOneFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsRanksFont = ReplaySettingsOptionalPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsRanksFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 50, -65)
SettingsRanksFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsRanksFont:SetTextColor(1, 1, 1)
SettingsRanksFont:SetText("Display spell ranks")

local SettingsAllRanksButton = CreateFrame("CheckButton", "SettingsAllRanksButton", ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsAllRanksButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 40, -85)
SettingsAllRanksButton:SetHitRectInsets(0, -80, 0, 0)
SettingsAllRanksButton:SetWidth(25)
SettingsAllRanksButton:SetHeight(25)
SettingsAllRanksButton:SetScript("OnClick", function()
	if SettingsAllRanksButton:GetChecked() then
		replaySavedSettings[31] = 1
		SettingsAllRanksButton:SetChecked(true)
		SettingsRankOneButton:SetChecked(false)
	else
		replaySavedSettings[31] = 0
		SettingsRanksButton:SetChecked(false)
		SettingsAllRanksButton:SetChecked(false)
		SettingsAllRanksButton:SetButtonState("NORMAL")
		SettingsAllRanksButton:Disable()
		SettingsAllRanksFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsRankOneButton:Disable()
		SettingsRankOneFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsAllRanksFont = ReplaySettingsOptionalPanel:CreateFontString("SettingsAllRanksFont", "ARTWORK", "GameFontNormal")
SettingsAllRanksFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 65, -90)
SettingsAllRanksFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsAllRanksFont:SetTextColor(1, 1, 1)
SettingsAllRanksFont:SetText("All ranks")

local SettingsRankOneButton = CreateFrame("CheckButton", "SettingsRankOneButton", ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsRankOneButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 40, -105)
SettingsRankOneButton:SetHitRectInsets(0, -105, 0, 0)
SettingsRankOneButton:SetWidth(25)
SettingsRankOneButton:SetHeight(25)
SettingsRankOneButton:SetScript("OnClick", function()
	if SettingsRankOneButton:GetChecked() then
		replaySavedSettings[31] = 2
		SettingsAllRanksButton:SetChecked(false)
		SettingsRankOneButton:SetChecked(true)
	else
		replaySavedSettings[31] = 0
		SettingsRanksButton:SetChecked(false)
		SettingsAllRanksButton:SetChecked(false)
		SettingsRankOneButton:SetButtonState("NORMAL")
		SettingsAllRanksButton:Disable()
		SettingsAllRanksFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsRankOneButton:Disable()
		SettingsRankOneFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsRankOneFont = ReplaySettingsOptionalPanel:CreateFontString("SettingsRankOneFont", "ARTWORK", "GameFontNormal")
SettingsRankOneFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 65, -110)
SettingsRankOneFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsRankOneFont:SetTextColor(1, 1, 1)
SettingsRankOneFont:SetText("Rank 1 only")

local SettingsWhiteHitsButton = CreateFrame("CheckButton", nil, ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsWhiteHitsButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 25, -135)
SettingsWhiteHitsButton:SetHitRectInsets(0, -100, 0, 0)
SettingsWhiteHitsButton:SetWidth(25)
SettingsWhiteHitsButton:SetHeight(25)
SettingsWhiteHitsButton:SetScript("OnClick", function()
	if SettingsWhiteHitsButton:GetChecked() then
		SettingsMeleeWhiteHitsButton:Enable()
		SettingsMeleeWhiteHitsFont:SetTextColor(1, 1, 1)
		SettingsRangedWhiteHitsButton:Enable()
		SettingsRangedWhiteHitsFont:SetTextColor(1, 1, 1)
		if SettingsMeleeWhiteHitsButton:GetChecked() and SettingsRangedWhiteHitsButton:GetChecked() then
			replaySavedSettings[32] = 3
		elseif SettingsMeleeWhiteHitsButton:GetChecked() then
			replaySavedSettings[32] = 1
		else
			replaySavedSettings[32] = 2
			SettingsRangedWhiteHitsButton:SetChecked(true)
		end
	else
		replaySavedSettings[32] = 0
		SettingsMeleeWhiteHitsButton:Disable()
		SettingsMeleeWhiteHitsFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsRangedWhiteHitsButton:Disable()
		SettingsRangedWhiteHitsFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsWhiteHitsFont = ReplaySettingsOptionalPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsWhiteHitsFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 50, -140)
SettingsWhiteHitsFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsWhiteHitsFont:SetTextColor(1, 1, 1)
SettingsWhiteHitsFont:SetText("Display white hits")

local SettingsMeleeWhiteHitsButton = CreateFrame("CheckButton", "SettingsMeleeWhiteHitsButton", ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsMeleeWhiteHitsButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 40, -160)
SettingsMeleeWhiteHitsButton:SetHitRectInsets(0, -80, 0, 0)
SettingsMeleeWhiteHitsButton:SetWidth(25)
SettingsMeleeWhiteHitsButton:SetHeight(25)
SettingsMeleeWhiteHitsButton:SetScript("OnClick", function()
	if SettingsMeleeWhiteHitsButton:GetChecked() then
		if SettingsRangedWhiteHitsButton:GetChecked() then
			replaySavedSettings[32] = 3
		else
			replaySavedSettings[32] = 1
		end
	else
		if SettingsRangedWhiteHitsButton:GetChecked() then
			replaySavedSettings[32] = 2
		else
			replaySavedSettings[32] = 0
			SettingsWhiteHitsButton:SetChecked(false)
			SettingsMeleeWhiteHitsButton:SetButtonState("NORMAL")
			SettingsMeleeWhiteHitsButton:Disable()
			SettingsMeleeWhiteHitsFont:SetTextColor(0.5, 0.5, 0.5)
			SettingsRangedWhiteHitsButton:Disable()
			SettingsRangedWhiteHitsFont:SetTextColor(0.5, 0.5, 0.5)
		end
	end
end)

local SettingsMeleeWhiteHitsFont = ReplaySettingsOptionalPanel:CreateFontString("SettingsMeleeWhiteHitsFont", "ARTWORK", "GameFontNormal")
SettingsMeleeWhiteHitsFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 65, -165)
SettingsMeleeWhiteHitsFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsMeleeWhiteHitsFont:SetTextColor(1, 1, 1)
SettingsMeleeWhiteHitsFont:SetText("Melee white hits")

local SettingsRangedWhiteHitsButton = CreateFrame("CheckButton", "SettingsRangedWhiteHitsButton", ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsRangedWhiteHitsButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 40, -180)
SettingsRangedWhiteHitsButton:SetHitRectInsets(0, -105, 0, 0)
SettingsRangedWhiteHitsButton:SetWidth(25)
SettingsRangedWhiteHitsButton:SetHeight(25)
SettingsRangedWhiteHitsButton:SetScript("OnClick", function()
	if SettingsRangedWhiteHitsButton:GetChecked() then
		if SettingsMeleeWhiteHitsButton:GetChecked() then
			replaySavedSettings[32] = 3
		else
			replaySavedSettings[32] = 2
		end
	else
		if SettingsMeleeWhiteHitsButton:GetChecked() then
			replaySavedSettings[32] = 1
		else
			replaySavedSettings[32] = 0
			SettingsWhiteHitsButton:SetChecked(false)
			SettingsRangedWhiteHitsButton:SetButtonState("NORMAL")
			SettingsMeleeWhiteHitsButton:Disable()
			SettingsMeleeWhiteHitsFont:SetTextColor(0.5, 0.5, 0.5)
			SettingsRangedWhiteHitsButton:Disable()
			SettingsRangedWhiteHitsFont:SetTextColor(0.5, 0.5, 0.5)
		end
	end
end)

local SettingsRangedWhiteHitsFont = ReplaySettingsOptionalPanel:CreateFontString("SettingsRangedWhiteHitsFont", "ARTWORK", "GameFontNormal")
SettingsRangedWhiteHitsFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 65, -185)
SettingsRangedWhiteHitsFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsRangedWhiteHitsFont:SetTextColor(1, 1, 1)
SettingsRangedWhiteHitsFont:SetText("Ranged white hits")

local SettingsDamagesButton = CreateFrame("CheckButton", nil, ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsDamagesButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 25, -210)
SettingsDamagesButton:SetHitRectInsets(0, -100, 0, 0)
SettingsDamagesButton:SetWidth(25)
SettingsDamagesButton:SetHeight(25)
SettingsDamagesButton:SetScript("OnClick", function()
	if SettingsDamagesButton:GetChecked() then
		SettingsAllDamagesButton:Enable()
		SettingsAllDamagesFont:SetTextColor(1, 1, 1)
		SettingsCritDamagesButton:Enable()
		SettingsCritDamagesFont:SetTextColor(1, 1, 1)
		if SettingsCritDamagesButton:GetChecked() then
			replaySavedSettings[33] = 2
		else
			SettingsAllDamagesButton:SetChecked(true)
			replaySavedSettings[33] = 1
		end
	else
		replaySavedSettings[33] = 0
		SettingsAllDamagesButton:Disable()
		SettingsAllDamagesFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsCritDamagesButton:Disable()
		SettingsCritDamagesFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsDamagesFont = ReplaySettingsOptionalPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsDamagesFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 50, -215)
SettingsDamagesFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsDamagesFont:SetTextColor(1, 1, 1)
SettingsDamagesFont:SetText("Display damages")

local SettingsAllDamagesButton = CreateFrame("CheckButton", "SettingsAllDamagesButton", ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsAllDamagesButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 40, -235)
SettingsAllDamagesButton:SetHitRectInsets(0, -80, 0, 0)
SettingsAllDamagesButton:SetWidth(25)
SettingsAllDamagesButton:SetHeight(25)
SettingsAllDamagesButton:SetScript("OnClick", function()
	if SettingsAllDamagesButton:GetChecked() then
		replaySavedSettings[33] = 1
		SettingsAllDamagesButton:SetChecked(true)
		SettingsCritDamagesButton:SetChecked(false)
	else
		replaySavedSettings[33] = 0
		SettingsDamagesButton:SetChecked(false)
		SettingsAllDamagesButton:SetChecked(false)
		SettingsAllDamagesButton:SetButtonState("NORMAL")
		SettingsAllDamagesButton:Disable()
		SettingsAllDamagesFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsCritDamagesButton:Disable()
		SettingsCritDamagesFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsAllDamagesFont = ReplaySettingsOptionalPanel:CreateFontString("SettingsAllDamagesFont", "ARTWORK", "GameFontNormal")
SettingsAllDamagesFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 65, -240)
SettingsAllDamagesFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsAllDamagesFont:SetTextColor(1, 1, 1)
SettingsAllDamagesFont:SetText("All damages")

local SettingsCritDamagesButton = CreateFrame("CheckButton", "SettingsCritDamagesButton", ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsCritDamagesButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 40, -255)
SettingsCritDamagesButton:SetHitRectInsets(0, -105, 0, 0)
SettingsCritDamagesButton:SetWidth(25)
SettingsCritDamagesButton:SetHeight(25)
SettingsCritDamagesButton:SetScript("OnClick", function()
	if SettingsCritDamagesButton:GetChecked() then
		replaySavedSettings[33] = 2
		SettingsAllDamagesButton:SetChecked(false)
		SettingsCritDamagesButton:SetChecked(true)
	else
		replaySavedSettings[33] = 0
		SettingsDamagesButton:SetChecked(false)
		SettingsCritDamagesButton:SetChecked(false)
		SettingsCritDamagesButton:SetButtonState("NORMAL")
		SettingsAllDamagesButton:Disable()
		SettingsAllDamagesFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsCritDamagesButton:Disable()
		SettingsCritDamagesFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsCritDamagesFont = ReplaySettingsOptionalPanel:CreateFontString("SettingsCritDamagesFont", "ARTWORK", "GameFontNormal")
SettingsCritDamagesFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 65, -260)
SettingsCritDamagesFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsCritDamagesFont:SetTextColor(1, 1, 1)
SettingsCritDamagesFont:SetText("Critical damages only")

local SettingsHealsButton = CreateFrame("CheckButton", nil, ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsHealsButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 25, -285)
SettingsHealsButton:SetHitRectInsets(0, -100, 0, 0)
SettingsHealsButton:SetWidth(25)
SettingsHealsButton:SetHeight(25)
SettingsHealsButton:SetScript("OnClick", function()
	if SettingsHealsButton:GetChecked() then
		SettingsAllHealsButton:Enable()
		SettingsAllHealsFont:SetTextColor(1, 1, 1)
		SettingsCritHealsButton:Enable()
		SettingsCritHealsFont:SetTextColor(1, 1, 1)
		if SettingsCritHealsButton:GetChecked() then
			replaySavedSettings[34] = 2
		else
			SettingsAllHealsButton:SetChecked(true)
			replaySavedSettings[34] = 1
		end
	else
		replaySavedSettings[34] = 0
		SettingsAllHealsButton:Disable()
		SettingsAllHealsFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsCritHealsButton:Disable()
		SettingsCritHealsFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsHealsFont = ReplaySettingsOptionalPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsHealsFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 50, -290)
SettingsHealsFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsHealsFont:SetTextColor(1, 1, 1)
SettingsHealsFont:SetText("Display heals")

local SettingsAllHealsButton = CreateFrame("CheckButton", "SettingsAllHealsButton", ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsAllHealsButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 40, -310)
SettingsAllHealsButton:SetHitRectInsets(0, -80, 0, 0)
SettingsAllHealsButton:SetWidth(25)
SettingsAllHealsButton:SetHeight(25)
SettingsAllHealsButton:SetScript("OnClick", function()
	if SettingsAllHealsButton:GetChecked() then
		replaySavedSettings[34] = 1
		SettingsAllHealsButton:SetChecked(true)
		SettingsCritHealsButton:SetChecked(false)
	else
		replaySavedSettings[34] = 0
		SettingsHealsButton:SetChecked(false)
		SettingsAllHealsButton:SetChecked(false)
		SettingsAllHealsButton:SetButtonState("NORMAL")
		SettingsAllHealsButton:Disable()
		SettingsAllHealsFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsCritHealsButton:Disable()
		SettingsCritHealsFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsAllHealsFont = ReplaySettingsOptionalPanel:CreateFontString("SettingsAllHealsFont", "ARTWORK", "GameFontNormal")
SettingsAllHealsFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 65, -315)
SettingsAllHealsFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsAllHealsFont:SetTextColor(1, 1, 1)
SettingsAllHealsFont:SetText("All heals")

local SettingsCritHealsButton = CreateFrame("CheckButton", "SettingsCritHealsButton", ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsCritHealsButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 40, -330)
SettingsCritHealsButton:SetHitRectInsets(0, -105, 0, 0)
SettingsCritHealsButton:SetWidth(25)
SettingsCritHealsButton:SetHeight(25)
SettingsCritHealsButton:SetScript("OnClick", function()
	if SettingsCritHealsButton:GetChecked() then
		replaySavedSettings[34] = 2
		SettingsAllHealsButton:SetChecked(false)
		SettingsCritHealsButton:SetChecked(true)
	else
		replaySavedSettings[34] = 0
		SettingsHealsButton:SetChecked(false)
		SettingsCritHealsButton:SetChecked(false)
		SettingsCritHealsButton:SetButtonState("NORMAL")
		SettingsAllHealsButton:Disable()
		SettingsAllHealsFont:SetTextColor(0.5, 0.5, 0.5)
		SettingsCritHealsButton:Disable()
		SettingsCritHealsFont:SetTextColor(0.5, 0.5, 0.5)
	end
end)

local SettingsCritHealsFont = ReplaySettingsOptionalPanel:CreateFontString("SettingsCritHealsFont", "ARTWORK", "GameFontNormal")
SettingsCritHealsFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 65, -335)
SettingsCritHealsFont:SetFont("Fonts\\FRIZQT__.TTF", 10)
SettingsCritHealsFont:SetTextColor(1, 1, 1)
SettingsCritHealsFont:SetText("Critical heals only")

local SettingsManaButton = CreateFrame("CheckButton", nil, ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsManaButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 25, -360)
SettingsManaButton:SetHitRectInsets(0, -100, 0, 0)
SettingsManaButton:SetWidth(25)
SettingsManaButton:SetHeight(25)
SettingsManaButton:SetScript("OnClick", function()
	if SettingsManaButton:GetChecked() then
		replaySavedSettings[35] = 1
	else
		replaySavedSettings[35] = 0
	end
end)

local SettingsManaFont = ReplaySettingsOptionalPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsManaFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 50, -365)
SettingsManaFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsManaFont:SetTextColor(1, 1, 1)
SettingsManaFont:SetText("Display mana gains")

local SettingsPetSpellsButton = CreateFrame("CheckButton", nil, ReplaySettingsOptionalPanel, "InterfaceOptionsCheckButtonTemplate")
SettingsPetSpellsButton:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 200, -60)
SettingsPetSpellsButton:SetHitRectInsets(0, -100, 0, 0)
SettingsPetSpellsButton:SetWidth(25)
SettingsPetSpellsButton:SetHeight(25)
SettingsPetSpellsButton:SetScript("OnClick", function()
	if SettingsPetSpellsButton:GetChecked() then
		replaySavedSettings[36] = 1
	else
		replaySavedSettings[36] = 0
	end
end)

local SettingsPetSpellsFont = ReplaySettingsOptionalPanel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
SettingsPetSpellsFont:SetPoint("TOPLEFT", ReplaySettingsOptionalPanel, 225, -65)
SettingsPetSpellsFont:SetFont("Fonts\\FRIZQT__.TTF", 13)
SettingsPetSpellsFont:SetTextColor(1, 1, 1)
SettingsPetSpellsFont:SetText("Display pet spells")

-- RESET DIALOGUE

StaticPopupDialogs["REPLAYRESET_POPUP"] = {
	text = "",
	button1 = "Yes",
	button2 = "Cancel",
	OnShow = function()
		if ReplaySettingsGeneralPanel:IsShown() then
			StaticPopup1Text:SetText("Reset General settings to default?")
		elseif ReplaySettingsResistsPanel:IsShown() then
			StaticPopup1Text:SetText("Reset Resists settings to default?")
		elseif ReplaySettingsOptionalPanel:IsShown() then
			StaticPopup1Text:SetText("Reset Optional settings to default?")
		end
	end,
	OnAccept = function()
		if ReplaySettingsGeneralPanel:IsShown() then
			replaySavedSettings[11] = 1
			SettingsEnableButton:SetChecked(true)
			ReplayFrame:ClearAllPoints()
			ReplayFrame:SetPoint("CENTER")
			ReplayFrame:Show()
			replaySavedSettings[12] = 0
			replaySavedSettings[13] = 1
			SettingsBackgroundButton:SetChecked(true)
			ReplayBackground:Show()
			replaySavedSettings[14] = 1
			SettingsScalingSlider:SetValue(2)
			ReplayFrame:SetScale(1)
			replaySavedSettings[15] = 1
			UIDropDownMenu_SetText(SettingsDirectionMenu, "Right")
			SpellReplay_ClearActiveIcons()
			replaySavedSettings[16] = 1
			SettingsCropTexButton:SetChecked(true)
			replaySavedSettings[17] = 100
			SettingsPushSpeedSlider:SetValue(14)
			replaySavedSettings[18] = 30
			SettingsBaseSpeedSlider:SetValue(6)
			replaySavedSettings[19] = 30
			SettingsCastingSpeedSlider:SetValue(6)
			replaySavedSettings[20] = 4
			SettingsSpellNbSlider:SetValue(2)
		elseif ReplaySettingsResistsPanel:IsShown() then
			replaySavedSettings[21] = 1
			SettingsDisplayResistsButton:SetChecked(true)
			replaySavedSettings[22] = 1
			SettingsResistsOnFrameButton:SetChecked(true)
			replaySavedSettings[23] = 1
			SettingsResistsOnChatFrameButton:SetChecked(true)
			replaySavedSettings[24] = 1
			SettingsResistsOnPartyButton:SetChecked(true)
			for i,value in pairs(displayToPartyTable) do
				_G["SettingsListContentButton"..i]:UnlockHighlight()
				_G["SettingsListContentButton"..i]:SetText("")
				_G["SettingsListContentButton"..i]:Hide()
			end
			displayToPartyTable = {}
			SettingsListScrollBar:SetMinMaxValues(0, 0)
			SettingsListScrollBar:SetValue(0)
			SettingsListScrollFrameScrollUpButton:Disable()
			SettingsListScrollFrameScrollDownButton:Disable()
			SettingsResistsOnFrameButton:Enable()
			SettingsResistsOnFrameFont:SetTextColor(1, 1, 1)
			SettingsResistsOnChatFrameButton:Enable()
			SettingsResistsOnChatFrameFont:SetTextColor(1, 1, 1)
			SettingsResistsOnPartyButton:Enable()
			SettingsResistsOnPartyFont:SetTextColor(1, 1, 1)
			DisplayToPartyAddButton:Enable()
			DisplayToPartyDelButton:Enable()
		elseif ReplaySettingsOptionalPanel:IsShown() then
			replaySavedSettings[31] = 2
			SettingsRanksButton:SetChecked(true)
			SettingsAllRanksButton:SetChecked(false)
			SettingsRankOneButton:SetChecked(true)
			replaySavedSettings[32] = 2
			SettingsWhiteHitsButton:SetChecked(true)
			SettingsMeleeWhiteHitsButton:SetChecked(false)
			SettingsRangedWhiteHitsButton:SetChecked(true)
			replaySavedSettings[33] = 1
			SettingsDamagesButton:SetChecked(true)
			SettingsAllDamagesButton:SetChecked(true)
			SettingsCritDamagesButton:SetChecked(false)
			replaySavedSettings[34] = 1
			SettingsHealsButton:SetChecked(true)
			SettingsAllHealsButton:SetChecked(true)
			SettingsCritHealsButton:SetChecked(false)
			replaySavedSettings[35] = 1
			SettingsManaButton:SetChecked(true)
			replaySavedSettings[36] = 1
			SettingsPetSpellsButton:SetChecked(true)
			SettingsAllRanksButton:Enable()
			SettingsAllRanksFont:SetTextColor(1, 1, 1)
			SettingsRankOneButton:Enable()
			SettingsRankOneFont:SetTextColor(1, 1, 1)
			SettingsMeleeWhiteHitsButton:Enable()
			SettingsMeleeWhiteHitsFont:SetTextColor(1, 1, 1)
			SettingsRangedWhiteHitsButton:Enable()
			SettingsRangedWhiteHitsFont:SetTextColor(1, 1, 1)
			SettingsAllDamagesButton:Enable()
			SettingsAllDamagesFont:SetTextColor(1, 1, 1)
			SettingsCritDamagesButton:Enable()
			SettingsCritDamagesFont:SetTextColor(1, 1, 1)
			SettingsAllHealsButton:Enable()
			SettingsAllHealsFont:SetTextColor(1, 1, 1)
			SettingsCritHealsButton:Enable()
			SettingsCritHealsFont:SetTextColor(1, 1, 1)
		end
	end,
	exclusive = 1,
	hideOnEscape = 1,
	timeout = 0,
	whileDead = 1,
}
local SpellReplayResetParent = _G.ReplaySettingsPanel or _G.InterfaceOptionsFrame or _G.SettingsPanel or UIParent
local ReplayResetButton = CreateFrame("Button", "ReplayResetButton", SpellReplayResetParent, "UIPanelButtonGrayTemplate")
ReplayResetButton:SetPoint("TOPRIGHT", -32, -413)
ReplayResetButton:SetText("Reset to default")
ReplayResetButton:SetWidth(120)
ReplayResetButton:SetHeight(25)
ReplayResetButton:Hide()
ReplayResetButton:SetScript("OnClick", function()
	StaticPopup_Show ("REPLAYRESET_POPUP")
end)

end

--

-- The player's name and class do not change during a session, so combat log lines compare against copies.
local playerName = UnitName("player")
local playerClass = select(2, UnitClass("player"))
local clientMajorAbove2 = tonumber(strsub((GetBuildInfo()), 1, 1)) > 2

local total = 0
local AuraDelayFrame = CreateFrame("Frame")
local function AuraDelay(self, elapsed)
	total = total + elapsed
	for i=1,40 do
		local spellName, _, spellIcon = UnitBuff("player", i)
		if spellName ~= nil then
			if spellName == spellTable[spellTableMax] then
				if spellTableMax <= 1 then
					replayTexture[0]:SetTexture(spellIcon)
				else
					replayTexture[spellTableMax-1]:SetTexture(spellIcon)
				end
				total = 0
				AuraDelayFrame:SetScript("OnUpdate", nil)
				break
			end
		else
			break
		end
	end
	if total > 1 then
		total = 0
		AuraDelayFrame:SetScript("OnUpdate", nil)
	end
end



ReplayFrame:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
-- Only the player's casts are used; filtering by unit here skips every raid member's and nameplate's cast.
if ReplayFrame.RegisterUnitEvent then
	ReplayFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
else
	ReplayFrame:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
end
ReplayFrame:RegisterEvent("PLAYER_LOGIN")
ReplayFrame:SetScript("OnEvent", function(self, event, ...)
	if event == "PLAYER_LOGIN" then
		local isNewSettings = (replaySavedSettings == nil) or (replaySavedSettings[1] ~= nil)
		if isNewSettings then
			replaySavedSettings = {}
		end

		local s = replaySavedSettings
		s[25] = s[25] or "Arial Narrow"
		s[11] = s[11] or 1
		s[12] = s[12] or 0
		s[13] = s[13] or 1
		s[14] = s[14] or 1
		s[15] = s[15] or 1
		s[16] = s[16] or 1
		s[17] = s[17] or 100
		s[18] = s[18] or 30
		s[19] = s[19] or 30
		s[20] = s[20] or 4
		s[21] = s[21] or 1
		s[22] = s[22] or 1
		s[23] = s[23] or 1
		s[24] = s[24] or 1
		s[31] = s[31] or 2
		s[32] = s[32] or 2
		s[33] = s[33] or 1
		s[34] = s[34] or 1
		s[35] = s[35] or 1
		s[36] = s[36] or 1

		if displayToPartyTable == nil then
			displayToPartyTable = {}
		end

		systemFont = s[25]
		playerName = UnitName("player")
		playerClass = select(2, UnitClass("player"))
		self:SetScale(s[14])
		if s[11] ~= 1 then
			self:Hide()
		end
		if s[13] ~= 1 and self.ReplayBackground then
			self.ReplayBackground:Hide()
		end
		self:UnregisterEvent("PLAYER_LOGIN")
		return
	end




	local unit, _, castSpellID = ...
	local castSpellName = event == "UNIT_SPELLCAST_SUCCEEDED" and unit == "player" and GetSpellInfo(castSpellID)
	if event == "UNIT_SPELLCAST_SUCCEEDED" and unit == "player" and castSpellName ~= "Attack" and castSpellName ~= "Throw" and castSpellName ~= "Shoot" and castSpellName ~= "Auto Shot" and castSpellName ~= "Combat Swap (DND)" then
		local spellName = castSpellName
		local spellRank = SpellReplay_GetSpellSubtext(castSpellID)
		if spellTableMax == 0 then
			replayTexture[0] = NewIconTexture(0)
			replayTexture[0]:SetPoint("TOPLEFT", 0, 0)
			replayTexture[0]:Hide()
			replayTexture[0]:SetWidth(40)
			replayTexture[0]:SetHeight(40)
			if replaySavedSettings[16] == 1 then
				replayTexture[0]:SetTexCoord(0.06, 0.94, 0.06, 0.94)
			end
			spellTable[1] = spellName
			timestampTable[1] = GetTime()
			spellTableMax = 1
		elseif spellName ~= spellTable[spellTableMax] or spellName == spellTable[spellTableMax] and GetTime() - timestampTable[spellTableMax] > 0.5 then
			local i = spellTableMax
			replayTexture[i] = NewIconTexture(i)
			if replaySavedSettings[15] == 1 then
				if replayTexture[i-1] == nil or select(4, replayTexture[i-1]:GetPoint()) > 40 then
					replayTexture[i]:SetPoint("TOPLEFT", 0, 0)
				else
					replayTexture[i]:SetPoint("TOPLEFT", select(4, replayTexture[i-1]:GetPoint()) - 40, 0)
				end
			else
				if replayTexture[i-1] == nil or select(4, replayTexture[i-1]:GetPoint()) < -40 then
					replayTexture[i]:SetPoint("TOPLEFT", 0, 0)
				else
					replayTexture[i]:SetPoint("TOPLEFT", select(4, replayTexture[i-1]:GetPoint()) + 40, 0)
				end
			end
			replayTexture[i]:Hide()
			replayTexture[i]:SetWidth(40)
			replayTexture[i]:SetHeight(40)
			if replaySavedSettings[16] == 1 then
				replayTexture[i]:SetTexCoord(0.06, 0.94, 0.06, 0.94)
			end
			spellTable[i+1] = spellName
			timestampTable[i+1] = GetTime()
			spellTableMax = i + 1
		end
		if spellTableMax > 0 and replayTexture[spellTableMax - 1]:GetTexture() == nil then
			local i = spellTableMax - 1
			local spellID = castSpellID
			if spellName == GetSpellInfo(42292) then -- PvP trinket
				if UnitFactionGroup("player") == "Alliance" then
					replayTexture[i]:SetTexture("Interface\\Icons\\INV_Jewelry_TrinketPVP_01")
				else
					replayTexture[i]:SetTexture("Interface\\Icons\\INV_Jewelry_TrinketPVP_02")
				end
			elseif spellID ~= nil and spellID ~= 836 and spellID ~= 7266 then -- Don't trigger on "LOGINEFFECT" or "Duel" buffs
				replayTexture[i]:SetTexture(select(3, GetSpellInfo(spellID)))
			elseif select(10, GetItemInfo(spellName)) ~= nil then
				replayTexture[i]:SetTexture(select(10, GetItemInfo(spellName)))
			elseif spellName == GetSpellInfo(770) or spellName == GetSpellInfo(16857) then -- Faerie fire
				replayTexture[i]:SetTexture("Interface\\Icons\\Spell_Nature_FaerieFire")
			elseif spellName == GetSpellInfo(33878) or spellName == GetSpellInfo(33876) then -- Mangle
				replayTexture[i]:SetTexture("Interface\\Icons\\Ability_Druid_Mangle2")
			elseif spellName == GetSpellInfo(437) then -- Mana potions
				replayTexture[i]:SetTexture("Interface\\Icons\\INV_Potion_137")
			elseif spellName == GetSpellInfo(439) then -- Healing potions
				replayTexture[i]:SetTexture("Interface\\Icons\\INV_Potion_131")
			elseif spellName == GetSpellInfo(44166) then -- Refreshment table food and drink
				replayTexture[i]:SetTexture("Interface\\Icons\\INV_Misc_Food_100")
			elseif spellName == GetSpellInfo(27089) then -- Drink
				replayTexture[i]:SetTexture("Interface\\Icons\\INV_Drink_07")
			elseif spellName == GetSpellInfo(18234) then -- Food
				replayTexture[i]:SetTexture("Interface\\Icons\\INV_Misc_Fork&Knife")
			elseif spellName == GetSpellInfo(10052) then -- Mage gems
				replayTexture[i]:SetTexture("Interface\\Icons\\INV_Misc_Gem_Stone_01")
			elseif spellName == GetSpellInfo(28170) then -- Spellstone
				replayTexture[i]:SetTexture("Interface\\Icons\\INV_Misc_Gem_Sapphire_01")
			elseif spellName == GetSpellInfo(16666) then -- Demonic rune
				replayTexture[i]:SetTexture("Interface\\Icons\\INV_Misc_Rune_04")
			else
				AuraDelayFrame:SetScript("OnUpdate", AuraDelay)
			end
		end
		local i = spellTableMax - 1
		if spellRank ~= nil and strfind(spellRank, "(%d+)") and replayTexture[i]:GetTexture() ~= nil and replayTexture[i]:GetTexture() ~= select(3, GetSpellInfo(5940)) then
			local _, _, spellRankNumber = strfind(spellRank, "(%d+)")
			-- a repeat within 0.5 s shares the icon, which already has its label
			if ((replaySavedSettings[31] == 2 and spellRankNumber == "1") or replaySavedSettings[31] == 1) and replayRank[i] == nil then
				replayRank[i] = NewLabel()
				replayRank[i]:SetPoint("CENTER", replayTexture[i], 0, 28)
				replayRank[i]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
				replayRank[i]:SetJustifyH("CENTER")
				replayRank[i]:SetText("|cff107be5R"..spellRankNumber)
				replayRank[i]:Hide()
			end
		end
	end



	if event == "COMBAT_LOG_EVENT_UNFILTERED" then
		-- arg12: spellID or misstype
		-- arg13: spellname
		local _, eventType, _, sourceGUID, spellCaster, _, _, _, destName, _, _, arg12, arg13, arg14, arg15, arg16, arg17, arg18, arg19, arg20, arg21, arg22, arg23
		if CombatLogGetCurrentEventInfo then
			_, eventType, _, sourceGUID, spellCaster, _, _, _, destName, _, _, arg12, arg13, arg14, arg15, arg16, arg17, arg18, arg19, arg20, arg21, arg22, arg23 = CombatLogGetCurrentEventInfo()
		else
			_, eventType, _, sourceGUID, spellCaster, _, _, _, destName, _, _, arg12, arg13, arg14, arg15, arg16, arg17, arg18, arg19, arg20, arg21, arg22, arg23 = ...
		end
		local petGUID = UnitGUID("pet")
		-- In a group most lines are other players' and change nothing here. Of the checks below, only the
		-- Shiv poison one reads lines from any source, and only within 0.03 s of the newest icon.
		if spellCaster ~= playerName and destName ~= playerName and sourceGUID ~= petGUID
			and not (eventType == "SPELL_AURA_APPLIED" and arg13 == "Seduction")
			and (spellTableMax == 0 or GetTime() - timestampTable[spellTableMax] >= 0.03) then
			return
		end
		local spellID = arg12
		if sourceGUID == petGUID and replaySavedSettings[36] == 1 or eventType == "SPELL_AURA_APPLIED" and arg13 == "Seduction" and UnitChannelInfo("pet") and strfind(select(4, UnitChannelInfo("pet")), "Spell_Shadow_MindSteal") then -- pet spells
			if (eventType == "SPELL_DAMAGE" or eventType == "SPELL_MISSED") and playerClass == "MAGE" or eventType == "SPELL_CAST_SUCCESS" and playerClass ~= "MAGE" or eventType == "SPELL_AURA_APPLIED" and arg13 == "Seduction" and sourceGUID == "0x0000000000000000" then
				spellID = arg12
				local spellName = GetSpellInfo(spellID)
				local i = spellTableMax
				if spellTableMax == 0 then
					replayTexture[0] = NewIconTexture(0)
					replayTexture[0]:SetPoint("TOPLEFT", 0, 0)
					replayTexture[0]:Hide()
					replayTexture[0]:SetWidth(40)
					replayTexture[0]:SetHeight(40)
					if replaySavedSettings[16] == 1 then
						replayTexture[0]:SetTexCoord(0.06, 0.94, 0.06, 0.94)
					end
					replayRank[0] = NewLabel()
					replayRank[0]:SetPoint("CENTER", replayTexture[0], 0, 28)
					replayRank[0]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
					replayRank[0]:SetJustifyH("CENTER")
					replayRank[0]:SetText("|cff2e8b57PET")
					if replaySavedSettings[15] == 1 and select(4, replayTexture[0]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[0]:GetPoint()) > 0 then
						replayRank[0]:Hide()
					end
					replayTexture[0]:SetTexture(select(3, GetSpellInfo(spellID)))
					spellTable[1] = spellName
					timestampTable[1] = GetTime()
					spellTableMax = 1
				elseif spellName ~= spellTable[spellTableMax] or spellName == spellTable[spellTableMax] and GetTime() - timestampTable[spellTableMax] > 0.5 then
					replayTexture[i] = NewIconTexture(i)
					if replaySavedSettings[15] == 1 then
						if replayTexture[i-1] == nil or select(4, replayTexture[i-1]:GetPoint()) > 40 then
							replayTexture[i]:SetPoint("TOPLEFT", 0, 0)
						else
							replayTexture[i]:SetPoint("TOPLEFT", select(4, replayTexture[i-1]:GetPoint()) - 40, 0)
						end
					else
						if replayTexture[i-1] == nil or select(4, replayTexture[i-1]:GetPoint()) < -40 then
							replayTexture[i]:SetPoint("TOPLEFT", 0, 0)
						else
							replayTexture[i]:SetPoint("TOPLEFT", select(4, replayTexture[i-1]:GetPoint()) + 40, 0)
						end
					end
					replayTexture[i]:Hide()
					replayTexture[i]:SetWidth(40)
					replayTexture[i]:SetHeight(40)
					if replaySavedSettings[16] == 1 then
						replayTexture[i]:SetTexCoord(0.06, 0.94, 0.06, 0.94)
					end
					replayRank[i] = NewLabel()
					replayRank[i]:SetPoint("CENTER", replayTexture[i], 0, 28)
					replayRank[i]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
					replayRank[i]:SetJustifyH("CENTER")
					replayRank[i]:SetText("|cff2e8b57PET")
					if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
						replayRank[i]:Hide()
					end
					replayTexture[i]:SetTexture(select(3, GetSpellInfo(spellID)))
					spellTable[i+1] = spellName
					timestampTable[i+1] = GetTime()
					spellTableMax = i + 1
				end
				local i = spellTableMax - 1
				if eventType == "SPELL_DAMAGE" and replaySavedSettings[33] ~= 0 then
					for i=spellTableMax,oldestIcon+1,-1 do
						if arg13 == spellTable[i] and replayTexture[i-1] ~= nil and replayDamage[i-1] == nil and replayFont[i-1] == nil then
							replayDamage[i-1] = NewLabel()
							replayDamage[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -25)
							replayDamage[i-1]:SetJustifyH("CENTER")
							if replaySavedSettings[15] == 1 and select(4, replayTexture[i-1]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i-1]:GetPoint()) > 0 then
								replayDamage[i-1]:Hide()
							end
							if clientMajorAbove2 and arg18 == 1 or not clientMajorAbove2 and arg17 == 1 then
								replayDamage[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -26)
								replayDamage[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 12)
								replayDamage[i-1]:SetText("|cffffff00"..arg15)
							elseif replaySavedSettings[33] ~= 2 then
								replayDamage[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
								replayDamage[i-1]:SetText("|cffffff00"..arg15)
							end
							break
						end
					end
				elseif eventType == "SPELL_MISSED" and arg15 ~= "ABSORB" then
					if replaySavedSettings[21] == 1 then
						for i=spellTableMax,oldestIcon+1,-1 do
							if replayTexture[i-1] ~= nil and select(3, GetSpellInfo(spellID)) == replayTexture[i-1]:GetTexture() and replayDamage[i-1] == nil and replayFont[i-1] == nil then
								replayFailTexture[i-1] = NewOverlayTexture()
								replayFailTexture[i-1]:SetPoint("CENTER", replayTexture[i-1])
								replayFailTexture[i-1]:SetWidth(35)
								replayFailTexture[i-1]:SetHeight(35)
								replayFailTexture[i-1]:SetTexture("Interface\\AddOns\\SpellReplay\\RedCross")
								replayFont[i-1] = NewLabel()
								replayFont[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -26)
								replayFont[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 8)
								replayFont[i-1]:SetJustifyH("CENTER")
								replayFont[i-1]:SetText("|cffffa500"..arg15)
								if replaySavedSettings[15] == 1 and select(4, replayTexture[i-1]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i-1]:GetPoint()) > 0 then
									replayFailTexture[i-1]:Hide()
									replayFont[i-1]:Hide()
								end
								break
							end
						end
					end
					if replaySavedSettings[23] == 1 then
						DEFAULT_CHAT_FRAME:AddMessage("|cffffa500"..arg13.." failed ("..arg15..")")
					end
					if replaySavedSettings[24] == 1 and displayToPartyTable ~= nil then
						for i,value in pairs(displayToPartyTable) do
							if arg13 == value then
								SendChatMessage(arg13.." failed ("..arg15..")", "PARTY")
								return
							end
						end
					end
				end
			end
			if (eventType == "SPELL_DAMAGE" or eventType == "SPELL_MISSED") and playerClass ~= "MAGE" then
				local spellName = GetSpellInfo(spellID)
				local i = spellTableMax
				if spellTableMax == 0 then
					replayTexture[0] = NewIconTexture(0)
					replayTexture[0]:SetPoint("TOPLEFT", 0, 0)
					replayTexture[0]:Hide()
					replayTexture[0]:SetWidth(40)
					replayTexture[0]:SetHeight(40)
					if replaySavedSettings[16] == 1 then
						replayTexture[0]:SetTexCoord(0.06, 0.94, 0.06, 0.94)
					end
					replayRank[0] = NewLabel()
					replayRank[0]:SetPoint("CENTER", replayTexture[0], 0, 28)
					replayRank[0]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
					replayRank[0]:SetJustifyH("CENTER")
					replayRank[0]:SetText("|cff2e8b57PET")
					if replaySavedSettings[15] == 1 and select(4, replayTexture[0]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[0]:GetPoint()) > 0 then
						replayRank[0]:Hide()
					end
					replayTexture[0]:SetTexture(select(3, GetSpellInfo(spellID)))
					spellTable[1] = spellName
					timestampTable[1] = GetTime()
					spellTableMax = 1
				else
					for i=spellTableMax,0,-1 do
						if replayTexture[i-1] ~= nil and select(3, GetSpellInfo(spellID)) == replayTexture[i-1]:GetTexture() and (GetTime() - timestampTable[i] < 1 or strfind(arg13, "Effect") and GetTime() - timestampTable[i] < 1.5) then
							break
						elseif replayTexture[i-1] == nil then
							local i = spellTableMax
							replayTexture[i] = NewIconTexture(i)
							if replaySavedSettings[15] == 1 then
								if replayTexture[i-1] == nil or select(4, replayTexture[i-1]:GetPoint()) > 40 then
									replayTexture[i]:SetPoint("TOPLEFT", 0, 0)
								else
									replayTexture[i]:SetPoint("TOPLEFT", select(4, replayTexture[i-1]:GetPoint()) - 40, 0)
								end
							else
								if replayTexture[i-1] == nil or select(4, replayTexture[i-1]:GetPoint()) < -40 then
									replayTexture[i]:SetPoint("TOPLEFT", 0, 0)
								else
									replayTexture[i]:SetPoint("TOPLEFT", select(4, replayTexture[i-1]:GetPoint()) + 40, 0)
								end
							end
							replayTexture[i]:Hide()
							replayTexture[i]:SetWidth(40)
							replayTexture[i]:SetHeight(40)
							if replaySavedSettings[16] == 1 then
								replayTexture[i]:SetTexCoord(0.06, 0.94, 0.06, 0.94)
							end
							replayRank[i] = NewLabel()
							replayRank[i]:SetPoint("CENTER", replayTexture[i], 0, 28)
							replayRank[i]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
							replayRank[i]:SetJustifyH("CENTER")
							replayRank[i]:SetText("|cff2e8b57PET")
							if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
								replayRank[i]:Hide()
							end
							replayTexture[i]:SetTexture(select(3, GetSpellInfo(spellID)))
							spellTable[i+1] = spellName
							timestampTable[i+1] = GetTime()
							spellTableMax = i + 1
							break
						end
					end
				end
				if eventType == "SPELL_DAMAGE" and replaySavedSettings[33] ~= 0 then
					for i=spellTableMax,oldestIcon+1,-1 do
						if arg13 == spellTable[i] and replayTexture[i-1] ~= nil and replayDamage[i-1] == nil and replayFont[i-1] == nil then
							replayDamage[i-1] = NewLabel()
							replayDamage[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -25)
							replayDamage[i-1]:SetJustifyH("CENTER")
							if replaySavedSettings[15] == 1 and select(4, replayTexture[i-1]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i-1]:GetPoint()) > 0 then
								replayDamage[i-1]:Hide()
							end
							if clientMajorAbove2 and arg18 == 1 or not clientMajorAbove2 and arg17 == 1 then
								replayDamage[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -26)
								replayDamage[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 12)
								replayDamage[i-1]:SetText("|cffffff00"..arg12)
							elseif replaySavedSettings[33] ~= 2 then
								replayDamage[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
								replayDamage[i-1]:SetText("|cffffff00"..arg12)
							end
							break
						end
					end
				elseif eventType == "SPELL_MISSED" and arg15 ~= "ABSORB" then
					if replaySavedSettings[21] == 1 then
						for i=spellTableMax,oldestIcon+1,-1 do
							if replayTexture[i-1] ~= nil and select(3, GetSpellInfo(spellID)) == replayTexture[i-1]:GetTexture() and replayDamage[i-1] == nil and replayFont[i-1] == nil then
								replayFailTexture[i-1] = NewOverlayTexture()
								replayFailTexture[i-1]:SetPoint("CENTER", replayTexture[i-1])
								replayFailTexture[i-1]:SetWidth(35)
								replayFailTexture[i-1]:SetHeight(35)
								replayFailTexture[i-1]:SetTexture("Interface\\AddOns\\SpellReplay\\RedCross")
								replayFont[i-1] = NewLabel()
								replayFont[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -26)
								replayFont[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 8)
								replayFont[i-1]:SetJustifyH("CENTER")
								replayFont[i-1]:SetText("|cffffa500"..arg15)
								if replaySavedSettings[15] == 1 and select(4, replayTexture[i-1]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i-1]:GetPoint()) > 0 then
									replayFailTexture[i-1]:Hide()
									replayFont[i-1]:Hide()
								end
								break
							end
						end
					end
					if replaySavedSettings[23] == 1 then
						DEFAULT_CHAT_FRAME:AddMessage("|cffffa500"..arg13.." failed ("..arg15..")")
					end
					if replaySavedSettings[24] == 1 and displayToPartyTable ~= nil and GetNumGroupMembers() > 0 and GetNumGroupMembers() <= 5 then
						for i,value in pairs(displayToPartyTable) do
							if arg13 == value then
								SendChatMessage(arg13.." failed ("..arg15..")", "PARTY")
								return
							end
						end
					end
				end
			end
		end
		if spellCaster == playerName and (((eventType == "RANGE_DAMAGE" or eventType == "RANGE_MISSED") and (replaySavedSettings[32] == 2 or replaySavedSettings[32] == 3)) or ((eventType == "SWING_DAMAGE" or eventType == "SWING_MISSED") and (replaySavedSettings[32] == 1 or replaySavedSettings[32] == 3))) then -- ranged/melee autos
			local spellName = ""
			if eventType == "RANGE_DAMAGE" or eventType == "RANGE_MISSED" then
				spellName = GetItemInfo(GetInventoryItemLink("player", 18))
			else
				spellName = GetItemInfo(GetInventoryItemLink("player", 16))
			end
			local i = spellTableMax
			if spellTableMax == 0 then
				replayTexture[0] = NewIconTexture(0)
				replayTexture[0]:SetPoint("TOPLEFT", 0, 0)
				replayTexture[0]:SetWidth(40)
				replayTexture[0]:SetHeight(40)
				if replaySavedSettings[16] == 1 then
					replayTexture[0]:SetTexCoord(0.06, 0.94, 0.06, 0.94)
				end
				spellTable[1] = spellName
				timestampTable[1] = GetTime()
				spellTableMax = 1
			elseif spellName ~= spellTable[spellTableMax] or spellName == spellTable[spellTableMax] then
				replayTexture[i] = NewIconTexture(i)
				if replaySavedSettings[15] == 1 then
					if replayTexture[i-1] == nil or select(4, replayTexture[i-1]:GetPoint()) > 40 then
						replayTexture[i]:SetPoint("TOPLEFT", 0, 0)
					else
						replayTexture[i]:SetPoint("TOPLEFT", select(4, replayTexture[i-1]:GetPoint()) - 40, 0)
					end
				else
					if replayTexture[i-1] == nil or select(4, replayTexture[i-1]:GetPoint()) < -40 then
						replayTexture[i]:SetPoint("TOPLEFT", 0, 0)
					else
						replayTexture[i]:SetPoint("TOPLEFT", select(4, replayTexture[i-1]:GetPoint()) + 40, 0)
					end
				end
				replayTexture[i]:SetWidth(40)
				replayTexture[i]:SetHeight(40)
				if replaySavedSettings[16] == 1 then
					replayTexture[i]:SetTexCoord(0.06, 0.94, 0.06, 0.94)
				end
				if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
					replayTexture[i]:Hide()
				end
				spellTable[i+1] = spellName
				timestampTable[i+1] = GetTime()
				spellTableMax = i + 1
			end
			if replayTexture[i] ~= nil then
				if eventType == "SWING_DAMAGE" or eventType == "SWING_MISSED" then
					if playerClass == "DRUID" and GetShapeshiftForm() == 3 then
						replayTexture[i]:SetTexture("Interface\\Icons\\Ability_Druid_CatFormAttack")
					elseif playerClass == "DRUID" and GetShapeshiftForm() == 1 then
						replayTexture[i]:SetTexture("Interface\\Icons\\Ability_Druid_Swipe")
					else
						replayTexture[i]:SetTexture(select(10, GetItemInfo(GetInventoryItemLink("player", 16))))
					end
				else
					replayTexture[i]:SetTexture(select(10, GetItemInfo(GetInventoryItemLink("player", 18))))
				end
			end
			if (eventType == "RANGE_MISSED" or eventType == "SWING_MISSED") and replaySavedSettings[21] == 1 and replaySavedSettings[22] == 1 and replayTexture[i] ~= nil then -- damages/misses on ranged/melee white hits
				replayFailTexture[i] = NewOverlayTexture()
				replayFailTexture[i]:SetPoint("CENTER", replayTexture[i])
				replayFailTexture[i]:SetWidth(35)
				replayFailTexture[i]:SetHeight(35)
				replayFailTexture[i]:SetTexture("Interface\\AddOns\\SpellReplay\\RedCross")
				replayFont[i] = NewLabel()
				replayFont[i]:SetPoint("CENTER", replayTexture[i], 0, -26)
				replayFont[i]:SetFont(LibSharedMedia:Fetch("font", systemFont), 8)
				replayFont[i]:SetJustifyH("CENTER")
				if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
					replayFailTexture[i]:Hide()
					replayFont[i]:Hide()
				end
				if eventType == "RANGE_MISSED" then
					replayFont[i]:SetText("|cffffa500"..arg15)
				else
					replayFont[i]:SetText("|cffffa500"..arg15)
				end
			elseif eventType == "SWING_DAMAGE" and arg15 ~= nil and replayDamage[i] == nil and replayTexture[i] ~= nil and replaySavedSettings[33] ~= 0 then
				replayDamage[i] = NewLabel()
				replayDamage[i]:SetPoint("CENTER", replayTexture[i], 0, -25)
				replayDamage[i]:SetJustifyH("CENTER")
				if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
					replayDamage[i]:Hide()
				end
				if clientMajorAbove2 and arg15 == 1 or not clientMajorAbove2 and arg14 == 1 then
					replayDamage[i]:SetPoint("CENTER", replayTexture[i], 0, -26)
					replayDamage[i]:SetFont(LibSharedMedia:Fetch("font", systemFont), 12)
					replayDamage[i]:SetText("|cffffffff"..arg15)
				elseif replaySavedSettings[33] ~= 2 then
					replayDamage[i]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
					replayDamage[i]:SetText("|cffffffff"..arg15)
				end
			elseif eventType == "RANGE_DAMAGE" and arg15 ~= nil and replayDamage[i] == nil and replayTexture[i] ~= nil and replaySavedSettings[33] ~= 0 then
				replayDamage[i] = NewLabel()
				replayDamage[i]:SetPoint("CENTER", replayTexture[i], 0, -25)
				replayDamage[i]:SetJustifyH("CENTER")
				if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
					replayDamage[i]:Hide()
				end
				local critical = arg21
				if critical == true then
					replayDamage[i]:SetPoint("CENTER", replayTexture[i], 0, -26)
					replayDamage[i]:SetFont(LibSharedMedia:Fetch("font", systemFont), 12)
					replayDamage[i]:SetText("|cffffffff"..arg15)
				elseif replaySavedSettings[33] ~= 2 then
					replayDamage[i]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
					replayDamage[i]:SetText("|cffffffff"..arg15)
				end
			end
		end
		if spellCaster == playerName and (eventType == "SPELL_DAMAGE" and replaySavedSettings[33] ~= 0 or eventType == "SPELL_HEAL" and replaySavedSettings[34] ~= 0) and spellID ~= 16666 and spellID ~= 33778 then -- damages/heals on spells
			local _spellName = arg13
			local _spellAmount = arg15
			local _spellCritical = arg21
			for i=spellTableMax,oldestIcon+1,-1 do
				if _spellName == spellTable[i] and replayTexture[i-1] ~= nil and replayDamage[i-1] == nil and replayFont[i-1] == nil and (_spellName ~= spellTable[i-1] or replayTexture[i-2] == nil or replayTexture[i-2] ~= nil and (replayDamage[i-2] ~= nil or replayFont[i-2] ~= nil)) then
					replayDamage[i-1] = NewLabel()
					replayDamage[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -25)
					replayDamage[i-1]:SetJustifyH("CENTER")
					if replaySavedSettings[15] == 1 and select(4, replayTexture[i-1]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i-1]:GetPoint()) > 0 then
						replayDamage[i-1]:Hide()
					end
					if eventType == "SPELL_DAMAGE" then
						if _spellCritical == true then
							replayDamage[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -26)
							replayDamage[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 12)
							replayDamage[i-1]:SetText("|cffffff00".._spellAmount)
						elseif replaySavedSettings[33] ~= 2 then
							replayDamage[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 10)
							replayDamage[i-1]:SetText("|cffffff00".._spellAmount)
						end
					else
						_spellCritical = arg18
						if _spellCritical == true then
							replayDamage[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -26)
							replayDamage[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 12)
							replayDamage[i-1]:SetText("|cff00b200+".._spellAmount)
						elseif replaySavedSettings[34] ~= 2 then
							replayDamage[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 10)
							replayDamage[i-1]:SetText("|cff00b200+".._spellAmount)
						end
					end
					break
				end
			end
		end
		if eventType == "SPELL_ENERGIZE" and spellCaster == playerName and arg13 == 0 and replaySavedSettings[35] == 1 then -- mana gains
			local i = spellTableMax
			if arg13 == spellTable[i] and replayDamage[i-1] == nil and replayTexture[i-1] ~= nil then
				replayDamage[i-1] = NewLabel()
				replayDamage[i-1]:SetPoint("CENTER", replayTexture[i-1], 0, -25)
				replayDamage[i-1]:SetJustifyH("CENTER")
				replayDamage[i-1]:SetFont(LibSharedMedia:Fetch("font", systemFont), 9)
				replayDamage[i-1]:SetText("|cff0080ff+"..arg12)
				if replaySavedSettings[15] == 1 and select(4, replayTexture[i-1]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i-1]:GetPoint()) > 0 then
					replayDamage[i-1]:Hide()
				end
			end
		end
		if arg15 == "REFLECT" and destName == playerName then -- Shield Reflect
			for i=spellTableMax,oldestIcon,-1 do
				if replayTexture[i] ~= nil and replayUpperTexture[i] == nil and select(3, GetSpellInfo(23920)) == replayTexture[i]:GetTexture() then
					replayUpperTexture[i] = NewArtworkTexture()
					replayUpperTexture[i]:SetPoint("CENTER", replayTexture[i], 0, 35)
					replayUpperTexture[i]:SetWidth(25)
					replayUpperTexture[i]:SetHeight(25)
					replayUpperTexture[i]:SetTexture(select(3, GetSpellInfo(arg12)))
					if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
						replayUpperTexture[i]:Hide()
					end
					break
				end
			end
		end
		if arg15 == "RESIST" and destName == playerName then -- Cloak of Shadows first resist
			for i=1,40 do
				local spellName = UnitBuff("player", i)
				if spellName == nil then
					break
				else
					if spellName == "Cloak of Shadows" then
						for i=spellTableMax,oldestIcon,-1 do
							if replayTexture[i] ~= nil and replayUpperTexture[i] == nil and select(3, GetSpellInfo("Cloak of Shadows")) == replayTexture[i]:GetTexture() then
								replayUpperTexture[i] = NewArtworkTexture()
								replayUpperTexture[i]:SetPoint("CENTER", replayTexture[i], 0, 35)
								replayUpperTexture[i]:SetWidth(25)
								replayUpperTexture[i]:SetHeight(25)
								replayUpperTexture[i]:SetTexture(select(3, GetSpellInfo(arg12)))
								if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
									replayUpperTexture[i]:Hide()
								end
								break
							end
						end
					end
				end
			end
		end
		if type(arg13) == "string" and strfind(arg13, "Poison", 1, true) then -- Poisons applied by Shiv
			local i = spellTableMax - 1
			if replayTexture[i] ~= nil and replayUpperTexture[i] == nil and select(3, GetSpellInfo(5940)) == replayTexture[i]:GetTexture() and GetTime() - timestampTable[spellTableMax] < 0.03 then
				if eventType == "SPELL_MISSED" and arg12 ~= "ABSORB" then
					replayUpperTexture[i] = NewArtworkTexture()
					replayUpperTexture[i]:SetPoint("CENTER", replayTexture[i], 0, 35)
					replayUpperTexture[i]:SetWidth(25)
					replayUpperTexture[i]:SetHeight(25)
					replayUpperTexture[i]:SetTexture(select(3, GetSpellInfo(arg12)))
					replayUpperFailTexture[i] = NewOverlayTexture()
					replayUpperFailTexture[i]:SetPoint("CENTER", replayTexture[i], 0, 35)
					replayUpperFailTexture[i]:SetWidth(22)
					replayUpperFailTexture[i]:SetHeight(22)
					replayUpperFailTexture[i]:SetTexture("Interface\\AddOns\\SpellReplay\\RedCross")
					if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
						replayUpperTexture[i]:Hide()
						replayUpperFailTexture[i]:Hide()
					end
				else
					replayUpperTexture[i] = NewArtworkTexture()
					replayUpperTexture[i]:SetPoint("CENTER", replayTexture[i], 0, 35)
					replayUpperTexture[i]:SetWidth(25)
					replayUpperTexture[i]:SetHeight(25)
					replayUpperTexture[i]:SetTexture(select(3, GetSpellInfo(arg12)))
					if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
						replayUpperTexture[i]:Hide()
					end
				end
			end
		elseif replaySavedSettings[21] == 1 and eventType == "SPELL_MISSED" and spellCaster == playerName and arg15 ~= "ABSORB" then -- Other missed spells
			if replaySavedSettings[22] == 1 and (spellID ~= 64382 or arg15 ~= "IMMUNE" and spellID == 64382) then -- not Shattering Throw immunes (WotLK)
				for i=spellTableMax,oldestIcon,-1 do
					if replayTexture[i] ~= nil and replayFont[i] == nil and select(3, GetSpellInfo(spellID)) == replayTexture[i]:GetTexture() and (GetTime() - timestampTable[i+1] < 1.5 or strfind(tostring(arg13), "Effect") and GetTime() - timestampTable[i+1] < 1.5) then
						replayFailTexture[i] = NewOverlayTexture()
						replayFailTexture[i]:SetPoint("CENTER", replayTexture[i])
						replayFailTexture[i]:SetWidth(35)
						replayFailTexture[i]:SetHeight(35)
						replayFailTexture[i]:SetTexture("Interface\\AddOns\\SpellReplay\\RedCross")
						replayFont[i] = NewLabel()
						replayFont[i]:SetPoint("CENTER", replayTexture[i], 0, -26)
						replayFont[i]:SetFont(LibSharedMedia:Fetch("font", systemFont), 8)
						replayFont[i]:SetJustifyH("CENTER")
						replayFont[i]:SetText("|cffffa500"..arg15)
						if replaySavedSettings[15] == 1 and select(4, replayTexture[i]:GetPoint()) < 0 or replaySavedSettings[15] == 2 and select(4, replayTexture[i]:GetPoint()) > 0 then
							replayFailTexture[i]:Hide()
							replayFont[i]:Hide()
						end
						break
					end
				end
			end
			if replaySavedSettings[23] == 1 then
				DEFAULT_CHAT_FRAME:AddMessage("|cffffa500"..arg13.." failed ("..arg15..")") -- chat frame message for failed spells
			end
			if replaySavedSettings[24] == 1 and displayToPartyTable ~= nil and GetNumGroupMembers() > 0 and GetNumGroupMembers() <= 5 then
				for i,value in pairs(displayToPartyTable) do
					if arg13 == value then
						SendChatMessage(arg13.." failed ("..arg15..")", "PARTY") -- /party message for all the failed spells on displayToPartyTable
						return
					end
				end
			end
		end
	end
end)



ReplayUpdateFrame:SetScript("OnUpdate", function(self, elapsed)
	local top = spellTableMax - 1
	local topTexture = replayTexture[top]
	if topTexture == nil then
		self:Hide()
		return
	end
	local direction = replaySavedSettings[15]
	if direction == 1 then
		endPos = replaySavedSettings[20] * 40
		if select(4, topTexture:GetPoint()) < 0 then
			movSpeed = replaySavedSettings[17]
		elseif UnitChannelInfo("player") or UnitCastingInfo("player") then
			movSpeed = replaySavedSettings[19]
		else
			movSpeed = replaySavedSettings[18]
		end
	else
		endPos = -replaySavedSettings[20] * 40
		if select(4, topTexture:GetPoint()) > 0 then
			movSpeed = -replaySavedSettings[17]
		elseif UnitChannelInfo("player") or UnitCastingInfo("player") then
			movSpeed = -replaySavedSettings[19]
		else
			movSpeed = -replaySavedSettings[18]
		end
	end
	for i=top,0,-1 do
		local texture = replayTexture[i]
		if texture == nil then
			break
		end
		local x = select(4, texture:GetPoint())
		if not texture:IsShown() and (direction == 1 and x > 0 or direction == 2 and x < 0) then
			texture:Show()
			if replayRank[i] ~= nil then
				replayRank[i]:Show()
			end
			if replayDamage[i] ~= nil then
				replayDamage[i]:Show()
			end
			if replayFont[i] ~= nil then
				replayFont[i]:Show()
			end
			if replayFailTexture[i] ~= nil then
				replayFailTexture[i]:Show()
			end
			if replayUpperTexture[i] ~= nil then
				replayUpperTexture[i]:Show()
			end
			if replayUpperFailTexture[i] ~= nil then
				replayUpperFailTexture[i]:Show()
			end
		elseif direction == 1 and x < endPos - 20 or direction == 2 and x > endPos + 20 then
			texture:SetPoint("TOPLEFT", x + movSpeed * elapsed, 0)
		elseif direction == 1 and x < endPos or direction == 2 and x > endPos then
			x = x + movSpeed * elapsed
			texture:SetPoint("TOPLEFT", x, 0)
			local alpha = abs(endPos - x) / 20
			texture:SetAlpha(alpha)
			if replayRank[i] ~= nil then
				replayRank[i]:SetAlpha(alpha)
			end
			if replayDamage[i] ~= nil then
				replayDamage[i]:SetAlpha(alpha)
			end
			if replayFont[i] ~= nil then
				replayFont[i]:SetAlpha(alpha)
			end
			if replayFailTexture[i] ~= nil then
				replayFailTexture[i]:SetAlpha(alpha)
			end
			if replayUpperTexture[i] ~= nil then
				replayUpperTexture[i]:SetAlpha(alpha)
			end
			if replayUpperFailTexture[i] ~= nil then
				replayUpperFailTexture[i]:SetAlpha(alpha)
			end
		else
			ReleaseIcon(i)
		end
	end
end)
