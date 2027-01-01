"""Tests which picked-up quests are reported as "not for you", against Questie's own code and data.

    pip install lupa
    python tests/test_quest_fit.py <path to Interface/AddOns> [path to DuoQuestGuard]

IsDoableVerbose, the class/race names and the quests' requirements are read (never written) from the
installed Questie and QuestieDB, so this also shows if an update of them changes what we rely on.
"""
import base64
import os
import re
import sys
from lupa.lua51 import LuaRuntime

ADDONS = sys.argv[1]
HERE = os.path.dirname(os.path.abspath(__file__))
DQG = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "..")


def read(*parts):
    with open(os.path.join(*parts), encoding="utf-8-sig") as f:
        return f.read()


def func(src, header):
    start = src.index("\n" + header) + 1
    return src[start:src.index("\nend\n", start) + 5]


STUBS = re.search(r'STUBS = r"""(.*?)"""', read(HERE, "test_rxp_bridge.py"), re.S).group(1)
META = read(ADDONS, "QuestieDB", "src", "meta", "questMeta.lua")
KEYS = {int(n): k for k, n in re.findall(r"\['(\w+)'\] = (\d+),", META)}


def cbor(b, i=0):
    """The few CBOR types QuestieDB stores in a scalar row."""
    major, n, i = b[i] >> 5, b[i] & 31, i + 1
    if major == 7:
        if n in (20, 21, 22):
            return {20: False, 21: True, 22: None}[n], i
        raise ValueError("float")
    if n >= 24:
        size = 1 << (n - 24)
        n, i = int.from_bytes(b[i:i + size], "big"), i + size
    if major == 0:
        return n, i
    if major == 1:
        return -1 - n, i
    if major in (2, 3):
        return b[i:i + n].decode("utf-8", "replace"), i + n
    out = []
    for _ in range(n * (2 if major == 5 else 1)):
        v, i = cbor(b, i)
        out.append(v)
    return (dict(zip(out[::2], out[1::2])) if major == 5 else out), i


def load_quests():
    quests = {}
    with open(os.path.join(ADDONS, "QuestieDB", "QuestieDB_Forever.toc"), encoding="utf-8") as f:
        for line in f:
            m = re.match(r"## X-Quest-(\d+)-(S|12|13|18): ([\w+/=]+)\s*$", line)
            if not m:
                continue
            try:
                v = cbor(base64.b64decode(m[3]))[0]
            except (ValueError, IndexError):
                continue
            q = quests.setdefault(int(m[1]), {})
            if m[2] == "S":
                # A record with keys 1, 2, 3 ... comes as a list
                pairs = v.items() if isinstance(v, dict) else enumerate(v, 1)
                q.update({KEYS[k]: x for k, x in pairs if k in KEYS})
            else:
                q[KEYS[int(m[2])]] = v
    return quests


QUESTS = load_quests()
qdb = read(ADDONS, "Questie", "Database", "QuestieDB.lua")
qlib = read(ADDONS, "Questie", "Modules", "Libs", "QuestieLib.lua")

QUESTIE = r"""
CLASS, CLASSID, RACEMASK, LEVEL, COMPLETE, HIDDEN, PROF = "Druid", 11, 32, 60, {}, {}, {}
function UnitClass() return CLASS, CLASS:upper(), CLASSID end
function UnitLevel() return LEVEL end
LOCALIZED_CLASS_NAMES_MALE = { WARLOCK = "Warlock", DRUID = "Druid" }
C_QuestLog.IsOnQuest = function(q) return QUESTS[q] ~= nil end
C_QuestLog.IsQuestFlaggedCompleted = function(q) return COMPLETE[q] end
Questie = { API = { isReady = true }, db = { char = { complete = COMPLETE }, global = { unavailableQuestsDeterminedByTalking = { X = {} } } } }
local l10n = setmetatable({ GetUILocale = function() return "enUS" end }, { __call = function(_, s) return s end })
local mask = function(m) return function(_, req) return req == 0 or req % (2 * m()) >= m() end end
local checkRace = setmetatable({}, { __index = mask(function() return RACEMASK end) })
local checkClass = setmetatable({}, { __index = mask(function() return 2 ^ (CLASSID - 1) end) })
local ActiveQuests = { GetAll = function() return QUESTS end }
local none = function() return false end
local QuestieQuestBlacklist = { HIDE_ON_MAP = "map", InvasionQuests = {}, WotlkInvasionQuests = {}, AQWarEffortQuests = {} }
local QuestieCorrectionshiddenQuests = HIDDEN
local QuestieEvent = { IsEventQuest = none }
local DailyQuests = { ShouldBeHidden = none }
local Expansions, serverName = { Current = 1, Tbc = 2 }, "X"
local QuestieCompat = { IsSpellKnown = none }
local QuestieReputation = { HasFactionAndReputationLevel = function() return true, true, true, true end }
local QuestieProfessions = {
    HasProfessionAndSkillLevel = function(_, s) return PROF[s[1]] ~= nil, (PROF[s[1]] or 0) >= s[2] end,
    GetProfessionName = function(_, k) return ({ [164] = "Blacksmithing" })[k] or "Prof" .. k end,
}
local _QuestieDB = { CheckAchievementRequirements = function() end }
local QuestieDB = { autoBlacklist = {}, activeChildQuests = {},
    raceKeys = { NONE = 0, ALL_ALLIANCE = 1 + 4 + 8 + 64 + 4294967296, ALL_HORDE = 2 + 16 + 32 + 128 + 8589934592 },
    classKeys = { NONE = 0, ALL_CLASSES = 1535 } }
QuestieDB.QueryQuestSingle = function(id, field) return DATA(id, field) end
QuestieDB.GetNextQuestInChain = function(id) return DATA(id, "nextQuestInChain") end
function QuestieDB:IsPreQuestGroupFulfilled(g) for _, q in ipairs(g) do if not COMPLETE[q] then return false end end return true end
local _FormatClass = function(_, name) return name end
local QuestieLib = {}
--QUESTIE CODE--
MODULES = { QuestieDB = QuestieDB, QuestieLib = QuestieLib, QuestieProfessions = QuestieProfessions }
QuestieLoader = { ImportModule = function(_, n) MODULES[n] = MODULES[n] or { private = {} }; return MODULES[n] end }
""".replace("--QUESTIE CODE--", "\n".join([
    qdb[qdb.index("QuestieDB.DoableStates = {"):qdb.index("\n}", qdb.index("QuestieDB.DoableStates = {")) + 2],
    func(qdb, "function QuestieDB:IsPreQuestSingleFulfilled("),
    func(qdb, "function QuestieDB.IsDoableVerbose("),
    func(qlib, "function QuestieLib:UnpackBinary("),
    func(qlib, "function QuestieLib:GetRaceString("),
    func(qlib, "function QuestieLib:GetClassString("),
]))

HARNESS = r"""
SOUNDS = 0
PlaySound = function() SOUNDS = SOUNDS + 1 end
function EV(...) DuoQuestGuardFrame._OnEvent(DuoQuestGuardFrame, ...) end
function MSG(m) SOUNDS = 0; EV("CHAT_MSG_ADDON", "DQG1", m, "PARTY", "Julie Totem") end
function TEXTS() local b = DuoQuestGuardBanner; return b and b._shown and b.title._text .. " | " .. b.body._text or "" end
function SAID(m) for _, s in ipairs(SENT) do if s == m or s:find(m, 1, true) == 1 then return true end end return false end
"""


def client(setup="", extra=None):
    lua = LuaRuntime()
    lua.execute(STUBS)
    data = {**QUESTS, **(extra or {})}

    def value(qid, field):
        v = data.get(qid, {}).get(field)
        return lua.table_from([lua.table_from(x) if isinstance(x, list) else x for x in v]) if isinstance(v, list) else v
    lua.globals().DATA = value
    lua.execute(QUESTIE)
    lua.execute(HARNESS)
    lua.execute(setup)
    lua.execute("NS = {}")
    for name in ("EscortData.lua", "DuoQuestGuard.lua"):
        lua.globals().SRC = read(DQG, name)
        lua.execute("assert(loadstring(SRC, '=%s'))('DuoQuestGuard', NS)" % name)
    lua.execute("EV('PLAYER_ENTERING_WORLD'); MSG('SY|1|1|10'); SENT = {}")
    return lua


def pickup(lua, qid, title="T", push=0):
    lua.execute("MSG('ACC|%d|%d|%s')" % (qid, push, title))
    return lua.eval("TEXTS()")


TESTS = []


def test(f):
    TESTS.append(f)
    return f


@test
def real_warlock_quest_for_a_druid():
    lua = client()
    text = pickup(lua, 7562, "Morzul Bloodbringer")
    assert text == "Julie picked up a Warlock quest | [Morzul Bloodbringer] — Warlock only, so not for you.", text
    assert lua.eval("SOUNDS") == 0


@test
def same_quest_for_a_warlock():
    lua = client("CLASS, CLASSID, RACEMASK = 'Warlock', 9, 2")
    text = pickup(lua, 7562)
    assert "only" not in text and "NPC" in text, text


@test
def class_quest_is_never_asked_for():
    lua = client(extra={90001: {"requiredClasses": 256}})
    assert "Warlock only" in pickup(lua, 90001, push=1)
    assert not lua.eval("SAID('NEED_SHARE')")


@test
def ordinary_quests_work_as_before():
    lua = client()
    assert "Requesting share from Julie..." in pickup(lua, 90000, push=1)
    assert lua.eval("SAID('NEED_SHARE|90000|T')") and lua.eval("SOUNDS") == 1
    assert "Not shareable; grab it from the NPC!" in pickup(client(), 90000)


@test
def several_classes_race_and_faction():
    text = pickup(client(extra={90001: {"requiredClasses": 16 + 128}}), 90001)
    assert "picked up a quest" in text and "Priest" in text and "Mage" in text and "only" in text, text
    assert "Orc only" in pickup(client(extra={90001: {"requiredRaces": 2}}), 90001)
    assert "Alliance" in pickup(client(extra={90001: {"requiredRaces": 4294967296 + 77}}), 90001)


@test
def level_and_profession():
    lua = client("LEVEL = 55", {90001: {"requiredLevel": 58}})
    assert "You need level 58 for this one." in pickup(lua, 90001, push=1)
    assert not lua.eval("SAID('NEED_SHARE')")
    extra = {90001: {"requiredSkill": [164, 200]}}
    assert "You need Blacksmithing 200" in pickup(client(extra=extra), 90001)
    assert "NPC!" in pickup(client("PROF[164] = 225", extra), 90001)


@test
def missing_prequest_is_named_but_still_asked_for():
    extra = {90001: {"preQuestSingle": [90002]}, 90002: {"name": "First Things"}}
    lua = client(extra=extra)
    text = pickup(lua, 90001, push=1)
    assert "You need to finish [First Things] first" in text and "Requesting share" in text, text
    assert lua.eval("SAID('NEED_SHARE')")
    assert "finish" not in pickup(client("COMPLETE[90002] = true", extra), 90001)


@test
def hidden_by_questie_does_not_hide_the_class():
    assert "Warlock only" in pickup(client("HIDDEN[7562] = true"), 7562)
    assert "NPC!" in pickup(client("HIDDEN[90000] = true"), 90000)


@test
def without_or_before_questie():
    for setup in ("Questie, QuestieLoader = nil, nil", "Questie.API.isReady = false", "MODULES.QuestieDB = {}",
                  "MODULES.QuestieDB.IsDoableVerbose = function() error('x') end"):
        assert "NPC!" in pickup(client(setup), 7562), setup


@test
def partner_tells_about_class_quests_questie_does_not_know():
    lua = client("Questie = nil")
    lua.execute("MSG('CLS|90000|WARLOCK')")
    assert "Warlock only" in pickup(lua, 90000)
    lua = client("CLASS, CLASSID = 'Warlock', 9; Questie = nil")
    lua.execute("MSG('CLS|90000|WARLOCK')")
    assert "NPC!" in pickup(lua, 90000)


@test
def own_class_quest_is_told_to_the_partner():
    log = """LOGQ = { { isHeader = true, title = "%s" }, { questID = 5, title = "Q5" } }
        C_QuestLog.GetNumQuestLogEntries = function() return #LOGQ end
        C_QuestLog.GetInfo = function(i) return LOGQ[i] end"""
    lua = client(log % "Druid")
    lua.execute("EV('QUEST_ACCEPTED', 5)")
    assert lua.eval("SENT[1] == 'CLS|5|DRUID' and SENT[2] == 'ACC|5|0|Q5'")
    lua = client(log % "The Barrens")
    lua.execute("EV('QUEST_ACCEPTED', 5)")
    assert not lua.eval("SAID('CLS')") and lua.eval("SAID('ACC|5|0|Q5')")


@test
def escort_and_quest_item_of_another_class():
    extra = {90001: {"requiredClasses": 256}}
    lua = client(extra=extra)
    lua.execute("MSG('ESC_CHK|90001|T'); MSG('ESC_GO|90001|T'); MSG('QITEM|5|90001|Thing')")
    assert lua.eval("SAID('ESC_RES|90001|DONE')") and lua.eval("TEXTS()") == ""
    lua = client()
    lua.execute("MSG('ESC_CHK|90000|T')")
    assert lua.eval("SAID('ESC_RES|90000|NEED')") and "waiting for you" in lua.eval("TEXTS()")
    lua.execute("MSG('QITEM|5|90000|Thing')")
    assert "keep looting" in lua.eval("TEXTS()")


@test
def diff_names_the_reason():
    lua = client("print = function(s) OUT = (OUT or '') .. s end")
    lua.execute("MSG('SY|1|1|7562'); SlashCmdList.DUOQUESTGUARD('diff')")
    assert "(Warlock only)" in lua.eval("OUT"), lua.eval("OUT")


failed = 0
for t in TESTS:
    try:
        t()
        print("ok  ", t.__name__)
    except Exception as e:
        failed += 1
        print("FAIL", t.__name__, "-", type(e).__name__, str(e)[:400])
print("%d/%d passed" % (len(TESTS) - failed, len(TESTS)))
sys.exit(bool(failed))
