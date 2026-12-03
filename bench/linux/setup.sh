#!/usr/bin/env bash
# Prepares the Linux benchmark VM for ramusLite (see bench/linux/README.md).
# Run as root. Idempotent and safe after a reboot: it loads kernel modules,
# re-attaches the existing file-system images to loop devices with direct I/O,
# mounts them, installs Zig 0.17.1 into /opt if missing, and checks the disk
# cap. It NEVER runs mkfs: the images under /srv/ramus-fs were created once by
# hand; a missing image is an error, not something to recreate.
set -euo pipefail

ZIG_VERSION=0.17.1
ZIG_ARCH=x86_64-linux
ZIG_DIR=/opt/zig-${ZIG_ARCH}-${ZIG_VERSION}
IMG_DIR=/srv/ramus-fs
DATA_DIR=/srv/ramus-data
MIN_ROOT_FREE_GB=10

log() { printf '[setup] %s\n' "$*"; }
die() { printf '[setup] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root"

# --- kernel modules ---------------------------------------------------------
for m in xfs btrfs overlay loop; do
  modprobe "$m" || die "modprobe $m failed"
done
log "modules: xfs btrfs overlay loop loaded"

# --- loop images and mounts -------------------------------------------------
for fs in xfs btrfs ext4; do
  img="$IMG_DIR/$fs.img"
  mnt="/mnt/$fs"
  [ -f "$img" ] || die "$img is missing (images are created once by hand; this script never runs mkfs)"
  mkdir -p "$mnt"
  dev="$(losetup -j "$img" | cut -d: -f1 | head -n1)"
  if [ -z "$dev" ]; then
    dev="$(losetup --find --show --direct-io=on "$img")"
    log "attached $img to $dev"
  else
    losetup --direct-io=on "$dev" 2>/dev/null || true
  fi
  if ! mountpoint -q "$mnt"; then
    mount "$dev" "$mnt"
    log "mounted $dev ($fs) at $mnt"
  fi
  actual="$(findmnt -n -o FSTYPE "$mnt")"
  [ "$actual" = "$fs" ] || die "$mnt is $actual, expected $fs"
done

# Reflink capability (expected: xfs and btrfs yes, ext4 no).
for fs in xfs btrfs ext4; do
  probe="/mnt/$fs/.reflink-probe"
  head -c 65536 /dev/urandom > "$probe"
  if cp --reflink=always "$probe" "$probe.clone" 2>/dev/null; then r=yes; else r=no; fi
  rm -f "$probe" "$probe.clone"
  log "reflink on $fs: $r"
done

# --- data directory (never on tmpfs) ----------------------------------------
mkdir -p "$DATA_DIR"
case "$(findmnt -n -o FSTYPE --target "$DATA_DIR")" in
  tmpfs|ramfs) die "$DATA_DIR is on a RAM file system" ;;
esac

# --- Zig 0.17.1 from ziglang.org (not apt) ----------------------------------
if [ ! -x "$ZIG_DIR/zig" ]; then
  tarball="zig-${ZIG_ARCH}-${ZIG_VERSION}.tar.xz"
  url="https://ziglang.org/download/${ZIG_VERSION}/${tarball}"
  work="$(mktemp -d /srv/zig-download.XXXXXX)"
  log "downloading $url"
  curl -fsSL -o "$work/$tarball" "$url"
  want="$(curl -fsSL https://ziglang.org/download/index.json |
    python3 -c "import json,sys; print(json.load(sys.stdin)['$ZIG_VERSION']['$ZIG_ARCH']['shasum'])")"
  got="$(sha256sum "$work/$tarball" | cut -d' ' -f1)"
  [ "$want" = "$got" ] || die "Zig tarball sha256 mismatch: want $want, got $got"
  tar -xJf "$work/$tarball" -C /opt
  rm -rf "$work"
fi
ln -sf "$ZIG_DIR/zig" /usr/local/bin/zig
[ "$(zig version)" = "$ZIG_VERSION" ] || die "zig version is $(zig version), expected $ZIG_VERSION"
log "zig $(zig version) at $ZIG_DIR"

# --- tools ------------------------------------------------------------------
for tool in tmux vmstat rsync; do
  command -v "$tool" >/dev/null || { apt-get update -qq && apt-get install -y -qq tmux procps rsync; break; }
done

# --- caps ---------------------------------------------------------------------
root_free_gb=$(( $(df --output=avail -B1 / | tail -n1) / 1024 / 1024 / 1024 ))
log "root file system free: ${root_free_gb} GB (cap: keep >= ${MIN_ROOT_FREE_GB} GB)"
[ "$root_free_gb" -ge "$MIN_ROOT_FREE_GB" ] || die "less than ${MIN_ROOT_FREE_GB} GB free on /"
swap="$(swapon --noheadings | wc -l)"
log "swap devices: $swap (expected 0: exceeding RAM means the OOM killer)"
log "THP: $(cat /sys/kernel/mm/transparent_hugepage/enabled)"
log "done"
