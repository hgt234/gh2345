# Zero-day patch process: package and deploy with Intune and ConfigMgr

**Audience:** EUC packagers, the packaging lead, and the approvers who sign off rings and restarts.
**Scope:** the packaging and deployment of an emergency Microsoft update (MSU) when a CVE has to be patched faster than the monthly cycle. Intune is the main delivery platform. Configuration Manager (ConfigMgr/SCCM) delivers the same package to legacy devices that Intune does not manage.

## Adopting this process

This is a **living document**. The team is new to patching this way, so the process is brought in in phases and tuned after every zero-day. Every TBD, "proposed" and "for example" value in it is a starting point, expected to change once there is real data.

| Phase | What the team does | Move on when |
| --- | --- | --- |
| 1. Practice run | Take a recent, non-urgent MSU (for example, last month's .NET Framework update) through Stages 1 to 4 in the lab and Rings 1 and 2 only. Practise the source matrix, the build lookup, the exit-code table and the Intune return codes, and confirm the requirement-rule behaviour (Not applicable, no toast). | At least two packagers have each built and tested one package end to end. |
| 2. First live zero-day | Run the full process, with the packaging lead checking each stage before the next starts. Use generous timing and, unless ASAP is approved, the longer restart grace period. | The zero-day is closed and a review has been held. |
| 3. Tune after each zero-day | Hold a short review: where the time went, what failed, and which defaults need to change (target times, wave spacing, grace periods, the Go/No-Go threshold, Delivery Optimization priority). Update this document. | The timeline table can be filled in with real numbers. |
| 4. Standard practice | Use the process as the default for every zero-day. Automate parts of it (for example, MSU support in the shared PSADT template, or ring reporting) only once the manual steps are stable. | Ongoing. |

Changes to this document go through the repo: update the Markdown first, then the HTML version and the draw.io diagrams.

## The short version

1. **Source:** match every OS and patch target combination in the environment to its MSU, download each one from the Microsoft Update Catalog, and check its signature and hash.
2. **Package:** put all the MSUs in one PSADT 4.x package that picks the right one for the device's OS version. It closes blocking apps only if it must, installs silently and leaves the restart to the approved restart policy.
3. **Test locally:** install, restart, check detection, roll back and install again on a lab VM for each OS, and record the exit codes the package really returns.
4. **Rings, condensed:** set the Intune app's return codes from those exit codes, then Intune test group, then the internal IT test group (Required), then a small pilot, then a Go/No-Go call, then the existing phased groups for everyone else.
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
  P --> L[3. Local test<br/>install, restart, rollback,<br/>exit codes]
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
| 3. Local test | Lab VM per OS | none | Install, restart, detection, rollback pass; exit codes recorded | TBD |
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

This section shows **one way** to build the package: the simplest, and enough for most zero-days. The only thing that decides which MSU a device gets is its OS version (Windows 10 22H2, Windows 11 24H2, Server 2019 / 1809 and so on), so a short lookup written into the install script is all it needs. If a patch ever needs more than that (for example, a different MSU for each .NET version on the same OS), add the extra check to the lookup at that point.

### Layout (example)

All the MSUs sit at the root of `Files`. That gives one Intune app and one ConfigMgr application for the whole environment, instead of one per OS.

```text
ZeroDay-<CVE-ID>-<yyyyMMdd>/
  Invoke-AppDeployToolkit.ps1        install logic, with the OS lookup written in
  Invoke-AppDeployToolkit.exe
  PSAppDeployToolkit/                 module from the current template (do not edit)
  Files/
    windows10.0-kb<number>-x64_<hash>.msu     Windows 10 22H2
    windows11.0-kb<number>-x64_<hash>.msu     Windows 11 24H2 and 25H2
    windows10.0-kb<number>-x64_<hash>.msu     Server 2019 (1809)
docs/
  Detect-<CVE-ID>.ps1                 detection script, uploaded to Intune and ConfigMgr
  Requirement-<CVE-ID>.ps1            Intune requirement script: is this build in the lookup?
  README.md                           source matrix, hashes, KB links, test results
```

### Install logic (example)

```mermaid
flowchart TD
  A[Start: Install] --> B[Read CurrentBuild<br/>from the registry]
  B --> C{Build in the<br/>lookup?}
  C -- no --> X[Backstop only: log, exit 69001<br/>requirement rule normally<br/>marks these Not applicable]
  C -- yes --> E{Blocking processes<br/>running?}
  E -- yes --> F[Close listed processes<br/>or stop services]
  E -- no --> G
  F --> G[wusa that MSU<br/>/quiet /norestart]
  G --> H{Exit code}
  H -- 0 or 2359302 already installed --> Z[Exit 0]
  H -- 3010 --> R[Exit 3010<br/>restart via deployment]
  H -- anything else --> N[Fail with that code]
```

The lookup is keyed on the **build number**, not the version name. "22H2" is both Windows 10 (build 19045) and Windows 11 (build 22621), so the name alone can pick the wrong MSU. In the install section of `Invoke-AppDeployToolkit.ps1`:

```powershell
## One line per OS version in the source matrix: build number = MSU file name in Files.
$msuByBuild = @{
    '19045' = 'windows10.0-kb<number>-x64_<hash>.msu'   # Windows 10 22H2
    '26100' = 'windows11.0-kb<number>-x64_<hash>.msu'   # Windows 11 24H2
    '26200' = 'windows11.0-kb<number>-x64_<hash>.msu'   # Windows 11 25H2
    '17763' = 'windows10.0-kb<number>-x64_<hash>.msu'   # Server 2019 (1809)
}

$os = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$msuName = $msuByBuild[[string]$os.CurrentBuild]
if (-not $msuName) {
    Write-ADTLogEntry -Message "No MSU for build $($os.CurrentBuild) ($($os.DisplayVersion)). Nothing to install." -Severity 2
    Close-ADTSession -ExitCode 69001   # custom code: no MSU for this build, nothing changed
}

Write-ADTLogEntry -Message "Build $($os.CurrentBuild) ($($os.DisplayVersion)): installing $msuName."
Start-ADTProcess -FilePath "$([System.Environment]::SystemDirectory)\wusa.exe" `
    -ArgumentList "`"$(Join-Path -Path $adtSession.DirFiles -ChildPath $msuName)`" /quiet /norestart" `
    -WindowStyle Hidden -SuccessExitCodes 0, 2359302 -RebootExitCodes 3010
```

Notes on the example:

- **Exit codes.** 2359302 (0x240006) means the update is already installed, so it counts as success. 3010 is a restart code. Anything else, including 0x80240017 (not applicable, usually the wrong MSU for that build), fails the install with that code.
- **Why not `Install-ADTMSUpdates`.** It takes a folder rather than one file, ignores every wusa exit code (so it never returns 3010), and PSADT 4.1.8 marks it as deprecated, to be removed in 4.2.0.
- **Server 2025 and Windows 11 24H2 share build 26100.** If you have both and they need different MSUs, add the `InstallationType` value (`Client` or `Server`) from the same registry key to the lookup.
- **ARM64.** The example assumes x64 only. If you have ARM64 devices, their MSUs differ: add the architecture to the lookup.
- **Devices with no line in the lookup should never run the package.** The Intune requirement rule (below) is expected to give them the status **Not applicable** (to be confirmed in Ring 1): no failure, no notification to the user, and they are listed in the app's install status report. If the package does run on such a device (for example, the requirement script and the lookup have got out of step), it logs a warning and exits with the custom code **69001** without running wusa. PSADT reserves 60000 to 68999 for its own exit codes and recommends 69000 to 69999 for custom codes in the deployment script. 69001 is a backstop: it never restarts the device, and seeing it means the two lists need fixing.

What the package must do:

- **Install silently.** The Intune and ConfigMgr command line is `Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Silent`. In Silent mode the user sees no prompts.
- **Close app dependencies only when the KB or the lab test shows they block the install.** Use the template's close-apps step with an explicit process list. On a server running IIS, stop `W3SVC` and `WAS` before the install and start them again after it. Do not try to close every process that uses the patch target on a workstation: files in use are replaced at the next restart, and wusa returns 3010.
- **Never restart from the package.** The package passes `/norestart` to wusa and does not use PSADT's restart prompt. Intune is the control plane for restarts (ConfigMgr for legacy devices): the app's return codes and each assignment's grace period decide when the device restarts (Stage 4 and Stage 5).
- **Return the real code.** The package should exit 3010 when wusa asks for a restart, so Intune and ConfigMgr can apply the restart policy. Confirm this in the local test: the restart behaviour depends on it.
- **Log** to the PSADT default location, `C:\Windows\Logs\Software`, as the packager playbook requires. Also keep the CBS log path in the README for support.
- **Uninstall (rollback):** `wusa.exe /uninstall /kb:<number> /quiet /norestart`, with the KB for the device's build. Some updates cannot be removed. If the lab test shows this one cannot, write that on the ticket before Ring 1, because the rollback plan changes to "fix forward".

### Detection (example)

The simplest detection uses the same build lookup, with the KB number instead of the file name:

```powershell
$kbByBuild = @{ '19045' = 'KB<number>'; '26100' = 'KB<number>'; '26200' = 'KB<number>'; '17763' = 'KB<number>' }
$build = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuild
$kb = $kbByBuild[[string]$build]
if ($kb -and (Get-HotFix -Id $kb -ErrorAction SilentlyContinue)) { Write-Output "$kb installed"; exit 0 }
exit 1
```

- It writes a line to STDOUT and exits 0 only when the device is patched. Intune and ConfigMgr both read that as installed, so one script serves both.
- A later cumulative update can replace this KB, and then the check stops finding it. That does not matter during the zero-day rollout. If the app will stay assigned for months, check instead that one file from the KB's "File information" list is at or above the fixed version.

### Requirement rule (example)

Devices whose OS build has no MSU are handled by Intune before the package runs, so they fail gracefully: Intune is expected to mark them **Not applicable** instead of failed, with nothing shown to the user. Add this script to the app as a requirement rule, with the same build list as the package:

```powershell
## Same build list as the package. Intune requirement rule: output String, operator Equals, value Applicable.
$builds = @('19045', '26100', '26200', '17763')
$build = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuild
if ($builds -contains [string]$build) { Write-Output 'Applicable' } else { Write-Output 'NotApplicable' }
```

In the app's **Requirements**, add a script requirement: output data type **String**, operator **Equals**, value **Applicable**. Keep the build list in step with the package lookup: when a line is added to one, add it to the other.

**Expected behaviour, to be confirmed.** Microsoft documents that a script requirement compares the script's output (STDOUT) with the value set in the rule when the script exits 0, and that **Not Applicable** is an app install status. It does not spell out that a device failing the requirement is reported as Not applicable, that the user gets no notification for it, or that the requirement is checked before detection and install. That is the behaviour widely seen in practice, and Ring 1 confirms it (Stage 4). If it turns out different, the 69001 backstop still means the device is never restarted.

**Tracking them:** open the app in Intune, go to **Device install status**, and filter on **Not applicable**. The list shows each device and its OS version, so you can see which builds are missing an MSU. Review it after each ring. If a build there should be patched, add its MSU to the package and its build to both lists. On a device, `AppWorkload.log` in `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs` shows the requirement result.

**Exit:** packaging lead has reviewed the package (a second-packager review, as in the packager playbook, compressed to the same day). The `.intunewin` and the ConfigMgr source folder are on the filer.

## Stage 3: Local test

**Entry:** reviewed package. One lab VM (checkpoint taken) for each OS version in the lookup, or at least one per OS family when time is short. Run every test as SYSTEM, the way Intune and ConfigMgr run it.

| Test | Pass when |
| --- | --- |
| Install, silent | No UI; PSADT log shows the right build and MSU; exit 0 or 3010 |
| Detection before restart | Matches what the KB says: some fixes only show after the restart |
| Restart | Device comes back; no rollback of the update at boot |
| Detection after restart | Patched |
| Functional check | An app that uses the patch target still starts (on a server, the sites or services it hosts) |
| Rollback | Uninstall exits 0 or 3010; after restart, detection says not patched |
| Re-install | Works after the rollback |
| Already patched | A second install exits 0 (wusa reports 2359302, already installed) |
| Build not in the lookup | The requirement script outputs NotApplicable. Run directly, the package logs 'no MSU for this build' and exits 69001 without running wusa, with no dialog |

Revert the checkpoint between tests. Attach the logs to the ticket.

### Validate the exit codes

Stage 4 sets the Intune return codes from what the package really returns, so record the codes here, before Ring 1. Run each case as SYSTEM (`psexec -s` or a scheduled task, as in the packager playbook) and capture the package's own exit code:

```powershell
$run = Start-Process -FilePath '.\Invoke-AppDeployToolkit.exe' -ArgumentList '-DeploymentType Install -DeployMode Silent' -Wait -PassThru
$run.ExitCode
```

Compare it with the wusa exit code that `Start-ADTProcess` writes to the PSADT log.

| Case | How to produce it | wusa code (PSADT log) | Package should exit | Observed |
| --- | --- | --- | --- | --- |
| Install, restart needed | Fresh install from the checkpoint | 3010 | 3010 | |
| Install, no restart needed | Only if the KB says no restart | 0 | 0 | |
| Already installed | Install again after the restart | 2359302 | 0 | |
| Build not in the lookup | VM with an OS version that has no line | wusa not run | 69001 | |
| Wrong MSU | Point one lookup line at another OS's MSU, on a throwaway checkpoint | 0x80240017 (-2145124329) | A failure code, not 0 | |
| Uninstall | Rollback test | 0 or 3010 | 0 or 3010 | |

Put the completed table on the ticket. If the package exits 0 where wusa returned 3010, the restart code is being lost. Intune still controls the restart: in Stage 4, set return code 0 to **Hard reboot** as well, and note it on the ticket.

**Exit:** all tests pass on every OS version tested, and the exit-code table is complete and matches the "Package should exit" column. A failure goes back to Stage 2.

## Stage 4: Deployment rings

### Intune app settings

| Setting | Value |
| --- | --- |
| App type | Windows app (Win32), the `.intunewin` from Stage 2 |
| Install / uninstall command | `Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Silent` / `... -DeploymentType Uninstall -DeployMode Silent` |
| Install behaviour | System |
| Device restart behaviour | Determine behaviour based on return codes |
| Return codes | Set from the validated exit codes (next section). Default for a zero-day: 0 Success, 1707 Success, 3010 **Hard reboot**, 1641 Hard reboot, 1618 Retry |
| Requirement rule | `Requirement-<CVE-ID>.ps1`, output String Equals Applicable. Devices with no MSU show **Not applicable** |
| Detection rule | `Detect-<CVE-ID>.ps1` |
| Assignment | Required, availability and deadline **As soon as possible**; Delivery Optimization priority per ring (below) |
| End user notifications (assignment) | **Show toast notifications for computer restarts**: users should see the restart countdown, but no install toasts (confirm in Ring 1) |

### Set the Intune return codes for the restart

Before Ring 1, edit the Intune app's return codes (the app's **Properties**, **Program**, **Return codes**) so they match the exit-code table from Stage 3 and the restart decision from Stage 5:

1. Every code the package returns on success (normally 0) is **Success**, unless item 3 applies.
2. **3010 is Hard reboot** when the restart is enforced with the assignment's grace period (the Stage 5 default). Leave it as **Soft reboot** only if the restart is left to the user.
3. **If Stage 3 showed the 3010 is lost** (the package exits 0 where wusa returned 3010), set **0 to Hard reboot** too. Every successful install then restarts with the assignment's grace period. Devices that are already patched are not affected: detection finds them, so Intune never runs the install. Devices with no MSU in the lookup are not affected either: the requirement rule keeps them out (item 5).
4. 1641 stays **Hard reboot**.
5. **69001 is not added** to the return codes. With the requirement rule in place it should never appear. If it does, the requirement script and the package lookup are out of step: fix them and upload the package again. It never restarts the device.
6. Any other code seen in the test, such as a wusa failure code or a PSADT 600xx code, stays a **failure**. Do not map a failure to Success to make a ring look green.
7. The timing of the restart is set per ring on the assignment: grace period, countdown dialog and snooze (Stage 5).

Return codes belong to the app, so they apply to every ring at once. Set them before Ring 1 and change them mid-rollout only if the restart decision changes; record any change on the change record. In ConfigMgr, set the same mapping on the deployment type's **Return Codes** tab.

### Delivery Optimization priority

Each Required assignment has a **Delivery Optimization priority**: content download in **background** (the default) or **foreground**. It only changes how fast the content downloads, not when Intune installs the app or when the device restarts.

- **Background:** the download gives way to other network traffic. By default Delivery Optimization aims to use no more than 45% of the available bandwidth. Slower, but users do not notice it.
- **Foreground:** the download is treated like one the user started. By default Delivery Optimization aims to use up to 90% of the available bandwidth, so it competes with the user's other traffic. Faster, but users on slow links can feel it.

| Ring | Priority |
| --- | --- |
| Rings 1 to 3 | **Foreground.** Small groups, and the aim is speed. |
| Ring 4, component MSU (for example .NET Framework, usually small) | **Foreground.** The package is small, so the impact on users is low. |
| Ring 4, OS cumulative update (often over 1 GB) | **Background** for the large waves, unless peer sharing or a Connected Cache covers the busy sites. Every device in a wave pulls the content at once. |

Any Delivery Optimization bandwidth limits already set by policy still apply, for foreground and background downloads separately. Check for Group Policy Delivery Optimization settings that conflict with Intune's: they have been reported to leave Win32 app downloads stuck at 0 bytes.

Intune checks for Win32 app changes about once an hour. To speed up a ring, use the bulk **Sync** device action on its devices after you assign it.

### Ring gates

- **Ring 1, Intune test group:** the packager's test devices, Required. Exit: Installed on every device, detection correct before and after the restart, nothing unexpected in the logs. Also put one test device whose build is **not** in the lookup into Ring 1, and confirm: it shows **Not applicable** in Device install status, the user gets no toast, there is no PSADT log for the package on it, and `AppWorkload.log` shows the requirement result. Record the result on the ticket; once confirmed, note it in this document.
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

To keep it simple, the restart is always enforced the same way, in Intune: return code 3010 on the Intune app is set to **Hard reboot** (and 0 as well, if Stage 3 showed the 3010 is lost), and the **restart grace period** on the assignment decides how long users have before the restart. Only the length of the grace period changes, depending on what the change approver agrees.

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

- **Return codes belong to the app; grace periods belong to the assignment.** Set 3010 to Hard reboot once, before Ring 1, after the exit codes are validated (Stage 3) and the return codes are set (Stage 4). Each ring's assignment can then have its own grace period.
- **The grace period starts when the install finishes on each device, not at a set time.** A device that installs at 10:00 with a 4-hour grace period restarts at about 14:00. If the restart has to happen at a specific time (for example, after business hours), there are two options. Set the assignment's installation deadline so the installs finish late in the day. Or keep 3010 as Soft reboot and use an Intune Remediation scheduled to run **Once** at that date and time to restart the devices still pending.
- **Intune is the control plane for restarts.** The package never restarts the device and PSADT's restart prompt is not used. Restarts come only from the Intune app's return codes and each assignment's grace period (the deployment's restart settings in ConfigMgr for legacy devices).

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
| Return codes | The same mapping as the Intune app, from the validated exit codes (Stage 4) |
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

1. **Source.** From the MSRC table for CVE-2026-142748, build the source matrix (the patch target is .NET Framework): Windows 11 24H2/25H2 (.NET 4.8.1), Windows 10 22H2 and each Server version in the environment, with the KB number for each from its KB page. Windows 10 22H2 has two MSUs here, one for .NET 4.8 and one for 4.8.1. If all your Windows 10 devices are on the same .NET version, one line in the lookup covers them. If they are mixed, this is the case for adding a .NET version check to the lookup.
2. **Decide the OS update route.** For CVE-2026-105519, decide whether KB5143579 goes out through Windows Update for Business (expedite) or as a package. Record the choice on the ticket.
3. **Package.** One PSADT package, with the MSUs at the root of `Files` and one lookup line per OS build. Close no processes on workstations. On IIS servers, stop and start `W3SVC` and `WAS` around the install.
4. **Rings.** Servers running IIS with classic ASP.NET carry the risk, so security may ask that they go first. Use the ConfigMgr or server-patching rings for those, with the same package. Workstations follow the Intune rings.
5. **Restart.** The KB says a restart is needed if files are in use, and CVE-2026-105519 is exploited, so ask for ASAP approval. If it is refused, install during the day with the longer grace period that was approved.
6. **Beyond patching (servers):** security should check for exposed ASP.NET machine keys on IIS servers. Rotating the keys does not remove a compromise that has already happened. This is a security task, not a packaging task, but the ticket should show it was handed over.

## Records

On the ticket and the change: CVE and KB list, the source matrix with hashes, Stage 3 results and logs, each ring's install numbers when it closed (including the Not applicable list), the Go/No-Go decision, the restart path and approver, and the final count of devices patched and restarted.

## Sources

- Microsoft Security Update Guide (MSRC) for the CVE's KB table: `msrc.microsoft.com/update-guide`
- Microsoft Update Catalog: `catalog.update.microsoft.com`
- PSAppDeployToolkit 4.1.8 source: `Start-ADTProcess` (`-SuccessExitCodes`, `-RebootExitCodes`) and `Install-ADTMSUpdates` (deprecated)
- Microsoft Learn: "Add and assign Win32 apps" (script requirements, Step 3), "Win32 app management" (end user notifications), "Monitor app information and assignments" (Not Applicable status)
- Example CVE details: The Hacker News (9 Dec 2026, CVE-2026-142748), heise (CVE-2026-105519, KB5143579)
