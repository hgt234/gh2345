**Intune / Entra change plan**

# Unwinding nested deployment groups

Today a default group sits inside other groups, and Intune assigns apps and policies to those parent groups. Anyone in the default group gets all of it. This plan moves everyone to the v2 policy set in small steps that you can check as you go and undo if something goes wrong.

## Where we are and where we are going

**Today**

```mermaid
flowchart LR
  U[Users] --> A[Default group]
  A --> P[Parent deployment groups]
  P --> L[Legacy apps and policies]
```

*Adding someone to the default group gives them everything its parent groups deliver.*

**Target**

```mermaid
flowchart LR
  U[Users] --> RU[v2 user ring groups]
  D[Devices] --> RD[v2 device ring groups]
  RU --> VU[v2 user policies and apps]
  RD --> VD[v2 device policies]
  H[AVD session hosts] -->|AVD filter| VA[v2 AVD baseline]
```

*User settings go to user groups and device settings go to device groups. An assignment filter handles AVD. No deployment group has another group inside it.*

## Three rules that keep it under control

### Add before you remove

Giving someone a second route into a group they already belong to changes nothing for them. Do that first, and take the old route away last.

### Move people with one change

Each ring group is included in v2 and excluded from legacy. Once that is set up, migrating someone just means adding them to a ring. It is easy to see, audit and reverse.

### Match users to users, devices to devices

Intune cannot exclude a device group from a user-group assignment, or the other way around. Make each exclusion the same type as its assignment. Use filters for platforms such as AVD.

## The phases

```mermaid
%%{init: {'flowchart': {'rankSpacing': 22}}}%%
flowchart TD
  P0[0 Discover] --> G0{{Gaps explained, owners confirmed}}
  G0 --> P1[1 Stop the bleeding, one parent group at a time. No new nesting from here on]
  G0 --> AV[AVD track, runs alongside]
  AV --> GA{{Done before production hosts enroll}}
  P1 --> G1{{Everyone still gets the same things}}
  G1 --> P2[2 Set up v2 targeting]
  P2 --> G2{{Rings are empty, nothing has changed}}
  G2 --> P3[3 Migrate Ring 0, then Rings 1 to 3]
  P3 --> G3{{Every ring passed its checks}}
  G3 --> P4[4 Retire legacy]
  P4 --> G4{{Nothing targets the old groups}}
  G4 --> P5[5 Ongoing guardrails]
```

*Each hexagon is a go/no-go check. Repeat Phase 1 for each parent group, and Phase 3 for each ring.*

## Phase 0: Discover what depends on the default group

Run `Get-GroupNestingImpact.ps1 -GroupName '<default group>'`. It only reads: it requests read permissions and stops if your sign-in token can also write. For each parent group it shows:

- Everything that targets the group or any group above it: Intune assignments, Conditional Access, enterprise app roles and licenses.
- Who would drop out if you removed the nesting, and who would stay because they are also in the group another way.
- Warnings, such as groups used as exclusions, synced or mail-enabled groups, and anything the script could not read.

Then run `Export-IntuneConfigurationReport.ps1` and use `IntuneSettingOverlap.csv` to match legacy settings to their v2 replacements. Where the two set *different* values, decide which wins before Phase 2.

> **Ready to move on when:** Coverage.csv has nothing marked NotRead or Partial, or someone is checking each gap by hand. Every parent group has an owner who can say what it is for.

## Phase 1, one parent group at a time: Stop the bleeding

Start by agreeing that nobody nests any more groups into deployment groups. Otherwise the problem keeps growing while you work on it.

The report puts each parent group into one of two types, and each is handled differently.

| Type | What it means | What to do |
|---|---|---|
| `SameAsSource` | Everyone in the parent group is already in the default group. | **Retarget.** Move its assignments to the default group, then retire it. Nobody gains or loses anything, and new starters still get it all. |
| `Mixed` | The parent group also includes other people. | **Flatten.** Add the default group's members to it directly, then remove the nested group. Or move the other people into their own group first. |

Retargeting is worth it: you end up managing one group instead of many, and there are fewer places to add exclusions in Phase 2.

```mermaid
flowchart TD
  S[Pick a parent group] --> R[Run the discovery report]
  R --> Q1{Anything unread?}
  Q1 -->|yes| F1[Fix permissions or check by hand]
  F1 --> R
  Q1 -->|no| P{Which type?}
  P -->|SameAsSource| T1[Add the same assignments to the default group, with the same intent and filter]
  T1 --> T2[Check the status matches]
  T2 --> T3[Remove the assignments from the parent group]
  T3 --> T4[Wait, rerun the report, retire the group]
  P -->|Mixed| Q2{Do new starters still need this automatically?}
  Q2 -->|yes| K[Leave it nested until its v2 replacement is ready]
  Q2 -->|no| AE[Add the affected members directly]
  AE --> V1[Rerun the report]
  V1 --> Q4{Would anyone still drop out?}
  Q4 -->|yes| AE
  Q4 -->|no| RM[Remove the default group from the parent group]
  RM --> V2[Check Intune status after sync]
```

> **Watch for exclusions:** If a parent group is used to *exclude* people (flagged REVERSE EXCLUSION), add the default group as an exclusion before you remove the parent group. Removing nesting without adding members first would bring those people back into the policy.

> **New starters and Mixed groups:** Once you flatten a group, adding someone to the default group no longer gives them what it delivers. If new starters need it, leave it nested until v2 replaces it.

> **Ready to move on when:** For a retarget, the status on the default group matches what you had before. For a flatten, the report shows every default group member as AlreadyDirectMember.

> **If something goes wrong:** Retarget: put the assignment back on the parent group. Flatten: add the default group back into it.

## Phase 2, done once: Set up v2 targeting

Create ring groups in pairs, one for users and one for their devices. Assign v2 to them, and exclude the same groups from the legacy assignments. The groups start empty, so nobody is affected yet.

```mermaid
flowchart LR
  RU[v2 Ring N Users] -->|include| VU[v2 user policies and apps]
  RU -->|exclude| LU[Legacy assignments on the default group and Mixed groups]
  RD[v2 Ring N Devices] -->|include| VD[v2 device policies]
  RD -->|exclude| LD[Legacy assignments on device groups, if any]
```

| Legacy assignment | Currently targets | Exclude | v2 replacement targets |
|---|---|---|---|
| User settings and apps | Default or Mixed group (users) | Ring user groups | Ring user groups |
| Device settings sent to users (the tricky one) | Default or Mixed group (users) | Ring user groups | Ring device groups, with each user's main device in the same ring |
| Device settings | Device groups | Ring device groups | Ring device groups |
| Anything reaching AVD | Default or Mixed group (users) | AVD filter in Exclude mode | v2 AVD baseline, AVD filter in Include mode |

> **Device settings sent to users:** When a user leaves legacy, the device settings that followed them to their laptop stop too. The v2 device policy has to reach that laptop at the same time, so add the user and their main device together. Move a shared device together with everyone who uses it.

> **Conflicts:** If legacy and v2 set the same setting to different values, Intune reports a conflict. The exclusions prevent most of this. Use the overlap report to catch anything still arriving from another legacy assignment.

> **Ready to move on when:** The ring groups are still empty, the includes and exclusions are in place, and nothing has changed for anyone.

## Phase 3, one ring at a time: Migrate in rings

```mermaid
flowchart TD
  W[Pick the next batch of users and their main devices] --> C[Add them to the ring user and device groups]
  C --> S[Wait for sync and device check-in]
  S --> T{Checks pass?}
  T -->|yes| N[Record the result]
  N --> W
  T -->|no| B[Remove the batch from both ring groups]
  B --> FX[Fix the v2 policy]
  FX --> C
```

| Ring | Who | Suggested size | Watch for |
|---|---|---|---|
| Ring 0 | Endpoint team and volunteers | 10 to 20 users | 1 to 2 weeks |
| Ring 1 | A pilot across departments, sites and device models | about 5% | 1 week |
| Ring 2 | Early majority | about 25% | 1 week |
| Ring 3 | Everyone else, in batches | the rest | each batch |

*Treat the sizes and times as a starting point and agree them with service owners. Each ring has its own pair of groups, so you can roll one back without touching the others.*

> **Check each batch:** No errors or conflicts on migrated devices. Required apps are installed. Compliance and Conditional Access results have not changed. Users can sign in and use Office, line-of-business apps, printing and VPN. Ring 0 should be stable for its full watch period before Ring 1 starts.

> **If something goes wrong:** Remove the batch from both ring groups and legacy applies again. Some Windows settings can linger after their policy is removed, but legacy sets its own values over them.

> **Allow time:** Microsoft says removing someone from a user group can take seven hours or more to take effect, so don't judge a change after a few minutes.

**Runs alongside**

## AVD session hosts

AVD doesn't need to wait for the rings. Add the filter `(device.deviceName -startsWith "AVD")` in Exclude mode to each legacy assignment that shouldn't reach session hosts. Assign the v2 AVD baseline with the same filter in Include mode. Filters look at the device someone signs in to, so they work on user assignments too.

```mermaid
flowchart LR
  UA[User signs in to an AVD host] --> L[Legacy user assignment]
  L -->|AVD filter, Exclude| X[Not applied on AVD]
  UA --> V[v2 AVD baseline]
  V -->|AVD filter, Include| Y[Applied on AVD only]
```

> **Finish before:** Production hosts enroll. Check that Preview devices on the filter lists only session hosts.

## Phase 4: Retire legacy

1. Once everyone is in a ring, confirm that legacy assignments no longer apply to anyone.
2. Remove the legacy assignments. Keep the policies for a while as a reference, then delete them.
3. Retire the old parent groups once nothing targets them.
4. Decide what the default group is for from now on. Onboarding can still add people to just that one group if the v2 core baseline is assigned to it. Give role-specific items to their own groups.
5. Merge the ring groups into your normal v2 groups, or keep them for rolling out future changes.

> **Apps stay installed:** Don't expect removing an assignment to uninstall an app. Microsoft only documents an Uninstall assignment for that, so decide which legacy apps need one.

> **Ready to move on when:** The discovery report shows that nothing targets the old parent groups.

## Phase 5: Keep it from coming back

- Deployment groups contain only users or devices, never other groups. This applies from Phase 1.
- User settings go to user groups, device settings go to device groups, and filters handle platform differences.
- Run the discovery report regularly on groups people tend to nest, and follow up on any new parent group.
- Attach Impact.csv and FlattenPlan.csv to each change record as evidence.

## Tools for each phase

| Tool | Phase | Status |
|---|---|---|
| `Get-GroupNestingImpact.ps1`: shows the nesting, what targets each group, who is affected and what flattening would add | 0, 1, 4 | Built, read-only |
| `Export-IntuneConfigurationReport.ps1`: compares legacy and v2 settings | 0, 2 | Built |
| Retarget script: copies assignments to the default group, then removes the old ones after sign-off. Supports `-WhatIf` | 1 | Not built yet |
| Flatten script: applies a reviewed FlattenPlan.csv, with `-WhatIf` and a rollback file | 1 | Not built yet |
| New starter routing: puts new members and their devices into a v2 ring during the migration | 2, 3 | Not designed yet |
| Ring builder: pairs each user in a batch with their main device | 3 | Not built yet |

## Facts this plan relies on, with sources

- Including a user group and excluding device groups, or the reverse, is not supported: [Assign device profiles](https://learn.microsoft.com/en-us/intune/device-configuration/assign-device-profile).
- Intune supports assigning apps to nested groups: [Assign apps to groups](https://learn.microsoft.com/en-us/intune/app-management/deployment/assign-groups).
- On Windows, whether a setting is removed with its profile depends on the CSP, and user-group removal can take seven hours or more: [Troubleshoot device profiles](https://learn.microsoft.com/en-us/mem/intune/configuration/device-profile-troubleshoot).
- Group-based licensing does not apply to members of nested groups: [Group-based licensing scenarios](https://learn.microsoft.com/en-us/entra/identity/users/licensing-group-advanced).
- Groups synced from on-premises AD can only be managed on-premises: [Learn about groups](https://learn.microsoft.com/en-us/entra/fundamentals/concept-learn-about-groups).
- Delegated tokens carry every scope previously granted to the app, which is why the discovery tool checks for write scopes: [Authorize applications](https://learn.microsoft.com/en-us/entra/architecture/authorize-applications-resources-workloads).

---

Group and policy names are placeholders for your own. Ring sizes and timings are suggestions to agree with service owners.
