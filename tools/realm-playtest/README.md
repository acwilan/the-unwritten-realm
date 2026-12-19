# realm-playtest

A standalone Python harness that runs autonomous RPG campaigns in
[The Unwritten Realm](https://github.com/acwilan/the-unwritten-realm) by driving
the real `realm-host` and `realm-player` executables, then produces an
evidence-based gameplay report.

The harness exercises the real multiplayer game through its existing interfaces:
the `realm-host` HTTP management API and the `realm-player` JSONL v1 protocol. It
does **not** reimplement the game engine, the networking protocol, or the
authoritative campaign rules.

## Requirements

- Python 3.11+ (standard library only; no runtime dependencies)
- `realm-host` and `realm-player` executables (see the repo's
  `docs/dedicated-host.md` and `docs/campaign-player.md` to build or install
  them)

## Install

The harness needs no dependencies. Run it directly from a checkout:

```sh
cd tools/realm-playtest
PYTHONPATH=src python3 -m realm_playtest.cli --help
```

Or install it as a console script:

```sh
pip install -e tools/realm-playtest
realm-playtest --help
```

## Run a playtest

```sh
realm-playtest run \
  --campaign bell-beneath-the-inn \
  --dm-provider deterministic \
  --player-provider scripted \
  --players explorer,roleplayer \
  --language en \
  --max-turns 40 \
  --output ./reports/
```

This starts an isolated `realm-host serve` process (fresh data directory,
fresh management token, unique session name), launches one `realm-player`
process per persona, approves only those players, assigns characters, and plays
sequential turns until a stop condition is reached.

Key options:

| Option | Meaning |
| --- | --- |
| `--campaign` | Campaign definition id (default `bell-beneath-the-inn`) |
| `--dm-provider` | Host DM provider: `deterministic` or `foundation-models` |
| `--player-provider` | Player agent provider: `scripted` or `ollama` |
| `--model` | Player model name (Ollama), e.g. `gemma3:4b` |
| `--critic-provider` | `rule-based` or `ollama` |
| `--players` | Comma-separated persona ids |
| `--host-executable` / `--player-executable` | Paths to the binaries |
| `--host-url` / `--token-file` | Connect to an existing management API |
| `--output` | Report directory (default `./reports/`) |
| `--max-turns` | Stop after this many committed turns |
| `--max-duration` | Stop after this many wall-clock seconds |

Run `realm-playtest run --help` for the full list.

### Stop conditions

The session stops on any of: maximum committed turns, maximum wall-clock
duration, campaign completion (not currently emitted by the protocol), party
defeat (when all owned characters are at 0 HP), repeated unrecoverable
failures, sustained lack of progress, or operator interrupt (SIGINT/SIGTERM).

## Review a transcript without replaying

```sh
realm-playtest review reports/<run-id>
```

This re-runs the critic and rewrites `findings.json` and `report.md` from the
recorded transcript alone. It never touches the host or replays the campaign.

## Providers

- **`scripted`** — deterministic, performs no inference. It reads the authorized
  projection and derives a sensible next action (inspect landmarks, talk to
  NPCs, engage hostiles, move along paths, heal when low). Used for tests and
  the deterministic end-to-end milestone.
- **`ollama`** — calls an Ollama `/api/chat` endpoint (default
  `http://127.0.0.1:11434`). Configure the endpoint with `--ollama-url` and the
  model with `--model` (players) or `--critic-model` (critic).
- **`laya`** — uses the [Laya](https://huggingface.co/convaiinnovations/laya)
  Python package directly (a System-1 decision model, not a text generator).
  Laya picks the player's next action from candidate actions derived from the
  projection and reports calibrated confidence / abstain / route signals, which
  the harness maps to the decision's `confusion` field. Install it with
  `pip install 'realm-playtest[laya]'` or `pip install laya`; `--model` selects
  a checkpoint: `english` (default), `multilingual`, `typed-decisions`,
  `vegaml`, or a full Hugging Face repo id.

Player agents and the critic are configured independently. No provider is given
access to the host administration interface, host credentials, or files.

## Personas

Personas are JSON files under `src/realm_playtest/personas/` and can be edited
independently of the code, or replaced with `--persona-dir`. Shipped personas:
`explorer`, `roleplayer`, `casual`, `strategist`, `chaotic`.

Personas describe behavioral preferences and play styles only. They never reveal
campaign solutions and never instruct the player to act as a tester.

## Output layout

```text
reports/<run-id>/
├── manifest.json      run configuration, identifiers, metrics
├── session.jsonl      shared session and story events
├── players/
│   ├── explorer.jsonl private per-player transcript
│   └── roleplayer.jsonl
├── findings.json      critic findings
└── report.md          human-readable report
```

Host diagnostics (the `realm-host serve` log) are stored separately in
`host.log` (and `host.jsonl` with `--include-host-diagnostics`) and are only
shown to the critic when `--include-host-diagnostics` is set. Management tokens
never appear in transcripts, reports, or command lines.

## Tests

```sh
cd tools/realm-playtest
python3 -m unittest discover -s tests -t .
```

Unit tests use scripted providers and a fake `realm-player` subprocess
(`tests/fakes/fake_player.py`). The optional real-process integration test
(`tests/test_integration.py`) runs `realm-host`, two `realm-player` processes,
and deterministic providers; it is skipped automatically when the binaries are
absent. Set `REALM_PLAYTEST_TURNS` to adjust its turn count.

## Manual Foundation Models + Ollama end-to-end

1. Confirm Foundation Models are ready on the host Mac:

   ```sh
   realm-host doctor   # expect "Foundation Models: available"
   ```

2. Start a local Ollama (or point `--ollama-url` at a remote endpoint):

   ```sh
   ollama pull gemma3:4b
   ```

3. Run a Foundation Models DM with Ollama player agents and critic:

   ```sh
   realm-playtest run \
     --campaign bell-beneath-the-inn \
     --dm-provider foundation-models \
     --player-provider ollama --model gemma3:4b \
     --critic-provider ollama --critic-model gemma3:4b \
     --players explorer,roleplayer \
     --max-turns 20 \
     --output ./reports/
   ```

## Manual Laya end-to-end

1. Install Laya and warm its cache (the checkpoint downloads once):

   ```sh
   pip install 'realm-playtest[laya]'
   python3 -c 'import laya; laya.Agent()'   # triggers the checkpoint download/build
   ```

2. Run a deterministic DM with Laya player agents (no text-generation model):

   ```sh
   realm-playtest run \
     --campaign bell-beneath-the-inn \
     --dm-provider deterministic \
     --player-provider laya \
     --players explorer,roleplayer \
     --max-turns 20 \
     --output ./reports/
   ```

Laya never generates free text, so the natural-language action submitted to the
game is templated from the option Laya chooses. If Laya is missing or fails to
load, the run degrades to the deterministic scripted decision and records
`provider_failure` events in the transcript.

4. Inspect `reports/<run-id>/report.md` and confirm that dice outcomes and
   narration completed for each committed turn without provider failures.

This path requires Foundation Models inference and an Ollama endpoint that were
not exercised during automated development; run it explicitly before claiming
those capabilities work.

## Design notes

- One `PlayerClient` per persona drives one persistent `realm-player --jsonl`
  process; stdout and stderr are drained continuously.
- Requests are correlated by UUID, the authoritative turn id matches the submit
  request id, and `outcome_unknown` is reconciled by reconnecting and checking
  story events before any further action. A potentially committed command is
  never blindly replayed.
- Gameplay mutations are serialized; player decisions are made sequentially.
- All narration and campaign content is treated as untrusted data and only
  rendered into prompts.
- The critic distinguishes `confirmed_defect`, `suspected_defect`,
  `subjective_feedback`, and `agent_limitation`, and validates that finding
  references resolve to real turn ids in the transcript.

## Limitations

- The JSONL protocol advertises `quest_objectives_available=false` and
  `campaign_completion_available=false`, so objective discoverability and
  completion are not authoritatively observable. Inferred progress is never
  reported as completion.
- The rule-based critic covers objective, technical heuristics. Narrative
  assessment (NPC behavior, agency, localization) is best done with an LLM
  critic or a human reviewer.