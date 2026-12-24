# Bloodmoon

Bloodmoon is an experimental Apple Silicon client for [Sunshine](https://github.com/SunshineStream/Sunshine).
It pairs from the terminal and plays a 1920 × 1080 H.264 stream in a resizable macOS window.
It requests 60 fps at 20 Mbps. Actual frame rate depends on the host, network and display.

Phase 2 adds stereo audio and keyboard, mouse and gamepad input. Playback starts
with control released. Click the video to take control and press **⌘I** to release it.

## Build and verify

Use macOS 15 or newer, the macOS SDK and Apple Clang. Put the arm64
[Blood 0.0.22](https://github.com/anomalyco/blood/releases/tag/v0.0.22) compiler on
your PATH, keeping its adjacent standard library. Install CMake, Opus, OpenSSL 3 and
a libcurl build with the OpenSSL backend. The macOS system curl uses a different
TLS backend.

```sh
brew install cmake opus openssl@3 curl
git clone --recurse-submodules https://github.com/Gabyriv/bloodmoon.git
cd bloodmoon
./probe.sh
```

For an existing checkout, first run `git submodule update --init --recursive`.
The script takes optional `BLOOD` and `CMAKE` executable paths and `CURL_ROOT_DIR`,
`OPUS_ROOT_DIR` and `OPENSSL_ROOT_DIR` installation prefixes. Build on the Mac where
you plan to run the client. The binary dynamically links curl, Opus and OpenSSL.

The build runs Blood checks, lint, unit tests and an offline hardware probe.
It exercises Opus with an in-memory audio device and checks input delivery with
a hidden window, controller snapshots and local substitutes for Moonlight sends.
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
- Add `--view-only` to disable user input or `--mute` to keep sound on the host.
  These options work in either order after the app name. For example, use
  `.build/bloodmoon resume studio.local Desktop --view-only --mute --seconds 15`.
- Press **⌘W**, close the window or use Ctrl-C in the terminal to disconnect. The client never
  sends a quit request for the host app. The window title and terminal summary
  report the rate of frame submissions to the renderer. Physical display timing can differ.

When playback ends, compare the number of frames delivered by Moonlight, decoded
by VideoToolbox and submitted to the renderer. Gaps in the delivered sequence can
include frames skipped during loss recovery. A static desktop may produce fewer
than 60 frames per second. Use moving content when checking sustained playback.

## Audio and controls

Bloodmoon requests stereo audio on the Mac and asks Sunshine to mute local
playback on the host. It uses the Mac's default output. Use `--mute` to skip
local decoding and request host playback instead. An existing host session may
keep its current routing.

Click inside the focused video to take control. That first click stays local.
Switching apps, minimizing, disconnecting or pressing **⌘I** releases held keys,
mouse buttons and controllers. Click again to take control. The Moonlight core
sends a small wake-up mouse movement on connection, even in view-only mode.

| Control | Behavior |
|---|---|
| Escape | Goes to the host while controlling. Disconnects when control is released. |
| Left Command | Keeps Mac shortcuts local, including **⌘I**, **⌘G**, **⌘W** and **⌘Q**. |
| Right Command | Sends the Windows key. Control, Option and Shift map to Ctrl, Alt and Shift. |
| Mouse or trackpad | Points within the video, with five mouse buttons and two-axis scrolling. |
| **⌘G** | Toggles relative mouse motion for games while controlling. The Mac pointer hides until you toggle back or release control. |
| Extended gamepads | Connect or disconnect while playing. Buttons, D-pad, sticks and analog triggers are forwarded through Apple's GameController framework. |

Left Command takes priority when both Command keys are down. If macOS can't
identify which Command key was held when you took control, shortcuts stay local.
Release both and press right Command again to send the Windows key.

Keys use physical US positions. macOS can reserve system shortcuts. Text composition,
rumble, motion sensors and controller touchpads are outside this phase.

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

[Blood](https://github.com/anomalyco/blood) handles commands, keyboard translation,
pointer coordinates and gamepad axis conversion. It converts complete Annex B
access units into length-prefixed slices. The pinned
[Moonlight core](https://github.com/moonlight-stream/moonlight-common-c) handles
pairing and the streaming protocol with its matching ENet and nanors revisions.
The native bridge uses libcurl for the host API, VideoToolbox for hardware decode
and an AVFoundation sample buffer layer in AppKit for presentation. Live playback
avoids the probe's synchronous GPU readback. A dedicated audio thread decodes
Opus into a bounded stereo buffer that Core Audio reads at 48 kHz.
