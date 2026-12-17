from __future__ import annotations

import json
import re
from collections import deque
from contextlib import contextmanager

import pytest

from tax.remote_host import CONTROL_CHANNEL, TERMINAL_CHANNEL
from tax.remote_protocol import ControlMessage, MessageType, TerminalFrame, TerminalOpcode
from tax.remote_test_client import RemoteTestClient


class FakeConnection:
    def __init__(self):
        self.incoming = deque()
        self.sent = []
        self.closed = False

    def send(self, channel, payload):
        self.sent.append((channel, payload))

    def receive(self, timeout=None):
        if not self.incoming:
            raise TimeoutError("synthetic empty connection")
        return self.incoming.popleft()

    def close(self):
        self.closed = True


def control(message_type, payload, *, request_id="event"):
    return ControlMessage(type=message_type, request_id=request_id, payload=payload).encode()


def terminal(opcode, stream_id, generation, payload=b"", sequence=1):
    return TerminalFrame(opcode, stream_id, generation, sequence, payload).encode()


def test_wait_for_snapshot_requires_snapshot_opcode_and_preserves_early_output():
    connection = FakeConnection()
    client = RemoteTestClient(connection)
    connection.incoming.extend(
        [
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, 7, 90, b"early output")),
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.SNAPSHOT, 7, 90, b"initial screen")),
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, 7, 90, b"incremental marker")),
        ]
    )

    snapshot = client.wait_for_snapshot(7, 90)
    output = client.wait_for_output(7, 90, b"marker")

    assert snapshot.opcode is TerminalOpcode.SNAPSHOT
    assert snapshot.payload == b"initial screen"
    assert output == b"early outputincremental marker"
    assert b"initial screen" not in output


def test_wait_for_snapshot_ignores_a_stale_generation():
    connection = FakeConnection()
    client = RemoteTestClient(connection)
    connection.incoming.extend(
        [
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.SNAPSHOT, 3, 4, b"old")),
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.SNAPSHOT, 3, 5, b"current")),
        ]
    )

    snapshot = client.wait_for_snapshot(3, 5)

    assert snapshot.generation == 5
    assert snapshot.payload == b"current"


def test_wait_for_output_ignores_snapshot_echo_and_stale_generation():
    connection = FakeConnection()
    client = RemoteTestClient(connection)
    needle = b"TAX_REMOTE_unique"
    connection.incoming.extend(
        [
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.SNAPSHOT, 3, 5, needle)),
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, 3, 4, needle)),
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, 3, 5, b"printf 'TAX_'; printf 'REMOTE_unique'")),
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, 3, 5, b"TAX_REMOTE_unique")),
        ]
    )

    output = client.wait_for_output(3, 5, needle)

    assert output == b"printf 'TAX_'; printf 'REMOTE_unique'TAX_REMOTE_unique"
    assert b"SNAPSHOT" not in output


def test_wait_for_output_does_not_accept_a_command_echo_as_the_result():
    connection = FakeConnection()
    client = RemoteTestClient(connection)
    connection.incoming.extend(
        [
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.SNAPSHOT, 3, 5, b"TAX_REMOTE_unique")),
            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, 3, 5, b"printf 'TAX_'; printf 'REMOTE_unique'")),
        ]
    )

    with pytest.raises(TimeoutError, match="incremental terminal output"):
        client.wait_for_output(3, 5, b"TAX_REMOTE_unique", timeout=0.01)


def test_client_sends_binary_input_and_resize_and_waits_for_current_resize_event():
    connection = FakeConnection()
    client = RemoteTestClient(connection)
    client._record_event(ControlMessage.decode(control(MessageType.HOST_STATE, {
        "event": "terminal.resized", "stream_id": 12, "generation": 400,
        "columns": 100, "rows": 40,
    }, request_id="stale-buffered")))
    input_frame = client.send_terminal_input(12, 400, b"echo test\r")
    resize_frame = client.resize_terminal(12, 400, 100, 40)
    connection.incoming.extend(
        [
            (CONTROL_CHANNEL, control(MessageType.HOST_STATE, {
                "event": "terminal.resized", "stream_id": 12, "generation": 399,
                "columns": 100, "rows": 40,
            })),
            (CONTROL_CHANNEL, control(MessageType.HOST_STATE, {
                "event": "terminal.resized", "stream_id": 12, "generation": 400,
                "columns": 100, "rows": 40,
            }, request_id="fresh")),
        ]
    )

    event = client.wait_for_resize(12, 400, 100, 40)

    assert [channel for channel, _ in connection.sent] == [TERMINAL_CHANNEL, TERMINAL_CHANNEL]
    assert input_frame.opcode is TerminalOpcode.INPUT
    assert input_frame.sequence == 1 and input_frame.payload == b"echo test\r"
    assert resize_frame.opcode is TerminalOpcode.RESIZE
    assert resize_frame.sequence == 2
    assert json.loads(resize_frame.payload) == {"columns": 100, "rows": 40}
    assert event.payload["generation"] == 400
    assert event.request_id == "fresh"


def test_async_terminal_error_fails_wait_immediately():
    connection = FakeConnection()
    client = RemoteTestClient(connection)
    connection.incoming.append(
        (CONTROL_CHANNEL, control(MessageType.PROTOCOL_ERROR, {"code": "write_unavailable", "message": "PTY closed"}))
    )

    with pytest.raises(RuntimeError, match="write_unavailable: PTY closed"):
        client.wait_for_snapshot(1, 2, timeout=1)


def test_run_remote_smoke_uses_binary_stream_and_cleans_up(monkeypatch):
    from tax import remote_test_client

    class SmokeConnection(FakeConnection):
        def __init__(self):
            super().__init__()
            self.subscribe_count = 0

        def send(self, channel, payload):
            super().send(channel, payload)
            if channel == CONTROL_CHANNEL:
                request = ControlMessage.decode(payload)
                if request.type is MessageType.WORKSPACE_LIST:
                    response = {"workspaces": [{"id": "workspace"}]}
                elif request.type is MessageType.TERMINAL_CREATE:
                    response = {"terminal": {"id": "smoke-terminal"}}
                elif request.type is MessageType.TERMINAL_SUBSCRIBE:
                    self.subscribe_count += 1
                    stream_id = self.subscribe_count
                    generation = 100 + self.subscribe_count
                    response = {
                        "terminal_id": "smoke-terminal",
                        "stream_id": stream_id,
                        "generation": generation,
                    }
                elif request.type is MessageType.TERMINAL_CLOSE:
                    response = {}
                else:
                    raise AssertionError(f"unexpected control request: {request.type}")
                self.incoming.append(
                    (CONTROL_CHANNEL, ControlMessage(
                        type=MessageType.OPERATION_RESULT,
                        request_id=request.request_id,
                        operation_id=request.operation_id,
                        payload={"ok": True, **response},
                    ).encode())
                )
                if request.type is MessageType.TERMINAL_SUBSCRIBE:
                    self.incoming.append(
                        (TERMINAL_CHANNEL, terminal(TerminalOpcode.SNAPSHOT, stream_id, generation, b"snapshot"))
                    )
                return

            frame = TerminalFrame.decode(payload)
            if frame.opcode is TerminalOpcode.RESIZE:
                dimensions = json.loads(frame.payload)
                self.incoming.append(
                    (CONTROL_CHANNEL, control(MessageType.HOST_STATE, {
                        "event": "terminal.resized", "stream_id": frame.stream_id,
                        "generation": frame.generation, **dimensions,
                    }))
                )
            elif frame.opcode is TerminalOpcode.INPUT:
                command = frame.payload
                if b"stty size" in command:
                    match = re.search(rb"'([0-9a-f]{16})'; stty size\r$", command)
                    assert match is not None
                    self.incoming.extend(
                        [
                            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, frame.stream_id, frame.generation, b"TAX_SIZE_" + match.group(1) + b"\r\n")),
                            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, frame.stream_id, frame.generation, b"40 100\r\n")),
                        ]
                    )
                    return
                if b"if command -v pi" in command:
                    match = re.search(rb"'([0-9a-f]{16})'; pi;", command)
                    assert match is not None
                    output = b"TAX_PI_" + match.group(1)
                elif command == b"\x03":
                    output = b"stopped\r\n"
                else:
                    suffix_match = re.search(rb"'([0-9a-f]{16})'\r$", command)
                    assert suffix_match is not None
                    self.incoming.extend(
                        [
                            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, frame.stream_id, frame.generation, b"printf command echo")),
                            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, frame.stream_id, frame.generation, b"\x1b[31mTAX_")),
                            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, frame.stream_id, frame.generation, b"REMOTE_" + suffix_match.group(1))),
                            (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, frame.stream_id, frame.generation, " \u041f\u0440\u0438\u0432\u0435\u0442".encode() + b"\x1b[0m\r\n")),
                        ]
                    )
                    return
                self.incoming.append(
                    (TERMINAL_CHANNEL, terminal(TerminalOpcode.OUTPUT, frame.stream_id, frame.generation, output))
                )

    connection = SmokeConnection()

    @contextmanager
    def connect(server, api_key, secret, **kwargs):
        assert server == "wss://relay.invalid"
        assert api_key == "test"
        assert secret == b"test-key"
        assert kwargs["role"] == "device"
        yield connection

    monkeypatch.setattr(remote_test_client.EncryptedRelayConnection, "connect", connect)
    monkeypatch.setattr(remote_test_client, "decode_key", lambda _: b"test-key")

    result = remote_test_client.run_remote_smoke(
        server="wss://relay.invalid", api_key="test", host_id="host", device_id="device",
        e2ee_key="unused", start_pi=True,
    )

    requests = [ControlMessage.decode(payload) for channel, payload in connection.sent if channel == CONTROL_CHANNEL]
    subscriptions = [message for message in requests if message.type is MessageType.TERMINAL_SUBSCRIBE]
    terminal_frames = [TerminalFrame.decode(payload) for channel, payload in connection.sent if channel == TERMINAL_CHANNEL]
    assert [message.payload["columns"] for message in subscriptions] == [40, 40]
    assert [message.payload["rows"] for message in subscriptions] == [20, 20]
    assert all(message.operation_id is None for message in subscriptions)
    assert not any(message.type is MessageType.TERMINAL_INPUT for message in requests)
    assert [frame.opcode for frame in terminal_frames] == [
        TerminalOpcode.INPUT, TerminalOpcode.RESIZE, TerminalOpcode.INPUT, TerminalOpcode.INPUT,
        TerminalOpcode.INPUT,
    ]
    assert [frame.sequence for frame in terminal_frames] == [1, 2, 3, 1, 2]
    assert b"TAX_REMOTE_" not in terminal_frames[0].payload
    assert re.search(rb"TAX_PI_[0-9a-f]{16}", terminal_frames[-2].payload) is None
    assert re.search(rb"TAX_PI_MISSING_[0-9a-f]{16}", terminal_frames[-2].payload) is None
    assert result["marker_observed"] is True
    assert result["resize_observed"] is True
    assert result["resubscribe_observed"] is True
    assert result["pi_observed"] is True
    assert any(message.type is MessageType.TERMINAL_CLOSE for message in requests)
