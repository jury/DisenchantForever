# Phase 1: passive diagnostics only

This experimental branch adds `Trace.lua` to the addon manifest. The existing recorder, learning tables, and saved-variable schema are unchanged. No trace is collected until enabled. The observer does not cast, loot, open mail, invoke secure actions, or write saved variables.

## Install (for the subsequent live validation phase)
1. Exit the game and back up the existing DisenchantForever folder and SavedVariables.
2. From this branch's ZIP, replace the installed addon's `DisenchantForever.toc` and add `Trace.lua` alongside it. Alternatively install the entire addon folder from the branch if using the same upstream version (1.47).
3. Restart the game. Continue using Disenchanting Suite for actual casts and mailbox refill.

## Commands
- `/dftrace start`: begins a fresh, temporary trace (replaces previous trace).
- `/dftrace status`: summary of event counts, capture errors and omitted lines.
- `/dftrace stop`: takes a final inventory snapshot and unregisters the observer.
- `/dftrace export`: opens a copyable text window (Ctrl+A, Ctrl+C). Export before logout/reload/start.

Trace captures player DE cast events, loot events, bag notification and snapshot differences, Salvager aura observations, inventory item GUID aliases and item-link aliases, source GUID aliases and loot quantities. No raw unique identifiers or item links are exported. The trace is capped at 2,000 lines; use short tests, and treat omissions or errors as incomplete evidence. Inventory snapshots are for equippable uncommon-or-higher armor/weapons with known metadata. A snapshot with missing GUIDs is not complete. Loot events can appear more than once per cast; these are observations, not statistical samples.

## Live validation (not yet executed)
- One DE with no mailbox refill.
- Several DEs with Disenchanting Suite and normal refill.
- One DE where an identical item is replenished in the same slot. Confirm whether the original GUID disappears and a new GUID arrives; determine if loot source GUID matches the original, and which events expose it.
- Compare existing `/dis status` counts with independently known DE count. No learning changes in this phase.
- Short tests with Arcane Salvager active, logging any missing API, incomplete snapshots, or capture errors.

Offline test: `lua5.1 tests/test_trace.lua`. Existing learner test: `lua5.1 herramientas/prueba_aprender.lua`.

For the upgraded full-session build, see [Phase 2A diagnostics](phase2a-diagnostic.md).
