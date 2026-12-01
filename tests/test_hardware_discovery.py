#!/usr/bin/env python3
"""Fixture-based tests for Alonix hardware discovery & capability detection."""
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integrations/hardware"))
import alonix_hw


def mk_pci(sysfs: Path, addr: str, cls: str, vendor: str, device: str, driver: str = "", boot_vga: bool = False, runtime: str = "active"):
    dev = sysfs / "bus/pci/devices" / addr
    dev.mkdir(parents=True, exist_ok=True)
    (dev / "class").write_text(cls + "\n")
    (dev / "vendor").write_text(vendor + "\n")
    (dev / "device").write_text(device + "\n")
    if boot_vga:
        (dev / "boot_vga").write_text("1\n")
    (dev / "power").mkdir(exist_ok=True)
    (dev / "power/runtime_status").write_text(runtime + "\n")
    if driver:
        drv_dir = sysfs / "bus/pci/drivers" / driver
        drv_dir.mkdir(parents=True, exist_ok=True)
        (dev / "driver").symlink_to(drv_dir)
    return dev


def mk_drm(sysfs: Path, pci_dev: Path, card: str, render: str, connectors: list[str]):
    drm = sysfs / "class/drm"
    drm.mkdir(parents=True, exist_ok=True)
    c = drm / card
    c.mkdir(parents=True, exist_ok=True)
    (c / "device").symlink_to(pci_dev)
    r = drm / render
    r.mkdir(parents=True, exist_ok=True)
    (r / "device").symlink_to(pci_dev)
    for conn in connectors:
        cd = drm / f"{card}-{conn}"
        cd.mkdir(parents=True, exist_ok=True)
        (cd / "status").write_text("connected\n")


class HardwareDiscoveryTests(unittest.TestCase):
    def test_vm_with_ethernet_at_01_00_0_not_called_rtx(self):
        with tempfile.TemporaryDirectory() as tmp:
            sysfs = Path(tmp) / "sys"
            vga = mk_pci(sysfs, "0000:00:01.0", "0x030000", "0x1af4", "0x1050", "virtio-pci", boot_vga=True)
            mk_drm(sysfs, vga, "card1", "renderD128", ["Virtual-1"])
            # Ethernet at 0000:01:00.0 must NEVER be classified as a GPU
            mk_pci(sysfs, "0000:01:00.0", "0x020000", "0x1af4", "0x1041", "virtio-pci")

            inv = alonix_hw.discover_gpus(sysfs_root=sysfs)
            self.assertEqual(len(inv.gpus), 1)
            self.assertEqual(inv.gpus[0].pci_addr, "0000:00:01.0")
            self.assertEqual(inv.gpus[0].role, "virtual")
            self.assertFalse(inv.can_offload)
            self.assertFalse(inv.can_passthrough)

            cool = alonix_hw.discover_cooling(sysfs_root=sysfs, has_tlp=False)
            self.assertFalse(cool.has_any_sensors)
            self.assertFalse(cool.is_dell)

    def test_intel_only_and_amd_only_and_nvidia_only(self):
        for vendor, drv, expected_role in [
            ("0x8086", "i915", "integrated"),
            ("0x1002", "amdgpu", "integrated"),
            ("0x10de", "nvidia", "discrete"),
        ]:
            with tempfile.TemporaryDirectory() as tmp:
                sysfs = Path(tmp) / "sys"
                dev = mk_pci(sysfs, "0000:00:02.0", "0x030000", vendor, "0x1234", drv, boot_vga=True)
                mk_drm(sysfs, dev, "card0", "renderD128", ["eDP-1"])
                inv = alonix_hw.discover_gpus(sysfs_root=sysfs)
                self.assertEqual(len(inv.gpus), 1)
                self.assertEqual(inv.gpus[0].role, expected_role)
                self.assertFalse(inv.can_offload)

    def test_hybrid_changed_pci_address_and_d3cold(self):
        with tempfile.TemporaryDirectory() as tmp:
            sysfs = Path(tmp) / "sys"
            igpu = mk_pci(sysfs, "0000:00:02.0", "0x030000", "0x8086", "0x4688", "i915", boot_vga=True)
            mk_drm(sysfs, igpu, "card0", "renderD128", ["eDP-1"])
            dgpu = mk_pci(sysfs, "0000:03:00.0", "0x030200", "0x10de", "0x25ba", "nvidia", runtime="suspended")
            mk_drm(sysfs, dgpu, "card1", "renderD129", [])
            (sysfs / "kernel/iommu_groups/12").mkdir(parents=True)

            inv = alonix_hw.discover_gpus(sysfs_root=sysfs)
            self.assertEqual(len(inv.gpus), 2)
            self.assertTrue(inv.can_offload)
            self.assertTrue(inv.can_passthrough)
            self.assertEqual(inv.discrete.pci_addr, "0000:03:00.0")
            self.assertEqual(inv.discrete.runtime_status, "suspended")


if __name__ == "__main__":
    unittest.main()
