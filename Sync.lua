local _, ns = ...
local S = ns.Skin

-- Passive guild/party spot sharing + compact text Export/Import dialog.
-- Opt-in (db.shareSpots = false by default), rate-limited, and never uses
-- UISpecialFrames (taint-safe in Gamepad Mode).

local PREFIX = "GLABELS1"
local SEND_COOLDOWN = 3
local CAT_TO_CODE = { herb = "h", ore = "o", fish = "f", treasure = "t" }
local CODE_TO_CAT = { h = "herb", o = "ore", f = "fish", t = "treasure" }

local lastSendTime = 0
local recentSent = {}
ns.syncReceived = 0

-- 1.15.4: limits on what other players can send us.
local PER_SENDER = 20        -- messages per sender ...
local PER_WINDOW = 60        -- ... per this many seconds
local SESSION_CAP = 1000     -- new shared spots accepted per session
local STORE_CAP = 20000      -- no shared spots once this many are saved
local senders = {}           -- sender -> { start, count }
local storedCount            -- spots saved (all of them, recounted every minute)
local storedAt = 0
local redrawPending = false

local function CountStored()
  local n = 0
  for _, cells in pairs(ns.db.spots or {}) do
    for _, list in pairs(cells) do n = n + #list end
  end
  return n
end

local function AllowSender(sender, now)
  local key = type(sender) == "string" and sender or "?"
  local entry = senders[key]
  if not entry or now - entry.start >= PER_WINDOW then
    -- forget old senders so this table never grows without end
    for k, e in pairs(senders) do
      if now - e.start >= PER_WINDOW then senders[k] = nil end
    end
    entry = { start = now, count = 0 }
    senders[key] = entry
  end
  entry.count = entry.count + 1
  return entry.count <= PER_SENDER
end

-- One redraw for a burst of shared spots, not one per message.
local function RedrawSoon()
  if redrawPending then return end
  redrawPending = true
  local function Go()
    redrawPending = false
    if ns.OnSpotsChanged then ns.OnSpotsChanged() end
    if ns.OnSettingsChanged then ns.OnSettingsChanged() end
  end
  if C_Timer and C_Timer.After then C_Timer.After(2, Go) else Go() end
end

local function SendAddon(prefix, msg, channel)
  if C_ChatInfo and C_ChatInfo.SendAddonMessage then
    pcall(C_ChatInfo.SendAddonMessage, prefix, msg, channel)
  elseif SendAddonMessage then
    pcall(SendAddonMessage, prefix, msg, channel)
  end
end

local function IsOwnSender(sender)
  if type(sender) ~= "string" then return false end
  local me = UnitName and UnitName("player")
  if type(me) ~= "string" or me == "" then return false end
  local short = sender:match("^([^%-]+)") or sender
  return short == me
end

-- Core.lua: called when a brand-new spot is learned locally (never when fromSync).
function ns.OnSyncNewSpot(continent, x, y, name, category, cave)
  if not (ns.db and ns.db.shareSpots) then return end
  if InCombatLockdown and InCombatLockdown() == true then return end
  local code = CAT_TO_CODE[category]
  if not code or type(continent) ~= "number" or type(x) ~= "number" or type(y) ~= "number" then return end
  if type(name) ~= "string" or name == "" or #name > 80 or name:find("[|;\r\n]") then return end

  local now = GetTime and GetTime() or 0
  if now - lastSendTime < SEND_COOLDOWN then return end
  local dedupKey = string.format("%d:%.0f:%.0f:%s:%s", continent, x / 10, y / 10, code, name)
  if recentSent[dedupKey] and (now - recentSent[dedupKey]) < 300 then return end
  recentSent[dedupKey] = now
  lastSendTime = now

  local msg = string.format("S|%d|%.1f|%.1f|%s|%d|%s", continent, x, y, code, cave and 1 or 0, name)
  if IsInGroup and IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then
    SendAddon(PREFIX, msg, "INSTANCE_CHAT")
  elseif IsInGroup and IsInGroup() then
    SendAddon(PREFIX, msg, IsInRaid and IsInRaid() and "RAID" or "PARTY")
  end
  if IsInGuild and IsInGuild() then
    SendAddon(PREFIX, msg, "GUILD")
  end
end

-- Only from people you're with right now. The game itself vouches for the
-- channel: party, raid and guild messages can't come from anyone else. A
-- whisper, a custom channel or say can come from any stranger, so those are
-- never read.
local GROUP = { PARTY = true, RAID = true, INSTANCE_CHAT = true }

local function Short(name)
  return (name:match("^([^%-]+)") or name):lower()
end

local function InMyGroup(sender)
  if not IsInGroup then return false end
  if not (IsInGroup() or (LE_PARTY_CATEGORY_INSTANCE and IsInGroup(LE_PARTY_CATEGORY_INSTANCE))) then return false end
  local raid = IsInRaid and IsInRaid()
  local want = Short(sender)
  for i = 1, raid and 40 or 4 do
    local unit = (raid and "raid" or "party") .. i
    if UnitExists and UnitExists(unit) then
      local name = UnitName(unit)
      -- a name the game hides from addons: the channel is proof enough
      if not ns.Readable(name) or Short(name) == want then return true end
    end
  end
  return false
end

local function Trusted(channel, sender)
  if not ns.Readable(channel) then return false end
  if GROUP[channel] then return InMyGroup(sender) end
  return channel == "GUILD" and IsInGuild ~= nil and IsInGuild() and true or false
end

local function HandleIncoming(msg, sender, channel)
  if not (ns.db and ns.db.shareSpots) then return end
  if not (ns.Readable and ns.Readable(msg) and ns.Readable(sender)) then return end
  if not Trusted(channel, sender) then return end
  if IsOwnSender(sender) then return end
  if type(msg) ~= "string" or #msg > 255 then return end
  local now = GetTime and GetTime() or 0
  if not AllowSender(sender, now) then return end
  if ns.syncReceived >= SESSION_CAP then return end
  local tag, cStr, xStr, yStr, code, caveStr, name = msg:match("^(%u)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|(.+)$")
  if tag ~= "S" then return end
  local continent, x, y = tonumber(cStr), tonumber(xStr), tonumber(yStr)
  local category = CODE_TO_CAT[code]
  if not continent or not x or not y or not category then return end
  if not ns.ValidSpot(continent, x, y) then return end
  if caveStr ~= "0" and caveStr ~= "1" then return end
  if #name == 0 or #name > 80 or name:find("[%c|;]") then return end
  local canon = ns.Canon and ns.Canon(name) or name
  if not ns.NODES[canon] and not ns.db.learned[canon] then
    -- Only accept known nodes or already learned names from peers.
    return
  end
  if not storedCount or now - storedAt > 60 then
    storedCount, storedAt = CountStored(), now
  end
  if storedCount >= STORE_CAP then return end
  local cave = (caveStr == "1") and true or nil
  ns.bulkImport = true -- no redraw per spot (see RedrawSoon)
  local from = (sender:match("^([^%-]+)") or sender):gsub("[%c|]", ""):sub(1, 40)
  if from == "" then from = "another player" end
  local ok, _, isNew = pcall(ns.AddSighting, continent, x, y, canon, category, false, cave, true, from)
  ns.bulkImport = nil
  if ok and isNew then
    ns.syncReceived = ns.syncReceived + 1
    storedCount = storedCount + 1
    RedrawSoon()
  end
end

local events = CreateFrame("Frame")
events:RegisterEvent("PLAYER_LOGIN")
events:RegisterEvent("CHAT_MSG_ADDON")
events:SetScript("OnEvent", function(_, event, arg1, arg2, channel, arg4)
  if event == "PLAYER_LOGIN" then
    if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then
      pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX)
    elseif RegisterAddonMessagePrefix then
      pcall(RegisterAddonMessagePrefix, PREFIX)
    end
  elseif event == "CHAT_MSG_ADDON" and arg1 == PREFIX then
    pcall(HandleIncoming, arg2, arg4, channel)
  end
end)

---------------------------------------------------------------------------
-- Compact Export / Import (GL1 format)
---------------------------------------------------------------------------

local function SpotInZone(continent, mapID, x, y)
  if not (C_Map and C_Map.GetMapPosFromWorldPos and CreateVector2D and mapID) then return true end
  local ok, _, pos = pcall(C_Map.GetMapPosFromWorldPos, continent, CreateVector2D(x, y), mapID)
  if not ok or not pos then return false end
  local mx, my = pos:GetXY()
  return mx >= 0 and mx <= 1 and my >= 0 and my <= 1
end

function ns.ExportSpots(zoneOnly)
  local db = ns.db
  if not db or not db.spots then return "GL1:", 0 end
  local filterCont, filterMap
  if zoneOnly then
    filterCont = ns.PlayerWorldPos and ns.PlayerWorldPos()
    filterMap = ns.ZoneMap and ns.ZoneMap()
    if not filterCont or not filterMap then return "GL1:", 0 end
  end
  local out = { "GL1:" }
  local count = 0
  for continent, cells in pairs(db.spots) do
    if not filterCont or continent == filterCont then
      for _, list in pairs(cells) do
        for _, spot in ipairs(list) do
          local code = CAT_TO_CODE[spot.c]
          if code and (not filterMap or SpotInZone(continent, filterMap, spot.x, spot.y)) then
            local names = {}
            for name in pairs(spot.n or {}) do
              if type(name) == "string" and name ~= "" and not name:find("[|,;\r\n]") then
                names[#names + 1] = name
              end
            end
            if #names > 0 then
              table.sort(names)
              count = count + 1
              out[#out + 1] = string.format("%d,%.1f,%.1f,%s,%d,%s",
                continent, spot.x, spot.y, code, spot.cave and 1 or 0, table.concat(names, "|"))
            end
          end
        end
      end
    end
  end
  if count == 0 then return "GL1:", 0 end
  return "GL1:" .. table.concat(out, ";", 2), count
end

function ns.ImportSpots(raw)
  if type(raw) ~= "string" then return 0, 0, 0 end
  local body = raw:gsub("^%s+", ""):gsub("%s+$", "")
  if body:sub(1, 4) ~= "GL1:" then return 0, 0, 1 end
  body = body:sub(5)
  if body == "" then return 0, 0, 0 end

  local added, existing, invalid = 0, 0, 0
  ns.bulkImport = true
  local ok, err = pcall(function()
    for entry in body:gmatch("[^;]+") do
      local cStr, xStr, yStr, code, caveStr, nameList = entry:match("^([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),(.+)$")
      local continent, x, y = tonumber(cStr), tonumber(xStr), tonumber(yStr)
      local category = CODE_TO_CAT[code]
      if continent and x and y and category and nameList and ns.ValidSpot(continent, x, y) then
        local cave = (caveStr == "1") and true or nil
        local spotAdded = false
        for rawName in nameList:gmatch("[^|]+") do
          if #rawName > 0 and #rawName <= 80 and not rawName:find("[%c]") then
            local name = ns.Canon and ns.Canon(rawName) or rawName
            if not ns.NODES[name] and not ns.db.learned[name] then
              ns.db.learned[name] = category
            end
            local _, isNew = ns.AddSighting(continent, x, y, name, category, false, cave, true)
            if isNew then spotAdded = true end
          end
        end
        if spotAdded then added = added + 1 else existing = existing + 1 end
      else
        invalid = invalid + 1
      end
    end
  end)
  ns.bulkImport = nil
  if not ok then ns.Print("Import stopped: " .. tostring(err)) end
  if ns.OnSpotsChanged then ns.OnSpotsChanged() end
  return added, existing, invalid
end

---------------------------------------------------------------------------
-- Wooden Export / Import Dialog (no UISpecialFrames)
---------------------------------------------------------------------------

local dialog

local function BuildDialog()
  local ok, f = pcall(CreateFrame, "Frame", "GatherLabelsSyncDialog", UIParent, "BackdropTemplate")
  if not ok or not f then f = CreateFrame("Frame", "GatherLabelsSyncDialog", UIParent) end
  f:SetSize(460, 320)
  f:SetPoint("CENTER", UIParent, "CENTER", 0, 20)
  f:SetFrameStrata("FULLSCREEN_DIALOG")
  f:SetToplevel(true)
  f:SetClampedToScreen(true)
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", f.StopMovingOrSizing)
  S.Plate(f)

  local title = S.Label(f, "Import & Export Spots", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", 16, -14)
  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetSize(24, 24)
  close:SetPoint("TOPRIGHT", -4, -4)
  close:SetScript("OnClick", function() f:Hide() end)

  local help = S.Help(f, "Copy a GL1 string to back up or share spots, or paste one below and click Import.", 428)
  help:SetPoint("TOPLEFT", 16, -38)

  local box = S.Box(f)
  box:SetPoint("TOPLEFT", 14, -68)
  box:SetPoint("BOTTOMRIGHT", -14, 54)

  local scroll = CreateFrame("ScrollFrame", "GatherLabelsSyncScroll", box, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", 8, -8)
  scroll:SetPoint("BOTTOMRIGHT", -28, 8)

  local edit = CreateFrame("EditBox", nil, scroll)
  edit:SetMultiLine(true)
  edit:SetAutoFocus(false)
  edit:SetFontObject("ChatFontNormal")
  edit:SetWidth(388)
  edit:SetMaxLetters(0)
  edit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  scroll:SetScrollChild(edit)
  f.edit = edit

  box:EnableMouse(true)
  box:SetScript("OnMouseDown", function() edit:SetFocus() end)

  f.status = S.Help(f, "", 430)
  f.status:SetPoint("BOTTOMLEFT", 16, 36)

  local expZone = S.Button(f, "Export zone", 100, "Export zone", "Export saved spots in your current zone.")
  expZone:SetPoint("BOTTOMLEFT", 14, 10)
  expZone:SetScript("OnClick", function()
    local str, n = ns.ExportSpots(true)
    edit:SetText(str)
    edit:HighlightText()
    edit:SetFocus()
    f.status:SetText(string.format("Exported |cffffffff%d|r spots from this zone. Press Ctrl+C to copy.", n))
  end)

  local expAll = S.Button(f, "Export all", 96, "Export all", "Export every saved spot on your account.")
  expAll:SetPoint("LEFT", expZone, "RIGHT", 6, 0)
  expAll:SetScript("OnClick", function()
    local str, n = ns.ExportSpots(false)
    edit:SetText(str)
    edit:HighlightText()
    edit:SetFocus()
    f.status:SetText(string.format("Exported |cffffffff%d|r total spots. Press Ctrl+C to copy.", n))
  end)

  local impBtn = S.Button(f, "Import", 90, "Import", "Merge pasted GL1 spots into your saved spots (duplicates are skipped).")
  impBtn:SetPoint("LEFT", expAll, "RIGHT", 6, 0)
  impBtn:SetScript("OnClick", function()
    local added, existing, invalid = ns.ImportSpots(edit:GetText())
    if invalid > 0 and added == 0 and existing == 0 then
      f.status:SetText("|cffff6060Invalid format. Expected a string starting with GL1:|r")
    else
      f.status:SetText(string.format("Imported |cff40e040%d|r new spots (%d already saved).", added, existing))
      ns.Print(string.format("Imported %d new spots (%d already saved).", added, existing))
    end
  end)

  local doneBtn = S.Button(f, CLOSE or "Close", 74)
  doneBtn:SetPoint("BOTTOMRIGHT", -14, 10)
  doneBtn:SetScript("OnClick", function() f:Hide() end)

  if S.CloseOnEscape then S.CloseOnEscape(f) end
  f:Hide()
  dialog = f
  return f
end

function ns.ShowSyncDialog(mode)
  local f = dialog or BuildDialog()
  f:Show()
  if mode == "export" then
    local str, n = ns.ExportSpots(true)
    f.edit:SetText(str)
    f.edit:HighlightText()
    f.edit:SetFocus()
    f.status:SetText(string.format("Exported |cffffffff%d|r spots from this zone. Press Ctrl+C to copy.", n))
  else
    f.edit:SetText("")
    f.edit:SetFocus()
    f.status:SetText("Paste a GL1 string to import, or click Export zone / Export all.")
  end
end
