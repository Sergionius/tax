"""Mac remote host connecting Orca Runtime to the ciphertext relay."""

from __future__ import annotations

import base64
import hashlib
import json
import logging
import threading
import uuid
from dataclasses import asdict
from pathlib import Path
from typing import Any, Callable, Optional, Tuple

import requests

from tax.e2ee import decode_key
from tax.file_service import FileServiceError, ScopedFileService
from tax.logging_utils import configure_logging, log_event
from tax.orca_runtime import OrcaRuntimeAdapter, OrcaRuntimeError, TerminalEventStream, WorkspaceRuntime
from tax.presence import screen_is_locked, system_idle_seconds
from tax.relay_client import EncryptedRelayConnection
from tax.remote_protocol import ControlMessage, MessageType, TerminalFrame, TerminalOpcode

CONTROL_CHANNEL = 1
TERMINAL_CHANNEL = 2
logger = configure_logging("tax-remote-host")

# Heartbeat cadence and HTTP budget for presence reports to the backend.
PRESENCE_REPORT_INTERVAL_SECONDS = 30
PRESENCE_REPORT_TIMEOUT_SECONDS = 5

# A sensor collects the raw Mac presence signals: (idle_seconds, screen_locked).
PresenceSensor = Callable[[], Tuple[Optional[float], bool]]


def default_presence_sensor() -> Tuple[Optional[float], bool]:
    """Collect current idle time and screen-lock state from the local Mac session."""
    return system_idle_seconds(), screen_is_locked()


class PresenceReporter:
    """Daemon heartbeat posting Mac presence signals to ``POST /host-activity``.

    Reports are best-effort: HTTP and network failures are logged as warnings and
    the heartbeat keeps running. A missing idle signal (``None``) skips the report
    entirely so the server treats presence as stale and delivers pushes at once.
    """

    def __init__(
        self,
        server: str,
        api_key: str,
        host_id: str,
        sensor: PresenceSensor = default_presence_sensor,
        interval_seconds: float = PRESENCE_REPORT_INTERVAL_SECONDS,
        timeout_seconds: float = PRESENCE_REPORT_TIMEOUT_SECONDS,
    ):
        self._server = server.rstrip("/")
        self._api_key = api_key
        self._host_id = host_id
        self._sensor = sensor
        self._interval_seconds = interval_seconds
        self._timeout_seconds = timeout_seconds
        self._stop = threading.Event()
        self._thread: Optional[threading.Thread] = None

    def start(self) -> None:
        if self._thread is not None and self._thread.is_alive():
            return
        self._stop.clear()
        self._thread = threading.Thread(target=self._run, name="tax-presence-reporter", daemon=True)
        self._thread.start()

    def stop(self, timeout: float = 5.0) -> None:
        self._stop.set()
        thread = self._thread
        if thread is not None and thread.is_alive() and thread is not threading.current_thread():
            thread.join(timeout=timeout)
        self._thread = None

    @property
    def is_running(self) -> bool:
        return self._thread is not None and self._thread.is_alive()

    def _run(self) -> None:
        while True:
            self._report_once()
            if self._stop.wait(self._interval_seconds):
                return

    def _report_once(self) -> None:
        idle_seconds, screen_locked = self._sensor()
        if idle_seconds is None:
            # No fresh idle signal: stay silent and let the server flush pushes immediately.
            return
        try:
            response = requests.post(
                f"{self._server}/host-activity",
                json={"host_id": self._host_id, "idle_seconds": idle_seconds, "screen_locked": screen_locked},
                headers={"Authorization": f"Bearer {self._api_key}"},
                timeout=self._timeout_seconds,
            )
            response.raise_for_status()
        except (OSError, requests.RequestException) as error:
            log_event(
                logger,
                "presence_report_failed",
                level=logging.WARNING,
                host_id=self._host_id,
                error=str(error),
            )


class OperationDeduplicator:
    """Bounded in-memory cache for stable mutating operation IDs."""

    def __init__(self, limit: int = 1024):
        self.limit = limit
        self._results: dict[str, bytes] = {}
        self._order: list[str] = []
        self._lock = threading.Lock()

    def get(self, operation_id: str) -> Optional[bytes]:
        with self._lock:
            return self._results.get(operation_id)

    def __len__(self) -> int:
        with self._lock:
            return len(self._results)

    def put(self, operation_id: str, result: bytes) -> None:
        with self._lock:
            if operation_id in self._results:
                return
            self._results[operation_id] = result
            self._order.append(operation_id)
            while len(self._order) > self.limit:
                self._results.pop(self._order.pop(0), None)


class RemoteHost:
    def __init__(
        self,
        runtime: WorkspaceRuntime,
        connection: EncryptedRelayConnection,
        file_service: Optional[ScopedFileService] = None,
    ):
        self.runtime = runtime
        self.connection = connection
        self.file_service = file_service or ScopedFileService(
            lambda: {workspace.id: Path(workspace.path) for workspace in self.runtime.list_workspaces()}
        )
        self.operations = OperationDeduplicator()
        self._subscriptions: dict[int, TerminalEventStream] = {}
        self._subscription_threads: dict[int, threading.Thread] = {}
        self._stream_terminal_ids: dict[int, str] = {}
        self._stream_generations: dict[int, int] = {}
        self._send_lock = threading.Lock()
        self._stop = threading.Event()
        self._next_stream_id = 1
        self._generation = 0
        self._received_frames = 0
        self._sent_frames = 0
        self._sent_bytes = 0

    def run(self) -> None:
        diagnostic = self.runtime.diagnostic()
        log_event(
            logger,
            "remote_host_started",
            runtime_state=diagnostic.state,
            orca_version=diagnostic.orca_version or "unknown",
            missing_capability_count=len(diagnostic.missing_capabilities),
        )
        self._send_control(
            ControlMessage(
                type=MessageType.HOST_HELLO,
                request_id=str(uuid.uuid4()),
                payload={"diagnostic": asdict(self.runtime.diagnostic())},
            )
        )
        try:
            while not self._stop.is_set():
                channel, payload = self.connection.receive()
                self._received_frames += 1
                if channel == CONTROL_CHANNEL:
                    self._handle_control(payload)
                elif channel == TERMINAL_CHANNEL:
                    self._handle_terminal_frame(payload)
                else:
                    raise ValueError("unsupported encrypted channel")
        finally:
            self.close()

    def close(self) -> None:
        if self._stop.is_set():
            return
        self._stop.set()
        for stream_id in list(self._subscriptions):
            self._close_stream_subscription(stream_id)
        self.connection.close()
        log_event(
            logger,
            "remote_host_stopped",
            received_frames=self._received_frames,
            sent_frames=self._sent_frames,
            sent_bytes=self._sent_bytes,
            active_operation_cache=len(self.operations),
        )

    def _handle_control(self, payload: bytes) -> None:
        try:
            request = ControlMessage.decode(payload)
        except (ValueError, TypeError) as error:
            self._send_error("unknown", "invalid_message", str(error))
            return

        if request.operation_id:
            cached = self.operations.get(request.operation_id)
            if cached is not None:
                self._send(CONTROL_CHANNEL, cached)
                return

        response_payload: Optional[dict[str, Any]] = None
        try:
            response_payload = self._dispatch(request)
            response = ControlMessage(
                type=MessageType.OPERATION_RESULT,
                request_id=request.request_id,
                operation_id=request.operation_id,
                payload={"ok": True, **response_payload},
            ).encode()
        except (OrcaRuntimeError, FileServiceError, ValueError, KeyError, TypeError) as error:
            code = error.code if isinstance(error, (OrcaRuntimeError, FileServiceError)) else "invalid_request"
            response = ControlMessage(
                type=MessageType.PROTOCOL_ERROR,
                request_id=request.request_id,
                operation_id=request.operation_id,
                payload={"ok": False, "code": code, "message": str(error)},
            ).encode()

        if request.operation_id:
            self.operations.put(request.operation_id, response)
        try:
            self._send(CONTROL_CHANNEL, response)
        except Exception:
            # Do not leave a prepared PTY subscription behind if its stream
            # registration could not be acknowledged to the client.
            if request.type is MessageType.TERMINAL_SUBSCRIBE and response_payload is not None:
                stream_id = response_payload.get("stream_id")
                if isinstance(stream_id, int):
                    try:
                        self._close_stream_subscription(stream_id)
                    except Exception:
                        # Cleanup must not replace the original transport failure.
                        logger.warning("failed to clean up terminal subscription after registration send failure")
            raise
        if request.type is MessageType.TERMINAL_SUBSCRIBE and response_payload is not None:
            stream_id = response_payload.get("stream_id")
            if isinstance(stream_id, int):
                self._start_terminal_subscription(stream_id)

    def _dispatch(self, request: ControlMessage) -> dict[str, Any]:
        payload = request.payload
        if request.type is MessageType.HOST_STATE:
            return {"diagnostic": asdict(self.runtime.diagnostic())}
        if request.type is MessageType.WORKSPACE_LIST:
            return {"workspaces": [asdict(item) for item in self.runtime.list_workspaces()]}
        if request.type is MessageType.TERMINAL_LIST:
            workspace_id = payload.get("workspace_id")
            return {
                "workspace_id": workspace_id,
                "terminals": [asdict(item) for item in self.runtime.list_terminals(workspace_id)],
            }
        if request.type is MessageType.TERMINAL_SUBSCRIBE:
            columns, rows = self._dimensions(payload.get("columns"), payload.get("rows"))
            return self._subscribe(str(payload["terminal_id"]), columns, rows)
        if request.type is MessageType.TERMINAL_INPUT:
            terminal_id = str(payload["terminal_id"])
            data = base64.b64decode(str(payload["data_b64"]), validate=True)
            self.runtime.send_terminal_input(terminal_id, data)
            return {"accepted": True}
        if request.type is MessageType.TERMINAL_RESIZE:
            self.runtime.resize_terminal(
                str(payload["terminal_id"]), int(payload["columns"]), int(payload["rows"])
            )
            return {"accepted": True}
        if request.type is MessageType.TERMINAL_CREATE:
            terminal = self.runtime.create_terminal(str(payload["workspace_id"]), payload.get("title"))
            return {"terminal": asdict(terminal)}
        if request.type is MessageType.TERMINAL_RENAME:
            self.runtime.rename_terminal(str(payload["terminal_id"]), str(payload["title"]))
            return {"accepted": True}
        if request.type is MessageType.TERMINAL_CLOSE:
            terminal_id = str(payload["terminal_id"])
            self._close_terminal_subscription(terminal_id)
            self.runtime.close_terminal(terminal_id)
            return {"accepted": True}
        if request.type is MessageType.QUICK_COMMAND_LIST:
            return {
                "workspace_id": str(payload.get("workspace_id") or ""),
                "commands": [asdict(item) for item in self.runtime.list_quick_commands()],
            }
        if request.type is MessageType.QUICK_COMMAND_RUN:
            return self._run_quick_command(str(payload["workspace_id"]), str(payload["command_id"]))
        if request.type is MessageType.FILE_LIST:
            entries = self.file_service.list(
                str(payload["workspace_id"]),
                str(payload.get("path") or ""),
                offset=int(payload.get("offset") or 0),
                limit=int(payload.get("limit") or 100),
            )
            return {
                "workspace_id": str(payload["workspace_id"]),
                "entries": [asdict(entry) for entry in entries],
                "path": str(payload.get("path") or ""),
            }
        if request.type is MessageType.FILE_SEARCH:
            entries = self.file_service.search(
                str(payload["workspace_id"]), str(payload["query"]), limit=int(payload.get("limit") or 100)
            )
            return {
                "workspace_id": str(payload["workspace_id"]),
                "entries": [asdict(entry) for entry in entries],
                "query": str(payload["query"]),
            }
        if request.type is MessageType.FILE_READ:
            content = self.file_service.read(str(payload["workspace_id"]), str(payload["path"]))
            return {
                "workspace_id": str(payload["workspace_id"]),
                "path": content.path,
                "kind": content.kind,
                "data_b64": base64.b64encode(content.data).decode("ascii"),
                "revision": content.revision,
            }
        if request.type is MessageType.FILE_WRITE:
            revision = self.file_service.write(
                str(payload["workspace_id"]),
                str(payload["path"]),
                base64.b64decode(str(payload["data_b64"]), validate=True),
                expected_revision=payload.get("expected_revision"),
                force=payload.get("force") is True,
            )
            return {
                "workspace_id": str(payload["workspace_id"]),
                "path": str(payload["path"]),
                "revision": revision,
                "saved": True,
            }
        raise ValueError(f"unsupported message type: {request.type}")

    def _run_quick_command(self, workspace_id: str, command_id: str) -> dict[str, Any]:
        workspace = next((item for item in self.runtime.list_workspaces() if item.id == workspace_id), None)
        if workspace is None:
            raise ValueError("unknown workspace")
        # Re-read the current list and never trust command text sent by the device.
        command = next((item for item in self.runtime.list_quick_commands() if item.id == command_id), None)
        if command is None:
            raise ValueError("quick command is not available")
        if command.scope == "repo" and command.repo_id != workspace.project_id:
            raise ValueError("quick command does not apply to this workspace")
        launch = self.runtime.launch_quick_command(workspace_id, command)
        return {"terminal": asdict(launch.terminal)}

    @staticmethod
    def _dimensions(columns: Any, rows: Any) -> tuple[int, int]:
        if (
            isinstance(columns, bool)
            or isinstance(rows, bool)
            or not isinstance(columns, int)
            or not isinstance(rows, int)
            or not 1 <= columns <= 1000
            or not 1 <= rows <= 1000
        ):
            raise ValueError("terminal dimensions must be between 1 and 1000")
        return columns, rows

    def _subscribe(self, terminal_id: str, columns: int, rows: int) -> dict[str, Any]:
        self._close_terminal_subscription(terminal_id)
        stream_id = self._next_stream_id
        self._next_stream_id += 1
        self._generation += 1
        generation = self._generation
        subscription = self.runtime.subscribe_terminal(terminal_id, columns, rows)
        with self._send_lock:
            stopping = self._stop.is_set()
            if not stopping:
                self._subscriptions[stream_id] = subscription
                self._stream_terminal_ids[stream_id] = terminal_id
                self._stream_generations[stream_id] = generation
        if stopping:
            subscription.close()
            raise RuntimeError("remote host is stopping")
        return {"terminal_id": terminal_id, "stream_id": stream_id, "generation": generation}

    def _start_terminal_subscription(self, stream_id: int) -> None:
        with self._send_lock:
            subscription = self._subscriptions.get(stream_id)
            terminal_id = self._stream_terminal_ids.get(stream_id)
            generation = self._stream_generations.get(stream_id)
            if subscription is None or terminal_id is None or generation is None:
                return
            if self._stop.is_set():
                should_close = True
                start_failed = False
            else:
                should_close = False
                thread = threading.Thread(
                    target=self._forward_terminal_events,
                    args=(stream_id, generation, terminal_id, subscription),
                    name=f"tax-terminal-{stream_id}",
                    daemon=True,
                )
                self._subscription_threads[stream_id] = thread
                try:
                    thread.start()
                except Exception:
                    start_failed = True
                else:
                    start_failed = False
        if should_close or start_failed:
            self._close_stream_subscription(stream_id)
        if start_failed:
            raise RuntimeError("terminal forwarding thread could not be started")

    def _forward_terminal_events(
        self, stream_id: int, generation: int, terminal_id: str, subscription: TerminalEventStream
    ) -> None:
        sequence = 0
        try:
            for event in subscription:
                if self._stop.is_set() or self._subscriptions.get(stream_id) is not subscription:
                    return
                if event.kind in {"snapshot", "output"}:
                    sequence += 1
                    opcode = TerminalOpcode.SNAPSHOT if event.kind == "snapshot" else TerminalOpcode.OUTPUT
                    frame = TerminalFrame(opcode, stream_id, generation, sequence, event.data)
                    self._send_if_subscription_current(stream_id, subscription, TERMINAL_CHANNEL, frame.encode())
                elif event.kind == "resized":
                    self._send_if_subscription_current(
                        stream_id,
                        subscription,
                        CONTROL_CHANNEL,
                        ControlMessage(
                            type=MessageType.HOST_STATE,
                            request_id=str(uuid.uuid4()),
                            payload={
                                "event": "terminal.resized",
                                "terminal_id": terminal_id,
                                "stream_id": stream_id,
                                "generation": generation,
                                "columns": event.columns,
                                "rows": event.rows,
                            },
                        ).encode(),
                    )
                elif event.kind in {"error", "write_unavailable"}:
                    self._send_if_subscription_current(
                        stream_id,
                        subscription,
                        CONTROL_CHANNEL,
                        ControlMessage(
                            type=MessageType.PROTOCOL_ERROR,
                            request_id=str(uuid.uuid4()),
                            payload={
                                "ok": False,
                                "code": event.kind,
                                "message": event.message or "terminal stream failed",
                                "terminal_id": terminal_id,
                            },
                        ).encode(),
                    )
                elif event.kind == "closed":
                    return
        except Exception as error:
            log_event(logger, "terminal_forward_failed", level=logging.WARNING, terminal_id=terminal_id, error=str(error))
        finally:
            with self._send_lock:
                if self._subscriptions.get(stream_id) is subscription:
                    self._subscriptions.pop(stream_id, None)
                    self._subscription_threads.pop(stream_id, None)
                    self._stream_terminal_ids.pop(stream_id, None)
                    self._stream_generations.pop(stream_id, None)

    def _handle_terminal_frame(self, payload: bytes) -> None:
        try:
            frame = TerminalFrame.decode(payload)
            subscription = self._subscriptions.get(frame.stream_id)
            if not subscription or frame.generation != self._stream_generations.get(frame.stream_id):
                raise ValueError("stale terminal stream generation")
            if frame.opcode is TerminalOpcode.INPUT:
                if not subscription.send_input(frame.payload):
                    raise ValueError("terminal input delivery is unavailable")
            elif frame.opcode is TerminalOpcode.RESIZE:
                dimensions = json.loads(frame.payload)
                if not subscription.resize(int(dimensions["columns"]), int(dimensions["rows"])):
                    raise ValueError("terminal resize delivery is unavailable")
            elif frame.opcode is TerminalOpcode.ACK:
                return
            else:
                raise ValueError("unsupported client terminal opcode")
        except (ValueError, TypeError, KeyError, json.JSONDecodeError) as error:
            self._send_error(str(uuid.uuid4()), "invalid_terminal_frame", str(error))

    def _close_stream_subscription(self, stream_id: int) -> None:
        # Serialize removal with terminal event sends so an old generation
        # cannot pass its identity check and be written after replacement.
        with self._send_lock:
            subscription = self._subscriptions.pop(stream_id, None)
            thread = self._subscription_threads.pop(stream_id, None)
            self._stream_terminal_ids.pop(stream_id, None)
            self._stream_generations.pop(stream_id, None)
        close_error = None
        if subscription is not None:
            try:
                subscription.close()
            except Exception as error:
                close_error = error
        if thread and thread is not threading.current_thread() and thread.is_alive():
            thread.join(timeout=1)
        if close_error is not None:
            raise close_error

    def _close_terminal_subscription(self, terminal_id: str) -> None:
        with self._send_lock:
            stream_ids = [
                stream_id
                for stream_id, current_terminal_id in self._stream_terminal_ids.items()
                if current_terminal_id == terminal_id
            ]
        for stream_id in stream_ids:
            self._close_stream_subscription(stream_id)

    def _send_control(self, message: ControlMessage) -> None:
        self._send(CONTROL_CHANNEL, message.encode())

    def _send_if_subscription_current(
        self, stream_id: int, subscription: TerminalEventStream, channel: int, payload: bytes
    ) -> bool:
        with self._send_lock:
            if self._subscriptions.get(stream_id) is not subscription:
                return False
            self._send_locked(channel, payload)
            return True

    def _send_error(self, request_id: str, code: str, message: str, **payload: Any) -> None:
        self._send_control(
            ControlMessage(
                type=MessageType.PROTOCOL_ERROR,
                request_id=request_id,
                payload={"ok": False, "code": code, "message": message, **payload},
            )
        )

    def _send(self, channel: int, payload: bytes) -> None:
        with self._send_lock:
            self._send_locked(channel, payload)

    def _send_locked(self, channel: int, payload: bytes) -> None:
        self.connection.send(channel, payload)
        self._sent_frames += 1
        self._sent_bytes += len(payload)


def run_remote_host(
    *,
    server: str,
    api_key: str,
    host_id: str,
    device_id: str,
    e2ee_key: str,
    orca_pairing_code_file: Path,
    report_presence: bool = True,
) -> None:
    secret = decode_key(e2ee_key)
    runtime = OrcaRuntimeAdapter(pairing_code_file=orca_pairing_code_file)
    diagnostic = runtime.diagnostic()
    if diagnostic.state == "incompatible":
        missing = ", ".join(diagnostic.missing_capabilities)
        raise OrcaRuntimeError("runtime_incompatible", f"Orca Runtime is incompatible; missing: {missing}")
    reporter = PresenceReporter(server, api_key, host_id)
    if report_presence:
        reporter.start()
    try:
        with EncryptedRelayConnection.connect(
            server, api_key, secret, role="host", host_id=host_id, device_id=device_id
        ) as connection:
            RemoteHost(runtime, connection).run()
    finally:
        reporter.stop()


def stable_generation(value: str) -> int:
    """Fixture helper for mapping opaque generations without leaking them."""
    return int.from_bytes(hashlib.sha256(value.encode()).digest()[:8], "big")
