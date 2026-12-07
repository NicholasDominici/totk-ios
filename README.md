# Tears of the Kingdom for iPad and iPhone

[![Source regressions](https://github.com/NicholasDominici/totk-ios/actions/workflows/tests.yml/badge.svg)](https://github.com/NicholasDominici/totk-ios/actions/workflows/tests.yml)

An experimental native Apple silicon port of **The Legend of Zelda: Tears of the Kingdom**, with full-screen display profiles, DualSense feedback, gyro aiming and optional background iCloud saves.

The game's ARM64 code runs directly on the device. A small host implements the Switch services it uses, and its NVN graphics are translated to Metal. No JIT or jailbreak is needed. Build your personal app on a Mac using your own game dump, keys and system fonts.

## What works

- **Save States**: frosted-glass bottom dock over the live game (anchored to the top display in iPhone Duo DS Mode; tap a slot to load, tap `+` to save, hold or press `Y` to overwrite/delete, tap the live game above to dismiss), with `Slot N` pills, gliding cyan-white focus ring, full gamepad navigation (`ZL + ZR + Minus` toggles the dock while locking gameplay input, D-pad / Left Stick focuses cards, `A` loads or saves, `X` quick-saves, `Y` or hold `A` opens Overwrite/Delete, `B` dismisses), a Siri-style liquid-refraction GPU load ripple, and cold-boot + in-session restore capturing ARM64 guest threads, LZ4-compressed resident guest memory, guest clock, Metal render-target/GPU-writable VRAM textures, and APFS `clonefile` save snapshots; accessible via in-game Settings (`Save States`) on iOS/iPadOS/Duo, the `States` menu (`⌘⇧L`) on macOS, or `ZL + ZR + Minus` on any controller.
- iPad: full-screen 4:3, starting at **1920 × 1440**.
- iPhone: a **1920 × 1080** canvas fitted to the 239:110 display profile.
- The iPad/Duo build follows landscape scene changes from 1:1 through 16:9 with paired camera, viewport and proportionate HUD updates. Unsupported layouts or scene shapes use a verified 4:3 fit. The wide-phone build keeps its separate 239:110 preparation. See [live geometry and evidence limits](docs/live-display.md).
- On an iPhone Duo half folded like a laptop, or in a portrait scene, the picture sits above the fold and the touch controls below it. Landscape keeps the controls over the picture.
- Touch controls and physical gamepads. DualSense adds separate handle haptics, motion aiming, light shield resistance and a bow curve that increases through the trigger pull.
- Contextual hits, landings, conversations, weapon charge, swimming, climbing and skydive textures. Exact audio-derived identities and envelopes are generated locally from the game.
- Optional CloudKit save handoff between your devices. Routine sync runs in the background after committed saves. Actual conflicting saves require a choice so progress is preserved.
- A top-left FPS counter: tap to hide it, then tap the same corner to show it again.

The source derives from [MacNativeGames](https://github.com/ly05010419/MacNativeGames), pinned at `15b1afd6255ec777ebceee0c62d33ab90861b07e`. The customized base-1.0.0 iPad build was played with a DualSense and accepted by its tester. The iPhone display and two-way save handoff were also tested in earlier local builds. That is scoped device evidence, not whole-game or sustained frame-rate certification. See [validation](docs/validation.md) and [the accepted build-23 release scope](docs/release-readiness23.md).

## Installing

1. **Install the tools on your Mac.** Install full Xcode, open it once, and install the Metal toolchain under Xcode's Components settings. Install Homebrew if needed, then run:

   ```sh
   brew install python@3.14 opus libvpx xcodegen cmake ninja
   ```

   Install the **.NET 10 SDK for macOS Arm64** from [Microsoft](https://dotnet.microsoft.com/en-us/download/dotnet/10.0). It is needed to build the shader translator, not to play.

2. **Get the source and prepare your files.** Put your base-1.0.0 NSP/XCI, `prod.keys` and unpacked firmware in a private folder. Then run:

   ```sh
   git clone https://github.com/NicholasDominici/totk-ios.git
   cd totk-ios
   ```

3. **Build your personal unsigned IPA.**

   **For SideStore, AltStore, Sideloadly, or LiveContainer (Recommended):** pass `--romfs separate` to build a **slim ZIP32 IPA (~300 MB)** plus a companion `dist/romfs/` folder. SideStore and AltStore reject >4 GiB ZIP64 IPAs (`Failed to read archive`), and Sideloadly frequently drops USB transfers on a 16 GiB IPA — `--romfs separate` avoids both completely:

   ```sh
   python3.14 tools/ios_build.py "/path/to/TOTK.nsp" \
     --keys "/path/to/prod.keys" --firmware "/path/to/firmware" \
     --display ipad --romfs separate --out "dist/Tears of the Kingdom.ipa"
   ```

   Use `--display duo` (equivalent to `ipad`) for the live narrow/foldable profile, or `--display iphone` for a conventional wide iPhone. Omit `--romfs separate` only if you want a single all-in-one `.app` for direct Xcode USB install (`--out "dist/Tears of the Kingdom.app"`). Add `--split-romfs` alongside `--romfs separate` if you prefer 2 GiB `romfs.bin.000` chunks. If you have already extracted the six BFTTF fonts, replace `--firmware` with `--shared-fonts "/path/to/shared-fonts"`. XCI dumps with the expected system partition can provide their own fonts.

4. **Sign and install on your iPhone or iPad.**

   - **Option A — SideStore, AltStore, Sideloadly, or LiveContainer (Recommended):**
     `dist/Tears of the Kingdom.ipa` is a standard ZIP32 unsigned IPA (no `_CodeSignature` or `embedded.mobileprovision`), has Files app sharing enabled, and embeds `com.apple.developer.kernel.increased-memory-limit` in the `TOTK` Mach-O executable's ad-hoc signature so sideloading tools preserve it on re-sign:
     1. Install `dist/Tears of the Kingdom.ipa` with **[SideStore](https://sidestore.io/)**, **[AltStore](https://altstore.io/)**, **[Sideloadly](https://sideloadly.io/)**, or **[LiveContainer](https://github.com/LiveContainer/LiveContainer)** (no JIT or jailbreak required).
     2. Copy the companion `dist/romfs` folder (containing `runtime-index.bin` and `romfs.bin`) into **Finder → your iPhone/iPad → Files → Tears of the Kingdom** over USB (or via the iOS **Files** app under **On My iPhone/iPad → Tears of the Kingdom → romfs**). The app automatically excludes `Documents/romfs` from iCloud device backups.
     - **Free Apple ID vs. Paid Apple Developer account:** Free Apple IDs safely stay on local `Documents/save` storage (CloudKit is guarded and never crashes on boot). However, TOTK allocates a ~3.2 GiB memory pool, so a **Paid Apple Developer account** (or sideloader setup preserving **Increased Memory Limit**) is strongly recommended to prevent iOS memory termination.
   - **Option B — Direct Xcode-managed signing & USB install (all-in-one `.app`, fastest on APFS):**
     Connect and unlock the device, enable **Settings → Privacy & Security → Developer Mode**, trust the Mac, and run `xcrun devicectl list devices`. Then run step 3 without `--romfs separate` and add `--bundle-id com.yourname.totk --team YOURTEAMID --device YOUR_DEVICE_UDID --install --out "dist/Tears of the Kingdom.app"`. For iCloud sync, configure your container as described in [the signing guide](docs/signing.md) and also pass `--cloud-container iCloud.com.yourname.totk`.

5. **Open Tears of the Kingdom.** Allow the first shader import to finish, then play. Pair your controller in the device's Bluetooth settings. Tap the on-screen gear for **Gyro**, **Device haptics** and **Also with controller**, then tap **Done** to apply changes. Existing resolution and controller tuning are retained during updates. Keep your chosen bundle ID for future builds and back up `save/` before removing the app.

## What you need

- An Apple silicon Mac on macOS 26 or newer, full Xcode 26 or newer with its Metal toolchain, and Homebrew.
- An iPad with an M-series chip or a compatible recent iPhone, on iPadOS/iOS 26 or newer. The tested iPad is a 13-inch M5 iPad Pro. Other displays can need a different aspect profile.
- Your **base game 1.0.0** (`0100F2C0115B6000`), as an uncompressed **NSP or XCI**, and your own `prod.keys`.
- For NSP input, an unpacked firmware NCA folder or previously extracted shared fonts. The build checks and binds their actual bytes.
- About **65 GiB free** for a fresh build and personal IPA. Direct `.app` output uses less space on APFS. A cold shader build can take a while; progress and private logs remain in `work/`.
- An Apple development account and a profile permitting the increased-memory entitlement. iCloud additionally needs a CloudKit container owned by your Apple team. Account capability availability is checked when signing.

This customized build path supports base **1.0.0**. It rejects other executable/rewrite/RomFS hashes; the filename does not select compatibility. A single known altered, unused `main.npdm` metadata digest is accepted only with the exact expected executable bytes. Its Nintendo signature is invalid and the metadata is not included in the app. [Input verification](docs/inputs.md) explains the boundary.

## Saves and iCloud

Local progress is in `save/` inside the app's Documents folder, available through Files or Finder. Keep the same bundle ID and signing team when updating. Back up that folder before deleting or replacing an app.

Without `--cloud-container`, the game starts with local saves. To enable private CloudKit sync, use your own exact container, such as `iCloud.com.yourname.totk`, and the same container, team, Development environment and Apple account on each device. Containers do not share data across Apple teams. Existing installations must retain their original identities to keep their saves and cloud history.

The sync code checks complete save commits, verifies snapshots, retains backups, and detects concurrent changes. Save and close one device before playing on another. [Signing and iCloud](docs/signing.md) covers setup and recovery.

## Building and contributing

The supported entry point is `tools/ios_build.py`. It imports and verifies the game, rewrites its three modules, regenerates private feedback/display data, builds the shader translator from source, prepares iOS shaders and builds a personal `.app` or `.ipa`. `--prepare-only` stops after verified import and asset preparation. Signing and installation occur only when explicitly requested with the corresponding flags.

The repository contains source, authored patch descriptions, hashes and shader/pipeline identifier metadata. Game programs, audio fingerprints, generated haptic tables, RomFS, compiled shaders, fonts, keys, saves, profiles and personal apps stay outside Git. There is no downloadable game-containing IPA or on-device game importer; this architecture embeds rewritten code in the signed executable.

Run source tests with a Python environment containing `games/totk/requirements.txt`:

```sh
python3.14 -m venv .venv
.venv/bin/python -m pip install -r games/totk/requirements.txt
.venv/bin/python -m unittest discover -s tests -v
python3 tools/test_feedback_policy.py
python3 games/totk/tests/cloud_coordinator/run.py
python3 tools/audit_publication.py --staged --history
```

Read [AGENTS.md](AGENTS.md) or [CLAUDE.md](CLAUDE.md) before automated changes. The [original upstream README](README.upstream.md) and [architecture notes](docs/how-it-works.md) are retained as background; their legacy commands and other game-version claims are not the supported customized build workflow.

## Credits and license

Built on [ly05010419/MacNativeGames](https://github.com/ly05010419/MacNativeGames), [d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile), Ryujinx, SPIRV-Cross, deko3d, bcdec, libopus and libvpx. The display preparation uses [Fruithapje21/TOTK-Ultrawide](https://github.com/Fruithapje21/TOTK-Ultrawide), and dialogue preparation uses [zeldamods/evfl](https://github.com/zeldamods/evfl). See [third-party notices](THIRD_PARTY_NOTICES.md) and the licenses beside each component. Runtime and upstream host code retain MIT; the separately licensed display-preparation tool and TOTK-Ultrawide component are GPL-3.0-only.

Nintendo owns the game and its assets. This independent fan project is not affiliated with Nintendo. Every personal output app contains your game data and must remain private.

Related ports: [Super Mario Odyssey](https://github.com/NicholasDominici/super-mario-odyssey-ios) · [Super Smash Bros. Ultimate](https://github.com/NicholasDominici/super-smash-bros-ultimate-ios) · [Ocarina of Time](https://github.com/NicholasDominici/oot-ios) · [nxnative](https://github.com/NicholasDominici/nxnative)
