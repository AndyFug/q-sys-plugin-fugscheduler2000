# FugScheduler 2000 Tests

Repeatable verification belongs under `tests/`; build and deployment utilities remain under `scripts/`.

## Test categories

- `qrc/` — live Q-SYS Designer emulator integration and acceptance tests using QRC.
- `unit/` — offline contract tests that do not require Designer or a Core.

## QRC acceptance tests

Run from the plugin repository root:

```bash
python3 tests/qrc/validate_week_patterns.py
python3 tests/qrc/validate_overrides.py
python3 tests/qrc/validate_override_dates.py
python3 tests/qrc/validate_overview.py
python3 tests/qrc/validate_pause_modes.py
python3 tests/qrc/validate_advance_next_event.py
python3 tests/qrc/validate_admin_backups.py
python3 tests/qrc/validate_cold_start.py
# Physical-Core test only; see prerequisites below.
python3 tests/qrc/validate_backup_file_isolation.py
python3 tests/qrc/validate_execution.py
python3 tests/qrc/validate_execution_plan_lifecycle.py
python3 tests/qrc/validate_execution_resolution.py
python3 tests/qrc/validate_execution_scale.py
python3 tests/qrc/validate_editor_runtime_budget.py
python3 tests/qrc/validate_clock_discontinuities.py
# Run shortly before local midnight; this intentionally waits for 00:00.
python3 tests/qrc/validate_execution_midnight.py
python3 tests/qrc/validate_logging.py
```

These tests manipulate the active plugin component. Before running them:

1. Confirm QRC reports `Platform = Emulator`, `State = Active`, and the intended FugScheduler test design (`fugscheduler_test` or the older `fugscheduler2000_test`).
2. Confirm the expected controls exist and both the plugin and runtime provider report `OK` with zero script errors.
3. Ensure the required design-time `.qplug` was deployed while emulation was stopped, then restart emulation before runtime deployment or testing.

`validate_execution.py` additionally requires the `ActionProvider` Text Controller connected to the plugin's `ActionSource` input. Slot-model updates require the fixture Scheduler Definition to be assigned to a Scheduler Slot before execution. It refuses to begin when Master Enable is already on. The test snapshots the provider's complete `code` source byte-for-byte, temporarily installs safe print callbacks plus one deliberately failing callback, validates explicit Event Action selection, in-place Attached Action reassignment, and disabled-by-default Add Action behavior, and restores and verifies the original provider source during guaranteed cleanup. It uses a genuine upcoming `HH:MM` edge, so allow up to roughly 95 seconds for the focused edge phase.

The execution test also inspects runtime-plan diagnostics in `GlobalSchedulerSlotStatus`: one plan per assigned Scheduler Slot, distinct stable Slot phases, independent timer poll counts, Scheduler/Event/Action counts, affected-plan generation replacement, and unrelated plan/timer preservation after a scoped edit. These fields are runtime-only and must remain absent from `ScheduleData`.

`validate_execution_scale.py` replaces the schedule temporarily with disabled assigned-Slot fixtures at 5 Definitions × 10 Events and the default-capacity maximum of 8 × 20. It measures QRC install elapsed time plus average/maximum poll, delayed-poll, and rebuild diagnostics. All Event Actions use a safe callback ID, every Slot remains disabled, and Master Enable must remain off. The test restores `ScheduleData` and `TestDateTime` byte-for-byte.

`validate_editor_runtime_budget.py` doubles the physical-Core workload shape to 14 Scheduler Definitions, 28 Day Patterns, 160 Events, and 160 Event Actions, with all eight available Slots assigned and enabled while Master Enable remains off. It performs a genuine Add Day Pattern editor transaction, verifies one revision and one-pattern growth, waits for deferred aggregate publication, checks script health, and restores `ScheduleData` plus `TestDateTime` byte-for-byte.

`validate_clock_discontinuities.py` uses the hidden emulator-only execution-clock offset to validate latest-Event late recovery, zero tolerance, stateful forward/backward reconciliation, persistent one-shot receipts, repeated-edge suppression, and runtime-reload suppression. It snapshots and restores `ScheduleData`, the receipt ledger, tolerance, clock offset, logging preferences, TestDateTime, and the complete Action Provider source. The offset is ignored on physical Cores and reset to zero whenever the runtime starts.

`validate_overview.py` validates eight stable Slot rows, filtered and forced-duplicate assignment behavior, unassigned Slot behavior, stable Slot Enable/Pause controls, Slot Inspector mirroring, the Unassign helper, and both visual and forced deletion guards.

`validate_pause_modes.py` keeps Master Enable off while validating Manual, Duration, Until Time, Next Event, and Through Day configuration; immediate active-intent re-arming; persisted target snapshots; schedule-edit retargeting; stable per-Slot controls; aggregate pause status; reload persistence; and byte-for-byte restoration.

`validate_advance_next_event.py` temporarily installs safe Action callbacks; validates idempotent Restore Schedule State; advances and restores an enabled Slot through both Inspector and stable per-Slot controls; verifies wall-clock re-anchoring, startup-enabled state restoration, retained one-shot receipts, pause clearing, persisted occurrence identity, and scheduled-edge suppression; then restores ScheduleData plus Action Provider source byte-for-byte.

`validate_admin_backups.py` validates persistent schema-v2 Saved Configurations, opaque `scheduleJson`, metadata-only selection, automatic post-startup list restoration, overwrite confirmation/cancellation, complete clipboard validation and isolation, guarded confirmed load, deletion, the ten-entry limit, disabled Emulator file actions, and byte-for-byte restoration.

`validate_cold_start.py` installs a temporary production-sized ten-entry opaque catalogue, reloads the plugin runtime, verifies phased essential startup followed by deferred metadata-only catalogue refresh, and restores the original catalogue byte-for-byte.

Offline backup-contract coverage is directly runnable with:

```bash
python3 tests/unit/test_backup_runtime_contract.py
python3 tests/unit/test_editor_runtime_budget_contract.py
python3 tests/unit/test_one_shot_ledger_contract.py
python3 tests/unit/test_restore_schedule_contract.py
```

The backup contract test rejects duplicate implementations and checks that essential startup does not synchronously decode the catalogue, catalogue and filename-browser refreshes are deferred, successful configuration actions schedule file refreshes, readable export filenames omit UUIDs and sanitise unsafe characters, selection does not parse schedules, file refresh is filename-only, selected-file validation precedes catalogue persistence and confirmed-load arming, physical file import bypasses the clipboard and direct live installation, and clipboard import cannot change live `ScheduleData`.

The editor runtime-budget contract prevents large `ScheduleData` and aggregate-status JSON strings from being expanded into thousands of ListBox choices, requires medium-large Event and Event Action workloads to use deferred status/UI publication, and caps each deferred resolution slice at two Schedulers.

The one-shot ledger contract test reproduces the malformed physical-Core JSON fixture, checks legacy-key migration, and prevents control-character separators from returning to persisted receipt identities.

The Restore Schedule contract test checks the Inspector and stable per-Slot controls, idempotent advance-marker clearing, wall-clock cursor re-anchoring, startup-enabled state restoration, one-shot suppression, and both event-handler paths.

`validate_backup_file_isolation.py` is a physical-Core-only regression for a pre-provisioned corrupt `.json` fixture. It refuses to run without explicit `QSYS_HOST`, `QSYS_DESIGN_NAME`, and `FUGSCHEDULER_CORRUPT_BACKUP_FILE` environment variables, requires Master Enable off, and verifies that importing the selected corrupt file changes neither live `ScheduleData`, the catalogue, nor the clipboard. Run it only on a safe non-production physical-Core test design; it does not deploy plugin code or create/delete files.

`validate_execution_plan_lifecycle.py` explicitly assigns and removes a Scheduler Slot plan, verifies that its independent timer polls, waits through multiple former timer periods after deletion, and confirms that an unaffected plan retains its generation and timer phase while continuing to poll.

`validate_execution_resolution.py` keeps execution disabled while exercising detached `TestDateTime` resolution across midnight, an inclusive Override boundary, and a 121-day empty Day Pattern range. It verifies dated occurrence identity and restores both changed persistent controls byte-for-byte.

`validate_execution_midnight.py` is a long-running acceptance test that must start 20 seconds to 25 minutes before the emulator's local midnight. It installs one safe temporary Scheduler, arms execution, and waits for genuine 23:59 and 00:00 Events without changing any clock. Do not interrupt it after fixture installation; if the harness is forcibly killed, immediately disable `AutomaticExecutionEnabled` and restore the saved fixture controls before any further testing.

`TestDateTime` is a developer-only deterministic resolver preview; live execution polling uses Core-local `os.time()`. Runtime start, Master Enable, and Scheduler Slot enable clear it before normal operational status is shown. `ExecutionTestClockOffsetSeconds` is a separate hidden emulator-only execution seam used by the discontinuity test; it is ignored on physical Cores and reset to zero on every runtime start. Do not change the host, emulator, or Core clock to test jumps.

`validate_logging.py` checks normalized numeric preference IDs, basic Debug Output filtering through `log.history`, unconditional bounded DiagnosticLog routing, and preference handlers. Core Event Log visibility still requires a brief Designer observation because the current test design does not expose an Event Log component through QRC.

Each stateful QRC test must:

- save the original persistent control text before mutation, including presentation preferences used by the test
- create temporary Scheduler-scoped test data rather than altering user configuration in place
- use `try/finally` restoration
- restore `ScheduleData` and any changed persistent preference controls byte-for-byte, not merely to equivalent decoded values
- verify restoration before reporting success
- leave momentary controls false and Master Enable off unless execution is explicitly under test
- fail clearly if the expected active emulator design cannot be identified

Record completed acceptance findings and assertion counts in `PHASE1_VALIDATION.md`.
