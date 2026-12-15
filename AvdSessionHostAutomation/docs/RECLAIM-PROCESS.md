# Idle desktop reclaim and decommission

How unused personal desktops built by the provision pipeline are found,
warned about, and removed. This is the decommission side of
[BUILD-PROCESS.md](BUILD-PROCESS.md).

Pipelines:
- [azure-pipelines-avd-reclaim.yml](../pipelines/azure-pipelines-avd-reclaim.yml) runs daily on a schedule.
- [azure-pipelines-avd-reclaim-exempt.yml](../pipelines/azure-pipelines-avd-reclaim-exempt.yml) is run by hand to exempt a desktop.

## 1. Scope

| In scope | Never touched |
|---|---|
| VMs tagged `ManagedBy=AvdProduction` in a workload's session-host resource group | Any other VM, even in the same resource group |
| Personal host pools | Pooled host pools (the run refuses them) |
| The session host, the VM and its OS disk and NIC, the user's grants and access-group membership, the Intune and Entra device records, the ServiceNow CMDB CI | The host pool, application group, workspace, network, or the user account |

## 2. The lifecycle at a glance

```
          used in the last 30 days
  +--------------------------------------+
  |                                      |
  v                                      |
ACTIVE --(30 days, no heartbeat)--> FLAGGED --(email sent)--> NOTIFIED
  ^                                                             |
  |          signs in at any point before decommission         |
  +---------------- flag cleared, ReclaimTagCount kept ---------+
                                                                |
                               7 days pass, still unused         |
                                                                v
                                                          DECOMMISSIONED
                                                        (day after expiry)

EXEMPT (technician, up to 90 days): skipped; any flag is cancelled.
```

One run a day, at 06:00 UTC. Each workload runs as its own stage, all in
parallel, and a failure in one workload does not affect the others. Each
stage has four steps:

| Step | Script | Changes anything? |
|---|---|---|
| Plan | [Get-AvdReclaimPlan.ps1](../scripts/Get-AvdReclaimPlan.ps1) | No. Writes `reclaim-plan.json` with one decision per VM |
| Notice | [Invoke-AvdReclaimNotice.ps1](../scripts/Invoke-AvdReclaimNotice.ps1) | Tags and email (Notify and Enforce modes) |
| Decommission | [Remove-AvdReclaimedSessionHost.ps1](../scripts/Remove-AvdReclaimedSessionHost.ps1) | Deletes (Enforce mode only) |
| Report | [Send-AvdReclaimReport.ps1](../scripts/Send-AvdReclaimReport.ps1) | Run summary on the build page; digest email to EUC |

The plan, results, and summary are published as the run artifact
`reclaim-<workload>-<attempt>`.

## 3. The activity signal

A desktop counts as used on the date of its session host's
`lastHeartBeat`, or today if it has a live session. A VM created after that
heartbeat counts as used on its creation date. If AVD reports no heartbeat,
the desktop is left alone and listed for a person to check.

The heartbeat shows the AVD agent was running, not that a person signed in.
It works as a usage signal here because idle desktops are always
deallocated:
- the guest self-deallocate task powers them off, and
- Start VM on Connect starts them again only when the user connects.

A running agent therefore means someone connected. Two consequences:
- **Anything that starts a VM counts as use.** A rebuild rerun, or a
  technician starting the VM in the portal, clears a flag. That errs on the
  side of keeping the desktop.
- **A VM left running looks used.** If self-deallocate is ever turned off
  for a workload, this signal stops working for that workload.

Cost per run, per workload: one host pool read, one paged session-host list,
and one paged VM list. Graph is called only for desktops that get an email,
in `$batch` calls of 20 users.

## 4. State: tags on the VM

The reclaim run has no database. Its state is these tags on each VM, and
technicians can read them in the portal.

| Tag | Example | Meaning |
|---|---|---|
| `ReclaimTaggedOn` | `2026-11-20` | Date flagged as idle (UTC) |
| `ReclaimNotifiedOn` | `2026-11-20` | Date the notice was sent. **Written only after the send succeeds.** No decommission happens without it |
| `ReclaimExpireOn` | `2026-11-27` | Last day of the notice period. Decommission happens on a later run |
| `ReclaimNotifiedUser` | `user@contoso.com` | Who the notice was about (`none` for an unassigned desktop). If the desktop gets another user, a new notice is sent |
| `ReclaimDecomStartedOn` | `2026-11-28` | Written just before the session host is removed. Only a VM with this tag may be deleted without a registered session host |
| `ReclaimTagCount` | `3` | How many times this desktop has ever been flagged. Never reset |
| `ReclaimLastClearedOn` | `2026-11-22` | Last time a flag was cleared because the desktop was used |
| `ReclaimExemptUntil` | `2027-01-15` | Exempt through this date |
| `ReclaimExemptReason` | `INC0012345; tech@contoso.com; 2026-11-20; Parental leave` | Ticket, requester, date, reason |

Tags are written with Merge and Delete, never Replace, so the build's own
tags (`ManagedBy`, `RITM`, `RequestedFor`, ...) are never touched.

## 5. Decisions

`Get-AvdReclaimDecision` in [AvdReclaim.Common.ps1](../scripts/AvdReclaim.Common.ps1)
makes every decision. It is a pure function, and every row of this table
has a Pester test.

| Situation | Decision |
|---|---|
| No `ManagedBy=AvdProduction` tag | Skip |
| `ReclaimExemptUntil` is today or later | Skip |
| `ReclaimExemptUntil` cannot be read | Skip, check by hand. The desktop stays protected |
| `ReclaimExemptUntil` has passed | Exemption tags removed. If the desktop is still flagged, the flag is cleared as well, so a new notice follows; otherwise it is evaluated normally |
| More than one session host registered for the VM | Skip, check by hand |
| No session host registered | Skip; check by hand if it is flagged. Only a due VM with `ReclaimDecomStartedOn` goes on to **Decommission** |
| AVD reports no heartbeat | Skip, check by hand |
| Not flagged, last used fewer than 30 days ago | Nothing |
| Not flagged, last used 30 or more days ago | **Flag** and send the notice |
| Flagged, and used on or after the flag date, or within the last 30 days | **Clear** the flag and keep the count |
| Flagged, but no notice sent since the flag, or it went to another user | **Retry** the notice, with a new notice period |
| Flagged and notified, today is on or before the expiry | Nothing (waiting) |
| Flagged and notified, today is after the expiry | **Decommission** |
| `ReclaimTaggedOn` is not a `yyyy-MM-dd` date, or is in the future | Clear. A corrupt flag never leads to a delete |

"Check by hand" desktops are never changed. They are listed under that
heading in the run summary, and as warnings in the Plan step.

The notice period is never shortened. The expiry is the later of
`ReclaimExpireOn` and `ReclaimNotifiedOn` + 7 days, so changing the tag by
hand cannot bring a deletion forward.

## 6. Notices

| Owner state (Graph) | To | Cc |
|---|---|---|
| Active user | User | Manager (if any) |
| User disabled | Manager, or the EUC mailbox if there is no manager | EUC mailbox |
| User deleted | Manager if known, else the EUC mailbox | EUC mailbox |
| No assigned user | EUC mailbox | |
| Flag count reached the camper threshold | as above | as above, plus the EUC mailbox |

- **Templates:** [reclaim-notice.html](../templates/reclaim-notice.html), and
  [reclaim-escalation.html](../templates/reclaim-escalation.html) for
  campers. The subject comes from each template's `<title>`. Every inserted
  value is HTML-encoded. A template with an unfilled `{{Placeholder}}` is
  refused, so it cannot be sent.
- **Failed sends:** a lookup or send that fails marks that desktop Failed.
  `ReclaimNotifiedOn` is not written, and the next run retries. A desktop
  is never removed without a successful notice.
- **Volume cap:** at most `AVD_RECLAIM_MAX_NEW_FLAGS_PER_RUN` new flags per
  workload per run, longest idle first. The rest are reported as Deferred
  and wait a day. This spreads the first run on a large estate and keeps
  the sender mailbox within Exchange sending limits.

## 7. Decommission

The decommission step runs only in Enforce mode. Before acting on a host it
reads the VM and session host again and re-runs the decision on that fresh
data. A user who signed in, or a technician who exempted the host, after
the plan was written always wins. The same check runs again right after the
drain and once more just before the session host and VM are removed, so a user
who connects in between keeps the desktop.

These are skipped: a VM that is running, and a VM covered by a resource lock
(on the VM, its disk, its NIC, the resource group, or the subscription).

| # | Step | If it fails |
|---|---|---|
| 1 | Drain (`allowNewSession=false`) | Host stops; retried next run |
| 2 | Remove VM-scoped grants: Virtual Machine User Login, self-deallocate role | Warning; the grant is left orphaned, the run continues |
| 3a | Remove the user's Desktop Virtualization User grant on the app group (Direct mode) | Warning; the run continues |
| 3b | Remove the user from the workload access group | Host stops; retried next run |
| 4 | Delete the Intune managed device (matched to the Entra device ID) | Host stops; retried next run |
| 5 | Delete the Entra device. If several devices have the VM's name, steps 4 and 5 delete none and record a warning | Host stops; retried next run |
| 6 | Set the ServiceNow CMDB CI to Retired (only when `AVD_RECLAIM_SERVICENOW_ENABLED` is `true`) | Host stops; retried next run. No CI, or several with that name: warning, nothing changed |
| 7 | Remove the session host from the pool | Host stops; retried next run |
| 8 | Delete the VM. The OS disk and NIC go with it (`deleteOption=Delete`, set by the build) | Host stops; retried next run |
| 9 | Work note on the original RITM (same switch as step 6) | Warning |

- **Whose access is removed (3a and 3b):** the user AVD has assigned to the
  session host. The `RequestedFor` tag never decides this. If the two
  disagree, the run uses the AVD assignment and records a warning. If AVD has
  no assigned user, nobody's access is removed and the run records a warning
  to check it by hand.
- **When access is kept:** 3a and 3b are skipped while the user has another
  desktop, so access shared across workloads is kept. The run reads the
  assigned users of every personal host pool in the subscription. The tag is
  used for one case only: a VM requested for the user that has no assigned
  user yet, because the build grants access before it assigns the desktop. If
  the pools cannot be read, that host stops before anything is changed.
- **Order:** the session host goes after the access steps because it holds
  the assigned user, which a retry still needs. The VM is deleted last
  because its tags are the only work queue: while it exists, the next run
  sees it as still due and finishes the remaining steps. Every step treats
  "already gone" (404) as done.
- **Circuit breaker:** at most `AVD_RECLAIM_MAX_DECOM_PER_RUN` decommissions
  per workload per run. A fault in the usage signal cannot remove the whole
  estate in one run. The cap is per run, not per day: every extra Enforce run
  can remove that many again.
- **After a failure:** new sessions are allowed again if the session host is
  still there, and the result lists what was already removed. If access was
  already removed, exempting the desktop does not give it back; do that by
  hand.
- **ServiceNow switch:** steps 6 and 9 are off until
  `AVD_RECLAIM_SERVICENOW_ENABLED` is `true` in `avd-prod-reclaim`. Off is
  the default, and undefined counts as off. While it is off, the
  decommission runs every other step and records "ServiceNow retirement is
  turned off". The CMDB CI then has to be retired by hand, or left for the
  ServiceNow team's own process. Turning it on also needs the pipeline's
  `serviceNowEnabled` parameter, which loads the ServiceNow credentials.
  With the switch on and no credentials loaded, Enforce stops before
  touching any host. Report and Notify never call ServiceNow, so they only
  warn.
- **Not covered:** VM backups in a Recovery Services vault are kept, and
  still cost money, after the VM is deleted. Stop protection separately if
  the desktops are backed up.

## 8. Modes and rollout

`AVD_RECLAIM_MODE` is set in each workload's variable group.

| Mode | Tags | Email | Deletes |
|---|---|---|---|
| `Report` (default) | No | No | No. The run summary shows what would happen |
| `Notify` | Yes | Yes | No |
| `Enforce` | Yes | Yes | Yes |

Recommended rollout per workload:
1. **Report for a week.** Check that the summary's Flag list matches the
   desktops you expect to be unused.
2. **Notify for at least one notice period.** Watch the clears and the
   replies.
3. **Enforce.**

To stop deletions immediately, set the workload back to `Notify`.

- **Report cannot change anything.** Besides choosing what to do by mode, the
  scripts lock themselves to reads in `Report` and with `-WhatIf`: the request
  function refuses anything else, and the mail function refuses to send. The
  decommission step is locked in every mode but `Enforce`.
- **An unknown mode stops the run.** Only an empty or undefined value means
  `Report`.
- **Set the mode in the workload's own group.** A value in `avd-prod-reclaim`
  applies to every workload that does not set its own.
- **First Enforce run:** desktops notified while in `Notify` can already be
  past their notice period and are removed on the first run, up to the cap.
  Read the last `Notify` summary before switching.
- **"Sent" means accepted by the mail system.** A message that bounces later
  still counts as a notice.

## 9. Campers

`ReclaimTagCount` counts every flag and is never reset by use. It rises each
time someone lets a desktop go idle for 30 days and then signs in only to
keep it. The pipeline acts on the count in three ways:
- At `AVD_RECLAIM_CAMPER_THRESHOLD` (default 3), the notice switches to the
  escalation template and copies the EUC mailbox.
- The run summary lists every desktop at or over the threshold.
- So does the EUC digest email.

Signing in still clears the flag. What happens to a camper's desktop is a
human decision.

## 10. Exemptions

A technician runs **AVD reclaim exempt** (azure-pipelines-avd-reclaim-exempt.yml)
with the workload, host name, days (1-90), ticket number, and reason.
- It sets `ReclaimExemptUntil` and `ReclaimExemptReason`, and clears any
  current flag, which cancels a pending decommission.
- The daily run skips the desktop through that date and removes the
  exemption tags the day after.
- `ReclaimTagCount` is kept.
- Days `0` ends an exemption early.

## 11. Failure handling and reruns

- **Partial failures:** a step that fails for one desktop is recorded on
  that desktop. Its result is Failed, the task ends as
  "succeeded with issues", and the other desktops carry on. A setup error
  stops that workload's stage only: no sender for a pending notice, a
  pooled host pool, or bad settings.
- **Reruns:** rerunning a run, or the next day's run, is safe. Every change
  is idempotent and every decision is made again from live data.
- **Where to look:** the build summary page, then the `reclaim-decom.json`
  step ledger in the artifact.

## 12. Permissions

The pipelines run on the shared subscription Contributor connection
(`AVD_RECLAIM_SERVICE_CONNECTION`). Contributor covers every ARM call,
including the deletes. On top of Contributor, the identity needs:

| Need | For | Where requested |
|---|---|---|
| `Mail.Send` (Graph, application), limited to the sender mailbox with Exchange RBAC for Applications | Notices and digest (Graph mode) | [SERVICE-ACCOUNTS-AND-PERMISSIONS.md](SERVICE-ACCOUNTS-AND-PERMISSIONS.md) |
| `Device.ReadWrite.All`, `DeviceManagementManagedDevices.ReadWrite.All` (Graph, application) | Steps 4-5 | same |
| Owner of the workload access group (already held for the build) | Step 3b | same |
| `roleAssignments/delete` in the two ABAC-constrained Assign roles ([access.bicep](../infra/access.bicep)) | Steps 2 and 3a | Redeploy access.bicep |
| Key Vault Secrets User on the vault | SMTP mode only | same |
| ServiceNow integration user may update the CMDB CI `install_status` and RITM `work_notes` | Steps 6 and 9 | same |

## 13. Configuration

Shared values go in the `avd-prod-reclaim` group
([example](../config/avd-prod-reclaim.variables.example.yml)). A workload's
own group can define any of the same names to override them, except
`AVD_RECLAIM_SERVICE_CONNECTION`.

| Variable | Default | Meaning |
|---|---|---|
| `AVD_RECLAIM_MODE` (workload group) | `Report` | See section 8 |
| `AVD_RECLAIM_SERVICE_CONNECTION` (**reclaim group only**) | | Connection both reclaim pipelines use. It cannot go in a workload group: ADO resolves connection names before stage-level groups load |
| `AVD_RECLAIM_IDLE_DAYS` | 30 | Days unused before flagging |
| `AVD_RECLAIM_NOTICE_DAYS` | 7 | Notice period |
| `AVD_RECLAIM_CAMPER_THRESHOLD` | 3 | Flag count that escalates |
| `AVD_RECLAIM_MAX_NEW_FLAGS_PER_RUN` | 50 | Notice cap per workload per run |
| `AVD_RECLAIM_MAX_DECOM_PER_RUN` | 10 | Decommission cap per workload per run |
| `AVD_RECLAIM_DELETE_DEVICES` | `true` | `true` deletes the Intune and Entra records; `EntraOnly` deletes only the Entra device (a tenant without Intune, where the Intune API cannot be called); `false` keeps both |
| `AVD_RECLAIM_ALLOW_DATE_OVERRIDE` (workload group) | `false` | **Lab only.** `true` lets the pipeline's `asOfDate` parameter simulate the run date. A simulated future date shortens notice periods, so never set it in production; without it a run given a date fails at the Plan step |
| `AVD_RECLAIM_MAIL_MODE` | `Graph` | `Graph` or `Smtp` |
| `AVD_RECLAIM_SENDER` | | Sender mailbox |
| `AVD_RECLAIM_EUC_MAILBOX` | | Escalations, ownerless notices, digest |
| `AVD_RECLAIM_BCC_EUC` | `false` | Blind-copy EUC on every notice |
| `AVD_RECLAIM_SUPPORT_TEXT` | | Last sentence of every notice |
| `AVD_RECLAIM_KEY_VAULT_NAME`, `AVD_RECLAIM_SMTP_*` | | SMTP mode. For an authenticated relay the vault holds secrets `avd-reclaim-smtp-username` and `avd-reclaim-smtp-password`; leave the vault name empty for an anonymous relay. `AVD_RECLAIM_SMTP_USE_SSL` (default `true`) requires STARTTLS |
| `AVD_RECLAIM_SERVICENOW_ENABLED` | `false` | `true` turns on the ServiceNow retirement steps (6 and 9). Leave it off until ServiceNow is ready |
| `SN_CMDB_TABLE`, `SN_CMDB_RETIRED_FIELD`, `SN_CMDB_RETIRED_VALUE` (ServiceNow group) | `cmdb_ci_computer`, `install_status`, `7` | CMDB retirement. Confirm the value for your instance in `sys_choice` |
| `AVD_AGENT_PWSH_VERSION`, `AVD_AGENT_AZURE_CLI_VERSION` | `7.6.11`, `2.94.1` | Self-hosted Windows agents: versions installed in the agent tool folder when the agent has no usable copy. See DEPLOYMENT-GUIDE.md step 14.1 |
| `AVD_AGENT_PWSH_SHA256`, `AVD_AGENT_AZURE_CLI_SHA256` | | Hash pins for those downloads. Set one whenever you change a version |
| `AVD_AGENT_PWSH_ZIP_URL`, `AVD_AGENT_AZURE_CLI_ZIP_URL` | | Internal mirror for the downloads; each needs its hash |

## 14. Testing outside the pipeline

Two scripts in [examples](../examples) run the same four steps from your own
PowerShell 7 session.

| Script | Touches Azure | Use it to |
|---|---|---|
| [Invoke-AvdReclaimMock.ps1](../examples/Invoke-AvdReclaimMock.ps1) | No. Made-up estate in memory, no sign-in | Test the logic: every decision, several days in a row, failures, the emails |
| [Invoke-AvdReclaimDryRun.example.ps1](../examples/Invoke-AvdReclaimDryRun.example.ps1) | Reads only, as you | See what a real workload's next run would do |

```powershell
# One Enforce run against the made-up estate
./examples/Invoke-AvdReclaimMock.ps1

# Notice, waiting period, and decommission over nine daily runs
./examples/Invoke-AvdReclaimMock.ps1 -Days 9

# Report mode while ServiceNow is switched on but not set up
./examples/Invoke-AvdReclaimMock.ps1 -Mode Report -ServiceNow OnWithoutCredentials

# A missing permission: matching calls get HTTP 403
./examples/Invoke-AvdReclaimMock.ps1 -FailOn 'DELETE .*/groups/' -Days 2
```

The mock writes the plans, results, summaries, every email as an `.html`
file, and a list of every change to a folder under the temp directory. It
proves the logic, not permissions or API behaviour.

For the dry run, copy the template to `Invoke-AvdReclaimDryRun.ps1`
(git-ignored), replace the placeholders, run `az login`, and run the copy. It
cannot change anything: `-WhatIf` is fixed, and a check refuses every request
that is not a read. It runs as you, so it does not test the connection's
permissions.

**Copy files as a set.** When the pipeline YAML and the scripts come from
different versions, a step can fail in every mode with "A parameter cannot be
found that matches parameter name". `tests/PipelineContract.Tests.ps1` checks
every pipeline call against its script, and runs in the CI pipeline.

## 15. Lab validation (2026-12-02)

The full lifecycle was run through Azure DevOps on a workload identity
federation connection, against a fresh session host. Lab details:
- the host was built by the unchanged `session-host.bicep`, with `mdmId`
  empty because the lab tenant has no Intune;
- the connection had Contributor on the lab resource groups only, plus the
  `access.bicep` roles;
- mail was sent through Graph, scoped to one mailbox with RBAC for
  Applications.

Simulated dates came from the guarded `asOfDate` parameter, and simulated
activity from setting `ReclaimTaggedOn` back to the day before.

| Scenario | Result |
|---|---|
| Report, real date | `None`; nothing changed |
| Flag (simulated 31 days idle) | Tags written; notice sent through Graph to the user, manager on Cc |
| Activity after the flag | Flag cleared; `ReclaimTagCount` kept; `ReclaimLastClearedOn` set |
| Third flag | Escalation template; EUC on Cc; listed under the campers table |
| Exemption set, honoured, ended (days 0), expired | Each as designed; the expired exemption was removed and the host flagged again |
| Enforce with the VM running | Skipped on the fresh re-check; nothing changed |
| Enforce on the expiry day | `None` |
| Enforce the day after expiry | All steps done (list below); the after snapshot shows nothing left |
| Rerun | No-op |
| `asOfDate` with the override not allowed | Refused at Plan; nothing changed |

The decommission removed:
- the session host;
- both VM-scoped grants;
- the user's Desktop Virtualization User grant;
- the access group membership;
- the Entra device;
- the VM with its OS disk and NIC.

**Questions this settled:**
- **Manager lookup.** `$expand=manager` on an app-only user read with
  `User.Read.All` works. The Graph "List manager" page says otherwise.
- **Entra device delete.** App-only `DELETE /devices/{id}` with
  `Device.ReadWrite.All` works; no directory role was needed.
- **Role-assignment deletes.** The ABAC delete clause in `access.bicep`
  works. Contributor alone cannot delete role assignments, so these deletes
  ran under the conditioned role.
- **Sending.** RBAC for Applications with no Entra consent: sending worked
  within about 30 minutes of the grant.

**Defects found and fixed:**
- **Connection name.** A service connection named in the stage-level
  workload group fails at compile time. `AVD_RECLAIM_SERVICE_CONNECTION`
  now lives in `avd-prod-reclaim`.
- **Publish after a failed Plan.** When Plan failed, the publish step
  failed too. The summary step now creates the folder and writes a note.

**Second run (2026-12-14), after the safety review.** The whole sequence was
repeated on a new session host with the reviewed code, and every check
passed. New in this run:
- a desktop under a resource lock was skipped in Enforce;
- a desktop whose notice went to another user was due a new notice, not a
  removal;
- the removal ran in the new order, with the checks after the drain and before
  the delete, and left nothing behind;
- the subscription-wide reads worked with a custom role holding only the four
  subscription actions listed in SERVICE-ACCOUNTS-AND-PERMISSIONS.md section
  3.4.

**Still not run live:**
- Keeping access because the user has a second desktop. The lab has one
  desktop, so only the removal side was run live.
- A user connecting during the drain, a missing or duplicate registration, and
  several devices with one name. These are covered by the offline tests.
- The reclaim job on a self-hosted pool, and the SMTP relay.
- The Intune record delete (the lab tenant has no Intune).
- The ServiceNow CMDB retire and RITM note. Confirm the `install_status`
  value for Retired on your instance.
- A device in a restricted-management administrative unit, which needs a
  role scoped to that unit.
