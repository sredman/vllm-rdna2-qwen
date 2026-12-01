# DKMS package: patched amdgpu with the 100 W power-cap floor

[`../kernel-patches/`](../kernel-patches/) patches the kernel *image*, which means building a whole
Ubuntu kernel. For a single machine that is overkill: `build-dkms-deb.sh` packages the same tweak —
the power-cap floor override (`amdgpu-powercap-min-100W-v620+navi22.patch`) — as a `.deb` whose
payload is a **DKMS** module tree. On the target machine DKMS builds just `amdgpu.ko` against the
running kernel's headers and installs it into `/lib/modules/<k>/updates/dkms/`, which modprobe
prefers over the stock `kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko`. The patched driver is therefore
the default without replacing any kernel package. The stock `.ko` stays on disk untouched: purge the
package and `update-initramfs`, and the stock driver is back.

## One deb, several kernel series

The vendored source must match the target kernels' ABI, so each target series gets its own vendored
tree, applied patch, and DKMS package (`amdgpu-powerfix-<label>`), pinned with `BUILD_EXCLUSIVE_KERNEL`
so it only ever builds for its own series. Pass one `--source` per series and the script produces a
single deb covering all of them — e.g. Ubuntu 24.04 HWE *and* 26.04 GA.

## Getting the source trees

For each target, check out the Ubuntu kernel git **for that series** at (or very near) the tag of the
kernel you actually run (`uname -r` `6.8.0-90-generic` ↔ tag `Ubuntu-6.8.0-90.91`). A sparse,
blobless checkout of just the vendored paths is enough and keeps the fetch small:

```bash
git clone --filter=blob:none --sparse https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/noble
cd noble && git sparse-checkout set drivers/gpu/drm include
git checkout Ubuntu-6.8.0-90.91        # match the target kernel
```

Use the matching repo per release (`noble`, the 26.04 release repo, and their `hwe-*` variants).
If `apt-cache show linux-image-<ver> | grep md5sum` style provenance matters to you, `apt-get source`
the exact upload instead.

## Building the deb

```bash
./build-dkms-deb.sh \
  -s ~/src/kernel-noble-hwe -l hwe-2404 -a 6.8.0 \
  -s ~/src/kernel-2604      -l ga-2604  -a 6.17.0
# -> amdgpu-powerfix-w6800_<version>_all.deb
```

- `-a` (the kernel version prefix `uname -r` starts with) is derived from the tree's debian changelog
  or `Makefile` when omitted; pass it explicitly if unsure.
- The build **fails loudly** if the patch does not apply cleanly to a tree. Fix the hunks against
  that tree and pass the updated patch with `-p`; do not paper over rejects with fuzz.
- Apply the V620 OverDrive patch too with `-e ../kernel-patches/v620-enable-overdrive-caps.patch`
  if needed (not required on the W6800: its firmware enables OverDrive itself).

## Installing on the target

```bash
sudo apt install ./amdgpu-powerfix-w6800_*_all.deb
sudo dkms status                      # amdgpu-powerfix-...: added/built/installed
sudo update-initramfs -u -k all       # (postinst runs this; rerun if it warned)
reboot
sudo dmesg | grep powerfix            # one line per matched card
cat /sys/bus/pci/devices/<gpu>/hwmon/*/power1_max          # writable down to 100000000
modinfo -F filename amdgpu            # .../updates/dkms/amdgpu.ko
```

Caveats:

- **Secure Boot** must be off, or the DKMS-built module signed with an enrolled key (MOK): DKMS
  builds are unsigned.
- Build failures during install warn loudly and leave the stock driver active rather than breaking
  apt. Re-run `sudo dkms autoinstall` after fixing headers (`linux-headers-<k>` is pulled in by the
  dkms dependency chain; install the flavor-specific package if needed).
- Kernel updates within the pinned series rebuild automatically (`AUTOINSTALL=yes`); a jump to a new
  series needs a fresh deb built against that series' source.
- Like the kernel patches themselves, running below the factory cap is outside AMD's validation
  (see [`../kernel-patches/README.md`](../kernel-patches/README.md) §Caution).

## Testing

Verified end-to-end on Ubuntu 24.04 (`6.8.0-151-generic`) and 26.04
(`7.0.0-44-generic`) VMs with a passed-through Radeon Pro V620
(Navi 21, `1002:73a1`): clean cold boot, VBIOS fetched from ROM BAR,
dmesg prints `powerfix: allowing PPT limit down to 100 W`, and hwmon
reports `power1_cap_min=100000000` with `power1_cap` writable down to
100 W. Two practical gotchas found while testing, both handled now:

- On some releases `drm_exec`/`gpu_sched`/`drm_buddy` live in a version-pinned
  `linux-modules-extra-<version>` package; without it the module builds fine but
  fails to load with `Unknown symbol drm_exec...`. There is no cross-series
  metapackage for it, so postinst verifies the dependency chain with
  `modprobe --show-depends amdgpu` and prints the exact install command when broken.
- `linux-firmware` carries the `sienna_cichlid_*.bin` microcode; without it GPU init fails
  with `Direct firmware load ... failed with error -2` (looks like a VBIOS problem but isn't —
  the VBIOS fetch succeeds). Minimal cloud images may omit it; it is a package dependency.
- The `linux-headers-generic` metapackage pins the *latest* headers; if
  the running kernel is older, postinst prints the exact
  `apt install linux-headers-<version> && dkms autoinstall` command to
  run. (Use `-d` at build time to add HWE header packages when
  targeting HWE kernels.)

Earlier synthetic checks (containers, fake kernel dirs): patch hunks
land on trees carrying the correct context bytes; maintainer scripts
exit 0 with dkms absent; series pinning regexes match only their
series.
