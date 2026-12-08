# Group nesting discovery

`Get-GroupNestingImpact.ps1` is a read-only report for unwinding a group that
has been nested inside other groups. A typical case is a default user group
("Entra group A") added into several deployment groups ("App group A", "App
group B", "App group C").

For one source group it answers these questions:

1. **Nesting:** which groups the source group is nested in, directly and
   further up the chain.
2. **Deployments and access:** what targets each of those groups. That covers
   Intune assignments, Conditional Access, enterprise app roles and
   group-based licensing.
3. **Impact:** if the nesting is removed from one parent group, who loses
   membership of that parent and of every group above it.
4. **Flatten plan:** what "flatten in place" would have to add so that
   removing the nesting changes nothing.

It makes no changes. `FlattenPlan.csv` is a proposal to review. Applying it is
a separate step with its own change control.

For the phased plan to move off the nested model, see
[docs/MIGRATION-PLAN.md](docs/MIGRATION-PLAN.md) (or the same content as
[docs/MIGRATION-PLAN.html](docs/MIGRATION-PLAN.html)).

## Read-only guarantees

- **GET only.** Every Graph request goes through `Invoke-GndGraphGet`, which
  hard-codes `-Method GET`. The tests check that no other method is ever sent.
- **Read scopes only.** The script requests only the delegated read scopes
  listed below.
- **Token check.** A delegated token carries every scope previously consented
  for the client app, not only the scopes requested ([Microsoft Learn](https://learn.microsoft.com/en-us/entra/architecture/authorize-applications-resources-workloads)).
  After sign-in, the script checks the session scopes (`Get-MgContext`) and
  **stops** if any of them is not read-only.
- **Recommended setup.** To get a read-only token reliably, sign in with
  `-ClientId` through a dedicated app registration that has been granted only
  the permissions below ([Microsoft Learn](https://learn.microsoft.com/en-us/powershell/microsoftgraph/authentication-commands)).
- **Override.** `-AllowBroaderTokenScopes` continues with a warning instead of
  stopping. The script still sends GET requests only.
- **Local writes only.** The only writes are the report files, and `-WhatIf`
  skips them. A `-WhatIf` run still performs the full discovery and prints the
  summary.

## Permissions (delegated, read-only)

| Scope | Used for | Requested when |
|---|---|---|
| `Group.Read.All` | Groups, `members`, `memberOf`, `assignedLicenses` | Always |
| `User.ReadBasic.All` | User members' UPN and display name | Always |
| `Device.Read.All` | Device members' properties | Always |
| `DeviceManagementApps.Read.All` | Apps, app configuration, app protection | Unless `-SkipIntune` |
| `DeviceManagementConfiguration.Read.All` | Settings catalog, templates, ADMX, baselines, compliance, update profiles, assignment filters | Unless `-SkipIntune` |
| `DeviceManagementScripts.Read.All` | Platform scripts, shell scripts, remediations | Unless `-SkipIntune` |
| `DeviceManagementServiceConfig.Read.All` | Enrollment configurations | Unless `-SkipIntune` |
| `Policy.Read.All` | Conditional Access policies | Unless `-SkipConditionalAccess` |
| `Directory.Read.All` | Group app role assignments | Unless `-SkipAppRoleAssignment` |

Sources: the Learn Graph REST pages for each API (`group-list-members`,
`group-list-memberof`, `group-get`, `group-list-approleassignments`,
`conditionalaccessroot-list-policies`, and the Intune beta list and
assignment pages), checked 2026-11-17.

- **Why `Directory.Read.All`:** Learn lists it as the least-privileged
  delegated permission for group app role assignments. Use
  `-SkipAppRoleAssignment` if you don't want to request it.
- **Admin consent:** several of these scopes need admin consent.
- **Directory roles:** delegated calls also need a suitable role. A Global
  Reader can read everything here. Conditional Access also accepts the
  Conditional Access Administrator and Security Reader roles.

## Run

Requires the `Microsoft.Graph.Authentication` module. The code targets
Windows PowerShell 5.1 and also runs on PowerShell 7.

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser

# Preview: full discovery and console summary, no files written
.\GroupNestingDiscovery\Get-GroupNestingImpact.ps1 -GroupName 'Entra group A' -WhatIf

# Write the report (default: exports\GroupNestingDiscovery\<group>_<timestamp>)
.\GroupNestingDiscovery\Get-GroupNestingImpact.ps1 -GroupName 'Entra group A'

# Through a dedicated read-only app registration
.\GroupNestingDiscovery\Get-GroupNestingImpact.ps1 -GroupId <object id> -ClientId <app id> -TenantId <tenant>
```

`-GroupName` must match exactly one group. If it matches more than one, use
`-GroupId`.

Other ways to sign in:

- **`-UseDeviceCode`:** device code sign-in, for a session without a browser.
  The code is printed to the console, so run the script interactively, not
  with its output redirected.
- **`-AccessToken <SecureString>`:** use an existing Graph token, for example
  in a pipeline. It can't be combined with `-TenantId`, `-ClientId` or
  `-UseDeviceCode`. The scope check still applies, so an Azure CLI token,
  which carries write scopes, is refused unless you pass
  `-AllowBroaderTokenScopes`.

## Output

| File | Contents |
|---|---|
| `Report.html` | Searchable summary of everything below |
| `DirectParents.csv` | One row per direct parent: pattern, suggested approach, members outside the source, member counts by status, groups above it, number of deployments, exclusion uses, flags |
| `Groups.csv` | The source group and every group above it: depth, how it is reached, membership type, AD-synced or cloud, flags |
| `Consumers.csv` | Every Intune assignment, Conditional Access include or exclude, app role and license that targets a group in the chain, with assignment filters |
| `FlattenPlan.csv` | The flatten plan for each direct parent. Step 1 adds members directly (`AddDirectMember`, or `ManualReview` for contacts and similar). Step 2 is `RemoveNestedGroup` |
| `Impact.csv` | Every effective member of the source group against each direct parent and each group above it |
| `Coverage.csv` | What was read, partly read, not read, or skipped |
| `Summary.json` | Run metadata, counts, requested scopes |

These files contain UPNs, device names and object IDs. The default folder is
under the git-ignored `exports/`, so keep them out of source control.

`Impact.csv` has one row per source member for each affected group, so it
can be very large. Each table in
`Report.html` therefore shows at most `-HtmlRowLimit` rows (default 2,000).
The CSVs always contain every row.

### Parent pattern and suggested approach

| Pattern | Meaning | Suggested approach |
|---|---|---|
| `SameAsSource` | Every effective member of the parent is also an effective member of the source group (`MembersOutsideSource` is 0). Anything assigned to the parent reaches exactly the source group's members. | **Retarget.** Move the parent's Intune assignments (and any Conditional Access or app role use) to the source group, then retire the parent. Nobody's targeting changes, no members are copied, and new starters added to the source group keep receiving the assignments. |
| `Mixed` | The parent also reaches people who are not in the source group. | **Flatten in place**, or split the outside members into their own group first. |

- **Retire:** if nothing in the checked areas targets the parent, or any
  group above it, the suggestion is to retire it.
- **Groups above:** a parent that is itself nested in other groups gets a
  note to handle those groups before retiring it.

These are suggestions for the reviewer. The tool makes no decisions and no
changes.

### Member status

| Status | Meaning |
|---|---|
| `AlreadyDirectMember` | Already a direct member of the parent. Nothing to do. |
| `RetainedViaOtherPath` | Still reaches the group another way, for example through another nested group. |
| `LosesMembership` | Membership depends only on this nesting. The flatten plan adds these members directly. |

Adding every `LosesMembership` member directly to a direct parent keeps that
parent unchanged, and every group above it too, because they reach those
members through the parent. A Pester test proves this on a fixture.

### Flags

- **REVERSE EXCLUSION:** the group is used as an exclusion in Intune or
  Conditional Access. If members lose membership without being flattened,
  they come back into scope of that policy. Check this one first.
- **SYNCED FROM ON-PREM AD:** membership can only be changed in AD.
- **MAIL-ENABLED:** Graph membership changes support only security and
  Microsoft 365 groups, so membership is changed in Exchange Online.
- **ROLE-ASSIGNABLE:** membership grants Entra roles.
- **GROUP-BASED LICENSING:** licences don't flow through nested groups, so
  the nesting isn't granting these licences today.
- **NO CONSUMERS FOUND:** nothing in the checked areas targets the group. It
  may be safe to retire, but check the services in the next section first.

## Not covered (check manually)

- **Services outside Intune and Entra:** Exchange, SharePoint and Teams
  permissions, Azure RBAC, on-premises resources, and third-party apps that
  read group claims.
- **Intune admin role assignments, policy sets and Autopilot deployment
  profiles.** Learn documents Autopilot profile assignments only under device
  identities, not as a per-profile list.
- **Service principal members.** The v1.0 `members` endpoint doesn't return
  them. This is a known issue on Learn.
- **Groups with hidden membership.** Reading their members needs
  `Member.Read.Hidden`, which this script doesn't request, so the run stops
  on such a group.
- **`configurationPolicies/{id}/assignments`.** This path has no Learn page.
  The relationship exists on the resource, and the repo's
  `Export-IntuneConfigurationReport.ps1` already uses the path.
- **Recent changes.** `members` and `memberOf` use advanced query
  (`ConsistencyLevel: eventual`), so changes made in the last few minutes may
  not show yet.

## Validate

Run from this folder (in WSL, use `pwsh`):

```powershell
$findings = Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
if ($findings) { $findings | Format-Table -AutoSize; throw "PSScriptAnalyzer: $(@($findings).Count) finding(s)" }
Import-Module Pester -MinimumVersion 5.0 -MaximumVersion 5.99.99
Invoke-Pester -Path . -Output Detailed
```

The tests run offline against a fake Graph built from fixture groups that
mirror "Entra group A in App groups A/B/C".
