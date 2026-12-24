# Bloodmoon

An experimental macOS streaming client built with [Blood](https://github.com/anomalyco/blood)
and [Moonlight's streaming core](https://github.com/moonlight-stream/moonlight-common-c).

Phase 0 is a command-line interop probe. It decodes one local H.264 frame in hardware
and maps the decoded luma plane to a Metal texture. It needs no host, pairing keys,
network connection at runtime, or display window.

## Run the probe

Use an Apple Silicon Mac running macOS 15 or newer with the macOS SDK, Apple Clang,
CMake, OpenSSL 3 development files and [Blood 0.0.22](https://github.com/anomalyco/blood/releases/tag/v0.0.22).
The macOS arm64 Blood archive includes the compiler and its adjacent standard library.
Keep them together. If using Homebrew, `brew install cmake openssl@3` supplies the
native build dependencies.

```sh
git clone --recurse-submodules https://github.com/Gabyriv/bloodmoon.git
cd bloodmoon
./probe.sh
```

For an existing checkout, run `git submodule update --init --recursive` first.
The script resolves `blood` and `cmake` from PATH and OpenSSL through Homebrew.
Set `BLOOD` and `CMAKE` to executable paths or `OPENSSL_ROOT_DIR` to a custom
OpenSSL prefix to override those defaults.

The script compiles the pinned C library and bridge, checks and tests Blood, then
builds and runs the release executable. Run `.build/bloodmoon` to repeat the probe.
A successful run exits with status 0 and ends with

```text
Moonlight UDP video port: 47998
PASS: Moonlight callback fixture -> Blood -> VideoToolbox -> Metal
```

## What this exercises

1. Blood calls Moonlight's port lookup and VideoToolbox's hardware capability query directly.
2. A native worker thread initializes Moonlight's renderer callback table and invokes
   it locally with a synthetic decode unit containing the parameter sets and a keyframe.
3. Blood checks the Annex B headers, strips the start codes and passes borrowed byte
   slices to Objective-C. All calls finish before the worker's buffers expire.
4. VideoToolbox must use a hardware decoder. Core Video maps the resulting 64 × 64
   NV12 luma plane to an R8 Metal texture. A GPU blit copies it to a shared buffer.
   The probe checks all 4,096 luma samples against the expected white rectangle
   on a black background. The blocking readback is only for verification.

The fixture has exactly three entries with four-byte start codes and a single
26-byte picture NAL. This narrow path does not handle arbitrary streams.
A live Sunshine session, sustained playback, on-screen rendering, latency and
audio are still untested. The [Moonlight core](vendor/moonlight-common-c)
is a pinned GPL-3.0 submodule with its matching ENet and nanors revisions.


The probe links only the parts of the core it uses. A live connection will also
need the OpenSSL and Expat libraries on the final link line.
