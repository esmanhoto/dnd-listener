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
  "vocabulary": ["Dawnmother", "Garmyr"]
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
- **Attribution repair** — the player↔character map is passed to the repair pass as ground
  truth instead of being inferred from context.
- **Extraction reconciliation** — the rosters are given to the digest extraction so
  entities resolve to existing names ("the scavenger" → *Old Marta*) instead of creating
  duplicates; entities not in the roster are marked `"known": false` in the digest.
- **Open threads** — passed to extraction so thread updates reference existing titles.

## 2. `session-digest.json` (listener → campaign tool)

Written next to each processed session (`<session>/session.session-digest.json`). See
`Sources/ListenerCore/SessionDigest.swift` for the authoritative model.

```json
{
  "version": 1,
  "sourceTranscript": "session.wav",
  "createdAt": "2026-11-08T09:12:00Z",
  "model": "qwen3:32b",
  "summary": "3-6 sentence factual summary",
  "events": [{ "who": "Staffan", "what": "…", "evidence": "verbatim transcript quote" }],
  "loot": [{ "item": "Silver locket", "recipient": "Kaelen", "notes": "…", "evidence": "…" }],
  "npcs": [{ "name": "Old Marta", "description": "…", "known": true, "evidence": "…" }],
  "locations": [{ "name": "…", "description": "…", "known": false, "evidence": "…" }],
  "plotThreads": [{ "title": "…", "status": "new|advanced|resolved", "notes": "…", "evidence": "…" }],
  "quotes": [{ "speaker": "Henna", "quote": "…" }],
  "recap": "'Previously on…' text",
  "discarded": ["items removed by the grounding check, for audit"]
}
```

Guarantees the importer can rely on:

- Every item carried verbatim `evidence` that was verified to occur in the transcript
  (the grounding check); `discarded` lists what failed.
- `quotes` are near-verbatim transcript lines.
- Speaker names in `events`/`quotes` are real table-player names (post repair pass), not
  cluster ids, whenever voiceprints were enrolled.
- `known` is only present when a campaign context was supplied: `true` means the name
  matched the roster, `false` proposes a new entity.

Importer expectations (Grimoire side):

- Treat the digest as *proposals*: show a review step, don't silently write the wiki.
- Match `known: true` entities to existing pages by name/alias; create stubs for
  `known: false` ones on approval.
- A session page should keep `summary`, `events`, `loot`, `quotes`, and `recap`; thread
  updates append to existing thread pages.
