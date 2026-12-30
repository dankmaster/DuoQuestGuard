"""Tests the RestedXP bridge against RestedXP's own code, with stubbed WoW APIs.

    pip install lupa
    python tests/test_rxp_bridge.py <path to Interface/AddOns/RXPGuides> [path to DuoQuestGuard]

SetStep, UpdateStepCompletion, QuestAutoAccept, QuestAutomation, LibStub and AceAddon are read
(never written) from the installed RXPGuides, so this also shows if an RXP update changes them.
"""
import os
import sys
from lupa.lua51 import LuaRuntime

RXP = sys.argv[1]
DQG = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.path.dirname(__file__), "..")


def read(*parts):
    with open(os.path.join(*parts), encoding="utf-8-sig") as f:
        return f.read()


def func(src, header):
    """A top-level Lua function: from its header to the first unindented 'end'."""
    start = src.index("\n" + header) + 1
    return src[start:src.index("\nend\n", start) + 5]


STUBS = r"""
NOW, TIMERS, SENT, LOG = 100, {}, {}, {}
function GetTime() return NOW end
time = function() return NOW end
debugprofilestop = function() return 0 end
geterrorhandler = function() return function(e) error(e, 0) end end
wipe = function(t) for k in pairs(t) do t[k] = nil end return t end
table.wipe = wipe; tinsert = table.insert; strupper = string.upper
unpack = unpack or table.unpack
local meta = {}
meta.__index = function(t, k)
    if k == "GetStringHeight" then return function() return 14 end end
    if k == "IsShown" or k == "IsVisible" then return function(s) return rawget(s, "_shown") end end
    if k == "Show" then return function(s) s._shown = true end end
    if k == "Hide" then return function(s) s._shown = false end end
    if k == "SetText" then return function(s, v) s._text = v end end
    if k == "SetParent" then return function(s, p) s._parent = p or false end end
    if k == "GetParent" then return function(s) return rawget(s, "_parent") or nil end end
    if k == "SetPoint" then return function(s, ...) s._point = { ... } end end
    if k == "GetEffectiveScale" then return function() return 1 end end
    if k == "GetWidth" then return function() return 1000 end end
    if k == "GetCenter" then return function(s) return rawget(s, "_cx") end end
    if k == "SetScript" then return function(s, e, f) s["_" .. e] = f end end
    if k:find("^Create") then return function() return NewFrame() end end
    if k:find("^[A-Z]") then return function() end end
end
function NewFrame() return setmetatable({}, meta) end
function CreateFrame(_, name) local f = NewFrame(); if name then _G[name] = f end return f end
UIParent = NewFrame(); SlashCmdList = {}
C_Timer = {}
function C_Timer.NewTimer(d, f)
    local t = { at = NOW + d, f = f }; function t:Cancel() t.dead = true end
    TIMERS[#TIMERS + 1] = t; return t
end
C_Timer.After = function(d, f) C_Timer.NewTimer(d, f) end
C_Timer.NewTicker = function() return { Cancel = function() end } end
C_ChatInfo = { SendAddonMessage = function(_, m) SENT[#SENT + 1] = m end, RegisterAddonMessagePrefix = function() end }
QUESTS, TURNEDIN, PARTY, ONLINE, QID, TEXT, DETAIL = {}, {}, 1, true, 0, "", false
C_QuestLog = {
    IsQuestFlaggedCompleted = function(q) return TURNEDIN[q] end,
    IsComplete = function(q) return QUESTS[q] and QUESTS[q].done end,
    GetNumQuestLogEntries = function() local n = 0 for _ in pairs(QUESTS) do n = n + 1 end return n end,
    GetInfo = function(i) local n = 0 for q in pairs(QUESTS) do n = n + 1
        if n == i then return { questID = q, title = "Q" .. q } end end end,
    GetQuestObjectives = function(q) return QUESTS[q] and QUESTS[q].obj or {} end,
}
IsInGroup = function() return PARTY > 0 end
GetNumSubgroupMembers = function() return PARTY end
UnitExists = function() return PARTY > 0 end
-- as on Forever: the surname is a second return, but addon messages carry the full name
UnitName = function(u) if u == "player" then return "Moo", "Steakhouse" end return "Julie", "Totem" end
SECRET = {}
issecretvalue = function(v) return v == SECRET end
UnitIsConnected = function() return ONLINE end
UnitIsDeadOrGhost = function() return false end
CheckInteractDistance = function() return false end
GetQuestID = function() return QID end
GetTitleText = function() return "Title" end
GetQuestText = function() return TEXT end
AcceptQuest = function() LOG[#LOG + 1] = "accept" end
ConfirmAcceptQuest = function() end
IsControlKeyDown = function() return false end
HideUIPanel = function() end
UnitLevel = function() return 20 end
IsLoggedIn = function() return true end
"""

RXP_ENV = r"""
local addon = RXPNS
LibStub("AceAddon-3.0"):NewAddon(addon, "RXPGuides")
RXPCData = { currentStep = 1, stepSkip = {}, completedWaypoints = {}, guideProgress = {} }
local noop = function() end
local any = setmetatable({}, { __index = function() return noop end })
local activeSteps, questFrame, turnInTimer = {}, nil, 0
local BottomFrame, CurrentStepFrame, ScrollChild, RXPFrame = any, any, any, any
local C_GossipInfo, C_SuperTrack = {}, nil
local CheckStepCompletion = noop
addon.v2 = { IsEnabled = function() return true end, state = { player = {} }, events = any, ClearActiveStepEventWatchers = noop }
addon.player = { name = "Moo" }
addon.settings = { profile = { enableQuestAutomation = true }, ReplaceColors = noop }
addon.inventoryManager, addon.targeting = any, any
addon.questAccept, addon.questTurnIn, addon.disabledQuests = {}, {}, {}
addon.activeItems, addon.activeSpells, addon.activeMacros = {}, {}, {}
addon.lastStepUpdate = 0
for _, k in ipairs{"ScheduleTask", "SendEvent", "QueueMessage", "UpdateItemFrame", "UpdateMap"} do addon[k] = noop end
addon.functions = { next = function() LOG[#LOG + 1] = "nextguide" end }
addon.SaveGuideProgress = function(_, n) RXPCData.currentStep = n end
addon.GetGuideProgress = function() return RXPCData.currentStep end
"""

HARNESS = r"""
-- the step part of RXPGuides.lua LegacyUpdateLoop
function TICK()
    NOW = NOW + 0.1
    for i = #TIMERS, 1, -1 do local t = TIMERS[i]
        if t.dead or t.at <= NOW then table.remove(TIMERS, i); if not t.dead then t.f() end end end
    local a = RXPNS
    if a.nextStep then a.SetStep(a.nextStep); a.questAutoAccept = true; a.nextStep = false
    elseif a.loadNextStep then a.loadNextStep = false; a.SetStep(a.GetGuideProgress() + 1); a.questAutoAccept = true
    elseif a.updateSteps then a.UpdateStepCompletion() end
    if a.questAutoAccept then a.questAutoAccept = false; a.QuestAutomation() end
end
function RUN(sec) for _ = 1, sec * 10 do TICK() end end
function EV(...) DuoQuestGuardFrame._OnEvent(DuoQuestGuardFrame, ...) end
function MSG(m) EV("CHAT_MSG_ADDON", "DQG1", m, "PARTY", SENDER or "Julie Totem") end
function COUNT(prefix) local n = 0 for _, m in ipairs(SENT) do if m:find(prefix, 1, true) == 1 then n = n + 1 end end return n end
-- finish quest q as WoW+RXP would report it
function FINISH(q) QUESTS[q].done = true; EV("QUEST_LOG_UPDATE"); MARK(q) end
function MARK(q) for _, s in ipairs(RXPNS.currentGuide.steps) do for _, e in ipairs(s.elements) do
    if e.questId == q then e.completed = true end end end RXPNS.updateSteps = true end
function E(q, tag) return { tag = tag or "complete", questId = q } end
function GUIDE(...)
    local g = { steps = { ... }, labels = {}, group = "g" }
    for i, s in ipairs(g.steps) do s.index = i; s.level = 0; s.elements = s.elements or { { tag = "x" } } end
    RXPNS.currentGuide = g; RXPNS.SetStep(1); RUN(0.2)
end
function STEP() return RXPCData.currentStep, RXPNS.currentGuide.steps[RXPCData.currentStep].active end
function TEXTS() local b = DuoQuestGuardBanner; return b.tag._text .. " | " .. b.title._text .. " | " .. b.body._text end
function BANNER() return DuoQuestGuardBanner and DuoQuestGuardBanner._shown or false end
"""

rl = read(RXP, "RXPGuides.lua")
gw = read(RXP, "GuideWindow.lua")
gossip = rl[rl.index("\nlocal turnInTimer = 0"):rl.index("\nfunction addon:QuestAutomation")]
RXP_CODE = RXP_ENV + "\n".join([
    func(rl, "function addon.QuestAutoAccept("), gossip,
    func(rl, "function addon:QuestAutomation("),
    func(gw, "function addon.UpdateStepCompletion("),
    func(gw, "function addon.SetStep("),
])


def client(partner="10"):
    lua = LuaRuntime()
    lua.execute(STUBS)
    lua.execute(read(RXP, "libs", "LibStub", "LibStub.lua"))
    lua.execute(read(RXP, "libs", "AceAddon-3.0", "AceAddon-3.0.lua"))
    lua.execute("RXPNS = {}")
    lua.execute(RXP_CODE)
    lua.execute(HARNESS)
    lua.execute("NS = {}")
    for name in ("EscortData.lua", "DuoQuestGuard.lua"):
        lua.globals().SRC = read(DQG, name)
        lua.execute("assert(loadstring(SRC, '=%s'))('DuoQuestGuard', NS)" % name)
    lua.execute("ORIG = RXPNS.SetStep; EV('PLAYER_ENTERING_WORLD'); MSG('SY|1|1|%s')" % partner)
    return lua


TESTS = []


def test(f):
    TESTS.append(f)
    return f


def pos(lua):
    step, active = lua.eval("(function() return STEP() end)()")
    return step, bool(active)


@test
def bridge_installs():
    assert client().eval("RXPNS.SetStep ~= ORIG")


@test
def no_libstub_or_rxp_is_harmless():
    for wreck in ("LibStub = nil", "LibStub = {}", "LibStub = LibStub; LibStub.libs = {}", "RXPNS.QuestAutoAccept = nil"):
        lua = client()
        lua.execute("RXPNS.SetStep = ORIG; " + wreck)
        lua.globals().SRC = read(DQG, "DuoQuestGuard.lua")
        lua.execute("assert(loadstring(SRC))('DuoQuestGuard', NS); EV('PLAYER_ENTERING_WORLD')")
        assert lua.eval("RXPNS.SetStep == ORIG"), wreck


def held(steps="{elements={E(10)}}, {}, {}"):
    lua = client()
    lua.execute("QUESTS[10] = {}; EV('QUEST_LOG_UPDATE'); GUIDE(%s); FINISH(10); RUN(0.5)" % steps)
    lua.execute("MSG('QDONE_RES|10|0|3/8 boars'); RUN(10)")
    assert pos(lua) == (1, True), pos(lua)
    assert lua.eval("BANNER()")
    return lua


@test
def holds_until_partner_done_then_advances_once():
    lua = held()
    lua.execute("MSG('QDONE_RES|10|1|'); RUN(5)")
    assert pos(lua) == (2, True), pos(lua)
    assert lua.eval("COUNT('QDONE_CHK')") == 1, "ready-check loop"


@test
def partner_already_done():
    lua = client()
    lua.execute("QUESTS[10] = {}; EV('QUEST_LOG_UPDATE'); GUIDE({elements={E(10)}}, {}); FINISH(10)")
    # answer every check, as the real partner would
    lua.execute("for i = 1, 20 do if COUNT('QDONE_CHK') >= i then MSG('QDONE_RES|10|1|') end RUN(0.5) end")
    assert pos(lua) == (2, True), pos(lua)
    assert lua.eval("COUNT('QDONE_CHK')") == 1


@test
def silent_partner_times_out():
    lua = client()
    lua.execute("QUESTS[10] = {}; EV('QUEST_LOG_UPDATE'); GUIDE({elements={E(10)}}, {}); FINISH(10); RUN(1)")
    assert pos(lua)[0] == 1
    lua.execute("RUN(4)")
    assert pos(lua) == (2, True), pos(lua)


@test
def move_on_button():
    lua = held()
    lua.execute("""local f = DuoQuestGuardBanner.actionBtn; f._OnClick(f); RUN(1)""")
    assert pos(lua) == (2, True), pos(lua)


@test
def partner_turn_in_offline_leave_and_own_turn_in_release():
    for ev in ("MSG('DONE|10')", "ONLINE = false; EV('GROUP_ROSTER_UPDATE')", "PARTY = 0; EV('GROUP_ROSTER_UPDATE')",
               "TURNEDIN[10] = true; QUESTS[10] = nil; EV('QUEST_TURNED_IN', 10); EV('QUEST_LOG_UPDATE')"):
        lua = held()
        lua.execute(ev + "; RUN(1)")
        assert pos(lua) == (2, True), (ev, pos(lua))


@test
def partner_reload_is_asked_again():
    lua = held()
    lua.execute("MSG('PING')")
    assert lua.eval("COUNT('QDONE_CHK')") == 2


@test
def one_objective_of_several_does_not_hold():
    lua = client()
    lua.execute("QUESTS[10] = {obj={{finished=true},{finished=false,text='b'}}}; EV('QUEST_LOG_UPDATE')")
    lua.execute("GUIDE({elements={E(10)}}, {elements={E(10)}}, {}); RXPNS.currentGuide.steps[1].elements[1].completed = true; RXPNS.updateSteps = true; RUN(1)")
    assert pos(lua) == (2, True), pos(lua)


@test
def passing_a_sticky_step_is_never_interrupted():
    # 10 is finished and mentioned in sticky step 3; leaving step 2 passes it inside one SetStep call
    lua = client()
    lua.execute("QUESTS[10] = {}; EV('QUEST_LOG_UPDATE'); GUIDE({}, {}, {sticky=true, elements={E(10)}}, {})")
    lua.execute("QUESTS[10].done = true; EV('QUEST_LOG_UPDATE')")
    lua.execute("RXPNS.SetStep(2); RUN(0.2); RXPNS.nextStep = 3; RUN(0.3)")
    assert pos(lua) == (4, True), pos(lua)
    # same through RXP's own menu, which captured the unwrapped function
    lua.execute("RXPNS.SetStep(2); RUN(0.2); ORIG(NewFrame(), 3)")
    assert pos(lua) == (4, True), pos(lua)


@test
def jump_target_survives_the_hold():
    lua = held("{elements={E(10)}}, {}, {}, {}")
    lua.execute("RXPNS.nextStep = 4; RUN(0.5)")
    assert pos(lua)[0] == 1
    lua.execute("MSG('QDONE_RES|10|1|'); RUN(1)")
    assert pos(lua) == (4, True), pos(lua)


@test
def bridge_setting_off():
    lua = client()
    lua.execute("DuoQuestGuardDB.rxpBridge = false; QUESTS[10] = {}; EV('QUEST_LOG_UPDATE'); GUIDE({elements={E(10)}}, {}); FINISH(10); RUN(0.5)")
    assert pos(lua) == (2, True)


ESCORT = "GUIDE({}); RXPNS.questAccept[435] = {step=RXPNS.currentGuide.steps[1], questId=435}; QID = 435; DETAIL = true;"
DETAIL_EV = "RXPNS.QuestAutomation(nil, 'QUEST_DETAIL', 435); EV('QUEST_DETAIL', 435); RUN(0.5);"


@test
def escort_paused_then_resumed_when_partner_is_done():
    lua = client("10")
    lua.execute(ESCORT + DETAIL_EV)
    assert lua.eval("#LOG") == 0, "escort accepted without partner"
    lua.execute("MSG('ESC_RES|435|NEED'); RUN(0.5)")
    assert lua.eval("#LOG") == 0
    lua.execute("MSG('ESC_RES|435|DONE'); RUN(0.5)")
    assert lua.eval("#LOG") == 1


@test
def normal_quest_and_known_partner_accept_directly():
    lua = client("435")
    lua.execute(ESCORT + DETAIL_EV)
    assert lua.eval("LOG[1]") == "accept"
    lua = client("10")
    lua.execute(ESCORT.replace("435", "77") + DETAIL_EV.replace("435", "77"))
    assert lua.eval("LOG[1]") == "accept"


@test
def escort_wait_is_shown_next_to_dialogueui():
    for cx, side in ((800, "BOTTOMRIGHT"), (200, "BOTTOMLEFT")):
        lua = client("10")
        lua.execute(ESCORT + "DuoQuestGuardDB.questView = false;")
        # DialogueUI opens its window after our handler ran
        lua.execute(DETAIL_EV.replace("RUN(0.5);", ""))
        lua.execute("DUIQuestFrame = NewFrame(); DUIQuestFrame:Show(); DUIQuestFrame._cx = %d; RUN(0.5)" % cx)
        assert lua.eval("DuoQuestGuardBanner:GetParent()") is None, "still inside the hidden UIParent"
        assert lua.eval("DuoQuestGuardBanner._point[1]") == side
        assert lua.eval("DuoQuestGuardBanner._point[2] == DUIQuestFrame")
        text = lua.eval("TEXTS()")
        for part in ("ESCORT QUEST", "Waiting for Julie (too far away)", "Title", "RestedXP paused"):
            assert part in text, text
        # closing the dialog removes it; the next banner is back in UIParent
        lua.execute("DUIQuestFrame:Hide(); EV('QUEST_FINISHED')")
        assert not lua.eval("BANNER()")
        lua.execute("SlashCmdList.DUOQUESTGUARD('test')")
        assert lua.eval("DuoQuestGuardBanner:GetParent() == UIParent")


VIEW = """
DUIQuestFrame = NewFrame(); DUIQuestFrame:Show(); DUIQuestFrame._cx = 800
function VIEW()
    local f = DuoQuestGuardQuestView
    if not (f and f._shown) then return "" end
    local out = {}
    for _, r in ipairs(f.rows) do if r.text._on then out[#out + 1] = r.text._text .. (r.sub._on and " / " .. r.sub._text or "") end end
    return table.concat(out, "; ")
end
local make = NewFrame
function NewFrame() local f = make(); f.SetShown = function(s, v) s._on, s._shown = v, v end; return f end
UnitExists = function(u) return u == "party1" end
"""


def ask(lua, event="QUEST_DETAIL", qid=500, answer=None, text="Kill ten rats."):
    lua.execute("QID, TEXT = %d, '%s'; NOW = NOW + 5; SENT = {}; EV('%s')" % (qid, text, event))
    if answer:
        lua.execute("MSG('QST_RES|%d|%s')" % (qid, answer))
    lua.execute("RUN(0.3)")
    return lua.eval("VIEW()")


@test
def quest_window_says_how_it_stands_for_the_partner():
    lua = client("10")
    lua.execute(VIEW)
    for answer, want in (
        (None, "Julie does not have this quest yet"),
        ("NEED|0|", "Julie does not have this quest yet"),
        ("HAVE|0|Rats 3/10", "Julie already has this quest"),
        ("HAVE|1|", "Julie has finished this quest and only has to hand it in"),
        ("DONE|0|", "Julie has already done this quest"),
        ("NEVER|0|Warlock only", "This quest is not for Julie / Warlock only."),
        ("LATER|0|You need level 12", "Julie cannot take this quest yet / They need level 12."),
    ):
        got = ask(lua, answer=answer)
        assert got == want, (answer, got)
        assert lua.eval("COUNT('QST_CHK|500')") == 1
    for answer, want in (
        ("HAVE|0|Rats 3/10", "Julie is not finished yet / Left: Rats 3/10"),
        ("HAVE|1|", "Julie is finished too"),
        ("DONE|0|", "Julie has already handed it in"),
        ("NEED|0|", "Julie does not have this quest"),
        ("NEVER|0|Warlock only", ""),
    ):
        got = ask(lua, "QUEST_COMPLETE", answer=answer)
        assert got == want, (answer, got)
    for event in ("QUEST_FINISHED", "GOSSIP_SHOW", "QUEST_ACCEPTED"):
        assert ask(lua, answer="DONE|0|")
        lua.execute("EV('%s', 500)" % event)
        assert lua.eval("VIEW()") == "", event
    ask(lua, answer="NEED|0|")
    lua.execute("PARTY = 0; EV('GROUP_ROSTER_UPDATE')")
    assert lua.eval("VIEW()") == ""
    assert ask(lua) == "" and lua.eval("#SENT") == 0, "alone: nothing"


@test
def turned_in_or_taken_while_the_window_is_open():
    lua = client("10")
    lua.execute(VIEW)
    ask(lua, answer="NEED|0|")
    lua.execute("MSG('ACC|500|1|Rats')")
    assert lua.eval("VIEW()") == "Julie already has this quest"
    lua.execute("MSG('DONE|500')")
    assert "already done" in lua.eval("VIEW()"), lua.eval("VIEW()")


@test
def what_the_game_and_questie_know_counts_too():
    lua = client("10")
    lua.execute(VIEW + "ON = false; C_QuestLog.IsUnitOnQuest = function(u, q) if u == 'party1' and q == 500 then return ON end end")
    lua.execute("""LOGS = {}; Questie = { API = { isReady = true } }
        QuestieLoader = { ImportModule = function(_, n) return n == "QuestieComms" and { remoteQuestLogs = LOGS } or {} end }""")
    lua.execute("ON = true")
    assert ask(lua) == "Julie already has this quest"
    lua.execute("ON = false; LOGS[500] = { ['Julie Totem'] = { { fulfilled = 3, required = 8, finished = false } } }")
    assert ask(lua, "QUEST_PROGRESS") == "Julie is not finished yet / Left: 3/8"
    lua.execute("LOGS[500]['Julie Totem'][1].finished = true")
    assert ask(lua, "QUEST_PROGRESS") == "Julie is finished too"
    lua.execute("ON = SECRET; LOGS[500] = nil")
    assert ask(lua) == "Julie does not have this quest yet", "a hidden answer is no answer"


@test
def somebody_without_the_addon():
    lua = client("10")
    lua.execute(VIEW + "GetObjectiveText = function() return OBJ end")
    lua.execute("UnitName = function(u) if u == 'player' then return 'Moo' end return 'Bob' end")
    assert ask(lua) == "", "nothing known and nothing to wait for"


@test
def seeking_refuge_is_an_escort_and_waits():
    lua = client("10")
    lua.execute(VIEW + "GetObjectiveText = function() return OBJ end; OBJ = \"Help Bareth Dawnstone escape Crusader's Outpost, and report his safety to Shari Stilwell in Brill.\"")
    for qid in (99144, 77777):                 # by its number, and one like it by its text
        lua.execute("RXPNS.questAccept = {}; LOG = {}")
        got = ask(lua, qid=qid)
        assert got == "Waiting for Julie, who is too far away / Does not have this quest yet. Starts when you are together.", got
        assert not lua.eval("BANNER()"), "said twice"
        assert lua.eval("COUNT('ESC_CHK|%d')" % qid) == 1
        assert lua.eval("RXPNS.QuestAutoAccept(%d)" % qid) is False, "RestedXP must not take it"
        assert lua.eval("#LOG") == 0
        for answer in ("DONE|0|", "HAVE|0|", "NEVER|0|Alliance only", "LATER|0|You need level 12"):
            got = ask(lua, qid=qid, answer=answer)
            assert "Waiting" not in got and "Julie" in got, got
        lua.execute("MSG('QST_RES|%d|NEED|0|')" % qid)
        lua.execute("MSG('ESC_RES|%d|NEED'); CheckInteractDistance = function() return true end; MSG('ESC_RES|%d|NEED')" % (qid, qid))
        assert "starts in a second" in lua.eval("VIEW()"), lua.eval("VIEW()")
        lua.execute("DuoQuestGuardQuestView._OnClick(); RUN(2)")
        assert lua.eval("#LOG") == 0 and lua.eval("VIEW()").endswith("You can accept now."), lua.eval("VIEW()")
        lua.execute("EV('QUEST_FINISHED')")
        ask(lua, qid=qid, answer="NEED|0|")
        lua.execute("MSG('ESC_RES|%d|NEED'); RUN(2)" % qid)
        assert lua.eval("LOG[1]") == "accept", "both close: starts by itself"
        lua.execute("EV('QUEST_FINISHED'); CheckInteractDistance = function() return false end; NOW = NOW + 5")


@test
def answers_what_the_partner_asks():
    lua = client("10")
    lua.execute("QUESTS[5] = { obj = { { text = 'Rats: 3/10' } } }; QUESTS[6] = { done = true }; TURNEDIN[7] = true; SENT = {}")
    for qid, want in ((5, "HAVE|0|Rats: 3/10"), (6, "HAVE|1|"), (7, "DONE|0|"), (8, "NEED|0|")):
        lua.execute("MSG('QST_CHK|%d')" % qid)
        assert lua.eval("SENT[#SENT]") == "QST_RES|%d|%s" % (qid, want), lua.eval("SENT[#SENT]")


@test
def escort_banner_without_dialogueui_stays_put():
    lua = client("10")
    lua.execute(ESCORT + DETAIL_EV)
    assert lua.eval("BANNER() and DuoQuestGuardBanner:GetParent() == UIParent")
    assert "Waiting for Julie" in lua.eval("TEXTS()")


@test
def partner_arriving_autostarts():
    lua = client("10")
    lua.execute(ESCORT + DETAIL_EV + "MSG('ESC_RES|435|NEED'); CheckInteractDistance = function() return true end; MSG('ESC_RES|435|NEED')")
    assert "Everyone is ready" in lua.eval("TEXTS()")
    lua.execute("RUN(2)")
    assert lua.eval("#LOG") == 1


@test
def sender_name_formats_match_the_party_unit():
    for sender in ("Julie Totem", "Julie-Totem", "Julie", "Julie Totem-PvP"):
        lua = client("10")
        lua.execute("PARTY = 0; EV('GROUP_ROSTER_UPDATE'); PARTY = 1; SENDER = '%s'; MSG('SY|1|1|10')" % sender)
        lua.execute(ESCORT + DETAIL_EV)
        assert "Waiting for Julie (" in lua.eval("TEXTS()"), sender


@test
def own_echo_is_not_a_partner():
    lua = client("10")
    lua.execute("SENDER = 'Moo Steakhouse'; MSG('ESC_CHK|435|Title'); MSG('SY|1|1|10')")
    assert not lua.eval("BANNER()")
    assert lua.eval("COUNT('ESC_RES')") == 0


@test
def hidden_values_do_not_raise():
    lua = client("10")
    lua.execute("CheckInteractDistance = function() return SECRET end")
    lua.execute(ESCORT + DETAIL_EV + "EV('CHAT_MSG_ADDON', 'DQG1', SECRET, 'PARTY', SECRET)")
    assert "Waiting for Julie (too far away)" in lua.eval("TEXTS()")


failed = 0
for t in TESTS:
    try:
        t()
        print("ok  ", t.__name__)
    except Exception as e:
        failed += 1
        print("FAIL", t.__name__, "-", type(e).__name__, str(e)[:300])
print("%d/%d passed" % (len(TESTS) - failed, len(TESTS)))
sys.exit(bool(failed))
