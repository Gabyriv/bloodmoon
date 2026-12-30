# Bloodmoon

Bloodmoon is an experimental Apple Silicon client for [Sunshine](https://github.com/SunshineStream/Sunshine).
Choose a computer, pair with a PIN and start or resume an app in a native macOS window.
The default is 1080p60 H.264 at 20 Mbps with stereo audio. You can request up
to 4K at 120 fps with H.264, HEVC or AV1, including HDR on compatible systems.
On a [10 Mbps connection](#playing-on-a-10-mbps-connection), you can stream
at a lower resolution and upscale to 4K on the Mac.

![Bloodmoon’s computer library with two example hosts and manual address entry](docs/library.png)

## Bloodsun · Phase 11

[Bloodsun](bloodsun/README.md) is the experimental Windows x64 host.
It captures one explicitly selected SDR display or generates a moving test
pattern, then uses NVIDIA hardware to encode H.264 or HEVC. Its local
report separates skipped updates, missed deadlines and actual bitrate.
You can also verify the frame numbers in a saved pattern clip and run
a complete 4K120 size trace through Bloodpact. The host sends no video
over the network. The Mac player still connects to Sunshine.

## Bloodpact · Phase 10

[Bloodpact](bloodpact/README.md) is a separate Blood command-line experiment.
It compares direct UDP and Tailscale under the same synthetic load and checks
whether a native 4K120 clip fits a given link. The goal is 120 distinct
3840 × 2160 frames per second even on unreliable in-flight Wi-Fi, with dial-up
as an extreme stress test. The Mac player still uses Sunshine. Bloodpact
does not change saved hosts or playback settings.

## Install

For a standalone build, open the Bloodmoon disk image, drag **Bloodmoon**
to **Applications** and launch it from there. The app includes its libraries
and runs on Apple Silicon with macOS 15 or later. See the
[packaging guide](docs/release.md) to build and verify a DMG locally.

## Build and verify

Use macOS 15 or newer, the macOS SDK and Apple Clang. Put the arm64
[Blood 0.0.22](https://github.com/anomalyco/blood/releases/tag/v0.0.22) compiler on
your PATH, keeping its adjacent standard library. Install CMake 3.19 or newer, Opus, dav1d, OpenSSL 3 and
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
The development script takes optional `BLOOD` and `CMAKE` executable paths and `CURL_ROOT_DIR`,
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

Bloodmoon remembers video quality, **View only**, **Relative mouse**,
**Forward gamepads** and **Audio on host** separately for each paired computer. Select a computer
before changing these options. Relative mouse takes effect when you click
to take control. You can also change it with **⌘G** while playing.

**Forward gamepads** is on by default. If connecting a controller causes
input problems, return to the library, turn it off for that computer and
resume the stream. You can keep using the keyboard and mouse while the
controller stays connected to your Mac. **View only** disables all three.

After a network interruption, Bloodmoon waits one second after the stream
stops before trying to resume the same app. If the Mac loses the address
it was using, for example when you unplug a dock, the client can start
reconnecting sooner. It checks that the address is gone and the host
answers on a new connection. It leaves the old stream only after three
seconds without pictures and at least 15 seconds of playback.

For the first 32 seconds of normal recovery, Bloodmoon checks again after
half a second if the computer refuses a connection. A silent computer
gets up to five seconds to answer each check. After this window, or if the
computer answers but the stream fails to start, the retry delays are 2, 4
and 8 seconds. Stable playback for 15 seconds resets the count.

If you close the player while it connects, Sunshine may take a few seconds
to clear the old setup. Press **Play** or **Resume** to try again. If the
same app is running and encrypted setup fails again within ten seconds,
Bloodmoon waits once for Sunshine to clear it before trying to resume.
Closing the player by itself never schedules this retry.

Use **Cancel** to stop retrying. Sleep releases input and pauses recovery
until the Mac wakes. Bloodmoon checks the pairing and running app before
each resume. Click the video again to take control.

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
  Both terminal commands make one connection attempt, without automatic recovery.
- Add `--seconds 15` to either playback command for a timed run starting when the
  first frame is ready. For example, `.build/bloodmoon resume studio.local Desktop --seconds 15`.
- Add `--view-only` to disable user input or `--mute` to keep sound on the host.
  These options work in either order after the app name. For example, use
  `.build/bloodmoon resume studio.local Desktop --view-only --mute --seconds 15`.
- Press **⌘W**, close the window or use Ctrl-C in the terminal to disconnect. The client never
  sends a quit request for the host app. The window title and terminal summary
  report the rate of frame submissions to the renderer. Physical display timing can differ.

## Playing on a 10 Mbps connection

In **Stream options**, open video quality. Set **Link speed** to **10 Mbps**,
choose **Auto** for resolution and bitrate, and pick **120 fps**.
Bloodmoon requests 1080p at 7 Mbps. For SDR on a compatible Mac, selecting
Auto also enables **MetalFX to 4K**. The Mac upscales the picture locally.
It cannot restore fine detail lost in compression. Try **60 fps** for
more consistent detail in fast scenes. To see 120 distinct frames you
need a 120 Hz display, a host that produces them and timely delivery.

<img src="docs/quality.png" width="324" alt="Auto selects 1080p at 120 fps on a 10 Mbps link with 4K MetalFX output">

To check a paired computer that already has Desktop running, use

```sh
.build/bloodmoon resume studio.local Desktop --resolution auto --fps 120 \
  --bandwidth 10 --upscale --stats --view-only --mute --seconds 60
```

- **Link speed** (`--bandwidth 3-200`) is your estimate of available Mbps.
  Bloodmoon requests at most 70% of that value, reserving space for audio,
  control traffic, headers and bursts. The host can still exceed the request.
  Use **Unrestricted** or omit the flag to keep normal packet sizing and presets.
- **Auto resolution** (`--resolution auto`) needs a link speed. It chooses the
  source from the effective bitrate and frame rate at connection time.
  Choosing a fixed resolution keeps that size even under a tight budget.
  The quality panel flags settings likely to blur in motion.
- **Adapt bitrate** is off by default and available in the Mac app with a
  link speed selected. After sustained loss the stream disconnects. Half a
  second after it stops, Bloodmoon checks whether it can resume the same
  app at a lower rate. Auto resolution may then choose a
  smaller source at the same FPS. This can happen twice per session.
  Click to take control again. **Cancel** stops the resume. The saved rate
  stays unchanged. With a budget and `--stats`, the CLI suggests a lower rate
  once and leaves the next connection to you.
- **MetalFX to 4K** (`--upscale`) accepts 720p, 1080p and 1440p SDR video.
  With Auto resolution, native 4K passes through. In the CLI add the flag
  explicitly to enable upscaling.
  The window title distinguishes the stream size from the local 3840 × 2160
  output. If processing fails during play, the original stream stays visible.
- **Sharpen details** (`--sharpen`) adds contrast to soft edges on the Mac.
  Try it on small text or road markings. Turn it off if blocks or noise
  stand out more. It works on SDR at the stream resolution or before
  MetalFX. It starts off and leaves the network bitrate unchanged.
- For fast motion, try 720p120 if 1080p120 breaks up. For sharper text, try
  1080p60. Compare codecs on the same scene with **⌘S**. See the
  [streaming measurements](docs/streaming.md) for examples and limitations.

## Video quality

Terminal commands use their own defaults and leave saved library settings
alone. Add options to `stream` or `resume` after the app name.

```sh
.build/bloodmoon stream studio.local Desktop --resolution 4k --fps 120 --codec av1 --hdr
.build/bloodmoon resume studio.local Desktop --resolution 1440p --fps 120 --bitrate 50
```

| `--resolution` | Stream size | Auto bitrate at `--fps 60` | Auto bitrate at `--fps 120` |
|---|---|---|---|
| `720p` | 1280 × 720 | 8 Mbps | 14 Mbps |
| `1080p` | 1920 × 1080 | 20 Mbps | 35 Mbps |
| `1440p` | 2560 × 1440 | 35 Mbps | 55 Mbps |
| `4k` or `2160p` | 3840 × 2160 | 60 Mbps | 100 Mbps |

- **Bitrate** sets the stream budget including error correction. Auto selects a
  preset when connecting. Use `--bitrate N` to request 1 to 150 Mbps.
  With a link speed selected, the lower of the two limits applies.
- **Codec** accepts `--codec auto`, `h264`, `hevc` or `av1`. Automatic keeps H.264
  for unrestricted 1080p60 SDR when available. Otherwise it tries AV1, HEVC and
  H.264 in that order, limited to formats advertised by the host and supported
  in hardware on the Mac. An explicit codec must be available on both ends. Try H.264 if the
  host encodes HEVC or AV1 too slowly.
- **HDR** (`--hdr`) requires an HDR-capable display and a 10-bit HEVC or AV1
  stream. Enable HDR on the host display too. The window title shows **HDR**
  when Sunshine signals HDR content and **10-bit SDR** for an SDR desktop in
  the same session.

## Stream statistics

Press **⌘S** while playing to show or hide statistics. Use `--stats` to
start with them visible. The overlay passes clicks through to the video.

<img src="docs/statistics.png" width="448" alt="Stream and network statistics with sample values">

The overlay shows the source, codec, any 4K upscaling, target FPS and
requested rate. It updates about once a second. Read the two live FPS values together.
**Incoming** counts frames reaching the decoder. The orange number counts
submissions to the renderer. A quiet desktop can have a low incoming rate.
**Media rate** counts received audio and video bytes including repair
traffic. IP, control and VPN overhead are outside this measurement.

**Network RTT** estimates round-trip time. **Frame jitter** tracks variation
in frame arrival timing relative to the sender. **Packet gaps** estimates
missing video packets before repair, including gaps between entire blocks.
**FEC shortfalls** counts observed blocks with insufficient parity for repair.
A completely missing block has no repair report. **Frame gaps** counts
missing sequence numbers at the decoder, including frames skipped during
recovery. **Delivery pauses** counts frames that took at least 50 ms longer
to arrive than the sender's timestamps suggest.
See [how the counters work](docs/streaming.md#reading-the-counters).

**Host avg** uses the host processing times reported by Sunshine. A dash
means no estimate is available. **Decode avg** includes VideoToolbox output,
sharpening and upscaling. During catch-up, frames decoded together share the
batch's submit and wait time. **Display wait avg** and **Display wait max** measure
time from a prepared frame to renderer submission, excluding physical scanout.

**Burst frames** counts times Bloodmoon submitted the earlier of two fresh
frames to smooth a burst. **Renderer busy** counts attempts that had to wait.
**Renderer drops** includes frames replaced after decoding, skipped during
catch-up, rejected by the renderer or skipped when all output surfaces were
in use. **Rejected / pool** shows the last two counts. **Catch-up skips**
counts images the Mac decoded for reference but skipped before further GPU
work to reach newer frames. When busy, Bloodmoon keeps the newest queued
frame available for the next refresh.

While the window is fully covered or minimized, Bloodmoon decodes every frame
but sharpens or upscales only about ten a second. The rest are not counted as
drops. The newest image is ready when you return to the window.

The display stays awake while a playing stream is visible. When the window is
covered or minimized, or the stream ends, your Mac's sleep settings apply again.

**Audio underruns** counts times the device needed more audio than was
available. **Audio queue** shows how much decoded sound remained after the
latest device request. **Silence added** totals the time Bloodmoon filled
with silence after playback began, including the time spent refilling the
buffer. Statistics reset on reconnect.

To check sustained playback, use moving content and add `--seconds 60`.
Compare the requested mode with the received video and check the delivery,
decode and submission counts when the stream ends.

## Audio and controls

Bloodmoon requests stereo audio on the Mac and asks Sunshine to mute local
playback on the host. It uses the Mac's default output. Use `--mute` to skip
local decoding and request host playback instead. An existing host session may
keep its current routing.

If Wi-Fi repeatedly pauses and delivers audio in bursts, Bloodmoon can
keep up to 200 ms of decoded sound after a device request. That can put
sound behind the picture. Once delivery steadies, playback briefly speeds
up by about 1.6% to reduce the delay. Video and controls keep their usual
timing. Check **Silence added** and **Audio queue** with **⌘S**. A growing
silence counter means gaps still exceed what the player can cover.

Click inside the focused video to take control. That first click stays local.
Switching apps, minimizing, disconnecting or pressing **⌘I** releases held keys,
mouse buttons and controllers. Click again to take control. An interactive
connection sends two small startup mouse movements. View-only sessions and
automatic reconnects suppress both.

| Control | Behavior |
|---|---|
| Escape | Goes to the host while controlling. Disconnects when control is released. |
| Left Command | Keeps Mac shortcuts local, including **⌘I**, **⌘G**, **⌘S**, **⌘W** and **⌘Q**. |
| Right Command | Sends the Windows key. Control, Option and Shift map to Ctrl, Alt and Shift. |
| Mouse or trackpad | Points within the video, with five mouse buttons and two-axis scrolling. |
| **⌘G** | Toggles relative mouse motion for games while controlling. The Mac pointer hides until you toggle back or release control. |
| **⇧⌘G** | In relative mode, toggles **Raw Mouse Motion** for this stream. Use it for consistent aiming across slow and fast swipes. Bloodmoon uses the unaccelerated deltas when macOS supplies them and falls back to ordinary motion otherwise. |
| Extended gamepads | Connect or disconnect while playing. Bloodmoon forwards buttons, D-pad, sticks and triggers. Switch Pro controllers and Joy-Con report digital triggers. |

Left Command takes priority when both Command keys are down. If macOS can't
identify which Command key was held when you took control, shortcuts stay local.
Release both and press right Command again to send the Windows key.

Keys use physical US positions. macOS can reserve system shortcuts. Text composition,
rumble, motion sensors and controller touchpads are outside this phase.

## Pairing state and troubleshooting

Bloodmoon uses its own client identity for each host and port. It supports
Sunshine's default self-signed server certificates and pins the server public key
during pairing. It does not read existing Moonlight pairing data.

New pairings go into the Mac’s login Keychain. The first time you use a
pairing from an older build, Bloodmoon writes and verifies the Keychain item
before replacing the old file. If migration fails, the original file stays
in place. Unlock Keychain and try again. macOS may ask for permission when
you switch between builds or between the app and a separate CLI binary.

The owner-only files in `~/Library/Application Support/Bloodmoon` contain
the Keychain reference and stream settings after migration. Copying these
files alone won’t transfer a pairing. Use `BLOODMOON_STATE_DIR` to select a
different private directory. The Keychain still belongs to the logged-in user.

If a server’s key changes, Bloodmoon blocks the connection. Verify the host
first. To remove a pairing and its settings from this Mac, right-click the
computer and choose **Forget Host…**, or run the following command.

```sh
.build/bloodmoon forget studio.local --confirm
```

Forgetting a host leaves its apps running. Revoke the client in Sunshine
separately if you want to remove its permission on the host.

Set `BLOODMOON_VERBOSE=1` for Moonlight diagnostics on stderr. Keep raw logs
private. Run `python3 tests/host.py` after building to exercise the CLI and
AppKit against local HTTP and mutual TLS endpoints. It creates temporary
Keychain items, verifies migration and rollback, and tests settings,
cancellation, recovery, stale sessions and certificate pin mismatches.
`python3 tests/host.py back-` runs only the tests that lose and find a host.
It needs Python 3 and the `openssl` CLI. No Sunshine host is needed.

## Playback path

See [the architecture notes](docs/architecture.md) for the Blood and native
interfaces, the Moonlight core review and a repeatable playback comparison.

[Blood](https://github.com/anomalyco/blood) handles commands, host records,
discovery and pairing decisions, app selection, reconnect timing and input state. It selects
the formats shared by the Mac and Sunshine, converts Annex B H.264 and HEVC
slices to length-prefixed samples and locates AV1 sequence headers. The pinned
[Moonlight core](https://github.com/moonlight-stream/moonlight-common-c) handles
pairing and the streaming protocol with its matching ENet and nanors revisions.
The native bridge uses libcurl for the host API and dav1d only to parse AV1
sequence metadata. VideoToolbox decodes to 8-bit or 10-bit surfaces. An AppKit
display link hands at most one frame per refresh to AVFoundation. Blood
chooses when to retain an extra frame from a burst, sets the refresh range
and monitors playback for stalls. Live playback avoids the probe's synchronous GPU
readback. Moonlight's audio receive thread decodes Opus into a bounded
stereo buffer. Blood plans writes, trimming and underrun recovery while
Core Audio pulls samples at 48 kHz.
