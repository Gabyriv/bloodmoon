# Build a standalone Bloodmoon disk image

The release build targets Apple Silicon and macOS 15. It bundles OpenSSL,
curl, Opus and dav1d from checksummed source archives. Homebrew libraries
can target the build Mac’s newer operating system, so the development app
from `probe.sh` stays separate.

## Build locally

Use an Apple Silicon Mac with a logged-in graphical session, an unlocked
login Keychain, Xcode or its command line tools, Python 3.9 or newer and the
complete arm64 [Blood 0.0.22 toolchain](https://github.com/anomalyco/blood/releases/tag/v0.0.22).
Keep the standard library and license files beside the compiler. Put `blood`
on your PATH or set `BLOOD` to the executable. `CMAKE` can also specify an
executable path. The build tools are only needed on the build Mac.

```sh
brew install cmake meson ninja openssl@3
git submodule update --init --recursive
./release.sh
cd .build/distribution
shasum -a 256 -c Bloodmoon-0.4.0-arm64-local.dmg.sha256
```

The `-local.dmg` contains an ad hoc signed app for local testing. Open it,
drag Bloodmoon into Applications, eject the image and launch the copy.
The app runs without a compiler, Homebrew or a terminal. This command
creates no GitHub release and submits nothing to Apple.

When you open an existing pairing with a new local build, macOS may ask
whether Bloodmoon can read the saved Keychain item. Check that the request
is from the copy you just launched. The connection waits for your choice.

[The dependency script](../scripts/release-deps.sh) verifies the SHA-256
of every archive in `.build/downloads` on each run. Remove a failed archive
from the cache to fetch it again. The build runs the native and Blood checks,
hardware probe and loopback host tests in a temporary staging directory.
The host tests create and delete temporary Keychain items.

[The bundle check](../scripts/bundle.py) validates the architecture and
deployment target of the executable and each bundled library. It rejects
unexpected libraries and runtime search paths. Dependency notices are in
`Bloodmoon.app/Contents/Resources/Licenses`. The script signs the libraries
first, then the app. It verifies the image, mounts it read-only and runs
the enclosed hardware probe with the staging libraries moved aside.

## Developer ID and notarization

For distribution, use a **Developer ID Application** identity with its private
key in the build Mac’s Keychain. The exact identity name comes from
`security find-identity -v -p codesigning`. Signing enables the hardened
runtime and requests secure timestamps. With only `--sign` the result is a
`-signed.dmg` without notarization.

```sh
./release.sh --sign "Developer ID Application: Example Company (TEAMID)"
```

For an authorized submission, install Xcode and configure a
[notarytool Keychain profile](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
Pass the profile name, keeping credentials outside the repository and
command line. **This command uploads the app and disk image to Apple.**

```sh
./release.sh --sign "Developer ID Application: Example Company (TEAMID)" \
  --notarize bloodmoon-notary
```

The script waits for acceptance, staples and validates the app ticket,
then creates and signs the DMG. It submits the signed DMG, staples its
ticket and checks Gatekeeper assessments. A successful run writes
`Bloodmoon-0.4.0-arm64.dmg` and its SHA-256 file under `.build/distribution`.
Publishing these files is a separate step.

## Check the installed app

Test on a second Mac running the minimum supported system before distributing.
Open the copied app with the disk image ejected. Pair with a test computer,
change its options and reopen Bloodmoon to confirm that the settings return.
Try **⌘S** while playing, interrupt the test connection and check that
recovery resumes the original app without recapturing input. Close the
window and confirm it stays closed. Use **Forget Host** to clean up.

For a sustained test on a paired computer already running Desktop, use
moving content and a 120 Hz display. This command makes a single attempt.

```sh
/Applications/Bloodmoon.app/Contents/MacOS/Bloodmoon resume studio.local Desktop \
  --resolution 4k --fps 120 --stats --view-only --mute --seconds 60
```

Repeat with `--resolution 1080p --fps 120 --bandwidth 10 --upscale` in place of
`--resolution 4k --fps 120` to test local 4K output from a constrained stream.
Add `--sharpen` for a separate SDR run. Check that the title still reports
4K MetalFX and sharpening at the end of playback.
Check both requests against the [measurement guide](streaming.md).

Record the received dimensions, codec, frame gaps, decoded and submitted
counts, burst frames, drops, mean decode time and display wait. A hardware
replay checks the Mac playback path alone. Live results also depend on host
capture, encoding and the network. See the
[measurement notes](architecture.md#checking-a-migration).
