# DKMS package: patched amdgpu (20 W power-cap floor, W6800 SE0)

[`../kernel-patches/`](../kernel-patches/) patches the kernel *image*, which means building a whole
Ubuntu kernel. For a single machine that is overkill: `build-dkms-deb.sh` packages the same tweaks —
the power-cap floor override (`amdgpu-powercap-min-20W-v620+w6800+navi22.patch`) and the W6800 SE0 fix
(`w6800-enable-se0-sa-unit.patch`) — as a `.deb` whose payload is a **DKMS** module tree. On the target
machine DKMS builds just `amdgpu.ko` against the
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

Use the matching repo per release (`noble`, `resolute` for 26.04, and their `hwe-*` variants). List
the available uploads with
`git ls-remote --tags <repo> | grep -oE 'Ubuntu-<abi>-[0-9]+\.[0-9]+$' | sort -V`; there is not a tag
for every published upload, so pick the newest tag that is not newer than the kernel you run. Extract
just what is vendored:

```bash
git init -q /tmp/k && git -C /tmp/k remote add origin https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/resolute
git -C /tmp/k fetch --depth 1 origin refs/tags/Ubuntu-7.0.0-51.51:refs/tags/t
mkdir -p vendor/kernel-src/resolute-7.0.0 && git -C /tmp/k archive t drivers/gpu/drm | tar -x -C vendor/kernel-src/resolute-7.0.0
```

Working copies live in `vendor/kernel-src/<release>-<abi>/` (gitignored, several hundred MB each,
regenerable at any time). Current pair: `noble-6.8.0` at `Ubuntu-6.8.0-163.163`, `resolute-7.0.0` at
`Ubuntu-7.0.0-51.51`.

## Building the deb

Combined patches (powercap floor + OverDrive caps) are generated per series rather than maintained by
hand, because the canonical hunks no longer apply verbatim to drifted series; the SE0 patch rides along
via `-e`:

```bash
python3 gen-combined-patches.py ../../vendor/kernel-src/noble-6.8.0 ../../vendor/kernel-src/resolute-7.0.0
./build-dkms-deb.sh \
  -s ../../vendor/kernel-src/noble-6.8.0    -l hwe-2404 -a 6.8.0 -p ../../vendor/kernel-src/noble-6.8.0.combined.patch \
  -s ../../vendor/kernel-src/resolute-7.0.0 -l ga-2604  -a 7.0.0 -p ../../vendor/kernel-src/resolute-7.0.0.combined.patch \
  -e ../../hwconfig/kernel-patches/w6800-enable-se0-sa-unit.patch \
  -v "1.0~$(date +%Y%m%d)" -o ../../dist/debs
# -> dist/debs/amdgpu-powerfix-w6800_<version>_all.deb
```

The generator asserts every insertion point is unique, checks brace balance, and dry-run verifies the
patch against a pristine copy, so upstream drift fails loudly instead of shipping a broken deb.

- `-a` (the kernel version prefix `uname -r` starts with) is derived from the tree's debian changelog
  or `Makefile` when omitted; pass it explicitly if unsure.
- The build **fails loudly** if the patch does not apply cleanly to a tree. Fix the hunks against
  that tree and pass the updated patch with `-p`; do not paper over rejects with fuzz.
- The generated combined patches already flip the OverDrive capability flags for both the V620 and the
  W6800 (both ship them zeroed despite a populated table). `-e <file>` layers an additional patch on
  top, applied to every sourced tree after the combined one — that is how the W6800 SE0 fix gets in;
  repeat `-e` for more.

## Installing on the target

```bash
sudo apt install ./amdgpu-powerfix-w6800_*_all.deb
sudo dkms status                      # amdgpu-powerfix-...: added/built/installed
sudo update-initramfs -u -k all       # (postinst runs this; rerun if it warned)
reboot
sudo dmesg | grep powerfix            # one line per matched card
cat /sys/bus/pci/devices/<gpu>/hwmon/*/power1_max          # writable down to 20000000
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
dmesg prints `powerfix: allowing PPT limit down to 20 W`, and hwmon
reports `power1_cap_min=20000000` with `power1_cap` writable down to
20 W. Two practical gotchas found while testing, both handled now:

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
