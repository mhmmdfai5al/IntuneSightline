Set-StrictMode -Version Latest

$ToolId      = 'change-history'
$ToolVersion = '1.4.1'

function Get-SightlineRoleGroupMap {
    <#
        Maps a security group id to the Intune role names assigned through it.

        Intune role assignments target security GROUPS, not users - the members
        collection is documented as "the list of role member security group
        Entra IDs". Keying this on user ids silently matched nothing.

        The role name comes from the expanded roleDefinition; the assignment's
        own displayName is the assignment ("Houston administrators"), not the
        role ("Help Desk Operator").
    #>
    [CmdletBinding()]
    param()

    $map = @{}

    try {
        $result = Get-SightlineGraphCollection `
            -Uri 'https://graph.microsoft.com/beta/deviceManagement/roleAssignments?$expand=roleDefinition'
    }
    catch {
        return [pscustomobject]@{ Map = $map; Count = 0; Complete = $false; Failure = $_.Exception.Message }
    }

    foreach ($assignment in $result.Items) {
        $names = $assignment.PSObject.Properties.Name

        $roleName = '(unnamed role)'
        if ($names -contains 'roleDefinition' -and $assignment.roleDefinition -and
            ($assignment.roleDefinition.PSObject.Properties.Name -contains 'displayName')) {
            $roleName = [string]$assignment.roleDefinition.displayName
        }
        elseif ($names -contains 'displayName') {
            $roleName = [string]$assignment.displayName
        }

        if ($names -contains 'members') {
            foreach ($groupId in @($assignment.members)) {
                $key = [string]$groupId
                if (-not $map.ContainsKey($key)) { $map[$key] = @() }
                if ($map[$key] -notcontains $roleName) { $map[$key] += $roleName }
            }
        }
    }

    return [pscustomobject]@{
        Map      = $map
        Count    = $map.Count
        Complete = $result.Complete
        Failure  = $result.Failure
    }
}

function Get-SightlineActorRoles {
    <#
        Resolves one actor's roles by walking their group memberships and
        intersecting with the role-group map. One request per actor, so the
        caller caps how many actors are worth resolving.
    #>
    param(
        [Parameter(Mandatory)] [string] $UserId,
        [Parameter(Mandatory)] [hashtable] $RoleGroupMap
    )

    $groups = Get-SightlineGraphCollection `
        -Uri "https://graph.microsoft.com/v1.0/users/$UserId/transitiveMemberOf/microsoft.graph.group?`$select=id"

    # A membership read that failed must not look like "holds no role" -
    # that is a confident wrong answer about someone's access.
    if (-not $groups.Complete) {
        return [pscustomobject]@{ Roles = @(); Failure = $groups.Failure }
    }

    $roles = @()
    foreach ($group in $groups.Items) {
        $id = [string]$group.id
        if ($RoleGroupMap.ContainsKey($id)) {
            foreach ($role in $RoleGroupMap[$id]) {
                if ($roles -notcontains $role) { $roles += $role }
            }
        }
    }

    return [pscustomobject]@{ Roles = @($roles); Failure = $null }
}

function Get-SightlineActivityTypes {
    <#
        The valid activity vocabulary, assembled from the two helper functions
        Intune exposes. Activity types are scoped to a category, and each one
        keeps its category so a device activity can be told from a policy one.
    #>
    [CmdletBinding()]
    param()

    $base = 'https://graph.microsoft.com/beta/deviceManagement/auditEvents'
    $all  = [System.Collections.Generic.List[object]]::new()

    try {
        $categories = Invoke-SightlineGraphRequest -Uri "$base/getAuditCategories"
    }
    catch {
        return [pscustomobject]@{ Types = @(); Complete = $false; Failure = $_.Exception.Message }
    }

    foreach ($category in @($categories.value)) {
        try {
            $types = Invoke-SightlineGraphRequest -Uri "$base/getAuditActivityTypes(category='$category')"
            foreach ($type in @($types.value)) {
                if ($type) { $all.Add([pscustomobject]@{ Type = [string]$type; Category = [string]$category }) }
            }
        }
        catch { continue }
    }

    return [pscustomobject]@{ Types = @($all); Complete = $true; Failure = $null }
}

function Resolve-SightlineActivityType {
    <#
        Validates an activity type against Intune's own vocabulary, limited to
        the categories that apply. An exact string is required: a near miss
        returns nothing rather than an error, which reads as "no changes".
    #>
    param(
        [Parameter(Mandatory)] [string] $Value,
        [Parameter(Mandatory)] [ValidateSet('Device', 'Policy')] [string] $Kind,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[string]] $Warnings
    )

    $vocab = Get-SightlineActivityTypes
    if (-not $vocab.Complete -or $vocab.Types.Count -eq 0) {
        $Warnings.Add("The $($Kind.ToLower()) activity type could not be checked against Intune, so it was used as typed. A wrong value returns nothing rather than an error.")
        return $Value
    }

    $pool = @(if ($Kind -eq 'Device') {
        $vocab.Types | Where-Object { $_.Category -eq 'Device' }
    } else {
        $vocab.Types | Where-Object { $_.Category -ne 'Device' }
    }) | Select-Object -ExpandProperty Type -Unique

    $exact = @($pool | Where-Object { $_ -eq $Value })
    if ($exact.Count -gt 0) { return $exact[0] }

    $near = @($pool | Where-Object { $_ -like "*$Value*" } | Select-Object -First 12)
    $hint = if ($near.Count -gt 0) { " Did you mean: $($near -join '; ')" }
            else { " Valid values include: $(@($pool | Select-Object -First 12) -join '; ')" }
    throw "'$Value' is not a $($Kind.ToLower()) activity type Intune recognises.$hint"
}

function Resolve-SightlineUpn {
    <#
        Confirms the account exists before scanning audit events.

        Without this, a typo and "this person changed nothing" both return an
        empty sheet and look identical. Cheap to check, and it fails fast
        rather than after a long collection.
    #>
    param([Parameter(Mandatory)] [string] $Upn)

    $escaped = $Upn.Replace("'", "''")
    $uri = "https://graph.microsoft.com/v1.0/users?`$filter=userPrincipalName eq '$escaped'&`$select=id,userPrincipalName,displayName"

    try {
        $result = Invoke-SightlineGraphRequest -Uri $uri
    }
    catch {
        throw "Could not look up '$Upn': $($_.Exception.Message)"
    }

    $found = @($result.value)
    if ($found.Count -eq 0) {
        throw "No account found with the principal name '$Upn'. Check the spelling - audit events record the principal name, not the display name."
    }

    return $found[0]
}

function ConvertTo-TimelineHtmlText {
    # Everything from the tenant is untrusted text: a device or policy named
    # with a tag would otherwise become markup in the report.
    param([AllowNull()] $Value)

    if ($null -eq $Value) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Find-SightlineTimelineDevice {
    <#
        Resolves one enrolled device by name, then by serial. Both are exact.

        A lookup that fails is an error, not "not found": treating a 403 as a
        missing device would quietly switch to name matching and produce a
        confident timeline from the wrong evidence.
    #>
    param([Parameter(Mandatory)] [string] $Query)

    $base    = 'https://graph.microsoft.com/beta/deviceManagement'
    $escaped = $Query.Replace("'", "''")
    $select  = 'id,deviceName,serialNumber,operatingSystem,userPrincipalName,model'

    foreach ($field in @('deviceName', 'serialNumber')) {
        try {
            $result = Invoke-SightlineGraphRequest `
                -Uri "$base/managedDevices?`$filter=$field eq '$escaped'&`$select=$select"
        }
        catch {
            throw "Could not look up the device : $(Get-SightlineErrorSummary -ErrorRecord $_)"
        }

        $hits = @($result.value)
        if ($hits.Count -gt 1) {
            $list = (@($hits | ForEach-Object { "$($_.deviceName) [$($_.serialNumber)]" }) -join '; ')
            throw "'$Query' matched $($hits.Count) devices: $list. Run again with a serial number."
        }
        if ($hits.Count -eq 1) { return $hits[0] }
    }

    return $null
}

function Test-SightlineHighImpact {
    # Actions that remove data, management or the device itself, or expose a
    # credential. These are what an investigation looks for first.
    param([string] $Text)

    $patterns = 'wipe|retire|delete|factoryReset|removeCompanyData|cleanWindowsDevice|' +
                'automaticRedeployment|fresh ?start|autopilot ?reset|deprovision|disable|' +
                'getFileVaultKey|recoverPasscode|resetPasscode'
    return [bool]($Text -match $patterns)
}

function New-SightlineTimelineHtml {
    param(
        [Parameter(Mandatory)] [string] $Title,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Facts,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Rows,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $ByActor,
        [Parameter(Mandatory)] $Provenance,
        [string] $Theme = 'light'
    )

    $e = { param($v) ConvertTo-TimelineHtmlText $v }

    $css = @'
:root{
  color-scheme:light dark;
  --ground:#f3f2f1; --surface:#fff; --ink:#201f1e; --muted:#605e5c; --line:#edebe9;
  --run:#0078d4; --bad:#a4262c; --bad-bg:#fdf3f4; --warn-bg:#fff4ce;
  --lift:0 1.6px 3.6px rgba(0,0,0,.13),0 .3px .9px rgba(0,0,0,.11);
  --mono:ui-monospace,"Cascadia Mono","SF Mono",Consolas,monospace
}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]){
  --ground:#1b1a19; --surface:#292827; --ink:#faf9f8; --muted:#a19f9d; --line:#323130;
  --run:#4cc2ff; --bad:#f1707b; --bad-bg:#3b2325; --warn-bg:#3b3223; --lift:none
}}
:root[data-theme="dark"]{
  --ground:#1b1a19; --surface:#292827; --ink:#faf9f8; --muted:#a19f9d; --line:#323130;
  --run:#4cc2ff; --bad:#f1707b; --bad-bg:#3b2325; --warn-bg:#3b3223; --lift:none
}
*{box-sizing:border-box}
body{margin:0;background:var(--ground);color:var(--ink);font:14px/1.5 "Segoe UI",ui-sans-serif,system-ui,sans-serif}
main{max-width:1020px;margin:0 auto;padding:24px}
h1{font-size:19px;font-weight:600;margin:0 0 2px}
h2{font-size:15px;font-weight:600;margin:0 0 8px}
.sub{color:var(--muted);font-size:13px;margin:0 0 14px}
.topbar{display:flex;justify-content:flex-end;margin:0 0 6px}
.topbar button{background:none;border:none;color:var(--run);font:inherit;font-size:11.5px;cursor:pointer}
section{background:var(--surface);border-radius:2px;padding:16px 18px;margin-bottom:16px;box-shadow:var(--lift);overflow-x:auto}
:root[data-theme="dark"] section{border:1px solid var(--line)}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]) section{border:1px solid var(--line)}}
.facts{display:flex;flex-wrap:wrap;gap:6px 18px;margin:0 0 16px;font-size:13px}
.facts .k{color:var(--muted);margin-right:6px}
table{border-collapse:collapse;width:100%;font-size:13px}
th{text-align:left;font-weight:600;color:var(--muted);font-size:12px;border-bottom:1px solid var(--line);padding:6px 8px}
td{border-bottom:1px solid var(--line);padding:6px 8px;vertical-align:top}
td.when{white-space:nowrap;font-family:var(--mono);font-size:12px}
tr.day td{background:var(--ground);font-weight:600;font-size:12px}
tr.high td{background:var(--bad-bg)}
.flag{color:var(--bad);font-weight:600;font-size:11px;margin-left:6px}
.src{color:var(--muted);font-size:12px}
.empty{color:var(--muted)}
ul.notes{margin:0;padding-left:18px}
ul.notes li{margin:2px 0}
.cov td.bad{color:var(--bad)}
'@

    $script = @'
var b=document.getElementById("theme-toggle");
if(b){b.addEventListener("click",function(){var r=document.documentElement;
r.setAttribute("data-theme",r.getAttribute("data-theme")==="dark"?"light":"dark");});}
'@

    $h = [System.Text.StringBuilder]::new()
    [void]$h.Append('<!DOCTYPE html><html lang="en" data-theme="' + $Theme + '"><head><meta charset="utf-8">')
    [void]$h.Append('<meta name="viewport" content="width=device-width, initial-scale=1">')
    [void]$h.Append('<title>' + (& $e $Title) + '</title><style>' + $css + '</style></head><body><main>')
    [void]$h.Append('<div class="topbar"><button type="button" id="theme-toggle">Switch theme</button></div>')
    [void]$h.Append('<h1>' + (& $e $Title) + '</h1>')
    $sub = @()
    if ($Provenance.Tenant)      { $sub += (& $e $Provenance.Tenant) }
    if ($Provenance.GeneratedAt) { $sub += 'generated ' + (& $e $Provenance.GeneratedAt) }
    if ($Provenance.CollectedBy) { $sub += 'by ' + (& $e $Provenance.CollectedBy) }
    [void]$h.Append('<p class="sub">' + ($sub -join ' &middot; ') + '</p>')

    [void]$h.Append('<div class="facts">')
    foreach ($fact in $Facts) {
        [void]$h.Append('<span><span class="k">' + (& $e $fact.k) + '</span>' + (& $e $fact.v) + '</span>')
    }
    [void]$h.Append('</div>')

    [void]$h.Append('<section><h2>Who acted on this device</h2>')
    if ($ByActor.Count -eq 0) {
        [void]$h.Append('<p class="empty">Nobody, in this window.</p>')
    } else {
        [void]$h.Append('<table><tr><th>Who</th><th>Events</th><th>High impact</th><th>Current role</th><th>First</th><th>Last</th></tr>')
        foreach ($a in $ByActor) {
            [void]$h.Append('<tr><td>' + (& $e $a.Who) + '</td><td>' + $a.Events + '</td><td>' + $a.HighImpact +
                '</td><td>' + (& $e $a.CurrentRole) + '</td><td class="when">' + (& $e $a.First) +
                '</td><td class="when">' + (& $e $a.Last) + '</td></tr>')
        }
        [void]$h.Append('</table>')
    }
    [void]$h.Append('</section>')

    [void]$h.Append('<section><h2>Timeline</h2>')
    if ($Rows.Count -eq 0) {
        [void]$h.Append('<p class="empty">No changes or remote actions recorded for this device in this window.</p>')
    } else {
        [void]$h.Append('<table><tr><th>When (UTC)</th><th>Who</th><th>What</th><th>Result</th><th>Details</th></tr>')
        $day = ''
        foreach ($r in $Rows) {
            $thisDay = ([string]$r.When).Substring(0, [Math]::Min(10, ([string]$r.When).Length))
            if ($thisDay -ne $day) {
                $day = $thisDay
                [void]$h.Append('<tr class="day"><td colspan="5">' + (& $e $day) + '</td></tr>')
            }
            $cls  = if ($r.HighImpact) { ' class="high"' } else { '' }
            $flag = if ($r.HighImpact) { '<span class="flag">HIGH IMPACT</span>' } else { '' }
            $time = if (([string]$r.When).Length -ge 16) { ([string]$r.When).Substring(11, 5) } else { [string]$r.When }
            $who  = (& $e $r.Who)
            if ($r.WhoType) { $who += ' <span class="src">' + (& $e $r.WhoType) + '</span>' }
            [void]$h.Append('<tr' + $cls + '><td class="when">' + (& $e $time) + '</td><td>' + $who +
                '</td><td>' + (& $e $r.What) + $flag + '<br><span class="src">' + (& $e $r.Source) +
                '</span></td><td>' + (& $e $r.Result) + '</td><td>' + (& $e $r.Details) + '</td></tr>')
        }
        [void]$h.Append('</table>')
    }
    [void]$h.Append('</section>')

    [void]$h.Append('<section><h2>Coverage</h2><table class="cov"><tr><th>Source</th><th>Read</th><th>Complete</th></tr>')
    foreach ($c in @($Provenance.Coverage)) {
        $state = if ($c.Complete) { 'yes' } else { 'no : ' + [string]$c.Failure }
        $cls   = if ($c.Complete) { '' } else { ' class="bad"' }
        [void]$h.Append('<tr><td>' + (& $e $c.Source) + '</td><td>' + $c.Count + '</td><td' + $cls + '>' + (& $e $state) + '</td></tr>')
    }
    [void]$h.Append('</table>')
    if (@($Provenance.Warnings).Count -gt 0) {
        [void]$h.Append('<ul class="notes" style="margin-top:10px">')
        foreach ($w in @($Provenance.Warnings)) { [void]$h.Append('<li>' + (& $e $w) + '</li>') }
        [void]$h.Append('</ul>')
    }
    [void]$h.Append('</section>')

    [void]$h.Append('<script>' + $script + '</script></main></body></html>')
    return $h.ToString()
}

function Invoke-SightlineDeviceTimeline {
    <#
        Every recorded change and remote action on one device, in time order.

        Two Intune sources, read differently:
          - the audit log can be filtered on date and activity type only, so
            every event in the window is read and matched to the device here;
          - device actions (the "Device actions" report) record who started
            each remote action, including users acting through Company Portal,
            which the audit log does not.
    #>
    param(
        [Parameter(Mandatory)] [string]   $DeviceQuery,
        [string]   $ActivityType,
        [string]   $UpnFilter,
        [bool]     $ResolveRoles,
        [Parameter(Mandatory)] [datetime] $FromDate,
        [Parameter(Mandatory)] [datetime] $ToDate,
        [Parameter(Mandatory)] [string]   $Format,
        [Parameter(Mandatory)] [string]   $Theme,
        [Parameter(Mandatory)] [string]   $Folder,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[string]] $Warnings,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $Coverage,
        [Parameter(Mandatory)] [scriptblock] $ReportProgress
    )

    & $ReportProgress 4 'Finding the device'
    $device = Find-SightlineTimelineDevice -Query $DeviceQuery

    # A device that has been wiped or deleted is no longer in Intune, and that
    # is exactly when this report is most wanted. Both sources record the
    # device name at the time, so fall back to that - and say so.
    $deviceId   = if ($device) { [string]$device.id } else { '' }
    $deviceName = if ($device) { [string]$device.deviceName } else { $DeviceQuery }
    if (-not $device) {
        $Warnings.Add("'$DeviceQuery' is not enrolled in Intune now, by name or serial. Events were matched on the device name recorded at the time. A serial number cannot be matched this way, because neither source records it.")
    }

    $since = $FromDate.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $until = $ToDate.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

    # --- Intune audit log ---------------------------------------------------
    & $ReportProgress 8 'Reading audit events'
    $clauses = @("activityDateTime ge $since", "activityDateTime le $until")
    $filteredBy = 'date range'
    if ($ActivityType) {
        $clauses += "activityType eq '$($ActivityType.Replace("'", "''"))'"
        $filteredBy += ' and activity type'
    }
    $auditUri = "https://graph.microsoft.com/beta/deviceManagement/auditEvents?`$filter=$($clauses -join ' and ')&`$orderby=activityDateTime desc"
    $events = Get-SightlineGraphCollection -Uri $auditUri -MaxPages 500 -OnProgress {
        param($n) & $ReportProgress 30 "Read $n audit event(s)"
    }
    $Coverage.Add([pscustomobject]@{
        Source = "deviceManagement/auditEvents (filtered by $filteredBy)"; Count = $events.Count
        Complete = $events.Complete; Failure = $events.Failure
    })

    $rows = [System.Collections.Generic.List[object]]::new()

    foreach ($event in $events.Items) {
        $names = $event.PSObject.Properties.Name
        $targets = @(if ($names -contains 'resources') { $event.resources } else { @() })

        $hit = $null
        foreach ($t in $targets) {
            if (-not $t) { continue }
            $tn = $t.PSObject.Properties.Name
            $id = if ($tn -contains 'resourceId')  { [string]$t.resourceId }  else { '' }
            $nm = if ($tn -contains 'displayName') { [string]$t.displayName } else { '' }
            if (($deviceId -and $id -eq $deviceId) -or (-not $deviceId -and $nm -and $nm -eq $deviceName)) { $hit = $t; break }
        }
        if (-not $hit) { continue }

        $actor = Get-SightlineAuditActor -Actor $(if ($names -contains 'actor') { $event.actor } else { $null })
        if ($UpnFilter -and $actor.Name -ne $UpnFilter) { continue }

        # The properties an edit changed, as "name: old -> new".
        $details = @()
        if ($hit.PSObject.Properties.Name -contains 'modifiedProperties') {
            foreach ($mp in @($hit.modifiedProperties)) {
                if (-not $mp) { continue }
                $mpn = $mp.PSObject.Properties.Name
                $label = if ($mpn -contains 'displayName') { [string]$mp.displayName } else { '' }
                if (-not $label) { continue }
                $old = if ($mpn -contains 'oldValue') { [string]$mp.oldValue } else { '' }
                $new = if ($mpn -contains 'newValue') { [string]$mp.newValue } else { '' }
                $details += "$label`: $old -> $new"
            }
        }

        $what = if ($names -contains 'displayName') { [string]$event.displayName } else { '' }
        $rows.Add([pscustomobject]@{
            When        = if ($names -contains 'activityDateTime') { ([datetime]$event.activityDateTime).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
            Who         = $actor.Name
            WhoType     = $actor.Type
            What        = $what
            Result      = if ($names -contains 'activityResult') { [string]$event.activityResult } else { '' }
            HighImpact  = Test-SightlineHighImpact -Text $what
            Source      = 'Intune audit log'
            Details     = ($details | Select-Object -First 10) -join '; '
            DeviceName  = if ($hit.PSObject.Properties.Name -contains 'displayName') { [string]$hit.displayName } else { '' }
            ActorId     = $actor.Id
            CurrentRole = ''
            Reference   = if ($names -contains 'correlationId') { [string]$event.correlationId } else { '' }
        })
    }

    # --- Device actions -----------------------------------------------------
    & $ReportProgress 55 'Reading device actions'
    $actionsBase = 'https://graph.microsoft.com/beta/deviceManagement/remoteActionAudits'
    $actionsHow  = ''
    $actions     = $null

    # The documentation does not say whether this list can be filtered by
    # device. Ask for it; if Intune refuses the filter, read the list and
    # match here - and record which happened.
    if ($deviceId) {
        $actions = Get-SightlineGraphCollection -Uri "$actionsBase`?`$filter=managedDeviceId eq '$deviceId'" -MaxPages 50
        $actionsHow = 'filtered to the device by Intune'
        if ($actions.Rejected) { $actions = $null }
    }
    if (-not $actions) {
        $actions = Get-SightlineGraphCollection -Uri $actionsBase -MaxPages 500 -OnProgress {
            param($n) & $ReportProgress 65 "Read $n device action(s)"
        }
        $actionsHow = 'read in full and matched here'
    }
    $Coverage.Add([pscustomobject]@{
        Source = "deviceManagement/remoteActionAudits ($actionsHow)"; Count = $actions.Count
        Complete = $actions.Complete; Failure = $actions.Failure
    })

    foreach ($a in $actions.Items) {
        $an = $a.PSObject.Properties.Name
        $aDevice = if ($an -contains 'managedDeviceId')   { [string]$a.managedDeviceId }   else { '' }
        $aName   = if ($an -contains 'deviceDisplayName') { [string]$a.deviceDisplayName } else { '' }
        if ($deviceId) { if ($aDevice -ne $deviceId) { continue } }
        elseif ($aName -ne $deviceName) { continue }

        if (-not ($an -contains 'requestDateTime') -or -not $a.requestDateTime) { continue }
        $when = ([datetime]$a.requestDateTime).ToUniversalTime()
        if ($when -lt $FromDate.ToUniversalTime() -or $when -gt $ToDate.ToUniversalTime()) { continue }

        $who = if ($an -contains 'initiatedByUserPrincipalName' -and $a.initiatedByUserPrincipalName) { [string]$a.initiatedByUserPrincipalName }
               elseif ($an -contains 'userName' -and $a.userName) { [string]$a.userName } else { '(unknown)' }
        if ($UpnFilter -and $who -ne $UpnFilter) { continue }

        $what = if ($an -contains 'action') { [string]$a.action } else { '' }
        $details = @()
        if ($an -contains 'deviceActionCategory' -and $a.deviceActionCategory -eq 'bulk') { $details += 'bulk action' }
        if ($an -contains 'deviceActionDetails') {
            foreach ($kv in @($a.deviceActionDetails)) {
                if ($kv -and ($kv.PSObject.Properties.Name -contains 'key')) { $details += "$($kv.key): $($kv.value)" }
            }
        }

        $rows.Add([pscustomobject]@{
            When        = $when.ToString('yyyy-MM-dd HH:mm:ss')
            Who         = $who
            WhoType     = ''
            What        = $what
            Result      = if ($an -contains 'actionState') { [string]$a.actionState } else { '' }
            HighImpact  = Test-SightlineHighImpact -Text $what
            Source      = 'Device actions'
            Details     = $details -join '; '
            DeviceName  = $aName
            ActorId     = ''
            CurrentRole = ''
            Reference   = if ($an -contains 'id') { [string]$a.id } else { '' }
        })
    }

    # Someone acting on their own device - typically a reset from Company
    # Portal - reads very differently from an admin doing the same.
    $primaryUser = if ($device -and $device.userPrincipalName) { [string]$device.userPrincipalName } else { '' }
    if ($primaryUser) {
        foreach ($r in $rows) { if ($r.Who -eq $primaryUser) { $r.WhoType = "device's primary user" } }
    }

    if ($ActivityType) {
        $Warnings.Add("The activity type was applied to the Intune audit log only. Device actions are shown in full.")
    }
    foreach ($c in @($Coverage | Where-Object { -not $_.Complete })) {
        $Warnings.Add("$($c.Source) did not finish : $($c.Failure) Events from it may be missing.")
    }

    # --- Roles --------------------------------------------------------------
    if ($ResolveRoles) {
        $ids = @($rows | Where-Object { $_.ActorId } | Select-Object -ExpandProperty ActorId -Unique)
        if ($ids.Count -gt 0) {
            & $ReportProgress 80 'Reading role assignments'
            $roleResult = Get-SightlineRoleGroupMap
            $Coverage.Add([pscustomobject]@{
                Source = 'deviceManagement/roleAssignments (role groups)'; Count = $roleResult.Count
                Complete = $roleResult.Complete; Failure = $roleResult.Failure
            })
            if ($roleResult.Complete -and $roleResult.Map.Count -gt 0) {
                $roleOf = @{}
                foreach ($id in $ids) {
                    $lookup = Get-SightlineActorRoles -UserId $id -RoleGroupMap $roleResult.Map
                    $roleOf[$id] = if ($lookup.Failure) { "could not be read : $($lookup.Failure)" } else { @($lookup.Roles) -join '; ' }
                }
                foreach ($r in $rows) { if ($r.ActorId -and $roleOf.ContainsKey($r.ActorId)) { $r.CurrentRole = $roleOf[$r.ActorId] } }

                # Device actions record a UPN only. Where the same account also
                # appears in the audit log, its role is already known.
                $roleByName = @{}
                foreach ($r in $rows) { if ($r.ActorId -and $r.CurrentRole -and -not $roleByName.ContainsKey($r.Who)) { $roleByName[$r.Who] = $r.CurrentRole } }
                foreach ($r in $rows) { if (-not $r.ActorId -and $roleByName.ContainsKey($r.Who)) { $r.CurrentRole = $roleByName[$r.Who] } }
            }
        }
    }

    & $ReportProgress 90 'Writing the timeline'
    $sorted = @($rows | Sort-Object When -Descending)

    $byActor = @($sorted | Group-Object Who | Sort-Object Count -Descending | ForEach-Object {
        [pscustomobject]@{
            Who         = $_.Name
            Events      = $_.Count
            HighImpact  = @($_.Group | Where-Object { $_.HighImpact }).Count
            CurrentRole = (@($_.Group | Select-Object -ExpandProperty CurrentRole -Unique | Where-Object { $_ }) -join '; ')
            First       = ($_.Group | Sort-Object When | Select-Object -First 1).When
            Last        = ($_.Group | Sort-Object When | Select-Object -Last 1).When
        }
    })
    $high = @($sorted | Where-Object { $_.HighImpact })

    $provenance = New-SightlineProvenance -ToolId $ToolId -ToolVersion $ToolVersion `
        -Coverage @($Coverage) -Warnings @($Warnings)

    $sheetRows = @($sorted | Select-Object When, Who, WhoType, What, Result, HighImpact, Source, Details, CurrentRole, DeviceName, Reference)
    $sheets = @( @{ Name = 'Timeline'; Rows = $sheetRows } )
    if ($byActor.Count -gt 0) { $sheets += @{ Name = 'By actor'; Rows = $byActor } }
    if ($high.Count -gt 0) { $sheets += @{ Name = 'High impact'; Rows = @($high | Select-Object When, Who, What, Result, Source, Details) } }

    $safe = ($deviceName -replace '[^A-Za-z0-9\-]', '-')
    Save-SightlineDataset -Folder $Folder -Provenance $provenance -Format $Format `
        -BaseName "device-timeline-$safe" -Sheets $sheets | Out-Null

    $facts = @(@{ k = 'Device'; v = $deviceName })
    if ($device) {
        if ($device.serialNumber)      { $facts += @{ k = 'Serial'; v = [string]$device.serialNumber } }
        if ($device.operatingSystem)   { $facts += @{ k = 'OS'; v = [string]$device.operatingSystem } }
        if ($device.userPrincipalName) { $facts += @{ k = 'Primary user'; v = [string]$device.userPrincipalName } }
    } else {
        $facts += @{ k = 'In Intune now'; v = 'no' }
    }
    $facts += @{ k = 'Window'; v = "$($FromDate.ToString('yyyy-MM-dd')) to $($ToDate.AddSeconds(-1).ToString('yyyy-MM-dd'))" }
    if ($UpnFilter)    { $facts += @{ k = 'Changed by'; v = $UpnFilter } }
    if ($ActivityType) { $facts += @{ k = 'Activity type'; v = $ActivityType } }

    $html = New-SightlineTimelineHtml -Title "Device timeline - $deviceName" -Facts $facts -Rows $sorted `
        -ByActor $byActor -Provenance $provenance -Theme $Theme
    Write-SightlineTextFile -Path (Join-Path $Folder "device-timeline-$safe.html") -Content $html

    $incomplete = @($Coverage | Where-Object { -not $_.Complete })
    $status  = if ($incomplete.Count -gt 0) { 'PartialSuccess' } else { 'Success' }
    $message = "$($sorted.Count) event(s) on $deviceName by $($byActor.Count) actor(s)"
    if ($high.Count -gt 0) { $message += ", $($high.Count) high impact" }
    $message += ", $($FromDate.ToString('yyyy-MM-dd')) to $($ToDate.AddSeconds(-1).ToString('yyyy-MM-dd'))."
    if ($incomplete.Count -gt 0) { $message += ' Collection was incomplete.' }

    return New-SightlineToolResult -Status $status -OutputPath $Folder `
        -RowCount $sorted.Count -Warnings @($Warnings) -Coverage @($Coverage) -Message $message
}

function Invoke-Tool {
    param(
        [Parameter(Mandatory)] [hashtable]   $Parameters,
        [Parameter(Mandatory)] [scriptblock] $ReportProgress
    )

    $format = if ($Parameters.ContainsKey('outputFormat') -and $Parameters.outputFormat -like 'Separate*') { 'CSV' } else { 'Workbook' }

    $days               = [int]$Parameters.days
    $deviceQuery        = ([string]$Parameters.device).Trim()
    $deviceActivityType = ([string]$Parameters.deviceActivityType).Trim()
    $objectName         = ([string]$Parameters.objectName).Trim()
    $policyActivityType = ([string]$Parameters.policyActivityType).Trim()
    $upnFilter          = ([string]$Parameters.userPrincipalName).Trim()
    $resolveRoles       = [bool]$Parameters.resolveRoles

    # A whole-tenant sweep is no longer offered: every run is about a device, a
    # policy or a person, which keeps the output focused on one question.
    if (-not ($deviceQuery -or $objectName -or $upnFilter)) {
        throw 'Fill in a device, a policy or who made the change. At least one is needed.'
    }
    if ($deviceQuery -and $objectName) {
        throw 'Fill in a device or a policy, not both. A policy change is not an action on a device.'
    }
    if ($deviceActivityType -and -not $deviceQuery) {
        throw 'A device activity type needs a device.'
    }
    if ($policyActivityType -and -not $objectName) {
        throw 'A policy activity type needs a policy.'
    }
    if ($days -lt 1 -or $days -gt 14) {
        throw "'Days' must be between 1 and 14."
    }

    $activityType = if ($deviceQuery) { $deviceActivityType } else { $policyActivityType }
    $activityKind = if ($deviceQuery) { 'Device' } else { 'Policy' }

    # An ID is exact and survives renames; a name is matched as it was recorded.
    $objectIsId = $objectName -match '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'

    # From midnight N days ago to now.
    $fromDate = (Get-Date).Date.AddDays(-$days)
    $toDate   = (Get-Date).AddMinutes(5)
    $spanDays = [math]::Round(($toDate - $fromDate).TotalDays, 1)

    $folder   = New-SightlineRunFolder -ToolId $ToolId
    $rows     = [System.Collections.Generic.List[object]]::new()
    $coverage = [System.Collections.Generic.List[object]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()

    $since = $fromDate.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $until = $toDate.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

    $actorAccount = $null
    if ($upnFilter) {
        & $ReportProgress 2 'Checking the account exists'
        $actorAccount = Resolve-SightlineUpn -Upn $upnFilter
    }

    if ($activityType) {
        & $ReportProgress 3 'Checking the activity type'
        $activityType = Resolve-SightlineActivityType -Value $activityType -Kind $activityKind -Warnings $warnings
    }

    if ($deviceQuery) {
        $theme = if ($Parameters.ContainsKey('theme') -and $Parameters.theme -eq 'dark') { 'dark' } else { 'light' }
        $warnings.Add("Window: $($fromDate.ToString('yyyy-MM-dd')) to $($toDate.AddSeconds(-1).ToString('yyyy-MM-dd')) ($days day(s)).")
        return Invoke-SightlineDeviceTimeline -DeviceQuery $deviceQuery -ActivityType $activityType `
            -UpnFilter $upnFilter -ResolveRoles $resolveRoles -FromDate $fromDate -ToDate $toDate `
            -Format $format -Theme $theme -Folder $folder -Warnings $warnings -Coverage $coverage `
            -ReportProgress $ReportProgress
    }

    & $ReportProgress 5 'Reading audit events'

    # Only activityDateTime, activityType, displayName and id can be filtered
    # server-side. Actor and resource live inside nested objects that Intune's
    # audit API will not filter on, so an account or policy filter has to be
    # applied here after everything in the window has been read.
    #
    # That is why a wide window is slow: the cost is set by how many events
    # happened in the period, not by how many match.
    $base    = 'https://graph.microsoft.com/beta/deviceManagement/auditEvents'
    $clauses = @("activityDateTime ge $since", "activityDateTime le $until")

    $serverFiltered = @('date range')
    if ($activityType) {
        $clauses += "activityType eq '$($activityType.Replace("'", "''"))'"
        $serverFiltered += 'activity type'
    }

    $uri = "$base`?`$filter=$($clauses -join ' and ')&`$orderby=activityDateTime desc"

    $events = Get-SightlineGraphCollection -Uri $uri -MaxPages 500 -OnProgress {
        param($n) & $ReportProgress 25 "Read $n event(s)"
    }

    $coverage.Add([pscustomobject]@{
        Source   = "deviceManagement/auditEvents (filtered by $($serverFiltered -join ' and '))"
        Count    = $events.Count
        Complete = $events.Complete
        Failure  = $events.Failure
    })

    if (-not $events.Complete) {
        $warnings.Add('Audit collection did not finish, so changes are missing from this report. Use fewer days and run again.')
    }

    $warnings.Add("Window: $($fromDate.ToString('yyyy-MM-dd')) to $($toDate.AddSeconds(-1).ToString('yyyy-MM-dd')) ($spanDays day(s)). Graph holds two years of audit events; anything older is gone, not hidden.")

    # Explain a long run rather than leaving it unaccounted for.
    if ($events.Count -gt 20000) {
        $localFilters = @()
        if ($upnFilter)  { $localFilters += 'account' }
        if ($objectName) { $localFilters += 'policy' }

        if ($localFilters.Count -gt 0) {
            $warnings.Add("$($events.Count) events were read to answer this. Intune's audit API filters on date and activity type only - the $($localFilters -join ' and ') filter had to be applied after collection. Fewer days, or an activity type, is what makes this faster.")
        } else {
            $warnings.Add("$($events.Count) events were read. On a large tenant an unfiltered window is simply this big; use fewer days or set an activity type to reduce it.")
        }
    }

    $roleGroupMap = @{}
    $actorRoles   = @{}
    $rolesUsable  = $false

    if ($resolveRoles) {
        & $ReportProgress 35 'Reading role assignments'
        $roleResult   = Get-SightlineRoleGroupMap
        $roleGroupMap = $roleResult.Map
        $rolesUsable  = $roleResult.Complete -and $roleGroupMap.Count -gt 0

        $coverage.Add([pscustomobject]@{
            Source   = 'deviceManagement/roleAssignments (role groups)'
            Count    = $roleResult.Count
            Complete = $roleResult.Complete
            Failure  = $roleResult.Failure
        })

        if (-not $roleResult.Complete) {
            $warnings.Add('Role assignments could not be read in full, so the role column is incomplete.')
        }
        elseif ($roleGroupMap.Count -eq 0) {
            $warnings.Add('No Intune role assignments were visible to this account, so no roles could be resolved.')
        }
    }

    & $ReportProgress 55 'Building history'

    $matched = 0
    foreach ($event in $events.Items) {
        $names = $event.PSObject.Properties.Name

        $targets = @(if ($names -contains 'resources') { $event.resources } else { @() })
        if ($targets.Count -eq 0) { $targets = @($null) }

        foreach ($target in $targets) {
            $targetName = ''
            $targetId   = ''
            $targetType = ''

            if ($target) {
                $tn = $target.PSObject.Properties.Name
                if ($tn -contains 'displayName') { $targetName = [string]$target.displayName }
                if ($tn -contains 'resourceId')  { $targetId   = [string]$target.resourceId }
                if ($tn -contains 'type')        { $targetType = [string]$target.type }
            }

            # Exact, case-insensitive. No wildcard: a partial match that quietly
            # picks one of several similar policy names would produce a
            # confident history for the wrong object.
            if ($objectName) {
                $hit = if ($objectIsId) { $targetId -eq $objectName } else { $targetName -eq $objectName }
                if (-not $hit) { continue }
            }

            $actor = Get-SightlineAuditActor -Actor $(if ($names -contains 'actor') { $event.actor } else { $null })

            # Both filters together narrow rather than widen.
            if ($upnFilter -and $actor.Name -ne $upnFilter) { continue }

            $matched++

            $rows.Add([pscustomobject]@{
                When            = if ($names -contains 'activityDateTime') { $event.activityDateTime } else { '' }
                Action          = if ($names -contains 'activityOperationType') { $event.activityOperationType } else { '' }
                Result          = if ($names -contains 'activityResult') { $event.activityResult } else { '' }
                ObjectName      = $targetName
                ObjectType      = $targetType
                ObjectId        = $targetId
                Actor           = $actor.Name
                ActorType       = $actor.Type
                ActorId          = $actor.Id
                ActorCurrentRole = ''
                Category        = if ($names -contains 'category') { $event.category } else { '' }
                Activity        = if ($names -contains 'displayName') { $event.displayName } else { '' }
                ComponentName   = if ($names -contains 'componentName') { $event.componentName } else { '' }
                CorrelationId   = if ($names -contains 'correlationId') { $event.correlationId } else { '' }
            })
        }
    }

    $renames = @()

    if ($objectName -and $matched -eq 0) {
        $what = if ($objectIsId) { 'ID' } else { 'name' }
        $extra = if ($upnFilter) { " made by $upnFilter" } else { '' }
        $warnings.Add("No changes recorded for that $what$extra between $($fromDate.ToString('yyyy-MM-dd')) and $($toDate.AddSeconds(-1).ToString('yyyy-MM-dd')). Matching is exact. Use more days, up to 14, if the change was older.")
    }

    if ($objectName -and $matched -gt 0) {
        if ($objectIsId) {
            # An ID appearing under several names is a rename, and that is
            # often the answer to the question being asked.
            $usedNames = @($rows | Select-Object -ExpandProperty ObjectName -Unique | Where-Object { $_ })
            if ($usedNames.Count -gt 1) {
                $renames = @($rows | Group-Object ObjectName | ForEach-Object {
                    [pscustomobject]@{
                        Name        = $_.Name
                        Changes     = $_.Count
                        FirstSeen   = ($_.Group | Sort-Object When | Select-Object -First 1).When
                        LastSeen    = ($_.Group | Sort-Object When | Select-Object -Last 1).When
                    }
                } | Sort-Object LastSeen)
                $warnings.Add("This object has appeared under $($usedNames.Count) different names in the period: $($usedNames -join ', '). It was renamed.")
            }
        }
        else {
            # A name matching several IDs means the history is mixed together
            # and no single answer is safe.
            $ids = @($rows | Select-Object -ExpandProperty ObjectId -Unique | Where-Object { $_ })
            if ($ids.Count -gt 1) {
                $warnings.Add("The name '$objectName' matched $($ids.Count) different objects: $($ids -join ', '). This history mixes them together. Re-run with a specific ID for one object's changes.")
            }
        }
    }

    if ($rolesUsable) {
        $actorIds = @($rows | Where-Object { $_.ActorId } |
            Select-Object -ExpandProperty ActorId -Unique)

        # One request per actor, so cap it. A tenant-wide sweep can contain
        # hundreds of distinct actors and resolving all of them would cost more
        # than the report is worth.
        $cap = 50
        $toResolve = @($actorIds | Select-Object -First $cap)

        $done = 0
        $unreadable = 0
        foreach ($actorId in $toResolve) {
            $done++
            & $ReportProgress 80 "Resolving role $done of $($toResolve.Count)"
            $lookup = Get-SightlineActorRoles -UserId $actorId -RoleGroupMap $roleGroupMap
            $actorRoles[$actorId] = if ($lookup.Failure) {
                $unreadable++
                "could not be read : $($lookup.Failure)"
            } else {
                (@($lookup.Roles) -join '; ')
            }
        }

        foreach ($row in $rows) {
            if ($row.ActorId -and $actorRoles.ContainsKey($row.ActorId)) {
                $row.ActorCurrentRole = $actorRoles[$row.ActorId]
            }
        }

        if ($actorIds.Count -gt $cap) {
            $warnings.Add("$($actorIds.Count) distinct actors appear; roles were resolved for the first $cap. Narrow the period or filter by account to resolve all of them.")
        }

        $unresolved = @($actorRoles.Values | Where-Object { -not $_ }).Count
        if ($unresolved -gt 0) {
            $warnings.Add("$unresolved actor(s) hold no Intune role through a group. They may act through Entra directory roles, which are not read here.")
        }
        if ($unreadable -gt 0) {
            $warnings.Add("$unreadable actor(s): group membership could not be read, so their role is unknown.")
        }
    }

    & $ReportProgress 85 'Summarising'

    $sheets = @(
        @{ Name = 'Changes'; Rows = @($rows) }
    )

    # Deletions are the whole reason to read audit at all - every other tool
    # in this set can only see objects that still exist.
    $deletions = @($rows | Where-Object { $_.Action -match 'Delete|Remove' })
    if ($deletions.Count -gt 0) {
        $sheets += @{ Name = 'Deletions'; Rows = $deletions }
        $warnings.Add("$($deletions.Count) deletion(s) in this period. These objects no longer exist and cannot be seen by any other report here.")
    }

    $byActor = @($rows | Group-Object Actor | Sort-Object Count -Descending | ForEach-Object {
        [pscustomobject]@{
            Actor        = $_.Name
            Changes      = $_.Count
            CurrentRole  = (@($_.Group | Select-Object -ExpandProperty ActorCurrentRole -Unique | Where-Object { $_ }) -join '; ')
            FirstSeen    = ($_.Group | Sort-Object When | Select-Object -First 1).When
            LastSeen     = ($_.Group | Sort-Object When | Select-Object -Last 1).When
        }
    })
    if ($byActor.Count -gt 0) {
        $sheets += @{ Name = 'By actor'; Rows = $byActor }
    }

    $byObject = @($rows | Where-Object { $_.ObjectName } | Group-Object ObjectName |
        Sort-Object Count -Descending | Select-Object -First 500 | ForEach-Object {
            [pscustomobject]@{
                ObjectName  = $_.Name
                ObjectType  = ($_.Group | Select-Object -First 1).ObjectType
                Changes     = $_.Count
                Actors      = (@($_.Group | Select-Object -ExpandProperty Actor -Unique) -join '; ')
                LastChanged = ($_.Group | Sort-Object When | Select-Object -Last 1).When
            }
        })
    if ($byObject.Count -gt 0) {
        $sheets += @{ Name = 'By object'; Rows = $byObject }
    }

    if ($renames.Count -gt 0) {
        $sheets += @{ Name = 'Names used'; Rows = $renames }
    }

    $provenance = New-SightlineProvenance -ToolId $ToolId -ToolVersion $ToolVersion `
        -Coverage @($coverage) -Warnings @($warnings)

    Save-SightlineDataset -Folder $folder -Provenance $provenance -Format $format `
        -BaseName 'change-history' -Sheets $sheets | Out-Null

    $incomplete = @($coverage | Where-Object { -not $_.Complete })
    $status = if ($incomplete.Count -gt 0) { 'PartialSuccess' } else { 'Success' }

    $scope = @()
    if ($objectName) { $scope += "to '$objectName'" }
    if ($upnFilter)  { $scope += "by $upnFilter" }

    $window  = "$($fromDate.ToString('yyyy-MM-dd')) to $($toDate.AddSeconds(-1).ToString('yyyy-MM-dd'))"
    $message = "$($rows.Count) change(s) $($scope -join ' '), $window."
    if ($renames.Count -gt 0) { $message += " Renamed $($renames.Count - 1) time(s) in this period." }
    if ($deletions.Count -gt 0) { $message += " $($deletions.Count) were deletions." }
    if ($incomplete.Count -gt 0) { $message += ' Collection was incomplete.' }

    return New-SightlineToolResult -Status $status -OutputPath $folder `
        -RowCount $rows.Count -Warnings @($warnings) -Coverage @($coverage) -Message $message
}
