#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

if [[ $(uname -s) != Darwin || $(uname -m) != arm64 ]]; then
    echo "Run this probe natively on an Apple Silicon Mac." >&2
    exit 1
fi

core=vendor/moonlight-common-c
if [[ ! -f $core/enet/CMakeLists.txt || ! -f $core/nanors/rs.c ]]; then
    echo "Initialize Moonlight with git submodule update --init --recursive" >&2
    exit 1
fi

# Homebrew bottles can target the local macOS minor release. Match their
# deployment target unless the caller selected a different compatible SDK.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-$(sw_vers -productVersion | cut -d. -f1,2)}"
blood=${BLOOD:-blood}
cmake=${CMAKE:-cmake}
openssl=${OPENSSL_ROOT_DIR:-$(brew --prefix openssl@3)}
curl=${CURL_ROOT_DIR:-$(brew --prefix curl)}
opus=${OPUS_ROOT_DIR:-$(brew --prefix opus)}
dav1d=${DAV1D_ROOT_DIR:-$(brew --prefix dav1d)}
if [[ ! -r $dav1d/lib/libdav1d.dylib || ! -r $dav1d/include/dav1d/dav1d.h ]]; then
    echo "Missing AV1 header parser. Install dav1d or set DAV1D_ROOT_DIR." >&2
    exit 1
fi
if [[ ! -r $opus/lib/libopus.dylib || ! -r $opus/include/opus/opus_multistream.h ]]; then
    echo "Missing libopus. Install opus or set OPUS_ROOT_DIR." >&2
    exit 1
fi
for library in "$curl/lib/libcurl.dylib" "$openssl/lib/libssl.dylib" "$openssl/lib/libcrypto.dylib"; do
    if [[ ! -r $library ]]; then
        echo "Missing $library. Install curl and openssl@3 or set CURL_ROOT_DIR and OPENSSL_ROOT_DIR." >&2
        exit 1
    fi
done
"$blood" --version
"$cmake" -S "$core" -B .build/moonlight-build \
    -DCMAKE_PROJECT_moonlight-common-c_INCLUDE="$PWD/native/moonlight.cmake" \
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" -DOPENSSL_ROOT_DIR="$openssl"
"$cmake" --build .build/moonlight-build --parallel
symbols=$(xcrun nm -ju .build/moonlight-build/libmoonlight-common-c.a)
for hook in _bm_wake_mouse _bm_input_wait _bm_send_input _bm_name_thread \
            _bm_queue_video_packet _bm_init_video_queue _bm_offer_video_unit \
            _bm_rtsp_handshake _bm_socket_poll _bm_rtsp_retry_wait _bm_rtsp_connect \
            _bm_audio_timeout _bm_video_timeout _bm_audio_join _bm_video_join _bm_ping_wait \
            _bm_audio_receive; do
    if ! grep -Fx "$hook" <<<"$symbols" >/dev/null; then
        echo "Missing Moonlight hook: $hook" >&2
        exit 1
    fi
done
# One name serves both streams. Losing either use would go unnoticed above.
if [[ $(grep -cFx _bm_ping_wait <<<"$symbols") != 2 ]]; then
    echo "Missing Moonlight hook: _bm_ping_wait in the audio or video stream" >&2
    exit 1
fi

# The SDK's SecureTransport curl cannot load the in-memory PEM key pair.
# Give the dylibs distinct names so Blood links the selected builds.
ln -sfn "$opus/lib/libopus.dylib" .build/libbm-opus.dylib
ln -sfn "$dav1d/lib/libdav1d.dylib" .build/libbm-dav1d.dylib
ln -sfn "$curl/lib/libcurl.dylib" .build/libbm-curl.dylib
ln -sfn "$openssl/lib/libssl.dylib" .build/libbm-ssl.dylib
ln -sfn "$openssl/lib/libcrypto.dylib" .build/libbm-crypto.dylib
flags=(-Wall -Wextra -Werror -O2 -I"$core/src" -I"$openssl/include" -I"$curl/include" -I"$opus/include" -I"$dav1d/include" -iquote native)
objects=()
for unit in rtsp rtp callback audio output network batch; do
    xcrun clang "${flags[@]}" -I"$core/enet/include" -c "native/$unit.c" -o ".build/$unit.o"
    objects+=(".build/$unit.o")
done
for unit in media endpoint state host stream statistics video format upscale controllers controls discovery artwork library; do
    xcrun clang "${flags[@]}" -fobjc-arc -fblocks -c "native/$unit.m" -o ".build/$unit.o"
    objects+=(".build/$unit.o")
done
xcrun libtool -static -o .build/libbridge.a "${objects[@]}"

"$blood" check
"$blood" lint
"$blood" test
# Exercise the actual Blood exports and native bridge with local Moonlight
# send functions. The test window stays off screen.
"$blood" build --release --emit cdylib --emit-header .build/bloodmoon.h -o .build/input-test.dylib
if ! cmp native/bloodmoon.h .build/bloodmoon.h; then
    echo "Blood exports changed. Review .build/bloodmoon.h and update native/bloodmoon.h." >&2
    exit 1
fi
xcrun clang "${flags[@]}" -I"$core/enet/include" tests/network.c .build/{network,rtsp}.o \
    .build/input-test.dylib -Wl,-rpath,@loader_path -o .build/network-test
.build/network-test
xcrun clang "${flags[@]}" -I"$core/enet/include" -Dclock_gettime_nsec_np=test_clock -Dpthread_cond_broadcast=test_wake \
    -Dpthread_cond_timedwait_relative_np=test_wait -Dpoll=test_poll tests/rtp.c native/rtp.c -o .build/rtp-test
.build/rtp-test
xcrun clang "${flags[@]}" tests/audio.c .build/audio.o "$opus/lib/libopus.dylib" \
    .build/input-test.dylib -Wl,-rpath,@loader_path -o .build/audio-test
if ! .build/audio-test 2>.build/audio-test.log; then
    cat .build/audio-test.log >&2
    exit 1
fi
xcrun clang "${flags[@]}" tests/audio-edges.c "$opus/lib/libopus.dylib" \
    .build/input-test.dylib -Wl,-rpath,@loader_path -o .build/audio-edges-test
.build/audio-edges-test
xcrun clang "${flags[@]}" -fobjc-arc -fblocks tests/input.m .build/{controls,controllers,callback,batch}.o \
    .build/input-test.dylib -Wl,-rpath,@loader_path -framework AppKit -framework CoreGraphics \
    -framework GameController -o .build/input-test
.build/input-test
xcrun clang "${flags[@]}" -I"$core/enet/include" -Dclock_gettime_nsec_np=test_clock -Dpthread_cond_signal=test_signal \
    -Dpthread_cond_timedwait_relative_np=test_wait tests/batch.c native/batch.c -o .build/batch-test
.build/batch-test
xcrun clang "${flags[@]}" -fobjc-arc -fblocks tests/discovery.m .build/{discovery,endpoint}.o \
    .build/input-test.dylib -Wl,-rpath,@loader_path -framework Foundation -o .build/discovery-test
.build/discovery-test
xcrun clang "${flags[@]}" -fobjc-arc -fblocks tests/video.m .build/{video,format,upscale}.o \
    .build/input-test.dylib -Wl,-rpath,@loader_path .build/libbm-dav1d.dylib -framework AVFoundation \
    -framework VideoToolbox -framework QuartzCore -framework Foundation -framework CoreGraphics \
    -framework CoreMedia -framework CoreVideo -framework Metal -framework MetalFX -framework CoreImage -o .build/format-test
.build/format-test
# Hold reference callbacks until the serial decoder waits, with a fixed
# clock so a slow test machine cannot change which frames are due.
xcrun clang "${flags[@]}" -fobjc-arc -fblocks tests/decoder.m native/video.m .build/{format,upscale}.o \
    -DCACurrentMediaTime=testMediaTime -DVTDecompressionSessionDecodeFrameWithOutputHandler=testDecode \
    -DVTDecompressionSessionWaitForAsynchronousFrames=testWait \
    .build/input-test.dylib -Wl,-rpath,@loader_path .build/libbm-dav1d.dylib -framework AVFoundation \
    -framework VideoToolbox -framework QuartzCore -framework Foundation -framework CoreGraphics \
    -framework CoreMedia -framework CoreVideo -framework Metal -framework MetalFX -framework CoreImage -o .build/decoder-test
.build/decoder-test
# Exercise migration rollback with simulated Keychain failures.
xcrun clang "${flags[@]}" -fobjc-arc -fblocks tests/state.m native/state.m .build/endpoint.o \
    -DSecItemAdd=testItemAdd -DSecItemCopyMatching=testItemCopy -DSecItemDelete=testItemDelete \
    .build/input-test.dylib .build/libbm-crypto.dylib -Wl,-rpath,@loader_path \
    -framework Foundation -framework Security -o .build/state-test
# Everything the app links, apart from its main function.
app_libs=(.build/libbridge.a
    .build/input-test.dylib -Wl,-rpath,@loader_path .build/moonlight-build/libmoonlight-common-c.a
    .build/moonlight-build/enet/libenet.a .build/libbm-{curl,ssl,crypto,opus,dav1d}.dylib -lexpat
    -framework Security -framework AppKit -framework CoreGraphics -framework GameController -framework Metal
    -framework VideoToolbox -framework CoreVideo -framework AVFoundation -framework AudioToolbox
    -framework CoreMedia -framework QuartzCore -framework MetalFX -framework CoreImage -framework IOKit)
# tests/host.py drives this off-screen window against its loopback fixture.
xcrun clang "${flags[@]}" -dynamiclib tests/lookup.c .build/libbm-curl.dylib \
    -install_name @rpath/lookup.dylib -o .build/lookup.dylib
xcrun clang "${flags[@]}" -fobjc-arc -fblocks tests/library.m .build/lookup.dylib "${app_libs[@]}" -o .build/library-test
# Keep the real input queue and stop at the transport, before any network I/O.
xcrun clang "${flags[@]}" -I"$core/enet/include" -fobjc-arc -fblocks -DsendInputPacketOnControlStream=observeInput \
    tests/controller-queue.m native/batch.c "${app_libs[@]}" -o .build/controller-queue-test
.build/controller-queue-test
# The first packet heard depends on the core's receiver as well as its hooks.
xcrun clang "${flags[@]}" -I"$core/enet/include" tests/audio-start.c "${app_libs[@]}" -o .build/audio-start-test
if ! .build/audio-start-test 2>.build/audio-start-test.log; then
    cat .build/audio-start-test.log >&2
    exit 1
fi
"$blood" build --release -o .build/bloodmoon

# Finder and the command line share the same executable and host records.
app=.build/Bloodmoon.app
mkdir -p "$app/Contents/"{MacOS,Resources} .build/Bloodmoon.iconset
cp native/Info.plist "$app/Contents/Info.plist"
plutil -replace LSMinimumSystemVersion -string "$MACOSX_DEPLOYMENT_TARGET" "$app/Contents/Info.plist"
xcrun clang "${flags[@]}" -fobjc-arc -fblocks -DBM_BUILD_ICON native/artwork.m -framework AppKit -o .build/draw-icon
.build/draw-icon .build/Bloodmoon.iconset
iconutil -c icns .build/Bloodmoon.iconset -o "$app/Contents/Resources/Bloodmoon.icns"
cp .build/bloodmoon "$app/Contents/MacOS/Bloodmoon"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "Built $app"
exec .build/bloodmoon probe
