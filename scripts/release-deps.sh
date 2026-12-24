#!/bin/bash
# Called by release.sh in a fresh staging directory. Verify the download
# cache on every run so each build uses the same source archives.
set -euo pipefail
cache=$1
prefix="$PWD/sdk"
cmake="$CMAKE"
export CC=/usr/bin/clang
export CFLAGS="-O2 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
export LDFLAGS="-Wl,-headerpad_max_install_names"
jobs=8
mkdir -p "$prefix/licenses" "$cache"

source_archive() {
    local url=$1 sha=$2 file
    file="$cache/$(basename "$url")"
    if [[ ! -f $file ]]; then
        curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 "$url" -o download
        echo "$sha  download" | shasum -a 256 -c -
        mv download "$file"
    fi
    echo "$sha  $file" | shasum -a 256 -c -
    tar xf "$file"
}

source_archive https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz \
    809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
source_archive https://curl.se/download/curl-8.24.0.tar.bz2 \
    ceb3210eb2fb7b7fe7f461fb128da4eb7e71214717d7418ecfd01149041e7822
source_archive https://ftp.osuosl.org/pub/xiph/releases/opus/opus-1.6.1.tar.gz \
    6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1
source_archive https://code.videolan.org/videolan/dav1d/-/archive/1.5.5/dav1d-1.5.5.tar.bz2 \
    afc5378daba30eafd11d7b4f0ec863270d7b175f38393a2e1e0ff76f3a45c8b9

(
  cd openssl-3.5.10
  ./Configure darwin64-arm64-cc --prefix="$prefix" --openssldir=/etc/ssl --libdir=lib \
    no-tests no-module no-legacy no-autoload-config shared
  make -j"$jobs" build_libs
  make install_dev
  cp LICENSE.txt "$prefix/licenses/OpenSSL.txt"
)
build_cmake() {
  local project=$1
  shift
  "$cmake" -G Ninja -S "$project" -B "$project/build" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_NAME_DIR="$prefix/lib" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
    -DBUILD_SHARED_LIBS=ON -DBUILD_TESTING=OFF "$@"
  "$cmake" --build "$project/build" --parallel "$jobs"
  "$cmake" --install "$project/build"
}
build_cmake curl-8.24.0 -DBUILD_CURL_EXE=OFF -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF \
    -DCURL_USE_PKGCONFIG=OFF -DCURL_USE_CMAKECONFIG=OFF -DCURL_USE_OPENSSL=ON -DOPENSSL_ROOT_DIR="$prefix" \
    -DOPENSSL_INCLUDE_DIR="$prefix/include" -DOPENSSL_SSL_LIBRARY="$prefix/lib/libssl.dylib" \
    -DOPENSSL_CRYPTO_LIBRARY="$prefix/lib/libcrypto.dylib" -DUSE_LIBIDN2=OFF -DUSE_NGHTTP2=OFF \
    -DCURL_USE_LIBPSL=OFF -DCURL_USE_LIBSSH2=OFF -DCURL_ZLIB=OFF -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF \
    -DCURL_DISABLE_LDAP=ON -DCURL_DISABLE_LDAPS=ON -DCURL_DISABLE_FILE=ON
cp curl-8.24.0/COPYING "$prefix/licenses/curl.txt"
build_cmake opus-1.6.1
cp opus-1.6.1/COPYING "$prefix/licenses/Opus.txt"
meson setup dav1d-1.5.5/build dav1d-1.5.5 --prefix="$prefix" --libdir=lib --buildtype=release \
    -Denable_tools=false -Denable_tests=false
meson compile -C dav1d-1.5.5/build -j "$jobs"
meson install -C dav1d-1.5.5/build
cp dav1d-1.5.5/COPYING "$prefix/licenses/dav1d.txt"
