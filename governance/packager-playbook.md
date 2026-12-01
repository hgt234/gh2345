# Application Packaging Playbook (Packagers)

Dec 1, 2026 · @KITS

## How to use this playbook

Every approved Windows app reaches a laptop as a PSADT 4.x package delivered by Intune (or the approved RMM), never through a local admin install. This playbook is the step-by-step run for packagers. Each play has an entry condition, the steps, and an exit check; do not start a play until the previous exit check passes.

The package is its own documentation. The scripts, detection logic and the AI skill output in the package repo are the record; this playbook only tells you how to produce them consistently.

### Standards at a glance

| Standard | Rule |
| --- | --- |
| Delivery | Intune Win32 app (or approved RMM). No local admin grants to get an app installed (developers excluded; approved exceptions apply). |
| Wrapper | PSADT 4.x, current template from the repo. No raw MSI/EXE deployments. |
| Build host | Clean, single-use VM (Hyper-V checkpoint or org-hosted packaging VM), reverted after every package. |
| Source of truth for code | Package repo: scripts, detection, requirements, metadata, AI output. |
| Source of truth for binaries | Filer `\\XYZ\` (installers and `.intunewin`). Never commit binaries to the repo. |
| Freeware | Available to All Users once approved. |
| Licensed | Available to an app-specific directory group. App owner and ITSM own membership; EUC owns delivery. |
| Required installs | Only with EUC approval recorded on the ticket. |
| Under 10 users | May stay a manual (remote-assisted) install if the ROI decision says so. See Play 1. |
| AI assistance | The AI skill drafts; a packager reviews, tests and owns every line. |
| SLA | 5 business days from approval for standard packages; complex packages get a date at triage. |

## Workflow overview

```mermaid
flowchart LR
  A[1. ServiceNow request<br/>Requestor] --> B[2. Approval<br/>Approver TBD]
  B --> C[3. Triage<br/>Definition of ready]
  C -- info missing --> A
  C --> D[4. Clean VM staged<br/>PSADT 4.x template]
  D --> E[5. AI skill draft<br/>Packager reviews]
  E --> F[6. Local test<br/>As SYSTEM, revert]
  F --> G[7. Intune test group<br/>Install, uninstall, upgrade]
  G --> H[8. UAT<br/>Owner signs off]
  F -- fails --> E
  G -- fails --> E
  H -- packaging defect --> E
  H -- signed off --> I[9. Change control<br/>Where required]
  I --> J[10. Production<br/>Available or required]
```

Work enters only through an approved ServiceNow request. Missing information goes back to the requestor, and any failed test or packaging defect found in UAT returns to the build step. Plays 1 to 7 below follow this flow; manual installs for small apps branch off at triage (Play 1).

## Play 1: Intake triage and definition of ready

**Entry:** a ServiceNow packaging request in the EUC queue with approval from the app approver (TBD) recorded. Unapproved requests are not visible to the packaging team and must not be worked.

**Goal:** decide within 1 business day whether the request is Ready, needs information, or is a manual install.

1. Check the request against the definition of ready below. Anything missing goes back to the requestor in one consolidated question, and the ticket moves to *Awaiting requestor*. The SLA clock pauses while it waits.
2. Check the repo for an existing package of the same app. If one exists, this is an update: branch from it rather than starting over.
3. Classify the tier (table below) and record it on the ticket.
4. For apps with under 10 users, run the ROI check. Record the decision and the reason on the ticket.
5. Confirm source media is on the filer, or download it from the vendor's official site into the filer staging path. Record the SHA-256 hash.
6. Move the ticket to *In packaging* and assign yourself.

### Definition of ready

- [ ] App name, vendor, exact version and architecture
- [ ] Business justification and approval reference
- [ ] App owner, technical owner and named support team (EUC is not app support)
- [ ] Licence model: freeware, per-user, per-device, key or activation server
- [ ] Target audience: All Users (freeware) or the directory group name for licensed apps
- [ ] Estimated user count
- [ ] Source media, or the official download link
- [ ] Vendor install documentation, silent switches if known
- [ ] Dependencies: runtimes, .NET, VC++ redistributables, drivers, other apps
- [ ] Configuration: server URLs, licence files, default settings, shortcuts
- [ ] Auto-update behaviour wanted (usually disabled, updates come through a new package)
- [ ] UAT testers named and a UAT window agreed

### Tiers

| Tier | Typical app | Target |
| --- | --- | --- |
| Standard | MSI or a well-behaved EXE with documented silent switches, no dependencies | 5 business days from approval |
| Complex | Custom or legacy installers, drivers, services, licence activation, multiple components, per-user installs, app needing config from a backend | Date agreed with the requestor at triage |
| Manual | Under 10 users and the ROI check says packaging does not pay back | Remote-assisted install by support with temporary elevation through the approved tool, logged on the ticket |

### ROI check for apps with under 10 users

Package it anyway if any of these is true: the install takes over 15 minutes by hand, it needs admin rights to update, it will be reinstalled on device refresh, it has a compliance or security requirement, or the user count is expected to grow. Otherwise propose a manual install and let the approver confirm. The thresholds are a starting point for the governance board to tune.

## Play 2: Stage a clean packaging workspace

**Entry:** ticket is Ready and assigned to you.

A package built on a dirty machine hides missing dependencies, which then fail on real laptops. Every package starts on a clean, single-use build host.

1. Revert your packaging VM to the **Clean baseline** checkpoint (local Hyper-V) or request a fresh org-hosted packaging VM. The baseline must match the current corporate laptop build: same Windows release, same Intune baseline apps, no extra runtimes.
2. Confirm the VM is not carrying anything from the last package: no leftover folders in `C:\Packaging`, no pending reboot.
3. Pull the latest `main` of the package repo and create a branch: `pkg/<Vendor>-<App>-<Version>`.
4. Copy the current PSADT 4.x template from `templates/PSADT` in the repo into `apps/<Vendor>/<App>/<Version>/`. Never copy an old app's folder as a starting point; templates change.
5. Copy the installer from the filer into the template's `Files` folder on the VM only. Verify the SHA-256 against the value on the ticket.
6. Take a **Pre-install** checkpoint. You will revert to it every time you test an install from scratch.

**Exit:** branch created, template staged, source verified, Pre-install checkpoint taken.

Windows Sandbox is acceptable for a quick check of silent switches, but final testing must happen on the baseline VM because Sandbox does not match the corporate build.

## Play 3: Build the package (PSADT 4.x + AI skill)

**Entry:** workspace staged (Play 2).

The AI skill writes the first draft of the PSADT script, detection and Intune metadata. You make it correct. Treat its output like code from a new team member: useful, fast, and never trusted until tested.

### Generate the draft

1. Give the AI skill the inputs from the ticket: vendor, app, version, architecture, installer type and file name, known silent switches, dependencies, config requirements, processes to close, and whether a reboot is expected.
2. Do **not** paste licence keys, passwords, personal or customer data, or anything the approved data input rules forbid. Internal hostnames are allowed. Use the skill on the company work account only.
3. Save the skill output unchanged as `docs/ai-output.md` in the app folder. It is part of the record.
4. Move the generated code into the template:
   - `$adtSession` metadata: `AppVendor`, `AppName`, `AppVersion`, `AppArch`, `AppRevision`, `AppScriptAuthor`, `AppScriptDate`
   - `Install-ADTDeployment`, `Uninstall-ADTDeployment`, `Repair-ADTDeployment` sections
   - `Detection.ps1` (or the documented MSI/registry/file rule) and `Requirements.ps1` if needed
   - `app.json` with the Intune metadata (below)

### Build standards

- Prefer the vendor MSI. Use `Start-ADTMsiProcess` for MSIs and `Start-ADTProcess` for EXEs, with explicit success exit codes.
- Close running apps with `Show-ADTInstallationWelcome -CloseProcesses`, with a defer option for user-facing apps unless the request says otherwise.
- Remove older versions in the install section when the vendor does not upgrade in place (`Uninstall-ADTApplication`).
- Disable vendor auto-update and telemetry where the request asks for it, and document how.
- Remove desktop shortcuts unless the request asks for them.
- Keep logs in the PSADT default location (`C:\Windows\Logs\Software`) so support always looks in one place.
- Exit code 3010 means a soft reboot. Never force a reboot without the approval recorded on the ticket.
- No hard-coded credentials. No downloads from the internet at install time.

### Human review checklist (before first test)

- [ ] Silent switches confirmed against vendor documentation, not just the AI output
- [ ] Uninstall section actually removes the app, its services, shortcuts and scheduled tasks
- [ ] Detection is version-aware and unique to this app (would not match an older version or another product)
- [ ] Exit codes handled, including 3010 and vendor-specific codes
- [ ] No secrets or personal data in any file going to the repo
- [ ] Per-user vs per-machine install is understood; per-user parts are handled
- [ ] Script reads cleanly: a support engineer could follow it from the log alone

**Exit:** the package installs and uninstalls silently on the Pre-install checkpoint, run as SYSTEM (`psexec -s` or a scheduled task) the same way Intune will run it. Revert between each run.

Complex or custom installers are where the human matters most. If you are fighting the installer for more than half a day, raise it in the packaging stand-up rather than looping on the AI skill.

## Play 4: Detection, requirements and Intune app creation

**Entry:** package passes the local SYSTEM-context tests (Play 3 exit).

### Pick the detection method

| Installer | Preferred detection | Notes |
| --- | --- | --- |
| MSI | MSI product code + version check | Changes per version; confirm it is not reused across versions |
| EXE writing an uninstall key | Registry: `DisplayVersion` under the app's Uninstall key, version greater or equal | Check both the 64-bit and `WOW6432Node` hives |
| No usable registry entry | File version of the main executable | Use the full path, not just existence |
| Multi-component or config-dependent | Custom `Detection.ps1` | Must write to STDOUT only on success and exit 0; keep it short |

Never use "folder exists" detection. It survives a failed uninstall and makes Intune report success on broken installs.

### Create the Intune app

1. Build the `.intunewin` with the Win32 Content Prep Tool from the app folder on the VM. Copy it to the filer path for this version. Do not commit it.
2. Create the Win32 app in Intune:
   - **Name:** `<Vendor> <App> <Version>`
   - **Install command:** `Invoke-AppDeployToolkit.exe -DeploymentType Install`
   - **Uninstall command:** `Invoke-AppDeployToolkit.exe -DeploymentType Uninstall`
   - **Install behaviour:** System (unless the app is truly per-user)
   - **Return codes:** defaults plus any vendor codes found in Play 3
   - **Requirements:** OS architecture and minimum Windows build; add `Requirements.ps1` only when needed
   - **Detection:** as chosen above, identical to what is in the repo
   - **Dependencies:** link existing runtime packages rather than bundling them
   - **Supersedence:** set when replacing an earlier package (test it in Play 5)
3. Fill in the metadata fields so anyone looking at Intune can find the record: **Owner** = app owner, **Developer** = technical owner, **Notes** = ServiceNow ticket number + repo path, **Information URL** = vendor or internal KB.
4. Assign to the packager test group only, as *Required*. Do not assign to users yet.
5. Commit the app folder, push the branch and open a pull request. The PR description is the ticket number and a one-line summary.

**Exit:** Intune app created and assigned to the test group; PR open.

## Play 5: Test group validation

**Entry:** Intune app assigned to the packager test group (Play 4).

Test on an Intune-enrolled test device that matches a standard laptop build, signed in as a standard (non-admin) user. Record each result on the ticket with the log file attached.

| Test | How | Pass when |
| --- | --- | --- |
| Install (required) | Sync the device; let Intune install | Intune shows *Installed*; PSADT log shows exit 0 or 3010; app launches as a standard user |
| Install (available) | Move assignment to Available; install from Company Portal | Same as above; UI prompts look right to the user |
| Detection | Check Intune status after install | Detected on first check, no retry loop |
| Functional smoke test | Open the app, perform the basic task in the request | Works without admin prompts; config (servers, licence) applied |
| Uninstall | Assign as Uninstall | App, shortcuts, services removed; Intune shows *Not installed* |
| Upgrade (when there is a prior version) | Install the old package, then deploy the new one with supersedence | Old version removed or upgraded in place; user settings kept if expected |
| Running app | Install while the app is open | Close-apps prompt appears; deferral works |
| Reboot | If 3010 is expected | Soft reboot notice only; no forced restart |

**Exit:** every applicable test passes, results on the ticket, PR reviewed by a second packager and merged. A failed test returns to Play 3; it does not go to UAT.

## Play 6: UAT handoff and sign-off

**Entry:** Play 5 passed and the PR is merged.

The app owner proves the app works for the business. EUC proves it installs. Do not blur the two.

1. Add the named UAT testers to the app's UAT group and assign the Intune app to that group as *Available* (or *Required* if that is how production will run).
2. Send the UAT notice from the ticket using the standard template: what to test, how to install from Company Portal, the UAT window, how to report a defect, and how to sign off.
3. UAT window: 5 business days by default unless agreed otherwise at triage. Send one reminder halfway through.
4. Defects:
   - **Packaging defect** (install, uninstall, detection, shortcuts, config not applied): back to Play 3, fix, re-test, re-issue.
   - **Application defect** (the app itself misbehaves): goes to the app's support team named on the ticket. EUC does not troubleshoot application functionality.
5. Sign-off must come from the app owner (or a delegate named on the ticket) in writing on the ticket. A tester saying "works for me" is not sign-off.
6. No response by the end of the window: the ticket moves to *Awaiting requestor* and the package is not deployed. After a second missed window the ticket is closed and the package stays in the repo for later.

**Exit:** written owner sign-off attached to the ticket.

## Play 7: Production assignment and change control

**Entry:** owner sign-off on the ticket.

| Scenario | Assignment | Change record |
| --- | --- | --- |
| Approved freeware | Available to All Users | Standard change (pre-approved model, if the client has one) |
| Licensed app | Available to the app's licence group | Standard change |
| New version replacing an old one | Supersedence, same groups as the old version | Standard change, or Normal if Required |
| Required install for any group | Required, with a pilot ring first | Normal change + EUC approval on the ticket |
| Security fix for an installed app | Required with deadline | Emergency or Normal per the client's change policy |

1. Raise the change record if the scenario needs one, and wait for approval.
2. Set the production assignments. For licensed apps, use the licence group the app owner named. **EUC never adds or removes users in licence groups.** Membership requests go through the ITSM workflow the app owner set up.
3. For Required deployments, deploy to a pilot ring first and check Intune install status after 24 hours before widening.
4. Remove the UAT and test group assignments.
5. Update the ticket with the Intune app link, repo path, filer path and change number. Hand support details (log location, known issues) to the app's support team.
6. Resolve the ticket.

**Exit:** app live for its audience; the definition of done (below) is met.

## Repo structure, naming and filer layout

The repo holds everything a person needs to understand and rebuild a package, except the binaries. The filer holds the binaries in a matching path so the two can always be paired.

### Package repo

```
package-repo/
  templates/
    PSADT/                      current PSADT 4.x template (owned by EUC lead)
    app.json                    Intune metadata template
  apps/
    <Vendor>/
      <App>/
        <Version>/
          Invoke-AppDeployToolkit.ps1
          Detection.ps1         (or detection rule documented in app.json)
          Requirements.ps1      (only if needed)
          app.json              Intune name, commands, detection, return codes, groups, owners, ticket
          SupportFiles/         config files, transforms (.mst), registry imports - no installers
          docs/
            ai-output.md       unedited AI skill output
            test-results.md     Play 5 results
          README.md             what it does, quirks, how to update it
```

`.gitignore` must exclude `Files/`, `*.msi`, `*.exe`, `*.intunewin` and any licence file. A PR that adds a binary is rejected.

### Filer

```
\\XYZ\AppSource\<Vendor>\<App>\<Version>\
  Source\         original vendor media + SHA256.txt
  IntuneWin\      the .intunewin uploaded to Intune
```

### Naming

| Thing | Convention | Example |
| --- | --- | --- |
| Repo branch | `pkg/<Vendor>-<App>-<Version>` | `pkg/Adobe-AcrobatReader-25.001` |
| Intune app | `<Vendor> <App> <Version>` | `Adobe Acrobat Reader 25.001` |
| Licence group | `APP-<App>-Users` | `APP-Visio-Users` |
| UAT group | `APP-<App>-UAT` | `APP-Visio-UAT` |
| Packager test group | `EUC-Packaging-Test` (devices) |  |

Group names are a proposal; align them with the client's existing directory naming standard before go-live.

## Troubleshooting and definition of done

### Where to look

| Symptom | Look at | Usual cause |
| --- | --- | --- |
| Intune says *Failed* | `C:\Windows\Logs\Software\<App>_PSAppDeployToolkit_Install.log`, then `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AppWorkload.log` | Wrong silent switch, missing dependency, unhandled exit code |
| Installs but Intune says *Failed* or keeps retrying | Detection rule vs what is actually on disk/registry | Detection points at the wrong version, hive or path |
| Works on the VM, fails on laptops | Baseline drift: compare runtimes, Windows build, security tooling | VM baseline out of date, or EDR blocking the installer |
| Works as admin, fails for user | Per-user components, HKCU settings, user-profile paths | Needs Active Setup or a user-context step |
| Hangs at install | Process list on the device; PSADT log last line | Hidden prompt from the vendor installer, or app left running |
| Uninstall leaves app behind | Uninstall section and vendor uninstaller log | Wrong product code or EXE uninstall switches |

Escalate to the packaging lead after half a day stuck on one problem. Record the fix in the app's `README.md` so the next version does not repeat it.

### Definition of done

- [ ] Package code, detection, `app.json`, AI output and test results merged to `main`
- [ ] Source media and `.intunewin` on the filer at the matching path, with hash
- [ ] Intune app named to standard, metadata filled (owner, developer, notes with ticket + repo path)
- [ ] Install, uninstall and (if applicable) upgrade passed on the test group
- [ ] Written UAT sign-off from the app owner on the ticket
- [ ] Change record raised and approved where required
- [ ] Production assignments set; test and UAT assignments removed
- [ ] Support team named on the ticket has the log location and known issues
- [ ] Ticket resolved with links to Intune app, repo path, filer path and change number
