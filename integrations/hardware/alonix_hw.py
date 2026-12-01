#!/usr/bin/env python3
"""
Alonix hardware discovery, capability detection, and resilient Rofi menu helpers.
Supports virtual, single-GPU, integrated, discrete, and hybrid systems without
hardcoded PCI addresses or machine-specific identifiers.
"""

from dataclasses import dataclass, field
import os
from pathlib import Path
import shutil
import subprocess
import sys

VENDOR_NAMES = {
    "0x8086": "Intel",
    "0x1002": "AMD",
    "0x10de": "NVIDIA",
    "0x1af4": "Virtio",
    "0x1234": "QEMU/Bochs",
    "0x15ad": "VMware",
    "0x1b36": "RedHat/QXL",
}

VIRTUAL_VENDORS = {"0x1af4", "0x1234", "0x15ad", "0x1b36"}
VIRTUAL_DRIVERS = {"virtio-pci", "virtio_gpu", "qxl", "bochs-drm", "vmwgfx", "simpledrm"}


def _read(path: Path, default: str = "") -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return default


def _read_int(path: Path) -> int | None:
    raw = _read(path)
    if not raw:
        return None
    try:
        return int(raw)
    except ValueError:
        return None


@dataclass
class GpuDevice:
    pci_addr: str
    vendor_id: str
    vendor_name: str
    device_id: str
    pci_class: str
    driver: str
    role: str  # "virtual", "integrated", "discrete"
    card_name: str = ""
    render_node: str = ""
    connectors: list[str] = field(default_factory=list)
    boot_vga: bool = False
    runtime_status: str = "unknown"

    @property
    def label(self) -> str:
        drv = self.driver or "unbound"
        if self.role == "virtual":
            return f"Virtual Display ({self.vendor_name} · {drv})"
        kind = "Integrated" if self.role == "integrated" else "Discrete"
        return f"{self.vendor_name} {kind} GPU ({drv} @ {self.pci_addr})"


@dataclass
class GpuInventory:
    gpus: list[GpuDevice]
    can_offload: bool
    can_passthrough: bool
    primary: GpuDevice | None
    discrete: GpuDevice | None
    reason: str


def discover_gpus(
    sysfs_root: Path = Path("/sys"),
    dev_root: Path = Path("/dev"),
) -> GpuInventory:
    drm_root = sysfs_root / "class/drm"
    pci_root = sysfs_root / "bus/pci/devices"

    # Map PCI address -> DRM card / render / connectors
    drm_by_pci: dict[str, dict] = {}
    if drm_root.exists():
        for entry in sorted(drm_root.iterdir()):
            name = entry.name
            if "-" in name:
                # Connector like card1-Virtual-1
                card_part, conn_name = name.split("-", 1)
                status = _read(entry / "status")
                if status == "connected":
                    card_dev = drm_root / card_part / "device"
                    if card_dev.exists():
                        pci_addr = card_dev.resolve().name
                        drm_by_pci.setdefault(pci_addr, {"connectors": []})
                        drm_by_pci[pci_addr]["connectors"].append(conn_name)
                continue

            dev_link = entry / "device"
            if not dev_link.exists():
                continue
            pci_addr = dev_link.resolve().name
            info = drm_by_pci.setdefault(pci_addr, {"connectors": []})
            if name.startswith("card") and not info.get("card_name"):
                info["card_name"] = name
            elif name.startswith("renderD") and not info.get("render_node"):
                cand = dev_root / "dri" / name
                info["render_node"] = str(cand)

    gpus: list[GpuDevice] = []
    if pci_root.exists():
        for dev in sorted(pci_root.iterdir()):
            pci_class = _read(dev / "class").lower()
            # Display controller PCI base class is 0x03 (VGA 0x0300, 3D 0x0302, Display 0x0380)
            if not pci_class.startswith("0x03"):
                continue
            pci_addr = dev.name
            vendor_id = _read(dev / "vendor").lower()
            device_id = _read(dev / "device").lower()
            driver = ""
            drv_link = dev / "driver"
            if drv_link.exists():
                driver = drv_link.resolve().name
            boot_vga = _read(dev / "boot_vga") == "1"
            # Safe read: reading power/runtime_status does NOT wake a D3cold GPU
            runtime_status = _read(dev / "power/runtime_status", "unknown")

            drm_info = drm_by_pci.get(pci_addr, {})
            if vendor_id in VIRTUAL_VENDORS or driver in VIRTUAL_DRIVERS:
                role = "virtual"
            elif pci_class.startswith("0x0302"):
                role = "discrete"
            elif vendor_id == "0x10de":
                role = "discrete"
            elif vendor_id == "0x8086" and driver in ("i915", "xe", ""):
                role = "integrated"
            elif boot_vga:
                role = "integrated"
            else:
                role = "discrete"

            gpus.append(
                GpuDevice(
                    pci_addr=pci_addr,
                    vendor_id=vendor_id,
                    vendor_name=VENDOR_NAMES.get(vendor_id, vendor_id or "Unknown"),
                    device_id=device_id,
                    pci_class=pci_class,
                    driver=driver,
                    role=role,
                    card_name=drm_info.get("card_name", ""),
                    render_node=drm_info.get("render_node", ""),
                    connectors=drm_info.get("connectors", []),
                    boot_vga=boot_vga,
                    runtime_status=runtime_status,
                )
            )

    primary = next((g for g in gpus if g.role in ("integrated", "virtual")), None)
    if primary is None and gpus:
        primary = gpus[0]
    discrete = next((g for g in gpus if g.role == "discrete" and g is not primary), None)

    iommu_active = (sysfs_root / "kernel/iommu_groups").exists() and any(
        (sysfs_root / "kernel/iommu_groups").iterdir()
    )
    can_offload = bool(primary and discrete and discrete.driver not in ("", "vfio-pci"))
    can_passthrough = bool(discrete and iommu_active)

    if not gpus:
        reason = "No PCI display devices detected (software rendering)."
    elif len(gpus) == 1 and gpus[0].role == "virtual":
        reason = "Virtual display adapter detected; discrete offload and passthrough are unavailable."
    elif len(gpus) == 1:
        reason = f"Single {gpus[0].role} GPU system ({gpus[0].label})."
    elif discrete and discrete.driver == "vfio-pci":
        reason = f"Discrete GPU {discrete.pci_addr} is currently bound to vfio-pci."
    else:
        reason = f"Hybrid graphics detected: {primary.label if primary else 'none'} + {discrete.label if discrete else 'none'}."

    return GpuInventory(
        gpus=gpus,
        can_offload=can_offload,
        can_passthrough=can_passthrough,
        primary=primary,
        discrete=discrete,
        reason=reason,
    )


@dataclass
class HwmonSensor:
    provider: str
    label: str
    kind: str  # "temp" or "fan"
    value_str: str


@dataclass
class CoolingInventory:
    sensors: list[HwmonSensor]
    platform_profile: str
    platform_choices: list[str]
    epp_current: str
    epp_choices: list[str]
    boost_state: str  # "enabled", "disabled", or "unavailable"
    power_service: str
    is_dell: bool
    has_any_sensors: bool


def discover_cooling(
    sysfs_root: Path = Path("/sys"),
    has_tlp: bool | None = None,
) -> CoolingInventory:
    sensors: list[HwmonSensor] = []
    hwmon_root = sysfs_root / "class/hwmon"
    is_dell = "dell" in _read(sysfs_root / "class/dmi/id/sys_vendor").lower()

    if hwmon_root.exists():
        for h in sorted(hwmon_root.iterdir()):
            provider = _read(h / "name", h.name)
            if provider == "dell_smm":
                is_dell = True
            for temp in sorted(h.glob("temp*_input")):
                prefix = temp.name[:-6]
                val = _read_int(temp)
                if val is None:
                    continue
                lbl = _read(h / f"{prefix}_label", f"{provider} {prefix}")
                sensors.append(HwmonSensor(provider, lbl, "temp", f"{val / 1000:.1f}°C"))
            for fan in sorted(h.glob("fan*_input")):
                prefix = fan.name[:-6]
                val = _read_int(fan)
                if val is None:
                    continue
                lbl = _read(h / f"{prefix}_label", f"{provider} {prefix}")
                sensors.append(HwmonSensor(provider, lbl, "fan", f"{val} RPM"))

    pp_current = _read(sysfs_root / "firmware/acpi/platform_profile", "")
    pp_choices = _read(sysfs_root / "firmware/acpi/platform_profile_choices", "").split()

    epp_policies = sorted((sysfs_root / "devices/system/cpu/cpufreq").glob("policy*/energy_performance_preference"))
    epp_current = _read(epp_policies[0], "") if epp_policies else ""
    epp_avail: list[str] = []
    if epp_policies:
        epp_avail = _read(epp_policies[0].with_name("energy_performance_available_preferences")).split()

    no_turbo = _read(sysfs_root / "devices/system/cpu/intel_pstate/no_turbo")
    amd_boost = _read(sysfs_root / "devices/system/cpu/cpufreq/boost")
    if no_turbo in ("0", "1"):
        boost_state = "enabled" if no_turbo == "0" else "disabled"
    elif amd_boost in ("0", "1"):
        boost_state = "enabled" if amd_boost == "1" else "disabled"
    else:
        boost_state = "unavailable"

    if has_tlp is None:
        has_tlp = shutil.which("tlp") is not None
    power_service = "tlp" if has_tlp else "none"

    return CoolingInventory(
        sensors=sensors,
        platform_profile=pp_current,
        platform_choices=pp_choices,
        epp_current=epp_current,
        epp_choices=epp_avail,
        boost_state=boost_state,
        power_service=power_service,
        is_dell=is_dell,
        has_any_sensors=bool(sensors),
    )


@dataclass
class VirtState:
    status: str  # "missing_tools", "service_stopped", "permission_denied", "no_configured_guest", "guest_stopped", "guest_running"
    detail: str
    domains: list[str] = field(default_factory=list)
    configured_domain: str = ""


def discover_virtualization(config_paths: list[Path] | None = None) -> VirtState:
    if shutil.which("virsh") is None:
        return VirtState(
            status="missing_tools",
            detail="libvirt / virsh is not installed on this system.",
        )

    probe = subprocess.run(
        ["virsh", "-c", "qemu:///system", "list", "--all", "--name"],
        capture_output=True, text=True, timeout=5,
    )
    if probe.returncode != 0:
        err = (probe.stderr or "").strip()
        lower = err.lower()
        if "permission denied" in lower or "polkit" in lower or "authentication" in lower:
            return VirtState(status="permission_denied", detail=err or "Libvirt permission denied.")
        return VirtState(status="service_stopped", detail=err or "Libvirt daemon is not reachable.")

    domains = [d.strip() for d in probe.stdout.splitlines() if d.strip()]
    if config_paths is None:
        config_paths = [
            Path.home() / ".config/alonix/windows-vm.toml",
            Path("/etc/alonix/windows-vm.toml"),
        ]
    configured = ""
    for cp in config_paths:
        if cp.is_file():
            for line in _read(cp).splitlines():
                if line.strip().startswith("domain"):
                    _, _, val = line.partition("=")
                    configured = val.strip().strip('"').strip("'")
                    break
        if configured:
            break

    if not configured or configured not in domains:
        return VirtState(
            status="no_configured_guest",
            detail="No Windows VM is configured yet." if not domains else f"Found libvirt domains: {', '.join(domains)}.",
            domains=domains,
            configured_domain=configured,
        )

    state_res = subprocess.run(
        ["virsh", "-c", "qemu:///system", "domstate", configured],
        capture_output=True, text=True, timeout=5,
    )
    dom_state = (state_res.stdout or "").strip().lower()
    if "running" in dom_state:
        return VirtState(
            status="guest_running",
            detail=f"{configured} is running.",
            domains=domains,
            configured_domain=configured,
        )
    return VirtState(
        status="guest_stopped",
        detail=f"{configured} is {dom_state or 'shut off'}.",
        domains=domains,
        configured_domain=configured,
    )


@dataclass
class MenuResult:
    status: str  # "selected", "cancelled", "error"
    index: int | None = None
    error: str = ""


def rofi_select(prompt: str, message: str, rows: list[str], *, width: int = 580, max_lines: int = 12) -> MenuResult:
    """
    Runs Rofi and distinguishes Escape cancellation (returncode 1 with empty stderr)
    from Rofi execution/display/theme errors.
    """
    if shutil.which("rofi") is None:
        return MenuResult(status="error", error="rofi is not installed.")
    if not (os.environ.get("WAYLAND_DISPLAY") or os.environ.get("DISPLAY")):
        return MenuResult(status="error", error="No graphical display (WAYLAND_DISPLAY/DISPLAY unset).")

    lines = max(1, min(len(rows), max_lines))
    theme_str = (
        f"window {{ width: {width}px; }} "
        f"listview {{ lines: {lines}; fixed-height: false; dynamic: true; }} "
        "element-text { vertical-align: 0.5; }"
    )
    proc = subprocess.run(
        ["rofi", "-dmenu", "-i", "-markup-rows", "-format", "i", "-p", prompt, "-mesg", message, "-theme-str", theme_str],
        input="\n".join(rows),
        capture_output=True,
        text=True,
        errors="replace",
    )
    if proc.returncode == 0:
        try:
            return MenuResult(status="selected", index=int(proc.stdout.strip()))
        except ValueError:
            return MenuResult(status="error", error=f"Unexpected rofi output: {proc.stdout!r}")
    if proc.returncode == 1 and not proc.stderr.strip():
        return MenuResult(status="cancelled")
    return MenuResult(
        status="error",
        error=proc.stderr.strip() or f"rofi exited with status {proc.returncode}",
    )
