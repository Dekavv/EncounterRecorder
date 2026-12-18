-- EncounterRecorder: records combat events with ids and timestamps between a start and a stop, and summarizes how
-- often each NPC uses each ability (first use, count, interval, targets, stacks). Client 3.3.5a.

local ADDON = "EncounterRecorder"
local MAX_RECORDINGS = 30
local CLUSTER_GAP = 1.5   -- seconds without events before the next event counts as a new use of the ability
local CAST_WINDOW = 10    -- a cast start and its first effect within this window are one use
local LOG_PAGE = 300       -- log lines drawn at once; more freezes the client

local db, rec, view, t0, autoStarted
local lastHealth, lastStates = {}, {}
local L
local Refresh, UpdateRecIndicators

local f = CreateFrame("Frame")

local function SetLanguage(lang)
    if not EncounterRecorderLocales[lang] then lang = "en" end
    db.lang = lang
    L = EncounterRecorderLocales[lang]
end

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cff6d9cf0EncounterRecorder:|r " .. msg)
end

-- Creature entry from a 3.3.5 GUID (0xF130EEEEEE......); nil for players
local function Entry(guid)
    if not guid or guid == "" then return nil end
    local kind = guid:sub(3, 5)
    if kind == "F13" or kind == "F14" or kind == "F15" then
        return tonumber(guid:sub(7, 12), 16)
    end
end

local function Who(name, guid)
    if not name then return "-" end
    local e = Entry(guid)
    if e then return name .. "(" .. e .. ":" .. guid:sub(-6) .. ")" end
    return name
end

local function Clock(sec)
    sec = sec or 0
    return string.format("%02d:%04.1f", math.floor(sec / 60), sec % 60)
end

local function Now()
    return GetTime() - (t0 or GetTime())
end

local function Log(text)
    if not rec then return end
    local now = Now()
    rec.duration = now
    rec.lines[#rec.lines + 1] = date("%H:%M:%S") .. " +" .. Clock(now) .. " " .. text
end

local function CheckWorldStates()
    for i = 1, GetNumWorldStateUI() do
        local _, _, text = GetWorldStateUIInfo(i)
        if text and text ~= "" and lastStates[i] ~= text then
            lastStates[i] = text
            Log(L.state .. " " .. text)
        end
    end
end

-- Recording control ---------------------------------------------------------------------------

local function StartRecording(reason)
    if rec then return end
    local _, itype, diffIdx, diffName, maxPlayers = GetInstanceInfo()
    local zone = GetRealZoneText() or "?"
    if itype == "raid" or itype == "party" then
        local heroic = (itype == "raid" and diffIdx and diffIdx >= 3) or (itype == "party" and diffIdx == 2)
        zone = string.format("%s [%s%s]", zone, maxPlayers and maxPlayers > 0 and (maxPlayers .. " ") or "",
            heroic and L.heroic or L.normal)
    end
    rec = {
        start = date("%Y-%m-%d %H:%M:%S"), zone = zone, diffName = diffName, reason = reason,
        lines = {}, stats = {}, texts = {}, duration = 0,
    }
    table.insert(db.recordings, rec)
    while #db.recordings > MAX_RECORDINGS do table.remove(db.recordings, 1) end
    t0 = GetTime()
    view = rec
    wipe(lastHealth)
    wipe(lastStates)
    Log(string.format(L.rec_begin, GetRealZoneText() or "?", GetSubZoneText() or ""))
    local _, _, diff = GetInstanceInfo()
    Log(string.format(L.difficulty, tostring(diff)))
    CheckWorldStates()
    Print(L.rec_start)
    UpdateRecIndicators()
    Refresh()
end

local function StopRecording()
    if not rec then return end
    Log(L.rec_end)
    Print(string.format(L.rec_stop, Clock(rec.duration), #rec.lines))
    rec = nil
    autoStarted = nil
    UpdateRecIndicators()
    Refresh()
end

local function ToggleRecording()
    if rec then StopRecording() else StartRecording("manual") end
end

-- Ability statistics -------------------------------------------------------------------------

local COUNTED = {
    SPELL_CAST_START = true, SPELL_CAST_SUCCESS = true, SPELL_DAMAGE = true, SPELL_MISSED = true,
    SPELL_HEAL = true, SPELL_AURA_APPLIED = true, SPELL_AURA_APPLIED_DOSE = true, SPELL_SUMMON = true,
    SPELL_CREATE = true, SPELL_INSTAKILL = true, SPELL_INTERRUPT = true, SPELL_DISPEL = true,
    SPELL_LEECH = true, SPELL_DRAIN = true, SPELL_ENERGIZE = true,
}

local function Track(event, sGUID, sName, dGUID, dName, spellId, spellName, stacks)
    local entry = Entry(sGUID)
    if not entry or not COUNTED[event] or not spellId then return end
    local key = entry .. ":" .. spellId
    local st = rec.stats[key]
    if not st then
        st = { caster = sName or "?", entry = entry, spell = spellName, id = spellId, n = 0, targets = {}, unique = 0,
            maxPer = 0, maxStacks = 0, isum = 0 }
        rec.stats[key] = st
    end
    local now = Now()

    local continues = st.lastEv and now - st.lastEv <= CLUSTER_GAP
    if event ~= "SPELL_CAST_START" and st.pendingStart then
        if now - st.pendingStart <= CAST_WINDOW then continues = true end
        st.pendingStart = nil
    end
    if not continues then
        if st.n > 0 then
            local gap = now - st.last
            st.isum = st.isum + gap
            st.imin = math.min(st.imin or gap, gap)
            st.imax = math.max(st.imax or gap, gap)
        end
        st.n = st.n + 1
        st.first = st.first or now
        st.last = now
        st.cur = {}
        st.curN = 0
    end
    if event == "SPELL_CAST_START" then st.pendingStart = now end
    st.lastEv = now

    if dName and dGUID and dGUID ~= "" and event ~= "SPELL_CAST_START" then
        st.cur = st.cur or {}
        if not st.cur[dGUID] then
            st.cur[dGUID] = true
            st.curN = (st.curN or 0) + 1
            if st.curN > st.maxPer then st.maxPer = st.curN end
        end
        if not st.targets[dName] then
            st.targets[dName] = 0
            st.unique = st.unique + 1
        end
        st.targets[dName] = st.targets[dName] + 1
    end
    if stacks and stacks > st.maxStacks then st.maxStacks = stacks end
end

local function Summary(s)
    local out = { string.format(L.sum_header, s.start, s.zone, Clock(s.duration)), "" }
    local byCaster, order = {}, {}
    for _, st in pairs(s.stats or {}) do
        local k = st.caster .. "|" .. st.entry
        if not byCaster[k] then
            byCaster[k] = {}
            order[#order + 1] = k
        end
        table.insert(byCaster[k], st)
    end
    if #order == 0 then out[#out + 1] = L.sum_none end
    table.sort(order)
    for _, k in ipairs(order) do
        local list = byCaster[k]
        table.sort(list, function(a, b) return a.first < b.first end)
        out[#out + 1] = string.format(L.sum_caster, list[1].caster, list[1].entry)
        for _, st in ipairs(list) do
            local line = string.format(L.sum_line, st.spell or "?", st.id, st.n, Clock(st.first), Clock(st.last))
            if st.n > 1 then
                line = line .. string.format(L.sum_every, st.isum / (st.n - 1), st.imin, st.imax)
            end
            if st.unique > 0 then line = line .. string.format(L.sum_targets, st.unique, st.maxPer) end
            if st.maxStacks > 0 then line = line .. string.format(L.sum_stacks, st.maxStacks) end
            out[#out + 1] = line
            if st.unique > 0 and st.unique <= 10 then
                local names = {}
                for name, count in pairs(st.targets) do names[#names + 1] = name .. " x" .. count end
                table.sort(names)
                out[#out + 1] = string.format(L.sum_targetlist, table.concat(names, ", "))
            end
        end
        out[#out + 1] = ""
    end
    if s.texts and #s.texts > 0 then
        out[#out + 1] = L.texts_header
        for _, t in ipairs(s.texts) do
            out[#out + 1] = string.format("  %s  %s  %s: %s", Clock(t.t), L[t.kind] or t.kind, t.who, t.msg)
        end
    end
    return table.concat(out, "\n")
end

-- Combat log ---------------------------------------------------------------------------------

local SPAMMY = { SWING_DAMAGE = true, SWING_MISSED = true, SPELL_PERIODIC_ENERGIZE = true, SPELL_ENERGIZE = true }

local function Spell(id, name)
    return (name or "?") .. "[" .. tostring(id) .. "]"
end

local function OnCombatLog(_, event, sGUID, sName, _, dGUID, dName, _, ...)
    local src, dst = Who(sName, sGUID), Who(dName, dGUID)
    local line

    if event:sub(1, 5) == "SWING" then
        if SPAMMY[event] and not db.spam then return end
        if event == "SWING_DAMAGE" then
            local amount, _, _, _, _, absorbed, crit = ...
            line = string.format("%s %s > %s %d%s%s", event, src, dst, amount or 0,
                (absorbed and absorbed > 0) and (" abs " .. absorbed) or "", crit and " CRIT" or "")
        else
            line = string.format("%s %s > %s %s", event, src, dst, tostring((...)))
        end
    elseif event:sub(1, 13) == "ENVIRONMENTAL" then
        local envType, amount = ...
        line = string.format("%s %s %s %s", event, dst, tostring(envType), tostring(amount))
    else
        local spellId, spellName, _, a1, a2, _, a4, _, a6, a7 = ...
        local stacks = (event == "SPELL_AURA_APPLIED_DOSE") and a2 or nil
        Track(event, sGUID, sName, dGUID, dName, spellId, spellName, stacks)
        if SPAMMY[event] and not db.spam then return end
        local sp = Spell(spellId, spellName)
        if event == "SPELL_AURA_APPLIED" or event == "SPELL_AURA_REMOVED" then
            line = string.format("%s %s > %s %s %s", event, src, dst, sp, tostring(a1))
        elseif event == "SPELL_AURA_APPLIED_DOSE" or event == "SPELL_AURA_REMOVED_DOSE" then
            line = string.format("%s %s > %s %s %s %s=%s", event, src, dst, sp, tostring(a1), L.stacks, tostring(a2))
        elseif event:find("_DAMAGE$") then
            line = string.format("%s %s > %s %s %d%s%s%s", event, src, dst, sp, a1 or 0,
                (a6 and a6 > 0) and (" abs " .. a6) or "", (a4 and a4 > 0) and (" res " .. a4) or "",
                a7 and " CRIT" or "")
        elseif event:find("_HEAL$") then
            line = string.format("%s %s > %s %s %d", event, src, dst, sp, a1 or 0)
        elseif event:find("_MISSED$") then
            line = string.format("%s %s > %s %s %s %s", event, src, dst, sp, tostring(a1), tostring(a2 or ""))
        elseif event == "SPELL_INTERRUPT" or event == "SPELL_DISPEL" or event == "SPELL_STOLEN"
            or event == "SPELL_AURA_BROKEN_SPELL" then
            line = string.format("%s %s > %s %s -> %s", event, src, dst, sp, Spell(a1, a2))
        elseif event == "SPELL_CAST_FAILED" then
            line = string.format("%s %s %s %s", event, src, sp, tostring(a1))
        elseif spellId then
            line = string.format("%s %s > %s %s", event, src, dst, sp)
        else
            line = string.format("%s %s > %s", event, src, dst)
        end
    end
    Log(line)
end

-- Health of boss and target units, every 5 % ---------------------------------------------------

local HEALTH_UNITS = { target = true, focus = true, boss1 = true, boss2 = true, boss3 = true, boss4 = true }

local function CheckHealth(unit)
    if not UnitExists(unit) or UnitIsPlayer(unit) then return end
    local guid = UnitGUID(unit)
    if not Entry(guid) then return end
    local max = UnitHealthMax(unit)
    if not max or max == 0 then return end
    local hp = UnitHealth(unit)
    local bucket = math.floor(hp / max * 20) * 5
    if lastHealth[guid] ~= bucket then
        lastHealth[guid] = bucket
        Log(string.format("%s %s %d%% (%d/%d)", L.health, Who(UnitName(unit), guid), bucket, hp, max))
    end
end

-- Recording timer on screen -------------------------------------------------------------------

local timer = CreateFrame("Frame", "EncounterRecorderTimer", UIParent)
timer:SetWidth(110)
timer:SetHeight(26)
timer:SetPoint("TOP", 0, -120)
timer:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", tile = true, tileSize = 16, edgeSize = 12,
    insets = { left = 3, right = 3, top = 3, bottom = 3 } })
timer:SetBackdropColor(0, 0, 0, 0.8)
timer:SetMovable(true)
timer:EnableMouse(true)
timer:RegisterForDrag("LeftButton")
timer:SetScript("OnDragStart", timer.StartMoving)
timer:SetScript("OnDragStop", timer.StopMovingOrSizing)
timer.text = timer:CreateFontString(nil, "OVERLAY", "GameFontNormal")
timer.text:SetPoint("CENTER")
timer:Hide()
local elapsedSinceUpdate = 0
timer:SetScript("OnUpdate", function(self, elapsed)
    elapsedSinceUpdate = elapsedSinceUpdate + elapsed
    if elapsedSinceUpdate < 0.2 then return end
    elapsedSinceUpdate = 0
    local blink = math.floor(GetTime() * 2) % 2 == 0
    self.text:SetText((blink and "|TInterface\\COMMON\\Indicator-Red:14|t " or "     ") .. L.rec_label .. " " .. Clock(Now()):sub(1, 5))
end)

-- Minimap button ---------------------------------------------------------------------------------

local mm = CreateFrame("Button", "EncounterRecorderMinimapButton", Minimap)
mm:SetWidth(31)
mm:SetHeight(31)
mm:SetFrameStrata("MEDIUM")
mm:SetFrameLevel(8)
mm:RegisterForClicks("LeftButtonUp", "RightButtonUp")
mm:RegisterForDrag("LeftButton")
mm:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
local mmIcon = mm:CreateTexture(nil, "BACKGROUND")
mmIcon:SetTexture("Interface\\Icons\\INV_Misc_PocketWatch_01")
mmIcon:SetWidth(20)
mmIcon:SetHeight(20)
mmIcon:SetPoint("TOPLEFT", 7, -5)
local mmBorder = mm:CreateTexture(nil, "OVERLAY")
mmBorder:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
mmBorder:SetWidth(53)
mmBorder:SetHeight(53)
mmBorder:SetPoint("TOPLEFT")
local mmDot = mm:CreateTexture(nil, "OVERLAY")
mmDot:SetTexture("Interface\\COMMON\\Indicator-Red")
mmDot:SetWidth(14)
mmDot:SetHeight(14)
mmDot:SetPoint("BOTTOMRIGHT", -2, 2)
mmDot:Hide()

local function PlaceMinimapButton()
    local a = math.rad(db.minimapAngle or 200)
    mm:ClearAllPoints()
    mm:SetPoint("CENTER", Minimap, "CENTER", 80 * math.cos(a), 80 * math.sin(a))
end

mm:SetScript("OnDragStart", function(self)
    self:SetScript("OnUpdate", function()
        local mx, my = Minimap:GetCenter()
        local x, y = GetCursorPosition()
        local s = Minimap:GetEffectiveScale()
        db.minimapAngle = math.deg(math.atan2(y / s - my, x / s - mx))
        PlaceMinimapButton()
    end)
end)
mm:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
mm:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:AddLine("EncounterRecorder")
    GameTooltip:AddLine(rec and ("|cffff3030" .. L.status_rec .. " " .. Clock(Now()) .. "|r") or L.status_idle)
    GameTooltip:AddLine(L.tt_left, 1, 1, 1)
    GameTooltip:AddLine(L.tt_right, 1, 1, 1)
    GameTooltip:AddLine(L.tt_drag, 0.7, 0.7, 0.7)
    GameTooltip:Show()
end)
mm:SetScript("OnLeave", function() GameTooltip:Hide() end)

UpdateRecIndicators = function()
    if rec then
        timer:Show()
        mmDot:Show()
        mmIcon:SetVertexColor(1, 0.5, 0.5)
    else
        timer:Hide()
        mmDot:Hide()
        mmIcon:SetVertexColor(1, 1, 1)
    end
    if db and db.hideMinimap then mm:Hide() else mm:Show() end
end

-- Window --------------------------------------------------------------------------------------------

local win, ShowWindow

local function Button(parent, width, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetWidth(width)
    b:SetHeight(22)
    b:SetScript("OnClick", onClick)
    return b
end

local checkCount = 0
local function Check(parent, onClick)
    checkCount = checkCount + 1
    local name = "EncounterRecorderCheck" .. checkCount
    local c = CreateFrame("CheckButton", name, parent, "UICheckButtonTemplate")
    c.label = _G[name .. "Text"]
    c:SetScript("OnClick", function(self) onClick(self:GetChecked() and true or false) end)
    return c
end

local historyRows = {}

local function BuildHistory()
    local list = win.history
    for _, row in ipairs(historyRows) do row:Hide() end
    if #db.recordings == 0 then
        list.empty:SetText(L.hist_empty)
        list.empty:Show()
        return
    end
    list.empty:Hide()
    local y = 0
    for i = #db.recordings, 1, -1 do
        local s = db.recordings[i]
        local idx = #db.recordings - i + 1
        local row = historyRows[idx]
        if not row then
            row = CreateFrame("Frame", nil, list.child)
            row:SetWidth(740)
            row:SetHeight(24)
            row.text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            row.text:SetPoint("LEFT", 4, 0)
            row.text:SetWidth(530)
            row.text:SetJustifyH("LEFT")
            row.view = Button(row, 70)
            row.view:SetPoint("RIGHT", -84, 0)
            row.del = Button(row, 80)
            row.del:SetPoint("RIGHT", 0, 0)
            historyRows[idx] = row
        end
        row:SetPoint("TOPLEFT", 0, -y)
        row.text:SetText(string.format(L.hist_line, s.start, s.zone, Clock(s.duration), #s.lines)
            .. (s == rec and L.hist_rec or "") .. (s == view and "  <" or ""))
        row.view:SetText(L.btn_view)
        row.del:SetText(L.btn_delete)
        row.view:SetScript("OnClick", function() view = s; win.page = nil; ShowWindow("summary") end)
        row.del:SetScript("OnClick", function()
            if s == rec then StopRecording() end
            for j, other in ipairs(db.recordings) do
                if other == s then table.remove(db.recordings, j) break end
            end
            if view == s then view = nil end
            Print(L.deleted)
            Refresh()
        end)
        row:Show()
        y = y + 26
    end
    list.child:SetHeight(math.max(y, 1))
end


-- Colored log ----------------------------------------------------------------------------------------

local EVENT_COLORS = {
    { "_DAMAGE", "ff5050" }, { "_MISSED", "c08080" }, { "_HEAL", "40e070" }, { "_AURA_APPLIED", "ffd040" }, { "_AURA_REFRESH", "ffd040" },
    { "_AURA_REMOVED", "a09060" }, { "_CAST_START", "60b0ff" }, { "_CAST_SUCCESS", "3090ff" },
    { "_SUMMON", "e080ff" }, { "_INTERRUPT", "ff9000" }, { "_DISPEL", "ff9000" }, { "UNIT_DIED", "ff2020" },
    { "SWING", "c0a0a0" },
}

local function Colorize(line)
    local time, rel, rest = line:match("^(%d+:%d+:%d+) (%+%S+) (.*)$")
    if not time then return line end
    local first = rest:match("^(%S+)")
    local color = "ffffff"
    for _, ec in ipairs(EVENT_COLORS) do
        if first and first:find(ec[1], 1, true) then color = ec[2] break end
    end
    if rest:find("^###") then
        rest = "|cffff8c00" .. rest .. "|r"
    elseif rest:find("^===") then
        rest = "|cffffffff" .. rest .. "|r"
    elseif first == L.chat_yell or first == L.chat_say or first == L.chat_emote or first == L.chat_bossemote
        or first == L.chat_bosswhisper or first == L.chat_whisper then
        rest = "|cffd080ff" .. rest .. "|r"
    else
        rest = rest:gsub("^(%S+)", "|cff" .. color .. "%1|r", 1)
        rest = rest:gsub("([^>%s][^>%[%]]-)%[(%d+)%]", "|cff71d5ff%1[%2]|r")
        rest = rest:gsub("([^%s>][^>%(%)]-)%((%d+):(%x+)%)", "|cffffa040%1|r|cff808080(%2:%3)|r")
    end
    return "|cff808080" .. time .. "|r |cffa0a0a0" .. rel .. "|r " .. rest
end

-- Visual summary -------------------------------------------------------------------------------------

local visualRows = {}
local COLS = { name = 26, uses = 330, first = 380, every = 450, targets = 610, stacks = 700 }

local function VisualRow(i, parent)
    local row = visualRows[i]
    if row then return row end
    row = CreateFrame("Frame", nil, parent)
    row:SetWidth(740)
    row:SetHeight(20)
    row:EnableMouse(true)
    row.bg = row:CreateTexture(nil, "BACKGROUND")
    row.bg:SetAllPoints()
    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetWidth(18)
    row.icon:SetHeight(18)
    row.icon:SetPoint("LEFT", 4, 0)
    row.cols = {}
    for k, x in pairs(COLS) do
        local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        fs:SetPoint("TOPLEFT", x, -4)
        fs:SetJustifyH("LEFT")
        row.cols[k] = fs
    end
    row.cols.name:SetWidth(COLS.uses - COLS.name - 6)
    row:SetScript("OnEnter", function(self)
        if not self.spellId and not self.tip then return end
        GameTooltip:SetOwner(self, "ANCHOR_CURSOR")
        if self.spellId then GameTooltip:SetHyperlink("spell:" .. self.spellId) end
        if self.tip then
            for _, l in ipairs(self.tip) do GameTooltip:AddLine(l, 1, 1, 1, true) end
        end
        GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    visualRows[i] = row
    return row
end

local function ResetRow(row)
    row.icon:SetTexture(nil)
    row.icon:Hide()
    row.bg:SetTexture(0, 0, 0, 0)
    row.spellId, row.tip = nil, nil
    for k, fs in pairs(row.cols) do
        fs:SetText("")
        fs:SetWidth(k == "name" and (COLS.uses - COLS.name - 6) or 0)
    end
    row.cols.name:ClearAllPoints()
    row.cols.name:SetPoint("TOPLEFT", COLS.name, -4)
    row:SetHeight(20)
end

local function BuildVisual(s)
    local child = win.visual.child
    for _, row in ipairs(visualRows) do row:Hide() end
    local n, y = 0, 0
    local function Next()
        n = n + 1
        local row = VisualRow(n, child)
        ResetRow(row)
        row:ClearAllPoints()
        row:SetPoint("TOPLEFT", 0, -y)
        row:Show()
        return row
    end
    local function Advance(row) y = y + row:GetHeight() + 2 end

    local head = Next()
    head.cols.name:SetWidth(720)
    head.cols.name:SetText(string.format("|cffffd100" .. L.sum_header .. "|r", s.start, s.zone, Clock(s.duration)))
    Advance(head)

    local byCaster, order = {}, {}
    for _, st in pairs(s.stats or {}) do
        local k = st.caster .. "|" .. st.entry
        if not byCaster[k] then byCaster[k] = {}; order[#order + 1] = k end
        table.insert(byCaster[k], st)
    end
    table.sort(order)
    if #order == 0 then
        local r = Next(); r.cols.name:SetWidth(720); r.cols.name:SetText(L.sum_none); Advance(r)
    end
    for _, k in ipairs(order) do
        local list = byCaster[k]
        table.sort(list, function(a, b) return a.first < b.first end)
        local h = Next()
        h.bg:SetTexture(0.25, 0.15, 0.05, 0.8)
        h.cols.name:SetText("|cffffa040" .. list[1].caster .. "|r |cff909090(" .. list[1].entry .. ")|r")
        h.cols.uses:SetText("|cffffd100" .. L.col_uses .. "|r")
        h.cols.first:SetText("|cffffd100" .. L.col_first .. "|r")
        h.cols.every:SetText("|cffffd100" .. L.col_every .. "|r")
        h.cols.targets:SetText("|cffffd100" .. L.col_targets .. "|r")
        h.cols.stacks:SetText("|cffffd100" .. L.col_stacks .. "|r")
        Advance(h)
        for i, st in ipairs(list) do
            local r = Next()
            if i % 2 == 0 then r.bg:SetTexture(1, 1, 1, 0.04) end
            local _, _, icon = GetSpellInfo(st.id)
            r.icon:SetTexture(icon or "Interface\\Icons\\INV_Misc_QuestionMark")
            r.icon:Show()
            r.spellId = st.id
            r.cols.name:SetText("|cff71d5ff" .. (st.spell or "?") .. "|r |cff808080" .. st.id .. "|r")
            r.cols.uses:SetText(st.n)
            r.cols.first:SetText(Clock(st.first))
            if st.n > 1 then
                r.cols.every:SetText(string.format("%.1fs |cff808080(%.1f-%.1f)|r", st.isum / (st.n - 1), st.imin,
                    st.imax))
            else
                r.cols.every:SetText("|cff808080-|r")
            end
            r.cols.targets:SetText(st.unique > 0 and (st.unique .. " |cff808080(" .. st.maxPer .. "/" .. L.col_per
                .. ")|r") or "|cff808080-|r")
            r.cols.stacks:SetText(st.maxStacks > 0 and st.maxStacks or "|cff808080-|r")
            local tip = { " ", string.format(L.sum_line, st.spell or "?", st.id, st.n, Clock(st.first),
                Clock(st.last)) }
            for name, count in pairs(st.targets) do tip[#tip + 1] = "  " .. name .. " x" .. count end
            r.tip = tip
            Advance(r)
        end
        y = y + 6
    end

    if s.texts and #s.texts > 0 then
        y = y + 6
        local h = Next()
        h.bg:SetTexture(0.2, 0.05, 0.25, 0.8)
        h.cols.name:SetWidth(720)
        h.cols.name:SetText("|cffd080ff" .. L.texts_header .. "|r  |cff909090" .. L.texts_cols .. "|r")
        Advance(h)
        for _, t in ipairs(s.texts) do
            local r = Next()
            r.cols.name:SetWidth(720)
            r.cols.name:SetText(string.format("|cffa0a0a0%s|r  |cffd080ff%s|r  |cffffa040%s|r: %s", Clock(t.t),
                L[t.kind] or t.kind, t.who, t.msg))
            r:SetHeight(math.max(20, r.cols.name:GetStringHeight() + 6))
            Advance(r)
        end
    end
    child:SetHeight(math.max(y, 1))
end

Refresh = function()
    if not win or not win:IsShown() then return end
    win.title:SetText(L.win_title .. "  -  " .. L.win_hint)
    win.tabs.summary:SetText(L.tab_summary)
    win.tabs.log:SetText(L.tab_log)
    win.tabs.history:SetText(L.tab_history)
    win.tabs.settings:SetText(L.tab_settings)
    win.btnClose:SetText(L.btn_close)
    win.btnRec:SetText(rec and L.btn_stop or L.btn_record)
    for k, b in pairs(win.tabs) do
        if k == win.mode then b:LockHighlight() else b:UnlockHighlight() end
    end

    win.btnRaw:SetText(win.raw and L.btn_visual or L.btn_raw)
    win.btnRaw:Show()
    win.prev:Hide(); win.next:Hide(); win.pageText:Hide()
    win.scroll:Hide()
    win.visual:Hide()
    win.history:Hide()
    win.settings:Hide()
    if win.mode == "history" then
        win.btnRaw:Hide()
        win.history:Show()
        BuildHistory()
    elseif win.mode == "settings" then
        win.btnRaw:Hide()
        local o = win.settings
        o.auto:SetChecked(db.autoRecord)
        o.auto.label:SetText(L.opt_auto)
        o.spam:SetChecked(db.spam)
        o.spam.label:SetText(L.opt_spam)
        o.minimap:SetChecked(not db.hideMinimap)
        o.minimap.label:SetText(L.opt_minimap)
        o.langLabel:SetText(L.opt_lang .. ":")
        o.delAll:SetText(L.btn_delete_all)
        o.legendTitle:SetText(L.legend_title)
        local lg = {}
        for _, item in ipairs({ { "808080", L.lg_time }, { "ff5050", L.lg_damage }, { "c08080", L.lg_missed },
            { "40e070", L.lg_heal }, { "ffd040", L.lg_aura_on }, { "a09060", L.lg_aura_off },
            { "60b0ff", L.lg_cast_start }, { "3090ff", L.lg_cast }, { "e080ff", L.lg_summon },
            { "ff9000", L.lg_interrupt }, { "ff2020", L.lg_died }, { "71d5ff", L.lg_spell }, { "ffa040", L.lg_npc },
            { "d080ff", L.lg_text }, { "ff8c00", L.lg_mark }, { "ffffff", L.lg_other } }) do
            lg[#lg + 1] = "|cff" .. item[1] .. "|TInterface\\Buttons\\WHITE8X8:10:10:0:0:8:8:0:8:0:8:"
                .. tonumber(item[1]:sub(1, 2), 16) .. ":" .. tonumber(item[1]:sub(3, 4), 16) .. ":"
                .. tonumber(item[1]:sub(5, 6), 16) .. "|t  " .. item[2] .. "|r"
        end
        o.legend:SetText(table.concat(lg, "\n"))
        o:Show()
    else
        local s = view or db.recordings[#db.recordings]
        if s and win.mode == "summary" and not win.raw then
            win.visual:Show()
            BuildVisual(s)
            return
        end
        win.scroll:Show()
        local text
        if not s then
            text = L.nothing
        elseif win.mode == "log" then
            local l = s.lines
            local pages = math.max(1, math.ceil(#l / LOG_PAGE))
            win.page = math.min(math.max(win.page or pages, 1), pages)
            local from = (win.page - 1) * LOG_PAGE + 1
            local to = math.min(#l, win.page * LOG_PAGE)
            win.pageText:SetText(string.format(L.page, win.page, pages, from, to, #l))
            win.prev:Show(); win.next:Show(); win.pageText:Show()
            if #l == 0 then
                text = L.nothing
            elseif win.raw then
                text = table.concat(l, "\n", from, to)
            else
                local out = {}
                for i = from, to do out[#out + 1] = Colorize(l[i]) end
                text = table.concat(out, "\n")
            end
        else
            text = Summary(s)
        end
        win.eb:SetText(text)
        if win.raw then
            win.eb:HighlightText()
            win.eb:SetFocus()
        else
            win.eb:ClearFocus()
        end
    end
end

ShowWindow = function(mode)
    if not win then
        win = CreateFrame("Frame", "EncounterRecorderWindow", UIParent)
        win:SetWidth(820)
        win:SetHeight(520)
        win:SetPoint("CENTER")
        win:SetBackdrop({ bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
            edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", tile = true, tileSize = 32, edgeSize = 32,
            insets = { left = 11, right = 12, top = 12, bottom = 11 } })
        win:SetMovable(true)
        win:EnableMouse(true)
        win:RegisterForDrag("LeftButton")
        win:SetScript("OnDragStart", win.StartMoving)
        win:SetScript("OnDragStop", win.StopMovingOrSizing)
        win:SetFrameStrata("DIALOG")
        tinsert(UISpecialFrames, "EncounterRecorderWindow")

        win.title = win:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        win.title:SetPoint("TOP", 0, -16)

        win.tabs = {}
        local prev
        for _, k in ipairs({ "summary", "log", "history", "settings" }) do
            local b = Button(win, 110, function() win.mode = k; win.page = nil; Refresh() end)
            if prev then b:SetPoint("LEFT", prev, "RIGHT", 6, 0) else b:SetPoint("TOPLEFT", 20, -36) end
            win.tabs[k] = b
            prev = b
        end

        -- Summary and log text
        local sf = CreateFrame("ScrollFrame", "EncounterRecorderScroll", win, "UIPanelScrollFrameTemplate")
        sf:SetPoint("TOPLEFT", 20, -66)
        sf:SetPoint("BOTTOMRIGHT", -40, 50)
        local eb = CreateFrame("EditBox", nil, sf)
        eb:SetMultiLine(true)
        eb:SetFontObject(ChatFontNormal)
        eb:SetWidth(750)
        eb:SetAutoFocus(false)
        eb:SetScript("OnEscapePressed", function() win:Hide() end)
        sf:SetScrollChild(eb)
        win.scroll, win.eb = sf, eb

        -- Visual summary
        local vs = CreateFrame("ScrollFrame", "EncounterRecorderVisual", win, "UIPanelScrollFrameTemplate")
        vs:SetPoint("TOPLEFT", 20, -66)
        vs:SetPoint("BOTTOMRIGHT", -40, 50)
        vs.child = CreateFrame("Frame", nil, vs)
        vs.child:SetWidth(740)
        vs.child:SetHeight(1)
        vs:SetScrollChild(vs.child)
        win.visual = vs

        -- History list
        local hs = CreateFrame("ScrollFrame", "EncounterRecorderHistory", win, "UIPanelScrollFrameTemplate")
        hs:SetPoint("TOPLEFT", 20, -66)
        hs:SetPoint("BOTTOMRIGHT", -40, 50)
        hs.child = CreateFrame("Frame", nil, hs)
        hs.child:SetWidth(740)
        hs.child:SetHeight(1)
        hs:SetScrollChild(hs.child)
        hs.empty = hs:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        hs.empty:SetPoint("TOPLEFT", 4, -4)
        win.history = hs

        -- Settings
        local o = CreateFrame("Frame", nil, win)
        o:SetPoint("TOPLEFT", 20, -66)
        o:SetPoint("BOTTOMRIGHT", -20, 50)
        o.auto = Check(o, function(v) db.autoRecord = v end)
        o.auto:SetPoint("TOPLEFT", 0, -4)
        o.spam = Check(o, function(v) db.spam = v end)
        o.spam:SetPoint("TOPLEFT", 0, -34)
        o.minimap = Check(o, function(v) db.hideMinimap = not v; UpdateRecIndicators() end)
        o.minimap:SetPoint("TOPLEFT", 0, -64)
        o.langLabel = o:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        o.langLabel:SetPoint("TOPLEFT", 6, -110)
        o.en = Button(o, 90, function() SetLanguage("en"); Print(L.lang_set); Refresh() end)
        o.en:SetText("English")
        o.en:SetPoint("LEFT", o.langLabel, "RIGHT", 10, 0)
        o.es = Button(o, 90, function() SetLanguage("es"); Print(L.lang_set); Refresh() end)
        o.es:SetText("Español")
        o.es:SetPoint("LEFT", o.en, "RIGHT", 6, 0)
        o.delAll = Button(o, 220, function()
            StopRecording()
            wipe(db.recordings)
            view = nil
            Print(L.cleared)
            Refresh()
        end)
        o.delAll:SetPoint("TOPLEFT", 4, -150)
        o.legendTitle = o:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        o.legendTitle:SetPoint("TOPLEFT", 6, -195)
        o.legend = o:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        o.legend:SetPoint("TOPLEFT", 16, -215)
        o.legend:SetJustifyH("LEFT")
        win.settings = o

        win.btnRec = Button(win, 160, ToggleRecording)
        win.btnRec:SetPoint("BOTTOMLEFT", 20, 16)
        win.btnRaw = Button(win, 130, function() win.raw = not win.raw; Refresh() end)
        win.btnRaw:SetPoint("LEFT", win.btnRec, "RIGHT", 6, 0)
        win.prev = Button(win, 30, function() win.page = (win.page or 1) - 1; Refresh() end)
        win.prev:SetText("<")
        win.prev:SetPoint("LEFT", win.btnRaw, "RIGHT", 16, 0)
        win.next = Button(win, 30, function() win.page = (win.page or 1) + 1; Refresh() end)
        win.next:SetText(">")
        win.next:SetPoint("LEFT", win.prev, "RIGHT", 4, 0)
        win.pageText = win:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        win.pageText:SetPoint("LEFT", win.next, "RIGHT", 8, 0)
        win.btnClose = Button(win, 100, function() win:Hide() end)
        win.btnClose:SetPoint("BOTTOMRIGHT", -20, 16)
    end
    win.mode = mode or win.mode or "summary"
    win:Show()
    Refresh()
end

mm:SetScript("OnClick", function(_, button)
    if button == "RightButton" then
        if win and win:IsShown() then win:Hide() else ShowWindow() end
    else
        ToggleRecording()
    end
end)

-- Events ------------------------------------------------------------------------------------------

local CHAT_EVENTS = {
    CHAT_MSG_MONSTER_YELL = "chat_yell", CHAT_MSG_MONSTER_SAY = "chat_say", CHAT_MSG_MONSTER_EMOTE = "chat_emote",
    CHAT_MSG_RAID_BOSS_EMOTE = "chat_bossemote", CHAT_MSG_RAID_BOSS_WHISPER = "chat_bosswhisper",
    CHAT_MSG_MONSTER_WHISPER = "chat_whisper",
}

f:SetScript("OnEvent", function(_, event, ...)
    if event == "ADDON_LOADED" then
        if ... ~= ADDON then return end
        EncounterRecorderDB = EncounterRecorderDB or {}
        db = EncounterRecorderDB
        db.recordings = db.recordings or {}
        SetLanguage(db.lang or "en")
        PlaceMinimapButton()
        UpdateRecIndicators()
        return
    end
    if not db then return end

    if event == "PLAYER_REGEN_DISABLED" then
        if db.autoRecord and not rec then
            StartRecording("auto")
            autoStarted = true
        end
        Log(string.format(L.enter_combat, GetRealZoneText() or "?", GetSubZoneText() or ""))
        return
    elseif event == "PLAYER_REGEN_ENABLED" then
        Log(L.leave_combat)
        if autoStarted then StopRecording() end
        return
    end
    if not rec then return end

    if event == "COMBAT_LOG_EVENT_UNFILTERED" then
        OnCombatLog(...)
    elseif event == "PLAYER_DEAD" then
        Log(string.format(L.death, UnitName("player")))
    elseif event == "UNIT_HEALTH" then
        local unit = ...
        if HEALTH_UNITS[unit] then CheckHealth(unit) end
    elseif event == "PLAYER_TARGET_CHANGED" then
        CheckHealth("target")
    elseif event == "UPDATE_WORLD_STATES" then
        CheckWorldStates()
    elseif event == "UNIT_SPELLCAST_START" or event == "UNIT_SPELLCAST_CHANNEL_START" then
        local unit = ...
        if unit ~= "player" and HEALTH_UNITS[unit] then
            local info = event == "UNIT_SPELLCAST_START" and UnitCastingInfo or UnitChannelInfo
            local name, _, _, _, startT, endT = info(unit)
            if name then
                Log(string.format("%s %s %s %.1fs", event == "UNIT_SPELLCAST_START" and L.casts or L.channels,
                    Who(UnitName(unit), UnitGUID(unit)), name, (endT - startT) / 1000))
            end
        end
    elseif event == "ZONE_CHANGED_NEW_AREA" then
        Log(L.zone .. " " .. (GetRealZoneText() or "?"))
    elseif CHAT_EVENTS[event] then
        local msg, sender = ...
        local kind = CHAT_EVENTS[event]
        rec.texts[#rec.texts + 1] = { t = Now(), kind = kind, who = tostring(sender), msg = tostring(msg) }
        Log(string.format("%s %s: %s", L[kind], tostring(sender), tostring(msg)))
    end
end)

f:RegisterEvent("ADDON_LOADED")
for _, e in ipairs({ "COMBAT_LOG_EVENT_UNFILTERED", "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "PLAYER_DEAD",
    "UNIT_HEALTH", "PLAYER_TARGET_CHANGED", "UPDATE_WORLD_STATES", "UNIT_SPELLCAST_START",
    "UNIT_SPELLCAST_CHANNEL_START", "ZONE_CHANGED_NEW_AREA" }) do
    f:RegisterEvent(e)
end
for e in pairs(CHAT_EVENTS) do f:RegisterEvent(e) end

-- Slash commands -----------------------------------------------------------------------------------

SLASH_ENCOUNTERRECORDER1 = "/er"
SLASH_ENCOUNTERRECORDER2 = "/encounterrecorder"
SlashCmdList.ENCOUNTERRECORDER = function(msg)
    local cmd, rest = msg:match("^(%S*)%s*(.-)$")
    cmd = cmd:lower()
    if cmd == "start" then
        StartRecording("manual")
    elseif cmd == "stop" then
        StopRecording()
    elseif cmd == "toggle" then
        ToggleRecording()
    elseif cmd == "mark" then
        Log(L.mark .. " " .. rest)
        Print(string.format(L.mark_added, rest))
    elseif cmd == "" or cmd == "show" or cmd == "summary" then
        ShowWindow("summary")
    elseif cmd == "log" then
        ShowWindow("log")
    elseif cmd == "history" then
        ShowWindow("history")
    elseif cmd == "settings" then
        ShowWindow("settings")
    elseif cmd == "status" then
        Print(string.format(L.status, rec and (L.status_rec .. " " .. Clock(Now())) or L.status_idle,
            #db.recordings))
    elseif cmd == "lang" then
        SetLanguage(rest == "es" and "es" or "en")
        Print(L.lang_set)
        Refresh()
    else
        Print(L.help1)
        Print(L.help2)
    end
end
