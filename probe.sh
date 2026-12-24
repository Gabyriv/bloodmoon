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

blood=${BLOOD:-blood}
cmake=${CMAKE:-cmake}
"$blood" --version
"$cmake" -S "$core" -B .build/moonlight-build \
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DOPENSSL_ROOT_DIR="${OPENSSL_ROOT_DIR:-$(brew --prefix openssl@3)}"
"$cmake" --build .build/moonlight-build --parallel

flags=(-Wall -Wextra -Werror -mmacosx-version-min=15.0)
xcrun clang "${flags[@]}" -I"$core/src" -c native/callback.c -o .build/callback.o
xcrun clang "${flags[@]}" -fobjc-arc -fblocks -c native/media.m -o .build/media.o
xcrun libtool -static -o .build/libbridge.a .build/callback.o .build/media.o

"$blood" check
"$blood" lint
"$blood" test
"$blood" build --release -o .build/bloodmoon
exec .build/bloodmoon
