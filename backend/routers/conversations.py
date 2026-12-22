import re
import uuid
from datetime import datetime, timezone

import httpx
from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from dependencies import get_current_user, get_db
from models import Conversation, Message, User, UserSettings
from services.ws_hub import hub
from services import compaction
from schemas import (
    ConversationDetail,
    ConversationSummary,
    CreateConversationRequest,
    MessageOut,
    RenameConversationRequest,
    UpdateConversationRequest,
)

router = APIRouter(prefix="/api/conversations", tags=["conversations"])


def _own_or_404(conv: Conversation | None, user: User) -> Conversation:
    if conv is None or conv.user_id != user.id:
        raise HTTPException(status_code=404, detail="Conversation not found")
    return conv


def _valid_effort(value: str | None) -> str | None:
    """A known thinking level, or None (use the settings default)."""
    from services.llm import THINKING_EFFORTS
    if value is None:
        return None
    value = value.lower()
    if value not in THINKING_EFFORTS:
        raise HTTPException(status_code=422, detail="Unknown thinking_effort")
    return value


# ── CRUD ──────────────────────────────────────────────────────────────────────

@router.get("", response_model=list[ConversationSummary])
async def list_conversations(
    db: AsyncSession = Depends(get_db),
    user: User = Depends(get_current_user),
):
    result = await db.execute(
        select(Conversation)
        .where(Conversation.user_id == user.id)
        .order_by(Conversation.updated_at.desc())
    )
    convs = result.scalars().all()
    # Inject the runtime is_generating flag from the hub so clients can detect
    # in-progress streams when they first connect (e.g. after a restart or on a
    # second device).  The flag is never stored in the DB.
    return [
        {
            "id": c.id,
            "title": c.title,
            "is_secret": c.is_secret,
            "user_bubble_color": c.user_bubble_color,
            "assistant_bubble_color": c.assistant_bubble_color,
            "last_prompt_tokens": c.last_prompt_tokens,
            "thinking_effort": c.thinking_effort,
            "is_generating": hub.is_generating(c.id),
            "created_at": c.created_at,
            "updated_at": c.updated_at,
        }
        for c in convs
    ]


@router.post("", response_model=ConversationSummary, status_code=201)
async def create_conversation(
    req: CreateConversationRequest,
    db: AsyncSession = Depends(get_db),
    user: User = Depends(get_current_user),
):
    conv = Conversation(
        id=req.id or str(uuid.uuid4()),
        user_id=user.id,
        title=req.title,
        is_secret=req.is_secret,
        user_bubble_color=req.user_bubble_color,
        assistant_bubble_color=req.assistant_bubble_color,
        thinking_effort=_valid_effort(req.thinking_effort),
    )
    db.add(conv)
    await db.commit()
    await db.refresh(conv)
    return conv


@router.get("/{conv_id}", response_model=ConversationDetail)
async def get_conversation(
    conv_id: str,
    db: AsyncSession = Depends(get_db),
    user: User = Depends(get_current_user),
):
    conv = await db.get(Conversation, conv_id)
    _own_or_404(conv, user)
    # Eagerly load messages
    await db.refresh(conv, ["messages"])
    return conv


@router.patch("/{conv_id}", response_model=ConversationSummary)
async def update_conversation(
    conv_id: str,
    req: UpdateConversationRequest,
    db: AsyncSession = Depends(get_db),
    user: User = Depends(get_current_user),
):
    conv = await db.get(Conversation, conv_id)
    _own_or_404(conv, user)
    if req.title is not None:
        conv.title = req.title
    if req.is_secret is not None:
        conv.is_secret = req.is_secret
    # Bubble colours use a sentinel: passing None means "clear", so we always
    # apply them when the key is present in the body.  The client sends all
    # fields it wants to update, omitting ones it doesn't.
    if req.user_bubble_color is not None or "user_bubble_color" in req.model_fields_set:
        conv.user_bubble_color = req.user_bubble_color
    if req.assistant_bubble_color is not None or "assistant_bubble_color" in req.model_fields_set:
        conv.assistant_bubble_color = req.assistant_bubble_color
    if req.last_prompt_tokens is not None or "last_prompt_tokens" in req.model_fields_set:
        conv.last_prompt_tokens = req.last_prompt_tokens
    if "thinking_effort" in req.model_fields_set:
        # Changing the level is a setting, not activity: keep updated_at so
        # the chat doesn't jump to the top of the list.
        conv.thinking_effort = _valid_effort(req.thinking_effort)
        if req.model_fields_set == {"thinking_effort"}:
            await db.commit()
            return conv
    conv.updated_at = datetime.now(timezone.utc)
    await db.commit()
    return conv


@router.delete("/{conv_id}", status_code=204)
async def delete_conversation(
    conv_id: str,
    db: AsyncSession = Depends(get_db),
    user: User = Depends(get_current_user),
):
    conv = await db.get(Conversation, conv_id)
    _own_or_404(conv, user)
    await db.delete(conv)
    await db.commit()


# ── Messages ──────────────────────────────────────────────────────────────────

@router.post("/{conv_id}/messages", response_model=MessageOut, status_code=201)
async def add_message(
    conv_id: str,
    body: dict,
    db: AsyncSession = Depends(get_db),
    user: User = Depends(get_current_user),
):
    """
    Persist a message directly (e.g. for migration / importing history).
    Normal generation flow goes through the WebSocket endpoint.
    """
    conv = await db.get(Conversation, conv_id)
    _own_or_404(conv, user)

    msg = Message(
        id=body.get("id") or str(uuid.uuid4()),
        conversation_id=conv_id,
        role=body["role"],
        content=body.get("content", ""),
        images=body.get("images", []),
        tool_calls=body.get("tool_calls"),
        tool_call_id=body.get("tool_call_id"),
    )
    db.add(msg)
    conv.updated_at = datetime.now(timezone.utc)
    await db.commit()
    await db.refresh(msg)
    return msg


@router.delete("/{conv_id}/messages/{msg_id}", status_code=204)
async def delete_message(
    conv_id: str,
    msg_id: str,
    db: AsyncSession = Depends(get_db),
    user: User = Depends(get_current_user),
):
    conv = await db.get(Conversation, conv_id)
    _own_or_404(conv, user)

    msg = await db.get(Message, msg_id)
    if not msg or msg.conversation_id != conv_id:
        raise HTTPException(status_code=404, detail="Message not found")

    # Deleting something the summary covers (e.g. regenerating an old reply)
    # makes the summary describe a history that no longer exists — drop it;
    # the next auto-compaction writes a fresh one.
    if compaction.summary_covers(conv, msg):
        compaction.clear_summary(conv)
    await db.delete(msg)
    await db.commit()


# ── Auto-title ────────────────────────────────────────────────────────────────

class GenerateTitleRequest(BaseModel):
    first_message: str


def _extract_title(raw: str) -> str:
    """Pull the actual title out of a raw LLM reply.

    Reasoning models don't reliably honor "no thinking" instructions — some
    emit proper <think>...</think> blocks, others just dump a chain-of-thought
    preamble ("Thinking Process:\n1. ...") as plain text before the answer.
    We ask the model to end with a "TITLE: ..." marker line and prefer that;
    if it's missing, fall back to the last non-empty line so a leading
    reasoning dump doesn't become the title.
    """
    text = raw.strip()
    # Strip any <think>…</think> blocks the model may have emitted.
    text = re.sub(r"<think>[\s\S]*?</think>", "", text)
    text = re.sub(r"<think>[\s\S]*", "", text)  # unclosed block

    # Prefer an explicit "TITLE: ..." marker — take the last match in case
    # the model echoes the instruction earlier in a reasoning block.
    matches = re.findall(r"(?im)^\s*title\s*:\s*(.+?)\s*$", text)
    if matches:
        candidate = matches[-1]
    else:
        # No marker: assume the real answer is the last non-empty line,
        # since reasoning preambles precede the final answer.
        lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
        candidate = lines[-1] if lines else text

    return candidate.strip().strip("\"'`")


# Titles generated before the first response (see ws.py). The client still calls
# generate-title after the first exchange; answering from here avoids a second
# LLM request that would evict the freshly built prompt cache (single slot).
PRETITLED: dict[str, str] = {}


async def request_title(
    settings: dict, first_message: str, timeout: float = 15.0
) -> str:
    """Ask the LLM for a short title. Raises on any failure."""
    # Mirror llm.py's resolution order so the same LLM is always used.
    base_url = (
        settings.get("baseUrlHome")
        or settings.get("baseUrl")
        or "http://localhost:5000/v1"
    ).rstrip("/")
    model = settings.get("selectedModel") or ""
    api_key = settings.get("apiKey") or ""

    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"

    prompt = (
        "Generate a short conversation title (max 6 words) for a chat that "
        f"starts with: {first_message}"
    )

    async with httpx.AsyncClient(timeout=httpx.Timeout(timeout)) as client:
        resp = await client.post(
            f"{base_url}/chat/completions",
            headers=headers,
            json={
                "model": model,
                "messages": [
                    # Strong system instruction to suppress thinking/reasoning.
                    {
                        "role": "system",
                        "content": (
                            "You output only a single short title, nothing else. "
                            "No thinking, no reasoning steps, no explanation, no quotes. "
                            "End your reply with exactly one line in the format "
                            "'TITLE: <the title>' and nothing after it."
                        ),
                    },
                    {"role": "user", "content": prompt},
                ],
                "stream": False,
                # Reasoning models (e.g. Qwen3) can spend several hundred
                # tokens on their <think>/reasoning_content trace before
                # emitting the actual TITLE line.
                "max_tokens": 1024,
                "enable_thinking": False,
                "chat_template_kwargs": {"enable_thinking": False},
            },
        )

    if resp.status_code != 200:
        raise HTTPException(status_code=502, detail=f"LLM error: {resp.status_code}")

    try:
        msg = resp.json()["choices"][0]["message"]
        raw: str = msg.get("content") or msg.get("reasoning_content") or ""
    except (KeyError, IndexError, ValueError):
        raise HTTPException(status_code=502, detail="Unexpected LLM response")

    title = _extract_title(raw)
    if not title:
        raise HTTPException(status_code=502, detail="LLM returned empty title")
    if len(title) > 60:
        title = title[:60].rstrip() + "…"
    return title


def _fallback_title(first_message: str) -> str:
    """Title from the first words of the message; no LLM request needed."""
    words = first_message.split()
    title = " ".join(words[:6])
    truncated = len(words) > 6
    if len(title) > 60:
        title, truncated = title[:60].rstrip(), True
    if truncated:
        title += "…"
    return title or "New chat"


@router.post("/{conv_id}/generate-title")
async def generate_title(
    conv_id: str,
    req: GenerateTitleRequest,
    db: AsyncSession = Depends(get_db),
    user: User = Depends(get_current_user),
):
    """Ask the LLM for a short title, persist it, and return it."""
    conv = await db.get(Conversation, conv_id)
    _own_or_404(conv, user)

    pre = PRETITLED.pop(conv_id, None)
    if pre:
        return {"title": pre}

    # Once the assistant has replied, an LLM request here would overwrite the
    # prompt cache that was just built for this conversation (llama.cpp has a
    # single slot) and the next turn would have to re-process the whole prompt.
    # That happens when the pre-title (ws.py) failed, e.g. on a cold server, so
    # fall back to a title made from the first words instead.
    replied = (await db.execute(
        select(Message.id).where(
            Message.conversation_id == conv_id, Message.role == "assistant"
        ).limit(1)
    )).first() is not None
    if replied:
        title = _fallback_title(req.first_message)
        conv.title = title
        conv.updated_at = datetime.now(timezone.utc)
        await db.commit()
        return {"title": title}

    us = await db.get(UserSettings, user.id)
    settings: dict = dict(us.data) if us else {}
    title = await request_title(settings, req.first_message)

    conv.title = title
    conv.updated_at = datetime.now(timezone.utc)
    await db.commit()

    return {"title": title}
