# Alonix GPU & Windows VM Integration

Derived from Akarsh's `windows-in-dusky` and `dusky-gpu`.

## 3-Layer Architecture

1. **Portable feature logic:** State transitions, pre-flight checks (mounted Windows volumes, active RTX holders, Looking Glass viewer fallback to SPICE console), and recovery choices.
2. **Capability & hardware adapters:** Libvirt domain discovery, IOMMU/PCI function probing, render node enumeration, and driver binding (`nvidia` vs `vfio-pci`).
3. **Local bindings:** Machine-specific PCI addresses, GPT partition UUIDs, `maxphysaddr` / VMX settings, and udev/TLP bridge rules stay in local host config and are never bundled into public defaults.

## Reference Hardware (Dell Precision 7770)

- Intel integrated graphics + NVIDIA RTX A3000 12 GB
- Verified path: clean shutdown and managed cold assignment (live GPU transfer is unreliable)
- Guest CPU config: `host-passthrough` with VMX disabled and `<maxphysaddr mode='passthrough' limit='39'/>`
