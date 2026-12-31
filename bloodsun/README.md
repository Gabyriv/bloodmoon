# Bloodsun

Bloodsun is the Windows host experiment for Bloodmoon. Phase 11 measures
desktop capture and hardware encoding on one machine. It never starts a
service, opens a network connection, changes display settings, launches a
game, forwards input or records audio. The Mac player still uses Sunshine.

## Microsoft Store build

The packaged app requires x64 Windows 10 version 1809 or later and an NVIDIA
GPU with a compatible encoder. Once installed from the Store, open **Bloodsun**
from Start. Type `1` for 4K or `2` for 1080p and press Enter. Press Enter
alone to cancel. Both choices run a five-second HEVC pattern test at a
requested 120 fps and 7 Mbps. Neither captures your desktop or saves video.

For detailed output, open a new PowerShell window and use the installed
command alias from a writable folder.

```powershell
bloodsun --help
bloodsun pattern 4k --seconds 5 --frames > pattern.json
```

To use the Store version, omit the `.\` prefix in the standalone examples
below. That prefix selects a local copy in the current directory. See the
[privacy policy](PRIVACY.md) and [Store packaging notes](store/README.md).

## Standalone build on Windows

Use Windows 10 version 1803 or newer on x64, a Direct3D 11 NVIDIA adapter
with NVENC, and a WDDM driver supporting NVENC API 12.1 or later. Use
PowerShell 7 in a local interactive session for the examples below.
Start with the test pattern. It uses no monitor and does not read the desktop.

```powershell
.\bloodsun.exe pattern 4k --seconds 5 --frames > pattern.json
```

The default is HEVC Main, 120 fps, 7 Mbps and five seconds. You can select
`--fps 60` or `--fps 120`, `--codec h264` or `--codec hevc`, `--mbps 1` through
`--mbps 150` and `--seconds 1` through `--seconds 60`. Try `pattern 1080p` with
the same settings to isolate pixel count. Unsupported modes fail explicitly.
There is no software encoder fallback.

The default includes the first encode on a fresh session. For a separate
steady-state measurement, add `--warmup` to a pattern run. This encodes
eight initial frames outside the measurement, discards their output and
starts the measured sequence at ID zero with a new keyframe and headers.
The report records the number of warm-up frames in `warmup_frames`.

To measure an actual display, run `list` first. Pick the number it reports
for an attached, unrotated SDR display driven by NVIDIA. The example below
uses display 2. Run this only when you want to capture that screen.

```powershell
.\bloodsun.exe list
.\bloodsun.exe desktop 2 --seconds 5
```

Desktop capture uses the current resolution with no scaling. It neither
changes the refresh rate nor manufactures frames on a static screen.
Move a window with non-sensitive content to produce real updates. Bloodsun
ignores updates without a new present timestamp and does not composite a
separate hardware cursor. A new timestamp alone cannot prove the pixels
changed. A display change or lost session can end the run. List the displays
again before restarting.

**By default only measurements leave the process.** Adding `--save` writes
the encoded video to a new `bloodsun.hevc` or `bloodsun.h264` in the current
directory. This can include everything visible on the selected desktop.
Use a private, writable directory. The command refuses to overwrite a file.
A crash or forced termination can leave an incomplete clip. File writes
can affect cadence, so also measure without saving.

## Check a pattern clip

The pattern contains a moving background, fine lines and a 16-cell marker.
The marker codes the original source slot, with two calibration cells and
even parity. Only the pattern gets this marker. To verify it, use Python 3,
FFmpeg and ffprobe on the PC or on the Mac with a copy of the clip.

```powershell
.\bloodsun.exe pattern 4k --seconds 5 --mbps 7 --save > run.json
python verify.py bloodsun.hevc --seconds 5 --report run.json
```

The checker expects 3840 × 2160 and 120 fps unless you specify
`--size 1080p` or `--fps 60`. It checks dimensions and format, decodes without
frame-rate conversion, and requires every ID in order from zero through
the expected last frame. A missing, repeated, reordered or unreadable
marker fails verification. If the marker is unreadable at 7 Mbps, try
50 Mbps in a fresh directory to separate compression damage from frame loss.
With `--report`, the checker also requires matching dimensions, codec, byte
length and frame count, with all slots on time over the requested duration.
Omit that flag to check only the clip. The decoder cannot measure real time,
picture quality, or presentation on a remote display.

## Read the report

The command writes JSON to stdout and errors to stderr. Exit 0 means at
least one frame was encoded and the run finished. It does not certify
120 fps. Exit 1 means a failed or empty run. Exit 2 means invalid options
or an incompatible trace mode.

| Field | Meaning |
| --- | --- |
| `display_millihz` | Refresh rate reported by Windows in thousandths of a hertz, or null for a pattern or unknown rate. |
| `elapsed_us` | At least the scheduled duration. The final file write can extend it after the last frame met its deadline. |
| `slots`, `encoded`, `skipped_slots` | Scheduled opportunities, compressed frames and unused slots. A static desktop can leave many slots empty. |
| `late_slots` | Frames ready after the end of their acquisition slot. A slow encode can also cost later slots. |
| `over_budget_frames` | Frames with more than one interval from source timestamp to bitstream. This includes the age of a desktop update at acquisition. |
| `accumulated_updates` | Additional desktop updates that Windows combined before acquisition. These can overlap skipped slots. |
| `pointer_updates`, `stale_updates` | Notifications with no present timestamp (typically pointer changes) and old timestamps filtered before encoding. |
| `present_to_acquire_us` | Age of the latest desktop image at acquisition. Zero for the generated pattern. |
| `acquire_to_bitstream_us` | Time from acquisition through GPU copy or drawing, conversion and NVENC output. |
| `present_to_bitstream_us` | Total of both stages measured per frame. All three timing distributions give p50, p95, p99 and max, or null when empty. |
| `max_gap_us` | Longest interval without new encoded output, including the initial and final gaps. |
| `encoded_millifps`, `encoded_bps` | Measured fps times 1,000 and actual compressed bits per second over at least the requested duration. Network overhead is excluded. |
| `frames` | With `--frames`, per-frame slot, times relative to the start, bytes, IDR flag and accumulated update count. A first desktop present time can be negative. |

For a native 4K120 pattern test, look for a 3840 × 2160 source, no skipped slots,
no late slots at the 8.33 ms deadline and a decoded pattern with every
source ID. Compare actual and requested bitrate separately. For a 60-second
test there should be 7,200 frames. Check the same workload on a busy GPU
before drawing conclusions about gameplay.

On a desktop the refresh clock can drift against the host schedule.
For example, a present 7 ms into a slot followed by 5 ms of work crosses
the slot boundary but takes only 5 ms. Read `over_budget_frames` and
`present_to_bitstream_us` alongside `late_slots` and the display refresh rate.

## Check link budgets

Use `--trace` instead of `--frames` to emit the size of each encoded access
unit in [Bloodpact's CSV format](../bloodpact/README.md#test-the-native-4k120-budget).
The JSON summary goes to stderr. The host refuses a trace if the format is
not 3840 × 2160 at 120 fps or even one source slot is missing. This avoids
giving a partial run a misleading constant-rate label.

```powershell
.\bloodsun.exe pattern 4k --seconds 5 --trace | .\bloodpact.exe budget
```

Bloodpact models delivery at 10 Mbps, 1 Mbps and 56 kbps. A stream can fit
on average and still miss many frame deadlines. This model assumes evenly
spaced inputs and does not include encoder latency, audio, repair packets
or the radio link. The 56 kbps case has fewer bytes per interval than one
Bloodpact packet header. It remains a stress case for graceful degradation.

## Build and test

Install [Blood 0.0.22](https://github.com/anomalyco/blood/releases/tag/v0.0.22)
and Python 3. The Windows compiler requires AVX2. From this directory,
run `python build.py` in an x64 Visual
Studio Developer PowerShell with the Windows SDK, Clang 16+ and lld-link.
For cross-compiling on an Apple Silicon Mac, run `python3 build.py` with
the x64 UCRT tools from [LLVM-MinGW](https://github.com/mstorsjo/llvm-mingw)
on PATH and the Mac Blood compiler. The build checks the SHA-256 of the
pinned [NVENC API header](https://github.com/FFmpeg/nv-codec-headers/tree/n12.1.14.1)
under `.build/include`, downloading it if absent. The executable is
`.build/bloodsun.exe`. The runtime loads the encoder from the system
driver. FFmpeg is only used for offline verification.

Run `blood test` on the Mac for parsing, timing and accounting. Windows
developers can run `.\check.ps1` using PowerShell 7.4 or newer. The Windows
check uses a driver test double for setup, resource lifetimes and failures.
D3D11 WARP exercises pattern readback and a simulated desktop copy. The
conversion test reports a skip if WARP lacks a compatible video processor.
A separate test binary links the Blood scheduler to a simulated clock,
checks the C interface and passes all 7,200 marker IDs to the Python reader.
The tests never open a real desktop. They cannot measure NVENC speed or
validate a specific display driver.

## Implementation

Blood owns the command line, absolute schedule, admission, timing statistics
and trace output. The C bridge uses [Desktop Duplication](https://learn.microsoft.com/en-us/windows/win32/direct3ddxgi/desktop-dup-api)
and one D3D11 device on the chosen adapter. It copies the borrowed desktop
texture into a private surface before releasing the frame. The video
processor converts BGRA to limited-range BT.709 NV12 on the GPU.

[NVENC](https://docs.nvidia.com/video-technologies/video-codec-sdk/13.0/nvenc-video-encoder-api-prog-guide/)
uses P1, ultra-low latency, constant bitrate, a one-frame VBV, an initial
IDR and no B frames or lookahead. One frame can be in flight. The same
thread owns Direct3D, waits for the completion event, consumes the bitstream
and releases the input before drawing again. The host skips expired slots
instead of generating old frames in a burst. The cost is that capture and
encode do not overlap. Check the reported latency and skip count on the
target GPU before considering deeper queues.

## What to measure next

1. On the intended NVIDIA card, compare cold and warm pattern runs at
   50 and 7 Mbps before measuring an active desktop. Log the display rate,
   source age, p99 encode path time, missed deadlines and actual bitrate.
   A full 60 seconds of distinct pattern IDs at 120 fps is the local goal.
2. For Phase 12, feed the same access units to Bloodmoon's VideoToolbox
   decoder and verify the displayed IDs. Bloodpact's fixed eight-fragment
   test load cannot carry arbitrary keyframes. The live transport needs
   variable fragment counts, bounded reassembly and frame deadlines.
3. For Phase 13, measure the extra p99 input round-trip time under saturated
   video, including bursts and loss. Aim for less than 10 ms above the idle
   path. Test rate changes and decoder recovery alongside input priority.
4. For Phase 14, compare equal-bitrate native and upscaled output for text,
   motion and missed frames on constrained links. Report the lowest playable
   rate separately from the 4K120 target.
