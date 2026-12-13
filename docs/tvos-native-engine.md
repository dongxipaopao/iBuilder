# tvOS-native engine: feasibility and the minimal route

Status 2026-12-13 (0.3.22): assessed, not yet built. The tvOS export still ships the
iOS-built player shell and engine host, retargeted at export time
(`crates/ibuilder-export/src/macho.rs`). This note records what a native tvOS build
(appletvos SDK, compile-time exclusion + stubs, the s2arm/TVPort recipe) would take,
what blocks it today, and the smallest sequence that gets there.

## Why the retarget keeps crashing at Play

Weakening every system import lets the images load, but an iOS-only symbol tvOS does
not ship binds to zero, and calling it jumps to address 0. Each such call on a path
the TV actually takes is a crash that only a device test finds, one at a time:
`os_proc_available_memory` / the important-usage capacity key / the 120 Hz governor
in the shell (0.3.19), then `sigaltstack` in the host's `crash_install`, called from
`host_preload` at the very start of `dm_host_probe_boot` (0.3.19's
`play-probe-boot-enter` death), then the same important-usage capacity key in the
host's `guest_file_free_important`, called unguarded from `guest_file_init` right
after the sparse guest files map (0.3.21's SIGSEGV addr=0 after `nnosInitialize`,
the 3.88 GB reservation already taken, footprint 0.02 GB). 0.3.20 rebinds the two
function imports to forwarding stubs in the shell (`TVOS_STUB_SYMBOLS`) and 0.3.22
adds the capacity key, stubbed as a CFString naming the plain available-capacity
property tvOS answers; that is a stopgap with a known ceiling --
the next iOS-only call deeper in the host (CoreMotion classes, ReplayKit capture,
MetalFX, UIKit feedback generators) is the same crash one step later. A native
build removes the class: the compiler, not the device, enumerates what tvOS lacks.

## What is already public / in this repo

- Engine source: `seedds/nxnative` at the NX2Apple pin + `LNPANDY/NX2Apple` patches,
  synced by `scripts/make-next-base.sh` / `scripts/fetch-deps.sh` (public, CI can
  fetch it).
- This repo's engine patches: `engine-patches-next/` (host series),
  `engine-patches-next/host/` (0006-0014), `engine-patches-next/load/` (0207-0210),
  `engine-patches-next/base/`.
- Proof the engine compiles and runs on tvOS: TVPort (a fork of the same engine
  family) builds `dm/ios/project_tv.yml` with `DM_TVOS=1` -- `TARGET_OS_TV` guards
  exclude CoreMotion, sigaltstack, touch haptics and the launcher; guest memory is
  sparse-file backed; iOS Metal shader libraries load on tvOS 27, so the shader
  chain and every game's library carry over unchanged.

## What blocks a CI build today

The loadable-host recipe is not in this repository. `scripts/build-host.sh` needs a
maintainer worktree (`IBUILDER_HOST_WORKTREE`) holding:

- `load/prebuild_loadable.sh`, `load/front_*.m`, `load/glue_front_standin.m`
  (the front-end stand-in: `dm_front_set_layer`, the touch pad, the TV entries),
- `tools/build_host_ios.sh`, `tools/host_probe_entry.c`, `tools/front_stub.c`,
  `tools/fix_tlv.py` (the `dm_host_probe_boot` entry and the segment layout the
  framework assembler contracts on),
- `paches/` (0006-0013; re-cut copies exist in `engine-patches-next/host/`),
- `out-stage/out-video/libvpx-{ios,sim}.a`, `libdav1d-{ios,sim}.a` (decoder
  archives, inputs, never rebuilt by `build-host.sh`),
- `out-load-ui/host-prebuilt-loadable-*.dylib` (the export-comparison baseline).

CI therefore downloads the host prebuilt (`sidestore/engine-inputs.env`,
`scripts/fetch-engine-inputs.sh`); the archive carries game tables and host source
fragments for `bundle-data.sh`, not a buildable tree. Writing a tvOS host recipe
from scratch against an unseen iOS recipe, blind, inside the remaining free
Actions minutes (~145 macOS minutes, $0 budget), would burn the budget on the
first compile-error wall with nothing shippable. That is the honest blocker: it is
a recipe-availability problem, not an engine problem.

## Minimal route, in order

1. **Land the loadable recipe in the repo** (or a private mirror CI can read):
   `load/`, `tools/build_host_*.sh`, `tools/host_probe_entry.c`, `tools/front_stub.c`,
   `tools/fix_tlv.py`, and a script that builds the video decoder archives from
   pinned sources. Verify CI can rebuild the *iOS* host bit-comparably (exports,
   chain id, layout checks `build-host.sh` already runs) before touching tvOS.
2. **Add the tvOS kind to the recipe**: `appletvos` SDK, `-target
   arm64-apple-tvos<minos>`, `DM_TVOS=1`; compile-time exclusion following TVPort's
   guards (CoreMotion/ReplayKit/MetalFX loads dropped, sigaltstack stubbed,
   `os_proc_available_memory` replaced by the footprint-cap computation the shell
   stub already carries, touch pad compiled out, controller path kept). Output
   `host-prebuilt-loadable-tvos.dylib` beside the iOS one, same segment-layout
   contract, same required-export list.
3. **Ship both hosts in the app** (or fetch the tvOS host at export): the exporter
   picks the host by target -- tvOS export assembles `DmGameProbe.framework` from
   the tvOS host and skips `retarget_tvos` for it; the shell still retargets until
   step 4. The stub rebind then has nothing to do and can be deleted.
4. **Native shell** (later, separable): Swift + Rust core for appletvos
   (`aarch64-apple-tvos`), OpenSSL/SPIRV-Cross/glslang tvOS slices. The shell's
   iOS-only paths are already guarded by `DeviceCompat.isTV` / `sys::is_tv()`, so
   this is a build-system change, not a rewrite -- but it is not needed for the
   game to run, only for the shell to stop being retargeted.

Until step 1 lands, each Play crash is fixed by auditing the next iOS-only call on
the boot path and stubbing or env-disabling it, with fsync'd stage breadcrumbs
(`play-probe-boot-thread` and friends) naming the exact step.
