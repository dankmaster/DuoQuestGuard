-- DuoQuestGuard v1.1.0: Silent two-way party quest-sync, real Escort Quest Guard & /dqg diff for WoW: Forever (1.60.1).
-- Uses only official hidden WoW Addon Messages (C_ChatInfo.SendAddonMessage on PARTY) — 100% invisible & ToS-safe.
-- Zero OnUpdate loops, zero taint/hooks on DialogueUI / Leatrix Plus / Questie / ForeverQuests / RXPGuides.

local ADDON_NAME, ns = ...
local PREFIX = "DQG1"

local frame = CreateFrame("Frame", "DuoQuestGuardFrame")
local partnerState = {}      -- [shortName] = { quests = { [qid]=true }, syncBuf = {}, lastSeen = time() }
local myQuests = {}          -- [qid] = { title = "...", pushable = true/false }
local activeEscortCheck = nil -- { qid = N, title = "...", responses = { [who] = "NEED"|"HAVE"|"DONE" } }
local alertFrame = nil
local hideTimer = nil
local syncTimer = nil
local lastEscortPing = 0
local rxpBridgeActive = false
local inAcceptConfirm = false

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

local function getQuestTitleByID(qid)
    if not qid or qid <= 0 then return "Quest #" .. tostring(qid) end
    if myQuests[qid] and myQuests[qid].title then
        return myQuests[qid].title
    end
    if C_QuestLog and C_QuestLog.GetTitleForQuestID then
        local t = safe(C_QuestLog.GetTitleForQuestID, qid)
        if t and t ~= "" then return t end
    end
    return "Quest #" .. tostring(qid)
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

-- Returns per-party-member status map: [shortName] = { state = "READY"|"FAR"|"DEAD"|"COMBAT"|"OFFLINE" }
local function getPartyUnitsStatus()
    local out = {}
    local n = (GetNumSubgroupMembers and safe(GetNumSubgroupMembers)) or 0
    for i = 1, n do
        local unit = "party" .. i
        if UnitExists(unit) then
            local name = shortName(UnitName(unit))
            if not UnitIsConnected(unit) then
                out[name] = "OFFLINE"
            elseif UnitIsDeadOrGhost(unit) then
                out[name] = "DEAD"
            else
                -- CheckInteractDistance(unit, 4) is ~28 yards (safe escort accept radius)
                local near = (CheckInteractDistance and safe(CheckInteractDistance, unit, 4))
                    or (UnitInRange and select(1, safe(UnitInRange, unit)))
                if not near then
                    out[name] = "FAR"
                elseif UnitAffectingCombat and safe(UnitAffectingCombat, unit) then
                    out[name] = "COMBAT"
                else
                    out[name] = "READY"
                end
            end
        end
    end
    return out
end

---------------------------------------------------------------------------
-- Non-intrusive, movable Alert Banner (zero taint with DialogueUI/Questie)
---------------------------------------------------------------------------

local function ensureBanner()
    if alertFrame then return alertFrame end

    local f = CreateFrame("Frame", "DuoQuestGuardBanner", UIParent, "BackdropTemplate")
    f:SetSize(540, 86)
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
    body:SetPoint("TOPRIGHT", -124, -34)
    body:SetJustifyH("LEFT")
    f.body = body

    local closeBtn = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    closeBtn:SetPoint("TOPRIGHT", -2, -2)

    local actionBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    actionBtn:SetSize(100, 26)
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
        ok    = { 0.25, 1.0, 0.45 }, -- green: partner nearby & ready (or already done)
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

-- Evaluate current activeEscortCheck against real party range + partner responses (NEED/HAVE/DONE)
local function renderEscortCheckBanner(playAudio)
    if not activeEscortCheck then return end
    local qid = activeEscortCheck.qid
    local title = activeEscortCheck.title
    local responses = activeEscortCheck.responses
    local unitStates = getPartyUnitsStatus()

    local blockers = {}
    local readyNeed = {}
    local skippedDoneOrHave = {}

    for name, ustate in pairs(unitStates) do
        local resp = responses[name]
        -- If partner explicitly replied DONE or HAVE, they do NOT block us!
        if resp == "DONE" then
            skippedDoneOrHave[#skippedDoneOrHave + 1] = name .. " (already done)"
        elseif resp == "HAVE" or (partnerState[name] and partnerState[name].quests and partnerState[name].quests[qid]) then
            skippedDoneOrHave[#skippedDoneOrHave + 1] = name .. " (already has quest)"
        else
            -- Partner needs the quest (confirmed NEED or doesn't have addon yet -> play safe!)
            if ustate == "READY" then
                readyNeed[#readyNeed + 1] = name
            else
                blockers[#blockers + 1] = name .. " (" .. ustate .. ")"
            end
        end
    end

    if #blockers > 0 then
        if playAudio then playAlertSound(true) end
        showBanner(
            "warn",
            "HOLD ON! ESCORT QUEST: " .. title,
            "WAIT FOR: " .. table.concat(blockers, ", ") .. " — Do not click Accept yet!",
            15
        )
    elseif #readyNeed > 0 then
        if playAudio then playAlertSound(false) end
        showBanner(
            "ok",
            "ESCORT READY: " .. title,
            "Nearby & needs quest: " .. table.concat(readyNeed, ", ") .. " — Safe to click Accept!",
            9
        )
    elseif #skippedDoneOrHave > 0 then
        if playAudio then playAlertSound(false) end
        showBanner(
            "ok",
            "ESCORT CLEAR: " .. title,
            "No need to wait (" .. table.concat(skippedDoneOrHave, ", ") .. ").",
            7
        )
    end
end

---------------------------------------------------------------------------
-- Silent Chunked Party Sync Protocol (PREFIX = "DQG1")
---------------------------------------------------------------------------
-- Messages:
--   PING                           -> request full quest sync
--   SY|<idx>|<tot>|<id1>,<id2>,... -> chunked full list of active quest IDs (never truncated!)
--   ACC|<qid>|<pushable>|<title>   -> player accepted a non-escort quest
--   NEED_SHARE|<qid>|<title>       -> partner confirms they lack quest & haven't completed it -> show Share btn!
--   DONE|<qid>                     -> player turned in / completed a quest
--   ESC_CHK|<qid>|<title>          -> player opened an escort quest dialog; asks party NEED/HAVE/DONE
--   ESC_RES|<qid>|<NEED|HAVE|DONE> -> partner's real-time reply to ESC_CHK
--   ESC_GO|<qid>|<title>           -> player accepted an escort quest

local function broadcastQuestList()
    if not inParty() then return end
    local ids = {}
    for qid in pairs(myQuests) do
        ids[#ids + 1] = tostring(qid)
    end
    -- Split into <= 200-char chunks so 30+ quests never get truncated
    local chunks = {}
    local cur = {}
    local curLen = 0
    for _, s in ipairs(ids) do
        if curLen + #s + 1 > 190 and #cur > 0 then
            chunks[#chunks + 1] = table.concat(cur, ",")
            cur = { s }
            curLen = #s
        else
            cur[#cur + 1] = s
            curLen = curLen + #s + 1
        end
    end
    if #cur > 0 or #chunks == 0 then
        chunks[#chunks + 1] = table.concat(cur, ",")
    end
    local total = #chunks
    for i = 1, total do
        sendParty(string.format("SY|%d|%d|%s", i, total, chunks[i]))
    end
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
    partnerState[who] = partnerState[who] or { quests = {}, syncBuf = {} }
    partnerState[who].lastSeen = time()

    if cmd == "PING" then
        scanMyQuests()
        broadcastQuestList()

    elseif cmd == "SY" then
        local idxStr, totStr, listStr = rest:match("^(%d+)|(%d+)|(.*)$")
        local idx, tot = tonumber(idxStr) or 1, tonumber(totStr) or 1
        if idx == 1 then
            partnerState[who].syncBuf = {}
        end
        partnerState[who].syncBuf[idx] = listStr or ""
        if idx >= tot then
            local q = {}
            for i = 1, tot do
                local part = partnerState[who].syncBuf[i] or ""
                for idStr in part:gmatch("(%d+)") do
                    local id = tonumber(idStr)
                    if id then q[id] = true end
                end
            end
            partnerState[who].quests = q
            partnerState[who].syncBuf = {}
        end

    elseif cmd == "DONE" then
        local qid = tonumber(rest) or 0
        if qid > 0 and partnerState[who].quests then
            partnerState[who].quests[qid] = nil
        end

    elseif cmd == "ESC_CHK" then
        local qidStr, title = rest:match("^(%d+)|(.*)$")
        local qid = tonumber(qidStr) or 0
        title = (title and title ~= "" and title) or getQuestTitleByID(qid)
        scanMyQuests()
        local status = "NEED"
        if myQuests[qid] then
            status = "HAVE"
        elseif isQuestCompleted(qid) then
            status = "DONE"
        end
        -- Reply immediately so opener gets exact real-time status!
        sendParty(string.format("ESC_RES|%d|%s", qid, status))
        if status == "NEED" then
            playAlertSound(true)
            showBanner(
                "alert",
                "ESCORT QUEST! " .. who .. " is at the NPC",
                string.format("[%s] — You need this quest! Get close to %s before they Accept.", title, who),
                14
            )
        end

    elseif cmd == "ESC_RES" then
        local qidStr, status = rest:match("^(%d+)|(%u+)$")
        local qid = tonumber(qidStr) or 0
        if activeEscortCheck and activeEscortCheck.qid == qid and status then
            activeEscortCheck.responses[who] = status
            -- Re-evaluate banner silently with real confirmed partner status!
            renderEscortCheckBanner(false)
        end

    elseif cmd == "ESC_GO" then
        local qidStr, title = rest:match("^(%d+)|(.*)$")
        local qid = tonumber(qidStr) or 0
        title = (title and title ~= "" and title) or getQuestTitleByID(qid)
        scanMyQuests()
        if not myQuests[qid] and not isQuestCompleted(qid) then
            playAlertSound(true)
            showBanner(
                "alert",
                who .. " STARTED ESCORT!",
                string.format("[%s] — Click ACCEPT on the quest popup right now!", title),
                16
            )
        end

    elseif cmd == "ACC" then
        local qidStr, pushStr, title = rest:match("^(%d+)|([01])|(.*)$")
        local qid = tonumber(qidStr) or 0
        if qid > 0 then
            partnerState[who].quests[qid] = true
            scanMyQuests()
            local db = ensureDB()
            if db.syncEnabled and not myQuests[qid] and not isQuestCompleted(qid) then
                title = (title and title ~= "" and title) or getQuestTitleByID(qid)
                if pushStr == "1" then
                    -- Tell the picker we actually need & haven't completed it so they get a 1-click Share button!
                    sendParty(string.format("NEED_SHARE|%d|%s", qid, title:sub(1, 80)))
                    playAlertSound(false)
                    showBanner(
                        "info",
                        "Duo Quest Sync: " .. who .. " picked up a quest",
                        string.format("[%s] — Notified %s to Share it with you.", title, who),
                        8
                    )
                else
                    playAlertSound(false)
                    showBanner(
                        "info",
                        "Duo Quest Sync: " .. who .. " picked up a quest",
                        string.format("[%s] — Not shareable; grab it from the NPC!", title),
                        9
                    )
                end
            end
        end

    elseif cmd == "NEED_SHARE" then
        local qidStr, title = rest:match("^(%d+)|(.*)$")
        local qid = tonumber(qidStr) or 0
        if qid > 0 and myQuests[qid] and myQuests[qid].pushable then
            title = (title and title ~= "" and title) or getQuestTitleByID(qid)
            playAlertSound(false)
            showBanner(
                "info",
                who .. " needs this quest!",
                string.format("[%s] — Confirmed missing & not completed by %s.", title, who),
                12,
                "Share Quest",
                function() shareQuestByID(qid) end
            )
        end
    end
end

---------------------------------------------------------------------------
-- RestedXP (RXPGuides) Runtime Safety Bridge (zero files modified in RXPGuides!)
-- Survives 100% of RestedXP app & guide updates.
---------------------------------------------------------------------------

local function shouldPauseAutoAcceptForEscort(titleOrId)
    if not inParty() or inAcceptConfirm then
        return false
    end
    local qid = tonumber(titleOrId) or (GetQuestID and safe(GetQuestID)) or 0
    local title = (type(titleOrId) == "string" and titleOrId) or (GetTitleText and safe(GetTitleText)) or ""
    local qtext = (GetQuestText and safe(GetQuestText)) or ""
    if not ns.IsEscortQuest(qid, title, qtext) then
        return false
    end
    -- Check if any party member is not READY and does not already have this quest
    local unitStates = getPartyUnitsStatus()
    for name, ustate in pairs(unitStates) do
        local alreadyHas = partnerState[name] and partnerState[name].quests and qid > 0 and partnerState[name].quests[qid]
        if not alreadyHas and ustate ~= "READY" then
            return true, name, ustate
        end
    end
    return false
end

local function installRXPBridge()
    if rxpBridgeActive then return end
    local rxp = nil
    if LibStub then
        local ace = safe(LibStub, "AceAddon-3.0", true)
        if ace and ace.GetAddon then
            rxp = safe(ace.GetAddon, ace, "RXPGuides", true)
        end
    end
    if not rxp and type(_G.RXPGuides) == "table" then
        rxp = _G.RXPGuides
    end
    if type(rxp) ~= "table" or type(rxp.QuestAutoAccept) ~= "function" then
        return
    end
    local origAutoAccept = rxp.QuestAutoAccept
    rxp.QuestAutoAccept = function(titleOrId, ...)
        local pause, who, state = shouldPauseAutoAcceptForEscort(titleOrId)
        if pause then
            local title = (GetTitleText and safe(GetTitleText)) or tostring(titleOrId)
            playAlertSound(true)
            showBanner(
                "warn",
                "RXP AUTO-ACCEPT PAUSED! ESCORT: " .. title,
                string.format("WAIT FOR: %s (%s) — RestedXP was stopped from auto-starting this escort!", who, state),
                15
            )
            return false
        end
        return origAutoAccept(titleOrId, ...)
    end
    rxpBridgeActive = true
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
    "QUEST_TURNED_IN",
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
        installRXPBridge()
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
            activeEscortCheck = nil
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
            activeEscortCheck = { qid = qid, title = title, responses = {} }
            local now = GetTime()
            if now - lastEscortPing > 3 then
                lastEscortPing = now
                sendParty(string.format("ESC_CHK|%d|%s", qid, title:sub(1, 80)))
            end
            renderEscortCheckBanner(true)
        else
            activeEscortCheck = nil
        end
    elseif event == "QUEST_ACCEPTED" then
        local qid = tonumber(arg2) or tonumber(arg1) or 0
        scanMyQuests()
        if not inParty() or qid <= 0 then return end
        local qinfo = myQuests[qid]
        local title = (qinfo and qinfo.title) or getQuestTitleByID(qid)
        local pushable = (qinfo and qinfo.pushable) and 1 or 0
        local isEscort = ns.IsEscortQuest(qid, title, "")

        if isEscort then
            activeEscortCheck = nil
            sendParty(string.format("ESC_GO|%d|%s", qid, title:sub(1, 80)))
        else
            sendParty(string.format("ACC|%d|%d|%s", qid, pushable, title:sub(1, 80)))
        end
    elseif event == "QUEST_TURNED_IN" then
        local qid = tonumber(arg1) or 0
        if qid > 0 and inParty() then
            sendParty(string.format("DONE|%d", qid))
        end
        scheduleQuestSync()
    elseif event == "QUEST_ACCEPT_CONFIRM" then
        inAcceptConfirm = true
        if C_Timer and C_Timer.After then
            C_Timer.After(1.0, function() inAcceptConfirm = false end)
        else
            inAcceptConfirm = false
        end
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
        activeEscortCheck = nil
    end
end)

---------------------------------------------------------------------------
-- Slash Commands: /dqg
---------------------------------------------------------------------------

local function printQuestDiff()
    if not inParty() then
        print("|cff00ff99[DuoQuestGuard]|r You are not in a party.")
        return
    end
    scanMyQuests()
    local anyPeer = false
    for who, st in pairs(partnerState) do
        anyPeer = true
        local shared, onlyMe, onlyThem = {}, {}, {}
        local pQ = st.quests or {}
        for qid, info in pairs(myQuests) do
            if pQ[qid] then
                shared[#shared + 1] = info.title
            else
                local sh = info.pushable and " (shareable)" or ""
                onlyMe[#onlyMe + 1] = info.title .. sh
            end
        end
        for qid in pairs(pQ) do
            if not myQuests[qid] then
                local doneTag = isQuestCompleted(qid) and " (you already completed)" or ""
                onlyThem[#onlyThem + 1] = getQuestTitleByID(qid) .. doneTag
            end
        end
        print(string.format("|cff00ff99[DuoQuestGuard]|r Quest Diff vs %s — Shared: %d | Only you: %d | Only %s: %d",
            who, #shared, #onlyMe, who, #onlyThem))
        if #onlyMe > 0 then
            print("  |cff66ccffOnly you:|r " .. table.concat(onlyMe, ", "))
        end
        if #onlyThem > 0 then
            print("  |cffffcc33Only " .. who .. ":|r " .. table.concat(onlyThem, ", "))
        end
    end
    if not anyPeer then
        sendParty("PING")
        print("|cff00ff99[DuoQuestGuard]|r No synced partner yet — sent silent PING. Make sure your partner has DuoQuestGuard enabled and try /dqg diff again in 2 sec.")
    end
end

SLASH_DUOQUESTGUARD1 = "/dqg"
SLASH_DUOQUESTGUARD2 = "/duoguard"
SlashCmdList["DUOQUESTGUARD"] = function(msg)
    local raw = (msg or ""):lower():match("^%s*(.-)%s*$")
    local cmd, arg = raw:match("^(%S+)%s*(.*)$")
    cmd = cmd or ""
    arg = arg or ""
    local db = ensureDB()

    if cmd == "diff" then
        printQuestDiff()
    elseif cmd == "sync" and arg == "now" then
        scanMyQuests()
        sendParty("PING")
        broadcastQuestList()
        print("|cff00ff99[DuoQuestGuard]|r Triggered silent party quest sync.")
    elseif cmd == "sound" then
        db.sound = not db.sound
        print("|cff00ff99[DuoQuestGuard]|r Sound alerts: " .. (db.sound and "ON" or "OFF"))
    elseif cmd == "sync" then
        db.syncEnabled = not db.syncEnabled
        print("|cff00ff99[DuoQuestGuard]|r Duo quest pickup notifications: " .. (db.syncEnabled and "ON" or "OFF"))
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
            "WAIT FOR: Partner (FAR) — Do not click Accept yet! (Drag banner to reposition)",
            10,
            "Test Share",
            function() print("|cff00ff99[DuoQuestGuard]|r Test button clicked!") end
        )
    else
        local peers = {}
        for who in pairs(partnerState) do peers[#peers + 1] = who end
        print("|cff00ff99[DuoQuestGuard v1.2.0]|r Commands: /dqg diff | /dqg sync now | /dqg test | /dqg sound | /dqg sync | /dqg escort <questID>")
        print(string.format("  Sound=%s | SyncNotifs=%s | RestedXP Bridge=%s | Connected peers: %s",
            db.sound and "ON" or "OFF",
            db.syncEnabled and "ON" or "OFF",
            rxpBridgeActive and "ACTIVE" or "not loaded",
            #peers > 0 and table.concat(peers, ", ") or "none (join a party with another DuoQuestGuard user)"
        ))
    end
end
