# Alonix implementation and acceptance plan

**Owner:** Akarsh  
**Working project name:** Alonix  
**Planning baseline:** 1 December 2026  
**Project root:** `/home/akarsh/Projects/Alonix`  
**Intended reader:** The implementation AI responsible for building, operating, testing, and preparing Alonix for other people to use.

## 1. Mandate and first working milestone

Build an independently released, Arch-based desktop derived from Dusky. Akarsh controls Alonix defaults, branding, integrations, update timing, and releases. Dusky remains a credited upstream from which the maintainer can select improvements. Users receive the Alonix desktop from Alonix, ordinary Arch packages from Arch, and optional third-party software from its declared source. Make these sources visible in the update experience.

When asked to execute this plan, own the implementation end to end. Create the test infrastructure, install Linux inside the guests, operate their desktops, reproduce failures, fix them, and rerun the affected scenarios. Do the typing, package installation, login, graphical testing, and recovery yourself. Give Akarsh results and decisions that actually require the owner. Keep a short record of shipped work, commands or repeatable test entry points, observations, and open limitations. This document is a specification. The presence of a feature or test here makes no claim that it already exists.

**First demonstration:** Install release A in a fresh VM. As an ordinary user, change a Kitty theme and a Hyprland keybind, commit both to private profile history, export just the theme, and apply it to a second clean profile. Review and import one real Dusky improvement. Publish a signed release B to the lab repository, upgrade both profiles through the normal update UI, verify the improvement, and verify their individual settings. Remove the shared theme, restore an earlier private setting, reboot, and show the resulting desktops. Run install, update, and recovery with direct Dusky downloads unavailable. This milestone exercises the entire product model before touching Akarsh’s daily desktop.

## 2. Starting evidence and source of truth

Re-inventory the system at execution time. These observations describe the planning baseline.

| Evidence | Why it matters |
|---|---|
| `~/dusky` was a shallow bare repository with its work tree in the home directory. Installed revision was `0bb01a8091c8bc68cb429038f20f4d76919d9e61`. The upstream main revision observed during research was `a1c03f10d35da2f48f5d3a3d1eccff870213d6ae`. | Record both revisions separately. Start development from reviewed source in a separate full-history checkout. The installed files include user changes. |
| Dusky’s default update profile specifies its GitHub URL and main branch and can invoke elevated tasks. Its sync rules favor incoming changes on paths edited on both sides and save a displaced local version. A literal URL search found 19 installed script or documentation files. | Audit behavior beyond Git remotes, including defaults assembled in code, elevated tasks, installer downloads, assets, repair paths, and force-sync. Distinguish live endpoints from credits and documentation links. |
| Hyprland’s Lua configuration imports `edit_here` modules. Dusky’s backup manager uses `~/.git_dusky_list`, including some whole directories. | Preserve the explicit customization points. Import settings selectively, with a preview of what Git will store. |
| `/home/akarsh/Projects/archlinux-dusky` contained companion source and reference material without top-level Git metadata. Both `dusky-desktop` and `working-spotlight-dusky` contained Spotlight and Store code. | Compare the two trees to the installed executables and launch entries. Establish one maintained source using observed behavior. |
| Windows, GPU, and Cooling code includes the account path, libvirt domain, PCI addresses, partition identifiers, and Dell sensor assumptions. | Extract portable behavior and tested hardware support. Keep actual bindings local. |
| Arch’s filesystem package owns `/usr/lib/os-release`; `/etc/os-release` linked to it. Home, root, libvirt, boot, and Windows storage have separate recovery considerations. | Plan system identity and rollback deliberately. A root snapshot cannot restore this entire laptop. |

Read the installed upstream manual alongside its code. The local master guide is a useful index. Validate its performance claims on the machine and reconcile differences against the installed or pinned source. Give priority to the author’s current implementation when adapting a Dusky feature. Document deliberate Alonix divergences and the evidence behind them.

### Discover and adopt Akarsh’s existing work

Akarsh wants the tools, workflows, and improvements already built on this Dusky installation to become native Alonix features wherever they can serve Alonix users. Treat Spotlight, Store, Windows, GPU, and Cooling as the first known entries in an open inventory. The AI owns discovery, including untracked work and changes made in place. Akarsh should not have to reconstruct a list from memory.

1. **Trace the desktop people actually use.** Follow installed launcher entries, keybinds, menus, shell commands, autostart, user and system services, timers, package hooks, hardware rules, and theme generators to their active implementation. Inspect relevant project checkouts, local binaries and scripts, config overrides, and third-party app integrations. Include dormant work found in source trees and backups, marking its status separately. Use metadata and targeted configuration diffs for discovery. Keep credentials, private app content, and raw host inventories local.
2. **Establish what changed.** Compare tracked files with the pinned *installed* Dusky revision, inspect local commits and untracked additions, and check package ownership and installed-versus-source differences. Upstream changes published after installation are a separate comparison. Record the source that produces the working behavior. Where the only surviving version is installed, preserve a private copy and reconstruct its build or installation steps before replacement. Record uncertain authorship or redistribution rights for review.
3. **Create a private adoption register, one row per user-visible feature or workflow.** Record what it does, how the user invokes it, live and source paths, dependencies, provenance, host-specific values, proposed Alonix destination, and a before/after acceptance test. Keep a list of locations checked and any inaccessible or unresolved areas. Carry the register forward as new items turn up.
4. **Choose the right Alonix home.** Package broadly useful behavior as an Alonix default or optional first-party feature. Extract hardware support into an adapter and generate local bindings. Export shareable appearance choices as curated packs. Carry account preferences and private app state through My Alonix. A single customization can have several destinations: for example, ship the Store search behavior and its launcher publicly, while importing Akarsh’s personal favorites privately. Preserve unresolved items and their current entry points until there is a recorded decision.
5. **Prove native adoption.** For each public feature, install it from the Alonix package or curated pack in a fresh guest under another username, exercise the normal entry point, and verify upgrade and recovery. Demonstrate that it works without files copied from Akarsh’s home. Verify machine-dependent behavior on the appropriate hardware and record coverage. For personal items, restore them through the documented profile workflow in a suitable test environment. Compare results with the original baseline.

Before cutover, reconcile every discovered item to a tested replacement, a verified private restore, or an explicitly documented deferral with a preservation path. Report the exceptions to Akarsh. Recheck for changes made on the daily driver since the initial inventory before retiring any old entry point.

## 3. Ownership, precedence, and what Git can recover

Expose three zones to users. Give each managed file or structured key exactly one writer at a time. Show the owning zone and recovery coverage before applying changes.

| Zone | Contents and storage | Contract |
|---|---|---|
| **Alonix System** | Signed packages, executables under `/usr/bin`, versioned defaults and schemas under `/usr/share/alonix`, reviewed privileged integration under normal system paths. | A release owns these files. Let users create an override from the settings UI. Keep changes to packaged defaults reviewable through normal source contributions. |
| **My Alonix** | Explicitly selected overrides, pack selections and versions, optional host preferences, and approved third-party settings. Use a user-owned source directory with local Git history and an optional private Git remote. | Save, diff, name, restore, and sync a selection. Local history works offline and without GitHub. Explain exactly which data a checkpoint covers. Preview outgoing content before first push. |
| **App-managed** | Settings the user has not adopted, vendor state, profiles, databases, caches, credentials, and app content. | Offer capture for supported settings or the app’s documented export and recovery method. An app can remain fully functional outside Alonix management. Report the scope honestly. |

Apply **system default → enabled customization pack → personal override → explicit machine override** to supported settings. At equal precedence, show the conflicting packs and let the user resolve and persist the choice. Provide **Why this value?**, **Edit override**, **Use default**, and **Disable pack** where applicable.

Prefer native app includes. For structured settings, use an adapter that can read and change just the supported keys while preserving unfamiliar keys and concurrent app edits. Check the current value immediately before writing. If it changed since preview, regenerate the diff. Use atomic writes where supported, preserve permissions, and track the keys Alonix applied. When disabling a pack or restoring a checkpoint, show later edits that overlap and preserve unrelated changes. Give a concrete undo or repair action after partial failure.

Evaluate chezmoi in the prototype for personal files, templates, diffs, and per-machine differences. Choose one owner for each target when combining it with Alonix adapters. Store secret references through the user’s credential mechanism. Exclude tokens, browser sessions, account databases, signing keys, and machine identifiers from routine capture. Use an app-supported export for opaque formats. An explicit whole-file import should show the file and its portability implications. Git history can restore captured configuration. System recovery, app data backups, and Windows disk backups have their own coverage.

## 4. Contributions without publishing a personal environment

Implement a clean export flow. A user selects a theme or other customization from My Alonix, previews its files and dependencies, and exports it into a fresh directory with fresh history. Build the export from an allowlist. Check the exported tree for home paths, private values, device identifiers, links escaping the export, and accidental files. Offer a complete diff since automated scans cannot establish that every value is shareable.

A pack should declare a stable identifier, version, author or attribution, license, required Alonix schema or app version, settings affected, dependencies, and preview material. Track the installed revision. Preview the effects and conflicts before applying it. Offer disable, rollback, and removal. Install a pinned version of another person’s work. Updating that pack should produce its own reviewable change.

Start with validated data-only packs such as color palettes. Some app configuration directives can execute programs, including Hyprland Lua, launch bindings, plugins, and autostart entries. Parse and allowlist accepted fields for data-only imports. Route executable contributions through code review and a disposable guest, with privileges visible before enabling them. A first release can accept executable extensions through the normal software contribution process.

Support three outcomes: private preference, independently published optional pack, and reviewed Alonix default. For a public contribution, generate a clean branch or export suitable for an ordinary fork and pull request. Include a compatible license and a minimal reproducible preview. Require an explicit maintainer decision and upgrade test before promoting any preference into the defaults. Prove the split with an export test containing planted private markers in the unselected personal files and prior private history. Inspect the entire exported result and its Git history.

## 5. Source layout, maintenance, and release authority

Start with one public project source tree, one private personal-profile repository per interested user, and a maintainer-only upstream checkout. A practical initial source layout is `packages/` for Arch packaging, `desktop/` for defaults and entry points, `settings/` for the personal configuration tooling, `integrations/` for portable features and hardware adapters, `packs/` for curated examples, and `tests/` for fixtures and VM automation. Keep release manifests, provenance, supported hardware, and recovery instructions alongside the code. Never import the live home tree as the public repository’s starting commit.

**Maintainer routine**

1. Make personal changes in My Alonix. To turn one into an Alonix feature, export the useful part or implement it in a feature worktree. Test with another username and an empty profile.
2. Fetch Dusky into the separate checkout. Keep a ledger of reviewed commit ranges, components, decisions, and reasons. Track adopted, deferred, superseded, and intentionally omitted changes. Use a history-preserving import where the code remains aligned. For a port into reorganized code, record the original commit and the test that exercises the behavior.
3. Review new upstream services, remote dependencies, elevated actions, package transactions, migrations, and licenses. A scheduled comparison can prepare a report or candidate branch. Only reviewed Alonix changes reach a release.
4. Run pull-request checks without release credentials. Use temporary branches and disposable guests to try community changes. Record the exact source and build inputs for the candidate.
5. Build namespaced packages in a clean Arch chroot. Publish signed packages and a signed repository database to a testing channel. Promote the exact tested artifacts to stable. Use GitHub for source, issues, review, release notes, and provenance. Use a static HTTPS endpoint suitable for pacman package and database requests for delivery. A local HTTP repository is sufficient for the VM rehearsal.
6. Document trusted key bootstrap with an independently verifiable fingerprint, rotation, revocation, and repository recovery. Keep signing secrets out of public CI, source history, and test guests. Use a disposable lab signing identity in VM tests. Upload package files first and switch the signed database last. Verify interrupted publication and re-fetch from a fresh client.
7. Show Arch, Alonix, and opt-in third-party updates with their actual origins. Perform supported full Arch upgrades, detect package-name collisions, and test compatibility after Arch or Hyprland changes. Retain prior Alonix artifacts and migration information. A rollback involving shared libraries or package database changes needs a coherent system restore or compatible forward repair.

**Update acceptance:** test fresh install, older supported release to current, locally customized install, repeated update, interrupted migration, unavailable source, wrong signature, stale metadata, and rollback. Exercise the normal Store, desktop indicator, terminal, installer, and recovery paths. Inspect requests and run tests with Dusky operational endpoints blocked. Keep attribution links. Give recovery actions such as retry, inspect, restore, or choose a compatible alternative, with current failure details.

## 6. Hardware integration with two user experiences

**Default to automated setup whenever detection and validation are reliable.** Do as much work as possible in both paths. Use the same detector, configuration schema, renderer, verifier, and rollback logic for them. A user can review or change a detected binding later.

| Path | What Alonix does | What the user does |
|---|---|---|
| **Automatic setup for known hardware or standard interfaces** | Discover supported capabilities, match a tested adapter, resolve device paths on this machine, propose applicable defaults, prepare dependencies and integration files, apply the chosen setup and verify the outcome. Support a generic standard interface across multiple vendors when evidence permits. | Usually enable the feature and use it. Show the proposed assignment when it affects disks, host display ownership, a running guest, or other active work. |
| **Guided hardware assignment for niche or ambiguous setups** | Install and prepare all generic components, enumerate plausible resources with readable labels, explain the missing assignment, filter incompatible choices, and provide a preview. Generate the rules, services, config, and checks once the user selects their resource. | Supply the smallest missing fact, such as which of two GPUs is intended for Windows, which existing VM to use, or which supported sensor represents a device. Avoid asking for shell commands, XML, PCI syntax, or manual hook editing. |

After binding, provide **Test**, **Change assignment**, **Undo**, and relevant recovery actions. When hardware disappears or changes, retain the prior intent, re-probe, and offer reassignment. Keep optional features inactive when no supported interface exists. Expose a useful independent function, such as read-only temperature monitoring, when a write control is unavailable. A genuinely unsupported driver or firmware operation needs a documented support gap; selecting a device cannot create a capability the kernel lacks.

Keep three implementation layers:

- **Portable feature logic** manages UI, state transitions, ownership, retries, and verification. It knows what a GPU, VM, or thermal control must provide.
- **Capability and hardware adapters** discover libvirt domains, PCI functions and IOMMU groups, render devices, firmware profile choices, CPU policies, vendor sensors, and supported power controls. Use model-specific quirks only where tested. Match by stable characteristics, then resolve the live device.
- **Local bindings** specify the selected VM, disk mapping, GPU functions, app preferences and machine workarounds. Validate privileged bindings and store them in root-owned configuration. Keep raw identifiers in local diagnostics unless the user explicitly exports them. A personal profile can express portable intent such as “use discrete GPU when available.”

**Reference hardware:** Dell Precision 7770, Intel integrated graphics and NVIDIA RTX A3000 12 GB. Prior tests on this machine verified Windows startup on Intel and with both NVIDIA PCI functions, guest NVIDIA rendering, Looking Glass frames, clean shutdown, Linux offload, and eventual idle `D3cold`. Live GPU transfer proved unreliable. Preserve the clean shutdown and managed cold assignment path. The verified guest had VMX disabled and a 39-bit physical-address limit. Retain these in its local configuration, and disclose the guest nested-virtualization/VBS consequence. A generic VM uses ordinary virtual storage and display by default. Direct access to an existing Windows installation is a distinct advanced integration.

Cooling must discover supported firmware profiles and sensors, distinguish unavailable readings from zero, verify writes, and restore the intended profile across TLP Performance, Balanced, and Power Saver. Preserve Automatic TLP. Verify CPU preference readback on every active policy and rollback a partial update. The Dell firmware previously rejected a direct automatic fan-mode write. Expose the proven firmware-profile path. Hardware support claims should identify synthetic coverage, virtual-device coverage, and exact machines verified physically.

## 7. AI-operated Linux VM lab

The implementation AI owns provisioning, guest operation, and teardown of its own lab. Build a repeatable harness in the project during implementation. Use existing KVM/QEMU and libvirt on this host where available. Use separately named domains such as `alonix-lab-clean` and `alonix-lab-migrate`, isolated disk images, and dedicated UEFI variables. Inspect actual host resources, KVM availability, free space, libvirt connectivity, and network before sizing guests. Use NAT and virtual graphics. Lab guests should boot, log in and run desktop tests with the RTX still available to Linux. Use virtual disks exclusively for lab installation, partitioning, snapshots, and fault injection.

1. **Create the base.** Obtain an official Arch installer or suitable official image and verify its signature or published integrity information through the official channel. Record the image, date, architecture, digest, and source. For an installer-based guest, automate the actual UEFI installation onto the assigned blank image. For rapid upgrade loops, retain a clean, powered-off base and make distinct writable clones. Record firmware state alongside disks where necessary.
2. **Establish control.** Provision an ordinary test account with an ephemeral SSH key, scoped lab administration, the QEMU guest agent, and a serial or graphical recovery console. Discover the guest address through libvirt or its lease, verify its identity, run commands through SSH or the guest agent, and keep the display console usable if networking fails. Keep lab credentials outside release artifacts. Check that every destructive test targets the named lab domain and its virtual disks.
3. **Operate the real desktop.** Start a normal Wayland/Hyprland login session in the guest with a compatible virtual display. Verify the compositor, user bus, systemd user manager, services, theme generation, and launcher. Use the guest’s user-session tools for assertions and its console or virtual input for real keybinds, menus, focus, cancellation, and login. Capture screenshots or equivalent frame evidence plus compositor/window state. A successful SSH command or a running QEMU process alone does not verify a working desktop. Diagnose renderer issues in the guest and document the virtual GPU used.
4. **Exercise installation and migration independently.** Use one clean Arch guest and one guest with the pinned Dusky baseline. In the migration guest, deliberately edit a managed file, create personal overrides, stage a third-party setting, and create an unrelated file. Assert ownership and file contents after migration. Run the first milestone with a second user or a separate clone.
5. **Rehearse failure and recovery.** Apply an invalid theme, create an ownership collision, interrupt an Alonix migration in a clone, block the upstream endpoints, and test package signature rejection. Break the candidate graphical config in a disposable guest and restore the last working state through a TTY or recovery console. Verify normal graphical login after recovery. Exercise both hardware paths using virtual devices and deterministic recorded or synthetic discovery fixtures, including missing, duplicate, and changed resources. Reserve actual Dell/VFIO claims for hardware tests.
6. **Collect evidence for every milestone.** Record the code commit, package versions, upstream revision, guest image, previous state, actions, expected result, observed result, exit status, and paths to logs or screenshots. Include a short replay command for each scenario. Redact credentials and machine-specific values from publishable reports. Save a known-good checkpoint and keep artifacts needed for an unresolved failure.
7. **Recover autonomously.** If a guest becomes unreachable, check domain state, serial output, screenshot, network, and agent independently. Fix provisioning or restore the disposable checkpoint and rerun. When a native-host device or desktop check disagrees with an isolated command environment, establish which namespace and session made the observation. Tests that need real host bindings must run in the authorized native context. Report missing host capability honestly and continue all independent tests.

Measure a baseline and candidate under the same VM configuration, workload, and boot conditions. Repeat login-to-usable and launcher timings, record idle memory and wakeups after settling, and explain meaningful regressions. Repeat hardware-dependent power and thermal observations on the Dell under matching power policy. Retain on-demand tools and avoid adding background services for operations that can run on request.

## 8. Desktop experience and recovery

Preserve the parts of Dusky users experience directly: the Hyprland override model, themed Rofi menus, Spotlight navigation, the Store, on-demand launches, and appropriate application scopes. Use the author’s working launch and styling mechanisms until a tested Alonix replacement exists. Provide Alonix names, artwork, help, diagnostics, release notes, and ownership labels consistently. Migrate internal identifiers through compatible aliases where a one-step rename would break keybinds, desktop entries, units, or existing profiles.

Every interactive operation should end with verified success or a relevant way forward. Keep the selected app, arguments, requested hardware setting, or original operation across remediation. Derive options from current state and recheck immediately before mutation. Show a clear Back action. Keep scripts usable with a documented noninteractive mode and meaningful exit codes. The following are reference tests for preserving existing work:

| Situation | Expected desktop behavior |
|---|---|
| Windows drive mounted on Linux | Show the actual mounted volumes, offer safe unmount and resume the original launch. If busy, show relevant holders and choices. |
| Linux app holds the RTX | Offer to focus or close the holder, retry handoff, or launch Windows on Intel. Confirm a force-close separately. |
| Looking Glass fails or produces no frame | Open the usable basic console when possible. Offer keep console, retry Looking Glass, or inspect the current failure. Verify guest boot, viewer frames, and NVIDIA acceleration independently. |
| Windows owns the RTX and a Linux app wants it | Preserve the app and arguments. Offer Intel or a clean Windows shutdown to return the RTX. Verify the actual driver binding before launching. Report return only when Windows held the GPU. |
| Cooling action fails | Offer appropriate authorization, retry of the same target value, alternate supported setting, automatic policy, and telemetry. Verify the resulting state. |
| Update or pack conflicts with local changes | Show the affected setting, owners and diff. Offer the applicable preserve, replace, disable, restore, or cancel choices. Continue the original operation only after its prerequisite succeeds. |

Test an actual failure through a desktop entry and through a keybind. Also test stale journal output, concurrent operations, canceled confirmations, and errors while sending notifications. Review destructive operations explicitly. Keep informational notifications for completed actions and lightweight status.

## 9. Staged conversion of Akarsh’s existing PC

The first target for migration testing is the lab clone. Host migration is a later milestone. Use the existing Linux installation in place after a rehearsed migration, with a usable fallback login and recovery media. A separate Alonix session entry is a good transition when it can point to its own tested config. A second session entry alone does not isolate two writers using the same home paths.

| Stage | AI responsibilities | Exit evidence |
|---|---|---|
| Inventory and recovery | Map file owners, local edits and untracked companions, packages and repositories, updater timers and hooks, boot entries, mounts and Btrfs subvolumes. Inventory libvirt XML, disk mapping, firmware variables, TPM state, and host hooks. Identify existing backups, make required off-device copies, and verify restore coverage. | An ownership and restore matrix names what each backup covers. Restore representative files, deployment state, and a bootable rehearsal guest. |
| Lab migration | Produce a dry run listing paths to adopt, relocate, merge, preserve, and retire. Import existing `edit_here` overrides into personal management. Record checksums, ownership, permissions, links, and existing generated files. Use an idempotent migration journal and an upgrade lock. | Clean and deliberately customized Dusky guests both pass. Interrupt and resume once, then roll back and verify login and ownership. |
| Side-by-side preparation | Install tested Alonix packages and prepare the new session and profile. Reconcile Spotlight implementations. Inventory every route that could still deploy Dusky changes. Replace the checker, Store actions, update profiles, repair tools, and installation defaults as applicable. | Alonix session works with a fresh account. Exactly one updater owns each active deployment target. A dry run shows what the owner’s account will change. |
| Daily-driver cutover | Schedule around active work, take the verified backups, migrate the owner’s account and switch release endpoints. Keep the existing Windows installation, boot path and domain identities stable. Adopt integrations incrementally. Use locally verified Windows mappings. | Reboot, log in, update, restore one personal preference, and verify independent native Windows boot at an agreed reboot opportunity. Record any physical check that needs owner presence. |
| Hardware validation | Check Intel-only launch, NVIDIA offload, both PCI functions, clean cold handoff, guest agent, Windows NVIDIA device health and rendering, Looking Glass frame, clean return, Linux rendering, idle power, thermal readback, and CPU policy restoration. | Before/after evidence for every supported path. Return the machine to its prior intended power and VM state. |
| Public release | Publish reviewed source, licenses, supported hardware and limitations, signed packages, release notes, contribution workflow, migration and recovery docs. Build an ISO only after its installer can consume the same tested packages. | A second clean environment can install, update, personalize, export, and recover using the public instructions and artifact set. |

Earlier inspection identified Linux boot on partition 4, physical Windows on partition 3, and separate Windows EFI, MSR and recovery partitions. Treat those as historical observations. Rediscover actual identities and validate boundaries before any future use. Keep the existing protection that prevents guest access to Linux partitions or host-mounted Windows volumes. An ordinary Linux lab setup has no need for the host’s raw disk, host EFI, or real Windows. A same-disk Btrfs snapshot does not cover physical disk failure or the separate Windows filesystem. Include restore sequencing for the package database, boot files and configuration when reverting system changes.

Automate routine reversible steps within project authorization. Before a destructive host action or public push, verify the intended destination, existing authorization, and recovery path. When owner input is genuinely required, present the specific decision and why: for example, target GitHub organization, acceptance of a public brand, ownership of release signing, external backup destination, or permission to interrupt a live session. Complete the independent lab and local work meanwhile. Never copy an earlier chat password into this repository, a VM image, or any release.

## 10. Identity, licensing, and launch readiness

Alonix is the preferred working brand. Dusky’s top-level MIT license permits modification and redistribution with its copyright and permission notice retained. Preserve upstream attribution, record imported source revisions, and add Alonix notices for original work. Audit embedded components, artwork, wallpapers, sound packs, fonts, installers, binary drivers and downloaded assets individually. Maintain a provenance and redistribution inventory. Prefer original Alonix assets when rights or origin are uncertain. A package reference that lets users obtain a vendor dependency can have different redistribution implications from bundling its binary in an ISO.

Describe the product as based on Arch Linux and derived from Dusky. Use Alonix support, documentation, issue tracker, and visual identity. Review Arch’s trademark policy. The name Alonix already appears in software, including an AxySoft game. Confirm branding and applicable name clearance with the owner before public launch. Technical development can proceed locally under the working name.

Introduce OS identity after packaging and migration are proven. Account for Arch package ownership, updates, and tools that inspect `ID`. Evaluate a supported distributor identity mechanism in the guest, use `ID_LIKE=arch` with a distinct Alonix ID, and verify the result after a filesystem package upgrade. Test login branding, session labels, Store source labels, recovery UI, desktop entries and support links. Retain credits in About, source and licenses.

## 11. Definition of done and reporting

For each release candidate, deliver a one-page result with links to evidence for:

- The adoption register for existing customizations, with per-feature parity evidence, outstanding decisions, and preservation paths. Publish only a sanitized feature list.

- A clean install, upgrade from the previous supported release, working desktop login, and signed package validation.
- A customized Dusky migration, interrupted migration recovery, usable fallback session, and restored system state.
- Local and remote personal history, selective restore, clean share export, conflict resolution, and correct pack removal.
- A real upstream change reviewed, attributed, imported, tested, and delivered through Alonix with direct Dusky operational endpoints unavailable.
- Both hardware setup paths, harmless handling of missing devices, correct per-host settings, and an honest physical hardware support matrix.
- Normal launcher entry points and actionable recovery, measured performance against the baseline, and evidence of no accidental private content in publishable artifacts.
- What was verified in a guest, simulated using fixtures, verified on physical hardware, or still blocked. Report the exact remaining dependency and the next action where a gate cannot pass.

**Execution order:** establish inventory and a restorable lab → complete the two-release user journey → add portable integrations and both hardware setup paths → rehearse migration and recovery → validate the Dell → publish the supported release → consider an ISO. Ship small demonstrable increments. Keep daily personal customization, public contribution, upstream review, and release promotion available as separate everyday workflows for the maintainer.

## Reference material

**Local, on Akarsh’s machine**

- [Project architecture guide](/home/akarsh/Projects/archlinux-dusky/DUSKY_LINUX_MASTER_GUIDE.md) and [current Windows companion notes](/home/akarsh/Projects/archlinux-dusky/windows-in-dusky/README.md).
- [Dusky updater behavior](/home/akarsh/user_scripts/update_dusky/python/UPDATE_SYNC_BEHAVIOR.md), [default update profile](/home/akarsh/user_scripts/update_dusky/python/profiles/01_update_default.toml), and [personal backup manager](/home/akarsh/user_scripts/git/dusky_backup_manager.py).
- [Hyprland user overlay](/home/akarsh/.config/hypr/edit_here/hyprland.lua), [offline KVM manual](</home/akarsh/Documents/pensive/linux/Important Notes/KVM/00 Start Here — KVM Manual.md>), and [installed Windows integration runbook](/home/akarsh/user_scripts/dusky_vm/passthrough/windows/README.md).
- [Prior hardware round-trip log](/home/akarsh/.local/state/dusky-audit.DUapnP/final.log) and [native recovery verification](/home/akarsh/.local/state/dusky-recovery.cyE7ul/native.log). Keep these host-specific references out of public support instructions.

**Primary references for implementation**

- [Dusky repository](https://github.com/dusklinux/dusky), [pinned license](https://github.com/dusklinux/dusky/blob/a1c03f10d35da2f48f5d3a3d1eccff870213d6ae/LICENSE), and [pinned Windows runbook](https://github.com/dusklinux/dusky/blob/a1c03f10d35da2f48f5d3a3d1eccff870213d6ae/user_scripts/dusky_vm/passthrough/windows/README.md).
- [Arch downloads](https://archlinux.org/download/), [clean-chroot builds](https://man.archlinux.org/man/pkgctl-build.1), [pacman repository configuration](https://man.archlinux.org/man/pacman.conf.5), and [signed repository database generation](https://man.archlinux.org/man/repo-add.8).
- [libvirt domain configuration](https://libvirt.org/formatdomain.html), [virsh guest and console operations](https://libvirt.org/manpages/virsh.html), and [Btrfs snapshot semantics](https://btrfs.readthedocs.io/en/latest/btrfs-subvolume.html).
- [chezmoi machine-specific settings](https://www.chezmoi.io/user-guide/manage-machine-to-machine-differences/) and [GitHub contribution from a fork](https://docs.github.com/en/pull-requests/how-tos/create-pull-requests/creating-a-pull-request-from-a-fork).
- [Arch trademark policy](https://terms.archlinux.org/docs/trademark-policy/), [OS identity specification](https://www.freedesktop.org/software/systemd/man/latest/os-release.html), and [existing software using the Alonix name](https://www.axysoft.com/alonix/).
