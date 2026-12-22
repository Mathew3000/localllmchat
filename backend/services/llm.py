"""
LLM generation service.

run_generation() is the core loop:
  1. Loads the conversation history from the DB.
  2. Streams tokens from the configured LLM backend.
  3. Pushes each token to all connected WebSocket clients via the hub.
  4. If the LLM requests tool calls, sends tool_call events to the Flutter
     client, waits for tool_result responses (via the hub relay), persists the
     tool messages, then iterates back to step 1.
  5. On completion (or cancellation) saves the full assistant message to the DB.

If the client disconnects mid-stream the task keeps running and stores the
result so the device receives the completed message on next load.
"""

import asyncio
import json
import logging
import os
import re
import uuid
from datetime import datetime, timezone
from zoneinfo import ZoneInfo

import httpx
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy import select

from models import Conversation, Message, UserSettings
from services.ws_hub import hub
from services.mcp import AnyMcpClient, fetch_memory_context, load_tools_from_settings
from services import compaction

logger = logging.getLogger(__name__)


# ── Helpers ───────────────────────────────────────────────────────────────────

def _dt_string(dt: datetime | None = None) -> str:
    """Human-readable datetime without platform-specific format codes."""
    now = dt or datetime.now()
    return f"{now.strftime('%A')}, {now.day} {now.strftime('%B %Y, %H:%M')}"


# conversation_id -> memory block used in its system prompt (insertion-ordered, oldest evicted first)
_memory_cache: dict[str, str | None] = {}
_MEMORY_CACHE_MAX = 500


def _local_tz() -> ZoneInfo:
    try:
        return ZoneInfo(os.environ.get("TZ") or "UTC")
    except Exception:
        return ZoneInfo("UTC")


def _msg_timestamp(created_at: datetime) -> str:
    """Send time of a stored message in local time, e.g. "[Friday, 6 November 2026, 14:39]".

    Derived from the stored created_at so it never changes between requests,
    which keeps the server-side prompt cache valid (a per-request timestamp in
    the system prompt invalidates the whole cache every minute).
    """
    if created_at.tzinfo is None:  # SQLite returns naive UTC datetimes
        created_at = created_at.replace(tzinfo=timezone.utc)
    return f"[{_dt_string(created_at.astimezone(_local_tz()))}]"


def _strip_thinking(text: str) -> str:
    """Remove <think>…</think> blocks (including unclosed ones) from text."""
    text = re.sub(r"<think>[\s\S]*?</think>", "", text)
    text = re.sub(r"<think>[\s\S]*", "", text)  # unclosed block
    return text.strip()


def _extract_thinking(text: str) -> tuple[str | None, str]:
    """Return (thinking_content, content_without_thinking).

    thinking_content is None when no <think> block is present.
    """
    m = re.search(r"<think>([\s\S]*?)</think>", text)
    if not m:
        return None, _strip_thinking(text)
    thinking = m.group(1).strip()
    main = _strip_thinking(text)
    return (thinking or None), main


OPENROUTER_URL = "https://openrouter.ai/api/v1"


def is_openrouter(settings: dict) -> bool:
    return settings.get("llmProvider") == "openrouter"


def llm_endpoint(settings: dict) -> tuple[str, str, dict[str, str]]:
    """(base_url, model, headers) for the user's configured LLM server."""
    if is_openrouter(settings):
        headers = {
            "Content-Type": "application/json",
            # App attribution on openrouter.ai (optional).
            "HTTP-Referer": "https://github.com/Mathew3000/localllmchat",
            "X-OpenRouter-Title": "LoomChat",
        }
        if api_key := settings.get("openRouterApiKey", ""):
            headers["Authorization"] = f"Bearer {api_key}"
        return OPENROUTER_URL, settings.get("openRouterModel", ""), headers
    # The app syncs the LLM endpoint as "baseUrlHome" (Away URL is irrelevant
    # for the backend — it lives on the same network as the LLM server).
    # Fall back to legacy "baseUrl" key for older settings payloads.
    base_url = (
        settings.get("baseUrlHome")
        or settings.get("baseUrl")
        or "http://localhost:5000/v1"
    ).rstrip("/")
    headers: dict[str, str] = {"Content-Type": "application/json"}
    if api_key := settings.get("apiKey", ""):
        headers["Authorization"] = f"Bearer {api_key}"
    return base_url, settings.get("selectedModel", ""), headers


_CONTINUE_INSTRUCTION = (
    "[Automatic note, not from the user: your previous reply was cut off by "
    "the length limit. Continue it exactly where it stopped. Do not repeat "
    "anything and do not mention the interruption.]"
)


class _PrefillRejected(Exception):
    """The LLM server refused a reply prefill; retry another way."""


class _EffortRejected(Exception):
    """The LLM server refused the top-level reasoning_effort; retry without."""


THINKING_EFFORTS = ("default", "off", "low", "medium", "high", "max")

# Token budget for the thinking block per level (llama.cpp
# reasoning_budget_tokens; -1 = unlimited). Works with any thinking model,
# while reasoning_effort only matters to templates that know effort levels.
_THINKING_BUDGETS = {
    "off": 0, "low": 1024, "medium": 4096, "high": -1, "max": -1,
}
# Level names sent to the server; "max" is called xhigh there. Templates
# without it refuse it, and the retry then runs like "high".
_EFFORT_LEVELS = {"off": "none", "max": "xhigh"}
_BUDGET_MESSAGE = "\n\nI'm out of thinking time, so I'll answer now.\n"


def effective_thinking_effort(conv, settings: dict) -> str:
    """The conversation's level, else the default from the settings."""
    effort = (getattr(conv, "thinking_effort", None) or "").lower()
    if effort not in THINKING_EFFORTS:
        effort = str(settings.get("thinkingEffort") or "default").lower()
    return effort if effort in THINKING_EFFORTS else "default"


def openrouter_provider(settings: dict) -> dict:
    """OpenRouter `provider` field from the comma-separated provider setting:
    only those providers, tried in the given order. Empty = OpenRouter picks."""
    raw = str(settings.get("openRouterProvider") or "")
    slugs = [p.strip() for p in raw.split(",") if p.strip()]
    if not slugs:
        return {}
    return {"provider": {"order": slugs, "allow_fallbacks": False}}


def endpoint_params(
    settings: dict, effort: str, *, fallback: bool = False
) -> dict:
    """Endpoint-specific request fields for a chat request.

    OpenRouter: provider routing plus its `reasoning` object. Local/custom
    (llama.cpp): prompt progress, usage in the stream and the llama.cpp
    thinking fields. With fallback=True the thinking field the server
    refused last time is left out.
    """
    if is_openrouter(settings):
        params = openrouter_provider(settings)
        if effort != "default" and not fallback:
            params["reasoning"] = {"effort": _EFFORT_LEVELS.get(effort, effort)}
        return params
    params = {
        "stream_options": {"include_usage": True},
        # llama.cpp: stream prompt-ingestion progress (ignored elsewhere).
        "return_progress": True,
    }
    params.update(thinking_params(effort, top_level_effort=not fallback))
    return params


def no_thinking_params(settings: dict) -> dict:
    """Fields asking for a direct answer without reasoning (titles,
    summaries). Callers retry without "reasoning" if OpenRouter refuses it
    (models where reasoning is mandatory)."""
    if is_openrouter(settings):
        return {**openrouter_provider(settings), "reasoning": {"effort": "none"}}
    return {
        "enable_thinking": False,
        "chat_template_kwargs": {"enable_thinking": False},
    }


async def post_without_thinking(
    client: httpx.AsyncClient, settings: dict, url: str,
    headers: dict, payload: dict,
) -> httpx.Response:
    """POST a non-streaming request that should skip reasoning. If the
    server refuses that (OpenRouter models that always reason), retry once
    with the model's default."""
    body = {**payload, **no_thinking_params(settings)}
    resp = await client.post(url, headers=headers, json=body)
    if resp.status_code == 400 and "reasoning" in body:
        body.pop("reasoning")
        resp = await client.post(url, headers=headers, json=body)
    return resp


def thinking_params(effort: str, *, top_level_effort: bool = True) -> dict:
    """Request fields for a thinking level (llama.cpp server).

    - chat_template_kwargs.enable_thinking: Qwen3-style on/off switch.
    - chat_template_kwargs.reasoning_effort / top-level reasoning_effort:
      level for templates that support one (gpt-oss etc.). Newer llama.cpp
      answers a level the template doesn't know with a 400, so the caller
      retries with top_level_effort=False, which drops the level from both
      places and keeps only enable_thinking and the budget.
    - reasoning_budget_tokens: caps the thinking block; the server closes
      it once the budget is used up. Older servers ignore unknown fields.
    """
    if effort not in _THINKING_BUDGETS:
        return {}
    on = effort != "off"
    level = _EFFORT_LEVELS.get(effort, effort)
    kwargs: dict = {"enable_thinking": on}
    # The level goes to the template and the top level only on the first try:
    # templates that do not know it (e.g. Qwen: low/high/xhigh) raise an
    # error, so the retry leaves it out and relies on the budget alone.
    if on and top_level_effort:
        kwargs["reasoning_effort"] = level
    params: dict = {"chat_template_kwargs": kwargs}
    if top_level_effort:
        params["reasoning_effort"] = level
    budget = _THINKING_BUDGETS[effort]
    if budget >= 0:
        params["reasoning_budget_tokens"] = budget
        if budget > 0:
            params["reasoning_budget_message"] = _BUDGET_MESSAGE
    return params


def _visible_for_prefill(text: str) -> str:
    """Reply text without thinking, keeping trailing whitespace intact so the
    model continues mid-sentence correctly."""
    text = re.sub(r"<think>[\s\S]*?</think>", "", text)
    text = re.sub(r"<think>[\s\S]*", "", text)
    return text.lstrip()


def _build_messages(
    history: list[Message],
    settings: dict,
    tools_enabled: bool | None = None,
    memory_context: str | None = None,
    client_datetime: str | None = None,
    system_prompt_override: str | None = None,
    summary: str | None = None,
    trim_total_turns: int | None = None,
) -> list[dict]:
    """Convert ORM message list to OpenAI chat/completions payload.

    `history` must already exclude messages covered by `summary` (see
    compaction.active_history). `trim_total_turns` is passed through to
    compaction.tool_result_trims.
    """
    messages: list[dict] = []
    preserve_thinking: bool = bool(settings.get("preserveThinking", False))

    # The client sends the active personality's system prompt per-message;
    # fall back to the stored global prompt for legacy conversations.
    system_prompt: str = (
        system_prompt_override
        if system_prompt_override is not None
        else settings.get("systemPrompt", "")
    )
    # Always on (the "injectDateTime" setting was removed). Static text only:
    # the actual times are stamped on each user message so the prompt prefix
    # stays cacheable. client_datetime is unused; kept for API compatibility.
    inject_dt = True
    system_prompt += (
        "\n\nEach user message starts with the local date and time it was "
        "sent, in square brackets. The newest one is the current time."
    )
    if memory_context:
        system_prompt += (
            "\n\n---\n**About the user (from memory):**\n"
            + memory_context
            + "\n\nUse the memory tools to look up more details or save new "
              "information you learn about the user during this conversation."
        )
    if summary:
        # Last in the system prompt so everything before it stays cacheable.
        system_prompt += (
            "\n\n---\n**Summary of the earlier part of this conversation** "
            "(the older messages were condensed to save context; the user "
            "still sees them in full):\n\n" + summary
        )
    if system_prompt.strip():
        messages.append({"role": "system", "content": system_prompt.strip()})

    # When tools_enabled is not explicitly supplied, fall back to the old
    # heuristic (mcpServers configured in settings).
    if tools_enabled is None:
        tools_enabled = bool(settings.get("mcpServers"))

    trims = compaction.tool_result_trims(history, trim_total_turns) if tools_enabled else {}

    for msg in history:
        if msg.role == "system":
            continue

        # Skip tool-related messages when tools are not enabled
        if not tools_enabled and (msg.tool_calls or msg.tool_call_id):
            continue

        m: dict = {"role": msg.role}

        if msg.tool_calls:
            # Assistant message that triggered tool calls — thinking content
            # (if any) is kept as-is; tool_calls is the semantic payload.
            m["content"] = msg.content or None
            m["tool_calls"] = msg.tool_calls
        elif msg.tool_call_id:
            # Tool result message
            m["role"] = "tool"
            m["tool_call_id"] = msg.tool_call_id
            m["content"] = trims.get(msg.id, msg.content)
        elif msg.images and msg.role == "user":
            # Multimodal user message
            content: list[dict] = [
                {"type": "image_url", "image_url": {"url": img}}
                for img in msg.images
            ]
            text = msg.content or ""
            if inject_dt:
                text = f"{_msg_timestamp(msg.created_at)} {text}".rstrip()
            if text:
                content.append({"type": "text", "text": text})
            m["content"] = content
        elif msg.role == "assistant":
            # Strip or preserve thinking tokens based on the setting.
            raw = msg.content or ""
            if preserve_thinking:
                thinking, main = _extract_thinking(raw)
                m["content"] = main or None
                if thinking:
                    m["reasoning_content"] = thinking
            else:
                stripped = _strip_thinking(raw)
                m["content"] = stripped or None
            # Drop assistant messages that are empty after processing.
            if not m.get("content") and not m.get("reasoning_content"):
                continue
        elif msg.role == "user" and inject_dt:
            m["content"] = f"{_msg_timestamp(msg.created_at)} {msg.content or ''}".rstrip()
        else:
            m["content"] = msg.content

        messages.append(m)

    return messages


# ── Core generation loop ──────────────────────────────────────────────────────

async def run_generation(
    db: AsyncSession,
    user_id: str,
    conversation_id: str,
    settings: dict,
    tools: list[dict] | None = None,
    memory_context: str | None = None,
    client_datetime: str | None = None,
    system_prompt_override: str | None = None,
    active_mcp_server_ids: list[str] | None = None,
    continue_message_id: str | None = None,
) -> None:
    """
    Background task: stream LLM response and persist the result.

    With continue_message_id, an existing reply that hit the max-tokens limit
    is extended instead of starting a new one: the reply is sent back as an
    unfinished assistant message (prefill) so the model carries on from the
    last word; if the server refuses that, a short hidden instruction asks
    it to continue. New tokens are appended to the same message.
    Designed to survive client disconnects — the task runs to completion
    regardless of WebSocket state.

    When `tools` is non-empty the function implements a tool-call relay loop:
    the LLM may request tool calls which are forwarded to the Flutter client
    for execution; results flow back via the WebSocket hub and the loop
    continues until the LLM produces a final text response.

    system_prompt_override and active_mcp_server_ids scope generation to the
    conversation's active personality: the personality's own system prompt is
    used instead of the stored global one, and only MCP servers selected for
    that personality are loaded server-side (client-relayed localOnly tools
    are already scoped by the client before it calls sendMessage).
    """
    MAX_TOOL_ITERATIONS = 10

    # Track for CancelledError / Exception handlers
    assistant_msg: Message | None = None
    content_buf: list[str] = []
    in_thinking = False
    thinking_closed = False
    conv: Conversation | None = None
    mcp_tool_clients: dict = {}
    # Set once we've retried a request without tools after the LLM server
    # dropped the connection outright — some local servers (llama.cpp-style
    # grammar-constrained decoding) crash on a large/complex combined tool
    # schema. Prevents retrying more than once per generation.
    tools_retry_used = False
    # Set while continuing a cut-off reply: {"prior": str, "mode": str}.
    continuation: dict | None = None

    async def _send(data: dict) -> None:
        """Fire-and-forget send; silently swallows send errors."""
        try:
            await hub.send(user_id, data)
        except Exception:
            pass

    try:
        # ── Load conversation ─────────────────────────────────────────────────
        conv = await db.get(Conversation, conversation_id)
        if conv is None or conv.user_id != user_id:
            await _send({
                "type": "error",
                "conversation_id": conversation_id,
                "detail": "Conversation not found",
            })
            return

        # ── Build LLM config ──────────────────────────────────────────────────
        base_url, model, headers = llm_endpoint(settings)
        temperature = float(settings.get("temperature", 0.7))
        thinking_effort = effective_thinking_effort(conv, settings)
        effort_fallback = False
        openrouter = is_openrouter(settings)
        max_tokens = int(settings.get("maxTokens", 4096))

        # ── Backend-side MCP ──────────────────────────────────────────────────
        # When the client sends no tools, the backend reads mcpServers from the
        # stored user settings, connects to them directly, and handles tool
        # execution itself — no round-trip to the Flutter client needed.
        allowed_ids = (
            set(active_mcp_server_ids) if active_mcp_server_ids is not None else None
        )
        if not tools:
            tools, mcp_tool_clients = await load_tools_from_settings(
                settings, allowed_server_ids=allowed_ids
            )
            if not memory_context and conversation_id in _memory_cache:
                memory_context = _memory_cache[conversation_id]
            elif not memory_context:
                memory_context = await fetch_memory_context(
                    settings, allowed_server_ids=allowed_ids
                )

        # Freeze the memory block per conversation: it sits in the system
        # prompt, so any change would invalidate the whole prompt cache.
        # Memories saved mid-conversation are already in the chat history.
        if conversation_id in _memory_cache:
            memory_context = _memory_cache[conversation_id]
        elif memory_context:  # don't freeze a failed/empty fetch
            _memory_cache[conversation_id] = memory_context
            while len(_memory_cache) > _MEMORY_CACHE_MAX:
                _memory_cache.pop(next(iter(_memory_cache)))

        if tools:
            logger.info(
                "conversation %s: sending %d MCP tool(s) to LLM: %s",
                conversation_id,
                len(tools),
                ", ".join(t.get("function", {}).get("name", "?") for t in tools),
            )

        if continue_message_id:
            # ── Continue an existing, cut-off reply ───────────────────────────
            target = await db.get(Message, continue_message_id)
            last = (await db.execute(
                select(Message)
                .where(Message.conversation_id == conversation_id)
                .order_by(Message.created_at.desc())
                .limit(1)
            )).scalar_one_or_none()
            if (
                target is None
                or target.conversation_id != conversation_id
                or target.role != "assistant"
                or target.tool_calls
                or last is None
                or last.id != target.id
            ):
                await _send({
                    "type": "error",
                    "conversation_id": conversation_id,
                    "detail": "Only the last reply can be continued.",
                })
                return
            assistant_msg = target
            prior = assistant_msg.content or ""
            await _send({
                "type": "generation_start",
                "conversation_id": conversation_id,
                "message_id": assistant_msg.id,
            })
            hub.set_streaming_message(conversation_id, assistant_msg.id)
            # Cut off while thinking: close the thought and go on to the
            # answer (an open thought can't be resumed reliably).
            if prior.rfind("<think>") > prior.rfind("</think>"):
                prior += "</think>"
                await _send({
                    "type": "token",
                    "conversation_id": conversation_id,
                    "message_id": assistant_msg.id,
                    "content": "</think>",
                })
            continuation = {"prior": prior, "mode": "prefill"}
        else:
            # ── Create placeholder assistant message ──────────────────────────
            assistant_msg = Message(
                id=str(uuid.uuid4()),
                conversation_id=conversation_id,
                role="assistant",
                content="",
                created_at=datetime.now(timezone.utc),
            )
            db.add(assistant_msg)
            await db.commit()

            # Notify client a new message slot exists so it can show a typing indicator
            await _send({
                "type": "generation_start",
                "conversation_id": conversation_id,
                "message_id": assistant_msg.id,
            })
            hub.set_streaming_message(conversation_id, assistant_msg.id)

        # A compaction started after the previous reply may still be running;
        # wait for it so this request already uses the shorter prompt.
        if hub.is_compacting(conversation_id):
            await hub.wait_compaction(
                conversation_id, compaction.WAIT_FOR_COMPACTION_S
            )
            await db.refresh(conv)

        # ── Tool-call agentic loop ────────────────────────────────────────────
        for _iteration in range(MAX_TOOL_ITERATIONS):
            content_buf = [continuation["prior"]] if continuation else []
            tool_call_accum: dict[int, dict] = {}
            in_thinking = False
            thinking_closed = False
            usage_data: dict | None = None
            finish_reason: str | None = None
            stream_error: str | None = None

            # Load current history, excluding the empty placeholder
            result = await db.execute(
                select(Message)
                .where(Message.conversation_id == conversation_id)
                .where(Message.id != assistant_msg.id)
                .order_by(Message.created_at)
            )
            history = compaction.active_history(
                conv, list(result.scalars().all())
            )

            llm_messages = _build_messages(
                history,
                settings,
                tools_enabled=bool(tools),
                memory_context=memory_context,
                client_datetime=client_datetime,
                system_prompt_override=system_prompt_override,
                summary=conv.summary,
            )
            if continuation:
                # Nothing visible yet (cut off while thinking): a normal
                # request produces the answer.
                visible = _visible_for_prefill(continuation["prior"])
                if visible:
                    llm_messages.append({"role": "assistant", "content": visible})
                    if continuation["mode"] == "instruction":
                        llm_messages.append(
                            {"role": "user", "content": _CONTINUE_INSTRUCTION}
                        )

            payload: dict = {
                "model": model,
                "messages": llm_messages,
                "stream": True,
                "temperature": temperature,
                "max_tokens": max_tokens,
            }
            if tools:
                payload["tools"] = tools
                payload["tool_choice"] = "auto"
            payload.update(endpoint_params(
                settings, thinking_effort, fallback=effort_fallback
            ))

            # ── Stream from LLM ───────────────────────────────────────────────
            # The whole streaming read is wrapped so a connection dropped
            # outright by the LLM server (some local llama.cpp-style servers
            # crash on a large/complex combined tool schema during grammar
            # compilation) can trigger a one-time retry without tools instead
            # of failing the whole turn.
            aborted_for_retry = False
            try:
                async with httpx.AsyncClient(timeout=httpx.Timeout(None)) as client:
                    async with client.stream(
                        "POST",
                        f"{base_url}/chat/completions",
                        headers=headers,
                        json=payload,
                    ) as resp:
                        if (
                            resp.status_code != 200
                            and continuation
                            and continuation["mode"] == "prefill"
                        ):
                            body = await resp.aread()
                            raise _PrefillRejected(
                                f"{resp.status_code}: "
                                + body.decode(errors="replace")[:200]
                            )
                        if resp.status_code == 400 and (
                            "reasoning_effort" in payload
                            or "reasoning" in payload
                        ):
                            body = await resp.aread()
                            raise _EffortRejected(
                                body.decode(errors="replace")[:200]
                            )
                        if resp.status_code != 200:
                            body = await resp.aread()
                            # Truncate the upstream error body to avoid leaking
                            # sensitive content (e.g. API keys reflected by the
                            # provider in authenticated error responses).
                            excerpt = body.decode(errors="replace")[:300].strip()
                            await _send({
                                "type": "error",
                                "conversation_id": conversation_id,
                                "detail": f"LLM error {resp.status_code}: {excerpt}",
                            })
                            if not continue_message_id:
                                await db.delete(assistant_msg)
                                await db.commit()
                            assistant_msg = None
                            return

                        async for line in resp.aiter_lines():
                            if not line.startswith("data: "):
                                continue
                            data = line[6:].strip()
                            if data == "[DONE]":
                                break
                            try:
                                chunk = json.loads(data)
                                # OpenRouter reports a provider failure after
                                # the stream started as an "error" chunk.
                                if isinstance(chunk.get("error"), dict):
                                    stream_error = str(
                                        chunk["error"].get("message")
                                        or chunk["error"]
                                    )
                                # Capture usage when present (may be in a chunk with empty choices).
                                if chunk.get("usage"):
                                    usage_data = chunk["usage"]
                                progress = chunk.get("prompt_progress")
                                if isinstance(progress, dict):
                                    await _send({
                                        "type": "prompt_progress",
                                        "conversation_id": conversation_id,
                                        "message_id": assistant_msg.id,
                                        "total": progress.get("total"),
                                        "cache": progress.get("cache"),
                                        "processed": progress.get("processed"),
                                        "time_ms": progress.get("time_ms"),
                                    })
                                choices = chunk.get("choices", [])
                                if not choices:
                                    continue
                                if fr := choices[0].get("finish_reason"):
                                    finish_reason = fr
                                delta = choices[0].get("delta", {})

                                # Accumulate tool call deltas (OpenAI streaming format)
                                for tc in delta.get("tool_calls", []):
                                    idx = tc.get("index", 0)
                                    if idx not in tool_call_accum:
                                        tool_call_accum[idx] = {
                                            "id": "",
                                            "name": "",
                                            "arguments": "",
                                        }
                                    if tc.get("id"):
                                        tool_call_accum[idx]["id"] = tc["id"]
                                    fn = tc.get("function", {})
                                    if fn.get("name"):
                                        tool_call_accum[idx]["name"] += fn["name"]
                                    if fn.get("arguments"):
                                        tool_call_accum[idx]["arguments"] += fn["arguments"]

                                # Thinking tokens (Qwen3 / reasoning models;
                                # OpenRouter calls the field "reasoning")
                                reasoning = delta.get("reasoning_content")
                                if openrouter and not reasoning:
                                    reasoning = delta.get("reasoning")
                                if reasoning:
                                    if not in_thinking:
                                        tok = "<think>"
                                        content_buf.append(tok)
                                        await _send({
                                            "type": "token",
                                            "conversation_id": conversation_id,
                                            "message_id": assistant_msg.id,
                                            "content": tok,
                                        })
                                        in_thinking = True
                                    content_buf.append(reasoning)
                                    await _send({
                                        "type": "token",
                                        "conversation_id": conversation_id,
                                        "message_id": assistant_msg.id,
                                        "content": reasoning,
                                    })

                                # Regular content
                                content = delta.get("content")
                                if content:
                                    if in_thinking and not thinking_closed:
                                        tok = "</think>"
                                        content_buf.append(tok)
                                        await _send({
                                            "type": "token",
                                            "conversation_id": conversation_id,
                                            "message_id": assistant_msg.id,
                                            "content": tok,
                                        })
                                        thinking_closed = True
                                    content_buf.append(content)
                                    await _send({
                                        "type": "token",
                                        "conversation_id": conversation_id,
                                        "message_id": assistant_msg.id,
                                        "content": content,
                                    })
                            except Exception:
                                pass  # malformed SSE chunk — skip
            except _PrefillRejected as exc:
                logger.info(
                    "conversation %s: prefill refused (%s) — continuing "
                    "with an instruction instead", conversation_id, exc,
                )
                continuation["mode"] = "instruction"
                continue
            except _EffortRejected as exc:
                logger.info(
                    "conversation %s: reasoning_effort %r refused (%s) — "
                    "retrying with the budget only",
                    conversation_id, thinking_effort, exc,
                )
                effort_fallback = True
                continue
            except httpx.HTTPError as exc:
                if tools and not content_buf and not tools_retry_used:
                    logger.warning(
                        "conversation %s: LLM call failed with %d tools "
                        "active (%s) — retrying without tools",
                        conversation_id, len(tools), exc,
                    )
                    tools_retry_used = True
                    tools = []
                    mcp_tool_clients = {}
                    aborted_for_retry = True
                else:
                    raise

            if aborted_for_retry:
                continue
            continuation = None  # the continued text is now in content_buf

            # Close any still-open think block
            if in_thinking and not thinking_closed:
                tok = "</think>"
                content_buf.append(tok)
                await _send({
                    "type": "token",
                    "conversation_id": conversation_id,
                    "message_id": assistant_msg.id,
                    "content": tok,
                })

            # The provider failed mid-reply (OpenRouter error chunk): keep
            # what arrived and say why it stopped.
            if stream_error:
                logger.warning(
                    "conversation %s: provider error mid-stream: %s",
                    conversation_id, stream_error,
                )
                tool_call_accum = {}
                note = f"\n\n*[The provider stopped: {stream_error[:300]}]*"
                content_buf.append(note)
                await _send({
                    "type": "token",
                    "conversation_id": conversation_id,
                    "message_id": assistant_msg.id,
                    "content": note,
                })

            # ── Handle tool calls ─────────────────────────────────────────────
            if tool_call_accum and tools:
                # Build tool_calls in canonical OpenAI format, ordered by index
                tool_calls_list = [
                    {
                        "id": tool_call_accum[i]["id"],
                        "type": "function",
                        "function": {
                            "name": tool_call_accum[i]["name"],
                            "arguments": tool_call_accum[i]["arguments"],
                        },
                    }
                    for i in sorted(tool_call_accum.keys())
                ]

                # Persist assistant message with tool_calls (and any thinking content)
                assistant_msg.content = "".join(content_buf)
                assistant_msg.tool_calls = tool_calls_list
                conv.updated_at = datetime.now(timezone.utc)
                await db.commit()

                if mcp_tool_clients:
                    # ── Server-side execution (backend MCP mode) ──────────────
                    # Execute all tool calls directly against the MCP servers.
                    # No round-trip to the Flutter client — works when client
                    # is away from home and can't reach the MCP servers.
                    # We notify the client via tool_call / tool_result events so
                    # the UI shows spinners and results in real time rather than
                    # only after the full generation completes.
                    for tc in tool_calls_list:
                        tc_name: str = tc["function"]["name"]
                        tc_args_str: str = tc["function"]["arguments"]

                        # Notify client: tool execution starting.
                        # server_side=True tells the Flutter client not to relay.
                        await _send({
                            "type": "tool_call",
                            "conversation_id": conversation_id,
                            "message_id": assistant_msg.id,
                            "call_id": tc["id"],
                            "name": tc_name,
                            "arguments": tc_args_str,
                            "server_side": True,
                        })

                        try:
                            tc_args: dict = json.loads(tc_args_str)
                        except (json.JSONDecodeError, TypeError):
                            tc_args = {}
                        mcp_client = mcp_tool_clients.get(tc_name)
                        if mcp_client is None:
                            result_content = f'Tool error: unknown tool "{tc_name}"'
                        else:
                            try:
                                result_content = await asyncio.wait_for(
                                    mcp_client.call_tool(tc_name, tc_args),
                                    timeout=120.0,
                                )
                            except asyncio.TimeoutError:
                                result_content = "Tool execution timed out"
                            except asyncio.CancelledError:
                                raise
                            except Exception as e:
                                result_content = f"Tool error: {e}"

                        db.add(Message(
                            id=str(uuid.uuid4()),
                            conversation_id=conversation_id,
                            role="tool",
                            tool_call_id=tc["id"],
                            content=result_content,
                            created_at=datetime.now(timezone.utc),
                        ))

                        # Notify client: tool execution complete.
                        await _send({
                            "type": "tool_result",
                            "conversation_id": conversation_id,
                            "call_id": tc["id"],
                            "content": result_content,
                        })

                    await db.commit()

                else:
                    # ── Client relay mode (original behaviour) ────────────────
                    # Register futures for ALL tool calls BEFORE sending any events
                    # so that the client can return results in any order.
                    futures: dict[str, asyncio.Future] = {
                        tc["id"]: hub.create_tool_result_future(
                            conversation_id, tc["id"]
                        )
                        for tc in tool_calls_list
                    }

                    # Notify the client of each tool call
                    for tc in tool_calls_list:
                        await _send({
                            "type": "tool_call",
                            "conversation_id": conversation_id,
                            "message_id": assistant_msg.id,
                            "call_id": tc["id"],
                            "name": tc["function"]["name"],
                            "arguments": tc["function"]["arguments"],
                        })

                    # Await results and persist tool-result messages
                    for tc in tool_calls_list:
                        try:
                            tool_result = await asyncio.wait_for(
                                futures[tc["id"]], timeout=120.0
                            )
                            result_content = tool_result.get("content", "")
                        except asyncio.TimeoutError:
                            result_content = "Tool execution timed out"
                        except asyncio.CancelledError:
                            hub.cancel_tool_futures(conversation_id)
                            raise

                        db.add(Message(
                            id=str(uuid.uuid4()),
                            conversation_id=conversation_id,
                            role="tool",
                            tool_call_id=tc["id"],
                            content=result_content,
                            created_at=datetime.now(timezone.utc),
                        ))
                    await db.commit()

                # Create new assistant placeholder for the next iteration
                assistant_msg = Message(
                    id=str(uuid.uuid4()),
                    conversation_id=conversation_id,
                    role="assistant",
                    content="",
                    created_at=datetime.now(timezone.utc),
                )
                db.add(assistant_msg)
                await db.commit()

                # Tell the client to expect a new streaming message
                await _send({
                    "type": "generation_start",
                    "conversation_id": conversation_id,
                    "message_id": assistant_msg.id,
                })
                hub.set_streaming_message(conversation_id, assistant_msg.id)
                continue  # next iteration of the tool-call loop

            # ── No tool calls — final response ────────────────────────────────
            final_content = "".join(content_buf)
            assistant_msg.content = final_content
            assistant_msg.truncated = finish_reason == "length"
            conv.updated_at = datetime.now(timezone.utc)
            if usage_data and (pt := usage_data.get("prompt_tokens")):
                conv.last_prompt_tokens = pt
            await db.commit()

            complete_payload: dict = {
                "type": "message_complete",
                "conversation_id": conversation_id,
                "message": {
                    "id": assistant_msg.id,
                    "role": "assistant",
                    "content": final_content,
                    "images": [],
                    "created_at": assistant_msg.created_at.isoformat(),
                    "truncated": assistant_msg.truncated,
                },
            }
            if usage_data:
                complete_payload["usage"] = usage_data
            await _send(complete_payload)

            # ── Auto-compaction ───────────────────────────────────────────────
            # Runs in the background right after the reply, while the user
            # reads it; the next message waits for it (see above).
            if usage_data:
                used = usage_data.get("total_tokens") or (
                    (usage_data.get("prompt_tokens") or 0)
                    + (usage_data.get("completion_tokens") or 0)
                )
                if compaction.should_compact(settings, used):
                    compaction.schedule_compaction(
                        user_id, conversation_id, settings,
                        tools=tools,
                        memory_context=memory_context,
                        system_prompt_override=system_prompt_override,
                    )
            return  # done

        # ── Max iterations reached ────────────────────────────────────────────
        final_content = "".join(content_buf)
        if assistant_msg is not None:
            assistant_msg.content = final_content
            conv.updated_at = datetime.now(timezone.utc)
            if usage_data and (pt := usage_data.get("prompt_tokens")):
                conv.last_prompt_tokens = pt
            await db.commit()
        max_iter_payload: dict = {
            "type": "message_complete",
            "conversation_id": conversation_id,
            "message": {
                "id": assistant_msg.id if assistant_msg else "",
                "role": "assistant",
                "content": final_content,
                "images": [],
                "created_at": datetime.now(timezone.utc).isoformat(),
            },
        }
        if usage_data:
            max_iter_payload["usage"] = usage_data
        await _send(max_iter_payload)

    except asyncio.CancelledError:
        if not mcp_tool_clients:
            hub.cancel_tool_futures(conversation_id)
        # Save whatever was streamed so far
        if assistant_msg is not None and content_buf:
            partial = "".join(content_buf)
            if in_thinking and not thinking_closed:
                partial += "</think>"
            try:
                assistant_msg.content = partial
                if conv is not None:
                    conv.updated_at = datetime.now(timezone.utc)
                await db.commit()
            except Exception:
                pass
        raise

    except Exception as e:
        if not mcp_tool_clients:
            hub.cancel_tool_futures(conversation_id)
        logger.exception(
            "conversation %s: generation failed (tools=%d)",
            conversation_id,
            len(tools) if tools else 0,
        )
        await _send({
            "type": "error",
            "conversation_id": conversation_id,
            "detail": str(e),
        })
        # Clean up the empty placeholder if we never got any content
        if assistant_msg is not None and not content_buf:
            try:
                await db.delete(assistant_msg)
                await db.commit()
            except Exception:
                pass
