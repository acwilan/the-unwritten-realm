# Architecture decisions

## Canonical state is a Codable value

`CampaignState` is the authoritative world snapshot. SwiftUI observes it but does not own it. The state contains player data, locations, NPCs, quests, discovered facts, recent conversation, and an append-only event log.

## Events are the mutation boundary

`RulesEngine` produces `GameEvent` values. `CampaignState.apply` is the only mutation path used by turn execution. Narration can fail after events are applied; a fallback sentence is shown and the resolved state is still saved, avoiding duplicate rolls on retry.

## AI is behind a small application boundary

`AIProvider` exposes only interpretation, narration, and optional memory candidates. `FakeAIProvider` enables deterministic development and tests. `FoundationModelsAIProvider` is isolated to `DM/AIProvider.swift`, so Apple-specific APIs do not leak into Game Core.

## Context is permissioned

`ContextBuilder` constructs a compact `DMContext` from the current location, nearby NPCs, recent turns, active quest, and selected facts. NPC context includes `knownFacts` but intentionally excludes `secrets`; secrets remain canonical state until a future explicit revelation event.

## Persistence is replaceable and versioned

`CampaignStore` separates storage from the domain. The initial implementation writes a JSON `CampaignState` with `schemaVersion` to Application Support. No Foundation Models runtime object is persisted.

## Godot migration boundary

The future frontend can call the same application-facing concepts already used by SwiftUI: create/load a campaign, submit a `PlayerCommand`, receive `GameTurnResult`, inspect `CampaignState`, and react to explicit `GameEvent` values. No game rule depends on a SwiftUI view.

## Shared co-op hosting

`CoopHostService` is the session boundary used by the iOS host and the macOS
`realm-host` executable. It owns local discovery, admission, live
connection-to-player bindings, administrative actions, and projection delivery.
`CoopHostCampaign` creates or restores the state and its journal. A dedicated
host owns no player or character. The iOS host supplies its local player ID
explicitly. Presentation and terminal I/O are adapters to the service.

`HostGameRuntime` serializes mutations across AI awaits. It uses a staged
state, dice source, and event batch for each turn. The journal write precedes
publication. Rejected interpretation, invalid actions, and failed journal writes
leave committed state unchanged. The journal preserves committed command IDs and
dice advancement across restart. The CLI holds an exclusive lock per save
directory and checkpoints on demand or shutdown.

The AI adapters build interpretation and narration from visible data and bounded
public continuity. Foundation Models uses fresh sessions. NPC memories are
validated by the host, committed as host-only events, and omitted from player
projections. Provider output supplies proposals and fiction. The co-op reducer
and runtime determine dice outcomes, state transitions, and visibility.

The transport supplies connection identities independently of the wire envelope.
Version 1 retains Multipeer Connectivity encryption and requires an application
admission decision before sending state. Its claimed installation UUID supports
reconnect and depends on the operator’s trust decision. A future Network
framework adapter can provide Bonjour discovery, encrypted streams, framing, and
explicit peer authentication behind `CoopGameTransport`, using the same wire
codec and hosting service during migration.

See the [dedicated host guide](dedicated-host.md) for build, operation, and device
verification.
