# Alonix Fast Developer & Release Workflow

Your Dusky laptop hosts your editor, Git checkout (`/home/akarsh/Projects/Alonix`), and KVM lab. Never mutate your host `/etc` or `alonix-lab-parity` during routine iteration.

## Common Developer Commands

- **Fast incremental build + publish to `dev` channel (cached Cargo targets):**
  ```bash
  ./packages/alonix-dev.sh build 0.5.1 1
  ```
- **Clean isolated build (no host target cache):**
  ```bash
  ./packages/alonix-dev.sh clean-build 0.5.1 1
  ```
- **Deploy `dev` channel to a disposable VM and reload session:**
  ```bash
  ./packages/alonix-dev.sh deploy <vm-domain>
  ```
- **Promote exact tested artifacts without rebuilding:**
  ```bash
  ./packages/publish-repo.sh promote dev candidate
  ./packages/publish-repo.sh promote candidate stable
  ```
- **Generate a redacted support report:**
  ```bash
  alonix support-report
  ```
