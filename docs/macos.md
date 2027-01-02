<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
<!-- Copyright (C) 2026 Artur Strazewicz -->

# PS5PCEM launcher for macOS

The universal launcher, library and archive tools run natively on Intel and
Apple Silicon with macOS 13 or later. Every build includes the x86-64
`game-run` executable. It runs directly on Intel and requires Rosetta on
Apple Silicon. The Mac port is experimental.

**Run only trusted content.** The [CPU bridge](../src/cpu/macos.c) executes
guest machine code inside a local process with your user permissions.
The runner is not a security sandbox.

## Build and open

On a Mac with Zig 0.16.0 and Apple's Command Line Tools (or Xcode) installed,
run these commands from the repository root.

```sh
zig build                   # Includes zig-out/bin/PS5PCEM.app
zig build build-launcher    # Build just the app and its dependencies
zig build launcher          # Build and open the app
zig build test-launcher     # Launch a synthetic executable from disk and ZAR
zig build package-macos     # zig-out/PS5PCEM-<version>-macos-universal.zip
```

The build combines the two launcher and archive tool slices with `lipo`,
embeds the runner and applies an ad hoc signature. Zig fetches the pinned
[MoltenVK 1.4.2 macOS package](https://github.com/KhronosGroup/MoltenVK/releases/tag/v1.4.2)
on the first Mac build. The app includes the universal dylib in
`Contents/Frameworks` and its license in `Contents/Resources/licenses`.
Standalone tools load the same dylib from `zig-out/lib`. No Vulkan SDK
installation is required. The ZIP is a local development
build without Developer ID signing or Apple notarization. Copy the app
to Applications or open it directly from the build directory.

## Graphics

The built-in runner enables **Settings → Launch options → Use MoltenVK
(experimental)** by default. It runs the shared Vulkan draw and compute
paths on Metal. The runner renders offscreen and reads frames back to
memory for the SwiftUI window. This extra copy can be expensive at 4K.
Shader support and performance vary by GPU. Some games may still display
a black screen.

The log records `Vulkan via MoltenVK` and the selected GPU. If initialization
fails, the runner logs the error and falls back to displaying guest-written
SDR VideoOut buffers. Disable the toggle to test that path directly. For
command-line diagnostics, `PS5_MAC_VIDEO_ONLY=1` skips GPU initialization
and `PS5_HEADLESS=1` disables both GPU rendering and the launcher display.

If the display freezes or macOS reports a GPU restart, turn off **Use
MoltenVK (experimental)** before retrying. When waiting for a submitted
frame or compute job, the macOS runner checks the Vulkan timeline after
30 seconds. It keeps waiting if the counter has advanced. If the counter
stalls, the runner logs `[gpu timeout]` with the target and observed values
and exits. The launcher shows a message in the selected language. This
timeout covers timeline waits only. It cannot reset a stalled driver or
prevent a system GPU restart. See the [Jusant startup investigation](development/jusant-moltenvk-2027-01-02.md)
for a recorded Radeon Pro 555X restart and the limits of testing.

Run these checks without a game on a Metal-capable Mac.

```sh
zig build vulkan-smoke -- --basic       # Compute, readback and a textured triangle
zig build vulkan-smoke -- --copy-data   # Translated shaders with multiple buffers
zig build vulkan-smoke -- --integer-colors  # Mixed color outputs and channel masks
zig build vulkan-smoke -- --packed-floats   # MIX saturation and untouched halfwords
zig build vulkan-smoke -- --dual-source-blend  # SRC1 factors and vertex MBCNT
zig build vulkan-smoke -- --indexed-images  # Dynamic selection across texture views
zig build vulkan-smoke -- --pipeline-cache  # Background saves during compilation
zig build vulkan-smoke -- --fragment-coverage
zig build vulkan-smoke                  # Full run including atomics and frame sync
```

On dual-GPU Macs, run `MVK_CONFIG_FORCE_LOW_POWER_GPU=1 zig build vulkan-smoke`
to check the integrated GPU across the full run. Check the GPU name in the
report. The probe writes its driver cache in the working directory. Use
separate directories to keep each GPU's cache when comparing cold and warm runs.

On macOS the renderer shares a sampler array across seven image types. The
number of usable slots depends on the device limits. The compute shader
cache uses a separate directory for this layout. The first launch after
upgrading may take longer while the renderer compiles shaders.

The dual-source blend probe requires `dualSrcBlend`. It reads back a pixel
after each of four blend modes using two fragment outputs for one color
attachment. On macOS the probe also checks `MBCNT` with 4 vertices and 64
instances. For zero-based, non-indexed draws with at most one wave of
vertices per instance, the renderer models consecutive guest lanes across
instances using `InstanceIndex * vertexCount + VertexIndex` modulo the
guest wave size. Indexed draws and tessellation keep their own paths.

For missing textures, set `PS5_TRACE_RESOURCE_FAILURES=1` to log the shader
stage, program address, instruction and image slot usage on binding errors.
Frame tracing (`PS5_TRACE_GRAPHICS_FRAME`) can introduce extra GPU readbacks
and change timing. Check ordinary VideoOut separately when comparing frames.

The runner uses the macOS uptime clock for guest `RELEASE_MEM` timestamps
at 100 MHz. These timestamps measure host time at completion. They do not
provide calibrated GPU execution times.

The probe builds for the selected host architecture. On Apple Silicon the
bundled x86-64 runner uses the Intel slice of MoltenVK through Rosetta.
`zig build test-launcher` checks both renderer settings in that runner and
verifies the received pixels.

## Library

- Use **Add game** (⌘O) or drop a game folder, `eboot.bin` or `.zar` into
  the window. A folder may contain `eboot.bin`, `decrypted/eboot.bin` or
  `sce_sys/eboot.bin`. These take precedence over a single top-level ZAR.
  When a folder has multiple archives, select a specific archive.
- The library reads `sce_sys/param.json` and `sce_sys/icon0.png` locally.
  Search by name, title ID or path. Click a star to mark a favorite
  among the 48 recent entries. **Remove from library** leaves all files on disk.
  Reconnect an external drive and press ⌘R to refresh unavailable titles.
- **Extract archive** (⌘E) uses the bundled `pkgextractor` for debug PKG,
  ZAR and FFPFSC files. Choose a new output folder. Successful extraction
  adds the folder if it contains a game. Stopping or failing can leave
  partial output. Retail PKG files are unsupported.
- The interface starts in English regardless of the system language.
  **Settings → Language** offers the same choices as the Windows and
  Linux launchers, in the same order. English, Russian, German, French,
  Simplified Chinese, Spanish, Arabic, Brazilian Portuguese, Turkish,
  Japanese, Hindi and Korean are available. The app saves the choice and
  reloads localized game titles.

## Running a game

Select an entry and click **Launch**, press Return or double-click it.
On a MacBook Pro with a Touch Bar, the launcher shows the PS5PCEM icon,
**Add game…** and **Launch**. Launch uses the highlighted game in the
library or favorites, including when you filter the list with search.
**Stop** ends the child process. The launcher passes the folder and
executable as separate arguments or streams a ZAR archive directly.
An optional custom executable can be selected in **Settings** (⌘,).
Clear the override to restore the bundled runner.

The runner loads decrypted executables and their modules, dispatches guest
threads and handles common thread-local memory accesses on macOS. It also
emulates register forms of the Intel SHA-1 instructions when the host
processor lacks them. The runner sends RGBA frames over a private socket
and writes diagnostics to the log. Use **Stop** to return to the library.
The game window forwards WASD for the left stick, the arrow keys for the
directional pad, Space for Cross, E for Circle, F for Square, Q for Triangle
and Return for Options. Switching windows releases held keys. Audio, physical
controllers and compatibility with commercial titles have not been verified.
The automated launch test runs a small x86-64 program that submits a
two-pixel frame, reads thread-local memory, checks SHA-1 and INSERTQ
instructions, and returns 42.

The app keeps library paths and preferences in macOS user defaults under
`com.ps5pcem.launcher`. **Data folder** opens
`~/Library/Application Support/PS5PCEM/`, the working directory for the
runner. If the process exits with an error, the launcher shows a short
diagnosis and the log path. If a game thread faults while the process
continues running, the status area warns you and **Stop** stays available.
Each operation replaces its previous `game-run.log` or
`extraction.log` there.
