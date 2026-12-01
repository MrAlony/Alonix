# Alonix Cooling & Thermal Adapter

Derived from Akarsh's `dusky-cooling` integration.

## Architecture (3 Layers)

1. **Portable feature logic:** Discovers available firmware thermal profiles (`/sys/firmware/acpi/platform_profile*`), TLP state, and hwmon temperature sensors. Distinguishes unavailable sensors from `0°C`.
2. **Hardware adapter:** Reads/writes supported firmware profiles and verifies readback on every active policy. Falls back to read-only telemetry when write control is unavailable (e.g., inside a VM or unsupported firmware).
3. **Local bindings:** Machine-specific quirks (such as Dell Precision 7770 firmware profile behavior) stay in local host configuration.
