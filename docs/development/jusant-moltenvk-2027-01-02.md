<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
<!-- Copyright (C) 2026 Artur Strazewicz -->

# Jusant startup on an Intel MacBook Pro with MoltenVK

On January 2, 2027 we tested Jusant (PPSA10264) on an Intel MacBook Pro
(`MacBookPro15,1`) running macOS 15.8.5 and MoltenVK 1.4.2. The title
metadata lists `targetContentVersion` 01.007.000 and `contentVersion`
02.000.000. The Radeon Pro 555X rendered the
[DON’T NOD logo](../project-status.md#jusant-on-macbook-pro-with-moltenvk)
in a 3840 × 2160 VideoOut frame on an intermediate build. Gameplay
remains unverified.

## Second VideoOut flip

Both runs recorded 405 draw calls and 1,217 dispatches. The counts below
come from the renderer's `[gpu gaps]` line for flip 2.

| Renderer | Failed draws | Failed dispatches | Frame time |
| --- | ---: | ---: | ---: |
| Initial run | 82 | 17 | 43.8 s |
| With MIX, dual-source blending and vertex MBCNT changes | 66 | 5 | 165.0 s |

These are individual startup samples. The second run rejected fewer calls
and took substantially longer. The `[gpu shaders]` line shows 39 graphics
pipeline builds taking 49.582 s in total, up from 36 builds taking 0.175 s.
Compute resource preparation also rose from 18.049 s to 41.341 s. Neither
sample establishes steady-state FPS.

- The 12 `v_mad_mixlo_f16` translation failures disappeared. Four
  `image_atomic_umax` failures with `dmask=0x3` remain in the translation log
  before flip 2. That log does not account for all five failed dispatches.
- All 66 sampled binding errors occurred at pixel shader `image_load_mip`
  with zero of 16 image slots used. Increasing the sampler count would
  leave that failure in place.
- The dual-source probe returned identical RGBA bytes for all four SRC1
  factors on the Radeon Pro 555X and Intel UHD Graphics 630. The vertex
  probe uses four vertices per instance. It checks that 15 instances leave
  the center pixel untouched and that 64 instances reach lanes 60 through 63.

## GPU restart and remaining risk

During a later experiment with direct integer texture loads, macOS recorded
a Radeon GPU restart on Compute1 with `game-run` as the application.
Subsequent process samples showed the renderer inside `vkWaitSemaphores`
while preparing a storage buffer for a host write. These observations
do not identify the command that caused the restart. The experimental
texture path was removed.

The macOS runner now exits after a timeline wait times out with no counter
progress for 30 seconds. Only a successful Vulkan wait can complete that
wait path. The timeout does not cover other driver calls. No further GPU
work was submitted for this investigation after reboot.

The following checks exercise translation and simulated timeline stalls
without launching a title or a GPU probe.

```sh
zig test src/vulkan/timeline_wait.zig
zig build -Doptimize=Debug test-rdna2 test-vulkan test-gpu test-d3d12 build-vulkan-smoke
```

Eight generated SPIR-V modules passed offline validation for Vulkan 1.2
and translation to Metal Shading Language. These include MIXLO, MIXHI,
dual-source exports and vertex MBCNT for wave sizes 32 and 64.
