#!/bin/sh
# Keep the optional Tailscale dependencies out of the Bloodpact build.
set -eu
cd "$(dirname "$0")/.."
test -x .build/bloodpact || { echo 'Run ./check.sh first.' >&2; exit 1; }
mkdir -p .build/path-lab
cp lab/compare_test.go .build/path-lab/
cd .build/path-lab
cat >go.mod <<'MOD'
module bloodpact.local/lab

go 1.27.4

require tailscale.com v1.106.8
MOD
export GOWORK=off TS_DISABLE_PORTMAPPER=true TS_NO_LOGS_NO_SUPPORT=true
go test -mod=mod -count=1 -timeout=3m -v .
