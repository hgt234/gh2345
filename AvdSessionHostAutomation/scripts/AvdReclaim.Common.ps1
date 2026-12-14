#Requires -Version 7.2

<#
.SYNOPSIS
    Shared functions for the idle-desktop reclaim pipeline.

.DESCRIPTION
    Dot-sourced by Get-AvdReclaimPlan.ps1, Invoke-AvdReclaimNotice.ps1,
    Remove-AvdReclaimedSessionHost.ps1, Set-AvdReclaimExemption.ps1, and
    Send-AvdReclaimReport.ps1. Not run on its own.

    All REST calls go through Invoke-RestMethod with a bearer token taken from
    'az account get-access-token', never through 'az rest'. On Windows agents az
    is az.cmd, and cmd.exe splits a URL at '&' and strips quotes from inline
    JSON. Taking only the token from az avoids both problems, and it also makes
    paging, Retry-After, and 404 handling testable through one function,
    Invoke-AvdHttp, that the tests mock.

    The reclaim state lives in VM tags, so the tag names below are a contract
    with technicians, documentation, and the exemption pipeline. See
    docs/RECLAIM-PROCESS.md.

.NOTES
    Tags - Update At Scope: https://learn.microsoft.com/rest/api/resources/tags/update-at-scope
    Graph JSON batching: https://learn.microsoft.com/graph/json-batching
    Graph throttling: https://learn.microsoft.com/graph/throttling
#>

Set-StrictMode -Version 3.0

$script:AvdReclaimTag = [ordered]@{
    TaggedOn       = 'ReclaimTaggedOn'
    ExpireOn       = 'ReclaimExpireOn'
    NotifiedOn     = 'ReclaimNotifiedOn'
    TagCount       = 'ReclaimTagCount'
    LastClearedOn  = 'ReclaimLastClearedOn'
    ExemptUntil    = 'ReclaimExemptUntil'
    ExemptReason   = 'ReclaimExemptReason'
    NotifiedUser   = 'ReclaimNotifiedUser'
    DecomStartedOn = 'ReclaimDecomStartedOn'
}
# Every tag that belongs to one flag. They are always removed together, so a
# notice from an earlier flag can never count for a later one.
$script:AvdReclaimFlagTag = @{
    ReclaimTaggedOn = ''; ReclaimExpireOn = ''; ReclaimNotifiedOn = ''; ReclaimNotifiedUser = ''; ReclaimDecomStartedOn = ''
}
# While this is true, Invoke-AvdRest refuses every request that could change
# something and Send-AvdReclaimMail refuses to send. The scripts set it in
# Report mode and with -WhatIf, so that a mistake elsewhere still cannot
# change anything.
$script:AvdReadOnly = $false
$script:AvdReclaimDateFormat = 'yyyy-MM-dd'
$script:AvdArmUrl = 'https://management.azure.com'
$script:AvdGraphUrl = 'https://graph.microsoft.com'
$script:AvdTokenCache = @{}
# Retry-After values above this are capped so one throttled call cannot stall
# a run for longer than an agent job allows.
$script:AvdMaxRetryAfterSeconds = 120

function ConvertFrom-AdoMacro {
    <#
    .SYNOPSIS
        Returns '' for an unresolved Azure DevOps $(NAME) macro, else the trimmed value.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { return '' }
    # Azure DevOps leaves an undefined $(VARIABLE_NAME) macro unchanged.
    if ($Value -match '^\$\([A-Za-z0-9_.-]+\)$') { return '' }
    return $Value.Trim()
}

function Get-TagValue {
    <#
    .SYNOPSIS
        Case-insensitive tag read that is safe under StrictMode.
    .DESCRIPTION
        Anyone who can tag a VM chooses this text, and it ends up in the
        pipeline log. Control characters and the ## that starts an Azure
        DevOps logging command are broken up, so a tag cannot set a pipeline
        variable such as the mode.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param($Resource, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Resource) { return '' }
    $tagsProperty = $Resource.PSObject.Properties['tags']
    if (-not $tagsProperty -or -not $tagsProperty.Value) { return '' }
    $tags = $tagsProperty.Value
    if ($tags -is [System.Collections.IDictionary]) {
        foreach ($key in $tags.Keys) {
            if ([string]$key -ieq $Name) { return ([string]$tags[$key] -replace '\p{C}', ' ' -replace '##', '# #') }
        }
        return ''
    }
    $tag = $tags.PSObject.Properties | Where-Object Name -IEQ $Name | Select-Object -First 1
    if ($tag) { return ([string]$tag.Value -replace '\p{C}', ' ' -replace '##', '# #') }
    return ''
}

function Get-ObjectProperty {
    <#
    .SYNOPSIS
        Reads a nested property path such as 'properties.lastHeartBeat', or $null, under StrictMode.
    #>
    [CmdletBinding()]
    param($InputObject, [Parameter(Mandatory)][string]$Path)
    $current = $InputObject
    foreach ($part in $Path -split '\.') {
        if ($null -eq $current) { return $null }
        if ($current -is [System.Collections.IDictionary]) {
            $current = if ($current.Contains($part)) { $current[$part] } else { $null }
            continue
        }
        $property = $current.PSObject.Properties[$part]
        $current = if ($property) { $property.Value } else { $null }
    }
    return $current
}

function ConvertTo-AvdReclaimDate {
    <#
    .SYNOPSIS
        Parses a yyyy-MM-dd tag value to a UTC date, or returns $null when it is absent or malformed.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $parsed = [datetime]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParseExact($Value.Trim(), $script:AvdReclaimDateFormat, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
        return [datetime]::SpecifyKind($parsed.Date, [DateTimeKind]::Utc)
    }
    return $null
}

function ConvertTo-AvdUtcDateTime {
    <#
    .SYNOPSIS
        Parses an ISO 8601 timestamp from ARM to UTC, or returns $null.
    #>
    [CmdletBinding()]
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        # A time without a zone is UTC in ARM, not the agent's local time.
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
        return $parsed.UtcDateTime
    }
    return $null
}

function Format-AvdReclaimDate {
    <#
    .SYNOPSIS
        Formats a date the way reclaim tags store it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Date)
    return $Date.ToString($script:AvdReclaimDateFormat, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-AvdSessionHostLeafName {
    <#
    .SYNOPSIS
        Returns the VM name part of a session host resource name ('pool/AVD001.contoso.com' -> 'AVD001').
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    return (($Name -split '/')[-1] -split '\.')[0]
}

function Invoke-AzCliJson {
    <#
    .SYNOPSIS
        Runs az and returns parsed JSON; throws with az's own error text on failure.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$ArgumentList)
    $raw = & az @ArgumentList --only-show-errors --output json 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI failed: az $($ArgumentList -join ' ')`n$($raw -join [Environment]::NewLine)"
    }
    $text = $raw -join [Environment]::NewLine
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text | ConvertFrom-Json -Depth 100
}

function Get-AvdAccessToken {
    <#
    .SYNOPSIS
        Returns a cached bearer token for ARM or Graph from the signed-in az identity.
    .DESCRIPTION
        Tokens are reused for 40 minutes; az issues tokens valid for at least
        60, the same margin Wait-AvdReadiness.ps1 uses.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Arm', 'Graph')][string]$Resource)
    $cached = $script:AvdTokenCache[$Resource]
    if ($cached -and [DateTime]::UtcNow -lt $cached.RefreshUtc) { return $cached.Token }
    $resourceUrl = if ($Resource -eq 'Arm') { $script:AvdArmUrl } else { $script:AvdGraphUrl }
    $result = Invoke-AzCliJson -ArgumentList @('account', 'get-access-token', '--resource', $resourceUrl)
    $token = [string]$result.accessToken
    if ([string]::IsNullOrWhiteSpace($token)) { throw "az returned no access token for $resourceUrl." }
    $script:AvdTokenCache[$Resource] = @{ Token = $token; RefreshUtc = [DateTime]::UtcNow.AddMinutes(40) }
    return $token
}

function Invoke-AvdHttp {
    <#
    .SYNOPSIS
        One HTTP call with no retry. Returns StatusCode, Headers, and Body. The tests mock this function.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][hashtable]$Headers,
        [string]$JsonBody
    )
    $statusCode = 0
    $responseHeaders = $null
    $parameters = @{
        Method = $Method
        Uri = $Uri
        Headers = $Headers
        SkipHttpErrorCheck = $true
        StatusCodeVariable = 'statusCode'
        ResponseHeadersVariable = 'responseHeaders'
    }
    if ($PSBoundParameters.ContainsKey('JsonBody')) {
        $parameters.Body = [Text.Encoding]::UTF8.GetBytes($JsonBody)
        $parameters.ContentType = 'application/json; charset=utf-8'
    }
    $body = Invoke-RestMethod @parameters
    return [pscustomobject]@{ StatusCode = [int]$statusCode; Headers = $responseHeaders; Body = $body }
}

function Get-AvdRetryDelay {
    <#
    .SYNOPSIS
        Seconds to wait before a retry: Retry-After when the service sent one, else exponential backoff.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param($Headers, [Parameter(Mandatory)][int]$Attempt)
    $retryAfter = $null
    if ($Headers -is [System.Collections.IDictionary]) {
        foreach ($key in $Headers.Keys) {
            if ([string]$key -ieq 'Retry-After') { $retryAfter = @($Headers[$key])[0] }
        }
    }
    elseif ($null -ne $Headers) {
        $property = $Headers.PSObject.Properties | Where-Object Name -IEQ 'Retry-After' | Select-Object -First 1
        if ($property) { $retryAfter = @($property.Value)[0] }
    }
    $seconds = 0
    if ($null -ne $retryAfter -and [int]::TryParse([string]$retryAfter, [ref]$seconds) -and $seconds -ge 0) {
        return [Math]::Min([Math]::Max($seconds, 1), $script:AvdMaxRetryAfterSeconds)
    }
    return [int][Math]::Min([Math]::Pow(2, $Attempt), 60)
}

function Get-AvdHttpErrorText {
    [CmdletBinding()]
    [OutputType([string])]
    param($Body)
    if ($null -eq $Body) { return '' }
    if ($Body -is [string]) { return $Body }
    $message = Get-ObjectProperty -InputObject $Body -Path 'error.message'
    $code = Get-ObjectProperty -InputObject $Body -Path 'error.code'
    if ($message -or $code) { return "$code $message".Trim() }
    return ($Body | ConvertTo-Json -Depth 10 -Compress)
}

function Invoke-AvdRest {
    <#
    .SYNOPSIS
        Calls ARM or Graph with a cached token, retrying 429 and 5xx responses with Retry-After.
    .DESCRIPTION
        Returns the response body for a 2xx response. With -AllowNotFound a 404
        returns $null instead of throwing; deletes use this so that a resource
        an earlier run already removed counts as done.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][ValidateSet('Arm', 'Graph')][string]$Resource,
        $Body,
        [hashtable]$Headers = @{},
        [switch]$AllowNotFound,
        [ValidateRange(1, 10)][int]$MaxAttempts = 5
    )
    # The Graph $batch POST only ever carries GET requests here.
    if ($script:AvdReadOnly -and $Method -ne 'GET' -and $Uri -ne "$script:AvdGraphUrl/v1.0/`$batch") {
        throw "Read-only run: refused to send $Method $Uri. Nothing was changed."
    }
    $jsonBody = $null
    if ($PSBoundParameters.ContainsKey('Body') -and $null -ne $Body) {
        $jsonBody = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 20 -Compress }
    }
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $requestHeaders = @{ Authorization = "Bearer $(Get-AvdAccessToken -Resource $Resource)" }
        foreach ($key in $Headers.Keys) { $requestHeaders[$key] = $Headers[$key] }
        $httpArguments = @{ Method = $Method; Uri = $Uri; Headers = $requestHeaders }
        if ($null -ne $jsonBody) { $httpArguments.JsonBody = $jsonBody }
        $response = Invoke-AvdHttp @httpArguments
        $status = [int]$response.StatusCode
        if ($status -ge 200 -and $status -lt 300) { return $response.Body }
        if ($status -eq 404 -and $AllowNotFound) { return $null }
        if ($status -eq 401 -and $attempt -eq 1) {
            # An expired cached token: drop it and try once more.
            $script:AvdTokenCache.Remove($Resource)
            continue
        }
        $retryable = $status -eq 429 -or $status -ge 500
        if (-not $retryable -or $attempt -eq $MaxAttempts) {
            throw "$Method $Uri returned HTTP ${status}: $(Get-AvdHttpErrorText -Body $response.Body)"
        }
        $delay = Get-AvdRetryDelay -Headers $response.Headers -Attempt $attempt
        Write-Verbose "$Method $Uri returned HTTP $status; retrying in $delay second(s) (attempt $attempt of $MaxAttempts)."
        Start-Sleep -Seconds $delay
    }
}

function Get-AvdPagedValue {
    <#
    .SYNOPSIS
        Returns every item of a paged ARM (nextLink) or Graph (@odata.nextLink) collection.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][ValidateSet('Arm', 'Graph')][string]$Resource,
        [hashtable]$Headers = @{},
        [ValidateRange(1, 10000)][int]$MaxPages = 1000
    )
    $items = [System.Collections.Generic.List[object]]::new()
    $next = $Uri
    $pages = 0
    while ($next) {
        if (++$pages -gt $MaxPages) { throw "Paging stopped after $MaxPages pages of $Uri." }
        $page = Invoke-AvdRest -Method GET -Uri $next -Resource $Resource -Headers $Headers
        # An answer without a value list is a fault, not an empty list. Taking
        # it as empty would make every desktop look unregistered.
        if ($null -eq $page -or -not $page.PSObject.Properties['value']) { throw "The answer to GET $next has no 'value' list." }
        foreach ($item in @(Get-ObjectProperty -InputObject $page -Path 'value')) {
            if ($null -ne $item) { $items.Add($item) }
        }
        $next = [string](Get-ObjectProperty -InputObject $page -Path 'nextLink')
        if (-not $next) { $next = [string](Get-ObjectProperty -InputObject $page -Path '@odata.nextLink') }
    }
    # Unrolled on purpose: callers pipe this into Where-Object, which must see
    # each item rather than one array. Wrap the call in @() for an array.
    return $items.ToArray()
}

function Invoke-GraphBatch {
    <#
    .SYNOPSIS
        Sends Graph requests through $batch, 20 per call, and returns a hashtable of id to response.
    .DESCRIPTION
        Each request is a hashtable with id, method, and url (relative to
        /v1.0). A request answered 429 or 5xx inside a batch is resent in a
        later batch after the longest Retry-After seen, up to MaxAttempts.
        Each returned response has status and body.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Request,
        [ValidateRange(1, 10)][int]$MaxAttempts = 5
    )
    $results = @{}
    $pending = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Request) { $pending.Add($item) }
    for ($attempt = 1; $pending.Count -gt 0; $attempt++) {
        $retry = [System.Collections.Generic.List[object]]::new()
        $wait = 0
        for ($offset = 0; $offset -lt $pending.Count; $offset += 20) {
            $chunk = @($pending.GetRange($offset, [Math]::Min(20, $pending.Count - $offset)))
            $body = @{ requests = @($chunk | ForEach-Object { @{ id = [string]$_.id; method = [string]$_.method; url = [string]$_.url } }) }
            $response = Invoke-AvdRest -Method POST -Uri "$script:AvdGraphUrl/v1.0/`$batch" -Resource Graph -Body $body
            foreach ($answer in @(Get-ObjectProperty -InputObject $response -Path 'responses')) {
                $id = [string]$answer.id
                $status = [int]$answer.status
                if (($status -eq 429 -or $status -ge 500) -and $attempt -lt $MaxAttempts) {
                    $retry.Add(($chunk | Where-Object { [string]$_.id -eq $id } | Select-Object -First 1))
                    $wait = [Math]::Max($wait, (Get-AvdRetryDelay -Headers (Get-ObjectProperty -InputObject $answer -Path 'headers') -Attempt $attempt))
                    continue
                }
                $results[$id] = [pscustomobject]@{ status = $status; body = (Get-ObjectProperty -InputObject $answer -Path 'body') }
            }
        }
        $pending = $retry
        if ($pending.Count -gt 0) {
            Write-Verbose "Graph throttled $($pending.Count) batched request(s); retrying in $wait second(s)."
            Start-Sleep -Seconds $wait
        }
    }
    return $results
}

function Set-AvdResourceTag {
    <#
    .SYNOPSIS
        Merges tags into, or deletes tag names from, one Azure resource without touching its other tags.
    .DESCRIPTION
        Uses Tags - Update At Scope. Merge adds or overwrites the given names.
        Delete removes the given names. The values passed with Delete are
        read from the live resource first, because the Delete operation only
        removes a tag whose name and value both match.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][ValidateSet('Merge', 'Delete')][string]$Operation,
        [Parameter(Mandatory)][hashtable]$Tags
    )
    if ($Tags.Count -eq 0) { return }
    $uri = "$script:AvdArmUrl$ResourceId/providers/Microsoft.Resources/tags/default?api-version=2021-04-01"
    $payloadTags = @{}
    if ($Operation -eq 'Delete') {
        $current = Invoke-AvdRest -Method GET -Uri $uri -Resource Arm -AllowNotFound
        $currentTags = Get-ObjectProperty -InputObject $current -Path 'properties.tags'
        foreach ($name in $Tags.Keys) {
            if (-not $currentTags) { break }
            # Tag names are case-insensitive in ARM; send the live spelling
            # and value so the Delete matches.
            $live = $currentTags.PSObject.Properties | Where-Object Name -IEQ $name | Select-Object -First 1
            if ($live) { $payloadTags[$live.Name] = [string]$live.Value }
        }
        if ($payloadTags.Count -eq 0) { return }
    }
    else {
        foreach ($name in $Tags.Keys) { $payloadTags[$name] = [string]$Tags[$name] }
    }
    if (-not $PSCmdlet.ShouldProcess($ResourceId, "$Operation tags $((@($payloadTags.Keys) | Sort-Object) -join ', ')")) { return }
    [void](Invoke-AvdRest -Method PATCH -Uri $uri -Resource Arm -Body @{ operation = $Operation; properties = @{ tags = $payloadTags } })
}

function Get-AvdReclaimDecision {
    <#
    .SYNOPSIS
        Decides what the reclaim run does with one VM. Pure: no I/O.
    .DESCRIPTION
        Returns an object whose Action is one of:
          Skip          not eligible (Reason says why)
          None          nothing to do today
          Flag          idle for IdleDays: tag it and send the notice
          Clear         used since it was flagged: remove the flag
          RetryNotify   flagged but the notice was never sent successfully
          Decommission  notified, the notice period has passed, still unused
        ClearExemption is set when an exemption has run out, so the caller
        removes those tags whatever the Action is.
        Review is set on a Skip that a person should look at.

        When something does not add up, the answer is never Decommission. It
        needs, all at once: a registered host with a readable heartbeat (or
        the marker of a decommission that had already started), no use since
        the flag, a full idle period, and a notice that was sent after the
        flag, to the user who has the desktop now, a full notice period ago.
    .PARAMETER Vm
        VM object from the Compute list API (name, id, tags, properties.timeCreated).
    .PARAMETER SessionHost
        Matching session host from the host pool, or $null when none is registered.
    .PARAMETER RegistrationCount
        How many session hosts claim this VM. More than one is a Skip, because
        the stale one would make a used desktop look idle.
    .PARAMETER Today
        The run date (UTC). Passed in so the result does not depend on the clock.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Vm,
        [AllowNull()]$SessionHost,
        [int]$RegistrationCount = 1,
        [Parameter(Mandatory)][datetime]$Today,
        [Parameter(Mandatory)][ValidateRange(1, 365)][int]$IdleDays,
        [Parameter(Mandatory)][ValidateRange(1, 90)][int]$NoticeDays,
        [Parameter(Mandatory)][ValidateRange(1, 100)][int]$CamperThreshold
    )
    $todayUtc = [datetime]::SpecifyKind($Today.Date, [DateTimeKind]::Utc)
    $tag = $script:AvdReclaimTag
    $countText = Get-TagValue -Resource $Vm -Name $tag.TagCount
    $tagCount = 0
    if (-not [int]::TryParse($countText, [ref]$tagCount) -or $tagCount -lt 0) { $tagCount = 0 }

    $assignedUser = [string](Get-ObjectProperty -InputObject $SessionHost -Path 'properties.assignedUser')
    if (-not $assignedUser) { $assignedUser = Get-TagValue -Resource $Vm -Name 'RequestedFor' }

    $decision = [ordered]@{
        VmName = [string]$Vm.name
        VmId = [string]$Vm.id
        Ritm = Get-TagValue -Resource $Vm -Name 'RITM'
        AssignedUser = $assignedUser.ToLowerInvariant()
        SessionHostId = [string](Get-ObjectProperty -InputObject $SessionHost -Path 'id')
        Action = 'None'
        Reason = ''
        LastActivityUtc = $null
        IdleDays = $null
        TagCount = $tagCount
        TaggedOn = Get-TagValue -Resource $Vm -Name $tag.TaggedOn
        NotifiedOn = Get-TagValue -Resource $Vm -Name $tag.NotifiedOn
        ExpireOn = Get-TagValue -Resource $Vm -Name $tag.ExpireOn
        NotifiedUser = Get-TagValue -Resource $Vm -Name $tag.NotifiedUser
        DecomStartedOn = Get-TagValue -Resource $Vm -Name $tag.DecomStartedOn
        ExemptUntil = Get-TagValue -Resource $Vm -Name $tag.ExemptUntil
        Escalate = $false
        ClearExemption = $false
        Review = $false
    }
    $result = {
        param([string]$Action, [string]$Reason)
        $decision.Action = $Action
        $decision.Reason = $Reason
        return [pscustomobject]$decision
    }

    if ((Get-TagValue -Resource $Vm -Name 'ManagedBy') -cne 'AvdProduction') {
        return & $result 'Skip' 'Not built by this automation (no ManagedBy=AvdProduction tag).'
    }

    $review = {
        param([string]$Reason)
        $decision.Review = $true
        return & $result 'Skip' $Reason
    }
    $flagged = [bool]$decision.TaggedOn

    if ($decision.ExemptUntil) {
        $exemptUntil = ConvertTo-AvdReclaimDate -Value $decision.ExemptUntil
        if (-not $exemptUntil) {
            # Somebody meant to protect this desktop, so it stays protected.
            return & $review "ReclaimExemptUntil '$($decision.ExemptUntil)' is not a yyyy-MM-dd date. The desktop is treated as exempt; correct or remove the tag."
        }
        if ($exemptUntil -ge $todayUtc) {
            return & $result 'Skip' "Exempt until $($decision.ExemptUntil)."
        }
        $decision.ClearExemption = $true
        if ($flagged) {
            # The flag and its notice are from before or during the exemption.
            return & $result 'Clear' 'An exemption has just ended; idle tracking starts again with a new notice.'
        }
    }
    if ($RegistrationCount -gt 1) {
        return & $review "$RegistrationCount session hosts are registered for this VM. Remove the stale one; until then its use cannot be judged."
    }

    $taggedOn = ConvertTo-AvdReclaimDate -Value $decision.TaggedOn
    $notifiedOn = ConvertTo-AvdReclaimDate -Value $decision.NotifiedOn
    $expireOn = ConvertTo-AvdReclaimDate -Value $decision.ExpireOn

    $sessions = 0
    [void][int]::TryParse([string](Get-ObjectProperty -InputObject $SessionHost -Path 'properties.sessions'), [ref]$sessions)
    $heartbeat = ConvertTo-AvdUtcDateTime -Value (Get-ObjectProperty -InputObject $SessionHost -Path 'properties.lastHeartBeat')
    # 0001-01-01 is how a .NET service writes "no value".
    if ($heartbeat -and $heartbeat.Year -lt 2000) { $heartbeat = $null }
    $created = ConvertTo-AvdUtcDateTime -Value (Get-ObjectProperty -InputObject $Vm -Path 'properties.timeCreated')
    # The later of the two: a rebuilt VM can still have an old registration.
    $lastActivity = if ($sessions -gt 0) { [DateTime]::UtcNow }
        elseif ($heartbeat -and $created -and $created -gt $heartbeat) { $created }
        elseif ($heartbeat) { $heartbeat }
        else { $created }
    if ($lastActivity) {
        $decision.LastActivityUtc = $lastActivity.ToString('o')
        $decision.IdleDays = [int][Math]::Floor(($todayUtc - $lastActivity.Date).TotalDays)
    }

    if ($flagged) {
        # A hand-edited or corrupt flag fails safe: clear it, never delete.
        if (-not $taggedOn) { return & $result 'Clear' "ReclaimTaggedOn '$($decision.TaggedOn)' is not a yyyy-MM-dd date." }
        if ($taggedOn -gt $todayUtc) { return & $result 'Clear' "ReclaimTaggedOn '$($decision.TaggedOn)' is in the future." }
        if ($sessions -gt 0 -or ($lastActivity -and $lastActivity -ge $taggedOn)) {
            return & $result 'Clear' 'Used since it was flagged.'
        }
    }

    # The user always gets the full notice period after the email, even if
    # ReclaimExpireOn was edited to an earlier date by hand. A notice from
    # before the flag belongs to an earlier flag and does not count.
    $notified = $flagged -and $notifiedOn -and $notifiedOn -ge $taggedOn
    $due = $null
    if ($notified) {
        $due = $notifiedOn.AddDays($NoticeDays)
        if ($expireOn -and $expireOn -gt $due) { $due = $expireOn }
    }

    if (-not $SessionHost) {
        # A missing registration usually means something else is wrong: the
        # wrong pool name, another workload's VM in this resource group, or a
        # registration removed by hand. Only the marker that the decommission
        # writes just before it removes the registration shows that this
        # desktop was already on its way out.
        if ($due -and $todayUtc -gt $due -and $decision.DecomStartedOn) {
            return & $result 'Decommission' "Finishing the decommission started on $($decision.DecomStartedOn) (session host already removed)."
        }
        $reason = 'No session host is registered for this VM in this host pool.'
        if ($flagged) { return & $review "$reason It is flagged, but its use cannot be judged." }
        return & $result 'Skip' $reason
    }
    if (-not $heartbeat) {
        return & $review 'AVD reports no last heartbeat for this desktop, so its use cannot be judged.'
    }

    if ($flagged) {
        if ($decision.IdleDays -lt $IdleDays) {
            return & $result 'Clear' "Used $($decision.IdleDays) day(s) ago, which is within the idle period of $IdleDays days."
        }
        if (-not $notified) {
            return & $result 'RetryNotify' 'Flagged, but no notice has been sent for this flag yet.'
        }
        $currentUser = if ($decision.AssignedUser) { $decision.AssignedUser } else { 'none' }
        if ($decision.NotifiedUser -ine $currentUser) {
            return & $result 'RetryNotify' "The notice went to '$($decision.NotifiedUser)', but the desktop now belongs to '$currentUser'."
        }
        if ($todayUtc -gt $due) {
            return & $result 'Decommission' "Not used since $(Format-AvdReclaimDate -Date $lastActivity); notice sent $($decision.NotifiedOn); expired $(Format-AvdReclaimDate -Date $due)."
        }
        return & $result 'None' "Flagged; decommission after $(Format-AvdReclaimDate -Date $due)."
    }

    if ($decision.IdleDays -ge $IdleDays) {
        $decision.Escalate = ($tagCount + 1) -ge $CamperThreshold
        return & $result 'Flag' "Not used for $($decision.IdleDays) day(s)."
    }
    return & $result 'None' "Last used $($decision.IdleDays) day(s) ago."
}

function Format-AvdReclaimMail {
    <#
    .SYNOPSIS
        Fills an HTML template's {{Name}} placeholders with HTML-encoded values.
    .DESCRIPTION
        Throws when the template has a placeholder with no value, so a typo in
        a template cannot send a half-filled email.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$TemplatePath,
        [Parameter(Mandatory)][hashtable]$Values
    )
    $html = Get-Content -LiteralPath $TemplatePath -Raw -Encoding utf8
    foreach ($key in $Values.Keys) {
        $encoded = [System.Net.WebUtility]::HtmlEncode([string]$Values[$key])
        $html = $html.Replace("{{$key}}", $encoded)
    }
    $left = [regex]::Matches($html, '\{\{([A-Za-z0-9]+)\}\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    if ($left) { throw "Template '$TemplatePath' has no value for: $($left -join ', ')." }
    return $html
}

function Get-AvdMailSubject {
    <#
    .SYNOPSIS
        Reads the subject from the template's <title> element.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Html)
    $match = [regex]::Match($Html, '(?is)<title>(.*?)</title>')
    if (-not $match.Success) { throw 'The email template has no <title>, which supplies the subject.' }
    return [System.Net.WebUtility]::HtmlDecode($match.Groups[1].Value.Trim())
}

function Send-AvdReclaimMail {
    <#
    .SYNOPSIS
        Sends one HTML email through Graph sendMail or an SMTP relay. Throws on failure.
    .DESCRIPTION
        Graph: POST /users/{sender}/sendMail as the pipeline's identity, which
        needs the Mail.Send application permission, limited to the sender
        mailbox with Exchange Online RBAC for Applications.
        Smtp: System.Net.Mail.SmtpClient. Microsoft marks it "not recommended
        for new development" (DE0005) because it lacks modern protocols, but
        it is not obsolete and remains the in-box option on PowerShell 7;
        Send-MailMessage is obsolete. It is the fallback for an internal relay
        only.
    .NOTES
        https://learn.microsoft.com/graph/api/user-sendmail
        https://learn.microsoft.com/exchange/permissions-exo/application-rbac
        https://learn.microsoft.com/dotnet/api/system.net.mail.smtpclient
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'SmtpPassword', Justification = 'The value arrives from Key Vault through a protected pipeline variable; a SecureString parameter adds no protection in a non-interactive step.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '', Justification = 'SMTP relay credentials arrive as plain pipeline variables from Key Vault; see SmtpPassword.')]
    param(
        [Parameter(Mandatory)][ValidateSet('Graph', 'Smtp')][string]$Mode,
        [Parameter(Mandatory)][string]$From,
        [Parameter(Mandatory)][string[]]$To,
        [string[]]$Cc = @(),
        [string[]]$Bcc = @(),
        [Parameter(Mandatory)][string]$Subject,
        [Parameter(Mandatory)][string]$HtmlBody,
        [string]$SmtpServer,
        [ValidateRange(1, 65535)][int]$SmtpPort = 25,
        [switch]$SmtpUseSsl,
        [string]$SmtpUserName,
        [string]$SmtpPassword
    )
    $to = @($To | Where-Object { $_ } | Sort-Object -Unique)
    $cc = @($Cc | Where-Object { $_ -and $_ -notin $to } | Sort-Object -Unique)
    $bcc = @($Bcc | Where-Object { $_ -and $_ -notin $to -and $_ -notin $cc } | Sort-Object -Unique)
    if ($to.Count -eq 0) { throw "No recipient for '$Subject'." }
    if (-not $PSCmdlet.ShouldProcess(($to -join '; '), "Send '$Subject'")) { return }
    if ($script:AvdReadOnly) { throw "Read-only run: refused to send '$Subject'." }

    if ($Mode -eq 'Graph') {
        $recipients = { param($list) , @($list | ForEach-Object { @{ emailAddress = @{ address = $_ } } }) }
        $message = @{
            subject = $Subject
            body = @{ contentType = 'HTML'; content = $HtmlBody }
            toRecipients = & $recipients $to
        }
        if ($cc.Count) { $message.ccRecipients = & $recipients $cc }
        if ($bcc.Count) { $message.bccRecipients = & $recipients $bcc }
        $senderPath = [Uri]::EscapeDataString($From)
        [void](Invoke-AvdRest -Method POST -Uri "$script:AvdGraphUrl/v1.0/users/$senderPath/sendMail" -Resource Graph -Body @{ message = $message; saveToSentItems = $true })
        return
    }

    if ([string]::IsNullOrWhiteSpace($SmtpServer)) { throw 'Smtp mail mode needs an SMTP server.' }
    $mail = [System.Net.Mail.MailMessage]::new()
    $client = [System.Net.Mail.SmtpClient]::new($SmtpServer, $SmtpPort)
    try {
        $mail.From = [System.Net.Mail.MailAddress]::new($From)
        foreach ($address in $to) { $mail.To.Add($address) }
        foreach ($address in $cc) { $mail.CC.Add($address) }
        foreach ($address in $bcc) { $mail.Bcc.Add($address) }
        $mail.Subject = $Subject
        $mail.Body = $HtmlBody
        $mail.IsBodyHtml = $true
        $mail.BodyEncoding = [Text.Encoding]::UTF8
        $client.EnableSsl = [bool]$SmtpUseSsl
        if ($SmtpUserName) {
            $client.Credentials = [System.Net.NetworkCredential]::new($SmtpUserName, $SmtpPassword)
        }
        Send-AvdSmtpMessage -Client $client -Message $mail
    }
    finally {
        $mail.Dispose()
        $client.Dispose()
    }
}

function Send-AvdSmtpMessage {
    <#
    .SYNOPSIS
        Thin wrapper over SmtpClient.Send so tests can mock the network call.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory)][System.Net.Mail.SmtpClient]$Client,
        [Parameter(Mandatory)][System.Net.Mail.MailMessage]$Message
    )
    if ($PSCmdlet.ShouldProcess($Client.Host, 'Send SMTP message')) { $Client.Send($Message) }
}

function Get-ServiceNowHeader {
    <#
    .SYNOPSIS
        Returns request headers for the ServiceNow Table API (OAuth client credentials or Basic).
    .DESCRIPTION
        Same credential rules as Update-ServiceNowRitm.ps1: OAuth when a client
        ID and secret are given, else Basic with an integration account.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'Password', Justification = 'Values arrive from a protected Azure DevOps secret variable.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '', Justification = 'Basic auth is the documented fallback for the ServiceNow integration account.')]
    param(
        [Parameter(Mandatory)][string]$InstanceUrl,
        [string]$ClientId,
        [string]$ClientSecret,
        [string]$UserName,
        [string]$Password
    )
    $ClientId = ConvertFrom-AdoMacro $ClientId
    $ClientSecret = ConvertFrom-AdoMacro $ClientSecret
    $UserName = ConvertFrom-AdoMacro $UserName
    $Password = ConvertFrom-AdoMacro $Password
    $headers = @{ Accept = 'application/json' }
    if ($ClientId -and $ClientSecret) {
        $token = Invoke-RestMethod -Method Post -Uri "$($InstanceUrl.TrimEnd('/'))/oauth_token.do" -ContentType 'application/x-www-form-urlencoded' -Body @{
            grant_type = 'client_credentials'
            client_id = $ClientId
            client_secret = $ClientSecret
        }
        $headers.Authorization = "Bearer $($token.access_token)"
        return $headers
    }
    if ($UserName -and $Password) {
        $pair = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${UserName}:$Password"))
        $headers.Authorization = "Basic $pair"
        return $headers
    }
    throw 'Provide either ServiceNow OAuth client credentials or a basic-auth integration account.'
}
