# Phase 2A: full-session passive diagnostics

Phase 2A extends the optional Phase 1 observer for an uninterrupted Arcane
Salvager run. It does not alter the production learner or its saved variables,
cast spells, collect loot, or open mail. The existing learning counts are read
only, at Start and Stop. Disenchanting Suite remains responsible for the workflow.

## Installation and run

1. Exit the game, back up the addon and SavedVariables, and replace the installed
   DisenchantForever folder with the corresponding folder in the branch ZIP.
   If already running the Phase 1 build, replacing Trace.lua alone suffices.
2. Launch the game; run `/dftrace status` and `/dis status`.
3. When ready to begin disenchanting (ideally with the mailbox/refill workflow
   ready), activate the Arcane Salvager and enter `/dftrace start`.
4. Run the entire planned batch normally. Do not pause to export, log off, or
   reload the UI; the trace is temporary and resides only in memory.
5. After the final loot and bag updates settle, run `/dftrace stop`.
6. Run `/dftrace summary` and `/dftrace results`; copy each opened window
   (Ctrl+A, Ctrl+C) into a text file or send the contents for analysis. Include
   the independent Disenchanting Suite item and material totals and a screenshot
   of `/dis status`. Results are CSV with one row per item/material; do not
   count material rows as distinct disenchants.
7. The raw event log is available through `/dftrace export`. Large exports
   automatically open page 1 and report the total page count in chat. Use
   `/dftrace export 2`, etc., for later pages; the same paging syntax works for
   results. In particular, if the window reports a text mismatch, use numbered
   pages. Copy pages in order before restarting the trace or leaving the game.
   Raw pages may be supplied separately if investigation is needed.

## Design and limitations

- Raw trace capacity is 20,000 lines; result collection continues independently
  if the cap is exceeded. Counters disclose omissions and capture errors.
- The client reports each source GUID and its material contribution. We retain
  the largest consistent loot snapshot per source GUID, never adding repeated
  READY/OPENED snapshots. Incomparable snapshots or inconsistent source sums
  are explicitly flagged; observed totals are not necessarily confirmed totals.
- Every successful cast retains its own identity and start snapshot. Reconcile
  to a unique eligible successful cast using pre-cast GUID membership and a
  bounded timing window, not the most recent start. The match is an inference;
  the game does not return the cast GUID from GetLootSourceInfo. Ambiguous
  candidates are not arbitrarily assigned. Missing evidence is retained as
  incomplete, not silently counted. This remains diagnostic logic, not a
  production sampling algorithm.
- Item metadata includes the exact displayed name, item ID, required character
  level, actual item level, quality, class, subclass, and session-local aliases.
  Missing fields remain blank and are counted; exact links and raw GUIDs
  are not exported. Salvager state is sampled at successful cast and loot time.
  Snapshot metadata comes from client APIs and may be uncached, especially on
  first encounter.
- Confirmed rows have matching source/slot quantities, inventory disappearance,
  a unique cast candidate, a loot-close notification and known cast buff state.
  A status of confirmed describes available diagnostic evidence, not proof that
  the client exposed every material. Compare with Disenchanting Suite totals.
- Session summary includes unique successful casts, unique observed loot
  sources, confirmed/ambiguous/incomplete counts, unmatched casts/removals,
  missing metadata, legacy learner delta, material totals and confirmed counts
  by required-level band. "Observed" totals are best consistent snapshots
  including incomplete sources; "confirmed" totals only include confirmed rows.

## Verification

Run `lua5.1 tests/test_trace.lua` (or `texlua tests/test_trace.lua`) and the
upstream `lua5.1 herramientas/prueba_aprender.lua`. Offline mocks cover identical
item replacement, move-only updates, missing IDs, multi-material returns,
duplicate/partial loot observations, conflicting results, interrupted cast
ordering, loot before success, unknown metadata, absence of APIs, a bounded
trace, and a complete 265-item synthetic run. Live-client full-session behavior
and export UI still require validation before any production learner changes.
