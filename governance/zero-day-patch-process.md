# Zero-day patch process: package and deploy with Intune and ConfigMgr

**Audience:** EUC packagers, the packaging lead, and the approvers who sign off rings and restarts.
**Scope:** the packaging and deployment of an emergency Microsoft update (MSU) when a CVE has to be patched faster than the monthly cycle. Intune is the main delivery platform. Configuration Manager (ConfigMgr/SCCM) delivers the same package to legacy devices that Intune does not manage.

## The short version

1. **Source:** match every OS and patch target combination in the environment to its MSU, download each one from the Microsoft Update Catalog, and check its signature and hash.
2. **Package:** put all the MSUs in one PSADT 4.x package that picks the right one for the device. It closes blocking apps only if it must, installs silently and leaves the restart to the approved restart policy.
3. **Test locally:** install, restart, check detection, roll back and install again on a lab VM for each OS.
4. **Rings, condensed:** Intune test group, then the internal IT test group (Required), then a small pilot, then a Go/No-Go call, then the existing phased groups for everyone else.
5. **Restart:** the KB article says whether a restart is needed. 3010 is set to Hard reboot and the Intune grace period controls the timing. For a zero-day, ask for approval to restart as soon as possible (short grace period). Without that approval, install now with a longer grace period (+4 hours, or as approved).
6. **Legacy:** the same PSADT source and detection script become a ConfigMgr application, deployed to collections that mirror the Intune rings.

## Roles

| Role | Does |
| --- | --- |
| Security / vulnerability management | Declares the zero-day, gives the CVE and severity, and says whether it is exploited (for example, listed in CISA KEV). Signs the Go/No-Go. |
| Packager | Sources the MSUs, builds and tests the package, and moves it through the rings. |
| Packaging lead | Reviews the package before Ring 1 and runs the Go/No-Go call. |
| Change approver (emergency CAB) | Approves the emergency change and the restart grace period (ASAP or longer). |
| Service desk | Gets the user notice and the known-issue notes before the pilot ring starts. |

## End-to-end flow

```mermaid
flowchart LR
  T[Zero-day declared<br/>CVE + KB list] --> S[1. Source MSUs<br/>source matrix]
  S --> P[2. Build PSADT package<br/>silent, no auto-restart]
  P --> L[3. Local test<br/>install, restart, rollback]
  L -- fails --> P
  L --> R1[Ring 1: Intune test group]
  R1 -- fails --> P
  R1 --> R2[Ring 2: Internal IT test<br/>Required]
  R2 -- fails --> P
  R2 --> R3[Ring 3: Small pilot]
  R3 --> G{Go / No-Go}
  G -- No-Go --> P
  G -- Go --> R4[Ring 4: Phased groups<br/>compressed]
  P -. same source .-> CM[ConfigMgr application<br/>legacy collections]
```

## Condensed ring timeline

T0 is when security declares the zero-day and Microsoft has published the update. Target times are **TBD**: they will be set once there is data from real zero-day runs, and agreed with the change approver.

| Stage | Audience | Intune assignment | Exit check | Target time |
| --- | --- | --- | --- | --- |
| 1. Source + 2. Package | Packager | none | MSUs verified, package reviewed | TBD |
| 3. Local test | Lab VM per OS | none | Install, restart, detection, rollback all pass | TBD |
| Ring 1: Intune test | Packager test devices | Required | Intune shows Installed on every test device; detection correct after restart | TBD |
| Ring 2: Internal IT test | IT staff devices | Required, deadline ASAP | Installed rate and no blocking issues after one working session | TBD |
| Ring 3: Small pilot | Existing pilot group | Required, deadline ASAP | Go/No-Go criteria (below) | TBD |
| Ring 4: Broad | Existing phased groups (10 / 30 / 60) | Required, one group at a time | Install rate tracked to closure | TBD |

The phased groups come from [PhasedRollout](../PhasedRollout/README.md). In the zero-day process the waves run closer together than in a normal release; the spacing is TBD. Watch each wave's install status before releasing the next.

## Stage 1: Source the right MSUs

**Entry:** a CVE ID and the KB articles Microsoft lists for it.

The **patch target** is what the fix applies to: the OS itself, or a component that Microsoft updates separately from the OS (for example .NET Framework).

1. **Read the CVE's Security Updates table** on the MSRC Security Update Guide. Every row gives a product (the OS version and, where it applies, the patch target and its version), the KB number and whether a restart is required. Keep this table: it is the source for everything below.
2. **Build the source matrix.** List every OS version and patch target version in the environment that the CVE affects, one row per combination:
   - Intune: device OS versions from the Intune devices list or the Graph `managedDevices` `osVersion` property.
   - ConfigMgr: a query or collection on OS version for legacy devices.
   - Patch target version: from device inventory, or the version check the vendor documents for that component.
3. **Map each row of the matrix to one MSU.** Microsoft can ship a separate MSU for each OS version, and sometimes a separate MSU for each patch target version on the same OS. A row needs both the OS version and the patch target version, not just the OS.
4. **Download** each MSU from the Microsoft Update Catalog (`catalog.update.microsoft.com`) by its KB number. Check the title for the OS version and architecture (x64, ARM64) before you download it.
5. **Verify** each file: `Get-AuthenticodeSignature` must return `Valid` with a Microsoft signer. Record the SHA-256 (`Get-FileHash`) on the ticket and copy the files to the filer path for the package.
6. **Read each KB article's "Restart requirement", "Known issues" and "File information" sections.** You need the restart answer for Stage 5, the known issues for the service desk, and one patched file and its version for detection.

**Exit:** every row of the matrix has an MSU on the filer with a recorded hash, or a written reason why it has none (unsupported OS, not affected).

### Component update or OS cumulative update?

Some zero-days are fixed only in the OS cumulative update (LCU), not in a separate MSU for the patch target. An LCU can be packaged the same way, but it is large and its install is slow. For Intune-managed devices, also ask whether the Windows Update for Business **expedite quality update** policy gets the fix out faster than a package. Decide this at Stage 1 and record the choice on the ticket.

## Stage 2: Build the package (PSADT 4.x)

**Entry:** Stage 1 complete. Workspace staged on a clean packaging VM (Play 2 of the packager playbook).

### Layout

One package holds every MSU, in one folder per matrix row. The install script reads the device's OS build and patch target version and installs only from the matching folder. That gives one Intune app and one ConfigMgr application for the whole environment, instead of one per OS.

```text
ZeroDay-<CVE-ID>-<yyyyMMdd>/
  Invoke-AppDeployToolkit.ps1        install, uninstall, repair logic
  Invoke-AppDeployToolkit.exe
  PSAppDeployToolkit/                 module from the current template (do not edit)
  Files/
    Win11-24H2-x64-<target-version>/  one folder per matrix row
      windows11.0-kb<number>-x64_<hash>.msu
    Win10-22H2-x64-<target-version>/
    Server2019-x64-<target-version>/
  SupportFiles/
    PatchMap.psd1                     OS build + patch target version -> folder, KB, fixed file version
docs/
  Detect-<CVE-ID>.ps1                 detection script, uploaded to Intune and ConfigMgr
  Requirement-<CVE-ID>.ps1            Intune requirement script: is this device in the map?
  README.md                           matrix, hashes, KB links, test results
```

`PatchMap.psd1` is the only place the matrix lives. The install, detection and requirement scripts all read it, so a corrected KB is changed in one place.

### Install logic

```mermaid
flowchart TD
  A[Start: Install] --> B[Read OS build, UBR, arch<br/>and patch target version]
  B --> C{Row in PatchMap?}
  C -- no --> X[Log 'not applicable'<br/>exit 0, detection decides]
  C -- yes --> D{Fixed file version<br/>already present?}
  D -- yes --> Y[Log 'already patched'<br/>exit 0]
  D -- no --> E{Blocking processes<br/>running?}
  E -- yes --> F[Close listed processes<br/>or stop services]
  E -- no --> G
  F --> G[Install MSU from row folder<br/>wusa /quiet /norestart]
  G --> H{Exit code}
  H -- 0 --> Z[Exit 0]
  H -- 3010 --> R[Exit 3010<br/>restart via deployment]
  H -- 0x240006 already installed --> Z
  H -- 0x80240017 not applicable --> N[Log + exit with failure<br/>map row is wrong]
  H -- other --> E2[Log + exit with code]
```

What the package must do:

- **Install silently.** The Intune and ConfigMgr command line is `Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Silent`. In Silent mode the user sees no prompts.
- **Install only the matching MSU.** PSADT's `Install-ADTMSUpdates` installs every MSU it finds under the folder it is given, so point it at the matching row folder, never at `Files` itself. It skips a KB that `Test-ADTMSUpdates` reports as already installed.
- **Close app dependencies only when the KB or the lab test shows they block the install.** Use the template's close-apps step with an explicit process list. On a server running IIS, stop `W3SVC` and `WAS` before the install and start them again after it. Do not try to close every process that uses the patch target on a workstation: files in use are replaced at the next restart, and wusa returns 3010.
- **Do not restart by default.** The package passes `/norestart` to wusa. The restart is controlled in one place, chosen in Stage 5: normally the Intune grace period (or ConfigMgr restart settings), or PSADT's restart prompt in the package. Never both.
- **Return the real code.** Exit 3010 when the MSU asks for a restart, so Intune and ConfigMgr can apply the restart policy. Confirm this in the local test: the restart behaviour depends on it.
- **Log** to the PSADT default location, `C:\Windows\Logs\Software`, as the packager playbook requires. Also keep the CBS log path in the README for support.
- **Uninstall (rollback):** `wusa.exe /uninstall /kb:<number> /quiet /norestart` for the device's row. Some updates cannot be removed. If the lab test shows this one cannot, write that on the ticket before Ring 1, because the rollback plan changes to "fix forward".

### Detection

Detect the **fix**, not the KB. A later cumulative update supersedes this one and the KB number disappears, but the patched file stays at the fixed version or higher.

- Primary: the file version of one file from the KB's "File information" list (for the .NET example, `System.Web.dll` under `%WINDIR%\Microsoft.NET\Framework64\v4.0.30319`) is at least the fixed version for the device's row.
- Fallback: `Get-HotFix -Id KB<number>` when the KB has no usable file list.
- The script writes a line to STDOUT and exits 0 only when the device is patched. Intune and ConfigMgr both read that as "installed", so one script serves both.

### Requirement rule (Intune)

Add `Requirement-<CVE-ID>.ps1` as a requirement rule. Devices that are not in the map then show **Not applicable** instead of **Failed**, and the failure count in each ring stays honest.

**Exit:** packaging lead has reviewed the package (a second-packager review, as in the packager playbook, compressed to the same day). The `.intunewin` and the ConfigMgr source folder are on the filer.

## Stage 3: Local test

**Entry:** reviewed package. One lab VM (checkpoint taken) for each OS row in the matrix, or at least one per OS family when time is short. Run every test as SYSTEM, the way Intune and ConfigMgr run it.

| Test | Pass when |
| --- | --- |
| Install, silent | No UI; PSADT log shows the right row folder; exit 0 or 3010 |
| Detection before restart | Matches what the KB says: some fixes only show after the restart |
| Restart | Device comes back; no rollback of the update at boot |
| Detection after restart | Patched |
| Functional check | An app that uses the patch target still starts (on a server, the sites or services it hosts) |
| Rollback | Uninstall exits 0 or 3010; after restart, detection says not patched |
| Re-install | Works after the rollback |
| Already patched | A second install exits 0 without running wusa |
| Wrong OS | On a device with no row, the requirement script returns not applicable |

Revert the checkpoint between tests. Attach the logs to the ticket.

**Exit:** all tests pass on every OS row tested. A failure goes back to Stage 2.

## Stage 4: Deployment rings

### Intune app settings

| Setting | Value |
| --- | --- |
| App type | Windows app (Win32), the `.intunewin` from Stage 2 |
| Install / uninstall command | `Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Silent` / `... -DeploymentType Uninstall -DeployMode Silent` |
| Install behaviour | System |
| Device restart behaviour | Determine behaviour based on return codes |
| Return codes | 0 Success, 1707 Success, 3010 **Hard reboot** (the assignment's grace period sets the timing; see Stage 5), 1641 Hard reboot, 1618 Retry |
| Requirement rule | `Requirement-<CVE-ID>.ps1` |
| Detection rule | `Detect-<CVE-ID>.ps1` |
| Assignment | Required, availability and deadline **As soon as possible**, Delivery Optimization priority **foreground** |

Intune checks for Win32 app changes about once an hour. To speed up a ring, use the bulk **Sync** device action on its devices after you assign it.

### Ring gates

- **Ring 1, Intune test group:** the packager's test devices, Required. Exit: Installed on every device, detection correct before and after the restart, nothing unexpected in the logs.
- **Ring 2, internal IT test group:** Required. Leave it for at least one working session so IT staff use their devices normally. Exit: no blocking issue reported, and the install rate is climbing with no repeated error code.
- **Ring 3, small pilot:** the existing pilot group, Required. Give the service desk the user notice and the known issues first.
- **Go/No-Go:** the packaging lead runs it with security and the change approver. Proposed criteria, to agree once and reuse:
  - Install success in the pilot at or above the agreed threshold (proposed: 95% of devices that have checked in).
  - No failure code that repeats on more than a handful of devices without an explanation.
  - No business-impacting incident raised against the pilot.
  - The restart policy for Ring 4 is approved (Stage 5).
  - Record the decision, the numbers and the attendees on the change.
- **Ring 4, broad:** assign the existing phased groups in order (10%, then 30%, then 60%), with the spacing agreed for this CVE (TBD). Before each wave, check the previous one's install status. Stop releasing waves if the failure pattern changes.

## Stage 5: Restart decision

The KB article's "Restart requirement" section says whether a restart is needed. If it says the update may need one, plan as though it always does. The device is not protected until it has restarted.

To keep it simple, the restart is always enforced the same way: return code 3010 on the Intune app is set to **Hard reboot**, and the **restart grace period** on the assignment decides how long users have before the restart. Only the length of the grace period changes, depending on what the change approver agrees.

```mermaid
flowchart TD
  A[KB: restart required?] -- no --> N[No restart needed<br/>3010 not expected]
  A -- yes or 'may' --> B[Request approval to<br/>restart ASAP]
  B --> C{Approved?}
  C -- yes --> D[Short grace period<br/>e.g. 60 min]
  C -- no --> E[Longer grace period<br/>+4 h or +x h as approved]
  D --> H[Intune: 3010 = Hard reboot<br/>countdown, one snooze]
  E --> H
  H --> T[Track: patched AND restarted]
  N --> T
```

| Setting | ASAP approved | ASAP not approved |
| --- | --- | --- |
| Return code 3010 (on the app) | Hard reboot | Hard reboot |
| Restart grace period (on the assignment) | Short, for example 60 minutes | Longer: +4 hours, or +x hours as approved |
| Countdown dialog before the restart | On, for example 15 minutes | On, for example 15 minutes |
| Snooze | At most one | At most one |
| ConfigMgr | Allow the restart outside maintenance windows | Restart in the next maintenance window |

For a zero-day, **ask for approval to restart as soon as possible** by default.

Things to know:

- **Return codes belong to the app; grace periods belong to the assignment.** Set 3010 to Hard reboot once, before Ring 1. Each ring's assignment can then have its own grace period.
- **The grace period starts when the install finishes on each device, not at a set time.** A device that installs at 10:00 with a 4-hour grace period restarts at about 14:00. If the restart has to happen at a specific time (for example, after business hours), there are two options. Set the assignment's installation deadline so the installs finish late in the day. Or keep 3010 as Soft reboot and use an Intune Remediation scheduled to run **Once** at that date and time to restart the devices still pending.
- **PSADT can control the restart instead** (its restart prompt and countdown in the package). Use either PSADT or the Intune grace period for a deployment, never both, and record which on the change.

**Exit:** the change record shows the grace period used and who approved it. The ring report counts a device as done only when it is **patched and restarted**.

## Stage 6: ConfigMgr for legacy devices

The ConfigMgr application is built from the same PSADT source folder, so it is not a second package to test from scratch.

```mermaid
flowchart LR
  SRC[PSADT source folder<br/>on the filer] --> IW[.intunewin] --> IA[Intune Win32 app<br/>Entra groups as rings]
  SRC --> CA[ConfigMgr application<br/>script installer] --> CC[Collections as rings]
  DET[Detect-CVE.ps1] --> IA
  DET --> CA
```

| ConfigMgr setting | Value |
| --- | --- |
| Deployment type | Script installer; content location is the PSADT source folder |
| Install / uninstall | The same command lines as Intune |
| Detection | Script, the same `Detect-<CVE-ID>.ps1` (STDOUT output plus exit 0 means installed) |
| Return codes | 3010 soft reboot (the default list already has it) |
| Install behaviour | Install for system, whether or not a user is logged on |
| Deployment | Required, deadline as soon as possible; restart setting from Stage 5 |
| Rings | Collections that mirror the Intune rings: test, IT, pilot, then phased waves |

Run one legacy test device through Stage 3 before Ring 1 on the ConfigMgr side. ConfigMgr rings follow the same gates and the same Go/No-Go.

If the MSU is already in the WSUS catalogue that ConfigMgr syncs, a software update deployment can be faster than an application. Use it if it is, and keep the same rings.

## Worked example: .NET Framework, December 2026

This is the update the team packaged most recently. It shows where the time goes.

**The CVEs:**

- **CVE-2026-142748 ("NemesIIS"):** ASP.NET code injection in .NET Framework 3.5 and 4.6.2 to 4.8.1, CVSS 9.8, fixed on Patch Tuesday, 8 December 2026. ASP.NET Core and .NET 5+ are not affected. Windows Server 2016 to 2025 and a range of Windows 10 and 11 releases are affected. A restart is needed when framework files are in use.
- **CVE-2026-105519:** IIS flaw, CVSS 8.1, exploited before the fix, added to CISA KEV, fixed out-of-band on 10 December 2026. This one ships in the OS update (KB5143579 for Windows 11 24H2, 25H2 and 26H2), not in a .NET MSU. Both updates are needed: the out-of-band update does not replace the .NET Framework update.

**How the process applies:**

1. **Source.** From the MSRC table for CVE-2026-142748, build the source matrix (the patch target is .NET Framework): Windows 11 24H2/25H2 (.NET 4.8.1), Windows 10 22H2 (4.8 or 4.8.1, two different MSUs), and each Server version in the environment. Fill in the KB number and the fixed `System.Web.dll` version for each row from its KB page. Check which .NET Framework version a sample of Windows 10 devices has, because the right Windows 10 MSU depends on it.
2. **Decide the OS update route.** For CVE-2026-105519, decide whether KB5143579 goes out through Windows Update for Business (expedite) or as a package. Record the choice on the ticket.
3. **Package.** One PSADT package, one row folder per MSU. Close no processes on workstations. On IIS servers, stop and start `W3SVC` and `WAS` around the install.
4. **Rings.** Servers running IIS with classic ASP.NET carry the risk, so security may ask that they go first. Use the ConfigMgr or server-patching rings for those, with the same package. Workstations follow the Intune rings.
5. **Restart.** The KB says a restart is needed if files are in use, and CVE-2026-105519 is exploited, so ask for ASAP approval. If it is refused, install during the day with the longer grace period that was approved.
6. **Beyond patching (servers):** security should check for exposed ASP.NET machine keys on IIS servers. Rotating the keys does not remove a compromise that has already happened. This is a security task, not a packaging task, but the ticket should show it was handed over.

## Records

On the ticket and the change: CVE and KB list, the source matrix with hashes, Stage 3 results and logs, each ring's install numbers when it closed, the Go/No-Go decision, the restart path and approver, and the final count of devices patched and restarted.

## Sources

- Microsoft Security Update Guide (MSRC) for the CVE's KB table: `msrc.microsoft.com/update-guide`
- Microsoft Update Catalog: `catalog.update.microsoft.com`
- PSAppDeployToolkit 4 reference: `Install-ADTMSUpdates`, `Test-ADTMSUpdates`
- Example CVE details: The Hacker News (9 Dec 2026, CVE-2026-142748), heise (CVE-2026-105519, KB5143579)
