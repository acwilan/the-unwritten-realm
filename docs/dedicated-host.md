# Dedicated macOS host

`realm-host` hosts one local co-op campaign. The Mac administers the session and runs the rules and Dungeon Master. Joining iPhone and iPad clients choose from the hosted campaign’s playable characters.

## Install and check your Mac

Use macOS 26 or later. Foundation Models requires an Apple silicon Mac with
Apple Intelligence ready. The universal binary also supports deterministic
hosting on Intel Macs that run macOS 26.

### Download the CLI

When a dedicated host release is available, download the macOS universal archive
and its matching `.sha256` file from the
[release page](https://github.com/acwilan/the-unwritten-realm/releases).
Verify and extract the archive in the download directory. Replace `VERSION`
with the version printed in the filename.

```sh
version=VERSION
package="realm-host-$version-macos-universal"
shasum -a 256 -c "$package.tar.gz.sha256"
tar -xzf "$package.tar.gz"
"./$package/realm-host" doctor
```

Run the executable from the extracted directory, or install it on your personal
PATH with its resource directory beside it.

```sh
mkdir -p "$HOME/.local/bin"
install -m 755 "$package/realm-host" "$HOME/.local/bin/realm-host"
cp -R "$package/realm-host-localization" "$HOME/.local/bin/"
export PATH="$HOME/.local/bin:$PATH"
realm-host doctor
```

### Homebrew

The project repository serves as the Homebrew tap. Use its explicit URL when
adding it. Once the matching GitHub release is published, install with:

```sh
brew tap acwilan/the-unwritten-realm https://github.com/acwilan/the-unwritten-realm.git
brew install acwilan/the-unwritten-realm/realm-host
realm-host doctor
```

For newer releases, run `brew update` and
`brew upgrade acwilan/the-unwritten-realm/realm-host`. [Homebrew tap documentation](https://docs.brew.sh/Taps)

### Build from source

Select an Xcode installation with the macOS 26 SDK or later. From the repository
root:

```sh
xcodebuild -project TheUnwrittenRealm.xcodeproj -scheme realm-host \
  -destination 'platform=macOS' -configuration Debug \
  -derivedDataPath .build/realm-host build

host="$PWD/.build/realm-host/Build/Products/Debug/realm-host"
"$host" --help
"$host" doctor
```

Use the same personal PATH instructions above with the build products
directory in place of the extracted archive.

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

The host chooses the campaign language with `--language en|es|pt|fr|de|it` (default `en`). The choice translates the bundled adventure and sets the language for deterministic and model narration. Custom adventure text appears as written. All players receive the same story while their interface uses their own language. The saved campaign keeps its language on resume. Existing saves and journal entries keep their original authored and recorded text. Start a new campaign to use the localized starter text throughout. Difficulty is `easy` or `difficult`. Capacity defaults to the number of playable characters in the definition. Use `--max-players` to set a lower limit.

## Install a custom campaign

The [Signal at Low Tide example](examples/signal-at-low-tide.json) is ready to
import. Run these commands from a repository checkout, or point `--file` at
your own JSON file.

```sh
realm-host campaigns upsert --file docs/examples/signal-at-low-tide.json
realm-host campaigns list
realm-host start --campaign signal-at-low-tide --provider deterministic
realm-host campaigns delete --campaign signal-at-low-tide
```

Run the delete command after the host stops. Use the same `--data-dir PATH`
for management and hosting when you override the default data directory.

Upsert installs or replaces `<data-dir>/campaigns/<id>.json`. Use the CLI to
apply changes so Realm Host can validate the file and enforce live-session
protection. The bundled `bell-beneath-the-inn` definition is protected.
Realm Host rejects changes to a custom definition while any live host in that
data directory uses its ID. After the last session stops, changes apply to
future starts. Existing saves resume with their own story and state, even
after the definition is deleted. Resuming a saved session protects its
definition ID again until the host stops.

### Campaign JSON format

| Field | Format |
| --- | --- |
| `schemaVersion` | Integer `1` |
| `id` | Unique slug up to 64 characters, using lowercase ASCII letters, digits, and hyphens. Start and end with a letter or digit. |
| `title`, `openingNarration` | Nonblank display title and opening story text |
| `startingSceneID` | ID of a scene in the definition |
| `scenes` | Array of objects with a unique string `id`, `name`, and `description`. Optional `exits` lists scene IDs and optional `landmarks` lists text. |
| `characters` | Nonempty array of playable character objects |
| `actors` | Optional array of NPC and hostile actor objects |
| `quests` | Optional object mapping nonblank quest IDs to nonblank text |

Both character and actor objects require a UUID `id`, a nonblank `name`, a
`sceneID`, a `zone` (`engaged`, `nearby`, `distant`, or `outOfScene`),
`hitPoints`, `maxHitPoints`, and `defense`. IDs must be unique across both
arrays. Characters also require `might`, `finesse`, `insight`, and `presence`,
and may include an `inventory` array of item IDs. NPCs and hostiles require a
`kind` of `npc` or `hostile`. Stats are integers from 1 to 999. Starting hit
points can be lower than or equal to maximum hit points.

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
```

After resuming, find the host again from **Local Co-op** on the same iPhone or
iPad. Once approved, confirm that your character and earlier turns are visible
before submitting a new action. The host keeps the saved character assignment
for that installation.

```sh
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


## Package a release

Run the package script from a checkout with Xcode selected. It builds a Release
binary for Apple silicon and Intel, bundles the localizations, and writes a
versioned archive, SHA-256 file, and matching Homebrew formula.

```sh
scripts/package-realm-host.sh 0.1.0 dist
```

Push a tag such as `realm-host-v0.1.0` to build and smoke-test the archive in GitHub
Actions and create a **draft** GitHub release. Review it before publishing.
These tags are separate from the `v*` tags used for TestFlight. The current
workflow produces a locally signed build without Developer ID notarization.

After the workflow finishes, check that the draft has the universal archive,
checksum, and `realm-host.rb`. Publish the draft to make the download URL
available. Copy the formula **from that release** to `Formula/realm-host.rb`
in this repository and push the update to its default branch. The formula
pins the SHA-256 of the uploaded archive. A locally rebuilt archive can have
a different checksum.
