-- DuoQuestGuard: Silent two-way party quest-sync, smart Auto-Share & Auto-Accept,
-- strict 28-yard Escort Quest Guard with Auto-Start (when ALL ready) & Auto-Accept Escort Popups,
-- RestedXP (RXPGuides) runtime pause/resume bridge, /dqg diff, and native WoW Toast + Settings UI.
-- 100% hidden PARTY addon messages (C_ChatInfo.SendAddonMessage), zero chat spam, 100% ToS-safe.
-- Zero OnUpdate loops, zero file edits in other addons (survives all RestedXP & addon updates).

local ADDON_NAME, ns = ...
local PREFIX = "DQG1"
local VERSION = "1.11.0"

local frame = CreateFrame("Frame", "DuoQuestGuardFrame")
local partnerState = {}      -- [shortName] = { quests = { [qid]=true }, completed = { [qid]=true }, syncBuf = {}, lastSeen = time() }
local myQuests = {}          -- [qid] = { title = "...", pushable = true/false }
local activeEscortCheck = nil -- { qid = N, title = "...", responses = { [who] = "NEED"|"HAVE"|"DONE" }, rxpPaused = bool, wasBlocked = bool }
local escortTicker = nil
local alertFrame = nil
local configFrame = nil
local showBanner = nil
local showConfigWindow = nil
local hideTimer = nil
local syncTimer = nil
local escortAutoStartTimer = nil
local lastEscortPing = 0
local rxpBridgeActive = false
local lastAutoShared = {}       -- [qid] = GetTime() anti-spam
local pendingAutoShares = {}    -- [qid] = { who = "...", title = "..." } queued if in combat
local expectedSharedQuests = {} -- [qid] = { who = "...", title = "...", expiresAt = GetTime() + 30 }
local seenQuestStartItems = {}  -- [itemID] = true (prevents login spam for existing bag items)
local bagScanInitialized = false
local waitingOnPartner = {}     -- [qid] = { title=..., startedAt=..., heldStep=..., heldTarget=..., heldGuide=..., peers={ [who]={done=bool, text=...} }, hadIncomplete=bool, timer=... }
local partnerWaitingOnMe = {}   -- [qid] = true (send live progress updates only for quests partner is waiting on)
local dismissedReadyCheck = {}  -- [qid] = true (ready-check settled: Move On, everyone done, or no reply)
local prevQuestComplete = {}    -- [qid] = bool
local rxpAddonRef = nil
local answers = {}              -- [qid] = { [who] = { state="NEED"|"HAVE"|"DONE"|"NEVER"|"LATER", done=bool, text="..." } }, asked when a quest window opens
local partnerClassQuests = {}   -- [qid] = "WARLOCK": the partner's quest log lists it under their class

local function safe(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b, c, d, e, f, g, h = pcall(fn, ...)
    if not ok then return nil end
    return a, b, c, d, e, f, g, h
end

-- Values the client hides from addons ("secret") raise an error as soon as they are tested or compared
local function isSecret(v)
    return issecretvalue and issecretvalue(v) and true or false
end

-- First name only. Forever names the sender of an addon message with the surname ("Moo Steakhouse"),
-- while UnitName's first return is just "Moo": without this no peer ever matches a party unit, and our
-- own messages echoed by the party channel look like they came from a partner.
local function shortName(name)
    if isSecret(name) or type(name) ~= "string" then return "" end
    return name:match("^([^%-%s]+)") or name
end

-- safe() for yes/no unit checks; a hidden answer counts as no
local function check(fn, ...)
    local v = safe(fn, ...)
    if isSecret(v) then return false end
    return v and true or false
end

local function ensureDB()
    DuoQuestGuardDB = DuoQuestGuardDB or {}
    if DuoQuestGuardDB.escortGuard == nil then DuoQuestGuardDB.escortGuard = true end
    if DuoQuestGuardDB.rxpBridge == nil then DuoQuestGuardDB.rxpBridge = true end
    if DuoQuestGuardDB.popupAlarm == nil then DuoQuestGuardDB.popupAlarm = true end
    if DuoQuestGuardDB.syncEnabled == nil then DuoQuestGuardDB.syncEnabled = true end
    if DuoQuestGuardDB.autoShare == nil then DuoQuestGuardDB.autoShare = true end
    if DuoQuestGuardDB.autoAcceptShared == nil then DuoQuestGuardDB.autoAcceptShared = true end
    if DuoQuestGuardDB.questItemAlert == nil then DuoQuestGuardDB.questItemAlert = true end
    if DuoQuestGuardDB.duoReadyCheck == nil then DuoQuestGuardDB.duoReadyCheck = true end
    if DuoQuestGuardDB.autoAcceptEscortPopup == nil then DuoQuestGuardDB.autoAcceptEscortPopup = true end
    if DuoQuestGuardDB.autoStartEscort == nil then DuoQuestGuardDB.autoStartEscort = true end
    if DuoQuestGuardDB.sharePrompt == nil then DuoQuestGuardDB.sharePrompt = true end
    if DuoQuestGuardDB.questView == nil then DuoQuestGuardDB.questView = true end
    if DuoQuestGuardDB.sound == nil then DuoQuestGuardDB.sound = true end
    if DuoQuestGuardDB.locked == nil then DuoQuestGuardDB.locked = false end
    if type(DuoQuestGuardDB.anchorMode) ~= "string" then DuoQuestGuardDB.anchorMode = "free" end
    if type(DuoQuestGuardDB.bannerScale) ~= "number" then DuoQuestGuardDB.bannerScale = 1.0 end
    DuoQuestGuardDB.bannerScale = math.max(0.65, math.min(1.50, DuoQuestGuardDB.bannerScale))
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

local function hasAnyPeer()
    return next(partnerState) ~= nil
end

-- Everything goes out through a box. The game takes about ten messages at once and then one a second; what it refuses is sent
-- again. Questions and answers go before the long quest list, and a newer message about the same thing (slot) replaces the older.
local box, credit, creditAt, waitUntil, pumping = {}, 8, 0, 0, false
local AGAIN_IF = { [3] = true, [8] = true, [9] = true, [11] = true } -- Enum.SendAddonMessageResult: too fast (3, 8), trouble (9), closed just now (11)

local function pumpBox()
    local now = GetTime()
    credit, creditAt = math.min(8, credit + now - creditAt), now
    if not inParty() then box = {} end
    while box[1] and credit >= 1 and now >= waitUntil do
        local at = 1
        for i, m in ipairs(box) do
            if not m.list then at = i break end
        end
        local m = box[at]
        local send = C_ChatInfo and C_ChatInfo.SendAddonMessage or SendAddonMessage
        local result = send and safe(send, PREFIX, m.text, "PARTY")
        if AGAIN_IF[result] and m.tries < 10 then
            m.tries, waitUntil = m.tries + 1, now + 2
        else
            table.remove(box, at)
            credit = credit - 1
        end
    end
    if box[1] and not pumping and C_Timer and C_Timer.After then
        pumping = true
        C_Timer.After(1, function()
            pumping = false
            pumpBox()
        end)
    end
end

local function sendParty(msg, slot, list)
    if not inParty() then return end
    if slot then
        for i = #box, 1, -1 do
            if box[i].slot == slot then table.remove(box, i) end
        end
    end
    box[#box + 1] = { text = msg, slot = slot, list = list, tries = 0 }
    pumpBox()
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

---------------------------------------------------------------------------
-- Can this character take the quest at all? Questie (optional) knows class, race, level, profession
-- and quest-chain requirements and checks them against our own character.
---------------------------------------------------------------------------

local function questieModule(name)
    -- Before Questie is ready it answers "wrong class" to everything, and remembers that answer
    if not (QuestieLoader and Questie and Questie.API and Questie.API.isReady) then return nil end
    return safe(QuestieLoader.ImportModule, QuestieLoader, name)
end

-- Calls module:method(...) and returns the answer only when it is a non-empty text
local function questieText(moduleName, method, ...)
    local m = questieModule(moduleName)
    local text = m and safe(m[method], m, ...)
    return type(text) == "string" and text ~= "" and text or nil
end

local function firstUnfinishedQuest(ids)
    for _, id in ipairs(type(ids) == "table" and ids or {}) do
        id = math.abs(id)
        if not isQuestCompleted(id) then
            local db = questieModule("QuestieDB")
            local name = db and safe(db.QueryQuestSingle, id, "name")
            return "[" .. (name or getQuestTitleByID(id)) .. "]"
        end
    end
    return "an earlier quest"
end

local function professionText(skill)
    local name = type(skill) == "table" and questieText("QuestieProfessions", "GetProfessionName", skill[1])
    return name or "a profession"
end

-- Returns nil when we can take it (or nobody knows), otherwise kind, reason, class name:
--   "never" = not for this character (class, race, faction, outgrown)
--   "later" = the game refuses it for now (level, profession)
--   "chain" = Questie thinks something else comes first. It can be wrong, so sharing is still tried.
local function whyNotForMe(qid)
    local QDB = questieModule("QuestieDB")
    local missing, state = {}, nil
    if QDB then
        local _, _, st, reqs = safe(QDB.IsDoableVerbose, qid, true, true, true)
        state = st
        for _, req in ipairs(type(reqs) == "table" and reqs or {}) do
            if not req.isMet then missing[req.field] = req.value or true end
        end
    end

    if missing.requiredClasses then
        local names = questieText("QuestieLib", "GetClassString", missing.requiredClasses)
        return "never", (names or "Another class") .. " only", names and not names:find(",") and names or nil
    end
    local token = partnerClassQuests[qid]
    if token and UnitClass and select(2, UnitClass("player")) ~= token then
        local name = LOCALIZED_CLASS_NAMES_MALE and LOCALIZED_CLASS_NAMES_MALE[token] or token
        return "never", name .. " only", name
    end
    if missing.requiredRaces then
        local names = questieText("QuestieLib", "GetRaceString", missing.requiredRaces)
        return "never", (names or "Another race") .. " only"
    end
    if missing.requiredMaxLevel then
        return "never", string.format("Only up to level %d", missing.requiredMaxLevel)
    end

    if missing.requiredLevel then
        return "later", string.format("You need level %d", missing.requiredLevel)
    end
    local skill = missing.requiredSkill
    if skill then
        return "later", string.format("You need %s %d", professionText(skill), type(skill) == "table" and skill[2] or 1)
    end
    if missing.requiredRanks then
        return "later", "You need a higher rank in " .. professionText(missing.requiredRanks[1])
    end
    if missing.requiredSpecialization then
        local name = questieText("QuestieProfessions", "GetSpecializationName", missing.requiredSpecialization)
        return "later", "You need " .. (name or "a profession specialization")
    end

    local before = missing.preQuestGroup or missing.preQuestSingle
    if before and not missing.preQuestGroup then
        -- One of these is enough; Questie can leave out those only the other faction gets
        local journey = questieModule("JourneyPrerequisites")
        before = journey and safe(journey.GetOneOf, qid) or before
    end
    if before then return "chain", "You need to finish " .. firstUnfinishedQuest(before) .. " first" end
    local start = missing.parentQuest or missing.availableStartingWith
    if start then return "chain", "You need to pick up " .. firstUnfinishedQuest({ start }) .. " first" end
    if missing.requiredMinRep then return "chain", "Your reputation is too low" end
    if missing.requiredMaxRep then return "chain", "Your reputation is too high" end
    local S = QDB and QDB.DoableStates
    if S and state then
        if state == S.EXCLUSIVE_COMPLETED or state == S.EXCLUSIVE_IN_QUEST_LOG then
            return "chain", "You took another version of it"
        elseif state == S.NEXTQUESTINCHAIN_ACTIVE_OR_COMPLETED or state == S.BREADCRUMB_FOLLOWUP then
            return "chain", "You are already past it"
        end
    end
    -- Event, daily and "hidden by Questie" answers are ignored: the partner just got the quest
    return nil
end

local function getQuestProgressInfo(qid)
    if not qid or qid <= 0 then return true, "" end
    if isQuestCompleted(qid) then return true, "" end
    if not myQuests[qid] then return true, "" end
    if C_QuestLog and C_QuestLog.IsComplete and safe(C_QuestLog.IsComplete, qid) then
        return true, ""
    end
    local parts = {}
    local allDone = true
    if C_QuestLog and C_QuestLog.GetQuestObjectives then
        local objs = safe(C_QuestLog.GetQuestObjectives, qid)
        if type(objs) == "table" and #objs > 0 then
            for _, o in ipairs(objs) do
                if not o.finished then
                    allDone = false
                    if o.text and o.text ~= "" then
                        parts[#parts + 1] = o.text
                    end
                end
            end
            return allDone, table.concat(parts, ", ")
        end
    end
    return false, "in progress"
end

local function releaseRXPHold(qid, hideBannerIfShowing)
    local w = waitingOnPartner[qid]
    if not w then return end
    if w.timer and w.timer.Cancel then w.timer:Cancel() end
    waitingOnPartner[qid] = nil
    if hideBannerIfShowing and alertFrame and alertFrame:IsShown() then
        alertFrame:Hide()
    end
    local rxp, heldStep, target, guide = rxpAddonRef, w.heldStep, w.heldTarget, w.heldGuide
    if rxp and heldStep and C_Timer and C_Timer.After then
        C_Timer.After(0.15, function()
            -- Only continue if RXP is still parked on the step we held
            if not (RXPCData and rxp.currentGuide == guide and tonumber(RXPCData.currentStep) == heldStep) then return end
            if target and getQuestProgressInfo(qid) then
                -- Resume the blocked advance through RXP's own update loop. Reloading heldStep instead
                -- would reset its already finished elements.
                rxp.nextStep = rxp.nextStep or target
            else
                rxp.updateSteps = true
            end
        end)
    end
end

local function renderReadyCheckBanner(qid)
    local w = waitingOnPartner[qid]
    if not w then return end
    local pendingLines = {}
    local anyRepliedIncomplete = false
    for who, info in pairs(w.peers) do
        if info.replied and not info.done then
            anyRepliedIncomplete = true
            local prog = (info.text and info.text ~= "") and (": " .. info.text) or " (in progress)"
            pendingLines[#pendingLines + 1] = who .. prog
        end
    end
    if anyRepliedIncomplete and #pendingLines > 0 then
        w.hadIncomplete = true
        local holdTag = w.heldStep and " [RXP held]" or ""
        showBanner(
            "ready",
            (w.title or getQuestTitleByID(qid)) .. holdTag,
            "Partner still needs — " .. table.concat(pendingLines, " | "),
            0,
            "Move On",
            function()
                dismissedReadyCheck[qid] = true
                releaseRXPHold(qid, true)
            end
        )
    else
        -- Check if every tracked peer has replied done
        local allRepliedDone = true
        for _, info in pairs(w.peers) do
            if not info.replied or not info.done then
                allRepliedDone = false
                break
            end
        end
        if allRepliedDone then
            local hadWait = w.hadIncomplete
            local title = w.title or getQuestTitleByID(qid)
            -- Settled: without this RXP's next advance would start a new check, hold again, and never move on
            dismissedReadyCheck[qid] = true
            releaseRXPHold(qid, not hadWait)
            if hadWait then
                playAlertSound(false)
                showBanner(
                    "ok",
                    "Both of you are done",
                    string.format("[%s] is finished, moving on.", title),
                    6
                )
            end
        end
    end
end

local function startDuoReadyCheck(qid, title, heldStep)
    local db = ensureDB()
    if not db.duoReadyCheck or not inParty() or not hasAnyPeer() or dismissedReadyCheck[qid] then
        return false
    end
    local interestedPeers = {}
    local anyPeer = false
    for who, st in pairs(partnerState) do
        if st and st.quests and st.quests[qid] then
            interestedPeers[who] = { replied = false, done = false, text = "" }
            anyPeer = true
        end
    end
    if not anyPeer then return false end

    local existing = waitingOnPartner[qid]
    if existing then
        if heldStep and not existing.heldStep then existing.heldStep = heldStep end
        return true
    end

    title = (title and title ~= "" and title) or getQuestTitleByID(qid)
    local entry = {
        title = title,
        startedAt = GetTime(),
        heldStep = heldStep,
        peers = interestedPeers,
        hadIncomplete = false,
    }
    -- 3s silent safety auto-release if partner doesn't reply (e.g. older addon version or offline)
    -- Never shows a stuck "checking..." banner!
    if C_Timer and C_Timer.NewTimer then
        entry.timer = C_Timer.NewTimer(3.0, function()
            local w = waitingOnPartner[qid]
            if not w then return end
            -- Stop waiting for peers that never answered, so they cannot block the others' result
            for who, info in pairs(w.peers) do
                if not info.replied then w.peers[who] = nil end
            end
            if next(w.peers) == nil then
                dismissedReadyCheck[qid] = true
                releaseRXPHold(qid, true)
            else
                renderReadyCheckBanner(qid)
            end
        end)
    end
    waitingOnPartner[qid] = entry
    sendParty(string.format("QDONE_CHK|%d|%s", qid, title:sub(1, 80)))
    return true
end

-- Partner reloaded (and forgot that we are waiting): ask again
local function resendReadyChecks(who)
    for qid, w in pairs(waitingOnPartner) do
        if w.peers[who] then
            sendParty(string.format("QDONE_CHK|%d|%s", qid, (w.title or ""):sub(1, 80)))
        end
    end
end

-- Never keep waiting for a partner who went offline
local function dropOfflinePeers()
    local offline = {}
    local n = (GetNumSubgroupMembers and safe(GetNumSubgroupMembers)) or 0
    for i = 1, n do
        local unit = "party" .. i
        if UnitExists(unit) and not UnitIsConnected(unit) then
            offline[shortName(UnitName(unit))] = true
        end
    end
    if next(offline) == nil then return end
    local affected = {}
    for qid, w in pairs(waitingOnPartner) do
        for who in pairs(w.peers) do
            if offline[who] then
                w.peers[who] = nil
                affected[qid] = true
            end
        end
    end
    for qid in pairs(affected) do
        if next(waitingOnPartner[qid].peers) == nil then
            dismissedReadyCheck[qid] = true
            releaseRXPHold(qid, true)
        else
            renderReadyCheckBanner(qid)
        end
    end
end

local function checkMyQuestCompletionsAndProgress()
    if not inParty() or not hasAnyPeer() then return end
    local db = ensureDB()
    -- 1. Send live progress updates ONLY for quests a partner asked us about
    for qid in pairs(partnerWaitingOnMe) do
        local done, progText = getQuestProgressInfo(qid)
        if done then
            partnerWaitingOnMe[qid] = nil
            sendParty(string.format("QDONE_RES|%d|1|", qid), "done" .. qid)
        else
            sendParty(string.format("QDONE_RES|%d|0|%s", qid, (progText or ""):sub(1, 100)), "done" .. qid)
        end
    end
    -- 2. Detect newly completed quests on our side and trigger Ready-Check if partner also has it
    if not db.duoReadyCheck then return end
    for qid in pairs(dismissedReadyCheck) do
        -- Taken again, or progress lost: a later completion deserves a new check
        if myQuests[qid] and not getQuestProgressInfo(qid) then dismissedReadyCheck[qid] = nil end
    end
    for qid, info in pairs(myQuests) do
        local done = (C_QuestLog and C_QuestLog.IsComplete and safe(C_QuestLog.IsComplete, qid)) and true or false
        if done and prevQuestComplete[qid] == false then
            startDuoReadyCheck(qid, info.title, nil)
        end
        prevQuestComplete[qid] = done
    end
end

local function scanMyQuests()
    local qmap = {}
    if C_QuestLog and C_QuestLog.GetNumQuestLogEntries and C_QuestLog.GetInfo then
        local n = safe(C_QuestLog.GetNumQuestLogEntries) or 0
        local myClass = UnitClass and UnitClass("player")
        local header
        for i = 1, n do
            local info = safe(C_QuestLog.GetInfo, i)
            if info and info.isHeader then header = info.title end
            if info and not info.isHeader and not info.isHidden and info.questID and info.questID > 0 then
                local pushable = false
                if C_QuestLog.IsPushableQuest then
                    pushable = safe(C_QuestLog.IsPushableQuest, info.questID) and true or false
                end
                qmap[info.questID] = { title = info.title or ("Quest #" .. info.questID), pushable = pushable,
                    classQuest = header ~= nil and header == myClass }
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

local function inCombat()
    return (InCombatLockdown and InCombatLockdown()) or (UnitAffectingCombat and UnitAffectingCombat("player"))
end

local function shareQuestByID(qid)
    if not qid or qid <= 0 or inCombat() then return false end
    if C_QuestLog and C_QuestLog.SetSelectedQuest and QuestLogPushQuest then
        local prev = C_QuestLog.GetSelectedQuest and safe(C_QuestLog.GetSelectedQuest)
        local idx = C_QuestLog.GetLogIndexForQuestID and safe(C_QuestLog.GetLogIndexForQuestID, qid)
        safe(C_QuestLog.SetSelectedQuest, qid)
        if idx and idx > 0 then
            safe(QuestLogPushQuest, idx)
        else
            safe(QuestLogPushQuest)
        end
        if prev and prev > 0 and prev ~= qid then
            safe(C_QuestLog.SetSelectedQuest, prev)
        end
        return true
    end
    if SelectQuestLogEntry and QuestLogPushQuest and GetNumQuestLogEntries and GetQuestLogTitle then
        local n = safe(GetNumQuestLogEntries) or 0
        for i = 1, n do
            local _, _, _, isHeader, _, _, _, id = safe(GetQuestLogTitle, i)
            if not isHeader and id == qid then
                safe(SelectQuestLogEntry, i)
                safe(QuestLogPushQuest, i)
                return true
            end
        end
    end
    return false
end

local function executeAutoShare(qid, who, title)
    if not inParty() or not myQuests[qid] or not myQuests[qid].pushable then return end
    if inCombat() then
        pendingAutoShares[qid] = { who = who, title = title }
        showBanner(
            "info",
            "Queued Auto-Share for " .. who,
            string.format("[%s] — In combat; will auto-share as soon as combat ends.", title),
            8
        )
        return
    end
    local now = GetTime()
    if lastAutoShared[qid] and (now - lastAutoShared[qid]) < 15 then return end
    lastAutoShared[qid] = now
    pendingAutoShares[qid] = nil
    local ok = shareQuestByID(qid)
    if ok then
        playAlertSound(false)
        showBanner(
            "ok",
            "Auto-shared with " .. who,
            string.format("[%s] — Shared automatically (confirmed missing by %s).", title, who),
            6,
            "Share Again",
            function() shareQuestByID(qid) end
        )
    end
end

-- Returns status map ONLY for confirmed DuoQuestGuard peers in party:
-- [shortName] = "READY"|"FAR"|"DEAD"|"COMBAT"|"OFFLINE"
-- Non-addon PUG players are intentionally ignored (we cannot check their quest state).
local function getPartyUnitsStatus()
    local out = {}
    local n = (GetNumSubgroupMembers and safe(GetNumSubgroupMembers)) or 0
    for i = 1, n do
        local unit = "party" .. i
        if UnitExists(unit) then
            local name = shortName(UnitName(unit))
            if partnerState[name] then
                if not check(UnitIsConnected, unit) then
                    out[name] = "OFFLINE"
                elseif check(UnitIsDeadOrGhost, unit) then
                    out[name] = "DEAD"
                else
                    -- CheckInteractDistance(unit, 4) is ~28 yards (safe escort accept radius).
                    -- Do NOT fall back to UnitInRange (40 yards!) when CheckInteractDistance exists.
                    local near = false
                    if CheckInteractDistance then
                        near = check(CheckInteractDistance, unit, 4)
                    elseif UnitInRange then
                        near = check(UnitInRange, unit)
                    end
                    if not near then
                        out[name] = "FAR"
                    elseif check(UnitAffectingCombat, unit) then
                        out[name] = "COMBAT"
                    else
                        out[name] = "READY"
                    end
                end
            end
        end
    end
    return out
end

local function hasItemInBags(targetItemID)
    if not targetItemID or targetItemID <= 0 then return false end
    if C_Container and C_Container.GetContainerNumSlots and C_Container.GetContainerItemID then
        for bag = 0, 4 do
            local slots = safe(C_Container.GetContainerNumSlots, bag) or 0
            for slot = 1, slots do
                if safe(C_Container.GetContainerItemID, bag, slot) == targetItemID then
                    return true
                end
            end
        end
    elseif GetItemCount then
        return (safe(GetItemCount, targetItemID) or 0) > 0
    end
    return false
end

local function scanBagsForQuestStartItems(announce)
    if not (C_Container and C_Container.GetContainerNumSlots and C_Container.GetContainerItemQuestInfo) then
        return
    end
    local current = {}
    for bag = 0, 4 do
        local slots = safe(C_Container.GetContainerNumSlots, bag) or 0
        for slot = 1, slots do
            local qinfo = safe(C_Container.GetContainerItemQuestInfo, bag, slot)
            local qid = qinfo and (qinfo.questID or qinfo.questId)
            if qid and qid > 0 and not qinfo.isActive then
                local itemID = safe(C_Container.GetContainerItemID, bag, slot) or 0
                if itemID > 0 then
                    current[itemID] = true
                    if announce and bagScanInitialized and not seenQuestStartItems[itemID] and inParty() and hasAnyPeer() then
                        local itemName = (C_Item and C_Item.GetItemNameByID and safe(C_Item.GetItemNameByID, itemID))
                            or (GetItemInfo and safe(GetItemInfo, itemID))
                            or ("Item #" .. tostring(itemID))
                        sendParty(string.format("QITEM|%d|%d|%s", itemID, qid, tostring(itemName):sub(1, 80)))
                    end
                    seenQuestStartItems[itemID] = true
                end
            end
        end
    end
    -- Forget items no longer in bags so if looted again later it can announce cleanly
    for itemID in pairs(seenQuestStartItems) do
        if not current[itemID] then
            seenQuestStartItems[itemID] = nil
        end
    end
    bagScanInitialized = true
end

---------------------------------------------------------------------------
-- How a quest stands for the others in the party: their own DuoQuestGuard first, then what Questie has heard from theirs,
-- and the game itself, which knows who is on a quest also without any addon.
---------------------------------------------------------------------------

-- On the quest?, finished?, "3/8" of the first thing that is left
local function questieProgress(who, qid)
    local comms = questieModule("QuestieComms")
    local logs = comms and type(comms.remoteQuestLogs) == "table" and comms.remoteQuestLogs[qid]
    for name, objectives in pairs(type(logs) == "table" and logs or {}) do
        if shortName(name) == who and type(objectives) == "table" then
            local left
            for _, o in ipairs(objectives) do
                if type(o) == "table" and not o.finished and not left then
                    left = tostring(o.fulfilled or 0) .. "/" .. tostring(o.required or "?")
                end
            end
            return true, objectives[1] ~= nil and not left, left or ""
        end
    end
    return false, false, ""
end

local function partyUnit(who)
    for i = 1, 4 do
        local unit = "party" .. i
        if check(UnitExists, unit) and shortName((safe(UnitName, unit))) == who then return unit end
    end
end

-- "have" (then: finished?, what is left), "done", "never" and "later" (then nil and the reason), "need" (they said so),
-- "missing" (not in their quest log) or "unknown"
local function standing(who, qid)
    if not qid or qid <= 0 then return "unknown" end
    local a, ps, unit = answers[qid] and answers[qid][who], partnerState[who], partyUnit(who)
    local state = a and a.state
    if state == "DONE" then return "done" end
    local onIt, finished, left = questieProgress(who, qid)
    if state == "HAVE" then return "have", a.done or finished, a.text ~= "" and a.text or left end
    if ps and ps.quests and ps.quests[qid] or onIt
        or unit and C_QuestLog and check(C_QuestLog.IsUnitOnQuest, unit, qid) then
        return "have", finished, left
    end
    if ps and ps.completed and ps.completed[qid] then return "done" end
    if state == "NEVER" or state == "LATER" then return state:lower(), nil, a.text end
    return state == "NEED" and "need" or ps and "missing" or "unknown"
end

-- Nothing to wait for with an escort
local NO_WAIT = { have = "already has the quest", done = "has already done it", never = "it is not for them", later = "cannot take it yet" }

local function answerFrom(who, qid, state, done, text)
    answers[qid] = answers[qid] or {}
    answers[qid][who] = { state = state, done = done or false, text = text or "" }
end

local renderQuestView                   -- true when the state is shown in the quest window itself

local function cancelEscortAutoStart()
    if escortAutoStartTimer and escortAutoStartTimer.Cancel then
        escortAutoStartTimer:Cancel()
    end
    escortAutoStartTimer = nil
end

local function stopEscortTicker()
    cancelEscortAutoStart()
    if escortTicker and escortTicker.Cancel then
        escortTicker:Cancel()
    end
    escortTicker = nil
end

---------------------------------------------------------------------------
-- Native WoW Toast Alert Banner (movable, dockable, scalable, lockable, Settings shortcut)
---------------------------------------------------------------------------

local ANCHOR_MODES = {
    { key = "free",           label = "Free (Drag anywhere)" },
    { key = "questie_top",    label = "Above Questie Tracker" },
    { key = "questie_bottom", label = "Below Questie Tracker" },
    { key = "rxp_top",        label = "Above RestedXP" },
    { key = "rxp_bottom",     label = "Below RestedXP" },
    { key = "blizz_top",      label = "Above Blizzard Tracker" },
}

local function getAnchorLabel(mode)
    for _, m in ipairs(ANCHOR_MODES) do
        if m.key == mode then return m.label end
    end
    return "Free (Drag anywhere)"
end

local function resolveDockTarget(mode)
    if mode == "questie_top" or mode == "questie_bottom" then
        local qf = _G.Questie_BaseFrame
        if qf and qf:IsShown() then return qf, (mode == "questie_top" and "TOP" or "BOTTOM") end
    elseif mode == "rxp_top" or mode == "rxp_bottom" then
        local rf = _G.RXPFrame
        if rf and rf:IsShown() then return rf, (mode == "rxp_top" and "TOP" or "BOTTOM") end
    elseif mode == "blizz_top" then
        local bf = _G.ObjectiveTrackerFrame or _G.QuestWatchFrame
        if bf and bf:IsShown() then return bf, "TOP" end
    end
    return nil, nil
end

local function applyBannerLayout(f)
    local db = ensureDB()
    local sc = math.max(0.65, math.min(1.50, tonumber(db.bannerScale) or 1.0))

    -- DialogueUI hides UIParent (and everything in it) while a quest dialog is open, so an escort
    -- banner must leave UIParent and sit next to the dialog, or nobody sees why we are waiting.
    local dialog = f.isEscortCheck and _G.DUIQuestFrame
    f.onDialog = (dialog and dialog:IsShown()) and true or false
    if f.onDialog then
        local uiScale = UIParent:GetEffectiveScale() or 1
        if f:GetParent() ~= nil then f:SetParent(nil) end
        f:SetFrameStrata("FULLSCREEN_DIALOG")
        f:SetScale(sc * uiScale)
        f:SetWidth(446)
        f:ClearAllPoints()
        local cx = dialog:GetCenter()
        local onRight = cx and cx * dialog:GetEffectiveScale() > UIParent:GetWidth() * uiScale / 2
        if onRight then
            f:SetPoint("BOTTOMRIGHT", dialog, "BOTTOMLEFT", -12, 24)
        else
            f:SetPoint("BOTTOMLEFT", dialog, "BOTTOMRIGHT", 12, 24)
        end
        return
    end
    if f:GetParent() ~= UIParent then
        f:SetParent(UIParent)
        f:SetFrameStrata("DIALOG")
    end

    f:SetScale(sc)
    f:ClearAllPoints()

    local dockFrame, edge = resolveDockTarget(db.anchorMode)
    if dockFrame then
        local tw = (dockFrame.GetWidth and dockFrame:GetWidth()) or 320
        local w = math.max(300, math.min(446, math.floor(tw + 0.5)))
        f:SetWidth(w)
        if edge == "TOP" then
            f:SetPoint("BOTTOMRIGHT", dockFrame, "TOPRIGHT", 0, 6)
        else
            f:SetPoint("TOPRIGHT", dockFrame, "BOTTOMRIGHT", 0, -6)
        end
        return
    end

    f:SetWidth(446)
    if db.pos and db.pos.point and db.pos.x and db.pos.y then
        f:SetPoint(db.pos.point, UIParent, db.pos.relPoint or db.pos.point, db.pos.x, db.pos.y)
    else
        f:SetPoint("TOP", UIParent, "TOP", 0, -135)
    end
end

local function applyBannerPos(f)
    applyBannerLayout(f)
end

-- Own icons with the ring in the same image, so it is always centered
local ICONS = "Interface\\AddOns\\" .. ADDON_NAME .. "\\Icons\\"

local BANNER_STYLES = {
    warn = {
        accent = { 0.95, 0.24, 0.22 },
        title  = { 1.00, 0.34, 0.30 },
        icon   = ICONS .. "Waiting",
        tag    = "ESCORT QUEST - WAITING FOR PARTNER",
    },
    alert = {
        accent = { 0.96, 0.75, 0.16 },
        title  = { 1.00, 0.84, 0.25 },
        icon   = ICONS .. "Alert",
        tag    = "ESCORT ALERT",
    },
    ok = {
        accent = { 0.22, 0.86, 0.42 },
        title  = { 0.35, 1.00, 0.52 },
        icon   = ICONS .. "Ready",
        tag    = "READY",
    },
    ready = {
        accent = { 0.96, 0.75, 0.16 },
        title  = { 1.00, 0.84, 0.25 },
        icon   = ICONS .. "Step",
        tag    = "DUO READY CHECK",
    },
    writ = {
        accent = { 0.96, 0.75, 0.16 },
        title  = { 1.00, 0.84, 0.25 },
        icon   = ICONS .. "Quest",
        tag    = "CRAFTSMAN'S WRIT",
    },
    loot = {
        accent = { 0.96, 0.75, 0.16 },
        title  = { 1.00, 0.84, 0.25 },
        icon   = ICONS .. "Quest",
        tag    = "QUEST ITEM",
    },
    info = {
        accent = { 0.26, 0.72, 0.96 },
        title  = { 0.55, 0.86, 1.00 },
        icon   = ICONS .. "Quest",
        tag    = "DUO QUEST SYNC",
    },
}

local function ensureBanner()
    if alertFrame then return alertFrame end

    local f = CreateFrame("Frame", "DuoQuestGuardBanner", UIParent, "BackdropTemplate")
    f:SetSize(446, 78)
    f:SetClampedToScreen(true)
    applyBannerLayout(f)
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(false)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnShow", function(self)
        self:EnableMouse(true)
    end)
    f:SetScript("OnHide", function(self)
        self:EnableMouse(false)
        if self._dragging then
            self._dragging = false
            self:StopMovingOrSizing()
        end
        if GameTooltip and GameTooltip:IsOwned(self) then
            GameTooltip:Hide()
        end
    end)

    f:SetScript("OnDragStart", function(self)
        local db = ensureDB()
        if self.onDialog then return end -- placed next to the quest dialog, keep the saved position
        if not db.locked or (IsShiftKeyDown and IsShiftKeyDown()) then
            self:StartMoving()
            self._dragging = true
        end
    end)
    f:SetScript("OnDragStop", function(self)
        if not self._dragging then return end
        self._dragging = false
        self:StopMovingOrSizing()
        local p, _, rp, x, y = self:GetPoint()
        local db = ensureDB()
        db.anchorMode = "free"
        db.pos = { point = p, relPoint = rp, x = math.floor(x + 0.5), y = math.floor(y + 0.5) }
        if configFrame and configFrame.dockBtn then
            configFrame.dockBtn:SetText("Position: " .. getAnchorLabel("free"))
        end
    end)
    f:SetScript("OnMouseUp", function(_, button)
        if button == "RightButton" and showConfigWindow then
            showConfigWindow()
        end
    end)
    f:SetScript("OnEnter", function(self)
        if GameTooltip then
            local db = ensureDB()
            GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
            GameTooltip:AddLine("DuoQuestGuard", 1, 0.82, 0)
            if db.locked then
                GameTooltip:AddLine("Locked — Shift+Left-drag to move", 0.8, 0.8, 0.8)
            else
                GameTooltip:AddLine("Left-drag to reposition", 0.8, 0.8, 0.8)
            end
            GameTooltip:AddLine("Right-click or click the gear icon for Settings", 0.65, 0.85, 1.0)
            GameTooltip:Show()
        end
    end)
    f:SetScript("OnLeave", function()
        if GameTooltip then GameTooltip:Hide() end
    end)
    f:Hide()

    if f.SetBackdrop then
        f:SetBackdrop({
            bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
            tile = true, tileSize = 16, edgeSize = 14,
            insets = { left = 3, right = 3, top = 3, bottom = 3 },
        })
        f:SetBackdropColor(0.08, 0.08, 0.10, 0.94)
        f:SetBackdropBorderColor(0.76, 0.62, 0.30, 0.95)
    end

    local innerBg = f:CreateTexture(nil, "BACKGROUND", nil, 1)
    innerBg:SetTexture("Interface\\FrameGeneral\\UI-Background-Rock")
    innerBg:SetPoint("TOPLEFT", 4, -4)
    innerBg:SetPoint("BOTTOMRIGHT", -4, 4)
    innerBg:SetVertexColor(0.32, 0.28, 0.24, 0.45)

    local topGlow = f:CreateTexture(nil, "ARTWORK")
    topGlow:SetColorTexture(1, 0.88, 0.55, 0.14)
    topGlow:SetPoint("TOPLEFT", 5, -4)
    topGlow:SetPoint("TOPRIGHT", -5, -4)
    topGlow:SetHeight(1)

    local accent = f:CreateTexture(nil, "ARTWORK")
    accent:SetColorTexture(0.26, 0.72, 0.96, 0.95)
    accent:SetPoint("TOPLEFT", 4, -4)
    accent:SetPoint("BOTTOMLEFT", 4, 4)
    accent:SetWidth(4)
    f.accent = accent

    local iconHolder = CreateFrame("Frame", nil, f)
    iconHolder:SetSize(52, 52)
    iconHolder:SetPoint("TOPLEFT", 14, -12)

    local iconTex = iconHolder:CreateTexture(nil, "ARTWORK")
    iconTex:SetAllPoints()
    f.icon = iconTex

    local tag = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    tag:SetPoint("TOPLEFT", iconHolder, "TOPRIGHT", 10, 1)
    tag:SetJustifyH("LEFT")
    f.tag = tag

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", tag, "BOTTOMLEFT", 0, -2)
    title:SetJustifyH("LEFT")
    title:SetWordWrap(false)
    f.title = title

    local body = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    body:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -4)
    body:SetJustifyH("LEFT")
    body:SetSpacing(2)
    f.body = body

    local closeBtn = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    closeBtn:SetSize(22, 22)
    closeBtn:SetPoint("TOPRIGHT", -2, -2)
    closeBtn:SetScript("OnClick", function()
        f:Hide()
    end)

    local gearBtn = CreateFrame("Button", nil, f)
    gearBtn:SetSize(16, 16)
    gearBtn:SetPoint("RIGHT", closeBtn, "LEFT", -2, 0)
    local gearTex = gearBtn:CreateTexture(nil, "ARTWORK")
    gearTex:SetAllPoints()
    gearTex:SetTexture("Interface\\Buttons\\UI-OptionsButton")
    gearTex:SetAlpha(0.75)
    gearBtn:SetScript("OnEnter", function(self)
        gearTex:SetAlpha(1.0)
        if GameTooltip then
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("DuoQuestGuard Settings", 1, 0.82, 0)
            GameTooltip:Show()
        end
    end)
    gearBtn:SetScript("OnLeave", function()
        gearTex:SetAlpha(0.75)
        if GameTooltip then GameTooltip:Hide() end
    end)
    gearBtn:SetScript("OnClick", function()
        if showConfigWindow then showConfigWindow() end
    end)
    f.gearBtn = gearBtn

    local actionBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    actionBtn:SetSize(102, 22)
    actionBtn:SetPoint("BOTTOMRIGHT", -12, 10)
    actionBtn:Hide()
    f.actionBtn = actionBtn

    local fadeIn = f:CreateAnimationGroup()
    local aIn = fadeIn:CreateAnimation("Alpha")
    aIn:SetFromAlpha(0)
    aIn:SetToAlpha(1)
    aIn:SetDuration(0.18)
    aIn:SetSmoothing("OUT")
    fadeIn:SetScript("OnFinished", function()
        f:SetAlpha(1)
    end)
    f.fadeIn = fadeIn

    alertFrame = f
    return f
end

showBanner = function(level, heading, text, durationSec, btnLabel, btnOnClick, isEscortCheck)
    local f = ensureBanner()
    f.isEscortCheck = isEscortCheck
    local st = BANNER_STYLES[level] or BANNER_STYLES.info

    f.accent:SetColorTexture(st.accent[1], st.accent[2], st.accent[3], 0.95)
    f.tag:SetTextColor(st.accent[1], st.accent[2], st.accent[3])
    f.tag:SetText(st.tag)
    f.icon:SetTexture(st.icon)
    f.title:SetTextColor(st.title[1], st.title[2], st.title[3])
    f.title:SetText(heading)
    f.body:SetText(text)

    local hasBtn = btnLabel and btnOnClick
    if hasBtn then
        f.actionBtn:SetText(btnLabel)
        f.actionBtn:SetScript("OnClick", function()
            btnOnClick()
            f:Hide()
        end)
    end
    f.actionBtn:SetShown(hasBtn and true or false)

    -- Text widths follow the banner, which is narrower when docked. The button sits beside the text
    -- when there is room, otherwise on a row of its own.
    applyBannerLayout(f)
    local textW = (f:GetWidth() or 446) - 76
    local btnBeside = hasBtn and textW >= 320
    f.title:SetWidth(textW - 50)
    f.body:SetWidth(textW - (btnBeside and 126 or 24))
    local height = 54 + (f.body:GetStringHeight() or 14)
    if hasBtn and not btnBeside then height = height + 28 end
    f:SetHeight(math.max(76, math.floor(height)))

    local wasShown = f:IsShown()
    f:SetAlpha(1)
    f:Show()
    if not wasShown and f.fadeIn then
        f.fadeIn:Stop()
        f.fadeIn:Play()
    end

    if hideTimer and hideTimer.Cancel then
        hideTimer:Cancel()
        hideTimer = nil
    end
    if durationSec and durationSec > 0 and C_Timer and C_Timer.NewTimer then
        hideTimer = C_Timer.NewTimer(durationSec, function()
            f:Hide()
        end)
    end
end

-- The escort dialog closed or the quest was accepted: its banner has nothing more to say
local function hideEscortCheckBanner()
    if alertFrame and alertFrame.isEscortCheck then alertFrame:Hide() end
end

local WAIT_REASONS = {
    FAR = "too far away",
    DEAD = "dead",
    COMBAT = "in combat",
    OFFLINE = "offline",
}

-- In the quest window when there is a place for it there, otherwise as a banner
local function showEscortState(...)
    if renderQuestView() then return hideEscortCheckBanner() end
    showBanner(...)
end

local function showEscortWaitBanner(title, blockers, rxpPaused, durationSec, isEscortCheck)
    local show = isEscortCheck and showEscortState or showBanner
    show(
        "warn",
        "Waiting for " .. table.concat(blockers, ", "),
        string.format("[%s] is an escort quest, so it is not accepted yet%s. %s", title,
            rxpPaused and " (RestedXP paused)" or "",
            ensureDB().autoStartEscort and "It starts by itself when everyone is close and ready."
                or "Accept when everyone is close and ready."),
        durationSec, nil, nil, isEscortCheck
    )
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
        local kind = standing(name, qid)
        if resp == "DONE" and not NO_WAIT[kind] then kind = "done" elseif resp == "HAVE" and not NO_WAIT[kind] then kind = "have" end
        if NO_WAIT[kind] then
            skippedDoneOrHave[#skippedDoneOrHave + 1] = name .. " (" .. NO_WAIT[kind] .. ")"
        else
            if ustate == "READY" then
                readyNeed[#readyNeed + 1] = name
            else
                blockers[#blockers + 1] = name .. " (" .. (WAIT_REASONS[ustate] or ustate) .. ")"
            end
        end
    end

    local db = ensureDB()
    if #blockers > 0 then
        cancelEscortAutoStart()
        activeEscortCheck.wasBlocked = true
        if playAudio then playAlertSound(true) end
        -- stays visible until partner arrives or dialog closes
        showEscortWaitBanner(title, blockers, activeEscortCheck.rxpPaused, 0, true)
    elseif #readyNeed > 0 then
        local justUnblocked = activeEscortCheck.wasBlocked
        activeEscortCheck.wasBlocked = false
        if playAudio or justUnblocked then playAlertSound(false) end

        -- Strict pre-check for Auto-Start Escort: require ALL readyNeed members to have confirmed NEED
        -- (or been seen as peer) + currently within 28 yd, alive, out of combat, and dialog still open!
        local allConfirmed = true
        for _, nm in ipairs(readyNeed) do
            if responses[nm] ~= "NEED" then
                allConfirmed = false
                break
            end
        end

        if db.autoStartEscort and allConfirmed and not activeEscortCheck.autoStartCancelled and not inCombat() then
            if not escortAutoStartTimer and C_Timer and C_Timer.NewTimer then
                local targetQid = qid
                escortAutoStartTimer = C_Timer.NewTimer(1.2, function()
                    escortAutoStartTimer = nil
                    if not activeEscortCheck or activeEscortCheck.qid ~= targetQid or activeEscortCheck.autoStartCancelled then return end
                    local curQid = (GetQuestID and safe(GetQuestID)) or 0
                    if curQid ~= targetQid or inCombat() then return end
                    -- Final live range/combat re-check right before AcceptQuest()
                    local live = getPartyUnitsStatus()
                    for _, nm in ipairs(readyNeed) do
                        if live[nm] ~= "READY" then return end
                    end
                    if AcceptQuest then safe(AcceptQuest) end
                end)
            end
            showEscortState(
                "ok",
                "Everyone is ready",
                string.format("[%s] starts in a second. Close and ready: %s.", title, table.concat(readyNeed, ", ")),
                6,
                "Cancel",
                function()
                    cancelEscortAutoStart()
                    if activeEscortCheck then activeEscortCheck.autoStartCancelled = true end
                end,
                true
            )
        else
            showEscortState(
                "ok",
                "Ready - you can accept now",
                string.format("[%s] Close and ready: %s.", title, table.concat(readyNeed, ", ")),
                12,
                "Accept Quest",
                function()
                    cancelEscortAutoStart()
                    if AcceptQuest then safe(AcceptQuest) end
                end,
                true
            )
        end
    elseif #skippedDoneOrHave > 0 then
        activeEscortCheck.wasBlocked = false
        if playAudio then playAlertSound(false) end
        showEscortState(
            "ok",
            "No need to wait",
            string.format("[%s] %s.", title, table.concat(skippedDoneOrHave, ", ")),
            8,
            "Accept Quest",
            function()
                cancelEscortAutoStart()
                if AcceptQuest then safe(AcceptQuest) end
            end,
            true
        )
    end
end

local function startEscortRangeTicker()
    stopEscortTicker()
    if C_Timer and C_Timer.After then
        -- DialogueUI may open its window after we handled QUEST_DETAIL: move next to it right away
        C_Timer.After(0.15, function() renderEscortCheckBanner(false) end)
    end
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
-- In the quest window of DialogueUI: a small scroll under the large one says how the quest stands for the others. Drawn with
-- DialogueUI's own parchment and fonts, in its theme. DialogueUI itself is not changed.
---------------------------------------------------------------------------

local view = nil                        -- { qid, giving = true when the quest is offered, false when it is handed in }
local viewFrame, viewTicker = nil, nil
local SHEET_LEFT, SHEET_RIGHT = 100 / 1024, 940 / 1024          -- of DialogueUI's parchment, 1024 x 2048
local SHEET_ABOVE, SHEET_TOP, SHEET_BOTTOM, SHEET_BELOW = 100, 123, 1024, 1130
local FAR_WORDS = { FAR = "too far away", DEAD = "dead", COMBAT = "in combat", OFFLINE = "offline" }
local VIEW_COLORS = {                   -- on the brown parchment, and on the dark one
    wait = { { 0.55, 0.11, 0.06 }, { 1.00, 0.42, 0.34 } },
    good = { { 0.11, 0.36, 0.11 }, { 0.45, 0.86, 0.45 } },
    info = { { 0.19, 0.17, 0.13 }, { 0.87, 0.86, 0.75 } },
}

-- "You need level 12" was said by them about themselves
local function aboutThem(reason)
    return (tostring(reason or ""):gsub("^You are ", "They are "):gsub("^You ", "They "):gsub("^Your ", "Their "))
end

-- icon, color, text, smaller text below it
local function viewRow(who, range)
    local kind, finished, more = standing(who, view.qid)
    local chk = activeEscortCheck
    local escort = view.giving and chk and chk.qid == view.qid and ensureDB().escortGuard
    if kind ~= "have" and not NO_WAIT[kind] and escort and chk.responses[who] == "DONE" then kind = "done" end
    more = more or ""
    if not view.giving then
        if kind == "done" then return "Ready", "good", who .. " has already handed it in" end
        if kind == "have" and finished then return "Ready", "good", who .. " is finished too" end
        if kind == "have" then return "Waiting", "wait", who .. " is not finished yet", more ~= "" and "Left: " .. more or nil end
        if kind == "need" or kind == "missing" then return "Quest", "info", who .. " does not have this quest" end
        return
    end
    local calm = escort and "No need to wait." or nil
    if kind == "done" then return "Ready", "good", who .. " has already done this quest", calm end
    if kind == "have" then
        return "Ready", "good", finished and who .. " has finished this quest and only has to hand it in" or who .. " already has this quest", calm
    end
    if kind == "never" then return "Quest", "info", "This quest is not for " .. who, more ~= "" and aboutThem(more) .. "." or calm end
    if kind == "later" then return "Quest", "info", who .. " cannot take this quest yet", more ~= "" and aboutThem(more) .. "." or calm end
    if kind == "unknown" then
        return escort and "Quest" or nil, "info", "Not known whether " .. who .. " has this quest", "They do not use DuoQuestGuard."
    end
    if not escort then return "Quest", "info", who .. " does not have this quest yet" end
    local auto = ensureDB().autoStartEscort and not chk.autoStartCancelled
    if range == "READY" then
        return "Ready", "good", who .. " is here and ready",
            escortAutoStartTimer and "The escort starts in a second. Click here to wait instead." or "You can accept now."
    end
    return "Waiting", "wait", "Waiting for " .. who .. ", who is " .. (FAR_WORDS[range] or "not here"),
        range == "OFFLINE" and "Does not have this quest and would miss the escort."
            or "Does not have this quest yet. " .. (auto and "Starts when you are together." or "Accept when you are together.")
end

local function buildViewFrame(dialog)
    local f = CreateFrame("Button", "DuoQuestGuardQuestView", dialog)
    f:SetFrameLevel((dialog:GetFrameLevel() or 1) + 5)
    f.upper, f.lower = f:CreateTexture(nil, "BACKGROUND"), f:CreateTexture(nil, "BACKGROUND")
    f.rows = {}
    for i = 1, 4 do
        local r = { icon = f:CreateTexture(nil, "ARTWORK"), text = f:CreateFontString(nil, "OVERLAY", "GameFontNormal"),
            sub = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall") }
        if DUIFont_Quest_Paragraph then r.text:SetFontObject(DUIFont_Quest_Paragraph) end
        if DUIFont_Item then r.sub:SetFontObject(DUIFont_Item) end
        r.text:SetPoint("TOPLEFT", r.icon, "TOPRIGHT", 7, 0)
        r.sub:SetPoint("TOPLEFT", r.text, "BOTTOMLEFT", 0, -3)
        for _, s in ipairs({ r.text, r.sub }) do s:SetJustifyH("LEFT") s:SetWordWrap(false) end
        f.rows[i] = r
    end
    -- Stop the escort that is about to start by itself
    f:SetScript("OnClick", function()
        if not escortAutoStartTimer then return end
        cancelEscortAutoStart()
        if activeEscortCheck then activeEscortCheck.autoStartCancelled = true end
        renderQuestView()
    end)
    f:Hide()
    return f
end

renderQuestView = function()
    local dialog = _G.DUIQuestFrame
    if viewFrame then viewFrame:Hide() end
    if not view or not ensureDB().questView or not inParty() or not dialog or not dialog:IsShown() then return false end
    local units, lines = getPartyUnitsStatus(), {}
    for i = 1, 4 do
        local unit = "party" .. i
        local who = check(UnitExists, unit) and shortName((safe(UnitName, unit))) or ""
        if who ~= "" then
            local icon, color, text, sub = viewRow(who, units[who])
            if icon then lines[#lines + 1] = { icon = icon, color = color, text = text, sub = sub } end
        end
    end
    if not lines[1] then return false end
    viewFrame = viewFrame or buildViewFrame(dialog)

    local f, dark = viewFrame, DialogueUI_DB and DialogueUI_DB.Theme == 2
    local width = (dialog:GetWidth() or 444) * 0.9
    local u = width / 757                                   -- one pixel of the parchment
    local small = #lines > 2                                -- many of us: only the first line of each
    local y, inner = 9, width - 44
    for i, r in ipairs(f.rows) do
        local l = lines[i]
        local sub = l and not small and l.sub or nil
        r.icon:SetShown(l ~= nil)
        r.text:SetShown(l ~= nil)
        r.sub:SetShown(sub ~= nil)
        if l then
            local size = sub and 30 or 17
            local c = VIEW_COLORS[l.color][dark and 2 or 1]
            local plain = VIEW_COLORS.info[dark and 2 or 1]
            r.icon:SetTexture(ICONS .. l.icon)
            r.icon:SetSize(size, size)
            r.icon:ClearAllPoints()
            r.icon:SetPoint("TOPLEFT", f, "TOPLEFT", 20, -y)
            r.text:SetWidth(inner - size)
            r.text:SetText(l.text)
            r.text:SetTextColor(c[1], c[2], c[3])
            r.sub:SetWidth(inner - size)
            r.sub:SetText(sub or "")
            r.sub:SetTextColor(plain[1], plain[2], plain[3])
            y = y + (sub and 35 or 20)
        end
    end
    local height = y + 10
    f:SetSize(width, height)
    f:ClearAllPoints()
    local room = dialog:GetBottom()
    if room and room < height + 16 then                     -- a very large quest window: beside it instead
        local cx = dialog:GetCenter()
        local onRight = cx and cx * dialog:GetEffectiveScale() > UIParent:GetWidth() * UIParent:GetEffectiveScale() / 2
        f:SetPoint(onRight and "BOTTOMRIGHT" or "BOTTOMLEFT", dialog, onRight and "BOTTOMLEFT" or "BOTTOMRIGHT", onRight and -16 or 16, 24)
    else
        f:SetPoint("TOP", dialog, "BOTTOM", 0, -4)
    end

    -- The upper half has the top of the parchment and the lower half its bottom, so it fits any height
    local art = "Interface\\AddOns\\DialogueUI\\Art\\" .. (dark and "Theme_Dark" or "Theme_Brown") .. "\\Parchment.png"
    local half = height / 2 / u
    local left, sheet = (SHEET_LEFT - 0.5) * 1024 * u, (SHEET_RIGHT - SHEET_LEFT) * 1024 * u
    f.upper:SetTexture(art)
    f.upper:SetTexCoord(SHEET_LEFT, SHEET_RIGHT, SHEET_ABOVE / 2048, (SHEET_TOP + half) / 2048)
    f.upper:SetSize(sheet, (SHEET_TOP - SHEET_ABOVE + half) * u)
    f.upper:ClearAllPoints()
    f.upper:SetPoint("BOTTOMLEFT", f, "CENTER", left, 0)
    f.lower:SetTexture(art)
    f.lower:SetTexCoord(SHEET_LEFT, SHEET_RIGHT, (SHEET_BOTTOM - half) / 2048, SHEET_BELOW / 2048)
    f.lower:SetSize(sheet, (SHEET_BELOW - SHEET_BOTTOM + half) * u)
    f.lower:ClearAllPoints()
    f.lower:SetPoint("TOPLEFT", f, "CENTER", left, 0)
    f:EnableMouse(escortAutoStartTimer ~= nil)
    f:Show()
    return true
end

local function closeQuestView()
    view = nil
    if viewTicker and viewTicker.Cancel then viewTicker:Cancel() end
    viewTicker = nil
    if viewFrame then viewFrame:Hide() end
end

local askedAt = {}

local function openQuestView(qid, giving)
    closeQuestView()
    if not qid or qid <= 0 or not inParty() then return end
    view = { qid = qid, giving = giving }
    if hasAnyPeer() and GetTime() - (askedAt[qid] or -99) > 3 then
        askedAt[qid], answers[qid] = GetTime(), nil
        sendParty("QST_CHK|" .. qid)
    end
    renderQuestView()
    if not C_Timer then return end
    -- DialogueUI may open its window after this, and the answers take a moment
    if C_Timer.After then C_Timer.After(0.1, function() if view then renderQuestView() end end) end
    if C_Timer.NewTicker then
        viewTicker = C_Timer.NewTicker(1, function()
            if view and inParty() then renderQuestView() else closeQuestView() end
        end)
    end
end

---------------------------------------------------------------------------
-- Silent Chunked Party Sync Protocol (PREFIX = "DQG1")
---------------------------------------------------------------------------

local listTold, listToldAt = nil, 0

-- force: somebody asked, or has just come. Otherwise the same list again only once a minute.
local function broadcastQuestList(force)
    if not inParty() then return end
    local ids = {}
    for qid in pairs(myQuests) do
        ids[#ids + 1] = tostring(qid)
    end
    table.sort(ids)
    local all = table.concat(ids, ",")
    if not force and all == listTold and GetTime() - listToldAt < 60 then return end
    listTold, listToldAt = all, GetTime()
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
    for i = #box, 1, -1 do
        if box[i].list then table.remove(box, i) end
    end
    for i = 1, total do
        sendParty(string.format("SY|%d|%d|%s", i, total, chunks[i]), nil, true)
    end
end

local syncForced = false

local function scheduleQuestSync(force)
    syncForced = syncForced or force or false
    if syncTimer then return end
    if C_Timer and C_Timer.After then
        syncTimer = true
        C_Timer.After(1.5, function()
            syncTimer = nil
            scanMyQuests()
            broadcastQuestList(syncForced)
            syncForced = false
        end)
    else
        scanMyQuests()
        broadcastQuestList()
    end
end

---------------------------------------------------------------------------
-- Craftsman's Writs start a quest too, but nobody else gets one by looting along: each of us has our own, with a customer
-- somewhere. So the banner says what it asks for, who takes it and whether I can help. Customers and recipes come from
-- WritMaster when it is here.
---------------------------------------------------------------------------
local writs = { new = {} }

function writs.known(itemID, qid)
    local wm = _G.InriWritMaster
    local w = type(wm) == "table" and type(wm.byQuest) == "table" and wm.byQuest[qid] or nil
    if w and w.w == itemID then return w, wm end
end

function writs.is(itemID, qid, name)
    return itemID > 0 and qid > 0 and (writs.known(itemID, qid) ~= nil or type(name) == "string" and name:find("^Craftsman's Writ") ~= nil)
end

-- What I can do: "have", "make" or nil. Not what my own open writ needs.
function writs.mine(w, wm)
    local need = w.n or 1
    local have = safe(GetItemCount or C_Item and C_Item.GetItemCount, w.i) or 0
    local own = safe(GetItemCount or C_Item and C_Item.GetItemCount, w.w) or 0
    if own > 0 and not isQuestCompleted(w.q) then have = have - need end
    if have >= need then return "have" end
    if wm.cdb and wm.cdb.known and wm.cdb.known[w.i] then return "make" end
end

function writs.show(who, list)
    local function itemOf(e)
        return e.w and (C_Item and C_Item.GetItemNameByID and safe(C_Item.GetItemNameByID, e.w.i)) or e.name:match("^[^:]+:%s*(.+)$") or e.name
    end
    if #list == 1 then
        local e = list[1]
        local text = {}
        if e.w then
            local npc, map
            if e.wm.H and e.wm.H.Customer then npc, map = safe(e.wm.H.Customer, e.w) end
            local zone = map and e.wm.H.ZoneName and safe(e.wm.H.ZoneName, map)
            if npc and zone then text[1] = npc .. " in " .. zone .. " takes it." end
            local can = writs.mine(e.w, e.wm)
            if can == "have" then text[#text + 1] = "You have one in your bags to give."
            elseif can == "make" then text[#text + 1] = "You can make it." end
            if (safe(GetItemCount or C_Item and C_Item.GetItemCount, e.w.w) or 0) > 0 and not isQuestCompleted(e.w.q) then
                text[#text + 1] = "You have the same writ: deliver together."
            end
        end
        if not text[1] then text[1] = "Each writ is an order of its own, so there is nothing for you to loot here." end
        showBanner("writ", who .. " got a writ for " .. itemOf(e), table.concat(text, " "), 10)
        return
    end
    local can = {}
    for _, e in ipairs(list) do if e.w and writs.mine(e.w, e.wm) then can[#can + 1] = itemOf(e) end end
    local more = #can > 3 and " and " .. (#can - 3) .. " more" or ""
    showBanner("writ", who .. " got " .. #list .. " writs",
        can[1] and "You have or can make: " .. table.concat(can, ", ", 1, math.min(3, #can)) .. more .. "." or "Each one is an order of its own. " .. (list[1].wm and "WritMaster (/writ) shows where they go." or ""), 10)
end

-- Several often come at once, out of the mail. They get one banner together, and never on top of an escort that waits.
function writs.heard(who, itemID, qid, name)
    local list = writs.new[who]
    if not list then
        list = {}
        writs.new[who] = list
        local function show()
            if alertFrame and alertFrame:IsShown() and alertFrame.isEscortCheck then
                C_Timer.After(5, show)
                return
            end
            writs.new[who] = nil
            writs.show(who, list)
        end
        C_Timer.After(2, show)
    end
    for _, e in ipairs(list) do if e.id == itemID then return end end
    local w, wm = writs.known(itemID, qid)
    list[#list + 1] = { id = itemID, w = w, wm = wm, name = name ~= "" and name or "Item #" .. itemID }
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
        broadcastQuestList(true)
        resendReadyChecks(who)

    elseif cmd == "SY" then
        local idxStr, totStr, listStr = rest:match("^(%d+)|(%d+)|(.*)$")
        local idx, tot = tonumber(idxStr) or 1, tonumber(totStr) or 1
        if idx == 1 then partnerState[who].syncBuf = {} end
        partnerState[who].syncBuf[idx] = listStr or ""
        if idx >= tot then
            local buf, whole, q = partnerState[who].syncBuf, true, {}
            partnerState[who].syncBuf = {}
            for i = 1, tot do
                whole = whole and buf[i] ~= nil
                for idStr in (buf[i] or ""):gmatch("(%d+)") do
                    local id = tonumber(idStr)
                    if id then q[id] = true end
                end
            end
            if whole then
                partnerState[who].quests = q
            else -- a part was lost: keep what I knew and ask for the list again
                sendParty("PING", "ping")
            end
        end

    elseif cmd == "DONE" then
        local qid = tonumber(rest) or 0
        if qid > 0 then
            partnerState[who].quests[qid] = nil
            partnerState[who].completed[qid] = true
            answerFrom(who, qid, "DONE")
            if view and view.qid == qid then renderQuestView() end
            local w = waitingOnPartner[qid]
            if w and w.peers[who] then
                w.peers[who] = { replied = true, done = true, text = "" }
                renderReadyCheckBanner(qid)
            end
        end

    elseif cmd == "LEARN_ESC" then
        if rest and rest ~= "" then
            ns.LearnEscortTitle(rest)
        end

    elseif cmd == "QST_CHK" then
        local qid = tonumber(rest) or 0
        if qid <= 0 then return end
        scanMyQuests()
        if myQuests[qid] then
            local done, left = getQuestProgressInfo(qid)
            sendParty(string.format("QST_RES|%d|HAVE|%d|%s", qid, done and 1 or 0, (left or ""):gsub("|", ""):sub(1, 100)))
        elseif isQuestCompleted(qid) then
            sendParty(string.format("QST_RES|%d|DONE|0|", qid))
        else
            local kind, reason = whyNotForMe(qid)
            local state = kind == "never" and "NEVER" or kind == "later" and "LATER" or "NEED"
            sendParty(string.format("QST_RES|%d|%s|0|%s", qid, state, state ~= "NEED" and (reason or ""):gsub("|", ""):sub(1, 100) or ""))
        end

    elseif cmd == "QST_RES" then
        local qidStr, state, done, text = rest:match("^(%d+)|(%u+)|([01])|(.*)$")
        local qid = tonumber(qidStr) or 0
        if qid <= 0 then return end
        answerFrom(who, qid, state, done == "1", text)
        if activeEscortCheck and activeEscortCheck.qid == qid then
            renderEscortCheckBanner(false)
            if ns.ResumeRXPAutoAccept then ns.ResumeRXPAutoAccept(qid) end
        end
        if view and view.qid == qid then renderQuestView() end

    elseif cmd == "ESC_CHK" then
        local qidStr, title = rest:match("^(%d+)|(.*)$")
        local qid = tonumber(qidStr) or 0
        title = (title and title ~= "" and title) or getQuestTitleByID(qid)
        scanMyQuests()
        local status = "NEED"
        if myQuests[qid] then
            status = "HAVE"
        elseif isQuestCompleted(qid) or whyNotForMe(qid) == "never" then
            status = "DONE" -- nothing to wait for; older versions understand it too
        end
        sendParty(string.format("ESC_RES|%d|%s", qid, status))
        if db.escortGuard and status == "NEED" then
            playAlertSound(true)
            showBanner(
                "alert",
                who .. " is waiting for you",
                string.format("[%s] is an escort quest that you need. Get close to %s so it can start.", title, who),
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
            if ns.ResumeRXPAutoAccept then ns.ResumeRXPAutoAccept(qid) end
        end

    elseif cmd == "ESC_GO" then
        local qidStr, title = rest:match("^(%d+)|(.*)$")
        local qid = tonumber(qidStr) or 0
        title = (title and title ~= "" and title) or getQuestTitleByID(qid)
        scanMyQuests()
        if db.popupAlarm and not myQuests[qid] and not isQuestCompleted(qid) and whyNotForMe(qid) ~= "never" then
            playAlertSound(true)
            showBanner(
                "alert",
                who .. " started an escort",
                string.format("[%s] Accept now to join.", title),
                16,
                "Join escort",
                function()
                    if ConfirmAcceptQuest then safe(ConfirmAcceptQuest) end
                end
            )
        end

    elseif cmd == "CLS" then
        local qidStr, token = rest:match("^(%d+)|(%u+)$")
        if qidStr then partnerClassQuests[tonumber(qidStr)] = token end

    elseif cmd == "ACC" then
        local qidStr, pushStr, title = rest:match("^(%d+)|([01])|(.*)$")
        local qid = tonumber(qidStr) or 0
        if qid > 0 then
            partnerState[who].quests[qid] = true
            answers[qid] = nil
            if view and view.qid == qid then renderQuestView() end
            scanMyQuests()
            if db.syncEnabled and not myQuests[qid] and not isQuestCompleted(qid) then
                title = (title and title ~= "" and title) or getQuestTitleByID(qid)
                local kind, reason, className = whyNotForMe(qid)
                if kind == "never" then
                    -- Good to know, nothing to do: no sound and no share request
                    showBanner(
                        "info",
                        string.format("%s picked up a %squest", who, className and (className .. " ") or ""),
                        string.format("[%s] — %s, so not for you.", title, reason),
                        5
                    )
                elseif kind == "later" then
                    playAlertSound(false)
                    showBanner(
                        "info",
                        who .. " picked up a quest",
                        string.format("[%s] — %s for this one.", title, reason),
                        8
                    )
                elseif pushStr == "1" then
                    expectedSharedQuests[qid] = { who = who, title = title, expiresAt = GetTime() + 30 }
                    sendParty(string.format("NEED_SHARE|%d|%s", qid, title:sub(1, 80)))
                    playAlertSound(false)
                    showBanner(
                        "info",
                        who .. " picked up a quest",
                        string.format("[%s] — Requesting share from %s...%s", title, who,
                            reason and (" " .. reason .. ", so it may not work.") or ""),
                        reason and 9 or 6
                    )
                else
                    playAlertSound(false)
                    showBanner(
                        "info",
                        who .. " picked up a quest",
                        string.format(reason and "[%s] — %s. Not shareable, so it comes from the NPC."
                            or "[%s] — Not shareable; grab it from the NPC!", title, reason),
                        9
                    )
                end
            end
        end

    elseif cmd == "QDONE_CHK" then
        local qidStr = rest:match("^(%d+)")
        local qid = tonumber(qidStr) or 0
        if qid > 0 then
            scanMyQuests()
            local done, progText = getQuestProgressInfo(qid)
            if done then
                partnerWaitingOnMe[qid] = nil
                sendParty(string.format("QDONE_RES|%d|1|", qid))
            else
                partnerWaitingOnMe[qid] = true
                sendParty(string.format("QDONE_RES|%d|0|%s", qid, (progText or ""):sub(1, 100)))
            end
        end

    elseif cmd == "QDONE_RES" then
        local qidStr, doneStr, progText = rest:match("^(%d+)|([01])|(.*)$")
        local qid = tonumber(qidStr) or 0
        local w = qid > 0 and waitingOnPartner[qid] or nil
        if w then
            w.peers[who] = { replied = true, done = (doneStr == "1"), text = progText or "" }
            renderReadyCheckBanner(qid)
        end

    elseif cmd == "QITEM" then
        local itemStr, qidStr, itemName = rest:match("^(%d+)|(%d+)|(.*)$")
        local itemID = tonumber(itemStr) or 0
        local qid = tonumber(qidStr) or 0
        if db.questItemAlert and writs.is(itemID, qid, itemName) then
            writs.heard(who, itemID, qid, itemName)
        elseif db.questItemAlert and itemID > 0 and qid > 0 then
            scanMyQuests()
            if not myQuests[qid] and not isQuestCompleted(qid) and not hasItemInBags(itemID)
                and whyNotForMe(qid) ~= "never" then
                itemName = (itemName and itemName ~= "" and itemName) or ("Item #" .. tostring(itemID))
                playAlertSound(false)
                showBanner(
                    "loot",
                    who .. " looted a Quest-Starting Item!",
                    string.format("[%s] — Stay & keep looting until you get yours too!", itemName),
                    12
                )
            end
        end

    elseif cmd == "NEED_SHARE" then
        local qidStr, title = rest:match("^(%d+)|(.*)$")
        local qid = tonumber(qidStr) or 0
        if qid > 0 and myQuests[qid] and myQuests[qid].pushable then
            title = (title and title ~= "" and title) or getQuestTitleByID(qid)
            if db.autoShare then
                if C_Timer and C_Timer.After then
                    C_Timer.After(0.4, function()
                        executeAutoShare(qid, who, title)
                    end)
                else
                    executeAutoShare(qid, who, title)
                end
            elseif db.sharePrompt then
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
    if myQuests[qid] or not ns.IsEscortQuest(qid, title, qtext, GetObjectiveText and safe(GetObjectiveText)) then
        return false
    end

    local unitStates = getPartyUnitsStatus()
    for name, ustate in pairs(unitStates) do
        -- Always pause RXP auto-accept on an escort quest if any party member still needs it,
        -- so RXP never ninja-starts the escort before DuoQuestGuard's pre-check completes!
        if not NO_WAIT[(standing(name, qid))] then
            return true, name, ustate
        end
    end
    return false
end

-- Partner turned out to have/have done the escort: let RXP retry the accept it was denied.
-- Name the event: without it RXP looks for Blizzard's QuestFrame, which DialogueUI keeps hidden.
function ns.ResumeRXPAutoAccept(qid)
    local chk = activeEscortCheck
    if rxpAddonRef and chk and chk.qid == qid and chk.rxpPaused and not shouldPauseRXPForEscort(qid) then
        chk.rxpPaused = false
        safe(rxpAddonRef.QuestAutomation, rxpAddonRef, "QUEST_DETAIL")
    end
end

-- Returns true if RXP must stay on its current step because a quest that WE have finished there
-- is still unfinished for a partner.
local function shouldHoldRXPStep(rxp, n)
    local db = ensureDB()
    if not db.rxpBridge or not db.duoReadyCheck or not inParty() or not hasAnyPeer() then return false end
    local cur = RXPCData and tonumber(RXPCData.currentStep)
    if type(n) ~= "number" or not cur or n <= cur then return false end
    -- SetStep calls itself to pass sticky/completed steps, after it has already saved the new progress.
    -- Blocking such an inner call leaves RXP half-updated. It stamps lastStepUpdate first, and GetTime()
    -- is constant within a frame, so this also catches jumps that entered through an unwrapped reference.
    if rxp.lastStepUpdate == GetTime() then return false end
    local guide = rxp.currentGuide
    local steps = guide and guide.steps
    if type(steps) ~= "table" then return false end

    local checkSteps = {}
    for idx = cur, math.min(n - 1, #steps) do
        checkSteps[#checkSteps + 1] = steps[idx]
    end
    -- Also inspect active sticky/#completewith steps currently on screen
    for idx = 1, math.min(cur - 1, #steps) do
        local st = steps[idx]
        if type(st) == "table" and st.active then
            checkSteps[#checkSteps + 1] = st
        end
    end
    for _, st in ipairs(checkSteps) do
        for _, el in ipairs(type(st) == "table" and type(st.elements) == "table" and st.elements or {}) do
            if type(el) == "table" and (el.tag == "complete" or el.tag == "collect") then
                local qid = tonumber(el.questId or el.questID)
                -- Only when the WHOLE quest is done for us. Otherwise a step covering one objective of
                -- several would hold both players, and neither would be shown the next objective.
                if qid and qid > 0 and myQuests[qid] and not dismissedReadyCheck[qid]
                    and getQuestProgressInfo(qid) and startDuoReadyCheck(qid, getQuestTitleByID(qid), cur) then
                    local w = waitingOnPartner[qid]
                    local newlyHeld = w.heldTarget == nil
                    w.heldStep, w.heldTarget, w.heldGuide = cur, n, guide
                    if type(steps[cur]) == "table" then steps[cur].completed = false end
                    if newlyHeld and w.hadIncomplete then renderReadyCheckBanner(qid) end
                    return true
                end
            end
        end
    end
    return false
end

local function installRXPBridge()
    if rxpBridgeActive then return end
    local rxp = nil
    -- LibStub is a callable table, not a function, so safe(LibStub, ...) would always return nil
    if type(LibStub) == "table" and LibStub.GetLibrary then
        local ace = safe(LibStub.GetLibrary, LibStub, "AceAddon-3.0", true)
        if ace and ace.GetAddon then
            rxp = safe(ace.GetAddon, ace, "RXPGuides", true)
        end
    end
    if type(rxp) ~= "table" or type(rxp.QuestAutoAccept) ~= "function" then
        return
    end
    rxpAddonRef = rxp
    -- Our checks run through safe(): an error in them must never break RXP itself
    local origAutoAccept = rxp.QuestAutoAccept
    rxp.QuestAutoAccept = function(titleOrId, ...)
        if safe(shouldPauseRXPForEscort, titleOrId) then
            if activeEscortCheck and activeEscortCheck.qid == titleOrId then
                activeEscortCheck.rxpPaused = true
            else
                local title = (GetTitleText and safe(GetTitleText)) or getQuestTitleByID(titleOrId)
                activeEscortCheck = { qid = titleOrId, title = title, responses = {}, rxpPaused = true, wasBlocked = true }
            end
            return false
        end
        return origAutoAccept(titleOrId, ...)
    end
    if type(rxp.SetStep) == "function" then
        local origSetStep = rxp.SetStep
        rxp.SetStep = function(n, ...)
            if safe(shouldHoldRXPStep, rxp, n) then
                return -- Hold step, Active Targets & Active Items until partner finishes!
            end
            return origSetStep(n, ...)
        end
    end
    rxpBridgeActive = true
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local EVENTS = {
    "PLAYER_ENTERING_WORLD",
    "PLAYER_REGEN_ENABLED",
    "GROUP_ROSTER_UPDATE",
    "BAG_UPDATE_DELAYED",
    "QUEST_LOG_UPDATE",
    "QUEST_DETAIL",
    "QUEST_PROGRESS",
    "QUEST_COMPLETE",
    "QUEST_GREETING",
    "GOSSIP_SHOW",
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
        scanBagsForQuestStartItems(false)
        installRXPBridge()
        if inParty() then
            sendParty("PING", "ping")
            scheduleQuestSync(true)
        end
    elseif event == "PLAYER_REGEN_ENABLED" then
        if next(pendingAutoShares) ~= nil and inParty() then
            local todo = {}
            for qid, info in pairs(pendingAutoShares) do
                todo[#todo + 1] = { qid = qid, who = info.who, title = info.title }
            end
            pendingAutoShares = {}
            for i, item in ipairs(todo) do
                if C_Timer and C_Timer.After then
                    C_Timer.After(0.4 * i, function()
                        executeAutoShare(item.qid, item.who, item.title)
                    end)
                else
                    executeAutoShare(item.qid, item.who, item.title)
                end
            end
        end
    elseif event == "GROUP_ROSTER_UPDATE" then
        if inParty() then
            sendParty("PING", "ping")
            scheduleQuestSync(true)
            dropOfflinePeers()
        else
            partnerState = {}
            answers = {}
            closeQuestView()
            activeEscortCheck = nil
            for qid in pairs(waitingOnPartner) do releaseRXPHold(qid, true) end
            dismissedReadyCheck = {}
            partnerWaitingOnMe = {}
            stopEscortTicker()
        end
    elseif event == "BAG_UPDATE_DELAYED" then
        scanBagsForQuestStartItems(true)
    elseif event == "QUEST_LOG_UPDATE" then
        scanMyQuests()
        checkMyQuestCompletionsAndProgress()
        scheduleQuestSync()
    elseif event == "CHAT_MSG_ADDON" then
        if isSecret(arg2) or isSecret(arg4) then return end
        if arg1 == PREFIX and (arg3 == "PARTY" or arg3 == "RAID") then
            handleAddonMessage(arg4, arg2 or "")
        end
    elseif event == "QUEST_DETAIL" then
        if not inParty() then return end
        local qid = (GetQuestID and safe(GetQuestID)) or 0
        local title = (GetTitleText and safe(GetTitleText)) or ""
        local qtext = (GetQuestText and safe(GetQuestText)) or ""
        local objective = GetObjectiveText and safe(GetObjectiveText)

        -- Auto-accept ONLY non-escort quests that WE explicitly requested via NEED_SHARE within 30s
        local exp = qid > 0 and expectedSharedQuests[qid] or nil
        if exp and GetTime() <= (exp.expiresAt or 0) then
            expectedSharedQuests[qid] = nil
            if db.autoAcceptShared and not inCombat() and not ns.IsEscortQuest(qid, title, qtext, objective) and AcceptQuest then
                safe(AcceptQuest)
                playAlertSound(false)
                showBanner(
                    "ok",
                    "Auto-accepted from " .. (exp.who or "Partner"),
                    string.format("[%s] — Shared & accepted automatically.", (title ~= "" and title) or exp.title or ("Quest #" .. qid)),
                    5
                )
                return
            end
        end

        openQuestView(qid, true)
        if not db.escortGuard or not hasAnyPeer() then return end
        if ns.IsEscortQuest(qid, title, qtext, objective) then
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
    elseif event == "QUEST_PROGRESS" or event == "QUEST_COMPLETE" then
        openQuestView((GetQuestID and safe(GetQuestID)) or 0, false)
    elseif event == "QUEST_GREETING" or event == "GOSSIP_SHOW" then
        closeQuestView()
    elseif event == "QUEST_ACCEPTED" then
        local qid = tonumber(arg2) or tonumber(arg1) or 0
        scanMyQuests()
        stopEscortTicker()
        activeEscortCheck = nil
        closeQuestView()
        hideEscortCheckBanner()
        if not inParty() or qid <= 0 then return end
        local qinfo = myQuests[qid]
        local title = (qinfo and qinfo.title) or getQuestTitleByID(qid)
        local pushable = (qinfo and qinfo.pushable) and 1 or 0
        if ns.IsEscortQuest(qid, title, "") then
            sendParty(string.format("ESC_GO|%d|%s", qid, title:sub(1, 80)))
        else
            if qinfo and qinfo.classQuest then
                sendParty(string.format("CLS|%d|%s", qid, (select(2, UnitClass("player")))))
            end
            sendParty(string.format("ACC|%d|%d|%s", qid, pushable, title:sub(1, 80)))
        end
    elseif event == "QUEST_TURNED_IN" then
        local qid = tonumber(arg1) or 0
        local w = waitingOnPartner[qid]
        if w then releaseRXPHold(qid, w.hadIncomplete) end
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
        if db.autoAcceptEscortPopup and inParty() and ConfirmAcceptQuest then
            safe(ConfirmAcceptQuest)
            if StaticPopup_Hide then safe(StaticPopup_Hide, "QUEST_ACCEPT") end
            playAlertSound(false)
            showBanner(
                "ok",
                shortName(starter) .. " started an escort",
                string.format("[%s] You joined automatically.", title),
                6
            )
        elseif db.popupAlarm then
            playAlertSound(true)
            showBanner(
                "alert",
                shortName(starter) .. " started an escort",
                string.format("[%s] Accept now to join.", title),
                18,
                "Join escort",
                function()
                    if ConfirmAcceptQuest then safe(ConfirmAcceptQuest) end
                end
            )
        end
    elseif event == "QUEST_FINISHED" then
        activeEscortCheck = nil
        closeQuestView()
        stopEscortTicker()
        hideEscortCheckBanner()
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
                local _, reason = whyNotForMe(qid)
                local doneTag = isQuestCompleted(qid) and " (you already completed)"
                    or reason and (" (" .. reason .. ")") or ""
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
        sendParty("PING", "ping")
        print("|cff00ff99[DuoQuestGuard]|r No synced partner yet — sent silent PING. Make sure your partner has DuoQuestGuard enabled and try /dqg diff again in 2 sec.")
    end
end

showConfigWindow = function()
    local db = ensureDB()
    if not configFrame then
        local f = CreateFrame("Frame", "DuoQuestGuardConfigFrame", UIParent, "BackdropTemplate")
        f:SetSize(560, 374)
        f:SetPoint("CENTER")
        f:SetClampedToScreen(true)
        f:SetFrameStrata("DIALOG")
        f:SetMovable(true)
        f:EnableMouse(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        if UISpecialFrames then
            table.insert(UISpecialFrames, "DuoQuestGuardConfigFrame")
        end

        if f.SetBackdrop then
            f:SetBackdrop({
                bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Gold-Border",
                tile = true, tileSize = 32, edgeSize = 18,
                insets = { left = 5, right = 5, top = 5, bottom = 5 },
            })
            f:SetBackdropColor(0.08, 0.08, 0.10, 0.96)
        end

        local headerBg = f:CreateTexture(nil, "ARTWORK")
        headerBg:SetColorTexture(0.18, 0.14, 0.08, 0.75)
        headerBg:SetPoint("TOPLEFT", 6, -6)
        headerBg:SetPoint("TOPRIGHT", -6, -6)
        headerBg:SetHeight(32)

        local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        title:SetPoint("LEFT", headerBg, "LEFT", 14, 0)
        title:SetText("DuoQuestGuard v" .. VERSION .. " — Settings")

        local closeBtn = CreateFrame("Button", nil, f, "UIPanelCloseButton")
        closeBtn:SetPoint("TOPRIGHT", -4, -4)

        local function sectionHeader(text, x, y, w)
            local h = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
            h:SetPoint("TOPLEFT", x, y)
            h:SetText(text)
            local line = f:CreateTexture(nil, "ARTWORK")
            line:SetColorTexture(0.76, 0.62, 0.30, 0.35)
            line:SetPoint("TOPLEFT", x, y - 17)
            line:SetSize(w, 1)
        end

        f.boxes = {}
        local function checkbox(item, x, y, w, onChange)
            local cb = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
            cb:SetSize(24, 24)
            cb:SetPoint("TOPLEFT", x - 4, y)
            cb:SetHitRectInsets(0, 24 - w, 0, 0) -- the text is clickable too
            local lbl = cb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            lbl:SetPoint("LEFT", cb, "RIGHT", 4, 0)
            lbl:SetText(item.label)
            cb:SetScript("OnClick", function(self)
                ensureDB()[item.key] = self:GetChecked() and true or false
                if onChange then onChange(item.key) end
            end)
            cb:SetScript("OnEnter", function(self)
                if not GameTooltip then return end
                GameTooltip:SetOwner(self, "ANCHOR_TOPLEFT")
                GameTooltip:AddLine(item.label, 1, 0.82, 0)
                GameTooltip:AddLine(item.tip, 0.9, 0.9, 0.9, true)
                GameTooltip:Show()
            end)
            cb:SetScript("OnLeave", function()
                if GameTooltip then GameTooltip:Hide() end
            end)
            f.boxes[item.key] = cb
        end

        local LEFT, RIGHT, COL = 20, 290, 250
        local statusText = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        statusText:SetPoint("TOPLEFT", LEFT, -48)
        f.statusText = statusText

        local groups = {
            { "Escort quests", LEFT, -74, {
                { key = "escortGuard", label = "Check on partner before accepting",
                  tip = "Warns you when your partner is too far away, dead, offline or in combat." },
                { key = "autoStartEscort", label = "Accept when everyone is ready",
                  tip = "Accepts the escort about a second after everyone who needs it is close and ready." },
                { key = "autoAcceptEscortPopup", label = "Join partner's escort automatically",
                  tip = "Answers yes to the popup when your partner starts an escort." },
                { key = "popupAlarm", label = "Alarm if I have to join myself",
                  tip = "A banner when your partner starts an escort and joining automatically is off." },
            } },
            { "Shared quests", RIGHT, -74, {
                { key = "syncEnabled", label = "Tell me about quests I am missing",
                  tip = "When your partner takes a quest you do not have." },
                { key = "autoShare", label = "Share what partner is missing",
                  tip = "Shares a quest when your partner's addon asks for it." },
                { key = "autoAcceptShared", label = "Accept shares I asked for",
                  tip = "Never escorts, and only quests this addon asked your partner for." },
                { key = "questItemAlert", label = "Tell me about quest-starting loot",
                  tip = "When your partner loots an item that starts a quest you do not have." },
            } },
            { "RestedXP", LEFT, -200, {
                { key = "rxpBridge", label = "Work together with RestedXP",
                  tip = "Pauses its auto-accept on escorts. When off, RestedXP is left alone and the option below does nothing." },
                { key = "duoReadyCheck", label = "Wait for partner before next step",
                  tip = "Keeps the step and its targets until you have both finished the quest. Also shows what your partner has left." },
            } },
            { "Banner", RIGHT, -200, {
                { key = "questView", label = "Show partner in the quest window",
                  tip = "With DialogueUI: a small scroll under the quest says whether your partner has it, has done it or needs it." },
                { key = "sound", label = "Play sounds", tip = "Sounds for warnings and messages." },
                { key = "locked", label = "Lock position", tip = "Shift + left-drag still moves it." },
            } },
        }
        for _, g in ipairs(groups) do
            sectionHeader(g[1], g[2], g[3], COL)
            for i, item in ipairs(g[4]) do
                checkbox(item, g[2], g[3] - 22 - (i - 1) * 24, COL)
            end
        end

        local scaleLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        scaleLabel:SetPoint("TOPLEFT", LEFT, -284)
        f.scaleLabel = scaleLabel

        local slider = CreateFrame("Slider", "DuoQuestGuardScaleSlider", f, "OptionsSliderTemplate")
        slider:SetPoint("TOPLEFT", LEFT, -300)
        slider:SetWidth(COL)
        slider:SetMinMaxValues(0.65, 1.50)
        slider:SetValueStep(0.05)
        if slider.SetObeyStepOnDrag then slider:SetObeyStepOnDrag(true) end
        if _G["DuoQuestGuardScaleSliderLow"] then _G["DuoQuestGuardScaleSliderLow"]:SetText("65%") end
        if _G["DuoQuestGuardScaleSliderHigh"] then _G["DuoQuestGuardScaleSliderHigh"]:SetText("150%") end
        if _G["DuoQuestGuardScaleSliderText"] then _G["DuoQuestGuardScaleSliderText"]:SetText("") end
        slider:SetScript("OnValueChanged", function(_, value)
            local rounded = math.floor(value * 20 + 0.5) / 20
            local d = ensureDB()
            d.bannerScale = rounded
            scaleLabel:SetText(string.format("Size: %d%%", math.floor(rounded * 100 + 0.5)))
            if alertFrame then
                applyBannerLayout(alertFrame)
            end
        end)
        f.scaleSlider = slider

        local dockBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        dockBtn:SetSize(COL, 24)
        dockBtn:SetPoint("TOPLEFT", RIGHT, -298)
        dockBtn:SetScript("OnClick", function(self)
            local d = ensureDB()
            local idx = 1
            for i, m in ipairs(ANCHOR_MODES) do
                if m.key == d.anchorMode then idx = i; break end
            end
            local nextMode = ANCHOR_MODES[(idx % #ANCHOR_MODES) + 1]
            d.anchorMode = nextMode.key
            self:SetText("Position: " .. nextMode.label)
            if alertFrame then applyBannerLayout(alertFrame) end
        end)
        f.dockBtn = dockBtn

        local nBtn = 0
        local function makeBtn(label, fn)
            local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
            b:SetSize(100, 24)
            b:SetPoint("BOTTOMLEFT", LEFT + nBtn * 105, 18)
            nBtn = nBtn + 1
            b:SetText(label)
            b:SetScript("OnClick", fn)
            return b
        end

        makeBtn("Preview", function()
            if alertFrame and alertFrame:IsShown() then
                alertFrame:Hide()
            else
                showBanner("info", "DuoQuestGuard — Move & Scale Preview",
                    "Drag this banner where you want it, adjust Scale in Settings, or click X to close.",
                    0, "Share Quest", function() end)
            end
        end)
        makeBtn("Test escort", function()
            playAlertSound(true)
            showEscortWaitBanner("Rescue OOX-17/TN!", { "Partner (too far away)" }, true, 10)
        end)
        makeBtn("Quest list", printQuestDiff)

        makeBtn("Sync now", function()
            scanMyQuests()
            sendParty("PING", "ping")
            broadcastQuestList()
            print("|cff00ff99[DuoQuestGuard]|r Triggered silent party quest sync.")
        end)
        makeBtn("Reset banner", function()
            local d = ensureDB()
            d.pos = nil
            d.anchorMode = "free"
            d.bannerScale = 1.0
            slider:SetValue(1.0)
            dockBtn:SetText("Position: " .. getAnchorLabel("free"))
            if alertFrame then applyBannerLayout(alertFrame) end
            print("|cff00ff99[DuoQuestGuard]|r Banner position, dock mode, and scale reset to default.")
        end)

        configFrame = f
    end

    for k, cb in pairs(configFrame.boxes) do
        cb:SetChecked(db[k] and true or false)
    end
    local sc = math.max(0.65, math.min(1.50, tonumber(db.bannerScale) or 1.0))
    configFrame.scaleSlider:SetValue(sc)
    configFrame.scaleLabel:SetText(string.format("Size: %d%%", math.floor(sc * 100 + 0.5)))
    if configFrame.dockBtn then
        configFrame.dockBtn:SetText("Position: " .. getAnchorLabel(db.anchorMode))
    end

    local peers = {}
    for who in pairs(partnerState) do peers[#peers + 1] = who end
    configFrame.statusText:SetText(string.format("RestedXP: %s     Partner: %s",
        rxpBridgeActive and "|cff40e060connected|r" or "|cff999999not found|r",
        #peers > 0 and ("|cff40e060" .. table.concat(peers, ", ") .. "|r") or "|cff999999none with DuoQuestGuard|r"
    ))
    configFrame:Show()
end

-- For the ForeverClock hub: names of the partners whose DuoQuestGuard has answered
function DuoQuestGuardStatus()
    local names = {}
    for who in pairs(partnerState) do names[#names + 1] = who end
    table.sort(names)
    return names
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
        sendParty("PING", "ping")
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
    elseif cmd == "readycheck" then
        db.duoReadyCheck = not db.duoReadyCheck
        print("|cff00ff99[DuoQuestGuard]|r Duo Ready-Check & RXP Target Hold: " .. (db.duoReadyCheck and "ON" or "OFF"))
    elseif cmd == "autoaccept" then
        db.autoAcceptShared = not db.autoAcceptShared
        print("|cff00ff99[DuoQuestGuard]|r Auto-accept requested duo shares: " .. (db.autoAcceptShared and "ON" or "OFF"))
    elseif cmd == "autoshare" then
        db.autoShare = not db.autoShare
        print("|cff00ff99[DuoQuestGuard]|r Auto-share confirmed missing quests: " .. (db.autoShare and "ON" or "OFF"))
    elseif cmd == "lock" then
        db.locked = not db.locked
        print("|cff00ff99[DuoQuestGuard]|r Banner position: " .. (db.locked and "LOCKED (Shift+Left-drag to move)" or "UNLOCKED (Left-drag to move)"))
    elseif cmd == "move" or cmd == "preview" then
        showBanner("info", "DuoQuestGuard — Move & Scale Preview",
            "Drag this banner where you want it, adjust Scale in Settings, or click X to close.",
            0, "Share Quest", function() end)
    elseif cmd == "dock" then
        local map = {
            free = "free", questie = "questie_top", questie_top = "questie_top", questie_bottom = "questie_bottom",
            rxp = "rxp_top", rxp_top = "rxp_top", rxp_bottom = "rxp_bottom", blizz = "blizz_top", blizz_top = "blizz_top",
        }
        local target = map[arg]
        if target then
            db.anchorMode = target
            if alertFrame then applyBannerLayout(alertFrame) end
            print("|cff00ff99[DuoQuestGuard]|r Banner dock mode: " .. getAnchorLabel(target))
        else
            print("|cff00ff99[DuoQuestGuard]|r Usage: /dqg dock <free|questie|questie_bottom|rxp|rxp_bottom|blizz>")
        end
    elseif cmd == "scale" and tonumber(arg) then
        local sc = math.max(0.65, math.min(1.50, tonumber(arg)))
        db.bannerScale = sc
        if alertFrame then applyBannerLayout(alertFrame) end
        print(string.format("|cff00ff99[DuoQuestGuard]|r Banner scale set to %d%%.", math.floor(sc * 100 + 0.5)))
    elseif cmd == "test" then
        playAlertSound(true)
        showEscortWaitBanner("Rescue OOX-17/TN!", { "Partner (too far away)" }, true, 10)
    else
        local peers = {}
        for who in pairs(partnerState) do peers[#peers + 1] = who end
        print("|cff00ff99[DuoQuestGuard v" .. VERSION .. "]|r Commands: /dqg config | /dqg diff | /dqg sync now | /dqg test | /dqg escort <questID>")
        print(string.format("  EscortGuard=%s | RXPBridge=%s (%s) | Sound=%s | Peers: %s",
            db.escortGuard and "ON" or "OFF",
            db.rxpBridge and "ON" or "OFF",
            rxpBridgeActive and "ACTIVE" or "not loaded",
            db.sound and "ON" or "OFF",
            #peers > 0 and table.concat(peers, ", ") or "none"
        ))
    end
end
