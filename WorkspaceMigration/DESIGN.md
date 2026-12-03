# Workspace Migration Kit (WMK) - Design

| | |
|---|---|
| Status | Draft for review |
| Date | 2026-11-26 |
| Scope | Citrix persistent Azure VMs to AVD personal desktops |
| Audience | Endpoint engineering, AVD platform, app packaging, service desk |
| Related | `AvdSessionHostAutomation/`, `EndpointExplorer/`, `AppPackagingTriage/`, `IntuneAppFactory/` |

## Contents

1. Summary
2. Context and constraints
3. Goals and non-goals
4. Fidelity model
5. Design principles
6. Architecture
7. Thick-image application discovery
8. Capture design
9. Restore design
10. Migration Companion UI
11. Orchestration and state
12. Coexistence and cutover
13. Security and compliance
14. Performance and scale
15. Testing
16. Rollout plan
17. Risks
18. Open decisions
- Appendix A - Manifest example
- Appendix B - API surface
- Appendix C - Default exclusions
- Appendix D - Repository layout
- Appendix E - Glossary

Sections 1-6 define the model. Sections 7-10 define the engine and the two
user-facing companions. Sections 11-18 define operations, security, testing and
rollout.

## 1. Summary

WMK is a full-custom, pipeline-driven replacement for a USMT-style migration.
It moves a developer from an old persistent Citrix VM in Azure to a new
Entra-joined AVD personal desktop without cloning the old operating system.

The design has four parts:

1. A source-side **Capture Companion** that inventories the old workspace,
   shows the user what was found, and lets the user choose what to bring.
2. A **migration store** that holds a signed, encrypted manifest, file
   archives, registry exports and app configuration.
3. A target-side **Restore Companion** that opens beside the new desktop,
   compares the old workspace to the new one, and restores selected items.
4. An **orchestrator** that runs the existing AVD build pipeline and adds
   capture, app-readiness, hydration, validation, coexistence and cutover
   stages.

The process does not promise a binary clone. It promises a reproducible
workspace: the same apps from a catalog, the same data, and the same
configuration, rebuilt and validated on a clean OS.

### 1.1 Decision log

| ID | Decision | Rationale |
|---|---|---|
| D1 | Do not use USMT or a third-party profile tool | USMT does not support Entra-joined devices as source or destination. A custom engine is required for the target. |
| D2 | Rebuild applications; do not copy installed binaries | Thick-image apps, drivers, COM state and licensing do not survive an OS and identity change reliably. |
| D3 | Capture early, build late, restore on first logon | User choices drive app packaging with lead time. The Entra profile exists only after first sign-in. |
| D4 | One companion codebase, two modes: Capture and Restore | The user sees the same model on both sides. Less UI to maintain. |
| D5 | Local web UI hosted by a signed .NET 8 agent; PowerShell 5.1 for policy and pipeline modules | Fast UI iteration, offline operation, no external web dependency. PowerShell remains the automation contract. |
| D6 | Thick-image baseline manifest plus user confirmation | The image is the strongest available app baseline. User selection resolves ambiguity and drives demand. |
| D7 | Blob Storage for the migration store and manifest; Table for migration state; restore units sized for selective restore | Short-lived SAS access, no SMB key distribution, cheap state, simple retention. Azure Files remains an option if random access is mandatory. |
| D8 | One-way delta sync during coexistence; target wins on conflict; no delete propagation | Prevents split-brain and accidental data loss during the two-week window. |
| D9 | Secrets are blocked by default and reissued or rotated | Copying SSH keys, cloud tokens and browser credential stores creates a security incident. |
| D10 | Store retained 30 days after cutover, then crypto-shredded; source disk snapshot retained 30 days | Reversible cutover without permanent data sprawl. |
| D11 | Default capture policy is "Recommended"; user can expand to "Custom" or "Everything" | Safe defaults for users who do not engage, control for users who do. |
| D12 | Apps that cannot be rebuilt become owner-approved exceptions: RemoteApp, App Attach, or an extension of the old VM | Not every thick-image app can be packaged. The process must account for exceptions rather than fail. |

### 1.2 Reuse beyond this migration

The same engine applies to laptop refreshes, Windows 11 upgrades, contractor
onboarding, disaster recovery and future host-to-host moves. The durable assets
are the app fingerprint catalog and the capture/restore engine; the AVD pipeline
is one consumer of them. Keep the engine workload-agnostic and put the AVD
specifics in the orchestrator.

## 2. Context and constraints

| Constraint | Implication |
|---|---|
| Old VMs are persistent Citrix desktops in Azure | Capture can run in-place with no inbound network. The source remains available during coexistence. |
| New AVDs are Entra-joined and Intune-managed | The target profile does not exist until first sign-in. USMT is unsupported. |
| User data is mostly covered by OneDrive KFM | Do not copy known folders twice. Focus the store on code, dev config and non-KFM data. |
| Old VMs were built from thick images | App inventory is ambiguous. Use an image baseline, filesystem and shortcut evidence, and user confirmation. |
| AVDs are built by pipeline | Capture, app readiness, hydration and validation can be automated and repeated per RITM. |
| Two-week coexistence | The old VM is the fallback. Data sync and selective restore must work during the window. |
| Developer workloads | App and toolchain parity matters more than desktop wallpaper. Repos, uncommitted work, SDK versions and IDE state are Tier 1. |
| Full custom requirement | The design must own the data model, capture, restore, UI and orchestration. No commercial profile engine. |

## 3. Goals and non-goals

### 3.1 Goals

| ID | Goal | Measure |
|---|---|---|
| G1 | A developer can be productive on the new AVD without returning to the old VM for routine work | 90% of pilot users need no old-VM session after day 3 |
| G2 | The user controls what comes across | Capture and restore choices are visible, editable and auditable |
| G3 | App parity is explicit | Every selected app is Ready, Packaging, Blocked or Retired; no silent gaps |
| G4 | Data is not lost | File count, size and hash validation; uncommitted repo state preserved |
| G5 | The process is repeatable | One pipeline, one manifest schema, one UI, per-RITM records |
| G6 | The migration is reversible for 14 days | Old VM and store remain available until cutover |
| G7 | Secrets do not leak | Zero credentials, private keys or tokens in the store |
| G8 | The design scales across workloads | Same engine for developers, power users and standard desktops |

### 3.2 Non-goals

- Cloning the old OS, drivers, installed binaries or COM registrations.
- Migrating browser passwords, Credential Manager entries or private keys.
- In-place upgrade of the old VM.
- Cross-tenant migration.
- Migrating apps that have no supported installer and no viable packaging path.
- Replacing OneDrive KFM for documents, Desktop and Pictures.
- Real-time collaborative editing between old and new VMs.

## 4. Fidelity model

The migration is judged by what the user can do, not by how many bytes were
copied. Items are grouped into three tiers.

### Tier 1 - Must have

- Files in selected dev roots and non-KFM data folders.
- Git repositories including `.git`, uncommitted changes and untracked files.
- Git identity, SSH configuration and known hosts; keys are reissued, not copied.
- IDE settings, keybindings, snippets and extension lists.
- Terminal settings, PowerShell profiles and prompt configuration.
- Environment variables and PATH, merged with the target baseline.
- Toolchain versions: Node, Python, .NET, Java, Go, Rust, Android SDK, Docker CLI.
- Selected applications from the catalog.
- Browser bookmarks and settings through Edge or Chrome sync.
- Accessibility settings the user relies on: text size, contrast, narrator, input.
- Printers, mapped drives and VPN profiles, recreated with user re-authentication.

### Tier 2 - Should have

- WSL distributions exported and re-imported.
- Docker Compose files and image lists; images rebuilt or pulled.
- Local databases dumped and restored.
- App window layouts, recent files and pinned items where the app supports export.
- Non-private user certificates.
- Scheduled tasks, services and ODBC entries that are safe to recreate.
- Custom fonts and color profiles.

### Tier 3 - Will not migrate

- Operating system binaries, drivers and Windows features.
- Installed application binaries and their machine registrations.
- Caches, build outputs, package caches and temporary files.
- Credential Manager, browser passwords, private keys and tokens.
- Machine certificate private keys.
- Stale services, COM registrations and shell extensions.
- Anything that requires the old machine SID or old domain trust.

### 4.1 Definition of done

A migration is done when:

1. The user has signed in to the new AVD and completed the Restore Companion.
2. Every selected Tier 1 app is installed or has an approved exception.
3. The validation checklist passes: files present, repos intact, config keys
   present, required apps detected.
4. The user confirms their top three workflows work.
5. The old VM is drained, the final sync is complete, and the retention clock
   has started.

## 5. Design principles

1. **Rebuild over clone.** A clean OS with a known app set is more supportable
   than a copied profile.
2. **Capture broad, restore narrow.** Inventory widely; restore only what the
   user chose and what policy allows.
3. **User-curated, policy-guarded.** The user chooses; the engine enforces
   exclusions, secret blocking and conflict rules.
4. **Idempotent and resumable.** Every stage can run twice. Partial restores
   resume without duplicating work.
5. **Declarative where possible.** Apps, env vars, services and config are
   described as desired state, not copied as raw machine state.
6. **Reversible for the coexistence window.** The old VM and the store are the
   rollback path.
7. **Least privilege and encryption.** The store is encrypted; the agent uses
   narrowly scoped identities; the UI cannot perform privileged operations.
8. **Measure fidelity.** Track time to productive, app parity, restore success
   and tickets, not just pipeline completion.

## 6. Architecture

### 6.1 Component diagram

```text
 Old Citrix VM                         Control plane                         New AVD
+----------------------+            +----------------------+            +----------------------+
| Capture Companion UI | --choices->| Migration API        |<--status---| Restore Companion UI |
| Capture Agent        | --manifest->| Migration state      |            | Restore Agent        |
| (SYSTEM)             |            | (Table + Blob)       |            | (SYSTEM + user)      |
+----------+-----------+            +----------+-----------+            +----------+-----------+
           |                                   |                                   |
           | files, registry, app config       | orchestration                     | staged restore
           v                                   v                                   v
+-------------------------------------------------------------------------------------------+
| Migration Store: Blob (restore units, manifest, catalog) + Table (state, logs)            |
| Private endpoint, encryption at rest, per-migration key in Key Vault                     |
+-------------------------------------------------------------------------------------------+
           |                                                                       |
           v                                                                       v
+----------------------+                                              +----------------------+
| App Catalog          |                                              | Validation            |
| Intune, WinGet,      |                                              | checks, reports,      |
| Store, App Attach    |                                              | RITM updates          |
+----------------------+                                              +----------------------+
```

The orchestrator is the existing Azure DevOps pipeline pattern, extended with
migration stages. The old VM is reached with Azure VM Run Command to bootstrap
an agent; no inbound port is opened. The agent runs in the background and
reports progress to the Migration API.

Run Command is used only to bootstrap. It is a privileged code-execution path,
so it is scoped to a dedicated migration resource group and requires an
approved RITM. The bootstrap passes a one-time enrollment token; the agent
exchanges it for a short-lived, migration-scoped SAS. It never reads Key Vault
directly. The API holds the Key Vault access, and the token expires when the
migration completes.

Both source and target need outbound line of sight to the API and the storage
private endpoint. If the old VMs cannot reach the private endpoint, the fallback
is a public storage endpoint restricted by firewall and TLS, or a temporary
peering. Treat that as an explicit deployment decision, not an implicit
assumption.

### 6.2 Components

| Component | Responsibility | Runs on |
|---|---|---|
| Orchestrator | Stage sequencing, approvals, retries, RITM updates | Azure DevOps |
| Migration API | Migration records, choices, status, catalog, signed URLs | Azure Functions or Container App |
| Capture Agent | Inventory, capture, hashing, upload, local policy enforcement | Old VM, SYSTEM |
| Restore Agent | Stage store, restore files and registry, trigger app installs, validate | New AVD, SYSTEM and user |
| Capture Companion | User-facing selection and progress | Old VM, user session |
| Restore Companion | Side-by-side compare, selective restore, validation | New AVD, user session |
| Migration Store | Encrypted files and manifest | Blob + Table |
| App Catalog | App identity, delivery method, packaging status | Blob/Table + Intune |
| App Packaging | Build missing packages | `IntuneAppFactory` pipeline |
| Validation | File, repo, config and app checks | New AVD and orchestrator |

### 6.3 Technology choices

| Layer | Recommendation | Notes |
|---|---|---|
| Policy and orchestration modules | PowerShell 5.1 | Matches the repository baseline and Intune delivery. Test with Pester. |
| Agent data plane and local API | C# .NET 8, self-contained, code-signed | File enumeration, hashing, compression, registry hive work and the local HTTP host. No runtime install. |
| Companion UI | Static HTML/CSS/JS, no CDN | Served on `127.0.0.1` by the agent. Opened in Edge/WebView2. |
| Migration state | Azure Table Storage | One record per RITM. Cheap, simple, queryable. |
| Manifest and catalog | JSON in Blob Storage | Versioned with JSON Schema. |
| File store | Azure Blob Storage, private endpoint, service SAS per unit | The manifest indexes every file to a restore unit. The agent downloads only the units it needs. No SMB key distribution. |
| Secrets | Azure Key Vault | Migration data keys and API secrets. Storage account keys are not distributed to agents. |
| Telemetry | Application Insights and Log Analytics | Agent, API and pipeline events. |
| Packaging | `IntuneAppFactory`, PSADT, WinGet, Store, App Attach | One delivery authority per app. |

**Decision D5 note.** A PowerShell-only UI (Windows Forms/WPF) is the fallback
for a very small MVP. It is not the target because the companion is a
long-lived product with accessibility, localization and maintainability needs.
The PowerShell modules remain the contract for pipeline steps and policy so the
existing engineering model is preserved.

## 7. Thick-image application discovery

### 7.1 Why this is hard

The old VMs were built from thick images. Applications may be:

- Baked into the image and absent from any package manager.
- Installed by a previous user or a one-off script.
- Portable executables with no uninstall entry.
- Repackaged vendor apps with no public WinGet identifier.
- Licensed to the image or device, not to the user.
- Present but unused for years.

A simple "ARP list to WinGet" mapping will be wrong for a large part of the
estate. The design uses multiple evidence sources and the image itself as the
baseline.

### 7.2 Evidence sources

| Source | What it gives | Limits |
|---|---|---|
| ARP registry, 32-bit and 64-bit, machine and user | Display name, publisher, version, install location, uninstall string, product code | Missing for portable apps; noisy names; stale entries |
| MSIX/AppX packages | Package family name, publisher, version | Store apps only; does not cover Win32 |
| Start Menu and Desktop shortcuts | Portable apps, real launch targets, user intent | Stale shortcuts; duplicate names |
| Running processes and services | Executables actually used, paths and signers | Snapshot only; misses occasional apps |
| File version information and Authenticode | Product name, company, version, signer, hash | Requires scanning install roots |
| Installer cache (`C:\Windows\Installer`, `C:\ProgramData\Package Cache`) | MSI product codes and Burn bundles | Not always present; not a package source |
| Package managers (`winget`, Chocolatey, Scoop) | Exact package identifiers when used | Often absent in thick images |
| Recent items, Jump Lists, shortcut timestamps | Usage evidence and last-used date | Privacy review required; not exhaustive |
| Thick-image baseline manifest | Which apps came from the image | Requires the image pipeline to emit it |
| File system diff against baseline | Which apps were added after build | Baseline drift if the image was serviced in place |

Scan bounded install roots and shortcut targets, not the whole disk. Typical
roots are `Program Files`, `Program Files (x86)`, `ProgramData`,
`%LOCALAPPDATA%\Programs`, `%USERPROFILE%\scoop`, `C:\Tools` and the target of
every Start Menu and Desktop shortcut.

`EndpointExplorer` reads Intune-managed devices. It is useful for the new fleet
and the app catalog, but it cannot inventory a Citrix VM that is not
Intune-managed. The source inventory collector is a separate, guest-side tool.

### 7.3 Baseline manifest

The image pipeline should emit a signed `image-baseline.json` for every image
version. It contains the inventory of a clean reference deployment: ARP
entries, MSIX packages, shortcuts, services and file fingerprints.

If the image pipeline cannot emit it yet, create the baseline once per image
version:

1. Deploy a reference VM from the exact image version.
2. Run the read-only inventory collector.
3. Review and sign the result with the image owner.
4. Store it beside the image metadata and reference it from every migration.

The baseline does not mean "ignore these apps." It means "attribute them to the
image." If the new AVD image does not include an app the user needs, that app is
still a gap and must be added to the new baseline or packaged.

### 7.4 App fingerprint schema

Every detected app becomes a fingerprint. The fingerprint is the unit the user
selects and the packaging team works from.

```json
{
  "appId": "git-for-windows",
  "fingerprintHash": "sha256:...",
  "identity": {
    "displayName": "Visual Studio Code",
    "publisher": "Microsoft Corporation",
    "version": "1.95.3",
    "architecture": "x64",
    "productCode": "{...}",
    "packageFamilyName": null
  },
  "install": {
    "type": "user-exe",
    "location": "C:\\Users\\user\\AppData\\Local\\Programs\\Microsoft VS Code",
    "mainExecutable": "Code.exe",
    "signer": "CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US",
    "fileSha256": "..."
  },
  "evidence": [
    { "type": "arp", "key": "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\..." },
    { "type": "shortcut", "path": "C:\\Users\\user\\Desktop\\Visual Studio Code.lnk" }
  ],
  "usage": {
    "lastUsed": "2026-11-20",
    "shortcutCount": 2,
    "recentFileCount": 12
  },
  "baseline": {
    "inImage": false,
    "imageId": "/subscriptions/.../images/win10-dev-thick/versions/1.2.3",
    "imageVersion": "1.2.3"
  },
  "classification": {
    "delivery": "winget",
    "deliveryId": "Microsoft.VisualStudioCode",
    "status": "ready",
    "confidence": "high",
    "owner": "Developer Experience"
  }
}
```

Normalization rules:

- Identity key is publisher + normalized product name + major version, not the
  display name alone.
- Strip version suffixes, trademark symbols, "Microsoft" prefixes and
  architecture tokens from names before matching.
- Prefer the Authenticode signer over the ARP publisher when they disagree.
- Merge duplicate evidence into one fingerprint; keep every evidence record.
- Use the package family name for MSIX; use the product code for MSI.
- Use executable hash plus signer for portable apps.

### 7.5 Delivery classification

| Status | Meaning | Target behavior |
|---|---|---|
| `ready-intune` | Packaged Win32/MSI app exists in Intune | Install as required or available |
| `ready-winget` | WinGet package is the delivery authority | Install in user or machine context |
| `ready-store` | Verified Store app | Assign through Intune |
| `ready-appattach` | MSIX App Attach package exists | Attach to host pool |
| `ready-remoteapp` | Published from a legacy host | Launch as RemoteApp |
| `packaging` | Installer or source identified; package in progress | Show expected date; keep old VM fallback |
| `blocked` | No installer, vendor unsupported, licensing issue | Owner decision: retire, replace, or extend old VM |
| `retire` | Approved for retirement | Do not migrate; notify user |
| `unknown` | Insufficient evidence | Ask user; manual review |

Record the license owner and entitlement in the classification. A packaged app
without a valid license on the new platform is `blocked`, not `ready`. This is
common with thick-image apps licensed to the image or device.

Pin app versions per wave. The catalog records the intended version and the
build installs that version; do not float to latest during a migration. Upgrade
after cutover, on the normal application lifecycle.

### 7.6 Usage evidence and privacy

Usage evidence is used to recommend defaults, not to surveil. Apply these
rules:

- Prefer local, already-present artifacts: shortcut timestamps, recent items,
  app last-write times.
- Do not collect document content, browsing history or keystrokes.
- Do not upload usage evidence outside the migration record.
- Obtain the privacy and works council approvals required in your region.
- Let the user see and correct the recommendation before capture.

### 7.7 User confirmation and demand aggregation

The Capture Companion shows every detected app with:

- Name, publisher, version and icon.
- Badge: Ready, Packaging, Blocked, Retired, Unknown.
- Recommendation: "Used recently", "In the image", "Unused for 12 months".
- A simple choice: Bring it, Do not bring it, Ask for help.

Selections aggregate into a demand report for the packaging team, sorted by
user count and business unit. This is how the factory decides what to package
next. An app selected by one user is not automatically packaged; an app
selected by a whole team is.

## 8. Capture design

### 8.1 Capture modes

| Mode | Who chooses | Default contents |
|---|---|---|
| Recommended | Policy | Tier 1 files, dev config, apps used in the last 90 days, non-KFM data |
| Custom | User | User selects apps, folders and settings categories |
| Everything | User, with warnings | All allowlisted categories; secrets and caches still blocked |
| Refresh | Orchestrator | Re-run before cutover to pick up changes in selected roots |

**Presets.** Modes define who chooses; presets define the starting point.
`Standard` selects Tier 1 files and settings. `Developer` adds dev roots, IDE,
terminal, Git, SSH configuration and toolchain manifests. `Data/ML` adds
notebooks, datasets and local database dumps, with large-file prompts. `Custom`
starts empty. A preset only changes defaults; the user can still adjust every
item.

**Agent delivery.** The Run Command bootstrap writes the signed agent and a
per-user shortcut to `C:\ProgramData\WMK`. The shortcut is created on the public
desktop or through Active Setup so it appears in the user's session. If the old
VM has an existing management channel (MECM, Citrix), use it instead. The agent
is read-only until the user submits choices.

The default for a user who never opens the companion is Recommended. The
orchestrator records that the default was used.

### 8.2 Capture flow

1. **Pre-flight.** Verify the VM, agent version, free space, store access and
   user identity. Resolve the source profile from the requested UPN by matching
   the account SID in `ProfileList` to `ProfileImagePath`; never assume the
   logged-on user is the migration user. Check that the source image baseline is
   known.
2. **Inventory.** Read-only collection of apps, files, registry and machine
   config. Fast enough to run while the user works.
3. **Choice.** Open the Capture Companion. The user reviews and submits.
4. **Quiesce.** Ask the user to close apps. Optionally create a VSS snapshot for
   file consistency. Do not claim application-consistent capture.
5. **Export.** Copy selected files, export registry keys, collect app config,
   write manifests.
6. **Hash and sign.** SHA-256 per file and per archive; sign the manifest.
7. **Upload.** Write to the migration store. Resumable.
8. **Validate.** Confirm counts, hashes and store readability.
9. **Mark Captured.** Notify the orchestrator and the user.

### 8.3 What is captured

#### Files

| Category | Default | Notes |
|---|---|---|
| Known folders | Skip if OneDrive KFM is active | Let OneDrive sync. Do not duplicate. |
| Dev roots | Include | `C:\Dev`, `C:\Code`, `C:\Projects`, `C:\src`, `%USERPROFILE%\source`, `%USERPROFILE%\repos`, `%USERPROFILE%\git` |
| Repos | Include `.git` and uncommitted work | Exclude build outputs and dependency caches |
| User-selected folders | Include | Show size and file count before starting |
| Large files | Ask | Threshold configurable, default 5 GB per file |
| OneDrive placeholders | Skip | Reparse points and cloud-only files are not copied |
| Caches and outputs | Exclude | See Appendix C |

Exclusions are recorded in the manifest with a reason so the restore UI can
explain what was left behind and why.

#### Registry

- HKCU keys for app settings, environment and selected shell preferences.
- Export as `.reg` plus a JSON description of the key and its purpose.
- Do not wholesale-import `User Shell Folders` or OneDrive-related keys.
- Machine keys are captured as declarative data, reviewed, and applied by the
  pipeline or Intune, not imported blindly.
- Record the source key path, value names and whether the key is user or
  machine scoped.

#### Application configuration

Capture an allowlist of app config paths, not all of AppData:

- VS Code: `%APPDATA%\Code\User`, keybindings, snippets, extension list.
- JetBrains: settings directories and plugin lists.
- Git: `.gitconfig`, `.gitattributes`, `.gitignore_global`.
- SSH: `config`, `known_hosts`; keys are not copied.
- Terminal: Windows Terminal settings, PowerShell profiles.
- Node, Python, .NET, Java, Go, Rust: global tool lists and version manager
  state.
- Browser: bookmarks export, extension list; profiles and passwords are not
  copied.

#### Machine configuration

- Environment variables and PATH.
- Hosts file entries.
- Printers and mapped drives.
- VPN profiles.
- Certificates without private keys.
- Services and scheduled tasks, as definitions for review.
- ODBC entries.
- IIS sites and app pools, as definitions.
- Installed Windows features.

Each item has a restore policy: `automatic`, `ask`, or `never`. Default to
`ask` for anything that changes machine state.

### 8.4 Secrets handling

Blocked by default:

- `%USERPROFILE%\.ssh\id_*` and other private keys.
- `%USERPROFILE%\.aws\credentials`, `.azure`, `.kube\config`.
- `.npmrc`, `.pypirc`, `.git-credentials` and files containing tokens.
- Browser `Login Data`, cookies and local storage.
- Windows Credential Manager.
- `.pfx`, `.p12`, `.pem` and `.key` files.
- Any file matching the secret scanner patterns.

The capture UI explains what was blocked and why, and points the user to the
reissue process. Exceptions require a named approver, an encrypted transfer,
and a rotation after restore. The default is to reissue, not to migrate.

### 8.5 Store layout

```text
/migrations/<RITM>/
  manifest.json
  manifest.sha256
  manifest.sig
  choices.json
  inventory/
    apps.json
    machine.json
    usage.json
    baseline.json
  files/
    index.jsonl
    units/
      dev-roots.7z
      projects-2026.7z
  registry/
    hkcu-app-settings.reg
    hklm-reviewed.json
  appconfig/
    vscode/
    git/
    terminal/
  archives/
    wsl/ubuntu-22.04.tar.zst
  logs/
    capture.log
    errors.log
  validation/
    capture-validation.json
```

`files/index.jsonl` is a line-delimited index: relative path, unit, size,
SHA-256, last write time, attributes and restore policy. Large file sets stay
streamable and do not require loading one enormous JSON document.

**Restore unit sizing.** A unit is a folder or app-config group, capped at
2 GB and 20,000 files. Larger folders split by subfolder so a single-file
restore downloads a bounded unit, not the whole workspace. The index maps every
file to exactly one unit.

### 8.6 Integrity and encryption

- Hash every file and every archive with SHA-256.
- Sign the manifest with a code-signing or dedicated migration key.
- Encrypt archives with a per-migration AES-256 key stored in Key Vault. The
  API issues the key to the agent only for the active capture or restore.
- Use Azure Storage encryption at rest as a second layer.
- Verify the manifest signature and archive hashes before restore.
- On retention expiry, delete the Key Vault key first, then the data. That is
  the crypto-shred.

## 9. Restore design

### 9.1 Target phases

| Phase | Runs as | What happens |
|---|---|---|
| 0 Pre-flight | Orchestrator | Target exists, Intune enrolled, user assigned, store reachable, disk space sufficient |
| 1 System | SYSTEM | Install required baseline apps, stage the store, apply machine config, prepare restore units |
| 2 First logon | User | Entra profile is created, Restore Companion opens, user selects, user-context restore begins |
| 3 Background | SYSTEM and user | Remaining app installs, WSL import, large files, retries, status reporting |
| 4 Validate | SYSTEM and user | App detection, file hashes, repo status, config checks, user acceptance |

**Delivery.** The Restore Agent is delivered as an Intune Win32 app, or as a
Bicep VM extension when staging must happen before Intune enrollment completes.
The UI is bundled with the agent. The SYSTEM phase runs from the agent; the
per-user launch is created by the agent after the profile exists.

### 9.2 The profile creation problem

A new Entra-joined AVD has no user profile until the user signs in. Copying a
profile folder into `C:\Users` and changing ACLs is not supported and produces
subtle failures in OneDrive, Office, credentials and shell state.

The design avoids that:

- The user signs in once. Windows creates the Entra profile.
- The Restore Companion runs in that session and restores into the live
  profile.
- HKCU settings are imported with `reg import` in the user context.
- Files are copied with the new user as owner and inherited ACLs.
- Offline hive loading is reserved for pre-logon machine settings or a specific
  app that cannot be configured live. It requires the user to be signed out and
  is treated as an exception path.

The source device may be AD-joined, Entra-joined or hybrid, and the source
account may be a domain, Entra or local account. The manifest records the source
account and SID; the target mapping is by UPN. Copying the source profile folder
is not part of the normal path.

**Launch.** The SYSTEM phase creates a per-user RunOnce entry or a logon
scheduled task that starts the Restore Companion after the profile exists. A
Start Menu shortcut remains for later runs and for users who close the wizard.

This is slower by one sign-in but avoids the class of failures caused by
profile copying.

### 9.3 Restore engine

| Item | Method | Notes |
|---|---|---|
| Files | Download the selected unit and extract it, or copy from a mounted share if Azure Files is used | Reset owner to the new SID; inherit ACLs; preserve ACLs only for shared data |
| Registry | `reg import` per key | Merge policy; target wins for OS-managed keys |
| App config | Copy and merge | Back up existing target files before overwrite |
| Apps | Intune required, WinGet, Store, App Attach | Monitor install status; retry with backoff |
| WSL | Decompress the archive to a tar, then `wsl --import` | Set default distribution; validate kernel and version |
| Repos | File restore plus `git status` | Preserve uncommitted work; report untracked files |
| Printers and drives | Recreate from manifest | Prompt for credentials where needed |
| Certificates | Import non-private certificates | Private keys are reissued |
| Env and PATH | Merge and dedupe | Preserve system values; user values win only where intended |

**WinGet availability.** WinGet needs App Installer and a reachable source.
Include App Installer in the dev baseline, or fall back to Intune Win32 for apps
that must not depend on the Store.

**Extractor.** Bundle a signed 7-Zip or SharpCompress extractor with the agent.
Do not depend on a system-wide 7-Zip install on the AVD image.

### 9.4 Conflict policy

- **Files:** do not overwrite a newer target file by default. Show the conflict
  in the UI with source and target timestamps. The user chooses.
- **Registry:** apply only app-specific keys. OS-managed and OneDrive keys are
  target-wins.
- **App config:** merge where the format allows; otherwise back up and replace
  with user confirmation.
- **OneDrive folders:** never restore; let KFM sync.
- **Apps:** never install an older version over a newer one. Report the
  difference.

### 9.5 Validation

Automatic checks:

- File count, total bytes and a hash sample against the manifest.
- Every selected repo has a valid `.git` and reports its working tree state.
- Selected registry keys and values exist.
- Selected apps are detected by Intune, WinGet or the app's own detection.
- Environment variables and PATH match the intended merge.
- WSL distributions are registered and start.
- No blocked secret file is present in the restored set.

User checks:

- A short checklist in the Restore Companion: sign in to source control, open
  the main repo, run the build, open the IDE, reach the VPN, print.
- A "Report a problem" action that attaches logs and the migration ID to a
  ticket.

## 10. Migration Companion UI

### 10.1 One product, two modes

The companion is the same application in two modes:

- **Capture mode** on the old VM, launched from a Start Menu shortcut or by the
  orchestrator.
- **Restore mode** on the new AVD, launched automatically at first logon and
  available later from the Start Menu.
- **Status mode** for support: shows the migration record, store status and
  logs.

### 10.2 Capture flow

1. **Welcome.** What will happen, expected time, what is excluded, privacy
   notice.
2. **Apps.** Detected apps grouped by readiness and recommendation. The user
   chooses Bring, Do not bring, or Ask for help.
3. **Files.** Categories and folders with size, file count and last modified.
   The user can add folders and exclude subfolders.
4. **Settings.** IDE, terminal, Git, environment, browser, printers, drives,
   WSL, Docker.
5. **Review.** Total size, estimated time, blocked secrets, unsupported apps,
   and what will not come across.
6. **Capture.** Progress with per-unit status. If a VSS snapshot is used, the
   user can keep working; otherwise the UI asks them to close apps.
7. **Done.** What happens next, when the new desktop will be ready, and how to
   change choices.

### 10.3 Restore flow

1. **Welcome.** Two panes: "From your old workspace" and "On this workspace."
2. **Recommended restore.** One click for the policy-recommended set, or
   Custom.
3. **Apps.** Ready apps install automatically. Packaging apps show the expected
   date. Blocked apps offer an exception path.
4. **Files.** A tree with checkboxes, sizes and status. The user can restore
   individual files or whole folders.
5. **Settings.** Categories with a short description of what will change.
6. **Restore.** Per-item progress, pause and resume, and a clear indication of
   what is waiting on the user.
7. **Validate.** The checklist, a link to the old desktop, and a support action.

### 10.4 Side-by-side model

The restore view is a diff, not a file picker:

| Column | Content |
|---|---|
| Left | Source manifest: what was captured, size, last modified, category |
| Right | Target state: present, restored, missing, conflict, unsupported |
| Badge | New, Changed, Same, Conflict, Excluded, Blocked |
| Action | Restore, Skip, Compare, Ask for help |

Bulk actions: Restore recommended, Restore all available, Restore selected.
Filters: apps, files, settings, conflicts, unsupported. Search across paths and
app names.

**Live side-by-side (optional, Phase 3).** A button opens the old Citrix
desktop in a separate window so the user can compare. A read-only live bridge
can fetch a file that was not captured, through the orchestrator, without
copying the whole workspace. The bridge is policy-gated and logged; it is not a
general-purpose file share.

### 10.5 UI technology and security

- Static HTML/CSS/JS served by the local agent on `127.0.0.1`, random port.
- A per-session bearer token in the page; the API rejects requests without it.
- Content Security Policy with no external origins; no CDN, no telemetry to
  third parties.
- The UI never performs privileged operations. It calls the agent, which
  enforces the allowlist, the conflict policy and the secret rules.
- The agent and UI are code-signed. Auto-update through Intune.
- Accessibility: keyboard-only operation, screen reader labels, high contrast,
  scalable text.
- Localization: English first; all strings externalized.

### 10.6 Offline and degraded behavior

- If the Migration API is unreachable, the UI writes choices locally and
  retries. The user can finish and close.
- If the store is unreachable, the UI shows the status and allows a later
  retry; it does not fail silently.
- If an app install fails, the item remains visible with a retry and a support
  action.

## 11. Orchestration and state

### 11.1 State machine

```text
Requested
  -> InventoryQueued
  -> InventoryReady
  -> ChoicesPending
  -> CaptureQueued
  -> Capturing
  -> Captured
  -> TargetBuilding
  -> TargetReady
  -> RestoreQueued
  -> Restoring
  -> Coexist
  -> CutoverPending
  -> Cutover
  -> Retired
```

Capture and target build may run in parallel after choices. The record tracks
both tracks; `RestoreQueued` requires both `Captured` and `TargetReady`.

Side states: `OnHold`, `Cancelled`, `Failed`, `Expired`.

Each transition is recorded with a timestamp, actor and reason. A failed stage
keeps the previous state and attaches a diagnostic bundle.

### 11.2 Migration record

| Field | Example |
|---|---|
| `migrationId` | `RITM0000001` |
| `ritm` | `RITM0000001` |
| `userUpn` | `user@example.test` |
| `sourceVm` | `OLDVM0001` |
| `sourceImageId` | `/subscriptions/.../images/win10-dev-thick/versions/1.2.3` |
| `targetVm` | `AVD0000001` |
| `workload` | `dev` |
| `state` | `Captured` |
| `choices` | Reference to `choices.json` |
| `storePath` | `migrations/RITM0000001` |
| `manifestHash` | `sha256:...` |
| `appReadiness` | Counts by status |
| `validation` | Pass/fail summary |
| `coexistStart` | ISO timestamp |
| `cutoverDate` | ISO timestamp |
| `retentionDeleteAfter` | ISO timestamp |
| `owner` | Technician or team |

### 11.3 Pipeline stages

| Stage | Depends on | Gate |
|---|---|---|
| `migration-plan` | RITM approved | Source and target resolved; migration record created |
| `inventory` | Agent bootstrapped | Inventory complete and baseline known |
| `await-choices` | Inventory | User submits, or timeout applies Recommended |
| `capture` | Choices | Manifest signed; store validated |
| `build-target` | Existing AVD pipeline | Target ready and assigned |
| `hydrate-stage1` | Target ready | Required apps and store staged |
| `hydrate-stage2` | First logon | Restore Companion completed or timed out |
| `validate` | Restore | Checks pass or exceptions approved |
| `coexist` | Validation | 14-day timer; delta sync healthy |
| `cutover` | Coexist complete or user ready | Final sync, drain, snapshot, retention |

### 11.4 Timeline

| When | What | Why |
|---|---|---|
| T-14 days | Inventory and user choices | Gives packaging time and lets the user shape the outcome |
| T-10 to T-3 | App readiness and packaging | Top-demand apps are built before the target is hydrated |
| T-7 days | Build the target AVD and deallocate it | Existing pipeline; baseline and ready apps install; the orchestrator starts it at T-0 and runs the SYSTEM phase |
| T-3 days | Capture data | Large copy completes before the switch |
| T-0 | First logon and restore | Entra profile is created; user restores and validates |
| T-0 to T+14 | Coexistence | Old VM remains available; delta sync; fixes |
| T+14 | Cutover | Freeze, final sync, snapshot, retention |

### 11.5 ServiceNow integration

The existing RITM lifecycle is preserved. WMK writes work notes at each state:

- Inventory complete; waiting for user choices.
- Capture complete; store size and item counts.
- Target built; ready for first sign-in.
- Restore complete; validation summary.
- Coexistence started; cutover date.
- Cutover complete; retention date.

A user-facing catalog item or portal link opens the companion, not the
pipeline. Users never receive pipeline permissions.

## 12. Coexistence and cutover

### 12.1 Rules

- The new AVD is primary from day one.
- The old VM remains in Citrix and is the fallback.
- Delta sync is one-way: source to target, selected roots only.
- Each sync re-indexes the selected roots, detects changed and new files by
  hash, uploads delta units, and applies them on the target.
- Target wins on conflict. Source deletions do not delete target files.
- Every sync is logged with file counts, bytes and skipped items.
- The user can request a sync from the Restore Companion or through the
  service desk.

### 12.2 Optional deallocation

If cost matters, deallocate the old VM during coexistence and start it on
demand for a sync or a fallback session. The design supports both models; the
default is to leave it running for the 14 days because a fallback that takes
minutes to start is not a fallback.

### 12.3 Cutover checklist

1. User confirms the new AVD is their primary workspace.
2. Final delta sync completes with no unresolved conflicts.
3. Old VM is drained or removed from the Citrix delivery group.
4. Old VM is powered off and a disk snapshot is taken.
5. Citrix entitlement is removed after the retention period, not before.
6. Store retention timer starts.
7. RITM is closed with the migration report attached.
8. User receives the retention and restore instructions.

### 12.4 Rollback

- Before cutover: the user returns to the old VM; the new AVD remains available
  for another attempt.
- After cutover, before retention expiry: restore the old VM from the snapshot
  or restore selected data from the store.
- After retention expiry: the old VM and store are gone; only the new AVD and
  its backups remain.

## 13. Security and compliance

### 13.1 Identity and permissions

| Actor | Permission | Scope |
|---|---|---|
| Orchestrator | VM Run Command on source; VM read on target; start and stop target; Intune app assignment; no data-plane read | Migration resource groups |
| Capture Agent | Local SYSTEM on source; short-lived SAS for its store path | One migration |
| Restore Agent | Local SYSTEM on target; short-lived SAS for its store path; trigger Intune sync and read install status | One migration |
| Migration API | Table and Blob read/write; Key Vault read; Graph user read; issue scoped SAS | Migration resources |
| User | Read/write their own migration choices and restore selections | Own migration only |
| Technician | Read migration status; retry stages; no direct data access by default | Assigned RITMs |

Run Command is equivalent to arbitrary code execution on the source VM. Grant
it only on a dedicated migration resource group, require an approved RITM, and
log every invocation. Agents do not hold storage keys or Key Vault permissions;
they receive a short-lived SAS scoped to one migration.

No inbound network path to the old VM is required. The agent bootstraps through
Run Command and then works in the background.

### 13.2 Data protection

- Encrypt the store at rest with Azure Storage encryption and a per-migration
  key for archives.
- Encrypt in transit with TLS 1.2 or later. Use SMB 3.1 only if Azure Files is
  selected.
- Keep the store behind a private endpoint and a storage firewall.
- Do not put user data in logs. Log paths and counts, not contents.
- Mask UPNs and VM names in shared dashboards where possible.

Classify each migration as Internal, Confidential or Restricted. Source code,
personal data and any approved secret exception are Restricted: named approver,
dedicated store prefix, access logging and crypto-shred at retention. Do not
use one access policy for every migration.

### 13.3 Secrets

- Block secret file patterns and known credential stores.
- Scan archives and manifests for tokens before upload.
- Refuse to capture a file that matches a private key header or a cloud
  credential pattern unless an approved exception exists.
- Require rotation after any approved exception.
- Scan uploads with Defender for Storage or an equivalent malware scan.
- Do not auto-run restored binaries; validation opens them deliberately.
- Never store the migration encryption key with the data.

### 13.4 Audit and retention

- Record who captured, who restored, what was selected and what was skipped.
- Keep audit logs for the retention period plus the compliance window.
- Delete the Key Vault key at retention expiry, then delete the store.
- Keep the source disk snapshot for the same period, then delete it.
- Honor data residency and export-control requirements for source code.

### 13.5 User consent

- Show what will be captured before capture starts.
- Show what was captured and what was blocked.
- Allow the user to exclude folders and apps.
- Explain retention and who can access the store.
- Provide a support path for mistakes.

## 14. Performance and scale

### 14.1 Expected sizes

| Workload | Typical capture | Notes |
|---|---|---|
| Standard user | 5-20 GB | Mostly documents; OneDrive KFM reduces this |
| Developer | 50-200 GB | Repos, SDKs, containers, local data |
| Heavy developer | 200-500 GB | Large datasets, WSL, Docker, local databases |

These are planning ranges, not guarantees. Measure the pilot.

### 14.2 Techniques

- Local staging disk with enough free space; check before capture.
- 7-Zip or zstd compression for archives; store large already-compressed files
  without recompression.
- Parallel copy with a bounded worker count.
- Hash while copying, not in a second pass.
- Chunked, resumable upload to Blob Storage.
- Exclude caches and build outputs at the source.
- Optional content deduplication within a migration by hash.
- Throttle network and CPU to avoid disrupting the user's last working days.

### 14.3 Targets

| Metric | Target |
|---|---|
| Inventory on a typical dev VM | Under 10 minutes |
| Capture of 100 GB / 200k files | Under 4 hours |
| First-logon restore of Tier 1 files and settings | Under 60 minutes, excluding large app installs |
| Full app install completion | Under 24 hours |
| Selective single-file restore | Under 5 minutes, with a 2 GB unit cap |
| Delta sync of a typical day | Under 30 minutes |

## 15. Testing

### 15.1 Test layers

| Layer | Tool | Scope |
|---|---|---|
| Unit | Pester for PowerShell; xUnit for C# | Parsing, normalization, conflict rules, exclusion rules, policy |
| Contract | JSON Schema | Manifest and app fingerprint validity |
| Integration | Lab VMs | Capture on a Windows 10 source, restore on Windows 11 target |
| UI | Playwright or manual scripted runs | Capture and restore flows, accessibility |
| Failure | Fault injection | Disk full, network drop, service restart, corrupt archive, locked file |
| Security | Secret scanner and review | No credentials in store or logs |

### 15.2 Fixtures

Create a synthetic profile with:

- Long paths and Unicode names.
- Symlinks and junctions.
- Files with explicit ACLs and inherited ACLs.
- Locked files.
- OneDrive placeholders.
- A Git repo with uncommitted and untracked files.
- A WSL tarball.
- A registry export with user and machine keys.
- A deliberately planted fake secret to prove blocking.

### 15.3 Acceptance criteria for the pilot

- 5 developers across at least 2 workload archetypes.
- Every Tier 1 app is Ready or has an approved exception.
- No data loss; repo state verified.
- No secret in the store; scanner clean.
- User can restore a single file without support.
- Cutover and rollback rehearsed once.
- Time to productive measured and under the agreed threshold.

## 16. Rollout plan

| Phase | Duration | Deliverables | Exit criteria |
|---|---|---|---|
| 0 Discovery | 2 weeks | Source inventory, image baseline, app demand report, pilot list | Baseline signed; pilot users chosen |
| 1 Engine MVP | 3-4 weeks | Inventory, capture, restore CLI; manifest schema; Pester tests | End-to-end on one lab pair |
| 2 Companion MVP | 3-4 weeks | Capture and Restore UI; local API; selection model | 5-developer pilot complete |
| 3 Automation | 4 weeks | Pipeline stages, state machine, app catalog integration, coexistence sync | 20-developer wave without manual steps |
| 4 Scale | Ongoing | Packaging backlog burn-down, exception process, reporting | 90% app parity per wave |

### 16.1 Team

| Role | Responsibility |
|---|---|
| Endpoint engineer | Engine, policy, registry, file handling |
| AVD/Azure engineer | Pipeline, Run Command, storage, identity, networking |
| App packager | Catalog, packaging, WinGet/Intune, exceptions |
| Developer (UI) | Companion, local API, accessibility |
| Service desk lead | Runbook, user comms, support flow |
| Security/privacy | Data handling, secret policy, retention |

## 17. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| Thick-image app inventory is incomplete or wrong | Users lose apps; packaging misses demand | Baseline manifest, multiple evidence sources, user confirmation, pilot |
| App packaging capacity is the bottleneck | Waves slip | Demand-ranked backlog, WinGet first, exceptions, start packaging at T-14 |
| Profile restore breaks app state | Support load; user distrust | Tiered restore, live HKCU, validation, old VM fallback |
| Secrets leak into the store | Security incident | Block by default, scan, encrypt, rotate, audit |
| Data volume or small-file count is too high | Long captures; cost | Exclusions, compression, parallel copy, data disk sizing |
| User does not engage with the companion | Poor choices; defaults miss needs | Default Recommended, comms, champions, service desk assist |
| Entra profile edge cases | First-logon failures | Pilot, pre-flight checks, fallback path, logs |
| Legacy app cannot run on Windows 11 | Business blocker | RemoteApp, App Attach, vendor support, approved old-VM extension |
| Coexistence creates split-brain | Data loss or confusion | One-way sync, target wins, no delete propagation, clear comms |
| Store retention or access is wrong | Compliance finding | Policy-driven retention, Key Vault, audit, crypto-shred |

## 18. Open decisions

1. **UI stack.** Confirm .NET 8 self-contained agent with local web UI, or
   accept a PowerShell/WPF MVP first.
2. **Store.** Confirm Blob Storage with sized restore units, or Azure Files if
   random access is mandatory. Blob is the recommended default for security and
   simplicity.
3. **Baseline.** Does the thick-image pipeline already emit an app baseline, or
   do we build the reference-VM baseline first?
4. **App catalog ownership.** Who owns status, licensing and exceptions?
5. **Packaging capacity.** How many apps per week can the factory deliver?
6. **Secret policy.** Confirm reissue-only, or define the exception process.
7. **Retention.** Confirm 30 days after cutover for store and snapshot.
8. **Old VM during coexistence.** Leave running for 14 days, or deallocate and
   start on demand?
9. **Post-cutover restore.** Can users restore from the store after cutover, or
   only through the service desk?
10. **Source access.** Confirm Run Command bootstrap is allowed on the old VMs,
    or whether an agent extension is preferred.
11. **Profile architecture.** Local profile plus OneDrive KFM, or FSLogix
    profile containers? The restore path is the live profile either way, but
    FSLogix changes sizing, cleanup and first-logon timing.
12. **Source VM count.** Does any user have more than one old VM? The pilot
    assumes one source per user.
13. **Local admin.** Do developers have local admin on the new AVD? If not,
    user-scope tool installs need a different delivery path.

## Appendix A - Manifest example

```json
{
  "schemaVersion": "1.0",
  "migrationId": "RITM0000001",
  "source": {
    "vmName": "OLDVM0001",
    "osVersion": "10.0.19045",
    "imageId": "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-images/providers/Microsoft.Compute/galleries/gal/images/win10-dev-thick/versions/1.2.3",
    "capturedAt": "2026-11-26T10:00:00Z",
    "agentVersion": "0.1.0"
  },
  "target": {
    "vmName": "AVD0000001",
    "osVersion": "10.0.26100"
  },
  "user": {
    "upn": "user@example.test",
    "sourceProfile": "CONTOSO\\user",
    "targetProfile": "AzureAD\\user@example.test"
  },
  "choices": {
    "mode": "custom",
    "files": ["dev-roots", "projects-non-kfm"],
    "apps": ["git-for-windows", "vscode", "nodejs-22"],
    "settings": ["ide", "terminal", "git", "env"]
  },
  "units": [
    {
      "id": "files/dev-roots",
      "type": "files",
      "sourcePath": "C:\\Dev",
      "sizeBytes": 123456789,
      "fileCount": 12345,
      "archive": "files/units/dev-roots.7z",
      "sha256": "..."
    }
  ],
  "apps": [
    {
      "appId": "git-for-windows",
      "displayName": "Git",
      "publisher": "The Git Development Community",
      "version": "2.47.0",
      "source": "arp",
      "baseline": true,
      "delivery": "winget",
      "deliveryId": "Git.Git",
      "status": "ready",
      "selected": true
    }
  ],
  "exclusions": [
    { "path": "C:\\Dev\\**\\node_modules", "reason": "rebuildable" }
  ],
  "validation": {
    "filesHashed": 12345,
    "appsDetected": 87,
    "appsSelected": 42,
    "secretsBlocked": 3
  }
}
```

## Appendix B - API surface

| Method | Path | Purpose |
|---|---|---|
| `POST` | `/migrations` | Create a migration record |
| `GET` | `/migrations/{id}` | Read state and summary |
| `PUT` | `/migrations/{id}/inventory` | Store inventory and app fingerprints |
| `PUT` | `/migrations/{id}/choices` | Store user choices |
| `POST` | `/migrations/{id}/capture` | Start or resume capture |
| `GET` | `/migrations/{id}/catalog` | List restore units and app status |
| `POST` | `/migrations/{id}/restore` | Start or resume a selective restore |
| `POST` | `/migrations/{id}/validate` | Run validation |
| `POST` | `/migrations/{id}/cutover` | Start cutover |
| `GET` | `/health` | Service health |

Authentication:

- Users: Entra ID, access limited to their own migration.
- Agents: managed identity or short-lived certificate, scoped to one migration.
- Companion UI: local session token issued by the agent, never sent off-host.

## Appendix C - Default exclusions

| Pattern | Reason |
|---|---|
| `**\node_modules` | Rebuildable dependency cache |
| `**\.venv`, `**\venv` | Rebuildable Python environment |
| `**\__pycache__`, `**\.pytest_cache` | Cache |
| `**\bin`, `**\obj` | Build output |
| `**\target`, `**\.gradle` | Build output and cache |
| `**\.nuget`, `**\packages` | Package cache |
| `**\dist`, `**\build` | Build output |
| `**\.terraform` | Provider cache |
| `%LOCALAPPDATA%\Temp` | Temporary files |
| `%LOCALAPPDATA%\Microsoft\Windows\INetCache` | Browser cache |
| `%LOCALAPPDATA%\Google\Chrome\User Data` | Browser profile |
| `%LOCALAPPDATA%\Microsoft\Edge\User Data` | Browser profile |
| OneDrive placeholders and reparse points | Cloud-only content |
| `pagefile.sys`, `hiberfil.sys`, `swapfile.sys` | System files |
| `*.iso`, `*.vhd`, `*.vhdx` | Large images; explicit approval only |
| `%USERPROFILE%\.ssh\id_*` | Secret, blocked |
| `%USERPROFILE%\.aws\credentials` | Secret, blocked |
| `%USERPROFILE%\.kube\config` | Secret, blocked |

## Appendix D - Repository layout

```text
WorkspaceMigration/
  README.md
  DESIGN.md
  docs/
    UX.md
    APP-CATALOG.md
    OPERATIONS.md
    SECURITY.md
  schema/
    manifest.schema.json
    app.schema.json
    choices.schema.json
  src/
    Wmk.Agent/            .NET 8 agent and local API
    Wmk.Ui/               static HTML/CSS/JS
    Wmk.Core/             PowerShell 5.1 policy and orchestration modules
      Wmk.Core.psd1
      Public/
      Private/
  tests/
    Wmk.Core.Tests.ps1
    Wmk.Agent.Tests/
    fixtures/
  pipelines/
    azure-pipelines-workspace-migration.yml
    ci-validate.yml
  packaging/
    catalog/
    exceptions/
```

## Appendix E - Glossary

| Term | Meaning |
|---|---|
| Capture | Read the old workspace and write a manifest and archives to the store |
| Restore | Apply selected items from the store to the new workspace |
| Unit | A restorable group of files or settings, such as a folder or app config |
| Fingerprint | A normalized app identity built from multiple evidence sources |
| Baseline | The app and file inventory of a clean thick-image deployment |
| Coexistence | The 14-day window when both old and new workspaces are available |
| Delta sync | One-way copy of changed files from old to new during coexistence |
| Exception | An app or data item that cannot follow the normal path and needs approval |
| Crypto-shred | Delete the encryption key so the retained data is unreadable |
