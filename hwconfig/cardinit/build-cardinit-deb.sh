#!/usr/bin/env bash
#
# Build the amdgpu-cardinit .deb: a boot-time systemd service that applies the
# GPU power caps / clock ceiling / undervolt held in /etc/cardinit/cardinit.conf
# via the validated root helper cardinit-apply.
#
# Contents (all root-owned, arch-independent):
#   /usr/local/sbin/cardinit-apply        the validating/aplying helper (from this dir)
#   /usr/local/sbin/cardinit-boot         reads the conf, gates on "AMD GPU present", execs the helper
#   /etc/cardinit/cardinit.conf           the values (dpkg conffile: local edits survive upgrades)
#   /lib/systemd/system/amdgpu-cardinit.service
#
# The service is enabled and started once by postinst; settings are volatile
# across reboots, which is exactly what re-applying them at boot is for.
#
# Requires: dpkg-deb. No network access.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

DEB_NAME='amdgpu-cardinit'
DEB_VERSION=''
OUTDIR='.'
MAINTAINER='local admin <root@localhost>'

die() { echo "error: $*" >&2; exit 1; }

usage() {
	cat <<EOF
Usage: $0 [-v <version>] [-o <outdir>] [-m <maintainer>] [-h]

  -v, --version VER    Package version (default: 1.0~<YYYYMMDD>).
  -o, --outdir DIR     Output directory (default: .).
  -m, --maintainer STR Maintainer for the control file.
  -h, --help           This help.
EOF
	exit 2
}

while [ $# -gt 0 ]; do
	case "$1" in
		-v|--version)    [ $# -ge 2 ] || usage; DEB_VERSION="$2"; shift 2 ;;
		-o|--outdir)     [ $# -ge 2 ] || usage; OUTDIR="$2"; shift 2 ;;
		-m|--maintainer) [ $# -ge 2 ] || usage; MAINTAINER="$2"; shift 2 ;;
		-h|--help)       usage ;;
		*) die "unknown option: $1" ;;
	esac
done

command -v dpkg-deb >/dev/null || die "dpkg-deb is required (apt install dpkg-dev)"
for f in cardinit-apply cardinit-boot cardinit.conf amdgpu-cardinit.service; do
	[ -f "$SCRIPT_DIR/$f" ] || die "missing $SCRIPT_DIR/$f"
done

[ -n "$DEB_VERSION" ] || DEB_VERSION="1.0~$(date +%Y%m%d)"
mkdir -p "$OUTDIR"

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/cardinit-stage.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT

install -D -m 0755 "$SCRIPT_DIR/cardinit-apply" "$STAGE/usr/local/sbin/cardinit-apply"
install -D -m 0755 "$SCRIPT_DIR/cardinit-boot"  "$STAGE/usr/local/sbin/cardinit-boot"
install -D -m 0644 "$SCRIPT_DIR/cardinit.conf"  "$STAGE/etc/cardinit/cardinit.conf"
install -D -m 0644 "$SCRIPT_DIR/amdgpu-cardinit.service" \
	"$STAGE/lib/systemd/system/amdgpu-cardinit.service"

mkdir -p "$STAGE/usr/share/doc/$DEB_NAME"
cat >"$STAGE/usr/share/doc/$DEB_NAME/README.md" <<'DOC'
# amdgpu-cardinit

Applies the GPU operating point from `/etc/cardinit/cardinit.conf` at every boot:
power cap per card, and for the Radeon PRO V620 / W6800 an OverDrive clock ceiling
and core-voltage offset. None of these settings survive a reboot or driver reload;
the service re-applies them automatically.

## Use

    sudo systemctl start amdgpu-cardinit     # apply now
    systemctl status amdgpu-cardinit         # last result
    journalctl -u amdgpu-cardinit -b         # what was applied / rejected

Edit `/etc/cardinit/cardinit.conf` to change values (empty = leave untouched).
One-off manual application, bypassing the conf:

    sudo /usr/local/sbin/cardinit-apply --v620-power 150 --v620-voffset 0

## Requirements

- Patched amdgpu driver (100 W power-cap floor) for caps below the factory minimum.
- Kernel cmdline `amdgpu.ppfeaturemask=0xfff77fff` for the OverDrive settings.
- Machines without an AMD display adapter do nothing (the service succeeds quietly).
DOC

cat >"$STAGE/usr/share/doc/$DEB_NAME/copyright" <<'CPR'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Files: *
Copyright: local
License: MIT-style; see the repository README.
CPR

cat >"$STAGE/postinst" <<'POSTINST'
#!/bin/sh
set -e
if command -v systemctl >/dev/null 2>&1; then
	systemctl daemon-reload || true
	systemctl enable amdgpu-cardinit.service >/dev/null 2>&1 || true
	if ! systemctl start amdgpu-cardinit.service; then
		echo "WARNING: amdgpu-cardinit: applying settings failed." >&2
		echo "         Details: journalctl -u amdgpu-cardinit -b --no-pager" >&2
	fi
fi
exit 0
POSTINST

cat >"$STAGE/prerm" <<'PRERM'
#!/bin/sh
set -e
case "$1" in
	remove|deconfigure|upgrade|failed-upgrade)
		if command -v systemctl >/dev/null 2>&1; then
			systemctl disable amdgpu-cardinit.service >/dev/null 2>&1 || true
		fi
		;;
esac
exit 0
PRERM

chmod 755 "$STAGE/postinst" "$STAGE/prerm"

cat >"$STAGE/control" <<EOF
Package: $DEB_NAME
Version: $DEB_VERSION
Section: utils
Priority: optional
Architecture: all
Depends: bash
Maintainer: $MAINTAINER
Description: Boot-time AMD GPU power cap / clock ceiling / undervolt service
 Re-applies the GPU operating point held in /etc/cardinit/cardinit.conf after
 every boot, via the validating root helper cardinit-apply. GPU sysfs settings
 are volatile; this makes the per-boot step automatic. Pairs with the patched
 amdgpu DKMS driver (100 W power-cap floor) and the amdgpu.ppfeaturemask
 kernel cmdline option for OverDrive control.
EOF

mkdir -p "$STAGE/DEBIAN"
mv "$STAGE/control" "$STAGE/postinst" "$STAGE/prerm" "$STAGE/DEBIAN/"

deb="$OUTDIR/${DEB_NAME}_${DEB_VERSION}_all.deb"
dpkg-deb --root-owner-group --build "$STAGE" "$deb"
echo "== built $deb =="
dpkg-deb -I "$deb" | sed -n '1,12p'
echo
echo "Install with: sudo apt install '$deb'"
echo "Verify with:  systemctl status amdgpu-cardinit && journalctl -u amdgpu-cardinit -b --no-pager"