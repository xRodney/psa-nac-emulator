#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# fw-setup.sh - build the `hmi` inputs WITHOUT a live NAC dump (Wave 2 / firmware-only).
#
# Stock setup.sh needs a ~7 GB SSH dump of your own car (system.tar + mmcblk1p1/p2/mtd0 + MD5SUMS)
# and gates everything behind dump(). This driver produces the same data/ outputs from the signed
# firmware package instead, then runs the dump-INDEPENDENT `screens` step. dump() is never called.
#
# Why it needs no setup.sh patch: setup.sh's step() skips any step whose output already exists
#   ( step(){ local goal=$E/$1; [ ! -e "$goal" ] || return 0; ... } )
# so pre-creating data/rootfs, data/p2.img and cluster-media/erg/images leaves only `screens` to run.
#
# What comes from where (all verified for 21.08.90-52-r0 WAVE2):
#   data/rootfs                     <- the NAC root filesystem (system.tar, or an extracted tree)
#   data/p2.img                     <- firmware *-app-data (ui2 = media/datastore/ui; brand = Universe;
#                                      speech5 = opt/oip); byte-identical to a real p2 via debugfs rdump
#   cluster-media/erg/images (empty)<- no coding dump: the pcl_erg preload then falls back to the
#                                      registry CSV defaults, which already hold the feature-06 cluster
#                                      coding (EXPORT_NAV_VIDEO 800x480, LVDS keys). No CSV rename needed:
#                                      pcl_erg.c's hardcoded OIP_PSA_NAC_WAVE2_ERG_EmbRegistryIDs.csv is
#                                      present in the rootfs and carries those defaults.
#
# Required env:
#   ROOTFS   the NAC root filesystem: a system.tar, or an already-extracted rootfs directory
#   AUTO     the firmware's SWL .../Firmware/AUTO directory (holds *-app-data-resource.extracted trees;
#            decrypt the *.tar.gz members with your firmware key first if they are still S/MIME)
# Optional env:
#   BRAND    which HMI "Universe" to ship full-res (essentiel|pixel|hypnose|toyota|gm). Default: essentiel
#
# NOTE: this assembles the data inputs. A clean *run* on Wave 2 also needs the glibc overlay switched
# from armhf to armel (soft-float) and the 800x480 geometry edits - see WAVE2.md.
set -euo pipefail

E=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
D=$E/data
[ -f "$E/setup.sh" ] || { echo "run this from inside the psa-nac-emulator checkout" >&2; exit 1; }

: "${ROOTFS:?set ROOTFS to a system.tar or an extracted NAC rootfs directory}"
: "${AUTO:?set AUTO to the firmware .../Firmware/AUTO directory}"
BRAND=${BRAND:-essentiel}

pkg() { find "$AUTO" -maxdepth 4 -type d -iname "$1*.extracted" | head -1; }
UI2=$(pkg ui2-app-data-resource); SP5=$(pkg speech5-app-data-resource); BR=$(pkg "ui-$BRAND-app-data")
[ -n "$UI2" ] && [ -n "$BR" ] || { echo "app-data .extracted trees not found under $AUTO" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }

# 1) data/rootfs  (= setup.sh rootfs(): extract/copy, fix perms, add mountpoints)
if [ ! -e "$D/rootfs" ]; then
  say "data/rootfs  <- NAC rootfs (no dump)"
  rm -rf "$D/rootfs.partial"; mkdir -p "$D/rootfs.partial"
  if [ -f "$ROOTFS" ]; then tar -xf "$ROOTFS" -C "$D/rootfs.partial" --no-same-owner
  else rsync -a --chmod=u+rwX "$ROOTFS"/ "$D/rootfs.partial"/; fi
  chmod -R u+rwX "$D/rootfs.partial"; mkdir -p "$D/rootfs.partial"/{dev,proc,run,tmp}
  mv "$D/rootfs.partial" "$D/rootfs"
fi

# 2) data/p2.img  (= setup.sh partition2(): normally cat mmcblk1p2; here built from firmware app-data)
if [ ! -e "$D/p2.img" ]; then
  say "data/p2.img  <- firmware app-data (no dump)"
  R=$(mktemp -d "$D/.p2root.XXXX")
  cp -a "$UI2"/media "$R"/                                    # media/datastore/ui (+ all universe skeletons)
  rm -rf "$R"/media/datastore/ui/HMIResources/Universes/*     # swap in the chosen brand full-res
  cp -a "$BR"/media/datastore/ui/HMIResources/Universes/* "$R"/media/datastore/ui/HMIResources/Universes/
  if [ -n "$SP5" ]; then cp -a "$SP5"/opt "$R"/; else mkdir -p "$R"/opt; fi
  mkdir -p "$R"/ovip                                          # runtime dir; empty = factory-fresh
  N=$(( $(find "$R" | wc -l) + 20000 ))                       # enough inodes for ~50k files
  mke2fs -q -t ext4 -L p2 -N "$N" -m 0 -d "$R" -F "$D/p2.img.partial" 1G
  mv "$D/p2.img.partial" "$D/p2.img"; rm -rf "$R"
fi

# 3) cluster-media/erg/images  (= setup.sh coding(): empty -> pcl_erg uses the registry CSV defaults)
[ -e "$E/cluster-media/erg/images" ] || { say "cluster-media/erg/images  <- empty (CSV defaults)"; mkdir -p "$E/cluster-media/erg/images"; }

# 4) toolchains (dump-independent; same as setup.sh zig()/ui())
if [ ! -e "$D/venv-zig/.ziglang-0.17.1" ]; then
  say "data/venv-zig"; rm -rf "$D/venv-zig"; uv venv -q "$D/venv-zig"
  VIRTUAL_ENV=$D/venv-zig uv pip install -q ziglang==0.17.1; : > "$D/venv-zig/.ziglang-0.17.1"
fi
if [ ! -e "$D/venv-ui/.av-19.1.0" ]; then
  say "data/venv-ui"; rm -rf "$D/venv-ui"; uv venv -q --system-site-packages --python /usr/bin/python3 "$D/venv-ui"
  VIRTUAL_ENV=$D/venv-ui uv pip install -q av==19.1.0; : > "$D/venv-ui/.av-19.1.0"
fi

# ABI for the guest preloads/shims (erg pcl_erg.so, libvucshim.so, libluc.so): soft-float (armel) when the
# car's loader is /lib/ld-linux.so.3, else hard-float (armhf). build.py detects the same for the glibc/Mesa
# overlay; here it only picks the zig target the Makefiles compile with. See WAVE2.md item 3.
if [ -e "$D/rootfs/lib/ld-linux.so.3" ] && [ ! -e "$D/rootfs/lib/ld-linux-armhf.so.3" ]; then
  export ARM_TARGET=arm-linux-gnueabi.2.18
  say "ABI: soft-float (armel); ARM_TARGET=$ARM_TARGET"
else
  say "ABI: hard-float (armhf, default)"
fi

# 5) screens (= setup.sh screens(): dump-independent)
if [ ! -e "$E/hmi/build/.done" ]; then
  say "hmi/build  (make + sysroot/p2/tools)"
  make -s -C "$E/cluster-media" erg tools
  make -s -C "$E/system"
  /usr/bin/python3 "$E/hmi/src/sysroot.py" sysroot p2 tools
  : > "$E/hmi/build/.done"
fi

say "data inputs ready (firmware-only).  Run:  ./nac-emu hmi   (see WAVE2.md for the armel overlay this needs)"
