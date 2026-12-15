# Deployment guide

End-to-end setup for this solution in a fresh Azure DevOps (ADO) project
repository: repository import, service connection, variable groups, the
pipeline definitions to create, permissions, branch protection, power
management, and first-build acceptance.

Who does what is called out per step. The permissions requested from other
teams are explained in
[SERVICE-ACCOUNTS-AND-PERMISSIONS.md](SERVICE-ACCOUNTS-AND-PERMISSIONS.md);
this guide covers the order and the mechanics.

> Conditional Access is out of scope. Do not change it as part of this setup.

## 1. Pipelines to build

Create **two** pipeline definitions for the build, and two more for idle
reclaim (step 14). Everything else is either a one-time administrative
action or a deliberate non-goal.

| Pipeline definition | YAML | Runs when | Service connection | Purpose |
|---|---|---|---|---|
| **AVD - Provision Session Host** | `pipelines/azure-pipelines-avd-provision.yml` | Queued by a technician (Run pipeline panel or `technician/Start-AvdBuild.ps1`) or by ServiceNow | The shared AVD connection | Builds, checks, and assigns one desktop per RITM |
| **AVD - CI Validate** | `pipelines/ci-validate.yml` | Automatically on every pull request to `main`, through a branch policy | None | Lint, offline tests, and Bicep compile; deploys nothing |
| **AVD - Idle Reclaim** | `pipelines/azure-pipelines-avd-reclaim.yml` | Daily at 06:00 UTC (YAML schedule) | The shared AVD connection | Flags unused desktops, emails users and managers, decommissions expired ones (step 14) |
| **AVD - Reclaim Exempt** | `pipelines/azure-pipelines-avd-reclaim-exempt.yml` | Queued by a technician | The shared AVD connection | Exempts one desktop from reclaim for up to 90 days |

Design notes:

- **One provision pipeline, two entry modes.** Technician and ServiceNow
  requests use the same definition. Supplying `ritmSysId` switches on the
  ServiceNow callbacks. Do not create a separate "manual" pipeline: two
  copies of the build logic drift apart.
- **One pipeline for all workloads.** A workload is a variable group
  (`avd-prod-<workload>`) plus an entry in the YAML `workload` list, not a new
  pipeline.
- **The CI pipeline has no triggers of its own on Azure Repos.** Azure Repos
  ignores YAML `pr:` triggers, so it runs only through the branch policy in
  step 9.

Not built as pipelines, on purpose:

| Activity | How it is done instead | Why not a pipeline |
|---|---|---|
| Deploy custom roles (`infra/access.bicep`) | Elevated administrator, once per workload, from a workstation or Cloud Shell (step 4.3). Not needed with group-based user access and self-deallocate off | Creating role definitions needs rights the shared Contributor connection does not have, and a standing elevated connection for a once-a-year task is more risk than value |
| Start VM on Connect role and host-pool setting | One-time administrator action (step 6) | Single assignment, never repeated |

Candidates to add later, only if the need appears:

- **Access deployment pipeline**: if workloads are added often, wrap
  `access.bicep` (what-if, then deploy) in a pipeline that uses a *separate*
  elevated connection behind an ADO environment with required approvers.
- **Self-deallocate backfill**: a small pipeline that grants the
  self-deallocate role to VMs built before it was enabled. Today, re-running
  the provision pipeline for the RITM does the same.

## 2. Prerequisites

Confirm before starting:

- [ ] The AVD subscription, peered VNet and subnet, personal host pool,
      desktop application group, and workspace exist.
- [ ] The host pool is **Personal** with **Direct** assignment.
- [ ] Its custom RDP properties include `targetisaadjoined:i:1` and
      `enablerdsaadauth:i:1`.
- [ ] Windows automatic MDM enrollment is configured in the tenant.
- [ ] A Compute Gallery image definition (or the Marketplace fallback) is
      chosen for session hosts.
- [ ] Quota for the session-host VM family is available in the region.
- [ ] You hold ADO **Project Administrator** (or Build Administrator plus
      Endpoint Administrator) in the target project.
- [ ] The ADO team has confirmed which existing service connection to use.

## 3. Create the repository

**Who:** ADO engineer.

1. In ADO, **Repos > Files > New repository** (or the repository dropdown >
   **New repository**). Use type **Git**, a name such as
   `avd-session-host-automation`, and leave it empty (no README, no
   `.gitignore`).
2. Clone it to your workstation.
3. Copy the **contents** of this folder into the root of the clone, not the
   folder itself. The pipelines use repository-root paths such as
   `scripts/...`; a nested folder breaks them.
4. Make sure the hidden **`.gitignore`** came across. File Explorer hides
   dotfiles by default, and `.gitignore` is what keeps the technician settings
   file and run reports out of the repository. From PowerShell:

   ```powershell
   Copy-Item -Path '<source>\AvdSessionHostAutomation\*' -Destination '<clone>' -Recurse -Force
   Copy-Item -LiteralPath '<source>\AvdSessionHostAutomation\.gitignore' -Destination '<clone>' -Force
   Get-ChildItem -LiteralPath '<clone>' -Force | Select-Object Name
   ```

5. Commit and push to `main`. Confirm `main` is the default branch under
   **Project settings > Repositories > (repository) > Branches** (or Repos >
   Branches).

## 4. Service connection, Graph consent, and custom roles

**Who:** ADO engineer (connection details), Entra team (consent), elevated
administrator (roles).

### 4.1 Identify the identity behind the shared connection

1. **Project settings > Service connections**, open the shared AVD
   connection.
2. Find the backing app registration or managed identity, using the
   connection's link to manage the app registration or service principal.
   Record its **application (client) ID**.
3. Resolve its **service-principal object ID**, which is what Azure RBAC and
   `access.bicep` use:

   ```bash
   az ad sp show --id <application-client-id> --query '{appId:appId, objectId:id, displayName:displayName}'
   ```

   The Azure portal's role-assignment picker shows object IDs, not app IDs,
   and GUID search in it can return nothing. Search by display name and match
   the object ID.

### 4.2 Graph application permissions

Send the Entra team the template in section 9 of the access doc. They add
these **Application** permissions to the app and grant admin consent:
`User.Read.All`, `Device.Read.All`, `DeviceManagementManagedDevices.Read.All`,
and `Machine.Read.All` on WindowsDefenderATP only if the MDE gate will be
enabled.

### 4.3 Deploy the custom roles (once per workload, only when needed)

The build writes role assignments only in two cases, and Contributor cannot
write role assignments. Decide first whether this step applies:

| `AVD_USER_ACCESS_MODE` | `AVD_SELF_DEALLOCATE_ROLE_ID` | Step 4.3 |
|---|---|---|
| `Group` | `''` (idle self-deallocate off) | **Skip it.** The build makes no role grants. |
| `Group` | set | Required, for the per-VM self-deallocate grant. |
| `Direct` | either | Required, for the end-user grants. |

**Group mode prerequisites.** Before skipping this step, confirm that the
Entra group the request workflow adds users to holds:

- **Virtual Machine User Login** at the session-host resource group or a
  wider scope. A grant on the application group does not cover VM sign-in;
  Entra-joined hosts check this role against the VM.
- **Desktop Virtualization User** on the desktop application group.

Set `AVD_ACCESS_GROUP_ID` to this group's object ID to have the build add
the user to it (step 4.4). Without it, the build does not check membership:
the request workflow must add the user before they sign in, or the desktop
is ready but the sign-in is refused.

Otherwise, the administrator activates the JIT elevation from the access doc, then runs
the following from the repository root. Under the shared-connection model,
pass the same object ID three times:

```powershell
$parameters = @(
    'workload=<workload>'
    'sessionHostResourceGroupName=<vm-rg>'
    'hostPoolResourceGroupName=<host-pool-rg>'
    'networkResourceGroupName=<network-rg>'
    'deploymentPrincipalId=<object-id>'
    'readinessPrincipalId=<object-id>'
    'assignmentPrincipalId=<object-id>'
)
az deployment sub what-if --location <region> --template-file infra/access.bicep --parameters @parameters
az deployment sub create --location <region> --template-file infra/access.bicep --parameters @parameters `
    --query properties.outputs.selfDeallocateRoleDefinitionId.value -o tsv
```

Review the what-if before creating: it should show only role definitions and
role assignments. Record the GUID printed by the create command; it becomes
`AVD_SELF_DEALLOCATE_ROLE_ID` in step 5. Then end the elevation.

When this step applies, it is required even under Contributor: Contributor
cannot write role assignments, and the build grants the end user's sign-in
and desktop roles (Direct mode) or the VM's self-deallocate role.

### 4.4 Access group ownership (when the build adds users to a group)

When a workload sets `AVD_ACCESS_GROUP_ID`, the Assign stage adds the
requested-for user to that Entra group. The service principal behind the
assignment connection must be an **owner** of the group. It needs no Graph
write permission. Owner rights reach only the groups it owns: a lab test with
an app-only token (Graph `User.Read.All` only) added a member to the group
it owned and got 403 on a group it did not own. The full test is in section
2 of the access doc.

1. The Entra team adds the service principal as an owner: in the Entra admin
   center, open the group > **Owners** > **Add owners** and search for the
   app's name, or run:

   ```powershell
   az rest --method post --url "https://graph.microsoft.com/v1.0/groups/<group-object-id>/owners/`$ref" `
       --headers Content-Type=application/json --body '@owner.json'
   ```

   where `owner.json` holds
   `{"@odata.id":"https://graph.microsoft.com/v1.0/directoryObjects/<sp-object-id>"}`.
   Use the service principal's **object ID**, not the application ID.
2. The group must be a cloud security group with **Assigned** membership.
   The build refuses a dynamic group, a group synced from on-premises AD,
   and a role-assignable group.
3. Record the group's object ID; it becomes `AVD_ACCESS_GROUP_ID` in step 5.

In the lab, listing the group's owners through Graph with an Azure CLI
sign-in returned no service principal, even though the ownership was in
place. To confirm ownership, check the service principal's side instead:
`az rest --method get --url https://graph.microsoft.com/v1.0/servicePrincipals/<sp-object-id>/ownedObjects`
lists the group.

Ownership also lets the service principal change the group's settings and
owners, or delete it. Anyone who can change the pipeline YAML acts with
those rights, so the branch protection in step 9 covers this too.

## 5. Variable groups

**Who:** ADO engineer.

### 5.1 Workload group (required)

1. **Pipelines > Library > + Variable group**. Name it exactly
   `avd-prod-<workload>`, matching the entry you add to the pipeline YAML in
   step 7.
2. Add every variable from
   [../config/avd-prod-workload.variables.example.yml](../config/avd-prod-workload.variables.example.yml)
   with real values:
   - set all three `AVD_*_SERVICE_CONNECTION` variables to the shared
     connection's **name**, exactly as shown in Service connections;
   - set `AVD_USER_ACCESS_MODE` to `Group` when an Entra group already grants
     desktop access (the step 4.3 prerequisites), or `Direct` to have the
     build grant the roles per user;
   - set `AVD_SELF_DEALLOCATE_ROLE_ID` to the GUID from step 4.3, or `''`
     when step 4.3 was skipped;
   - set `AVD_ACCESS_GROUP_ID` to the access group's object ID from step
     4.4, or `''` to leave group membership to the request workflow;
   - set the OS disk with `AVD_OS_DISK_SKU`, `AVD_OS_DISK_SIZE_GB`, and
     `AVD_OS_DISK_PERFORMANCE_TIER` (see 5.3). `AVD_OS_DISK_SKU` must be set
     (`StandardSSD_LRS` or `Premium_LRS`); an undefined size means 256 GiB,
     and an undefined or `''` tier means the baseline;
   - set `AVD_REQUIRED_APP_NAMES_JSON` to the exact installed DisplayNames of
     the base applications, for example `["App One","App Two"]`. Use the full
     names, not substrings. `[]` disables the app gate.
3. Under **Pipeline permissions** for the group, leave open access off. You
   authorize the provision pipeline in step 8.
4. For each additional workload, repeat with its own group.

### 5.2 ServiceNow group (only when ServiceNow goes live)

Create `avd-prod-servicenow` from
[../config/avd-prod-servicenow.variables.example.yml](../config/avd-prod-servicenow.variables.example.yml).
Click the lock icon on `SN_CLIENT_SECRET` (and `SN_PASSWORD` if Basic auth is
used) to make them secret. Technician-only builds never load this group, so it
can wait.

### 5.3 Choosing OS disk performance

Every build gets a **256 GiB** OS disk unless `AVD_OS_DISK_SIZE_GB` says
otherwise. The Windows image's C: volume is about 127 GiB. Windows does not
grow it to fill a larger disk, so the template's `ExtendOsVolume` step
extends C: at build time. A lab build went from 126.4 GiB to 255.4 GiB with
no reboot.

The disk's size and type set its baseline performance. For Premium SSD, a
**performance tier** raises IOPS and throughput without changing the size.
Changing the tier needs no downtime, and Azure bills the disk at the tier's
price.

| Workload setting | Disk | Provisioned IOPS | Throughput | Burst (credit-based, up to 30 min) | List price, centralus |
|---|---|---|---|---|---|
| `StandardSSD_LRS`, tier `''` (default) | E15 | up to 500 | up to 100 MB/s | 600 IOPS, 150 MB/s | $19.20/month plus $0.002 per 10,000 operations |
| `Premium_LRS`, tier `''` | P15 | 1,100 | 125 MB/s | 3,500 IOPS, 170 MB/s | $38.01/month |
| `Premium_LRS`, tier `P20` | P20 | 2,300 | 150 MB/s | 3,500 IOPS, 170 MB/s | $73.22/month |
| `Premium_LRS`, tier `P30` | P30 | 5,000 | 200 MB/s | none needed: the baseline exceeds the burst ceiling | $135.17/month |
| `Premium_LRS`, tier `P40` | P40 | 7,500 | 250 MB/s | none needed | $259.05/month |

Performance figures are from
[Scalability and performance targets for VM disks](https://learn.microsoft.com/azure/virtual-machines/disks-scalability-targets),
[Managed disk bursting](https://learn.microsoft.com/azure/virtual-machines/disk-bursting),
and [Performance tiers](https://learn.microsoft.com/azure/virtual-machines/disks-change-performance).
Prices are Azure retail list prices from November 2026, before any discounts.
Disks are billed while the VM is deallocated, so the tier costs the same
whether or not the desktop is in use.

**The VM size caps disk performance too.** `Standard_E4bs_v5` allows 12,100
uncached IOPS and 340 MB/s, so every tier above fits. `Standard_E2bs_v5`
allows 6,050 IOPS and 170 MB/s, which is below P30's 200 MB/s. The OS disk
uses ReadWrite host caching, so repeated reads of the same files are served
from the host cache rather than the disk.

**Approval above the P15 baseline.** The default is `StandardSSD_LRS`
(E15). `Premium_LRS` at its P15 baseline is the step up. Any tier above the
P15 baseline (P20, P30, P40) raises the disk's monthly cost two to seven
times, so it needs evidence from metrics and spend approval before it is set
for a workload or a single desktop. Submit:
- two weeks of these Azure Monitor metrics from desktops on the P15
  baseline, covering normal working days:
  - **OS Disk IOPS Consumed Percentage**
  - **OS Disk Bandwidth Consumed Percentage**
  - **OS Disk Latency**
  - **OS Disk Used Burst IO Credits Percentage**
- what the users were doing when the disk was the limit, for example builds
  or package restores;
- the requested tier, the number of desktops, and the monthly cost
  difference from the table above.

The evidence supports a higher tier when IOPS or bandwidth consumption sits
near 100%, or burst credits run out, during normal work. Check the VM size's
limits before raising the tier: a tier the VM size cannot use costs more and
gives nothing.

**Developer performance on the Citrix systems.** The slowdowns developers
report on the current Citrix-managed systems trace to FSLogix and other
platform bottlenecks, not to OS disk performance. They are not evidence for
a higher disk tier on these desktops. Measure these desktops on their own.

For reference, what the tiers above P15 add for build workloads, which are
limited by IOPS and latency more than by throughput:
- **P15 (Premium, baseline)** already bursts to 3,500 IOPS. The credits last
  about 30 minutes at full rate and refill in under a day, which covers
  short builds.
- **P20** raises the sustained rate to 2,300 IOPS but keeps the same 3,500
  burst ceiling as P15, for about twice the price. It is the weakest value
  of the options.
- **P30** is the first tier whose sustained rate (5,000 IOPS, 200 MB/s) is
  above the burst ceiling. Long or back-to-back builds never drop to a
  throttled baseline.

Separately from the disk, Windows 11's
[Dev Drive](https://learn.microsoft.com/windows/dev-drive/) targets build
performance by reducing Defender scanning overhead on source and package
folders. It is not configured by this build and has not been tested here.

**Changing an existing desktop.** A variable change applies to new builds
only. To change one existing disk:

```powershell
az disk update --resource-group <vm-rg> --name <vm-name-lowercase>-osdisk --set tier=P20
```

Azure allows a tier downgrade once every 12 hours. A rebuild of the same RITM
(with `-Force` if its earlier run succeeded) sets the tier only when
`AVD_OS_DISK_PERFORMANCE_TIER` names one, which can also lower it; with `''`
the disk keeps its current tier. A rebuild never resizes an existing disk.

## 6. Power management

**Who:** host-pool owner, subscription team, and Intune team.

1. **Start VM on Connect:** in the host pool's **Properties**, set
   *Start VM on Connect* to **Yes**. Then grant *Desktop Virtualization Power
   On Contributor* to the Azure Virtual Desktop service principal (app ID
   `9cdead84-a844-4324-93f2-b2e6bb768d07`) at **subscription** scope. The
   commands are in section 8.1 of the access doc; Microsoft documents that a
   lower scope breaks the feature.
2. **Idle self-deallocate:** nothing to do in Azure. The provision pipeline
   grants each VM's identity the role at build time when
   `AVD_SELF_DEALLOCATE_ROLE_ID` is set. If step 4.3 was skipped, the
   variable is `''`, no VM gets the role, and idle power-off is off: the
   guest task below would find no permission to deallocate. Hosts then stay
   running until stopped some other way.
3. **Guest scripts (Intune Remediations):** the Intune team creates one
   script package. Remediations need each user of the devices to hold
   Windows Enterprise E3 or E5, Windows Education A3 or A5, or Windows VDA
   per user; AVD users normally already do.
   1. In the Intune admin center, go to **Devices** > **Manage devices** >
      **Scripts and remediations** > **Create script package**. Name it, for
      example, `AVD - Self deallocate when idle`.
   2. Upload the files rather than pasting them, so the encoding stays
      UTF-8:
      - **Detection script file:**
        [../endpoint/Detect-AvdSelfDeallocate.ps1](../endpoint/Detect-AvdSelfDeallocate.ps1)
      - **Remediation script file:**
        [../endpoint/Invoke-AvdSelfDeallocate.ps1](../endpoint/Invoke-AvdSelfDeallocate.ps1)
   3. Settings:
      - **Run this script using the logged-on credentials:** No (runs as
        SYSTEM).
      - **Enforce script signature check:** No.
      - **Run script in 64-bit PowerShell:** Yes. Both scripts must run in
        the same 64-bit view of the registry, where the remediation leaves
        its marker for the detection script.
   4. Assign it to the AVD session-host device group with schedule
      **Hourly**, repeating every **1** hour.

   How it behaves:
   - Detection exits 1 only when the host has no session (active or
     disconnected) and has been up at least 60 minutes.
   - Intune then runs the remediation. It re-checks both gates, proves the
     VM's identity can read the VM, and schedules a one-time SYSTEM task
     (`\AvdSessionHostAutomation\AvdSelfDeallocate`) for 10 minutes later.
     It does not deallocate directly. If it did, the VM would stop before
     Intune could upload the result.
   - Intune runs detection again. It reports "Deallocation scheduled ..."
     (exit 0), so the console shows the issue as fixed.
   - When the task fires, it checks for sessions again. If a user connected
     during the 10 minutes, it does nothing. Otherwise it deallocates the VM.
   - An idle host therefore deallocates within about 70 minutes of
     qualifying.

   The task runs a copy of the script that the remediation installs in
   `C:\Program Files\AvdSessionHostAutomation`, a folder standard users
   cannot write. The task cannot report to Intune itself. It records its
   outcome (accepted, cancelled, or failed) in
   `HKLM:\SOFTWARE\AvdSessionHostAutomation\SelfDeallocate\LastResult`, and
   once an outcome is recorded, each detection output line (except a
   detection failure) ends with "Last self-deallocate: ...". The
   outcome therefore shows in the console after the next detection run,
   normally the first one after the user's next connection starts the VM.
   Detection exit 2 means detection itself failed; the output column shows
   why.

   Intune passes no parameters to these scripts, so the configuration is in
   the script defaults:
   - The 60-minute threshold is `MinimumUptimeMinutes` in both files.
     Change both together; the CI Pester suite fails if they differ.
   - The 10-minute delay is `DeallocateDelayMinutes` in the remediation
     script. The suite also checks that it stays at least 10 minutes below
     the detection script's `MarkerValidMinutes` (30).

   Pilot first: on one host, run the remediation script with `-WhatIf` from
   an elevated prompt. It tests the managed identity and its role without
   deallocating, even while you are signed in:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-AvdSelfDeallocate.ps1 -WhatIf
   ```

   "Identity check passed" means the VM's identity is enabled and can read
   the VM, normally through the self-deallocate role. It does not test the
   deallocate permission; the first real run proves that. `-WhatIf` installs nothing, registers no
   task, and writes no state. Run the whole file: running a selection
   skips the parameter defaults. Hosts fetch Remediations policy at startup
   and every 8 hours, so allow time for the assignment to arrive, or use the
   device's **Run remediation (preview)** action to run it on demand.

## 7. Set the workload list in the pipeline YAML

**Who:** ADO engineer, through a pull request once branch policies exist (or
directly on the first commit).

In `pipelines/azure-pipelines-avd-provision.yml`, replace `example-workload`
in both `default:` and `values:` with your real workload names:

```yaml
  - name: workload
    displayName: Workload
    type: string
    default: finance
    values:
      - finance
      - engineering
```

ServiceNow does not currently send `workload`, so for now the `default` is
the workload every ServiceNow-queued build uses. ServiceNow will send
`workload` in the future, and each request will then select its own workload.
Each listed name needs its variable group from step 5.

## 8. Create the two pipeline definitions

**Who:** ADO engineer.

### 8.1 Provision pipeline

1. **Pipelines > New pipeline > Azure Repos Git**, select the repository.
2. **Existing Azure Pipelines YAML file**, branch `main`, path
   `/pipelines/azure-pipelines-avd-provision.yml`.
3. Use the Run dropdown and choose **Save**, not Run.
4. Rename it (**...** menu > **Rename/move**) to
   `AVD - Provision Session Host`.
5. Record the **pipeline ID**, the `definitionId=` number in the pipeline's
   URL. The technician launcher and the ServiceNow REST Message both need it.
6. Authorize resources for this pipeline only:
   - **Project settings > Service connections >** shared connection
     **> ... > Security > Pipeline permissions**: add this pipeline.
   - **Pipelines > Library >** each `avd-prod-*` group **> Pipeline
     permissions**: add this pipeline.

   If you skip this, the first run pauses with *"This pipeline needs
   permission to access a resource"*; a resource administrator can click
   **Permit** then. Pre-authorizing avoids the pause.

### 8.2 CI validation pipeline

1. **Pipelines > New pipeline > Azure Repos Git**, same repository,
   **Existing Azure Pipelines YAML file**, path `/pipelines/ci-validate.yml`.
2. **Save**, then rename to `AVD - CI Validate`.
3. It needs no service connection or variable group. Attach it to `main` in
   step 9.

## 9. Protect `main`

**Who:** ADO engineer.

Anyone who can change the YAML on a branch the service connection trusts can
act with that connection's rights, which under the shared model is
Contributor on the whole subscription. These controls make the reviewed code
on `main` the only code that can use it.

1. **Repos > Branches >** `main` **> ... > Branch policies**:
   - **Require a minimum number of reviewers**: at least 1, and do not allow
     requestors to approve their own changes.
   - **Build validation > +**: pipeline `AVD - CI Validate`, trigger
     *Automatic*, policy *Required*, build expiration *Immediately when main
     is updated*.
   - **Automatically included reviewers**: a reviewer group, required, for
     paths `/infra/*;/pipelines/*;/scripts/*;/endpoint/*`.
2. **Repository security**: limit **Bypass policies when pushing** and
   **Bypass policies when completing pull requests** to administrators.
3. **Service connection > Approvals and checks > + > Branch control**: allow
   only `refs/heads/main` and tick *Verify branch protection*. Queued runs
   from any other branch can then never use the connection.

   **Coordinate this check first.** Checks apply to every pipeline that uses
   the connection. If the shared connection serves other pipelines that run
   from other branches, this check blocks them. In that case, ask for a
   dedicated AVD connection, or have the connection owner decide.

## 10. Queue permissions for people and ServiceNow

**Who:** ADO engineer.

On **AVD - Provision Session Host > ... > Manage security**:

- **Technicians group**: *Queue builds* **Allow**; leave *Edit build
  pipeline* and *Administer build permissions* not set or **Deny**.
- **ServiceNow queue identity** (when live): *Queue builds* **Allow** on this
  pipeline only.

Project **Contributors** inherit *Queue builds* on all pipelines by default.
If technicians or the ServiceNow identity are Contributors, a PAT's scope does
not restrict which pipelines they can queue. Restricting to this one pipeline
requires them to be outside Contributors, or denied elsewhere.

## 11. Technician tooling

**Who:** ADO engineer, then technicians.

1. Copy `technician/Start-AvdBuild.settings.example.json` to
   `technician/Start-AvdBuild.settings.json` and fill in `organization`,
   `project`, `pipelineId` (from step 8.1), and `branch` (`main`). The real
   file is git-ignored; distribute it with the script, not through the repo.
2. Technicians run it from PowerShell 7 after `az login`; see the
   main README. The Run pipeline panel works too, but it has no
   duplicate-RITM check.
3. Give the technicians group **Read** on this repository, so they can
   download the `technician` folder, and **Reader** on each workload's host
   pool, so they can check for an existing desktop before a build. The
   steps they follow are in [L2-BUILD-PLAYBOOK.md](L2-BUILD-PLAYBOOK.md).

## 12. First-build acceptance

Run in this order, using a test RITM number and a licensed test user:

1. **Pull request check**: open a trivial pull request; confirm
   `AVD - CI Validate` runs and must pass before completion.
2. **What-if from the launcher**: `Start-AvdBuild.ps1 ... -WhatIf`. It
   compiles the run with your values (a preview) and starts nothing. This
   catches YAML errors and an unknown workload name early.
3. **Azure what-if from your own session**: copy
   [../examples/Invoke-AvdDryRun.example.ps1](../examples/Invoke-AvdDryRun.example.ps1)
   to `examples/Invoke-AvdDryRun.ps1` (git-ignored), replace every
   `<PLACEHOLDER>` with the value from the workload variable group, then, in
   PowerShell 7.2 or later after `az login --tenant <tenant-id>`:

   ```powershell
   ./examples/Invoke-AvdDryRun.ps1 -RitmNumber RITM0012345 -RequestedForUpn testuser@contoso.com
   ```

   It runs the Provision stage's checks and the real ARM what-if, always with
   `-WhatIf`, so it never renews the token or deploys. It passes only when the
   VM, NIC, and three extensions are creates, nothing else changes, and the
   NIC has no public IP. It runs as you, not the service connection: ARM what-if
   needs the same rights as the deployment (Contributor on the session-host
   resource group is enough) plus Graph read on the user. The report holds
   tenant resource IDs and is written to your temp folder; delete it after.
4. **Technician-mode build**: queue for real. Confirm:
   - the Provision stage's `session-host-what-if.json` artifact shows Create
     only for the VM, its NIC, and the three extensions (the OS disk is part
     of the VM), with nothing touching the network or host pool;
   - the Readiness stage's run summary shows every gate passed;
   - the user can sign in to the desktop;
   - when self-deallocate is configured, the VM identity holds
     `AVD Prod Self Deallocate <workload>` on its own VM;
   - in Group mode, the build created no role assignment for the user;
   - when `AVD_ACCESS_GROUP_ID` is set, the Assign stage log shows "Added
     '<upn>' to group" (or "already a member") and the user is a direct
     member of the group;
   - the OS disk has the workload's SKU, size, and tier
     (`az disk show -g <vm-rg> -n <vm-name-lowercase>-osdisk --query "{sku:sku.name,size:diskSizeGB,tier:tier}"`),
     and C: in the guest fills the disk.
5. **Power cycle** (after the step 6 Remediations package is assigned):
   leave the desktop idle with the user signed out. Confirm:
   - the package's device status shows the issue fixed, with post-remediation
     detection output "Deallocation scheduled ...";
   - the VM deallocates about 10 minutes later;
   - the desktop starts again when the user connects;
   - the next detection output contains "Last self-deallocate: <time>
     Deallocation of '<vm>' accepted".
6. **Failure path**: queue with a disabled or nonexistent test UPN. The build
   should fail in Provision before any VM is created.
7. **Failure and rerun**: cancel a test build during Readiness. Confirm the
   OnFailure stage ran, the session host is in drain mode, and the VM is
   deallocated. Queue a new run with the same RITM and confirm it starts the
   VM, completes, and lifts drain mode.
8. **ServiceNow mode** (when live): queue from a test RITM; confirm the RITM
   moves through In Progress to Ready with the hostname written back.

## 13. Adding a workload later

1. If step 4.3 applies to the new workload, the elevated administrator
   deploys `access.bicep` for it and records its self-deallocate role GUID.
   In Group mode, confirm the workload's Entra group holds the two roles
   over its session-host resource group and application group instead.
2. Create `avd-prod-<workload>` (step 5.1) and authorize the provision
   pipeline for it (step 8.1).
3. Pull request: add the name to the YAML `values` list (step 7).
4. If its session hosts live in a new resource group, the Start VM on Connect
   role already covers it (subscription scope); confirm the Intune task
   targets its devices.
5. Idle reclaim:
   - Add the name to the `workloads` default list in
     `azure-pipelines-avd-reclaim.yml`, and to the `values:` list in
     `azure-pipelines-avd-reclaim-exempt.yml` (step 14.3).
   - Add `AVD_RECLAIM_MODE: Report` to its group.
   - Authorize both reclaim pipelines for the group (step 14.4).
   - Roll it out as in step 14.6.

## 14. Idle reclaim (decommission)

The daily pipeline flags unused desktops, emails users and managers, and
decommissions desktops whose notice period has passed. How it works:
[RECLAIM-PROCESS.md](RECLAIM-PROCESS.md). It runs on the same shared
connection as the build. Steps 1-13 must be complete first.

| Pipeline definition | YAML | Runs when | Purpose |
|---|---|---|---|
| **AVD - Idle Reclaim** | `pipelines/azure-pipelines-avd-reclaim.yml` | Daily at 06:00 UTC (YAML schedule, `main` only) | Plan, notify, decommission, report, per workload |
| **AVD - Reclaim Exempt** | `pipelines/azure-pipelines-avd-reclaim-exempt.yml` | Queued by a technician | Exempts one desktop for up to 90 days, or ends an exemption |

### 14.1 Permissions for the shared connection's identity

**Who:** the Entra, Exchange, and Azure subscription teams, through the
templates in
[SERVICE-ACCOUNTS-AND-PERMISSIONS.md section 9](SERVICE-ACCOUNTS-AND-PERMISSIONS.md#9-copypaste-request-templates).
What each item is for:
[section 2.1](SERVICE-ACCOUNTS-AND-PERMISSIONS.md#21-idle-reclaim-additions).

1. **Graph application permissions** (Entra team), on the app behind the
   shared connection:
   - `Device.ReadWrite.All`;
   - `DeviceManagementManagedDevices.ReadWrite.All`.

   `User.Read.All` is already held for the build. Skip both if
   `AVD_RECLAIM_DELETE_DEVICES` will be `false`. Skip only the Intune one if
   it will be `EntraOnly`.
2. **Sender mailbox** (Exchange team), in Graph mail mode:
   - Create or choose a shared mailbox.
   - Grant `Application Mail.Send` limited to that mailbox, with RBAC for
     Applications (template in section 9).
   - Confirm that **no** Entra admin consent for `Mail.Send` exists on the
     app. The two grants are combined, so a tenant-wide consent would let it
     send as anyone.
   - The grant takes 30 minutes to 2 hours to apply.
   - ExchangeOnlineManagement 3.11 needs PowerShell 7.4.6 or later. On an
     older PowerShell 7, run the commands in Windows PowerShell 5.1.
3. **Role-assignment delete** (elevated administrator). Only for a workload
   where step 4.3 deployed `access.bicep`: redeploy it with the same
   parameters. The two Assign roles then gain
   `Microsoft.Authorization/roleAssignments/delete`, under the same ABAC
   condition as the grants. Without it, decommission still works but leaves
   the user's grants orphaned, with a warning.
4. **Group ownership.** Already in place from step 4.4; nothing new.
5. **SMTP mode only:**
   - **Anonymous relay** (no credentials; the relay allow-lists the agent's
     IP address): no Key Vault is needed. Leave `AVD_RECLAIM_KEY_VAULT_NAME`
     empty; the pipeline then skips the Key Vault step and sends without
     signing in.
   - **Authenticated relay:** create a Key Vault, or use an existing one,
     with secrets `avd-reclaim-smtp-username` and
     `avd-reclaim-smtp-password`, set `AVD_RECLAIM_KEY_VAULT_NAME` to it,
     and grant the identity **Key Vault Secrets User** on it.
   - The relay must be reachable from the agent. Microsoft-hosted agents
     need a relay that accepts mail from the internet. For an on-premises
     relay, run the reclaim job on a self-hosted pool: set `pool: name:`
     on the `Reclaim` job in the reclaim YAML to the pool's name. Only the
     reclaim pipeline moves; the build pipeline stays on Microsoft-hosted
     agents.
   - Self-hosted agents need PowerShell 7.2 or later and the Azure CLI. On
     a **Windows** agent the job's first step, *Check PowerShell 7 and the
     Azure CLI* ([agent/Install-AvdAgentTool.ps1](../agent/Install-AvdAgentTool.ps1)),
     handles this without an administrator:
     - a copy already on the agent's PATH is used as it is (PowerShell only
       when 7.2 or later; any Azure CLI version);
     - otherwise it installs the pinned ZIP packages (PowerShell 7.6.11 LTS,
       Azure CLI 2.94.1) into the agent tool folder,
       `$(Agent.ToolsDirectory)`, and puts them on PATH for the rest of the
       job. The folder is kept between runs, so the download (about 200 MB)
       happens once per version;
     - each download is checked before use. The PowerShell ZIP must match the
       hash published with its GitHub release, and `pwsh.exe` must be
       signed by Microsoft. The Azure CLI ZIP must match a pinned hash (one
       is recorded in the script for the default version), and `python.exe`
       must be signed by the Python Software Foundation. A failed check
       stops the job before anything else runs.

     For that first install the agent needs outbound HTTPS to `github.com`
     and `release-assets.githubusercontent.com` (PowerShell) and
     `azcliprod.blob.core.windows.net` (Azure CLI). Where that is blocked,
     put the ZIPs on an internal mirror and set `AVD_AGENT_PWSH_ZIP_URL` and
     `AVD_AGENT_AZURE_CLI_ZIP_URL`, each with its `_SHA256`. To change a
     version, set `AVD_AGENT_PWSH_VERSION` or `AVD_AGENT_AZURE_CLI_VERSION`
     together with its hash (`AVD_AGENT_PWSH_SHA256` is optional for the
     GitHub download). These are all optional variables in
     `avd-prod-reclaim` ([example](../config/avd-prod-reclaim.variables.example.yml)).
     The Azure CLI ZIP package is marked as preview by Microsoft. To use
     the MSI instead, have an administrator install it and restart the agent
     service; the step then finds it on PATH. A Linux agent skips the step,
     so install `pwsh` and `az` on it beforehand.
   - The agent must also reach Azure Resource Manager, Microsoft Graph, Key
     Vault, the relay, and ServiceNow when it is enabled. Allow the pipeline
     to use the pool on the pool's **Pipeline permissions** tab, or approve
     the first run.
6. **ServiceNow** (when live): the integration user also needs:
   - read access to `SN_CMDB_TABLE` and `sc_req_item`;
   - write access to the `SN_CMDB_RETIRED_FIELD` field and to `work_notes`.

### 14.2 Variable groups

**Who:** ADO engineer.

1. **Pipelines > Library > + Variable group** named exactly
   `avd-prod-reclaim`, from
   [../config/avd-prod-reclaim.variables.example.yml](../config/avd-prod-reclaim.variables.example.yml):
   - **`AVD_RECLAIM_SERVICE_CONNECTION`:** the shared connection's **name**.
     It must be in this group. The pipeline links this group at pipeline
     level, and Azure DevOps resolves connection names before it loads the
     stage-level workload groups, so a connection named only in a workload
     group fails the run at compile time. That failure was found in the lab.
   - **`AVD_RECLAIM_SENDER` and `AVD_RECLAIM_EUC_MAILBOX`:** the sender
     mailbox from 14.1, and the EUC or service desk mailbox. Without an EUC
     mailbox, a desktop with no reachable owner can never be notified, so it
     is never removed.
   - **`AVD_RECLAIM_SUPPORT_TEXT`:** one plain sentence telling users where
     to get help.
   - **`AVD_RECLAIM_DELETE_DEVICES`:** `true`, `EntraOnly`, or `false`, to
     match the permissions granted in 14.1.
   - **The rest:** keep the defaults (30 idle days, 7 notice days, threshold
     3, caps of 50 notices and 10 decommissions per workload per run)
     unless there is a reason to change them.

   Leave open access off.
2. In each `avd-prod-<workload>` group, add `AVD_RECLAIM_MODE` set to
   `Report`. **Do not** add `AVD_RECLAIM_ALLOW_DATE_OVERRIDE` to a
   production group; undefined means not allowed.
3. **ServiceNow retirement switch.** Add
   `AVD_RECLAIM_SERVICENOW_ENABLED` to `avd-prod-reclaim`, set to `false`.
   Decommission then makes no ServiceNow calls, even after
   `avd-prod-servicenow` exists for the build. Leave it off until the
   ServiceNow team is ready to receive retirements. To turn it on later:
   1. Add `SN_CMDB_TABLE`, `SN_CMDB_RETIRED_FIELD`, and
      `SN_CMDB_RETIRED_VALUE` to `avd-prod-servicenow`. First confirm the
      Retired value on your instance: query `sys_choice` with
      `name=cmdb_ci^element=install_status`.
   2. Do step 14.3, item 2.
   3. Set the switch to `true`. To stop ServiceNow retirement again at any
      time, set it back to `false`; nothing else needs to change.

### 14.3 Set the workload list in the reclaim YAML

**Who:** a developer, through a pull request.

1. In `pipelines/azure-pipelines-avd-reclaim.yml`, set the `workloads`
   parameter's `default:` list to every production workload. Scheduled runs
   use the defaults, so a workload missing here is never reclaimed.
2. Set `serviceNowEnabled` to `default: true` once `avd-prod-servicenow`
   exists. This only loads the group's credentials into the run.
   ServiceNow is called only while `AVD_RECLAIM_SERVICENOW_ENABLED` is
   `true` (14.2, item 3). With the parameter on and the switch off, nothing
   is sent to ServiceNow.
3. In `pipelines/azure-pipelines-avd-reclaim-exempt.yml`, set the
   `workload` parameter's `values:` list to the same workloads.

### 14.4 Create the two pipeline definitions

**Who:** ADO engineer.

1. **Pipelines > New pipeline > Azure Repos Git**, select the repository,
   **Existing Azure Pipelines YAML file**, branch `main`, path
   `/pipelines/azure-pipelines-avd-reclaim.yml`.
   - Choose **Save**, not Run.
   - Rename it to `AVD - Idle Reclaim`.
   - The schedule comes from the YAML. Do not add a schedule under
     **Triggers**: a UI schedule overrides the YAML one.
2. Repeat with `/pipelines/azure-pipelines-avd-reclaim-exempt.yml`. Rename it
   to `AVD - Reclaim Exempt`.
3. Authorize resources for these two pipelines only:
   - **Project settings > Service connections >** shared connection
     **> ... > Security > Pipeline permissions**: add both.
   - **Pipelines > Library >** `avd-prod-reclaim`, each `avd-prod-<workload>`,
     and `avd-prod-servicenow` if used **> Pipeline permissions**: add both.
   - SMTP mode: the Key Vault task reads secrets through the same
     connection, so no extra authorization is needed.
4. The branch control check from step 9 also covers these pipelines. The
   reclaim pipeline runs from `main`, so it passes the check.

### 14.5 Technician permissions

**Who:** ADO engineer.

- Grant technicians **Queue builds** on `AVD - Reclaim Exempt` only. The
  playbook procedure is
  [L2-BUILD-PLAYBOOK.md section 5.4](L2-BUILD-PLAYBOOK.md).
- Technicians never queue `AVD - Idle Reclaim`. Limit **Queue builds** on it
  to AVD engineering, because a manual run is the same as a scheduled one.

### 14.6 Rollout per workload

**Who:** AVD engineering.

| Mode | Leave it for | Check |
|---|---|---|
| `Report` | At least a week | Each run's summary: the Flag list matches desktops you know are unused; no orphan session hosts you can't explain |
| `Notify` | At least one notice period (7 days) | The first notices arrive with the right recipients; clears follow when people sign in; nothing fails |
| `Enforce` | Ongoing | The first decommissions in the run summary and in `reclaim-decom.json` |

To stop deletions at once, set the workload back to `Notify`. Nothing else
needs to change.

### 14.7 Acceptance

**Who:** AVD engineering, preferably in a non-production workload first.

1. **Report mode, scheduled run:** the run summary lists every desktop with
   a decision, and nothing changed. Check that no `Reclaim*` tags appear on
   any VM.
2. **Notify mode:** pick a test desktop that has been unused for 30 days, or
   wait for one. Check:
   - the email reaches the test user, with their manager on Cc;
   - the VM has `ReclaimTaggedOn`, `ReclaimNotifiedOn`, `ReclaimExpireOn`,
     and `ReclaimTagCount`;
   - signing in to the desktop clears the flag on the next run, and
     `ReclaimTagCount` is kept.
3. **Exempt pipeline:** exempt the test desktop for 1 day. Check that
   `ReclaimExemptUntil` is set and any flag is cleared. Then run with days
   `0` and check that the exemption is gone.
4. **Enforce mode,** on the test desktop only: let its notice period pass
   with the VM deallocated. After the next run, check:
   - the session host, VM, OS disk, and NIC are gone;
   - the user lost their grants and access group membership, if it was their
     only desktop;
   - the Entra (and Intune) records are gone;
   - with `AVD_RECLAIM_SERVICENOW_ENABLED` set to `true`, the CMDB CI is
     Retired and the RITM has a work note;
   - with it `false`, the run's `reclaim-decom.json` shows `RetireCmdbCi`
     as Skipped with "ServiceNow retirement is turned off", and nothing
     changed in ServiceNow.

   Then queue a second run and confirm it is a no-op.
