#!/bin/sh
# Cross-build a self-contained x64 peer without copying Mac libraries.
set -eu
cd "$(dirname "$0")"
blood=${BLOOD:-blood}
cc=x86_64-w64-mingw32-clang
: "${WINDOWS_OPENSSL:?Set WINDOWS_OPENSSL to the absolute path of a static MinGW x64 OpenSSL 3 build}"
case "$WINDOWS_OPENSSL" in /*) ;; *) echo "WINDOWS_OPENSSL must be absolute" >&2; exit 1 ;; esac
mkdir -p .build
temp=$(mktemp -d .build/windows.XXXXXXXX)
trap 'rm -rf "$temp"' EXIT
"$blood" build --release --target windows-x64 --emit ir -o "$temp/ir"
"$cc" -O2 -Wall -Wextra -Werror -I"$WINDOWS_OPENSSL/include" -c dtls.c -o "$temp/dtls.o"
for unit in "$temp"/ir/*.ll; do
    "$cc" -O2 -Wno-override-module -c "$unit" -o "$temp/$(basename "$unit").o"
done
"$cc" "$temp"/*.o "$WINDOWS_OPENSSL/libssl.a" "$WINDOWS_OPENSSL/libcrypto.a" \
    -lws2_32 -lcrypt32 -lbcrypt -luser32 -ladvapi32 -lshell32 -ldbghelp -lgdi32 \
    -lsynchronization -o "$temp/bloodpact.exe"
mv "$temp/bloodpact.exe" .build/bloodpact.exe
