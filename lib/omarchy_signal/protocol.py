# SPDX-License-Identifier: GPL-3.0-or-later
"""Wire format between the bridge and its local clients (TUI, CLI, Quickshell).

Newline-delimited JSON over a Unix socket. Requests carry an ``id`` and an
``op``; replies echo the ``id``. Unsolicited ``event`` objects are pushed to
clients that sent ``subscribe``.

    -> {"id": 1, "op": "conversations"}
    <- {"id": 1, "ok": true, "result": [...]}
    <- {"event": "message", "data": {...}}

Limits are enforced on both sides: a request line longer than
:data:`MAX_REQUEST_BYTES` closes the connection, and every op has an explicit
parameter schema (see :func:`validate_request`) so unknown keys are ignored
and wrong types are rejected before any code runs on them.
"""

from __future__ import annotations

import json
from typing import Any

MAX_REQUEST_BYTES = 1 * 1024 * 1024
MAX_STRING_LENGTH = 64 * 1024        # any single string parameter (message text etc.)
MAX_EVENT_BYTES = 8 * 1024 * 1024
PROTOCOL_VERSION = 1

# Signal's apps offer "delete for everyone" for a day after sending (the
# server-tunable global.normalDeleteMaxAgeInSeconds, one day by default).
# Other people's phones ignore a delete that arrives much later, but your own
# devices always apply it, so past the window a message would vanish for you
# and stay for them. Note to Self has no limit.
DELETE_FOR_EVERYONE_MS = 24 * 60 * 60 * 1000


def delete_for_everyone_refusal(ts: int, now_ms: int, *, outgoing: bool, deleted: bool, note_to_self: bool) -> str:
    """Why a message cannot be deleted for everyone, or "" when it can.

    The bridge enforces this; the clients ask the same question first so they
    can say so instead of offering something that will be refused. The chat
    window's copy is deleteForEveryoneRefusal in Model.js, and both are
    held to tests/vectors/model.json."""
    if not outgoing:
        return "you can only delete your own messages for everyone"
    if deleted:
        return "that message is already deleted"
    if not note_to_self and now_ms - ts >= DELETE_FOR_EVERYONE_MS:
        return "Signal only allows delete for everyone within 24 hours of sending; delete it for me instead"
    return ""

# op -> {param: (type, required)}
OPS: dict[str, dict[str, tuple[type | tuple[type, ...], bool]]] = {
    "ping": {},
    "status": {},
    "subscribe": {},
    "unsubscribe": {},
    "conversations": {"includeArchived": (bool, False)},
    "history": {"conversation": (str, True), "before": (int, False), "limit": (int, False)},
    "message": {"conversation": (str, True), "ts": (int, True)},
    "search": {"query": (str, True), "limit": (int, False)},
    "contacts": {},
    "groups": {},
    "refresh": {},
    "resolve": {"query": (str, True)},
    "send": {"conversation": (str, True), "text": (str, False), "attachments": (list, False),
             "quoteTs": (int, False), "quoteAuthor": (str, False), "quoteText": (str, False),
             "voiceNote": (bool, False)},
    "markRead": {"conversation": (str, True)},
    "typing": {"conversation": (str, True), "stop": (bool, False)},
    "react": {"conversation": (str, True), "ts": (int, True), "author": (str, True), "emoji": (str, True),
              "remove": (bool, False)},
    "mute": {"conversation": (str, True), "muted": (bool, True)},
    "archive": {"conversation": (str, True), "archived": (bool, True)},
    "attachment": {"conversation": (str, True), "ts": (int, True), "id": (str, True)},
    "link": {"deviceName": (str, False)},
    "linkFinish": {},
    "clearHistory": {},
    "demo": {"text": (str, False), "name": (str, False)},
    "reloadConfig": {},
    "delete": {"conversation": (str, True), "ts": (int, True)},
    "deleteLocal": {"conversation": (str, True), "ts": (int, True), "sender": (str, False)},
    "deleteConversation": {"conversation": (str, True)},
    "edit": {"conversation": (str, True), "ts": (int, True), "text": (str, True)},
    "setExpiration": {"conversation": (str, True), "seconds": (int, True)},
    "block": {"conversation": (str, True), "blocked": (bool, True)},
    "messageRequest": {"conversation": (str, True), "accept": (bool, True)},
    "identities": {"conversation": (str, True)},
    "trust": {"conversation": (str, True), "safetyNumber": (str, False)},
    "groupInfo": {"conversation": (str, True)},
    "leaveGroup": {"conversation": (str, True)},
    "createGroup": {"name": (str, True), "members": (list, True)},
    "renameGroup": {"conversation": (str, True), "name": (str, True)},
    # A call is named by "call", never "id": that is the request's own id.
    "calls": {},
    "callStart": {"conversation": (str, True)},
    "callAccept": {"call": (str, True)},
    "callReject": {"call": (str, True)},
    "callHangup": {"call": (str, True)},
    "callMute": {"call": (str, True), "muted": (bool, True)},
    "callDevices": {},
    "callSetDevice": {"kind": (str, True), "name": (str, False)},
    # Audio/video media helpers and voice/video recording.
    "audioLevels": {"path": (str, True)},
    "audioTrim": {"path": (str, True), "trimStartMs": (int, False), "trimEndMs": (int, False)},
    "videoPoster": {"path": (str, True), "atMs": (int, False)},
    "videoScrubProxy": {"path": (str, True)},
    "voiceRecordStart": {"conversation": (str, False)},
    "voiceRecordPause": {},
    "voiceRecordResume": {},
    "voiceRecordStop": {},
    "voiceRecordCancel": {"path": (str, False)},
    "videoRecordPrepare": {},
    "videoRecordFinalize": {"path": (str, True), "quality": (str, False),
                            "trimStartMs": (int, False), "trimEndMs": (int, False)},
    "videoRecordDiscard": {"path": (str, True)},
    "micMeterStart": {},
    "micMeterStop": {},
    "shutdown": {},
}


class ProtocolError(ValueError):
    req_id: Any = None   # set by validate_request once the id is known


def encode(obj: Any) -> bytes:
    return (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")


def decode(raw: bytes) -> Any:
    try:
        return json.loads(raw)
    except ValueError as exc:
        raise ProtocolError("malformed JSON") from exc


def validate_request(msg: Any) -> tuple[Any, str, dict]:
    """Return ``(id, op, params)`` for a well-formed request or raise.

    Once the id has been checked, every later error carries it in
    ``ProtocolError.req_id`` so the bridge can answer that request."""
    if not isinstance(msg, dict):
        raise ProtocolError("request must be an object")
    req_id = msg.get("id")
    if not isinstance(req_id, (int, str)) or isinstance(req_id, bool):
        raise ProtocolError("request id must be an int or string")
    if isinstance(req_id, str) and len(req_id) > 64:
        raise ProtocolError("request id too long")
    try:
        return _validate_body(req_id, msg)
    except ProtocolError as exc:
        exc.req_id = req_id
        raise


def _validate_body(req_id: Any, msg: dict) -> tuple[Any, str, dict]:
    op = msg.get("op")
    if not isinstance(op, str) or op not in OPS:
        raise ProtocolError("unknown op")
    schema = OPS[op]
    params: dict = {}
    for name, (typ, required) in schema.items():
        if name in msg:
            value = msg[name]
            if isinstance(value, bool) and typ is int:
                raise ProtocolError(f"{name} must be an integer")
            if not isinstance(value, typ):
                raise ProtocolError(f"{name} has the wrong type")
            if isinstance(value, str) and len(value) > MAX_STRING_LENGTH:
                raise ProtocolError(f"{name} is too long")
            if isinstance(value, list):
                if len(value) > 32 or not all(isinstance(v, str) and len(v) < 4096 for v in value):
                    raise ProtocolError(f"{name} must be a short list of strings")
            params[name] = value
        elif required:
            raise ProtocolError(f"{name} is required")
    return req_id, op, params


def reply(req_id: Any, result: Any = None) -> dict:
    return {"id": req_id, "ok": True, "result": result}


def error(req_id: Any, message: str, *, code: str = "error") -> dict:
    return {"id": req_id, "ok": False, "error": str(message)[:500], "code": code}


def event(name: str, data: Any = None) -> dict:
    return {"event": name, "data": data}
