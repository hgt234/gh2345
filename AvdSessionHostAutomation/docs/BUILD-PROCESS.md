# How the session-host build works

This document explains how one personal AVD desktop is built:
- the pipeline's stages, in order;
- each script and template in this repository, and what it may change;
- how a failed build is handled and how a rerun finishes it;
- how unused desktops are decommissioned.

Other documents cover the rest:

| Need | Document |
|---|---|
| Overview, folder map, local validation | [../README.md](../README.md) |
| First-time setup in Azure DevOps and Azure | [DEPLOYMENT-GUIDE.md](DEPLOYMENT-GUIDE.md) |
| Identities, permissions, and why each is needed | [SERVICE-ACCOUNTS-AND-PERMISSIONS.md](SERVICE-ACCOUNTS-AND-PERMISSIONS.md) |
| Running a build by hand from a ServiceNow request | [L2-BUILD-PLAYBOOK.md](L2-BUILD-PLAYBOOK.md) |
| ServiceNow request and callback contract | [../servicenow/README.md](../servicenow/README.md) |

## 1. Scope

**In scope.** One build creates one desktop for one ServiceNow RITM. The
desktop is a private Windows 11 VM, joined to Entra and enrolled in Intune,
assigned as a personal desktop to the user the request names. The build
creates or changes only these things:

| Object | Change |
|---|---|
| VM, NIC, OS disk | Created; an existing VM with the same RITM and user is converged. A Premium SSD performance tier, when one is configured, is set on the disk after deployment |
| VM extensions | ExtendOsVolume, AADLoginForWindows, MicrosoftPowershellDSC (the AVD agent) |
| Host-pool registration token | Reused when at least 30 minutes remain, otherwise renewed |
| Workload access group | The user is added as a direct member (only when `AVD_ACCESS_GROUP_ID` is set) |
| Role assignments | The user's two end-user roles (Direct mode only); the self-deallocate role for the VM's own identity (only when configured) |
| Session host | Assigned to the user; drain mode is turned on after a failure and lifted on success |
| VM power state | Started on a rerun; deallocated after a failure |

**Never touched.** The subscription, VNet, subnet, NSGs, route tables, host
pool settings other than the registration token, application group, workspace, Conditional Access, and any VM
owned by another request. The build deletes nothing; removing desktops is
the job of the decommissioning process (section 7).

## 2. The build at a glance

```text
 ServiceNow (Flow Designer)        Technician (Start-AvdBuild.ps1 or Run pipeline)
            \                                   /
             +---- Azure DevOps: AVD - Provision Session Host ----+
                                    |
   1 ValidateRequest   check RITM, UPN, sys_id; derive host name AVD<digits>
                                    |
   2 Provision         start a stopped VM -> renew token if needed -> ARM what-if
                       -> block Delete/Recreate -> incremental Bicep deployment
                       -> set the disk performance tier (when configured)
                                    |
   3 Readiness         start a stopped VM -> poll the gates: VM running, Entra
                       joined, AVD Available, and (when enabled) Intune
                       enrolled or compliant, required apps, MDE
                                    |
   4 Assign            start a stopped VM -> add the user to the access group ->
                       grant roles -> wait for Available -> assign the desktop
                                    |
   5 NotifyReady       (ServiceNow builds only) RITM -> Ready, with host name

   Any failure or cancel:
   6 OnFailure         deallocate the VM -> drain the session host ->
                       (ServiceNow builds only) RITM -> Failed
```

After the build, the desktop powers itself on and off. Start VM on Connect
starts it when its user connects. An Intune Remediations package deallocates
it when it has been idle with nobody signed in. See "Power management" in the
README.

## 3. Pipeline stages

The pipeline is defined in
[../pipelines/azure-pipelines-avd-provision.yml](../pipelines/azure-pipelines-avd-provision.yml).
Each run is named `<RITM>-<yyyyMMdd>.<n>`, so all runs for a request can be
found by its RITM number.

| Stage | Script(s) | Service connection | Changes | Job timeout |
|---|---|---|---|---|
| ValidateRequest | `Test-AvdProvisionRequest.ps1`; `Update-ServiceNowRitm.ps1` (ServiceNow builds) | None | Nothing in Azure; RITM set to In Progress | default |
| Provision | `Set-AvdSessionHostPowerState.ps1 -State Running`, `New-AvdSessionHost.ps1` | Deployment | VM, NIC, disk, extensions, registration token, disk tier | 75 min |
| Readiness | `Set-AvdSessionHostPowerState.ps1 -State Running`, `Wait-AvdReadiness.ps1` | Deployment (start only), Readiness | Nothing except starting the VM; Run Command runs a fixed, read-only inventory script | 140 min |
| Assign | `Set-AvdSessionHostPowerState.ps1 -State Running`, `Add-AvdUserToAccessGroup.ps1`, `Set-AvdPersonalDesktopAssignment.ps1` | Deployment (start only), Assignment | Group membership, role assignments, session-host assignment | default |
| NotifyReady | `Update-ServiceNowRitm.ps1` | None | RITM set to Ready, with the host name | default |
| OnFailure | `Set-AvdSessionHostPowerState.ps1 -State Deallocated`, `Set-AvdDrainMode.ps1`, `Update-ServiceNowRitm.ps1` | Deployment, Assignment | VM deallocated, drain mode on, RITM set to Failed | default |

Notes on the design:
- **One pipeline for every workload and both request sources.** A workload
  is a variable group, `avd-prod-<workload>`, plus an entry in the YAML
  `workload` list. Passing `ritmSysId` loads the ServiceNow variable group
  and turns on the callback stages. Without it, the build has no ServiceNow
  dependency.
- **Later stages use validated values.** ValidateRequest publishes the
  normalized RITM, UPN, and host name as output variables, and later stages
  read those. Two exceptions use the raw parameters: the run name, and the
  OnFailure ServiceNow callback, which takes the raw sys_id so a failure in
  validation is still reported.
- **Artifacts.** Provision publishes `avd-session-host-provision-<host>`,
  which holds `session-host-what-if.json`, the ARM what-if result. Readiness
  publishes `avd-session-host-readiness-<host>`, which holds `readiness.json`
  and `readiness-summary.md`, and adds the gate table to the run summary. Both
  artifacts are published even when the build fails; each JSON file is in
  it only if its step got far enough to write it.

## 4. Scripts and templates

Every script under `scripts/` runs in PowerShell 7 on the pipeline agent. Every mutating script supports `-WhatIf`.

### 4.1 Pipeline scripts

| Script | Role | Safety checks |
|---|---|---|
| [Test-AvdProvisionRequest.ps1](../scripts/Test-AvdProvisionRequest.ps1) | Validates the request. Derives the host name `AVD<RITM digits>`, so no requester can choose a name. A host name sent by ServiceNow must match the derived one exactly | Read-only. Accepts only allow-listed characters (apostrophes are rejected in UPNs) |
| [New-AvdSessionHost.ps1](../scripts/New-AvdSessionHost.ps1) | Resolves the user, picks the image, reuses or renews the token, runs ARM what-if, deploys `session-host.bicep`, sets the disk tier when one is configured. On an existing VM, prints a "Resume:" summary and reruns only the extensions that did not succeed | Tenant must match. User must exist and be enabled. An existing VM must carry the same RITM and user tags. Any Delete or Recreate in what-if blocks the deployment. Incremental mode only. The generated local admin password is never stored or logged |
| [Set-AvdSessionHostPowerState.ps1](../scripts/Set-AvdSessionHostPowerState.ps1) | Starts a stopped VM (`Running`) or deallocates one (`Deallocated`). First waits for an ARM deployment that is still running and for a power transition to finish | VM tags must match the request. With `Running`, a mismatch fails the build; with `Deallocated`, the VM is reported and skipped. A missing VM is not an error |
| [Wait-AvdReadiness.ps1](../scripts/Wait-AvdReadiness.ps1) | Polls the gates until all pass or the timeout ends. The gates are: VM running, Entra join, Intune enrollment or compliance, required apps, MDE, AVD Available | Read-only apart from Run Command, which runs a fixed inventory script. An Intune record must match the joined device's ID, so a stale record with the same name cannot pass |
| [Add-AvdUserToAccessGroup.ps1](../scripts/Add-AvdUserToAccessGroup.ps1) | Adds the user to the workload's Entra access group | Rejects groups that are not security groups, and dynamic, on-premises-synced, and role-assignable groups. Graph refuses changes to a group the pipeline's service principal does not own. Skipped when no group is configured |
| [Set-AvdPersonalDesktopAssignment.ps1](../scripts/Set-AvdPersonalDesktopAssignment.ps1) | Grants the end-user roles (Direct mode), grants the VM's self-deallocate role, waits up to 20 minutes for Available, then assigns the desktop and allows new sessions | Fails when the host is assigned to someone else. Role grants that already exist are skipped; the assignment itself is sent on every run |
| [Set-AvdDrainMode.ps1](../scripts/Set-AvdDrainMode.ps1) | Turns on drain mode for a failed host, so nobody can sign in | VM tags must match; otherwise the host is skipped. A host that was never registered is reported, not an error |
| [Update-ServiceNowRitm.ps1](../scripts/Update-ServiceNowRitm.ps1) | Writes the status, host name, and a work note to one RITM | Changes only the configured status, host-name, and work-note fields |

### 4.2 Templates

| Template | Deployed by | Contents |
|---|---|---|
| [session-host.bicep](../infra/session-host.bicep) | Provision, on every build | The NIC (private IP only), a Trusted Launch VM with a system-assigned identity, and three extensions, which run in this order: **ExtendOsVolume** grows C: to fill the disk (up to 6 attempts); **AADLoginForWindows** does the Entra join and Intune enrollment; **MicrosoftPowershellDSC** registers the AVD agent. The subnet is referenced with `existing`. The template has no `Microsoft.DesktopVirtualization` resource |
| [access.bicep](../infra/access.bicep) | An elevated administrator, once per workload, and only when needed | Custom roles with no delete actions, and their assignments. The assignment identity's ABAC condition allows only the two end-user roles and the self-deallocate role. Not deployed in Group access mode with self-deallocate off |
| [modules/scoped-role-assignment.bicep](../infra/modules/scoped-role-assignment.bicep) | `access.bicep` | One role assignment at a given scope |

### 4.3 Outside the pipeline

| Item | Purpose |
|---|---|
| [technician/Start-AvdBuild.ps1](../technician/Start-AvdBuild.ps1) | The technician launcher, run from PowerShell 7 (also compatible with Windows PowerShell 5.1). It checks the input, previews the run, then queues it. It refuses a RITM with a run in progress, or one that already succeeded unless `-Force` is given; a RITM whose earlier run failed can be queued again |
| [servicenow/Queue-AvdPipeline.js](../servicenow/Queue-AvdPipeline.js) | Flow Designer action that queues the pipeline from ServiceNow |
| [endpoint/](../endpoint/) | The Intune Remediations scripts for idle self-deallocation (PowerShell 5.1, run in the guest) |
| [examples/Invoke-AvdDryRun.example.ps1](../examples/Invoke-AvdDryRun.example.ps1) | Runs Provision's checks and the real ARM what-if from your own session, always with `-WhatIf` |

## 5. Naming and tagging

| Item | Convention | Example |
|---|---|---|
| VM and computer name | `AVD` + the RITM digits, leading zeros kept (at most 15 characters) | `AVD0012345` |
| NIC | `<vm name, lower case>-nic` | `avd0012345-nic` |
| OS disk | `<vm name, lower case>-osdisk` | `avd0012345-osdisk` |
| ARM deployment | `avd-<vm name, lower case>-<timestamp>` | |
| Pipeline run | `<RITM>-<yyyyMMdd>.<n>` | `RITM0012345-20261201.1` |
| Variable group | `avd-prod-<workload>` | `avd-prod-finance` |

The VM and the NIC carry these tags. The OS disk and the extensions do not.
The template merges them last, so the template's optional `tags` parameter
cannot override them; the pipeline does not pass that parameter:

| Tag | Value | Used for |
|---|---|---|
| `RITM` | The request number | Identifies which request owns the VM. Checked before every converge, start, deallocate, and drain |
| `RequestedFor` | The user's UPN | Same as above |
| `ManagedBy` | `AvdProduction` | Shows the VM is managed by this build |
| `Workload` | `AVDSessionHost` | Reporting |
| `Environment` | `AVD_ENVIRONMENT_NAME` | Reporting |

Do not edit `RITM` or `RequestedFor` by hand. The build refuses to touch a
VM whose tags do not match its request, so changing them either blocks the
build or hands the VM to another request.

## 6. Reruns and failure handling

### 6.1 Failure

When any stage fails, or the run is cancelled or times out, OnFailure runs.
Its steps run even in a cancelled run, and a step that fails does not stop
the next. Deallocate and drain are skipped when validation failed, because
there is no host name yet. The steps are:

1. **Deallocate the VM.** This first waits for an ARM deployment that is
   still running, because cancelling a run does not stop a deployment it
   already started in Azure.
2. **Drain the session host** (`allowNewSession=false`) if it is registered.
3. **Set the RITM to Failed** (ServiceNow builds only).

The VM, disk, NIC, and AVD registration are kept for troubleshooting. Start
the VM to look inside it.

### 6.2 Rerun

Queue a new run with the same RITM and user. Every stage converges on what
already exists:
- Provision, Readiness, and Assign each start the VM first if it is stopped.
- An extension runs again only when its settings or its `forceUpdateTag`
  change.
  - `New-AvdSessionHost.ps1` lists the VM's extensions.
  - An extension that succeeded gets its current tag back, so it is not run
    again.
  - An extension that failed or never finished gets a new tag,
    `rerun-<timestamp>`, so it runs again.
  - The log prints one "Resume:" line per extension.
- Group membership and role grants that already exist are skipped.
- Assign sends the assignment again with `allowNewSession=true`, which lifts
  the drain from the earlier failure.

"Rerun failed stages" in Azure DevOps also works for a transient failure.
However, it reuses the original run's commit, not the latest code on `main`.

A rerun cannot fix a problem with the request itself. Two examples: the user
already has a personal desktop in the host pool (AVD allows one per user per
pool), or the host name already belongs to another RITM. Fix the cause first.

## 7. Decommissioning

Unused desktops are removed by the daily idle reclaim pipeline, which is
separate from this one. See [RECLAIM-PROCESS.md](RECLAIM-PROCESS.md).

1. A desktop that has not been used for **30 days** triggers an email to the
   user and their manager, asking them to sign in to the desktop.
2. If nobody signs in within **7 days** of that email, the desktop is
   decommissioned automatically. This removes the session host, the user's
   access, the Intune and Entra records, the CMDB CI, and the VM with its
   OS disk and NIC.

The build pipeline itself still deletes nothing.

## 8. Limits

- **Image version.** When `AVD_GALLERY_IMAGE_VERSION_ID` is empty, the build
  uses the newest usable gallery image version, so two builds can get
  different images. Marketplace mode always uses the latest image. Pin a version in the variable group when builds must
  match, and update the pin when a new image is approved.
- **OS disk size.** The build never resizes the disk of an existing VM. A
  rerun keeps the VM's current size even when the workload's
  `AVD_OS_DISK_SIZE_GB` has changed. The performance tier is different: a
  rerun sets it whenever `AVD_OS_DISK_PERFORMANCE_TIER` names one.

## 9. Changing the build

1. Create a branch from `main`.
2. Make the change, with Pester tests for any script that changes Azure,
   Entra, or Intune, and a regression test for any bug fix.
3. Run the validation commands from the README.
4. Open a pull request. CI Validate must pass and a reviewer must approve
   (branch policy, deployment guide step 9).
5. For a change to a template or to Provision:
   - first run your filled-in copy of
     `examples/Invoke-AvdDryRun.example.ps1` against a test RITM, and check
     that the what-if shows only the expected creates;
   - after merging, make the first production run a test RITM with a test
     user (deployment guide, step 12).
6. For a new workload, follow step 13 of the deployment guide. No code
   change is needed apart from the YAML `workload` list.
