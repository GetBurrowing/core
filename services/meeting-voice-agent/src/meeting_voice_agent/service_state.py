"""Report the speech backends' fallback state to Core (core task 01a223a2 stage 3).

When `backends.build_stt` / `build_tts` wrap the primary in a livekit-agents
`FallbackAdapter`, the adapter emits `stt_availability_changed` /
`tts_availability_changed` as backends go down and come back. This module
turns those events into one tier per kind and reports each change to Core
over the session's existing MCP connection, through the `meeting_activity_push`
tool's optional `service` argument. No new Core tool.

Tiers, from which backends are available:
- the primary is up: `normal`;
- the primary is down and a backup is up: `switched`;
- nothing is up: `down`.

`stt` is the assistant hearing the room; `tts` is its spoken replies. Core
maps them onto the meeting's assistant and spoken-replies notices.
"""

from __future__ import annotations

import asyncio
import logging
from collections.abc import Awaitable, Callable

logger = logging.getLogger(__name__)

TOOL_NAME = "meeting_activity_push"
EVENTS = {"stt": "stt_availability_changed", "tts": "tts_availability_changed"}

ToolCaller = Callable[[str, dict], Awaitable[dict]]


def tier(available: list[bool]) -> str:
    """The tier for an ordered availability list (primary first)."""
    if not available:
        return "down"
    if available[0]:
        return "normal"
    if any(available[1:]):
        return "switched"
    return "down"


class ServiceReporter:
    """Tracks one adapter's backends and reports each tier change once."""

    def __init__(self, kind: str, backends: list, call_tool: ToolCaller, meeting_id: str):
        if kind not in EVENTS:
            raise ValueError(f"unknown service kind: {kind!r}")
        self.kind = kind
        self.meeting_id = meeting_id
        self._call_tool = call_tool
        self._backends = list(backends)
        self._available = [True] * len(self._backends)
        self.last_tier = "normal"

    def on_availability_changed(self, event) -> asyncio.Future | None:
        """Handler for the adapter's availability event; returns the report task, if any."""
        backend = getattr(event, self.kind, None)
        for index, candidate in enumerate(self._backends):
            if candidate is backend:
                self._available[index] = bool(event.available)
                break
        else:
            return None
        new_tier = tier(self._available)
        if new_tier == self.last_tier:
            return None
        self.last_tier = new_tier
        return asyncio.ensure_future(self.report(new_tier))

    async def report(self, new_tier: str) -> None:
        args = {"meeting_id": self.meeting_id, "service": {"kind": self.kind, "tier": new_tier}}
        try:
            await self._call_tool(TOOL_NAME, args)
        except Exception as exc:  # never let a report break the session
            logger.warning(
                "service_state report failed kind=%s tier=%s: %s", self.kind, new_tier, exc
            )


def attach(adapter, kind: str, call_tool: ToolCaller | None, meeting_id: str | None):
    """Attach a reporter to a FallbackAdapter; a no-op for a single backend or no meeting."""
    # livekit-agents keeps the ordered backends on the adapter (primary first).
    backends = getattr(adapter, "_stt_instances" if kind == "stt" else "_tts_instances", None)
    if call_tool is None or not meeting_id or not backends or not hasattr(adapter, "on"):
        return None
    reporter = ServiceReporter(kind, backends, call_tool, meeting_id)
    adapter.on(EVENTS[kind], reporter.on_availability_changed)
    return reporter
