from datetime import datetime, timezone

from sqlalchemy import Boolean, DateTime, ForeignKey, Integer, JSON, String, Text
from sqlalchemy.orm import Mapped, mapped_column, relationship

from database import Base


def _utcnow() -> datetime:
    return datetime.now(timezone.utc)


class User(Base):
    __tablename__ = "users"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    username: Mapped[str] = mapped_column(String, unique=True, index=True)
    hashed_password: Mapped[str] = mapped_column(String)
    totp_secret: Mapped[str | None] = mapped_column(String, nullable=True)
    totp_enabled: Mapped[bool] = mapped_column(Boolean, default=False)
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=_utcnow
    )

    conversations: Mapped[list["Conversation"]] = relationship(back_populates="user")
    settings: Mapped["UserSettings | None"] = relationship(
        back_populates="user", uselist=False
    )
    refresh_tokens: Mapped[list["RefreshToken"]] = relationship(back_populates="user")


class RefreshToken(Base):
    """Server-side record for each issued refresh token.

    Enables stateful refresh-token rotation: on every ``/refresh`` call the
    current row is marked revoked and a new row is inserted.  If a revoked
    token is presented again (re-use attack) the entire rotation family is
    revoked, forcing a full re-login on every device.
    """

    __tablename__ = "refresh_tokens"

    jti: Mapped[str] = mapped_column(String, primary_key=True)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"), index=True)
    # Rotation family — all tokens issued in the same chain share a family_id.
    family_id: Mapped[str] = mapped_column(String, index=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    revoked: Mapped[bool] = mapped_column(Boolean, default=False)
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=_utcnow
    )

    user: Mapped["User"] = relationship(back_populates="refresh_tokens")


class UserSettings(Base):
    __tablename__ = "user_settings"

    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"), primary_key=True)
    # Stores the AppSettings JSON blob from the Flutter app.
    # Sensitive fields (e.g. apiKey) are AES-256-GCM encrypted — see auth.py.
    data: Mapped[dict] = mapped_column(JSON, default=dict)

    user: Mapped["User"] = relationship(back_populates="settings")


class Conversation(Base):
    __tablename__ = "conversations"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"), index=True)
    title: Mapped[str] = mapped_column(String, default="New Conversation")
    is_secret: Mapped[bool] = mapped_column(Boolean, default=False)
    user_bubble_color: Mapped[int | None] = mapped_column(Integer, nullable=True)
    assistant_bubble_color: Mapped[int | None] = mapped_column(Integer, nullable=True)
    last_prompt_tokens: Mapped[int | None] = mapped_column(Integer, nullable=True)
    # Thinking level for this chat: default/off/low/medium/high/max. Null means
    # the user's default from the settings.
    thinking_effort: Mapped[str | None] = mapped_column(String, nullable=True)
    # Context compaction: an LLM-written summary that replaces every message up
    # to and including summary_upto_id in the prompt. The user still sees the
    # full history; only the model gets the summary instead.
    summary: Mapped[str | None] = mapped_column(Text, nullable=True)
    summary_upto_id: Mapped[str | None] = mapped_column(String, nullable=True)
    summary_upto_at: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True
    )
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=_utcnow
    )
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=_utcnow
    )

    user: Mapped["User"] = relationship(back_populates="conversations")
    messages: Mapped[list["Message"]] = relationship(
        back_populates="conversation",
        order_by="Message.created_at",
        cascade="all, delete-orphan",
    )


class Message(Base):
    __tablename__ = "messages"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    conversation_id: Mapped[str] = mapped_column(
        ForeignKey("conversations.id"), index=True
    )
    # "user" | "assistant" | "tool"
    role: Mapped[str] = mapped_column(String)
    content: Mapped[str] = mapped_column(Text, default="")
    # List of data-URL strings (multimodal user messages)
    images: Mapped[list] = mapped_column(JSON, default=list)
    # OpenAI-format tool_calls array (assistant messages that invoke tools)
    tool_calls: Mapped[list | None] = mapped_column(JSON, nullable=True)
    # tool_call_id for tool-result messages
    tool_call_id: Mapped[str | None] = mapped_column(String, nullable=True)
    # True when the reply stopped at the max-tokens limit (can be continued).
    truncated: Mapped[bool] = mapped_column(Boolean, default=False)
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=_utcnow
    )

    conversation: Mapped["Conversation"] = relationship(back_populates="messages")
