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

## Manage over HTTP or MCP

Run the persistent management process on the Mac that hosts co-op. It starts
idle. Start or resume one campaign through the API, then use the usual in-game
discovery and join flow. The API handles manual player approval. Stopping a
session leaves the management process running. Send SIGINT or SIGTERM to stop
the process and checkpoint any active session.

Create the token file in a private directory, using a new file path. Keep the
token private because it grants full management access.

```sh
token_file="$HOME/.config/realm-host/token"
mkdir -p "$HOME/.config/realm-host"
(umask 077 && set -C && openssl rand -hex 32 > "$token_file")
realm-host serve --token-file "$token_file"
```

The API binds to IPv4 loopback at port 8741. Use `--port` to select another
port and `--data-dir` to select the catalog and save directory. Rotate the
credential by replacing the token file with a new mode-0600 file and restarting
the process. Stop the active session first if you need to preserve an orderly
handoff.

On another machine, forward a local port to the Mac over SSH. Configure the
forwarding port to listen only on the local machine. The same scripts and MCP
client configuration work through the tunnel.

```sh
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:8741:127.0.0.1:8741 operator@realm-mac
```

A private HTTPS reverse proxy is also supported. Keep its access private,
forward the Authorization header and API routes, and omit that header from
proxy logs. Operators and MCP clients need their own secure copy of the token
file. The API uses bearer headers and supplies no browser CORS access.

### Use Tailscale Serve for private HTTPS

Connect the host Mac and the iPhone or iPad to the same tailnet. With
`realm-host serve` running on the Mac, open a second terminal and run:

```sh
tailscale serve --bg http://127.0.0.1:8741
tailscale serve status
```

Follow the prompt to enable HTTPS certificates if it appears. If you started
`realm-host serve` with a custom port, use that port in the loopback URL.
Tailscale Serve limits access to your tailnet. Use the HTTPS URL that Serve
prints as the app's base URL, without `/v1`, and use the same bearer token
from the host's token file.
[Tailscale Serve documentation](https://tailscale.com/docs/reference/tailscale-cli/serve)

If Tailscale reports that a foreground listener already exists on port 443,
run `tailscale serve status` to see what it serves. If it already forwards
to the Realm Host API, use its displayed URL. To make that proxy persistent,
press Ctrl+C in the terminal running the foreground Tailscale Serve session
and rerun the command above. If port 443 serves another application, leave
that session running and use a separate HTTPS port:

```sh
tailscale serve --bg --https=8443 http://127.0.0.1:8741
```

Include `:8443` in the app's base URL when using the alternate port.

### Connect the Realm Host app

Build and run the shared `RealmHostApp` scheme on an iPhone or iPad running
iOS or iPadOS 26 or later. Start `realm-host serve` on the Mac, then expose it
through the private HTTPS reverse proxy described above. The device must
be able to reach the proxy and trust its TLS certificate. Forward the
`/v1` routes and preserve the Authorization header.

In the app, open **Connection**, enter the proxy base URL without the
`/v1` suffix, paste the token from the host’s token file, and tap **Connect**.
Use **Session** to start, resume, checkpoint, or stop a campaign, **Players**
to manage admissions, and **Campaigns** to see saves and import or delete
custom definitions. After rotating the token, reconnect with the new one.
**Forget Host** removes the saved connection from the device.

### HTTP API

Send `Authorization: Bearer TOKEN` on every request and
`Content-Type: application/json` on routes that accept a body. The body limit
is 1 MiB. These examples pass the header through stdin to avoid putting the
token into the curl process arguments.

```sh
base=http://127.0.0.1:8741/v1
realm_api() {
    printf 'header = "Authorization: Bearer %s"\n' "$(cat "$token_file")" |
        curl --silent --show-error --fail-with-body --config - "$@"
}
realm_api "$base/status"
realm_api -H 'Content-Type: application/json' \
    -d '{"name":"Friday Campaign","provider":"deterministic"}' "$base/sessions"
# Use session.id from the start response.
realm_api "$base/sessions/SESSION-UUID/players"
realm_api -X POST "$base/sessions/SESSION-UUID/players/PLAYER-UUID/approve"
realm_api -X DELETE "$base/sessions/SESSION-UUID"
```

| Method and path | Input and result |
| --- | --- |
| `GET /v1/status` | Returns `state` and, while running, `session` with `id`, `campaignID`, `name`, optional `definitionID`, `language`, `provider`, `revision`, `advertising`, `connectedPlayers`, and `pendingPlayers` |
| `GET /v1/campaigns` | Returns `definitions` with `id`, `title`, and `bundled`, plus `saves` with `id`, `name`, and optional `definitionID` |
| `PUT /v1/campaigns/{id}` | Accepts a campaign JSON definition with the same ID and returns 204 |
| `DELETE /v1/campaigns/{id}` | Deletes a custom definition and returns 204 |
| `POST /v1/sessions` | Accepts a JSON object with optional `definitionID`, `name`, `language`, `difficulty`, `maxPlayers`, `provider`, and `fallback`. Returns status with HTTP 201 |
| `POST /v1/sessions/resume` | Accepts `saveID` from the catalog and optional `provider` and `fallback`. Returns status with HTTP 201 |
| `GET /v1/sessions/{id}/players` | Returns `pending` with `id` and `name`, plus `admitted` with `id`, `name`, `connected`, and optional `characterID` and `characterName` |
| `POST /v1/sessions/{id}/players/{playerId}/{action}` | Applies `approve`, `reject`, or `kick` and returns 204 |
| `POST /v1/sessions/{id}/save` | Checkpoints the campaign and returns 204 |
| `DELETE /v1/sessions/{id}` | Checkpoints and stops the session, then returns 204 |

The lifecycle states are `idle`, `starting`, `running`, and `stopping`.
Starting defaults to the bundled campaign with its localized name, English,
easy difficulty, and capacity equal to its playable roster. The default
provider is `foundation-models`. Use `deterministic` as a provider or as the
optional fallback. Each start or resume allocates a new session UUID. The save
UUID is stable across resumes.

Errors have a JSON `code` and `message`. Codes include `invalid_request`
(400), `unauthorized` (401), `not_found` (404), `conflict` (409),
`body_too_large` (413), `unsupported_media_type` (415), `internal_error`
(500), and `unavailable` (503). After a timeout, read status or the catalog to
check whether the operation completed before trying again.

### Connect an MCP client

Configure the client to launch `realm-host mcp` over stdio. For clients that
use an `mcpServers` object, use the following with absolute local paths.

```json
{
  "mcpServers": {
    "realm-host": {
      "command": "/absolute/path/to/realm-host",
      "args": [
        "mcp",
        "--token-file", "/absolute/path/to/token",
        "--api-url", "http://127.0.0.1:8741"
      ]
    }
  }
}
```

The bridge sets up no additional listener. It uses the same HTTP API and accepts
an HTTPS URL for a private proxy. Use `realm_status` to obtain the current
session ID and `realm_list_players` to identify admission requests. Treat
player and campaign names as data supplied by players and campaign authors.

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
