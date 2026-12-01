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

Create exactly **two** pipeline definitions. Everything else is either a
one-time administrative action or a deliberate non-goal.

| Pipeline definition | YAML | Runs when | Service connection | Purpose |
|---|---|---|---|---|
| **AVD - Provision Session Host** | `pipelines/azure-pipelines-avd-provision.yml` | Queued by a technician (Run pipeline panel or `technician/Start-AvdBuild.ps1`) or by ServiceNow | The shared AVD connection | Builds, checks, and assigns one desktop per RITM |
| **AVD - CI Validate** | `pipelines/ci-validate.yml` | Automatically on every pull request to `main`, through a branch policy | None | Lint, offline tests, and Bicep compile; deploys nothing |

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
| Decommission | Separate usage-gated process: 30 days unused triggers an email to the user and manager; 7 days with no use after that, the desktop is decommissioned automatically | Deleting resources is kept out of the build pipeline and its identities |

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
     `AVD_OS_DISK_PERFORMANCE_TIER` (see 5.3). The defaults are Standard SSD,
     256 GiB, and the baseline tier;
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
also converges the tier, but it never resizes an existing disk.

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
   every detection output line ends with "Last self-deallocate: ...". The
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

   "Identity check passed" means the VM's identity is enabled and holds the
   self-deallocate role on that VM. `-WhatIf` installs nothing, registers no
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
   - the Provision stage's `session-host-what-if.json` artifact shows only
     creates for the VM, NIC, disk, and extensions, with nothing touching the
     network or host pool;
   - the Readiness stage's run summary shows every gate passed;
   - the user can sign in to the desktop;
   - when self-deallocate is configured, the VM identity holds
     `AVD Prod Self Deallocate` on its own VM;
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
   - the next detection output ends with "Last self-deallocate: ...
     accepted".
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
