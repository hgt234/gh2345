# Production service accounts, app registrations, and permissions

This is the complete access request for the production AVD build pipeline in
this repository. Each item says what we are asking for and why. The earlier
proof-of-concept's bootstrap, image-builder, decommission, and hybrid
identities are **not** requested; see [section 7](#7-what-we-are-not-asking-for).

Two deployment models are covered. [Section 2](#2-running-on-one-shared-service-connection)
uses the organization's existing subscription-wide service connection(s) and
is the smallest request. [Section 3](#3-the-three-azure-workload-identities-least-privilege-model)
is the least-privilege target state with one identity per stage. The pipeline
supports both without code changes because the three connection names are
variable-group values.

The pipeline builds one session host per ServiceNow RITM into infrastructure
that already exists (subscription, peered VNet and subnet, host pool, desktop
application group, workspace). Nothing in the build's runtime path can
delete an Azure resource, change the network, or reconfigure the host pool
beyond renewing its registration token.

The separate idle reclaim pipeline ([RECLAIM-PROCESS.md](RECLAIM-PROCESS.md))
does delete: it decommissions unused desktops. Its additional permissions are
in [section 2.1](#21-idle-reclaim-additions).

> Conditional Access is out of scope. Do not request, inspect, or change
> Conditional Access policies for this solution.

## 1. Quick reference

In the shared-connection model (section 2), the three Azure rows below
collapse onto the single identity behind the existing connection: it needs
the union of their API permissions plus the two ABAC-constrained Assign
roles on top of its Contributor grant.

| Identity | Kind | Azure RBAC (custom; no resource delete, conditioned role-assignment delete only) | API permissions (Application, admin consent) | Why it exists |
|---|---|---|---|---|
| `sc-avd-prod-deploy` | Entra app registration + WIF service connection | `AVD Prod Deploy VMs` (VM resource group), `AVD Prod Join Subnet` (network resource group), `AVD Prod Register Hosts` (host pool resource group) | Microsoft Graph `User.Read.All` | Deploys the VM, NIC, disk, and extensions; joins the existing subnet; gets or renews the host pool registration token; starts a stopped VM on a rerun and deallocates the VM of a failed build |
| `sc-avd-prod-readiness` | Entra app registration + WIF service connection | `AVD Prod Check VMs` (VM resource group, includes VM Run Command), `AVD Prod Read Hosts` (host pool resource group) | Microsoft Graph `Device.Read.All`, `DeviceManagementManagedDevices.Read.All`; WindowsDefenderATP `Machine.Read.All` only if the MDE gate is enabled | Verifies the VM is running, Entra-joined, Intune-enrolled, has the base apps installed, and is Available in the pool |
| `sc-avd-prod-assignment` | Entra app registration + WIF service connection | `AVD Prod Assign VM Login` (VM resource group), `AVD Prod Assign Desktop` (host pool resource group); both ABAC-constrained | Microsoft Graph `User.Read.All`; **owner** of the workload access group when `AVD_ACCESS_GROUP_ID` is set (no Graph write permission) | Grants the end user sign-in and desktop access, adds them to the access group, binds the personal host to them, and drains failed hosts |
| ServiceNow callback OAuth client + `avd.integration` | ServiceNow inbound OAuth client credentials bound to a web-service-only user | None | `PATCH /api/now/table/sc_req_item/{sys_id}` only; write limited to the AVD status/hostname fields and `work_notes` | Lets the pipeline report Queued / In Progress / Ready / Failed back to the RITM |
| ServiceNow-to-ADO queue identity | Azure DevOps PAT (interim) held in a ServiceNow credential | None | PAT scope **Build: Read & execute**; `Queue builds` granted only on this one pipeline | Lets ServiceNow start the build. Not needed until the ServiceNow side goes live; technicians queue builds with their own accounts until then |
| One-time administrator | Human, PIM/JIT | Rights to create role definitions and role assignments at the three resource groups (for example JIT **User Access Administrator** at those scopes) | None | Deploys `infra/access.bicep` once per workload, then drops the elevation |
| Technicians | Human Azure DevOps users | None | Azure DevOps `Queue builds` on this pipeline only | Start builds by hand while the ServiceNow automation is behind |
| Azure Virtual Desktop service principal (app ID `9cdead84-a844-4324-93f2-b2e6bb768d07`) | Microsoft first-party service principal, already in the tenant | Built-in **Desktop Virtualization Power On Contributor** at subscription scope (Microsoft documents that any lower scope breaks Start VM on Connect) | None | Lets the AVD control plane start a deallocated personal host when its user connects (section 8.1) |
| Session-host VM identity | System-assigned managed identity, already created per VM by the Bicep; the build's Assign stage grants the role | Custom `AVD Prod Self Deallocate` (VM read + deallocate only) at the VM's own scope | None | The Intune-deployed guest task deallocates its own idle VM through IMDS (section 8.3) |
| Idle reclaim (shared connection) | The same identity as the shared connection | Subscription Contributor (already held) for the deletes; `roleAssignments/delete` in the two Assign roles, under the same ABAC condition as the grants | Microsoft Graph `Mail.Send` limited to one sender mailbox, `Device.ReadWrite.All`, `DeviceManagementManagedDevices.ReadWrite.All`; owner of the access group (already held) | Flags idle desktops, emails users and managers, and decommissions desktops whose notice period has passed (section 2.1) |

All Azure identities authenticate with **workload identity federation**
(no client secrets to store or rotate) and each service connection is
authorized only for this pipeline, never for all pipelines.

## 2. Running on one shared service connection

The organization already operates ARM service connections granted
**Contributor on the entire AVD subscription**, and this solution is built to
run on that model. A service connection is only the Azure DevOps wrapper
around an Entra identity (an app registration or managed identity), so "use
the existing connection" means "grant the identity behind it what is listed
below."

**To adopt the shared connection, set `AVD_DEPLOYMENT_SERVICE_CONNECTION`,
`AVD_READINESS_SERVICE_CONNECTION`, and `AVD_ASSIGNMENT_SERVICE_CONNECTION`
in the workload variable group to the same connection name.** No YAML or
script changes are needed.

**What subscription Contributor already covers:** every ARM call in the
pipeline - deployments, VM/NIC/disk/extension writes, subnet join, host-pool
registration-token renewal, VM Run Command, and session-host assign/drain
writes. For idle reclaim it also covers tag writes, session-host removal,
VM/disk/NIC deletes, and the subscription-wide resource read used to find a
user's other desktops. It does not cover role-assignment deletes (section
2.1, item 3).

**What is still missing and must be requested for the identity behind the
shared connection:**

1. **Role-assignment write.** Contributor's `NotActions` exclude
   `Microsoft.Authorization/*/Write`, so the Assign stage's grants of
   *Virtual Machine User Login* and *Desktop Virtualization User* fail under
   Contributor alone. Fix: deploy [access.bicep](../infra/access.bicep) once,
   passing the shared connection's **service-principal object ID** for all
   three principal parameters. The two ABAC-constrained Assign roles then sit
   alongside Contributor, and the identity still cannot grant anything except
   those two end-user roles, and only to users. (A scoped User Access
   Administrator grant would also work but is far broader; prefer the
   constrained roles.) This one-time deployment still needs the elevated
   administrator from [section 5](#5-one-time-human-setup) because
   Contributor cannot create role definitions either.

   **Not needed with group-based access.** When an Entra group already holds
   *Virtual Machine User Login* over the session-host resource group and
   *Desktop Virtualization User* on the application group, set
   `AVD_USER_ACCESS_MODE` to `Group`. The Assign stage then makes no user
   grants. If `AVD_SELF_DEALLOCATE_ROLE_ID` is also `''`, the build writes no
   role assignments at all, and neither `access.bicep` nor the elevated
   administrator is needed. The cost is no idle self-deallocate (section 8.3).
2. **Microsoft Graph application permissions.** Azure RBAC grants no Graph
   access at any tier. The app registration behind the shared connection
   needs the union of the permissions in the quick reference: `User.Read.All`,
   `Device.Read.All`, `DeviceManagementManagedDevices.Read.All`, plus
   WindowsDefenderATP `Machine.Read.All` only if the MDE gate is enabled -
   all Application type, with admin consent.
3. **Ownership of each workload's access group, only when
   `AVD_ACCESS_GROUP_ID` is set.** The Assign stage adds the requested-for
   user to the workload's Entra access group. The identity needs no Graph
   write permission for this. It must be an **owner** of the group and hold
   `User.Read.All`, which it already has.

   Microsoft's documentation disagrees here, so this was tested. The Graph
   [Add members](https://learn.microsoft.com/graph/api/group-post-members)
   reference lists `GroupMember.ReadWrite.All` for app-only callers, and
   names group owners only for calls made on behalf of a user. Configuration
   Manager's documented
   [collection sync](https://learn.microsoft.com/intune/configmgr/core/clients/manage/collections/synchronize-collections-aad-group)
   relies on owner rights instead: its server app owns the target group and
   holds only the read-only `Directory.Read.All`.

   A lab test on 2026-11-18 used app-only service principals that owned one
   group and not another:
   - With no Graph permission at all, it added and removed members of the
     group it owned.
   - With `User.Read.All` only, the pipeline's set, the build's
     `Add-AvdUserToAccessGroup.ps1` added the user and was a no-op on rerun.
   - Both got 403 `Authorization_RequestDenied` on the group they did not
     own, whether reading or writing.

   `GroupMember.ReadWrite.All` would instead cover every group in the tenant,
   so ownership is the narrower grant. Ownership also allows changing the
   group's settings and owners and deleting it. The lab test confirmed both,
   and the branch protection on the pipeline YAML is what limits that use.
4. **Key Vault, only if adopted later.** If pipeline secrets (for example the
   ServiceNow client secret) move from the protected variable group to a Key
   Vault-linked group, the same identity needs **Key Vault Secrets User** on
   that vault (RBAC vaults) or a get/list access policy. Nothing in the
   current design requires it.

### 2.1 Idle reclaim additions

The idle reclaim pipelines ([RECLAIM-PROCESS.md](RECLAIM-PROCESS.md)) run
on the same shared connection, set as `AVD_RECLAIM_SERVICE_CONNECTION`.
Contributor already covers removing the session host, deleting the VM (with
its OS disk and NIC), and the tag writes. In addition the identity needs:

1. **Graph `Mail.Send` (Application), limited to one mailbox.** Used only in
   Graph mail mode. Grant it, then limit it to the sender mailbox with
   [Exchange Online RBAC for Applications](https://learn.microsoft.com/exchange/permissions-exo/application-rbac):
   - `New-ServicePrincipal` with the Enterprise Application's app ID and
     object ID.
   - `New-ManagementScope` with a recipient filter matching the sender
     mailbox only.
   - `New-ManagementRoleAssignment -Role "Application Mail.Send"
     -CustomResourceScope <scope>`.

   **Then remove the tenant-wide Entra admin consent for `Mail.Send`.**
   Microsoft documents that Entra and Exchange grants are combined (a union),
   so if the tenant-wide consent stays, the identity can send as any
   mailbox. Check with `Test-ServicePrincipalAuthorization`. Changes take 30
   minutes to 2 hours to apply. Application Access Policies are the legacy
   way to do this; do not use them for new setups.
2. **Graph `Device.ReadWrite.All` and
   `DeviceManagementManagedDevices.ReadWrite.All` (Application).** These
   delete the Entra device and the Intune managed device of a decommissioned
   desktop. They are tenant-wide, so the code only touches records whose
   name equals the decommissioned VM's name. Set
   `AVD_RECLAIM_DELETE_DEVICES` to `false` to keep the records and skip
   these permissions.
3. **Role-assignment delete.** Contributor cannot delete role assignments.
   [access.bicep](../infra/access.bicep) adds
   `Microsoft.Authorization/roleAssignments/delete` to the two Assign roles,
   under an ABAC delete clause matching the write clause. The identity can
   only remove Virtual Machine User Login or Desktop Virtualization User
   from users, and the self-deallocate role from service principals.
   Redeploy access.bicep to pick this up. Without it, the decommission
   still runs and leaves those grants orphaned, with a warning.
4. **Key Vault Secrets User** on the vault named in
   `AVD_RECLAIM_KEY_VAULT_NAME`, in SMTP mail mode only.
5. **ServiceNow**, only once `AVD_RECLAIM_SERVICENOW_ENABLED` is turned on
   (not needed while ServiceNow retirement is off). The integration user also
   needs:
   - write on the CMDB CI field named in `SN_CMDB_RETIRED_FIELD` (default
     `install_status`) in `SN_CMDB_TABLE`;
   - read on that table, and on `sc_req_item` by number.

**What this model costs in safety, stated for the approvers:** Contributor
can modify or delete anything in the subscription, including the host pools
and the network stack, so subscription RBAC no longer protects the existing
AVD estate from this pipeline's identity. The effective protections become
the code in this repository - reference-only Bicep, the what-if
Delete/Recreate block, Incremental-mode deployments, ownership-tag checks,
and the absence of any delete call - plus Azure DevOps controls: authorize
the shared connection only for intended pipelines (never "all pipelines"),
and protect the YAML with branch policies/code owners, because anyone who can
edit the pipeline can act with the connection's full Contributor rights. If
the organization later tightens to least privilege, section 3 is the target
state: create the three connections, re-run `access.bicep` with the
per-stage object IDs, and update three variable-group values.

## 3. The three Azure workload identities (least-privilege model)

Three separate app registrations keep each stage of the build on its own
least-privilege credential, so a compromise of any one stage never yields the
combined permission set. Use this model where the organization wants the
pipeline identity unable to delete or reconfigure existing AVD resources at
the RBAC layer rather than only at the code layer.

### 3.1 `sc-avd-prod-deploy`

**What we are asking for:** a single-tenant app registration with a federated
credential for the Azure DevOps service connection; the three deployment
custom roles from `access.bicep`; Graph `User.Read.All` (Application) with
admin consent.

**Why:**

- *Deploy VMs* (VM resource group) holds ARM deployment, VM/NIC/disk/extension
  write, and Compute read. It has no delete action, so a bad run can create or
  converge a VM but never remove one. Extension write is the one privileged
  operation: it installs the Entra join, AVD agent, and C:-extension
  (`ExtendOsVolume`, a fixed Custom Script Extension command in the template)
  extensions, which run as SYSTEM in the guest. That is inherent to building
  a session host; the compensating controls are the pipeline-only
  service-connection authorization and Activity Log monitoring. Disk write
  also covers setting a Premium SSD OS disk's performance tier after
  deployment, when the workload configures one. `virtualMachines/start/action`
  starts a stopped VM when a build is rerun, and
  `virtualMachines/deallocate/action` powers off the VM of a failed or
  cancelled build; both act only on a VM tagged with the run's RITM and user.
- *Join Subnet* (network resource group) is read plus `subnets/join/action`
  only. The identity can attach a NIC to the existing subnet but cannot
  create, change, or delete any network resource, so the peered network stack
  cannot be touched.
- *Register Hosts* (host pool resource group) allows host-pool read, write,
  and `retrieveRegistrationToken/action`. Write exists only because renewing
  an expired registration token is an ARM PATCH of the pool's
  `registrationInfo`; the pipeline sets nothing else and cannot delete the
  pool or its hosts. Pool owners accept that a build renews the token when it
  is missing or within 30 minutes of expiry.
- Graph `User.Read.All` lets the pre-flight resolve the requested UPN and
  refuse a build for a missing or disabled account before any resource is
  created.

### 3.2 `sc-avd-prod-readiness`

**What we are asking for:** a second app registration + WIF connection; the
two readiness custom roles; Graph `Device.Read.All` and
`DeviceManagementManagedDevices.Read.All` (Application) with admin consent.
WindowsDefenderATP `Machine.Read.All` (Application) is only needed if the
optional MDE readiness gate is turned on.

**Why:**

- *Check VMs* (VM resource group) is Compute read plus
  `virtualMachines/runCommand/action`. Run Command executes the checked-in,
  read-only application-inventory script inside the guest so the build can
  prove the base applications actually installed before handing the desktop
  to the user. Be aware that RBAC cannot restrict Run Command to that one
  script: treat this identity as capable of guest SYSTEM execution, keep its
  service connection authorized for this pipeline only, and monitor Run
  Command invocations. If that is unacceptable, the app gate can be disabled
  (`AVD_REQUIRED_APP_NAMES_JSON: '[]'`) and this action removed from the
  role.
- *Read Hosts* (host pool resource group) is read-only and confirms the host
  reaches `Available` in the pool.
- `Device.Read.All` finds the Entra device record and proves a real
  Entra join (trust type `AzureAd`, account enabled).
- `DeviceManagementManagedDevices.Read.All` proves Intune enrolled that same
  device (matched on device ID, so a stale record cannot pass) - Intune is
  what delivers policy, apps, and Defender onboarding, so enrollment is the
  management handoff gate.
- MDE `Machine.Read.All` (optional) reads onboarding and health status only.
  Since Defender onboarding arrives through Intune policy, most builds can
  rely on the enrollment gate and leave this off, which keeps the Defender
  API consent out of the request entirely.

### 3.3 `sc-avd-prod-assignment`

**What we are asking for:** a third app registration + WIF connection; the two
assignment custom roles; Graph `User.Read.All` (Application) with admin
consent.

**Why:**

- The build's last step grants the end user the built-in **Virtual Machine
  User Login** role on their VM and **Desktop Virtualization User** on the
  desktop application group, then sets the personal host's `assignedUser`.
  That requires `Microsoft.Authorization/roleAssignments/write` at the two
  resource groups.
- Unconstrained role-assignment write is an escalation path (it could assign
  Owner). Both roles therefore carry an **Azure ABAC condition** that limits
  this identity to assigning exactly those two role IDs, and only to users.
  The condition is part of the Bicep and deployed with the role; please
  verify it on the assignment rather than waiving it.
- `sessionHosts/write` on the host pool scope is what sets `assignedUser`,
  and is also used to put a failed host into drain mode so nobody signs in
  to a desktop that failed its checks. There is still no delete action.
- Graph `User.Read.All` re-resolves the UPN at assignment time.
- When the workload sets `AVD_ACCESS_GROUP_ID`, this identity adds the user
  to the workload's Entra access group. It must be an owner of that group;
  no Graph write permission is requested (see item 3 of section 2 for the
  test behind this).

### 3.4 Idle reclaim in the least-privilege model

The idle reclaim pipeline deletes things, so in this model it needs its
own identity and connection (for example `sc-avd-prod-reclaim`), set in
`AVD_RECLAIM_SERVICE_CONNECTION`. Do not widen the three build identities
above. The repository ships no custom role for it, because the supported
path is the shared connection (section 2.1). Build one from this list if
needed.

| Scope | Actions | Used for |
|---|---|---|
| Session-host resource group | `Microsoft.Compute/virtualMachines/read`, `Microsoft.Compute/virtualMachines/delete`, `Microsoft.Compute/disks/read`, `Microsoft.Compute/disks/delete`, `Microsoft.Network/networkInterfaces/read`, `Microsoft.Network/networkInterfaces/delete`, `Microsoft.Resources/tags/read`, `Microsoft.Resources/tags/write` | Reading VMs and their power state; writing reclaim tags; deleting the VM. The OS disk and NIC go with the VM (`deleteOption=Delete`); the disk and NIC actions cover hosts built without that option |
| Host pool resource group | `Microsoft.DesktopVirtualization/hostPools/read`, `.../hostPools/sessionHosts/read`, `.../hostPools/sessionHosts/write`, `.../hostPools/sessionHosts/delete` | Listing session hosts, draining one, removing it |
| Both resource groups | `Microsoft.Authorization/roleAssignments/read`, and `Microsoft.Authorization/roleAssignments/delete` under the same ABAC delete clause as [access.bicep](../infra/access.bicep) | Removing the user's VM User Login and Desktop Virtualization User grants, and the VM identity's self-deallocate grant |
| **Subscription** | `Microsoft.DesktopVirtualization/hostPools/read`, `Microsoft.DesktopVirtualization/hostPools/sessionHosts/read`, `Microsoft.Resources/subscriptions/resources/read`, `Microsoft.Authorization/locks/read` | Leaving locked desktops alone, and checking whether the user has another desktop before removing shared access: the assigned users of every personal host pool, plus desktops still being built. With only resource-group scope, desktops in other workloads are invisible and shared access would be removed too early |

The Graph permissions, mailbox scope, and group ownership are the same as in
section 2.1, granted to this identity instead.

## 4. ServiceNow identities

### 4.1 Callback OAuth client and integration user

**What we are asking for (ServiceNow team):** a web-service-only integration
user (for example `avd.integration`) with ACLs limited to the applicable AVD
RITMs; an inbound client-credentials OAuth application bound to that user; an
API auth scope restricted to `PATCH /api/now/table/sc_req_item/{sys_id}`;
write access only to `u_avd_build_status`, `u_avd_hostname`, and
`work_notes`.

**Why:** the pipeline writes the request lifecycle (In Progress, Ready,
Failed) and the hostname back to the RITM so the service desk sees build
state without opening Azure DevOps. Client credentials is the production
method; the Basic-auth fallback in the script exists only for initial
developer-instance testing. The client secret goes directly into the
protected `avd-prod-servicenow` variable group (marked secret) or a vault -
never email or ticket comments.

This is only needed when ServiceNow callbacks go live. Technician-started
builds never load the ServiceNow variable group and need none of this.

### 4.2 ServiceNow-to-Azure DevOps queue identity

**What we are asking for (ADO team, when the ServiceNow flow goes live):** a
dedicated queue identity whose short-lived PAT (scope **Build: Read &
execute** only) is stored as a ServiceNow Basic credential, with `Queue
builds` granted only on this pipeline and project-wide queue rights removed.

**Why:** ServiceNow's Flow Designer calls the Azure DevOps Runs API to queue
the build with the four request fields. PAT scope alone is not a pipeline
boundary, so the pipeline-level `Queue builds` ACL is the real restriction.
Longer term this should be replaced with an Entra-backed service-to-service
identity; that design needs the ADO platform team and is not yet implemented,
so do not describe it as such.

## 5. One-time human setup

Skip this section for a workload with `AVD_USER_ACCESS_MODE: Group` and
`AVD_SELF_DEALLOCATE_ROLE_ID: ''` on the shared Contributor connection (see
section 2, item 1).

**What we are asking for:** a PIM/JIT elevation for one administrator to run
`infra/access.bicep` once per workload (what-if first, then
deploy). Creating role definitions and role assignments at the three resource
groups requires `Microsoft.Authorization/roleDefinitions/write` and
`roleAssignments/write` there - JIT **User Access Administrator** at those
scopes, or subscription Owner if policy prefers, dropped immediately after.

**Why:** the pipeline identities deliberately cannot grant themselves
anything, so a human has to lay down the eight custom roles (seven pipeline roles plus the self-deallocate role) and their
assignments once. The deployment is additive and GUID-namespaced; it cannot
collide with or overwrite any earlier POC roles. Re-running it is a no-op.

Technicians additionally need Azure DevOps **Queue builds** on this pipeline
only - no Azure RBAC at all, because every Azure action runs under the three
workload identities above.

**Idle reclaim:** the same elevation is needed once more, for each workload
that uses `access.bicep`. Redeploying it adds the conditioned
`roleAssignments/delete` to the two Assign roles (section 2.1, item 3).
Technicians need **Queue builds** on `AVD - Reclaim Exempt` only, and no
Azure RBAC.

## 6. Verification checklist

- [ ] (Shared model) the identity behind the existing connection carries the
      union of Graph permissions and both ABAC-constrained Assign roles, and
      the three variable-group connection values point at it.
- [ ] (Least-privilege model) three distinct app registrations exist;
      application (client) IDs and service-principal object IDs are recorded
      separately and not confused.
- [ ] Each service connection uses workload identity federation; no client
      secrets were created.
- [ ] "Grant access permission to all pipelines" is off on all three
      connections; each is authorized only for this pipeline.
- [ ] Graph/MDE permissions show **Application** type with admin consent, and
      match the quick-reference table exactly - nothing extra.
- [ ] For each workload with `AVD_ACCESS_GROUP_ID` set, the assignment
      identity is an owner of that group (its `ownedObjects` lists the
      group), and the group is an assigned-membership cloud security group.
- [ ] The custom roles contain no delete action except
      `Microsoft.Authorization/roleAssignments/delete` in the two Assign
      roles (`az role definition list --custom-role-only true` and inspect).
- [ ] The two assignment roles carry the ABAC condition. Its write clause
      (`@Request`) and delete clause (`@Resource`) both restrict the role
      IDs and principal types. `az role assignment list --assignee <sp-object-id> --all`
      shows `roleAssignments/delete` in the condition of exactly those two
      assignments.
- [ ] Run Command and extension write are acknowledged as guest SYSTEM
      execution and their service connections are pipeline-restricted.
- [ ] The `avd-prod-<workload>` and `avd-prod-servicenow` variable groups are
      authorized only for this pipeline, with secrets marked secret.
- [ ] The administrator elevation used for `access.bicep` has been removed.

Idle reclaim (section 2.1):

- [ ] **Mail.Send.** It is granted only through Exchange RBAC for
      Applications.
      - The app's **API permissions** page shows no admin consent for
        `Mail.Send`.
      - `Test-ServicePrincipalAuthorization` reports `InScope True` for the
        sender mailbox and `False` for any other mailbox.
- [ ] **Device permissions.** `Device.ReadWrite.All` and
      `DeviceManagementManagedDevices.ReadWrite.All` appear only if
      `AVD_RECLAIM_DELETE_DEVICES` uses them (`true`, or `EntraOnly` for the
      first only).
- [ ] **Connection variable.** `AVD_RECLAIM_SERVICE_CONNECTION` is in
      `avd-prod-reclaim`, not in a workload group.
- [ ] **Pipeline authorization.** `AVD - Idle Reclaim` and
      `AVD - Reclaim Exempt` are the only pipelines added to the connection
      and to `avd-prod-reclaim`.
- [ ] **Date override.** No production `avd-prod-<workload>` group defines
      `AVD_RECLAIM_ALLOW_DATE_OVERRIDE` (or it is `false`).
- [ ] **Key Vault.** Key Vault Secrets User exists only in SMTP mode, and
      only on the reclaim vault.

## 7. What we are not asking for

Explicitly out of scope for production, in contrast to the POC:

- **No bootstrap/platform identity.** The network, host pool, application
  group, and workspace already exist and are never deployed by this pipeline.
- **No image-builder identity.** Image builds are a separate concern; the
  pipeline only reads the existing Compute Gallery through the deploy
  identity's Compute read. If the gallery lives outside the VM resource
  group, grant the deploy identity **Reader** on the gallery resource group.
- **No separate decommission identity.** Idle reclaim runs on the shared
  connection (section 2.1). Its deletes are limited by code, not RBAC:
  - only VMs tagged `ManagedBy=AvdProduction`, re-checked on fresh data;
  - only when stopped, after a notice that was sent successfully;
  - at most `AVD_RECLAIM_MAX_DECOM_PER_RUN` per workload per day;
  - workloads are rolled out through Report, then Notify, then Enforce.
  The build pipeline itself still deletes nothing.
- **No MDE extension or Defender write access.** MDE onboarding is delivered
  by Intune policy; at most the readiness identity gets read-only
  `Machine.Read.All`, and only if the optional gate is enabled.
- **No Intune or Defender administration roles for service principals.**
  Policy, app, and EDR configuration stay with the Intune and Defender teams
  as human duties.
- **No Automation Account, Function, or runbook identity for power
  management.** Start/stop is handled by the AVD control plane's own
  service principal (autoscale, section 8) or, if the loopback option is
  chosen, by each VM's own identity scoped to itself.
- **No Conditional Access changes.**

## 8. Power management: Start VM on Connect and automatic power-off

Personal desktops should be deallocated when idle and start themselves when
the user connects. Neither function runs under the pipeline identities; the
pipeline needs no new permission for any option below.

### 8.1 Start VM on Connect

**What we are asking for:** enable the host pool's *Start VM on Connect*
setting (host-pool owner, one-time), and assign the built-in **Desktop
Virtualization Power On Contributor** role to the **Azure Virtual Desktop
first-party service principal** at **subscription scope** - Microsoft
documents that assigning it at any lower scope (resource group, host pool,
or VM) prevents Start VM on Connect from working.

Identify the service principal by its application (client) ID,
`9cdead84-a844-4324-93f2-b2e6bb768d07`, never by display name alone: it
shows as "Azure Virtual Desktop" in newer tenants and "Windows Virtual
Desktop" in tenants onboarded before the rename, and a tenant can contain
several similarly named AVD principals (the Client and ARM Provider apps,
and classic-era duplicates with the identical name).

**Portal behavior to expect:** the role-assignment member picker lists
service principals with their **object IDs**, not application IDs, and
searching the picker by GUID may return nothing. So resolve the object ID
first and match on that:

```bash
az ad sp show --id 9cdead84-a844-4324-93f2-b2e6bb768d07 \
  --query '{displayName:displayName, appId:appId, objectId:id}'
```

Record both IDs in the request ticket. In the portal, search the picker by
display name ("Azure Virtual Desktop" or "Windows Virtual Desktop"), then
confirm the selected entry's object ID equals the value resolved above
before saving the assignment.

**Why:** when a user connects to their deallocated desktop, the AVD control
plane itself powers the VM back on. It is Microsoft's own service principal -
no app registration, secret, or script of ours is involved, which is why this
is the only identity in this document we do not create. The role can start
and read VMs; it cannot stop, delete, or change them, and the subscription is
dedicated to AVD, so the subscription-wide scope reaches session hosts only.

```bash
# Resolve the first-party service principal's object ID in this tenant
az ad sp show --id 9cdead84-a844-4324-93f2-b2e6bb768d07 --query id -o tsv

az role assignment create \
  --assignee-object-id <avd-sp-object-id> \
  --assignee-principal-type ServicePrincipal \
  --role "Desktop Virtualization Power On Contributor" \
  --scope /subscriptions/<sub-id>
```

### 8.2 Considered and not adopted: personal autoscale scaling plan

AVD's native personal autoscale (a scaling plan attached to the host pool,
with the Desktop Virtualization Power On Off Contributor role granted to the
AVD service principal at subscription scope) was evaluated and rejected for
this environment. Its schedules are time-phase based and its power-off
actions key on disconnect and log-off events within those phases. These
personal workloads run 24/7, so the time phases add nothing, and the
event-driven trigger has a real gap: a host that is running with no sessions
at all - started but never connected, or up after maintenance - produces no
disconnect or log-off event and is never deallocated. The requirement is
purely usage-aware power-off, which the adopted model below provides.
Revisit only if the loopback model proves unreliable in this tenant.

### 8.3 Adopted: guest loopback self-deallocate

Each session host turns itself off when idle, using the pattern proven in a
prior organization. This is implemented in the repository:

- [access.bicep](../infra/access.bicep) defines the custom role
  **`AVD Prod Self Deallocate <workload>`** containing only
  `Microsoft.Compute/virtualMachines/read` and
  `Microsoft.Compute/virtualMachines/deallocate/action`, assignable only
  within the session-host resource group, and emits its GUID as the
  `selfDeallocateRoleDefinitionId` output.
- The assignment identity's ABAC condition permits exactly two kinds of
  grant: the two end-user roles to users, and this role to service
  principals. It still cannot grant anything else to anyone.
- Set the role GUID as `AVD_SELF_DEALLOCATE_ROLE_ID` in the workload
  variable group. The build's Assign stage then grants each new VM's
  **existing system-assigned managed identity** the role on that VM only.
  Blast radius per identity: one machine can turn itself off.
- An Intune Remediations script package runs hourly on the host as SYSTEM.
  The detection script,
  [endpoint/Detect-AvdSelfDeallocate.ps1](../endpoint/Detect-AvdSelfDeallocate.ps1),
  is read-only: if any session exists - active or disconnected, so nobody's
  running applications are lost - or the VM has not been up past the idle
  threshold, it reports nothing to do. Otherwise the remediation script,
  [endpoint/Invoke-AvdSelfDeallocate.ps1](../endpoint/Invoke-AvdSelfDeallocate.ps1),
  re-checks those gates. It reads its own compute metadata and a management
  token from IMDS (link-local, no stored credential) and verifies the
  metadata names this machine. It then schedules a one-time SYSTEM task
  that, 10 minutes later, re-checks for sessions and calls deallocate on
  itself. The delay lets Intune record the result before the VM stops.
  Deallocate, not guest shutdown, is what releases compute billing.

**What we are asking for (summary):** nothing beyond what the pipeline
request already contains - the role definition arrives with the one-time
`access.bicep` deployment, the per-VM grants are made by the existing
assignment identity under its ABAC condition, and the Intune team deploys
the Remediations script package alongside the other device policies (step 6
of the deployment guide). Remediations need each user to hold Windows
Enterprise E3 or E5, Windows Education A3 or A5, or Windows VDA per user.

For session hosts built before this was enabled, run the Assign stage's
grant once per existing VM (or re-run the pipeline for the RITM), since the
role grant normally happens at build time.

## 9. Copy/paste request templates

Never request a secret, PAT, password, or OAuth client secret by email or
ticket. Ask for IDs and nonsecret evidence, and use the approved secret-transfer
channel separately. Do not modify Conditional Access.

### Entra / identity team

```text
Request: AVD session-host automation - app-only permissions
Tenant: <tenant-id>

On the application behind service connection <connection-name> (client ID
<app-id>, service-principal object ID <sp-object-id>), add Microsoft Graph
APPLICATION permissions with admin consent:
  User.Read.All
  Device.Read.All
  DeviceManagementManagedDevices.Read.All
Optional, only if the MDE readiness gate is enabled:
  WindowsDefenderATP Machine.Read.All

Only for workloads where the build adds users to an access group: add the
same service principal (object ID <sp-object-id>) as an OWNER of each
workload access group below. No Graph write permission is requested. Each
group must be a cloud security group with Assigned membership (not dynamic,
not synced from on-premises, not role-assignable).
  <workload>: <group-name> (<group-object-id>)

Authentication stays workload identity federation; create no client secret.
Return the consent status and the owner assignments. Send no secrets.
```

### Azure subscription team

```text
Request: AVD session-host automation - RBAC
Subscription: <subscription-id>

1. Grant the built-in "Desktop Virtualization Power On Contributor" role to the
   Azure Virtual Desktop service principal (application ID
   9cdead84-a844-4324-93f2-b2e6bb768d07) at SUBSCRIPTION scope. Select it by
   object ID (az ad sp show --id 9cdead84-a844-4324-93f2-b2e6bb768d07
   --query id -o tsv); the portal picker shows object IDs only.
Items 2 and 3 apply only when access.bicep is deployed. Omit them for a
workload using group-based user access with self-deallocate off.

2. Provide a PIM/JIT elevation for <administrator> to deploy infra/access.bicep
   at resource groups <vm-rg>, <host-pool-rg>, <network-rg>, then remove it.
3. Confirm the custom roles created by access.bicep contain no delete
   action except Microsoft.Authorization/roleAssignments/delete in the two
   assignment roles, and that both of those carry the ABAC condition, which
   limits writes and deletes to the AVD end-user roles and the self-deallocate
   role.

Return role-assignment IDs and scopes. Send no secrets.
```

### Azure DevOps team

```text
Request: AVD session-host pipeline
Organization/project: <organization>/<project>

1. Create the pipeline from pipelines/azure-pipelines-avd-provision.yml and a
   PR-validation policy from pipelines/ci-validate.yml on the main branch.
2. Authorize service connection <connection-name> for this pipeline only (not
   all pipelines).
3. Create variable groups avd-prod-<workload> (and avd-prod-servicenow when
   ServiceNow goes live) from config/; mark secrets secret; authorize only this
   pipeline.
4. Branch policy on main: required reviewers for infra/, pipelines/, scripts/,
   endpoint/; no direct pushes.
5. Grant technicians "Queue builds" on this pipeline only.
6. Idle reclaim: create pipelines from
   pipelines/azure-pipelines-avd-reclaim.yml (scheduled, daily) and
   pipelines/azure-pipelines-avd-reclaim-exempt.yml (manual); create the
   avd-prod-reclaim variable group from config/; authorize the connection
   and variable groups for both. Grant technicians "Queue builds" on the
   exempt pipeline only.

Return pipeline IDs and authorization evidence. Send no secrets.
```

### ServiceNow team (when the integration goes live)

```text
Request: AVD catalog integration
Instance: <instance-url>
ADO target: <organization>/<project>/<pipeline-id>

Create a web-service-only integration user with write access limited to
u_avd_build_status, u_avd_hostname, and work_notes on applicable RITMs; an
inbound OAuth client-credentials application with an auth scope limited to
PATCH /api/now/table/sc_req_item/{sys_id}; and an outbound REST Message
"Azure DevOps AVD" / "Queue pipeline" (POST to the Runs API) whose credential
holds a short-lived PAT with Build: Read & execute only, owned by an identity
with Queue builds on this pipeline only. See servicenow/README.md.

For idle reclaim (decommission), also give the integration user:
  read on <cmdb-table, default cmdb_ci_computer> (fields sys_id, name,
  install_status) and on sc_req_item by number;
  write on install_status of that table (set to Retired) and on work_notes
  of sc_req_item.
Confirm the install_status value that means Retired on this instance
(sys_choice: name=cmdb_ci, element=install_status).

Return nonsecret sys_ids, the client ID, and test results.
```

### Exchange Online team (idle reclaim, Graph mail mode)

```text
Request: AVD idle reclaim - send notices from one mailbox
Tenant: <tenant-id>

1. Create or name a shared mailbox to send unused-desktop notices:
   <sender-address>.
2. Use Exchange Online RBAC for Applications to let the application behind
   service connection <connection-name> (app ID <app-id>, Enterprise
   Application object ID <sp-object-id>) send as THAT MAILBOX ONLY:
     New-ServicePrincipal -AppId <app-id> -ObjectId <sp-object-id> -DisplayName "AVD reclaim"
     New-ManagementScope -Name "AVD reclaim sender" -RecipientRestrictionFilter "PrimarySmtpAddress -eq '<sender-address>'"
     New-ManagementRoleAssignment -App <app-id> -Role "Application Mail.Send" -CustomResourceScope "AVD reclaim sender"
3. Make sure NO tenant-wide Entra admin consent for Graph Mail.Send exists on
   this application. The two grants are combined, so a tenant-wide consent
   would allow sending as any mailbox.
4. Return the output of
     Test-ServicePrincipalAuthorization -Identity <app-id> -Resource <sender-address>
   and of the same command for one other mailbox, which must be denied.

Note: ExchangeOnlineManagement 3.11 requires PowerShell 7.4.6 or later; on an
older PowerShell 7 run these in Windows PowerShell 5.1. The grant takes 30
minutes to 2 hours to apply.
```

### Entra / Intune team (idle reclaim device cleanup)

```text
Request: AVD idle reclaim - device record cleanup
On the application behind service connection <connection-name> (app ID
<app-id>), add Microsoft Graph APPLICATION permissions with admin consent:
  Device.ReadWrite.All
  DeviceManagementManagedDevices.ReadWrite.All
Used only to delete the Entra device and Intune record of a decommissioned
AVD desktop whose name matches the deleted VM (AVD<digits>).
Confirm whether AVD devices sit in a restricted-management administrative
unit; if so, the app also needs a role scoped to that unit.
```

### Intune team

```text
Request: AVD device policy
Device group: <group-name/id>

Configure automatic MDM enrollment, compliance and configuration profiles,
required applications, Defender for Endpoint onboarding, and a Remediations
script package for the AVD device group: detection script
endpoint/Detect-AvdSelfDeallocate.ps1, remediation script
endpoint/Invoke-AvdSelfDeallocate.ps1, run as SYSTEM in 64-bit PowerShell,
schedule Hourly every 1 hour.

Return policy and app IDs and assignment status. No secrets.
```
