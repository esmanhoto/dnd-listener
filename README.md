# D&D Listener

A macOS menu-bar app that records tabletop RPG sessions and turns them — fully on-device —
into speaker-attributed transcripts and structured session digests (player actions, loot,
NPCs met, plot threads, quotes, a "previously on…" recap).

No cloud. No accounts. Your table's audio never leaves your machine.

| Session digest | Voice review & enrollment |
|---|---|
| ![Session digest view](docs/screenshots/sessions.png) | ![Voice review window](docs/screenshots/voices.png) |

*(Screenshots show an invented demo campaign.)*

## How it works

```
record (menu bar, crash-safe 5-min chunks, "mark moment" bookmarks)
  → transcribe        FluidAudio / Parakeet TDT on the Neural Engine
  → boost vocabulary  campaign names via CTC keyword spotting + declared aliases
  → diarize           pyannote community-1 (CoreML)
  → identify          voiceprints: players own many voices — character voices
                      map back to their player; unmatched voices fall back to the DM
  → repair            a local LLM fixes misattributed lines from dialogue context,
                      constrained by evidence checks and a change cap
  → digest            map-reduce extraction with a hallucination guard: every item
                      must cite verbatim transcript evidence or it is discarded
```

The LLM steps run against any OpenAI-style local endpoint (Ollama, LM Studio…) —
default `http://localhost:11434` with `qwen3:32b`.

## The app

Build and install:

```sh
Scripts/make-app.sh          # builds dist/DnD Listener.app (no Xcode needed)
open "dist/DnD Listener.app"
```

A dice icon appears in the menu bar: start/stop recording (with live input level and a
timer), **Mark moment** (⌘M while the panel is open) to bookmark important beats the
digest should emphasize, one-click **Process** (transcribe → identify → repair → digest),
a **Sessions** window to read transcripts and digests, and a **Review voices** window to
listen to unidentified speakers and enroll them as player voiceprints. Optional
start-at-login toggle. If your menu bar is full (notch!), the app tells you instead of
hiding silently.

Session data lives in `~/DnD Listener/`, outside the repo.

## The CLI

```sh
swift build
.build/debug/dndl record                     # Ctrl+C to stop
.build/debug/dndl process session.wav [--min-speakers N | --speakers N]
.build/debug/dndl players add "Ana" [--dm]
.build/debug/dndl enroll t.transcript.json --speaker S1 --player Ana --label "table voice"
.build/debug/dndl identify t.transcript.json # re-match speakers after enrolling, no re-transcription
.build/debug/dndl repair t.transcript.json   # LLM attribution repair
.build/debug/dndl digest t.transcript.json   # digest + recap
```

Speech models download and cache automatically on first run.

## Campaign integration

Drop a `campaign-context.json` at `~/DnD Listener/` (exported by a campaign tool such as
[DM Grimoire], which keeps it current there itself, or hand-written) and the pipeline becomes campaign-aware: player and NPC
names steer transcription, declared aliases fix stubborn mishearings and homophones
deterministically, the repair pass and the digest get the player↔character map as ground
truth (events and quotes are credited to characters, never to the DM), and the digest
resolves entities against your rosters, including misheard spellings and favouring the
NPCs and locations of the session you prepared (`known` flags mark
new ones, `heardAs` lists the spellings heard). The digest is
written as `session-digest.json` for the campaign tool to import. Both formats are
specified in [docs/integration-contract.md](docs/integration-contract.md).

## Trust

The digest never invents: every extracted item must carry a verbatim quote from the
transcript, verified in code (not by the model), and anything unsupported is dropped into
a visible `discarded` list. Attribution repairs are capped, evidence-checked, and logged
with the original label preserved.

## Requirements

- Apple Silicon Mac, macOS 14+
- Swift 6 toolchain (Command Line Tools are enough)
- For the LLM steps: a local endpoint such as Ollama with a capable model

## License

MIT — see [LICENSE](LICENSE). Speech models have their own licenses (Parakeet TDT and
pyannote community-1 are CC-BY-4.0 via [FluidAudio](https://github.com/FluidInference/FluidAudio),
Apache-2.0); verify the current model cards before redistributing.
