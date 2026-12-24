# Where Bloodmoon uses Blood

The Mac app and CLI share one executable. Blood makes decisions that can be
tested without a Mac window, a network connection or a live audio device.
The platform code owns object lifetimes, threads and calls to system APIs.
The pinned Moonlight core owns the wire protocol.

| Path | Blood owns | Native code owns |
| --- | --- | --- |
| Stream setup | Presets, which formats the Mac and Sunshine share, app selection, launch versus resume and validation of the negotiated mode | VideoToolbox capability queries, the display and the Moonlight configuration |
| Computers | Address validation, saved record names, Bonjour targets and limits, selection and pairing steps | DNS-SD handles, localized sorting, file permissions, key pairs and certificates, HTTP and XML |
| Video | H.264, HEVC and AV1 framing, refresh range, frame submission decisions, sequence gaps, timers and stall detection | VideoToolbox, pixel buffers, HDR tags, atomic frame handoff, display link and renderer |
| Audio | Whole-packet admission, ring offsets, startup, recovery, trimming and underrun accounting | Opus, interleaved PCM storage, acquire/release cursor publication, device copies and silence |
| Controls | Modifier chords, held keys, mouse buttons, motion remainders, gamepad axes and slot selection | AppKit event delivery, cursor capture, controller objects and Moonlight sends |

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

The decoder publishes one owned frame. The main thread checks readiness
again after a flush. A busy renderer leaves the pending frame available
until the next refresh or replacement. An empty refresh during active playback
can schedule one more attempt up to 3 ms later, before the same display
deadline. A retry expires when the display link advances or disconnects.
A hidden window may suspend its
display link, so the timer can still present and monitor decoder progress.
A visible window requires actual renderer progress.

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
