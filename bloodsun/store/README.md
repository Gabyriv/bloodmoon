# Bloodsun for the Microsoft Store

The package installs the same x64 console executable for Start and the
`bloodsun.exe` execution alias. Its only restricted capability is
`runFullTrust` for a classic Win32 process running as the current user.
It requires no administrator privileges or startup task.

## Build

Use the [Bloodsun toolchain](../README.md) with the license files from the
Blood distribution intact. From `bloodsun`, run the following command in an
x64 Visual Studio Developer PowerShell with the Windows SDK installed.

```powershell
python -B build.py --msix
```

The Windows build uses MakeAppx. For cross-builds on macOS, put the
[Microsoft MSIX SDK](https://github.com/microsoft/msix-packaging)
`makemsix` tool on PATH. Build the SDK with packing and schema validation
enabled. Run `python3 -B build.py --msix` from the same directory.

The build reads the version from `AppxManifest.xml`. For an update, increase
one of the first three components and keep the fourth at zero. Leave the
Store identity, app ID and publisher unchanged. The checked-in PNGs are
rasterizations of `Bloodsun.svg` at 44, 50 and 150 pixels. The separate
300-pixel `AppTile.png` is for the listing.

The packager stages only the executable, manifest, three icons, notices and
privacy policy. It checks the inventory and compares extracted files against
the originals. The Windows pull request job runs this check without
uploading the MSIX or using any Store credentials.

## Distribution

The unsigned `.build/Bloodsun_<version>_x64.msix` is input to
[Partner Center](https://learn.microsoft.com/en-us/windows/apps/publish/publish-your-app/msix/upload-app-packages).
Microsoft handles signing after certification. For a private test, choose
**Private audience** before the first submission and use the authenticated
[private listing link](https://learn.microsoft.com/en-us/windows/apps/publish/publish-your-app/msix/visibility-options)
when it becomes available. The Store installs updates for eligible testers.

For each release, review the [privacy policy](../PRIVACY.md) against the
actual build, especially if adding network or capture features. Test the
Start menu selection, cancellation and the installed PowerShell alias on
Windows. Compare the pattern report against the standalone tool on the same
GPU. Cross-platform packaging tests cannot exercise Store installation,
Windows activation, the graphics driver or NVENC timing.
