# StaleDeviceCleanup

Hand-run scripts that find, disable and then delete stale device objects in on-premises
Active Directory and in Entra ID. The policy they implement:

    inactive 90 days (optionally 120)  ->  disable  ->  still inactive 30 days later  ->  delete

The normal workstation decommission process should catch most devices. These scripts are for
the ones that fall between the cracks.

## Layout

| Folder | Scope |
| --- | --- |
| `ad/` | Windows client workstations (7 / 10 / 11) in Active Directory. Needs the RSAT ActiveDirectory module. |
| `entra/` | Entra ID devices, matched to Intune by device ID. Needs the `Microsoft.Graph.Authentication` module. |
| `shared/` | Logging and helpers used by both. |
| `tests/` | Offline Pester tests (fake domain and fake tenant). |

Each side has the same three steps:

| Step | AD | Entra | Changes anything? |
| --- | --- | --- | --- |
| 1. Identify | `Get-StaleAdWorkstations.ps1` | `Get-StaleEntraDevices.ps1` | No. Writes a CSV with a proposed `Action` per object. |
| 2. Disable | `Disable-StaleAdWorkstations.ps1` | `Disable-StaleEntraDevices.ps1` | Only with `-Execute`. Acts on CSV rows marked `Disable`. |
| 3. Delete | `Remove-StaleAdWorkstations.ps1` | `Remove-StaleEntraDevices.ps1` | Only with `-Execute`. Acts on CSV rows marked `Delete`. |

## How to run

1. Run the discovery script and review the CSV in `Output/`. Remove or re-mark any row you do
   not want actioned.
2. Run the disable script against that CSV. Without `-Execute` it is a dry run.
3. At least 30 days later, run discovery again and feed the new CSV to the remove script.

```powershell
# AD
.\ad\Get-StaleAdWorkstations.ps1 -ExcludeOu 'OU=Citrix,DC=corp,DC=example,DC=test' -ExcludeNamePattern 'CTX-*'
.\ad\Disable-StaleAdWorkstations.ps1 -InputCsv <csv> -DisabledOU 'OU=Disabled Computers,DC=corp,DC=example,DC=test'
.\ad\Disable-StaleAdWorkstations.ps1 -InputCsv <csv> -DisabledOU 'OU=Disabled Computers,DC=corp,DC=example,DC=test' -Execute

# Entra
.\entra\Get-StaleEntraDevices.ps1 -CitrixNamePattern 'CTX-*' -AdComputerCsv .\AllAdComputers.csv
.\entra\Disable-StaleEntraDevices.ps1 -InputCsv <csv> -Execute
```

`Get-Help <script> -Full` documents every parameter.

## Safety rules built in

- Dry run by default. `-Execute` is required to change anything, `-WhatIf` always forces a dry
  run, and with `-Execute` PowerShell asks for confirmation per object (`-Confirm:$false` for
  an unattended run).
- Every object is read again and re-checked immediately before it is changed. One that came
  back online, or was re-enabled, since discovery is skipped.
- Objects are identified by GUID / device ID, never by name. Several Entra devices can share a
  name (Citrix).
- Hybrid joined devices are cleaned up from AD only. The Entra scripts refuse them unless
  discovery proved the AD computer no longer exists.
- Entra joined devices, and all iOS devices, that are not in Intune are flagged for review and
  never changed automatically.
- Autopilot-registered devices are never deleted.
- BitLocker recovery keys and LAPS passwords are saved before a delete. If they cannot be read,
  the object is not deleted.
- Intune is never changed. Leftover Intune records are left to Intune's device cleanup rule.
- Each run is capped (`-MaxCount`, default 250).

## Things to know

- **Disable date.** Neither directory records when an object was disabled. The disable scripts
  stamp `STALE-DISABLED <UTC date>` into the AD `Description`, and into a device extension
  attribute in Entra (`-StampAttribute`, default `extensionAttribute15`). For AD objects that
  were disabled by someone else, discovery uses `whenChanged`, which comes back in the one bulk
  query, so there are no per-object DC calls. It is never earlier than the real disable date, so
  at worst a machine waits longer. If later edits keep pushing `whenChanged` forward, run
  discovery with `-UseReplicationMetadata`: it looks up the `userAccountControl` change date, but
  only for the stale, disabled machines that `whenChanged` says are too recent. The delete script
  does the same lookup for the reviewed rows it would otherwise refuse (at most `-MaxCount`).
- **DC load.** Discovery queries a nearby DC in the local AD site, not the PDC emulator, unless
  `-Server` is given. The disable and delete scripts still default to the PDC emulator, but they
  only touch the reviewed rows.
- **Activity accuracy.** AD `lastLogonTimestamp` and the Entra sign-in timestamp can both lag
  by up to about 14 days, so a second signal is always used (machine password age in AD,
  Intune check-in in Entra).
- **Entra roles.** Disabling needs Intune Administrator (Cloud Device Administrator cannot write
  the stamp attribute). Deleting needs Intune Administrator or Cloud Device Administrator.
- **Output is sensitive.** `Output/` and `Logs/` hold device names and directory paths, and
  `Recovery-*.csv` holds BitLocker and LAPS secrets in plain text. Both folders are
  git-ignored; move recovery files somewhere access-controlled after each run.

## Validation

```powershell
$findings = Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
Invoke-Pester -Path ./tests -Output Detailed
```
