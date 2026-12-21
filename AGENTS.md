# Notes for coding agents

Bergr is an iPhone client for herdr-core: SSH to a machine, run `herdr-core connect` there, and speak
its framed JSON-RPC protocol to list, attach to and manage terminals. See `README.md` for what it does
and how to build it.

## Layout

- `bergr/`: the app. SwiftUI for screens; the terminal itself is UIKit (`Screen/TerminalCanvas.swift`
  draws cells, handles touch, keys and pinch). `Terminals/HostSession.swift` owns one machine's
  connection and keeps a live snapshot from `events.subscribe`.
- `HerdrKit/` (Swift package, Swift 6 strict concurrency):
  - `HerdrKit`: protocol client (`HerdrClient` over any `ByteTransport`), models, events, grouping by
    herdr-app spaces, and `DemoCore`, an in-app fake herdr-core behind the same transport (content in
    `DemoScript.swift`)
  - `SSHTransport` (Citadel), `KeyStore` (Secure Enclave keys), `TerminalCore` (libghostty-vt wrapper)
- `vendor/ghostty`: submodule; `just ghostty` builds `HerdrKit/Frameworks/ghostty-vt.xcframework`
  (not checked in). Its C headers are the reference for the terminal API.

## Commands

`just build` (compiles for a device), `just test` (HerdrKit tests), `just sim`, `just phone [name]`,
`just screenshots`, `just video` (simulator), `just video-device` (the unfolded Duo, over Wi-Fi),
`just archive [true]`. Simulator and device work needs to run outside the sandbox.
App tests: `xcodebuild … -only-testing:bergrTests test` (unit) or `-only-testing:bergrUITests test`
(UI) on a simulator.

## Conventions and pitfalls

- **Two apps.** Debug builds are "Bergr Dev" (`com.pavelzw.bergr.dev`, amber icon), Release is
  "Bergr" (`com.pavelzw.bergr`). They differ through project-level `BERGR_*_SUFFIX` settings.
- **Signing**: `DEVELOPMENT_TEAM` and `BERGR_BUNDLE_ID_PREFIX` are set once, at project level (not
  per target). The justfile and `scripts/screenshots.sh` pass `BERGR_TEAM` / `BERGR_BUNDLE_ID_PREFIX`
  from the environment over them, so others build with their own team without editing tracked files.
  (The new project format has no way to reference an `.xcconfig`, as far as we know.)
- **CI** (`.github/workflows/ci.yml`): HerdrKit tests (without `KeyStoreTests`, which need the data
  protection keychain) and an unsigned device build, on a macOS runner with Xcode 27.
- **The project file** is `bergr.xcodeproj/project.xcproj` (a JSON-like format, not `project.pbxproj`).
  Per-configuration keys (`KEY[config=Debug]`) only work in the project-level `build-settings`, not in
  a target's. `bergr/` is a synchronized folder: new files there are in the target automatically.
- **Version every published batch.** Before pushing a new set of commits to a remote branch
  or distributing a new build (including local Mac/phone installs and TestFlight), increment `MARKETING_VERSION` in
  every target. Use the next patch version by default (for example `0.3.0` → `0.3.1`); an explicit
  version requested by the user takes precedence. Bump once for the batch: its commit push, Mac and
  phone installs, and TestFlight upload all share that version. Bookkeeping commits for the same
  batch, including the post-upload build-number update, do not trigger another version bump.
- **Build numbers**: `CURRENT_PROJECT_VERSION`, 1, 2, 3… per `MARKETING_VERSION`. Reset all targets
  to build 1 when the marketing version changes. A successful `just archive true` raises the next
  build number; commit and push that update as part of the same release batch.
- **TestFlight notes**: every upload gets "What to Test" notes. Write `appstore/testflight/<version>.md`
  (what's new, then what to test; plain language, at most 4000 characters, no private machine or
  person names), then after `just archive true` run
  `node scripts/testflight-notes.mjs <version> <build> appstore/testflight/<version>.md` (it waits for
  processing). Commit the notes file with the release batch.
- **Generated files**: `bergr/Licenses/licenses.json` (`just licenses`, after changing Swift packages,
  bundled fonts or the Ghostty pin; it fails if a package has no license entry),
  `bergr/Settings/themes.json` (`just themes`), the app icons (`just icon` from `assets/logo-*.png`).
- **App looks** (`bergr/Settings/AppLook.swift`): a pair of terminal themes can restyle the whole
  app (gradient background, chat colors, translucent rows, optional alternate icon), with a light and
  a dark style; Miami is the first. To add one: custom entries in `scripts/themes.py` (`BERGR`, with
  their own `ansi`; a light and/or a dark one) and `just themes`; an `AppLook` in `AppLook.all` naming
  those theme ids, with a `LookStyle` for each (`AppLookTests` checks the themes exist and WCAG
  contrast); for an icon, draw it in `scripts/icons.swift`, add `AppIcon-<Name>.appiconset` and list it
  in the bergr target's `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES`. (Miami's arrival is announced once
  to existing users by `LookAnnouncement.swift`, flag `themes.announced`; never in demo or UI-test
  launches, `-bergr.announceLooks YES` forces it.) Views use `@ActiveLook`,
  `.lookBackground()` and `ChatPalette.of(scheme, look:)`, never a theme id.
- **Bundled fonts** live in `bergr/Fonts` and are registered at runtime (`Fonts.mono`); each needs a
  license entry.
- **Terminal colors** come from the selected theme (`TerminalTheme`), set as libghostty-vt's default
  colors and palette. The terminal screen's title bar, keyboard and overlays follow the theme's
  brightness, not the app's appearance; the app appearance is set on the window
  (`Appearance.apply()`), not with `.preferredColorScheme`.
- **Check UI changes visually**, in light and dark, on a narrow phone and the iPhone Duo: run a UI
  test that saves screenshots (`TEST_RUNNER_BERGR_SHOTS=<folder>`) and look at them. Rows carry their
  terminal address as accessibility identifier; the terminal is the element `terminal-screen`.
- **App Store screenshots**: see `.claude/skills/app-store-screenshots`.
- **Videos**: `testVideoTour` (simulator) and `testDeviceVideoTour` (device) are the scripts; they
  skip unless `BERGR_VIDEO` / `BERGR_DEVICE_VIDEO` is set. On a device the app records itself
  (`bergr/Debug/ScreenRecording.swift`, ReplayKit): lower resolution than a screen recording, and
  without the system keyboard. Debug-only launch arguments: `-bergr.demo YES` opens the demo machine,
  `-bergr.record <name>` records into `Documents/<name>.mp4`.
- **Uploads** (`just archive true`) authenticate with an App Store Connect API key: from
  `.appstoreconnect.sops.yaml` (sops-encrypted, not committed: `key_id`, `issuer_id`, `private_key`),
  decrypted into a temporary file for the run; `just archive` stops right away if it can't read it.
  The key needs the Admin role: exporting uses Apple's cloud-managed distribution certificate.
- **`just archive`** puts `/usr/bin` first on `PATH`: Xcode's openrsync fails ("Copy failed") when a
  newer `rsync` from pixi or Homebrew comes first.
- **Push relay** (`relay/`, Cloudflare Worker): protocol v3, spec `docs/push-v3.md`; `relay/src/index.js`
  is the source of truth for what it stores (keep `appstore/privacy-policy.md` and `app-privacy.md` in
  step). Deploy with `npx wrangler deploy` in `relay/`; needs secret `IP_HASH_KEY` and var
  `ALLOWED_BUNDLE_IDS` (else registration answers 503). A protocol change breaks older builds.
- **Debug-only launch arguments**: read `-bergr.*` screenshot/test switches through `debugFlag(_:)`
  (off in Release).
- **Demo content** stays generic (no real product names, people or companies) and keeps lines under
  about 44 columns.
- **Workarounds for herdr-core bugs** say so in a comment (what the core does, the version it was
  seen in), so they can be removed once it's fixed upstream.
- Commit messages: a short imperative subject, then what changed and why.

## Modified-file notices (Apache-2.0 §4b)

A file that came from Hirte and is changed for Bergr carries, at its top (after a shebang or
`swift-tools-version` line): `Modified for Bergr, 2026, from Hirte (Apache-2.0). See the git
history for all changes.` in the file's comment syntax. Add it when first changing such a file.
Files Bergr added need no notice.
