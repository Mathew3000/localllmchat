"""
WebSocket connection hub.

Manages all active WebSocket connections keyed by user_id, and tracks
background generation tasks keyed by conversation_id.

If a device disconnects mid-generation the task keeps running and stores
the result to the DB. When the device reconnects and asks for the
conversation it will receive the completed message.
"""

import asyncio
from collections import defaultdict

from fastapi import WebSocket


class ConnectionManager:
    def __init__(self) -> None:
        # user_id -> set of live WebSocket connections (multi-device)
        self._connections: dict[str, set[WebSocket]] = defaultdict(set)
        # conversation_id -> background asyncio.Task
        self._tasks: dict[str, asyncio.Task] = {}
        # "conv_id:call_id" -> asyncio.Future[dict]  (tool-result relay)
        self._tool_futures: dict[str, "asyncio.Future[dict]"] = {}
        # conversation_id -> user_id (for generation_start replay on reconnect)
        self._conv_user: dict[str, str] = {}
        # conversation_id -> running context-compaction task
        self._compactions: dict[str, asyncio.Task] = {}
        # conversation_id -> id of the message currently being streamed
        self._stream_msg: dict[str, str] = {}

    # ── Connection lifecycle ──────────────────────────────────────────────────

    async def connect(self, user_id: str, ws: WebSocket) -> None:
        await ws.accept()
        self._connections[user_id].add(ws)
        # Replay generation_start for every in-progress generation belonging to
        # this user so that reconnecting clients and second devices can pick up
        # live streams without missing the original event.
        for conv_id, uid in list(self._conv_user.items()):
            if uid == user_id and self.is_generating(conv_id):
                try:
                    await ws.send_json({
                        "type": "generation_start",
                        "conversation_id": conv_id,
                        # Lets the client find the bubble (needed when an
                        # existing reply is being continued).
                        "message_id": self._stream_msg.get(conv_id, ""),
                    })
                except Exception:
                    pass

    def disconnect(self, user_id: str, ws: WebSocket) -> None:
        self._connections[user_id].discard(ws)

    # ── Broadcast to all devices for a user ──────────────────────────────────

    async def send(self, user_id: str, data: dict) -> None:
        """Send JSON to every active connection for this user."""
        dead: set[WebSocket] = set()
        for ws in list(self._connections.get(user_id, set())):
            try:
                await ws.send_json(data)
            except Exception:
                dead.add(ws)
        self._connections[user_id] -= dead

    # ── Generation task lifecycle ─────────────────────────────────────────────

    def register_task(
        self, conversation_id: str, task: asyncio.Task, user_id: str = ""
    ) -> None:
        self._tasks[conversation_id] = task
        if user_id:
            self._conv_user[conversation_id] = user_id

    def unregister_task(self, conversation_id: str) -> None:
        self._tasks.pop(conversation_id, None)
        self._conv_user.pop(conversation_id, None)
        self._stream_msg.pop(conversation_id, None)

    def set_streaming_message(self, conversation_id: str, message_id: str) -> None:
        self._stream_msg[conversation_id] = message_id

    def cancel_task(self, conversation_id: str) -> None:
        task = self._tasks.pop(conversation_id, None)
        if task and not task.done():
            task.cancel()
        self.cancel_tool_futures(conversation_id)

    def is_generating(self, conversation_id: str) -> bool:
        task = self._tasks.get(conversation_id)
        return task is not None and not task.done()

    # ── Background compaction ─────────────────────────────────────────────────

    def register_compaction(self, conversation_id: str, task: asyncio.Task) -> None:
        self._compactions[conversation_id] = task
        task.add_done_callback(
            lambda t, cid=conversation_id: (
                self._compactions.pop(cid, None)
                if self._compactions.get(cid) is t
                else None
            )
        )

    def is_compacting(self, conversation_id: str) -> bool:
        task = self._compactions.get(conversation_id)
        return task is not None and not task.done()

    async def wait_compaction(self, conversation_id: str, timeout: float) -> None:
        """Wait for a running compaction so the next request uses its result.

        Gives up after `timeout`; the compaction keeps running and the request
        simply goes out uncompacted.
        """
        task = self._compactions.get(conversation_id)
        if task is None or task.done():
            return
        try:
            await asyncio.wait_for(asyncio.shield(task), timeout)
        except asyncio.CancelledError:
            if task.done():
                return
            raise
        except Exception:
            pass

    # ── Tool-result relay ─────────────────────────────────────────────────────

    def create_tool_result_future(
        self, conv_id: str, call_id: str
    ) -> "asyncio.Future[dict]":
        """Register a future that resolves when the client returns a tool result."""
        key = f"{conv_id}:{call_id}"
        loop = asyncio.get_event_loop()
        fut: asyncio.Future[dict] = loop.create_future()
        self._tool_futures[key] = fut
        return fut

    def resolve_tool_result(self, conv_id: str, call_id: str, result: dict) -> None:
        """Called by the WS router when the client sends a tool_result message."""
        key = f"{conv_id}:{call_id}"
        fut = self._tool_futures.pop(key, None)
        if fut and not fut.done():
            fut.set_result(result)

    def cancel_tool_futures(self, conv_id: str) -> None:
        """Cancel all pending tool futures for a conversation (on cancel / error)."""
        prefix = f"{conv_id}:"
        keys = [k for k in list(self._tool_futures) if k.startswith(prefix)]
        for key in keys:
            fut = self._tool_futures.pop(key, None)
            if fut and not fut.done():
                fut.cancel()


# Module-level singleton shared across all routers / services.
hub = ConnectionManager()
