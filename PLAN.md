# D&D Listener — Implementation Plan

A macOS menu-bar app that records tabletop D&D sessions, produces a speaker-attributed
transcript fully on-device, and extracts a structured session digest (player actions, loot,
NPCs, plot threads) that DM Grimoire can import. Open source; single-machine, local-only
processing by design.

## 1. Target machine and what to expect from it

Everything below was validated against the actual dev/production machine:

| | |
|---|---|
| Machine | MacBook Pro, Apple M4 Pro, 14 cores, 48 GB RAM |
| OS | macOS 26.7.2 (Tahoe) |
| Toolchain | Swift 6.3.3 — **Command Line Tools only, no Xcode installed** |
| Local LLM | Ollama with `qwen3:32b` (20 GB) and `qwen3:8b` already pulled |
| Disk | 626 GB free |

FluidAudio publishes its benchmarks on this exact configuration (M4 Pro, 48 GB, macOS 26),
so the published throughput numbers transfer directly:

- ASR (Parakeet TDT v3): ~210x realtime → a 4-hour session transcribes in **~70 seconds**
- Offline diarization: 122x (default) / 65x (max accuracy) → **~2–4 minutes** for 4 hours
- ASR with custom-vocabulary boosting: ~63x → **~4 minutes**
- LLM extraction (qwen3:32b, map-reduce over ~50k transcript tokens): the slow stage,
  estimated **20–40 minutes**

So "leave it processing after dinner" is comfortably met — the realistic total is well under
an hour, not the 1–3 hours budgeted. Caveat: FluidAudio's RTFx figures are not measured on
4-hour files; peak memory on very long files is undocumented. Milestone 0 includes a real
4-hour-file test.

Audio storage: 16 kHz mono 16-bit WAV ≈ 115 MB/hour → ~460 MB per session. Negligible.

## 2. Pipeline architecture

```
RECORD (live, dumb and crash-safe)
  mic → AVAudioEngine tap → 16 kHz mono WAV chunks flushed every ~5 min
       └ optional: timestamped bookmarks ("mark that") via menu-bar click/hotkey

PROCESS (on demand, after the session — "Process now" button)
  1. ASR            FluidAudio Parakeet TDT → timestamped words
                    + custom-vocabulary boost from campaign-context.json proper nouns
  2. Diarization    FluidAudio OfflineDiarizerManager → anonymous speaker segments
                    + 256-dim speaker embedding per segment (exported to JSON)
  3. Speaker ID     cosine-match segment embeddings against stored voiceprints
                    → player names; unmatched clusters → review queue / DM fallback
  4. LLM repair     qwen3 pass: fix low-confidence attributions using dialogue context
  5. LLM extract    qwen3 map-reduce: chunks → per-chunk structured extraction → merge
                    → session-digest.json
  6. Recap          one more LLM call → "previously on…" paragraph + best quotes

OUTPUT
  session folder:  audio chunks, transcript.json, session-digest.json, recap.md
  Grimoire:        imports session-digest.json; exports campaign-context.json to us
```

## 3. Technology choices and alternatives considered

### App shell: SwiftUI `MenuBarExtra` — chosen

Native, tiny, and the recorder must be rock-solid for 4 hours; keeping it a thin AVFoundation
wrapper with no web runtime is the safest path. Mac-only is an accepted constraint.

- *Electron / Tauri (how Granola, Meetily do it)* — rejected: cross-platform is a non-goal,
  and native audio + CoreML access is simpler from Swift.
- *Python app* — rejected: fine for pipelines, bad for an always-running menu-bar recorder.

**Toolchain note:** no Xcode is installed, only Command Line Tools. `swift build` works for
all of this (AppKit/SwiftUI/CoreML are in the CLT SDK). Structure: a SwiftPM package with a
core library, a CLI target (used for milestone 0 and for scriptability), and the menu-bar app
target. The .app bundle is assembled by a small script (Info.plist with
`NSMicrophoneUsageDescription` + `LSUIElement`, ad-hoc codesign). Installing Xcode becomes
necessary only for notarized distribution later; not a blocker for anything in this plan.

### Recording: AVAudioEngine → chunked WAV — chosen

Input tap on the default input device, converted to 16 kHz mono (what every model in the
pipeline consumes), written as a new WAV chunk every ~5 minutes. A crash, battery death, or
force-quit loses at most the current chunk's tail; previous chunks are complete, valid files.
Chunk boundaries also give natural units for incremental processing later.

- *AVAudioRecorder* — rejected: less control over chunk rotation and format conversion.
- *ScreenCaptureKit system audio* — not needed: sessions are in-person, mic-only. Revisit
  only if remote players ever join via VoIP.
- *Record hi-fi + downsample later* — rejected for v1: 16 kHz is what the models want and
  archival fidelity isn't a goal. Can add an optional AAC archive track later.

### ASR: FluidAudio (Parakeet TDT) — chosen

FluidAudio ≥ 0.17.7, Apache-2.0, SwiftPM:
`.package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.7")`.
CoreML models run on the Neural Engine; models auto-download on first run.

- Model: **Parakeet TDT v3** (0.6B, 25 European languages incl. English and Portuguese,
  auto-detects) or **Parakeet Ultra** (post-trained v3, same languages; docs recommend it
  for new integrations). Decide empirically in M0 by running both on real table audio.
  ⚠️ **Open question: session language.** If sessions are (or mix) Portuguese, v3/Ultra
  cover it, but the custom-vocabulary CTC spotter models may be English-only — verify in M0.
- Long files: `SlidingWindowAsrManager` chunks (~15 s windows) and stitches automatically.
- **Custom vocabulary** (a headline feature for us): CTC keyword spotting,
  `transcribe(audio, customVocabulary:)`, 1–50 terms "excellent", up to ~230 tested, with
  alias support ("Velka" → canonical "Veska"). Campaign proper nouns from
  `campaign-context.json` go straight in here. This is the main reason FluidAudio beats the
  alternatives for this project.

Alternatives considered:

- *WhisperKit + SpeakerKit (Argmax, MIT)* — the credible runner-up: open-source diarization
  (same pyannote community-1 model) and incremental long-file loading. But real-time speaker
  features and custom vocabulary sit in its **paid Pro SDK**, and we want vocab boosting in
  the open path. Kept as fallback if FluidAudio disappoints.
- *Apple SpeechAnalyzer (macOS 26 native)* — on-device, built for long-form audio, zero
  dependencies… but **no diarization** and no custom vocabulary. Worth a side-by-side WER
  test in M0 since it's nearly free to try; could serve as a second-opinion ASR.
- *whisper.cpp* — rejected: diarization is experimental "tinydiarize" (speaker-turn flags
  only, English-only model); would still need a separate diarizer.
- *WhisperX / Python* — rejected per earlier decision: same underlying pyannote models as
  FluidAudio, but a PyTorch stack that's slow on Mac and a second runtime to ship.

### Diarization + speaker identity: FluidAudio offline pipeline + our own matching — chosen

- `OfflineDiarizerManager` (pyannote **speaker-diarization-community-1**: powerset
  segmentation + WeSpeaker embeddings + VBx clustering). Memory-mapped streaming for large
  files: `try await manager.process(URL(...))` → segments with `speakerId`, start/end.
  Documented DER ≈ 15% on VoxConverse at default settings; use max-accuracy config
  (step ratio 0.1) since we have throughput to burn.
- Embeddings: 256-dim L2-normalized per segment, exportable via the offline config's
  `export.embeddingsPath`. Cosine similarity is then a plain dot product.
- **We do speaker identification ourselves.** FluidAudio's `SpeakerManager` (enrollment API)
  is documented for the *streaming* pipeline only; the offline pipeline uses VBx clustering.
  So: diarize → get cluster embeddings → cosine-match against our voiceprint store.
  This is deliberate, not a workaround — we need richer semantics than SpeakerManager has:

  **Voiceprint model:** a *player* owns N *voiceprints* ("Pedro — table voice",
  "Pedro — as Kaelen", "DM — Borin the dwarf"). A cluster is attributed to the player owning
  the best-matching voiceprint above a threshold (guide from FluidAudio docs: cosine distance
  < 0.3 same speaker, > 0.7 different; tune on real data). Transcript records both player
  *and* which voice ("Pedro (as Kaelen)").

  **Closed-world DM fallback:** at a 5-person table, clusters matching no enrolled voiceprint
  are attributed to the DM (whoever does voices accumulates unmatched clusters). Surfaced in
  the review UI rather than silently applied.

  **Enrollment from real sessions, not a setup chore:** a review screen lists unmatched
  clusters with a playable audio snippet; assigning one to a player saves its embedding as a
  new voiceprint. Session 1 bootstraps the whole table; accuracy compounds every session.

- *pyannoteAI cloud enrollment API* — rejected: local-only is a core constraint.
- *Sortformer / LS-EEND streaming diarizers* — rejected: streaming is 10–15% worse DER and
  we have no real-time requirement. Batch after the session, always.

### LLM layer: Ollama (`qwen3:32b`) via OpenAI-compatible local endpoint — chosen

Already installed and known to run on this machine (20 GB model in 48 GB RAM). All calls go
to a configurable base URL (default `http://localhost:11434/v1`), so LM Studio / llama.cpp /
MLX work identically and other users of the open-source app aren't tied to Ollama. No cloud,
no BYO keys.

- **Structured output everywhere:** Ollama supports JSON-schema-constrained generation
  (`format` parameter). Every extraction call gets a schema; no freeform-JSON parsing.
- **Map-reduce extraction:** never feed 50k tokens at once. Split the attributed transcript
  into chunks of about 8k characters (~2k tokens; the model writes only a handful of events
  per call whatever the chunk size, so smaller chunks keep more of the session), extract
  `{actions, loot, npcs, threads, quotes}` per chunk, then merge the chunks in code:
  names resolve to the one roster entry whose words they sound like ("Marlowe" → Eren
  Marlowe, "Ricard" → Rikard Vos; ties go to the entry the session names elsewhere), same
  names are combined, and a thread keeps its furthest status. Actions and lines are credited
  to characters, never the DM: the DM running the table, DM narration quotes and roster
  threads whose evidence is not about them are dropped into `discarded`. The model is
  only asked for small bounded outputs on top: quote picks by index, the summary and the
  recap. Asking it to re-emit every item in one merge call made the output grow with
  session length and loop past the timeout on a 3-hour session; asking it to group
  duplicates merged distinct NPCs, so misheard names belong in the roster's `aliases`.
  Every call carries a `num_predict` cap; an extraction that hits it is retried as two
  halves.
- **Attribution repair pass:** input = transcript with per-segment attribution confidence;
  the model may relabel **only low-confidence segments**, anchored by high-confidence ones
  and dialogue cues ("Nareth, what do you do?"). Hard constraint in the prompt + schema
  (output references segment IDs; app applies only permitted relabels).
- **Hallucination guard (core trust property — nothing enters the digest uncited):**
  every extracted item's schema REQUIRES an `evidence` field holding a verbatim transcript
  quote, and a deterministic Swift check (`Grounding`) verifies that evidence actually
  occurs in the transcript (token-overlap ≥ 0.7; quotes held to near-verbatim ≥ 0.85).
  Failing items are dropped and listed under `discarded` in the digest for audit; the merge
  runs in code, so evidence passes through unchanged; the recap is generated only from the
  verified digest. The guard runs in code,
  not in the model — prompt instructions alone are not trusted. Known gap: the free-prose
  recap and summary can't be token-checked without false positives; they rely on tightened
  prompts, lower temperature, and the fact that their only input is the verified digest.
- **Qwen3 thinking mode:** qwen3 emits `<think>` blocks by default. For extraction calls,
  disable (`/no_think` or `think: false`) — structured extraction doesn't need it and it
  roughly doubles latency. Possibly keep thinking on for the merge/dedup pass. Measure in M3.
- `qwen3:8b` is available for cheap passes (chunk boundary detection, quote picking) if 32b
  proves slow; benchmark before adding complexity.

### Storage: plain files, directory per session — chosen

```
~/DnD Listener/
  voiceprints.json              # players → named voiceprints (256-dim arrays)
  campaign-context.json         # imported from Grimoire (optional)
  sessions/2026-11-15/
    audio/chunk-000.wav …
    bookmarks.json
    transcript.json             # attributed segments + confidence + voice used
    session-digest.json         # the Grimoire-importable artifact
    recap.md
```

Human-inspectable, trivially syncable/backed up, no schema migrations for v1. SQLite (GRDB)
only if/when search across many sessions demands it.

### Grimoire integration: two JSON contracts, listener stays standalone

- **In — `campaign-context.json`** (exported by Grimoire): player/character names, NPC
  roster, locations, open plot threads, item names. Used twice: as the ASR custom-vocabulary
  term list (with aliases), and in extraction prompts so entities reconcile against the
  existing wiki instead of duplicating ("the dwarf from the mines" → existing NPC *Borin*;
  genuinely new entities flagged as proposed pages).
- **Out — `session-digest.json`**: date, attendees, summary, player actions, loot (item ↔
  recipient), NPCs met (matched wiki id or `new: true`), plot-thread updates, locations,
  quotes, recap text, open questions. Grimoire gets an import flow for it.

The listener must remain fully useful without Grimoire (record → attributed transcript →
digest), since that's the standalone open-source product.

## 4. Milestones

- **M0 — pipeline proof (CLI, no UI):** SwiftPM package builds with FluidAudio; `dndl
  process <file.wav>` runs ASR + offline diarization + embedding export and writes
  `transcript.json` with anonymous speakers. Test on a real recording, incl. one 4-hour file
  (memory check). Side-by-side: TDT v3 vs Ultra vs SpeechAnalyzer on the same clip; verify
  custom-vocab language support. **Exit: readable diarized transcript of real table audio.**
- **M1 — recorder:** menu-bar app; start/stop; chunked crash-safe WAV; session folders;
  bookmark button; "Process now" invokes the M0 pipeline in-process.
- **M2 — speaker identity:** voiceprint store; cosine matching; closed-world DM fallback;
  review window (play snippet → assign player/voice → saves voiceprint).
- **M3 — LLM passes:** Ollama client; attribution repair; map-reduce extraction;
  digest + recap + quotes. Prompt/schema iteration on real transcripts.
- **M4 — Grimoire loop:** context export in Grimoire; vocab boosting + reconciliation wired;
  digest import in Grimoire.
- **M5 — polish:** global hotkey for bookmarks, input-level meter, processing progress,
  settings (LLM endpoint, model pick), .app packaging script, README, license, screenshots.

## 5. Risks and open questions

1. **Crosstalk** — the known hard one. Single mixed mic signal; overlapping speech degrades
   both ASR and diarization. Strategy: measure on session 1, then (a) better mic placement /
   a USB conference mic, (b) accept ~90% attribution + LLM repair. Not solvable in software.
2. **Session language** — if gameplay is in Portuguese or mixed PT/EN: TDT v3/Ultra handle
   pt, but custom-vocab CTC models must be verified for non-English. Check in M0. *(Also
   affects extraction prompts — qwen3 is fine in pt.)*
3. **Long-file memory** — FluidAudio's RTFx benchmarks aren't from 4-hour files. M0 tests
   one; fallback is per-chunk processing with embedding-based cluster stitching (chunked
   recording already gives us the seams).
4. **Model licenses (pre-release checklist)** — FluidAudio SDK is Apache-2.0; Parakeet TDT
   is CC-BY-4.0 (attribution required — fine for a monetized open-source app); pyannote
   community-1 reported CC-BY-4.0. **Verify on the HuggingFace cards before first public
   release:** FluidInference/parakeet-tdt-0.6b-v3-coreml, speaker-diarization-coreml
   (PROVENANCE.md maps artifacts upstream), silero-vad-coreml, WeSpeaker upstream.
5. **DM voices splitting clusters** — expected, by design; mitigated by multi-voiceprint
   players + closed-world fallback + review UI. Risk is only if a DM character voice
   *collides with a player's* voiceprint; threshold tuning + review UI cover it.
6. **No Xcode** — `swift build` suffices for development; .app assembly is scripted. Revisit
   only for notarized distribution.
7. **FluidAudio embedding-export API surface** — `export.embeddingsPath` is documented, but
   confirm the exact shape (per-segment vs per-cluster) against the source in M0.
8. **Qwen3:32b throughput** — estimate 20–40 min for full extraction. If worse: smaller
   chunks, `qwen3:8b` for map stage + 32b for merge, or prompt trimming. Measure in M3.

## 6. Findings log

**2026-11-10 — M0 smoke tests.** TTS two-voice dialogue: 5/5 segments attributed correctly,
127x realtime ASR. Real-mic single-person two-voice test (2 min): transcription near-perfect
except player names (vocabulary boosting's job); auto-diarization correctly merged both
voices into one speaker — same-person voices measure cosine distance ~0.26, inside the <0.3
"same speaker" range, while different people typically measure 0.7–0.9. Forced 2-speaker
clustering split exactly at the voice change. Consequences: (a) closed-world DM attribution
is safe — DM character voices cluster with or near the DM; (b) "(as character)" voice
tagging cannot rely on clustering alone — use per-segment embeddings + the LLM context pass,
treat as best-effort; (c) at real sessions pass min-speakers = table size.

## 7. Decision log

| Decision | Choice | Rejected |
|---|---|---|
| Platform | Native Swift, macOS-only | Electron, Tauri, Python |
| Processing model | Batch after session, on demand | Real-time/streaming |
| ASR + diarization | FluidAudio (Parakeet TDT + pyannote community-1 offline) | WhisperKit Pro, whisper.cpp, WhisperX, SpeechAnalyzer (no diarization), cloud APIs |
| Speaker ID | Own voiceprint store, multi-voice per player, cosine matching | FluidAudio SpeakerManager (streaming-only), pyannoteAI cloud |
| Summarization | Local LLM via OpenAI-compatible endpoint; qwen3:32b default | Cloud LLM APIs, BYO keys |
| Storage | Files + JSON, dir per session | SQLite (deferred) |
| Grimoire coupling | Two JSON contracts; listener standalone | Shared codebase/monorepo |
