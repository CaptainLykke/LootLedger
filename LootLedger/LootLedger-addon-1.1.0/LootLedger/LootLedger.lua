-- LootLedger 1.1.0 - WotLK 3.3.5a
-- Loot master tool: track loot, call MS/OS via raid warning, collect /roll,
-- announce the winner. Guild/core members winning a roll go to Loot Council.

local ADDON = "LootLedger"
local db
local ROWS, ROWH = 12, 22
local ROLL_SECONDS = 30      -- rolls after this many seconds of a round are ignored
-- tab: "log" | "player"; log nav: state.day > state.zone; player nav: state.player
local state = { tab = "home" }
local G = {}                -- guild mode functions (defined below)
local lastBoss = "Unknown"
local seenCount = {}            -- runtime only: items already captured per corpse
local roll                      -- active round {e=, mode=, rolls={}, allowed=}
local trade = {}
local guildSet = {}
local f, menuFrame
local list = {}
local refresh
local showImport   -- defined in the import section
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

local CLASS_RGB = {
  WARRIOR = { 0.78, 0.61, 0.43 }, PALADIN = { 0.96, 0.55, 0.73 }, HUNTER = { 0.67, 0.83, 0.45 },
  ROGUE = { 1.00, 0.96, 0.41 }, PRIEST = { 1.00, 1.00, 1.00 }, DEATHKNIGHT = { 0.77, 0.12, 0.23 },
  SHAMAN = { 0.00, 0.44, 0.87 }, MAGE = { 0.41, 0.80, 0.94 }, WARLOCK = { 0.58, 0.51, 0.79 },
  DRUID = { 1.00, 0.49, 0.04 },
}

-- class token (e.g. "PALADIN") from the raid or guild roster; no manual setting needed
local function learnClass(name, token)
  if not name or not token or not CLASS_RGB[token] then return end
  db.classes = db.classes or {}
  db.classes[name] = token
end

local function scanRaidClasses()
  for i = 1, GetNumRaidMembers() do
    local nm, _, _, _, _, fileName = GetRaidRosterInfo(i)
    learnClass(nm, fileName)
  end
end

local function updateGuild()
  wipe(guildSet)
  if not IsInGuild() then return end
  local total = GetNumGuildMembers(true) or 0
  for i = 1, total do
    local n, _, _, _, _, _, _, _, _, _, classFile = GetGuildRosterInfo(i)
    if n then
      guildSet[n] = true
      learnClass(n, classFile)
    end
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
  G.sync()
end

local function toggleCore(name)
  local main = mainOf(name)
  db.core[main] = (not db.core[main]) or nil
  msg(main .. (db.core[main] and " is now a core member (Loot Council eligible)." or " is no longer a core member."))
  G.sync()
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
  -- remember that the item was given out through the Loot Council, and say so in raid chat
  if e.state ~= "assigned" then e.council = (e.state == "council") or nil end
  if e.state == "council" and name then
    SendChatMessage(e.link .. " (" .. (e.mode or "MS") .. ") goes to " .. name, groupChan())
  end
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
  e.state = "open"; e.who = nil; e.outcome = nil; e.guest = nil; e.posts = nil; e.council = nil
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
        if run[key] > (seenCount[key] or 0) then
          added = addEntry(link, lastBoss)
          added.tradeEnd = added.t + 7200   -- 2h trade window
        end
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
  -- only one round at a time: finish or stop the running item first
  if roll and roll.e ~= e then
    msg("Finish the running round first (" .. roll.e.link .. ").")
    return
  end
  if IsInGuild() then GuildRoster() end
  roll = { e = e, mode = mode, rolls = {}, started = time() }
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
    roll.started = time()          -- the tie-break round gets its own time window
    for _, n in ipairs(names) do roll.allowed[n] = true end
    roll.rolls = {}
    SendChatMessage("Tie (" .. best .. ") for " .. e.link .. ": " .. table.concat(names, ", ") .. " - please /roll again", groupChan())
    refresh()
    return
  end
  local winner, mode = names[1], roll.mode
  e.winner = winner
  roll = nil
  e.best = best
  if eligibleKind(winner) then
    e.state = "council"
    e.who = nil
    e.posts = {}
    state.councilActive = e
    SendChatMessage(e.link .. " (" .. mode .. ") goes to the Loot Council.", warnChan())
  else
    assign(e, winner, true)   -- not guild / core -> guest
    SendChatMessage(e.link .. " (" .. mode .. ") goes to " .. winner .. " (" .. best .. ")", groupChan())
  end
  refresh()
end

local function rollOpen()
  return roll ~= nil and roll.started ~= nil and (time() - roll.started) <= ROLL_SECONDS
end

local function onSystem(text)
  if not roll then return end
  local who, r, mn, mx = text:match(PAT_ROLL)
  if not who or mn ~= "1" or mx ~= "100" then return end
  if not rollOpen() then return end            -- too late: not counted
  if roll.rolls[who] then return end
  if roll.allowed and not roll.allowed[who] then return end
  roll.rolls[who] = tonumber(r)
  refresh()
end

---------------------------------------------------------------------
-- Loot Council: items players post in chat
---------------------------------------------------------------------
-- A post goes to the council item with the same item ID; links that match no
-- council item go to the most recently called council item.
local function onChatPost(text, sender)
  if not sender then return end
  local links = {}
  for l in text:gmatch(LINK_PAT) do
    if #links < 6 then tinsert(links, l) end
  end
  if #links == 0 then return end
  local byEntry, orphan = {}, {}
  for _, l in ipairs(links) do
    local id = l:match("item:(%d+)")
    local target
    for _, e in ipairs(db.entries) do
      if e.state == "council" and e.link:match("item:(%d+)") == id then target = e break end
    end
    if target then
      byEntry[target] = byEntry[target] or {}
      tinsert(byEntry[target], l)
    else
      tinsert(orphan, l)
    end
  end
  local active = state.councilActive
  if #orphan > 0 and active and active.state == "council" then
    byEntry[active] = byEntry[active] or {}
    for _, l in ipairs(orphan) do tinsert(byEntry[active], l) end
  end
  for e, ls in pairs(byEntry) do
    e.posts = e.posts or {}
    e.posts[sender] = ls
  end
  refresh()
end

local function callCouncil(e)
  state.councilActive = e
  e.posts = e.posts or {}
  SendChatMessage("Loot Council for " .. e.link .. ": if you need it, post your current item in chat now.", warnChan())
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
  nav(function() state.tab = "player"; state.player = main; state.alt = nil end)
end

local function openAlt(main, alt)
  nav(function() state.tab = "player"; state.player = main; state.alt = alt end)
end

---------------------------------------------------------------------
-- Menus
---------------------------------------------------------------------
-- every name the addon knows: raid, guild, core, players, alts and past recipients
local function knownNames()
  local seen, t = {}, {}
  local function add(n) if n and n ~= "" and not seen[n] then seen[n] = true tinsert(t, n) end end
  for _, n in ipairs(raidNames()) do add(n) end
  for n in pairs(db.core) do add(n) end
  for n in pairs(db.players or {}) do add(n) end
  for a, m in pairs(db.alts) do add(a) add(m) end
  for _, e in ipairs(db.entries) do if e.who then add(e.who) end end
  table.sort(t)
  return t
end

-- typed name entry (used instead of long menus)
local namePick
StaticPopupDialogs["LOOTLEDGER_NAME"] = {
  text = "%s", button1 = ACCEPT, button2 = CANCEL,
  hasEditBox = 1, maxLetters = 40,
  OnAccept = function(self)
    local n = (self.editBox:GetText() or ""):match("^%s*(.-)%s*$")
    if n ~= "" and namePick then namePick(n) end
  end,
  EditBoxOnEnterPressed = function(self)
    local n = (self:GetText() or ""):match("^%s*(.-)%s*$")
    if n ~= "" and namePick then namePick(n) end
    self:GetParent():Hide()
  end,
  timeout = 0, whileDead = 1, hideOnEscape = 1,
}
local function askName(title, onPick)
  namePick = onPick
  StaticPopup_Show("LOOTLEDGER_NAME", title)
end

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
  for _, x in ipairs(nameMenu(knownNames(), function(n) assign(e, n) refresh() end)) do tinsert(m, x) end
  tinsert(m, { text = "Other name ...", notCheckable = true,
    func = function() CloseDropDownMenus() askName("Name of the player:", function(n) assign(e, n) refresh() end) end })
  return m
end

local function assignMenu(e)
  local m = { { text = "Assign to ...", isTitle = true, notCheckable = true } }
  for _, x in ipairs(assignItems(e)) do tinsert(m, x) end
  showMenu(m)
end

-- left click on a player: all logs of the main, or the log of one of its alts
local function playerViewMenu(name)
  local main = mainOf(name)
  local m = {
    { text = main, isTitle = true, notCheckable = true },
    { text = "All logs of " .. main, notCheckable = true, func = function() openPlayer(main) CloseDropDownMenus() end },
  }
  for _, a in ipairs(altsOf(main)) do
    tinsert(m, { text = "Logs of " .. a .. " (alt)", notCheckable = true,
      func = function() openAlt(main, a) CloseDropDownMenus() end })
  end
  tinsert(m, { text = "Cancel", notCheckable = true, func = function() CloseDropDownMenus() end })
  return m
end

local function playerMenu(name)
  local main = mainOf(name)
  local others = {}
  for _, n in ipairs(knownNames()) do if n ~= name then tinsert(others, n) end end
  local m = {
    { text = name .. (main ~= name and (" (alt of " .. main .. ")") or ""), isTitle = true, notCheckable = true },
    { text = "Is alt of ...", hasArrow = true, notCheckable = true,
      menuList = (function()
        local sub = nameMenu(others, function(n) setAlt(name, n) refresh() end)
        tinsert(sub, { text = "Other name ...", notCheckable = true,
          func = function() CloseDropDownMenus() askName("Main character of " .. name .. ":", function(n) setAlt(name, n) refresh() end) end })
        return sub
      end)() },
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
---------------------------------------------------------------------
-- Classes, specs and colors
---------------------------------------------------------------------
local CLASS_NAMES = {
  WARRIOR = "Warrior", PALADIN = "Paladin", HUNTER = "Hunter", ROGUE = "Rogue", PRIEST = "Priest",
  DEATHKNIGHT = "Death Knight", SHAMAN = "Shaman", MAGE = "Mage", WARLOCK = "Warlock", DRUID = "Druid",
}
local CLASS_ORDER = { "WARRIOR", "PALADIN", "HUNTER", "ROGUE", "PRIEST", "DEATHKNIGHT", "SHAMAN", "MAGE", "WARLOCK", "DRUID" }
local SPECS = {
  WARRIOR = { "Arms", "Fury", "Protection" },
  PALADIN = { "Holy", "Protection", "Retribution" },
  HUNTER = { "Beast Mastery", "Marksmanship", "Survival" },
  ROGUE = { "Assassination", "Combat", "Subtlety" },
  PRIEST = { "Discipline", "Holy", "Shadow" },
  DEATHKNIGHT = { "Blood", "Frost", "Unholy" },
  SHAMAN = { "Elemental", "Enhancement", "Restoration" },
  MAGE = { "Arcane", "Fire", "Frost" },
  WARLOCK = { "Affliction", "Demonology", "Destruction" },
  DRUID = { "Balance", "Feral", "Restoration" },
}
local DIALOG_BACKDROP = {
  bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
  edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
  tile = true, tileSize = 32, edgeSize = 32,
  insets = { left = 11, right = 12, top = 12, bottom = 11 },
}
local PANEL_BACKDROP = {
  bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
  edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
  tile = true, tileSize = 16, edgeSize = 16,
  insets = { left = 4, right = 4, top = 4, bottom = 4 },
}

local function hexOf(token)
  local c = token and CLASS_RGB[token]
  if not c then return "|cffffffff" end
  return string.format("|cff%02x%02x%02x", math.floor(c[1] * 255 + 0.5),
    math.floor(c[2] * 255 + 0.5), math.floor(c[3] * 255 + 0.5))
end

local function pinfo(main)
  db.players = db.players or {}
  local p = db.players[main]
  if not p then p = {} db.players[main] = p end
  return p
end

local function playerInfo(main)
  local p = db.players and db.players[main]
  local cls = (p and p.class) or (db.classes and db.classes[main])
  return { class = cls, spec = p and p.spec, notes = p and p.notes }
end


local function nameColored(name)
  return hexOf(playerInfo(mainOf(name)).class) .. name .. "|r"
end

local function specValid(cls, spec)
  for _, s in ipairs(SPECS[cls] or {}) do if s == spec then return true end end
  return false
end

-- Make an alt the main: the other alts and the old main follow, data moves along
local function promoteMain(name)
  local old = mainOf(name)
  if name == old then return end
  for a, m in pairs(db.alts) do
    if m == old then db.alts[a] = name end
  end
  db.alts[name] = nil
  db.alts[old] = name
  if db.core[old] then db.core[old] = nil db.core[name] = true end
  if db.players and db.players[old] then
    db.players[name] = db.players[old]
    db.players[old] = nil
  end
  msg(name .. " is now the main. " .. old .. " is counted as an alt.")
end

local function classMenu(p)
  local m = { { text = "Class of " .. p, isTitle = true, notCheckable = true } }
  for _, tok in ipairs(CLASS_ORDER) do
    tinsert(m, { text = hexOf(tok) .. CLASS_NAMES[tok] .. "|r", notCheckable = true, func = function()
      local pi = pinfo(p)
      pi.class = tok
      if pi.spec and not specValid(tok, pi.spec) then pi.spec = nil end
      CloseDropDownMenus()
      refresh()
    end })
  end
  return m
end

local function specMenu(p)
  local cls = playerInfo(p).class
  if not cls then msg("Set the class first (Class button).") return nil end
  local m = { { text = "Spec of " .. p, isTitle = true, notCheckable = true } }
  for _, s in ipairs(SPECS[cls]) do
    tinsert(m, { text = s, notCheckable = true, func = function()
      pinfo(p).spec = s
      CloseDropDownMenus()
      refresh()
    end })
  end
  return m
end

---------------------------------------------------------------------
-- UI helpers and rows
---------------------------------------------------------------------
local OUTCOME_TEXT = {
  DE = "|cffa070ffDisenchanted|r", Vendor = "|cffd0a050Sold (vendor)|r", BoE = "|cff8fbfffBoE / kept|r",
}

local function showIf(o, c) if c then o:Show() else o:Hide() end end

local function modeText(e)
  if e.mode == "MS" then return "|cff40ff40MS|r" end
  if e.mode == "OS" then return "|cffff8000OS|r" end
  return "|cff808080-|r"
end

local function recipientText(e)
  if e.state == "assigned" then
    if e.outcome then return OUTCOME_TEXT[e.outcome] or e.outcome end
    local m = mainOf(e.who)
    local s = nameColored(m)
    if m ~= e.who then s = s .. " |cffff8000(" .. e.who .. ")|r" end
    if e.guest then s = s .. " |cff808080[Pug]|r" end
    if e.council then s = s .. " |cffffd100[Council]|r" end
    return s
  elseif e.state == "council" then return "|cffffd100Loot Council|r"
  elseif e.state == "rolling" then return "|cff40ff40rolling...|r" end
  return "|cff999999open|r"
end

local function countText(n, open)
  local s = n .. (n == 1 and " item" or " items")
  if open and open > 0 then s = s .. ", |cffff6060" .. open .. " open|r" end
  return s
end

local function buildList()
  list = {}
  local tab = state.tab
  if tab == "loot" then
    local groups, order = {}, {}
    for i = #db.entries, 1, -1 do
      local e = db.entries[i]
      if e.state ~= "assigned" then
        local zn = e.zone or "?"
        local g = groups[zn]
        if not g then
          g = { zone = zn, items = {}, minEnd = math.huge }
          groups[zn] = g
          tinsert(order, g)
        end
        tinsert(g.items, e)
        if e.tradeEnd and e.tradeEnd < g.minEnd then g.minEnd = e.tradeEnd end
      end
    end
    for _, g in ipairs(order) do
      table.sort(g.items, function(a, b)
        local ea, eb = a.tradeEnd or math.huge, b.tradeEnd or math.huge
        if ea ~= eb then return ea < eb end
        return a.t < b.t
      end)
    end
    table.sort(order, function(a, b)
      if a.minEnd ~= b.minEnd then return a.minEnd < b.minEnd end
      return a.zone < b.zone
    end)
    for _, g in ipairs(order) do
      tinsert(list, { type = "header", zone = g.zone, n = #g.items })
      for _, e in ipairs(g.items) do tinsert(list, { type = "item", e = e }) end
    end
  elseif tab == "guild" then
    if db.guild then
      local names = {}
      for m in pairs(db.guild.council) do tinsert(names, m) end
      table.sort(names)
      if G.isOwner() then
        local waiting = {}
        for n in pairs(db.guild.joined or {}) do tinsert(waiting, n) end
        table.sort(waiting)
        for _, n in ipairs(waiting) do tinsert(list, { type = "joined", name = n }) end
      end
      for _, m in ipairs(names) do tinsert(list, { type = "council", name = m }) end
    end
  elseif tab == "player" then
    if not state.player then
      local agg = {}
      local function slot(m)
        agg[m] = agg[m] or { n = 0, ms = 0, os = 0 }
        return agg[m]
      end
      for _, e in ipairs(db.entries) do
        if e.who then
          local a = slot(mainOf(e.who))
          a.n = a.n + 1
          if e.mode == "MS" then a.ms = a.ms + 1 elseif e.mode == "OS" then a.os = a.os + 1 end
        end
      end
      for m in pairs(db.core) do slot(m) end
      for m in pairs(db.players or {}) do slot(m) end
      local names = {}
      for m in pairs(agg) do tinsert(names, m) end
      table.sort(names)
      for _, m in ipairs(names) do tinsert(list, { type = "player", name = m, a = agg[m] }) end
    else
      for i = #db.entries, 1, -1 do
        local e = db.entries[i]
        if e.who and mainOf(e.who) == state.player and (not state.alt or e.who == state.alt) then
          tinsert(list, { type = "item", e = e })
        end
      end
    end
  elseif tab == "log" then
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
end

local function selInList()
  if not state.sel then return false end
  for _, d in ipairs(list) do
    if d.type == "item" and d.e == state.sel then return true end
  end
  return false
end

-- keep an item selected so the action panel is always visible
local function ensureSel()
  if selInList() then return end
  state.sel = nil
  for _, d in ipairs(list) do
    if d.type == "item" then state.sel = d.e break end
  end
end

---------------------------------------------------------------------
-- Loot table helpers (Loot tab)
---------------------------------------------------------------------
local function fmtRemain(sec)
  local h = math.floor(sec / 3600)
  local m = math.floor((sec % 3600) / 60)
  local s = math.floor(sec % 60)
  if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
  return string.format("%d:%02d", m, s)
end

local function lootStatus(e)
  local timer = ""
  if e.tradeEnd then
    local rem = e.tradeEnd - time()
    local col = (rem <= 0 and "|cff808080") or (rem < 600 and "|cffff4040") or (rem < 1800 and "|cffff8000") or "|cff40ff40"
    timer = col .. (rem <= 0 and "expired" or fmtRemain(rem)) .. "|r  "
  end
  local txt
  if e.state == "rolling" then
    local rt = (roll and roll.e == e) and sortedRolls() or {}
    local mode = e.mode or "?"
    local left = (roll and roll.e == e and roll.started) and (ROLL_SECONDS - (time() - roll.started)) or 0
    local window = left > 0 and ("|cff40ff40" .. math.ceil(left) .. "s|r") or "|cffff4040closed|r"
    if #rt == 0 then
      txt = "|cff40ff40" .. mode .. "|r waiting for rolls (" .. window .. ")"
    else
      local top = rt[1]
      txt = "|cff40ff40" .. mode .. "|r " .. #rt .. " rolls, " .. top.n .. " " .. top.v
      if roll and roll.allowed then txt = txt .. " (tie)" end
      txt = txt .. " (" .. window .. ")"
    end
  elseif e.state == "council" and db.guild and e.round then
    txt = "|cffffd100Council vote|r " .. (G.roundText(e) or "")
  elseif e.state == "council" then
    txt = "|cffffd100Council|r " .. (e.winner or "?") .. " " .. (e.best or "") .. " [" .. kindText(eligibleKind(e.winner or "")) .. "]"
  else
    txt = "|cff999999to roll|r"
  end
  return timer .. txt
end

local function msAction(e)
  if e.state == "rolling" and roll and roll.e == e then endRoll(e) return end
  if e.state == "council" then callCouncil(e) return end
  startRoll(e, "MS")
end

local function osAction(e)
  if e.state == "rolling" and roll and roll.e == e then cancelRoll() refresh() return end
  if e.state == "council" then showMenu(assignItems(e)) return end
  startRoll(e, "OS")
end

local function lootButtonLabels(e)
  if e.state == "rolling" and roll and roll.e == e then return "Eval", "Stop" end
  if e.state == "council" then return "Council", "Assign" end
  return "MS", "OS"
end

local function renderLootRow(r, d)
  r.d = d
  r.badge:Hide(); r.who:Hide(); r.whoBtn:Hide()
  if d.type == "header" then
    r.e = nil
    r.item:SetWidth(496)
    r.item:SetText("|cffffd100" .. d.zone .. "|r  |cff999999(" .. d.n .. " items, soonest first)|r")
    r.status:Hide(); r.msBtn:Hide(); r.osBtn:Hide(); r.deBtn:Hide(); r.xBtn:Hide()
    r.sel:Hide()
    r:Show()
    return
  end
  local e = d.e
  r.e = e
  r.item:SetWidth(176)
  r.item:SetText(e.link .. "  " .. modeText(e))
  r.status:SetText(lootStatus(e)); r.status:Show()
  local ml, ol = lootButtonLabels(e)
  r.msBtn:SetText(ml); r.msBtn:Show()
  r.osBtn:SetText(ol); r.osBtn:Show()
  r.deBtn:Show(); r.xBtn:Show()
  -- while a round runs, the buttons of all other items are greyed out
  -- (items waiting in the Loot Council stay usable, so several can be called one after another)
  local busy = roll ~= nil and roll.e ~= e and e.state ~= "council"
  for _, b in ipairs({ r.msBtn, r.osBtn, r.deBtn }) do
    if busy then b:Disable() else b:Enable() end
  end
  showIf(r.sel, e == state.sel)
  r:Show()
end

-- Players tab table: Player | Status (Core / Guild / Pug) | Class | Received (MS / OS)
local function renderPlayerRow(r, d)
  r.d = d; r.e = nil
  r.badge:Hide(); r.who:Hide(); r.whoBtn:Hide()
  r.msBtn:Hide(); r.osBtn:Hide(); r.deBtn:Hide(); r.xBtn:Hide()
  r.sel:Hide()
  r.item:SetWidth(170)
  r.item:SetText(nameColored(d.name))
  local kind = eligibleKind(d.name)
  r.status:SetText(kind and kindText(kind) or "|cff808080Pug|r"); r.status:Show()
  local tok = playerInfo(d.name).class
  r.pCls:SetText(tok and CLASS_NAMES[tok] and (hexOf(tok) .. CLASS_NAMES[tok] .. "|r") or "|cff999999-|r")
  r.pCls:Show()
  r.pRec:SetText(d.a.n .. "  (" .. d.a.ms .. " MS / " .. d.a.os .. " OS)")
  r.pRec:Show()
  r:Show()
end

local function renderRow(r, d)
  r.pCls:Hide(); r.pRec:Hide()
  if state.tab == "loot" then return renderLootRow(r, d) end
  if state.tab == "player" and not state.player and d.type == "player" then return renderPlayerRow(r, d) end
  r.status:Hide(); r.msBtn:Hide(); r.osBtn:Hide(); r.deBtn:Hide(); r.xBtn:Hide()
  r.item:SetWidth(250); r.who:Show(); r.whoBtn:Show()
  r.d = d
  r.e = d.type == "item" and d.e or nil
  r.badge:Hide()
  r.whoBtn:EnableMouse(false)
  if d.type == "day" then
    r.item:SetText("|cffffd100" .. d.day .. "|r")
    r.who:SetText(countText(d.n, d.open))
  elseif d.type == "zone" then
    r.item:SetText("|cffffd100" .. d.zone .. "|r")
    r.who:SetText(countText(d.n, d.open))
  elseif d.type == "joined" then
    r.item:SetText(nameColored(d.name))
    r.who:SetText("|cff40ff40joined - click to add to Loot Council|r")
  elseif d.type == "council" then
    r.item:SetText(nameColored(d.name) .. (d.name == db.guild.owner and "  |cffffd100[Owner]|r" or ""))
    r.who:SetText("Loot Council")
  elseif d.type == "player" then
    local main = d.name
    r.item:SetText(nameColored(main) .. (db.core[main] and "  |cff40c0ff[Core]|r" or ""))
    r.who:SetText(d.a.n .. " items (" .. d.a.ms .. " MS / " .. d.a.os .. " OS)")
  else
    local e = d.e
    r.item:SetText(e.link)
    r.badge.text:SetText(modeText(e))
    r.badge:Show()
    if state.tab == "player" then
      local alt = (e.who ~= mainOf(e.who)) and ("|cffff8000Alt: " .. e.who .. "|r") or (e.zone or "")
      r.who:SetText((e.day or "") .. "  " .. alt)
    else
      r.who:SetText(recipientText(e))
      if e.state == "assigned" then r.whoBtn:EnableMouse(true) end
    end
  end
  showIf(r.sel, r.e ~= nil and r.e == state.sel and state.tab ~= "player")
  r:Show()
end

---------------------------------------------------------------------
-- Action panel (bottom): items, players, notes
---------------------------------------------------------------------
local function setBtn(i, text, fn)
  local b = f.btn[i]
  if not text then b:Hide() return end
  b:SetText(text)
  b:SetScript("OnClick", fn)
  b:Show()
end

local function setLines(lines)
  for i = 1, 8 do
    local l, d = f.lines[i], lines[i]
    if type(d) == "table" then
      l.text:SetText(d.text); l.who = d.who; l.link = d.link; l.links = d.links; l.entry = d.e
    else
      l.text:SetText(d or ""); l.who = nil; l.link = nil; l.links = nil; l.entry = nil
    end
    if l.entry and l.link then l.ann:Show() else l.ann:Hide() end
    l:EnableMouse(l.who ~= nil or l.link ~= nil)
  end
end

local function hidePanelButtons()
  for i = 1, 6 do setBtn(i) end
end

local function saveNotes()
  if not f or not state.player or f.notesFor ~= state.player then return end
  local t = f.notesBox:GetText() or ""
  if t == "" then
    if db.players and db.players[state.player] then db.players[state.player].notes = nil end
  else
    pinfo(state.player).notes = t
  end
end

local function playerPanel()
  local p = state.player
  showIf(f.notesFrame, p ~= nil)
  if not p then
    f.pTitle:SetText("Players")
    setLines({ "Click a player to see items, alts, class, spec and notes.",
               "Right-click a player for quick options." })
    hidePanelButtons()
    return
  end
  local pi = playerInfo(p)
  local alts = altsOf(p)
  local ms, os, onAlt = 0, 0, 0
  for _, d in ipairs(list) do
    if d.type == "item" then
      if d.e.mode == "MS" then ms = ms + 1 elseif d.e.mode == "OS" then os = os + 1 end
      if d.e.who ~= p then onAlt = onAlt + 1 end
    end
  end
  f.pTitle:SetText(nameColored(p) .. (db.core[p] and "  |cff40c0ff[Core]|r" or ""))
  setLines({
    "Class: " .. (pi.class and CLASS_NAMES[pi.class] or "not set") .. "     Spec: " .. (pi.spec or "not set"),
    "Items: " .. #list .. " (" .. ms .. " MS / " .. os .. " OS), " .. onAlt .. " on alts",
    "Alts: " .. (#alts > 0 and table.concat(alts, ", ") or "none"),
    "Core member: " .. (db.core[p] and "yes (counts as guild for the Loot Council)" or "no"),
  })
  setBtn(1, "Class ...", function() showMenu(classMenu(p)) end)
  setBtn(2, "Spec ...", function()
    local m = specMenu(p)
    if m then showMenu(m) end
  end)
  setBtn(3, db.core[p] and "Remove core" or "Mark as core", function() toggleCore(p) refresh() end)
  setBtn(4, "Add alt ...", function() StaticPopup_Show("LOOTLEDGER_ADDALT", p, nil, p) end)
  if #alts > 0 then
    setBtn(5, "Remove alt ...", function()
      showMenu(nameMenu(alts, function(a) db.alts[a] = nil refresh() end))
    end)
    setBtn(6, "Make main ...", function()
      local names = { p }
      for _, a in ipairs(alts) do tinsert(names, a) end
      showMenu(nameMenu(names, function(n)
        promoteMain(n)
        state.player = n
        refresh()
      end))
    end)
  else
    setBtn(5)
    setBtn(6)
  end
  if f.notesFor ~= p then
    f.notesFor = p
    f.notesBox:SetText(pi.notes or "")
  end
end

-- Loot tab detail panel: rolls or council posts for the selected item
-- one panel line per player; all items the player posted sit side by side
local function postLines(e)
  local names, lines = {}, {}
  for n in pairs(e.posts or {}) do tinsert(names, n) end
  table.sort(names)
  for _, n in ipairs(names) do
    local links = e.posts[n]
    tinsert(lines, {
      who = n, link = links[1], links = links, e = e,
      text = nameColored(n) .. ":  " .. table.concat(links, "  "),
    })
  end
  return lines
end

local function lootPanel(e)
  if db.guild and mainOf(me()) == db.guild.owner and e.state == "council" then return G.councilPanel(e) end
  f.pTitle:SetText(e.link .. "  " .. modeText(e) .. "  - " ..
    (e.state == "open" and "to roll" or (e.state == "rolling" and "rolling" or "Loot Council")))
  local lines = { "Boss: " .. (e.boss or "?") .. "   Raid: " .. (e.zone or "?") .. "   Looted: " .. date("%d.%m. %H:%M", e.t) }
  if e.state == "rolling" and roll and roll.e == e then
    local rt = sortedRolls()
    for i = 1, math.min(#rt, 6) do
      local r = rt[i]
      lines[#lines + 1] = { who = r.n, text = string.format("%d. %s - %d  [%s]", i, nameColored(r.n), r.v, kindText(eligibleKind(r.n))) }
    end
    if #rt == 0 then lines[#lines + 1] = "Waiting for /roll ..." end
  elseif e.state == "council" then
    local posted = postLines(e)
    for i = 1, math.min(#posted, 6) do lines[#lines + 1] = posted[i] end
    if #posted == 0 then lines[#lines + 1] = "Nothing posted yet. Press 'Council' to ask players to post their item." end
  end
  setLines(lines)
  setBtn(1, "Assign ...", function() showMenu(assignItems(e)) end)
  setBtn(2, e.state ~= "open" and "Reset" or nil, function() resetEntry(e) refresh() end)
  for i = 3, 6 do setBtn(i) end
end

local function updatePanel()
  if state.tab == "guild" then return G.panel() end
  if state.tab == "player" then return playerPanel() end
  showIf(f.notesFrame, false)
  local e = state.sel
  if not e or not selInList() then
    f.pTitle:SetText("Select an item")
    setLines({ "Click an item in the list to act on it.",
               "New loot appears here automatically while you are loot master in a 25-man raid.",
               "Add by hand: /ll add [shift-click an item]" })
    hidePanelButtons()
    return
  end
  if state.tab == "loot" then return lootPanel(e) end
  local t = e.link .. "  " .. modeText(e)
  local info = "Boss: " .. (e.boss or "?") .. "   Time: " .. date("%d.%m. %H:%M", e.t) .. "   Raid: " .. (e.zone or "?")
  if e.state == "rolling" then
    local rt = sortedRolls()
    f.pTitle:SetText(t .. "  - " .. (e.mode or "?") .. " round, " .. #rt .. " rolls")
    local lines = {}
    for i = 1, math.min(#rt, 7) do
      local r = rt[i]
      local main = mainOf(r.n)
      lines[i] = { who = r.n, text = string.format("%d. %s - %d  [%s]%s", i, nameColored(r.n), r.v,
        kindText(eligibleKind(r.n)), main ~= r.n and ("  (alt of " .. main .. ")") or "") }
    end
    if #rt == 0 then lines[1] = "Waiting for /roll ..." end
    if roll and roll.allowed then lines[#lines + 1] = "|cffffd100Tie-break: only tied players count|r" end
    if #rt > 0 then lines[8] = "|cff808080Right-click a roll: alt / core options|r" end
    setLines(lines)
    setBtn(1, "Evaluate", function() endRoll(e) end)
    setBtn(2, "Cancel", function() cancelRoll() refresh() end)
    setBtn(3, "Assign ...", function() showMenu(assignItems(e)) end)
  elseif e.state == "council" then
    f.pTitle:SetText(t .. "  - |cffffd100Loot Council|r" .. (e.best and (" (winning roll " .. e.best .. ")") or ""))
    local posted = postLines(e)
    local lines = {}
    for i = 1, math.min(#posted, 8) do lines[i] = posted[i] end
    if #posted == 0 then lines[1] = "Nothing posted yet. 'Call council' asks players to post their item." end
    setLines(lines)
    setBtn(1, "Call council", function() callCouncil(e) end)
    setBtn(2, "Assign ...", function() showMenu(assignItems(e)) end)
    setBtn(3, "Re-roll", function() resetEntry(e) refresh() end)
  elseif e.state == "assigned" then
    f.pTitle:SetText(t .. "  -> " .. recipientText(e))
    local lines = { info }
    if e.best then lines[2] = "Winning roll: " .. e.best end
    setLines(lines)
    setBtn(1, "Reassign ...", function() showMenu(assignItems(e)) end)
    setBtn(2, "Reset", function() resetEntry(e) refresh() end)
    setBtn(3, "Delete", function() deleteEntry(e) refresh() end)
  else
    f.pTitle:SetText(t .. "  - open")
    setLines({ info, "Call MS or OS to send a raid warning and start the roll round." })
    setBtn(1, "Call MS", function() startRoll(e, "MS") end)
    setBtn(2, "Call OS", function() startRoll(e, "OS") end)
    setBtn(3, "Assign ...", function() showMenu(assignItems(e)) end)
  end
end

---------------------------------------------------------------------
-- Home page
---------------------------------------------------------------------
local function refreshHome()
  local open = 0
  for _, e in ipairs(db.entries) do
    if e.state ~= "assigned" then open = open + 1 end
  end
  f.homeStatus:SetText(string.format("Tracking: %s     Items in log: %d     Open: %d",
    db.on and "|cff40ff40ON|r" or "|cffff4040OFF|r", #db.entries, open))
  f.homeToggle:SetText(db.on and "Pause tracking" or "Resume tracking")
end

---------------------------------------------------------------------
-- Main refresh
---------------------------------------------------------------------
refresh = function()
  if not f or not f:IsShown() then return end
  local tab = state.tab
  local isHome, isPlayer = tab == "home", tab == "player"

  local activeTab = (tab == "player") and "log" or tab
  for k, b in pairs(f.tabs) do
    b:Enable()
    if k == activeTab then b:LockHighlight() else b:UnlockHighlight() end
  end
  showIf(f.byPlayerBtn, tab == "log" or tab == "player")
  f.byPlayerBtn:SetText(tab == "player" and "By date" or "By player")
  showIf(f.home, isHome)
  showIf(f.scroll, not isHome)
  showIf(f.panel, not isHome)
  showIf(f.crumb, not isHome and (tab == "log" or (isPlayer and state.player ~= nil)))
  showIf(f.backBtn, (tab == "log" and state.day ~= nil) or (isPlayer and state.player ~= nil))
  showIf(f.importBtn, tab == "log")
  for _, h in ipairs(f.lootHeader) do showIf(h, tab == "loot") end
  for _, h in ipairs(f.playerHeader) do showIf(h, tab == "player" and not state.player) end
  if isHome then
    for _, r in ipairs(f.rows) do r:Hide() end
    refreshHome()
    f.title:SetText("LootLedger")
    return
  end

  buildList()
  if tab == "loot" or tab == "log" then ensureSel() end
  FauxScrollFrame_Update(f.scroll, #list, ROWS, ROWH)
  local off = FauxScrollFrame_GetOffset(f.scroll)
  for i = 1, ROWS do
    local r, d = f.rows[i], list[i + off]
    if d then renderRow(r, d) else r.e, r.d = nil, nil r:Hide() end
  end

  if tab == "loot" then
    f.title:SetText("Loot to decide: " .. #list)
  elseif tab == "log" then
    f.title:SetText("Log")
    f.crumb:SetText("Dates" .. (state.day and (" > " .. state.day) or "") .. (state.zone and (" > " .. state.zone) or ""))
  elseif tab == "guild" then
    f.title:SetText("Guild")
  else
    f.title:SetText("Log - by player")
    f.crumb:SetText("Log > By player > " .. (state.player or "") .. (state.alt and (" > " .. state.alt) or ""))
  end
  if not db.on then f.title:SetText(f.title:GetText() .. "  |cffff4040(tracking OFF)|r") end
  updatePanel()
end

---------------------------------------------------------------------
-- Window
---------------------------------------------------------------------
local function createUI()
  menuFrame = CreateFrame("Frame", "LootLedgerMenu", UIParent, "UIDropDownMenuTemplate")

  f = CreateFrame("Frame", "LootLedgerFrame", UIParent)
  f:SetWidth(580); f:SetHeight(580)
  f:SetPoint("CENTER")
  f:SetFrameStrata("DIALOG")
  f:SetBackdrop(DIALOG_BACKDROP)
  f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", f.StopMovingOrSizing)
  f:SetScript("OnShow", function() refresh() end)
  tinsert(UISpecialFrames, "LootLedgerFrame")

  f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  f.title:SetPoint("TOP", 0, -18)

  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", -6, -6)

  local function mkBtn(w, text, point, rel, relPoint, x, y, fn)
    local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    b:SetWidth(w); b:SetHeight(22)
    b:SetPoint(point, rel, relPoint, x, y)
    if text then b:SetText(text) end
    if fn then b:SetScript("OnClick", fn) end
    return b
  end

  -- tabs (the active one is greyed out)
  f.tabs = {}
  local prev
  for _, t in ipairs({ { "home", "Home" }, { "loot", "Loot" }, { "log", "Log" }, { "guild", "Guild" } }) do
    local key = t[1]
    local b
    if prev then
      b = mkBtn(84, t[2], "LEFT", prev, "RIGHT", 4, 0, function() nav(function() state.tab = key end) end)
    else
      b = mkBtn(84, t[2], "TOPLEFT", f, "TOPLEFT", 18, -44, function() nav(function() state.tab = key end) end)
    end
    f.tabs[key] = b
    prev = b
  end
  f.importBtn = mkBtn(80, "Import", "TOPRIGHT", f, "TOPRIGHT", -20, -44, function() showImport() end)
  f.byPlayerBtn = mkBtn(96, "By player", "TOPRIGHT", f, "TOPRIGHT", -20, -72, function()
    nav(function()
      state.tab = (state.tab == "player") and "log" or "player"
      state.day, state.zone, state.player, state.alt = nil, nil, nil, nil
    end)
  end)

  f.backBtn = mkBtn(60, "< Back", "TOPLEFT", f, "TOPLEFT", 18, -72, function()
    nav(function()
      if state.tab == "player" then
        if state.alt then state.alt = nil else state.player = nil end
      elseif state.zone then state.zone = nil
      else state.day = nil end
    end)
  end)
  f.crumb = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  f.crumb:SetPoint("LEFT", f.backBtn, "RIGHT", 10, 0)
  f.crumb:SetWidth(380); f.crumb:SetHeight(12); f.crumb:SetJustifyH("LEFT")

  -- home page
  local home = CreateFrame("Frame", nil, f)
  home:SetPoint("TOPLEFT", f, "TOPLEFT", 18, -72)
  home:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -18, 16)
  f.home = home
  local hh = home:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  hh:SetPoint("TOPLEFT", 4, -8)
  hh:SetText("|cffffd100Welcome to LootLedger|r")
  local body = home:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  body:SetPoint("TOPLEFT", 4, -40)
  body:SetWidth(520); body:SetJustifyH("LEFT")
  body:SetText(
    "LootLedger tracks the loot in your raid and who received it.\n\n" ..
    "|cffffd100Loot|r: every item that still needs a decision. Select an item and click |cff40ff40Call MS|r or |cffff8000Call OS|r. " ..
    "A raid warning goes out and players /roll. The rolls appear live; |cffffd100Evaluate|r announces the winner.\n\n" ..
    "|cffffd100Guild and core members|r win into the Loot Council. Players post their item in chat, and you assign the result.\n\n" ..
    "|cffffd100Log|r: Dates > Raids > Items, the full history.\n\n" ..
    "|cffffd100Players|r: one player's items, alts, class, spec and notes. Use |cffffd100Make main|r so alts show as Main (Alt).\n\n" ..
    "|cffffd100Import|r: paste an old log into the Ruby Sanctum or Icecrown area. Import, undo and remove are all there.\n\n" ..
    "Tracking runs only while you are loot master in a 25-man raid. Open this window with the bag button on the minimap or /ll.")
  f.homeStatus = home:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  f.homeStatus:SetPoint("BOTTOMLEFT", 4, 98)
  f.homeStatus:SetWidth(520); f.homeStatus:SetJustifyH("LEFT")
  f.homeToggle = CreateFrame("Button", nil, home, "UIPanelButtonTemplate")
  f.homeToggle:SetWidth(150); f.homeToggle:SetHeight(24)
  f.homeToggle:SetPoint("BOTTOMLEFT", 4, 60)
  f.homeToggle:SetScript("OnClick", function() db.on = not db.on refresh() end)
  local hImp = CreateFrame("Button", nil, home, "UIPanelButtonTemplate")
  hImp:SetWidth(150); hImp:SetHeight(24)
  hImp:SetPoint("LEFT", f.homeToggle, "RIGHT", 8, 0)
  hImp:SetText("Import / remove logs")
  hImp:SetScript("OnClick", function() showImport() end)
  local hErase = CreateFrame("Button", nil, home, "UIPanelButtonTemplate")
  hErase:SetWidth(150); hErase:SetHeight(24)
  hErase:SetPoint("LEFT", hImp, "RIGHT", 8, 0)
  hErase:SetText("Erase whole log")
  hErase:SetScript("OnClick", function()
    StaticPopup_Show("LOOTLEDGER_WIPE", "Erase the whole raid log (" .. #db.entries .. " entries)? Alts and players stay. This cannot be undone.")
  end)
  local hLoot = CreateFrame("Button", nil, home, "UIPanelButtonTemplate")
  hLoot:SetWidth(150); hLoot:SetHeight(24)
  hLoot:SetPoint("LEFT", f.homeToggle, "LEFT", 0, -30)
  hLoot:SetText("Open Loot")
  hLoot:SetScript("OnClick", function() nav(function() state.tab = "loot" end) end)
  home:Hide()

  f.lootHeader = {}
  for _, h in ipairs({ { 20, "Item" }, { 202, "Status" } }) do
    local fs = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    fs:SetPoint("TOPLEFT", f, "TOPLEFT", h[1], -76)
    fs:SetText(h[2])
    tinsert(f.lootHeader, fs)
  end
  f.playerHeader = {}
  for _, h in ipairs({ { 20, "Player" }, { 202, "Status" }, { 286, "Class" }, { 380, "Received (MS / OS)" } }) do
    local fs = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    fs:SetPoint("TOPLEFT", f, "TOPLEFT", h[1], -76)
    fs:SetText(h[2])
    tinsert(f.playerHeader, fs)
  end
  -- list
  f.scroll = CreateFrame("ScrollFrame", "LootLedgerScroll", f, "FauxScrollFrameTemplate")
  f.scroll:SetPoint("TOPLEFT", f, "TOPLEFT", 16, -92)
  f.scroll:SetPoint("BOTTOMRIGHT", f, "TOPRIGHT", -34, -92 - ROWS * ROWH)
  f.scroll:SetScript("OnVerticalScroll", function(self, offset)
    FauxScrollFrame_OnVerticalScroll(self, offset, ROWH, refresh)
  end)

  f.rows = {}
  for i = 1, ROWS do
    local r = CreateFrame("Button", nil, f)
    r:SetHeight(ROWH); r:SetWidth(520)
    r:SetPoint("TOPLEFT", f, "TOPLEFT", 18, -92 - (i - 1) * ROWH)
    r:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    r:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
    r.sel = r:CreateTexture(nil, "BACKGROUND")
    r.sel:SetAllPoints(r)
    r.sel:SetTexture(1, 0.82, 0, 0.18)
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
    r.who:SetWidth(200); r.who:SetHeight(12); r.who:SetJustifyH("LEFT")

    r.whoBtn = CreateFrame("Button", nil, r)
    r.whoBtn:SetPoint("LEFT", r, "LEFT", 296, 0)
    r.whoBtn:SetWidth(200); r.whoBtn:SetHeight(ROWH - 4)
    r.whoBtn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    r.whoBtn:EnableMouse(false)
    r.whoBtn:SetScript("OnClick", function(self, button)
      local e = self:GetParent().e
      if not e or not e.who then return end
      if button == "RightButton" then playerMenu(e.who) else openPlayer(mainOf(e.who)) end
    end)
    r.whoBtn:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetText("Click: player history | Right-click: alt / core options")
      GameTooltip:Show()
    end)
    r.whoBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)

    r.status = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.status:SetPoint("LEFT", r, "LEFT", 184, 0)
    r.status:SetWidth(168); r.status:SetHeight(12); r.status:SetJustifyH("LEFT")
    r.pCls = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.pCls:SetPoint("LEFT", r, "LEFT", 268, 0)
    r.pCls:SetWidth(90); r.pCls:SetHeight(12); r.pCls:SetJustifyH("LEFT"); r.pCls:Hide()
    r.pRec = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.pRec:SetPoint("LEFT", r, "LEFT", 362, 0)
    r.pRec:SetWidth(160); r.pRec:SetHeight(12); r.pRec:SetJustifyH("LEFT"); r.pRec:Hide()
    local function colBtn(x, w, onClick)
      local b = CreateFrame("Button", nil, r, "UIPanelButtonTemplate")
      b:SetWidth(w); b:SetHeight(ROWH - 4)
      b:SetPoint("LEFT", r, "LEFT", x, 0)
      b:SetScript("OnClick", function(self)
        local e = self:GetParent().e
        if e then
          state.sel = e          -- the panel shows the item whose button was pressed
          onClick(e)
        end
      end)
      return b
    end
    r.msBtn = colBtn(356, 40, function(e) msAction(e) end)
    r.osBtn = colBtn(400, 40, function(e) osAction(e) end)
    r.deBtn = colBtn(444, 40, function(e) setOutcome(e, "DE") refresh() end)
    r.deBtn:SetText("DE")
    r.xBtn = colBtn(490, 22, function(e) deleteEntry(e) refresh() end)
    r.xBtn:SetText("X")
    r:SetScript("OnEnter", function(self)
      if not self.e then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      local str = self.e.link:match("|H(item:[^|]+)|h")
      if str then GameTooltip:SetHyperlink(str)
      else GameTooltip:SetText(self.e.name or "Imported item") GameTooltip:AddLine("Imported entry (no item link)", 0.6, 0.6, 0.6) end
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine((self.e.boss or "?") .. " - " .. (self.e.zone or "?") .. " - " .. date("%Y-%m-%d %H:%M", self.e.t), 0.8, 0.8, 0.8)
      GameTooltip:AddLine("Click: select | Right-click: menu | Shift-click: link to chat", 0.6, 0.6, 0.6)
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    r:SetScript("OnClick", function(self, button)
      local d = self.d
      if not d or d.type == "header" then return end
      if d.type == "day" then nav(function() state.day = d.day; state.zone = nil end) return end
      if d.type == "zone" then nav(function() state.zone = d.zone end) return end
      if d.type == "joined" then
        if G.isOwner() then G.setCouncil(d.name, true) end
        return
      end
      if d.type == "council" then
        if G.isOwner() and d.name ~= db.guild.owner then
          showMenu({
            { text = d.name, isTitle = true, notCheckable = true },
            { text = "Remove from Loot Council", notCheckable = true, func = function() G.setCouncil(d.name, false) CloseDropDownMenus() end },
            { text = "Cancel", notCheckable = true, func = function() CloseDropDownMenus() end },
          })
        end
        return
      end
      if d.type == "player" then
        if button == "RightButton" then playerMenu(d.name) else showMenu(playerViewMenu(d.name)) end
        return
      end
      if IsShiftKeyDown() then
        if d.e.id then ChatEdit_InsertLink(d.e.link) end
        return
      end
      if button == "RightButton" then rowMenu(d.e) return end
      state.sel = d.e
      refresh()
    end)
    f.rows[i] = r
  end

  -- action panel
  local p = CreateFrame("Frame", nil, f)
  p:SetPoint("TOPLEFT", f, "TOPLEFT", 16, -92 - ROWS * ROWH - 8)
  p:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -16, 16)
  p:SetBackdrop(PANEL_BACKDROP)
  p:SetBackdropColor(0, 0, 0, 0.6)
  f.panel = p

  f.pTitle = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  f.pTitle:SetPoint("TOPLEFT", 10, -10)
  f.pTitle:SetWidth(520); f.pTitle:SetHeight(14); f.pTitle:SetJustifyH("LEFT")

  f.lines = {}
  for i = 1, 8 do
    local l = CreateFrame("Button", nil, p)
    l:SetPoint("TOPLEFT", 12, -30 - (i - 1) * 13)
    l:SetWidth(520); l:SetHeight(13)
    l:RegisterForClicks("RightButtonUp")
    l.text = l:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    l.text:SetPoint("LEFT", l, "LEFT", 0, 0)
    l.text:SetWidth(430); l.text:SetHeight(13)
    l.text:SetJustifyH("LEFT")
    l:EnableMouse(false)
    -- announce button: "<item> goes to <player>" in raid chat
    local ann = CreateFrame("Button", nil, l, "UIPanelButtonTemplate")
    ann:SetWidth(84); ann:SetHeight(14)
    ann:SetPoint("RIGHT", l, "RIGHT", 0, 0)
    ann:SetText("Announce")
    ann:SetScript("OnClick", function(self)
      local ln = self:GetParent()
      if not (ln.entry and ln.who and ln.link) then return end
      local e = ln.entry
      assign(e, ln.who)              -- announces in raid chat; guest flag follows the roster
      state.sel = nil
      refresh()
    end)
    ann:Hide()
    l.ann = ann
    l:SetScript("OnClick", function(self, button)
      if self.who and button == "RightButton" then playerMenu(self.who) end
    end)
    l:SetScript("OnEnter", function(self)
      if not self.link then return end
      local str = self.link:match("|H(item:[^|]+)|h")
      if not str then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetHyperlink(str)
      -- further items of this player are listed below the first one
      for i = 2, #(self.links or {}) do
        GameTooltip:AddLine(self.links[i]:match("|h%[(.-)%]|h") or self.links[i], 1, 1, 1)
      end
      GameTooltip:Show()
    end)
    l:SetScript("OnLeave", function() GameTooltip:Hide() end)
    f.lines[i] = l
  end

  -- notes (player panel only)
  local nb = CreateFrame("Frame", nil, p)
  nb:SetPoint("TOPLEFT", p, "TOPLEFT", 10, -88)
  nb:SetWidth(528); nb:SetHeight(62)
  nb:SetBackdrop(PANEL_BACKDROP)
  nb:SetBackdropColor(0, 0, 0, 0.6)
  local nsf = CreateFrame("ScrollFrame", "LootLedgerNotesScroll", nb, "UIPanelScrollFrameTemplate")
  nsf:SetPoint("TOPLEFT", 6, -6)
  nsf:SetPoint("BOTTOMRIGHT", -26, 6)
  local neb = CreateFrame("EditBox", nil, nsf)
  neb:SetMultiLine(true)
  neb:SetFontObject(ChatFontNormal)
  neb:SetWidth(496); neb:SetHeight(200)
  neb:SetAutoFocus(false)
  neb:SetMaxLetters(500)
  neb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  neb:SetScript("OnEditFocusLost", function() saveNotes() end)
  nsf:SetScrollChild(neb)
  f.notesFrame = nb
  f.notesBox = neb
  nb:Hide()

  f.btn = {}
  for i = 1, 6 do
    local b = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    b:SetWidth(170); b:SetHeight(24)
    b:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", 10 + ((i - 1) % 3) * 176, 10 + math.floor((i - 1) / 3) * 28)
    f.btn[i] = b
  end
  local tick = 0
  f:SetScript("OnUpdate", function(self, el)
    tick = tick + el
    if tick >= 1 then
      tick = 0
      if state.tab == "loot" then refresh() end
    end
  end)
  f:Hide()
end

local function toggleUI()
  if not f then createUI() end
  if f:IsShown() then f:Hide() else f:Show() end
end

---------------------------------------------------------------------
-- Minimap button (bag icon, drag to move around the minimap)
---------------------------------------------------------------------
local mini
local function placeMini()
  local r = math.rad(db.minimapAngle or 215)
  mini:ClearAllPoints()
  mini:SetPoint("CENTER", Minimap, "CENTER", math.cos(r) * 80, math.sin(r) * 80)
end

local function createMinimap()
  mini = CreateFrame("Button", "LootLedgerMinimapButton", Minimap)
  mini:SetWidth(32); mini:SetHeight(32)
  mini:SetFrameStrata("MEDIUM"); mini:SetFrameLevel(8)
  mini:SetMovable(true)
  mini:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  mini:RegisterForDrag("LeftButton")
  local icon = mini:CreateTexture(nil, "BACKGROUND")
  icon:SetWidth(20); icon:SetHeight(20)
  icon:SetPoint("CENTER", 0, 1)
  icon:SetTexture("Interface\\Icons\\INV_Misc_Bag_08")
  local border = mini:CreateTexture(nil, "OVERLAY")
  border:SetWidth(54); border:SetHeight(54)
  border:SetPoint("TOPLEFT", 0, 0)
  border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
  mini:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
  mini:SetScript("OnClick", function(self, button)
    if button == "RightButton" then
      if not f then createUI() end
      state.tab = "home"
      f:Show()
      refresh()
    else
      toggleUI()
    end
  end)
  mini:SetScript("OnDragStart", function(self)
    self:SetScript("OnUpdate", function()
      local cx, cy = GetCursorPosition()
      local s = Minimap:GetEffectiveScale()
      cx, cy = cx / s, cy / s
      local mx, my = Minimap:GetCenter()
      db.minimapAngle = math.deg(math.atan2(cy - my, cx - mx))
      placeMini()
    end)
  end)
  mini:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
  mini:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:SetText("LootLedger")
    GameTooltip:AddLine("Left-click: open / close", 0.8, 0.8, 0.8)
    GameTooltip:AddLine("Right-click: home page", 0.8, 0.8, 0.8)
    GameTooltip:AddLine("Drag: move button", 0.6, 0.6, 0.6)
    GameTooltip:Show()
  end)
  mini:SetScript("OnLeave", function() GameTooltip:Hide() end)
  placeMini()
  showIf(mini, not db.minimapHidden)
end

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
-- "SFS" and "Shadowfrost Shard" are the same item
local function normName(n)
  local u = trim(n):upper()
  if u == "SFS" or u == "SHADOWFROST SHARD" then return "Shadowfrost Shard" end
  return trim(n)
end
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

local function parseText(text, defZone, dy, dmo, dd, seq0)
  local res = { entries = {}, strong = {}, weak = {}, votes = {}, skipped = {} }
  local cy, nowt = tonumber(date("%Y")), time()
  local y, mo, d = dy, dmo, dd
  local zone, seq = defZone or "Imported", seq0 or 0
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
                  name = normName(it.name), hc = hc, zone = zone,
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
  res.seq = seq
  return res
end

-- "Alt X" hints are certain; plain "Name (Other)" pairs are resolved by how
-- often a name appears in parentheses (the more, the more likely it is the main).
local function resolveAliases(res)
  -- start from links that already exist (manual or earlier imports), then add certain hints
  local map, isMain = {}, {}
  for alt, main in pairs(db.alts) do map[alt] = main isMain[main] = true end
  for alt, main in pairs(res.strong) do
    if alt ~= main and not map[alt] then map[alt] = main end
    isMain[main] = true
  end
  local function root(n)
    local guard = 0
    while map[n] and guard < 10 do n = map[n] guard = guard + 1 end
    return n
  end
  for _, p in ipairs(res.weak) do
    local ra, rb = root(p.a), root(p.b)
    if ra ~= rb then
      local winner
      if isMain[ra] and not isMain[rb] then winner = ra
      elseif isMain[rb] and not isMain[ra] then winner = rb
      elseif (res.votes[ra] or 0) > (res.votes[rb] or 0) then winner = ra
      else winner = rb end            -- tie: the parenthesized name wins
      map[winner == ra and rb or ra] = winner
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

local function runImport(parts, y, mo, d)
  local res = { entries = {}, strong = {}, weak = {}, votes = {}, skipped = {} }
  local seq = 0
  for _, part in ipairs(parts) do
    if trim(part.text) ~= "" then
      local r = parseText(part.text, part.zone, y, mo, d, seq)
      seq = r.seq
      for _, s in ipairs(r.entries) do tinsert(res.entries, s) end
      for a, m in pairs(r.strong) do res.strong[a] = m end
      for _, w in ipairs(r.weak) do tinsert(res.weak, w) end
      for n, v in pairs(r.votes) do res.votes[n] = (res.votes[n] or 0) + v end
      for _, s in ipairs(r.skipped) do tinsert(res.skipped, s) end
    end
  end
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
        link = (s.name == "Shadowfrost Shard" and "|cffff8000[" or "|cffa335ee[") .. s.name .. "]|r" .. (s.hc and " |cffff8000HC|r" or ""),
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

---------------------------------------------------------------------
-- Import / remove dialog
---------------------------------------------------------------------
local importFrame

local function fmtDate(t) return date("%d.%m.%Y", t) end

-- accepts DD.MM.YYYY, DD.MM.YY, DD.MM. (current year) and YYYY-MM-DD
local function parseDateInput(str)
  str = trim(str or "")
  local y, mo, d
  local a, b, c = str:match("^(%d%d?)%.(%d%d?)%.?(%d*)$")
  if a then
    d, mo = tonumber(a), tonumber(b)
    y = (c ~= "" and tonumber(c)) or tonumber(date("%Y"))
    if y < 100 then y = 2000 + y end
  else
    local y2, m2, d2 = str:match("^(%d%d%d%d)%-(%d%d?)%-(%d%d?)$")
    if y2 then y, mo, d = tonumber(y2), tonumber(m2), tonumber(d2) end
  end
  if not y then return nil end
  local t = time({ year = y, month = mo, day = d, hour = 12 })
  if not t or tonumber(date("%d", t)) ~= d or tonumber(date("%m", t)) ~= mo then return nil end
  return y, mo, d, t
end

local function dayKey(y, mo, d) return string.format("%04d-%02d-%02d", y, mo, d) end

local function countDay(key, zone)
  local n = 0
  for _, e in ipairs(db.entries) do
    if e.day == key and (not zone or e.zone == zone) then n = n + 1 end
  end
  return n
end

local function removeDay(key, zone)
  local n = 0
  for i = #db.entries, 1, -1 do
    local e = db.entries[i]
    if e.day == key and (not zone or e.zone == zone) then
      tremove(db.entries, i)
      n = n + 1
    end
  end
  state.sel = nil
  msg(string.format("Removed %d entries on %s%s. You can import them again.", n, key, zone and (" (" .. zone .. ")") or ""))
  refresh()
end

local function wipeLog()
  local n = #db.entries
  db.entries = {}
  db.lastImport = nil
  state.sel = nil
  state.day = nil
  state.zone = nil
  msg("Log erased (" .. n .. " entries). Alts and players were kept.")
  refresh()
end

StaticPopupDialogs["LOOTLEDGER_REMOVE"] = {
  text = "%s", button1 = ACCEPT, button2 = CANCEL,
  OnAccept = function(self)
    local d = self.data
    if d then removeDay(d.day, d.zone) end
  end,
  timeout = 0, whileDead = 1, hideOnEscape = 1,
}

StaticPopupDialogs["LOOTLEDGER_WIPE"] = {
  text = "%s", button1 = ACCEPT, button2 = CANCEL,
  OnAccept = function() wipeLog() end,
  timeout = 0, whileDead = 1, hideOnEscape = 1,
}

-- zone nil = the whole day (both raids)
local function askRemove(zone)
  local y, mo, d = parseDateInput(importFrame.dateBox:GetText())
  if not y then
    msg("Invalid date. Use DD.MM.YYYY, for example " .. fmtDate(time()) .. ".")
    return
  end
  local key = dayKey(y, mo, d)
  local n = countDay(key, zone)
  if n == 0 then
    msg("Nothing to remove on " .. key .. (zone and (" in " .. zone) or "") .. ".")
    return
  end
  StaticPopup_Show("LOOTLEDGER_REMOVE",
    string.format("Remove %d entries on %s%s? This cannot be undone.", n, key, zone and (" in " .. zone) or " (both raids)"),
    nil, { day = key, zone = zone })
end

local IMPORT_SECTIONS = {
  { zone = "The Ruby Sanctum", label = "The Ruby Sanctum  (one item per line: [Item] - Player)" },
  { zone = "Icecrown Citadel", label = "Icecrown Citadel  (one item per line: [Item] - Player)" },
}

showImport = function()
  if not importFrame then
    local w = CreateFrame("Frame", "LootLedgerImport", UIParent)
    w:SetWidth(540); w:SetHeight(530)
    w:SetPoint("CENTER")
    w:SetFrameStrata("FULLSCREEN_DIALOG")
    w:SetBackdrop(DIALOG_BACKDROP)
    w:SetMovable(true); w:EnableMouse(true); w:RegisterForDrag("LeftButton")
    w:SetScript("OnDragStart", w.StartMoving)
    w:SetScript("OnDragStop", w.StopMovingOrSizing)
    tinsert(UISpecialFrames, "LootLedgerImport")

    local title = w:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOP", 0, -16)
    title:SetText("LootLedger - Import / Remove")
    local close = CreateFrame("Button", nil, w, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -6, -6)

    -- date row: type a date or step with < > / Today
    local dl = w:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    dl:SetPoint("TOPLEFT", 24, -50)
    dl:SetText("Date:")
    local dateBox = CreateFrame("EditBox", "LootLedgerImportDate", w, "InputBoxTemplate")
    dateBox:SetWidth(92); dateBox:SetHeight(20)
    dateBox:SetPoint("LEFT", dl, "RIGHT", 12, 0)
    dateBox:SetAutoFocus(false)
    dateBox:SetMaxLetters(10)
    dateBox:SetText(fmtDate(time()))
    dateBox:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    dateBox:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    w.dateBox = dateBox

    local function step(delta)
      local _, _, _, t = parseDateInput(dateBox:GetText())
      dateBox:SetText(fmtDate((t or time()) + delta * 86400))
    end
    local function dBtn(text, width, anchor, fn)
      local b = CreateFrame("Button", nil, w, "UIPanelButtonTemplate")
      b:SetWidth(width); b:SetHeight(22)
      b:SetPoint("LEFT", anchor, "RIGHT", 6, 0)
      b:SetText(text)
      b:SetScript("OnClick", fn)
      return b
    end
    local prevB = dBtn("<", 26, dateBox, function() step(-1) end)
    local nextB = dBtn(">", 26, prevB, function() step(1) end)
    dBtn("Today", 56, nextB, function() dateBox:SetText(fmtDate(time())) end)
    local dhint = w:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    dhint:SetPoint("LEFT", nextB, "RIGHT", 70, 0)
    dhint:SetText("DD.MM.YYYY - used for import and remove")

    w.boxes = {}
    local top = -84
    for i, sec in ipairs(IMPORT_SECTIONS) do
      local lab = w:CreateFontString(nil, "OVERLAY", "GameFontNormal")
      lab:SetPoint("TOPLEFT", 24, top)
      lab:SetText(sec.label)
      local bg = CreateFrame("Frame", nil, w)
      bg:SetPoint("TOPLEFT", w, "TOPLEFT", 22, top - 18)
      bg:SetWidth(496); bg:SetHeight(140)
      bg:SetBackdrop(PANEL_BACKDROP)
      bg:SetBackdropColor(0, 0, 0, 0.6)
      local sf = CreateFrame("ScrollFrame", "LootLedgerImportScroll" .. i, bg, "UIPanelScrollFrameTemplate")
      sf:SetPoint("TOPLEFT", 8, -8)
      sf:SetPoint("BOTTOMRIGHT", -28, 8)
      local eb = CreateFrame("EditBox", nil, sf)
      eb:SetMultiLine(true)
      eb:SetFontObject(ChatFontNormal)
      eb:SetWidth(440); eb:SetHeight(800)
      eb:SetAutoFocus(false)
      eb:SetMaxLetters(0)
      eb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
      if ScrollingEdit_OnCursorChanged then eb:SetScript("OnCursorChanged", ScrollingEdit_OnCursorChanged) end
      sf:SetScrollChild(eb)
      w.boxes[i] = eb
      top = top - 170
    end

    local function mkBtn(text, width, point, rel, relPoint, x, y, fn)
      local b = CreateFrame("Button", nil, w, "UIPanelButtonTemplate")
      b:SetWidth(width); b:SetHeight(24)
      b:SetPoint(point, rel, relPoint, x, y)
      b:SetText(text)
      b:SetScript("OnClick", fn)
      return b
    end

    -- bottom row 1: import / undo / close
    local ok = mkBtn("Import", 110, "BOTTOMLEFT", w, "BOTTOMLEFT", 24, 18, function()
      local y, mo, d = parseDateInput(dateBox:GetText())
      if not y then
        msg("Invalid date. Use DD.MM.YYYY, for example " .. fmtDate(time()) .. ".")
        return
      end
      local parts = {}
      for i, sec in ipairs(IMPORT_SECTIONS) do
        parts[i] = { text = w.boxes[i]:GetText() or "", zone = sec.zone }
      end
      runImport(parts, y, mo, d)
      for i = 1, #IMPORT_SECTIONS do w.boxes[i]:SetText("") end
      w:Hide()
    end)
    local undo = mkBtn("Undo last import", 130, "LEFT", ok, "RIGHT", 8, 0, function() undoImport() end)
    mkBtn("Close", 90, "LEFT", undo, "RIGHT", 8, 0, function() w:Hide() end)

    -- bottom row 2: remove
    local rs = mkBtn("Remove Ruby Sanctum", 150, "BOTTOMLEFT", w, "BOTTOMLEFT", 24, 52, function() askRemove("The Ruby Sanctum") end)
    local ic = mkBtn("Remove Icecrown", 130, "LEFT", rs, "RIGHT", 8, 0, function() askRemove("Icecrown Citadel") end)
    local dy = mkBtn("Remove this day", 120, "LEFT", ic, "RIGHT", 8, 0, function() askRemove(nil) end)
    mkBtn("Erase all", 80, "LEFT", dy, "RIGHT", 8, 0, function()
      StaticPopup_Show("LOOTLEDGER_WIPE", "Erase the whole raid log (" .. #db.entries .. " entries)? Alts and players stay. This cannot be undone.")
    end)
    importFrame = w
  end
  importFrame:Show()
end

---------------------------------------------------------------------
-- Guild mode (1.1): Loot Council votes over addon messages
-- The guild owner runs the votes. Council members see a small vote
-- window and send one vote each. Votes are counted per main character.
---------------------------------------------------------------------
local PREFIX = "LootLedger"
local SEND_MAX = 250
local QUALITY_HEX = { [2] = "ff1eff00", [3] = "ff0070dd", [4] = "ffa335ee", [5] = "ffff8000" }
local sendQueue, sendClock = {}, 0
local guildRound = nil      -- the vote round this client sees
local voteFrame

local function stripRealm(n) return n and (n:gsub("%-.*$", "")) end

local function splitBy(s, sep)
  local t = {}
  for part in (s .. sep):gmatch("(.-)" .. sep) do tinsert(t, part) end
  return t
end

local function contains(list, v)
  for _, x in ipairs(list) do if x == v then return true end end
  return false
end

local function isOwner() return db.guild ~= nil and mainOf(me()) == db.guild.owner end
G.isOwner = isOwner
local function isCouncil(name) return db.guild ~= nil and db.guild.council[mainOf(name)] == true end

local function councilSize()
  local n = 0
  for _ in pairs(db.guild.council) do n = n + 1 end
  return n
end

-- raid or party if we are in one, otherwise the guild channel
local function groupChannel()
  if GetNumRaidMembers() > 0 then return "RAID" end
  if GetNumPartyMembers() > 0 then return "PARTY" end
  if IsInGuild() then return "GUILD" end
  return nil
end

local function enqueue(text, channel, target)
  if #text > SEND_MAX then msg("Internal: addon message too long, not sent.") return end
  tinsert(sendQueue, { text, channel, target })
end

local function toGroup(text)
  local ch = groupChannel()
  if ch then enqueue(text, ch) end
end

local function toPlayer(name, text) enqueue(text, "WHISPER", name) end
local function toOwner(text) if db.guild then toPlayer(db.guild.owner, text) end end

-- one message per tick keeps us well below the addon message throttle
function G.pump(el)
  sendClock = sendClock + el
  if sendClock < 0.1 then return end
  sendClock = 0
  local item = table.remove(sendQueue, 1)
  if item then SendAddonMessage(PREFIX, item[1], item[2], item[3]) end
end

-- owner: send the council list and the alt links (target nil = whole group)
local function sendCouncil(target)
  local function send(t) if target then toPlayer(target, t) else toGroup(t) end end
  send("CL")
  for m in pairs(db.guild.council) do send("CM^" .. m) end
  for a, m in pairs(db.alts) do send("CA^" .. a .. "^" .. m) end
end

function G.sync()
  if isOwner() then sendCouncil() end
end

local function linkFor(id, name, q)
  local col = QUALITY_HEX[q] or QUALITY_HEX[4]
  return "|c" .. col .. "|Hitem:" .. id .. ":0:0:0:0:0:0:0:80|h[" .. name .. "]|h|r"
end

-- owner: one round per item and vote; the round id changes on every (re-)vote
local function sendRound(e, target)
  local r = e.round
  local id = e.link:match("item:(%d+)") or "0"
  local name = e.link:match("%[(.-)%]") or "?"
  local text = "RS^" .. r.rid .. "^" .. id .. "^" .. name .. "^" .. (e.q or 4) .. "^" .. table.concat(r.cands, ",")
  if target then toPlayer(target, text) else toGroup(text) end
end

-- counts per candidate; a tie or no votes gives no best candidate
local function tally(r)
  local counts, total = {}, 0
  for _, c in pairs(r.votes) do
    counts[c] = (counts[c] or 0) + 1
    total = total + 1
  end
  local best, bestN, tie = nil, 0, false
  for _, c in ipairs(r.cands) do
    local n = counts[c] or 0
    if n > bestN then best, bestN, tie = c, n, false
    elseif n == bestN and n > 0 then tie = true end
  end
  return { counts = counts, total = total, council = councilSize(), best = (not tie) and best or nil, tie = tie }
end

local function ready(r, t)
  return r.closed or t.total >= t.council
end

-- owner: a vote arrives; one vote per main, a later vote replaces the earlier one
local function ownerVote(voter, rid, cand)
  local e
  for _, x in ipairs(db.entries) do
    if x.round and x.round.rid == rid and x.state == "council" then e = x break end
  end
  if not e or e.round.closed or e.round.result then return end
  local main = mainOf(voter)
  if not db.guild.council[main] or not contains(e.round.cands, cand) then return end
  e.round.votes[main] = cand
  refresh()
end

function G.roundText(e)
  local r = e.round
  if not r then return nil end
  if r.result then return "|cff40ff40Winner: " .. r.result .. "|r" end
  local t = tally(r)
  if t.tie then return "|cffff8000Tie - re-vote|r" end
  if t.best and ready(r, t) then return "|cff40ff40Winner: " .. t.best .. "|r (ready)" end
  return "Votes " .. t.total .. "/" .. t.council
end

-- owner: start a vote for the posted candidates (also used for re-votes)
function G.startVote(e)
  if not isOwner() then return end
  if not e.posts or next(e.posts) == nil then
    msg("Nobody has posted an item yet. Players post their item in chat first.")
    return
  end
  local seen, cands = {}, {}
  for poster in pairs(e.posts) do
    local m = mainOf(poster)
    if not seen[m] then seen[m] = true tinsert(cands, m) end
  end
  table.sort(cands)
  while #cands > 12 do table.remove(cands) end
  db.guild.seq = (db.guild.seq or 0) + 1
  e.round = { rid = tostring(db.guild.seq), cands = cands, votes = {} }
  guildRound = { rid = e.round.rid, link = e.link, cands = cands, owner = true }
  sendRound(e)
  msg("Vote started for " .. e.link .. " with " .. #cands .. " candidate(s).")
  if isCouncil(me()) then G.showVote() end
  refresh()
end

-- owner: close the vote, the majority so far counts
function G.closeVote(e)
  if not isOwner() or not e.round or e.round.closed then return end
  e.round.closed = true
  toGroup("RC^" .. e.round.rid)
  if guildRound and guildRound.rid == e.round.rid then guildRound.closed = true end
  G.refreshVote()
  refresh()
end

-- owner: announce the winner, which also assigns the item
function G.announceWinner(e)
  local r = e.round
  if not isOwner() or not r or r.result then return end
  local t = tally(r)
  if not t.best then
    msg("No clear winner (no votes or a tie). Start a re-vote.")
    return
  end
  if not ready(r, t) then
    msg("Not all council members have voted yet. Close the vote to use the current majority.")
    return
  end
  r.result = t.best
  toGroup("RE^" .. r.rid .. "^" .. t.best)
  if guildRound and guildRound.rid == r.rid then guildRound.result = t.best end
  assign(e, t.best)
  G.refreshVote()
  refresh()
end

-- council member: the vote window
local function castVote(cand)
  if not guildRound or guildRound.closed or guildRound.result then return end
  guildRound.myVote = cand
  if guildRound.owner then ownerVote(me(), guildRound.rid, cand)
  else toOwner("V^" .. guildRound.rid .. "^" .. cand) end
  G.refreshVote()
end

function G.refreshVote()
  if not voteFrame or not guildRound then return end
  voteFrame.title:SetText(guildRound.link)
  local s
  if guildRound.result then s = "|cff40ff40Winner: " .. guildRound.result .. "|r"
  elseif guildRound.closed then s = "|cffff8000Vote closed.|r"
  elseif guildRound.myVote then s = "Your vote: |cff40ff40" .. guildRound.myVote .. "|r (click another to change)"
  else s = "Click a candidate. One vote each." end
  voteFrame.status:SetText(s)
  for i, b in ipairs(voteFrame.cands) do
    local c = guildRound.cands[i]
    if c then
      b.cand = c
      b:SetText((c == guildRound.myVote and "> " or "") .. c)
      b:Show()
      if guildRound.result or guildRound.closed then b:Disable() else b:Enable() end
    else
      b:Hide()
    end
  end
end

local function createVoteFrame()
  voteFrame = CreateFrame("Frame", "LootLedgerVote", UIParent)
  voteFrame:SetWidth(270); voteFrame:SetHeight(92 + 8 * 26)
  voteFrame:SetPoint("CENTER", 0, 140)
  voteFrame:SetFrameStrata("DIALOG")
  voteFrame:SetBackdrop(PANEL_BACKDROP)
  voteFrame:SetBackdropColor(0, 0, 0, 0.9)
  voteFrame:SetMovable(true); voteFrame:EnableMouse(true); voteFrame:RegisterForDrag("LeftButton")
  voteFrame:SetScript("OnDragStart", voteFrame.StartMoving)
  voteFrame:SetScript("OnDragStop", voteFrame.StopMovingOrSizing)
  voteFrame.title = voteFrame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  voteFrame.title:SetPoint("TOPLEFT", 12, -12); voteFrame.title:SetWidth(246); voteFrame.title:SetJustifyH("LEFT")
  voteFrame.status = voteFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  voteFrame.status:SetPoint("TOPLEFT", 12, -32); voteFrame.status:SetWidth(246); voteFrame.status:SetJustifyH("LEFT")
  voteFrame.cands = {}
  for i = 1, 8 do
    local b = CreateFrame("Button", nil, voteFrame, "UIPanelButtonTemplate")
    b:SetWidth(230); b:SetHeight(22)
    b:SetPoint("TOPLEFT", 18, -58 - (i - 1) * 26)
    b:SetScript("OnClick", function(self) castVote(self.cand) end)
    b:Hide()
    voteFrame.cands[i] = b
  end
  local close = CreateFrame("Button", nil, voteFrame, "UIPanelButtonTemplate")
  close:SetWidth(70); close:SetHeight(20)
  close:SetPoint("BOTTOMRIGHT", -12, 10)
  close:SetText("Close")
  close:SetScript("OnClick", function() voteFrame:Hide() end)
  voteFrame:Hide()
end

function G.showVote()
  if not voteFrame then createVoteFrame() end
  G.refreshVote()
  voteFrame:Show()
end

-- addon messages from the owner and from council members
local function onAddon(prefix, text, channel, sender)
  if prefix ~= PREFIX or not sender or not db.guild then return end
  sender = stripRealm(sender)
  local p = splitBy(text, "^")
  local op = p[1]
  if op == "Q" then
    if isOwner() then
      db.guild.joined = db.guild.joined or {}
      if not isCouncil(sender) then
        db.guild.joined[sender] = true
        msg(sender .. " joined the guild. Add them to the Loot Council in the Guild tab.")
        refresh()
      end
      sendCouncil(sender)
      for _, e in ipairs(db.entries) do
        if e.round and e.state == "council" and not e.round.closed and not e.round.result then
          sendRound(e, sender)
        end
      end
    end
    return
  end
  if op == "V" then
    if isOwner() then ownerVote(sender, p[2], p[3]) end
    return
  end
  if sender == me() then return end            -- our own group messages
  if sender ~= db.guild.owner then return end   -- everything else comes from the owner only
  if op == "CL" then
    db.guild.council = {}
  elseif op == "CM" then
    db.guild.council[p[2]] = true
  elseif op == "CA" then
    db.alts[p[2]] = p[3]
  elseif op == "RS" then
    guildRound = {
      rid = p[2], link = linkFor(p[3], p[4], tonumber(p[5])), cands = splitBy(p[6] or "", ","), owner = false,
    }
    if isCouncil(me()) then G.showVote() end
  elseif op == "RC" then
    if guildRound and guildRound.rid == p[2] then
      guildRound.closed = true
      G.refreshVote()
    end
  elseif op == "RE" then
    if guildRound and guildRound.rid == p[2] then
      guildRound.result = p[3]
      G.refreshVote()
    end
  end
  refresh()
end
G.onAddon = onAddon

-- guild commands
function G.create(name)
  if db.guild then msg("You are already in a guild. Use /ll guild leave first.") return end
  if name:find(":") or name:find("%^") then msg("The guild name must not contain ':' or '^'.") return end
  db.guild = { name = name, owner = mainOf(me()), council = {}, seq = 0 }
  msg("Guild " .. name .. " created. Invite code: " .. G.inviteCode())
  refresh()
end

function G.inviteCode()
  return "LL1:" .. db.guild.name .. ":" .. db.guild.owner
end

-- the join line as text the user can copy (Ctrl+C) and send to someone
local inviteText = ""
StaticPopupDialogs["LOOTLEDGER_INVITE"] = {
  text = "Copy this line (Ctrl+C) and send it to the player:",
  button1 = CLOSE, hasEditBox = 1, maxLetters = 200,
  OnShow = function(self)
    self.editBox:SetText(inviteText)
    self.editBox:HighlightText()
    self.editBox:SetFocus()
  end,
  EditBoxOnEscapePressed = function(self) self:GetParent():Hide() end,
  EditBoxOnEnterPressed = function(self) self:GetParent():Hide() end,
  timeout = 0, whileDead = 1, hideOnEscape = 1,
}

function G.showInvite()
  if not db.guild then return end
  inviteText = "/ll join " .. G.inviteCode()
  StaticPopup_Show("LOOTLEDGER_INVITE")
end

function G.join(code)
  local name, owner = (code or ""):match("^LL1:([^:]+):([^:]+)$")
  if not name then msg("Invalid invite code. Format: LL1:<Guild>:<Owner>") return end
  db.guild = { name = name, owner = owner, council = {}, seq = 0 }
  toOwner("Q")
  msg("Joined " .. name .. " (owner " .. owner .. "). Waiting for the council list ...")
  refresh()
end

function G.setCouncil(name, on)
  if not isOwner() then msg("Only the guild owner changes the council.") return end
  local main = mainOf(name)
  db.guild.council[main] = on and true or nil
  db.guild.joined = db.guild.joined or {}
  db.guild.joined[name] = nil
  db.guild.joined[main] = nil
  sendCouncil()
  if on then
    local target = name ~= main and name or main
    sendCouncil(target)
    for _, e in ipairs(db.entries) do
      if e.round and e.state == "council" and not e.round.closed and not e.round.result then
        sendRound(e, target)
      end
    end
  end
  msg(main .. (on and " is now on the Loot Council." or " was removed from the Loot Council."))
  refresh()
end

function G.leave()
  db.guild = nil
  guildRound = nil
  msg("You left the guild.")
  refresh()
end


-- panel for the Guild tab
function G.panel()
  if not db.guild then
    f.pTitle:SetText("No guild yet")
    setLines({
      "Create a guild (you become its owner), or join one with an invite code.",
      "Commands: /ll guild create <Name>   /ll join LL1:<Guild>:<Owner>",
    })
    setBtn(1, "Create guild ...", function() StaticPopup_Show("LOOTLEDGER_GUILD") end)
    for i = 2, 6 do setBtn(i) end
    return
  end
  f.pTitle:SetText(db.guild.name .. "   owner: " .. db.guild.owner .. (isOwner() and " (you)" or ""))
  setLines({
    "Loot Council members: " .. councilSize() .. "   (one vote each; alts count for their main)",
    isOwner() and "Click a joined player to add them, a council member to remove them. Or type a name below."
      or (isCouncil(me()) and "You are on the Loot Council and can vote." or "You joined. The owner adds you to the Loot Council."),
    isOwner() and ("Invite code: |cffffd100" .. G.inviteCode() .. "|r  - council members join with /ll join " .. G.inviteCode())
      or "Council members are listed below. Your vote window opens when a vote starts.",
  })
  if isOwner() then
    setBtn(1, "Add council member ...", function()
      askName("Name of the council member (main character):", function(n) G.setCouncil(n, true) end)
    end)
  else
    setBtn(1)
  end
  setBtn(2, "Leave guild", function() G.leave() end)
  setBtn(3, "Copy invite link ...", function() G.showInvite() end)
  for i = 4, 6 do setBtn(i) end
end

-- detail panel for an item that is in a council vote (owner)
function G.councilPanel(e)
  f.pTitle:SetText(e.link .. "  " .. modeText(e) .. "  - |cffffd100Loot Council vote|r")
  local r = e.round
  local lines = {}
  if r then
    local t = tally(r)
    local parts = {}
    for _, c in ipairs(r.cands) do tinsert(parts, c .. " " .. (t.counts[c] or 0)) end
    lines[#lines + 1] = "Votes " .. t.total .. " of " .. t.council .. " council members:   " ..
      (#parts > 0 and table.concat(parts, "   ") or "-")
    lines[#lines + 1] = "Status: " .. (G.roundText(e) or "")
  else
    lines[#lines + 1] = "No vote yet. Players post their item in chat, then press 'Start vote'."
  end
  for _, l in ipairs(postLines(e)) do
    if #lines < 8 then lines[#lines + 1] = l end
  end
  setLines(lines)
  setBtn(1, r and "Re-vote" or "Start vote", function() G.startVote(e) end)
  local open = r and not r.closed and not r.result
  setBtn(2, open and "Close vote" or nil, function() G.closeVote(e) end)
  local t = r and tally(r)
  local canAnnounce = r and not r.result and t.best and ready(r, t)
  setBtn(3, canAnnounce and "Announce winner" or nil, function() G.announceWinner(e) end)
  setBtn(4, "Assign ...", function() showMenu(assignItems(e)) end)
  setBtn(5, "Reset", function() resetEntry(e) refresh() end)
  setBtn(6)
end

StaticPopupDialogs["LOOTLEDGER_GUILD"] = {
  text = "Name of your guild (for example ShadowHearts):", button1 = ACCEPT, button2 = CANCEL,
  hasEditBox = 1, maxLetters = 32,
  OnAccept = function(self)
    local n = (self.editBox:GetText() or ""):match("^%s*(.-)%s*$")
    if n ~= "" then G.create(n) end
  end,
  EditBoxOnEnterPressed = function(self)
    local n = (self:GetText() or ""):match("^%s*(.-)%s*$")
    if n ~= "" then G.create(n) end
    self:GetParent():Hide()
  end,
  timeout = 0, whileDead = 1, hideOnEscape = 1,
}

---------------------------------------------------------------------
-- Events & slash commands
---------------------------------------------------------------------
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
ev:SetScript("OnEvent", function(self, event, a1, a2, a3, a4)
  if event == "ADDON_LOADED" and a1 == ADDON then
    LootLedgerDB = LootLedgerDB or {}
    db = LootLedgerDB
    db.alts = db.alts or {}
    db.core = db.core or {}
    db.players = db.players or {}
    if db.on == nil then db.on = true end
    if db.minq == nil or (db.minq < 4 and not db.minqSet) then db.minq = 4 end   -- default: epic
    db.scope = db.scope or "25"
    db.minimapAngle = db.minimapAngle or 215
    migrate()
    for _, e in ipairs(db.entries) do
      if e.state == "rolling" then e.state = "open" end
    end
    self:RegisterEvent("LOOT_OPENED")
    self:RegisterEvent("CHAT_MSG_LOOT")
    self:RegisterEvent("CHAT_MSG_SYSTEM")
    self:RegisterEvent("CHAT_MSG_RAID")
    self:RegisterEvent("CHAT_MSG_RAID_LEADER")
    self:RegisterEvent("CHAT_MSG_PARTY")
    self:RegisterEvent("CHAT_MSG_GUILD")
    self:RegisterEvent("GUILD_ROSTER_UPDATE")
    self:RegisterEvent("RAID_ROSTER_UPDATE")
    self:RegisterEvent("CHAT_MSG_ADDON")
    self:RegisterEvent("TRADE_SHOW")
    self:RegisterEvent("TRADE_ACCEPT_UPDATE")
    self:RegisterEvent("UI_INFO_MESSAGE")
    createMinimap()
    if IsInGuild() then GuildRoster() end
    msg("loaded. Type /ll or click the bag on the minimap.")
  elseif event == "LOOT_OPENED" then onLootOpened()
  elseif event == "CHAT_MSG_LOOT" then onChatLoot(a1)
  elseif event == "CHAT_MSG_SYSTEM" then onSystem(a1)
  elseif event == "CHAT_MSG_RAID" or event == "CHAT_MSG_RAID_LEADER"
      or event == "CHAT_MSG_PARTY" or event == "CHAT_MSG_GUILD" then onChatPost(a1, a2)
  elseif event == "GUILD_ROSTER_UPDATE" then updateGuild()
  elseif event == "RAID_ROSTER_UPDATE" then scanRaidClasses()
  elseif event == "CHAT_MSG_ADDON" then G.onAddon(a1, a2, a3, a4)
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
ev:SetScript("OnUpdate", function(self, el) G.pump(el) end)

SLASH_LOOTLEDGER1 = "/ll"
SLASH_LOOTLEDGER2 = "/lootledger"
SlashCmdList["LOOTLEDGER"] = function(input)
  local cmd, rest = (input or ""):match("^%s*(%S*)%s*(.-)%s*$")
  cmd = cmd:lower()
  if cmd == "" then toggleUI()
  elseif cmd == "home" then
    if not f then createUI() end
    state.tab = "home"; f:Show(); refresh()
  elseif cmd == "on" then db.on = true msg("Tracking ON.") refresh()
  elseif cmd == "off" then db.on = false msg("Tracking OFF.") refresh()
  elseif cmd == "add" then
    local n = 0
    for l in rest:gmatch(LINK_PAT) do addEntry(l, "Manual") n = n + 1 end
    if n == 0 then msg("Usage: /ll add [shift-click an item here]")
    else
      state.tab = "loot"
      msg(n .. " item(s) added.") refresh()
    end
  elseif cmd == "import" then
    if rest:lower() == "undo" then undoImport() else showImport() end
  elseif cmd == "minimap" then
    db.minimapHidden = not db.minimapHidden
    showIf(mini, not db.minimapHidden)
    msg("Minimap button " .. (db.minimapHidden and "hidden." or "shown."))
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
  elseif cmd == "join" then G.join(rest)
  elseif cmd == "guild" then
    local sub, arg = rest:match("^(%S*)%s*(.-)$")
    if sub == "create" and arg ~= "" then G.create(arg)
    elseif sub == "invite" and db.guild then G.showInvite()
    elseif sub == "leave" then G.leave()
    else msg(db.guild and ("Guild " .. db.guild.name .. ", owner " .. db.guild.owner) or "No guild. /ll guild create <Name> or /ll join <code>") end
  elseif cmd == "council" then
    local sub, arg = rest:match("^(%S*)%s*(.-)$")
    if sub == "add" and arg ~= "" then G.setCouncil(arg, true)
    elseif sub == "remove" and arg ~= "" then G.setCouncil(arg, false)
    else msg("Usage: /ll council add|remove <name>") end
  elseif cmd == "vote" then
    if guildRound then G.showVote() else msg("No vote is open.") end
  else
    msg("/ll | home | add [item] | import [undo] | on | off | minimap | quality N | scope 25|all | alt <alt> <main> | core <name>")
  end
end
