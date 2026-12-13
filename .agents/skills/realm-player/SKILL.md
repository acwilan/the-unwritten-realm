---
name: realm-player
description: Use the realm-player macOS CLI to discover, join, and play a local co-op campaign, including automated play through its JSONL v1 protocol. Use for player identity, character selection, action results, and reconnects.
---

# Operate realm-player

- Run `realm-player discover` on the host's local network and use the advertised name. Host management over HTTPS or MCP is a separate connection. Use the [realm-host skill](../realm-host/SKILL.md) for host-side admission or lifecycle operations.
- Join with `realm-player join --host "ADVERTISED NAME" --name "PLAYER NAME" --profile "PROFILE"`. Reuse the profile to preserve the player UUID and saved character assignment. Give concurrent players distinct profiles. If JSONL mode fails on Keychain access, open the same profile interactively to grant access.
- Wait for admission and the player's projection before selecting a character or taking a turn. Select an available character using its current UUID. If readmission restores a character, use that assignment. Base gameplay on the player-visible projection and narration.
- Add `--jsonl` for a controller. Keep stdin open and drain stdout continuously. Follow the [JSONL v1 guide](../../../docs/campaign-player.md#json-lines-v1) for payloads and terminal results, and see the [example controller](../../../docs/examples/realm_player.py).
- Give each request a fresh UUID and correlate replies by `request_id`. Unsolicited events and updated projections can arrive before the correlated result. Send one gameplay mutation at a time and wait for its terminal result.
- After a stale revision, read the latest projection before deciding whether the action still makes sense. After `outcome_unknown`, reconnect and check projections and story events for the original turn ID before deciding how to proceed.
- Use `/quit` interactively or the JSONL `quit` request when finished. Closing stdin also ends the CLI session.
