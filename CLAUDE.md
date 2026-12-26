# ShotShelf: notes for working on it

A macOS 26+ menu bar app (Swift package, SwiftUI + AppKit) for recent screenshots. Read README.md
first for what it does. This file covers how to work on it.

## Layout

- `ShotShelfApp.swift`: entry point, `Prefs` keys, and all debug/build flags.
- `StatusController.swift`: the menu bar item and every window (shelf panel, search panel, capture
  bar). Built by hand because MenuBarExtra can't be opened from code (the global shortcut needs that).
- `ShelfStore.swift`: all state and actions (scanning, keys, tidy, presets, capture, updates).
- `ShelfView.swift` (shelf, selection footer, welcome, settings, update popover), `AllShotsView.swift`
  (search), `PresetCapture.swift` (capture bar, preset editor, capture overlay), `Markup.swift`
  (markup and redact editor), `FloatingShot.swift` (shots floated on screen), `Updater.swift`,
  `HotKey.swift` (shortcuts, panel sizes, app delegate + Quick Look), `ShotScanner.swift` (folder
  scan, OCR, QR codes, links, smart names), `ShotTools.swift` (private-info detection, duplicate
  fingerprints, combining, subject lifting, gradient backgrounds), `Recording.swift` (screen
  recordings: frames, GIF and trimmed exports, the recording editor), `CapturePopup.swift` (the
  after-capture pop-up and the toast capsule), `EditorWindow.swift` (the markup and recording editors'
  windows, which ask before losing marks), `RegressionTests.swift` (`--selftest-fixes`), `Orb.swift` (the animated gradient orb, the app's
  mark), `ShelfIcon.swift` (menu bar icon and its new-shot animation), `AppIcon.swift`,
  `CacheVault.swift` (seals the text/QR/fingerprint cache with a Keychain key).

## Toolchain quirks (this Mac has only the Command Line Tools)

- `@State` and `#Preview` don't compile (no macro plugin). Keep state in the `ShelfStore`
  ObservableObject. `@AppStorage`, `@FocusState`, `@ObservedObject` and `@Environment` work.
- No screen access for checking UI. Use the debug flags instead. They're compiled into debug builds
  only (`#if DEBUG`), so run them from `swift build` as `.build/debug/ShotShelf <flag>`, never from
  `build/ShotShelf.app` (a release build ignores them):
  - `--render out.png [--size small|medium|large] [--extras]`: the shelf, via ImageRenderer. It can't
    draw glass, blur, scroll views or native buttons (they come out blank or as placeholders).
  - `--render-bar out.png`, `--render-icons out.png`: the capture bar, the sweep and the icons.
  - `--selftest`: opens the real panels on screen and prints window frames, the editor morph, search
    and Quick Look. If the user clicks elsewhere during it, the shelf closes (by design) and later
    checks read wrong; just re-run.
  - `--dump`: lists screenshots and tests OCR and link detection.
  - `--render-markup in.png out.png`: one of each mark drawn on a shot, as Save Copy would save it.
  - `--render-orb out.png`: the gradient orb frozen at four moments, and at the sizes the app uses.
  - `--private shot.png`, `--fingerprints`: what Redact Private Info finds, and how alike shots look
    (duplicates are under `ShotTools.duplicateDistance`).
  - `--selftest-actions --folder <dir>`: trash and undo, selection, links and QR codes, a floating shot
    and the markup editor, on sample shots (it moves them to the Trash and back, so never point it at
    real ones). `--folder` works with the other flags too. Builds run from `.build` keep their settings
    apart from the installed app's, and `--folder` keeps the text index beside the samples (plain
    JSON). Without `--folder`, debug builds keep the text index in memory only: the real one is
    sealed with a Keychain key that only the certificate-signed app can read without a prompt.
  - `--selftest-fixes --folder <dir>`: one check per bug fixed so far (undo, auto-tidy, unsaved markup,
    failed copies and renames, floating shots, Finder renames, the badge, the timer, VoiceOver names, the
    spacing between the menu bar, shelf and capture bar). It
    makes and removes its own files, uses its own clipboard, and exits 1 on a failure. Add a check there
    with each bug fix, and run it before every commit. The self-tests share the screen and the debug
    settings, so run them one at a time.
- Glass windows: borderless `ShelfPanel`s with `NSGlassEffectView`s inside
  `NSGlassEffectContainerView`s, no window shadow, `ignoresMouseEvents = false` and a 1% backing so
  clicks don't fall through on macOS 26.

## Build, install, release

- `./build.sh --install` builds, signs and installs to /Applications. Bump `VERSION` for releases.
- Builds are signed with the **"ShotShelf Code Signing"** certificate in the maintainer's login
  Keychain (self-signed, shows as not trusted, that's fine). A stable identity keeps Screen
  Recording and Desktop permissions across updates; ad-hoc signing loses them on every update.
  Both are signed with the hardened runtime (`--options runtime`), so no other program can load code
  into ShotShelf to use those permissions; `release.sh` refuses to publish a build without it.
- `./release.sh` (needs a clean tree) builds universal, signs the zip with the **"ShotShelf update
  signing key 2"** (Ed25519, in the Keychain; the public half is in `Updater.swift`), uploads zip + `.sig`
  and creates the GitHub release (`--handover` when the key changes; see the
  comments in `release.sh`). Afterwards: prepend a "New in x.y.z" paragraph to the notes with
  `gh release edit`, download the release back, verify the signature, `codesign --verify`, and run
  `--test-update https://api.github.com/repos/alimicious/shotshelf/releases/latest <dir>` from the
  previous published version to confirm in-app updates still work.
- Never print, copy into the repo, or commit either private key or the certificate's key.

## Privacy (the repo and releases are public)

Before every commit and release, scan the diff and the downloaded release for the maintainer's
username, home-folder paths, email, project folder names and secrets. Commits use the GitHub noreply
author configured in this repo. Debug symbols are stripped in `build.sh` because they embed absolute
source paths.

## Working with the maintainer

- Hands-on and visual; wants Apple-level polish and Liquid Glass consistency.
- Builds, installs and pushes are expected after each change; only publish a release when asked
  ("bump to x.y.z and publish"). Commit messages end with a Co-Authored-By line.
