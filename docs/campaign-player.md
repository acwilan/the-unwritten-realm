# Play co-op from a Mac

`realm-player` joins nearby `realm-host` campaigns and iPhone/iPad hosts from
The Unwritten Realm's **Local Co-op** screen. The host handles approval,
character ownership, rules, dice, and narration. Players need macOS 26 or
later and local-network access. The player requires no model, API key, or
Apple Intelligence.

## Install

Download the macOS universal archive and matching SHA-256 file from the
[release page](https://github.com/acwilan/the-unwritten-realm/releases).
Replace `VERSION` with the release version.

```sh
package="realm-player-VERSION-macos-universal"
shasum -a 256 -c "$package.tar.gz.sha256"
tar -xzf "$package.tar.gz"
"./$package/realm-player" doctor
mkdir -p "$HOME/.local/bin"
install -m 755 "$package/realm-player" "$HOME/.local/bin/realm-player"
export PATH="$HOME/.local/bin:$PATH"
```

Once the player release and its formula are published in the project tap,
Homebrew can install it directly.

```sh
brew tap acwilan/the-unwritten-realm https://github.com/acwilan/the-unwritten-realm.git
brew install acwilan/the-unwritten-realm/realm-player
```

Build from the checkout with Xcode and the macOS 26 SDK or later.

```sh
xcodebuild -project TheUnwrittenRealm.xcodeproj -scheme realm-player \
  -destination 'platform=macOS' -derivedDataPath .build/realm-player build
export PATH="$PWD/.build/realm-player/Build/Products/Debug:$PATH"
realm-player --help
```

## Join and play

```sh
realm-player doctor
realm-player discover
realm-player join --host "Test Realm" --name "Explorer"
```

1. Connect to the same local network as the host. Use the name from
   `discover`. A dedicated host's base name also works if unambiguous.
2. Wait for the host to approve the player name. On a dedicated host, use
   `players` and `approve PLAYER-UUID`. On iPhone/iPad, use the pending player
   entry in **Local Co-op**.
3. Copy an available UUID from `/characters` and enter `/select UUID`. Read
   the scene, paths, landmarks, and character status. Type an ordinary action,
   such as “I inspect the floorboards,” and press Return.
4. Use `/status` to review the current scene, HP, inventory, and known facts.
   Use `/reconnect` after a drop, or `/quit` to leave. EOF, SIGINT, and SIGTERM
   also close the connection. `/help` lists the terminal commands.

Keep the same `--profile` to preserve the player UUID across launches. Its
default value is `--name`. To play from two terminals, choose distinct
profiles and player names. Keep the login Keychain accessible. A Keychain
access prompt can appear on first use or after replacing an ad-hoc-signed
build. JSONL mode disables those dialogs and exits if it cannot access the
profile. Open the same profile interactively to grant access if needed.
Readmission uses the existing host approval flow and restores the
saved character. Co-op v1 encrypts peer traffic and relies on host approval
to vet the claimed UUID. It has no cryptographic proof of player ownership.

Discovery defaults to five seconds. Joining, reconnecting, and awaiting
confirmation for a gameplay request each default to 60 seconds.
`--timeout SECONDS` changes the applicable deadlines. `doctor` checks
identity storage and reports observed browser startup errors. Use
`discover` to test actual discovery. Allow Local Network access if prompted
and avoid networks with client isolation.

## JSON Lines v1

```sh
realm-player join --host "Test Realm" --name "Explorer" --jsonl
python3 docs/examples/realm_player.py "Test Realm" Explorer
```

Keep stdin open and drain stdout continuously while connected. Each line is one
UTF-8 JSON object. Stdout contains only protocol objects. Process
diagnostics, including argument or Keychain failures before joining, go to
stderr. Handle process exit and the protocol's `disconnected` message.
A controller can talk to several independent players by starting a process per
profile.

Requests and events contain integer `version` (currently `1`), string
`type`, optional string UUID `request_id`, and `payload`. Every request
requires its own UUID `request_id` and an object payload. The correlated
result echoes that UUID. Compare UUIDs case-insensitively. Events without
a request ID are unsolicited. Locally optional response fields are omitted
when absent. Revisions and event sequences are unsigned 64-bit JSON numbers.

```json
{"version":1,"type":"submit_action","request_id":"fb83cafb-e3dd-4ea2-99de-f7530e9c668b","payload":{"text":"I inspect the bell."}}
```

| Request type | Payload | Terminal result on success |
| --- | --- | --- |
| `select_character` | `character_id` UUID from a projection or character list | `character_selected` |
| `submit_action` | `text`, up to 2,000 UTF-8 bytes | `turn_resolved` |
| `status` | `{}` | `projection` if admitted, otherwise `connection` |
| `reconnect` | `{}` | `connection` with phase `reconnected` |
| `quit` | `{}` | `disconnected`; process exits |

Errors are terminal for the correlated request. Send one gameplay mutation at a
time. A stale revision can fail if another player acted first. Read the latest
projection and submit a new request if the action still makes sense.
`outcome_unknown` means the CLI cannot tell whether the host committed the
command. Reconnect and check the projection and any story events for that
turn ID before deciding what to do. The CLI never automatically replays an
action.

| Output type | Payload |
| --- | --- |
| `connection` | `phase` is `discovering`, `connecting`, `joining`, `disconnected`, `reconnecting`, or `reconnected` |
| `admission` | `status` is `pending`, `approved`, `denied`, or `revoked`. Optional string `reason` |
| `characters` | Array of character objects. Each has UUID `id`, string `name`, optional UUID `owner_id`, string `scene_id`, integer `health` and `max_health`, and string array `inventory` |
| `character_selected` | UUID `character_id` and committed `sequence` |
| `projection` | Current admitted player view described below |
| `turn_resolved` | UUID `turn_id`, `first_sequence` and `last_sequence` of the visible committed turn events, current projection `revision`, and boolean `duplicate` |
| `narration` | UUID `event_id`, `sequence`, optional UUID `turn_id`, and string `text` |
| `dice_outcome` | UUID `event_id`, `sequence`, optional UUID `turn_id`, string `expression` and `reason`, integer array `dice`, and integer `modifier` and `total` |
| `error` | String `code` and human-readable `message`. Malformed input is correlated when a request UUID can be recovered |
| `disconnected` | String `reason`. An unexpected drop after admission leaves stdin open for reconnect |
| `campaign_completed` | Reserved and currently never emitted |

A projection contains UUIDs `campaign_id` and `player_id`, `revision`, optional
`campaign_language` (`en`, `es`, `pt`, `fr`, `de`, or `it`),
string `phase` (`freePlay`, `initiative`, or `paused`), optional UUID
`character_id`, a `characters` array as above, a string array `facts`, and
an `actors` array. Actors have UUID `id`, strings `name`, `kind`, and
`zone`, and integer `health` and `max_health`. Initiative can include
UUID `active_actor_id` and integer `round`. Optional `location` has string
`id`, `name`, and `description`, string array `landmarks`, and a `paths`
array of string `id` and `name` pairs. The capability booleans
`quest_objectives_available` and `campaign_completion_available` are false.
Current hosts have no structured quest objectives or completion signal.
Read authorized narration and facts for story progress.

Approval is followed by a projection, character list, and any visible story
events. Later host updates can arrive while you wait for a correlated result.
A command's projection can arrive ahead of its confirmation. Narration and dice
are emitted once per committed event ID during the process lifetime, including
across reconnects. The authoritative turn ID is the committed command UUID and
matches the submit request ID for your own action. Visible event sequences may
have gaps. Disconnecting or timing out a request does not imply rollback.

## Verify and release

Run the macOS tests with the shared `realm-player` Xcode scheme. To verify
discovery and actual transport across processes, build both CLI schemes and
run the integration test on a Mac with local-network and Keychain access.

```sh
python3 RealmPlayerTests/integration.py \
  .build/realm-host/Build/Products/Debug/realm-host \
  .build/realm-player/Build/Products/Debug/realm-player
```

For a mixed-device check, join a dedicated host with one CLI profile and one
physical iPhone or iPad. Approve both, claim different characters, and submit
one action from each. Confirm both see the dice or narration and the latest
projection. Then host a new co-op campaign from iOS and repeat with the CLI
joining the phone's advertised name.

Run `scripts/package-realm-player.sh VERSION dist` to build and sign the
universal archive, generate its checksum, and generate a matching Homebrew
formula. The `realm-player-vVERSION` tag workflow creates a draft release.
Follow the host's release convention and copy `realm-player.rb` from the
published release into `Formula/` so its checksum matches the uploaded archive.
The packaged executable uses ad-hoc signing, as does the dedicated host.
