-- DuoQuestGuard v1.3.0: Silent two-way party quest-sync, real Escort Quest Guard,
-- RestedXP (RXPGuides) runtime pause/resume bridge, /dqg diff, and in-game Settings UI.
-- 100% hidden PARTY addon messages (C_ChatInfo.SendAddonMessage), zero chat spam, 100% ToS-safe.
-- Zero OnUpdate loops, zero file edits in other addons (survives all RestedXP & addon updates).

local ADDON_NAME, ns = ...
local PREFIX = "DQG1"

local frame = CreateFrame("Frame", "DuoQuestGuardFrame")
local partnerState = {}      -- [shortName] = { quests = { [qid]=true }, completed = { [qid]=true }, syncBuf = {}, lastSeen = time() }
local myQuests = {}          -- [qid] = { title = "...", pushable = true/false }
local activeEscortCheck = nil -- { qid = N, title = "...", responses = { [who] = "NEED"|"HAVE"|"DONE" }, rxpPaused = bool, wasBlocked = bool }
local escortTicker = nil
local alertFrame = nil
local configFrame = nil
local hideTimer = nil
local syncTimer = nil
local lastEscortPing = 0
local rxpBridgeActive = false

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
    if DuoQuestGuardDB.escortGuard == nil then DuoQuestGuardDB.escortGuard = true end
    if DuoQuestGuardDB.rxpBridge == nil then DuoQuestGuardDB.rxpBridge = true end
    if DuoQuestGuardDB.popupAlarm == nil then DuoQuestGuardDB.popupAlarm = true end
    if DuoQuestGuardDB.syncEnabled == nil then DuoQuestGuardDB.syncEnabled = true end
    if DuoQuestGuardDB.sharePrompt == nil then DuoQuestGuardDB.sharePrompt = true end
    if DuoQuestGuardDB.sound == nil then DuoQuestGuardDB.sound = true end
    DuoQuestGuardDB.customEscorts = DuoQuestGuardDB.customEscorts or {}
    DuoQuestGuardDB.learnedEscortTitles = DuoQuestGuardDB.learnedEscortTitles or {}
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

-- Returns per-party-member status map: [shortName] = "READY"|"FAR"|"DEAD"|"COMBAT"|"OFFLINE"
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

local function stopEscortTicker()
    if escortTicker and escortTicker.Cancel then
        escortTicker:Cancel()
    end
    escortTicker = nil
end

---------------------------------------------------------------------------
-- Non-intrusive, movable Alert Banner (position saved in DuoQuestGuardDB.pos)
---------------------------------------------------------------------------

local function applyBannerPos(f)
    local db = ensureDB()
    f:ClearAllPoints()
    if db.pos and db.pos.point and db.pos.x and db.pos.y then
        f:SetPoint(db.pos.point, UIParent, db.pos.relPoint or db.pos.point, db.pos.x, db.pos.y)
    else
        f:SetPoint("TOP", UIParent, "TOP", 0, -135)
    end
end

local function ensureBanner()
    if alertFrame then return alertFrame end

    local f = CreateFrame("Frame", "DuoQuestGuardBanner", UIParent, "BackdropTemplate")
    f:SetSize(550, 88)
    applyBannerPos(f)
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local p, _, rp, x, y = self:GetPoint()
        local db = ensureDB()
        db.pos = { point = p, relPoint = rp, x = math.floor(x + 0.5), y = math.floor(y + 0.5) }
    end)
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
    body:SetPoint("TOPRIGHT", -128, -34)
    body:SetJustifyH("LEFT")
    f.body = body

    local closeBtn = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    closeBtn:SetPoint("TOPRIGHT", -2, -2)

    local actionBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    actionBtn:SetSize(108, 26)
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

-- Evaluate current activeEscortCheck against real party range + confirmed partner responses (NEED/HAVE/DONE)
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
        local ps = partnerState[name]
        local knownDone = (resp == "DONE") or (ps and ps.completed and qid > 0 and ps.completed[qid])
        local knownHave = (resp == "HAVE") or (ps and ps.quests and qid > 0 and ps.quests[qid])
        if knownDone then
            skippedDoneOrHave[#skippedDoneOrHave + 1] = name .. " (already done)"
        elseif knownHave then
            skippedDoneOrHave[#skippedDoneOrHave + 1] = name .. " (already has quest)"
        else
            if ustate == "READY" then
                readyNeed[#readyNeed + 1] = name
            else
                blockers[#blockers + 1] = name .. " (" .. ustate .. ")"
            end
        end
    end

    local rxpTag = activeEscortCheck.rxpPaused and " [RXP paused]" or ""
    if #blockers > 0 then
        activeEscortCheck.wasBlocked = true
        if playAudio then playAlertSound(true) end
        showBanner(
            "warn",
            "HOLD ON! ESCORT QUEST" .. rxpTag .. ": " .. title,
            "WAIT FOR: " .. table.concat(blockers, ", ") .. " — Do not click Accept yet!",
            0 -- stays visible until partner arrives or dialog closes
        )
    elseif #readyNeed > 0 then
        local justUnblocked = activeEscortCheck.wasBlocked
        activeEscortCheck.wasBlocked = false
        if playAudio or justUnblocked then playAlertSound(false) end
        showBanner(
            "ok",
            "ESCORT READY: " .. title,
            "Nearby & needs quest: " .. table.concat(readyNeed, ", ") .. " — Safe to Accept!",
            12,
            "Accept Quest",
            function()
                if AcceptQuest then safe(AcceptQuest) end
            end
        )
    elseif #skippedDoneOrHave > 0 then
        activeEscortCheck.wasBlocked = false
        if playAudio then playAlertSound(false) end
        showBanner(
            "ok",
            "ESCORT CLEAR: " .. title,
            "No need to wait (" .. table.concat(skippedDoneOrHave, ", ") .. ").",
            8,
            "Accept Quest",
            function()
                if AcceptQuest then safe(AcceptQuest) end
            end
        )
    end
end

local function startEscortRangeTicker()
    stopEscortTicker()
    if C_Timer and C_Timer.NewTicker then
        -- Lightweight 1s live check ONLY while an escort dialog is open so initiator sees instant green "READY" when partner walks up!
        escortTicker = C_Timer.NewTicker(1.0, function()
            if not activeEscortCheck or not inParty() then
                stopEscortTicker()
                return
            end
            renderEscortCheckBanner(false)
        end)
    end
end

---------------------------------------------------------------------------
-- Silent Chunked Party Sync Protocol (PREFIX = "DQG1")
---------------------------------------------------------------------------

local function broadcastQuestList()
    if not inParty() then return end
    local ids = {}
    for qid in pairs(myQuests) do
        ids[#ids + 1] = tostring(qid)
    end
    local chunks, cur, curLen = {}, {}, 0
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
    partnerState[who] = partnerState[who] or { quests = {}, completed = {}, syncBuf = {} }
    partnerState[who].lastSeen = time()
    local db = ensureDB()

    if cmd == "PING" then
        scanMyQuests()
        broadcastQuestList()

    elseif cmd == "SY" then
        local idxStr, totStr, listStr = rest:match("^(%d+)|(%d+)|(.*)$")
        local idx, tot = tonumber(idxStr) or 1, tonumber(totStr) or 1
        if idx == 1 then partnerState[who].syncBuf = {} end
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
        if qid > 0 then
            partnerState[who].quests[qid] = nil
            partnerState[who].completed[qid] = true
        end

    elseif cmd == "LEARN_ESC" then
        if rest and rest ~= "" then
            ns.LearnEscortTitle(rest)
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
        sendParty(string.format("ESC_RES|%d|%s", qid, status))
        if db.escortGuard and status == "NEED" then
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
        if status == "DONE" and qid > 0 then
            partnerState[who].completed[qid] = true
        elseif status == "HAVE" and qid > 0 then
            partnerState[who].quests[qid] = true
        end
        if activeEscortCheck and activeEscortCheck.qid == qid and status then
            activeEscortCheck.responses[who] = status
            renderEscortCheckBanner(false)
        end

    elseif cmd == "ESC_GO" then
        local qidStr, title = rest:match("^(%d+)|(.*)$")
        local qid = tonumber(qidStr) or 0
        title = (title and title ~= "" and title) or getQuestTitleByID(qid)
        scanMyQuests()
        if db.popupAlarm and not myQuests[qid] and not isQuestCompleted(qid) then
            playAlertSound(true)
            showBanner(
                "alert",
                who .. " STARTED ESCORT!",
                string.format("[%s] — Click ACCEPT on the quest popup right now!", title),
                16,
                "Accept Escort",
                function()
                    if ConfirmAcceptQuest then safe(ConfirmAcceptQuest) end
                end
            )
        end

    elseif cmd == "ACC" then
        local qidStr, pushStr, title = rest:match("^(%d+)|([01])|(.*)$")
        local qid = tonumber(qidStr) or 0
        if qid > 0 then
            partnerState[who].quests[qid] = true
            scanMyQuests()
            if db.syncEnabled and not myQuests[qid] and not isQuestCompleted(qid) then
                title = (title and title ~= "" and title) or getQuestTitleByID(qid)
                if pushStr == "1" then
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
        if db.sharePrompt and qid > 0 and myQuests[qid] and myQuests[qid].pushable then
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
-- RestedXP (RXPGuides) Runtime Pause/Resume Bridge
-- Verified against RXPGuides.lua:
--   - QUEST_DETAIL calls addon.QuestAutoAccept(id)   [number!] -> AcceptQuest()
--   - QUEST_ACCEPT_CONFIRM calls addon.QuestAutoAccept(arg2) [string title!] -> ConfirmAcceptQuest()
-- We ONLY pause when initiating (number id in QUEST_DETAIL, never QUEST_ACCEPT_CONFIRM on receiver!),
-- and resume is automatic as soon as partner is READY or already DONE/HAVE.
---------------------------------------------------------------------------

local function shouldPauseRXPForEscort(titleOrId)
    local db = ensureDB()
    if not db.escortGuard or not db.rxpBridge or not inParty() then
        return false
    end
    -- NEVER block receiver's QUEST_ACCEPT_CONFIRM (which passes string title, or shows QUEST_ACCEPT popup)!
    if StaticPopup_Visible and safe(StaticPopup_Visible, "QUEST_ACCEPT") then
        return false
    end
    if type(titleOrId) ~= "number" then
        return false
    end
    local qid = titleOrId
    local curQid = (GetQuestID and safe(GetQuestID)) or 0
    -- Only pause at QUEST_DETAIL (right before AcceptQuest); let GOSSIP_SHOW open the dialog so user sees it!
    if curQid == 0 or curQid ~= qid then
        return false
    end

    local title = (GetTitleText and safe(GetTitleText)) or ""
    local qtext = (GetQuestText and safe(GetQuestText)) or ""
    if not ns.IsEscortQuest(qid, title, qtext) then
        return false
    end

    local unitStates = getPartyUnitsStatus()
    for name, ustate in pairs(unitStates) do
        local ps = partnerState[name]
        local alreadyDone = ps and ps.completed and ps.completed[qid]
        local alreadyHas = ps and ps.quests and ps.quests[qid]
        if not alreadyDone and not alreadyHas and ustate ~= "READY" then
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
    if type(rxp) ~= "table" or type(rxp.QuestAutoAccept) ~= "function" then
        return
    end
    local origAutoAccept = rxp.QuestAutoAccept
    rxp.QuestAutoAccept = function(titleOrId, ...)
        local pause = shouldPauseRXPForEscort(titleOrId)
        if pause then
            if activeEscortCheck then
                activeEscortCheck.rxpPaused = true
            else
                local qid = tonumber(titleOrId) or 0
                local title = (GetTitleText and safe(GetTitleText)) or getQuestTitleByID(qid)
                activeEscortCheck = { qid = qid, title = title, responses = {}, rxpPaused = true, wasBlocked = true }
            end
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
    local db = ensureDB()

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
            stopEscortTicker()
        end
    elseif event == "QUEST_LOG_UPDATE" then
        scheduleQuestSync()
    elseif event == "CHAT_MSG_ADDON" then
        if arg1 == PREFIX and (arg3 == "PARTY" or arg3 == "RAID") then
            handleAddonMessage(arg4, arg2 or "")
        end
    elseif event == "QUEST_DETAIL" then
        if not db.escortGuard or not inParty() then return end
        local qid = (GetQuestID and safe(GetQuestID)) or 0
        local title = (GetTitleText and safe(GetTitleText)) or ""
        local qtext = (GetQuestText and safe(GetQuestText)) or ""
        if ns.IsEscortQuest(qid, title, qtext) then
            local alreadyPaused = activeEscortCheck and activeEscortCheck.qid == qid and activeEscortCheck.rxpPaused
            activeEscortCheck = {
                qid = qid,
                title = title,
                responses = {},
                rxpPaused = alreadyPaused and true or false,
                wasBlocked = false,
            }
            local now = GetTime()
            if now - lastEscortPing > 3 then
                lastEscortPing = now
                sendParty(string.format("ESC_CHK|%d|%s", qid, title:sub(1, 80)))
            end
            renderEscortCheckBanner(true)
            startEscortRangeTicker()
        else
            activeEscortCheck = nil
            stopEscortTicker()
        end
    elseif event == "QUEST_ACCEPTED" then
        local qid = tonumber(arg2) or tonumber(arg1) or 0
        scanMyQuests()
        stopEscortTicker()
        activeEscortCheck = nil
        if not inParty() or qid <= 0 then return end
        local qinfo = myQuests[qid]
        local title = (qinfo and qinfo.title) or getQuestTitleByID(qid)
        local pushable = (qinfo and qinfo.pushable) and 1 or 0
        if ns.IsEscortQuest(qid, title, "") then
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
        -- Auto-learn any new WoW: Forever escort quest title triggered by WoW itself!
        local starter = arg1 or "Partner"
        local title = arg2 or "Escort Quest"
        ns.LearnEscortTitle(title)
        if inParty() then
            sendParty("LEARN_ESC|" .. title:sub(1, 100))
        end
        if db.popupAlarm then
            playAlertSound(true)
            showBanner(
                "alert",
                "ESCORT STARTED BY " .. shortName(starter):upper() .. "!",
                string.format("[%s] — Click ACCEPT now so you don't miss it!", title),
                18,
                "Accept Escort",
                function()
                    if ConfirmAcceptQuest then safe(ConfirmAcceptQuest) end
                end
            )
        end
    elseif event == "QUEST_FINISHED" then
        activeEscortCheck = nil
        stopEscortTicker()
    end
end)

---------------------------------------------------------------------------
-- Quest Diff & In-Game Settings UI (/dqg config)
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

local function showConfigWindow()
    local db = ensureDB()
    if not configFrame then
        local f = CreateFrame("Frame", "DuoQuestGuardConfigFrame", UIParent, "BackdropTemplate")
        f:SetSize(420, 340)
        f:SetPoint("CENTER")
        f:SetFrameStrata("DIALOG")
        f:SetMovable(true)
        f:EnableMouse(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        if f.SetBackdrop then
            f:SetBackdrop({
                bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
                tile = true, tileSize = 32, edgeSize = 16,
                insets = { left = 4, right = 4, top = 4, bottom = 4 },
            })
        end

        local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        title:SetPoint("TOP", 0, -14)
        title:SetText("DuoQuestGuard v1.3.0 — Settings")

        local closeBtn = CreateFrame("Button", nil, f, "UIPanelCloseButton")
        closeBtn:SetPoint("TOPRIGHT", -4, -4)

        local checks = {
            { key = "escortGuard", label = "Escort-Guard (check partner range & status before Accept)" },
            { key = "rxpBridge",   label = "RestedXP Bridge (pause RXP auto-accept on escorts if partner not ready)" },
            { key = "popupAlarm",  label = "Escort-Popup Alarm (gold banner + Accept button on partner start)" },
            { key = "syncEnabled", label = "Duo Quest-Sync (notify when partner takes a quest you lack)" },
            { key = "sharePrompt", label = "1-Click Share Prompt (only when partner confirms NEED_SHARE)" },
            { key = "sound",       label = "Sound Alerts" },
        }

        f.boxes = {}
        for i, item in ipairs(checks) do
            local cb = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
            cb:SetPoint("TOPLEFT", 18, -42 - (i - 1) * 32)
            local lbl = cb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            lbl:SetPoint("LEFT", cb, "RIGHT", 4, 0)
            lbl:SetWidth(345)
            lbl:SetJustifyH("LEFT")
            lbl:SetText(item.label)
            cb:SetScript("OnClick", function(self)
                ensureDB()[item.key] = self:GetChecked() and true or false
            end)
            f.boxes[item.key] = cb
        end

        local statusText = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        statusText:SetPoint("TOPLEFT", 22, -242)
        statusText:SetPoint("TOPRIGHT", -22, -242)
        statusText:SetJustifyH("LEFT")
        f.statusText = statusText

        local function makeBtn(label, x, y, w, fn)
            local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
            b:SetSize(w, 24)
            b:SetPoint("BOTTOMLEFT", x, y)
            b:SetText(label)
            b:SetScript("OnClick", fn)
            return b
        end

        makeBtn("Test Banner", 18, 48, 120, function()
            playAlertSound(true)
            showBanner("warn", "HOLD ON! ESCORT QUEST: Rescue OOX-17/TN!", "WAIT FOR: Partner (FAR) — Drag banner to reposition.", 10, "Accept Quest", function() end)
        end)
        makeBtn("Quest Diff", 148, 48, 120, printQuestDiff)
        makeBtn("Sync Now", 278, 48, 120, function()
            scanMyQuests()
            sendParty("PING")
            broadcastQuestList()
            print("|cff00ff99[DuoQuestGuard]|r Triggered silent party quest sync.")
        end)
        makeBtn("Reset Banner Pos", 18, 16, 140, function()
            ensureDB().pos = nil
            if alertFrame then applyBannerPos(alertFrame) end
            print("|cff00ff99[DuoQuestGuard]|r Banner position reset to top-center.")
        end)

        configFrame = f
    end

    for k, cb in pairs(configFrame.boxes) do
        cb:SetChecked(db[k] and true or false)
    end
    local peers = {}
    for who in pairs(partnerState) do peers[#peers + 1] = who end
    configFrame.statusText:SetText(string.format(
        "RestedXP Bridge: %s | Connected peers: %s",
        rxpBridgeActive and "|cff00ff00ACTIVE|r" or "|cffaaaaaaNot loaded|r",
        #peers > 0 and table.concat(peers, ", ") or "none"
    ))
    configFrame:Show()
end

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

    if cmd == "config" or cmd == "options" or cmd == "settings" then
        showConfigWindow()
    elseif cmd == "diff" then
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
            "Accept Quest",
            function() print("|cff00ff99[DuoQuestGuard]|r Test button clicked!") end
        )
    else
        local peers = {}
        for who in pairs(partnerState) do peers[#peers + 1] = who end
        print("|cff00ff99[DuoQuestGuard v1.3.0]|r Commands: /dqg config | /dqg diff | /dqg sync now | /dqg test | /dqg escort <questID>")
        print(string.format("  EscortGuard=%s | RXPBridge=%s (%s) | Sound=%s | Peers: %s",
            db.escortGuard and "ON" or "OFF",
            db.rxpBridge and "ON" or "OFF",
            rxpBridgeActive and "ACTIVE" or "not loaded",
            db.sound and "ON" or "OFF",
            #peers > 0 and table.concat(peers, ", ") or "none"
        ))
    end
end
