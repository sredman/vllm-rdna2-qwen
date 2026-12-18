#!/usr/bin/env bash
#
# Build a .deb which installs a patched amdgpu driver via DKMS.
#
# The deb vendors a complete drivers/gpu/drm source tree per target kernel
# series, applies the power-cap floor override patch
# (../kernel-patches/amdgpu-powercap-min-20W-v620+w6800+navi22.patch by default),
# and installs it under /usr/src/<dkms-package>/ for DKMS to build against
# the running kernel's headers. DKMS installs the result into
# /lib/modules/<k>/updates/dkms/, which modprobe prefers over the stock
# kernel/drivers/.../amdgpu.ko, so the patched driver becomes the default
# without touching the stock packages.
#
# One deb can serve several Ubuntu kernel series (e.g. 24.04 HWE and
# 26.04 GA): pass one --source per series. Each series becomes its own DKMS
# package pinned with BUILD_EXCLUSIVE_KERNEL, so it only ever builds for
# matching kernels.
#
# The vendored tree MUST match the target kernels' ABI. Get it from the
# Ubuntu kernel git for the series, checked out at (or near) the tag of the
# kernel you run, e.g.:
#
#   git clone --filter=blob:none --sparse \
#     https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/noble
#   cd noble
#   git sparse-checkout set drivers/gpu/drm include
#   git checkout Ubuntu-6.8.0-90.91          # match uname -r
#
# Requires: dpkg-deb, patch, cpio-free plain userland. No network access.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

DEB_NAME='amdgpu-powerfix-w6800'
DKMS_PREFIX='amdgpu-powerfix'          # DKMS packages: <prefix>-<label>
DEB_VERSION=''
PATCH_FILE="$SCRIPT_DIR/../kernel-patches/amdgpu-powercap-min-20W-v620+w6800+navi22.patch"
EXTRA_PATCHES=()
OUTDIR='.'
MAINTAINER='local admin <root@localhost>'
DEB_DEPENDS='dkms (>= 2.1), make, gcc, linux-headers-generic, linux-firmware'
SRCS=(); LABELS=(); ABIS=(); SRC_PATCH=()

die() { echo "error: $*" >&2; exit 1; }

usage() {
	cat <<EOF
Usage: $0 -s <kernel-src> [-l <label>] [-a <abi>] ... [options]

  -s, --source DIR       Kernel source tree for one target series. Repeat
                         once per target kernel series (24.04 HWE, 26.04...).
  -l, --label LABEL      Label for the most recent --source (default:
                         basename of DIR). Used in the DKMS package name.
  -a, --abi PATTERN      Kernel version prefix for the most recent --source,
                         e.g. '6.8.0' matches 'uname -r' 6.8.0-90-generic.
                         Default: derived from debian changelog or Makefile.
  -p, --patch FILE       Patch file applied to the most recent --source tree
                         (default: the repo powercap patch, used by any source
                         without an explicit -p).
  -e, --extra-patch FILE Apply an additional patch too. Applied to every
                         sourced tree. Repeatable.
  -v, --version VER      Package version (default: 1.0~<YYYYMMDD>).
  -o, --outdir DIR       Output directory (default: .).
  -m, --maintainer STR   Maintainer for the control file.
  -d, --depends STR      Extra Depends entries (comma separated). Use for
                         HWE targets, e.g.
                         'linux-headers-generic-hwe-24.04,linux-modules-extra-generic-hwe-24.04'.
  -h, --help             This help.

Example (one deb covering 24.04 HWE and 26.04 GA):
  $0 -s ~/src/kernel-noble-hwe -l hwe-2404 -a 6.8.0 \\
     -s ~/src/kernel-2604      -l ga-2604 -a 6.17.0
EOF
	exit 2
}

last=-1
while [ $# -gt 0 ]; do
	case "$1" in
		-s|--source)
			[ $# -ge 2 ] || usage
			SRCS+=("$2"); LABELS+=(''); ABIS+=(''); SRC_PATCH+=('')
			last=$(( ${#SRCS[@]} - 1 )); shift 2 ;;
		-l|--label)
			[ $last -ge 0 ] || die "-l must follow -s"
			LABELS[$last]="$2"; shift 2 ;;
		-a|--abi)
			[ $last -ge 0 ] || die "-a must follow -s"
			ABIS[$last]="$2"; shift 2 ;;
		-p|--patch)
			[ $# -ge 2 ] || usage
			[ $last -ge 0 ] || die "-p must follow -s"
			SRC_PATCH[$last]="$2"      # per-source override; unset => use global default below
			shift 2 ;;
		-e|--extra-patch)
			[ $# -ge 2 ] || usage; EXTRA_PATCHES+=("$2"); shift 2 ;;
		-v|--version)
			[ $# -ge 2 ] || usage; DEB_VERSION="$2"; shift 2 ;;
		-o|--outdir)
			[ $# -ge 2 ] || usage; OUTDIR="$2"; shift 2 ;;
		-m|--maintainer)
			[ $# -ge 2 ] || usage; MAINTAINER="$2"; shift 2 ;;
		-d|--depends)
			[ $# -ge 2 ] || usage
			DEB_DEPENDS="$DEB_DEPENDS, $2"; shift 2 ;;
		-h|--help) usage ;;
		*) die "unknown option: $1" ;;
	esac
done

[ ${#SRCS[@]} -gt 0 ] || usage
# Patch paths are used from inside the source trees below; resolve them now.
case "$PATCH_FILE" in /*) ;; *) PATCH_FILE="$PWD/$PATCH_FILE" ;; esac
for i in ${!EXTRA_PATCHES[@]}; do
	case "${EXTRA_PATCHES[$i]}" in
	/*) ;; *) EXTRA_PATCHES[$i]="$PWD/${EXTRA_PATCHES[$i]}" ;;
	esac
done
for i in ${!SRC_PATCH[@]}; do
	case "${SRC_PATCH[$i]}" in
	''|/*) ;; *) SRC_PATCH[$i]="$PWD/${SRC_PATCH[$i]}" ;;
	esac
done
[ -f "$PATCH_FILE" ] || die "patch not found: $PATCH_FILE"
for p in ${EXTRA_PATCHES[@]+"${EXTRA_PATCHES[@]}"}; do
	[ -f "$p" ] || die "extra patch not found: $p"
done
command -v dpkg-deb >/dev/null || die "dpkg-deb is required (apt install dpkg-dev)"
command -v patch >/dev/null || die "patch is required"

[ -n "$DEB_VERSION" ] || DEB_VERSION="1.0~$(date +%Y%m%d)"
mkdir -p "$OUTDIR"

# Derive the kernel version prefix (the part before '-NN' in uname -r) from
# an Ubuntu kernel tree: prefer the debian changelog upload version.
derive_abi() {
	local tree="$1" chlog line ver
	for chlog in \
		"$tree/debian/master/changelog" \
		"$tree/debian/changelog" \
		"$tree"/debian.*/changelog; do
		[ -f "$chlog" ] || continue
		line=$(head -n1 "$chlog")
		ver=${line#*\(}; ver=${ver%%\)*}      # e.g. 6.8.0-90.91
		ver=${ver%-*}                          # strip -90.91 -> 6.8.0
		echo "$ver"
		return 0
	done
	local mk="$tree/Makefile" V P S
	[ -f "$mk" ] || return 1
	V=$(sed -n 's/^VERSION *= *\([0-9]*\).*/\1/p' "$mk")
	P=$(sed -n 's/^PATCHLEVEL *= *\([0-9]*\).*/\1/p' "$mk")
	S=$(sed -n 's/^SUBLEVEL *= *\([0-9]*\).*/\1/p' "$mk")
	[ -n "$V" ] && [ -n "$P" ] && [ -n "$S" ] || return 1
	echo "$V.$P.$S"
}

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/amdgpu-powerfix-stage.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
USR_SRC="$STAGE/usr/src"

echo "== amdgpu-powerfix $DEB_VERSION: staging DKMS trees =="
CASES=''
DKMS_PKGS=()
for i in "${!SRCS[@]}"; do
	src=${SRCS[i]%%/}
	label=${LABELS[i]}
	[ -n "$label" ] || label=$(basename "$src")
	label=${label//[^A-Za-z0-9._-]/_}
	abi=${ABIS[i]}
	if [ -z "$abi" ]; then
		abi=$(derive_abi "$src") || abi=''
		[ -n "$abi" ] || die "cannot derive kernel version from $src; pass -a <abi>"
	fi
	ABIS[i]=$abi
	case "$abi" in
		[0-9]*) ;; *) die "bad abi '$abi' for $src" ;;
	esac
	dkms_pkg="$DKMS_PREFIX-$label"
	[ ${#DKMS_PKGS[@]} -eq 0 ] || [[ " ${DKMS_PKGS[*]} " != *" $dkms_pkg "* ]] || \
		die "duplicate label '$label'"
	DKMS_PKGS+=("$dkms_pkg")

	mod="$src/drivers/gpu/drm/amd/pm/swsmu/smu11/sienna_cichlid_ppt.c"
	[ -f "$mod" ] || die "$src is not a kernel source tree (no $mod)"
	echo "-- $dkms_pkg (kernel $abi.*, from $src)"

	pkgdir="$USR_SRC/$dkms_pkg-$DEB_VERSION"
	mkdir -p "$pkgdir/drivers/gpu"
	cp -a "$src/drivers/gpu/drm" "$pkgdir/drivers/gpu/drm"

	# The amd subtree builds its include list from
	#   FULL_AMD_PATH=$(srctree)/$(src)/..
	# where $(srctree) means the *kernel* tree — wrong for an M= (external)
	# build. Anchor it at the external module tree instead.
	mapfile -t kbuild_mkfiles < <(grep -rlF '$(srctree)/$(src)' "$pkgdir/drivers/gpu/drm/amd")
	if [ ${#kbuild_mkfiles[@]} -gt 0 ]; then
		sed -i 's|$(srctree)/$(src)|$(KBUILD_EXTMOD)|g' "${kbuild_mkfiles[@]}"
		echo "   re-anchored \$(srctree)/\$(src) in ${#kbuild_mkfiles[@]} file(s)"
	fi

	# amdgpu_trace.h resolves TRACE_INCLUDE_PATH physically; give ../../
	# somewhere sane to land in (see hwconfig/kernel-patches/README.md).
	mkdir -p "$pkgdir/a/b/drivers/gpu/drm"
	ln -snf ../../../../../drivers/gpu/drm/amd "$pkgdir/a/b/drivers/gpu/drm/amd"

	pf="${SRC_PATCH[i]:-$PATCH_FILE}"
	[ -f "$pf" ] || die "patch not found: $pf"
	( cd "$pkgdir" && patch -p1 --no-backup-if-mismatch <"$pf" ) \
		|| die "patch $pf does not apply to $src ($dkms_pkg): this tree must match the target kernel series closely enough. Fix up the hunks against this tree and pass a suitable -p."
	for p in ${EXTRA_PATCHES[@]+"${EXTRA_PATCHES[@]}"}; do
		( cd "$pkgdir" && patch -p1 --no-backup-if-mismatch <"$p" ) \
			|| die "extra patch $p does not apply to $src ($dkms_pkg)"
	done
	rel=${mod#"$src"/}
	grep -q sienna_cichlid_min_powercap_fix "$pkgdir/$rel" \
		|| die "patch did not take effect in $src"

	abi_re=$(printf '%s' "$abi" | sed 's/\./\\./g')
	cat >"$pkgdir/dkms.conf" <<EOF
PACKAGE_NAME='$dkms_pkg'
PACKAGE_VERSION='$DEB_VERSION'
AUTOINSTALL='yes'
BUILD_EXCLUSIVE_KERNEL='^${abi_re}[-.]'
	MAKE[0]='make -C /lib/modules/\${kernelver}/build M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build/drivers/gpu/drm/amd/amdgpu modules KCFLAGS=-I\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build/a/b'
	CLEAN='make -C /lib/modules/\${kernelver}/build M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build/drivers/gpu/drm/amd/amdgpu clean'
BUILT_MODULE_NAME[0]='amdgpu'
BUILT_MODULE_LOCATION[0]='drivers/gpu/drm/amd/amdgpu/'
DEST_MODULE_LOCATION[0]='/updates/dkms'
EOF

	CASES+="		${abi}-*|${abi}.* ) dkms_install $dkms_pkg \"\$kv\" ;;
"
done

## Maintainer scripts. A build failure leaves the stock driver in place
## (with a loud warning) rather than blocking apt; check dmesg/dkms status
## after install. Secure Boot must be off or the module signed by an
## enrolled key, since DKMS builds are unsigned.
cat >"$STAGE/postinst" <<EOF
#!/bin/sh
set -e
DKMS_VERSION='$DEB_VERSION'
MISSING_HEADERS=''
# Drop DKMS registrations left behind by older package versions (e.g. after
# upgrading this deb) so only the shipped version is ever built/loaded.
dkms_purge_stale() {
	command -v dkms >/dev/null 2>&1 || return 0
	for mod in ${DKMS_PKGS[*]}; do
		dkms status -m "\$mod" 2>/dev/null | cut -d/ -f2 | cut -d, -f1 | \
		while read -r v; do
			[ -n "\$v" ] || continue
			[ "\$v" = "\$DKMS_VERSION" ] && continue
			echo "amdgpu-powerfix: removing stale DKMS version \$v of \$mod"
			dkms remove -m "\$mod" -v "\$v" --all >/dev/null 2>&1 || true
		done
	done
}
dkms_purge_stale
dkms_install() {
	command -v dkms >/dev/null 2>&1 || return 0
	if [ ! -e "/lib/modules/\$2/build" ]; then
		MISSING_HEADERS="\$MISSING_HEADERS linux-headers-\$2"
		return 0
	fi
	echo "amdgpu-powerfix: building \$1 for kernel \$2 (several minutes)..."
	dkms add -m "\$1" -v "\$DKMS_VERSION" >/dev/null 2>&1 || true
	if ! dkms build -m "\$1" -v "\$DKMS_VERSION" -k "\$2"; then
		echo "WARNING: amdgpu-powerfix: dkms build FAILED for \$1 on kernel \$2." >&2
		echo "WARNING: the stock amdgpu driver remains active for that kernel." >&2
		return 0
	fi
	dkms install -m "\$1" -v "\$DKMS_VERSION" -k "\$2" \\
		|| echo "WARNING: amdgpu-powerfix: dkms install failed for \$1 on \$2" >&2
}
for kv in \$(ls /lib/modules/ 2>/dev/null | sort); do
	case "\$kv" in
$CASES
	*)
		echo "amdgpu-powerfix: none of the packaged DKMS modules target kernel '\$kv' - left untouched."
		;;
	esac
done
if [ -n "\$MISSING_HEADERS" ]; then
	echo "WARNING: amdgpu-powerfix: the running kernel needs its exact headers package," >&2
	echo "         which the linux-headers-generic metapackage does not pin:" >&2
	echo "    sudo apt install\$MISSING_HEADERS && sudo dkms autoinstall" >&2
fi
# Drop source trees left behind by older package versions (dpkg orphans
# them on upgrade; they can hold hundreds of MB of stale build output).
for d in /usr/src/amdgpu-powerfix-*; do
	[ -d "\$d" ] || continue
	case "\$d" in
		*-"$DEB_VERSION") ;;
		*) echo "amdgpu-powerfix: removing leftover source tree \$d"
		   rm -rf "\$d" ;;
	esac
done
# Some releases keep drm_exec/gpu_sched/drm_buddy in an extra-modules package whose
# name/pinning varies per series, so verify the dependency chain instead of Depends:.
if command -v modprobe >/dev/null 2>&1 && ! modprobe --show-depends amdgpu >/dev/null 2>&1; then
	echo "WARNING: amdgpu-powerfix: the module dependency chain is incomplete on the running" >&2
	echo "         kernel; it will fail to load until the extra-modules package is installed:" >&2
	echo "    sudo apt install linux-modules-extra-\$(uname -r)" >&2
fi
if command -v update-initramfs >/dev/null 2>&1; then
	update-initramfs -u -k all || true
fi
exit 0
EOF

cat >"$STAGE/prerm" <<EOF
#!/bin/sh
DKMS_VERSION='$DEB_VERSION'
if [ "\$1" = remove ] || [ "\$1" = deconfigure ]; then
	for mod in ${DKMS_PKGS[*]}; do
		dkms remove -m "\$mod" -v "\$DKMS_VERSION" --all >/dev/null 2>&1 || true
	done
fi
exit 0
EOF

cat >"$STAGE/postrm" <<EOF
#!/bin/sh
if [ "\$1" = remove ] || [ "\$1" = purge ]; then
	if command -v update-initramfs >/dev/null 2>&1; then
		update-initramfs -u -k all || true
	fi
fi
exit 0
EOF
chmod 755 "$STAGE/postinst" "$STAGE/prerm" "$STAGE/postrm"

cat >"$STAGE/control" <<EOF
Package: $DEB_NAME
Version: $DEB_VERSION
Section: kernel
Priority: optional
Architecture: all
Depends: $DEB_DEPENDS
Maintainer: $MAINTAINER
Description: Patched amdgpu driver (power-cap floor, W6800 SE0) via DKMS
 Rebuilds the amdgpu DRM driver from vendored kernel sources with the
 power-cap floor override applied (allows PPT limits down to 20 W on
 Radeon PRO V620 (1002:73a1), Radeon PRO W6800 (1002:73a3) and Navi 22
 (1002:73df)) plus the W6800 SE0-enable fix (un-harvests the shader
 engine the VBIOS wrongly marks as disabled). The module
 installs into /lib/modules/<k>/updates/dkms so it takes precedence over
 the stock amdgpu. Built per kernel series at install time; requires
 Secure Boot disabled or a locally enrolled signing key.
 Targeted kernel series: ${ABIS[*]}
EOF

mkdir -p "$STAGE/DEBIAN"
mv "$STAGE/control" "$STAGE/postinst" "$STAGE/prerm" "$STAGE/postrm" "$STAGE/DEBIAN/"

deb="$OUTDIR/${DEB_NAME}_${DEB_VERSION}_all.deb"
dpkg-deb --root-owner-group --build "$STAGE" "$deb"
echo
echo "== built $deb =="
dpkg-deb -I "$deb" | sed -n '1,30p'
echo
echo "Install with: sudo apt install '$deb'   (then reboot)"
echo "Verify with:  sudo dmesg | grep powerfix   (expect one line per matched card)"
