<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
<!-- Copyright (C) 2026 Artur Strazewicz -->

# Project status and compatibility

[← Documentation index](README.md) · [Project README](../README.md)

Development captures and the furthest repeatable point reached in each observed
title. What the emulator can do subsystem by subsystem is listed separately in
[Implementation status](implementation-status.md).

**Release 0.3.7** adds FFPFSC extraction, per-game Vulkan cache indicators
and Linux evdev gamepad support. It improves Raiden IV rendering performance,
Vulkan image handling and the experimental Windows DirectX 12 backend.
See the [changes since 0.3.6](release-notes/v0.3.7.md) and
[release checks](development/release-0.3.7-validation.md). Dated FPS results
apply to the scene, API and build tested.

## Compatibility and progress

Compatibility grades are maintained by the project maintainer; dated notes
below distinguish playthrough reports from development checks. **Playable · Completable** means the title
can be played through; other entries describe the furthest observed milestone.
Performance measurements refer to the current test host. Title content is
supplied locally and is not included in this repository.

| Title | Status | Notes |
|---|---|---|
| **Jusant**<br><img src="images/jusant-moltenvk-2027-01-02.png" width="240" alt="DON’T NOD logo during Jusant startup"> | **Startup · studio logo** | **January 2, 2027 · PPSA10264 · Intel MacBook Pro · MoltenVK 1.4.2**. A development build rendered the DON’T NOD logo on the Radeon Pro 555X. Startup remains very slow. The main menu and gameplay are unverified. [Screenshot and test setup](#jusant-on-macbook-pro-with-moltenvk) · [Measurements and GPU restart](development/jusant-moltenvk-2027-01-02.md) |
| **Gothic II Complete Classic**<br><img src="images/gothic-ii-vulkan-2026-12-15.jpg" width="240" alt="Campfire under a large rock in the opening cinematic"> | **Intro and menus** | **December 15, 2026 · PPSA26050 v01.000.000 · Vulkan**. Both logos, the main menu and the New Game cinematic render. The duplicate image in the upper left is gone. The first conversation with Xardas shows text over a dark background. The 3D scene is missing. [Test details](#gothic-ii-complete-classic-on-vulkan) |
| **Record of Lodoss War -Deedlit in Wonder Labyrinth-**<br><img src="images/record-of-lodoss-war-vulkan-2026-12-13.jpg" width="240" alt="Deedlit jumping beside the glowing save statue in Stage 1"> | **Playable · Completable** | **December 13, 2026 · PPSA05347 v01.000.001 · Vulkan**. The project maintainer assigned this grade. After the audio startup fix, all eight launches reached the first frame in **1.46–1.92 seconds**. Loading Stage 1, movement, jumping and sword attacks were verified. [Test and gameplay screenshot](#record-of-lodoss-war-vulkan-gameplay) |
| **Severed Steel**<br><img src="images/severed-steel-vulkan-2026-12-13.jpg" width="240" alt="Severed Steel jump tutorial with a blue stripe on the climbable wall"> | **Playable · Completable** | **December 13, 2026 · PPSA05106 v01.000.000 · Vulkan**. The project maintainer assigned this grade. The [development build](https://github.com/iStark/PS5PCEM/commit/850959cf70c7b9be7c04239e22fc963f4c1bab44) averaged **21.55 FPS** in the jump tutorial, up from 11.00 FPS in the same scene. This run used `-noraytracing` and covered one scene. [Benchmark and screenshot](#severed-steel-vulkan-gameplay) · [Earlier fixes and workaround](development/severed-steel-startup-2026-10-21.md) |
| **ASTRO BOT**<br><img src="images/astro-bot-dcc-movement-2026-11-01.png" width="240" alt="ASTRO at the first movement tutorial after the scene-blur correction"> | **In-game · graphics improved · low FPS** | **November 1, 2026, PPSA21564 v01.018.000, development build, Vulkan:** scene-wide crash-site blur is fixed by preserving compute-written HDR contents across stale DCC clears, together with the preceding blend-constant correction. The maintainer also reports the fix visible in the game window. After DualSense wake-up, the first movement tutorial measures **5.33 FPS** (160 flips/presents in 30.000633 s), with a fixed camera and idle scene animations. This is not a paired speedup or a new movement-input test. Earlier character control was verified. A same-process DCC on/off/on comparison visibly restores, loses and restores sharpness at the wake-up prompt. **606 GPU/Vulkan tests and 18 native GPU cases pass**. The latest profile has no rejected draws/dispatches or unsupported compute, but **12 unresolved storage bindings** and **234.6 MiB/frame readbacks** remain. Later levels and completion remain unverified. [Gameplay/tutorial capture and measurement](development/astro-bot-compute-dcc-2026-11-01.md#movement-tutorial-follow-up) · [Before/after comparison](development/astro-bot-compute-dcc-2026-11-01.md#live-visual-comparison) |
| **Goat Simulator 3**<br><img src="images/goat-simulator-3-gameplay-2026-10-13.jpg" width="240" alt="Goat Simulator 3 controllable farm scene and HUD rendered upside down"> | **In-game · inverted image · low FPS** | **October 13, 2026, PPSA04158 v01.000.000:** the full installation and existing runner reach the farm after a long new-world load and cart introduction. Keyboard movement is verified; the compass and Goat Castle objective render. **1.8 FPS median (1.7–1.8)** from 30 stationary window-counter readings over 30.011 seconds. The scene/HUD remain inverted after closing pause; repeated menu subframes, shading artifacts, unsupported 3D storage images and unresolved bindings remain. Save files are created; reload, audio quality, multiplayer and completion are unverified. Development build, RTX 3070 Ti, 1080p output, internal targets up to 3200×1800. [Gameplay capture and report](development/goat-simulator-3-gameplay-2026-10-13.md) |
| **Minecraft Legends**<br><img src="images/minecraft-legends-gameplay-2026-10-13.jpg" width="240" alt="Minecraft Legends tutorial with a mounted hero, health hearts and severe color corruption"> | **In-game · severe rendering defects** | **October 13, 2026, PPSA05510 v01.013.000:** real file rename unblocks LevelDB world creation. A fresh run reaches the opening tutorial; keyboard movement and turning are verified. Severe color/lighting corruption, large black regions and missing glyphs remain. No sustained FPS benchmark, save reload, audio-quality or completion check. 653 HLE tests pass. Development build. [Gameplay capture and report](development/minecraft-legends-campaign-2026-10-13.md) · [Startup fixes](development/minecraft-legends-startup-2026-10-12.md) |
| **Police Simulator: Patrol Officers**<br><img src="images/police-simulator-menu-2026-10-12.jpg" width="240" alt="Police Simulator main menu with a severely corrupted green background"> | **Intro/menu · rendering defects** | Startup, New Career and district confirmation verified. Green menu corruption, flipped UI and recursive image copies obscure shift selection. Menu capture 16.3 FPS; district-selection samples 8.2–9.9 FPS (median 9.2). Controllable street gameplay unverified. [Run report](development/police-simulator-career-2026-10-12.md) |
| **Monster Boy and the Cursed Kingdom**<br><img src="images/monster-boy-gameplay-2026-10-12.jpg" width="240" alt="Monster Boy first level with HUD, character, hut and black polygon defects"> | **In-game · rendering defects** | New Game saves and reaches the first controllable level. Keyboard movement verified. Large black polygons obscure the scene. Observed 3.8–5.7 FPS (median 4.2) during concurrent compilation; audio and save reload unverified. [Run report](development/monster-boy-gameplay-2026-10-12.md) |
| **Oxide Room 104**<br><img src="images/oxide-room-104-vulkan-depth-after-2026-11-14.jpg" width="240" alt="OXIDE Room 104 GET UP prompt with room geometry visible behind the logo"> | **Intro · GET UP prompt · control unverified** | **November 14, 2026, PPSA07653 v01.000.000, Vulkan, development build:** the full-frame resolve is corrected, and initialized depth/stencil attachments now survive shadow-cache pressure. The introduction and room geometry behind **GET UP** are visible; sampled scene depth retains 4,665,600 active pixels instead of zeroes. Four depth GPU probes pass, including 32 shadow attachments, resize, storage access and 2×/4× MSAA. Recorded GPU gap counters are zero through flip 1980 in the new run. Depth residency reaches about 359 MiB; long-session memory behavior, control after GET UP, complete rendering and gameplay FPS remain unverified. The virtual `-noraytracing` preference remains enabled; full ray tracing is not supported. [Depth fix and before/after captures](development/oxide-room-104-vulkan-depth-retention-2026-11-14.md) · [Scaling fix](development/oxide-room-104-vulkan-resolve-2026-11-14.md) · [Raster startup report](development/oxide-room-104-raster-startup-2026-10-29.md) |
| **Medieval Dynasty**<br><img src="images/medieval-dynasty-menu-2026-10-11.jpg" width="240" alt="Medieval Dynasty main menu with vertically inverted snowy village artwork, logo and option text"> | **Main menu · vertically inverted image** | **October 11, 2026, PPSA07933 v01.413.001:** the unchanged development runner reaches the main menu, but its artwork, logo and option text are vertically inverted. **32.3 FPS median (28.8–33.2)** over 30 window-counter readings spanning 29.763 seconds. Scripted Cross did not enter a level during this observation. 38 of 50 periodic GPU-gap reports have 72 unresolved storage bindings; no guest fault was logged. RTX 3070 Ti, output and largest internal target 1920×1080. Gameplay, manual navigation, audio quality and completion are unverified. [Run report](development/medieval-dynasty-startup-2026-10-11.md) |
| **Charon's Staircase**<br><img src="images/charons-staircase-scene-2026-10-11.jpg" width="240" alt="Charon's Staircase opening forest road with dark trees, bright road lighting and lens flare"> | **Opening 3D scene · controls unverified** | **October 11, 2026, PPSA06603 v01.000.000:** the unchanged development runner renders the illustrated introduction and the first 3D forest-road scene. **9.1 FPS median (8.0–9.3)** from 30 window-counter readings over 29.852 seconds, with automatic Cross active; character control is unverified. The transition contains a **32.342 s frame**, including 26.810 s of graphics pipeline misses. 63 of 64 GPU-gap reports have unresolved storage bindings; no guest fault was recorded. RTX 3070 Ti, output 1080p, largest internal target 3456×1944. Audio quality, saves, completion and long-session stability are untested. [Run report](development/charons-staircase-startup-2026-10-11.md) |
| **PAC-MAN WORLD Re-PAC**<br><img src="images/pac-man-world-re-pac-title-2026-10-11.jpg" width="240" alt="PAC-MAN WORLD Re-PAC title logo and Cross prompt over a dark island background"> | **Intro · title and terms screens** | **October 11, 2026, PPSA06399 v01.000.002:** the existing development runner links Unity and plays the opening movie, then reaches the title and Terms of Use/Privacy Policy screens. Movie colors are severely distorted. Scripted Cross cycles through startup screens; 30 window-counter samples show **9.55 FPS median (5.9–14.1)** across 29.927 seconds, not a stationary or gameplay benchmark. All 180 periodic GPU-gap reports are zero; no guest fault was logged. Gameplay remains unverified. RTX 3070 Ti, 1080p output/internal target, existing caches retained. [Run report](development/pac-man-world-re-pac-startup-2026-10-11.md) |
| **KeyWe**<br><img src="images/keywe-tutorial-2026-10-30.jpg" width="240" alt="KeyWe post-office tutorial with two kiwis and movement, jump and dash prompts"> | **Playable · Completable** | **Status confirmed by the maintainer on October 30, 2026.** PPSA02210 v01.000.000, Vulkan, development build: the correct save-memory readiness result and deferred loading of the shipped `Dialogs.prx` remove the empty, unresponsive save-slot panel. Fresh-save and restart checks reach the post-office tutorial, with a real 32 MiB save on disk. All **734 HLE tests** pass. This development check does not repeat the full playthrough; no new sustained FPS measurement. [Fix, validation and captures](development/keywe-save-slots-2026-10-30.md) · [Earlier startup report](development/keywe-pthread-cancel-state-2026-10-11.md) |
| **Super Woden GP**<br><img src="images/super-woden-gp-map-orientation-2026-10-29.jpg" width="240" alt="Super Woden GP map with corrected labels and information line"> | **Main menu · rendering improved · gameplay unverified** | **October 29, 2026, PPSA07211 v01.000.003, Vulkan:** corrected the vertical orientation of map labels, manufacturer icons, dealership controls and the outside information line. Resident copies apply their Y flip immediately; buffered fullscreen draws execute the guest projection/UV transforms. **267 Vulkan tests** and native orientation regressions pass. Final scripted captures use a diagnostic **30 FPS cap**, not a race benchmark. Memory growth remains unresolved; race gameplay, audio quality, saves and completion remain unverified. Development build. [Fix, checks and captures](development/super-woden-gp-ui-orientation-2026-10-29.md) · [Startup report](development/super-woden-gp-pthread-cleanup-2026-10-11.md). **DirectX 12 follow-up:** post-logo rejection and rectangle text fixed. DMA uploads restore the font atlases; map labels, credits and INFO text render correctly. **48 D3D12 tests** and native GPU probes pass. Race gameplay remains unverified. [Font fix and capture](development/super-woden-gp-d3d12-fonts-2026-10-30.md) / [Startup report](development/super-woden-gp-d3d12-startup-2026-10-30.md) |
| **Arcade Spirits: The New Challengers**<br><img src="images/arcade-spirits-menu-2026-10-11.jpg" width="240" alt="Arcade Spirits main menu with START, LOAD, PREFS, PRIZES and ABOUT"> | **Main menu · gameplay unverified** | **October 11, 2026, PPSA06409 v01.000.000:** five missing `scePthreadSem*` imports now use real counted semaphores and scheduler waits, with empty-poll, overflow and lifetime errors. The Python/Ren'Py runtime initializes and the main menu renders on the signed runner. Menu counter: **252.9 FPS median (221.1–272.3)** over 30 one-second samples on RTX 3070 Ti; requested output 1080p, internal target 4K. All 517 periodic GPU-gap reports in this check are zero. Manual navigation, gameplay, audio quality, completion and long-session stability remain unverified. Development build. [Implementation, validation and capture](development/arcade-spirits-pthread-semaphores-2026-10-11.md) |
| **Arkanoid: Eternal Battle**<br><img src="images/arkanoid-menu-2026-10-11.png" width="240" alt="October 11 Vulkan capture: Arkanoid mode-selection menu with restored artwork"> | **Playable · Completable** (Vulkan) | **November 7, 2026, PPSA06328 v01.002.000:** the maintainer confirms complete playability and completion on **Vulkan**, with good gameplay FPS. This updates the earlier menu-only result; no new full playthrough or numerical gameplay benchmark was performed for this entry. DirectX 12 results are tracked separately. The historical October 11 Vulkan menu measurement remains **45.6 FPS median (43.5–46.6)** on RTX 3070 Ti; online multiplayer has not been revalidated. [Current report](development/arkanoid-d3d12-startup-2026-11-07.md) · [Earlier startup fixes and captures](development/arkanoid-fiber-startup-2026-10-11.md) |
| **Raiden IV x Mikado Remix**<br><img src="images/raiden-iv-gameplay-2026-10-17.png" width="240" alt="Raiden IV gameplay with the player ship, enemy formation, bullets and HUD"> | **Playable · Completable** | **October 20, 2026, PPSA08832 v01.000.000, development build:** Vulkan first-level scripted route measures **96.00 FPS over the opening 180 frames** and **86.59 FPS over 1,800 frames / 20.7867 seconds**; the lowest 60-frame interval is **50.58 FPS**, so **stable 60 FPS remains unmet**. Warm shader cache, deaths and animated Continue overlays included; RTX 3070 Ti, 1920×1080 output/internal target. Exact-byte upload reuse, scalar/resource preparation and submission optimizations are enabled automatically for the measured profile. All 283 periodic GPU-gap reports are zero; 324 GPU and 263 Vulkan tests pass. Earlier audio check confirms effects, with background music still incorrect. Grade maintained; completion and long-session stability remain unverified. [Performance report](development/raiden-iv-vulkan-performance-2026-10-20.md) · [Earlier gameplay capture and audio report](development/raiden-iv-audio-rendering-2026-10-17.md) |
| **Dead Cells**<br><img src="images/dead-cells-gameplay-2026-10-11.png" width="240" alt="Dead Cells gameplay in the Prisoners' Quarters with the level, character and HUD rendered"> | **Main menu · first level renders · playability not established** | **October 11, 2026, PPSA15552 v01.005.000:** the title previously failed to link on eight missing `libSceNgs2` imports; buffer-backed system/rack creation and the geometry helpers now resolve them. The Prisoners' Quarters level, the character and the HUD now render. Previously a full-screen copy shortcut ignored blending and replaced the lit scene with the black emissive buffer; it now runs only for replace blending. The menu music was not being played: the title's custom sampler rack (`0x4001`) passes waveform format and blocks under its own parameter IDs, which were ignored, so its voices mixed silence. The menu mix now peaks at about 0.12 of full scale; this is a measured level, not yet confirmed by listening. The window counter read **59.2–68.1 FPS** in the starting room and **71–72 FPS** in the main menu. Draw/dispatch failure counters are zero. The game was started by automatic Cross presses; combat, progression and saves are untested. RTX 3070 Ti, Speed preset, 1080p output, development build after 0.3.4. [Level and menu-audio fixes](development/dead-cells-level-and-menu-audio-2026-10-11.md) · [NGS2 linking](development/dead-cells-ngs2-2026-10-11.md) |
| **Little Nightmares Enhanced Edition**<br><img src="images/little-nightmares-saves-performance-2026-10-03.png" width="240" alt="Six beside the suitcase; dark lighting and reflective material defects remain"> | **In-game · save/reload verified · rendering incomplete** | October 3, 2026, PPSA10737 v01.004.000. Fixed asynchronous save writes, positional writes and truncation; fresh processes now Resume the opening room from nonempty saves. Shared HTILE handling and eager readback batching reduce CPU/transfer costs; the title uses four copy workers. The updated installed runner records **4.46 FPS beside the suitcase and 3.73 FPS after moving right**, each over 30 seconds. RTX 3070 Ti, 1080p output request, Speed preset, in-game Performance; internal resolution remains game-controlled. **5 FPS is not achieved.** Dark/reflective materials, unsupported FLAT/ray-intersection shaders, resource-binding gaps and intermittent allocator failures during startup remain. Completion and long-session stability are unverified. [Fixes, measurements and validation](development/little-nightmares-saves-performance-2026-10-03.md) · [Current capture](images/little-nightmares-saves-performance-2026-10-03.png) · [Earlier 2.16 FPS check](development/little-nightmares-gameplay-2026-10-03.md) |
| **Grand Theft Auto III: The Definitive Edition**<br><img src="images/gta3-startup-reflections-2026-10-10.png" width="240" alt="GTA III opening gameplay after startup and reflection publication fixes"> | **Playable · Completable** | October 10–11, 2026, PPSA03527 v1.007. The real launcher reaches the menu automatically in **139 seconds** with both active emulator caches absent; neither startup movie was manually skipped. AvPlayer callback/EOF ordering fixes remove the observed startup hang. Ordered buffer, storage-image and cube-face publication removes the observed green reflections, verified in all eight captured reflection mips. Read-only uniform shader guards remove inactive resource references; the tested opening scene reports **zero draw/dispatch failures, unsupported compute and unresolved/null/rejected storage bindings**. A 30-second opening-street sample records **8.27 FPS**; 10 FPS and later-game shader coverage remain unverified. Performance mode, Bloom/Motion Blur off, Classic Lighting on; output 1080p, internal resolution game-controlled. Moving vehicle/object shadows and duplicated player shadows are reported and remain open; one vertex-only initialization draw is still under investigation. Whole-game completion, saves and audio correctness are unverified. [Investigation and measurements](development/gta3-startup-reflections-2026-10-10.md) · [Gameplay capture](images/gta3-startup-reflections-2026-10-10.png) · [Previous performance report](development/gta3-renderer-performance-2026-10-03.md) |
| **Subnautica: Below Zero**<br><img src="images/subnautica-acm-world-2026-10-10.png" width="240" alt="Subnautica Below Zero stationary gameplay beside the glowing plant during the October 10 audio retest"> | **Playable · Completable** | **October 10, 2026, PPSA02457 v1.022.125:** ACM convolution and valid batch completion fix the reproduced startup crackle/NaN/silence chain. Fresh launches produce finite PCM; the maintainer confirms clear sound on repeated starts. New Game / Survival reaches controllable gameplay and writes a nonempty save. Stationary 30-second window-counter samples give **4.85 FPS median near the glowing plant** on the validation candidate and **14.20 FPS in the main menu** on the final signed runner. Output 1080p, Speed preset, normal audio enabled. These differ from the October 3 crash-site view and do not establish an audio-related slowdown or speedup. **30 FPS is unmet.** Rendering defects, long-session stability, a new full playthrough and short audio/capture discontinuities remain open. [Current audio investigation, FPS and captures](development/subnautica-acm-audio-2026-10-10.md) · [Historical October 3 measurements](development/subnautica-performance-repeat-2026-10-03.md) · [Save, startup and stack checks](development/subnautica-vector-walk-save-2026-10-02.md) · [sRGB fix](development/subnautica-backing-spans-2026-10-01.md) · [New-game investigation](development/subnautica-new-game-2026-10-01.md) |
| **Terminator 2D: No Fate**<br><img src="images/live-gameplay.png" width="240" alt="Terminator 2D gameplay with the player character, HUD and desert scene"> | **Playable · Completable** | Completed without reported problems. Correct backgrounds, characters, HUD, textures and colors; warmed-up startup frames measure 22–65 ms on the current test host. [Gameplay capture](images/live-gameplay.png) |
| **Pistol Whip** | Maps the native PS VR2 plugin and Burst module, then starts loading Unity asset archives | Headset, tracking, controller, and host OpenXR support are intentionally deferred |
| **Propagation: Paradise Hotel** | Mounts the 8.8 GiB UE PAK, completes ICU/config bootstrap, opens the cooked Global shader archive, creates AGC shaders, and submits the first DCB | This milestone predates the new synchronization packet constructors and needs a fresh run; VR presentation still has no host headset bridge |
| **Big Helmet Heroes**<br><img src="images/big-helmet-heroes-menu-performance-2026-10-10.png" width="240" alt="Big Helmet Heroes menu with characters, labels and dense orange grass"> | **Main menu · tutorial scene renders · playability unverified** | **Vulkan, October 10, 2026, PPSA19943 v01.000.400:** stationary menu improves from **4.9 to 9.4 FPS median (9.0–9.5)** over 45 seconds on the RTX 3070 Ti. Bounded readbacks, coherent volume/mip reuse, parallel publication and shorter asynchronous batches reduce repeated work. Dense grass is restored after excluding a faulty intermediate stencil-image discard. Sampled draw/dispatch/resource failure counters are zero; this is not proof of universal shader coverage. **Stable 15 FPS is unmet.** 1080p output, internal targets up to 2848×1600; normal audio. Tutorial performance, gameplay and long-session stability are not revalidated. [Current measurements, changes and limits](development/big-helmet-heroes-menu-performance-2026-10-10.md) · [Historical tutorial check](development/big-helmet-heroes-scalar-history-2026-09-29.md) November 5: DirectX compute images and 10-bit SDR presentation pass; CMASK still blocks the first color draw. Menu/gameplay unverified. [DirectX checkpoint](development/big-helmet-heroes-d3d12-startup-2026-11-05.md) |
| **Tetris Effect: Connected** | **Developer logos · readable license screen · Journey Mode selection · gameplay and stability unverified** | Verified on September 24, 2026 with PPSA07923 v2.000.022. The translated composite replaces speculative 4K overrides. Faster tiled clears reduce the median license frame from 235 to 159 ms (about 4.3 to 6.3 FPS). Publishing linear metadata fills and supporting R11G11B10/RGB10A2 DCC clears remove accumulated UI copies and the vertical scene boundary. A 128-target title profile retains the approximately 100-attachment working set; observed Journey frames take 318–396 ms instead of 1127–1276 ms with the smaller cache. Dark interface elements and an unresolved compute texture binding remain under investigation. Later video playback faults in the guest H.264 decoder; a secondary host diagnostic alignment panic is corrected and regression-tested. Longer-run stability and gameplay are not established. The particle capture below records an earlier milestone |
| **The Precinct** | Links the complete six-image guest graph, starts Unity plug-ins through `sceKernelLoadStartModule`, indexes its audio assets, and plays both observed intro movies as synchronized 3840×2160 NV12 video and 48 kHz stereo PCM. It renders the complete 1920×1080 title artwork, opens `PLAY GAME`, and displays the readable `NEW GAME` confirmation shown below. Holding `Triangle` enters the cold world load; an earlier guarded run reached the `Cross` prompt and produced the first verified in-engine gameplay image. Target-thread exception delivery completes Unity's stop-the-world handshake, resident typed storage images preserve its compute graph, and dynamic compute scalars prevent runtime SGPR values from generating a new Vulkan pipeline every frame. Its world-load frame measures 2.1 s where it measured 5.1 s, after descriptor recovery stopped replaying each kernel's prolog once per resource it names | The first world transition still takes several minutes on the current RTX 3070 Ti test host because first-use shader translation, NVIDIA pipeline compilation, synchronous submission, and resource staging remain expensive. The former title- and shader-signature-specific NVIDIA compiler guard has been removed in favor of the general shader path, so the transition needs a fresh end-to-end validation before current gameplay compatibility is claimed |
| **Jets 'n' Guns 2**<br><img src="images/jets-audio-combat-2026-10-09.png" width="240" alt="Pirate Base combat during the October 9 audio retest"> | **Playable · Completable** (Vulkan) | Playthrough confirmed by the maintainer on September 15, 2026. October 9 development build: music and effects have independent host streams, and underrun recovery preserves PCM order. The 20-second mission-menu recording falls from 92.25% silent blocks to zero; two 13-second combat samples also have no silent 10 ms blocks. The 0.3.2 routing mitigation did not cover this batch-output path; this fix postdates 0.3.4. Combat UI counters sampled at 35.7–45.8 FPS; the older 11–14 FPS measurement is historical and is not a matched comparison. [Vulkan retest, limits and capture](development/jets-audio-streams-2026-10-09.md). November 5: native DirectX 12 startup fixed; main menu verified, slow rendering, gameplay unverified. [Separate DirectX report](development/jets-d3d12-startup-2026-11-05.md)  **November 7 DirectX 12 follow-up:** menu measured at **1.22 FPS** (40 presents / 32.801 s), versus earlier 0.7–0.8 FPS observations. Ordered acquire batching reduces repeated readbacks; gameplay remains unverified on DirectX. [Performance report and new capture](development/jets-d3d12-performance-2026-11-07.md). |
| **Asterix & Obelix: Slap Them All!**<br><img src="images/asterix-msaa-depth-fix-2026-10-09.png" width="240" alt="Opening forest and green HUD gauges after the MSAA depth stencil fix"> | **Playable · Completable** | Earlier playthrough confirmed by the maintainer. October 9 development build: matching MSAA depth/stencil-only passes restore stencil masks and eliminate four accidental full-frame diagnostic readbacks. Matched stationary opening-forest UI-counter medians rise from **46.45 to 162.20 FPS**, each sampled for 30 seconds on the RTX 3070 Ti at 1080p output. This is not a minimum across levels. Movement, jumping and the first Roman encounter are rechecked; all 233 Vulkan tests and native 2×/4× depth/stencil probes pass. The signed runner is updated. The earlier movie-startup fix remains included; these changes postdate 0.3.4. [Performance comparison and capture](development/asterix-msaa-depth-performance-2026-10-09.md) · [Movie-startup fix](development/asterix-video-buffers-2026-10-09.md) |
| **Cat Quest III**<br><img src="images/cat-quest-iii-world.png" width="240" alt="Cat Quest III island gameplay"> | **Playable · Completable** | Playthrough confirmed. Menus, adventure cards, dialogue, island terrain and colors render correctly in the captured scenes. Latest opening-island samples have a median of 124 ms (about 8 FPS), versus roughly 148 ms before optimization. [Gameplay capture](images/cat-quest-iii-world.png) |
| **Dreaming Sarah**<br><img src="images/dreaming-sarah-vertex-uploads-2026-10-10.png" width="240" alt="Dreaming Sarah opening forest with controllable Sarah after bounded vertex uploads"> | **Playable · Completable** (Vulkan) | **October 10, 2026, Vulkan:** proven vertex ranges reduce oversized sprite uploads from about 78 to 4.9 MiB per opening frame. The signed installed runner records **198.25 FPS median (187.8–203.2)** over 60 seconds in the opening forest, up from **53.25 FPS**. After waking: **197.25 FPS**; next platform screen: **144.35 FPS**, each over 30 seconds. All sampled seconds exceed 100 FPS. RTX 3070 Ti, 1080p output request, Speed preset, normal audio; internal resolution unchanged. Movement, jumping and the next screen are verified. These are window-counter samples, not a minimum across the entire game. The September 15 completed-playthrough report remains historical. [Fix, measurements and captures](development/dreaming-sarah-vertex-upload-performance-2026-10-10.md) **November 7 DirectX 12 follow-up:** the type 17 rectangle startup rejection is fixed; the main menu renders. Gameplay and FPS remain unverified on DirectX. [DirectX fix and menu capture](development/dreaming-sarah-d3d12-startup-2026-11-07.md) |
| **Quake II (2023)**<br><img src="images/quake-ii-gameplay.png" width="240" alt="Quake II gameplay with a lit level, visible enemies and the player's weapon"> | **Playable · Completable** | Playthrough confirmed on September 16, 2026; rendering rechecked on September 25 with PPSA09477 v1.003. Level lighting, textures, weapons and NPCs are visible: the earlier dark-world and missing-model problems are resolved in the observed gameplay. Menus, HUD and controller input work. Buffer reuse and GPU clears reduce transfer overhead; the maintainer reports peaks of 60–70 FPS in lighter scenes, while busy combat scenes still run more slowly. Performance optimization continues; these peaks are not a stable minimum. [Gameplay capture](images/quake-ii-gameplay.png) · [Performance investigation](development/quake2-performance-2026-09-25.md) |
| **Jurassic Park Classic Games Collection** | **Playable · Completable** | Playthrough confirmed. Intro, animated title and collection selection work. Earlier sampled title/selection frames measured about 27/33 ms; performance varies by collection game and hardware |
| **REANIMAL** | Resolves the observed native and firmware modules, plays the company-logo sequence, and sustains the animated 3840×2160 title-menu render graph. Narrow Unity UI intermediates no longer replace the full scanout, dynamic R8 font atlases invalidate stale sampled images, and the buoy background, full title logo, water highlights, and `SELECT` prompt are visible in the live capture below | The central menu-option labels are still reduced to small red marks, so navigation and the transition into gameplay have not been verified. Performance and longer-run stability remain unmeasured, and gameplay is not claimed |
| **Mighty Morphin Power Rangers: Rita's Rewind**<br><img src="images/ritas-rewind-gameplay.png" width="240" alt="Rita's Rewind gameplay with the Red Ranger in the Command Center"> | **Playable · Completable** | Playthrough confirmed by the maintainer on September 24, 2026. The publisher sequence, title menu, and gameplay render and respond to controller input; the capture shows the Red Ranger in the Command Center training stage with the HUD, health bar, objectives, and button prompts. Native cooperative fibers retain suspended guest stacks, and exact `V_SAD_U32`, `V_MUL_HI_I32`, and `V_CVT_FLR_I32_F32` lowering removes the diagnostic shader fallback. The exact guest CRT composite still produces static on the current host, so a strict shader-signature fallback performs the observed 4× RGBA8 scene scale before post-processing. [Gameplay capture](images/ritas-rewind-gameplay.png) |
| **Ghost of Yōtei**<br><img src="images/yotei-color-routing-post-tree-2026-10-05.png" width="240" alt="October 5 capture: responsive pause overlay over the incomplete post-tree cinematic"> | **Intro · setup · post-tree cinematic and illustrated movie · character control unconfirmed** | **October 13 development checkpoint:** the tree/settings interval presents **38 frames in 30.001 seconds (1.27 FPS)**. Shared renderer changes reduce redundant Vulkan commands and array-layer copies, index pending shader metadata, compact large snapshot shaders and limit retained CPU frame capacity. Native checks pass; two complete compute replays match every captured buffer. Tree streaks, lighting defects, high memory use and expensive first-use pipeline creation remain. An earlier BVH traversal stall is still unresolved; synchronized captures do not prove it fixed. No controlled FPS improvement or character control is established. Runs are stopped; the displayed image is from October 5. [Current changes and validation](development/yotei-renderer-followup-2026-10-13.md) · [October 5 cinematic measurements](development/yotei-cache-memory-2026-10-05.md) · [Earlier measurements and captures](development/yotei-array-layers-2026-10-04.md) |

## Dated development reports

**January 2, 2027 · Jusant on Intel MacBook Pro · MoltenVK.** On the
second VideoOut frame, the renderer rejected 66 draws and 5 compute
dispatches, down from 82 and 17. That frame took **165.0 seconds**, up
from **43.8 seconds**. These two startup samples do not establish gameplay FPS.
macOS recorded a Radeon GPU restart during a later texture experiment.
We removed the experimental path and tested the new 30-second timeout
with a simulated GPU stall. [Full test report](development/jusant-moltenvk-2027-01-02.md)

**November 14, 2026 — OXIDE Room 104 Vulkan missing geometry:** retain
initialized scene depth/stencil across shadow passes instead of destroying
it at the former 16-attachment cache limit. The introduction and GET UP
background now show room geometry. Captured AO inputs retain all 4,665,600
active depth pixels; four native depth probes pass. Verification after
confirming GET UP and long-session memory-pressure testing remain open.
[Evidence, limitations and captures](development/oxide-room-104-vulkan-depth-retention-2026-11-14.md).

**November 14, 2026 — OXIDE Room 104 Vulkan scene scaling:** the final
resolve now executes the guest shaders, preserving the transform from an
active 2880×1620 scene inside its 3840×2160 allocation. This removes the
upper-left 75% image while keeping later overlays at their intended size.
The run reaches **GET UP** with zero recorded GPU gap counters; **274 Vulkan
unit tests and four native GPU probes pass**. Character control, complete
rendering and gameplay FPS remain unverified.
[Diagnosis, validation and before/after captures](development/oxide-room-104-vulkan-resolve-2026-11-14.md).

**November 12, 2026 — GTA III DirectX 12 startup progress:** native sampler
address modes, single-sample CMASK fast clears and sRGB color targets remove
successive startup rejections. The legal notice and illustrated loading screen
now render. Color mip/slice views pass target validation in the next reflection
draw; BC6H unsigned/signed HDR sampling is implemented and hardware-tested,
with its in-game follow-up still pending. **57/57 D3D12 tests** and the complete
native GPU suite pass, including 180 sampler, 36 sRGB, 216 mip/slice and 576 BC6H
checks. The standard runner is rebuilt. **DirectX menu, gameplay and FPS are
not yet verified; the existing playable grade refers to Vulkan.**
[Implementation, remaining boundary and captures](development/gta3-d3d12-startup-2026-11-12.md).

**November 7, 2026 — Jets 'n' Guns 2 DirectX 12 performance:** retain ordered
draws across GPU acquire packets, use the bounded copy pool, and enlarge the
surface-conversion cache. The menu measures **1.22 FPS** over 40 presentations
in 32.801 seconds, versus earlier 0.7–0.8 FPS window readings. Rendering remains
slow: attachment transfers and cache churn are still significant. **51 D3D12
tests** and the complete native GPU probe pass; `game-run.exe` is updated.
Gameplay and completion are not revalidated on DirectX; the playable grade
remains the Vulkan result.
[Measurements, limitations and screenshot](development/jets-d3d12-performance-2026-11-07.md).

**November 7, 2026 — Dreaming Sarah DirectX 12 startup:** support for type 17
NGG auto rectangles removes the first-draw `UnsupportedPrimitive` stop. Two
launches reach the main menu; **51 D3D12 tests** and the complete native GPU
suite pass. Gameplay, control and sustained FPS are not verified on DirectX.
The existing Playable · Completable grade remains the Vulkan result.
[Implementation, validation and menu capture](development/dreaming-sarah-d3d12-startup-2026-11-07.md).

**November 7, 2026 — Arkanoid: Eternal Battle:** the maintainer confirms
**Playable · Completable on Vulkan**, with good gameplay FPS; no new numerical
Vulkan benchmark is claimed. DirectX 12's three startup sampler rejections are
fixed, and native BC7 support handles the large menu atlases. The rebuilt runner
reaches the mode-selection menu; rendering remains very slow and DirectX gameplay
and completion are unverified. All **51 D3D12 tests**, **544 sampler comparisons**
and the complete native GPU suite pass.
[Implementation, API-specific results and new capture](development/arkanoid-d3d12-startup-2026-11-07.md).

**November 7, 2026 — OXIDE Room 104 DirectX 12 startup progress:** utility
HTILE expansion, checked compute loops, sampled compute textures, nonzero mip
views, uniform DCC storage/sampling, RGB10A2 sampling and R8 render targets now
pass their reproduced stops. Trailing masked attachments no longer cause false
extent failures. **The game still stops on DCC for an RGBA16_FLOAT raster
attachment; menu, gameplay and FPS remain unverified on DirectX.** All 51
D3D12 unit tests and the complete native GPU suite pass; the standard runner
is rebuilt. The existing Vulkan result is unchanged.
[Changes, validation and remaining blocker](development/oxide-room-104-d3d12-startup-2026-11-07.md).

**November 5, 2026 — Big Helmet Heroes DirectX 12 startup progress:** native
compute-image execution and packed 10-bit SDR scanout remove the first two
stops. The first presented frame is still blank; the next color draw rejects
CMASK fast-clear metadata. **Menu and gameplay are not yet reached on DirectX.**
All 50 portable D3D12 tests and the full native GPU probe pass. The earlier
Vulkan result is unchanged; no FPS improvement is claimed.
[Implementation, validation and remaining blocker](development/big-helmet-heroes-d3d12-startup-2026-11-05.md).

**November 5, 2026 — Jets 'n' Guns 2 DirectX 12 startup:** fixed the first-draw
`MissingDepthTarget` stop by respecting independently disabled depth/stencil
plane formats. Native D3D12 now reaches the animated main menu with readable
options; **50/50** boundary tests and the complete hardware probe pass. The
149.6-second run reached logged flip 108. Rendering remains slow; gameplay,
audio quality and completion were not verified on DirectX. The existing
**Playable · Completable** grade describes Vulkan.
[Report](development/jets-d3d12-startup-2026-11-05.md) ·
[Menu capture](images/jets-d3d12-menu-2026-11-05.jpg).

**November 1, 2026 — ASTRO BOT movement tutorial after the blur fix:** the same run passes DualSense wake-up and reaches the third-person scene with the movement prompt and objective marker. A stationary-camera interval measures **5.33 FPS** (160 flips/presents in 30.000633 s). The new capture remains sharp; the maintainer also reports the fix visible in the window. Profile samples have zero draw/dispatch failures and unsupported compute, with **12 unresolved storage bindings** and **234.6 MiB/frame readbacks** remaining. This is not a paired speedup or a fresh movement-input verification. [Capture, measurement and remaining limits](development/astro-bot-compute-dcc-2026-11-01.md#movement-tutorial-follow-up).

**November 1, 2026 — ASTRO BOT compute/DCC hand-off, visually confirmed:** stale DCC metadata cleared the sharp computed scene before bloom. In one process, toggling the correction **on/off/on** restores, loses and restores the sharp image at the crash-site DualSense prompt. Paired captures are published; three 30-second intervals measure **4.77 / 4.80 / 4.67 FPS**, with no speedup claimed. **606/606 GPU/Vulkan tests**, **18 native GPU cases**, the runner and related clear/blend probes pass. Twelve unresolved storage bindings and heavy readbacks remain. [Diagnosis, validation, measurements and before/after captures](development/astro-bot-compute-dcc-2026-11-01.md).

**November 1, 2026 — ASTRO BOT bloom blend-state correction:** pass captures show that the sharp crash-site scene survives depth of field but disappears when bloom requests a destination constant of **0.9** and Vulkan uses zero. The common decoder and Vulkan dynamic state now preserve all four constants, including channel mappings and reused draws/pipelines. **605/605 GPU/Vulkan tests**, native blend/alpha/dynamic-state probes and the full runner build pass. The live follow-up confirms that blend constants alone are insufficient: old DCC metadata also clears the computed sharp image. The separate [compute/DCC follow-up](development/astro-bot-compute-dcc-2026-11-01.md) covers the second defect; no corrected gameplay image or FPS gain is claimed here. [Diagnosis, implementation and validation](development/astro-bot-blend-constants-2026-11-01.md).

**November 1, 2026 — ASTRO BOT conditional sampler recovery:** the crash-site pixel shader selects between distinct samplers through a uniform scalar branch. Checked producer-based recovery now resolves the captured case without guessing a sampler or skipping a draw. Unknown, wave-dependent, loop-carried and memory-writing cases remain conservative. **603/603 GPU/Vulkan tests and the complete runner build pass**; the ordinary runner is updated and reaches the title. Live crash-site validation is pending. The preceding packed-copy comparison measures **5.51 / 5.56 / 5.56 / 5.44 FPS**, with 234.6 MiB of readbacks per frame and blur still present. [Implementation, validation and limits](development/astro-bot-uniform-samplers-2026-11-01.md) · [Measured scene and screenshot](development/astro-bot-linear-copies-2026-11-01.md#candidate-crash-site-comparison).

**November 1, 2026 — ASTRO BOT crash-site control and packed CPU copies:** DualSense wake-up and left-stick movement confirm character control. Four stationary gameplay intervals measure **4.67–5.16 FPS**, without a convincing gain from completion batching. A separate optimization sends large contiguous image ranges through the bounded copy pool, preserving slice gaps, mip offsets and single-worker/padded-row paths. **601/601 GPU/Vulkan tests pass**. Isolated copies improve, but this does not establish a gameplay FPS gain. Pronounced blur, one failed draw per profiled frame and 12 unresolved storage bindings remain. [Implementation, evidence, limits and gameplay capture](development/astro-bot-linear-copies-2026-11-01.md).

**November 1, 2026 — Vulkan linear-image completion batching:** independent outputs share a transfer and retirement while preserving CPU replacement, row padding and completion visibility. Native three-image probes reduce submissions **4 → 2**; overlapping allocations retain **4 → 4**. **271/271 Vulkan tests** and native 2D/3D mip-chain probes pass. Four same-process ASTRO BOT title intervals repeat **11.71 FPS without batching and 11.82 FPS with batching**, approximately **+0.95%**. Readback volume remains 113,764 KiB/frame and 12 unresolved storage bindings remain. The path is enabled by default; this is a modest title result, not a measured gameplay gain. [Implementation, validation, measurements and capture](development/astro-bot-linear-readbacks-2026-11-01.md).

**November 1, 2026 — ASTRO BOT verified internal 1080p profile:** the loader selects the existing 1920x1080 mode for the exact PPSA21564 v01.018.000 executable, checking its SHA-256 and 13 byte guards before changing six bytes in memory. Installed game files remain unchanged. Paired Vulkan title-screen intervals improve from **11.10 to 11.63 FPS** over 90 seconds and **11.05 to 11.43 FPS** over a further 60 seconds (**+3.5–4.8%**). Separate 60-second intervals record **9.92 and 7.50 FPS** in the opening, then **4.63 FPS** at the crash-site DualSense wake-up prompt; these have no matched baseline and free character control remains unconfirmed in this run. Some 2432x1368 intermediates, 4K final targets, heavy GPU readbacks, intermittent unresolved storage bindings and crash-site sampler warnings remain. This is a development build, not a new release or a gameplay-performance claim. **18 focused tests and 15/15 build steps pass.** [Implementation, measurements and captures](development/astro-bot-1080p-2026-11-01.md).

**October 30, 2026 — KeyWe save slots and tutorial:** the save-memory API now returns `MEMORY_NOT_READY` before setup and accepts a no-output readiness query afterward. The shipped `Dialogs.prx` joins Unity's deferred module list for directory and ZArchive launches. Fresh-save and restart runs reach the post-office tutorial; **734 HLE tests pass**. **Playable · Completable** is the maintainer-confirmed status; the local development check covers saves and the opening tutorial. [Report and before/after captures](development/keywe-save-slots-2026-10-30.md).

**October 30, 2026: Super Woden GP DirectX 12 text.** Implemented missing `DMA_DATA` transfers that left font atlases filled with `0xCD`. Map labels, credits and INFO text now render correctly, including French accented characters. **48/48 D3D12 tests** and native GPU probes pass; a 72.4-second repeat has no logged fault/rejection. No race or FPS claim. [Diagnosis and checks](development/super-woden-gp-d3d12-fonts-2026-10-30.md) / [Updated DirectX 12 capture](images/super-woden-gp-d3d12-text-2026-10-30.jpg).

**October 30, 2026 — Super Woden GP DirectX 12 startup:** added native RGBA16F targets/textures, hardware default fragment inputs, 3D volume sampling and R16_UNORM textures. The post-logo stops are cleared and the map renders; several text labels still appear as rectangles. All **46 D3D12 tests** and native GPU probes pass, including 1,360 volume comparisons. No race/FPS/completion claim. [Diagnosis and validation](development/super-woden-gp-d3d12-startup-2026-10-30.md) · [DirectX 12 capture](images/super-woden-gp-d3d12-map-2026-10-30.jpg).

**October 29, 2026 — Super Woden GP interface orientation:** corrected the shared Vulkan copy orientation and preserved guest vertex/UV transforms for buffered fullscreen draws. Map and dealership captures show upright text and icons. All 267 Vulkan tests and native orientation checks pass; memory growth and race gameplay remain unresolved/unverified. [Report and captures](development/super-woden-gp-ui-orientation-2026-10-29.md).

**October 29, 2026 — OXIDE Room 104 post-Cross black screen:** per-lane FLAT pointer snapshots fix the first compute failures. A virtual Unreal raster preference for PPSA07653 bypasses the remaining unsupported ray-tracing material calls using the engine's own rendering path. The test advances through the introduction to a GET UP prompt; character control, rendering correctness and completion remain unverified. **326 GPU tests** and directory/archive launch-document regressions pass. [Diagnosis, capture and limitations](development/oxide-room-104-raster-startup-2026-10-29.md).

**October 29, 2026 — ASTRO BOT PPSA21567 native APR follow-up:** issue #8's latest log contains one advertised command backed by 20 zero bytes. Speculative zero-as-NOP acceptance was removed; actual tagged NOPs remain supported. `PS5_HLE_BUNDLED_MODULES=libSceAmpr.sprx` provides a selective comparison through the existing HLE file-reading implementation, without removing other bundled drivers. **The reporter's startup is not confirmed fixed; local PPSA21564 uses a different path.** [Evidence and retest instructions](development/astro-native-apr-followup-2026-10-29.md).

**October 29, 2026 — Jets 'n' Guns 2 first-run startup:** reproduced issue #9 with an empty save directory, then fixed named save mounts incorrectly rejecting valid empty containers. The rebuilt Vulkan runner reaches the main menu, completes create/read-only remounts and writes a new profile. All **730 HLE tests** pass. Existing user saves were kept separate. [Diagnosis and validation](development/jets-first-run-save-mount-2026-10-29.md) · [Menu capture](images/jets-first-run-menu-2026-10-29.png).

**October 29, 2026 — Quake II DirectX 12 textures and interpolation:** SCC recovery now preserves comparisons across vector-memory instructions. The live run passes the former vertex-descriptor, cube-sampling and flat-interpolation stops. Native cube/2D arrays and mip chains preserve selected faces and layers; flat inputs support MOV P0 and first/last triangle-list provoking vertices. Shader anisotropy preserves point/bilinear XY and mip filtering. All **324 GPU tests**, **44 D3D12 tests** and the native GPU suite pass, including 60 array/cube frame comparisons in each of three cache configurations, 16 flat/smooth comparisons, 280 mip-chain checks and 128 anisotropic checks. The captured frame is the startup warning, **not gameplay**; automatic-demo rendering and D3D12 gameplay FPS remain unverified. [Startup capture](images/quake-ii-d3d12-startup-2026-10-29.png) · [Implementation, test limitations and checks](architecture/d3d12.md#quake-ii-resource-capture-and-cubemaps-october-29-2026).

**October 29, 2026 — Quake II DirectX 12 depth decompression and MRT:** null-export HTILE utility passes now expand depth/stencil, and native simultaneous rendering supports up to eight color targets with mixed RGBA8 UNORM/SNORM and RG16 float formats. All **41 D3D12 tests** and the native GPU suite pass. The live run reaches level initialization and passes the five-target layout checks; the next blocker is `DynamicGraphicsBufferNotImplemented` in a vertex buffer descriptor. **Automatic-demo rendering and gameplay FPS on D3D12 remain unverified.** Existing playable results and captures are Vulkan. [Implementation and current boundary](architecture/d3d12.md#quake-ii-depth-decompression-and-mrt-october-29-2026).

**October 29, 2026 — Quake II DirectX 12 indirect draws and shadow bias:** the counted indirect draw list and fractional shadow-depth bias now execute through native D3D12. The changes pass 39 unit tests, the full GPU probe suite and a ReleaseFast runner build. A live retest advances to a later depth-decompression rectangle rejected as `MissingAttachment`; menu and automatic gameplay-demo rendering are not yet verified. Vulkan compatibility and FPS claims remain unchanged. [Implementation, checks and current blocker](architecture/d3d12.md#quake-ii-indirect-draws-and-shadow-bias-october-29-2026).

**October 28, 2026 — Fork diagnostics and offline-service integration:** four commits from kleinergoo7 add Vulkan readback/draw diagnostics, nested `/devlog/app` file opening and NP/UDS exports. Integration fixes keep the draw audit opt-in, correct the three-argument account-language ABI, share sync/async request lifetime tracking, report offline operation errors, initialize all 24 telemetry-statistics bytes and validate host log paths/open flags. Original commit attribution is retained. This is infrastructure work; no game compatibility or FPS result changes. [Review, validation and limitations](development/fork-bringup-integration-2026-10-28.md).

**October 28, 2026 — DirectX 12 startup progress in Quake II and Asterix:** native stencil, HTILE, rectangle and BGRA support pass the initial draws. Quake II's next cyclic pixel shader now executes with a checked completion flag; a shader that exhausts its budget rejects the whole group before publishing attachment bytes. Native depth-only rendering removes the subsequent `MissingColorTarget` failure, including null exports and pixel discard. Both grouped and immediate Quake II retests now stop at the still-unsupported `DRAW_INDEX_INDIRECT_MULTI`; Asterix still stops at a 1920×1080 2× MSAA target. The follow-up passes 36 D3D12 unit tests, six shared dispatcher tests and the extended native GPU suite on the RTX 3070 Ti. The local runner is rebuilt. These are startup improvements, **not verified DirectX menu/gameplay compatibility or FPS measurements**; Vulkan grades remain unchanged. [Implementation, checks and remaining blockers](architecture/d3d12.md#asterix-and-quake-ii-startup-work-october-28-2026).

**October 28, 2026 — ZArchive and Demon's Souls bring-up integration:** PR #10 adds read-only `.zar` streaming, APR/AMPR lifecycle fixes, fault guards, optional RenderDoc capture and base-level staging of multi-level 2D storage views. Maintainer corrections address Windows compilation, capture boundaries, Fiber option initialization, archive cache corruption after failed reads, and launcher path/metadata handling. Demon's Souls is not available for local verification; its two unknown atomic-wait imports remain provisional. No gameplay, completion or FPS claim is made. [Integration details, checks and limitations](development/zarchive-pr10-integration-2026-10-28.md).

**October 24, 2026 — ASTRO BOT RGB-only HDR pass:** an NVIDIA RGBA16F write-mask bottleneck is reproduced in an isolated draw. Integer GPU alpha save/restore reduces its warmed median from **161.448 to 3.593 ms**, preserving every alpha bit and the original effects/resolution. All **267 Vulkan tests**, exhaustive half-float alpha comparisons and eight retained-render-pass configurations pass. The rebuilt runner enables the path by default. Same-process title comparison: **11.55 FPS before, 12.20–12.35 FPS after**. These are title and isolated-pass measurements; a matched gameplay FPS result is still pending. [Investigation, exact preservation and measurements](development/astro-bot-rgb-mask-performance-2026-10-24.md).

**October 24, 2026 — ASTRO BOT streamed texture fix:** respecting image MIN_LOD prevents sampling unresident high-detail mips. Panel noise and excessive rainbow glow disappear in the repeated opening shots; the maintainer confirms corrected opening graphics. Before/after captures, **266 passing Vulkan tests**, eight native GPU clamp cases, and a **10.90 FPS** opening interval are recorded. This is not a paired speedup or a new gameplay/completion result. [Cause, implementation, validation and captures](development/astro-bot-texture-min-lod-2026-10-24.md).

**October 24, 2026 — ASTRO BOT long compute loops:** an isolated particle replay reproduces truncation at **2,340 of 4,000 iterations** with a 65,536-block guard. Larger finite guards finish with byte-identical output. The ordinary compute guard is raised to 1,048,576 block visits with explicit exhaustion reporting; native regressions cover short and wide 5,550-iteration loops. The intermediate live run still shows color/material defects and stops later in the cinematic; the final candidate needs a fresh gameplay check. No new gameplay FPS or full graphics fix is claimed. [Replay evidence and remaining-defect capture](development/astro-bot-graphics-2026-10-24.md#afternoon-follow-up-reproduce-the-particle-loop-before-raising-the-guard).

**October 24, 2026 — ASTRO BOT graphics milestone:** character control is confirmed, and the maintainer reports corrected graphics after restarting the new build. RG16F DCC clears and protection of clean pinned storage images prevent stale data from reaching later effects. Two fresh opening-cinematic captures accompany a **266-frame / 30.0002-second measurement (8.87 FPS)**. The earlier 6.97 FPS gameplay interval is a different scene, so no paired speedup is claimed. Targeted DCC and native GPU checks pass, including 64 full-image overwrite configurations. A later cinematic capture still shows patchy surfaces and color artifacts. The same crash-site scene, later levels and completion still need verification. [Graphics investigation, measurements and images](development/astro-bot-graphics-2026-10-24.md).

**October 23, 2026 — ASTRO BOT native APR zero dword (issue #8):** the reporter's PPSA21567 build rejected its first native APR submission because the stream began with a zero dword. Such a dword is now accepted as a one-dword no-op only when counting it reproduces the header's command count; every other unknown form is still rejected before execution, and rejections log the header and leading stream words. 15 APR, 23 AMPR and 11 AMM tests and the complete 709-test HLE suite pass. **Not confirmed on the reporter's build; no gameplay or FPS result.** [Analysis and limits](development/astro-native-apr-black-screen-2026-10-20.md#follow-up-zero-first-dword--october-23-2026).

**October 21, 2026 — Severed Steel flicker fix:** GPU-written linear exposure images are published before guest completion, replacing stale CPU data that produced extreme lighting values. The user confirms that the repeated black frames disappeared. Final-position vertex clipping, RGBA16 UNORM DCC clears, depth array views and conservative buffer overlap bounds are included. The fresh stationary measurement is **8.70 FPS** (261 flips / 30.0004 seconds), with 1080p output and internal targets up to 3264×1836. The 13 FPS goal remains open. Native completion, CPU-reuse, clipping, clear and depth probes pass; a new unedited gameplay-window capture accompanies the report. Runs are paused at the user's request. [Follow-up and screenshot](development/severed-steel-startup-2026-10-21.md#october-21-follow-up-flicker-and-gpu-to-cpu-visibility).

**October 21, 2026 — Severed Steel first-level repeat:** the game-supported `-noraytracing` switch bypasses the original RT shader rejection. Shader-header scratch sizing and corrected presentation of UI over background movies accompany successful New Game and Continue checks in **Trash Compactor**, with keyboard movement verified. Six stationary counter samples measure **9.2–10.1 FPS** (mean **9.75**); visible dark/speckled rendering defects remain. The report includes real menu/gameplay captures, the local command-line requirement, validation and the earlier memory/disk-space failures. This is a development build, not a completion claim. [Full report and screenshots](development/severed-steel-startup-2026-10-21.md).

**October 20, 2026 — ASTRO BOT native APR loading follow-up (issue #8):** the reporter confirms that PPSA21567 links, but its loading thread stops on an empty duplicate object-definition name. Native AMPR command buffers previously failed kernel submission because they were absent from the HLE registry. They now execute packed file reads, gather/scatter, mappings, waits, counters and completion events; malformed streams fail before execution and errors cannot be converted to success by stale zero errno. A failing-before/passing-after asset-read regression and 14 APR, 23 AMPR and 11 AMM tests pass. The reporter's exact `fakelib` build still needs verification; this is **not a new gameplay or FPS result**. [Evidence, implementation and limits](development/astro-native-apr-black-screen-2026-10-20.md).

**October 20, 2026 — Raiden IV Vulkan CPU and upload optimizations:** exact-byte transient upload reuse, validated scalar-walk caching, GPU-only buffer loads, indexed submission snapshots and batched resource reads reduce CPU preparation overhead. The latest warm-cache first-level route measures **86.59 FPS over 1,800 frames**, with **96.00 FPS** in its opening and a lowest 60-frame interval of **50.58 FPS**. Scripted deaths/Continue overlays are included; sustained 60 FPS is not established. All 283 periodic GPU-gap reports are zero, 324 GPU and 263 Vulkan tests pass, and four native rendering probes pass with validation enabled. The measured profile is selected automatically for PPSA08832 on Vulkan, including a 4,096-entry transient-upload cache. Existing compatibility grades and audio limitations remain unchanged. [Measurements, implementation and limits](development/raiden-iv-vulkan-performance-2026-10-20.md).

**October 20, 2026 — DirectX 12 exceeds 2 FPS in Raiden IV's level introduction:** validated guest-shader/translation caches, immutable sampled-image snapshots with alias-safe page proofs, shared native inputs, persistent descriptor heaps and larger scratch slot capacity remove repeated work. Up to 64 draws share a group; its existing 128 MiB budget now counts shared image storage once. The measured scene improves from the preceding eight-draw build's **0.2815 FPS** to **2.4704 FPS**: **156 frames in 63.148 seconds**, with twelve 13-frame intervals at **2.434–2.554 FPS**. There are 761 draws and 17 completed groups per frame, no new native allocations/compilation, and no recorded backend rejection or guest fault during the window. All 30 portable DirectX tests, 43 memory tests and native GPU checks pass; the relocated cache also preserves the 257 passing Vulkan tests. Ten pre-existing RDNA2 failures and one test leak are documented. The signed runner and a new runway/ship/HUD capture are available; runs are stopped. This meets the scene's 2 FPS target, **not whole-game playability or verified ship control**. Vulkan grades remain unchanged. [Implementation, measurements and capture](architecture/d3d12.md#immutable-inputs-and-wider-groups-october-20-2026).

**October 20, 2026 — DirectX 12 ordered graphics batches:** up to eight consecutive draws sharing color/depth targets now use one attachment upload, command list, wait and final readback. Dependency reads, guest writes, synchronization and submission completion drain the group first; each draw retains its own input snapshots and native resources. Object-slot limits accommodate the longer lifetimes while both pool byte budgets remain 256 MiB. All 26 portable tests and the native GPU suite pass, including 144 complete color/depth comparisons, changing input snapshots, failure recovery and full-capacity resource/PSO lifetime checks. Two launches of the same signed runner compare 14 warm Raiden IV level-opening frames each: **10.031 → 3.552 seconds/frame (2.82x throughput; 0.0997 → 0.2815 presented FPS)**. Approximately 766 draws become 100 completed groups per frame; no further native resource allocations occur in the measured windows. This remains far below playable speed and is not a gameplay benchmark. A new capture shows the runway, ship and HUD; character control and full graphics coverage remain unverified. Grouping defaults to eight; `PS5_D3D12_DRAW_BATCH=1` selects the control path. Runner rebuilt and signed, runs stopped, Vulkan grades unchanged. [Implementation, measurements and capture](architecture/d3d12.md#bounded-graphics-submissions-october-20-2026).

**October 20, 2026 — DirectX 12 optional attachment retention:** completed color/depth targets can reuse their native storage after exact comparisons with fresh pixels and the last completed readback. No extra CPU shadow or GPU budget is added; invalidation covers borrowed/evicted storage and failed draws. All 26 portable tests and the native GPU suite pass, including 48 complete color/depth results in each of three retention/budget modes. In Raiden IV's heavy level transition, the new path avoids **11.57--11.58 GiB of logical uploads per frame**, but six warm intervals take **11.439--11.641 seconds**, compared with **9.881--10.231 seconds** in a control run using the same signed binary. **No speedup is established; retention stays off by default** (`PS5_D3D12_ATTACHMENT_CACHE=1` opts in). Per-draw GPU waits, readbacks and copies remain expensive. A new capture shows the runway, ship and HUD behind opening doors; control and playable performance remain unverified. Runner rebuilt and signed, test runs stopped, Vulkan grades unchanged. [Implementation, measurements and capture](architecture/d3d12.md).

**October 19, 2026 — DirectX 12 optional upload retention:** retain completed read-only GPU buffers and sampled textures only after exact comparisons with fresh bytes, using at most 128 MiB of CPU proofs within the existing 256 MiB native resource pool. All 26 portable tests and the native GPU suite pass, including full-image comparisons, changed contents and budget/eviction checks. Raiden IV avoids about 4.42 GiB of logical uploads per heavy transition frame, but five warm intervals take **11.286--11.645 seconds**, versus 10.231--10.430 in the preceding run. **No speedup is established; the new cache stays disabled by default** (`PS5_D3D12_UPLOAD_CACHE=1` opts in). The game continues past the doors to a cloud backdrop and HUD; a new capture records this stage introduction, not verified control or playable performance. Copies, exact comparisons and per-draw GPU waits remain expensive. Runner rebuilt and signed, test stopped, Vulkan grades unchanged. [Implementation, measurements and capture](architecture/d3d12.md).

**October 19, 2026 — DirectX 12 surface-conversion reuse:** add a separate 64-entry / 256 MiB cache that reuses texture, attachment and scanout conversions only after exact comparisons with fresh guest bytes. Guest writeback and failure handling remain active. All 26 portable tests and the full native GPU suite pass, including cached/uncached depth and resource comparisons. In Raiden IV's heavy transition, conversion storage settles at 183,455 KiB; each measured frame avoids 2,831--2,832 detiles and 1,076--1,082 retiles without further eviction or compilation. Five warm intervals before profiling take **10.231--10.430 seconds per frame**, versus 13.257--13.704 in the preceding run. These are separate loading-transition observations, not gameplay FPS. Tiled-conversion CPU samples drop from 626/1,297 to 93/1,282; copies, exact comparisons and per-draw GPU waits dominate. A new capture shows the level and HUD behind the opening doors; control and playable speed remain unverified. Runner rebuilt and signed, test stopped, Vulkan grades unchanged. [Implementation, validation and capture](architecture/d3d12.md).

**October 19, 2026 — DirectX 12 CPU staging reuse:** add a separate 128-buffer / 256 MiB scratch pool for graphics snapshots, textures, color/depth and scanout. Every use still reads fresh guest contents; writeback preserves newly changed padding, and active leases cannot alias or be evicted. All 23 portable tests and the full native GPU suite pass, including resource-sampling checks with CPU retention disabled/enabled. Raiden IV's heavy transition stabilizes at 109,459 KiB / 76 CPU allocation misses; the first three warm frames each reuse 21,563 CPU buffers without new allocations. Six warm intervals before profiling take **13.257--13.704 seconds per frame**, versus 19.046--20.003 in the previous run. These are separate loading-transition observations, not gameplay FPS. Memory-filling samples drop from 286/1,292 to 19/1,297; surface conversion, copies and synchronous waits dominate. The level and score HUD appear behind opening doors, but control remains unverified. Runner rebuilt and signed, test stopped, Vulkan grades unchanged. [Implementation, validation and limits](architecture/d3d12.md).

**October 19, 2026 — DirectX 12 native resource reuse:** add a completion-gated graphics storage pool bounded to 256 objects / 256 MiB, retaining fresh guest uploads and full writeback. All 17 portable tests and the native GPU suite pass, including complete pooled/unpooled color/depth comparisons and eviction/overflow checks. Raiden IV's heavy transition settles at 163 objects / 167,360 KiB with no eviction; two consecutive warm frames reuse 39,760 resources each without new allocations or compilation. Presentation intervals are 19.360 and 19.154 seconds, versus roughly 33 seconds in the preceding run; these are separate loading-transition observations, not gameplay FPS. Surface conversion, memory filling/copying and synchronous waits remain the main work. The level becomes visible behind opening doors, but control is unverified. Runner rebuilt and signed, test stopped, Vulkan grades unchanged. [Implementation, validation and limits](architecture/d3d12.md).

**October 19, 2026 — DirectX 12 dynamic graphics scalars:** move changing VS/PS register values into a per-draw read-only buffer instead of recompiling shaders for each value set. Eight complete images match independent literal-shader references; all 17 portable tests and the native GPU suite pass. In Raiden IV's heavy level transition, the cache stabilizes at 35 shaders / 31 PSOs and 828 ms total compilation, replacing the preceding run's 812 new shader compilations per heavy frame. Five warm presentation intervals still take 32.521--33.932 seconds each with no new compilation: surface copies, tiling, allocation and GPU waits dominate. Loading doors begin opening and reveal the level; gameplay/control and a gameplay FPS gain are unverified. Signed runner updated, test stopped, Vulkan grades unchanged. [Implementation, validation and limits](architecture/d3d12.md).

**October 19, 2026 — Native DirectX 12 triangle fans:** implemented bounded fan-to-list expansion with automatic and 8/16/32-bit indices, signed base vertices, winding and primitive restart. All 17 portable D3D12 tests and the native GPU suite pass, including 252 fan/reference comparisons. Raiden IV passes the former fan rejection and processes additional level shaders, but the loading transition remains extremely slow: one adjacent-frame interval incurs 812 shader-cache misses and 44.655 seconds of compilation. Visible gameplay/control and an FPS gain are not established. Local runner rebuilt and signed; Vulkan compatibility grades are unchanged. [Implementation and live evidence](architecture/d3d12.md).

**October 19, 2026 — DirectX 12 vertex descriptor recovery:** preserve proven scalar conditions across vector instructions when recovering packed vertex-buffer descriptors. All 19 scalar-resource tests and the full native GPU suite pass. A fresh Raiden IV run passes the former buffer failure and advances to a ten-vertex triangle-fan draw, which stops explicitly at `UnsupportedPrimitive`. Fan-to-list conversion is the next observed blocker; no complete gameplay frame, control or FPS improvement is claimed. Local runner rebuilt and Authenticode-signed; Vulkan compatibility grades are unchanged. [Implementation, validation and live result](architecture/d3d12.md).

**October 19, 2026 — Native DirectX 12 viewport depth:** explicit guest 0..1 pixel-depth clamps now support out-of-range viewport transforms while preserving GL/DX clipping and small D32 values. All 15 portable boundary tests, two targeted shared-IR tests and the native GPU suite pass, including 1,280 new viewport cases and the existing 960 depth configurations. A fresh Raiden IV run passes the former unrestricted-depth rejection after weapon selection; the next blocker is vertex-buffer descriptor recovery (`DynamicGraphicsBufferNotImplemented`, ES `0x418600`, PC `0x104`). No completed gameplay frame or FPS improvement is established. Signed local runner updated; Vulkan grades are unchanged. [Implementation and live result](architecture/d3d12.md).

**October 18, 2026 — Native DirectX 12 guest depth:** implemented D16/D32 attachments, all eight depth comparisons, write masks and read-only views. Linear and depth-tiled guest layouts preserve untouched bytes and carry GPU depth results into subsequent draws. All 14 portable tests and the native GPU suite pass, including 960 depth configurations and rejected-layout/writeback checks. Raiden IV again reaches weapon selection, then stops on the first gameplay draw because its observed viewport depth range is -1..1; its D32 attachment layout now passes staging. No gameplay frame or FPS improvement is established. Signed local runner updated. HTILE, depth clears, stencil, multiple color targets and asynchronous resident-resource rendering remain unimplemented. [Implementation, live result and next blocker](architecture/d3d12.md).

**October 18, 2026 — Native DirectX 12 packed textures:** implemented native RGBA4444 sampling with guest channel selectors, tiled layouts and padded upload rows. All 12 portable boundary tests and the GPU probes pass, including 32 packed-versus-expanded texture comparisons. A fresh Raiden IV run passes the former packed-format blocker, renders the introductory video and reaches the labeled main menu, OverKill setup and weapon selection. Entry into the level stops explicitly at an unimplemented depth test/write draw. Menu throughput is only about 1 FPS; this is experimental D3D12 progress, not a change to the Vulkan compatibility grade or a gameplay result. [Implementation, limits and menu capture](architecture/d3d12.md).

**October 18, 2026 — Animal Well NGS2 import:** added `sceNgs2VoiceQueryInfo` (`9eic4AmjGVI`), the missing import reported in [issue #7](https://github.com/iStark/PS5PCEM/issues/7). Channel queries return configured per-voice state with exact output-size and writable-memory checks. Tests cover the registered guest entry point, channel changes, voice lifetimes and memory boundaries. No local Animal Well run or compatibility grade is established. [Implementation and validation](development/animal-well-ngs2-query-info-2026-10-18.md).

**October 17, 2026 — Raiden IV audio and rendering:** rack-scoped voice allocation, bounded ATRAC9 decoding and memory waveform parsing restore effects. The user confirms button sounds; background music remains incorrect. Retained Vulkan passes, optional update-after-bind image banks and unchanged-register snapshot reuse reduce unnecessary work. A moving first-level interval measures **39.75 FPS over 1,193 frames / 30.013 seconds**; later heavy combat is around **18–22 FPS**, so **sustained 60 FPS is not achieved**. New gameplay capture and maintainer-assigned **Playable · Completable** grade; completion and long-session stability remain unverified. [Implementation, validation and limits](development/raiden-iv-audio-rendering-2026-10-17.md).

**October 16, 2026 — ASTRO BOT storage copies and queue discovery:** final animated-title confirmation **20.07 FPS over 2,640 frames / 131.56 seconds**, with 60-frame blocks at **18.39–21.68 FPS**. Checking CPU replacement before copying obsolete storage removes **26.125 MiB per frame**; paired result **19.55 → 19.99 FPS**. Queue discovery removes about 117 repeated probes per frame, with an inconclusive 20.09 → 20.15 FPS difference. **680 HLE tests, 274 Vulkan tests and 64 native overwrite configurations pass.** New title capture, signed runner and website history in all eight languages. This establishes a 20 FPS title average in this run; **20 FPS minimum, cinematic correctness and character control remain unverified**, with 12 unresolved storage bindings. [Measurements and validation](development/astro-bot-storage-readbacks-2026-10-16.md).

**October 16, 2026 — ASTRO BOT resource walks and content checks:** immutable shader/layout references, compact descriptor keys, content fingerprints and loop-write masks reduce CPU work. Final title confirmation: **17.83 FPS over 2,640 frames / 148.07 seconds**, 60-frame blocks **16.08–19.75 FPS**. The last comparison is **17.85 → 17.88 FPS**; aggregate FPS improvement over the previous 18.05 FPS confirmation is not established. **582 GPU/Vulkan tests, 308 Debug GPU tests and five native probes pass.** New title capture and signed local runner. **20 FPS is unmet; 12 unresolved bindings, cinematic defects and unverified character control remain.** [Changes, measurements and rejected experiments](development/astro-bot-resource-walks-2026-10-16.md).

**October 15, 2026 — ASTRO BOT resource costs and title confirmation:** the latest runner averages **18.05 FPS over 2,640 title frames**, with 60-frame blocks at **16.95–19.59 FPS**. Bounded timeline-counter polling improves the balanced comparison from **17.78 to 18.02 FPS**. Packed linear texture reads, smaller scratch initialization, static-query caches and earlier shared memory/scheduling changes reduce CPU work. **573 GPU/Vulkan tests and native validation pass.** New title capture and signed local runner; 12 unresolved storage bindings, cinematic defects and unverified character control remain. Development build. [Full measurements and rejected experiments](development/astro-bot-resource-costs-2026-10-15.md).

**October 15, 2026 — ASTRO BOT uniform-read and sampled-scan review:** omit 49 unused CPU proof reads per frame and reuse the compute sampled-instruction index. Later balanced comparison: **14.95 versus 14.91 FPS**, 660 frames per mode; no established gain and 25 FPS remains unmet. 560 GPU/Vulkan tests and native Vulkan validation pass. The 12 unresolved storage bindings remain. [Capture, measurements and AnyPS5/KytyPS5 review](development/astro-bot-uniform-scan-2026-10-15.md).

**October 15, 2026 — ASTRO BOT entry scalar reads:** avoid redundant buffer preparation for proven read-only entry loads; preserve producer identity through vertex translation. Balanced title result: **14.92 FPS versus 15.02 FPS**, 660 frames per mode; no measured FPS gain and 25 FPS remains unmet. About 411 buffer preparations avoided per frame. 558 GPU/Vulkan tests and native graphics validation pass; existing RDNA2 failures remain. [Review, capture and results](development/astro-bot-entry-scalars-2026-10-15.md).

**October 14, 2026 — AnyPS5 review and scalar descriptors:** correct unused-field handling for host/GPU scalar buffer reads and recover bounded texture records assembled by multiple loads. ASTRO BOT title: **14.97 FPS**, 660 frames; 25 FPS is not reached. All 556 GPU/Vulkan tests and native validation probes pass; ten broader RDNA2 failures reproduce on the baseline. New title capture; no new Yōtei gameplay/FPS claim. [Review, changes and validation](development/anyps5-descriptor-review-2026-10-14.md).

**October 14, 2026 — ASTRO BOT draw capture and cache comparison:** avoiding unusable replay capture measures **15.33 versus 15.22 FPS**, 660 frames per setting. A larger resource-walk cache did not improve FPS; the default is unchanged. All 553 GPU/Vulkan tests and native validation probes pass. New title capture; **25 FPS and character control remain unverified**. [Measurements and capture](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-avoid-unusable-draw-capture).

**October 14, 2026 — ASTRO BOT storage ownership and scalar loop budgets:** latest balanced title samples measure **14.48 versus 14.26 FPS**, 660 frames per setting. GPU storage-layout conversion preserves native padding, rectangular overwrite proofs avoid redundant uploads, and exact instruction counts govern shared scalar walks. All 551 GPU/Vulkan tests and native validation probes pass. New title capture; **25 FPS is not reached and character control remains unverified**. [Measurements, capture and validation](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-storage-ownership-and-scalar-loop-budgets).

**October 14, 2026 — ASTRO BOT static shader analysis and narrow layouts:** balanced title samples measure **14.25 versus 14.19 FPS**, 660 frames per setting. Reuse of immutable call/NGG analysis, sequential overlap queries and bounded Vulkan waits reduce repeated work. GPU layout support now includes 8/16-bit texels; GPU storage uploads remain off after their slower comparison. All 548 GPU/Vulkan tests pass. New title capture; **25 FPS is not reached and character control remains unverified**. [Measurements, capture and validation](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-static-shader-analysis-and-narrow-layouts).

**October 14, 2026 — ASTRO BOT scalar analysis and queued completion:** balanced title samples measure **13.79 versus 13.43 FPS**, 660 frames per setting. Dependency saturation, indexed scalar merges and cached immutable shader interfaces reduce repeated analysis. Dirty-buffer completion indexing, queued satisfied waits and large host copies also pass checks. All 542 GPU/Vulkan tests pass. New title capture; **25 FPS is not reached and character control remains unverified**. [Measurements, capture and validation](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-scalar-analysis-and-queued-completion).

**October 14, 2026 — ASTRO BOT bounded recording and storage proofs:** a 250-microsecond recording budget improved the balanced title sample from **11.69 to 12.43 FPS**. The subsequent storage comparison measured **12.55 versus 12.49 FPS**, too close to claim another gain, while avoiding 26.125 MiB of redundant hashing per frame. Interior raster conversions pass native checks but have no title hits. The reference clock now uses 100 MHz; native GPU timestamp batching remains optional. All 537 GPU/Vulkan tests and 64 overwrite configurations pass. A new title capture is available; **25 FPS and character control remain unverified**. [Capture, measurements and validation](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-bounded-recording-and-storage-proofs).

**October 14, 2026 — ASTRO BOT scalar checkpoints and uploads:** register snapshots are half the previous size while preserving dependency tracking; scalar uploads no longer clear unused slots. Native tests start with nonzero poisoned buffers and cover loops, changing inputs, pixels and worker/shared paths; 535 GPU/Vulkan tests pass. A 1,320-frame observation measured **11.62 FPS**. The balanced upload comparison measured **11.79 versus 11.69 FPS**, 660 frames per setting, a small 0.9% observed difference. No fresh visual/control check; **25 FPS remains unmet**. [Measurements and validation](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-compact-scalar-checkpoints-and-uploads).

**October 14, 2026 — ASTRO BOT CPU overwrite baselines:** exact texel digests replace retained old-image copies; checked fingerprints also avoid the temporary CPU snapshot. Balanced title comparisons: **11.19 versus 10.83 FPS** for digest baselines and **11.51 versus 11.36 FPS** for direct fingerprints, 660 frames per setting. Each step removes one **26.125 MiB CPU copy per frame**. Native checks cover 32 configurations, padding, newer CPU writes, unavailable fingerprints, aborted preparation and mip publication. No fresh visual/control verification; **25 FPS remains unmet**. [Measurements and fallback guarantees](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-cpu-overwrite-baselines).

**October 14, 2026 — ASTRO BOT relative vector moves:** M0-indexed shader moves now preserve indirect register reads/writes, masked lanes and loop state. Native validation passes 128 GPU dispatches; GPU/Vulkan tests pass 534/534. The warmed animated title measured **10.85 FPS across 1,320 frames**, comparable to the previous build. No new draw/dispatch failures appeared; visual defects and character control remain unverified. The **25 FPS target is not reached**. [Implementation and validation](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-relative-vector-moves).

**October 14, 2026 — ASTRO BOT full-image overwrite proof:** complete compute stores now avoid old-pixel uploads and fully covered raster readbacks, while retaining padding, newer CPU writes and recovery after aborted preparation. Native checks cover immediate/batched commands, DCC metadata preservation and partial-coverage fallback. Balanced title comparison: **10.95 FPS enabled versus 9.68 disabled**, 660 frames each, approximately **13.1% faster**; one raster readback and 25.38 MiB of uploads are avoided per frame. The **25 FPS target remains unmet**. No fresh screenshot or character-control result. [Proof, measurements and validation](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-proven-full-compute-image-stores).

**October 14, 2026 — ASTRO BOT native image and buffer transfers:** exact texel comparisons, GPU retiling and retained padding pass native checks, including CPU changes during GPU waits. Exact interior buffer publication preserves CPU edits and newer overlapping GPU writes; completion batches reuse valid prefetched copies. Vulkan tests pass **259/259**. Balanced title measurements remain **9.42 FPS** with native storage transfers versus **9.55 FPS** with the CPU path, and **9.50 versus 9.55 FPS** after the prefetch completion fix. These experimental transfers remain disabled by default. Exact interior publication recorded no uses in its measured scene. The **25 FPS target remains unmet**, with no new screenshot or character-control claim. [Measurements and validation](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-storage-image-uploads-and-native-publication).

**October 14, 2026 — ASTRO BOT GDS/publication follow-up:** deferred counter snapshots preserve FIFO ordering across resets and CPU writes; standalone transfers can share a command buffer. Full-image overwrites retain conservative handling for partial, pending and depth/stencil uses. The warmed title baselines are **9.20–9.65 FPS** over 20 seconds, with no confirmed gain in paired comparisons. Repeated mixed-size render-target readbacks remain expensive. No fresh screenshot or character-control verification was possible while window automation was unavailable. [Follow-up measurements and native checks](development/astro-bot-renderer-performance-2026-10-14.md#follow-up-gds-snapshots-and-full-image-overwrites).

**October 14, 2026 — ASTRO BOT renderer performance:** shared command state, resource analysis, cache recovery and native GPU transfers pass targeted tests. Warmed title observations are about **9–10 FPS**; the crowd scene measures **4.60 FPS**. The later title benchmark records no uses of the exact 2D storage-to-color path. Rendering defects remain and 25–30 FPS is not achieved. [Measurements, validation and remaining costs](development/astro-bot-renderer-performance-2026-10-14.md).

**October 13, 2026 — ASTRO BOT diagnostic cinematic:** JSON ownership/iterators, large APR batches, font operations, packed scanout and shader fixes allow the diagnostic hub arrival sequence to render. Explicit SDWA DWORD half-float writes now remove the severe green corruption. The run uses local font aliases and disabled acoustic propagation; dark surfaces, unsupported BVH shaders and character control remain unresolved. [Report and capture](development/astro-bot-startup-2026-10-13.md).

**October 13, 2026 — ASTRO BOT lighting follow-up:** whole-wave scalar branches and converged LDS barriers remove the frequent horizontal bands in the arrival cinematic. Wave32/wave64 GPU regressions pass. BVH fixes preserve opaque child pointers and check two-node FP32 boxes; opt-in PSR v9 snapshots complete a captured active query with a larger checked traversal budget. Dark/patchy surfaces and character control remain unverified; there is no stationary FPS improvement claim. The final run is stopped. [Updated report and capture](development/astro-bot-startup-2026-10-13.md#follow-up-bvh-and-optional-lighting-branches).

**October 13, 2026 — Ghost of Yōtei renderer follow-up:** shared Vulkan state suppression, changed-layer texture refreshes, depth/storage transfers, indexed metadata reads and smaller snapshot shaders pass native probes. Completed-frame storage now releases excessive spare capacity without discarding pending peers. The observed tree/settings interval is **1.27 FPS**; visual defects, an earlier traversal stall and character control remain unresolved. [Changes, measurements and limitations](development/yotei-renderer-followup-2026-10-13.md).

**October 13, 2026 — Goat Simulator 3 gameplay:** the complete installation reaches the controllable farm scene on the existing development runner. Movement is verified and a genuine gameplay capture is published. Stationary median: **1.8 FPS**. Inverted presentation, resource-binding gaps and other rendering defects remain. [Run report and screenshot](development/goat-simulator-3-gameplay-2026-10-13.md).

**October 13, 2026 — Minecraft Legends gameplay:** implemented native file rename to unblock the campaign database. The fresh run reaches the controllable opening tutorial, with a gameplay capture and verified keyboard movement. Severe rendering corruption remains; no playable/completable grade or FPS benchmark is claimed. [Run report and screenshot](development/minecraft-legends-campaign-2026-10-13.md).

**October 12, 2026 — Minecraft Legends:** fixed startup imports, recycled direct-memory mappings, explicit filled polygon mode and interior GPU-written index reads. The title reaches readable initial settings with keyboard navigation. A further physical-memory search optimization removes repeated full-list scans; main menu and gameplay remain unverified. [Investigation and validation](development/minecraft-legends-startup-2026-10-12.md).

**October 12, 2026 — Police Simulator: Patrol Officers:** Recorded startup, career saving and district selection, with captures of severe rendering defects and a qualified menu FPS sample. Street gameplay remains unverified. [Run report and evidence](development/police-simulator-career-2026-10-12.md).

**October 12, 2026 — Monster Boy and the Cursed Kingdom:** Stateful NGS2 port queries, buffered keyboard taps, application-controlled save progress and persistent save icons unblock the first level. Gameplay captures and a qualified FPS observation are included. [Run report and evidence](development/monster-boy-gameplay-2026-10-12.md).

**October 11, 2026 — Oxide Room 104:** Two startup runs establish a visible autosave notice and a subsequent black-screen path with shader and queue errors. The notice measures 18.45 FPS median; no gameplay or implementation fix is claimed. [Run report and evidence](development/oxide-room-104-startup-2026-10-11.md).

**October 11, 2026 — Medieval Dynasty:** The main menu renders at a 32.3 FPS median, with vertically inverted artwork and text. Unresolved storage bindings remain; no gameplay or fix is claimed. [Run report and evidence](development/medieval-dynasty-startup-2026-10-11.md).

**October 11, 2026 — Charon's Staircase:** The introduction and first 3D forest-road scene render on the existing runner. Scene counter median: 9.1 FPS; a 32.342-second transition frame and unresolved storage bindings remain. No code changes or playable grade are claimed. [Run report and evidence](development/charons-staircase-startup-2026-10-11.md).

**October 11, 2026 — PAC-MAN WORLD Re-PAC:** The unchanged development runner reaches the opening movie, title and terms screen. Movie color corruption remains; the startup-screen sample is 9.55 FPS median, not a gameplay benchmark. No implementation changes were made. [Run report and evidence](development/pac-man-world-re-pac-startup-2026-10-11.md).

**October 11, 2026 — KeyWe startup and save-slot screen:** implemented
per-guest-thread cancellation state and seven Audio3d exports with owned PCM
queues and simultaneous stereo mixing. All 635 HLE tests pass. Two launches
pass linking; scripted input reaches save-slot selection. Black output after
the logos/menu remains unresolved, so gameplay is not claimed.
[Implementation, remaining blocker and capture](development/keywe-pthread-cancel-state-2026-10-11.md).

**October 11, 2026 — Super Woden GP startup and map menu:** implemented
`__pthread_cleanup_push_imp` and `__pthread_cleanup_pop_imp` with guest-owned
records, per-thread LIFO callbacks and cleanup before TLS destruction on exit.
All 627 HLE tests pass. The world-map menu renders; colors and label orientation
still have defects, and race gameplay remains unverified.
[Implementation, runtime limits and capture](development/super-woden-gp-pthread-cleanup-2026-10-11.md).

**October 11, 2026 — Arcade Spirits main menu:** real pthread semaphore
initialization, waiting, polling, posting and destruction resolve all five missing
imports. The signed runner reaches the menu at a sampled median of **252.9 FPS**;
gameplay is unverified. All 625 HLE tests pass.
[Implementation, runtime limits and capture](development/arcade-spirits-pthread-semaphores-2026-10-11.md).

**October 11, 2026 — Arkanoid startup and menu:** four missing imports now
have stateful implementations. Per-fiber HLE stacks and synchronized migration
between worker threads fix the subsequent stack overflow and black loading loop.
Larger sampled-texture uploads restore the title's BC7 atlases. The final signed
runner reaches mode selection at a sampled median of **45.6 FPS**; gameplay is
unverified. All 623 HLE and 244 Vulkan tests pass.
[Implementation, runtime limits and captures](development/arkanoid-fiber-startup-2026-10-11.md).

**October 11, 2026 — Raiden IV startup and first-level rendering:** the loader
now distinguishes optional library-version metadata from required dynamic
tables, fixing the false 39-byte truncation. Shared firmware and packed-texture
support bring up the menus; synchronizing raw depth-plane clears restores the
level geometry. The final run shows the ship firing, enemies, terrain and HUD.
All 921 loader/HLE/Vulkan unit tests and two native GPU clear probes pass.
ATRAC9 sampler playback and thread cancellation remain incomplete.
[Investigation, measurements and gameplay capture](development/raiden-iv-self-loader-2026-10-11.md).

**October 11, 2026 — Dead Cells level and menu music:** the Prisoners'
Quarters level and the character now render. A full-screen copy shortcut
used to ignore blending and overwrote the lit scene with the black emissive
buffer. Voices of the title's custom NGS2 sampler rack now take their
waveform format and blocks, so the menu music is mixed instead of silence.
The starting room ran at 59.2–68.1 FPS on the window counter. See the
[fixes, trace and measurements](development/dead-cells-level-and-menu-audio-2026-10-11.md).

**October 11, 2026 — Dead Cells links and reaches gameplay:** eight missing
`libSceNgs2` imports — buffer-backed system/rack creation and the 3D geometry
helpers — are implemented rather than stubbed, and destroying a system or rack
now returns the caller's buffer. The title reaches its main menu and the
gameplay HUD; the level itself still renders dark. See the
[implementation, traced calls and captures](development/dead-cells-ngs2-2026-10-11.md).

**October 10, 2026 — Dreaming Sarah opening performance:** bounded sprite
vertex uploads raise the opening-forest median from **53.25 to 198.25 FPS**.
The installed signed runner stays above 100 FPS in all one-second samples of
the opening, awake and next-platform intervals. The optimization is shared
across titles and retains full ranges when the shader bounds are unproven.
[Measurements, validation and screenshots](development/dreaming-sarah-vertex-upload-performance-2026-10-10.md).

**October 10, 2026 — Subnautica delayed/crackling audio:** ACM now computes
the convolution reverb instead of returning success with unwritten output.
Invalid initial batch waits also fail correctly. Two fresh launches produce
finite, nonzero PCM within 11–13 seconds; the maintainer confirms clear audio
on the audible repeat. The earlier Options/title-confirmation explanation is
withdrawn. This fixes an upstream DSP failure; host scheduling dropouts and
rendering performance still require separate checks. See the
[investigation and validation](development/subnautica-acm-audio-2026-10-10.md).

**October 9, 2026 — Asterix & Obelix MSAA performance:** retaining the sample
count in depth/stencil-only passes removes four accidental diagnostic
readbacks per frame and restores their stencil writes. Stationary opening-forest
30-second UI-counter medians rise from **46.45 to 162.20 FPS** on the RTX 3070 Ti
host; these are scene-specific measurements. All 233 Vulkan tests and native
2×/4× depth/stencil probes pass. The signed development runner is updated.
See the [comparison and capture](development/asterix-msaa-depth-performance-2026-10-09.md).

**October 9, 2026 — Quake II and Subnautica audio:** raw PCM sampler blocks,
compact playback commands and the configured NGS2 grain restore Quake II
attract-sequence audio. Subnautica's AudioOut2 queue preserves fractional
playback time; menu music works, but short dropouts remain. All 602 HLE tests
pass. These development changes postdate 0.3.4. See the
[audio report, FPS checks and captures](development/quake2-subnautica-audio-2026-10-09.md).

**October 9, 2026 — Asterix & Obelix startup:** AvPlayer now stages decoded
video and audio in host memory before publishing tracked guest writes. This
fixes the opening movie freezing when a GPU-watched video buffer is reused.
The retest passes the bumper and story movie and reaches the first level with
page tracking enabled; all 597 HLE tests pass. This development fix postdates
0.3.4. See the [startup report and capture](development/asterix-video-buffers-2026-10-09.md).

**October 9, 2026 — Jets 'n' Guns 2 audio:** concurrent music and effects now
keep separate host streams, and underrun recovery preserves PCM order. The
20-second mission-menu loopback sample falls from 92.25% silent blocks to zero;
two 13-second active combat intervals also contain no silent 10 ms blocks.
This development fix postdates 0.3.4. See the
[audio retest and gameplay capture](development/jets-audio-streams-2026-10-09.md).

**October 9, 2026 — shared shader support:** MIMG BY2/BY4 and PCK2/PCK4
loads, including explicit mip levels, now execute for the measured native 2D
formats. Native Vulkan checks cover packing, bounds and register preservation;
game compatibility grades and FPS measurements are unchanged by this check.
See the [implementation and validation report](development/mimg-multi-texel-2026-10-09.md).

**October 9, 2026 — horizontal gathers:** `IMAGE_GATHER4H` and
`IMAGE_GATHER4H_PCK` now execute with typed texture access, correct result
widths and edge handling. A native GPU matrix passes 1,242 dispatches and
635,904 checked words. This instruction-level check does not change game
grades or FPS measurements. See the [gather report](development/gather4h-2026-10-09.md).

**October 9, 2026 — scalar shader calls:** `S_SWAPPC_B64` and `S_CALL_B64`
now execute bounded local subroutines and verified external fetch-shader calls.
Native GPU checks pass 42 dispatches and 21,504 exact result words, including
nested calls and inactive lanes. Game grades and FPS are unchanged by this
instruction-level check. See the [scalar call report](development/scalar-calls-2026-10-09.md).

## Package extraction checks

**October 13, 2026 — large CNT and NAPS packages:** metadata entries beyond the old 64 MiB prefix are read directly from the package. Sorted NAPS boundaries avoid repeated full-file-table scans. All 23 package tests and the extractor build pass. The ASTRO BOT font audit still finds files absent from the source package; the extractor cannot recover them. [Details and limitations](development/astro-bot-startup-2026-10-13.md#package-extraction-changes).

**October 2, 2026 — Grand Theft Auto III: The Definitive Edition,
PPSA03527 v1.007:** corrected NAPS block-table alignment removes the
`InvalidPfs` failure after CNT metadata extraction. The debug package now
extracts all 48 files, including `eboot.bin`, six modules and both PAK archives;
both PAK index checksums match. All 21 package tests pass. The local extractor
is updated; public release archives are unchanged. This is an extraction
check only, with game execution and compatibility untested.
[Failure, fix and validation](development/gta3-pkg-extraction-2026-10-02.md).

## Screenshots

### Jusant on MacBook Pro with MoltenVK

![DON’T NOD logo on the fifth VideoOut frame of Jusant](images/jusant-moltenvk-2027-01-02.png)

*January 2, 2027 · PPSA10264 · Intel MacBook Pro · macOS 15.8.5 ·
AMD Radeon Pro 555X · Vulkan via MoltenVK 1.4.2 · 3840 × 2160 VideoOut.*

This capture comes from an intermediate development build. The run
produced ten frames in 225.6 seconds. We have yet to verify the main
menu, gameplay or startup on Apple Silicon.

### Gothic II Complete Classic on Vulkan

![A campfire beneath a large rock in the opening cinematic, with the caption The Penal Colony of Khorinis](images/gothic-ii-vulkan-2026-12-15.jpg)

*December 15, 2026 · PPSA26050 v01.000.000 · Windows · GeForce RTX 3070 Ti ·
Vulkan · 1080p output · Speed preset · no frame limit · development build after 0.3.7.*

The loader originally resolved 1,303 of 1,305 imports. Implementing
`sem_getvalue` and providing an offline entry point for
`sceNpTrophy2ShowTrophyList` brought that count to **1,305 of 1,305**.
The game reached the main menu and accepted New Game.

The intro used to show a nearly monochrome picture with a smaller colour
copy in the upper left. The game samples NV12 video in pixels. Its colour
plane has half the width and height of the brightness plane. Vulkan now
keeps the game’s shader for these pixel coordinates so each plane uses the
correct scale. We checked both logos and the campfire shot shown above.

In the first conversation with Xardas, subtitles and dialogue choices
appeared against a dark background. The 3D scene was missing. Gameplay
and completion remain unverified. The launcher separately listed 56
trophies from the local game files.

### Record of Lodoss War Vulkan gameplay

![Deedlit jumping beside the save statue in the first area of Wonder Labyrinth](images/record-of-lodoss-war-vulkan-2026-12-13.jpg)

*December 13, 2026 · Windows · GeForce RTX 3070 Ti · Vulkan · 1080p output · Speed preset · no frame limit.*

The YoYo runner could stall after opening its fourth audio stream. The mixer
repeatedly reacquired a mutex while the game thread waited to draw the first
frame. The development build gives waiting threads priority for this title
and keeps nested default locks held until the matching final unlock.

In two timed attempts the old build produced no frame within 15 seconds.
The updated runner logged its first GPU frame **1.46–1.92 seconds** after
process launch across eight attempts. These timings measure startup only.
We loaded Stage 1 from the title menu, moved in both directions, jumped and
attacked with the sword. The game also displayed its save confirmation at
the statue. This check covered the opening area. The maintainer supplied
the completion rating.

### Severed Steel Vulkan gameplay

![Severed Steel jump tutorial in the December 13 Vulkan build](images/severed-steel-vulkan-2026-12-13.jpg)

*December 13, 2026 · Windows · Ryzen 7 7700 · GeForce RTX 3070 Ti · 1080p output.*

After loading the campaign with Continue, we held the camera still facing
the climbing wall. The original local build averaged **11.00 FPS** over
330 frames in 30 seconds. The [Vulkan changes on main](https://github.com/iStark/PS5PCEM/commit/850959cf70c7b9be7c04239e22fc963f4c1bab44)
averaged **21.55 FPS** over 1,293 frames in 60 seconds after warm-up.
Five-second averages ranged from 20.4 to 22.0 FPS. Both runs used
`-noraytracing` and internal targets up to 3264×1836.

The new build batches command writes and reuses image clears when the
tracked memory is unchanged. These changes landed after 0.3.7. The
benchmark covers the tutorial only. We did not repeat a full playthrough.

### Earlier development captures

![Severed Steel Trash Compactor after the exposure visibility fix](images/severed-steel-exposure-fixed-2026-10-21.jpg)

*Severed Steel, October 21 follow-up: unedited gameplay-window capture after
the user confirmed that black-frame flicker disappeared. The stationary
measurement is **8.70 FPS** (261 flips / 30.0004 seconds); 13 FPS and complete
graphics correctness are not established. RT remains disabled locally.
[Follow-up report](development/severed-steel-startup-2026-10-21.md#october-21-follow-up-flicker-and-gpu-to-cpu-visibility).*

![Severed Steel Trash Compactor with movement prompt and visible rendering defects](images/severed-steel-gameplay-2026-10-21.jpg)

*Severed Steel, October 21, 2026: the first controllable level with RT disabled.
Dark and speckled rendering defects remain; the captured 8.3 FPS reading is
outside the six-sample 9.2–10.1 FPS measurement interval.
[Report and menu capture](development/severed-steel-startup-2026-10-21.md).*

![Subnautica Below Zero snowy opening area after the sRGB lighting fix](images/subnautica-below-zero-srgb.png)

*Subnautica: Below Zero, PPSA02457 v1.022.125, October 1, 2026. An unedited
1765×993 client-window capture with 1080p guest output after starting a new
Survival game. Correct sRGB attachment encoding restores visible material
detail and brighter lighting. The following 30.05-second world sample records
9.49 FPS. Rendering defects, an unresolved scalar binding and intermittent
loading failures remain under investigation; this run did not test a full
playthrough. [Run report](development/subnautica-backing-spans-2026-10-01.md).*

![Big Helmet Heroes opening movie playing in PS5PCEM](images/big-helmet-heroes-intro.png)

*The Exalted Studio logo during Big Helmet Heroes' opening movie, captured
from PS5PCEM's live 1920×1080 presentation output.*

![Big Helmet Heroes main menu with correct characters, lighting and colors](images/big-helmet-heroes-menu.png)

*Maintainer-approved visual reference, captured from the emulator's actual game
window on September 20, 2026. The menu, characters and 3D background render with
correct lighting and colors. Two clean menu-only launches reproduced this
result; gameplay has not been verified.*

![Big Helmet Heroes tutorial scene after the startup fixes](images/big-helmet-heroes-startup-tutorial.png)

*September 28, 2026: a 1765×993 capture of the actual game window after the
GPU-watched file-read and interrupted-save mount fixes. The character, HUD and
windmills render in the tutorial. This is a limited startup check; visual
artifacts remain and a complete playthrough has not been tested. The internal
captured framebuffer is still 3840×2160; this image does not demonstrate a
1080p internal-rendering change.*

![Big Helmet Heroes tutorial after the command-queue fix](images/big-helmet-heroes-coherence-tutorial.png)

*September 29, 2026: an unedited 1765×993 capture of the actual game window.
The character, HUD, windmills and Move/Sprint prompts render after the fix for
false command-header protection. Separate sampled runs measure 6.13 FPS in the
menu and 3.57 FPS in the tutorial. A repeatable FPS improvement is not established;
30 FPS has not been reached. Output is 1920×1080, with larger internal targets.
Visual artifacts remain, and full playability and long-session stability are
unverified.*

![Big Helmet Heroes tutorial after the texture-copy optimization](images/big-helmet-heroes-wide-tiles-tutorial.png)

*September 29, 2026: an unedited capture of the actual game window after the
shared CPU texture-copy optimization. Separate standard-setting runs measure
6.25 FPS in the menu versus 5.85–5.95 FPS in two controls; the completed tutorial
check measures 3.57 FPS without a valid matched comparison. 30 FPS has not been
reached. Output is 1920×1080, with larger internal targets. Visual artifacts
remain; full playability and long-session stability are unverified.*

![Ghost of Yotei intro video decoded and presented by PS5PCEM](images/yotei-intro-video.png)

*A live Ghost of Yotei intro frame decoded from the title's own H.264 stream
through `libSceVideodec2` and presented at 1920×1080. The host decoder receives
the title's Annex B access units, the picture is converted from NV12 with BT.709
coefficients, and playback follows the frame rate reported by the decoded
stream. Build with `zig build build-game-run -Doptimize=ReleaseFast` to reproduce
the measured playback speed. Later development reached the bonus notices,
brightness calibration and parts of the 3D scene/interface; full title-menu
composition and gameplay remain unverified.*

![Ghost of Yotei tree in the September 30 scalar-buffer table validation](images/yotei-scalar-tables-tree.png)

*September 30 development build, unedited game-window capture. This debugger-assisted run completes
all 920 background warmups naturally and reaches the tree, but vertical streaks,
excessive brightness, later block corruption and long pipeline compilation stalls
remain. The native relocation test proves pipeline reuse; a game FPS improvement
is not established. [Current findings and second capture](development/yotei-scalar-tables-2026-09-30.md).*

![Ghost of Yotei tree after the overlapping buffer publication fix](images/yotei-buffer-publication-tree.png)

*September 29, 2026: an unedited game-window capture from the 25-minute
buffer-publication diagnostic run. The wolf and tree were reached without a
logged guest fault; queued background warmups were cancelled during the run.
Vertical streaks, excessive brightness and stray elements remain. No FPS gain,
repeatable startup or playability is established. [Evidence and tests](development/yotei-buffer-publication-2026-09-29.md).*

![Ghost of Yotei wolf brightness screen in the September 29 diagnostic repeat](images/yotei-warmup-priority-wolf.png)

![Ghost of Yotei burning tree in the September 29 diagnostic repeat](images/yotei-warmup-priority-tree.png)

*September 29, 2026: unedited 1765×993 captures of the actual game window in
a diagnostic repeat with default buffer reuse. The updated development runner
reached both screens, but another launch exited with a guest read fault.
The intermittent failure remains unresolved. Diagnostic instrumentation
affects timing; these images do not establish an FPS improvement, 30 FPS or
stable gameplay. [Investigation and validation](development/yotei-warmup-priority-2026-09-29.md).*

![Ghost of Yotei tree scene captured from PS5PCEM](images/yotei-tree-scene.png)

*Captured directly from the emulator's live client area at 1624×941 on
September 23, 2026, using a development build.*

![Terminator 2D gameplay rendered by PS5PCEM](images/live-gameplay.png)

*A live Terminator 2D gameplay frame produced by the current guest VS/PS,
sampled-texture, render-target, and Vulkan presentation paths. Texture alpha,
component swizzles, and sRGB sampling now preserve the title's intended color
balance.*

![Jets 'n' Guns 2 tutorial gameplay rendered by PS5PCEM](images/jets-n-guns-2.png)

*A live 3840×2160 Jets 'n' Guns 2 tutorial frame reached through `START GAME`
and the title's loading screen. The ship, HUD, layered level art, lighting, and
text are produced by the guest multi-draw, sampled-texture,
persistent-render-target, compute, and VideoOut paths.*

![Asterix & Obelix: Slap Them All! gameplay rendered by PS5PCEM](images/asterix-obelix-gameplay.png)

*A live 1920×1080 Asterix & Obelix: Slap Them All! gameplay frame captured at
flip 512. The scene, characters, HUD, and prompt come from the title's guest
draws. The final fullscreen compositor remains GPU-resident, while scanout
preserves the guest viewport's vertical orientation without a per-frame
host-memory round trip.*

![Quake II (2023) gameplay with lighting, visible enemies and a weapon rendered by PS5PCEM](images/quake-ii-gameplay.png)

*Captured directly from the emulator's live client area at 1765×993 on
September 25, 2026. The attract demo shows the lit level, textured enemies,
player's hand and weapon. The earlier dark-world and missing-NPC rendering
problems are resolved in this scene. Frame rate still varies with scene
complexity; work on the remaining performance dips continues.*

![Mighty Morphin Power Rangers: Rita's Rewind intro rendered by PS5PCEM](images/ritas-rewind-intro.png)

*A live 1920×1080 Rita's Rewind publisher/title intro frame produced by the
guest indexed vertex, sampled fragment, render-target composition, and VideoOut
paths. The corresponding animation and audio remain smooth in the observed
run; this is an intro milestone rather than a gameplay claim.*

![Mighty Morphin Power Rangers: Rita's Rewind post-menu scene rendered by PS5PCEM](images/ritas-rewind-post-menu.png)

*Rita's Rewind after the title menu, rendered from the real 480×270 guest scene
target and carried through the 1920×1080 CRT/post-processing chain. The strict
CRT-composite compatibility path removes the former full-screen static while
preserving the title's pixel-art presentation.*

![Mighty Morphin Power Rangers: Rita's Rewind gameplay rendered by PS5PCEM](images/ritas-rewind-gameplay.png)

*Rita's Rewind gameplay: the Red Ranger in the Command Center training stage,
with the HUD, health bar, objective checklist, and `Double Jump` prompt,
captured from a live game-run window on September 24, 2026.*

![The Precinct title menu rendered by PS5PCEM](images/precinct-title-menu.png)

*The Precinct's live 1920×1080 title menu and `NEW GAME` confirmation, composed
by the guest graphics and compute passes after both SceAvPlayer intro movies.
Structured shader control flow restores the UI text, while fixed-function DCC
decompression no longer executes its constant-white helper shader over the
completed scene. This capture predates the now-verified transition into the
first in-engine gameplay scene.*

![Jurassic Park Classic Games Collection game selection rendered by PS5PCEM](images/jurassic-park-menu.png)

*Game selection with cover art, navigation arrows, and an animated preview.
This earlier development capture precedes the maintainer's full-playability
confirmation.*

![Jurassic Park first level after the font atlas startup fix](images/jurassic-park-font-fix-gameplay.png)

*October 8, 2026 startup regression check: the new Font HLE rejected `U+007F`
while the collection built its ImGui atlas, triggering `CalcGlyphInfo`'s
assertion and terminating `CarbonMainThread`. Other threads kept waiting and
reported pending AGC commands. Missing characters now use the font's `.notdef`
glyph; the corrected runner reaches the first level shown above. All 569 HLE
tests pass, including complete Latin-1 atlas metrics and rendering coverage.*

![REANIMAL partial title menu rendered by PS5PCEM](images/reanimal-menu-partial.png)

*A live REANIMAL title-menu frame produced by the guest Unity render graph. The
animated buoy background, title logo, water highlights, and `SELECT` prompt are
visible without the former full-screen stretch. The missing central option
labels remain an active rendering issue, so this capture is not a complete menu
or gameplay claim.*

![Tetris Effect first guest-rendered particle frame](images/tetris-effect-first-render.png)

*The first recognizable Tetris Effect render produced by the title's startup
graph: 595 guest draws and 63 compute dispatches complete without a rejected
draw. This 1920×1080 `R11G11B10_FLOAT` intermediate is converted for display
because the registered 3840×2160 VideoOut target was still black in that run.
This historical capture predates the September 24 startup rendering fix; it
does not document gameplay.*


![Cat Quest III language modal rendered by PS5PCEM](images/cat-quest-iii-language.png)

*The language list now retains its text and clips it inside the panel; the
stencil pop no longer paints a white rectangle over the labels.*

![Cat Quest III opening island rendered by PS5PCEM](images/cat-quest-iii-world.png)

*Island gameplay with the HUD, restored mountains, blue sea and sky, and
correct character colors. Cat Quest III is fully playable according to the
project maintainer's September 8 playtest.*

![Cat Quest III opening gameplay dialogue rendered by PS5PCEM](images/cat-quest-iii-dialogue.png)

*Captain Cappey's dialogue remains readable over the rendered island scene.*

![Cat Quest III adventure selection cards rendered by PS5PCEM](images/cat-quest-iii-catventure.png)

*Catventure selection now displays the slot artwork, labels, add buttons and
scroll arrows, with the clipping mask linked to the correct shader export.*

![Big Helmet Heroes tutorial after the buffer-cache optimization](images/big-helmet-heroes-buffer-recency-tutorial.png)

*September 29, 2026: an unedited capture of the actual game window. Separate
matched runs measure 6.21 FPS in the menu and 3.61 FPS in the tutorial.
Sample ranges overlap the controls; a repeatable FPS gain is not established.
30 FPS has not been reached. Output is 1920×1080, with larger internal targets.
Visual artifacts remain; full playability and long-session stability are unverified.*

![Big Helmet Heroes tutorial after the page-watch optimization](images/big-helmet-heroes-page-watches-tutorial.png)

*September 29, 2026: an unedited capture of the actual game window. Separate
matched runs measure 6.54 FPS in the menu and 3.61 FPS in the tutorial.
Sample ranges overlap the controls; a repeatable FPS gain is not established.
30 FPS has not been reached. Output is 1920×1080, with larger internal targets.
Visual artifacts remain; full playability and long-session stability are unverified.*

![Big Helmet Heroes tutorial with completed Vulkan buffer reuse](images/big-helmet-heroes-buffer-pool-tutorial.png)

*September 29, 2026: an unedited 1765×993 capture from the actual game
window, after profiled flip 300. The default spare pool reuses compatible
Vulkan buffers after GPU completion. Separate matched samples measure 6.54 FPS
in the menu and 3.77 FPS in the tutorial; buffer creation and destruction time
in the tutorial falls from 28.8 to 15.8 ms. Frame ranges overlap, so a repeatable
FPS gain is not established. 30 FPS has not been reached. Output is 1920×1080,
with larger internal targets. Visual artifacts remain; full playability and
long-session stability are unverified.*

![Big Helmet Heroes tutorial after the scalar-load bookkeeping change](images/big-helmet-heroes-scalar-history-tutorial.png)

*September 29, 2026: an unedited 1765×993 capture of the actual game window,
about 67 seconds after launch following profiled flip 300. The HUD, windmills,
Move/Sprint prompts and a blue circular effect are visible. Separate matched
samples measure 6.37 FPS in the menu and 3.70 FPS in the tutorial. No game FPS
improvement is demonstrated. Longer isolated scalar-load fixtures are 9–45%
cheaper; short walks are effectively unchanged. 30 FPS has not been reached.
Output is 1920×1080, with larger internal targets. Visual artifacts remain;
full playability and long-session stability are unverified.*
