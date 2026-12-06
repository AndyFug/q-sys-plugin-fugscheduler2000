#!/usr/bin/env python3
"""Validate a Day Pattern editor transaction at the physical-Core workload shape."""

from __future__ import annotations

import json
import subprocess
import time
from pathlib import Path

HOST = "10.211.55.4"
COMPONENT = "AndyFugFugScheduler2000"
RUNTIME_PROVIDER = "SchedulerRuntimeProvider"
ROOT = Path(__file__).resolve().parents[2]
QRC = ROOT.parent / ".agents/skills/qsys-deploy/scripts/qsys-qrc.cjs"
EVENT_COUNTS = [4, 18, 4, 48, 4, 2, 0] * 2
ASSIGNED_SLOT_COUNT = 8
TOTAL_EVENT_COUNT = sum(EVENT_COUNTS)
ASSIGNED_EVENT_COUNT = sum(EVENT_COUNTS[:ASSIGNED_SLOT_COUNT])

assertions: list[str] = []


def qrc(*args: str) -> object:
    result = subprocess.run(
        ["node", str(QRC), "--host", HOST, *args],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip() or result.stdout.strip())
    return json.loads(result.stdout)


def check(condition: bool, label: str) -> None:
    if not condition:
        raise AssertionError(label)
    assertions.append(label)
    print(f"PASS {len(assertions):02d}: {label}")


def ensure_expected_design(label: str) -> None:
    status = qrc("status")
    check(
        status["Platform"] == "Emulator"
        and status["State"] == "Active"
        and status.get("IsEmulator") is True,
        f"{label}: expected active Emulator",
    )
    check(status["DesignName"] == "fugscheduler2000_test", f"{label}: expected design is active")


def controls(*names: str, component: str = COMPONENT) -> dict[str, dict]:
    result = qrc("get", component, *names)
    return {item["Name"]: item for item in result["Controls"]}


def set_value(name: str, value: object, delay: float = 0.2) -> None:
    qrc("set", COMPONENT, name, json.dumps(value, separators=(",", ":")))
    time.sleep(delay)


def press(name: str, settle: float = 0.4) -> None:
    set_value(name, True, 0.1)
    set_value(name, False, settle)


def workload_fixture() -> dict:
    weekdays = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    schedulers = []
    for scheduler_index, event_count in enumerate(EVENT_COUNTS, start=1):
        scheduler_id = f"budget-scheduler-{scheduler_index}"
        primary_day_id = f"budget-day-{scheduler_index}-a"
        spare_day_id = f"budget-day-{scheduler_index}-b"
        week_id = f"budget-week-{scheduler_index}"
        events = []
        for event_index in range(event_count):
            minutes = (event_index * 29) % 1440
            events.append({
                "id": f"budget-event-{scheduler_index}-{event_index + 1}",
                "label": f"Budget Event {event_index + 1}",
                "time": f"{minutes // 60:02d}:{minutes % 60:02d}",
                "actions": [{
                    "actionId": "Callback1",
                    "enabled": True,
                    "oneShot": False,
                    "fireOnStartup": False,
                    "fireOnResume": False,
                }],
            })
        schedulers.append({
            "id": scheduler_id,
            "label": f"Budget Scheduler {scheduler_index}",
            "defaultWeekPatternId": week_id,
            "dayPatterns": [
                {"id": primary_day_id, "label": "Primary Day", "events": events},
                {"id": spare_day_id, "label": "Spare Day", "events": []},
            ],
            "weekPatterns": [{
                "id": week_id,
                "label": "Default Week",
                "days": {weekday: primary_day_id for weekday in weekdays},
            }],
            "overrides": [],
        })
    slots = []
    for slot_number in range(1, 9):
        if slot_number <= ASSIGNED_SLOT_COUNT:
            slots.append({
                "slot": slot_number,
                "schedulerId": schedulers[slot_number - 1]["id"],
                "enabled": True,
                "paused": False,
                "pauseMode": "Manual",
                "pauseDurationMinutes": 60,
                "pauseUntilTime": "",
            })
        else:
            slots.append({
                "slot": slot_number,
                "enabled": False,
                "paused": False,
                "pauseMode": "Manual",
                "pauseDurationMinutes": 60,
                "pauseUntilTime": "",
            })
    return {"schemaVersion": 2, "revision": 700, "schedulerSlots": slots, "schedulers": schedulers}


def main() -> None:
    ensure_expected_design("preflight")
    initial = controls(
        "ScheduleData", "TestDateTime", "AutomaticExecutionEnabled",
        "script.status", "script.error.count",
    )
    runtime_health = controls("script.status", "script.error.count", component=RUNTIME_PROVIDER)
    check(
        initial["script.status"]["String"] == "OK"
        and initial["script.error.count"]["Value"] == 0
        and runtime_health["script.status"]["String"] == "OK"
        and runtime_health["script.error.count"]["Value"] == 0,
        "plugin and runtime provider are healthy before editor-budget testing",
    )
    check(initial["AutomaticExecutionEnabled"]["Value"] < 0.5, "Master Enable is off")

    original_schedule = initial["ScheduleData"]["String"]
    original_test_time = initial["TestDateTime"]["String"]

    try:
        set_value("TestDateTime", "", 0.2)
        fixture = workload_fixture()
        set_value("ScheduleData", json.dumps(fixture, separators=(",", ":")), 3.2)
        installed = controls("ScheduleData", "ScheduleStatus", "script.status", "script.error.count")
        installed_model = json.loads(installed["ScheduleData"]["String"])
        check(len(installed_model["schedulers"]) == 14, "fixture has fourteen Scheduler Definitions")
        check(
            sum(len(scheduler["dayPatterns"]) for scheduler in installed_model["schedulers"]) == 28,
            "fixture has twenty-eight Day Patterns",
        )
        check(
            sum(
                len(day_pattern["events"])
                for scheduler in installed_model["schedulers"]
                for day_pattern in scheduler["dayPatterns"]
            ) == TOTAL_EVENT_COUNT,
            "fixture has one hundred and sixty Events",
        )

        set_value(
            "SchedulerDefinitionSelect",
            json.dumps({"Text": "Budget Scheduler 1", "Id": "budget-scheduler-1"}, separators=(",", ":")),
            0.4,
        )
        before_revision = installed_model["revision"]
        started = time.perf_counter()
        press("AddDayPattern", 0.8)
        transaction_seconds = time.perf_counter() - started
        immediate = controls("ScheduleData", "DayPatternEditorStatus", "script.status", "script.error.count")
        edited_model = json.loads(immediate["ScheduleData"]["String"])
        edited_scheduler = next(item for item in edited_model["schedulers"] if item["id"] == "budget-scheduler-1")
        check(edited_model["revision"] == before_revision + 1, "Day Pattern edit commits one revision")
        check(len(edited_scheduler["dayPatterns"]) == 3, "edited Scheduler gains exactly one Day Pattern")
        check(
            immediate["script.status"]["String"] == "OK" and immediate["script.error.count"]["Value"] == 0,
            "plugin remains healthy immediately after the editor transaction",
        )
        check("Day Pattern added committed" in immediate["DayPatternEditorStatus"]["String"], "editor reports the committed Day Pattern")
        print(f"METRIC editor_transaction_seconds={transaction_seconds:.6f}")

        time.sleep(2.5)
        final_workload = controls("ScheduleData", "GlobalSchedulerSlotStatus", "script.status", "script.error.count")
        status = json.loads(final_workload["GlobalSchedulerSlotStatus"]["String"])
        check(
            status["performance"]["eventCount"] == ASSIGNED_EVENT_COUNT,
            "deferred status reports every Event in the eight assigned Scheduler plans",
        )
        check(
            status["performance"]["actionCount"] == ASSIGNED_EVENT_COUNT,
            "deferred status reports every Event Action in the eight assigned Scheduler plans",
        )
        check(
            final_workload["script.status"]["String"] == "OK" and final_workload["script.error.count"]["Value"] == 0,
            "plugin remains healthy after deferred publication",
        )
    finally:
        ensure_expected_design("cleanup")
        set_value("AutomaticExecutionEnabled", False, 0.2)
        set_value("ScheduleData", original_schedule, 3.2)
        set_value("TestDateTime", original_test_time, 0.2)
        restored = controls(
            "ScheduleData", "TestDateTime", "AutomaticExecutionEnabled",
            "AddDayPattern", "script.status", "script.error.count",
        )
        runtime_final = controls("script.status", "script.error.count", component=RUNTIME_PROVIDER)
        check(restored["ScheduleData"]["String"] == original_schedule, "ScheduleData restored byte-for-byte")
        check(restored["TestDateTime"]["String"] == original_test_time, "TestDateTime restored byte-for-byte")
        check(restored["AutomaticExecutionEnabled"]["Value"] < 0.5, "Master Enable remains off")
        check(restored["AddDayPattern"]["Value"] < 0.5, "Add Day Pattern button is released")
        check(
            restored["script.status"]["String"] == "OK"
            and restored["script.error.count"]["Value"] == 0
            and runtime_final["script.status"]["String"] == "OK"
            and runtime_final["script.error.count"]["Value"] == 0,
            "plugin and runtime provider finish healthy",
        )

    print(f"Completed {len(assertions)} assertions with restoration confirmed.")


if __name__ == "__main__":
    main()
