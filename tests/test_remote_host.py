import base64
import threading
import time

import pytest
import requests

from tax.file_service import ScopedFileService
from tax.orca_runtime import (
    QuickCommand,
    QuickCommandLaunch,
    RuntimeDiagnostic,
    Terminal,
    TerminalEvent,
    Workspace,
)
from tax.remote_host import CONTROL_CHANNEL, TERMINAL_CHANNEL, PresenceReporter, RemoteHost
from tax.remote_protocol import ControlMessage, MessageType, TerminalFrame, TerminalOpcode


class FakeConnection:
    def __init__(self):
        self.sent = []
        self.closed = False
        self.fail_channel = None

    def send(self, channel, payload):
        if channel == self.fail_channel:
            raise RuntimeError("synthetic send failure")
        self.sent.append((channel, payload))

    def close(self):
        self.closed = True


class FakeStream:
    def __init__(self, terminal_id, events):
        self.terminal_id = terminal_id
        self.events = events
        self.inputs = []
        self.sizes = []
        self.closed = False
        self.before_iter = None

    def __iter__(self):
        if self.before_iter is not None:
            self.before_iter()
        yield from self.events

    def send_input(self, data):
        self.inputs.append(data)
        return True

    def resize(self, columns, rows):
        self.sizes.append((columns, rows))
        return True

    def request_snapshot(self):
        return True

    def close(self):
        self.closed = True


class FakeRuntime:
    def __init__(self):
        self.created = 0
        self.launched = []
        self.input = []
        self.closed = []
        self.stream = None
        self.streams = []
        self.before_stream_events = None
        self.quick_commands = [
            QuickCommand("qc-run", "Status", "global", None, "terminal-command", command="git status"),
            QuickCommand(
                "qc-paste",
                "Paste",
                "repo",
                "repo",
                "terminal-command",
                command="echo one\necho two",
                append_enter=False,
            ),
            QuickCommand("qc-other", "Other", "repo", "other-repo", "terminal-command", command="echo no"),
            QuickCommand("qc-agent", "Review", "repo", "repo", "agent-prompt", agent="pi", prompt="Review"),
        ]

    def diagnostic(self):
        return RuntimeDiagnostic("online", orca_version="1.4.188", runtime_id="runtime")

    def list_workspaces(self):
        return [Workspace("workspace", "repo", "tax", "/workspace", "main", "main", 1, "active")]

    def list_quick_commands(self):
        return list(self.quick_commands)

    def launch_quick_command(self, workspace_id, command):
        self.launched.append((workspace_id, command))
        terminal = Terminal("created", workspace_id, command.label, True, True)
        return QuickCommandLaunch(terminal)

    def list_terminals(self, workspace_id=None):
        return [Terminal("term", workspace_id or "workspace", "Pi", True, True)]

    def create_terminal(self, workspace_id, title=None):
        self.created += 1
        return Terminal("created", workspace_id, title or "Terminal", True, True)

    def rename_terminal(self, terminal_id, title):
        pass

    def close_terminal(self, terminal_id):
        self.closed.append(terminal_id)

    def send_terminal_input(self, terminal_id, data):
        self.input.append((terminal_id, data))

    def resize_terminal(self, terminal_id, columns, rows):
        pass

    def subscribe_terminal(self, terminal_id, columns, rows):
        self.viewport = (columns, rows)
        self.stream = FakeStream(
            terminal_id,
            [
                TerminalEvent("snapshot", terminal_id, data=b"snapshot"),
                TerminalEvent("output", terminal_id, data=b"incremental"),
            ],
        )
        self.stream.before_iter = self.before_stream_events
        self.streams.append(self.stream)
        return self.stream


def request(message_type, payload=None, operation_id=None, request_id="request"):
    return ControlMessage(
        type=message_type,
        request_id=request_id,
        operation_id=operation_id,
        payload=payload or {},
    ).encode()


def response_messages(connection):
    return [ControlMessage.decode(payload) for channel, payload in connection.sent if channel == CONTROL_CHANNEL]


def test_remote_host_inventory_and_mutation_deduplication():
    runtime = FakeRuntime()
    connection = FakeConnection()
    host = RemoteHost(runtime, connection)

    host._handle_control(request(MessageType.WORKSPACE_LIST))
    create = request(
        MessageType.TERMINAL_CREATE,
        {"workspace_id": "workspace", "title": "Remote"},
        operation_id="stable-operation",
    )
    host._handle_control(create)
    host._handle_control(create)

    messages = response_messages(connection)
    assert messages[0].payload["workspaces"][0]["id"] == "workspace"
    assert messages[1].payload["terminal"]["id"] == "created"
    assert messages[1].encode() == messages[2].encode()
    assert runtime.created == 1


def test_remote_host_forwards_snapshot_output_and_stream_input():
    runtime = FakeRuntime()
    connection = FakeConnection()
    host = RemoteHost(runtime, connection)
    observed_registration = []
    runtime.before_stream_events = lambda: observed_registration.append(bool(response_messages(connection)))

    host._handle_control(request(MessageType.TERMINAL_SUBSCRIBE, {"terminal_id": "term", "columns": 80, "rows": 24}))
    deadline = time.monotonic() + 2
    while len([item for item in connection.sent if item[0] == TERMINAL_CHANNEL]) < 2 and time.monotonic() < deadline:
        time.sleep(0.01)

    subscribed = next(
        message for message in response_messages(connection) if message.type is MessageType.OPERATION_RESULT
    ).payload
    frames = [TerminalFrame.decode(payload) for channel, payload in connection.sent if channel == TERMINAL_CHANNEL]
    channels = [channel for channel, _ in connection.sent]
    assert observed_registration == [True]
    assert channels[0] == CONTROL_CHANNEL
    assert channels[1:3] == [TERMINAL_CHANNEL, TERMINAL_CHANNEL]
    assert [frame.opcode for frame in frames] == [TerminalOpcode.SNAPSHOT, TerminalOpcode.OUTPUT]
    assert [frame.payload for frame in frames] == [b"snapshot", b"incremental"]
    assert [frame.sequence for frame in frames] == [1, 2]
    assert all(frame.generation == subscribed["generation"] for frame in frames)
    assert runtime.viewport == (80, 24)

    # Use a held stream because the finite fixture stream has already ended.
    stream = FakeStream("term", [])
    host._subscriptions[subscribed["stream_id"]] = stream
    host._stream_generations[subscribed["stream_id"]] = subscribed["generation"]
    input_frame = TerminalFrame(
        TerminalOpcode.INPUT,
        subscribed["stream_id"],
        subscribed["generation"],
        1,
        b"pi\r",
    )
    host._handle_terminal_frame(input_frame.encode())
    resize_frame = TerminalFrame(
        TerminalOpcode.RESIZE,
        subscribed["stream_id"],
        subscribed["generation"],
        2,
        b'{"columns":100,"rows":40}',
    )
    host._handle_terminal_frame(resize_frame.encode())
    assert stream.inputs == [b"pi\r"]
    assert stream.sizes == [(100, 40)]

    stale_input = TerminalFrame(TerminalOpcode.INPUT, subscribed["stream_id"], subscribed["generation"] + 1, 3, b"no\r")
    host._handle_terminal_frame(stale_input.encode())
    assert stream.inputs == [b"pi\r"]


def test_remote_host_resubscribe_drops_delayed_old_stream_events():
    runtime = FakeRuntime()
    connection = FakeConnection()
    host = RemoteHost(runtime, connection)
    release_old_stream = threading.Event()
    runtime.before_stream_events = lambda: release_old_stream.wait(timeout=5)

    host._handle_control(
        request(MessageType.TERMINAL_SUBSCRIBE, {"terminal_id": "term", "columns": 80, "rows": 24}, request_id="first")
    )
    old_stream = runtime.streams[0]
    runtime.before_stream_events = None
    try:
        host._handle_control(
            request(MessageType.TERMINAL_SUBSCRIBE, {"terminal_id": "term", "columns": 90, "rows": 30}, request_id="second")
        )
        second_response = next(message for message in response_messages(connection) if message.request_id == "second")
        release_old_stream.set()
        deadline = time.monotonic() + 2
        while len([item for item in connection.sent if item[0] == TERMINAL_CHANNEL]) < 2 and time.monotonic() < deadline:
            time.sleep(0.01)
    finally:
        release_old_stream.set()

    terminal_frames = [TerminalFrame.decode(payload) for channel, payload in connection.sent if channel == TERMINAL_CHANNEL]
    assert old_stream.closed is True
    assert second_response.payload["stream_id"] != 0
    assert len(terminal_frames) == 2
    assert all(frame.stream_id == second_response.payload["stream_id"] for frame in terminal_frames)
    assert all(frame.generation == second_response.payload["generation"] for frame in terminal_frames)


def test_remote_host_drops_old_subscription_events_after_replacement():
    runtime = FakeRuntime()
    connection = FakeConnection()
    host = RemoteHost(runtime, connection)
    old_stream = FakeStream("term", [])
    new_stream = FakeStream("term", [])
    host._subscriptions[1] = old_stream
    host._stream_terminal_ids[1] = "term"
    host._stream_generations[1] = 1

    host._close_stream_subscription(1)
    host._subscriptions[2] = new_stream
    host._stream_terminal_ids[2] = "term"
    host._stream_generations[2] = 2
    old_frame = TerminalFrame(TerminalOpcode.OUTPUT, 1, 1, 1, b"stale").encode()

    assert not host._send_if_subscription_current(1, old_stream, TERMINAL_CHANNEL, old_frame)
    assert connection.sent == []
    assert new_stream.closed is False


def test_remote_host_releases_prepared_subscription_when_registration_send_fails():
    runtime = FakeRuntime()
    connection = FakeConnection()
    connection.fail_channel = CONTROL_CHANNEL
    host = RemoteHost(runtime, connection)

    with pytest.raises(RuntimeError, match="synthetic send failure"):
        host._handle_control(
            request(MessageType.TERMINAL_SUBSCRIBE, {"terminal_id": "term", "columns": 80, "rows": 24})
        )

    assert runtime.stream is not None and runtime.stream.closed is True
    assert not host._subscriptions
    assert not host._subscription_threads
    assert not [item for item in connection.sent if item[0] == TERMINAL_CHANNEL]


def test_remote_host_control_input_acknowledges_after_runtime_accepts():
    runtime = FakeRuntime()
    connection = FakeConnection()
    host = RemoteHost(runtime, connection)

    host._handle_control(
        request(
            MessageType.TERMINAL_INPUT,
            {"terminal_id": "term", "data_b64": base64.b64encode(b"pi\r").decode()},
            operation_id="input-once",
        )
    )

    assert runtime.input == [("term", b"pi\r")]
    assert response_messages(connection)[-1].payload == {"ok": True, "accepted": True}


def test_remote_host_file_round_trip_and_conflict(tmp_path):
    path = tmp_path / "README.md"
    path.write_text("first")
    runtime = FakeRuntime()
    connection = FakeConnection()
    host = RemoteHost(runtime, connection, ScopedFileService(lambda: {"workspace": tmp_path}))

    host._handle_control(request(MessageType.FILE_LIST, {"workspace_id": "workspace", "path": ""}))
    host._handle_control(request(MessageType.FILE_READ, {"workspace_id": "workspace", "path": "README.md"}))
    messages = response_messages(connection)
    assert messages[0].payload["entries"][0]["name"] == "README.md"
    read = messages[1].payload
    host._handle_control(
        request(
            MessageType.FILE_WRITE,
            {
                "workspace_id": "workspace",
                "path": "README.md",
                "data_b64": base64.b64encode(b"second").decode(),
                "expected_revision": read["revision"],
            },
            operation_id="write-once",
        )
    )
    assert path.read_text() == "second"


def test_remote_host_quick_command_list_and_run_with_replay_protection():
    runtime = FakeRuntime()
    connection = FakeConnection()
    host = RemoteHost(runtime, connection)

    host._handle_control(request(MessageType.QUICK_COMMAND_LIST, {"workspace_id": "workspace"}))
    run = request(
        MessageType.QUICK_COMMAND_RUN,
        {"workspace_id": "workspace", "command_id": "qc-run"},
        operation_id="quick-run-once",
    )
    host._handle_control(run)
    host._handle_control(run)

    messages = response_messages(connection)
    listed = messages[0].payload
    assert listed["workspace_id"] == "workspace"
    assert [command["id"] for command in listed["commands"]] == ["qc-run", "qc-paste", "qc-other", "qc-agent"]
    assert listed["commands"][0]["append_enter"] is True

    launched = messages[1]
    assert launched.type is MessageType.OPERATION_RESULT
    assert launched.payload["terminal"]["id"] == "created"
    assert launched.encode() == messages[2].encode()
    assert len(runtime.launched) == 1


def test_remote_host_quick_command_paste_agent_scope_and_errors():
    runtime = FakeRuntime()
    connection = FakeConnection()
    host = RemoteHost(runtime, connection)

    host._handle_control(
        request(MessageType.QUICK_COMMAND_RUN, {"workspace_id": "workspace", "command_id": "qc-paste"})
    )
    host._handle_control(
        request(MessageType.QUICK_COMMAND_RUN, {"workspace_id": "workspace", "command_id": "qc-agent"})
    )
    host._handle_control(
        request(MessageType.QUICK_COMMAND_RUN, {"workspace_id": "workspace", "command_id": "qc-other"})
    )
    host._handle_control(
        request(MessageType.QUICK_COMMAND_RUN, {"workspace_id": "workspace", "command_id": "missing"})
    )
    host._handle_control(
        request(MessageType.QUICK_COMMAND_RUN, {"workspace_id": "unknown", "command_id": "qc-run"})
    )

    messages = response_messages(connection)
    assert "insert_text" not in messages[0].payload
    assert "insert_text" not in messages[1].payload
    assert [message.type for message in messages[2:]] == [MessageType.PROTOCOL_ERROR] * 3
    assert all(message.payload["ok"] is False for message in messages[2:])
    assert len(runtime.launched) == 2


def test_remote_host_quick_command_surfaces_runtime_incompatibility():
    runtime = FakeRuntime()

    def fail_launch(_workspace_id, _command):
        from tax.orca_runtime import OrcaRuntimeError

        raise OrcaRuntimeError("method_not_found", "unknown method")

    runtime.launch_quick_command = fail_launch
    connection = FakeConnection()
    host = RemoteHost(runtime, connection)

    host._handle_control(
        request(MessageType.QUICK_COMMAND_RUN, {"workspace_id": "workspace", "command_id": "qc-run"})
    )

    error = response_messages(connection)[-1]
    assert error.type is MessageType.PROTOCOL_ERROR
    assert error.payload["code"] == "method_not_found"


class FakeResponse:
    def __init__(self, status_code=200):
        self.status_code = status_code

    def raise_for_status(self):
        if self.status_code >= 400:
            raise requests.HTTPError(f"status {self.status_code}")


def wait_for(condition, timeout=2.0):
    deadline = time.monotonic() + timeout
    while not condition() and time.monotonic() < deadline:
        time.sleep(0.01)
    return condition()


def test_presence_reporter_posts_payload_and_stops(monkeypatch):
    posts = []
    signals = [(15.0, False)]

    def fake_sensor():
        return signals[-1]

    def fake_post(url, json=None, headers=None, timeout=None):
        posts.append({"url": url, "json": json, "headers": headers, "timeout": timeout})
        return FakeResponse()

    monkeypatch.setattr("tax.remote_host.requests.post", fake_post)
    reporter = PresenceReporter(
        "https://backend.example/",
        "secret-key",
        "mac-main",
        sensor=fake_sensor,
        interval_seconds=0.05,
    )

    reporter.start()
    try:
        assert wait_for(lambda: len(posts) >= 1)
        assert posts[0]["url"] == "https://backend.example/host-activity"
        assert posts[0]["json"] == {"host_id": "mac-main", "idle_seconds": 15.0, "screen_locked": False}
        assert posts[0]["headers"] == {"Authorization": "Bearer secret-key"}
        assert posts[0]["timeout"] == 5
        assert reporter.is_running

        signals[-1] = (120.0, True)
        assert wait_for(lambda: len(posts) >= 2)
        assert posts[1]["json"] == {"host_id": "mac-main", "idle_seconds": 120.0, "screen_locked": True}
    finally:
        reporter.stop()

    assert not reporter.is_running
    posts.clear()
    time.sleep(0.1)
    assert posts == []


def test_presence_reporter_skips_report_without_idle_signal(monkeypatch):
    posts = []

    def fake_post(url, json=None, headers=None, timeout=None):
        posts.append({"url": url, "json": json})
        return FakeResponse()

    monkeypatch.setattr("tax.remote_host.requests.post", fake_post)
    reporter = PresenceReporter(
        "https://backend.example",
        "secret-key",
        "mac-main",
        sensor=lambda: (None, False),
        interval_seconds=0.02,
    )

    reporter.start()
    try:
        time.sleep(0.1)
        assert posts == []
    finally:
        reporter.stop()
    assert not reporter.is_running


def test_presence_reporter_survives_network_errors(monkeypatch):
    attempts = []

    def flaky_post(url, json=None, headers=None, timeout=None):
        attempts.append(url)
        if len(attempts) == 1:
            raise requests.ConnectionError("backend unreachable")
        return FakeResponse()

    monkeypatch.setattr("tax.remote_host.requests.post", flaky_post)
    reporter = PresenceReporter(
        "https://backend.example",
        "secret-key",
        "mac-main",
        sensor=lambda: (3.0, False),
        interval_seconds=0.02,
    )

    reporter.start()
    try:
        assert wait_for(lambda: len(attempts) >= 2)
        assert reporter.is_running
    finally:
        reporter.stop()
    assert not reporter.is_running


def test_remote_host_rejects_plaintext_and_invalid_subscription_dimensions():
    runtime = FakeRuntime()
    connection = FakeConnection()
    host = RemoteHost(runtime, connection)

    host._handle_control(b"not json")
    host._handle_control(request(MessageType.TERMINAL_SUBSCRIBE, {"terminal_id": "term", "columns": 0, "rows": 24}))
    host._handle_control(request(MessageType.TERMINAL_SUBSCRIBE, {"terminal_id": "term"}, request_id="missing"))

    errors = response_messages(connection)
    assert all(message.type is MessageType.PROTOCOL_ERROR for message in errors)
    assert errors[1].payload["ok"] is False
    assert errors[2].request_id == "missing"
