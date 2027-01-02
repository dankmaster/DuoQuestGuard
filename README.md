# DuoQuestGuard

**DuoQuestGuard** is a lightweight, 100% ToS-safe, silent party quest-sync and **Escort Quest Guard** addon for **World of Warcraft: Forever** (`_forever_`, Interface `16001`).

Built for duos and small groups who never want to accidentally start an escort quest while their partner is out of range, miss an escort popup, or forget to share a quest.

---

## Features

1. **Escort-Guard (Before Anyone Clicks Accept):**
   - Recognizes 60+ Classic & WoW: Forever escort quests by ID **plus** smart text heuristics for newly added Forever escort quests (and custom IDs via `/dqg escort <questID>`).
   - When you open an escort quest at an NPC while in a party, it checks if your partner is **within range**, **alive**, and **out of combat**:
     - **Red warning banner + sound** if your partner is too far / dead / in combat.
     - **Green ready banner** if everyone is right next to you.
     - Simultaneously sends a silent ping to your partner's screen telling them to get close before you click Accept.
   - **In the quest window (DialogueUI):** a small scroll under the quest says how it stands for each party member: needs it, already has it, has done it, cannot take it, or is not finished yet when you hand in. It uses their DuoQuestGuard, Questie's party data and the game's own quest check.

2. **Escort-Popup Alarm (`QUEST_ACCEPT_CONFIRM`):**
   - When your partner starts an escort quest, displays a prominent **gold alarm banner + sound** so you never miss WoW's small default escort accept popup.
3. **Silent Real-Time Duo Quest-Sync:**
   - Silently syncs active quest IDs between party members using WoW's official hidden addon channel (`C_ChatInfo.SendAddonMessage` on `PARTY`).
   - When your partner picks up a quest you don't have (and haven't already completed), shows a clean notification — and offers the picker a **1-click "Share Quest"** button for shareable quests.
   - With **Questie** installed it knows when a quest is not for you: a class, race or faction quest only gives a short silent note ("Warlock only, so not for you"), and a missing level, profession or earlier quest is named instead of asking for a share that cannot work. Class quests are also recognized without Questie when your partner runs 1.9.0 or later.
   - **Craftsman's Writs:** when your partner gets a writ, the banner says what it asks for instead of telling you to keep looting. With **WritMaster** installed it also names the customer and zone, and whether you have or can make the item. Several writs at once share one banner.
4. **RestedXP (`RXPGuides`) Safety Bridge & 100% Addon Compatibility:**
   - **RestedXP Escort Protection:** Automatically detects `RXPGuides` at runtime (without modifying a single file inside `RXPGuides/`, so it **survives 100% of RestedXP app and guide updates**). If RestedXP tries to auto-accept an escort quest while your partner is out of range, dead, or in combat, DuoQuestGuard cleanly pauses RestedXP's auto-accept for that escort quest only and alerts you!
   - **Zero chat spam** — uses hidden addon messages only (never prints to `/party` or `/say`).
   - **Zero taint / zero frame conflicts** — fully compatible with `DialogueUI`, `Leatrix Plus`, `Questie`, `ForeverQuests`, and `RXPGuides`.
   - **Zero automation / zero `OnUpdate` loops** — 100% official WoW APIs, all actions (like clicking Share) are manual user clicks.

---

## Installation

1. Download **`DuoQuestGuard.zip`** from the [Latest Release](https://github.com/dankmaster/DuoQuestGuard/releases/latest).
2. Extract it into your WoW: Forever AddOns folder so you have:
   ```text
   <WoW Folder>/_forever_/Interface/AddOns/DuoQuestGuard/DuoQuestGuard.toc
   <WoW Folder>/_forever_/Interface/AddOns/DuoQuestGuard/EscortData.lua
   <WoW Folder>/_forever_/Interface/AddOns/DuoQuestGuard/DuoQuestGuard.lua
   ```
3. Restart WoW: Forever once and enable **DuoQuestGuard** in the AddOns menu. Both players in the duo should install it for full two-way sync (though Escort-Guard and `QUEST_ACCEPT_CONFIRM` alarms also work even if only one player has it!).

---

## Slash Commands

Aliases: `/dqg` or `/duoguard`

| Command | Description |
|---|---|
| `/dqg` | Show status & connected party peers running DuoQuestGuard |
| `/dqg config` (or `/dqg options`) | Open the in-game Settings UI (toggle Escort-Guard, RestedXP Bridge, Popup Alarm, Duo Sync, Share Prompt, Sound, and reset banner position) |
| `/dqg diff` | Show shared quests, quests only you have (with shareable flag), and quests only your partner has (noting ones you already completed) |
| `/dqg sync now` | Force an immediate silent chunked quest sync with your party |
| `/dqg test` | Preview the alert banner (drag it anywhere on screen — position is saved automatically) |
| `/dqg escort <questID>` | Add or remove a custom quest ID to the Escort-Guard list |

## License

MIT — see [LICENSE](LICENSE).
