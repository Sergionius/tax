# Orca transport rebuild tooling

This directory rebuilds the standalone Orca terminal transport that TAX ships
inside its Python package:

- `src/tax/resources/orca-transport.cjs` — self-contained CommonJS artifact;
- `src/tax/resources/orca-transport-manifest.json` — recorded provenance and checksums;
- `src/tax/resources/orca-transport-LICENSES.txt` — collected license texts.

TAX users never need anything from this directory: the artifact is committed
to the repository, packaged into the wheel, and loads on a plain Node.js 24
runtime without `NODE_PATH`, external `node_modules`, installed Orca, Bun,
TypeScript, or npm. A normal pip/pipx install uses the Python dependencies
declared by TAX and the Node.js 24 runtime to launch the bridge; it does not
install npm packages, download Orca sources, or run this build. Only TAX
developers updating the pinned transport use this tool and its build-time npm
dependencies.

## What is bundled

The artifact contains the minimal export surface from `entry.ts` plus the
transitive runtime closure of four pinned Orca modules:

- `shared/remote-runtime/pairing/pairing.ts` (pairing-code parsing / connection inputs)
- `shared/remote-runtime/requests/remote-runtime-subscription-transport.ts` (streaming subscriptions)
- `shared/remote-runtime/requests/remote-runtime-request-socket.ts` (single probe requests)
- `shared/terminal/stream/terminal-stream-protocol.ts` (terminal frame codec)

and the JavaScript packages those modules import at runtime, bundled inline at
exact pinned versions (`tweetnacl`, `ws`, `zod`). Everything else Orca ships —
UI dependencies, renderer code, CLI — is not pulled in, and the build audit
fails if any unexpected package appears in the bundle.

## Pinned provenance

| | |
|---|---|
| Upstream | https://github.com/stablyai/orca |
| Release | 1.4.310 |
| Source commit | `595676ff386d0cff5b47839ee01415d6c3bdf858` |
| Source archive | the commit tarball on GitHub (URL in `build.mjs` and the manifest) |
| Source archive sha256 | recorded in `build.mjs`, verified on every build |
| Upstream license | MIT — full text in `orca-transport-LICENSES.txt` |
| Bundler | esbuild `0.28.2` (exact pin in `package.json` / `package-lock.json`) |

The build never executes Orca's own build, install, or setup scripts: the
pinned archive is only checksum-verified, partially extracted (`src` subtree
and `LICENSE`), and passed through esbuild.

## Rebuilding

```bash
cd tools/orca-transport
npm install     # once; needs network, creates package-lock.json-pinned node_modules
npm run build   # needs network only if .source/ has no verified archive yet
```

The dependencies in `package.json` and `package-lock.json` are developer-only
build inputs, not dependencies of the installed TAX package. The pinned Orca
source archive, its checksum, the import closure, dependency versions, output
artifact checksum, and bundled license notices are reviewed and committed as
one update. The manifest checksum is checked by tests and by the installed-wheel
CI smoke test.

Every `npm run build`:

1. verifies the installed dependency versions against the exact pins;
2. downloads the pinned source archive unless a checksum-matching copy is
   already cached under `.source/`, and verifies its sha256 before use;
3. bundles `entry.ts` into `src/tax/resources/orca-transport.cjs`;
4. audits the artifact: only Node.js builtins (plus `ws`'s guarded optional
   accelerators) remain as runtime requires, no absolute local paths, no
   source maps, no unexpected packages, and a smoke load from an empty
   environment outside the repository;
5. writes the manifest and the license texts;
6. rebuilds once more and fails unless the artifact is byte-identical, so
   reproducibility is continuously verified.

Commit the regenerated artifact, manifest, and license files together with any
tooling change. `.source/` and `node_modules/` are gitignored.

## Updating the pinned Orca version

1. Choose the target release and note its release commit; review the upstream source changes and the exact runtime import/dependency closure.
2. Update `ORCA_VERSION`, `ORCA_COMMIT`, and `ORCA_SOURCE_ARCHIVE_SHA256` in
   `build.mjs` (hash of the GitHub commit tarball), plus the import paths in
   `entry.ts` and the dependency pins if Orca's own dependency versions moved.
3. Run `npm run build`; review the artifact diff for unexpected code, dependency changes, license notices, and the regenerated checksum manifest.
4. Re-run the compatibility smoke checks in `docs/orca-runtime-compatibility.md` and the package tests that verify the wheel and sdist.
5. Commit the artifact, manifest, licenses, and tooling updates together.
