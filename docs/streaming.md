# Streaming on a limited connection

For a **10 Mbps** connection, set the link speed first, then choose **Auto**
resolution, **120 fps** and **MetalFX to 4K** for SDR. The source will be
1080p. Try 60 fps to spend more bits per frame, especially if the picture
gets softer when turning. Start with Automatic codec. If motion stutters,
compare AV1, HEVC and H.264 on the same scene. A host can encode one format
much faster than another.

The [playback options](../README.md#playing-on-a-10-mbps-connection)
include this one-minute check on an already running Desktop.

```sh
.build/bloodmoon resume studio.local Desktop --resolution auto --fps 120 \
  --bandwidth 10 --upscale --view-only --mute --stats --seconds 60
```

Use a moving scene and compare the counters with and without `--upscale`.
Keep the window visible. Check the small text, moving edges and camera pans.
A 4K output surface describes the number of pixels the Mac renders. Only a
4K source can carry native 4K detail, and compression can still erase it.

### When the picture is soft or motion stutters

Start with a repeatable camera pan at 1080p60. Keep the same app, codec, link
speed and bitrate for each pair of runs. Change one setting at a time.

- If text or road markings look soft, try **Sharpen details** (`--sharpen`).
  The Mac increases local edge contrast before optional upscaling. This
  costs GPU time and can make compression artifacts more visible. It works
  on SDR, including native 4K, and starts off.
- If motion looks blocky, try a smaller source or fewer frames per second.
  At a fixed video rate, doubling the frame rate halves the average bits
  available per frame. Compare at the same window size.
- If incoming FPS stays near the target but the orange FPS dips, check
  frame jitter, burst frames and display wait. Bloodmoon can keep a second
  fresh frame during a burst. A single frame goes straight to the next
  available display opportunity. No setting or restart is needed.

Once the 60 fps run looks smooth, repeat at 120 fps. A late frame can cost
more than one 8.33 ms refresh. The overlay measures local queue time.
Measuring button-to-screen delay needs a separate input and display test.

### When the mouse feels inconsistent

Click the video to take control. The first click stays on the Mac. For a
game that expects relative movement, press **⌘G** if the pointer is still
visible. Then try **⇧⌘G** to toggle **Raw Mouse Motion** for this stream.
When macOS provides raw movement, the same physical distance produces
the same counts at different speeds. Press **⌘I** to release control.
See [mouse and keyboard timing](#mouse-and-keyboard-timing-in-041) for
the effect of polling rate on clicks and keys.

In absolute mode, when macOS reports a move past the picture, Bloodmoon
sends the PC one last position at the edge. This helps you reach a taskbar
even if the pointer jumped across a black bar or past the window in a
single move. Further movement and clicks there stay local. If you started a
drag on the PC, it continues along the edge until you release the button.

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
If that packet and its headers exceed the local interface's maximum
transmission unit (MTU), Bloodmoon requests 1,024 bytes. This can prevent
fragmentation on a tunnel, at the cost of more packets. It cannot detect
a smaller MTU elsewhere on the route.
Bloodmoon uses the route macOS provides. It neither changes the network nor
requires a VPN. If using Tailscale, check [the connection type](https://tailscale.com/docs/reference/connection-types)
separately. RTT alone cannot distinguish a direct connection from a relay.

**Auto resolution** uses the stream request after the video and link caps.
Each cell below gives the minimum requested Mbps for that source. These
are starting points for motion. Results vary by encoder.
At 10 Mbps with Auto bitrate both rows use 1080p. A manual 5 Mbps video cap
instead selects 720p at 120 fps or 1080p at 60 fps.

| Frame rate | 720p | 1080p | 1440p | 4K |
|---|---:|---:|---:|---:|
| 60 fps | Below 4 | 4 | 9 | 16 |
| 120 fps | Below 6 | 6 | 13 | 24 |

The app shows the source it will request next to Auto. Selecting Auto
enables MetalFX on supported SDR setups. You can turn it off. The CLI
requires both `--resolution auto` and `--bandwidth`, with `--upscale` optional.
If you remove the link speed, the app keeps the current source size fixed.
The default and existing fixed profiles stay unchanged.

**Adapt bitrate** is optional in the library. After four consecutive bad
samples, Bloodmoon briefly disconnects to negotiate a 25% lower rate.
With Auto it recalculates the resolution at the same FPS. For example,
7 → 5.25 Mbps at 120 fps takes 1080p to 720p. A bad sample needs at least
two repair shortfalls, at least two unseen packets between blocks together
with two or more missing frames, or a poor connection report from
Moonlight together with a shortfall or frame gap. The first four seconds of
playback and the first 15 seconds after a reduction are settling time. A long
stall in the sampling timer breaks the streak. Low incoming FPS and local
renderer drops or delivery pauses alone never trigger adaptation.

Each reduction uses the [normal guarded resume](architecture.md#interrupted-streams).
Bloodmoon releases control and stops the stream. Half a second after teardown,
it checks the pairing, title, ID and active app before resuming. **Cancel**
stops recovery. Click to take control again. Reductions stop at 1.5 Mbps or
two steps, whichever comes first. The next manual connection uses your saved
preferences. The CLI makes a single attempt. With a budget and `--stats`,
sustained congestion produces one suggested `--bitrate` for the next run.

## Reading the counters

Press **⌘S** during playback. Statistics reset on each connection. The
header gives the source dimensions and codec, any active 4K scaling,
and the requested frame rate and bitrate. The two live FPS values and
media rate below show how much of that request is reaching the client.

| Signal | What it measures |
|---|---|
| Incoming / renderer FPS | Frames reaching the decoder and frames submitted to the display layer. Idle sources may send fewer frames. Neither measures physical scanout or unique images. |
| Media rate | Received video and audio UDP payloads including repair traffic. IP and UDP headers, control traffic and tunnel overhead are outside this counter. The terminal reports the connection mean and peak sampling interval, usually about a second. |
| Network RTT / frame jitter | Latest estimated round trip and smoothed variation in first-packet arrival spacing relative to the sender's 90 kHz frame timestamps. Jitter moves 1/16 of the way toward each absolute timing difference. |
| Packet gaps | Missing data packets in observed video blocks before repair, plus skipped sequence ranges between blocks. The latter can include parity or packets the receiver discarded. Counts update on the next accepted block, so the last block is excluded. This is an estimate, unsuitable for calculating a wire loss percentage. |
| FEC shortfalls | Observed blocks where missing data exceeded the received parity available for forward error correction. Entirely skipped blocks have no repair sample. |
| Frame gaps | Missing frame numbers at the decoder, including frames skipped during recovery. This can increase even when the transport reports no packet gaps. |
| Delivery pauses | First-packet intervals at least 50 ms longer than the change in sender timestamps. An idle host with matching timing and the burst that follows a pause do not add extra counts. |
| Host avg / decode avg | Mean nonzero host processing time reported by Sunshine and local decode time including optional sharpening and MetalFX. Overlapping reference decodes share the time spent submitting and waiting for their batch. Hidden frames usually skip processing and lower the mean. A dash indicates unavailable data. |
| Display wait avg / max | Mean and longest wait from queuing a processed image to renderer submission. Physical scanout is outside this interval. |
| Burst frames | Submissions of the earlier frame in a close pair. The second can still be replaced. |
| Renderer busy | Times the renderer could not take a sample, even after a needed flush. The newest frame stays available for retry. |
| Renderer drops | Replacements, catch-up skips, failed submissions and processing surface shortages. Images a hidden window never needed are left out. The terminal's skipped total includes them and any pending frames at shutdown. |
| Catch-up skips | Older frames decoded for reference but skipped before scaling and display to reach a newer complete frame. |
| Rejected / pool | Failed submissions and skips when all six processing surfaces were in use. Subtract these two counts and catch-up skips from drops to find replacements. |
| Audio underruns | Times the output device needed more audio than was buffered. `--mute` keeps sound on the host. |
| Audio queue | Decoded sound remaining after the latest device pull. This is one sample of the local queue. Host processing and audio hardware latency are separate. |
| Silence added | Total duration of unfilled device requests after startup, including the wait to restart. Encoded silence and samples that Opus reconstructed do not count. |

If incoming FPS is high and renderer FPS low, compare decode time and display
wait with the 8.33 ms frame interval at 120 Hz. Try disabling video processing and
check the display refresh rate. If both rates fall, check host processing
time, RTT and packet gaps together before changing the bitrate.

## Picture detail at 10 Mbps

An offline comparison used a three-second 4K pan across a synthetic skyline,
foliage and a faster-moving road. The encoder target was 4.908 Mbps, the
video share observed in one 7 Mbps Sunshine request. All eight H.264 clips
averaged 4.88–4.91 Mbps. The test resized with Lanczos before encoding
with x264 `veryfast`, zero latency, CBR and a one-sixth-second buffer.

The Mac converted each decoded frame to sRGB, applying MetalFX to sub-4K
frames. Sharpening was off. The test compared 45 common timestamps at
3840 × 2160 with the uncompressed reference, using luma SSIM on 8 × 8
blocks. Higher scores mean closer agreement. Each cell gives **mean /
10th percentile**. The latter indicates how the harder frames held up.

| Source size | 60 fps | 120 fps |
|---|---:|---:|
| 720p | 0.770 / 0.764 | 0.758 / 0.745 |
| 1080p | 0.787 / 0.778 | 0.765 / 0.731 |
| 1440p | 0.792 / 0.758 | 0.742 / 0.679 |
| 4K | 0.766 / 0.698 | 0.680 / 0.673 |

1080p had the highest average at 120 fps. At 60 fps, 1440p had a slightly
higher mean and 1080p held up better on the harder frames. This one scene
doesn't measure perceived sharpness, input latency or hardware encoder
quality. Matching timestamps also omits the motion advantage of 120 fps.

## Lab results

The client was an M5 Max Mac with a 120 Hz display. A disposable Linux VM ran
Sunshine with software H.264 encoding and a 120 Hz synthetic scene. Three
scrolling layers, moving targets, a crosshair, small fixed text and a frame
counter filled a virtual display matching each requested size. A guest-only
egress queue added 20 ms delay and limited throughput to 10 Mbps (usually
72 packets) or 60 Mbps (220 packets). The Mac and other networks were unchanged.

### Connecting to Sunshine in 0.4.1

Play and Resume can read the app list and host status together. Before
resuming, Bloodmoon checks the status again if it is more than 100 ms
old. During encrypted stream setup, the client can open the next TCP
connection early. It still sends one request at a time.

This test resumed a running synthetic desktop at 1080p120, H.264 and
7 Mbps with 4K MetalFX. An isolated Sunshine host limited its outgoing
traffic to 10 Mbps. Each row shows the mean of two trials per build,
reversing the order for the second pair. The clock started when we ran
the client. It stopped at the first picture submitted to the renderer,
before the display showed it.

| Added host delay | Previous client | Faster setup |
|---|---:|---:|
| 20 ms | 810 ms | 671 ms |
| 65 ms | 1,927 ms | 1,416 ms |

In a separate test at 20 ms, the guest discarded the first TCP packet
of the second setup connection. The handshake took 200 ms with the
combined changes. Earlier trials without the change took 1.32 s.
These times cover setup only. They do not predict latency during play.

To model losing the Mac's address, we told the test client the address
was gone and blocked the old stream's traffic inside the guest. The gap
between pictures fell from 11.68 s to 6.59 s in one run per build. A
separate test exposed a tradeoff. When the address came back at 3.81 s,
the client had already started reconnecting. The next picture arrived at
5.45 s. A brief pause alone does not trigger this early reconnect.

### Catching up while upscaling in 0.4.1

The first picture after a Wi-Fi pause can already be out of date. When a
processed 120 fps SDR stream has at least four more frames waiting, the
Mac can start decoding references while finishing one image on the GPU.
This helps the next current picture arrive sooner. It cannot shorten the
network pause itself.

We replayed generated 1080p120 H.264 video at 7 Mbps with simulated
10 Mbps delivery, a 40 ms round trip and periodic interruptions. The Mac
used VideoToolbox and MetalFX to produce 4K output for a test renderer.
Timing starts at the first delivery after each pause and ends at submission
of a frame at most 25 ms old by its source timestamp. Each run alternated
the two paths, reversing the order in the next run.

| Pause | Samples per path | Previous median | New median | Previous p95 | New p95 |
|---|---:|---:|---:|---:|---:|
| 70 ms | 24 | 14.7 ms | 13.6 ms | 25.8 ms | 19.6 ms |
| 100 ms | 24 | 17.2 ms | 16.2 ms | 26.1 ms | 26.4 ms |
| 140 ms | 24 | 24.4 ms | 15.3 ms | 29.3 ms | 19.4 ms |
| 275 ms | 48 | 33.0 ms | 25.9 ms | 38.1 ms | 32.9 ms |
| 315 ms | 24 | 36.6 ms | 26.2 ms | 48.9 ms | 39.9 ms |

After a 275 ms pause the first, usually stale, picture arrived in 9.8 ms
instead of 8.6 ms. With 2 ms of extra GPU wait, 69 of 72 pauses had a
current picture within 50 ms, up from 31. Adding 5 ms overwhelmed both
paths. In 37 of 48 cases the new path still had no current picture after
300 ms. The old path missed that deadline 46 times.

The 315 ms row uses runs without missed refresh ticks. Under heavy CPU
load, three other runs missed 71 to 129 ticks each and overflowed the queue
two or three times. These tests use a simulated link and renderer. The
screen and input devices add their own delays.

### Time to a current picture after a pause

The first picture after a pause may still show old action. In the
1080p120 to 4K test described below, the first submission arrived about
4–5 ms after delivery resumed with either decoder. We also timed how long
it took for a submitted picture to get within 25 ms of normal timing.
We aligned the sender's 90 kHz timestamps to the Mac's clock using the
median offset at decoder input from 0.6 to 2.6 seconds into each run.

Both builds used Auto. Each row covers 21 pauses per build in one paired
run. Times are **median / 95th percentile**, measured from the end of the
pause to renderer submission. They exclude the pause and physical scanout.

| Receiver pause | Serial decode (30e5ce9) | Overlapping skipped references |
|---|---:|---:|
| 50 ms | 13.4 / 14.4 ms | 11.3 / 14.1 ms |
| 115 ms | 20.7 / 23.0 ms | 13.0 / 13.8 ms |
| 155 ms | 28.0 / 31.7 ms | 14.9 / 20.3 ms |
| 198 ms | 30.3 / 36.0 ms | 21.8 / 26.4 ms |
| 225 ms | 36.3 / 39.1 ms | 22.9 / 27.4 ms |

Neither build had frame gaps in these runs. The small difference at 50 ms
varied in repeat tests. Without pauses, the builds submitted 119.7 and
119.8 fps respectively. Overlapping reference
decodes helps the Mac catch up when the complete frames are already
waiting. It cannot restore missing packets or fill a gap in delivery.

### Longer interruptions on a 10 Mbps link in 0.4.1

If a burst overflows the queue of complete video frames, the decoder can
lose its references and need a new keyframe from the host. That round trip
costs more on a slower route. Bloodmoon now lets a fast decoder keep up to
40 frames at 120 fps or 20 at 60 fps during a burst when the measured round
trip is at least 40 ms. It starts decoding immediately. The
[queue limits](architecture.md) still apply to large and fragmented frames.

To isolate this change we used the same decoder in both builds, a generated
1080p H.264 pan at 7 Mbps and MetalFX output at 4K. The guest limited the
link to 10 Mbps and added the one-way delay shown below. A test hook paused
the Mac receiver every 524 ms after three seconds. Audio and input were off.
Each cell gives the median recovery time in two 13-second runs with the
build order reversed. Each run had 19 complete pauses. As above, timing
starts when delivery resumes and ends at a submission within 25 ms of normal.

| Source | Guest delay | Pause | Previous limits | With burst headroom |
|---|---:|---:|---:|---:|
| 120 fps | 45 ms | 275 ms | 69.8, 68.9 ms | 27.2, 24.9 ms |
| 120 fps | 65 ms | 315 ms | 89.8, 89.1 ms | 33.6, 32.9 ms |
| 60 fps | 65 ms | 275 ms | 107.4, 105.1 ms | 22.6, 22.2 ms |

Each run went from 19 queue overflows to zero. Both builds reported zero
packet gaps. The pause itself remains visible. At 65 ms guest delay, a
355 ms pause still overflowed both queues. Recovery took about 89 ms in
both builds. With steady delivery, both received 119.7 fps at 120 fps.
If the decoder slows down abruptly, its recent speed can overestimate
what it can handle, which can delay recovery.

### Reconnecting at a lower rate in 0.4.1

On a 10 Mbps link, the **Adapt bitrate** option can lower the request
from 7 to 5.25 to 3.938 Mbps. Bloodmoon needs a new stream each time.
Reducing the wait after teardown by half a second shortened that gap.

We used an isolated Sunshine host with a generated motion pattern. The
test requested H.264 at 120 fps and triggered both reductions in each run.
The table shows the median time between the last frame submitted to the
renderer at one rate and the first at the next. It excludes display scanout.

| Delay added to traffic from the host | Video setting | Changes per build | Previous wait | Shorter wait |
|---|---|---:|---:|---:|
| 1 ms | Fixed 1080p | 4 | 1,182 ms | 690 ms |
| 20 ms | Auto and 4K MetalFX | 6 | 1,759 ms | 1,209 ms |
| 65 ms | Auto and 4K MetalFX | 4 | 2,911 ms | 2,430 ms |

All 28 reductions resumed video. A separate loopback test delayed the app
list and host status by 350 ms each. Cancelling before or during either
check stopped recovery before the client sent a resume request.

### Recovering after packet loss on a busy Mac in 0.4.1

The worker that requests a fresh frame after a lost packet now runs at the
same priority as the media threads. Four paired loopback tests at 120 fps
and 5 ms round trips kept all 18 cores busy for 1.4 seconds at a time.
The 95th percentile for a request to reach the host fell from 25.7 to
8.6 ms. The gap between good frames fell from 42.4 to 25.8 ms at the same
percentile. With idle cores, the median gap was about 26 ms either way.

### Recovery after a Wi-Fi pause in 0.4.0

These 14-second comparisons isolated late delivery. The 10 Mbps guest
queue held up to 1,000 packets. Starting three seconds in, a test hook
paused the Mac's video receive thread every 524 ms. Both builds used a
screen display link behind the active window, requested 7 Mbps at 1080p120
and scaled to 4K with MetalFX. Version 0.3.1 used a fixed resolution and
0.4.0 used Auto. Input and audio were off. Each cell compares **0.3.1 → 0.4.0**.

| Pause | Frame gaps | Incoming FPS | Submitted FPS |
|---|---:|---:|---:|
| None | 0 → 0 | 119.9 → 120.0 | 119.8 → 120.0 |
| 115 ms | 0 → 0 | 119.3 → 119.9 | 97.8 → 98.1 |
| 155 ms | 482 → 0 | 86.6 → 119.3 | 86.1 → 91.5 |
| 198 ms | 590 → 0 | 78.4 → 118.6 | 78.0 → 83.8 |

All eight runs reported zero packet gaps. With a longer burst, the old
decoder queue could discard an entire series of frames and wait for a new
keyframe. Version 0.4.0 kept the references and skipped rendering stale
frames. The display still freezes during a long pause. At 275 ms the
bounded queue overflowed 21 times and 779 frame numbers went missing.
A separate steady 60-second run on 0.4.0 submitted 7,199 frames (119.9 fps)
with zero frame gaps and 7.02 Mbps average received media.

To isolate processing time, a second test fed the Mac hardware decoder
the same H.264 pan in groups of 14 frames with 18 ms between groups.
Each build processed 200 groups across three runs, taking each available
output immediately. The per-run median time to the newest 4K image ranged
from 47–68 ms on 0.3.1 and 20–36 ms on 0.4.0. The sampled pixels on the
final images had matching checksums. This excludes network and display time.

Bloodmoon does not generate intermediate frames. An exploratory test of
[VideoToolbox interpolation](https://developer.apple.com/documentation/videotoolbox/vtlowlatencyframeinterpolationconfiguration)
needed two input frames and averaged 8.61 ms for one 1080p intermediate
frame over 60 warm calls on uniform inputs, before scaling. That already
exceeded a 120 Hz refresh interval on this Mac. It could not fill a pause
before the next source image arrived.

### Bursts on a 10 Mbps connection

The standalone 0.2.0 and 0.3.0 apps each ran four 20-second trials per
frame rate. Both used 1080p H.264 in view-only mode, requested 7 Mbps and
left audio on the host. Scaling and sharpening stayed off. The order
alternated within each pair of trials. Before every run, the VM reset its
10 Mbps queue and added a 20 ms delay. To deliver packets in bursts, it
used slots of 24–36 ms at 60 fps and 12–18 ms at 120 fps (seed 8). Live
scheduling still varies.

| Source | Version | Incoming FPS | Submitted FPS | Drops / decoded | Mean wait |
|---|---|---:|---:|---:|---:|
| 60 fps | 0.2.0 | 60.1 | 54.8 | 459 / 4,875 | 4.11 ms |
| 60 fps | 0.3.0 | 60.0 | 58.5 | 146 / 4,854 | 7.10 ms |
| 120 fps | 0.2.0 | 119.9 | 110.3 | 809 / 9,683 | 2.17 ms |
| 120 fps | 0.3.0 | 119.9 | 117.9 | 195 / 9,681 | 3.82 ms |

Rates and queue waits are arithmetic means of the four session summaries.
Counts are totals. Dropped frames here had already reached the Mac decoder.
Pending frames at shutdown are excluded from the drop counter. The 16 runs
reported zero packet gaps and zero missing frame numbers.

The measured wait starts after video processing. Keeping a second frame
during a burst can increase this wait while reducing gaps between submissions.
These results cover a moving test scene on the local VM. Game frame pacing,
compression and network loss on an internet route can all change the result.

### Sustained 4K output

The 0.3.0 app requested 120 fps and a 7 Mbps stream for one minute per row
with the same view-only and audio settings. The guest display matched the
requested source size. Sharpening was enabled throughout. Only the sub-4K
inputs used MetalFX. The burst runs used the
12–18 ms slots above. The other runs had the same 20 ms delay and 10 Mbps cap
with no added slots. The guest used the default software encoder thread
count unless marked otherwise.

| Source | Delivery | Received media | Incoming FPS | Submitted FPS | Decode / wait |
|---|---|---:|---:|---:|---:|
| 1080p | Steady | 6.74 Mbps | 120.0 | 120.0 | 3.44 / 0.24 ms |
| 1080p | Bursts | 6.73 Mbps | 119.9 | 118.7 | 3.47 / 2.58 ms |
| 1440p | Steady | 6.88 Mbps | 120.0 | 119.9 | 4.01 / 3.83 ms |
| Native 4K, default | Steady | 1.52 Mbps | 53.3 | 53.4 | 3.77 / 0.19 ms |
| Native 4K, 8 threads | Steady | 6.69 Mbps | 120.0 | 120.0 | 3.83 / 5.83 ms |
| Native 4K, 8 threads | Bursts | 6.62 Mbps | 118.8 | 116.9 | 3.78 / 2.01 ms |

None of these runs reported packet or frame gaps. The first native 4K run
was limited by the host. With sharpening off, separate 25-second runs on
0.2.0 and 0.3.0 received 57.4 and 54.0 fps respectively. The guest was
drawing at 120 fps. Setting Sunshine's `min_threads` to 8 on this 14-vCPU
VM brought incoming FPS back to 120 on the steady link. Setting it to 2
for 15 seconds dropped incoming FPS to 52.4 again. This comparison concerns
the lab's software H.264 encoder. A hardware encoder needs its own test.

The counters measure renderer submissions. They cannot establish how many
distinct frames reached the panel or how sharp a game will look.

### Starting audio on Sunshine in 0.4.1

Bloodmoon requests audio as soon as the handshake succeeds. If packets
have already queued, it drains the initial burst and starts playback with
a complete group. The [receiver](architecture.md) keeps Moonlight’s
original startup behavior for GeForce Experience.

The test used a continuous tone, a generated 1080p120 scene at 7 Mbps,
MetalFX output at 4K and a 10 Mbps limit. We measured from the start of
the streaming handshake to the first block with sound in a simulated
48 kHz stereo device. Each read took 240 frames. Here are the medians
from four pairs per row, alternating which build ran first.

| Added delay from the host | Previous start | Earlier request |
|---|---:|---:|
| 1 ms | 1,049 ms | 72 ms |
| 20 ms | 1,184 ms | 376 ms |
| 65 ms | 1,509 ms | 1,048 ms |

With 20 ms of delay and packets arriving in 40 ms batches, the first two
seconds had 52 cutouts before and 10 after, across 12 streams per build.
Six used 240 frames per read and six used 512. Whole runs had 52 and 16
cutouts respectively.

There is a timing tradeoff. In a separate test with the same bursts, we
matched changes in the tone to flashes in the submitted picture. The 95th
percentile of the absolute difference rose from 23 to 38 ms with 240-frame
reads and from 27 to 52 ms with 512-frame reads. These times exclude the
speakers and panel. They describe startup and the next few seconds.

### Audio drift and stalls in 0.4.1

The buffer now responds to repeated short pauses. In a 126-second
simulation with a 50 ms pause every five seconds, cutouts fell from 25
to 4 and average buffering grew by 11 ms. With 45 ms pauses, cutouts
fell from 21 to 5 and buffering grew by 8 ms. This test isolated the
buffer change before the clock corrections below.

Small differences between the sender and output device clocks can drain
or fill a healthy audio queue. In a four-hour simulation with 5 ms packets
and 512-frame stereo pulls, a host clock 0.005% fast caused 35 abrupt trims.
At 0.005% slow the queue ran dry 23 times and inserted 733 ms of silence.
With small rate corrections, both runs finished without a trim or underrun.

The effect on an unstable connection varies. Across 19,280 simulated traces
with interruptions, 4,993 had less silence, 13,904 were unchanged and 383
had more. A separate review found one eight-minute run with 104 ms more
silence. These were synthetic timing tests. They cannot establish how a
game sounds or whether its audio and video stay in sync.

### Mouse and keyboard timing in 0.4.1

With a high polling rate, the input sender used to spend up to a
millisecond waiting for more movement with a click or key already queued.
In 0.4.1 either event wakes it. With 2,000 synthetic moves per second,
the 95th percentile for a click to reach the local transport went from
about 1.49 ms to under 0.01 ms. For a key it fell from 1.25 to 0.013 ms.
Each figure is the median over two absolute and two relative runs. The
click suite sent 3.7% more movement packets and the key suite sent 2.6%
more. At 500 and 1,000 Hz, ordinary input already took about 0.01 ms.
These measurements exclude the network, host and display.

A second test followed every click and key change through Moonlight's
ENet transport to a receiver on the same Mac. It compared the original
batching waits with both wakeups enabled. Movement continued throughout
each run. The table shows the median of four runs' 95th percentiles,
with two absolute and two relative runs at each mouse polling rate.

| Mouse polling rate | Previous wait | With click and key wakeups |
|---|---:|---:|
| 500 Hz | 0.112 ms | 0.111 ms |
| 1,000 Hz | 0.118 ms | 0.122 ms |
| 2,000 Hz | 1.266 ms | 0.114 ms |
| 4,000 Hz | 1.251 ms | 0.114 ms |
| 8,000 Hz | 1.210 ms | 0.089 ms |

Both builds delivered all 644 key changes, 632 button changes and 62,000
movement samples, including movements sent together in one packet.
At 1,000 Hz, movement timing varied enough to warrant 20 more pairs of
runs. Of 24,000 moves per build, 1,373 took at least 1 ms before the
change and 723 afterward. Total input packets rose by 2.1% in this set.
Loopback timing excludes the trip to the PC, the game and physical
display refresh.

### Recurring Wi-Fi pauses in 0.3.1

The [stereo test](../tests/audio.c) withholds 140 ms of synthetic Opus
audio every 520 ms and releases it all at once. For both 5 and 10 ms
packets, two underruns occurred during the first two pauses. The next
eight pauses played through. The test then checks that the queue drains
from 140 to 30 ms without another underrun, hard trim or channel mix-up.

A separate local comparison sent synthetic 5 ms stereo packets through
the Moonlight audio receiver on loopback. The sender used about 130 seconds
of Wi-Fi socket byte counters, normalized to the duration of the sample.
Each increase released a batch of packets at the sampling time. The output
device requested 512 frames at 48 kHz. The test excluded initial warm-up.

| Build | Underruns | Silence added |
| --- | ---: | ---: |
| 0.3.0 | 325 | 23.54 s |
| 0.3.1 | 21 | 0.73 s |

In the 0.3.1 run, queued audio averaged 151 ms and peaked at 200 ms.
This delay can be audible relative to video. Socket samples group packets
and include repair traffic, so this replay approximates the timing. It
cannot measure perceived audio quality or live audio/video sync. Replaying
the six earlier device traces below produced the same underrun counts,
silence totals and average queue lengths as 0.3.0.

### Audio under packet loss in 0.3.0

After repeated underruns, keeping a little more repaired audio can prevent
a cycle of discarding a burst and running dry in the next gap. In 0.3.0,
the initial 10 ms reserve and first recovery stayed unchanged. A second
underrun raised the recovery reserve from 20 to 30 ms for the rest of the session.

For five native 4K trials with 1% random packet loss, a local probe saved
the write cursor and requested frame count at each Core Audio pull. It
recorded no sound. Four trials had 12–18 ms delivery slots. One had no
slots. There were no producer overflows. Replaying the same 110 seconds
of requests through both compiled callbacks gave these totals.

| Policy | Underruns | Silence after startup | Mean queued audio |
|---|---:|---:|---:|
| Fixed 20 ms recovery | 95 | 2,515 ms | 21.76 ms |
| 30 ms after a second underrun | 15 | 428 ms | 38.85 ms |

The queue column measures audio remaining after full pulls. The silence
column counts unfilled samples after playback first started, including
recovery. In a separate 25-second control with bursts and no injected loss,
both callbacks produced identical counts, with one underrun each. These
tests measure continuity and buffering. They do not assess sound quality.

### Final app with stereo

The app copied from the local 0.3.0 disk image streamed the same native
4K scene with stereo enabled, sharpening on and eight encoder threads in
the VM. All three runs used a 120 fps target, a 7 Mbps request and a 10 Mbps
link. The last two added 12–18 ms packet bursts. Only the last injected
random packet loss.

| Delivery | Duration | Media | Incoming FPS | Submitted FPS | Frame gaps | Audio underruns |
|---|---:|---:|---:|---:|---:|---:|
| Steady | 60 s | 6.68 Mbps | 120.1 | 120.0 | 0 | 0 |
| Bursts | 30 s | 6.60 Mbps | 120.2 | 118.7 | 0 | 0 |
| Bursts and 1% loss | 30 s | 6.68 Mbps | 114.6 | 109.8 | 188 | 5 |

The 10 Mbps limit held in all three tests. A link can still lose frames
even with bandwidth to spare. Check the packet and frame gaps before
changing the playback settings.

### Earlier 0.2.0 measurements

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

### Replaying uneven frame arrivals

To isolate the display queue, a local test used real Core Media samples,
a simulated clock and an always-ready renderer. Each run fed 600 frames
at the requested rate. The test swept 60 equally spaced phases between
the source and display clocks. Each callback had 3 ms left until its
target and decoder wakes ran immediately. The table gives submissions per
second of source time and mean wait for submitted frames in milliseconds.

| Source | Arrival pattern | 0.2.0 FPS / wait | 0.3.0 FPS / wait |
|---|---|---:|---:|
| 60 fps | Steady | 60.00 / 8.33 | 60.00 / 8.33 |
| 60 fps | Alternating delay | 45.49 / 6.38 | 59.99 / 11.71 |
| 60 fps | Random delay | 52.73 / 6.83 | 55.87 / 8.69 |
| 120 fps | Steady | 120.00 / 4.17 | 120.00 / 4.17 |
| 120 fps | Alternating delay | 97.95 / 2.96 | 119.98 / 5.86 |
| 120 fps | Random delay | 109.36 / 3.08 | 114.32 / 3.93 |

Alternating delay held back every other frame by 60% of one frame period.
Random delay ranged from zero to 95% of a period, using the same sequence
for both builds. The extra frame trades some wait for fewer replacements
during bursts. Queue wait excludes decoding, network time and scanout.
Separate slower-display tests at 60 → 48 Hz, 120 → 60 Hz and 120 → 100 Hz
never selected the earlier sample of a pair.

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

### Sharpening on the Mac

With sharpening enabled, the same 16 clips produced 7,680 decoded frames
and 7,564 renderer submissions. All 16 produced 3840 × 2160 sRGB surfaces.
The rate between the first and last submission was 120.0–120.1 fps. The
counts include startup, when the decoder can finish several frames before
the first submission. Separate 1080p replays with MetalFX off retained the
original dimensions with and without sharpening.

To check the filter in isolation, the Mac converted the first 60 frames of
each 1080p clip targeting 5.2 Mbps to 8-bit sRGB with the same Core Image
path. Only the Metal sharpening pass changed between samples. On horizontal
pixel pairs with a starting luma difference of 20–90 code values, the mean
difference rose from 48.04 to 53.92 for HEVC and 47.88 to 53.83 for AV1.
No color channel changed by more than eight values. Luma stayed unchanged
where the center and four adjacent pixels spanned at most six values.
This measures local contrast on a test pattern. Sharpening can also make
compression errors stand out. Judge the effect during motion.

The small lettering in the native 4K H.264 test above barely changed.
Sampling every twelfth frame of the 10 Mbps clip for 120 samples, the median
difference between text and background rose from 106.5 to 107.6 on a 0–255
scale. Both passes used the same sRGB conversion. When this much detail is
lost, try a lower source resolution or frame rate first.
