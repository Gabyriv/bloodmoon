# Developer PowerShell for VS, LLVM, Python 3 and Blood 0.0.22 on PATH.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Push-Location $PSScriptRoot
try {
    python -B build.py --msix
    blood check
    blood lint
    blood test
    & .\.build\bloodsun.exe --help
    # Use -l so the linker searches the SDK paths in the VS developer shell.
    clang -std=c11 -O2 -Wall -Wextra -Werror -I.build/include tests/windows.c native/convert.c -ld3d11 -ldxgi -ldxguid -luser32 -o .build/windows-test.exe
    & .\.build\windows-test.exe --warp

    # Link a second executable with the real Blood entry point and only
    # the test clock. The production binary has no test mode.
    $ir = Join-Path .build ("fixture-" + [guid]::NewGuid())
    try {
        blood build --release --emit ir -o $ir
        $units = (Get-ChildItem $ir -Filter *.ll).FullName
        clang -O2 -Wno-override-module @units tests/fixture.c -o .build/fixture.exe -luser32 -lws2_32 -lbcrypt -ladvapi32 -lshell32 -ldbghelp -lsynchronization
        python -B tests/check.py .build/fixture.exe
    } finally {
        if (Test-Path $ir) { Remove-Item -LiteralPath $ir -Recurse -Force }
    }
} finally {
    Pop-Location
}
