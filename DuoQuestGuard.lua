-- DuoQuestGuard: Silent party quest-sync & Escort Quest Guard for WoW: Forever (1.60.1).
-- Uses only official WoW Addon Messages (C_ChatInfo.SendAddonMessage on PARTY) — 100% invisible in chat & ToS-safe.
-- Zero OnUpdate loops, zero taint/hooks on DialogueUI / Leatrix Plus / Questie / ForeverQuests.

local ADDON_NAME, ns = ...
local PREFIX = "DQG1"

local frame = CreateFrame("Frame", "DuoQuestGuardFrame")
local partnerState = {}      -- [shortName] = { quests = { [qid]=true }, lastSeen = time(), version = "1.0.0" }
local myQuests = {}          -- [qid] = { title = "...", shareable = true/false }
local alertFrame = nil
local hideTimer = nil
local syncTimer = nil
local lastEscortPing = 0

local function safe(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b, c, d, e, f, g, h = pcall(fn, ...)
    if not ok then return nil end
    return a, b, c, d, e, f, g, h
end

local function shortName(name)
    if not name then return "" end
    return name:match("^([^%-]+)") or name
end

local function ensureDB()
    DuoQuestGuardDB = DuoQuestGuardDB or {}
    if DuoQuestGuardDB.sound == nil then DuoQuestGuardDB.sound = true end
    if DuoQuestGuardDB.syncEnabled == nil then DuoQuestGuardDB.syncEnabled = true end
    DuoQuestGuardDB.customEscorts = DuoQuestGuardDB.customEscorts or {}
    return DuoQuestGuardDB
end

local function inParty()
    if IsInRaid and safe(IsInRaid) then
        -- Still allow in small groups, but only use PARTY channel when in a party (not big raid)
        return false
    end
    return (IsInGroup and safe(IsInGroup)) or ((GetNumSubgroupMembers and (safe(GetNumSubgroupMembers) or 0) > 0))
end

local function sendParty(msg)
    if not inParty() then return end
    if C_ChatInfo and C_ChatInfo.SendAddonMessage then
        safe(C_ChatInfo.SendAddonMessage, PREFIX, msg, "PARTY")
    elseif SendAddonMessage then
        safe(SendAddonMessage, PREFIX, msg, "PARTY")
    end
end

local function playAlertSound(urgent)
    local db = ensureDB()
    if not db.sound or not PlaySound then return end
    if SOUNDKIT then
        local kit = urgent and (SOUNDKIT.RAID_WARNING or SOUNDKIT.READY_CHECK) or (SOUNDKIT.TELL_MESSAGE or SOUNDKIT.IG_QUEST_LIST_OPEN)
        if kit then
            safe(PlaySound, kit, "Master")
            return
        end
    end
    safe(PlaySound, urgent and 8959 or 3081, "Master")
end

---------------------------------------------------------------------------
-- Quest Log Helpers (Forever 1.60.1 C_QuestLog + Classic fallback)
---------------------------------------------------------------------------

local function isQuestCompleted(qid)
    if not qid or qid <= 0 then return false end
    if C_QuestLog and C_QuestLog.IsQuestFlaggedCompleted then
        return safe(C_QuestLog.IsQuestFlaggedCompleted, qid) and true or false
    end
    if IsQuestFlaggedCompleted then
        return safe(IsQuestFlaggedCompleted, qid) and true or false
    end
    return false
end

local function scanMyQuests()
    local qmap = {}
    if C_QuestLog and C_QuestLog.GetNumQuestLogEntries and C_QuestLog.GetInfo then
        local n = safe(C_QuestLog.GetNumQuestLogEntries) or 0
        for i = 1, n do
            local info = safe(C_QuestLog.GetInfo, i)
            if info and not info.isHeader and not info.isHidden and info.questID and info.questID > 0 then
                local pushable = false
                if C_QuestLog.IsPushableQuest then
                    pushable = safe(C_QuestLog.IsPushableQuest, info.questID) and true or false
                end
                qmap[info.questID] = { title = info.title or ("Quest #" .. info.questID), pushable = pushable }
            end
        end
    elseif GetNumQuestLogEntries and GetQuestLogTitle then
        local n = safe(GetNumQuestLogEntries) or 0
        for i = 1, n do
            local title, _, _, isHeader, _, _, _, qid = safe(GetQuestLogTitle, i)
            if title and not isHeader and qid and qid > 0 then
                qmap[qid] = { title = title, pushable = true }
            end
        end
    end
    myQuests = qmap
    return qmap
end

local function shareQuestByID(qid)
    if not qid or qid <= 0 then return end
    if C_QuestLog and C_QuestLog.SetSelectedQuest and QuestLogPushQuest then
        safe(C_QuestLog.SetSelectedQuest, qid)
        safe(QuestLogPushQuest)
        return
    end
    if SelectQuestLogEntry and QuestLogPushQuest and GetNumQuestLogEntries and GetQuestLogTitle then
        local n = safe(GetNumQuestLogEntries) or 0
        for i = 1, n do
            local _, _, _, isHeader, _, _, _, id = safe(GetQuestLogTitle, i)
            if not isHeader and id == qid then
                safe(SelectQuestLogEntry, i)
                safe(QuestLogPushQuest)
                return
            end
        end
    end
end

local function getPartnerRangeSummary()
    local ready, far, dead, combat = {}, {}, {}, {}
    local n = (GetNumSubgroupMembers and safe(GetNumSubgroupMembers)) or 0
    for i = 1, n do
        local unit = "party" .. i
        if UnitExists(unit) then
            local name = shortName(UnitName(unit))
            if not UnitIsConnected(unit) then
                far[#far + 1] = name .. " (offline)"
            elseif UnitIsDeadOrGhost(unit) then
                dead[#dead + 1] = name
            else
                -- CheckInteractDistance(..., 4) is ~28 yards (safe escort accept radius)
                local near = (CheckInteractDistance and safe(CheckInteractDistance, unit, 4))
                    or (UnitInRange and select(1, safe(UnitInRange, unit)))
                if not near then
                    far[#far + 1] = name
                elseif UnitAffectingCombat and safe(UnitAffectingCombat, unit) then
                    combat[#combat + 1] = name
                else
                    ready[#ready + 1] = name
                end
            end
        end
    end
    return ready, far, dead, combat
end

---------------------------------------------------------------------------
-- Non-intrusive, movable Alert Banner (zero taint with DialogueUI/Questie)
---------------------------------------------------------------------------

local function ensureBanner()
    if alertFrame then return alertFrame end

    local f = CreateFrame("Frame", "DuoQuestGuardBanner", UIParent, "BackdropTemplate")
    f:SetSize(520, 82)
    f:SetPoint("TOP", UIParent, "TOP", 0, -135)
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:Hide()

    if f.SetBackdrop then
        f:SetBackdrop({
            bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
            edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Gold-Border",
            tile = true, tileSize = 32, edgeSize = 16,
            insets = { left = 4, right = 4, top = 4, bottom = 4 },
        })
    end

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -12)
    title:SetPoint("TOPRIGHT", -36, -12)
    title:SetJustifyH("LEFT")
    f.title = title

    local body = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    body:SetPoint("TOPLEFT", 16, -34)
    body:SetPoint("TOPRIGHT", -120, -34)
    body:SetJustifyH("LEFT")
    f.body = body

    local closeBtn = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    closeBtn:SetPoint("TOPRIGHT", -2, -2)

    local actionBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    actionBtn:SetSize(96, 26)
    actionBtn:SetPoint("BOTTOMRIGHT", -14, 12)
    actionBtn:Hide()
    f.actionBtn = actionBtn

    alertFrame = f
    return f
end

local function showBanner(level, heading, text, durationSec, btnLabel, btnOnClick)
    local f = ensureBanner()
    local colors = {
        warn  = { 1.0, 0.25, 0.25 }, -- red: wait / escort warning
        alert = { 1.0, 0.78, 0.10 }, -- gold: partner started escort / popup
        ok    = { 0.25, 1.0, 0.45 }, -- green: partner nearby & ready
        info  = { 0.45, 0.82, 1.0 }, -- blue: duo quest sync
    }
    local col = colors[level] or colors.info
    f.title:SetTextColor(col[1], col[2], col[3])
    f.title:SetText(heading)
    f.body:SetText(text)

    if btnLabel and btnOnClick then
        f.actionBtn:SetText(btnLabel)
        f.actionBtn:SetScript("OnClick", function()
            btnOnClick()
            f:Hide()
        end)
        f.actionBtn:Show()
    else
        f.actionBtn:Hide()
    end

    f:Show()
    if hideTimer and hideTimer.Cancel then
        hideTimer:Cancel()
    end
    if durationSec and durationSec > 0 and C_Timer and C_Timer.NewTimer then
        hideTimer = C_Timer.NewTimer(durationSec, function()
            f:Hide()
        end)
    end
end

---------------------------------------------------------------------------
-- Silent Party Sync Protocol (PREFIX = "DQG1")
---------------------------------------------------------------------------
-- Messages:
--   SYNC|<qid1>,<qid2>,...       -> full list of active quest IDs
--   ACC|<qid>|<pushable 0/1>|<title>  -> player accepted a quest
--   ESC_OPEN|<qid>|<title>       -> player opened an escort quest dialog (before accepting!)
--   ESC_GO|<qid>|<title>         -> player accepted an escort quest
--   PING                         -> request party quest sync

local function broadcastQuestList()
    if not inParty() then return end
    local ids = {}
    for qid in pairs(myQuests) do
        ids[#ids + 1] = tostring(qid)
    end
    -- Keep under 255-byte addon message limit
    local payload = "SYNC|" .. table.concat(ids, ",")
    if #payload > 240 then
        payload = payload:sub(1, 240):gsub(",[^,]*$", "")
    end
    sendParty(payload)
end

local function scheduleQuestSync()
    if syncTimer then return end
    if C_Timer and C_Timer.After then
        syncTimer = true
        C_Timer.After(1.5, function()
            syncTimer = nil
            scanMyQuests()
            broadcastQuestList()
        end)
    else
        scanMyQuests()
        broadcastQuestList()
    end
end

local function handleAddonMessage(sender, msg)
    local me = shortName(UnitName("player"))
    local who = shortName(sender)
    if who == "" or who == me then return end

    local cmd, rest = msg:match("^([^|]+)|?(.*)$")
    partnerState[who] = partnerState[who] or { quests = {} }
    partnerState[who].lastSeen = time()

    if cmd == "PING" then
        broadcastQuestList()
    elseif cmd == "SYNC" then
        local q = {}
        for idStr in rest:gmatch("(%d+)") do
            local id = tonumber(idStr)
            if id then q[id] = true end
        end
        partnerState[who].quests = q
    elseif cmd == "ESC_OPEN" then
        local qidStr, title = rest:match("^(%d+)|(.*)$")
        local qid = tonumber(qidStr) or 0
        title = (title and title ~= "" and title) or ("Quest #" .. qid)
        local already = myQuests[qid] or isQuestCompleted(qid)
        if not already then
            playAlertSound(true)
            showBanner(
                "alert",
                "ESCORT QUEST! " .. who .. " is at the NPC",
                string.format("[%s] — Get close to %s before they click Accept!", title, who),
                12
            )
        end
    elseif cmd == "ESC_GO" then
        local qidStr, title = rest:match("^(%d+)|(.*)$")
        local qid = tonumber(qidStr) or 0
        title = (title and title ~= "" and title) or ("Quest #" .. qid)
        if not myQuests[qid] and not isQuestCompleted(qid) then
            playAlertSound(true)
            showBanner(
                "alert",
                who .. " STARTED ESCORT!",
                string.format("[%s] — Click ACCEPT on the popup right now!", title),
                15
            )
        end
    elseif cmd == "ACC" then
        local qidStr, pushStr, title = rest:match("^(%d+)|([01])|(.*)$")
        local qid = tonumber(qidStr) or 0
        if qid > 0 then
            partnerState[who].quests[qid] = true
            local db = ensureDB()
            if db.syncEnabled and not myQuests[qid] and not isQuestCompleted(qid) then
                title = (title and title ~= "" and title) or ("Quest #" .. qid)
                local note = (pushStr == "1") and "Ask them to Share (or grab from NPC)." or "Not shareable — grab it from the NPC!"
                playAlertSound(false)
                showBanner(
                    "info",
                    "Duo Quest Sync: " .. who .. " picked up a quest",
                    string.format("[%s] — You don't have it yet. %s", title, note),
                    9
                )
            end
        end
    end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local EVENTS = {
    "PLAYER_ENTERING_WORLD",
    "GROUP_ROSTER_UPDATE",
    "QUEST_LOG_UPDATE",
    "QUEST_DETAIL",
    "QUEST_ACCEPTED",
    "QUEST_ACCEPT_CONFIRM",
    "QUEST_FINISHED",
    "CHAT_MSG_ADDON",
}

for _, ev in ipairs(EVENTS) do
    pcall(frame.RegisterEvent, frame, ev)
end

frame:SetScript("OnEvent", function(_, event, arg1, arg2, arg3, arg4)
    if event == "PLAYER_ENTERING_WORLD" then
        if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then
            safe(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX)
        elseif RegisterAddonMessagePrefix then
            safe(RegisterAddonMessagePrefix, PREFIX)
        end
        scanMyQuests()
        if inParty() then
            sendParty("PING")
            scheduleQuestSync()
        end
    elseif event == "GROUP_ROSTER_UPDATE" then
        if inParty() then
            sendParty("PING")
            scheduleQuestSync()
        else
            partnerState = {}
        end
    elseif event == "QUEST_LOG_UPDATE" then
        scheduleQuestSync()
    elseif event == "CHAT_MSG_ADDON" then
        if arg1 == PREFIX and (arg3 == "PARTY" or arg3 == "RAID") then
            handleAddonMessage(arg4, arg2 or "")
        end
    elseif event == "QUEST_DETAIL" then
        if not inParty() then return end
        local qid = (GetQuestID and safe(GetQuestID)) or 0
        local title = (GetTitleText and safe(GetTitleText)) or ""
        local qtext = (GetQuestText and safe(GetQuestText)) or ""
        local isEscort = ns.IsEscortQuest(qid, title, qtext)
        if isEscort then
            local ready, far, dead, combat = getPartnerRangeSummary()
            local now = GetTime()
            if now - lastEscortPing > 4 then
                lastEscortPing = now
                sendParty(string.format("ESC_OPEN|%d|%s", qid, title:sub(1, 80)))
            end
            if #far > 0 or #dead > 0 or #combat > 0 then
                local issues = {}
                if #far > 0 then issues[#issues + 1] = "TOO FAR: " .. table.concat(far, ", ") end
                if #dead > 0 then issues[#issues + 1] = "DEAD: " .. table.concat(dead, ", ") end
                if #combat > 0 then issues[#issues + 1] = "IN COMBAT: " .. table.concat(combat, ", ") end
                playAlertSound(true)
                showBanner(
                    "warn",
                    "HOLD ON! ESCORT QUEST: " .. title,
                    table.concat(issues, " | ") .. " — Wait before clicking Accept!",
                    14
                )
            else
                playAlertSound(false)
                showBanner(
                    "ok",
                    "ESCORT QUEST READY: " .. title,
                    "Party nearby (" .. table.concat(ready, ", ") .. ") — Safe to Accept!",
                    8
                )
            end
        end
    elseif event == "QUEST_ACCEPTED" then
        -- Classic: (questLogIndex, questID); Modern/Forever: (questID) or (questLogIndex, questID)
        local qid = tonumber(arg2) or tonumber(arg1) or 0
        scanMyQuests()
        if not inParty() or qid <= 0 then return end
        local qinfo = myQuests[qid]
        local title = (qinfo and qinfo.title) or (C_QuestLog and C_QuestLog.GetTitleForQuestID and safe(C_QuestLog.GetTitleForQuestID, qid)) or ("Quest #" .. qid)
        local pushable = (qinfo and qinfo.pushable) and 1 or 0
        local isEscort = ns.IsEscortQuest(qid, title, "")

        if isEscort then
            sendParty(string.format("ESC_GO|%d|%s", qid, title:sub(1, 80)))
        else
            sendParty(string.format("ACC|%d|%d|%s", qid, pushable, title:sub(1, 80)))
        end

        -- If partner with DuoQuestGuard is missing this pushable quest, offer a 1-click Share button!
        if pushable == 1 and not isEscort then
            local missing = {}
            for who, st in pairs(partnerState) do
                if st.quests and not st.quests[qid] then
                    missing[#missing + 1] = who
                end
            end
            if #missing > 0 then
                showBanner(
                    "info",
                    "Share with " .. table.concat(missing, ", ") .. "?",
                    string.format("[%s] — Partner does not appear to have this quest.", title),
                    10,
                    "Share Quest",
                    function() shareQuestByID(qid) end
                )
            end
        end
    elseif event == "QUEST_ACCEPT_CONFIRM" then
        -- Fired by WoW when a party member starts an escort quest!
        local starter = arg1 or "Partner"
        local title = arg2 or "Escort Quest"
        playAlertSound(true)
        showBanner(
            "alert",
            "ESCORT STARTED BY " .. shortName(starter):upper() .. "!",
            string.format("[%s] — Click ACCEPT on the quest popup now so you don't miss it!", title),
            18
        )
    elseif event == "QUEST_FINISHED" then
        if alertFrame and alertFrame:IsShown() then
            -- Keep alert visible if it's an escort start popup, otherwise leave timer
        end
    end
end)

---------------------------------------------------------------------------
-- Slash Commands: /dqg
---------------------------------------------------------------------------

SLASH_DUOQUESTGUARD1 = "/dqg"
SLASH_DUOQUESTGUARD2 = "/duoguard"
SlashCmdList["DUOQUESTGUARD"] = function(msg)
    local raw = (msg or ""):lower():match("^%s*(.-)%s*$")
    local cmd, arg = raw:match("^(%S+)%s*(.*)$")
    cmd = cmd or ""
    arg = arg or ""
    local db = ensureDB()

    if cmd == "sound" then
        db.sound = not db.sound
        print("|cff00ff99[DuoQuestGuard]|r Sound alerts: " .. (db.sound and "ON" or "OFF"))
    elseif cmd == "sync" then
        db.syncEnabled = not db.syncEnabled
        print("|cff00ff99[DuoQuestGuard]|r Duo quest pickup sync: " .. (db.syncEnabled and "ON" or "OFF"))
    elseif cmd == "escort" and tonumber(arg) then
        local qid = tonumber(arg)
        if db.customEscorts[qid] then
            db.customEscorts[qid] = nil
            print("|cff00ff99[DuoQuestGuard]|r Removed custom escort quest ID " .. qid)
        else
            db.customEscorts[qid] = true
            print("|cff00ff99[DuoQuestGuard]|r Added custom escort quest ID " .. qid)
        end
    elseif cmd == "test" then
        playAlertSound(true)
        showBanner(
            "warn",
            "HOLD ON! ESCORT QUEST: Rescue OOX-17/TN!",
            "TOO FAR: Partner — Wait before clicking Accept! (Drag banner to reposition)",
            10,
            "Test Share",
            function() print("|cff00ff99[DuoQuestGuard]|r Test button clicked!") end
        )
    else
        local peers = {}
        for who in pairs(partnerState) do peers[#peers + 1] = who end
        print("|cff00ff99[DuoQuestGuard]|r Commands: /dqg test | /dqg sound | /dqg sync | /dqg escort <questID>")
        print(string.format("  Sound=%s | Sync=%s | Connected party peers: %s",
            db.sound and "ON" or "OFF",
            db.syncEnabled and "ON" or "OFF",
            #peers > 0 and table.concat(peers, ", ") or "none (join a party with another DuoQuestGuard user)"
        ))
    end
end
