#Requires -Version 7.2

<#
.SYNOPSIS
    Runs the idle-reclaim scripts offline against a made-up estate, outside the
    pipeline. No Azure sign-in, no network, no email.

.DESCRIPTION
    Runs the same four scripts as the pipeline, in the same order: plan,
    notice, decommission, report. Only the edges are replaced. Calls to Azure,
    Graph, ServiceNow, and the mail server go to an in-memory estate that
    remembers every change, so a tag written on day 1 is there on day 2 and a
    deleted VM stays deleted. A call the estate does not know is an error; it
    is never sent.

    The estate has one desktop for each case worth checking:
      AVD0000001  in use
      AVD0000002  idle: first notice
      AVD0000003  idle for the third time: escalation
      AVD0000004  flagged, then used: the flag is cleared
      AVD0000005  flagged, but its notice failed earlier: retried
      AVD0000006  due, and the user's only desktop: access is removed
      AVD0000007  due, but AVD shows the user a desktop in another pool
                  (AVD0000008) whose RequestedFor tag is wrong: access stays
      AVD0000009  due, with a RequestedFor tag naming somebody else: the user
                  assigned in AVD loses access, not the one in the tag
      AVD0000010  due, but running: skipped
      AVD0000011  exempt
      AVD0000012  idle, with an expired exemption
      AVD0000013  idle, and the user has left
      AVD0000014  idle, with no assigned user
      AVD0000015  not built by this automation
      AVD0000016  due, with no assigned user in AVD, only a tag: nobody's
                  access is removed
      AVD0000017  due, but not registered in the host pool: never removed,
                  listed under "Check by hand"
      AVD0000018  due, with an exemption date that cannot be read: treated as
                  exempt, listed under "Check by hand"
      AVD0000019  due, but protected by a resource lock: skipped
      AVD0000099  registration whose VM is gone

    Everything is written to OutputDirectory: one folder per day with the
    plan, results, and summary; every email as an .html file; and calls.csv
    with every request that would have changed something.

.PARAMETER Mode
    Report, Notify, or Enforce. Default Enforce, since nothing here is real.

.PARAMETER Days
    Daily runs to simulate. Nobody signs in during the simulation, so with 9
    days the desktops flagged on day 1 reach decommission.

.PARAMETER StartDate
    Date of the first run. Default today (UTC).

.PARAMETER ServiceNow
    Off (default): the retirement switch is off. On: the CMDB CI and RITM are
    updated in the made-up estate. OnWithoutCredentials: the switch is on but
    the ServiceNow group was not loaded, which stops Enforce and only warns in
    the other modes.

.PARAMETER FailOn
    Regular expression matched against "METHOD URL". Matching calls get HTTP
    403, to see how a missing permission is handled. Examples: 'sendMail',
    'DELETE .*/groups/', 'DELETE .*/roleAssignments/'.

.PARAMETER OutputDirectory
    Default: a new folder under the temp directory.

.EXAMPLE
    ./examples/Invoke-AvdReclaimMock.ps1
    One Enforce run.

.EXAMPLE
    ./examples/Invoke-AvdReclaimMock.ps1 -Days 9
    The whole life of an idle desktop: notice, waiting, decommission.

.EXAMPLE
    ./examples/Invoke-AvdReclaimMock.ps1 -Mode Report -ServiceNow OnWithoutCredentials
    Shows that a Report run is not blocked by an unfinished ServiceNow setup.

.EXAMPLE
    ./examples/Invoke-AvdReclaimMock.ps1 -FailOn 'DELETE .*/groups/' -Days 2
    A missing group permission: the VM is kept and retried the next day.

.NOTES
    Tests the logic, not permissions or API behaviour. For those, use
    Invoke-AvdReclaimDryRun.example.ps1 or a run in Report mode.
#>
[CmdletBinding()]
param(
    [ValidateSet('Report', 'Notify', 'Enforce')][string]$Mode = 'Enforce',
    [ValidateRange(1, 60)][int]$Days = 1,
    [datetime]$StartDate = [DateTime]::UtcNow.Date,
    [ValidateSet('Off', 'On', 'OnWithoutCredentials')][string]$ServiceNow = 'Off',
    [string]$FailOn = '',
    [string]$OutputDirectory = (Join-Path ([IO.Path]::GetTempPath()) "avd-reclaim-mock/$([DateTime]::Now.ToString('yyyyMMdd-HHmmss-fff'))")
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$scriptsRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts'
$mailDirectory = Join-Path $OutputDirectory 'emails'
New-Item -ItemType Directory -Path $mailDirectory -Force | Out-Null

# --- The estate ---------------------------------------------------------------
$subscription = '/subscriptions/11111111-1111-1111-1111-111111111111'
$hostsGroup = "$subscription/resourceGroups/rg-mock-hosts"
$avdGroup = "$subscription/resourceGroups/rg-mock-avd/providers/Microsoft.DesktopVirtualization"
$accessGroupId = '22222222-2222-2222-2222-222222222222'
$selfDeallocateRoleId = '33333333-3333-3333-3333-333333333333'
$vmLoginRoleId = 'fb879df8-f326-4884-b1cf-06f3ad86be52'
$desktopUserRoleId = '1d18fff3-a72a-46b5-b4a9-0b38a3cd7e63'
$appGroupId = "$avdGroup/applicationGroups/vdag-mock"

# The functions below run inside the reclaim scripts and find this variable
# through the caller's scope, so it is changed in place and never reassigned.
$mockEstate = @{
    Today = $StartDate.Date; FailOn = $FailOn; MailDirectory = $mailDirectory
    Vms = [ordered]@{}; SessionHosts = [ordered]@{}; Users = @{}; Roles = [ordered]@{}
    Members = [System.Collections.Generic.HashSet[string]]::new(); Devices = [ordered]@{}; Managed = [ordered]@{}
    Cis = [ordered]@{}; WorkNotes = [System.Collections.Generic.List[string]]::new()
    Changes = [System.Collections.Generic.List[object]]::new(); MailCount = 0
    Subscription = $subscription; HostsGroup = $hostsGroup; AvdGroup = $avdGroup
}

function Add-MockUser([string]$Name, [bool]$Enabled = $true) {
    $mockEstate.Users["$Name@example.test"] = @{
        id = "id-$Name"; displayName = "$($Name.Substring(0, 1).ToUpperInvariant())$($Name.Substring(1)) Example"; givenName = "$($Name.Substring(0, 1).ToUpperInvariant())$($Name.Substring(1))"
        mail = "$Name@example.test"; userPrincipalName = "$Name@example.test"; accountEnabled = $Enabled
        manager = @{ displayName = 'Morgan Manager'; mail = 'morgan.manager@example.test'; userPrincipalName = 'morgan.manager@example.test' }
    }
}

function Add-MockDesktop {
    # Dates are given as days before the first run.
    param(
        [string]$Name, [string]$User = '', [string]$TagUser = $User, [int]$IdleFor, [hashtable]$Tags = @{},
        [string]$Pool = 'vdpool-mock', [string]$Power = 'deallocated', [bool]$Managed = $true
    )
    $vmId = "$hostsGroup/providers/Microsoft.Compute/virtualMachines/$Name"
    $allTags = @{ RITM = "RITM$($Name.Substring(3))" }
    if ($Managed) { $allTags.ManagedBy = 'AvdProduction' }
    if ($TagUser) { $allTags.RequestedFor = "$TagUser@example.test" }
    foreach ($key in $Tags.Keys) { $allTags[$key] = $Tags[$key] }
    $mockEstate.Vms[$vmId] = @{
        id = $vmId; name = $Name; type = 'Microsoft.Compute/virtualMachines'; tags = $allTags
        properties = @{
            timeCreated = $StartDate.AddDays(-200).ToString('yyyy-MM-ddTHH:mm:ssZ')
            storageProfile = @{ osDisk = @{ deleteOption = 'Delete'; managedDisk = @{ id = "$hostsGroup/providers/Microsoft.Compute/disks/$Name-osdisk" } } }
            networkProfile = @{ networkInterfaces = @(@{ id = "$hostsGroup/providers/Microsoft.Network/networkInterfaces/$Name-nic"; properties = @{ deleteOption = 'Delete' } }) }
            instanceView = @{ statuses = @(@{ code = "PowerState/$Power" }) }
        }
    }
    $hostId = "$avdGroup/hostPools/$Pool/sessionHosts/$Name.example.test"
    $mockEstate.SessionHosts[$hostId] = @{
        id = $hostId; name = "$Pool/$Name.example.test"
        properties = @{
            lastHeartBeat = $StartDate.AddDays(-$IdleFor).AddHours(9).ToString('yyyy-MM-ddTHH:mm:ssZ'); sessions = 0
            assignedUser = $(if ($User) { "$User@example.test" } else { '' }); resourceId = $vmId; allowNewSession = $true
        }
    }
    $grants = , @($vmId, $selfDeallocateRoleId, "vm-$Name")
    if ($User) {
        [void]$mockEstate.Members.Add("id-$User")
        $grants += , @($vmId, $vmLoginRoleId, "id-$User")
        $grants += , @($appGroupId, $desktopUserRoleId, "id-$User")
    }
    foreach ($grant in $grants) {
        $roleId = "$($grant[0])/providers/Microsoft.Authorization/roleAssignments/ra-$($mockEstate.Roles.Count + 1)"
        $mockEstate.Roles[$roleId] = @{ id = $roleId; name = ($roleId -split '/')[-1]; properties = @{ scope = $grant[0]; principalId = $grant[2]; roleDefinitionId = "$subscription/providers/Microsoft.Authorization/roleDefinitions/$($grant[1])" } }
    }
    $mockEstate.Devices["dev-$Name"] = @{ id = "dev-$Name"; deviceId = "entra-$Name"; displayName = $Name; trustType = 'AzureAd' }
    $mockEstate.Managed["md-$Name"] = @{ id = "md-$Name"; deviceName = $Name; azureADDeviceId = "entra-$Name" }
    $mockEstate.Cis["ci-$Name"] = @{ sys_id = "ci-$Name"; name = $Name; install_status = '1' }
}

function Get-MockFlag {
    # The tags of a desktop flagged and notified this many days before the first run.
    param([int]$FlaggedFor, [string]$User = 'none', [int]$Count = 1, [switch]$NotNotified)
    $flag = @{ ReclaimTaggedOn = $StartDate.AddDays(-$FlaggedFor).ToString('yyyy-MM-dd'); ReclaimTagCount = "$Count" }
    if (-not $NotNotified) {
        $flag.ReclaimNotifiedOn = $flag.ReclaimTaggedOn
        $flag.ReclaimNotifiedUser = $(if ($User -eq 'none') { $User } else { "$User@example.test" })
        $flag.ReclaimExpireOn = $StartDate.AddDays(7 - $FlaggedFor).ToString('yyyy-MM-dd')
    }
    return $flag
}

foreach ($name in 'avery', 'blake', 'casey', 'devon', 'emery', 'finley', 'gray', 'harper', 'indigo', 'jamie', 'kendall', 'parker', 'quinn', 'reese', 'sage') { Add-MockUser $name }
Add-MockUser 'lee' $false
Add-MockDesktop 'AVD0000001' 'avery' -IdleFor 2 -Power 'running'
Add-MockDesktop 'AVD0000002' 'blake' -IdleFor 35
Add-MockDesktop 'AVD0000003' 'casey' -IdleFor 45 -Tags @{ ReclaimTagCount = '2' }
Add-MockDesktop 'AVD0000004' 'devon' -IdleFor 1 -Tags (Get-MockFlag -FlaggedFor 3 -User 'devon')
Add-MockDesktop 'AVD0000005' 'emery' -IdleFor 40 -Tags (Get-MockFlag -FlaggedFor 1 -User 'emery' -NotNotified)
Add-MockDesktop 'AVD0000006' 'finley' -IdleFor 60 -Tags (Get-MockFlag -FlaggedFor 9 -User 'finley')
Add-MockDesktop 'AVD0000007' 'gray' -IdleFor 60 -Tags (Get-MockFlag -FlaggedFor 9 -User 'gray')
Add-MockDesktop 'AVD0000008' 'gray' -TagUser 'someone.else' -IdleFor 1 -Pool 'vdpool-mock-other'
Add-MockDesktop 'AVD0000009' 'harper' -TagUser 'parker' -IdleFor 60 -Tags (Get-MockFlag -FlaggedFor 9 -User 'harper')
Add-MockDesktop 'AVD0000010' 'indigo' -IdleFor 60 -Tags (Get-MockFlag -FlaggedFor 9 -User 'indigo') -Power 'running'
Add-MockDesktop 'AVD0000011' 'jamie' -IdleFor 90 -Tags @{ ReclaimExemptUntil = $StartDate.AddDays(30).ToString('yyyy-MM-dd'); ReclaimExemptReason = 'INC0000001; on leave' }
Add-MockDesktop 'AVD0000012' 'kendall' -IdleFor 50 -Tags @{ ReclaimExemptUntil = $StartDate.AddDays(-1).ToString('yyyy-MM-dd'); ReclaimExemptReason = 'INC0000002; on leave' }
Add-MockDesktop 'AVD0000013' 'lee' -IdleFor 33
Add-MockDesktop 'AVD0000014' -IdleFor 33
Add-MockDesktop 'AVD0000015' 'avery' -IdleFor 90 -Managed $false
Add-MockDesktop 'AVD0000016' -TagUser 'parker' -IdleFor 60 -Tags (Get-MockFlag -FlaggedFor 9 -User 'parker')
[void]$mockEstate.Members.Add('id-parker')
Add-MockDesktop 'AVD0000017' 'quinn' -IdleFor 60 -Tags (Get-MockFlag -FlaggedFor 9 -User 'quinn')
$mockEstate.SessionHosts.Remove("$avdGroup/hostPools/vdpool-mock/sessionHosts/AVD0000017.example.test")
$unreadable = Get-MockFlag -FlaggedFor 9 -User 'reese'
$unreadable.ReclaimExemptUntil = 'end of March'
Add-MockDesktop 'AVD0000018' 'reese' -IdleFor 60 -Tags $unreadable
Add-MockDesktop 'AVD0000019' 'sage' -IdleFor 60 -Tags (Get-MockFlag -FlaggedFor 9 -User 'sage')
$lockId = "$hostsGroup/providers/Microsoft.Compute/virtualMachines/AVD0000019/providers/Microsoft.Authorization/locks/keep-this-desktop"
$orphanId = "$avdGroup/hostPools/vdpool-mock/sessionHosts/AVD0000099.example.test"
$mockEstate.SessionHosts[$orphanId] = @{ id = $orphanId; name = 'vdpool-mock/AVD0000099.example.test'; properties = @{ lastHeartBeat = $null; sessions = 0; assignedUser = 'former.user@example.test'; resourceId = "$hostsGroup/providers/Microsoft.Compute/virtualMachines/AVD0000099" } }

# --- Replacements for everything that leaves the machine ------------------------
function Add-MockChange([string]$Method, [string]$Target, [string]$Detail = '') {
    $mockEstate.Changes.Add([pscustomobject]@{ Date = $mockEstate.Today.ToString('yyyy-MM-dd'); Method = $Method; Target = $Target.Replace($mockEstate.Subscription, ''); Detail = $Detail })
}

function Save-MockMail([string]$Subject, [string[]]$To, [string[]]$Cc, [string]$Html) {
    $mockEstate.MailCount++
    $desktop = if ($Subject -match 'AVD\d+') { $Matches[0] } else { 'digest' }
    $file = '{0:00}-{1}-{2}.html' -f $mockEstate.MailCount, $mockEstate.Today.ToString('yyyyMMdd'), $desktop
    Set-Content -LiteralPath (Join-Path $mockEstate.MailDirectory $file) -Value $Html -Encoding utf8
    Add-MockChange 'MAIL' $file "To $($To -join '; ')$(if ($Cc) { " | Cc $($Cc -join '; ')" }) | $Subject"
}

function Get-MockResponse {
    # The parts of ARM and Graph the reclaim scripts use. Returns Status, Body.
    param([string]$Method, [string]$Uri, [string]$JsonBody)
    $path, $query = [Uri]::UnescapeDataString($Uri) -split '\?', 2
    $path = $path -replace '^https://(management\.azure\.com|graph\.microsoft\.com/v1\.0)', ''
    $body = if ($JsonBody) { $JsonBody | ConvertFrom-Json -Depth 30 } else { $null }
    $quoted = if ("$query" -match "eq '([^']*)'(?!.*eq ')") { $Matches[1] } else { '' }
    $list = { param($Items) @{ Status = 200; Body = @{ value = @($Items) } } }
    $remove = {
        param($Table, [string]$Key)
        if (-not $Table.Contains($Key)) { return @{ Status = 404; Body = $null } }
        $Table.Remove($Key)
        Add-MockChange 'DELETE' $path
        return @{ Status = 204; Body = $null }
    }
    $pools = @(
        @{ id = "$($mockEstate.AvdGroup)/hostPools/vdpool-mock"; name = 'vdpool-mock'; properties = @{ hostPoolType = 'Personal' } }
        @{ id = "$($mockEstate.AvdGroup)/hostPools/vdpool-mock-other"; name = 'vdpool-mock-other'; properties = @{ hostPoolType = 'Personal' } }
    )

    switch -Regex ("$Method $path") {
        # ARM: tags
        '^GET (?<id>.+)/providers/Microsoft\.Resources/tags/default$' { return @{ Status = 200; Body = @{ properties = @{ tags = $mockEstate.Vms[$Matches.id].tags } } } }
        '^PATCH (?<id>.+)/providers/Microsoft\.Resources/tags/default$' {
            $tags = $mockEstate.Vms[$Matches.id].tags
            $names = foreach ($tag in $body.properties.tags.PSObject.Properties) {
                if ($body.operation -eq 'Delete') { $tags.Remove($tag.Name); $tag.Name } else { $tags[$tag.Name] = [string]$tag.Value; "$($tag.Name)=$($tag.Value)" }
            }
            Add-MockChange "TAG $($body.operation)" $Matches.id (@($names | Sort-Object) -join ', ')
            return @{ Status = 200; Body = @{} }
        }
        # ARM: locks and role assignments
        '^GET /subscriptions/[^/]+/providers/Microsoft\.Authorization/locks$' { return & $list @(@{ id = $lockId; properties = @{ level = 'CanNotDelete' } }) }
        '^GET (?<scope>.+)/providers/Microsoft\.Authorization/roleAssignments$' {
            $scope = $Matches.scope
            return & $list ($mockEstate.Roles.Values | Where-Object { $_.properties.scope -eq $scope -and (-not $quoted -or $_.properties.principalId -eq $quoted) })
        }
        '^DELETE (?<id>.+/roleAssignments/.+)$' { return & $remove $mockEstate.Roles $Matches.id }
        # ARM: host pools and session hosts
        '^GET /subscriptions/[^/]+/providers/Microsoft\.DesktopVirtualization/hostPools$' { return & $list $pools }
        '^GET (?<pool>.+/hostPools/[^/]+)/sessionHosts$' {
            $prefix = "$($Matches.pool)/sessionHosts/"
            return & $list ($mockEstate.SessionHosts.Values | Where-Object { $_.id.StartsWith($prefix) })
        }
        '^GET (?<id>.+/sessionHosts/[^/]+)$' { $item = $mockEstate.SessionHosts[$Matches.id]; return @{ Status = $(if ($item) { 200 } else { 404 }); Body = $item } }
        '^PATCH (?<id>.+/sessionHosts/[^/]+)$' {
            $mockEstate.SessionHosts[$Matches.id].properties.allowNewSession = $body.properties.allowNewSession
            Add-MockChange 'PATCH' $path "allowNewSession=$($body.properties.allowNewSession)"
            return @{ Status = 200; Body = @{} }
        }
        '^DELETE (?<id>.+/sessionHosts/[^/]+)$' { return & $remove $mockEstate.SessionHosts $Matches.id }
        '^GET .+/hostPools/[^/]+$' { return @{ Status = 200; Body = ($pools | Where-Object { $_.id -eq $path }) } }
        # ARM: virtual machines
        '^GET .+/virtualMachines$' { return & $list $mockEstate.Vms.Values }
        '^GET (?<id>.+/virtualMachines/[^/]+)$' { $item = $mockEstate.Vms[$Matches.id]; return @{ Status = $(if ($item) { 200 } else { 404 }); Body = $item } }
        '^DELETE (?<id>.+/virtualMachines/[^/]+)$' { return & $remove $mockEstate.Vms $Matches.id }
        '^GET /subscriptions/[^/]+/resources$' { return & $list ($mockEstate.Vms.Values | Where-Object { $_.tags['RequestedFor'] -eq $quoted }) }
        # Graph
        '^POST /\$batch$' {
            $answers = foreach ($request in $body.requests) {
                $user = $mockEstate.Users[[Uri]::UnescapeDataString(($request.url -split '[/?]')[2])]
                @{ id = $request.id; status = $(if ($user) { 200 } else { 404 }); headers = @{}; body = $(if ($user) { $user } else { @{ error = @{ code = 'Request_ResourceNotFound' } } }) }
            }
            return @{ Status = 200; Body = @{ responses = @($answers) } }
        }
        '^POST /users/[^/]+/sendMail$' {
            $address = { param($Name) if ($body.message.PSObject.Properties[$Name]) { @($body.message.$Name | ForEach-Object { $_.emailAddress.address }) } }
            Save-MockMail $body.message.subject (& $address 'toRecipients') (& $address 'ccRecipients') $body.message.body.content
            return @{ Status = 202; Body = $null }
        }
        '^GET /users/(?<upn>[^/]+)$' { $user = $mockEstate.Users[$Matches.upn]; return @{ Status = $(if ($user) { 200 } else { 404 }); Body = $user } }
        '^DELETE /groups/[^/]+/members/(?<id>[^/]+)/\$ref$' {
            if (-not $mockEstate.Members.Remove($Matches.id)) { return @{ Status = 404; Body = $null } }
            Add-MockChange 'DELETE' $path
            return @{ Status = 204; Body = $null }
        }
        '^GET /devices$' { return & $list ($mockEstate.Devices.Values | Where-Object { $_.displayName -eq $quoted }) }
        '^DELETE /devices/(?<id>.+)$' { return & $remove $mockEstate.Devices $Matches.id }
        '^GET /deviceManagement/managedDevices$' { return & $list ($mockEstate.Managed.Values | Where-Object { $_.deviceName -eq $quoted }) }
        '^DELETE /deviceManagement/managedDevices/(?<id>.+)$' { return & $remove $mockEstate.Managed $Matches.id }
    }
    throw "The mock estate does not know this call, and it was not sent: $Method $Uri"
}

function Invoke-MockHttp {
    param([string]$Method, [string]$Uri, [hashtable]$Headers, [string]$JsonBody)
    if ($Headers.Authorization -ne 'Bearer mock-token') { throw 'The mock was called with a token it did not issue.' }
    $answer = if ($mockEstate.FailOn -and "$Method $([Uri]::UnescapeDataString($Uri))" -match $mockEstate.FailOn) {
        @{ Status = 403; Body = @{ error = @{ code = 'Forbidden'; message = 'Refused by -FailOn.' } } }
    }
    else { Get-MockResponse -Method $Method -Uri $Uri -JsonBody $JsonBody }
    # Through JSON and back, so the scripts see the same object shapes as live.
    $content = if ($null -ne $answer.Body) { $answer.Body | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30 } else { $null }
    return [pscustomobject]@{ StatusCode = $answer.Status; Headers = @{}; Body = $content }
}

function Invoke-MockServiceNow {
    param([string]$Method, [string]$Uri, $Headers, [string]$ContentType, $Body)
    Write-Verbose "ServiceNow (mock): $Method $Uri $ContentType $(@($Headers).Count) header set(s)"
    if ($Uri -notlike 'https://servicenow.example.test/*') { throw "The mock estate does not know this call, and it was not sent: $Method $Uri" }
    if ($mockEstate.FailOn -and "$Method $Uri" -match $mockEstate.FailOn) { throw 'HTTP 403: refused by -FailOn.' }
    if ($Uri -match '/oauth_token\.do$') { return [pscustomobject]@{ access_token = 'mock' } }
    $target = ($Uri -split '\?')[0] -replace '^.*/table/', ''
    if ($Method -eq 'Patch') {
        $change = $Body | ConvertFrom-Json
        $id = ($target -split '/')[-1]
        if ($mockEstate.Cis.Contains($id)) { $mockEstate.Cis[$id].install_status = [string]$change.install_status }
        else { $mockEstate.WorkNotes.Add([string]$change.work_notes) }
        Add-MockChange 'SERVICENOW' $target $Body
        return [pscustomobject]@{ result = $change }
    }
    $value = if ([Uri]::UnescapeDataString($Uri) -match 'sysparm_query=(name|number)=([^&]+)') { $Matches[2] } else { '' }
    $found = if ($target -eq 'sc_req_item') { @{ sys_id = "sys-$value"; number = $value } } else { $mockEstate.Cis.Values | Where-Object { $_.name -eq $value } }
    return [pscustomobject]@{ result = @($found | ForEach-Object { [pscustomobject]$_ }) }
}

function Get-MockToken { param([string]$Resource) Write-Verbose "Token for $Resource (mock)"; return 'mock-token' }
function Skip-MockSleep { param([int]$Seconds) Write-Verbose "Skipped a wait of $Seconds second(s)." }
function Block-MockAzureCli { throw "The mock must never run the Azure CLI: az $args" }

# PowerShell resolves an alias before a function or cmdlet, so these win over
# the real functions the scripts load. They live in this script's scope and
# are gone when it ends.
Set-Alias -Name Invoke-AvdHttp -Value Invoke-MockHttp -Scope Script
Set-Alias -Name Get-AvdAccessToken -Value Get-MockToken -Scope Script
Set-Alias -Name Invoke-RestMethod -Value Invoke-MockServiceNow -Scope Script
Set-Alias -Name Start-Sleep -Value Skip-MockSleep -Scope Script
Set-Alias -Name az -Value Block-MockAzureCli -Scope Script

# --- The daily runs -------------------------------------------------------------
$blocked = ''
for ($day = 1; $day -le $Days; $day++) {
    $mockEstate.Today = $StartDate.Date.AddDays($day - 1)
    $dayDirectory = Join-Path $OutputDirectory "day-$('{0:00}' -f $day)"
    $planPath = Join-Path $dayDirectory 'reclaim-plan.json'
    $noticePath = Join-Path $dayDirectory 'reclaim-notice.json'
    $decomPath = Join-Path $dayDirectory 'reclaim-decom.json'
    Write-Output "`n=== Day $day of ${Days}: $($mockEstate.Today.ToString('yyyy-MM-dd')), $Mode mode ==="

    & (Join-Path $scriptsRoot 'Get-AvdReclaimPlan.ps1') -SubscriptionId ($subscription -split '/')[-1] -SessionHostResourceGroupName 'rg-mock-hosts' `
        -PlatformResourceGroupName 'rg-mock-avd' -HostPoolName 'vdpool-mock' -AsOfDateOverride $mockEstate.Today.ToString('yyyy-MM-dd') -AllowDateOverride 'true' -PlanPath $planPath 3>$null
    & (Join-Path $scriptsRoot 'Invoke-AvdReclaimNotice.ps1') -PlanPath $planPath -ResultPath $noticePath -Mode $Mode `
        -SenderMailbox 'avd-notices@example.test' -EucMailbox 'euc-team@example.test' -SupportText 'Questions? Contact the service desk.' -Confirm:$false
    $decomArguments = @{
        PlanPath = $planPath; ResultPath = $decomPath; Mode = $Mode; DesktopAppGroupName = 'vdag-mock'; UserAccessMode = 'Direct'
        AccessGroupId = $accessGroupId; SelfDeallocateRoleId = $selfDeallocateRoleId; Confirm = $false
        # The pipeline passes every value every time, and an undefined variable
        # arrives as its literal $(NAME) macro. The mock does the same.
        ServiceNowEnabled = $(if ($ServiceNow -eq 'Off') { '$(AVD_RECLAIM_SERVICENOW_ENABLED)' } else { 'true' })
        ServiceNowInstanceUrl = $(if ($ServiceNow -eq 'On') { 'https://servicenow.example.test' } else { '$(SN_INSTANCE_URL)' })
        ServiceNowClientId = $(if ($ServiceNow -eq 'On') { 'mock' } else { '$(SN_CLIENT_ID)' })
        ServiceNowClientSecret = $(if ($ServiceNow -eq 'On') { 'mock' } else { '$(SN_CLIENT_SECRET)' })
        ServiceNowUserName = '$(SN_USERNAME)'; ServiceNowPassword = '$(SN_PASSWORD)'
        CmdbTable = '$(SN_CMDB_TABLE)'; CmdbRetiredField = '$(SN_CMDB_RETIRED_FIELD)'; CmdbRetiredValue = '$(SN_CMDB_RETIRED_VALUE)'
    }
    # Like the pipeline, the report still runs when this step stops.
    try { & (Join-Path $scriptsRoot 'Remove-AvdReclaimedSessionHost.ps1') @decomArguments }
    catch { $blocked = $_.Exception.Message; Write-Warning "The decommission step stopped: $blocked" }
    & (Join-Path $scriptsRoot 'Send-AvdReclaimReport.ps1') -PlanPath $planPath -NoticeResultPath $noticePath -DecomResultPath $decomPath -Workload 'mock' -Mode $Mode `
        -SenderMailbox 'avd-notices@example.test' -EucMailbox 'euc-team@example.test' -SummaryPath (Join-Path $dayDirectory 'reclaim-summary.md') -Confirm:$false | Out-Null

    if (Test-Path -LiteralPath $decomPath) {
        foreach ($result in @((Get-Content -LiteralPath $decomPath -Raw | ConvertFrom-Json).results)) {
            foreach ($step in @($result.steps)) { Write-Output ("      {0,-12} {1,-24} {2,-12} {3}" -f $result.vmName, $step.step, $step.outcome, $step.detail) }
        }
    }
}

$callsPath = Join-Path $OutputDirectory 'calls.csv'
$mockEstate.Changes | Export-Csv -LiteralPath $callsPath -NoTypeInformation -Encoding utf8
Write-Output "`n=== Finished ==="
Write-Output "Changes made to the mock estate: $($mockEstate.Changes.Count) (listed in $callsPath)"
Write-Output "Emails written: $($mockEstate.MailCount). VMs left: $($mockEstate.Vms.Count). Access group members left: $(@($mockEstate.Members | Sort-Object) -join ', ')"
Write-Output "Output: $OutputDirectory"
if ($blocked) { throw "The decommission step stopped, as it would in the pipeline: $blocked" }
