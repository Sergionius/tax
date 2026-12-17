import base64
import json
import os
import queue
import subprocess
import threading
import time
from pathlib import Path

import pytest

from tax.orca_runtime import OrcaRuntimeAdapter, OrcaRuntimeError, OrcaTerminalSubscription, QuickCommand


ROOT = Path(__file__).resolve().parents[1]
BRIDGE = ROOT / "src" / "tax" / "resources" / "orca-runtime-terminal-bridge.cjs"
TRANSPORT = ROOT / "src" / "tax" / "resources" / "orca-transport.cjs"
TRANSPORT_STUB = ROOT / "tests" / "fixtures" / "orca-transport-stub.cjs"

# A syntactically valid pairing offer for the pinned protocol; the stub
# transport accepts it through the real pairing parser and ignores the
# endpoint.
PAIRING_CODE = "orca://pair?code=" + base64.urlsafe_b64encode(
    json.dumps(
        {
            "v": 2,
            "endpoint": "ws://127.0.0.1:9/stub",
            "deviceToken": "dt_fixture",
            "publicKeyB64": "A" * 43,
        }
    ).encode("utf-8")
).decode("ascii").rstrip("=")

SNAPSHOT_BYTES = "\x1b[31mERROR\x1b[0m \x1b[32m\u0433\u043e\u0442\u043e\u0432\u043e\x1b[0m \x07".encode("utf-8")


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


class FakeTransport:
    def __init__(self, responses=None, failures=None):
        self.responses = responses or {}
        self.failures = list(failures or [])
        self.calls = []

    def request(self, method, params=None):
        self.calls.append((method, params))
        if self.failures:
            error = self.failures.pop(0)
            if error:
                raise error
        return self.responses.get(method, {"ok": True, "result": {}})


def test_diagnostic_reports_compatible_runtime():
    transport = FakeTransport(
        {
            "status.get": {
                "ok": True,
                "result": {
                    "runtimeId": "runtime-1",
                    "appVersion": "1.4.188",
                    "graphStatus": "ready",
                    "capabilities": [
                        "runtime.status.compat.v1",
                        "terminal.binary-stream.v1",
                        "terminal.multiplex.v1",
                    ],
                },
            }
        }
    )

    diagnostic = OrcaRuntimeAdapter(transport).diagnostic()

    assert diagnostic.state == "online"
    assert diagnostic.runtime_id == "runtime-1"
    assert diagnostic.missing_capabilities == ()


def test_diagnostic_reports_missing_capabilities():
    transport = FakeTransport(
        {
            "status.get": {
                "ok": True,
                "result": {"graphStatus": "ready", "capabilities": ["runtime.status.compat.v1"]},
            }
        }
    )

    diagnostic = OrcaRuntimeAdapter(transport).diagnostic()

    assert diagnostic.state == "incompatible"
    assert diagnostic.missing_capabilities == ("terminal.binary-stream.v1", "terminal.multiplex.v1")


def test_maps_only_open_workspaces_and_terminals():
    transport = FakeTransport(
        {
            "worktree.ps": {
                "ok": True,
                "result": {
                    "worktrees": [
                        {
                            "worktreeId": "repo::/workspace",
                            "repoId": "repo",
                            "repo": "tax",
                            "path": "/workspace",
                            "branch": "refs/heads/main",
                            "displayName": "main",
                            "liveTerminalCount": 1,
                            "status": "working",
                            "isArchived": False,
                        },
                        {"worktreeId": "archived", "isArchived": True},
                    ]
                },
            },
            "terminal.list": {
                "ok": True,
                "result": {
                    "terminals": [
                        {
                            "handle": "term_1",
                            "worktreeId": "repo::/workspace",
                            "title": "Pi",
                            "connected": True,
                            "writable": True,
                        }
                    ]
                },
            },
        }
    )
    adapter = OrcaRuntimeAdapter(transport)

    workspaces = adapter.list_workspaces()
    terminals = adapter.list_terminals(workspaces[0].id)

    assert [workspace.id for workspace in workspaces] == ["repo::/workspace"]
    assert workspaces[0].agent_state == "working"
    assert [terminal.id for terminal in terminals] == ["term_1"]
    assert transport.calls[-1][1]["worktree"] == "id:repo::/workspace"


def test_read_retries_with_backoff_but_mutation_is_never_retried(monkeypatch):
    retryable = OrcaRuntimeError("runtime_unavailable", "offline", retryable=True)
    reads = FakeTransport(
        responses={"worktree.ps": {"ok": True, "result": {"worktrees": []}}},
        failures=[retryable, None],
    )
    sleeps = []
    monkeypatch.setattr("tax.orca_runtime.time.sleep", sleeps.append)

    assert OrcaRuntimeAdapter(reads, retry_base_delay=0.25).list_workspaces() == []
    assert sleeps == [0.25]
    assert len(reads.calls) == 2

    mutations = FakeTransport(failures=[retryable])
    with pytest.raises(OrcaRuntimeError):
        OrcaRuntimeAdapter(mutations).rename_terminal("term_1", "Renamed")
    assert len(mutations.calls) == 1


def test_terminal_operations_map_to_private_rpc_without_replaying_input():
    transport = FakeTransport(
        {
            "terminal.create": {
                "ok": True,
                "result": {
                    "terminal": {
                        "handle": "term_new",
                        "worktreeId": "repo::/workspace",
                        "title": "Remote",
                        "connected": True,
                        "writable": True,
                    }
                },
            }
        }
    )
    adapter = OrcaRuntimeAdapter(transport)

    created = adapter.create_terminal("repo::/workspace", "Remote")
    adapter.send_terminal_input(created.id, b"pi\r")
    adapter.send_terminal_input(created.id, b"\x03")
    adapter.resize_terminal(created.id, 100, 40)
    adapter.rename_terminal(created.id, "Pi")
    adapter.close_terminal(created.id)

    assert created.id == "term_new"
    assert transport.calls[1][1]["text"] == "pi"
    assert transport.calls[1][1]["enter"] is True
    assert transport.calls[2][1]["interrupt"] is True
    assert transport.calls[3][0] == "terminal.updateViewport"
    assert transport.calls[-1] == ("terminal.close", {"terminal": "term_new"})


def test_quick_commands_keep_order_fields_and_full_text():
    transport = FakeTransport(
        {
            "settings.getTerminalQuickCommands": {
                "ok": True,
                "result": {
                    "terminalQuickCommands": [
                        {
                            "id": "qc-1",
                            "label": "Status",
                            "scope": {"type": "global"},
                            "action": "terminal-command",
                            "command": "git status",
                            "appendEnter": True,
                        },
                        {
                            "id": "qc-2",
                            "label": "Paste plan",
                            "scope": {"type": "repo", "repoId": "repo"},
                            "action": "terminal-command",
                            "command": "echo one\n\necho two\n",
                            "appendEnter": False,
                        },
                        {
                            "id": "qc-3",
                            "label": "Review",
                            "scope": {"type": "repo", "repoId": "repo"},
                            "action": "agent-prompt",
                            "agent": "pi",
                            "prompt": "Review\r\nthe diff  ",
                        },
                        {"id": "broken", "label": "Broken", "action": "agent-prompt", "agent": "pi"},
                        "garbage",
                    ]
                },
            }
        }
    )

    commands = OrcaRuntimeAdapter(transport).list_quick_commands()

    assert [command.id for command in commands] == ["qc-1", "qc-2", "qc-3"]
    assert transport.calls == [("settings.getTerminalQuickCommands", {})]
    assert commands[0].scope == "global"
    assert commands[0].repo_id is None
    assert commands[0].command == "git status"
    assert commands[0].append_enter is True
    assert commands[1].scope == "repo"
    assert commands[1].repo_id == "repo"
    assert commands[1].command == "echo one\n\necho two\n"
    assert commands[1].append_enter is False
    assert commands[2].action == "agent-prompt"
    assert commands[2].agent == "pi"
    assert commands[2].prompt == "Review\r\nthe diff  "


def test_quick_commands_report_bad_response_and_runtime_errors_instead_of_empty_list(monkeypatch):
    malformed = FakeTransport({"settings.getTerminalQuickCommands": {"ok": True, "result": {"settings": {}}}})
    with pytest.raises(OrcaRuntimeError) as caught:
        OrcaRuntimeAdapter(malformed).list_quick_commands()
    assert caught.value.code == "invalid_runtime_response"

    incompatible = FakeTransport(failures=[OrcaRuntimeError("method_not_found", "unknown method")])
    with pytest.raises(OrcaRuntimeError) as caught:
        OrcaRuntimeAdapter(incompatible).list_quick_commands()
    assert caught.value.code == "method_not_found"
    assert len(incompatible.calls) == 1

    flaky = FakeTransport(
        responses={"settings.getTerminalQuickCommands": {"ok": True, "result": {"terminalQuickCommands": []}}},
        failures=[OrcaRuntimeError("runtime_unavailable", "offline", retryable=True), None],
    )
    monkeypatch.setattr("tax.orca_runtime.time.sleep", lambda _seconds: None)

    assert OrcaRuntimeAdapter(flaky).list_quick_commands() == []
    assert len(flaky.calls) == 2


def test_launch_quick_command_maps_to_session_tab_rpc():
    transport = FakeTransport(
        {
            "session.tabs.createTerminal": {
                "ok": True,
                "result": {"tab": {"type": "terminal", "id": "tab-1", "terminal": "term_new", "title": "Status"}},
            }
        }
    )
    adapter = OrcaRuntimeAdapter(transport)

    executed = adapter.launch_quick_command(
        "repo::/workspace",
        QuickCommand("qc-1", "Lines", "global", None, "terminal-command", command="echo one\n\necho two"),
    )
    assert executed.terminal.id == "term_new"
    assert executed.terminal.workspace_id == "repo::/workspace"
    assert executed.terminal.title == "Status"
    assert transport.calls[0] == (
        "session.tabs.createTerminal",
        {
            "worktree": "id:repo::/workspace",
            "command": "echo one; echo two",
            "startupCommandDelivery": "shell-ready",
        },
    )

    agent = adapter.launch_quick_command(
        "repo::/workspace",
        QuickCommand("qc-3", "Review", "repo", "repo", "agent-prompt", agent="pi", prompt="Review the diff"),
    )
    assert agent.terminal.id == "term_new"
    assert transport.calls[1][1] == {
        "worktree": "id:repo::/workspace",
        "agent": "pi",
        "agentPrompt": "Review the diff",
    }

    transport.responses["session.tabs.createTerminal"] = {
        "ok": True,
        "result": {"tab": {"type": "terminal", "id": "tab-2", "terminal": "term_paste", "title": "Paste plan"}},
    }
    transport.responses["terminal.send"] = {"ok": True, "result": {"send": {"accepted": True}}}
    pasted = adapter.launch_quick_command(
        "repo::/workspace",
        QuickCommand(
            "qc-2",
            "Paste plan",
            "global",
            None,
            "terminal-command",
            command="echo one\n\necho two\n",
            append_enter=False,
        ),
    )
    assert pasted.terminal.id == "term_paste"
    assert "command" not in transport.calls[2][1]
    assert "startupCommandDelivery" not in transport.calls[2][1]
    assert transport.calls[3] == (
        "terminal.send",
        {
            "terminal": "term_paste",
            "text": "echo one\n\necho two\n",
            "enter": False,
            "client": {"id": "tax-agent", "type": "desktop"},
        },
    )


def test_launch_quick_command_reports_rejected_text_insertion():
    transport = FakeTransport(
        {
            "session.tabs.createTerminal": {"ok": True, "result": {"tab": {"terminal": "term_paste"}}},
            "terminal.send": {"ok": True, "result": {"send": {"accepted": False}}},
        }
    )
    with pytest.raises(OrcaRuntimeError) as caught:
        OrcaRuntimeAdapter(transport).launch_quick_command(
            "workspace",
            QuickCommand(
                "qc", "Paste", "global", None, "terminal-command", command="first\nsecond", append_enter=False
            ),
        )
    assert caught.value.code == "terminal_write_unavailable"
    assert [method for method, _ in transport.calls] == ["session.tabs.createTerminal", "terminal.send"]


def test_launch_quick_command_rejects_incomplete_and_bad_responses():
    adapter = OrcaRuntimeAdapter(FakeTransport())

    with pytest.raises(ValueError):
        adapter.launch_quick_command(
            "repo::/workspace",
            QuickCommand("qc-1", "Empty", "global", None, "terminal-command", command="   "),
        )
    with pytest.raises(ValueError):
        adapter.launch_quick_command(
            "repo::/workspace",
            QuickCommand("qc-2", "Prompt", "global", None, "agent-prompt", agent="pi", prompt="  "),
        )

    transport = FakeTransport(
        {"session.tabs.createTerminal": {"ok": True, "result": {"tab": {"type": "terminal", "id": "tab"}}}}
    )
    with pytest.raises(OrcaRuntimeError) as caught:
        OrcaRuntimeAdapter(transport).launch_quick_command(
            "repo::/workspace",
            QuickCommand("qc-1", "Status", "global", None, "terminal-command", command="git status"),
        )
    assert caught.value.code == "invalid_runtime_response"

    incompatible = FakeTransport(failures=[OrcaRuntimeError("method_not_found", "unknown method")])
    with pytest.raises(OrcaRuntimeError) as caught:
        OrcaRuntimeAdapter(incompatible).launch_quick_command(
            "repo::/workspace",
            QuickCommand("qc-1", "Status", "global", None, "terminal-command", command="git status"),
        )
    assert caught.value.code == "method_not_found"
    assert len(incompatible.calls) == 1


def test_stream_requires_protected_pairing_configuration(tmp_path: Path):
    adapter = OrcaRuntimeAdapter(FakeTransport())

    with pytest.raises(OrcaRuntimeError) as caught:
        adapter.subscribe_terminal("term_1", 80, 24)

    assert caught.value.code == "pairing_required"


def test_rejects_invalid_terminal_input_and_dimensions():
    adapter = OrcaRuntimeAdapter(FakeTransport())

    with pytest.raises(ValueError):
        adapter.send_terminal_input("term_1", b"a\x00b")
    with pytest.raises(ValueError):
        adapter.resize_terminal("term_1", 0, 24)
    with pytest.raises(ValueError):
        adapter.subscribe_terminal("term_1", 1001, 24)
    with pytest.raises(ValueError):
        adapter.rename_terminal("term_1", "  ")


class BridgeSession:
    """Runs the real bridge against the deterministic transport stub."""

    def __init__(self, tmp_path: Path, scenario: dict, columns: int = 90, rows: int = 30):
        sandbox = tmp_path / "bridge-sandbox"
        sandbox.mkdir(exist_ok=True)
        sandbox_bridge = sandbox / "orca-runtime-terminal-bridge.cjs"
        sandbox_bridge.write_bytes(BRIDGE.read_bytes())
        sandbox_bridge.chmod(0o755)
        (sandbox / "orca-transport.cjs").write_bytes(TRANSPORT_STUB.read_bytes())
        scenario_path = tmp_path / "stub-scenario.json"
        scenario_path.write_text(json.dumps(scenario), encoding="utf-8")
        self.log_path = tmp_path / "stub-log.jsonl"
        self.log_path.write_text("", encoding="utf-8")
        pairing = tmp_path / "pairing-code"
        pairing.write_text(PAIRING_CODE, encoding="utf-8")
        pairing.chmod(0o600)
        self.bridge_path = sandbox / "orca-runtime-terminal-bridge.cjs"
        self.pairing_path = pairing
        env = {key: value for key, value in os.environ.items() if key != "NODE_PATH"}
        env["TAX_ORCA_STUB_REAL_TRANSPORT"] = str(TRANSPORT)
        env["TAX_ORCA_STUB_SCENARIO"] = str(scenario_path)
        env["TAX_ORCA_STUB_LOG"] = str(self.log_path)
        self.process = subprocess.Popen(
            [
                "node",
                str(self.bridge_path),
                "--terminal",
                "term_stub",
                "--pairing-code-file",
                str(pairing),
                "--columns",
                str(columns),
                "--rows",
                str(rows),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            bufsize=1,
            env=env,
        )
        self._queue: queue.Queue = queue.Queue()
        self._pump = threading.Thread(target=self._pump_stdout, daemon=True)
        self._pump.start()

    def _pump_stdout(self) -> None:
        assert self.process.stdout is not None
        for raw in self.process.stdout:
            self._queue.put(raw.rstrip("\n"))
        self._queue.put(None)

    def events(self, count: int = 1, timeout: float = 10.0) -> list[dict]:
        collected: list[dict] = []
        deadline = time.monotonic() + timeout
        while len(collected) < count:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"timed out waiting for {count} events; got {collected}")
            try:
                raw = self._queue.get(timeout=remaining)
            except queue.Empty:
                continue
            if raw is None:
                raise AssertionError(f"bridge exited before {count} events; got {collected}")
            collected.append(json.loads(raw))
        return collected

    def events_until_closed(self, timeout: float = 10.0) -> list[dict]:
        collected = []
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"no closed event within {timeout}s; got {collected}")
            try:
                raw = self._queue.get(timeout=remaining)
            except queue.Empty:
                continue
            if raw is None:
                raise AssertionError(f"bridge exited without a closed event; got {collected}")
            event = json.loads(raw)
            collected.append(event)
            if event.get("type") == "closed":
                return collected

    def send(self, command: dict) -> None:
        assert self.process.stdin is not None
        self.process.stdin.write(json.dumps(command, separators=(",", ":")) + "\n")
        self.process.stdin.flush()

    def frames(self) -> list[dict]:
        entries = []
        for line in self.log_path.read_text(encoding="utf-8").splitlines():
            if line:
                entries.append(json.loads(line))
        return entries

    def close(self) -> None:
        if self.process.poll() is None:
            self.process.stdin.close()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.terminate()

    def __enter__(self) -> "BridgeSession":
        return self

    def __exit__(self, *exc_info) -> None:
        self.close()


SUBSCRIBE_SNAPSHOT_SCENARIO = {
    "readyAfterMs": 2,
    "dialResolveAfterMs": 30,
    "subscribedAfterMs": 5,
    "subscribed": {"terminal": "term_stub", "cols": 90, "rows": 30, "seq": 41, "truncated": False},
    "snapshot": {
        "afterMs": 10,
        "header": {"kind": "scrollback", "cols": 90, "rows": 30, "seq": 41},
        "chunksB64": [b64(SNAPSHOT_BYTES[:18]), b64(SNAPSHOT_BYTES[18:])],
    },
}


def test_bridge_stub_subscription_and_colored_snapshot(tmp_path):
    # The stub resolves the subscription 30ms after dial start while `ready`
    # arrives at 2ms, so the Subscribe control frame must be queued until the
    # subscription object is saved; a lost Subscribe would hang this test.
    with BridgeSession(tmp_path, SUBSCRIBE_SNAPSHOT_SCENARIO) as session:
        (snapshot,) = session.events(1)

    assert snapshot["type"] == "snapshot"
    assert base64.b64decode(snapshot["data_b64"]) == SNAPSHOT_BYTES
    assert snapshot["columns"] == 90
    assert snapshot["rows"] == 30
    assert snapshot["sequence"] == 41

    frames = session.frames()
    subscribe = next(frame for frame in frames if frame.get("opcode") == "Subscribe")
    # The Subscribe frame rides the control stream (header streamId 0) and
    # names the slot stream in its payload.
    assert subscribe["streamId"] == 0
    assert subscribe["json"]["streamId"] == 1
    assert subscribe["json"]["terminal"] == "term_stub"
    assert subscribe["json"]["client"] == {"id": "tax-agent", "type": "mobile"}
    assert subscribe["json"]["viewport"] == {"cols": 90, "rows": 30}
    assert subscribe["json"]["capabilities"] == {"ackOutput": 1, "writeUnavailable": 1}


def test_bridge_stub_sequential_output_and_ack_credits(tmp_path):
    span_payload = {"data": "\x1b[32m\u043e\u043a\x1b[0m", "rawLength": 9, "transformed": True}
    scenario = {
        **SUBSCRIBE_SNAPSHOT_SCENARIO,
        "binary": [
            {"afterMs": 30, "opcode": "Output", "text": "\u043e\u0434\u043d"},
            {"afterMs": 35, "opcode": "OutputSpan", "json": span_payload},
            {"afterMs": 40, "opcode": "Output", "text": "\u0433\u043e\u0442\u043e\u0432\u043e"},
        ],
    }
    span_bytes = json.dumps(span_payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    expected_outputs = ["\u043e\u0434\u043d".encode("utf-8"), span_payload["data"].encode("utf-8"), "\u0433\u043e\u0442\u043e\u0432\u043e".encode("utf-8")]
    expected_acks = [len("\u043e\u0434\u043d".encode()), len(span_bytes), len("\u0433\u043e\u0442\u043e\u0432\u043e".encode())]

    with BridgeSession(tmp_path, scenario) as session:
        (snapshot,) = session.events(1)
        outputs = session.events(3)

    assert snapshot["type"] == "snapshot"
    assert [event["type"] for event in outputs] == ["output"] * 3
    assert [base64.b64decode(event["data_b64"]) for event in outputs] == expected_outputs

    frames = session.frames()
    acks = [frame for frame in frames if frame.get("opcode") == "Ack"]
    # Every output frame is credited with exactly its payload byte size, in order.
    assert [ack["json"]["bytes"] for ack in acks] == expected_acks
    assert len(acks) == 3


def test_bridge_stub_input_roundtrip_and_utf8_guard(tmp_path):
    scenario = {**SUBSCRIBE_SNAPSHOT_SCENARIO, "echoInput": True}
    inputs = ["ls\r", "\u043f\u0440\u0438\u0432\u0435\u0442", "\ufeffls\r", "\ufeff", "\x1b[A", "\x1b", "\t", "\x7f", "\x03"]

    with BridgeSession(tmp_path, scenario) as session:
        (snapshot,) = session.events(1)
        for text in inputs:
            session.send({"type": "input", "data_b64": b64(text.encode("utf-8"))})
        echoes = session.events(len(inputs))
        session.send({"type": "input", "data_b64": b64(b"\xff\xfe")})
        (error,) = session.events(1)
        session.close()

    assert snapshot["type"] == "snapshot"
    assert [base64.b64decode(event["data_b64"]) for event in echoes] == [text.encode("utf-8") for text in inputs]
    assert error == {"type": "error", "message": "terminal input must be valid UTF-8"}

    input_frames = [frame for frame in session.frames() if frame.get("opcode") == "Input"]
    assert len(input_frames) == len(inputs)
    assert [base64.b64decode(frame["bytesB64"]) for frame in input_frames] == [text.encode("utf-8") for text in inputs]


def test_bridge_stub_resize_resnapshot_and_span_resync(tmp_path):
    scenario = {
        **SUBSCRIBE_SNAPSHOT_SCENARIO,
        "confirmResize": True,
        "resnapshotOnRequest": True,
        "binary": [
            # A malformed OutputSpan is a framing fault: no output event may be
            # produced from it, and an untagged resync snapshot is requested.
            {"afterMs": 15, "opcode": "OutputSpan", "bytesB64": b64(b"{broken")},
        ],
    }

    with BridgeSession(tmp_path, scenario) as session:
        (first_snapshot,) = session.events(1)
        session.send({"type": "resize", "columns": 100, "rows": 40})
        (resized,) = session.events(1)
        session.send({"type": "resize", "columns": 0, "rows": 40})
        (resize_error,) = session.events(1)
        session.send({"type": "snapshot"})
        (second_snapshot,) = session.events(1)
        session.close()

    assert first_snapshot["type"] == "snapshot"
    assert resized == {"type": "resized", "columns": 100, "rows": 40}
    assert resize_error == {"type": "error", "message": "invalid terminal dimensions"}
    assert second_snapshot["type"] == "snapshot"
    assert second_snapshot["data_b64"] == first_snapshot["data_b64"]

    frames = session.frames()
    resizes = [frame for frame in frames if frame.get("opcode") == "Resize"]
    assert len(resizes) == 1
    assert resizes[0]["json"] == {"cols": 100, "rows": 40}
    requests = [frame for frame in frames if frame.get("opcode") == "SnapshotRequest"]
    # One resync for the malformed span plus one explicit re-snapshot request.
    assert len(requests) == 2
    assert all(request["json"] == {} for request in requests)


def test_bridge_stub_write_unavailable_keeps_stream_open(tmp_path):
    scenario = {**SUBSCRIBE_SNAPSHOT_SCENARIO, "refuseInput": True}

    with BridgeSession(tmp_path, scenario) as session:
        (snapshot,) = session.events(1)
        session.send({"type": "input", "data_b64": b64("\u043f\u0435\u0440\u0432\u0430\u044f".encode("utf-8"))})
        (refusal,) = session.events(1)
        session.send({"type": "input", "data_b64": b64("\u0432\u0442\u043e\u0440\u0430\u044f".encode("utf-8"))})
        # Give the second input time to reach the stub, then confirm the
        # stream is still alive and processed it.
        time.sleep(0.2)

    assert snapshot["type"] == "snapshot"
    assert refusal == {"type": "write_unavailable", "message": "Orca rejected terminal input"}
    input_frames = [frame for frame in session.frames() if frame.get("opcode") == "Input"]
    assert [base64.b64decode(frame["bytesB64"]) for frame in input_frames] == [
        "\u043f\u0435\u0440\u0432\u0430\u044f".encode("utf-8"),
        "\u0432\u0442\u043e\u0440\u0430\u044f".encode("utf-8"),
    ]


def test_bridge_stub_end_is_reported_once_and_unsubscribes(tmp_path):
    scenario = {**SUBSCRIBE_SNAPSHOT_SCENARIO, "endAfterMs": 80}

    with BridgeSession(tmp_path, scenario) as session:
        events = session.events_until_closed()
        session.close()

    assert events[0]["type"] == "snapshot"
    assert sum(1 for event in events if event.get("type") == "closed") == 1
    assert events[-1]["type"] == "closed"
    frames = session.frames()
    assert any(frame.get("opcode") == "Unsubscribe" for frame in frames)
    assert session.process.returncode == 0


def test_bridge_stub_subscribe_failure_is_structured(tmp_path):
    scenario = {"failSubscribe": {"afterMs": 5, "message": "terminal_not_found"}}

    with BridgeSession(tmp_path, scenario) as session:
        events = session.events_until_closed()
        session.close()

    assert {"type": "error", "message": "terminal_not_found"} in events
    assert events[-1]["type"] == "closed"
    # Never subscribed: no slot frames were ever sent.
    assert not any(frame.get("opcode") == "Subscribe" for frame in session.frames())
    assert not any(frame.get("opcode") == "Unsubscribe" for frame in session.frames())


def test_orca_terminal_subscription_yields_closed_when_bridge_dies(tmp_path, monkeypatch):
    scenario = {**SUBSCRIBE_SNAPSHOT_SCENARIO, "dialResolveAfterMs": 5}
    sandbox = tmp_path / "bridge-sandbox"
    sandbox.mkdir()
    sandbox_bridge = sandbox / "orca-runtime-terminal-bridge.cjs"
    sandbox_bridge.write_bytes(BRIDGE.read_bytes())
    sandbox_bridge.chmod(0o755)
    (sandbox / "orca-transport.cjs").write_bytes(TRANSPORT_STUB.read_bytes())
    scenario_path = tmp_path / "stub-scenario.json"
    scenario_path.write_text(json.dumps(scenario), encoding="utf-8")
    log_path = tmp_path / "stub-log.jsonl"
    log_path.write_text("", encoding="utf-8")
    pairing = tmp_path / "pairing-code"
    pairing.write_text(PAIRING_CODE, encoding="utf-8")
    pairing.chmod(0o600)
    monkeypatch.setenv("TAX_ORCA_STUB_REAL_TRANSPORT", str(TRANSPORT))
    monkeypatch.setenv("TAX_ORCA_STUB_SCENARIO", str(scenario_path))
    monkeypatch.setenv("TAX_ORCA_STUB_LOG", str(log_path))

    stream = OrcaTerminalSubscription(
        "term_stub", pairing, 90, 30, bridge_path=sandbox_bridge
    )
    try:
        iterator = iter(stream)
        assert next(iterator).kind == "snapshot"
        # Simulate a bridge crash: no proper termination event may leave the
        # consumer waiting forever.
        stream._process.kill()
        tail = list(iterator)
    finally:
        stream.close()

    assert tail
    assert sum(1 for event in tail if event.kind == "closed") == 1
    assert tail[-1].kind == "closed"
    assert stream._closed is True
    assert stream._process.returncode is not None
