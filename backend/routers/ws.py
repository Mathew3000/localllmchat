"""
WebSocket endpoint: /ws?token=<JWT>

Client → Server messages:
  {"type": "ping"}
  {"type": "send_message", "conversation_id": "...", "content": "...", "images": [...],
                           "message_id": "...", "tools": [...]}
  {"type": "tool_result",  "conversation_id": "...", "call_id": "...", "content": "...",
                           "is_error": false}
  {"type": "cancel", "conversation_id": "..."}

Server → Client messages:
  {"type": "pong"}
  {"type": "generation_start",  "conversation_id": "...", "message_id": "..."}
  {"type": "token",             "conversation_id": "...", "message_id": "...", "content": "..."}
  {"type": "tool_call",         "conversation_id": "...", "message_id": "...",
                                "call_id": "...", "name": "...", "arguments": "..."}
  {"type": "message_complete",  "conversation_id": "...", "message": {...}}
  {"type": "cancelled",         "conversation_id": "..."}
  {"type": "error",             "conversation_id": "...", "detail": "..."}
"""

import asyncio
import json
import uuid
from datetime import datetime, timezone

import jwt
from fastapi import APIRouter, Query, WebSocket, WebSocketDisconnect
from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from auth import decode_token, decrypt_value
from database import AsyncSessionLocal
from models import Conversation, Message, User, UserSettings
from routers.settings import _decrypt_settings
from services.llm import _memory_cache, run_generation
from services import compaction
from routers.conversations import PRETITLED, request_title
from services.ws_hub import hub

router = APIRouter(tags=["websocket"])

# Maximum WebSocket message size (bytes). Messages larger than this are silently
# dropped to prevent memory exhaustion from a malicious or buggy client.
_MAX_WS_MSG_BYTES = 10 * 1024 * 1024  # 10 MB
# Maximum number of images per message.
_MAX_IMAGES = 20


async def _auth(token: str) -> tuple[User, AsyncSession]:
    """Validate JWT and return the user + a fresh DB session."""
    db = AsyncSessionLocal()
    try:
        payload = decode_token(token)
        user_id: str | None = payload.get("sub")
        if not user_id:
            raise ValueError("missing sub")
        # Refresh tokens must not be used as WebSocket access tokens.
        if payload.get("type") == "refresh":
            raise ValueError("refresh token used as access token")
        user = await db.get(User, user_id)
        if not user:
            raise ValueError("user not found")
        return user, db
    except (jwt.InvalidTokenError, ValueError):
        await db.close()
        raise


PRETITLE_TIMEOUT_S = 90.0


def _apply_thinking_effort(conv: Conversation, msg: dict) -> bool:
    """Store the thinking level the client sent with a request, if any."""
    from services.llm import THINKING_EFFORTS
    effort = msg.get("thinking_effort")
    if not isinstance(effort, str) or effort.lower() not in THINKING_EFFORTS:
        return False
    conv.thinking_effort = effort.lower()
    return True


async def _pretitle(task_db, conv_id: str, settings: dict, first_message: str) -> None:
    """Generate the title *before* the first response.

    llama.cpp runs a single slot: a title request sent after the response
    overwrites the freshly built prompt cache. Before the response there is
    nothing worth keeping, so it is free. Failures are ignored (the client
    falls back to its own generate-title call).
    """
    if not first_message.strip():
        return
    try:
        n_user = (await task_db.execute(
            select(func.count()).select_from(Message).where(
                Message.conversation_id == conv_id, Message.role == "user")
        )).scalar_one()
        if n_user != 1:
            return
        # No reply (and no prompt cache) exists yet, so waiting is free. A cold
        # llama.cpp server can need well over 15 s for its first request.
        title = await request_title(settings, first_message, timeout=PRETITLE_TIMEOUT_S)
        conv = await task_db.get(Conversation, conv_id)
        if conv is not None:
            conv.title = title
            await task_db.commit()
            PRETITLED[conv_id] = title
    except Exception:
        pass



@router.websocket("/ws")
async def websocket_endpoint(
    websocket: WebSocket,
    token: str = Query(...),
):
    try:
        user, db = await _auth(token)
    except Exception:
        await websocket.close(code=1008)  # Policy violation — bad token
        return

    await hub.connect(user.id, websocket)

    try:
        while True:
            raw = await websocket.receive_text()

            # Drop oversized messages immediately.
            if len(raw.encode("utf-8")) > _MAX_WS_MSG_BYTES:
                await websocket.send_json(
                    {"type": "error", "detail": "Message too large"}
                )
                continue

            try:
                msg = json.loads(raw)
            except json.JSONDecodeError:
                continue

            msg_type = msg.get("type")

            # ── Ping / keepalive ──────────────────────────────────────────────
            if msg_type == "ping":
                await websocket.send_json({"type": "pong"})

            # ── Send message + trigger generation ─────────────────────────────
            elif msg_type == "send_message":
                conv_id: str | None = msg.get("conversation_id")
                content: str = msg.get("content", "")
                images: list[str] = msg.get("images", [])
                client_msg_id: str | None = msg.get("message_id")
                # OpenAI-format tools array sent by the Flutter client.
                tools: list[dict] = msg.get("tools", [])
                # Optional user-memory context pre-fetched by the client.
                memory_context: str | None = msg.get("memory_context") or None
                # Client's local datetime string (avoids UTC bias on the server).
                client_datetime: str | None = msg.get("client_datetime") or None
                # Active personality's system prompt (overrides stored global one).
                system_prompt: str | None = msg.get("system_prompt")
                # IDs of MCP servers enabled for the active personality; None
                # means no restriction (legacy conversations without a
                # personality assigned).
                active_mcp_server_ids: list[str] | None = msg.get(
                    "active_mcp_server_ids"
                )

                # Clamp image count to prevent unbounded memory use.
                if len(images) > _MAX_IMAGES:
                    images = images[:_MAX_IMAGES]

                if not conv_id:
                    await websocket.send_json(
                        {"type": "error", "detail": "conversation_id required"}
                    )
                    continue

                conv = await db.get(Conversation, conv_id)
                if conv is None or conv.user_id != user.id:
                    await websocket.send_json(
                        {"type": "error", "detail": "Conversation not found"}
                    )
                    continue

                # Persist the user message
                user_msg = Message(
                    id=client_msg_id or str(uuid.uuid4()),
                    conversation_id=conv_id,
                    role="user",
                    content=content,
                    images=images,
                    created_at=datetime.now(timezone.utc),
                )
                db.add(user_msg)
                conv.updated_at = datetime.now(timezone.utc)
                _apply_thinking_effort(conv, msg)
                await db.commit()

                # Load settings for this user and decrypt sensitive fields.
                us = await db.get(UserSettings, user.id)
                raw_data = dict(us.data) if us else {}
                settings_data = _decrypt_settings(raw_data)

                # Cancel any in-flight generation for this conversation
                hub.cancel_task(conv_id)

                # Spawn background generation task with its own DB session
                async def _generate(
                    cid: str = conv_id,
                    uid: str = user.id,
                    s: dict = settings_data,
                    t: list[dict] = tools,
                    mc: str | None = memory_context,
                    cdt: str | None = client_datetime,
                    sp: str | None = system_prompt,
                    ams: list[str] | None = active_mcp_server_ids,
                    fm: str = content,
                ) -> None:
                    task_db = AsyncSessionLocal()
                    try:
                        await _pretitle(task_db, cid, s, fm)
                        await run_generation(
                            task_db, uid, cid, s, tools=t, memory_context=mc,
                            client_datetime=cdt, system_prompt_override=sp,
                            active_mcp_server_ids=ams,
                        )
                    finally:
                        await task_db.close()
                        hub.unregister_task(cid)

                task = asyncio.create_task(_generate())
                hub.register_task(conv_id, task, user.id)

            # ── Tool result from client (MCP relay) ───────────────────────────
            elif msg_type == "tool_result":
                call_id: str | None = msg.get("call_id")
                conv_id = msg.get("conversation_id")
                tool_content: str = msg.get("content", "")
                is_error: bool = bool(msg.get("is_error", False))
                if call_id and conv_id:
                    hub.resolve_tool_result(
                        conv_id,
                        call_id,
                        {"content": tool_content, "is_error": is_error},
                    )

            # ── Continue a reply that hit the max-tokens limit ────────────────
            elif msg_type == "continue_message":
                conv_id = msg.get("conversation_id")
                message_id = msg.get("message_id")
                conv = await db.get(Conversation, conv_id) if conv_id else None
                if conv is None or conv.user_id != user.id or not message_id:
                    await websocket.send_json(
                        {"type": "error", "detail": "Conversation not found"}
                    )
                    continue
                if _apply_thinking_effort(conv, msg):
                    await db.commit()
                us = await db.get(UserSettings, user.id)
                settings_data = _decrypt_settings(dict(us.data) if us else {})
                hub.cancel_task(conv_id)

                async def _continue(
                    cid: str = conv_id,
                    uid: str = user.id,
                    s: dict = settings_data,
                    mid: str = message_id,
                    t: list[dict] = msg.get("tools", []),
                    sp: str | None = msg.get("system_prompt"),
                    ams: list[str] | None = msg.get("active_mcp_server_ids"),
                ) -> None:
                    task_db = AsyncSessionLocal()
                    try:
                        await run_generation(
                            task_db, uid, cid, s, tools=t,
                            system_prompt_override=sp,
                            active_mcp_server_ids=ams,
                            continue_message_id=mid,
                        )
                    finally:
                        await task_db.close()
                        hub.unregister_task(cid)

                task = asyncio.create_task(_continue())
                hub.register_task(conv_id, task, user.id)

            # ── Manual "compact now" ──────────────────────────────────────────
            elif msg_type == "compact":
                conv_id = msg.get("conversation_id")
                conv = await db.get(Conversation, conv_id) if conv_id else None
                if conv is None or conv.user_id != user.id:
                    await websocket.send_json(
                        {"type": "error", "detail": "Conversation not found"}
                    )
                    continue
                if hub.is_generating(conv_id):
                    await websocket.send_json({
                        "type": "compaction_failed",
                        "conversation_id": conv_id,
                        "detail": "A reply is still being generated",
                    })
                    continue
                us = await db.get(UserSettings, user.id)
                settings_data = _decrypt_settings(dict(us.data) if us else {})
                # Same prompt inputs as a normal request so the summary call
                # reuses the cached prefix.
                compaction.schedule_compaction(
                    user.id, conv_id, settings_data,
                    tools=msg.get("tools") or None,
                    memory_context=_memory_cache.get(conv_id)
                    or msg.get("memory_context") or None,
                    system_prompt_override=msg.get("system_prompt"),
                    force=True,
                )

            # ── Cancel in-flight generation ───────────────────────────────────
            elif msg_type == "cancel":
                conv_id = msg.get("conversation_id")
                if conv_id:
                    hub.cancel_task(conv_id)
                    await websocket.send_json(
                        {"type": "cancelled", "conversation_id": conv_id}
                    )

    except WebSocketDisconnect:
        pass
    finally:
        hub.disconnect(user.id, websocket)
        await db.close()
