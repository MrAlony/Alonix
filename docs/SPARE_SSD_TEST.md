# Spare-SSD Physical Test Procedure (Non-Destructive)

Use this procedure when testing Alonix on a second physical laptop or spare external/internal SSD without touching your working installation.

1. **Identify the target disk and verify it is NOT your primary drive:**
   ```bash
   lsblk -o NAME,SIZE,MODEL,SERIAL,FSTYPE,MOUNTPOINT,PARTUUID
   ```
   Confirm the target disk has no mounted host partitions and does not hold your primary EFI or Windows partitions.

2. **Preview the staged installer plan (`--dry-run`):**
   ```bash
   sudo /usr/bin/alonix-install --disk /dev/sdX --repo-url <URL> --dry-run
   ```

3. **Run the staged installer:**
   ```bash
   sudo /usr/bin/alonix-install --disk /dev/sdX --repo-url <URL> --state-file /var/tmp/alonix-ssd-state.json
   ```
   If a network/package stage fails, fix the input and resume without re-partitioning:
   ```bash
   sudo /usr/bin/alonix-install --disk /dev/sdX --repo-url <URL> --state-file /var/tmp/alonix-ssd-state.json --resume
   ```

4. **Boot via firmware one-time boot menu** (F12 on Dell) so existing NVRAM boot order stays intact.

5. **Capture a sanitized report if hardware differs:**
   ```bash
   alonix support-report
   ```
