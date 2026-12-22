"""
Context compaction.

Two mechanisms keep long conversations inside the model's context window.
Both only change what the model sees — the stored chat history, and what the
user reads, stays complete.

1. Tool-result trimming (always on, applied by _build_messages):
   large tool results from older turns are replaced by a one-line note. The
   boundary moves in steps of several turns, so the prompt prefix stays the
   same between most requests and the server's prompt cache keeps working.

2. Auto-compaction (after a reply, once the prompt nears the context limit):
   the model writes a structured summary of the older part of the
   conversation. From then on the prompt contains that summary instead of the
   old messages; the newest turns stay verbatim. Later compactions update the
   existing summary. A short warm-up request then fills the prompt cache for
   the new layout so the user's next message doesn't pay for it.
"""

from __future__ import annotations

import asyncio
import json
import logging
from datetime import datetime, timezone

import httpx
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from models import Conversation, Message
from services.ws_hub import hub

logger = logging.getLogger(__name__)

# ── Tuning ────────────────────────────────────────────────────────────────────

# Tool results longer than this (characters) are trimmed once they are old.
TRIM_MIN_CHARS = 1000
# The newest user turns whose tool results are always kept in full …
TRIM_KEEP_TURNS = 3
# … and the trim boundary only advances in steps of this many turns.
TRIM_STEP_TURNS = 4

# Compact once the last request used this share of the context window …
COMPACT_TRIGGER_RATIO = 0.80
# … and aim for a prompt of about this share afterwards.
COMPACT_TARGET_RATIO = 0.40
DEFAULT_CONTEXT_TOKENS = 32768

# An image counts as this many characters when estimating message sizes
# (its base64 data says nothing about the tokens it costs).
IMAGE_CHAR_EQUIV = 3000

# How long a new message waits for a running compaction before it is sent
# with the uncompacted history.
WAIT_FOR_COMPACTION_S = 300.0


# ── Helpers ───────────────────────────────────────────────────────────────────

def _aware(dt: datetime) -> datetime:
    """SQLite returns naive UTC datetimes — make them comparable."""
    return dt if dt.tzinfo is not None else dt.replace(tzinfo=timezone.utc)


def context_window(settings: dict) -> int:
    try:
        n = int(settings.get("contextWindowTokens") or 0)
    except (TypeError, ValueError):
        n = 0
    return n if n > 0 else DEFAULT_CONTEXT_TOKENS


def auto_compact_enabled(settings: dict) -> bool:
    return bool(settings.get("autoCompact", True))


def active_history(conv: Conversation, history: list[Message]) -> list[Message]:
    """The messages the model still sees verbatim (those after the summary)."""
    if not conv.summary:
        return history
    if conv.summary_upto_id:
        for i, m in enumerate(history):
            if m.id == conv.summary_upto_id:
                return history[i + 1:]
    if conv.summary_upto_at is not None:
        cutoff = _aware(conv.summary_upto_at)
        return [m for m in history if _aware(m.created_at) > cutoff]
    return history


def summary_covers(conv: Conversation, msg: Message) -> bool:
    """True if `msg` is part of what the stored summary replaced."""
    if not conv.summary:
        return False
    if msg.id == conv.summary_upto_id:
        return True
    return (
        conv.summary_upto_at is not None
        and _aware(msg.created_at) <= _aware(conv.summary_upto_at)
    )


def clear_summary(conv: Conversation) -> None:
    conv.summary = None
    conv.summary_upto_id = None
    conv.summary_upto_at = None


def count_user_turns(history: list[Message]) -> int:
    return sum(1 for m in history if m.role == "user")


def tool_result_trims(
    history: list[Message], total_turns: int | None = None
) -> dict[str, str]:
    """Map message id -> replacement text for old, large tool results.

    `total_turns` lets a caller that sends only the beginning of a history
    (the compaction request) trim exactly like the full prompt did, so both
    share the cached prefix.
    """
    n = count_user_turns(history) if total_turns is None else total_turns
    boundary = ((n - TRIM_KEEP_TURNS) // TRIM_STEP_TURNS) * TRIM_STEP_TURNS
    if boundary <= 0:
        return {}

    calls: dict[str, tuple[str, str]] = {}
    trims: dict[str, str] = {}
    turn = 0
    for m in history:
        if m.role == "user":
            turn += 1
            if turn > boundary:
                break
        if m.tool_calls:
            for tc in m.tool_calls:
                fn = tc.get("function") or {}
                calls[tc.get("id", "")] = (
                    fn.get("name") or "tool",
                    fn.get("arguments") or "",
                )
        elif m.tool_call_id and len(m.content or "") > TRIM_MIN_CHARS:
            name, args = calls.get(m.tool_call_id, ("tool", ""))
            args = " ".join(args.split())
            if len(args) > 200:
                args = args[:200] + "…"
            trims[m.id] = (
                f"[Earlier result of {name}({args}) omitted to save context "
                f"({len(m.content)} characters). Call the tool again if you "
                "need its details.]"
            )
    return trims


def _message_chars(m: dict) -> int:
    """Rough size of one payload message, images counted as a fixed amount."""
    content = m.get("content")
    n = 0
    if isinstance(content, str):
        n += len(content)
    elif isinstance(content, list):
        for part in content:
            if part.get("type") == "text":
                n += len(part.get("text") or "")
            else:
                n += IMAGE_CHAR_EQUIV
    if m.get("tool_calls"):
        n += len(json.dumps(m["tool_calls"]))
    if m.get("reasoning_content"):
        n += len(m["reasoning_content"])
    return n + 10  # role/template overhead


# ── Summary prompt ────────────────────────────────────────────────────────────

_INSTRUCTION = """\
[Context compaction — this is an automatic system request, not a message from the user.]

The conversation above is getting too long for your context window. Write a \
summary of it that will replace those messages. Afterwards you will only see \
this summary plus the newest messages, so anything that is not in the summary \
is lost to you.
{update_note}
Use exactly these Markdown sections, and leave out a section only if there is \
nothing for it:

## About the user
Facts about the user, their preferences, and how they want you to respond.

## Goals and tasks
What the user wants to achieve; for each task its status (done / in progress / open).

## Decisions
What was decided or agreed on, with the reason if one was given.

## Important details
Exact names, numbers, dates, places, file names, links, commands, code \
snippets and other specifics that may be needed later. Copy them exactly.

## Tool results worth keeping
Key findings from searches and other tool calls, with the source or URL if there is one.

## Where we left off
The last topic, open questions, and what you promised or were about to do next.

Rules:
- Bullet points, short and factual. No introduction and no closing remarks.
- Only include what is actually in the conversation. Never guess or invent anything.
- Write in the language the conversation is in.
- Stay under {max_words} words.
- Reply with the summary only."""

_UPDATE_NOTE = """
The system prompt already contains a summary of an even earlier part of the \
conversation. Merge it with the messages above into ONE updated summary: keep \
what is still relevant, update what changed, and drop what is obsolete.
"""


def _summary_budget_tokens(ctx: int) -> int:
    return max(600, min(3000, int(ctx * 0.06)))


def _clean_summary(text: str) -> str:
    from services.llm import _strip_thinking

    text = _strip_thinking(text or "").strip()
    # Some models wrap the whole answer in a code fence.
    if text.startswith("```") and text.endswith("```"):
        text = text.strip("`").strip()
        if text.lower().startswith("markdown"):
            text = text[len("markdown"):].strip()
    return text


# ── Compaction ────────────────────────────────────────────────────────────────

def schedule_compaction(
    user_id: str,
    conversation_id: str,
    settings: dict,
    *,
    tools: list[dict] | None,
    memory_context: str | None,
    system_prompt_override: str | None,
    force: bool = False,
) -> bool:
    """Start a background compaction unless one is already running."""
    if hub.is_compacting(conversation_id):
        return False

    async def _run() -> None:
        from database import AsyncSessionLocal

        async def _send(data: dict) -> None:
            try:
                await hub.send(user_id, data)
            except Exception:
                pass

        await _send({"type": "compaction_start", "conversation_id": conversation_id})
        db = AsyncSessionLocal()
        ok = False
        try:
            ok = await compact_conversation(
                db, user_id, conversation_id, settings,
                tools=tools, memory_context=memory_context,
                system_prompt_override=system_prompt_override, force=force,
            )
        except asyncio.CancelledError:
            raise
        except Exception:
            logger.exception("conversation %s: compaction failed", conversation_id)
        finally:
            await db.close()
            if not ok:
                # Only a manual request gets an explanation; a failed
                # automatic one is retried silently after the next reply.
                await _send({
                    "type": "compaction_failed",
                    "conversation_id": conversation_id,
                    **({"detail": "The chat is too short to shorten, or the "
                                  "AI's summary was not usable. Try again later."}
                       if force else {}),
                })

    hub.register_compaction(conversation_id, asyncio.create_task(_run()))
    return True


def should_compact(settings: dict, used_tokens: int | None) -> bool:
    if not used_tokens or not auto_compact_enabled(settings):
        return False
    return used_tokens >= COMPACT_TRIGGER_RATIO * context_window(settings)


async def compact_conversation(
    db: AsyncSession,
    user_id: str,
    conversation_id: str,
    settings: dict,
    *,
    tools: list[dict] | None,
    memory_context: str | None,
    system_prompt_override: str | None,
    force: bool = False,
) -> bool:
    """Summarise the older part of a conversation. Returns True on success."""
    from services.llm import (
        _build_messages, is_openrouter, llm_endpoint, post_without_thinking,
    )

    async def _send(data: dict) -> None:
        try:
            await hub.send(user_id, data)
        except Exception:
            pass

    conv = await db.get(Conversation, conversation_id)
    if conv is None or conv.user_id != user_id:
        return False

    result = await db.execute(
        select(Message)
        .where(Message.conversation_id == conversation_id)
        .order_by(Message.created_at)
    )
    history = list(result.scalars().all())
    active = active_history(conv, history)
    total_turns = count_user_turns(active)
    tools_enabled = bool(tools)

    def build(msgs: list[Message], summary: str | None, turns: int | None) -> list[dict]:
        return _build_messages(
            msgs, settings, tools_enabled=tools_enabled,
            memory_context=memory_context,
            system_prompt_override=system_prompt_override,
            summary=summary, trim_total_turns=turns,
        )

    # ── Pick the cutoff ───────────────────────────────────────────────────────
    ctx = context_window(settings)
    current = build(active, conv.summary, None)
    sizes = [_message_chars(m) for m in current]
    total_chars = sum(sizes) or 1
    used = conv.last_prompt_tokens or 0
    tokens_per_char = (used / total_chars) if used else 0.3
    system_chars = sizes[0] if current and current[0]["role"] == "system" else 0

    summary_budget = _summary_budget_tokens(ctx)
    keep_budget_chars = (
        (COMPACT_TARGET_RATIO * ctx - summary_budget) / tokens_per_char
        - system_chars
    )

    # Candidate cutoffs: right before a user message, so tool calls and their
    # results are never split. Always keep at least the newest turn.
    user_idx = [i for i, m in enumerate(active) if m.role == "user"]
    if len(user_idx) < 2:
        logger.info("conversation %s: nothing to compact", conversation_id)
        return False
    # Size each stored message (the payload list can skip some, e.g. empty
    # assistant messages, so it can't be indexed by message position).
    msg_chars = []
    for m in active:
        c = len(m.content or "") + 10
        if m.tool_calls:
            c += len(json.dumps(m.tool_calls))
        c += IMAGE_CHAR_EQUIV * len(m.images or [])
        msg_chars.append(c)

    cut = user_idx[-1]
    if not force:  # manual "compact now" keeps only the newest exchange
        for i in user_idx[1:]:
            if sum(msg_chars[i:]) <= keep_budget_chars:
                cut = i
                break
    to_compact = active[:cut]
    kept = active[cut:]
    compacted_chars = sum(msg_chars[:cut])

    # ── Ask the model for the summary (same prefix as the cached prompt) ─────
    base_url, model, headers = llm_endpoint(settings)
    max_words = int(summary_budget * 0.6)
    instruction = _INSTRUCTION.format(
        update_note=_UPDATE_NOTE if conv.summary else "",
        max_words=max_words,
    )
    messages = build(to_compact, conv.summary, total_turns)
    messages.append({"role": "user", "content": instruction})

    payload: dict = {
        "model": model,
        "messages": messages,
        "stream": False,
        "temperature": 0.2,
        "max_tokens": summary_budget * 2,
    }
    if tools:
        payload["tools"] = tools
        payload["tool_choice"] = "none"

    async with httpx.AsyncClient(timeout=httpx.Timeout(900.0)) as client:
        # Answer directly, no reasoning.
        resp = await post_without_thinking(
            client, settings, f"{base_url}/chat/completions", headers, payload
        )
        if resp.status_code != 200:
            logger.warning(
                "conversation %s: summary request failed (%d): %s",
                conversation_id, resp.status_code, resp.text[:300],
            )
            return False
        data = resp.json()

    choice = (data.get("choices") or [{}])[0]
    summary = _clean_summary((choice.get("message") or {}).get("content") or "")
    finish = choice.get("finish_reason")

    # ── Sanity checks — keep the old state and retry another time ────────
    if finish == "length":
        logger.warning("conversation %s: summary cut off", conversation_id)
        return False
    if len(summary) < 50:
        logger.warning("conversation %s: summary empty/too short", conversation_id)
        return False
    if not force and len(summary) > 0.5 * compacted_chars:
        logger.warning(
            "conversation %s: summary not much shorter (%d vs %d chars)",
            conversation_id, len(summary), compacted_chars,
        )
        return False

    # A message may have arrived and been answered meanwhile — that's
    # fine, it is after the cutoff. But if the cutoff message was deleted
    # (regenerate), the summary no longer matches the history.
    await db.refresh(conv)
    cutoff_msg = await db.get(Message, to_compact[-1].id)
    if cutoff_msg is None:
        logger.info("conversation %s: history changed during compaction", conversation_id)
        return False

    conv.summary = summary
    conv.summary_upto_id = cutoff_msg.id
    conv.summary_upto_at = cutoff_msg.created_at
    await db.commit()
    logger.info(
        "conversation %s: compacted %d messages (%d chars) into %d chars",
        conversation_id, len(to_compact), compacted_chars, len(summary),
    )

    # ── Warm the prompt cache for the new layout ─────────────────────────
    prompt_tokens: int | None = None
    # OpenRouter has no local prompt cache to fill, and the request would be
    # billed for the whole prompt.
    if not is_openrouter(settings):
        try:
            warm: dict = {
                "model": model,
                "messages": build(kept, summary, None),
                "stream": False,
                "max_tokens": 1,
                "temperature": 0,
            }
            if tools:
                warm["tools"] = tools
                warm["tool_choice"] = "auto"
            # Same thinking settings as the next real request, since some
            # templates render the effort level into the prompt.
            from services.llm import effective_thinking_effort, thinking_params
            warm.update(thinking_params(
                effective_thinking_effort(conv, settings), top_level_effort=False
            ))
            async with httpx.AsyncClient(timeout=httpx.Timeout(900.0)) as client:
                resp = await client.post(
                    f"{base_url}/chat/completions", headers=headers, json=warm
                )
            if resp.status_code == 200:
                prompt_tokens = (resp.json().get("usage") or {}).get("prompt_tokens")
        except asyncio.CancelledError:
            raise
        except Exception as e:
            logger.info("conversation %s: cache warm-up failed: %s", conversation_id, e)

    if prompt_tokens:
        conv.last_prompt_tokens = prompt_tokens
        await db.commit()

    await _send({
        "type": "conversation_compacted",
        "conversation_id": conversation_id,
        "summary": summary,
        "summary_upto_id": cutoff_msg.id,
        "prompt_tokens": prompt_tokens,
    })
    return True
