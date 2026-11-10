# D&D Listener

A macOS menu-bar app that records tabletop RPG sessions and turns them — fully on-device —
into speaker-attributed transcripts and structured session digests (player actions, loot,
NPCs met, plot threads) that [DM Grimoire] can import.

**Status: early development.** See [PLAN.md](PLAN.md) for the full implementation plan.

## Pipeline

record → transcribe (FluidAudio / Parakeet TDT, with campaign-vocabulary boosting) →
diarize (pyannote community-1, CoreML) → identify speakers against enrolled voiceprints
(multiple voices per player — character voices map back to their player) → local LLM passes
(attribution repair, extraction, recap) via any OpenAI-compatible endpoint (Ollama, LM Studio…).

No cloud. No accounts. Your table's audio never leaves your machine.

## CLI

```sh
swift build

# Record a session (crash-safe 5-minute WAV chunks; Ctrl+C to stop)
.build/debug/dndl record

# Transcribe + diarize + identify speakers
.build/debug/dndl process session.wav [--min-speakers N | --speakers N] [--model v3|ultra|v2]

# Set up the table once; enroll voices from processed transcripts
.build/debug/dndl players add "Ana" [--dm]
.build/debug/dndl enroll session.transcript.json --speaker S1 --player Ana --label "table voice"

# Structured digest + "previously on…" recap via a local LLM (Ollama)
.build/debug/dndl digest session.transcript.json [--llm qwen3:32b] [--endpoint http://localhost:11434]
```

`process` writes `<name>.transcript.json` (speaker-attributed segments + per-speaker
embeddings) and a readable `.txt`; `digest` writes `<name>.session-digest.json` and `.md`.
Speech models are downloaded and cached automatically on first run. A player can own many
voiceprints — a character voice enrolls as another voiceprint of the same player, and
voices matching no player fall back to the DM (who does the voices at a real table).
Session data lives in `~/DnD Listener/`, outside the repo.

## Requirements

- Apple Silicon Mac, macOS 14+
- Swift 6 toolchain (Command Line Tools are enough)
- For summarization (later milestones): a local LLM endpoint such as Ollama
