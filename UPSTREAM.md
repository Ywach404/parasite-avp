# Patches to the bases

Every change this port makes inside `third_party/`, with the reason, so a
pin can be bumped and the patches carried forward. Work lives outside the
bases where possible; a patch here is the exception.

Pins: `Scripts/fetch-bases.sh`.

Patches live in `patches/<base>/`, applied by `Scripts/apply-patches.sh`
(which `Scripts/build-visionos.sh` runs first). `patches/psyz/` applies to
the port's PsyZ submodule, its own git repository.

## parasite-eve-pc

Six patches, in `patches/parasite-eve-pc/`, all behind
`PSYZ_EXTERNAL_TARGET` (set only by the headset build) except 0002,
which is compiled wherever the `pe_quicksave` mod is and does nothing
until a host calls its entry point (nothing does on the Mac):

- `0001-overlay-sizes-from-external-target.patch`: `main.c` and
  `settings_overlay.h`. With no window (PsyZ renders into a texture the
  host owns), the settings overlay sizes itself and its pipeline from that
  target instead of the window.
- `0002-quicksave-request-from-the-host.patch`: the `pe_quicksave` mod
  takes a save or load request from the host (`pe_quicksave_request`, an
  atomic read in `pe_on_frame`), for the headset's Quick save and Quick
  load buttons.
- `0003-capture-culled-model-faces-for-the-host.patch`:
  `src/main/render/object.c`, the model draw loop shared by Aya, enemies
  and props. Every face goes to PsyZ's model capture
  (`Psyz_CaptureModelPrim`) as the model is projected, the faces the
  game culls included: a culled face gets its screen corners and depth
  and is never linked, so the game's picture is unchanged. Why: the
  diorama shows models from every side, and the game only ever sends the
  faces its own camera sees; capturing at projection time also keeps the
  GTE screen offset each model was projected with (props and actors do
  not share one).
- `0004-seal-the-model-capture-each-frame.patch`:
  `src/main/boot/frame_loop.c`. Seals the capture as each frame starts
  (`Psyz_ModelCaptureSeal`). Why: the game builds frame N + 1 before
  frame N is presented, so a capture cut at the present mixed two frames
  and moved still props by a scroll step while the room scrolled.
- `0005-mark-the-screen-layers-for-the-host.patch`: `src/main/draw/frame.c`,
  behind `PSYZ_EXTERNAL_TARGET`. Links a custom GP0 command (0x1C) at
  the head of ordering-table entry 7, so everything drawn after it (text
  and menus at 1-2, the battle HUD at 4-7, as the port's own widescreen
  markers count them) is known to PsyZ as screen layer (psyz patch 0006).
- `0006-hand-the-range-dome-and-target-point-to-the-host.patch`, behind
  `PSYZ_EXTERNAL_TARGET`, through `Psyz_CaptureHostRecord` (psyz patch
  0006). `src/main/render/wireframe.c`: every edge of a wireframe model
  (the range dome around the player while aiming) in room space, the
  faces the camera culls included, taken from the model's placement
  before the view is composed into it. `src/main/battle/status_hud.c`:
  the screen point the target marker, its pointer, leader line and box
  are laid out from. Why: the diorama shows the dome as lines in the
  room and the marker at the enemy; the game keeps only the dome's
  projected lines and the marker's screen point.

The headset build also changes the port from outside, in
`visionos/CMakeLists.txt`:

- `main.c` is compiled with `main=SDL_main`, and `visionos/app_main.c`
  provides the process entry (`SDL_RunApp`), so UIKit starts first.
- `src/main/render/frame_update.c` is compiled through
  `visionos/shims/render_frame_update.c`, because the object library also
  holds `src/main/entity/frame_update.c` and CMake's Xcode generator
  cannot link two objects with one basename.
- `visionos/shims/visionos_gpu.h` is force-included into every target
  but SDL's: it creates the GPU device with depth clamping disabled and
  sets `enable_depth_clip` on every pipeline, which SDL asserts on
  visionOS.
- Cache options forced for the headset: `PE_DESKTOP_MOD_DOWNLOADS=OFF`
  (the HD pack downloader links the macOS-only system libcurl) and
  `BUILD_TESTING=OFF`.
- `PSYZ_MERGE_PADS=1` defined on the `psyz` target, which turns on
  patch 0002 below, and `PSYZ_EXTERNAL_TARGET=1`, which turns on the
  capture patches here and in PsyZ.
- `PE_MODS=ON` with `PE_MOD_LIST=pe_quicksave`: the port's mod API with
  the one mod the Quick save and Quick load buttons drive.

## psyz

- `0001-visionos-uses-the-ios-platform-branch.patch`: `CMakeLists.txt`
  sends visionOS down the iOS branch (UIKit, `ios_platform.m`,
  `PLATFORM_IOS`). Without it visionOS falls through to no platform
  sources at all.
- `0002-merge-every-pad-into-player-one.patch`: `src/platform/sdl3_common.h`,
  all behind `PSYZ_MERGE_PADS` (set only by the headset build). Player 1
  reads every connected pad, buttons OR'd and each stick from the pad
  that deflects most; other ports report disconnected. On a pad without
  shoulder buttons (a PS VR2 Sense half) the grip paddle is L1 or R1; on
  a pad without a d-pad the left stick past half travel is the d-pad.
  Once a second, while port 1 is polled, the open pads are reconciled
  with SDL's list, because the host's overlays run their own event loops
  and can swallow a pad's added or removed event. Why: a Sense pair is
  two SDL devices, each half a pad, and connects in either order.

- `0003-external-target-mode.patch`: `sdl3_common.h` and `sdl3_gpu.c`.
  External target mode for a host that composites the frame itself (the
  RealityKit screen): no window and no swapchain; each frame renders into
  a host-sized texture and is handed to a callback
  (`Psyz_SetExternalTarget`). Why: on visionOS the frame is a texture in
  a RealityKit scene, not a window.
- `0004-capture-model-triangles-for-the-host.patch`: `sdl3_draw.h` and
  `sdl3_gpu.c`, behind `PSYZ_EXTERNAL_TARGET`. The model capture the
  diorama is built from: per corner, the geometry corrected screen point
  and depth, texel, page, palette, colour and the GTE screen offset at
  capture (`PSYZ_CAPTURE_STRIDE` floats). Faces arrive through
  `Psyz_CaptureModelPrim`, parsed like any primitive and then dropped;
  frames are sealed by the game (`Psyz_ModelCaptureSeal`) and taken by the
  host (`Psyz_TakeModelCapture`), with a seal hook for the host to read the
  camera; `Psyz_GetPicturePlacement` gives where the game's screen lands in
  the target, the widescreen view included. Why: the diorama rebuilds the
  game's models in 3D and needs them exactly as the game projected them.
- `0005-capture-effect-primitives-for-the-host.patch`: `sdl3_draw.h` and
  `sdl3_gpu.c`, behind `PSYZ_EXTERNAL_TARGET`. Spells, sparks and glows
  for the diorama. A corner whose depth comes from the game's effect
  projection is marked (`TPAGE_EFFECT`, until the texture page is set);
  a primitive whose corners all are, each with a real depth, is drawn as
  usual and also captured into the model capture, its page word marked
  `0x20000`. Needs `effect_geometry_correction` on, which the headset
  baseline sets.
- `0006-capture-the-screen-layers-for-the-host.patch`: `sdl3_draw.h` and
  `sdl3_gpu.c`, behind `PSYZ_EXTERNAL_TARGET`. `Psyz_SetScreenLayer`
  (called by the game's marker, parasite-eve-pc patch 0005) turns on a
  mode, until the frame is handed over, in which every triangle drawn is
  also captured into the model capture: flat, its screen pixels as its
  position, no depth, its page word marked `0x40000`. And
  `Psyz_CaptureHostRecord`, a note from the game in the same capture
  (`0x80000` a screen point, `0x100000` a line between two room points;
  parasite-eve-pc patch 0006). Why: the host rebuilds text, menus and
  the HUD from the game's own triangles, see-through between them. A
  rectangle of the finished frame (this patch's first form) carried the
  room behind them along and read as a second screen.

## sdl

In `patches/sdl/`, applied to PsyZ's SDL submodule:

- `0001-offscreen-metal-without-video.patch`: `SDL_gpu.c`,
  `SDL_gpu_metal.m`, `SDL_uikitvideo.m`. Lets the Metal GPU backend run
  with no video subsystem (offscreen only, no swapchain), exposes the
  `id<MTLTexture>` behind an SDL_GPU texture for the host to sample, and
  lets the gamepad subsystem start on the game thread. Why: the external
  target mode above, with UIKit owned by the SwiftUI host.
