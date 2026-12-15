# AVD session-host automation

One Azure DevOps pipeline builds a single
private, Entra-joined Windows 11 personal desktop per ServiceNow RITM into
infrastructure that **already exists**: the AVD subscription, the peered VNet
and session-host subnet, the personal host pool, the desktop application
group, and the workspace. None of those are ever created, modified, or
deleted here.

Each build:
- validates the request;
- deploys the VM (named `AVD<RITM digits>`) with the workload's OS disk
  (256 GiB by default; Premium SSD with a performance tier for heavier
  workloads), and extends C: to fill the disk;
- registers it in the existing host pool;
- runs pre-flight readiness gates (Entra join, Intune enrollment, required
  base apps, AVD `Available`) and reports the results back to the build run;
- adds the requested user to the workload's Entra access group when one is
  configured, then assigns them the desktop;
- when the request came from ServiceNow, writes the lifecycle back to the
  RITM.

After the build, each desktop manages its own power: Start VM on Connect
powers it on when its user connects, and an Intune-deployed guest task
deallocates it when idle (see [Power management](#power-management)).

A separate daily **idle reclaim** pipeline handles the end of a desktop's
life:
- it flags desktops unused for 30 days and emails the user and their
  manager;
- signing in clears the flag;
- after 7 more unused days it decommissions the desktop: session host, user
  access, Intune and Entra records, CMDB CI, and the VM with its disk and
  NIC.

It also counts how often each desktop is flagged, to find users who sign in
only to keep one. See [docs/RECLAIM-PROCESS.md](docs/RECLAIM-PROCESS.md).

MDE is delivered by Intune, so there is no Defender extension or agent step;
an optional read-only MDE onboarding gate exists for final acceptance runs.

## Two ways to start a build, one pipeline

[pipelines/azure-pipelines-avd-provision.yml](pipelines/azure-pipelines-avd-provision.yml)

| | ServiceNow (when its automation is live) | Technician (available now) |
|---|---|---|
| Starts the run | Flow Designer calls the Runs API | Run pipeline panel, or [technician/Start-AvdBuild.ps1](technician/Start-AvdBuild.ps1) |
| Parameters sent | `ritmNumber`, `ritmSysId`, `requestedHostName`, `requestedForUpn` | `workload`, `ritmNumber`, `requestedForUpn`; sys_id and host name left blank |
| Host name | Supplied and cross-checked against the RITM | Derived from the RITM |
| RITM updates | Automatic (In Progress / Ready / Failed) | Technician updates the RITM by hand |

Supplying `ritmSysId` is the switch: when present, the ServiceNow variable
group is loaded and the callback stages compile into the run; when blank,
the pipeline has no ServiceNow dependency at all, so technician builds work
before any ServiceNow configuration exists. A technician who knows the
sys_id may enter it to get automatic RITM updates.

## Identity model

The pipeline reads its three service-connection names from the workload
variable group, so it runs on either model without code changes:

- **Shared connection (this org's model, the assumed default):** point
  `AVD_DEPLOYMENT_SERVICE_CONNECTION`, `AVD_READINESS_SERVICE_CONNECTION`,
  and `AVD_ASSIGNMENT_SERVICE_CONNECTION` at the existing subscription-wide
  Contributor connection. The identity behind it still needs the Graph
  permissions and the role-assignment grants that Contributor lacks - see
  "Running on one shared service connection" in
  [docs/SERVICE-ACCOUNTS-AND-PERMISSIONS.md](docs/SERVICE-ACCOUNTS-AND-PERMISSIONS.md).
- **Least privilege (optional target state):** three WIF connections, one
  identity per stage, each holding only its stage's custom roles.

## Safety model

- [infra/session-host.bicep](infra/session-host.bicep) references the subnet
  with `existing` and declares no `Microsoft.DesktopVirtualization` resource.
  It can only create the VM, NIC, disk, and three extensions: Entra join, AVD
  agent, and the step that extends C:. The deploy script then sets the
  disk's performance tier, the one change made outside the template.
- [scripts/New-AvdSessionHost.ps1](scripts/New-AvdSessionHost.ps1) runs an
  ARM what-if first and blocks the deployment if it contains any Delete or
  Recreate, deploys in Incremental mode, and refuses a VM name that exists
  under a different RITM or user.
- [infra/access.bicep](infra/access.bicep) defines custom roles with **no
  resource delete actions**. The only delete is a role-assignment delete,
  for the idle reclaim's decommission, and it sits under the same ABAC
  condition as the grants. The assignment identity's ABAC condition permits
  exactly two kinds of grant (and removal): the two end-user roles to users, and the
  self-deallocate role to service principals; the build grants that role
  only to each VM's own identity, on that VM. It cannot grant Owner or
  anything else. The role GUIDs are namespaced so deploying them cannot
  overwrite earlier POC roles of the same name. With
  `AVD_USER_ACCESS_MODE: Group` and self-deallocate off, the build writes no
  role assignments and `access.bicep` is not deployed at all; an Entra group
  supplies the user's access instead.
- The build can add users only to a workload access group its service
  principal owns. Owning the group is the permission; no tenant-wide Graph
  write is granted. The group must be an assigned cloud security group.
- Host-pool write exists only to renew the registration token; the failure
  path (including a cancelled or timed-out run) drains the host
  (`allowNewSession=false`) and deallocates the VM, preserving it for
  investigation. Both act only on a VM tagged with the run's RITM and user,
  never on another request's desktop.
- Under the shared Contributor connection, subscription RBAC no longer
  limits the pipeline's identity, so these code guards plus restricted
  service-connection authorization and protected YAML are the effective
  controls.
- The build never deletes. Deletion happens only in the idle reclaim
  pipeline, and only under these limits:
  - the workload is in `Enforce` mode;
  - the VM is tagged `ManagedBy=AvdProduction`;
  - a notice was sent successfully and its full period has passed;
  - the VM is stopped, re-checked on fresh data immediately before;
  - at most `AVD_RECLAIM_MAX_DECOM_PER_RUN` per workload per day.
- Every mutating script supports `-WhatIf`, and the Pester suite proves
  `-WhatIf` performs zero changes.

## Power management

Details and rationale in section 8 of
[docs/SERVICE-ACCOUNTS-AND-PERMISSIONS.md](docs/SERVICE-ACCOUNTS-AND-PERMISSIONS.md).

- **Start VM on Connect:** enabled on the host pool, with the built-in
  *Desktop Virtualization Power On Contributor* role granted to the AVD
  first-party service principal (app ID `9cdead84-a844-4324-93f2-b2e6bb768d07`)
  at subscription scope - Microsoft documents that any lower scope breaks the
  feature. The AVD control plane powers a deallocated desktop back on when
  its user connects.
- **Idle power-off is usage-aware, not schedule-based.** AVD's personal
  autoscale was evaluated and rejected: these workloads run 24/7 and
  autoscale only reacts to disconnect/log-off events inside time phases, so
  a running host with zero sessions is never deallocated. Instead,
  `access.bicep` defines the `AVD Prod Self Deallocate <workload>` role (VM read +
  deallocate only) and the build's Assign stage grants it to each new VM's
  own system-assigned identity, on that VM only
  (`AVD_SELF_DEALLOCATE_ROLE_ID` in the variable group enables this). It
  needs `access.bicep`, so a workload that skips that deployment has no idle
  power-off.
- An Intune Remediations script package runs hourly on each host as SYSTEM.
  [endpoint/Detect-AvdSelfDeallocate.ps1](endpoint/Detect-AvdSelfDeallocate.ps1)
  is the read-only detection script: it reports the host idle when no
  session exists (active or disconnected) and uptime has passed the
  threshold.
  [endpoint/Invoke-AvdSelfDeallocate.ps1](endpoint/Invoke-AvdSelfDeallocate.ps1)
  is the remediation script. It re-checks those gates and verifies its own
  identity through IMDS. It then schedules its own deallocation 10 minutes
  later, so Intune receives the result before the VM stops. When the
  scheduled run fires, it checks for sessions again before it deallocates.
  It records the outcome, and the next detection run reports it to the
  Intune console. Deallocate, not shutdown, is what stops compute billing.
  Run it with `-WhatIf` on a host to test the identity's access to its VM without
  changing anything. Setup is step 6 of the deployment guide.

## Folder map

```text
.
├── .gitignore
├── PSScriptAnalyzerSettings.psd1       rules for the pipeline scripts (PowerShell 7)
├── README.md
├── agent/                              self-hosted agent bootstrap (Windows PowerShell 5.1)
│   ├── Install-AvdAgentTool.ps1        puts PowerShell 7 and the Azure CLI on PATH, installing them without admin
│   └── PSScriptAnalyzerSettings.psd1
├── config/
│   ├── avd-prod-reclaim.variables.example.yml   idle reclaim mail, thresholds, caps
│   ├── avd-prod-servicenow.variables.example.yml
│   └── avd-prod-workload.variables.example.yml
├── docs/
│   ├── BUILD-PROCESS.md                  how the build works, scripts, IaC practices
│   ├── DEPLOYMENT-GUIDE.md               Azure DevOps setup, pipelines, acceptance
│   ├── diagrams/
│   │   ├── l2-failure-triage.drawio      L2 failure flowchart (editable source)
│   │   └── l2-failure-triage.svg         the same, as shown in the playbook
│   ├── L2-BUILD-PLAYBOOK.md              manual builds from ServiceNow requests (L2)
│   ├── RECLAIM-PROCESS.md                idle detection, notices, decommission
│   └── SERVICE-ACCOUNTS-AND-PERMISSIONS.md   the full access request
├── examples/
│   ├── Invoke-AvdDryRun.example.ps1    ARM what-if dry run from your own session (copy, fill, run)
│   ├── Invoke-AvdReclaimDryRun.example.ps1   reclaim: read-only run against the real estate (copy, fill, run)
│   └── Invoke-AvdReclaimMock.ps1       reclaim: offline run against a made-up estate
├── endpoint/                           guest scripts delivered by Intune (PowerShell 5.1)
│   ├── Detect-AvdSelfDeallocate.ps1    Remediations detection script (read-only)
│   ├── Invoke-AvdSelfDeallocate.ps1    Remediations remediation script
│   └── PSScriptAnalyzerSettings.psd1
├── infra/
│   ├── access.bicep                    custom roles and assignments (admin, once per workload)
│   ├── session-host.bicep              one VM, reference-only
│   └── modules/scoped-role-assignment.bicep
├── pipelines/
│   ├── azure-pipelines-avd-provision.yml   the build
│   ├── azure-pipelines-avd-reclaim.yml     daily idle reclaim (scheduled)
│   ├── azure-pipelines-avd-reclaim-exempt.yml   exempt one desktop (technician)
│   └── ci-validate.yml                     PR validation gate
├── scripts/                            pipeline steps (PowerShell 7)
│   ├── Add-AvdUserToAccessGroup.ps1
│   ├── AvdReclaim.Common.ps1           shared reclaim functions (dot-sourced)
│   ├── Get-AvdReclaimPlan.ps1          reclaim: decide per VM (read-only)
│   ├── Invoke-AvdReclaimNotice.ps1     reclaim: flag, clear, email
│   ├── New-AvdSessionHost.ps1
│   ├── Remove-AvdReclaimedSessionHost.ps1   reclaim: decommission
│   ├── Send-AvdReclaimReport.ps1       reclaim: run summary and EUC digest
│   ├── Set-AvdDrainMode.ps1
│   ├── Set-AvdPersonalDesktopAssignment.ps1
│   ├── Set-AvdReclaimExemption.ps1     reclaim: exempt one desktop
│   ├── Set-AvdSessionHostPowerState.ps1
│   ├── Test-AvdProvisionRequest.ps1
│   ├── Update-ServiceNowRitm.ps1
│   └── Wait-AvdReadiness.ps1
├── servicenow/
│   ├── Queue-AvdPipeline.js            Flow Designer Action script
│   └── README.md                       request/callback contract
├── technician/                         manual build launcher (PowerShell 7; also runs on 5.1)
│   ├── L2-BUILD-PLAYBOOK.html          the L2 playbook offline, with command builder and per-RITM checklists
│   ├── PSScriptAnalyzerSettings.psd1
│   ├── Start-AvdBuild.ps1
│   └── Start-AvdBuild.settings.example.json
├── templates/                          reclaim notice email templates (HTML)
│   ├── reclaim-escalation.html
│   └── reclaim-notice.html
└── tests/
    ├── Invoke-AvdDryRun.Tests.ps1      dry-run template
    ├── L2Playbook.Tests.ps1            offline playbook page: no network, in step with the Markdown
    ├── Production.Tests.ps1            scripts, pipeline, and Bicep safety
    ├── PipelineContract.Tests.ps1      pipelines pass only parameters their scripts have
    ├── ReclaimExamples.Tests.ps1       reclaim mock and dry run
    ├── Reclaim.Tests.ps1               idle reclaim decisions, notices, decommission
    └── Start-AvdBuild.Tests.ps1        launcher
```

## Setup

Follow [docs/DEPLOYMENT-GUIDE.md](docs/DEPLOYMENT-GUIDE.md). It covers, in
order: importing this folder into a fresh Azure DevOps repository, the
service connection and Graph consent, the one-time custom-role deployment,
variable groups, the two pipeline definitions to create (**Provision** and
**CI Validate**), branch protection, queue permissions, power management, and
first-build acceptance. The permissions it requests from each team, and why,
are in
[docs/SERVICE-ACCOUNTS-AND-PERMISSIONS.md](docs/SERVICE-ACCOUNTS-AND-PERMISSIONS.md).

## Technician: start a build

L2 technicians follow [docs/L2-BUILD-PLAYBOOK.md](docs/L2-BUILD-PLAYBOOK.md):
request checks, the run, RITM notes, and what to do for each error. How the
build works end to end, and the IaC practices it follows, are in
[docs/BUILD-PROCESS.md](docs/BUILD-PROCESS.md).

Needs **Queue builds** on the pipeline. Either use the Run pipeline panel
(select the workload, enter the RITM number and requested-for UPN), or from
`technician/` in PowerShell 7:

```powershell
az login
.\Start-AvdBuild.ps1 -Workload <workload> -RitmNumber RITM0012345 -RequestedForUpn user@contoso.com -WhatIf
.\Start-AvdBuild.ps1 -Workload <workload> -RitmNumber RITM0012345 -RequestedForUpn user@contoso.com -Wait
```

The script refuses a RITM that has a run in progress or already succeeded
(`-Force` overrides the second case for an approved rebuild), previews the run
without starting it, and with `-Wait` prints text for the RITM work notes. A
failed build keeps the VM, drains it, and deallocates it so it stops costing
compute: do not delete it. Start it if you need to look inside. To finish the
build, queue a new run with the same RITM (no `-Force` needed after a failure):
it starts the VM, runs again only the extensions that did not succeed, and
completes readiness and assignment. "Rerun failed stages" in Azure DevOps also
works for a transient failure, but it reruns the original commit.

## Repository protection

Anyone who can change the pipeline YAML acts with the service connection's
rights, which under the shared Contributor model is the whole subscription.
Require pull requests, reviewers, and the CI Validate build on `main`, and
restrict the connection to `main` with a branch-control check. The exact
settings are in step 9 of the deployment guide.

## Validate

```powershell
# From the repository root (pwsh). pipelines/ci-validate.yml runs the same checks.
$findings = @(Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1)
$findings += @(Invoke-ScriptAnalyzer -Path ./endpoint -Settings ./endpoint/PSScriptAnalyzerSettings.psd1)
$findings += @(Invoke-ScriptAnalyzer -Path ./technician -Settings ./technician/PSScriptAnalyzerSettings.psd1)
$findings += @(Invoke-ScriptAnalyzer -Path ./agent -Settings ./agent/PSScriptAnalyzerSettings.psd1)
if ($findings) { $findings | Format-Table -AutoSize; throw "PSScriptAnalyzer: $(@($findings).Count) finding(s)" }
Invoke-Pester -Path ./tests -Output Detailed
az bicep build --file infra/session-host.bicep --stdout | Out-Null
az bicep build --file infra/access.bicep --stdout | Out-Null
```

Tests run offline. They do not prove the pipeline in Azure DevOps, so run one
real technician-mode build first, then one ServiceNow-mode build when the
integration is ready. For power management, verify one host deallocates
after its idle threshold and starts again on user connection.
