-- Known Classic & WoW: Forever Escort Quest IDs + smart text heuristics + auto-learned escorts.

local _, ns = ...

ns.ESCORT_QUESTS = {
    -- Starting / Low-level
    [155]  = "The Defias Traitor",
    [219]  = "Corporal Keeshan",
    [435]  = "Escorting Erland",
    [665]  = "Sunken Treasure",
    [858]  = "Ignition / Wizzlecrank's Shredder",
    [863]  = "The Escape (Wizzlecrank)",
    [898]  = "Free From the Hold (Gilthares Firebough)",
    [976]  = "Supplies to Auberdine",
    [994]  = "Escape Through Force",
    [995]  = "Escape Through Stealth",
    [1090] = "Gerenzo's Orders",
    [1144] = "Willix the Importer",
    [1222] = "Stinky's Escape",
    [1270] = "Stinky's Escape (Horde)",
    [1273] = "Questioning Reethe",
    [1324] = "The Missing Diplomat",
    [1393] = "Galen's Escape",
    [1440] = "Return to Vahlarriel",
    [1560] = "Tooga's Quest",
    [1651] = "The Tome of Valor",
    [1719] = "The Affray",
    [1860] = "Speak with Jennea",
    -- Mid-level (30-50)
    [731]  = "The Absent Minded Prospector",
    [945]  = "Therylune's Escape",
    [2078] = "Gyromast's Revenge",
    -- New in Forever
    [98430] = "The Longwalkers",
    [99123] = "Lost in the Shadows",
    [99144] = "Seeking Refuge",
    [2742] = "Rin'ji is Trapped!",
    [2767] = "Rescue OOX-22/FE!",
    [2845] = "Wandering Shay",
    [2904] = "A Fine Mess",
    [3367] = "Suntara Stones",
    [3382] = "A Crew Under Fire",
    [3525] = "Extinguishing the Idol",
    [3526] = "Goblin Engineering",
    [3982] = "What Is Going On?",
    [4121] = "Precarious Predicament",
    [4245] = "Chasing A-Me 01",
    [4261] = "Ancient Spirit",
    [4322] = "Jail Break!",
    [4491] = "A Little Help From My Friends (Ringo)",
    [4770] = "Homeward Bound",
    [4901] = "Guardians of the Altar",
    [4904] = "Free at Last (Lakota Windsong)",
    [4966] = "Protect Kanati Greycloud",
    [5203] = "Rescue From Jaedenar",
    [5321] = "The Sleeper Has Awakened",
    [5713] = "One Shot. One Kill.",
    [5821] = "Bodyguard for Hire",
    [5943] = "Gizelton Caravan",
    [5944] = "In Dreams",
    [6132] = "Get Me Out of Here!",
    [6402] = "Stormwind Rendezvous",
    [6403] = "The Great Masquerade",
    [6482] = "Freedom to Ruul",
    [6523] = "Protect Kaya",
    [6544] = "Torek's Assault",
    -- OOX Chickens & High-level
    [648]  = "Rescue OOX-17/TN!",
    [836]  = "Rescue OOX-09/HL!",
    [6624] = "Triage",
    [6641] = "Vorsha the Lasher",
    [7046] = "The Scepter of Celebras",
    [7637] = "Emphasis on Sacrifice",
    [8151] = "The Hunter's Charm",
    [8284] = "The Twilight Mystery",
}

-- Heuristic patterns for newly added WoW: Forever escort quests not yet in the ID list
ns.ESCORT_PATTERNS = {
    "escort ",
    "escorting ",
    "accompany ",
    "follow me",
    "lead me ",
    "lead the way",
    "keep me safe",
    "protect me",
    "get me out of here",
    "rescue oox",
    "help me escape",
    "aid me in escaping",
    "guide me ",
    "watch my back",
}

-- "Help Bareth Dawnstone escape Crusader's Outpost": the objective says it plainer than the story does
ns.ESCORT_OBJECTIVES = { "^help [%a' %-]+ escape", "^help [%a' %-]+ to safety", "^get [%a' %-]+ to safety", "^lead [%a' %-]+ to safety" }

function ns.LearnEscortTitle(title)
    if type(title) ~= "string" or title == "" then return end
    DuoQuestGuardDB = DuoQuestGuardDB or {}
    DuoQuestGuardDB.learnedEscortTitles = DuoQuestGuardDB.learnedEscortTitles or {}
    DuoQuestGuardDB.learnedEscortTitles[title:lower()] = true
end

function ns.IsEscortQuest(questID, title, questText, objective)
    if questID and questID > 0 and ns.ESCORT_QUESTS[questID] then
        return true, "known-id"
    end
    if DuoQuestGuardDB then
        if DuoQuestGuardDB.customEscorts and questID and questID > 0 and DuoQuestGuardDB.customEscorts[questID] then
            return true, "custom-id"
        end
        if DuoQuestGuardDB.learnedEscortTitles and type(title) == "string" and title ~= "" then
            if DuoQuestGuardDB.learnedEscortTitles[title:lower()] then
                return true, "learned-title"
            end
        end
    end
    local hay = ((title or "") .. " " .. (questText or "")):lower()
    if hay ~= "" then
        for _, pat in ipairs(ns.ESCORT_PATTERNS) do
            if hay:find(pat, 1, true) then
                return true, "text-match"
            end
        end
    end
    if type(objective) == "string" then
        local text = objective:lower():match("^%s*(.*)$")
        for _, pat in ipairs(ns.ESCORT_OBJECTIVES) do if text:find(pat) then return true, "objective" end end
        for _, pat in ipairs(ns.ESCORT_PATTERNS) do if text:find(pat, 1, true) then return true, "objective" end end
    end
    return false, nil
end
