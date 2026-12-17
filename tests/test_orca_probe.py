import base64
import hashlib
import json
import os
import subprocess
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "tests" / "fixtures" / "orca-runtime-1.4.188-sanitized.json"
PROBE = ROOT / "scripts" / "orca-runtime-probe.cjs"
BRIDGE = ROOT / "src" / "tax" / "resources" / "orca-runtime-terminal-bridge.cjs"
TRANSPORT = ROOT / "src" / "tax" / "resources" / "orca-transport.cjs"
MANIFEST = ROOT / "src" / "tax" / "resources" / "orca-transport-manifest.json"
TRANSPORT_LICENSES = ROOT / "src" / "tax" / "resources" / "orca-transport-LICENSES.txt"

# Export surface the bridge and the probe rely on.
TRANSPORT_SURFACE = (
    "parsePairingCode",
    "subscribeRemoteRuntimeTransport",
    "sendRemoteRuntimeRequestOnSocket",
    "TerminalStreamOpcode",
    "encodeTerminalStreamFrame",
    "decodeTerminalStreamFrame",
    "encodeTerminalStreamJson",
    "decodeTerminalStreamJson",
    "encodeTerminalStreamText",
    "decodeTerminalStreamText",
)

# A syntactically valid pairing offer for the pinned protocol; the endpoint is
# a closed local port so any connection attempt fails immediately.
PAIRING_OFFER_CODE = "orca://pair?code=" + base64.urlsafe_b64encode(
    json.dumps(
        {
            "v": 2,
            "endpoint": "ws://127.0.0.1:9/refused",
            "deviceToken": "dt_fixture",
            "publicKeyB64": "A" * 43,
        }
    ).encode("utf-8")
).decode("ascii").rstrip("=")


def test_orca_runtime_fixture_is_sanitized_and_versioned():
    raw = FIXTURE.read_text(encoding="utf-8")
    fixture = json.loads(raw)

    assert fixture["fixture_version"] == 1
    assert fixture["sanitized"] is True
    assert fixture["orca"]["version"] == "1.4.188"
    assert "terminal.multiplex.v1" in fixture["orca"]["required_capabilities"]
    assert fixture["terminal_stream"]["initial_opcodes"][-1] == "SnapshotEnd"

    forbidden = (
        "/Users/",
        "deviceToken",
        "authToken",
        "secretKey",
        "orca://pair",
        "TAX_ORCA_PAIRING_CODE=",
    )
    assert not any(value in raw for value in forbidden)


def test_orca_runtime_probe_is_executable_and_never_accepts_pairing_code_argument():
    source = PROBE.read_text(encoding="utf-8")

    assert os.access(PROBE, os.X_OK)
    assert "--pairing-code-file" in source
    assert "TAX_ORCA_PAIRING_CODE" in source
    assert "'--pairing-code'" not in source
    assert "terminal.multiplex" in source
    assert "TerminalStreamOpcode" in source


def test_bundled_transport_matches_manifest_checksum_and_includes_licenses():
    manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
    artifact = TRANSPORT.read_bytes()

    assert manifest["artifact"]["sha256"] == hashlib.sha256(artifact).hexdigest()
    assert manifest["artifact"]["byteLength"] == len(artifact)
    assert manifest["licenses"]["path"].endswith("orca-transport-LICENSES.txt")
    assert TRANSPORT_LICENSES.is_file()
    assert "--- Orca (MIT) ---" in TRANSPORT_LICENSES.read_text(encoding="utf-8")
    assert "--- tweetnacl 1.0.3" in TRANSPORT_LICENSES.read_text(encoding="utf-8")


def test_bundled_transport_loads_standalone_and_exports_bridge_surface(tmp_path):
    # Load the artifact from a copied tree with no installed Orca, no
    # node_modules, and a scrubbed environment (no NODE_PATH or NODE_OPTIONS).
    sandbox = tmp_path / "resources"
    sandbox.mkdir()
    artifact = sandbox / "orca-transport.cjs"
    artifact.write_bytes(TRANSPORT.read_bytes())
    script = (
        "const t = require(process.argv[1]);\n"
        "const missing = process.argv.slice(2).filter(k => t[k] === undefined);\n"
        "if (missing.length) { console.error('missing: ' + missing.join(',')); process.exit(1); }\n"
        "const frame = t.encodeTerminalStreamFrame({ opcode: t.TerminalStreamOpcode.Output, streamId: 1, seq: 0, payload: t.encodeTerminalStreamText('\\x1b[31m\u043f\u0440\u0438\u0432\\u0500\\x07') });\n"
        "const decoded = t.decodeTerminalStreamFrame(frame);\n"
        "const text = t.decodeTerminalStreamText(decoded.payload);\n"
        "if (text !== '\\x1b[31m\u043f\u0440\u0438\u0432\\u0500\\x07') { console.error('roundtrip mismatch'); process.exit(1); }\n"
        "console.log('ok');\n"
    )
    env = {k: v for k, v in os.environ.items() if k not in {"NODE_PATH", "NODE_OPTIONS"}}
    result = subprocess.run(
        ["node", "-e", script, str(artifact), *TRANSPORT_SURFACE],
        capture_output=True,
        text=True,
        env=env,
        timeout=30,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "ok"


@pytest.mark.parametrize("script", [BRIDGE, PROBE], ids=["bridge", "probe"])
def test_scripts_validate_pairing_without_installed_orca(tmp_path, script):
    # No Orca.app exists anywhere in this environment: the bundled transport
    # must still load, and an invalid pairing code must fail locally.
    credential = tmp_path / "pairing"
    credential.write_text("invalid", encoding="utf-8")
    credential.chmod(0o600)
    args = ["node", str(script)]
    if script == PROBE:
        args.append("stream")
    args += ["--terminal", "term_fixture", "--pairing-code-file", str(credential)]
    if script == BRIDGE:
        args += ["--columns", "80", "--rows", "24"]
    env = {
        k: v for k, v in os.environ.items()
        if k not in {"ORCA_APP_PATH", "ORCA_CLI_COMMAND", "TAX_ORCA_PAIRING_CODE", "NODE_PATH", "NODE_OPTIONS"}
    }
    result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=30)
    output = result.stdout + result.stderr
    assert result.returncode != 0
    assert "invalid Orca pairing code" in output
    # The standalone transport loaded; neither script degraded to a preview.
    assert "unavailable" not in output
    assert "read-only" not in output


@pytest.mark.parametrize("script", [BRIDGE, PROBE], ids=["bridge", "probe"])
def test_missing_bundled_transport_is_a_structured_error(tmp_path, script):
    # The bridge resolves the artifact relative to itself, the probe relative
    # to the repository layout; copy each into a tree without the artifact.
    if script == BRIDGE:
        home = tmp_path / "resources"
        home.mkdir()
        copy = home / "orca-runtime-terminal-bridge.cjs"
    else:
        (tmp_path / "scripts").mkdir()
        (tmp_path / "src" / "tax" / "resources").mkdir(parents=True)
        copy = tmp_path / "scripts" / "orca-runtime-probe.cjs"
    copy.write_bytes(script.read_bytes())
    credential = tmp_path / "pairing"
    credential.write_text("whatever", encoding="utf-8")
    credential.chmod(0o600)
    args = ["node", str(copy)]
    if script == PROBE:
        args.append("stream")
    args += ["--terminal", "term_fixture", "--pairing-code-file", str(credential)]
    if script == BRIDGE:
        args += ["--columns", "80", "--rows", "24"]
    env = {
        k: v for k, v in os.environ.items()
        if k not in {"ORCA_APP_PATH", "ORCA_CLI_COMMAND", "TAX_ORCA_PAIRING_CODE", "NODE_PATH", "NODE_OPTIONS"}
    }
    result = subprocess.run(args, capture_output=True, text=True, timeout=30, cwd=tmp_path, env=env)
    output = result.stdout + result.stderr
    assert result.returncode != 0
    assert "orca-transport.cjs" in output
    assert "unavailable" in output
    # No text preview or CLI fallback: the failure is explicit and structured.
    assert "read-only" not in output
    assert "snapshot" not in output


@pytest.mark.parametrize("script", [BRIDGE, PROBE], ids=["bridge", "probe"])
def test_no_orca_cli_is_spawned_on_connection_errors(tmp_path, script):
    # A well-formed pairing offer pointing at a refused endpoint exercises the
    # real connection path. A fake `orca` executable records any CLI spawn;
    # terminal subscriptions must never touch it.
    stub = tmp_path / "bin"
    stub.mkdir()
    marker = tmp_path / "cli-invoked.marker"
    (stub / "orca").write_text(
        f"#!/bin/sh\necho \"$@\" >> '{marker}'\nexit 3\n",
        encoding="utf-8",
    )
    (stub / "orca").chmod(0o755)
    credential = tmp_path / "pairing"
    credential.write_text(PAIRING_OFFER_CODE, encoding="utf-8")
    credential.chmod(0o600)
    args = ["node", str(script)]
    if script == PROBE:
        args.append("stream")
    args += ["--terminal", "term_fixture", "--pairing-code-file", str(credential)]
    if script == BRIDGE:
        args += ["--columns", "80", "--rows", "24"]
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in {"ORCA_APP_PATH", "ORCA_CLI_COMMAND", "TAX_ORCA_PAIRING_CODE", "NODE_PATH", "NODE_OPTIONS"}
    }
    env["PATH"] = f"{stub}{os.pathsep}{env.get('PATH', '')}"
    result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=30)
    output = result.stdout + result.stderr
    assert result.returncode != 0
    assert "Could not connect" in output or "unavailable" in output
    assert not marker.exists()


def test_bridge_stream_contract_is_binary_mobile_and_watchdogged():
    # Structural guard for the streaming contract: mobile client declaration,
    # capability-gated binary acks, resync snapshot requests, watchdogs for
    # subscription readiness and the initial snapshot, and no CLI anywhere.
    source = BRIDGE.read_text(encoding="utf-8")

    assert "type: 'mobile'" in source
    assert "ackOutput: 1" in source and "writeUnavailable: 1" in source
    assert "opcodes.Ack" in source
    assert "opcodes.SnapshotRequest" in source
    assert "opcodes.Input" in source and "opcodes.Resize" in source
    assert "was not confirmed in time" in source
    assert "was not delivered in time" in source
    assert "child_process" not in source
    assert "orca terminal" not in source
    assert "cliFallback" not in source

    probe = PROBE.read_text(encoding="utf-8")
    assert "orca terminal" not in probe
    assert "opcodes.SnapshotRequest" in probe
