# Bloodmoon

Bloodmoon is an experimental Apple Silicon client for [Sunshine](https://github.com/SunshineStream/Sunshine).
Choose a computer, pair with a PIN and start or resume an app in a native macOS window.
The default is 1080p60 H.264 at 20 Mbps with stereo audio. You can request up
to 4K at 120 fps with H.264, HEVC or AV1, including HDR on compatible systems.

![Bloodmoon’s computer library with two example hosts and manual address entry](docs/library.png)

## Build and verify

Use macOS 15 or newer, the macOS SDK and Apple Clang. Put the arm64
[Blood 0.0.22](https://github.com/anomalyco/blood/releases/tag/v0.0.22) compiler on
your PATH, keeping its adjacent standard library. Install CMake, Opus, dav1d, OpenSSL 3 and
a libcurl build with the OpenSSL backend. The macOS system curl uses a different
TLS backend.

```sh
brew install cmake opus dav1d openssl@3 curl
git clone --recurse-submodules https://github.com/Gabyriv/bloodmoon.git
cd bloodmoon
./probe.sh
open .build/Bloodmoon.app
```

For an existing checkout, first run `git submodule update --init --recursive`.
The script takes optional `BLOOD` and `CMAKE` executable paths and `CURL_ROOT_DIR`,
`OPUS_ROOT_DIR`, `DAV1D_ROOT_DIR` and `OPENSSL_ROOT_DIR` installation prefixes. Build on the Mac where
you plan to run the client. The build signs the app locally with an ad hoc
signature. It still needs the installed curl, Opus, dav1d and OpenSSL libraries.

The build runs Blood checks, lint, unit tests and an offline hardware probe.
It exercises Opus with an in-memory audio device and checks input delivery with
a hidden window, controller snapshots and local substitutes for Moonlight sends.
The Bonjour test advertises temporary services visible only to the same Mac.
The probe sends a fragmented keyframe through the same callback and H.264 parser
as a stream. VideoToolbox decodes it in hardware, then Metal reads back all 4,096
luma samples for comparison with a known pattern. On supported hardware the probe
also decodes 10-bit HEVC and 4K AV1 keyframes, checks their luma and verifies
the HDR transfer function. Repeat it with `.build/bloodmoon probe` or run the
standalone executable with no arguments.

## Use the Mac app

Open `.build/Bloodmoon.app` in Finder or run `.build/bloodmoon gui`. The app
and CLI share pairings. Opening the library does not contact saved computers.

1. Select a paired computer in **My computers** or choose **Find Nearby** to
   look for Sunshine hosts on the local network. If macOS asks, allow Local
   Network access for discovery. Choose a result to fill in its address.
2. For manual entry, use **Add Computer** (⌘N). Enter a DNS name, IPv4 address
   or `host:port`. This also works over a VPN where Bonjour may be unavailable.
3. Check the address and click **Connect**. For a new computer, enter the
   four digits shown in Bloodmoon on Sunshine’s PIN page. **Cancel** stops
   waiting for the PIN. On success, the app list opens automatically.
4. Click **1080p · 60 fps** under **Stream options** to adjust video quality.
   Optionally select **View only** or **Audio on host**, then click **Play**.
   If a session is active, its app appears first with **Resume**. Use **⌘R**
   to refresh the list. Bloodmoon won’t switch away from an active app.
5. Click the video to take control. Use **⌘I** to release it. Close the stream
   with **⌘W** to return to the library and leave the host app running.

Discovery listens for `_nvstream._tcp` on the local network until you select
**Stop Searching** or quit. An advertisement supplies an address and a port.
It does not grant access to the computer. If nothing appears, check **System
Settings → Privacy & Security → Local Network** or enter the address manually.

## Pair and play from the terminal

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

## Video quality

The library keeps your choices until you quit. For the same settings in the
terminal, add options to `stream` or `resume` after the app name.

<img src="docs/quality.png" width="300" alt="Video quality set to 4K, 120 fps, AV1 and HDR with automatic bitrate">

```sh
.build/bloodmoon stream studio.local Desktop --resolution 4k --fps 120 --codec av1 --hdr
.build/bloodmoon resume studio.local Desktop --resolution 1440p --fps 120 --bitrate 50
```

| `--resolution` | Stream size | Auto bitrate at `--fps 60` | Auto bitrate at `--fps 120` |
|---|---|---|---|
| `1080p` | 1920 × 1080 | 20 Mbps | 35 Mbps |
| `1440p` | 2560 × 1440 | 35 Mbps | 55 Mbps |
| `4k` or `2160p` | 3840 × 2160 | 60 Mbps | 100 Mbps |

- **Bitrate** sets the stream budget including error correction. Auto selects a
  preset when connecting. Use `--bitrate N` for a fixed rate from 1 to 150 Mbps.
- **Codec** accepts `--codec auto`, `h264`, `hevc` or `av1`. Automatic keeps H.264
  for 1080p60 SDR when available. Otherwise it tries AV1, HEVC and H.264 in that
  order, limited to formats advertised by the host and supported in hardware on
  the Mac. An explicit codec must be available on both ends. Try H.264 if the
  host encodes HEVC or AV1 too slowly.
- **HDR** (`--hdr`) requires an HDR-capable display and a 10-bit HEVC or AV1
  stream. Enable HDR on the host display too. The window title shows **HDR**
  when Sunshine signals HDR content and **10-bit SDR** for an SDR desktop in
  the same session.

To check sustained playback, use moving content and add `--seconds 30`.
Compare frames delivered by Moonlight, decoded by VideoToolbox and submitted
to the renderer. Sequence gaps can include loss recovery. If few frames arrive,
check host capture, encoding and network capacity. If the display is slower
than the stream, Bloodmoon skips superseded frames. Mean display wait measures
the time from decode output to renderer submission, excluding scanout.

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
logs. Run `python3 tests/host.py` after building to exercise the CLI and the
AppKit window with temporary certificates, local HTTP and mutual TLS endpoints.
The tests cover cancellation, app selection, stale sessions and certificate pin
mismatches. They use Python 3 and the `openssl` CLI. No Sunshine host is needed.

## Playback path

See [the architecture notes](docs/architecture.md) for the Blood and native
interfaces, the Moonlight core review and a repeatable playback comparison.

[Blood](https://github.com/anomalyco/blood) handles commands, host records,
discovery and pairing decisions, app selection and input state. It selects
the formats shared by the Mac and Sunshine, converts Annex B H.264 and HEVC
slices to length-prefixed samples and locates AV1 sequence headers. The pinned
[Moonlight core](https://github.com/moonlight-stream/moonlight-common-c) handles
pairing and the streaming protocol with its matching ENet and nanors revisions.
The native bridge uses libcurl for the host API and dav1d only to parse AV1
sequence metadata. VideoToolbox decodes to 8-bit or 10-bit surfaces. An AppKit
display link hands the newest frame to AVFoundation once per refresh, keeping
at most one frame pending. Blood sets the refresh range and monitors
playback for stalls. Live playback avoids the probe's synchronous GPU
readback. A dedicated audio thread decodes Opus into a bounded stereo
buffer. Blood plans writes, trimming and underrun recovery while Core Audio
pulls samples at 48 kHz.
