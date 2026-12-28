# Integration contract

D&D Listener integrates with campaign tools (such as DM Grimoire) through two JSON files.
The listener works fully without them; they make it campaign-aware.

## 1. `campaign-context.json` (campaign tool → listener)

Placed at `~/DnD Listener/campaign-context.json` (or imported via the app). All fields
except `version` and `players` are optional; empty arrays are fine.

```json
{
  "version": 1,
  "campaign": "Drakenheim",
  "exportedAt": "2026-11-10T12:00:00Z",
  "dm": "Eduardo",
  "players": [
    { "name": "Henna", "characters": ["Mirelle"] },
    { "name": "Staffan", "characters": ["Brom"], "aliases": ["Stefan"] }
  ],
  "characters": [
    { "name": "Brom", "description": "Dwarf Fighter" }
  ],
  "npcs": [
    { "name": "Old Marta", "aliases": ["Marta"], "description": "scavenger in the Ashen Ward" }
  ],
  "locations": [
    { "name": "Saltcellar Row", "aliases": [] }
  ],
  "items": [
    { "name": "Lantern of Pale Light", "aliases": ["the Lantern"] }
  ],
  "openThreads": [
    { "title": "The Queen's Men patrol", "notes": "someone logged the party's movements" }
  ],
  "vocabulary": ["Dawnmother", "Garmyr"],
  "session": {
    "name": "Session 12",
    "npcs": ["Old Marta"],
    "locations": ["Saltcellar Row"]
  }
}
```

How the listener uses it:

- **ASR vocabulary boosting** — every name becomes a custom-vocabulary term for
  transcription, so fantasy proper nouns transcribe correctly. The term budget is limited
  (≈50 excellent, ≈230 tested), so terms are prioritized: characters and players first,
  then extra vocabulary, then NPCs and locations interleaved in list order, then items.
  Exporters should list the entities most likely to come up (e.g. this session's) first. Boosting runs with dictation-safe
  thresholds (a term must win acoustically AND be a close string match), which cannot fix
  perfect homophones — that's what `aliases` are for: a declared alias ("Christian" for
  Chrystian, "Umj" for Umut) is applied as an exact, deterministic text substitution.
  Each match is replaced by the full name, so an alias must be a whole alternative name:
  "Ricard" as an alias of Rikard Vos would turn "Ricard Vos" into "Rikard Vos Vos". The
  digest resolves partial and misheard names on its own ("Ricard" → Rikard Vos).
- **Attribution repair** — the player↔character map is passed to the repair pass as ground
  truth instead of being inferred from context.
- **Characters** — each player character's `description` (species and class) goes with the
  player↔character map to the digest, so it describes the characters correctly ("a gnome
  druid", not the misheard "gnomon").
- **Extraction reconciliation** — the rosters are given to the digest extraction so
  entities resolve to existing names ("the scavenger" → *Old Marta*) instead of creating
  duplicates; entities not in the roster are marked `"known": false` in the digest.
- **Open threads** — passed to extraction so thread updates reference existing titles.
- **Session cast** — `session` lists the NPCs and locations the DM prepared for the session
  being recorded. The extraction is told to expect them, and a name that fits several
  roster entries resolves to the cast member ("Ludwig" → *Ludwig von Graff*, not another
  Ludwig). Omit it when no session is prepared.

## 2. `session-digest.json` (listener → campaign tool)

Written next to each processed session (`<session>/session.session-digest.json`). See
`Sources/ListenerCore/SessionDigest.swift` for the authoritative model.

```json
{
  "version": 1,
  "sourceTranscript": "session.wav",
  "createdAt": "2026-11-08T09:12:00Z",
  "model": "qwen3:32b",
  "session": "Session 01 - The Road to Drakkenheim",
  "playedOn": "2026-11-07",
  "summary": "3-6 sentence factual summary",
  "events": [{ "who": "Jakarom Brasswell", "what": "…", "evidence": "verbatim transcript quote" }],
  "loot": [{ "item": "Silver locket", "recipient": "Kaelen", "notes": "…", "evidence": "…" }],
  "npcs": [{ "name": "Old Marta", "description": "…", "known": true, "heardAs": ["Old Martha"], "evidence": "…" }],
  "locations": [{ "name": "…", "description": "…", "known": false, "evidence": "…" }],
  "plotThreads": [{ "title": "…", "status": "new|advanced|resolved", "notes": "…", "evidence": "…" }],
  "quotes": [{ "speaker": "Ember Marbleheart", "quote": "…" }],
  "recap": "'Previously on…' text",
  "discarded": ["items removed by the grounding or table checks, for audit"]
}
```

Guarantees the importer can rely on:

- `summary` is one short paragraph per scene, written from notes the model took on each
  part of the transcript while reading it; `recap` is a shorter read-aloud version of it.
- `session` is the campaign context's `session.name` when the digest was written, and
  `playedOn` the local date the session was recorded; each is absent when unknown.
- Every item carried verbatim `evidence` that was verified to occur in the transcript
  (the grounding check); `discarded` lists what failed.
- `quotes` are near-verbatim transcript lines, with stutters and fillers ("uh") removed:
  the model's picks of the most memorable, at most five. `otherQuotes` holds the rest of
  the candidates, so the DM can choose differently.
- `loot` lists each item once ("a healthy horse" and "horse" are one item), and a
  `recipient` names a character, never a group like "the party".
- `who` in `events` and `speaker` in `quotes` name in-game characters: a player character
  (by character name, never the player) or an NPC; never the DM. DM narration, rules talk
  and lines from unrecognised voices are not quotes, and the DM running the table is not
  an event. A quote credited to a player character is checked against who the transcript
  says spoke it, and rules talk ("make a deception check") is never a quote.
- An open thread from the campaign context is never `resolved` by the listener, only
  `advanced`: the DM closes quests in the campaign tool. A new thread that ends in the
  same session is a scene, not a thread, and is listed under `discarded`.
- An open thread from the campaign context comes back only when its evidence is about it,
  and a roster NPC or location only when the transcript names it; the rest are listed
  under `discarded`.
- `who` is absent for scene beats with no single actor ("the bandits are armed"), and an
  event's `what` uses character names, not players'.
- `npcs` never contain the people at the table or the player characters, and `locations`
  are named places, never generic ones ("the table"); the rest are listed under `discarded`.
- An event's `what` and the summary spell names as the roster does: a word that is an
  entity's alias is rewritten to that entity's own spelling ("Dragonhide" → Drakkenheim).
- `heardAs` lists the other spellings the transcript used for an NPC or location that was
  resolved to a roster name ("Ricard" → Rikard Vos), when a campaign context was supplied.
- `known` is only present when a campaign context was supplied: `true` means the name
  matched the roster, `false` proposes a new entity.

Importer expectations (Grimoire side):

- Treat the digest as *proposals*: show a review step, don't silently write the wiki.
- Match `known: true` entities to existing pages by name/alias; create stubs for
  `known: false` ones on approval.
- Offer `heardAs` names as new aliases of the entity, so the next export corrects them at
  transcription time.
- A session page should keep `summary`, `events`, `loot`, `quotes`, and `recap`; thread
  updates append to existing thread pages. Name and date it from `session` and
  `playedOn` when present.
