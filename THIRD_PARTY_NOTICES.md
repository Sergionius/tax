# Third-Party Notices

TAX is licensed under the MIT license (see `LICENSE`). This file covers bundled
third-party material, including the compiled Orca transport shipped inside the
Python package.

## App Icon

The TAX App Icon (`ios/tax/tax/Assets.xcassets/AppIcon.appiconset/AppIcon.png`)
is an original work created for this project. The project owner has confirmed
the right to distribute it under the project license.

## Fonts

Two typeface families are bundled in the iOS app. Each is distributed under the
SIL Open Font License, Version 1.1, and the complete license text is kept next
to the font files:

- **JetBrains Mono** (`JetBrainsMono-Regular.ttf`, `JetBrainsMono-Medium.ttf`)
  — Copyright 2020 The JetBrains Mono Project Authors
  (<https://github.com/JetBrains/JetBrainsMono>). License:
  `ios/tax/tax/Resources/Fonts/JetBrainsMono-OFL.txt`.
- **Space Grotesk** (`SpaceGrotesk-Regular.ttf`, `SpaceGrotesk-Medium.ttf`,
  `SpaceGrotesk-SemiBold.ttf`) — Copyright 2020 The Space Grotesk Project
  Authors (<https://github.com/floriankarsten/space-grotesk>). License:
  `ios/tax/tax/Resources/Fonts/SpaceGrotesk-OFL.txt`.

## SwiftTerm

The iOS app uses [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)
version **1.20.0** (pinned as an exact-version Swift Package Manager
dependency, not vendored) as the terminal renderer. SwiftTerm is licensed
under the MIT license with the following copyright notice:

```text
Copyright (c) 2019-2026 Miguel de Icaza (https://github.com/migueldeicaza)
Copyright (c) 2017-2019, The xterm.js authors (https://github.com/xtermjs/xterm.js)
Copyright (c) 2014-2016, SourceLair Private Company (https://www.sourcelair.com)
Copyright (c) 2012-2013, Christopher Jeffrey (https://github.com/chjj/)
```

```text
Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be included
in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

## Bundled Orca transport

TAX ships a compiled subset of the [Orca](https://github.com/stablyai/orca)
source code as `src/tax/resources/orca-transport.cjs`. It is built exclusively
by `tools/orca-transport` from the pinned upstream sources: release **1.4.310**,
commit `595676ff386d0cff5b47839ee01415d6c3bdf858`, whose GitHub archive is
checksum-verified before every build (see
`tools/orca-transport/README.md` for the rebuild procedure and the manifest
`src/tax/resources/orca-transport-manifest.json` for recorded checksums). Orca
is licensed under the MIT license with the following notice; the complete
upstream license text is kept in
`src/tax/resources/orca-transport-LICENSES.txt`:

```text
Copyright (c) 2026 Lovecast Inc.
```

The artifact additionally bundles the JavaScript libraries the pinned Orca
modules import at runtime, at exact pinned versions recorded in the manifest:
`tweetnacl` 1.0.3 (Unlicense), `ws` 8.23.1 (MIT), and `zod` 4.6.7 (MIT).
Their full license texts are also collected in
`src/tax/resources/orca-transport-LICENSES.txt`.

## Orca integration

TAX integrates with the user's locally installed Orca app through TAX-owned
code: `src/tax/orca_runtime.py` (Mac-side adapter),
`src/tax/resources/orca-runtime-terminal-bridge.cjs` (terminal bridge), and the
bundled transport artifact described above. No other Orca source code, modules,
or assets are bundled with, extracted into, or redistributed by TAX, and TAX
never executes Orca's own build or install scripts. See
`docs/orca-runtime-compatibility.md` for the compatibility contract.
