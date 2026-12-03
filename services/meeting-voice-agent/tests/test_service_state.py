"""Fallback tier reporting to Core (core task 01a223a2 stage 3)."""

import asyncio
from types import SimpleNamespace
from unittest.mock import MagicMock

import pytest

from meeting_voice_agent import service_state


def test_tier_from_availability():
    assert service_state.tier([True, True]) == "normal"
    assert service_state.tier([True, False]) == "normal"
    assert service_state.tier([False, True]) == "switched"
    assert service_state.tier([False, False]) == "down"
    assert service_state.tier([]) == "down"


def test_unknown_kind_is_refused():
    with pytest.raises(ValueError):
        service_state.ServiceReporter("llm", [], MagicMock(), "m")


def test_each_tier_change_is_reported_once_through_meeting_activity_push():
    primary, backup = object(), object()
    calls = []

    async def call_tool(name, args):
        calls.append((name, args))
        return {}

    async def run():
        reporter = service_state.ServiceReporter("tts", [primary, backup], call_tool, "meet-1")
        for backend, available in [
            (primary, False),  # switched
            (primary, False),  # same tier: no report
            (backup, False),  # down
            (primary, True),  # normal again
            (object(), False),  # not ours: ignored
        ]:
            event = SimpleNamespace(tts=backend, available=available)
            task = reporter.on_availability_changed(event)
            if task is not None:
                await task

    asyncio.run(run())
    assert [args["service"]["tier"] for _name, args in calls] == ["switched", "down", "normal"]
    assert {name for name, _args in calls} == {"meeting_activity_push"}
    assert calls[0][1] == {"meeting_id": "meet-1", "service": {"kind": "tts", "tier": "switched"}}


def test_a_failed_report_never_raises():
    async def call_tool(_name, _args):
        raise RuntimeError("core unreachable")

    async def run():
        primary = object()
        reporter = service_state.ServiceReporter("stt", [primary, object()], call_tool, "m")
        await reporter.on_availability_changed(SimpleNamespace(stt=primary, available=False))
        return reporter.last_tier

    assert asyncio.run(run()) == "switched"


def test_attach_is_a_noop_for_a_single_backend_or_no_meeting():
    plain = MagicMock(spec=["on"])  # no _stt_instances: a single backend
    assert service_state.attach(plain, "stt", MagicMock(), "m") is None
    adapter = MagicMock()
    adapter._stt_instances = [object(), object()]
    assert service_state.attach(adapter, "stt", MagicMock(), None) is None
    assert service_state.attach(adapter, "stt", None, "m") is None
    reporter = service_state.attach(adapter, "stt", MagicMock(), "m")
    adapter.on.assert_called_once_with("stt_availability_changed", reporter.on_availability_changed)
