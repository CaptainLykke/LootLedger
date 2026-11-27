-- LootLedger 0.4.0 - WotLK 3.3.5a
-- Loot master tool: track loot, call MS/OS via raid warning, collect /roll,
-- announce the winner. Guild/core members winning a roll go to Loot Council.

local ADDON = "LootLedger"
local db
local ROWS, ROWH = 9, 22
-- tab: "log" | "player"; log nav: state.day > state.zone; player nav: state.player
local state = { tab = "log" }
local lastBoss = "Unknown"
local seenCount = {}            -- runtime only: items already captured per corpse
local roll                      -- active round {e=, mode=, rolls={}, allowed=}
local trade = {}
local guildSet = {}
local f, menuFrame
local list = {}
local refresh
local PREFIX = "|cff33ff99LootLedger|r: "

local function msg(t) DEFAULT_CHAT_FRAME:AddMessage(PREFIX .. t) end
local function me() return UnitName("player") end
local function mainOf(n) return db.alts[n] or n end
local function itemId(link) return link and tonumber(link:match("item:(%d+)")) end
local LINK_PAT = "|c%x+|Hitem:[^|]+|h%[[^%]]-%]|h|r"

-- Turn localized global chat strings into Lua patterns
local function toPattern(s)
  s = s:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
  s = s:gsub("%%s", "(.+)")
  s = s:gsub("%%d", "(%%d+)")
  return "^" .. s .. "$"
end
local PAT_OTHER = toPattern(LOOT_ITEM)             -- name, link
local PAT_ROLL  = toPattern(RANDOM_ROLL_RESULT)    -- name, roll, min, max

---------------------------------------------------------------------
-- Group / guild helpers
---------------------------------------------------------------------
local function lootMasterName()
  local method, pidx, ridx = GetLootMethod()
  if method ~= "master" then return nil end
  if ridx and ridx > 0 then return (GetRaidRosterInfo(ridx)) end
  if pidx == 0 then return me() end
  if pidx then return UnitName("party" .. pidx) end
end

local function inGroup() return GetNumRaidMembers() > 0 or GetNumPartyMembers() > 0 end

local function groupChan()
  if GetNumRaidMembers() > 0 then return "RAID" end
  if GetNumPartyMembers() > 0 then return "PARTY" end
  return "SAY"
end

local function warnChan()
  if GetNumRaidMembers() > 0 and (IsRaidLeader() or IsRaidOfficer()) then return "RAID_WARNING" end
  return groupChan()
end

local function raidNames()
  local t = {}
  local n = GetNumRaidMembers()
  if n > 0 then
    for i = 1, n do
      local nm = GetRaidRosterInfo(i)
      if nm then tinsert(t, nm) end
    end
  else
    tinsert(t, me())
    for i = 1, GetNumPartyMembers() do
      local nm = UnitName("party" .. i)
      if nm then tinsert(t, nm) end
    end
  end
  table.sort(t)
  return t
end

local function updateGuild()
  wipe(guildSet)
  if not IsInGuild() then return end
  local total = GetNumGuildMembers(true) or 0
  for i = 1, total do
    local n = GetGuildRosterInfo(i)
    if n then guildSet[n] = true end
  end
end

local function isGuildChar(name)
  if guildSet[name] then return true end
  local mine = GetGuildInfo("player")
  if not mine then return false end
  if name == me() then return true end
  for i = 1, GetNumRaidMembers() do
    local u = "raid" .. i
    if UnitName(u) == name then return GetGuildInfo(u) == mine end
  end
  for i = 1, GetNumPartyMembers() do
    local u = "party" .. i
    if UnitName(u) == name then return GetGuildInfo(u) == mine end
  end
  return false
end

-- "core" (manually marked), "guild" (char, its main or one of its alts is in
-- the guild) or nil (guest). Core/guild winners go to Loot Council.
local function eligibleKind(name)
  local main = mainOf(name)
  if db.core[main] then return "core" end
  if isGuildChar(name) then return "guild" end
  if main ~= name and isGuildChar(main) then return "guild" end
  for alt, m in pairs(db.alts) do
    if m == main and isGuildChar(alt) then return "guild" end
  end
  return nil
end

local function kindText(kind)
  if kind == "core" then return "|cff40c0ffCore|r" end
  if kind == "guild" then return "|cff40ff40Guild|r" end
  return "|cff999999Guest|r"
end

---------------------------------------------------------------------
-- Alts / core members
---------------------------------------------------------------------
local function setAlt(alt, main)
  main = mainOf(main)
  if alt == main then return end
  db.alts[alt] = main
  for a, m in pairs(db.alts) do if m == alt then db.alts[a] = main end end
  if db.core[alt] then db.core[main] = true; db.core[alt] = nil end
  msg(alt .. " is now counted as an alt of " .. main .. ".")
end

local function toggleCore(name)
  local main = mainOf(name)
  db.core[main] = (not db.core[main]) or nil
  msg(main .. (db.core[main] and " is now a core member (Loot Council eligible)." or " is no longer a core member."))
end

local function altsOf(main)
  local t = {}
  for a, m in pairs(db.alts) do if m == main then tinsert(t, a) end end
  table.sort(t)
  return t
end

---------------------------------------------------------------------
-- Data
---------------------------------------------------------------------
local function addEntry(link, boss, zone)
  local now = time()
  local _, _, q = GetItemInfo(link)
  local e = {
    link = link, id = itemId(link), q = q or 0,
    boss = boss or lastBoss, zone = zone or GetRealZoneText() or "?",
    t = now, day = date("%Y-%m-%d", now), state = "open",
  }
  tinsert(db.entries, e)
  state.sel = e
  return e
end

-- guest = true: pug / non-guild player. Guest items show in the log only, not in
-- the Players tab. nil = decide now from guild / core status.
local function assign(e, name, guest)
  e.who = name
  e.outcome = nil
  if guest == nil then guest = (eligibleKind(name) == nil) end
  e.guest = guest or nil
  e.state = "assigned"
  e.posts = nil
  if roll and roll.e == e then roll = nil end
  if state.councilActive == e then state.councilActive = nil end
end

-- Item did not go to a player: "DE" (disenchanted), "Vendor" (sold), "BoE" (kept / bank)
local function setOutcome(e, outcome)
  e.who = nil
  e.guest = nil
  e.outcome = outcome
  e.state = "assigned"
  e.posts = nil
  if roll and roll.e == e then roll = nil end
  if state.councilActive == e then state.councilActive = nil end
end

local function resetEntry(e)
  if roll and roll.e == e then roll = nil end
  e.state = "open"; e.who = nil; e.outcome = nil; e.guest = nil; e.posts = nil
end

local function deleteEntry(e)
  for i, x in ipairs(db.entries) do
    if x == e then tremove(db.entries, i) break end
  end
  if roll and roll.e == e then roll = nil end
  if state.sel == e then state.sel = nil end
  if state.councilActive == e then state.councilActive = nil end
end

local function is25man()
  local _, itype, _, _, maxp = GetInstanceInfo()
  if itype ~= "raid" then return false end
  -- 3.3.5 difficulty index: 1 = 10 normal, 2 = 25 normal, 3 = 10 heroic, 4 = 25 heroic
  if GetInstanceDifficulty then
    local d = GetInstanceDifficulty()
    return d == 2 or d == 4
  end
  return maxp == 25
end

---------------------------------------------------------------------
-- Capture loot (only items that land with the loot master)
---------------------------------------------------------------------
local function onLootOpened()
  if not db.on then return end
  if inGroup() and lootMasterName() ~= me() then return end   -- only the loot master tracks
  if db.scope == "25" and not is25man() then return end
  local n = GetNumLootItems()
  if n == 0 then return end
  local guid = UnitGUID("target") or UnitGUID("mouseover")
  local name = UnitName("target") or UnitName("mouseover")
  if not guid then guid = "?" .. (name or "") .. math.floor(GetTime() / 300) end
  if name then lastBoss = name end
  local run, added = {}, nil
  for slot = 1, n do
    if LootSlotIsItem(slot) then
      local link = GetLootSlotLink(slot)
      local _, _, _, q = GetLootSlotInfo(slot)
      local id = itemId(link)
      if link and id and (q or 0) >= db.minq then
        local key = guid .. ":" .. id
        run[key] = (run[key] or 0) + 1
        if run[key] > (seenCount[key] or 0) then added = addEntry(link, lastBoss) end
      end
    end
  end
  for key, c in pairs(run) do
    if c > (seenCount[key] or 0) then seenCount[key] = c end
  end
  if added then
    state.tab = "log"; state.day = added.day; state.zone = added.zone
  end
  refresh()
end

-- A tracked item went straight from the loot master to a player -> assign
local function onChatLoot(text)
  local who, link = text:match(PAT_OTHER)
  if not who or not link or who == me() then return end
  local id = itemId(link)
  if not id then return end
  for i = #db.entries, 1, -1 do
    local e = db.entries[i]
    if e.id == id and e.state ~= "assigned" then
      assign(e, who)
      refresh()
      return
    end
  end
end

---------------------------------------------------------------------
-- Call MS/OS, collect rolls, evaluate
---------------------------------------------------------------------
local function cancelRoll()
  if roll then
    roll.e.state = "open"
    roll = nil
  end
end

local function startRoll(e, mode)
  if roll and roll.e ~= e then cancelRoll() end
  if IsInGuild() then GuildRoster() end
  roll = { e = e, mode = mode, rolls = {} }
  e.mode = mode
  e.state = "rolling"
  e.who = nil
  e.best = nil
  SendChatMessage(e.link .. " - " .. (mode == "MS" and "MS (Main Spec)" or "OS (Off Spec)") .. " - please /roll", warnChan())
  state.sel = e
  refresh()
end

local function sortedRolls()
  local t = {}
  if roll then
    for n, v in pairs(roll.rolls) do tinsert(t, { n = n, v = v }) end
    table.sort(t, function(a, b)
      if a.v ~= b.v then return a.v > b.v end
      return a.n < b.n
    end)
  end
  return t
end

local function endRoll(e)
  if not roll or roll.e ~= e then msg("No round is running for this item.") return end
  local t = sortedRolls()
  if #t == 0 then msg("No rolls yet.") return end
  local best = t[1].v
  local names = {}
  for _, r in ipairs(t) do if r.v == best then tinsert(names, r.n) end end
  if #names > 1 then
    roll.allowed = {}
    for _, n in ipairs(names) do roll.allowed[n] = true end
    roll.rolls = {}
    SendChatMessage("Tie (" .. best .. ") for " .. e.link .. ": " .. table.concat(names, ", ") .. " - please /roll again", groupChan())
    refresh()
    return
  end
  local winner, mode = names[1], roll.mode
  roll = nil
  e.best = best
  if eligibleKind(winner) then
    e.state = "council"
    e.who = nil
    e.posts = {}
    state.councilActive = e
    SendChatMessage(e.link .. " (" .. mode .. ") goes to the Loot Council.", groupChan())
  else
    assign(e, winner, true)   -- not guild / core -> guest
    SendChatMessage(e.link .. " (" .. mode .. ") goes to " .. winner .. " (" .. best .. ")", groupChan())
  end
  refresh()
end

local function onSystem(text)
  if not roll then return end
  local who, r, mn, mx = text:match(PAT_ROLL)
  if not who or mn ~= "1" or mx ~= "100" then return end
  if roll.rolls[who] then return end
  if roll.allowed and not roll.allowed[who] then return end
  roll.rolls[who] = tonumber(r)
  refresh()
end

---------------------------------------------------------------------
-- Loot Council: items players post in chat
---------------------------------------------------------------------
local function onChatPost(text, sender)
  local e = state.councilActive
  if not e or e.state ~= "council" or not sender then return end
  local links = {}
  for l in text:gmatch(LINK_PAT) do
    if #links < 3 then tinsert(links, l) end
  end
  if #links == 0 then return end
  e.posts = e.posts or {}
  e.posts[sender] = links
  refresh()
end

local function callCouncil(e)
  state.councilActive = e
  e.posts = e.posts or {}
  SendChatMessage("Loot Council for " .. e.link .. ": if you need it, post your current item in chat now.", groupChan())
  refresh()
end

---------------------------------------------------------------------
-- Trade: item handed from the loot master to the recipient -> assign
---------------------------------------------------------------------
local function onTradeComplete()
  if not trade.items or not trade.target then return end
  for _, link in ipairs(trade.items) do
    local id = itemId(link)
    for i = #db.entries, 1, -1 do
      local e = db.entries[i]
      if e.id == id and e.state ~= "assigned" then
        assign(e, trade.target)
        msg(e.link .. " -> " .. trade.target .. " (trade)")
        break
      end
    end
  end
  trade.items = nil
  refresh()
end

---------------------------------------------------------------------
-- Navigation helpers
---------------------------------------------------------------------
local function resetScroll()
  if not f then return end
  f.scroll.offset = 0
  local bar = _G["LootLedgerScrollScrollBar"]
  if bar then bar:SetValue(0) end
end

local function nav(fn)
  fn()
  resetScroll()
  refresh()
end

local function openPlayer(main)
  nav(function() state.tab = "player"; state.player = main end)
end

---------------------------------------------------------------------
-- Menus
---------------------------------------------------------------------
local function nameMenu(names, onPick)
  local out, size = {}, 15
  local function item(nm)
    return { text = nm, notCheckable = true, func = function() onPick(nm) CloseDropDownMenus() end }
  end
  if #names <= size then
    for _, nm in ipairs(names) do tinsert(out, item(nm)) end
  else
    for i = 1, #names, size do
      local sub = {}
      local last = math.min(i + size - 1, #names)
      for j = i, last do tinsert(sub, item(names[j])) end
      tinsert(out, { text = names[i] .. " - " .. names[last], hasArrow = true, notCheckable = true, menuList = sub })
    end
  end
  return out
end

local function showMenu(menu)
  EasyMenu(menu, menuFrame, "cursor", 0, 0, "MENU")
end

-- outcomes (disenchanted / sold / BoE) followed by the raid roster
local function assignItems(e)
  local m = {}
  for _, o in ipairs({ { "DE", "Disenchanted" }, { "Vendor", "Sold (vendor)" }, { "BoE", "BoE / kept" } }) do
    tinsert(m, { text = o[2], notCheckable = true, func = function() setOutcome(e, o[1]) refresh() end })
  end
  for _, x in ipairs(nameMenu(raidNames(), function(n) assign(e, n) refresh() end)) do tinsert(m, x) end
  return m
end

local function assignMenu(e)
  local m = { { text = "Assign to ...", isTitle = true, notCheckable = true } }
  for _, x in ipairs(assignItems(e)) do tinsert(m, x) end
  showMenu(m)
end

local function playerMenu(name)
  local main = mainOf(name)
  local others = {}
  for _, n in ipairs(raidNames()) do if n ~= name then tinsert(others, n) end end
  local m = {
    { text = name .. (main ~= name and (" (alt of " .. main .. ")") or ""), isTitle = true, notCheckable = true },
    { text = "Is alt of ...", hasArrow = true, notCheckable = true,
      menuList = nameMenu(others, function(n) setAlt(name, n) refresh() end) },
  }
  if main ~= name then
    tinsert(m, { text = "Remove alt link", notCheckable = true, func = function() db.alts[name] = nil refresh() end })
  end
  tinsert(m, { text = db.core[main] and ("Remove core status (" .. main .. ")") or ("Mark " .. main .. " as core member"),
    notCheckable = true, func = function() toggleCore(main) refresh() end })
  tinsert(m, { text = "Show item history", notCheckable = true, func = function() openPlayer(main) end })
  tinsert(m, { text = "Cancel", notCheckable = true, func = function() CloseDropDownMenus() end })
  showMenu(m)
end

local function moveMenu(e)
  local seen, m = {}, {}
  for i = #db.entries, 1, -1 do
    local x = db.entries[i]
    local key = x.day .. "|" .. x.zone
    if not seen[key] and #m < 12 then
      seen[key] = true
      tinsert(m, { text = x.day .. "  " .. x.zone, notCheckable = true, func = function()
        e.day, e.zone = x.day, x.zone
        nav(function() state.day = x.day; state.zone = x.zone end)
      end })
    end
  end
  return m
end

local function rowMenu(e)
  showMenu({
    { text = e.link, isTitle = true, notCheckable = true },
    { text = "Assign to ...", hasArrow = true, notCheckable = true, menuList = assignItems(e) },
    { text = "Mark as MS", notCheckable = true, func = function() e.mode = "MS" refresh() end },
    { text = "Mark as OS", notCheckable = true, func = function() e.mode = "OS" refresh() end },
    { text = e.guest and "Show in Players tab (not a guest)" or "Mark as guest / pug (log only)",
      notCheckable = true, func = function() e.guest = (not e.guest) or nil refresh() end },
    { text = "Move to raid ...", hasArrow = true, notCheckable = true, menuList = moveMenu(e) },
    { text = "Reset to open", notCheckable = true, func = function() resetEntry(e) refresh() end },
    { text = "Delete entry", notCheckable = true, func = function() deleteEntry(e) refresh() end },
    { text = "Cancel", notCheckable = true, func = function() CloseDropDownMenus() end },
  })
end

StaticPopupDialogs["LOOTLEDGER_ADDALT"] = {
  text = "Enter the exact name of the alt character of %s:",
  button1 = ACCEPT, button2 = CANCEL,
  hasEditBox = 1, maxLetters = 24,
  OnAccept = function(self)
    local n = (self.editBox:GetText() or ""):match("^%s*(%S+)%s*$")
    if n and self.data then setAlt(n, self.data) refresh() end
  end,
  EditBoxOnEnterPressed = function(self)
    local p = self:GetParent()
    local n = (self:GetText() or ""):match("^%s*(%S+)%s*$")
    if n and p.data then setAlt(n, p.data) refresh() end
    p:Hide()
  end,
  EditBoxOnEscapePressed = function(self) self:GetParent():Hide() end,
  timeout = 0, whileDead = 1, hideOnEscape = 1,
}

---------------------------------------------------------------------
-- List building (date > raid > items | players > items)
---------------------------------------------------------------------
local function modeText(e)
  if e.mode == "MS" then return "|cff40ff40MS|r" end
  if e.mode == "OS" then return "|cffff8000OS|r" end
  return "|cff808080-|r"
end

local OUTCOME_TEXT = {
  DE = "|cffa070ffDisenchanted|r", Vendor = "|cffd0a050Sold (vendor)|r", BoE = "|cff8fbfffBoE / kept|r",
}

local function recipientText(e)
  if e.state == "assigned" then
    if e.outcome then return OUTCOME_TEXT[e.outcome] or e.outcome end
    local m = mainOf(e.who)
    local s = e.who
    if m ~= e.who then s = m .. " |cffff8000(" .. e.who .. ")|r" end
    if e.guest then s = s .. " |cff808080[Pug]|r" end
    return s
  elseif e.state == "council" then return "|cffffd100Loot Council|r"
  elseif e.state == "rolling" then return "|cff40ff40rolling...|r" end
  return "|cff999999open|r"
end

local function buildList()
  list = {}
  if state.tab == "player" then
    if not state.player then
      local agg = {}
      local function slot(m)
        agg[m] = agg[m] or { n = 0, ms = 0, os = 0 }
        return agg[m]
      end
      for _, e in ipairs(db.entries) do
        if e.who and not e.guest then
          local a = slot(mainOf(e.who))
          a.n = a.n + 1
          if e.mode == "MS" then a.ms = a.ms + 1 elseif e.mode == "OS" then a.os = a.os + 1 end
        end
      end
      for m in pairs(db.core) do slot(m) end
      local names = {}
      for m in pairs(agg) do tinsert(names, m) end
      table.sort(names)
      for _, m in ipairs(names) do tinsert(list, { type = "player", name = m, a = agg[m] }) end
    else
      for i = #db.entries, 1, -1 do
        local e = db.entries[i]
        if e.who and not e.guest and mainOf(e.who) == state.player then tinsert(list, { type = "item", e = e }) end
      end
    end
    return
  end
  if not state.day then
    local map = {}
    for _, e in ipairs(db.entries) do
      local d = map[e.day]
      if not d then d = { type = "day", day = e.day, n = 0, open = 0 } map[e.day] = d tinsert(list, d) end
      d.n = d.n + 1
      if e.state ~= "assigned" then d.open = d.open + 1 end
    end
    table.sort(list, function(a, b) return a.day > b.day end)
  elseif not state.zone then
    local map = {}
    for _, e in ipairs(db.entries) do
      if e.day == state.day then
        local z = map[e.zone]
        if not z then z = { type = "zone", zone = e.zone, n = 0, open = 0, first = e.t } map[e.zone] = z tinsert(list, z) end
        z.n = z.n + 1
        if e.state ~= "assigned" then z.open = z.open + 1 end
      end
    end
    table.sort(list, function(a, b) return a.first < b.first end)
  else
    for i = #db.entries, 1, -1 do
      local e = db.entries[i]
      if e.day == state.day and e.zone == state.zone then tinsert(list, { type = "item", e = e }) end
    end
  end
end

local function countText(n, open)
  local s = n .. (n == 1 and " item" or " items")
  if open and open > 0 then s = s .. ", |cffff6060" .. open .. " open|r" end
  return s
end

local function renderRow(r, d)
  r.d = d
  r.e = d.type == "item" and d.e or nil
  r.badge:Hide(); r.whoBtn:EnableMouse(false)
  if d.type == "day" then
    r.item:SetText("|cffffd100" .. d.day .. "|r")
    r.who:SetText(countText(d.n, d.open))
  elseif d.type == "zone" then
    r.item:SetText("|cffffd100" .. d.zone .. "|r")
    r.who:SetText(countText(d.n, d.open))
  elseif d.type == "player" then
    local main = d.name
    r.item:SetText(main .. (db.core[main] and "  |cff40c0ff[Core]|r" or ""))
    r.who:SetText(d.a.n .. " items (" .. d.a.ms .. " MS / " .. d.a.os .. " OS)")
  else
    local e = d.e
    r.item:SetText(e.link)
    r.badge.text:SetText(modeText(e))
    r.badge:Show()
    if state.tab == "player" then
      local alt = e.who ~= mainOf(e.who) and ("|cffff8000Alt: " .. e.who .. "|r") or e.zone
      r.who:SetText(e.day .. " " .. alt)
    else
      r.who:SetText(recipientText(e))
      if e.state == "assigned" then r.whoBtn:EnableMouse(true) end
    end
  end
  if r.e and r.e == state.sel and state.tab == "log" then r.sel:Show() else r.sel:Hide() end
  r:Show()
end

---------------------------------------------------------------------
-- Detail panel
---------------------------------------------------------------------
local function setBtn(i, text, fn)
  local b = f.btn[i]
  if not text then b:Hide() return end
  b:SetText(text)
  b:SetScript("OnClick", fn)
  b:Show()
end

-- lines: array of strings or {text=, who=}
local function setLines(lines)
  for i = 1, 8 do
    local l, d = f.lines[i], lines[i]
    if type(d) == "table" then
      l.text:SetText(d.text); l.who = d.who
    else
      l.text:SetText(d or ""); l.who = nil
    end
    l:EnableMouse(l.who ~= nil)
  end
end

local function hidePanelButtons() setBtn(1); setBtn(2); setBtn(3) end

local function playerPanel()
  local p = state.player
  if not p then
    f.pTitle:SetText("Players")
    setLines({ "Click a player to see every item they received (MS/OS, and whether it went to an alt).",
               "Right-click a player for alt / core options." })
    hidePanelButtons()
    return
  end
  local alts = altsOf(p)
  local ms, os, onAlt = 0, 0, 0
  for _, d in ipairs(list) do
    if d.e.mode == "MS" then ms = ms + 1 elseif d.e.mode == "OS" then os = os + 1 end
    if d.e.who ~= p then onAlt = onAlt + 1 end
  end
  f.pTitle:SetText(p .. (db.core[p] and "  |cff40c0ff[Core member]|r" or ""))
  setLines({
    "Items: " .. #list .. "  (" .. ms .. " MS / " .. os .. " OS), " .. onAlt .. " on alts",
    "Alts: " .. (#alts > 0 and table.concat(alts, ", ") or "none"),
    "Core members count as guild for the Loot Council (their alts too).",
  })
  setBtn(1, db.core[p] and "Remove core" or "Mark as core", function() toggleCore(p) refresh() end)
  setBtn(2, "Add alt ...", function() StaticPopup_Show("LOOTLEDGER_ADDALT", p, nil, p) end)
  setBtn(3, "Remove alt ...", function()
    if #alts == 0 then msg("No alts linked to " .. p .. ".") return end
    showMenu(nameMenu(alts, function(a) db.alts[a] = nil refresh() end))
  end)
end

local function updatePanel()
  if state.tab == "player" then return playerPanel() end
  local e = state.sel
  if not state.zone or not e or e.day ~= state.day or e.zone ~= state.zone then
    f.pTitle:SetText("Select an item")
    setLines({ "Click a date, then a raid, then an item.",
               "New loot appears automatically while you are loot master in a 25-man raid.",
               "Add by hand: /ll add [shift-click an item]" })
    hidePanelButtons()
    return
  end
  local t = e.link .. "  " .. modeText(e)
  local info = "Boss: " .. (e.boss or "?") .. "   Time: " .. date("%H:%M", e.t) .. "   Raid: " .. e.zone
  if e.state == "rolling" then
    local rt = sortedRolls()
    f.pTitle:SetText(t .. "  - " .. (e.mode or "?") .. " round, " .. #rt .. " rolls")
    local lines = {}
    for i = 1, math.min(#rt, 7) do
      local r = rt[i]
      local main = mainOf(r.n)
      lines[i] = { who = r.n, text = string.format("%d. %s - %d  [%s]%s", i, r.n, r.v, kindText(eligibleKind(r.n)),
        main ~= r.n and ("  (alt of " .. main .. ")") or "") }
    end
    if #rt == 0 then lines[1] = "Waiting for /roll ..." end
    if roll and roll.allowed then lines[#lines + 1] = "|cffffd100Tie-break: only tied players count|r" end
    if #rt > 0 then lines[8] = "|cff808080Right-click a roll: alt / core options|r" end
    setLines(lines)
    setBtn(1, "Evaluate", function() endRoll(e) end)
    setBtn(2, "Cancel", function() cancelRoll() refresh() end)
    setBtn(3, "Assign ...", function() assignMenu(e) end)
  elseif e.state == "council" then
    f.pTitle:SetText(t .. "  - |cffffd100Loot Council|r" .. (e.best and (" (winning roll " .. e.best .. ")") or ""))
    local names = {}
    for n in pairs(e.posts or {}) do tinsert(names, n) end
    table.sort(names)
    local lines = {}
    for i = 1, math.min(#names, 8) do
      lines[i] = { who = names[i], text = names[i] .. ": " .. table.concat(e.posts[names[i]], " ") }
    end
    if #names == 0 then lines[1] = "Nothing posted yet. 'Call council' asks players to post their item." end
    setLines(lines)
    setBtn(1, "Call council", function() callCouncil(e) end)
    setBtn(2, "Assign ...", function() assignMenu(e) end)
    setBtn(3, "Re-roll", function() resetEntry(e) refresh() end)
  elseif e.state == "assigned" then
    f.pTitle:SetText(t .. "  -> " .. recipientText(e))
    local lines = { info }
    if e.best then lines[2] = "Winning roll: " .. e.best end
    setLines(lines)
    setBtn(1, "Reassign ...", function() assignMenu(e) end)
    setBtn(2, "Reset", function() resetEntry(e) refresh() end)
    setBtn(3, "Delete", function() deleteEntry(e) refresh() end)
  else  -- open
    f.pTitle:SetText(t .. "  - open")
    setLines({ info, "Call MS or OS to send a raid warning and start the roll round." })
    setBtn(1, "Call MS", function() startRoll(e, "MS") end)
    setBtn(2, "Call OS", function() startRoll(e, "OS") end)
    setBtn(3, "Assign ...", function() assignMenu(e) end)
  end
end

---------------------------------------------------------------------
-- Main refresh
---------------------------------------------------------------------
refresh = function()
  if not f or not f:IsShown() then return end
  buildList()
  FauxScrollFrame_Update(f.scroll, #list, ROWS, ROWH)
  local off = FauxScrollFrame_GetOffset(f.scroll)
  for i = 1, ROWS do
    local r, d = f.rows[i], list[i + off]
    if d then renderRow(r, d) else r.e, r.d = nil, nil r:Hide() end
  end
  local crumb, atTop
  if state.tab == "player" then
    atTop = not state.player
    crumb = "Players" .. (state.player and (" > " .. state.player) or "")
  else
    atTop = not state.day
    crumb = "Dates" .. (state.day and (" > " .. state.day) or "") .. (state.zone and (" > " .. state.zone) or "")
  end
  f.crumb:SetText(crumb)
  if atTop then f.backBtn:Hide() else f.backBtn:Show() end
  f.title:SetText("LootLedger" .. (db.on and "" or " (OFF)"))
  f.tabLog:SetAlpha(state.tab == "log" and 1 or 0.6)
  f.tabPlayer:SetAlpha(state.tab == "player" and 1 or 0.6)
  updatePanel()
end

local function createUI()
  menuFrame = CreateFrame("Frame", "LootLedgerMenu", UIParent, "UIDropDownMenuTemplate")

  f = CreateFrame("Frame", "LootLedgerFrame", UIParent)
  f:SetWidth(540); f:SetHeight(500)
  f:SetPoint("CENTER")
  f:SetFrameStrata("DIALOG")
  f:SetBackdrop({
    bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
    edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
    tile = true, tileSize = 32, edgeSize = 32,
    insets = { left = 11, right = 12, top = 12, bottom = 11 },
  })
  f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", f.StopMovingOrSizing)
  f:SetScript("OnShow", function() refresh() end)
  tinsert(UISpecialFrames, "LootLedgerFrame")

  f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  f.title:SetPoint("TOP", 0, -16)

  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", -6, -6)

  local function mkBtn(w, text, point, rel, relPoint, x, y)
    local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    b:SetWidth(w); b:SetHeight(22)
    b:SetPoint(point, rel, relPoint, x, y)
    if text then b:SetText(text) end
    return b
  end

  f.tabLog = mkBtn(70, "Log", "TOPLEFT", f, "TOPLEFT", 18, -42)
  f.tabLog:SetScript("OnClick", function() nav(function() state.tab = "log" end) end)
  f.tabPlayer = mkBtn(80, "Players", "LEFT", f.tabLog, "RIGHT", 2, 0)
  f.tabPlayer:SetScript("OnClick", function() nav(function() state.tab = "player" end) end)
  f.backBtn = mkBtn(60, "< Back", "LEFT", f.tabPlayer, "RIGHT", 12, 0)
  f.backBtn:SetScript("OnClick", function()
    nav(function()
      if state.tab == "player" then state.player = nil
      elseif state.zone then state.zone = nil
      else state.day = nil end
    end)
  end)
  f.crumb = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  f.crumb:SetPoint("LEFT", f.backBtn, "RIGHT", 8, 0)
  f.crumb:SetWidth(230); f.crumb:SetHeight(12); f.crumb:SetJustifyH("LEFT")

  f.scroll = CreateFrame("ScrollFrame", "LootLedgerScroll", f, "FauxScrollFrameTemplate")
  f.scroll:SetPoint("TOPLEFT", f, "TOPLEFT", 16, -72)
  f.scroll:SetPoint("BOTTOMRIGHT", f, "TOPRIGHT", -34, -72 - ROWS * ROWH)
  f.scroll:SetScript("OnVerticalScroll", function(self, offset)
    FauxScrollFrame_OnVerticalScroll(self, offset, ROWH, refresh)
  end)

  f.rows = {}
  for i = 1, ROWS do
    local r = CreateFrame("Button", nil, f)
    r:SetHeight(ROWH); r:SetWidth(484)
    r:SetPoint("TOPLEFT", f, "TOPLEFT", 18, -72 - (i - 1) * ROWH)
    r:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    r:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
    r.sel = r:CreateTexture(nil, "BACKGROUND")
    r.sel:SetAllPoints(r)
    r.sel:SetTexture(1, 1, 0.4, 0.18)
    r.sel:Hide()
    r.item = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.item:SetPoint("LEFT", r, "LEFT", 4, 0)
    r.item:SetWidth(250); r.item:SetHeight(12); r.item:SetJustifyH("LEFT")

    r.badge = CreateFrame("Button", nil, r)
    r.badge:SetWidth(34); r.badge:SetHeight(ROWH - 4)
    r.badge:SetPoint("LEFT", r, "LEFT", 256, 0)
    r.badge:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
    r.badge.text = r.badge:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    r.badge.text:SetAllPoints(r.badge)
    r.badge:SetScript("OnClick", function(self)
      local e = self:GetParent().e
      if not e then return end
      e.mode = (e.mode == "MS") and "OS" or "MS"
      refresh()
    end)
    r.badge:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetText("Click: switch between MS and OS")
      GameTooltip:Show()
    end)
    r.badge:SetScript("OnLeave", function() GameTooltip:Hide() end)

    r.who = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.who:SetPoint("LEFT", r, "LEFT", 296, 0)
    r.who:SetWidth(186); r.who:SetHeight(12); r.who:SetJustifyH("LEFT")

    -- clicking the recipient jumps to that player's history
    r.whoBtn = CreateFrame("Button", nil, r)
    r.whoBtn:SetPoint("LEFT", r, "LEFT", 296, 0)
    r.whoBtn:SetWidth(186); r.whoBtn:SetHeight(ROWH - 4)
    r.whoBtn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    r.whoBtn:EnableMouse(false)
    r.whoBtn:SetScript("OnClick", function(self, button)
      local e = self:GetParent().e
      if not e or not e.who then return end
      if button == "RightButton" then playerMenu(e.who) else openPlayer(mainOf(e.who)) end
    end)
    r.whoBtn:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetText("Click: item history | Right-click: alt / core options")
      GameTooltip:Show()
    end)
    r.whoBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)

    r:SetScript("OnEnter", function(self)
      if not self.e then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      local str = self.e.link:match("|H(item:[^|]+)|h")
      if str then GameTooltip:SetHyperlink(str)
      else GameTooltip:SetText(self.e.name or "Imported item") GameTooltip:AddLine("Imported entry (no item link)", 0.6, 0.6, 0.6) end
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine((self.e.boss or "?") .. " - " .. self.e.zone .. " - " .. date("%Y-%m-%d %H:%M", self.e.t), 0.8, 0.8, 0.8)
      GameTooltip:AddLine("Click: select | Right-click: menu | Shift-click: link to chat", 0.6, 0.6, 0.6)
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    r:SetScript("OnClick", function(self, button)
      local d = self.d
      if not d then return end
      if d.type == "day" then nav(function() state.day = d.day; state.zone = nil end) return end
      if d.type == "zone" then nav(function() state.zone = d.zone end) return end
      if d.type == "player" then
        if button == "RightButton" then playerMenu(d.name) else openPlayer(d.name) end
        return
      end
      if IsShiftKeyDown() then
        if d.e.id then ChatEdit_InsertLink(d.e.link) end   -- imported entries have no real link
        return
      end
      if button == "RightButton" then rowMenu(d.e) return end
      state.sel = d.e
      refresh()
    end)
    f.rows[i] = r
  end

  -- Detail panel
  local p = CreateFrame("Frame", nil, f)
  p:SetPoint("TOPLEFT", f, "TOPLEFT", 16, -72 - ROWS * ROWH - 8)
  p:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -16, 16)
  p:SetBackdrop({
    bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 16,
    insets = { left = 4, right = 4, top = 4, bottom = 4 },
  })
  p:SetBackdropColor(0, 0, 0, 0.5)
  f.panel = p

  f.pTitle = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  f.pTitle:SetPoint("TOPLEFT", 10, -10)
  f.pTitle:SetWidth(470); f.pTitle:SetHeight(14); f.pTitle:SetJustifyH("LEFT")

  f.lines = {}
  for i = 1, 8 do
    local l = CreateFrame("Button", nil, p)
    l:SetPoint("TOPLEFT", 12, -30 - (i - 1) * 13)
    l:SetWidth(466); l:SetHeight(13)
    l:RegisterForClicks("RightButtonUp")
    l.text = l:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    l.text:SetAllPoints(l)
    l.text:SetJustifyH("LEFT")
    l:EnableMouse(false)
    l:SetScript("OnClick", function(self, button)
      if self.who and button == "RightButton" then playerMenu(self.who) end
    end)
    f.lines[i] = l
  end

  f.btn = {}
  for i = 1, 3 do
    local b = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    b:SetWidth(140); b:SetHeight(24)
    b:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", 10 + (i - 1) * 146, 10)
    f.btn[i] = b
  end
  f:Hide()
end

local function toggleUI()
  if not f then createUI() end
  if f:IsShown() then f:Hide() else f:Show() end
end

---------------------------------------------------------------------
-- Events & slash commands
---------------------------------------------------------------------
---------------------------------------------------------------------
-- Import of old logs (plain text, e.g. copied from Discord)
--
--   12.11                 date (day.month[.year])
--   RS25hc / ICC25        raid header
--   [Item] HC - Name (Pug)   one item, recipient, optional hints in ()
--   2x [Item] - A, B      several items / recipients per line
--   [Item] - DE | Vendor | BoE
---------------------------------------------------------------------
local ZONES = {
  RS = "The Ruby Sanctum", ICC = "Icecrown Citadel", TOC = "Trial of the Crusader",
  ULD = "Ulduar", ULDUAR = "Ulduar", NAXX = "Naxxramas", VOA = "Vault of Archavon",
  ONY = "Onyxia's Lair", EOE = "The Eye of Eternity", OS = "The Obsidian Sanctum",
}
local CLASSWORDS = {}
for w in ("dk death knight deathknight lock warlock mage hunter hunt rogue priest druid shaman " ..
          "paladin pala pally warrior war pvp"):gmatch("%S+") do CLASSWORDS[w] = true end

local function trim(s)
  s = s:gsub("^[%s,]+", "")
  s = s:gsub("[%s,]+$", "")
  return s
end
local function cap(s) return s:sub(1, 1):upper() .. s:sub(2) end
local function stripEmoji(s)
  s = s:gsub("[\240-\247][\128-\191]*", "")      -- 4-byte UTF-8 (emoji)
  s = s:gsub("\239\184[\128-\143]", "")          -- variation selectors
  return s
end

-- split on commas that are not inside parentheses
local function splitTop(s)
  local out, cur, depth = {}, {}, 0
  for i = 1, #s do
    local c = s:sub(i, i)
    if c == "(" then depth = depth + 1 elseif c == ")" then depth = math.max(0, depth - 1) end
    if c == "," and depth == 0 then tinsert(out, table.concat(cur)) cur = {}
    else tinsert(cur, c) end
  end
  tinsert(out, table.concat(cur))
  return out
end

-- one recipient: "Kaalia (Biofrost)", "2x Bubbless", "Illdra 3x", "DE", "Docinz (2, Pug)" ...
local function parseToken(tok)
  tok = trim(stripEmoji(tok))
  if tok == "" then return nil end
  local base, paren = tok:match("^([^%(]*)%((.*)$")
  if base then paren = paren:gsub("%)+%s*$", "") else base = tok end
  base = trim(base)
  local t = {}
  local n, rest = base:match("^(%d+)[xX]%s*(.+)$")
  if n then t.qty = tonumber(n) base = rest
  else
    local r2, n2 = base:match("^(.-)%s+(%d+)[xX]$")
    if r2 then t.qty = tonumber(n2) base = r2 end
  end
  local up = base:upper()
  if up == "DE" or up == "DISENCHANTED" then t.outcome = "DE"
  elseif up == "VENDOR" or up == "SOLD" then t.outcome = "Vendor"
  elseif up == "BOE" then t.outcome = "BoE" end
  t.name = base
  if paren then
    for part in (paren .. ","):gmatch("([^,]*),") do
      local p = trim(part)
      local lp = p:lower()
      if lp == "pug" or lp == "pugg" or lp == "pugs" then t.guest = true
      elseif lp == "os" then t.mode = "OS"
      elseif lp == "ms" then t.mode = "MS"
      elseif lp:match("^%d+$") then t.qty = tonumber(lp)
      elseif lp ~= "" then
        local m = p:match("^[Aa]lt%s+(%S+)$") or p:match("^(%S+)%s+[Aa]lt$")
        if m then t.altOf = cap(m)
        else
          local words = {}
          for w in p:gmatch("%S+") do
            if not CLASSWORDS[w:lower()] then tinsert(words, w) end
          end
          local nm = table.concat(words, " ")
          if nm ~= "" and not nm:find("%?") and not CLASSWORDS[nm:lower()] then t.linked = cap(nm) end
        end
      end
    end
  end
  return t
end

local function parseText(text)
  local res = { entries = {}, strong = {}, weak = {}, votes = {}, skipped = {} }
  local cy, nowt = tonumber(date("%Y")), time()
  local y, mo, d
  local zone, seq = "Imported", 0
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    local line = trim(stripEmoji(raw:gsub("\r", "")))
    if line ~= "" and not line:find("%[") then
      -- items written without brackets: "Item Name - Recipient"
      local nm, rest = line:match("^(.-)%s+%-%s+(.+)$")
      if nm and not nm:match("^%a+%d*%a*$") then
        local cnt, nm2 = nm:match("^(%d+)[xX]?%s+(.+)$")
        line = (cnt and (cnt .. "x ") or "") .. "[" .. (nm2 or nm) .. "] - " .. rest
      end
    end
    if line ~= "" then
      local dd, mm, yy = line:match("^(%d%d?)%.(%d%d?)%.?(%d*)$")
      if dd then
        d, mo = tonumber(dd), tonumber(mm)
        y = (yy ~= "" and tonumber(yy)) or cy
        if yy == "" and time({ year = y, month = mo, day = d, hour = 12 }) > nowt + 86400 then y = cy - 1 end
      elseif not line:find("%[") then
        local key = line:upper():match("^(%a+)")
        if key and line:match("^%a+%d*%a*$") then zone = ZONES[key] or line
        else tinsert(res.skipped, raw) end
      else
        if not y then y, mo, d = cy, tonumber(date("%m")), tonumber(date("%d")) end
        local items, pos = {}, 1
        while true do
          local s, e, name = line:find("%[([^%]]+)%]", pos)
          if not s then break end
          tinsert(items, { name = name, s = s, e = e })
          pos = e + 1
        end
        if #items == 0 then tinsert(res.skipped, raw)
        else
          local firstN = tonumber(line:sub(1, items[1].s - 1):match("(%d+)[xX]?%s*$"))
          for i, it in ipairs(items) do
            local tail = line:sub(it.e + 1, items[i + 1] and (items[i + 1].s - 1) or #line)
            local N = (i == 1) and firstN or nil
            if N ~= 0 then
              local hc = tail:find("%f[%w]HC%f[%W]") ~= nil
              local rec = tail:match("^[^%-]*%-%s*(.*)$")
              if not rec then
                rec = tail:gsub("%f[%w]HC%f[%W]", "")
                rec = rec:gsub("%f[%w][Nn][Mm]%f[%W]", "")
              end
              local tokens = {}
              for _, piece in ipairs(splitTop(rec)) do
                local t = parseToken(piece)
                if t then tinsert(tokens, t) end
              end
              local function add(t)
                seq = seq + 1
                local spec = {
                  name = it.name, hc = hc, zone = zone,
                  day = string.format("%04d-%02d-%02d", y, mo, d),
                  t = time({ year = y, month = mo, day = d, hour = 12 }) + seq,
                }
                if t then
                  if t.outcome then spec.outcome = t.outcome
                  else
                    spec.who = cap(t.name)
                    spec.mode = t.mode or "MS"
                    spec.guest = t.guest or false
                  end
                end
                tinsert(res.entries, spec)
              end
              if #tokens == 0 then
                for _ = 1, (N or 1) do add(nil) end
              else
                for _, t in ipairs(tokens) do
                  local qty = t.qty or ((#tokens == 1 and N) or 1)
                  for _ = 1, qty do add(t) end
                  if not t.outcome and qty > 0 then
                    local who = cap(t.name)
                    if t.altOf then res.strong[who] = t.altOf
                    elseif t.linked and t.linked ~= who then
                      tinsert(res.weak, { a = who, b = t.linked })
                      res.votes[t.linked] = (res.votes[t.linked] or 0) + 1
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end
  return res
end

-- "Alt X" hints are certain; plain "Name (Other)" pairs are resolved by how
-- often a name appears in parentheses (the more, the more likely it is the main).
local function resolveAliases(res)
  local map = {}
  for alt, main in pairs(res.strong) do if alt ~= main then map[alt] = main end end
  local function root(n)
    local guard = 0
    while map[n] and guard < 10 do n = map[n] guard = guard + 1 end
    return n
  end
  for _, p in ipairs(res.weak) do
    local ra, rb = root(p.a), root(p.b)
    if ra ~= rb then
      if (res.votes[ra] or 0) > (res.votes[rb] or 0) then map[rb] = ra else map[ra] = rb end
    end
  end
  -- flatten chains (A -> B -> C becomes A -> C, B -> C)
  local flat = {}
  for alt in pairs(map) do
    local r = root(alt)
    if r ~= alt then flat[alt] = r end
  end
  return flat
end

local function runImport(text)
  local res = parseText(text)
  if #res.entries == 0 then msg("Import: nothing recognized.") return end
  local id = time()
  if db.lastImport and id <= db.lastImport.id then id = db.lastImport.id + 1 end
  local have = {}
  for _, e in ipairs(db.entries) do
    if e.imported then
      local k = e.day .. "|" .. e.zone .. "|" .. (e.name or "") .. "|" .. (e.who or e.outcome or "")
      have[k] = (have[k] or 0) + 1
    end
  end
  local n, dup, de, sold, boe, pug, open = 0, 0, 0, 0, 0, 0, 0
  local days, zones = {}, {}
  for _, s in ipairs(res.entries) do
    local k = s.day .. "|" .. s.zone .. "|" .. s.name .. "|" .. (s.who or s.outcome or "")
    if (have[k] or 0) > 0 then
      have[k] = have[k] - 1
      dup = dup + 1
    else
      local e = {
        link = "|cffa335ee[" .. s.name .. "]|r" .. (s.hc and " |cffff8000HC|r" or ""),
        name = s.name, q = 4, boss = "Imported", zone = s.zone, day = s.day, t = s.t,
        state = "open", mode = s.mode, hc = s.hc or nil, imported = true, importId = id,
      }
      if s.outcome then
        e.state = "assigned"; e.outcome = s.outcome
        if s.outcome == "DE" then de = de + 1 elseif s.outcome == "Vendor" then sold = sold + 1 else boe = boe + 1 end
      elseif s.who then
        e.state = "assigned"; e.who = s.who; e.guest = s.guest or nil
        if s.guest then pug = pug + 1 end
      else
        open = open + 1
      end
      tinsert(db.entries, e)
      n = n + 1
      days[s.day] = true; zones[s.day .. s.zone] = true
    end
  end
  local newAlts, shown = {}, 0
  for alt, main in pairs(resolveAliases(res)) do
    main = mainOf(main)
    if not db.alts[alt] and alt ~= main then newAlts[alt] = main end
  end
  for alt, main in pairs(newAlts) do db.alts[alt] = main end
  if n > 0 then db.lastImport = { id = id, alts = newAlts } end   -- keep the previous undo info if nothing was added
  local nd, nz = 0, 0
  for _ in pairs(days) do nd = nd + 1 end
  for _ in pairs(zones) do nz = nz + 1 end
  msg(string.format("Import: %d items in %d raids on %d days (%d disenchanted, %d sold, %d BoE, %d pug, %d open)%s.",
    n, nz, nd, de, sold, boe, pug, open, dup > 0 and (", " .. dup .. " duplicates skipped") or ""))
  for alt, main in pairs(newAlts) do
    if shown < 12 then msg("  alt link: " .. alt .. " -> " .. main .. "  (fix with /ll alt <alt> <main>)") end
    shown = shown + 1
  end
  if shown > 12 then msg("  ... and " .. (shown - 12) .. " more alt links.") end
  for i = 1, math.min(#res.skipped, 8) do msg("  not understood: " .. res.skipped[i]) end
  if #res.skipped > 8 then msg("  ... and " .. (#res.skipped - 8) .. " more lines not understood.") end
  msg("Undo with /ll import undo.")
  state.tab = "log"; state.day = nil; state.zone = nil
  resetScroll()
  refresh()
end

local function undoImport()
  local li = db.lastImport
  if not li then msg("No import to undo.") return end
  local n = 0
  for i = #db.entries, 1, -1 do
    if db.entries[i].importId == li.id then tremove(db.entries, i) n = n + 1 end
  end
  for alt, main in pairs(li.alts or {}) do
    if db.alts[alt] == main then db.alts[alt] = nil end
  end
  db.lastImport = nil
  state.sel = nil
  msg("Import undone: " .. n .. " entries removed.")
  refresh()
end

local importFrame
local function showImport()
  if not importFrame then
    local w = CreateFrame("Frame", "LootLedgerImport", UIParent)
    w:SetWidth(520); w:SetHeight(420)
    w:SetPoint("CENTER")
    w:SetFrameStrata("FULLSCREEN_DIALOG")
    w:SetBackdrop({
      bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
      edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
      tile = true, tileSize = 32, edgeSize = 32,
      insets = { left = 11, right = 12, top = 12, bottom = 11 },
    })
    w:SetMovable(true); w:EnableMouse(true); w:RegisterForDrag("LeftButton")
    w:SetScript("OnDragStart", w.StartMoving)
    w:SetScript("OnDragStop", w.StopMovingOrSizing)
    tinsert(UISpecialFrames, "LootLedgerImport")

    local title = w:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOP", 0, -16)
    title:SetText("LootLedger - Import")
    local hint = w:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    hint:SetPoint("TOPLEFT", 22, -40)
    hint:SetWidth(470); hint:SetJustifyH("LEFT")
    hint:SetText("Paste your old log (Ctrl+V), then click Import. Format: date line, raid line (RS25hc, ICC25), then [Item] - Name.")

    local sf = CreateFrame("ScrollFrame", "LootLedgerImportScroll", w, "UIPanelScrollFrameTemplate")
    sf:SetPoint("TOPLEFT", 22, -66)
    sf:SetPoint("BOTTOMRIGHT", -40, 52)
    local eb = CreateFrame("EditBox", nil, sf)
    eb:SetMultiLine(true)
    eb:SetFontObject(ChatFontNormal)
    eb:SetWidth(440); eb:SetHeight(2000)
    eb:SetAutoFocus(false)
    eb:SetMaxLetters(0)
    eb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    if ScrollingEdit_OnCursorChanged then eb:SetScript("OnCursorChanged", ScrollingEdit_OnCursorChanged) end
    sf:SetScrollChild(eb)
    w.edit = eb

    local ok = CreateFrame("Button", nil, w, "UIPanelButtonTemplate")
    ok:SetWidth(110); ok:SetHeight(24)
    ok:SetPoint("BOTTOMLEFT", 22, 18)
    ok:SetText("Import")
    ok:SetScript("OnClick", function()
      runImport(w.edit:GetText() or "")
      w.edit:SetText("")
      w:Hide()
    end)
    local cancel = CreateFrame("Button", nil, w, "UIPanelButtonTemplate")
    cancel:SetWidth(110); cancel:SetHeight(24)
    cancel:SetPoint("LEFT", ok, "RIGHT", 8, 0)
    cancel:SetText("Close")
    cancel:SetScript("OnClick", function() w:Hide() end)
    importFrame = w
  end
  importFrame:Show()
  importFrame.edit:SetFocus()
end

local function migrate()
  -- 0.1/0.2 stored raids as sessions; flatten to entries with day/zone
  db.entries = db.entries or {}
  if db.sessions then
    for _, s in ipairs(db.sessions) do
      for _, e in ipairs(s.entries or {}) do
        e.zone = e.zone or s.zone or "?"
        e.day = e.day or date("%Y-%m-%d", e.t or s.start or time())
        if e.state == "LM" then e.state = "open" end
        tinsert(db.entries, e)
      end
    end
    db.sessions = nil
  end
end

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:SetScript("OnEvent", function(self, event, a1, a2)
  if event == "ADDON_LOADED" and a1 == ADDON then
    LootLedgerDB = LootLedgerDB or {}
    db = LootLedgerDB
    db.alts = db.alts or {}
    db.core = db.core or {}
    if db.on == nil then db.on = true end
    if db.minq == nil or (db.minq < 4 and not db.minqSet) then db.minq = 4 end   -- default: epic
    db.scope = db.scope or "25"                                                  -- "25" or "all"
    migrate()
    self:RegisterEvent("LOOT_OPENED")
    self:RegisterEvent("CHAT_MSG_LOOT")
    self:RegisterEvent("CHAT_MSG_SYSTEM")
    self:RegisterEvent("CHAT_MSG_RAID")
    self:RegisterEvent("CHAT_MSG_RAID_LEADER")
    self:RegisterEvent("CHAT_MSG_PARTY")
    self:RegisterEvent("CHAT_MSG_GUILD")
    self:RegisterEvent("GUILD_ROSTER_UPDATE")
    self:RegisterEvent("TRADE_SHOW")
    self:RegisterEvent("TRADE_ACCEPT_UPDATE")
    self:RegisterEvent("UI_INFO_MESSAGE")
    if IsInGuild() then GuildRoster() end
    msg("loaded. Type /ll to open the window.")
  elseif event == "LOOT_OPENED" then onLootOpened()
  elseif event == "CHAT_MSG_LOOT" then onChatLoot(a1)
  elseif event == "CHAT_MSG_SYSTEM" then onSystem(a1)
  elseif event == "CHAT_MSG_RAID" or event == "CHAT_MSG_RAID_LEADER"
      or event == "CHAT_MSG_PARTY" or event == "CHAT_MSG_GUILD" then onChatPost(a1, a2)
  elseif event == "GUILD_ROSTER_UPDATE" then updateGuild()
  elseif event == "TRADE_SHOW" then
    trade.target = UnitName("NPC"); trade.items = nil
  elseif event == "TRADE_ACCEPT_UPDATE" then
    if a1 == 1 and a2 == 1 then
      trade.items = {}
      for i = 1, 6 do
        local l = GetTradePlayerItemLink(i)
        if l then tinsert(trade.items, l) end
      end
    end
  elseif event == "UI_INFO_MESSAGE" then
    if a1 == ERR_TRADE_COMPLETE then onTradeComplete() end
  end
end)

SLASH_LOOTLEDGER1 = "/ll"
SLASH_LOOTLEDGER2 = "/lootledger"
SlashCmdList["LOOTLEDGER"] = function(input)
  local cmd, rest = (input or ""):match("^%s*(%S*)%s*(.-)%s*$")
  cmd = cmd:lower()
  if cmd == "" then toggleUI()
  elseif cmd == "on" then db.on = true msg("Tracking ON.") refresh()
  elseif cmd == "off" then db.on = false msg("Tracking OFF.") refresh()
  elseif cmd == "add" then
    local n = 0
    for l in rest:gmatch(LINK_PAT) do addEntry(l, "Manual") n = n + 1 end
    if n == 0 then msg("Usage: /ll add [shift-click an item here]")
    else
      local e = db.entries[#db.entries]
      state.tab = "log"; state.day = e.day; state.zone = e.zone
      msg(n .. " item(s) added.") refresh()
    end
  elseif cmd == "import" then
    if rest:lower() == "undo" then undoImport() else showImport() end
  elseif cmd == "quality" then
    local q = tonumber(rest)
    if q and q >= 0 and q <= 5 then
      db.minq = q; db.minqSet = true
      msg("Minimum quality: " .. q .. " (2=green, 3=blue, 4=epic)")
    else msg("Current: " .. db.minq .. ". Usage: /ll quality 0-5") end
  elseif cmd == "scope" then
    if rest == "25" or rest == "all" then db.scope = rest msg("Tracking scope: " .. (rest == "25" and "25-man raids only" or "everywhere"))
    else msg("Current: " .. db.scope .. ". Usage: /ll scope 25 | all") end
  elseif cmd == "alt" then
    local alt, main = rest:match("^(%S+)%s+(%S+)$")
    if alt then setAlt(alt, main) refresh() else msg("Usage: /ll alt <alt> <main>") end
  elseif cmd == "core" then
    if rest ~= "" then toggleCore(rest) refresh()
    else
      local any
      for m in pairs(db.core) do msg("core: " .. m) any = true end
      if not any then msg("No core members. Usage: /ll core <name> (toggles)") end
    end
  else
    msg("/ll | add [item] | import [undo] | on | off | quality N | scope 25|all | alt <alt> <main> | core <name>")
  end
end
