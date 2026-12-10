# Dedicated macOS host

`realm-host` hosts one local co-op campaign. The Mac administers the session and runs the rules and Dungeon Master. The two playable characters are available to joining iPhone and iPad clients.

## Build and install

Use macOS 26 or later and select an Xcode installation with the macOS 26 SDK or later. From the repository root:

```sh
xcodebuild -project TheUnwrittenRealm.xcodeproj -scheme realm-host \
  -destination 'platform=macOS' -configuration Debug \
  -derivedDataPath .build/realm-host build

host="$PWD/.build/realm-host/Build/Products/Debug/realm-host"
"$host" --help
"$host" doctor
"$host" campaigns list
```

You can run the binary in place. To install it on your personal PATH, copy it alongside its localization directory:

```sh
mkdir -p "$HOME/.local/bin"
install -m 755 "$host" "$HOME/.local/bin/realm-host"
cp -R "$(dirname "$host")/realm-host-localization" "$HOME/.local/bin/"
export PATH="$HOME/.local/bin:$PATH"
```

## Start and join

```sh
realm-host start --campaign bell-beneath-the-inn \
  --name "The Unwritten Realm" --language en --difficulty easy \
  --max-players 2 --provider foundation-models
```

1. Connect the Mac and the client to the same local network. Open **Local Co-op** in The Unwritten Realm on the iPhone or iPad and select **Find a nearby host**.
2. Choose the advertised campaign. The short suffix distinguishes nearby hosts with the same name.
3. Enter `players` on the Mac to see the pending request. Match it to the player in person or over a trusted channel and run `approve <player-id>`.
4. On the client, choose either unclaimed character and submit an action such as “I inspect the floorboards to find where the bell is ringing.” An authoritative dice result and narration appear in the client’s story. A second client follows the same steps and claims the remaining character.

The host accepts `en`, `es`, `pt`, `fr`, `de`, and `it` for model narration and dialogue when supported by the system model. The starter’s authored scenes, opening, and deterministic narration are English. Difficulty is `easy` or `difficult`. The capacity is one or two players, with a default of two.

## Administer and resume

| Command | Effect |
| --- | --- |
| `help` | List the interactive commands |
| `status` | Show revision, connected and pending counts, and discovery state |
| `players` | List player UUIDs, connection status, and character assignments |
| `approve <player-id>` | Admit a pending player |
| `reject <player-id>` | Decline a pending request |
| `kick <player-id>` | Revoke access for this session and retain the player’s saved character |
| `save` | Write a snapshot checkpoint |
| `stop` | Stop discovery, checkpoint, and disconnect |

SIGINT and SIGTERM use the same shutdown path. It gives an active operation up to five seconds before saving the last committed state. Each accepted turn already has a journal commit. Default storage is `~/Library/Application Support/The Unwritten Realm/Dedicated Host`. Override it with `--data-dir PATH` on each command. The save UUID identifies an individual campaign instance.

```sh
realm-host campaigns list
realm-host resume --save CAMPAIGN-UUID

realm-host start --provider deterministic --auto-approve --non-interactive \
  --data-dir /tmp/realm-playtest --jsonl /tmp/realm-playtest.jsonl
```

`--non-interactive` works without stdin and requires `--auto-approve`. Use automatic approval only on trusted networks. On a default manual host, reconnecting clients request approval again using their installation UUID and keep their character after approval. Restarting the client preserves its UUID when Keychain is available. Version 1 encrypts transport traffic and relies on the operator to vet a claimed player identity. A player UUID alone supplies no cryptographic proof of ownership.

Use `--verbosity quiet`, `normal`, or `verbose` and optionally `--jsonl PATH` for structured events. By default the logs omit player text and generated prose. `--log-content` includes player text, interpretation, and generated narration in diagnostics. Prompts and private NPC memories stay out of these logs. Campaign data itself contains the game history and belongs on storage controlled by the host operator.

## Troubleshoot and verify

- **Foundation Models.** Run `doctor` on the Mac account hosting the campaign. If the model is not ready, open **System Settings → Apple Intelligence & Siri** and check that Apple Intelligence is enabled and its on-device download has finished. Re-run `doctor`. Use `--provider deterministic` for simulation or `--fallback deterministic` to opt in to fallback at startup and on interpretation errors. A narration failure on a rules-resolved turn uses a template and reports the failure. [Apple Foundation Models documentation](https://developer.apple.com/documentation/foundationmodels)
- **Discovery.** Allow Local Network access on the iPhone or iPad. Check for Wi-Fi client isolation and run `dns-sd -B _unwritten-realm._tcp local.` while the host is running. The CLI probe reports observed transport startup errors. Packet discovery and admission still require a client test. The standalone binary is the default. If an alternate launcher needs macOS application identity, test a signed bundle with the same executable and Bonjour service metadata before distributing it. Apple documents the local-network access behavior of Terminal and SSH processes. An actual SSH hosting session has yet to be verified. [Apple local-network privacy guidance](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
- **Save recovery.** Restart with `resume`. The host replays the contiguous journal after the last snapshot and keeps the full journal for command deduplication. If a save reports malformed data, keep a copy of the directory for inspection. Atomic replacement protects against partial batches during process interruption, with durability dependent on the filesystem and host storage.
- **Physical Foundation Models playtest.** Run `doctor` until Foundation Models reports available. Start in Terminal with `--provider foundation-models --verbosity verbose --jsonl PATH` and follow the phone steps above. Check that interpretation and narration completed for the same committed turn, with a dice outcome and no provider failure. Restart the host with `resume`, join again, and confirm that the client receives the previous turn and its character. Record the Mac and iOS versions and the actual outcome. A simulated client, model readiness alone, or template narration does not complete this check.

Run deterministic tests and the process smoke test with:

```sh
xcodebuild -project TheUnwrittenRealm.xcodeproj -scheme realm-host \
  -destination 'platform=macOS' -derivedDataPath .build/realm-host test
python3 RealmHostTests/smoke.py .build/realm-host/Build/Products/Debug/realm-host
```
