#!/usr/bin/env python3
"""Enforce TaxKit's module dependency graph and source import boundaries."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / "ios/TaxKit"
SOURCES = PACKAGE / "Sources"
EXPECTED = {
    "TaxDomain": set(),
    "TaxInfrastructure": {"TaxDomain"},
    "TaxTerminal": {"TaxDomain", "SwiftTerm"},
    "TaxPresentation": {"TaxDomain", "TaxTerminal"},
}
FORBIDDEN_IMPORTS = {
    "TaxDomain": {"SwiftUI", "UIKit", "SwiftTerm", "TaxInfrastructure", "TaxPresentation"},
    "TaxInfrastructure": {"TaxPresentation", "TaxTerminal"},
    "TaxTerminal": {"TaxPresentation", "TaxInfrastructure"},
    "TaxPresentation": {"TaxInfrastructure", "SwiftTerm"},
}


def fail(message: str) -> None:
    print(f"iOS architecture violation: {message}", file=sys.stderr)
    raise SystemExit(1)


def main() -> None:
    try:
        manifest = json.loads(
            subprocess.check_output(
                ["swift", "package", "--package-path", str(PACKAGE), "dump-package"],
                cwd=ROOT,
                text=True,
            )
        )
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        fail(f"unable to inspect Swift package manifest ({error})")

    targets = {target["name"]: target for target in manifest["targets"]}
    for name, allowed in EXPECTED.items():
        target = targets.get(name)
        if target is None:
            fail(f"missing package target {name}")
        dependencies: set[str] = set()
        for dependency in target["dependencies"]:
            if "byName" in dependency:
                dependencies.add(dependency["byName"][0])
            elif "product" in dependency:
                dependencies.add(dependency["product"][0])
        if dependencies != allowed:
            fail(f"{name} dependencies are {sorted(dependencies)}, expected {sorted(allowed)}")

    tests = {"TaxDomainTests", "TaxInfrastructureTests", "TaxTerminalTests", "TaxPresentationTests"}
    if not tests.issubset(targets):
        fail(f"missing package test targets: {sorted(tests - targets.keys())}")

    for module, prohibited in FORBIDDEN_IMPORTS.items():
        for path in sorted((SOURCES / module).rglob("*.swift")):
            for line_number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                stripped = line.strip()
                if stripped.startswith("import ") or stripped.startswith("@testable import "):
                    imported = stripped.removeprefix("@testable ").removeprefix("import ").split()[0]
                    if imported in prohibited:
                        fail(f"{path.relative_to(ROOT)}:{line_number} imports forbidden {imported}")

    swift_files = list(SOURCES.rglob("*.swift")) + list((PACKAGE / "Tests").rglob("*.swift"))
    swiftterm_sources = [
        path.relative_to(PACKAGE).as_posix()
        for path in swift_files
        if "import SwiftTerm" in path.read_text(encoding="utf-8")
        and not path.is_relative_to(SOURCES / "TaxTerminal")
        and not path.is_relative_to(PACKAGE / "Tests/TaxTerminalTests")
    ]
    if swiftterm_sources:
        fail(f"SwiftTerm imported outside TaxTerminal: {swiftterm_sources}")

    print("iOS architecture boundaries passed (manifest targets and Swift imports).")


if __name__ == "__main__":
    main()
