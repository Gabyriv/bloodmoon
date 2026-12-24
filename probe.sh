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

# Homebrew bottles target the local macOS major release. Match their
# deployment target unless the caller selected a different compatible SDK.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-$(sw_vers -productVersion | cut -d. -f1).0}"
blood=${BLOOD:-blood}
cmake=${CMAKE:-cmake}
openssl=${OPENSSL_ROOT_DIR:-$(brew --prefix openssl@3)}
curl=${CURL_ROOT_DIR:-$(brew --prefix curl)}
for library in "$curl/lib/libcurl.dylib" "$openssl/lib/libssl.dylib" "$openssl/lib/libcrypto.dylib"; do
    if [[ ! -r $library ]]; then
        echo "Missing $library. Install curl and openssl@3 or set CURL_ROOT_DIR and OPENSSL_ROOT_DIR." >&2
        exit 1
    fi
done
"$blood" --version
"$cmake" -S "$core" -B .build/moonlight-build \
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" -DOPENSSL_ROOT_DIR="$openssl"
"$cmake" --build .build/moonlight-build --parallel

# The SDK's SecureTransport curl cannot load the in-memory PEM key pair.
# Give the three dylibs distinct names so Blood links the selected builds.
ln -sfn "$curl/lib/libcurl.dylib" .build/libbm-curl.dylib
ln -sfn "$openssl/lib/libssl.dylib" .build/libbm-ssl.dylib
ln -sfn "$openssl/lib/libcrypto.dylib" .build/libbm-crypto.dylib
flags=(-Wall -Wextra -Werror -O2 -I"$core/src" -I"$curl/include")
xcrun clang "${flags[@]}" -c native/callback.c -o .build/callback.o
objects=(.build/callback.o)
for unit in media host stream video; do
    xcrun clang "${flags[@]}" -fobjc-arc -fblocks -c "native/$unit.m" -o ".build/$unit.o"
    objects+=(".build/$unit.o")
done
xcrun libtool -static -o .build/libbridge.a "${objects[@]}"

"$blood" check
"$blood" lint
"$blood" test
"$blood" build --release -o .build/bloodmoon
exec .build/bloodmoon probe
