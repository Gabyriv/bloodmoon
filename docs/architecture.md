# Where Bloodmoon uses Blood

The Mac app and CLI share one executable. Blood makes decisions that can be
tested without a Mac window, a network connection or a live audio device.
The platform code owns object lifetimes, threads and calls to system APIs.
The pinned Moonlight core owns the wire protocol.

| Path | Blood owns | Native code owns |
| --- | --- | --- |
| Stream setup | Presets, which formats the Mac and Sunshine share, app selection, launch versus resume and validation of the negotiated mode | VideoToolbox capability queries, the display and the Moonlight configuration |
| Computers | Address validation, saved record names, Bonjour targets and limits, selection and pairing steps | DNS-SD handles, localized sorting, Keychain access, file permissions, key pairs and certificates, HTTP and XML |
| Recovery | When to leave a lost address, which attempts qualify for a retry, backoff delays, the pause between looks for a host, the limit on a recovery and the reset interval | Sleep and wake notifications, cancellation, session teardown and revalidation of the original pairing |
| Delivery | Link budget, media rate, sender-relative jitter, sequence and repair gaps, congestion backoff | Moonlight queue observations, RTP byte counters, connection state, RTT and the statistics overlay |
| Video | H.264, HEVC and AV1 framing, refresh range, burst timing, frame submission decisions, timers and stall detection | VideoToolbox, pixel buffers, HDR tags, Core Image, Metal, MetalFX, frame handoff, display link and renderer |
| Audio | Whole-packet admission, ring offsets, startup, recovery, trimming and underrun accounting | Opus, interleaved PCM storage, acquire/release cursor publication, device copies and silence |
| Controls | Modifier chords, held keys, mouse buttons, repeated positions, motion remainders, gamepad axes and slot selection | AppKit event delivery, cursor capture, controller objects and Moonlight sends |

## Native boundary

[The generated C header](../native/bloodmoon.h) lets Clang build the bridge
before linking the executable. Run `./probe.sh` to compare it with the pinned
compiler's output. After an intentional change to a Blood export, generate
the declarations with the following command in a built checkout. Review the
diff, copy the reviewed header into `native/` and rebuild. Keep the file name
the same for the include guard.

```sh
blood build --release --emit cdylib --emit-header .build/bloodmoon.h -o .build/input-test.dylib
diff -u native/bloodmoon.h .build/bloodmoon.h
```

The audio initialization call returns a direct C callback for the device
thread. Blood 0.0.22 emits an opaque function pointer for this mutable
argument. Keep the `AudioPull` typedef in [audio.c](../native/audio.c) in
sync with `AudioCallback.pull` in [audio.blood](../src/audio.blood).
The callback must stay bounded and allocation-free. A trap in a
`signal_safe` callback terminates the process. The callback receives the
consumer's own state and snapshots of both cursors. Borrowing the entire
PCM array across the call would conflict with simultaneous producer writes.

Moonlight submits audio directly on its audio receive thread. The pinned
core's optional 30-packet queue can discard a whole burst on overflow.
The [Opus callback](../native/audio.c) never waits for the device. It
either publishes a complete packet into the 16,384-frame stereo ring or
drops it if the ring is full. The receiver exits before decoder cleanup.

Moonlight names each of its threads on that thread. A
[build hook](../native/moonlight.cmake) on that call moves `VideoRecv`,
`VideoDec`, `AudioRecv` and `ReqIdrFrame` to the user-interactive QoS class,
so they no longer run below another app's user-initiated work. `ReqIdrFrame`
sends the keyframe request that ends a frozen picture. It sleeps the rest of
the time. Moonlight’s other threads stay at the default class. Recheck these names
before updating moonlight-common-c.

The [playout callback](../src/audio.blood) normally starts with a device
pull plus 10 ms of audio. On Sunshine, if the first nonempty pull sees
20 to 40 ms in one batch, the callback can wait
up to 25 ms for the next write. This avoids playing a fragment followed
by silence on links that deliver 40 ms of sound at a time. It allows a
60 ms backlog plus 20 ms of headroom so two 40 ms batches can fit.
Normal catch-up resumes after two seconds without a 20 ms gap. A late
device start can look like a burst and add up to 25 ms on a smooth link.

On devices that ask for at most 240 frames at a time, a steady sequence
of single 5 ms packets can leave just 10 ms in reserve at first sound.
If every pull since the first packet has seen one such packet, the callback
waits one extra pull (at most 5 ms) once it reaches the usual threshold.
If the next packet is late it still starts on that next pull. An empty
interval, a larger packet or two packets at once cancels this extra wait.
Hosts that report a GFE version keep the original startup behavior.

After one underrun the callback restarts with 20 ms in reserve and
after a second with 30 ms. A backlog above twice the recovery reserve
normally trims to the reserve. After repeated underruns the consumer
counts device frames requested while the write cursor stays still. If
the queue runs short during a pause of at least 40 ms, the consumer can
keep the longest such pause plus 20 ms, capped at 180 ms. A further
20 ms of headroom avoids frequent trims. The larger allowance applies to
audio that arrives late. It never increases the restart requirement.

After two seconds without a 20 ms pause, the callback gradually releases
excess backlog. It consumes one extra frame per 64 output frames until
the queue returns to 30 ms. The native output linearly interpolates both
channels with the same phase and advances the cursor only after reading
all input. Ordinary pulls still use a direct copy. Video and input run
independently of this recovery.

Short pauses often come back every few seconds, and each return could run
the queue dry again. If an allowance of 70 ms or less begins within 30
seconds of the last one ending, it is released after 30 steady seconds
instead of two. Pauses are measured in whole device pulls, so one extra pull
still counts. Larger allowances always use the two seconds.

The host and the output device can run at slightly different rates.
Blood watches the low and high points of the queue over each second.
After three stable seconds it can slow consumption when the queue risks
running dry, or speed it up before an abrupt trim. A swing above 16 ms,
an underrun, a hard trim or a burst hold restarts the observation period.
A steady 10 ms queue stays at its starting depth. After an underrun, the
callback protects the restart reserve. After 30 seconds without a large
swing, underrun or burst hold, it can speed up while the queue is within
2 ms of a trim. After three quiet minutes, it can start within 10 ms and
gradually return to the reserve. A trim alone does not reset these timers.
Otherwise a fast host clock could keep disabling its own correction.
Rebuilding a low queue can prevent a dropout that would have warned the
burst recovery policy. For the next 30 seconds, one real underrun followed
by at least 40 ms without a write is enough to retain a late burst. The
correction itself never counts as lost audio or increases the restart reserve.

The [renderer](../native/audio.c) adjusts by one input frame per 1,024
output frames while correcting. It carries the fractional position across
device pulls and uses the same cubic interpolation for both channels.
It saves the last consumed stereo pair before releasing the ring space
and clamps lookahead to the published samples. With no correction pending,
normal playback still copies the samples directly.

The pinned core normally clears its queue and asks for a keyframe if 15
compressed frames are already waiting. At 120 fps, 125 ms of delayed
delivery can reach this limit. Two [build hooks](../native/moonlight.cmake)
apply only to completed video units. The [producer](../native/network.c)
stores the last 15 enqueue timestamps. When 15 new units arrive within
50 ms, a 120 fps stream can hold up to 30 units. Each unit above 15 must
fit in 128 KiB and 512 fragments. A steady stream backed up behind a slow
decoder still triggers normal overflow recovery.

Asking for a keyframe costs a round trip. On a link measuring at least
40 ms, the receiver can keep up to 40 units at 120 fps or 20 at 60 fps
if the Mac has recently decoded quickly. The [decoder](../native/video.m)
times non-keyframes that started without a backlog, from input to image,
before optional processing. [Blood](../src/pacing.blood) needs at least
12 samples of 1.8 ms or less in the last 16. The same burst, size and
fragment limits still apply. Missing measurements keep the usual limits
of 30 and 15. The receiver never waits to fill the queue.

The serial decoder takes the pending count before decoding each unit.
Blood lets the first frame after a pause through. With two or more newer
frames already waiting, it skips output work on intermediate references
until a source interval has elapsed or no newer frame is waiting. Every
unit still reaches VideoToolbox. The last frame in a burst bypasses the
optional pair so it can displace stale output immediately.

At 120 fps, a visible stream with at least three newer units can submit
up to six of those intermediate references to VideoToolbox asynchronously.
Blood must already have chosen to skip each image. The decoder copies at
most 128 KiB of input per reference because the caller reuses the bytes as
soon as the call returns. The callbacks count successful decodes and never
publish an image. The serial decoder waits for all of them at the batch
limit, before a synchronous frame and on teardown. A failed or missing
completion breaks the reference chain, so decoding restarts on a keyframe.
The first frame after a pause and the newest frame still decode synchronously.

The decoder publishes up to two owned samples. A short lock protects the
handoff and one wake request. The renderer, GPU and surface releases stay
outside the lock. A new frame displaces the oldest if both slots are full.
The main thread checks readiness again after a flush. A busy renderer keeps
only the newest frame until the next refresh or replacement.

[Blood's pacing policy](../src/pacing.blood) uses the negotiated frame period.
Two compatible samples can share successive refreshes if they arrived less than
three quarters of a period apart. When choosing, the first must be less than
one period old and the second at most half a period old. The display targets
must keep up with the source within 5%. A solo sample never waits for a pair.
After a missed refresh, renderer stall or format change, the newest wins.
An empty refresh up to 250 ms after the last submission can arm one wake
when a frame arrives, until 1 ms before the display deadline.
The main thread invalidates the wake on a new refresh or disconnect.
A hidden window may suspend its display link, so the timer can still present
and monitor decoder progress. A visible window requires renderer progress.

Each player holds one macOS activity from its first displayed frame until its
window is hidden or it begins to disconnect. The activity stops idle display
and system sleep. The player checks it when playback starts, on occlusion
changes and on the timer, but begins or ends it only when that state changes.

While macOS reports the window as not visible, a stream with sharpening or
MetalFX still decodes every frame but keeps only the newest source image.
Blood allows one processed output per timer tick, about ten a second instead
of one per frame. A background queue does that work and the main thread
presents the result, so the last image before a pause also reaches the layer.
Showing the window requests the kept image at once. A lock around the GPU
work orders it with the decoder, and the next frame the decoder queues
replaces it. Work requested by an earlier session, or cancelled by a
disconnect, never starts. A full surface pool keeps the image for another
try. HDR, streams without processing and everything before playback starts
use the normal path.

The optional SDR [processor](../native/upscale.m) belongs to a single stream.
Core Image converts the clean aperture to sRGB. Sharpening uses a Metal pass
on the source and its four nearest neighbors. It limits the luma adjustment
to the local range and eight code values per channel, suppressing the effect
in low-contrast areas. MetalFX, when selected, scales into a private texture
and blits to the output. Otherwise sharpening writes directly to that surface.
Visible output waits for the GPU in the synchronous VideoToolbox callback,
except in a deep burst. If more than three newer units are waiting at 120 fps
once a picture is decoded, its output moves to a serial queue and the decoder
submits the next references meanwhile. One output at most overlaps. The next
picture outside a reference batch, a keyframe and the decoder's reset wait
for it before they queue, keep or release anything, so order is unchanged. A
failure surfaces there and restarts decoding on a keyframe. The overlapped
image itself can appear slightly later. Streams at 60 fps never overlap.

At most six BGRA output surfaces are allocated. If they are all in use, the
decoder can release the older pending sample and retry once. It skips up to
three consecutive frames under pressure. A fourth miss or a processing error
disables the effect for this stream and publishes the source image.
Pointer coordinates still use the negotiated stream size.

## Measuring delivery

The CMake [hook](../native/moonlight.cmake) redirects only the call to
`RtpvAddPacket` in `VideoStream.c`. The [observer](../native/network.c)
calls the pinned queue exactly once with the original packet and returns
its result. When the first packet of a new block is accepted, Blood compares
the previous block's counters and sequence boundary with the new block.
No packet data is retained. Recheck these queue fields and their reset
timing before updating moonlight-common-c. Its public video repair counters
are unused in this revision.

The receive, decoder and status callbacks share a short lock around the
delivery snapshot. Decode, rendering and transport calls happen outside the
lock. The main thread reads RTP bytes and the RTT estimate between successful
start and stop, even with the overlay hidden. Decode time, replaced frames
and audio underruns are published separately with atomics. The main thread
owns submission timing and the last submitted image dimensions. See
[streaming measurements](streaming.md) for definitions and test limits.

For per-frame timing, add the **os_signpost** instrument and enable dynamic
tracing for the `io.github.gabyriv.Bloodmoon` subsystem. Match frame
numbers across input, decode completion, queuing, replacement and submission
or rejection. Input includes the first packet and complete frame timestamps
in Moonlight microseconds. Display refresh events give the remaining time
to the target. These markers contain no pixels, audio or host addresses.

## Saved pairings

[The state store](../native/state.m) uses a generic password in the
[macOS file-based Keychain](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains).
Each account combines the host address and port with a random UUID. The
value contains the client ID, certificate, private key, server pin and HTTPS
port. The library lists filenames without reading credentials.

A lock on the private state directory serializes app and CLI changes.
Migration validates the record and certificate/key match, creates a fresh
Keychain item, reads it back and atomically replaces the legacy file with
a version 2 reference. A failed write attempts to remove the new item.
Settings updates check the UUID under the same lock, so a delayed write
cannot recreate a forgotten pairing or overwrite a replacement’s settings.

For a library refresh, a launch or a resume, the worker reads `/serverinfo`
and `/applist` together. Both HTTPS requests use the same client certificate
and server pin, with separate response buffers and request IDs. The first
one to fail ends both. Sunshine answers them in turn, so the app list starts
first and the second reply has 5 seconds from the first. The library waits for both valid responses and a
recognized pairing. Cancelling wakes the worker for both requests. Launch and
resume always read again. Only after both responses arrive, and the selected
app, the host state and the codecs pass their checks, do they send the one
request that changes anything. That request never overlaps another.

Sunshine refuses `/launch` while any app runs, but `/resume` ignores the app ID
and joins whichever one is running. If the app list arrives more than 0.1
seconds after the state, another client could have changed apps meanwhile, so
the worker reads the state again before `/resume`. All of an attempt's reads
still share 10 seconds, as they would one after another.

## Interrupted streams

The library retains the original app ID, title and pairing reference for
the session. [Blood](../src/recovery.blood) sets a bounded retry schedule.
The library waits for connection teardown, then rechecks the pairing,
app list and running app on each attempt. Every retry uses `/resume`.
After an intentional bitrate reduction the first check starts half a second
after teardown. A network loss or wake still waits a full second, including
a wake during a reduction. Further retries use the same schedule in both cases.

Moonlight binds each stream socket to the local address it chose at connect. If
the Mac loses that address, for example with an unplugged dock while Wi-Fi stays
up, the stream freezes until Moonlight gives up after 10 seconds. From the second
second without a new picture, the player checks whether macOS still
[lists the address](../native/network.c). If not, it tries a TCP connection to the
host's RTSP port from whichever address macOS picks now. A route alone isn't
enough, since a default route also claims to reach a VPN that just closed. After
[3 seconds](../src/recovery.blood) the player leaves a lost address if the host
answered. Without an answer it keeps waiting as before. A silent stream whose
address is still there never leaves early.

An address that returns within the 3 seconds leaves the stream untouched. One
that returns just after costs about a second more than waiting. A stream leaves
early only after 15 seconds of playback, so an address that keeps coming and
going can't cause one reconnect after another. The terminal commands don't
reconnect, so they always wait.

The host may still hold the old session because it missed the disconnect.
Sunshine through 0.23.1 can then refuse another session. Until 12 seconds
after the last picture, a failed start costs no retry attempt. The first
picture from the new stream ends that grace period. If no picture arrives,
the normal search and retry limits count from the original timeout.

If the user closes the window during an encrypted RTSP handshake, Sunshine
can hold the unfinished setup for its ping timeout. Bloodmoon closes the
window immediately and remembers the pairing reference, app ID and time
in memory. A new Play tries immediately. If the same app is running on
the same pairing and the encrypted handshake fails again within 10 seconds,
Bloodmoon offers a cancellable wait until just past Sunshine’s default
timeout. It rechecks the pairing, title and running app before one resume,
without the mouse movements that wake the display on a manual start.
A custom host timeout can outlast this wait. Closing a window by itself
never starts this retry.

Moonlight gets the numeric address of the HTTPS peer that answered the
authenticated launch or resume. This avoids probing a different address
for a multi-address name. If libcurl cannot supply a usable address, or
IPv6 needs an interface scope, Moonlight resolves the original name.
The peer address is never saved for the next attempt.

Sunshine listens on IPv4 only by default. If its name also has an IPv6 address
and a firewall drops those packets, libcurl waits 200 ms before trying IPv4.
Each request opens a new connection, so a launch would wait again after its
reads. When the status read had to wait like this, `/launch` or `/resume` goes
straight to the address that answered. The URL keeps the name, and every
connection still checks the pin. The reads, the library and pairing always use
libcurl's normal order. If the address goes away before the attempt ends, Play
sends the request through a normal lookup instead, but only if there was no TCP
connection and libcurl sent no HTTP. This happens at most once per attempt and
adds up to 5 seconds if the address went silent. A recovery never does it, so
its attempts keep their 20-second limit and use the retries below.

After a wake or an outage the network often needs a few seconds. If
`/applist` or `/serverinfo` never gets a TCP connection, nothing can have
changed on the host, so the same attempt starts over after half a second. This
search lasts for the first 32 seconds of a recovery. It reads the pairing again
before each look, so a host that returns still goes through every check. A
refusing host sees at most 63 pairs of connections in that time, or 64 after a
bitrate reduction. When a host stays silent, each look keeps its 5-second
timeout so a slow handshake can finish. The kernel repeats the SYN
meanwhile. That makes at most 7 tries.

The window covers hosts that return within 30 seconds. A refusing host then
meets a try within half a second, and a silent one meets the try that starts at
31 seconds (30.5 after a reduction). A read that finds no host later ends
its attempt, and the remaining attempts make one try each.

After the first wait, other failures use delays of 2, 4 and 8 seconds.
That includes a read that connected and every failure of `/resume`, even a refused
connection. One attempt therefore never sends `/resume` twice.

All attempts share one limit of 100 seconds without a stream. An attempt starts
only if its slowest course of 20 seconds still fits. The limit leaves room for
four attempts that each take their longest, 95 seconds with the delays. A host
that stays away ends the recovery sooner: after about 46 seconds if it refuses
connections and 65 if it is silent. Time spent starting or playing a stream
doesn’t count. A wake or a stable stream starts both times over.

libcurl can wait for DNS even after a transfer ends. A response from one
address family can arrive while the other lookup is still running. For
hostnames, the worker detaches both requests and moves cleanup of the
multi handle to a background queue. This keeps **Cancel**, quitting and
the next connection responsive during pairing, library refresh, stream
setup and recovery. Literal IPv4 addresses skip DNS.

Before announcing a video packet size, the [RTSP worker](../native/rtsp.c)
matches Moonlight’s selected local address to an active macOS interface,
including the scope for IPv6. If the match is ambiguous or the MTU is
unknown, the core’s choice stands. [Blood](../src/network.blood) counts the
base IP, UDP and maximum RTP headers against the MTU. A packet that would
exceed it falls back to the 1,024-byte budget used by remote IPv4 streams.
The core accounts for video encryption inside that budget. Recheck the order
of address selection, remote caps and SDP generation when updating Moonlight.

While connecting to RTSP, waiting to retry a refusal or reading a reply, the [handshake
worker](../native/rtsp.c) checks Moonlight’s interruption flag between
waits of at most 25 ms. Each wait keeps its original overall deadline.
The worker owns its socket until cleanup. A thread-local flag confines
this behavior to the handshake.

Moonlight sends seven RTSP requests in order, each on a new TCP connection.
With Sunshine, the worker starts the next connection as soon as it has the
current one, so only the first adds a round trip. Sunshine gives a socket its
launch session on accept and sets no limit on how long it may stay idle. The
worker uses this spare only if it is connected, has nothing to read and is
under a second old. Otherwise it closes it before sending anything and calls
the core's connect, with its errors, retries and time limit. A request that
was sent is never sent again. No connection is opened after the one for PLAY,
and none outlives the handshake. Other hosts get one connection at a time.
Recheck the number of requests when updating Moonlight.

Moonlight sends its first audio ping during SETUP and repeats it every 500 ms.
Sunshine only registers the session at ANNOUNCE, ignores earlier pings and
captures no sound until one matches. The core also discards the first 500 ms of
audio, because GFE sends a backlog. With Sunshine that is live sound. Once the
handshake succeeds, the [RTP hooks](../native/rtp.c) send the audio ping at
once. Both streams then ping every 100 ms, ten times in all, before returning
to 500 ms. The audio receiver discards what reached the socket before it
started, plus any burst still arriving, until 3 ms pass without a packet or
500 ms are up. A [forced include](../native/audio_stream.h) for `AudioStream.c`
passes the hook the core’s own drop count, and the hook clears it. The last
packet of the backlog still goes to the core’s queue. That skips the rest of
its FEC block and plays the next block whole.

This applies only if the version from `/serverinfo` ends in a negative number,
which is how the core recognizes Sunshine. GFE and Sunshine releases that still
report GFE’s version keep the core’s pings and its 500 ms discard. Each
handshake clears the state first, so a failed or cancelled connection leaves
nothing behind. When updating Moonlight, check that both ping loops still call
`PltSleepMsInterruptible`. `probe.sh` only checks that the hooks are linked, but
[audio-start.c](../tests/audio-start.c) runs the core’s real audio receiver.

When the stream stops, the [RTP hooks](../native/rtp.c) wake the interrupted
audio and video workers. On macOS, read shutdown needs a connected socket.
Each interrupted receiver gets a loopback UDP peer for that shutdown. No
datagram is needed. A failed wake falls back to the existing 100 ms timeout.
The core still joins the workers and closes each socket. When updating
Moonlight, check that both streams interrupt their receiver before the first
join and keep its socket open through the last join. The control connection
still drains final input and waits for the host to acknowledge disconnection.

Sleep invalidates the timer and cancels outstanding work. Wake can arrive
before teardown finishes, so both paths check for a pending resume. Closing
a stream or cancelling a retry clears the session.

Moonlight can wait two seconds for a vanished host to acknowledge a
disconnect. When the user closes a windowed stream in the active app, the
library returns at once with **Disconnecting…** while teardown
finishes in the background. The library stays busy and offers no action until
the player’s completion runs. It ignores **⌘W** in that state, since a repeated
press is meant for the stream. **⌘Q** still quits after teardown. Streams that
end for any other reason, close in the background or run in full screen bring
the library back only at completion. The CLI has no library.

The [rate controller](../src/network.blood) needs four consecutive bad
intervals after settling. The library can opt in to two reductions. Because
the pinned core negotiates bitrate during setup, each change goes through
the same guarded resume path. Transport retries and wake keep the reduced
rate. With Auto resolution the library computes the new source size from
that rate, preserving FPS, codec selection and HDR. Fixed resolutions
ignore the size policy. Ending the session clears the reduction without
touching the paired preferences.

At startup Moonlight calls `LiSendMouseMoveEvent` twice to wake the display.
[The build hook](../native/moonlight.cmake) redirects those calls in `Connection.c`
to a thread-local guard. Only a manual interactive start permits them.
The normal user input path stays separate. The build checks that the pinned
core references the guard, and the input test exercises both policies.

Moonlight combines mouse movements for up to one millisecond. Its single
sender also handles clicks and keystrokes. The macOS bridge wakes that
sender when Moonlight accepts a button or key, including a retried release.
A button closes both motion batches in the pinned core. A key leaves them
open, so later movement can still join the batch ahead of it. The sender
resumes waiting once the last button or key reaches the control stream.
The count resets before each connection. Queue order, rejected sends and
text input delays stay with Moonlight. Recheck the one-millisecond waits,
button and key packet types and channels in `InputStream.c` on upgrade,
especially if adding pen input, which Bloodmoon doesn't send.

**Forward gamepads** is a per-computer library preference. When off, the
input bridge skips controller enumeration and hotplug observers on every
capture. Keyboard and mouse handling stays active. The launch request
starts with an empty controller mask in either mode.

The [gamepad patch](../native/gamepad.patch) applies to a build copy of
`InputStream.c`. A change in the active controller mask ends a batch, so a
neutral pad can disconnect and reconnect without losing the removal.
Sunshine gets a typed arrival followed by the current state from
[the bridge](../native/controllers.m). If only the arrival fits in the queue,
the bridge retries just the state. Legacy hosts still get the core’s neutral
arrival. When updating the core, review both changes and run the
[queue test](../tests/controller-queue.m) with the new queue capacity.

## Phase 5D review of moonlight-common-c

The review covered the entry points used at
[`b926036`](https://github.com/moonlight-stream/moonlight-common-c/tree/b9260364ceec3cdf41cd617aab11a7a0bdbdbc6c).
Keep the submodule unmodified for this phase.

- **Pairing and identity.** Keep key generation, certificate verification
  and challenge processing together in Moonlight. Blood controls when to
  show the PIN, when to cancel, and when a verified identity may be saved.
  The native request loop feeds failed transfers back to the core so it can
  request cleanup. A new implementation would need interoperability tests
  for each supported host and pairing failure mode.
- **Connection and input.** Keep RTSP negotiation, packet sequencing,
  recovery, encryption and input queues together. They share a connection
  lifetime and worker threads. Blood can change input behavior and the
  offered codecs without taking over those threads. Reconsider transport
  replacement if a measured problem needs a change inside the protocol.
- **Small helpers.** The UDP port lookup is the probe's check that the C
  library is linked. The launch query advertises the linked core's protocol
  version. Copying either value into the caller would hide changes when the
  submodule is updated.

## Checking a migration

Run `./probe.sh`, `blood test --release` and `python3 tests/host.py` in both
checkouts. The native checks cover actual callbacks with an in-memory audio
sink, local input sends, Bonjour advertisements and a renderer that stays
busy for twelve refreshes. The loopback fixture exercises the CLI and AppKit
with temporary credentials.

For a live comparison, use an isolated host running the same moving scene.
Use the same Mac, display, network and stream settings. Alternate builds
and repeat each run to expose changes in host load and refresh timing.
For example, with Desktop already running on a paired test host, run

```sh
.build/bloodmoon resume studio.local Desktop --view-only --codec h264 --fps 120 --seconds 30
```

Check delivery, decode and submission counts separately. Compare mean wait
from decode output to renderer submission and check the audio counters.
These measurements exclude physical scanout and controller-to-display latency.
