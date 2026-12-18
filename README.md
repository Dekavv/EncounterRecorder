# EncounterRecorder

A World of Warcraft **3.3.5a** (Wrath of the Lich King) addon for **testing encounters**. Press record, play the fight,
stop, and you get a full log of everything that happened plus a per-ability summary of what every NPC did and how often.

It was made to check that boss encounters on private servers work as they should: phase timers, ability IDs, cooldowns,
number of targets, stacks, boss yells and emotes. Paste the result into a bug report or compare it with a guide.

![Summary](screenshots/summary.png)

## Features

- **Manual recording**: left-click the minimap button to start, left-click again to stop. A movable `REC mm:ss` timer
  stays on screen while recording.
- **Visual summary** of every NPC ability, grouped by NPC (name and creature entry):
  - spell icon, name and spell ID (hover for the spell tooltip and the list of targets)
  - number of uses, first use, average interval with min and max
  - unique targets and targets per use, highest stack count
- **Full colored log** with real time and time since the start of the recording: casts, damage, misses and absorbs,
  heals, auras applied/removed/refreshed with stacks, summons, interrupts, dispels, deaths.
  NPCs are shown as `Name(entry:guid)` and spells as `Name[id]`.
- **NPC texts**: yells, says, emotes, boss emotes and whispers with time, type, NPC and message.
- **Boss and target health** every 5 %, world state changes (for example the attempts counter), zone changes,
  instance difficulty.
- **Raw text** view of the summary and the log to copy with Ctrl+A / Ctrl+C.
- **History** of the last 30 recordings: view or delete each one.
- **Settings**: English or Spanish interface (saved), optional automatic recording on entering/leaving combat,
  optional melee swing logging, show or hide the minimap button, delete all recordings, color legend.

## Installation

1. Download `EncounterRecorder-x.y.z.zip` from the [latest release](../../releases/latest).
2. Extract it into `World of Warcraft\Interface\AddOns\` so you get `Interface\AddOns\EncounterRecorder\EncounterRecorder.toc`.
3. Start the game (or type `/reload`) and check that EncounterRecorder is enabled in the AddOns list.

## Usage

| Action | What it does |
|---|---|
| Left-click minimap button | Start / stop recording |
| Right-click minimap button | Open / close the window |
| Drag minimap button | Move it around the minimap |
| Drag the `REC` timer | Move the timer |

Typical test:

1. Stand next to the encounter and left-click the minimap button.
2. Play the fight. Type `/er mark <text>` to leave a note in the log at any moment (for example `/er mark 2nd phase`).
3. Left-click the button again to stop.
4. Right-click to open the window: **Summary** (visual), **Log** (300 lines per page, `<` `>` to browse),
   **History** and **Settings**.
5. To share the data: press **Raw text**, then Ctrl+A and Ctrl+C. Recordings are also saved in
   `WTF\Account\<ACCOUNT>\SavedVariables\EncounterRecorder.lua` after `/reload` or logout.

### Slash commands

```
/er                 open the window (summary)
/er start | stop    start or stop recording
/er toggle          start or stop recording
/er mark <text>     add a note to the log
/er log | history | settings
/er status          recording state and number of saved recordings
/er lang en | es    interface language
```

## Screenshots

| | |
|---|---|
| Recording timer and minimap button<br>![Recording](screenshots/recording.png) | Spell tooltip in the summary<br>![Tooltip](screenshots/summary-tooltip.png) |
| Colored log<br>![Log](screenshots/log.png) | Raw text to copy<br>![Raw text](screenshots/raw-text.png) |
| History<br>![History](screenshots/history.png) | Settings and color legend<br>![Settings](screenshots/settings.png) |

## Notes

- Only creatures (not players) are counted in the summary. Uses of an ability are grouped: events less than 1.5 s
  apart, or a cast start and its effect within 10 s, count as one use.
- The combat log only reaches about 50 yards; stay close to the fight.
- Client 3.3.5a only (Interface 30300).

## License

[MIT](LICENSE)
