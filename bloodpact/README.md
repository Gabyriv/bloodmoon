# Bloodpact

Bloodpact is the Phase 10 connection experiment for Bloodmoon. It asks how
often a controller-sized message gets a timely reply while the other computer
sends a stream of synthetic video packets. Use the same peer and workload on
two routes. The client tries one route at a time.

The engineering target is **native 3840 × 2160 at 120 distinct frames per
second** on unreliable links, including in-flight Wi-Fi and a dial-up stress
case. An upscale, a repeated frame or an interpolated frame earns no credit.
Phase 10 measures transport and the cost of encoded frames. It never captures a
screen, forwards input, starts a game or changes Bloodmoon or Sunshine settings.

## Run locally

On an Apple Silicon Mac, use the same Blood 0.0.22, Apple Clang and OpenSSL 3
installation as [Bloodmoon](../README.md#build-and-verify), plus Python 3 for
the tests. From this directory run

```sh
./check.sh
.build/bloodpact --help
```

The check builds the executable and tests it on loopback with disposable
keys. It exercises both path orders, rejected keys, missing packets, silent
peers and offline frame budgets. Use `BLOOD` and `OPENSSL_ROOT_DIR` to
override the compiler and OpenSSL paths. The normal build has no Tailscale
dependency.

## Compare two reachable addresses

Generate a new key in a private directory for each experiment. Copy just
that key to the other machine over a trusted private channel. On a Mac the
key file must belong to you, with no group or other access. On Windows use a
private folder. Delete both copies when finished. Never reuse a pairing key.

```sh
(umask 077 && openssl rand -out .build/trial.key 32)
```

Replace both example addresses with the **same** host's LAN and Tailscale
IPv4 addresses. First run the sender on that host, then the measurement
client on the other computer. On Windows substitute `bloodpact.exe` and the
local key path.

```sh
# Sender
.build/bloodpact serve .build/trial.key 192.168.1.42:48100 100.80.1.42:48100

# Client
.build/bloodpact compare .build/trial.key 192.168.1.42:48100 100.80.1.42:48100 \
  --profile link10 --seconds 10
```

- The sender binds only to the specified addresses. It waits up to 90 seconds
  for the first path and 15 seconds for the next, then exits. Each socket
  accepts one attempt. Run both commands again with `--reverse` on the client
  to control for test order. One unreachable path still lets the client try
  the other.
- For a single route, give `serve` one address and use `probe KEY IP:PORT`.
  The default is ten seconds. The client can request 1–60 seconds per path.
- The path names come from argument order. Confirm the routes on your machines.
  A [Tailscale path](https://tailscale.com/docs/reference/connection-types)
  can itself be direct UDP or relayed. Across separate networks an address
  must already be reachable. This prototype has no NAT traversal, relay or
  discovery service. Use trusted test networks. Do not expose a public listener.
- The first datagram selects the peer for that socket. Unrelated traffic can
  consume an attempt. OpenSSL authenticates each peer with the shared 32-byte
  key over DTLS 1.2 using ECDHE-PSK and ChaCha20-Poly1305. Only authenticated
  requests start a workload. There is no plaintext fallback.

## Workloads and results

A group models one encoded frame split across datagrams. Each tick also
sends one small ping in the other direction. The client measures its echo
on a single monotonic clock. This measures transport and scheduling. Actual
controller, game, encoder, decoder and display delays are outside the test.

| Profile | Groups/s | Payload per group | Media payload/s |
| --- | ---: | ---: | ---: |
| `link10` | 120 | 8 × 912 bytes | 7,004,160 bits |
| `plane` | 120 | 600 bytes | 576,000 bits |
| `dialup` | 10 | 360 bytes | 28,800 bits |

Profiles set the offered traffic. Only the optional lab below shapes a link.
The sender skips expired ticks and pauses media after 1.5 seconds without a
new ping. A new ping resumes the current schedule. Traffic stays bounded even
if the connection disappears. A blocked DTLS write has a single 50 ms retry
budget. If that budget expires the trial fails.

The client emits a JSON line per path. Exit 0 means each trial produced a
receipt, at least one echo and one complete group. Exit 1 means a trial
failed. Exit 2 indicates invalid arguments or trace data.

- Compare `pings` and `echoes` before interpreting `rtt_p50_us`, `rtt_p95_us`,
  `rtt_p99_us` and `rtt_max_us`. Only unique replies contribute to latency.
- Compare `scheduled_packets`, `sent_packets` and `received_packets` to separate
  sender skips from packets missing at the receiver. A missing final receipt
  leaves the sent count unknown. The sender waits up to three seconds for
  its first ping and skips ticks before that ping's sequence number. The
  receiver allows that startup window plus 1.5 seconds beyond its schedule.
  A receipt shortens the wait to 250 ms after the later of the receipt and
  the scheduled end.
- `complete_groups` needs every fragment. `advancing_groups` excludes old
  groups that finish after a newer one. `max_gap_us` includes startup after
  the handshake and silence through the nominal end. `late_groups` counts
  advancing groups at least 50 ms behind their best observed transit time,
  relative to the sender's schedule. It includes sender scheduling delay.
  None of these counters establishes that a frame reached the display.

## Reproduce the isolated comparison

With Go 1.27.4 or newer available, run `./lab/run.sh`, then
`BLOODPACT_REVERSE=1 ./lab/run.sh`. The first run downloads the pinned
Tailscale test dependency and its Go dependencies. The lab starts its own
temporary coordination and relay services on loopback and two in-memory
tsnet peers. It checks for direct UDP before and after trials. It needs no
tailnet login, administrator privileges or changes to network settings.

Both paths use the same forwarding and rate model for seven seconds each.
The shaper accounts for encrypted packets plus inner IPv4/UDP headers.
Outer tunnel overhead and real radio behavior are outside this model.

| Scenario | Down / up | Added delay each way | Disturbance |
| --- | --- | ---: | --- |
| `link10` | 10 / 1 Mbps | 5 ms | None |
| `plane` | 1 Mbps / 256 kbps | 110 ms | Hold downstream for 350 ms at one second, drop both ways from 2 to 4.4 seconds |
| `dialup` | 56 / 33.6 kbps | 70 ms | None |

The plane scenario is a repeatable stress case. The dial-up rates use the
[ITU V.90 ceilings](https://www.itu.int/rec/T-REC-V.90/en). These are
synthetic tests on one computer. Repeat on actual endpoints before choosing
a route for playback.

## Test the native 4K120 budget

Feed the checker a constant-rate clip containing one encoded frame per
packet. This reads only lengths and stream metadata. Confirm separately
that the source renders distinct native frames and the decoder displays them.

```sh
ffprobe -v error -select_streams v:0 \
  -show_entries packet=size:stream=width,height,avg_frame_rate,nb_frames \
  -of csv clip.mp4 | .build/bloodpact budget
```

The checker requires one 3840 × 2160 stream labeled 120/1 and a matching
frame count of 1–7,200. It models one frame every 8.33 ms. Each packet holds
up to 912 media bytes and adds 65 bytes for Bloodpact, DTLS, UDP and IPv4.
A FIFO carries unfinished work into the next interval. `missed_intervals`
counts frames whose last byte could not leave by the next frame. Even if
`fits_average` is true, a large keyframe can miss its deadline. The estimate
excludes audio, tunnel overhead, repair traffic and propagation delay.

At 56 kbps, each interval has about 58 bytes total. Even one empty packet
per frame exceeds that budget with this format. The 10 Hz dial-up workload
only checks reachability and timing. It cannot demonstrate native 4K120.

## Build a Windows test peer

On the Mac, put the x64 UCRT tools from LLVM-MinGW on PATH. Build OpenSSL 3
from its source directory for the same target, then run the Bloodpact cross
build from this directory.

```sh
# In the extracted OpenSSL 3 source directory
perl Configure mingw64 no-shared no-tests no-apps no-asm no-docs \
  --cross-compile-prefix=x86_64-w64-mingw32-
make -j4 build_libs

# In bloodpact/
WINDOWS_OPENSSL=/absolute/path/to/openssl-3.5.10 ./windows.sh
```

The script compiles Blood's Windows x64 LLVM IR and the socket bridge into
`.build/bloodpact.exe` with static OpenSSL. This is a console test peer.
It does not install a service, change firewall rules or require Sunshine.
