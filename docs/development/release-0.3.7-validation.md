# PS5PCEM 0.3.7 release validation

The feature range runs from `v0.3.6` through `bdd57f0` and contains 89
commits including merged history. Release preparation also corrects the
atomic replacement of the shared Vulkan cache index on Linux.

## Builds and tests

The packages use Zig 0.16.0, ReleaseFast and the x86-64-v3 CPU baseline.
The Windows build passed 22 of 22 steps and includes the pinned Microsoft
DXC runtime and notices. Both the launcher and runner report PE file and
product version 0.3.7. The `x86_64-linux-gnu.2.31` build passed 20 of 20
steps, including the Linux launcher test executable.

All 1,792 tests in the Windows ReleaseSafe run passed.

| Suite | Passed |
| --- | ---: |
| HLE | 760 |
| GPU | 335 |
| RDNA2 | 323 |
| Vulkan | 278 |
| D3D12 | 59 |
| Runtime | 17 |
| ZArchive | 12 |
| Launcher | 5 |
| FFPFSC | 3 |

One earlier run read a left-stick value of 132 in an HLE test that expects
128 for a neutral controller. All 760 HLE tests passed on a fresh run with
default input. The complete run above used `PS5_INPUT_MODE=scripted` to
isolate it from live controls.

The native D3D12 hardware probes passed on an RTX 3070 Ti. Vulkan checks
covered transient storage, upload rollover, descriptor reuse, bounded vertex
fetches and vector-only buffer loads. The alpha preservation check compared
all 65,536 half-float alpha patterns with four source values and produced
byte-identical RGBA output.

## Linux checks

The first Ubuntu / WSL2 launcher run exposed a missing `replace` option in
the atomic index writer. After the fix, all 12 Linux launcher tests passed,
including repeated index saves. Separate Linux tests passed 6 cache and
24 controller checks. Two platform-specific cases were skipped.

The Linux runner retains the 2 TiB image base. The newest imported glibc
symbols are 2.29 in the runner and 2.28 in the launcher. The extractor is
statically linked. Verification compares each DEB, RPM, Pacman and AppImage
executable against the stripped build output, checks mode 0755, and checks
the desktop file, icon, documentation and license. Extracted launchers run
`--version` and `--check-install`. The AppImage also runs under Xvfb for
five seconds using isolated XDG paths. These checks cover WSL2, with no
native Linux GPU or distribution upgrade testing.

The packaging tools use a Linux filesystem for staging. The upstream
AppImage binaries were checked against their release asset digests.

| Component | SHA-256 |
| --- | --- |
| appimagetool x86-64 | `e8c1169c4af66c3184d7ee110713d4be04befe671fa358e2c1591ee840553b03` |
| type 2 runtime x86-64 | `617aa77314d57c8b8e4fae9c3f0b35af7b30d5529cb69e98f64f92510ed98a46` |

## Windows checks

The launcher, runner, extractor and per-user Inno Setup installer use
SHA-256 Authenticode signatures with timestamps. The signer is the same
as in 0.3.6, `CN=Artur Strazewicz, O=PS5PCEM`, with certificate thumbprint
`50032C48F83F56327AB0C97B58C12A9696F92456`. Verification uses this
self-signed certificate as the explicit trust anchor and the system CA
store for the timestamp. Windows can still display a publisher warning.

The ZIP and installer share a signed staging directory. The portable check
compares every archived file to that directory. The DXC DLLs and three
license notices are compared to the original build inputs. The installer
check covers the signed file and build inputs. No Windows installation or
system trust-store change is required.

## Performance scope

The Raiden IV figures in the release notes come from Windows ReleaseSafe
development builds at 1920 × 1080 on an RTX 3070 Ti. Two uncapped runs
averaged 105.69 and 113.96 FPS over 1,800 presented frames starting at the
carrier scene in OverKill Stage 1-1. Their lowest 60-frame averages were
73.14 and 82.43 FPS. The run capped at 120 FPS averaged 101.49 FPS.
Scripted input depends on elapsed time, so enemy and bullet counts vary.
Those figures apply to that route and development configuration only.

A separate uncapped run of the Windows ReleaseFast binary reached 127.56
FPS over 1,800 frames. Its slowest 60-frame interval averaged 87.72 FPS.
All 133 sampled GPU gap reports were clear. Linux packaging was running
concurrently. This single run confirms the new draw path and cache creation
in the release binary, with frame rates still dropping below 120 FPS.

`SHA256SUMS.txt` in the GitHub release covers all six downloadable packages.
