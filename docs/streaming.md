# Streaming on a limited connection

For a **10 Mbps** connection, try **1080p120 SDR** with **MetalFX to 4K**.
Try 1440p120 for more spatial detail, 720p120 for fast motion or 1080p60 to
spend more bits per frame. Start with Automatic codec. If motion stutters,
compare AV1, HEVC and H.264 on the same scene. A host can encode one format
much faster than another.

The [playback options](../README.md#playing-on-a-10-mbps-connection)
include this one-minute check on an already running Desktop.

```sh
.build/bloodmoon resume studio.local Desktop --resolution 1440p --fps 120 \
  --bandwidth 10 --upscale --view-only --mute --stats --seconds 60
```

Use a moving scene and compare the counters with and without `--upscale`.
Keep the window visible. Check the small text, moving edges and camera pans.
A 4K output surface describes the number of pixels the Mac renders. Only a
4K source can carry native 4K detail, and compression can still erase it.

## Setting a link budget

**Link speed** represents available throughput in decimal megabits per second.
Bloodmoon requests the lower of the selected stream bitrate and 70% of that
speed. At 10 Mbps the request is at most 7 Mbps. Sunshine decides how much
of the request goes to the encoder and how much goes to error correction.
One lab configuration assigned 4.908 Mbps to the encoder. The remaining
headroom helps absorb bursts, headers, audio and control traffic. An encoder,
other applications or a tunnel can still push total traffic above the budget.

A budget also selects Moonlight's remote profile with a 1,024-byte video
packet budget before the core accounts for encryption. Unrestricted mode
starts at 1,392 bytes and lets the core select the remote size when needed.
Smaller packets can help on links with a reduced MTU but cost extra headers.
Bloodmoon uses the route macOS provides. It neither changes the network nor
requires a VPN. If using Tailscale, check [the connection type](https://tailscale.com/docs/reference/connection-types)
separately. RTT alone cannot distinguish a direct connection from a relay.

**Adapt bitrate** is optional in the library. After four consecutive bad
samples, Bloodmoon briefly disconnects to negotiate a 25% lower rate. A bad
sample needs at least two repair shortfalls, or a poor connection report from
Moonlight together with a shortfall or frame gap. The first four seconds of
playback and the first 15 seconds after a reduction are settling time. A long
stall in the sampling timer breaks the streak. Low incoming FPS and local
renderer drops alone never trigger adaptation.

Each reduction uses the [normal guarded resume](architecture.md#interrupted-streams).
The library checks the pairing, title, ID and active app, releases control and
lets you cancel. Click to take control again. Reductions stop at 1.5 Mbps or
two steps, whichever comes first. The next manual connection uses your saved
preferences. The CLI makes a single attempt. With a budget and `--stats`,
sustained congestion produces one suggested `--bitrate` for the next run.

## Reading the counters

Press **⌘S** during playback. Statistics reset on each connection.

| Signal | What it measures |
|---|---|
| Incoming / renderer FPS | Frames reaching the decoder and frames submitted to the display layer. Idle sources may send fewer frames. Neither measures physical scanout or unique images. |
| Media rate | Received video and audio UDP payloads including repair traffic. IP and UDP headers, control traffic and tunnel overhead are outside this counter. The terminal reports the connection mean and peak sampling interval, usually about a second. |
| Network RTT / frame jitter | Latest estimated round trip and smoothed variation in first-packet arrival spacing relative to the sender's 90 kHz frame timestamps. Jitter moves 1/16 of the way toward each absolute timing difference. |
| Packet gaps | Missing data packets in observed video blocks before repair, plus skipped sequence ranges between blocks. The latter can include parity or packets the receiver discarded. Counts update on the next accepted block, so the last block is excluded. This is an estimate, unsuitable for calculating a wire loss percentage. |
| FEC shortfalls | Observed blocks where missing data exceeded the received parity available for forward error correction. Entirely skipped blocks have no repair sample. |
| Frame gaps | Missing frame numbers at the decoder, including frames skipped during recovery. This can increase even when the transport reports no packet gaps. |
| Host avg / decode avg | Mean nonzero host processing time reported by Sunshine and local decode time including optional MetalFX. A dash indicates unavailable data. |
| Display wait avg / renderer drops | Time from queuing a decoded image to renderer submission, and images replaced or rejected. Neither includes time to scan out the display. |
| Audio underruns | Times the output device needed more audio than was buffered. `--mute` keeps sound on the host. |

If incoming FPS is high and renderer FPS low, compare decode time and display
wait with the 8.33 ms frame interval at 120 Hz. Try disabling upscaling and
check the display refresh rate. If both rates fall, check host processing
time, RTT and packet gaps together before changing the bitrate.

## Lab results

The client was an M5 Max Mac with a 120 Hz display. A disposable Linux VM ran
Sunshine with software H.264 encoding and a 120 Hz synthetic scene. Three
scrolling layers, moving targets, a crosshair, small fixed text and a frame
counter filled a virtual display matching each requested size. A guest-only
egress queue added 20 ms delay and limited throughput to 10 Mbps (72 packets)
or 60 Mbps (220 packets). The Mac and other networks were unchanged.

### One minute of motion

Each row is a separate view-only, muted, 120 fps run. Playback time starts at
the first playable frame. Media is the client mean. Peak is the highest guest
network interface transmit rate sampled over about one second. The two
measures cover different protocol layers. Rates are in Mbps.

| Source → output | Link | Request | Media | Peak | Decoded | Submitted | FPS | Host / decode / wait (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1080p → 4K MetalFX | 10 | 7 | 6.78 | 7.29 | 7,214 | 7,204 | 120.0 | 3.21 / 3.50 / 4.80 |
| 1440p → 4K MetalFX | 10 | 7 | 6.63 | 7.14 | 7,213 | 7,203 | 120.0 | 4.22 / 3.76 / 2.13 |
| Native 4K | 10 | 7 | 6.69 | 7.27 | 7,236 | 7,223 | 120.0 | 9.70 / 2.03 / 1.88 |
| Native 4K | 60 | 42 | 33.33 | 35.53 | 7,223 | 7,213 | 120.0 | 9.77 / 2.05 / 2.37 |

All four runs had zero reported packet or frame gaps. The count of decoded
frames includes startup and teardown. FPS uses the interval between first and
last submission. Processing stages overlap. These measurements do not capture
end-to-end input latency, physical scanout or performance in a particular game.

**Detail at the same FPS.** In separate 12-second runs, the native 4K sample
on 10 Mbps had one identical adjacent frame checksum among 1,476 frames.
Motion survived, but small letters lost contrast. Median contrast retained
was 52% at native 4K on 10 Mbps and nearly 100% on 60 Mbps. The 1080p and
1440p sources both retained about 95% on 10 Mbps. This compares mean gray
levels in the foreground and background of a fixed-size bitmap label with
the uncompressed source, before upscaling. The lettering occupies a larger
fraction of the lower-resolution images. This test measures compression of
small features. Judge the final 4K image at the intended display size.

### Delivery and recovery

- With a 7 Mbps request and 1440p120, a pair of 16-second runs measured
  7.45 Mbps mean received media in automatic LAN mode and 6.67 Mbps in
  budgeted mode. Neither had packet gaps. The profile changes several
  transport settings together, so the difference cannot be attributed to
  packet size alone.
- An empty display refresh can now accept a frame as soon as decoding finishes,
  until 1 ms before the deadline. Across three short 1080p120 runs per
  implementation, mean display wait fell from 3.46 ms with a timer to 2.71 ms
  with the decoder wakeup. Frames skipped after decode totaled 49 and 44.
- With 1% injected loss, one run detected 105 packet sequence gaps between
  blocks and 98 skipped frame numbers. The clean runs above had zero of both.
- Reducing available bandwidth during an adaptive session caused two guarded
  resumes, from 7 to 5.25 to 3.938 Mbps. Cancelling stopped recovery. The CLI
  instead suggested `--bitrate 5` once when the link fell to 4.2 Mbps.
- Two 1080p120 HEVC runs averaged 119.9 and 119.3 submissions per second.
  VideoToolbox rejected one and five frames respectively, followed by recovery
  and 8 and 40 skipped frame numbers. There were no reported packet gaps.
  A separate VideoToolbox player also rejected a captured synthetic sample
  that software decoding accepted. Use H.264 to compare if this occurs.

### AV1 and HEVC at low rates

For a repeatable codec workload, generate 240 frames of `testsrc2` at
3840 × 2160, 120 fps, 8-bit 4:2:0. Resize with Lanczos and use a 240-frame
keyframe interval. The test used SVT-AV1 preset 7 in low-delay CBR mode
without lookahead, and x265 `faster` with `zerolatency`, no B frames and
strict CBR. Both used a 250 ms buffer. Each cell gives **measured video
Mbps / mean SSIM** against the same-resolution source. SSIM measures
structural similarity, with 1 indicating a perfect match.

| Source | Target Mbps | AV1 | HEVC |
|---|---:|---:|---:|
| 720p | 3.2 | 3.25 / 0.9961 | 3.22 / 0.9942 |
| 720p | 5.2 | 5.25 / 0.9968 | 5.20 / 0.9952 |
| 1080p | 3.2 | 3.31 / 0.9938 | 3.24 / 0.9891 |
| 1080p | 5.2 | 5.34 / 0.9945 | 5.20 / 0.9908 |
| 1440p | 3.2 | 4.14 / 0.9905 | 3.23 / 0.9867 |
| 1440p | 5.2 | 5.43 / 0.9912 | 5.20 / 0.9889 |
| 4K | 3.2 | 11.10 / 0.9840 | 3.24 / 0.9725 |
| 4K | 5.2 | 11.33 / 0.9842 | 5.35 / 0.9744 |

These are short, offline software encodes. The AV1 encoder exceeded its
target on this clip, especially at 4K, where the video alone exceeded
10 Mbps. Comparing the 4K scores as if the rates were equal would be
misleading. Hardware encoders, longer clips and games can behave differently.

Replaying all 16 streams twice through Bloodmoon's decode path produced
7,680 decoded frames. Playback submitted 119.7–120.1 fps per clip. Sub-4K
inputs went through MetalFX and produced 3840 × 2160 sRGB surfaces. The
replay tests the local pipeline independently of network delivery.
