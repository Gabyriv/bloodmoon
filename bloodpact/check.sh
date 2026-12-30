#!/bin/sh
set -eu
cd "$(dirname "$0")"
blood=${BLOOD:-blood}
mkdir -p .build
if [ "$(uname -s)" = Darwin ]; then
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-$(sw_vers -productVersion | cut -d. -f1,2)}"
    ssl=${OPENSSL_ROOT_DIR:-$(brew --prefix openssl@3)}
    cc -Wall -Wextra -Werror -O2 -I"$ssl/include" -c dtls.c -o .build/dtls.o
    ar rcs .build/libbp.a .build/dtls.o
    ln -sfn "$ssl/lib/libssl.dylib" .build/libbp-ssl.dylib
    ln -sfn "$ssl/lib/libcrypto.dylib" .build/libbp-crypto.dylib
fi
"$blood" check
"$blood" lint
"$blood" test
"$blood" build --release -o .build/bloodpact
python3 test.py
