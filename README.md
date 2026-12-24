# Bloodmoon

Bloodmoon is an experimental Apple Silicon client for [Sunshine](https://github.com/SunshineStream/Sunshine).
It pairs from the terminal and plays a 1920 × 1080 H.264 stream in a resizable macOS window.
It requests 60 fps at 20 Mbps. Actual frame rate depends on the host, network and display.

Phase 1 is video-only. Audio stays on the host. Bloodmoon has no keyboard, mouse or
controller forwarding UI. The Moonlight core sends a small mouse movement when a
connection starts to wake the host display.

## Build and verify

Use macOS 15 or newer, the macOS SDK and Apple Clang. Put the arm64
[Blood 0.0.22](https://github.com/anomalyco/blood/releases/tag/v0.0.22) compiler on
your PATH, keeping its adjacent standard library. Install CMake, OpenSSL 3 and
a libcurl build with the OpenSSL backend. The macOS system curl uses a different
TLS backend.

```sh
brew install cmake openssl@3 curl
git clone --recurse-submodules https://github.com/Gabyriv/bloodmoon.git
cd bloodmoon
./probe.sh
```

For an existing checkout, first run `git submodule update --init --recursive`.
The script takes optional `BLOOD` and `CMAKE` executable paths and `CURL_ROOT_DIR`
and `OPENSSL_ROOT_DIR` installation prefixes. Build on the Mac where you plan to run
the client. The binary dynamically links the selected curl and OpenSSL libraries.

The build runs Blood checks, lint, unit tests and an offline hardware probe.
The probe sends a fragmented keyframe through the same callback and H.264 parser
as a stream. VideoToolbox decodes it in hardware, then Metal reads back all 4,096
luma samples for comparison with a known pattern. Repeat it with `.build/bloodmoon probe`
or run the executable with no arguments.

## Pair and play

Replace `studio.local` with your host's DNS name or IPv4 address. For a custom
Sunshine base port, use the same `HOST:PORT` in every command. The default is 47989.

```sh
.build/bloodmoon pair studio.local
```

Open Sunshine's PIN page on your host, select the **Bloodmoon** request, and enter
the four digits printed by the client. Once paired, list apps and start a stream.

```sh
.build/bloodmoon list studio.local
.build/bloodmoon stream studio.local Desktop
```

- Omit the app to select Desktop, or supply an exact name in quotes or its numeric ID.
- `stream` launches the app on an idle host or resumes that same app. If a different app is
  active, the client refuses to switch. End it in Sunshine yourself if desired.
- `resume` only connects to an already-running app. It never launches one.
- Add `--seconds 15` to either playback command for a timed run starting when the
  first frame is ready. For example, `.build/bloodmoon resume studio.local Desktop --seconds 15`.
- Press Escape, close the window, or use Ctrl-C to disconnect. The client never
  sends a quit request for the host app. The window title and terminal summary
  report the rate of frame submissions to the renderer. Physical display timing can differ.

When playback ends, compare the number of frames delivered by Moonlight, decoded
by VideoToolbox and submitted to the renderer. Gaps in the delivered sequence can
include frames skipped during loss recovery. A static desktop may produce fewer
than 60 frames per second. Use moving content when checking sustained playback.

## Pairing state and troubleshooting

Bloodmoon uses its own client identity for each host and port. It supports
Sunshine's default self-signed server certificates and pins the server public key
during pairing. It does not read existing Moonlight pairing data.

Client private keys are stored unencrypted in owner-only files (0600) under
`~/Library/Application Support/Bloodmoon` (0700). Keep these files private.
Set `BLOODMOON_STATE_DIR` to use a separate private directory. If a host is
reinstalled or pairing is revoked, verify the host first, move its old
`HOST-PORT.plist` to a private backup, then pair again. A changed key blocks
the connection. Bloodmoon will not overwrite an existing record.

Set `BLOODMOON_VERBOSE=1` for Moonlight diagnostics on stderr. Avoid publishing raw
logs. Run `python3 tests/host.py` after building to test the CLI with temporary
certificates, local HTTP and mutual TLS endpoints. It uses Python 3 and the
`openssl` CLI. No Sunshine host is needed for these tests.

## Playback path

[Blood](https://github.com/anomalyco/blood) handles commands and converts complete
Annex B access units into length-prefixed slices. The pinned
[Moonlight core](https://github.com/moonlight-stream/moonlight-common-c) handles
pairing and the streaming protocol with its matching ENet and nanors revisions.
The native bridge uses libcurl for the host API, VideoToolbox for hardware decode
and an AVFoundation sample buffer layer in AppKit for presentation. Live playback
avoids the probe's synchronous GPU readback.
