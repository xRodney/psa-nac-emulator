# Wave 2 port (work in progress)

The emulator is implemented against **Wave 4** (Peugeot 508 II, firmware `44.07.33.32`): a 1920×720
panel, ARMv7 **hard-float** (armhf) userland, glibc file-version `2.18`. This branch adapts it toward
**Wave 2** (Citroën NAC, firmware `21.08.90-52-r0`): an **800×480** panel, ARMv6 **soft-float**
(armel) userland, glibc file-version `2.11.1` (EGLIBC).

The architecture is generation-agnostic; only the Wave-4-specific constants and the Debian overlay ABI
need changing. Nothing here was run to completion — see **Status** per item.

## What this branch changes

### 1. Panel geometry → 800×480  *(done; reasoned, not yet run)*
Wave 2's main panel is **800×480**, established by measuring the firmware HMI art itself: the largest
full-screen asset (`HMIResources/Universes/*/projects/*/images/DRIVE_Overlays*.png`) is 800×480, there
are ~900 full-width 800×425 backgrounds, and there is **no** 1920- or 1280-wide art anywhere in the
48,936 HMI PNGs. Cross-confirmed by the coding key `ERG_OVIP_EXPORT_NAV_VIDEO_FULL_WIDTH`/`_HEIGHT`
= `0x0320`/`0x01E0` = 800×480.

- `hmi/src/screend.c` — `#define W/H` → `800`/`480`. This fake Wayland compositor advertises the mode
  (`wl_output_send_mode`) and sizes its shared framebuffer from `W*H`, so this is the master panel size
  the HMI apps see.
- `hmi/factory.py` — the "page shown" detector matched the Wave-4 root surface `"1280x720+320+0 "`
  (a 1280 surface letterboxed at x=320 in the 1920 panel). Wave 2 fills 800×480; the exact origin is
  unconfirmed, so this now matches on size only (`startswith("800x480")`). **Confirm the real surface
  geometry at runtime** and tighten if needed.

Cockpit mode (`cockpit/screens.py`, `cockpit/cirocco.py`, `cockpit/cockpit.py`) has its own 1920×720
constants; they are **not** touched here because `hmi` mode is the first target. The cluster framebuffer
those read is already 800×480 (= the NAC cluster), so only the surrounding window constants differ.

### 2. Firmware-only input assembly → `fw-setup.sh`  *(done; data assembly proven)*
`fw-setup.sh` (repo root) produces `setup.sh`'s dump-derived outputs from the signed firmware instead of
a live NAC dump, then runs the dump-independent `screens` step. It relies on `setup.sh`'s `step()`
skipping any step whose output already exists, so **no `setup.sh` edit is needed**.

Verified against `21.08.90-52-r0`:
- `data/p2.img` built from `ui2-app-data` (`media/datastore/ui`), a brand `ui-*` package (the full-res
  Universe) and `speech5-app-data` (`opt/oip`); `/ovip` is a runtime dir left empty. A `debugfs rdump`
  — the exact call `hmi/src/sysroot.py p2()` makes — round-trips **905 QML + 48,936 PNG** with matching
  counts and byte-identical (sha256) files.
- Coding needs **no dump**: with `cluster-media/erg/images` empty, the `pcl_erg` preload falls back to
  the registry CSV default for each key. The CSV `pcl_erg.c` hardcodes
  (`OIP_PSA_NAC_WAVE2_ERG_EmbRegistryIDs.csv`, *without* `ALL`) is present in the rootfs and already
  carries the feature-06 cluster coding. **No CSV rename is needed** (an earlier assumption that only the
  `…ALL…` variant existed was wrong — both ship).

The app-data `*.tar.gz` members are S/MIME enveloped-encrypted; decrypt with your firmware key
(`openssl smime -decrypt -inkey <version>.key`) to get the `.extracted` trees `fw-setup.sh` expects.

### 3. glibc / Mesa overlay: armhf → **armel** (soft-float)  *(implemented, ABI-autodetected; not yet run)*
Wave 2 binaries are **ARMv6 soft-float EABI** (interpreter `/lib/ld-linux.so.3`, no `Tag_ABI_VFP_args`),
not ARMv7 hard-float. The emulator replaces the NAC's glibc with a Debian one **only so Debian's Mesa
can load** (Mesa needs glibc ≥ 2.31 symbols); it drops Debian glibc in under the NAC's libc filenames.
On Wave 2 this must use the **armel** Debian variant — armhf (hard-float) is ABI-incompatible with the
soft-float binaries at every float-passing boundary. The guest **kernel/initrd** stay armhf (a hard-float
kernel runs soft-float userland fine); only the overlaid **userland** libs and the injected preloads change.

This is now wired through, keyed off a single autodetection — `build.detect_abi()` reads the car's own
loader and libc soname (`/lib/ld-linux.so.3` + `libc-2.11.1.so` ⇒ `armel`, `arm-linux-gnueabi`, `2.11.1`;
`ld-linux-armhf.so.3` ⇒ `armhf`, `arm-linux-gnueabihf`, `2.18`). Verified against the real Wave 2 rootfs and
a hard-float layout. What changed:
- `system/build.py` — `DEB_ARCH, TRIPLET, NAC_LIBC_VER = detect_abi(ROOTFS)` replaces the hardcoded
  `TRIPLET`. The overlay fetch pulls `binary-$DEB_ARCH`, the glibc rename targets `-$NAC_LIBC_VER.so`
  (Debian's source version stays `2.31`), and the multiarch dir / `ld.so.preload` path follow `TRIPLET`.
  The armel overlay tree is cached separately (`deb/sys-armel`), so armhf (Wave 4) is byte-for-byte untouched.
- `system/deb/fetch.py` — takes `--arch=` (default `armhf`), with a per-arch `Packages-<arch>.xz` index;
  the kernel/busybox fetch stays armhf.
- `system/build.py` `patched_loader(src, arch)` — the `__mprotect` byte pattern is armhf (Thumb-2). On
  armel the ARM-mode ld.so encodes it differently, so the patch is **skipped with a warning** instead of
  the old fatal assert (armhf still asserts). See the open risk below.
- `hmi/src/sysroot.py`, `system/Makefile`, `cluster-media/Makefile` — the `zig cc -target` is now
  `$(build.TRIPLET).2.18` / `$(ARM_TARGET)` (soft-float on Wave 2), so `libluc.so`, `libvucshim.so`,
  `pcl_erg.so` etc. are built with the car's float ABI. `fw-setup.sh` exports `ARM_TARGET` from the same
  loader check. (`.2.18` is only the build-time minimum glibc; the preloads run against the Debian 2.31
  overlay at runtime, as on Wave 4.)
- `hmi/factory.py` — `LD_PRELOAD`'s `libwayland-egl.so.1` path follows `build.TRIPLET`.

**Untested here** (this box can't fetch armel Debian packages or run qemu-arm / dtc / ld.lld). Two genuine
risks remain, neither resolvable without a run:
1. **`patched_loader` on armel** — if Wave 2's prelinked libraries hit the negative-hole `mprotect`, the
   unpatched loader will log "cannot change memory protections" at load; the ARM-mode `__mprotect`
   sequence then has to be re-derived (disassemble it in the armel `ld-2.31.so`).
2. **zig soft-float codegen** — `arm-linux-gnueabi` sets a soft-float *ABI*, but confirm zig does not emit
   VFP-argument code at the boundary with the pure soft-float NAC binaries.

## What still blocks a clean run

### 4. Per-binary addresses / CAN tables  *(TODO; only for cockpit / Android-Auto, not `hmi`)*
`android-auto/` and `sensors/` carry Ghidra offsets specific to `44.07.33.32`, and `cockpit/can-table.txt`
/ `usdt-table.txt` come from the Wave 4 SensorFramework. Re-derive from the Wave 2 binaries when those
modes are tackled. `hmi` mode does not need them. (`android-auto/bench.py`, `cockpit/keys_test.py` and
`car/virtual-sf.sh` still hardcode the armv7 hard-float clang target; they belong to these modes, so they
are left for this item.)

## Firmware reference
`21.08.90-52-r0` (NAC EUR WAVE2). glibc = EGLIBC 2.11.1. Panel 800×480. Decrypt key:
`Firmware_Keys/WAVE2/21.08.90-52-r0.key` (your copy; not in this repo).
