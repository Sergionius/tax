import json
import logging
import os
import sqlite3
import time
import uuid
import asyncio
from contextlib import asynccontextmanager, suppress
from datetime import datetime, timedelta, timezone
from typing import Literal, Optional

from fastapi import BackgroundTasks, Depends, FastAPI, HTTPException, Query, Request, WebSocket, status
from starlette.websockets import WebSocketDisconnect
from fastapi.security import HTTPBearer, HTTPAuthorizationCredentials
from pydantic import BaseModel, Field

try:
    from server import apns, storage
    from server.relay import RelayHub
    from server.logging_config import configure_logging, log_event
except ModuleNotFoundError:  # Standalone deployment runs with server/ as the working directory.
    import apns
    import storage
    from relay import RelayHub
    from logging_config import configure_logging, log_event

DB_PATH = os.environ.get("TAX_DB_PATH", "/data/tax.db")
API_KEY = os.environ.get("TAX_API_KEY", "")
DEFAULT_REMOTE_HOST_ID = os.environ.get("TAX_REMOTE_HOST_ID", "mac-main")
# Agent content storage is opt-in; retention maintenance runs hourly.
DEFAULT_TASK_RETENTION_DAYS = 7
TASK_RETENTION_INTERVAL_SECONDS = 3600

# Presence-aware push deferral: while a fresh heartbeat reports the Mac user
# as active, pushes are stored as deferred and flushed once the user leaves.
DEFAULT_PRESENCE_IDLE_THRESHOLD_SECONDS = 90.0
DEFAULT_PRESENCE_TTL_SECONDS = 120.0
DEFAULT_DEFERRED_MAX_AGE_SECONDS = 300.0
DEFAULT_AWAY_DEBOUNCE_SECONDS = 60.0
DEFERRED_SCAN_INTERVAL_SECONDS = 15
# Resolved from TAX_PRESENCE_* / TAX_DEFERRED_* env by resolve_presence_settings()
# at startup; tests may override these module attributes directly.
PRESENCE_IDLE_THRESHOLD_SECONDS = DEFAULT_PRESENCE_IDLE_THRESHOLD_SECONDS
PRESENCE_TTL_SECONDS = DEFAULT_PRESENCE_TTL_SECONDS
DEFERRED_MAX_AGE_SECONDS = DEFAULT_DEFERRED_MAX_AGE_SECONDS
AWAY_DEBOUNCE_SECONDS = DEFAULT_AWAY_DEBOUNCE_SECONDS

# Public history projection for GET task/tasks: hides device_token and the legacy status/reply columns.
TASK_HISTORY_COLUMNS = (
    "id, title, body, context, logs, source, agent, app, "
    "host_id, orca_terminal_handle, orca_worktree_id, orca_tab_id, orca_pane_key, "
    "push_status, push_attempted_at, push_environment, apns_status_code, apns_reason, "
    "deferred_release_reason, apns_id, "
    "created_at, updated_at"
)

APNS_KEY_ID = os.environ.get("TAX_APNS_KEY_ID", "")
APNS_TEAM_ID = os.environ.get("TAX_APNS_TEAM_ID", "")
APNS_BUNDLE_ID = os.environ.get("TAX_APNS_BUNDLE_ID", "")
APNS_KEY_PATH = os.environ.get("TAX_APNS_KEY_PATH", "")
APNS_USE_SANDBOX = os.environ.get("TAX_APNS_USE_SANDBOX", "").lower() in ("1", "true", "yes")

security = HTTPBearer()
logger = configure_logging("tax-server")
relay_hub = RelayHub()


def require_api_key(credentials: HTTPAuthorizationCredentials = Depends(security)):
    token = credentials.credentials
    if not API_KEY or token != API_KEY:
        log_event(logger, "auth_failed", level=logging.WARNING, token_length=len(token), configured=bool(API_KEY))
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or missing API key",
            headers={"WWW-Authenticate": "Bearer"},
        )
    log_event(logger, "auth_ok", level=logging.DEBUG)
    return token


def agent_content_storage_enabled() -> bool:
    """Opt-in flag for storing agent context/logs; only the exact value "1" enables it."""
    return os.environ.get("TAX_STORE_AGENT_CONTENT", "") == "1"


def resolve_content_settings() -> tuple[bool, int]:
    """Resolve content-storage and retention settings at startup.

    Raises ValueError when TAX_TASK_RETENTION_DAYS is not a positive integer;
    the lifespan turns this into a startup failure.
    """
    store_content = agent_content_storage_enabled()
    raw_days = os.environ.get("TAX_TASK_RETENTION_DAYS", "").strip()
    if not raw_days:
        return store_content, DEFAULT_TASK_RETENTION_DAYS
    try:
        retention_days = int(raw_days)
    except ValueError as error:
        raise ValueError(f"TAX_TASK_RETENTION_DAYS must be a positive integer, got {raw_days!r}") from error
    if retention_days <= 0:
        raise ValueError(f"TAX_TASK_RETENTION_DAYS must be a positive integer, got {raw_days!r}")
    return store_content, retention_days


def _resolve_positive_env_number(name: str, default: float) -> float:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        value = float(raw)
    except ValueError as error:
        raise ValueError(f"{name} must be a positive number, got {raw!r}") from error
    if value <= 0:
        raise ValueError(f"{name} must be a positive number, got {raw!r}")
    return value


def resolve_presence_settings() -> tuple[float, float, float, float]:
    """Resolve presence deferral thresholds at startup.

    Raises ValueError when any TAX_PRESENCE_* / TAX_DEFERRED_* setting is not
    a positive number; the lifespan turns this into a startup failure.
    """
    idle_threshold = _resolve_positive_env_number(
        "TAX_PRESENCE_IDLE_THRESHOLD", DEFAULT_PRESENCE_IDLE_THRESHOLD_SECONDS
    )
    ttl_seconds = _resolve_positive_env_number("TAX_PRESENCE_TTL_SECONDS", DEFAULT_PRESENCE_TTL_SECONDS)
    max_age_seconds = _resolve_positive_env_number("TAX_DEFERRED_MAX_AGE_SECONDS", DEFAULT_DEFERRED_MAX_AGE_SECONDS)
    away_debounce = _resolve_positive_env_number("TAX_AWAY_DEBOUNCE_SECONDS", DEFAULT_AWAY_DEBOUNCE_SECONDS)
    return idle_threshold, ttl_seconds, max_age_seconds, away_debounce


def init_db():
    storage.initialize(DB_PATH, default_host_id=DEFAULT_REMOTE_HOST_ID)


async def retention_loop(retention_days: int) -> None:
    """Hourly retention cleanup between short-lived connections.

    Periodic failures are logged without content and retried on the next
    iteration; the loop only ends when cancelled at shutdown.
    """
    while True:
        await asyncio.sleep(TASK_RETENTION_INTERVAL_SECONDS)
        try:
            deleted = storage.run_retention_cleanup(DB_PATH, retention_days=retention_days)
        except Exception as error:
            log_event(logger, "task_retention_failed", level=logging.ERROR, error=str(error))
            continue
        log_event(logger, "task_retention_cleanup", level=logging.DEBUG, deleted=deleted)


@asynccontextmanager
async def lifespan(app: FastAPI):
    # Invalid configuration must fail startup before the database is touched.
    store_content, retention_days = resolve_content_settings()
    presence_idle_threshold, presence_ttl, deferred_max_age, away_debounce = resolve_presence_settings()
    global PRESENCE_IDLE_THRESHOLD_SECONDS, PRESENCE_TTL_SECONDS, DEFERRED_MAX_AGE_SECONDS, AWAY_DEBOUNCE_SECONDS
    PRESENCE_IDLE_THRESHOLD_SECONDS = presence_idle_threshold
    PRESENCE_TTL_SECONDS = presence_ttl
    DEFERRED_MAX_AGE_SECONDS = deferred_max_age
    AWAY_DEBOUNCE_SECONDS = away_debounce
    init_db()
    # Startup maintenance (content purge + retention delete); a failure here
    # is a startup failure.
    try:
        storage.run_startup_cleanup(DB_PATH, store_agent_content=store_content, retention_days=retention_days)
    except Exception as error:
        log_event(logger, "startup_cleanup_failed", level=logging.ERROR, error=str(error))
        raise
    app.state.retention_task = asyncio.create_task(retention_loop(retention_days))
    app.state.deferred_push_task = asyncio.create_task(deferred_push_loop())
    try:
        yield
    finally:
        app.state.retention_task.cancel()
        app.state.deferred_push_task.cancel()
        with suppress(asyncio.CancelledError):
            await app.state.retention_task
        with suppress(asyncio.CancelledError):
            await app.state.deferred_push_task


app = FastAPI(title="tax — Task Agent eXchange", lifespan=lifespan)


@app.middleware("http")
async def request_logging(request: Request, call_next):
    request_id = request.headers.get("x-request-id") or uuid.uuid4().hex
    started = time.monotonic()
    try:
        response = await call_next(request)
    except Exception:
        log_event(
            logger,
            "request_failed",
            level=logging.ERROR,
            request_id=request_id,
            method=request.method,
            path=request.url.path,
            duration_ms=round((time.monotonic() - started) * 1000),
        )
        raise
    response.headers["x-request-id"] = request_id
    log_event(
        logger,
        "request_completed",
        request_id=request_id,
        method=request.method,
        path=request.url.path,
        status_code=response.status_code,
        duration_ms=round((time.monotonic() - started) * 1000),
    )
    return response


class PushPayload(BaseModel):
    device_token: Optional[str] = Field(default=None, max_length=512)
    title: str = Field(min_length=1, max_length=256)
    body: str = Field(min_length=1, max_length=4096)
    context: Optional[str] = Field(default="", max_length=100_000)
    logs: Optional[str] = Field(default="", max_length=500_000)
    source: Optional[str] = ""
    agent: Optional[str] = ""
    app: Optional[str] = ""
    host_id: Optional[str] = Field(default="", max_length=256)
    orca_terminal_handle: Optional[str] = ""
    orca_worktree_id: Optional[str] = ""
    orca_tab_id: Optional[str] = ""
    orca_pane_key: Optional[str] = ""


class HostActivityPayload(BaseModel):
    host_id: str = Field(default=DEFAULT_REMOTE_HOST_ID, max_length=256)
    idle_seconds: float = Field(ge=0)
    screen_locked: bool = False


class DevicePreferences(BaseModel):
    push_mode: Literal["all", "tax", "off"] = "all"


class DeviceTokenPayload(BaseModel):
    device_token: str = Field(min_length=1, max_length=512)
    preferences: DevicePreferences = Field(default_factory=DevicePreferences)


class TaskReadPayload(BaseModel):
    host_id: str = Field(min_length=1, max_length=256)
    orca_terminal_handle: str = Field(min_length=1, max_length=1024)


def db_conn():
    return storage.connect(DB_PATH)


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def row_to_dict(row: sqlite3.Row) -> dict:
    return dict(row)


async def send_apns(
    device_token: str,
    title: str,
    body: str,
    task_id: str,
    app_name: str = "",
    source: str = "",
    agent: str = "",
    host_id: str = "",
    workspace_id: str = "",
    terminal_id: str = "",
):
    config = apns.APNSConfig(
        key_id=APNS_KEY_ID,
        team_id=APNS_TEAM_ID,
        bundle_id=APNS_BUNDLE_ID,
        key_path=APNS_KEY_PATH,
        use_sandbox=APNS_USE_SANDBOX,
    )
    result = await apns.send(
        config,
        logger,
        device_token,
        title,
        body,
        task_id,
        app_name,
        source,
        agent,
        host_id,
        workspace_id,
        terminal_id,
    )
    conn = None
    try:
        conn = db_conn()
        conn.execute(
            "UPDATE tasks SET push_status = ?, push_attempted_at = ?, push_environment = ?, "
            "apns_status_code = ?, apns_reason = ?, apns_id = ?, updated_at = ? "
            "WHERE id = ? AND push_status IN ('queued', 'sending')",
            (
                result.status,
                now_iso(),
                result.environment,
                result.status_code,
                result.reason,
                result.apns_id,
                now_iso(),
                task_id,
            ),
        )
        conn.commit()
    except sqlite3.Error as error:
        log_event(logger, "apns_result_store_failed", level=logging.ERROR, task_id=task_id, error=str(error))
    finally:
        if conn is not None:
            conn.close()
    return result


def device_registration(token: Optional[str] = None) -> Optional[sqlite3.Row]:
    conn = db_conn()
    try:
        if token:
            return conn.execute("SELECT token, preferences FROM device_tokens WHERE token = ?", (token,)).fetchone()
        return conn.execute("SELECT token, preferences FROM device_tokens ORDER BY updated_at DESC LIMIT 1").fetchone()
    finally:
        conn.close()


def push_mode_for(registration: Optional[sqlite3.Row]) -> str:
    if not registration or not registration["preferences"]:
        return "all"
    try:
        preferences = json.loads(registration["preferences"])
    except (TypeError, json.JSONDecodeError):
        return "all"
    mode = preferences.get("push_mode", "all")
    return mode if mode in {"all", "tax", "off"} else "all"


def should_send_push(mode: str, app_name: str) -> tuple[bool, Optional[str]]:
    if mode == "off":
        return False, "push_mode_off"
    if mode == "tax" and app_name != "tax":
        return False, "app_filtered"
    return True, None


def presence_is_active(host_id: str) -> bool:
    """True while a fresh heartbeat reports the Mac user as active.

    Missing, stale (older than PRESENCE_TTL_SECONDS) or unparseable presence
    data means the signal is unavailable and the user must not be treated as
    active — pushes then keep the immediate delivery behaviour.
    """
    conn = db_conn()
    try:
        row = storage.get_host_presence(conn, host_id)
    finally:
        conn.close()
    if row is None or row["active"] != 1:
        return False
    updated_at = storage._parse_utc(row["updated_at"])
    if updated_at is None:
        return False
    return datetime.now(timezone.utc) - updated_at <= timedelta(seconds=PRESENCE_TTL_SECONDS)


def presence_decision(host_id: str) -> tuple[bool, str]:
    """Return the away decision and its diagnostic reason from one snapshot."""
    conn = db_conn()
    try:
        row = storage.get_host_presence(conn, host_id)
    finally:
        conn.close()
    if row is None:
        return True, "presence_missing"
    now = datetime.now(timezone.utc)
    updated_at = storage._parse_utc(row["updated_at"])
    if updated_at is None:
        return True, "presence_missing"
    if now - updated_at > timedelta(seconds=PRESENCE_TTL_SECONDS):
        return True, "presence_stale"
    if row["screen_locked"]:
        return True, "screen_locked"
    if row["active"] == 1:
        return False, "away_idle"
    last_active_at = storage._parse_utc(row["last_active_at"])
    if last_active_at is None:
        return True, "away_idle"
    return now - last_active_at >= timedelta(seconds=AWAY_DEBOUNCE_SECONDS), "away_idle"


def deferred_release_reason(host_id: str) -> str:
    return presence_decision(host_id)[1]


def user_has_left(host_id: str) -> bool:
    """True once the user's absence is confirmed enough to flush parked pushes.

    Absence is treated as confirmed when presence data is missing, stale
    (older than PRESENCE_TTL_SECONDS) or unparseable — the immediate-delivery
    fallback — or when a fresh heartbeat reports inactivity that has been
    sustained for AWAY_DEBOUNCE_SECONDS since the last active heartbeat.
    The debounce absorbs brief input pauses (for example reading a response
    without touching the mouse) that cross the idle threshold momentarily.
    """
    conn = db_conn()
    try:
        row = storage.get_host_presence(conn, host_id)
    finally:
        conn.close()
    if row is None:
        return True
    updated_at = storage._parse_utc(row["updated_at"])
    if updated_at is None or datetime.now(timezone.utc) - updated_at > timedelta(seconds=PRESENCE_TTL_SECONDS):
        return True
    if row["active"] == 1:
        return False
    last_active_at = storage._parse_utc(row["last_active_at"])
    if last_active_at is None:
        # Inactive without a known last-active heartbeat: nothing to debounce.
        return True
    return datetime.now(timezone.utc) - last_active_at >= timedelta(seconds=AWAY_DEBOUNCE_SECONDS)


async def flush_due_deferred_tasks() -> dict[str, int]:
    """Deliver or expire tasks parked with push_status='deferred'.

    A deferred row older than DEFERRED_MAX_AGE_SECONDS is skipped as expired
    without a push. Every remaining deferred row is delivered through the
    regular APNs path once the user's absence is confirmed (user_has_left):
    either a fresh heartbeat has reported inactivity for the away debounce
    window, or no (fresh) presence data exists — which restores the
    immediate-delivery behaviour.
    """
    conn = db_conn()
    try:
        rows = conn.execute(
            "SELECT id, device_token, title, body, source, agent, app, host_id, "
            "orca_terminal_handle, orca_worktree_id, created_at "
            "FROM tasks WHERE push_status = 'deferred'"
        ).fetchall()
    finally:
        conn.close()

    now = datetime.now(timezone.utc)
    # One presence snapshot per host is used for both the decision and its audit reason.
    presence_by_host: dict[str, tuple[bool, str]] = {}
    for row in rows:
        host_id = row["host_id"] or DEFAULT_REMOTE_HOST_ID
        if host_id not in presence_by_host:
            presence_by_host[host_id] = presence_decision(host_id)
    expired: list[str] = []
    delivered = 0
    for row in rows:
        created_at = storage._parse_utc(row["created_at"])
        if created_at is not None and now - created_at > timedelta(seconds=DEFERRED_MAX_AGE_SECONDS):
            expired.append(row["id"])
        elif presence_by_host[row["host_id"] or DEFAULT_REMOTE_HOST_ID][0]:
            host_id = row["host_id"] or DEFAULT_REMOTE_HOST_ID
            conn = db_conn()
            try:
                claimed = conn.execute(
                    "UPDATE tasks SET push_status = 'sending', deferred_release_reason = ?, updated_at = ? "
                    "WHERE id = ? AND push_status = 'deferred'",
                    (presence_by_host[host_id][1], now_iso(), row["id"]),
                ).rowcount
                conn.commit()
            finally:
                conn.close()
            if not claimed:
                continue
            await send_apns(
                row["device_token"],
                row["title"] or "",
                row["body"] or "",
                row["id"],
                row["app"] or "",
                row["source"] or "",
                row["agent"] or "",
                host_id,
                row["orca_worktree_id"] or "",
                row["orca_terminal_handle"] or "",
            )
            delivered += 1

    if expired:
        marked_at = now_iso()
        conn = db_conn()
        try:
            conn.executemany(
                "UPDATE tasks SET push_status = 'skipped', apns_reason = 'deferred_expired', updated_at = ? "
                "WHERE id = ? AND push_status = 'deferred'",
                [(marked_at, task_id) for task_id in expired],
            )
            conn.commit()
        finally:
            conn.close()
    if delivered or expired:
        log_event(logger, "deferred_flush", delivered=delivered, expired=len(expired))
    return {"delivered": delivered, "expired": len(expired)}


async def deferred_push_loop() -> None:
    """Periodic flush of deferred pushes between short-lived connections.

    Periodic failures are logged without content and retried on the next
    iteration; the loop only ends when cancelled at shutdown.
    """
    while True:
        await asyncio.sleep(DEFERRED_SCAN_INTERVAL_SECONDS)
        try:
            await flush_due_deferred_tasks()
        except Exception as error:
            log_event(logger, "deferred_flush_failed", level=logging.ERROR, error=str(error))
            continue


@app.websocket("/relay/{role}")
async def relay_socket(websocket: WebSocket, role: str, host_id: str, device_id: str):
    authorization = websocket.headers.get("authorization", "")
    if not API_KEY or authorization != f"Bearer {API_KEY}":
        await websocket.close(code=4401, reason="unauthorized")
        return
    if role not in {"host", "device"} or not host_id or not device_id or len(host_id) > 128 or len(device_id) > 128:
        await websocket.close(code=4400, reason="invalid route")
        return
    peer = await relay_hub.connect(role, host_id, device_id, websocket)
    try:
        await relay_hub.run(role, host_id, device_id, peer)
    except WebSocketDisconnect:
        pass
    finally:
        await relay_hub.disconnect(role, host_id, device_id, peer)


@app.post("/push", dependencies=[Depends(require_api_key)])
async def push(payload: PushPayload, background_tasks: BackgroundTasks):
    task_id = os.urandom(16).hex()
    created_at = now_iso()
    registration = device_registration(payload.device_token)
    device_token = payload.device_token or (registration["token"] if registration else None)
    mode = push_mode_for(registration)
    send_push, skip_reason = should_send_push(mode, payload.app or "")
    host_id = payload.host_id or DEFAULT_REMOTE_HOST_ID
    push_allowed = bool(send_push and device_token)
    # While a fresh heartbeat reports the Mac user as active, hold the push as
    # deferred; the flush loop delivers it once the user has left the Mac.
    push_deferred = push_allowed and presence_is_active(host_id)
    push_enqueued = push_allowed and not push_deferred
    if not push_allowed:
        skip_reason = skip_reason or "device_token_missing"
    elif push_deferred:
        skip_reason = "user_active_mac"

    log_event(
        logger,
        "task_created",
        task_id=task_id,
        token_configured=bool(device_token),
        source=payload.source,
        agent=payload.agent,
        app=payload.app,
        terminal_handle=payload.orca_terminal_handle,
        push_mode=mode,
    )

    # Storage policy applies to the database only: title/body, routing fields
    # and push diagnostics are always stored, while context/logs are kept as
    # empty strings unless content storage is explicitly opted into.
    if agent_content_storage_enabled():
        stored_context, stored_logs = payload.context, payload.logs
    else:
        stored_context, stored_logs = "", ""

    conn = db_conn()
    try:
        conn.execute(
            "INSERT INTO tasks "
            "(id, device_token, title, body, context, logs, source, agent, app, host_id, "
            "orca_terminal_handle, orca_worktree_id, orca_tab_id, orca_pane_key, push_status, "
            "push_environment, apns_reason, created_at, updated_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                task_id,
                device_token or "",
                payload.title,
                payload.body,
                stored_context,
                stored_logs,
                payload.source,
                payload.agent,
                payload.app,
                host_id,
                payload.orca_terminal_handle,
                payload.orca_worktree_id,
                payload.orca_tab_id,
                payload.orca_pane_key,
                "deferred" if push_deferred else ("queued" if push_enqueued else "skipped"),
                "sandbox" if APNS_USE_SANDBOX else "production",
                skip_reason or "",
                created_at,
                created_at,
            ),
        )
        conn.commit()
    finally:
        conn.close()

    if push_deferred:
        log_event(logger, "apns_deferred", task_id=task_id, host_id=host_id)
    elif push_enqueued:
        background_tasks.add_task(
            send_apns,
            device_token or "",
            payload.title,
            payload.body,
            task_id,
            payload.app or "",
            payload.source or "",
            payload.agent or "",
            host_id,
            payload.orca_worktree_id or "",
            payload.orca_terminal_handle or "",
        )
        log_event(logger, "apns_enqueued", task_id=task_id)
    else:
        log_event(logger, "apns_skipped", task_id=task_id, reason=skip_reason)

    return {
        "ok": True,
        "task_id": task_id,
        "push_enqueued": push_enqueued,
        "push_deferred": push_deferred,
        "push_skip_reason": skip_reason,
    }


@app.post("/task/{task_id}/read", dependencies=[Depends(require_api_key)])
async def mark_task_read(task_id: str):
    conn = db_conn()
    try:
        changed = conn.execute(
            "UPDATE tasks SET push_status = 'skipped', apns_reason = 'read_on_mac', updated_at = ? "
            "WHERE id = ? AND push_status = 'deferred'",
            (now_iso(), task_id),
        ).rowcount
        conn.commit()
    finally:
        conn.close()
    return {"ok": True, "marked": bool(changed)}


@app.post("/tasks/read", dependencies=[Depends(require_api_key)])
async def mark_terminal_read(payload: TaskReadPayload):
    conn = db_conn()
    try:
        changed = conn.execute(
            "UPDATE tasks SET push_status = 'skipped', apns_reason = 'read_on_iphone', updated_at = ? "
            "WHERE push_status = 'deferred' AND host_id = ? AND orca_terminal_handle = ?",
            (now_iso(), payload.host_id, payload.orca_terminal_handle),
        ).rowcount
        conn.commit()
    finally:
        conn.close()
    return {"ok": True, "marked": changed}


@app.post("/host-activity", dependencies=[Depends(require_api_key)])
async def host_activity(payload: HostActivityPayload):
    active = payload.idle_seconds < PRESENCE_IDLE_THRESHOLD_SECONDS and not payload.screen_locked
    conn = db_conn()
    try:
        storage.upsert_host_presence(
            conn,
            host_id=payload.host_id,
            idle_seconds=payload.idle_seconds,
            screen_locked=payload.screen_locked,
            active=active,
            updated_at=now_iso(),
        )
        conn.commit()
    finally:
        conn.close()
    log_event(logger, "host_activity", host_id=payload.host_id, active=active)
    return {"ok": True, "active": active}


@app.get("/task/{task_id}", dependencies=[Depends(require_api_key)])
async def get_task(task_id: str):
    conn = db_conn()
    row = conn.execute(f"SELECT {TASK_HISTORY_COLUMNS} FROM tasks WHERE id = ?", (task_id,)).fetchone()
    conn.close()
    if not row:
        raise HTTPException(status_code=404, detail="task not found")
    return {"ok": True, "task": row_to_dict(row)}


@app.get("/tasks", dependencies=[Depends(require_api_key)])
async def list_tasks(limit: int = Query(default=50, ge=1, le=500), offset: int = Query(default=0, ge=0)):
    conn = db_conn()
    rows = conn.execute(
        f"SELECT {TASK_HISTORY_COLUMNS} FROM tasks ORDER BY created_at DESC LIMIT ? OFFSET ?",
        (limit, offset),
    ).fetchall()
    conn.close()
    return {"ok": True, "tasks": [row_to_dict(r) for r in rows]}


@app.get("/health", dependencies=[Depends(require_api_key)])
async def health():
    conn = None
    try:
        conn = db_conn()
        conn.execute("SELECT 1").fetchone()
    except sqlite3.Error as error:
        log_event(logger, "health_failed", level=logging.ERROR, error=str(error))
        raise HTTPException(status_code=503, detail="database unavailable") from error
    finally:
        if conn is not None:
            conn.close()
    return {"ok": True, "database": "ok"}


@app.post("/diagnostics/push-test", dependencies=[Depends(require_api_key)])
async def diagnostic_push_test(background_tasks: BackgroundTasks):
    result = await push(
        PushPayload(
            title="tax diagnostic",
            body="Push delivery test",
            source="push-doctor",
            agent="diagnostic",
            app="tax",
        ),
        background_tasks,
    )
    return {
        **result,
        "environment": "sandbox" if APNS_USE_SANDBOX else "production",
        "device_registered": bool(device_registration()),
    }


@app.get("/diagnostics/push/{task_id}", dependencies=[Depends(require_api_key)])
async def diagnostic_push_status(task_id: str):
    conn = db_conn()
    try:
        row = conn.execute(
            "SELECT id, host_id, push_status, push_attempted_at, push_environment, apns_status_code, "
            "apns_reason, deferred_release_reason, apns_id, device_token, source, created_at, updated_at "
            "FROM tasks WHERE id = ?",
            (task_id,),
        ).fetchone()
    finally:
        conn.close()
    if not row:
        raise HTTPException(status_code=404, detail="task not found")
    result = row_to_dict(row)
    result["device_registered"] = bool(result.pop("device_token", ""))
    return {"ok": True, "diagnostic": result}


@app.post("/register-device", dependencies=[Depends(require_api_key)])
async def register_device(payload: DeviceTokenPayload):
    token = payload.device_token.strip()
    if not token:
        raise HTTPException(status_code=400, detail="device_token is required")

    now = now_iso()
    preferences = json.dumps(payload.preferences.model_dump(), separators=(",", ":"))
    conn = db_conn()
    try:
        conn.execute(
            "INSERT INTO device_tokens (token, preferences, created_at, updated_at) VALUES (?, ?, ?, ?) "
            "ON CONFLICT(token) DO UPDATE SET preferences = excluded.preferences, updated_at = excluded.updated_at",
            (token, preferences, now, now),
        )
        conn.commit()
    finally:
        conn.close()
    log_event(logger, "device_registered", push_mode=payload.preferences.push_mode)
    return {"ok": True, "preferences": payload.preferences.model_dump()}


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=8000)
