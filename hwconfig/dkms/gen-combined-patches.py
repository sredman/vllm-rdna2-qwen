#!/usr/bin/env python3
"""Generate the per-kernel-series combined patches consumed by build-dkms-deb.sh -p.

Two changes are applied to each series' vendored drm tree (see ../kernel-patches/
for the logical originals):
  1. OverDrive capability flags flipped for V620 (1002:73a1) / W6800 (1002:73a3),
     inside sienna_cichlid_powerspace_init after the od_settings assignment.
  2. Powercap floor override (allow PPT down to driver_data watts per PCI ID),
     as a pci_device_id table + helper function at FILE SCOPE immediately before
     sienna_cichlid_get_power_limit(), called from its min_power_limit arm.

The W6800 SE0-enable fix lives in ../kernel-patches/w6800-enable-se0-sa-unit.patch
and is layered on separately with build-dkms-deb.sh -e; it is deliberately not
part of the combined patch.

For a tree matching the canonical patches' context (6.8/noble) the canonical
patches simply concatenate. For drifted series (7.0.0/resolute) the hunks'
context no longer matches, so the edits are re-anchored here and the patch is
produced with diff(1); every insertion point is asserted unique, so the output
is deterministic and fails loudly if an upstream change moves the anchors.

Usage: gen-combined-patches.py <drm-tree-dir> ...   (each dir must contain
drivers/gpu/drm/amd/pm/swsmu/smu11/sienna_cichlid_ppt.c; writes
<tree>.combined.patch alongside, and dry-run-checks it against a fresh copy)
"""
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent  # hwconfig/
FNAME = "drivers/gpu/drm/amd/pm/swsmu/smu11/sienna_cichlid_ppt.c"

ODCAP_BLOCK = """
\t/*
\t * Radeon Pro V620 (1002:73a1) and W6800 (1002:73a3): OverDrive table is
\t * populated but all capability flags ship zeroed, so OD editing is
\t * never exposed. Flip the four caps the table supports. Gated on
\t * device id.
\t */
\tif (smu->adev->pdev->device == 0x73a1 ||
\t    smu->adev->pdev->device == 0x73a3) {
\t\tpowerplay_table->overdrive_table.cap[SMU_11_0_7_ODCAP_GFXCLK_LIMITS] = 1;
\t\tpowerplay_table->overdrive_table.cap[SMU_11_0_7_ODCAP_GFXCLK_CURVE]  = 1;
\t\tpowerplay_table->overdrive_table.cap[SMU_11_0_7_ODCAP_UCLK_LIMITS]   = 1;
\t\tpowerplay_table->overdrive_table.cap[SMU_11_0_7_ODCAP_POWER_LIMIT]   = 1;
\t}
"""

PC_BLOCK = """
/*
 * Powercap floor override.
 *
 * Some boards declare an OverDrive "power percentage" lower bound that keeps
 * the minimum PPT limit far above what the board can actually run at, so
 * userspace cannot cap them down.  Entries here lower that floor; driver_data
 * carries the desired floor in whole watts.
 *
 * Matching is on PCI IDs only, so it is machine-independent.  Use
 * PCI_ANY_ID for the subsystem IDs to match every AIB partner board built
 * around a given ASIC.
 */
static const struct pci_device_id sienna_cichlid_min_powercap_overrides[] = {
\t/* Radeon PRO V620 (default 250 W) */
\t{ PCI_DEVICE_SUB(0x1002, 0x73a1, PCI_ANY_ID, PCI_ANY_ID),
\t  .driver_data = 20 },
\t/* Radeon PRO W6800 (default 250 W) */
\t{ PCI_DEVICE_SUB(0x1002, 0x73a3, PCI_ANY_ID, PCI_ANY_ID),
\t  .driver_data = 20 },
\t/* Navi 22: RX 6700 / 6700 XT / 6750 XT, any board (default 186 W) */
\t{ PCI_DEVICE_SUB(0x1002, 0x73df, PCI_ANY_ID, PCI_ANY_ID),
\t  .driver_data = 20 },
\t{ }
};

static void sienna_cichlid_min_powercap_fix(struct smu_context *smu,
\t\t\t\t\t     uint32_t *min_power_limit)
{
\tconst struct pci_device_id *id;
\tuint32_t floor;

\tid = pci_match_id(sienna_cichlid_min_powercap_overrides,
\t\t      smu->adev->pdev);
\tif (!id)
\t\treturn;

\t/* *min_power_limit is in WATTS here; hwmon scales to uW for sysfs. */
\tfloor = (uint32_t)id->driver_data;
\tif (*min_power_limit > floor) {
\t\t*min_power_limit = floor;
\t\tdev_notice(smu->adev->dev,
\t\t\t   "powerfix: allowing PPT limit down to %u W on %s\\n",
\t\t\t   floor, dev_name(smu->adev->dev));
\t}
}

"""


def once(data, needle, label):
    n = data.count(needle)
    if n != 1:
        raise SystemExit(f"anchor '{label}' occurs {n} times (expected 1) — tree drifted, update the generator")
    return needle


def port(path: Path) -> None:
    src = path / FNAME
    data = src.read_text()

    anchor_a = "\tsmu->od_settings = &powerplay_table->overdrive_table;\n"
    data = data.replace(once(data, anchor_a, "od_settings"), anchor_a + ODCAP_BLOCK, 1)

    anchor_b = "static int sienna_cichlid_get_power_limit"
    data = data.replace(once(data, anchor_b, "get_power_limit"), PC_BLOCK + anchor_b, 1)

    for indent in ("\t\t", "\t"):  # resolute indents the /= line one deeper than noble
        call_site = f"{indent}*min_power_limit /= 100;"
        tail = "\n\t}\n\treturn 0;"
        anchor_c = call_site + tail
        if anchor_c in data:
            break
    else:
        raise SystemExit("call-site anchor not found — tree drifted, update the generator")
    call = "\n" + "\t" * len(indent) + "sienna_cichlid_min_powercap_fix(smu, min_power_limit);"
    data = data.replace(anchor_c, call_site + call + tail, 1)

    if data.count("{") - data.count("}") != 0:
        raise SystemExit("brace imbalance after patching — aborting")
    src.write_text(data)


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    for arg in sys.argv[1:]:
        tree = Path(arg).resolve()
        if not (tree / FNAME).is_file():
            raise SystemExit(f"{tree}: not a kernel drm tree ({FNAME} missing)")
        mod = Path(str(tree) + ".mod")             # scratch copy for porting
        out = Path(str(tree) + ".combined.patch")  # generated -p input
        a, b = Path(str(tree) + "-a"), Path(str(tree) + "-b")
        vf = Path(str(tree) + "-vf")               # pristine copy for dry-run check
        subprocess.run(["rm", "-rf", str(mod), str(a), str(b), str(vf)], check=True)
        try:
            subprocess.run(["cp", "-a", str(tree), str(mod)], check=True)
            port(mod)
            subprocess.run(f"mkdir -p {a.name} && cp -a {tree.name}/drivers {a.name}/", shell=True,
                           cwd=tree.parent, check=True)
            subprocess.run(f"mkdir -p {b.name} && cp -a {mod.name}/drivers {b.name}/", shell=True,
                           cwd=tree.parent, check=True)
            diff = subprocess.run(f"diff -ru {a.name} {b.name}", cwd=tree.parent, shell=True,
                                  capture_output=True, text=True)
            if diff.returncode != 1:
                raise SystemExit(f"diff produced no changes for {tree}")
            out.write_text(diff.stdout)

            subprocess.run(f"mkdir -p {vf.name} && cp -a {tree.name}/drivers {vf.name}/",
                           shell=True, cwd=tree.parent, check=True)
            chk = subprocess.run(f"patch -p1 --dry-run --no-backup-if-mismatch < '{out}'",
                                 cwd=vf, shell=True, capture_output=True, text=True)
            if chk.returncode != 0:
                raise SystemExit(f"dry-run failed for {out}:\n{chk.stdout}{chk.stderr}")
        finally:
            subprocess.run(["rm", "-rf", str(mod), str(a), str(b), str(vf)], check=False)
        print(f"{out}: generated and verified")


if __name__ == "__main__":
    main()
