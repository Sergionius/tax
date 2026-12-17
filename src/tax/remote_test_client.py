"""Command-line E2E client used to validate Phase 2 without iOS."""

from __future__ import annotations

import json
import re
import secrets
import sys
import time
import uuid
from dataclasses import dataclass, field
from typing import Any, Callable

from tax.e2ee import decode_key
from tax.relay_client import EncryptedRelayConnection
from tax.remote_host import CONTROL_CHANNEL, TERMINAL_CHANNEL
from tax.remote_protocol import ControlMessage, MessageType, TerminalFrame, TerminalOpcode


@dataclass(slots=True)
class RemoteTestClient:
    connection: EncryptedRelayConnection
    terminal_frames: list[TerminalFrame] = field(default_factory=list)
    events: list[ControlMessage] = field(default_factory=list)
    _event_sequences: list[int] = field(default_factory=list)
    _event_sequence: int = 0
    _resize_event_baseline: int = 0
    _client_sequence: int = 0

    def request(
        self,
        message_type: MessageType,
        payload: dict[str, Any] | None = None,
        *,
        operation_id: str | None = None,
        timeout: float = 15.0,
    ) -> dict[str, Any]:
        request_id = str(uuid.uuid4())
        message = ControlMessage(
            type=message_type,
            request_id=request_id,
            operation_id=operation_id,
            payload=payload or {},
        )
        self.connection.send(CONTROL_CHANNEL, message.encode())
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                channel, data = self.connection.receive(timeout=max(0.1, deadline - time.monotonic()))
            except TimeoutError:
                continue
            if channel == TERMINAL_CHANNEL:
                self.terminal_frames.append(TerminalFrame.decode(data))
                continue
            response = self._record_event(ControlMessage.decode(data))
            if response.request_id == request_id and response.type is MessageType.OPERATION_RESULT:
                if response.payload.get("ok") is not True:
                    raise RuntimeError(
                        f"{response.payload.get('code', 'remote_error')}: {response.payload.get('message', '')}"
                    )
                if message_type is MessageType.TERMINAL_SUBSCRIBE:
                    self._client_sequence = 0
                return response.payload
        raise TimeoutError(f"timed out waiting for {message_type}")

    def send_terminal_input(self, stream_id: int, generation: int, data: bytes) -> TerminalFrame:
        return self._send_terminal_frame(TerminalOpcode.INPUT, stream_id, generation, data)

    def resize_terminal(self, stream_id: int, generation: int, columns: int, rows: int) -> TerminalFrame:
        self._resize_event_baseline = self._event_sequence
        payload = json.dumps({"columns": columns, "rows": rows}, separators=(",", ":")).encode("utf-8")
        return self._send_terminal_frame(TerminalOpcode.RESIZE, stream_id, generation, payload)

    def _send_terminal_frame(
        self, opcode: TerminalOpcode, stream_id: int, generation: int, payload: bytes
    ) -> TerminalFrame:
        self._client_sequence += 1
        frame = TerminalFrame(opcode, stream_id, generation, self._client_sequence, payload)
        self.connection.send(TERMINAL_CHANNEL, frame.encode())
        return frame

    def wait_for_snapshot(self, stream_id: int, generation: int, timeout: float = 30.0) -> TerminalFrame:
        deadline = time.monotonic() + timeout
        deferred: list[TerminalFrame] = []
        try:
            while time.monotonic() < deadline:
                frame = self._next_terminal_frame(deadline)
                if frame is None or frame.stream_id != stream_id or frame.generation != generation:
                    continue
                if frame.opcode is TerminalOpcode.ERROR:
                    raise RuntimeError(f"terminal stream error: {frame.payload.decode('utf-8', 'replace')}")
                if frame.opcode is TerminalOpcode.SNAPSHOT:
                    return frame
                # Preserve incremental output that arrived before the snapshot.
                if frame.opcode is TerminalOpcode.OUTPUT:
                    deferred.append(frame)
        finally:
            self.terminal_frames = deferred + self.terminal_frames
        raise TimeoutError("timed out waiting for initial terminal snapshot")

    def wait_for_output(self, stream_id: int, generation: int, needle: bytes, timeout: float = 15.0) -> bytes:
        return self.wait_for_output_all(stream_id, generation, (needle,), timeout)

    def wait_for_output_all(
        self,
        stream_id: int,
        generation: int,
        needles: tuple[bytes, ...],
        timeout: float = 15.0,
    ) -> bytes:
        return self._wait_for_output_condition(stream_id, generation, needles, require_all=True, timeout=timeout)

    def wait_for_output_any(
        self,
        stream_id: int,
        generation: int,
        needles: tuple[bytes, ...],
        timeout: float = 15.0,
    ) -> bytes:
        return self._wait_for_output_condition(stream_id, generation, needles, require_all=False, timeout=timeout)

    def _wait_for_output_condition(
        self,
        stream_id: int,
        generation: int,
        needles: tuple[bytes, ...],
        *,
        require_all: bool,
        timeout: float,
    ) -> bytes:
        if not needles or any(not needle for needle in needles):
            raise ValueError("output needles must be non-empty")
        accumulated = bytearray()
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            frame = self._next_terminal_frame(deadline)
            if frame is None or frame.stream_id != stream_id or frame.generation != generation:
                continue
            if frame.opcode is TerminalOpcode.ERROR:
                raise RuntimeError(f"terminal stream error: {frame.payload.decode('utf-8', 'replace')}")
            if frame.opcode is not TerminalOpcode.OUTPUT:
                continue
            accumulated.extend(frame.payload)
            matches = all(needle in accumulated for needle in needles) if require_all else any(
                needle in accumulated for needle in needles
            )
            if matches:
                return bytes(accumulated)
        raise TimeoutError("timed out waiting for incremental terminal output")

    def wait_for_resize(
        self,
        stream_id: int,
        generation: int,
        columns: int,
        rows: int,
        timeout: float = 15.0,
    ) -> ControlMessage:
        def matches(message: ControlMessage) -> bool:
            payload = message.payload
            return (
                message.type is MessageType.HOST_STATE
                and payload.get("event") == "terminal.resized"
                and payload.get("stream_id") == stream_id
                and payload.get("generation") == generation
                and payload.get("columns") == columns
                and payload.get("rows") == rows
            )

        return self._wait_for_event(
            matches, "terminal resize confirmation", timeout, after_sequence=self._resize_event_baseline
        )

    def _next_terminal_frame(self, deadline: float) -> TerminalFrame | None:
        if self.terminal_frames:
            return self.terminal_frames.pop(0)
        while time.monotonic() < deadline:
            try:
                channel, data = self.connection.receive(timeout=max(0.1, deadline - time.monotonic()))
            except TimeoutError:
                continue
            if channel == TERMINAL_CHANNEL:
                return TerminalFrame.decode(data)
            self._record_event(ControlMessage.decode(data))
        return None

    def _wait_for_event(
        self,
        predicate: Callable[[ControlMessage], bool],
        description: str,
        timeout: float,
        *,
        after_sequence: int = 0,
    ) -> ControlMessage:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for index, event in enumerate(self.events):
                if self._event_sequences[index] > after_sequence and predicate(event):
                    self._event_sequences.pop(index)
                    return self.events.pop(index)
            self._next_control_event(deadline)
        raise TimeoutError(f"timed out waiting for {description}")

    def _next_control_event(self, deadline: float) -> ControlMessage | None:
        while time.monotonic() < deadline:
            try:
                channel, data = self.connection.receive(timeout=max(0.1, deadline - time.monotonic()))
            except TimeoutError:
                continue
            if channel == TERMINAL_CHANNEL:
                self.terminal_frames.append(TerminalFrame.decode(data))
                continue
            return self._record_event(ControlMessage.decode(data))
        return None

    def _record_event(self, message: ControlMessage) -> ControlMessage:
        if message.type is MessageType.PROTOCOL_ERROR:
            raise RuntimeError(
                f"{message.payload.get('code', 'remote_error')}: {message.payload.get('message', '')}"
            )
        self._event_sequence += 1
        self.events.append(message)
        self._event_sequences.append(self._event_sequence)
        return message


def run_remote_smoke(
    *,
    server: str,
    api_key: str,
    host_id: str,
    device_id: str,
    e2ee_key: str,
    start_pi: bool = False,
) -> dict[str, Any]:
    secret = decode_key(e2ee_key)
    with EncryptedRelayConnection.connect(
        server, api_key, secret, role="device", host_id=host_id, device_id=device_id
    ) as connection:
        client = RemoteTestClient(connection)
        workspaces = client.request(MessageType.WORKSPACE_LIST)["workspaces"]
        if not workspaces:
            raise RuntimeError("host returned no open Orca workspaces")
        created = client.request(
            MessageType.TERMINAL_CREATE,
            {"workspace_id": workspaces[0]["id"], "title": "tax remote smoke"},
            operation_id=str(uuid.uuid4()),
        )["terminal"]
        terminal_id = created["id"]
        try:
            subscribed = client.request(
                MessageType.TERMINAL_SUBSCRIBE,
                {"terminal_id": terminal_id, "columns": 40, "rows": 20},
            )
            stream_id = subscribed["stream_id"]
            generation = subscribed["generation"]
            client.wait_for_snapshot(stream_id, generation)

            suffix = secrets.token_hex(8)
            marker = f"TAX_REMOTE_{suffix}".encode("ascii")
            command = (
                f"printf '\\033[31mTAX_'; printf 'REMOTE_'; "
                f"printf '%s \u041f\u0440\u0438\u0432\u0435\u0442\\033[0m\\n' '{suffix}'\r"
            ).encode("utf-8")
            if marker in command:
                raise RuntimeError("smoke marker unexpectedly appears in the submitted command")
            client.send_terminal_input(stream_id, generation, command)
            client.wait_for_output_all(
                stream_id,
                generation,
                (marker, b"\x1b[31m", b"\x1b[0m", "\u041f\u0440\u0438\u0432\u0435\u0442".encode("utf-8")),
            )

            columns, rows = 100, 40
            client.resize_terminal(stream_id, generation, columns, rows)
            client.wait_for_resize(stream_id, generation, columns, rows)
            size_suffix = secrets.token_hex(8)
            size_marker = f"TAX_SIZE_{size_suffix}".encode("ascii")
            size_command = (
                f"printf 'TAX_SIZE_'; printf '%s\\n' '{size_suffix}'; stty size\r"
            ).encode("ascii")
            if size_marker in size_command:
                raise RuntimeError("resize marker unexpectedly appears in the submitted command")
            client.send_terminal_input(stream_id, generation, size_command)
            size_output = client.wait_for_output_all(
                stream_id, generation, (size_marker, f"{rows} {columns}".encode("ascii"))
            )
            if not re.search(rb"(?m)^40\s+100\r?$", size_output):
                raise RuntimeError("test PTY did not report the requested 100x40 viewport")

            next_subscription = client.request(
                MessageType.TERMINAL_SUBSCRIBE,
                {"terminal_id": terminal_id, "columns": 40, "rows": 20},
            )
            next_stream_id = next_subscription["stream_id"]
            next_generation = next_subscription["generation"]
            if next_stream_id == stream_id or next_generation == generation:
                raise RuntimeError("resubscribe did not create a fresh terminal stream generation")
            client.wait_for_snapshot(next_stream_id, next_generation)

            pi_observed = False
            if start_pi:
                pi_suffix = secrets.token_hex(8)
                pi_marker = f"TAX_PI_{pi_suffix}".encode("ascii")
                pi_missing_marker = f"TAX_PI_MISSING_{pi_suffix}".encode("ascii")
                pi_command = (
                    f"if command -v pi >/dev/null; then printf 'TAX_PI_'; "
                    f"printf '%s\\n' '{pi_suffix}'; pi; "
                    f"else printf 'TAX_PI_MISSING_'; printf '%s\\n' '{pi_suffix}'; fi\r"
                ).encode("ascii")
                if pi_marker in pi_command or pi_missing_marker in pi_command:
                    raise RuntimeError("Pi smoke marker unexpectedly appears in the submitted command")
                client.send_terminal_input(next_stream_id, next_generation, pi_command)
                pi_output = client.wait_for_output_any(
                    next_stream_id, next_generation, (pi_marker, pi_missing_marker), timeout=30
                )
                if pi_missing_marker in pi_output:
                    raise RuntimeError("Pi CLI is not available in the test terminal")
                pi_observed = True
                client.send_terminal_input(next_stream_id, next_generation, b"\x03")
            return {
                "workspaces": len(workspaces),
                "terminal_id": terminal_id,
                "stream_id": next_stream_id,
                "generation": next_generation,
                "marker_observed": True,
                "resize_observed": True,
                "resubscribe_observed": True,
                "pi_observed": pi_observed,
            }
        finally:
            active_error = sys.exc_info()[0] is not None
            try:
                client.request(
                    MessageType.TERMINAL_CLOSE,
                    {"terminal_id": terminal_id},
                    operation_id=str(uuid.uuid4()),
                )
            except Exception:
                if not active_error:
                    raise
