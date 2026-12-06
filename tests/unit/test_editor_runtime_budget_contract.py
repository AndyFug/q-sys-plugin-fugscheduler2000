#!/usr/bin/env python3
"""Offline regression checks for bounded editor refresh work on physical Cores."""

from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RUNTIME = ROOT / "src/runtime.lua"
CONTROLS = ROOT / "src/controls.lua"


def function_body(source: str, name: str) -> str:
    marker = f"function FugSchedulerRuntime.{name}("
    start = source.index(marker)
    match = re.search(r"\nfunction FugSchedulerRuntime\.[A-Za-z0-9_]+\(", source[start + len(marker):])
    end = len(source) if match is None else start + len(marker) + match.start()
    return source[start:end]


def main() -> None:
    source = RUNTIME.read_text()
    controls_source = CONTROLS.read_text()
    set_text = function_body(source, "setText")
    install = function_body(source, "installValidatedSchedule")
    deferred = function_body(source, "deferInstalledScheduleRefresh")
    commit = function_body(source, "commitScheduleEdit")

    if 'ScheduleData = "ScheduleDataViewer"' in set_text:
        raise AssertionError("ScheduleData must not be expanded into thousands of ListBox choices")
    if 'GlobalSchedulerSlotStatus = "GlobalSchedulerSlotStatusViewer"' in set_text:
        raise AssertionError("aggregate status JSON must not be expanded into ListBox choices")
    if 'refreshLineViewer("ScheduleDataViewer"' in source:
        raise AssertionError("ScheduleData viewer refreshes must stay out of runtime transaction paths")
    if 'Name = "ScheduleDataViewer"' in controls_source:
        raise AssertionError("the unused ScheduleData ListBox control must not return")
    if 'Name = "GlobalSchedulerSlotStatusViewer"' in controls_source:
        raise AssertionError("the unused aggregate-status ListBox control must not return")

    event_threshold = re.search(r"deferredRefreshEventThreshold = (\d+)", source)
    action_threshold = re.search(r"deferredRefreshActionThreshold = (\d+)", source)
    if not event_threshold or int(event_threshold.group(1)) > 64:
        raise AssertionError("medium-large Event workloads must use deferred publication")
    if not action_threshold or int(action_threshold.group(1)) > 64:
        raise AssertionError("medium-large Event Action workloads must use deferred publication")
    if "deferredRefreshEventThreshold" not in install or "deferredRefreshActionThreshold" not in install:
        raise AssertionError("schedule installation must apply both deferred-work thresholds")
    if "state.index + 1" not in deferred:
        raise AssertionError("deferred resolution must process at most two Schedulers per callback slice")
    if commit.count("Timer.CallAfter") < 3 or "editTransactionPending" not in commit:
        raise AssertionError("large full-model editor transactions must be sliced and guarded")
    if "encodeCompactJson(persisted)" not in commit:
        raise AssertionError("ScheduleData commits must use compact machine-readable JSON")

    print("SUCCESS: editor runtime-budget contract checks passed")


if __name__ == "__main__":
    main()
