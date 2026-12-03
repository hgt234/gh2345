# L2 playbook: build an AVD desktop from a ServiceNow request

This playbook is for L2 technicians who build personal AVD desktops by hand
from a ServiceNow request (RITM). It covers the period before ServiceNow
starts builds automatically.

You run one script, and Azure DevOps does the build.

How the build works: [BUILD-PROCESS.md](BUILD-PROCESS.md).

---

## 1. One-time setup

Do this once per technician workstation.

### 1.1 Access and tools

| # | What | How to get it | How to check |
|---|---|---|---|
| 1 | **Queue builds** on the pipeline `AVD - Provision Session Host`, and **Read** on its repository | Ask AVD engineering to add you to the technicians group | You can open the pipeline and the repository in Azure DevOps |
| 2 | **Reader** on the workload host pools | Granted to L2 technicians | You can open the host pool in the Azure portal (section 3.1) |
| 3 | **PowerShell 7** | Company Portal, or the MSI from [Install PowerShell on Windows](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows) | `pwsh -Version` prints 7.x |
| 4 | **Azure CLI** | Company Portal, or the [64-bit MSI](https://aka.ms/installazurecliwindowsx64) ([install guide](https://learn.microsoft.com/cli/azure/install-azure-cli-windows)) | `az version` prints a version |

Run every command in this playbook in **PowerShell 7** (`pwsh`), not in the
older built-in Windows PowerShell.

### 1.2 Get the launcher

You need only the `technician` folder of the repository, not the whole
repository. Use one of these two options.

**Option A: download the folder (no Git needed).**

1. In Azure DevOps, open **Repos > Files** for the AVD repository, on the
   `main` branch.
2. Hover over the `technician` folder, select **...**, then **Download as
   Zip**.
3. Extract it to a folder of your own, for example
   `C:\Tools\AvdBuild\technician`.
4. Unblock the script, because Windows marks downloaded files:

   ```powershell
   Unblock-File -LiteralPath C:\Tools\AvdBuild\technician\Start-AvdBuild.ps1
   ```

When AVD engineering announces a new version, download the folder again and
keep your settings file (step 1.3).

**Option B: sparse Git clone (Git installed).** This fetches only the
`technician` folder, and `git pull` gets updates:

```powershell
git clone --filter=blob:none --sparse https://dev.azure.com/<organization>/<project>/_git/<repository> C:\Tools\AvdBuild
cd C:\Tools\AvdBuild
git sparse-checkout set technician
```

To update later, run `git pull` in `C:\Tools\AvdBuild`. Your settings file is
ignored by Git, so a pull never overwrites it.

**The playbook as a page.** The folder also contains
`L2-BUILD-PLAYBOOK.html`, this playbook as a page that works offline. Open
it in Edge. It has two tools:
- **A command builder.** Type the RITM, UPN, and workload, and it writes the
  exact commands.
- **Checklists for each RITM.** They cover the request checks (section 3),
  the run (section 4), and the close-out (section 5.1). Ticks are saved in
  your browser on your PC only, so you can switch between requests and come
  back. The page stores only RITM numbers and ticks, never UPNs.

### 1.3 Add the settings file

AVD engineering sends you `Start-AvdBuild.settings.json`. Save it in the
`technician` folder, next to `Start-AvdBuild.ps1`. It is not in the
repository. Do not edit it.

## 2. Workloads

Each request is built into one workload. The workload decides the host pool,
the network, the VM size, the disk, and the base apps.

| Request / catalog item | Workload value | Host pool |
|---|---|---|
| *AVD engineering fills this in* | *workload name* | *host pool name* |

If the request does not clearly map to a row in this table, ask AVD
engineering before you build. A desktop built in the wrong workload has to be
rebuilt.

## 3. Before you build: check the request

Open the RITM and check every item. If any check fails, do not build. Put the
RITM on hold and record the reason in a work note.

- [ ] The request is **approved**.
- [ ] You have the **RITM number**, for example `RITM0012345`.
- [ ] You have the **requested-for user's UPN** (their sign-in name, for
      example `jane.doe@contoso.com`). This is not their email alias, and
      not the requester's UPN if someone else submitted the request.
- [ ] The user's account is **enabled** in Entra and has the required
      license.
- [ ] You know the **workload** (section 2).
- [ ] The user does **not already have a desktop in the workload's host
      pool** (section 3.1).

The host name is always `AVD` followed by the RITM digits, with leading zeros
kept (`RITM0012345` becomes `AVD0012345`). You cannot choose another name.

### 3.1 Check the host pool for an existing desktop

AVD allows one personal desktop per user in each host pool. A second build
for the same user fails only at the last step, after its VM has been built,
so check first.

1. Sign in to the [Azure portal](https://portal.azure.com).
2. In the top search bar, type **Azure Virtual Desktop** and open it.
3. Under **Manage**, select **Host pools**, then the workload's host pool
   (section 2).
4. Under **Manage**, select **Session hosts**.
5. Find the user's UPN in the **Assigned user** column. In a long list,
   press **Ctrl+F** and search for the UPN.

| What you find | What it means | Action |
|---|---|---|
| The UPN is not in the list | The user has no desktop in this pool | Continue with the build |
| The UPN is on a host named after **this** RITM (`AVD` + this RITM's digits) | An earlier build for this request got that far | Continue: running the build again finishes it |
| The UPN is on a host named after a **different** RITM | The user already has a desktop here | Do not build. Add the existing host name to the RITM's work notes, confirm with the requester whether the existing desktop meets the need, and put the RITM on hold |
| A host named after this RITM is assigned to a **different** user | The request and the existing desktop disagree | Do not build. Escalate (section 7) |

## 4. Run the build

Open **PowerShell 7** and change to your `technician` folder:

```powershell
cd C:\Tools\AvdBuild\technician
```

### Step 1: sign in

```powershell
az login
```

Sign in with your own work account.

### Step 2: preview (no changes)

```powershell
.\Start-AvdBuild.ps1 -Workload <workload> -RitmNumber RITM0012345 -RequestedForUpn jane.doe@contoso.com -WhatIf
```

The preview checks the input and confirms that no build for this RITM is
running or has already succeeded. An earlier failed or cancelled run does not
block a new one. It also asks Azure DevOps to validate the run.
The output shows `State : NotQueued`.

Check that `HostName`, `RequestedForUpn`, and `Workload` are what you expect.
If the preview shows an error, see section 6.

### Step 3: build

```powershell
.\Start-AvdBuild.ps1 -Workload <workload> -RitmNumber RITM0012345 -RequestedForUpn jane.doe@contoso.com -Wait
```

1. Answer **Y** at the confirmation prompt. From then on the script prints
   `RITM0012345 is inProgress. Next check in 60 seconds.` every minute.
2. Add a work note to the RITM straight away:

   > AVD desktop build started for AVD0012345.

3. Leave the window open. The script prints the run's `RunUrl` and
   `WorkNote` only when it stops waiting. Most of the wait is the readiness
   checks, while Intune enrolls the desktop and installs the base apps. The
   script stops waiting after 230 minutes (`-WaitMinutes`) even if the build
   is still running (section 5.3).

To follow the build in Azure DevOps, or if you have to close the window:
open **Pipelines > AVD - Provision Session Host** and find the run whose name
starts with the RITM number, for example `RITM0012345-20261201.1`. Closing
the window does not stop the build.

## 5. After the build

### 5.1 It succeeded

The script prints a `WorkNote` line like this:

> AVD desktop AVD0012345 is Entra-joined, enrolled in Intune, and assigned
> to jane.doe@contoso.com. Run: <RunUrl>

The script reports success only after every readiness check has passed and
the desktop is assigned, so there is nothing else to check.

1. Paste the `WorkNote` into the RITM's work notes.
2. Tell the user how to connect. They use the Windows App, or the web client
   at <https://windows.cloud.microsoft>, and sign in with their work account.
   The desktop may take a minute or two to start on the first connection,
   because it powers on when they connect. Also tell them that a desktop
   unused for 30 days triggers an email to them and their manager, and is
   decommissioned if nobody uses it within 7 days of that email.
3. Resolve the RITM following the normal process.

You do not need to start or stop the VM. It turns itself off when idle and
starts when the user connects.

### 5.2 It failed or was cancelled

The script ends with an error and the `WorkNote` says the build ended
`failed` or `canceled`. The pipeline's **OnFailure** stage then normally:
- kept the VM, so it can be investigated;
- turned on drain mode, if the desktop had registered in the host pool, so
  nobody can sign in;
- deallocated the VM, so it stops costing money.

Check in the run that the OnFailure stage ran and its steps are green. If a
step there failed, include that in the escalation.

If the `WorkNote` says the build ended `partiallySucceeded`, the desktop was
built, but a reporting step had an error. Open the run: if the **Assign**
stage succeeded, the desktop is ready. Treat it as a success (section 5.1)
and mention the warning in the work notes.

1. Paste the `WorkNote` into the RITM's work notes.
2. Open the `RunUrl`, find the red stage and step, and read the last error
   lines.
3. Find the error in section 6 and follow the action.
4. When the cause is fixed, **run the same build command again** (section 4,
   step 3). Do not use `-Force`. The rerun goes through every stage again,
   but steps that already finished change nothing: it starts the VM, runs
   again only the VM extensions that did not succeed, repeats the readiness
   checks, and lifts drain mode when it succeeds.
5. If the same error happens twice, or the error is not in section 6,
   escalate (section 7).

### 5.3 The wait ended while the build was still running

The `WorkNote` says the build `was still running when the wait ended`, and
the script ends with an error. This is not a failure. A build can run longer
than 230 minutes when the readiness checks are slow.

1. Do not run the build again: a second run is refused while the first is in
   progress.
2. Follow the run in Azure DevOps (section 4, step 3) until it finishes.
3. When it succeeds, paste a work note with the run name and continue with
   section 5.1. When it fails, continue with section 5.2.

### 5.4 Unused-desktop notices and exemptions

A daily pipeline removes desktops nobody uses. How it works:
[RECLAIM-PROCESS.md](RECLAIM-PROCESS.md). You will see it when a user or
manager calls about the email.

**Recognizing the email.** It is headed **Azure Virtual Desktop Notice**.
- **Normal notice.** The subject starts "Action needed: your virtual desktop
  AVD... will be removed on ...". It greets the user by first name and
  shows the desktop, who it is assigned to, when it was last used, and the
  removal date.
- **Escalation.** A desktop flagged 3 or more times gets an escalation
  instead, whose subject says how many times it has been flagged.
- **Recipients.** The user's manager always gets a copy.
- **No links.** The genuine email has no links or buttons. It only asks the
  user to access their desktop. Treat a "desktop removal" email with a link
  as phishing and report it.

**Reading a desktop's state.** In the Azure portal, open the VM and select
**Tags**.

| Tag | What it tells you |
|---|---|
| `ReclaimExpireOn` | The desktop is removed after this date unless it is used |
| `ReclaimNotifiedOn` | When the email went out |
| `ReclaimTagCount` | How many times it has been flagged as unused, ever |
| `ReclaimExemptUntil` | Exempt through this date; `ReclaimExemptReason` says why |

**"I still need my desktop."** Tell the user to access the desktop (sign in
to it with the Windows App or the web client, section 5.1) before the date
in the email. That is enough: the next daily run clears the flag. Nothing
else is needed.

**The user cannot access it before the date** (leave, travel). Exempt the
desktop. This needs a ticket number.
1. In Azure DevOps, open **AVD - Reclaim Exempt** and select **Run
   pipeline**.
2. Enter:
   - the workload;
   - the host name (for example `AVD0012345`);
   - the days (up to 90);
   - the ticket number;
   - a short reason.
3. The run sets `ReclaimExemptUntil` and cancels any pending removal.
   Paste the run URL into the ticket.
4. To end an exemption early, run it again with days `0`.

**The desktop was already removed.** It cannot be restored. Raise a new
build request (section 4).

**Escalation emails.** A desktop flagged 3 or more times gets an escalation
email, and the EUC team is copied. Handle it through the normal EUC review;
do not exempt it just to stop the emails.

## 6. Errors and what to do

Start with the flowchart, then use the tables below for the exact messages.

![Failure triage flowchart](diagrams/l2-failure-triage.svg)

The editable source is
[diagrams/l2-failure-triage.drawio](diagrams/l2-failure-triage.drawio). Open
it in draw.io (desktop app or <https://app.diagrams.net>), and export a new
SVG over `l2-failure-triage.svg` after any change.

### 6.1 Errors from the script, before anything is queued

| Message contains | Cause | Action |
|---|---|---|
| `RITM number must be RITM followed by 1-12 digits` | Typo in the RITM | Correct it and run again |
| `not a supported UPN` | Typo, or the UPN contains an unsupported character such as an apostrophe | Check the UPN in Entra. If the UPN is correct and has an apostrophe, escalate |
| `already has a run in progress` | A build for this RITM is still running | Wait for it. Do not start a second one |
| `already succeeded in run` | This RITM was already built | Do not rebuild. Check the earlier run. Use `-Force` only when AVD engineering approves it |
| `No Azure sign-in was found` | Not signed in, or the sign-in expired | Run `az login` again |
| `Azure DevOps did not accept the credential` | The sign-in expired or has no access to Azure DevOps | Run `az login` again. If it repeats, check your Queue builds permission |
| `Settings file not found` / `Settings file is missing` / `must be the numeric pipeline ID` | The settings file is missing or damaged. Ignore the message's advice to fill in the example file | Get a fresh copy from AVD engineering |
| `Azure CLI was not found` | Azure CLI is not installed, or PowerShell was opened before it was installed | Install it (section 1.1), then open a new PowerShell window |
| `Cannot validate argument on parameter 'Workload'` | The workload value has a space or another character that is not allowed | Copy the workload value from section 2 |
| `did not validate the pipeline preview`, or an HTTP 400 error | Most often a workload name that is not in the pipeline's list | Check the workload name (section 2) |
| HTTP 401 or 403 | No Queue builds permission | Ask AVD engineering for access |

### 6.2 Errors in the pipeline run

| Stage | Message contains | Cause | Action |
|---|---|---|---|
| ValidateRequest | `RITM number`, `UPN` | The input does not pass validation. The script checks the same rules first, so this happens only for builds started from the Run pipeline panel | Correct the input and queue again |
| Provision or Assign | `Request_ResourceNotFound` (after `Azure CLI failed: az rest`), `Entra user '...' was not found`, or `is disabled` | Wrong UPN, or the account is disabled or not yet created | Confirm the UPN and account with the requester or identity team, then run again |
| Provision | `already exists but is owned by RITM` | The host name belongs to another request | **Stop.** Escalate. Never change tags on the existing VM |
| Provision | `what-if contains a delete or recreate operation` | The deployment would delete or replace something that already exists | **Stop.** Escalate with the run URL. The `session-host-what-if.json` artifact shows the change |
| Provision | `Session-host what-if failed` | Azure could not preview the deployment | Run again once. Escalate if it repeats |
| Provision | `quota`, `SkuNotAvailable`, `AllocationFailed` | Azure capacity or quota in the region | Wait about 30 minutes and queue again once. Escalate if it repeats |
| Provision | `ExtendOsVolume`, `AADLoginForWindows`, or `MicrosoftPowershellDSC` with `failed` | A VM extension failed | Queue again once: only the failed extension reruns. Escalate if it fails again |
| Readiness | `did not become ready within ... Pending checks:` | One of the readiness checks did not pass in time. The list names which | See the next table, then queue again |
| Assign | `already assigned to` | The desktop is assigned to someone else | **Stop.** Escalate |
| Assign | `not Available` | The AVD agent did not report Available within 20 minutes | Queue again once. Escalate if it repeats |
| Assign | An AVD error saying the user already has a session host or assignment in the pool | The user already has a desktop in this host pool | **Stop.** The request is a duplicate. Confirm with the requester whether the existing desktop meets the need, and put the RITM on hold |
| Assign | `Graph refused`, `owner of the group` | The pipeline cannot manage the workload's access group | Escalate. This is a configuration problem, not a request problem |
| Any | `This pipeline needs permission to access a resource` | First use of a resource by the pipeline | Escalate to AVD engineering to click **Permit** |

The pending checks after a readiness timeout mean:

| Pending check | Meaning | Usual cause |
|---|---|---|
| `azureVm` | The VM is not running, or its deployment failed | The VM was stopped during the build, or Provision had a problem |
| `entraJoined` | No Entra device for the host name | The Entra join extension failed, or the network blocked the join |
| `intuneEnrolled` | The device is not enrolled in Intune | Intune enrollment is slow, or the user's MDM scope or license is wrong |
| `intuneCompliant` | The device is not yet compliant | A policy is still applying |
| `requiredApps` | A base app is not installed | Intune app delivery is slow or an install failed. Check the device in Intune |
| `mde` | Defender is not onboarded | Onboarding is slow |
| `avd` | The session host is not Available | The AVD agent is still installing, or it failed |

A readiness timeout is often only slowness. Queue again once. If the same
check stays pending, escalate.

## 7. Escalation

Escalate to AVD engineering when:
- section 6 says **Stop** or **Escalate**;
- the same error happens twice;
- the error is not listed in section 6.

Include:
1. the RITM number and the host name;
2. the requested-for UPN and the workload;
3. the run URL of every run for this RITM;
4. the failed stage and step, and the last error lines (copy the text, not
   a screenshot).

## 8. Rules

**Do:**
- Run with `-WhatIf` first on every request.
- Use the same RITM, UPN, and workload for a rerun as for the first run.
- Record every run URL in the RITM work notes.

**Do not:**
- Delete or rename a VM, disk, NIC, or session host, even one that failed.
- Change the `RITM` or `RequestedFor` tags on any resource.
- Edit or remove the `Reclaim*` tags by hand. Use the exempt pipeline
  (section 5.4); a hand edit can never bring a removal forward, but it can
  hide one.
- Use `-Force` without AVD engineering's approval.
- Start a second build while one is running for the same RITM.
- Build from the Azure DevOps **Run pipeline** panel instead of the script.
  The panel has no duplicate-RITM check. Use it only if AVD engineering asks
  you to.
- Change anything in Azure by hand to make a build pass.

## 9. Quick reference

```powershell
# PowerShell 7
az login
cd C:\Tools\AvdBuild\technician

# Preview: no changes
.\Start-AvdBuild.ps1 -Workload <workload> -RitmNumber RITM0012345 -RequestedForUpn user@contoso.com -WhatIf

# Build and wait for the result
.\Start-AvdBuild.ps1 -Workload <workload> -RitmNumber RITM0012345 -RequestedForUpn user@contoso.com -Wait

# Rerun after a failure: the same command as the build
```

| Outcome | RITM action |
|---|---|
| Succeeded | Paste the WorkNote, send connection instructions to the user, resolve |
| Still running when the wait ended | Do not rerun. Follow the run in Azure DevOps until it finishes |
| Failed, cause fixed | Paste the WorkNote, rerun, paste the new run URL |
| Failed, escalated | Paste the WorkNote and the escalation details, put the RITM on hold |
