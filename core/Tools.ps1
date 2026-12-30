Set-StrictMode -Version Latest

$script:SightlineFieldTypes = @('text', 'boolean', 'path', 'select', 'multiselect', 'number', 'file')
$script:SightlineWarnedTools = @{}

function Write-SightlineToolWarning {
    param([string] $Key, [string] $Message)

    if ($script:SightlineWarnedTools.ContainsKey($Key)) { return }
    $script:SightlineWarnedTools[$Key] = $true
    Write-Warning $Message
}

function Get-SightlineTools {
    <#
        Scans the tools folder and returns one descriptor per valid manifest.

        The shell learns everything it knows about a tool from here. If the
        shell ever needs a special case for a specific tool id, the contract
        has failed and the manifest needs a new field instead.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $ToolsRoot)

    $tools = [System.Collections.Generic.List[object]]::new()

    foreach ($dir in Get-ChildItem -LiteralPath $ToolsRoot -Directory | Sort-Object Name) {
        $manifestPath = Join-Path $dir.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }

        try {
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        } catch {
            Write-SightlineToolWarning -Key "$($dir.Name):json" -Message "Skipping $($dir.Name): manifest is not valid JSON."
            continue
        }

        $problems = @(Test-SightlineManifest -Manifest $manifest)
        if ($problems.Count -gt 0) {
            Write-SightlineToolWarning -Key "$($dir.Name):manifest" `
                -Message "Skipping $($dir.Name): $(@($problems) -join '; ')"
            continue
        }

        $entryPath = Join-Path $dir.FullName $manifest.entryPoint
        if (-not (Test-Path -LiteralPath $entryPath)) {
            Write-SightlineToolWarning -Key "$($dir.Name):entry" -Message "Skipping $($dir.Name): entry point '$($manifest.entryPoint)' not found."
            continue
        }

        $fields = @()
        if ($manifest.PSObject.Properties.Name -contains 'fields') {
            $fields = @($manifest.fields)
        }

        # Appended by core so the choice is identical everywhere and no tool
        # has to declare it. Tools read $Parameters.outputFormat.
        $outputField = [pscustomobject]@{
            id      = 'outputFormat'
            type    = 'select'
            label   = 'Output format'
            options = @('Workbook (.xlsx)', 'Separate CSV files')
            default = 'Workbook (.xlsx)'
        }

        # Appended last, so in a form that uses sub-headings it would otherwise
        # sit under the final one as if it belonged there.
        $usesGroups = @($fields | Where-Object {
            ($_.PSObject.Properties.Name -contains 'group') -and $_.group
        }).Count -gt 0
        if ($usesGroups) {
            $outputField | Add-Member -NotePropertyName group -NotePropertyValue 'Output'
        }

        $fields += $outputField

        $note = ''
        if ($manifest.PSObject.Properties.Name -contains 'note') { $note = [string]$manifest.note }

        $optional = @()
        if ($manifest.PSObject.Properties.Name -contains 'optionalScopes') {
            $optional = @($manifest.optionalScopes)
        }

        if ($manifest.PSObject.Properties.Name -contains 'hidden' -and $manifest.hidden) {
            continue
        }

        $shortDescription = ''
        if ($manifest.PSObject.Properties.Name -contains 'shortDescription') {
            $shortDescription = [string]$manifest.shortDescription
        }

        $order = 999
        if ($manifest.PSObject.Properties.Name -contains 'order') { $order = [int]$manifest.order }

        $tools.Add([pscustomobject]@{
            Order          = $order
            ShortDescription = $shortDescription
            Note           = $note
            Id             = $manifest.id
            Name           = $manifest.name
            Description    = $manifest.description
            Category       = $manifest.category
            Version        = $manifest.version
            RequiredScopes = @($manifest.requiredScopes)
            OptionalScopes = $optional
            Fields         = $fields
            EntryPointPath = $entryPath
            Folder         = $dir.FullName
        })
    }

    return @($tools)
}

function Test-SightlineManifest {
    param([Parameter(Mandatory)] $Manifest)

    $problems = [System.Collections.Generic.List[string]]::new()
    $names    = $Manifest.PSObject.Properties.Name

    foreach ($required in @('id', 'name', 'description', 'version', 'entryPoint', 'requiredScopes')) {
        if ($names -notcontains $required) { $problems.Add("missing '$required'") }
    }

    # A tool may only ever ask for read permissions. Enforced here so a
    # contributed tool cannot quietly widen what the app requests. An entry
    # can be one scope or a list of alternatives; every name in it is checked.
    $declared = [System.Collections.Generic.List[object]]::new()
    if ($names -contains 'requiredScopes') {
        foreach ($entry in @($Manifest.requiredScopes)) { $declared.Add($entry) }
    }

    # Optional scopes: the tool still runs without them, and "affects" says
    # what is left out - shown on the tool's card, so it must be there.
    if ($names -contains 'optionalScopes') {
        foreach ($group in @($Manifest.optionalScopes)) {
            $groupNames = $group.PSObject.Properties.Name
            if ($groupNames -notcontains 'scopes' -or @($group.scopes).Count -eq 0) {
                $problems.Add("optionalScopes entry needs 'scopes'")
                continue
            }
            if ($groupNames -notcontains 'affects' -or [string]::IsNullOrWhiteSpace([string]$group.affects)) {
                $problems.Add("optionalScopes entry needs 'affects'")
            }
            foreach ($entry in @($group.scopes)) { $declared.Add($entry) }
        }
    }

    foreach ($entry in $declared) {
        foreach ($scope in @($entry)) {
            $readOnly = @(Select-SightlineReadOnlyScope -Scopes @([string]$scope))
            if ($readOnly.Count -eq 0) {
                $problems.Add("'$scope' is not a read permission and cannot be requested")
            }
        }
    }

    if ($names -contains 'fields') {
        # A sub-heading covers every field below it until the next one, so a
        # field without a group placed after a grouped one would look as if it
        # belonged to that group. Ungrouped fields come first.
        $seenGroup = $false
        foreach ($field in @($Manifest.fields)) {
            $hasGroup = ($field.PSObject.Properties.Name -contains 'group') -and $field.group
            if ($hasGroup) { $seenGroup = $true }
            elseif ($seenGroup) { $problems.Add("field '$($field.id)' has no group but follows a grouped field") }
        }

        foreach ($field in @($Manifest.fields)) {
            $fieldNames = $field.PSObject.Properties.Name

            foreach ($required in @('id', 'type', 'label')) {
                if ($fieldNames -notcontains $required) {
                    $problems.Add("field missing '$required'")
                }
            }

            if ($fieldNames -contains 'type' -and $field.type -notin $script:SightlineFieldTypes) {
                $problems.Add("unsupported field type '$($field.type)'")
            }

            if ($fieldNames -contains 'type' -and $field.type -in @('select', 'multiselect')) {
                if ($fieldNames -notcontains 'options') {
                    $problems.Add("field '$($field.id)' needs options")
                }
            }

            # Optional bounds on a number field. Checked here so a manifest that
            # could never accept any value is caught at load, not at run time.
            foreach ($bound in @('min', 'max')) {
                if ($fieldNames -contains $bound) {
                    if ($field.type -ne 'number') {
                        $problems.Add("field '$($field.id)' has '$bound' but is not a number field")
                    } elseif ($field.$bound -isnot [int] -and $field.$bound -isnot [long]) {
                        $problems.Add("field '$($field.id)' has a '$bound' that is not a whole number")
                    }
                }
            }
            if ($fieldNames -contains 'min' -and $fieldNames -contains 'max' -and
                ($field.min -is [int] -or $field.min -is [long]) -and
                ($field.max -is [int] -or $field.max -is [long]) -and $field.min -gt $field.max) {
                $problems.Add("field '$($field.id)' has 'min' greater than 'max'")
            }

            # Optional sub-heading shared by consecutive fields.
            if ($fieldNames -contains 'group' -and [string]::IsNullOrWhiteSpace([string]$field.group)) {
                $problems.Add("field '$($field.id)' has an empty 'group'")
            }

            # A bad pattern would silently reject everything the admin types,
            # so it is compiled here rather than discovered at run time.
            if ($fieldNames -contains 'pattern' -and $field.pattern) {
                try   { [void][regex]::new([string]$field.pattern) }
                catch { $problems.Add("field '$($field.id)' has an invalid pattern") }
            }
        }
    }

    return @($problems)
}

function Get-SightlineToolAvailability {
    <#
        A tool is available only if every required scope was granted (or, for
        an entry listing alternatives, any one of them). Checked before the
        run rather than discovered halfway through as a Graph 403.

        Optional scopes never block a tool; each one missing becomes a
        limitation naming what the run will leave out.
    #>
    param([Parameter(Mandatory)] $Tool)

    $check = Test-SightlineScope -Required @($Tool.RequiredScopes)

    $reason = if ($check.Satisfied) {
        $null
    } elseif (@(Get-SightlineGrantedScopes).Count -eq 0) {
        'Not signed in, or the token carries no permissions.'
    } else {
        $client = Get-SightlineClientId
        $suffix = if ($client) { " for application $client" } else { '' }
        "Needs $($check.Missing -join ', ') — not consented$suffix."
    }

    # Only worth reporting on a tool that can run: a blocked tool's reason
    # already says what to fix first.
    $limitations = [System.Collections.Generic.List[object]]::new()
    if ($check.Satisfied) {
        foreach ($group in @($Tool.OptionalScopes)) {
            $optional = Test-SightlineScope -Required @($group.scopes)
            if (-not $optional.Satisfied) {
                $limitations.Add([pscustomobject]@{
                    Affects = [string]$group.affects
                    Missing = @($optional.Missing)
                })
            }
        }
    }

    [pscustomobject]@{
        Available   = $check.Satisfied
        Missing     = @($check.Missing)
        Reason      = $reason
        Limitations = @($limitations)
    }
}

function Resolve-SightlineToolParameters {
    <#
        Applies manifest defaults and rejects unknown keys. Tools receive a
        predictable hashtable rather than whatever the browser happened to post.

        Two values come from the shell rather than from any manifest: the output
        format, and the theme the page was showing when the run started. Both
        apply to every tool, so no tool declares them - and both have to be let
        through here explicitly, or the same rejection that keeps tools
        predictable would silently drop them.
    #>
    param(
        [Parameter(Mandatory)] $Tool,
        [hashtable] $Submitted = @{}
    )

    $resolved = @{}

    foreach ($field in @($Tool.Fields)) {
        $names = $field.PSObject.Properties.Name

        if ($Submitted.ContainsKey($field.id) -and $null -ne $Submitted[$field.id]) {
            $value = $Submitted[$field.id]
        }
        elseif ($names -contains 'default') {
            $value = $field.default
        }
        else {
            $value = switch ($field.type) {
                'boolean'     { $false }
                'multiselect' { @() }
                'number'      { 0 }
                default       { '' }
            }
        }

        if ($field.type -eq 'boolean')     { $value = [bool]$value }
        if ($field.type -eq 'number') {
            $hasMin = $names -contains 'min'
            $hasMax = $names -contains 'max'

            if (-not ($hasMin -or $hasMax)) {
                $value = [int]$value
            } else {
                # A bounded field is strict: a fraction or text is an error, not
                # something to round. The browser checks the same as the admin
                # types; this is the check that counts, since anything can be
                # posted to the server.
                $number = 0
                if (-not [int]::TryParse([string]$value, [ref]$number)) {
                    throw "'$($field.label)' must be a whole number."
                }
                $value = $number
            }

            if (($hasMin -and $value -lt $field.min) -or ($hasMax -and $value -gt $field.max)) {
                $range = if ($hasMin -and $hasMax) { "between $($field.min) and $($field.max)" }
                         elseif ($hasMin)          { "at least $($field.min)" }
                         else                      { "at most $($field.max)" }
                throw "'$($field.label)' must be $range."
            }
        }
        if ($field.type -eq 'multiselect') { $value = @($value) }

        if ($names -contains 'pattern' -and $field.pattern -and
            $value -is [string] -and -not [string]::IsNullOrWhiteSpace($value)) {
            if ($value -notmatch [string]$field.pattern) {
                $hint = if ($names -contains 'patternMessage' -and $field.patternMessage) {
                    [string]$field.patternMessage
                } else {
                    "'$($field.label)' is not in the expected format."
                }
                throw $hint
            }
        }

        $isRequired = ($names -contains 'required') -and $field.required
        if ($isRequired) {
            $empty = ($null -eq $value) -or
                     ($value -is [string] -and [string]::IsNullOrWhiteSpace($value)) -or
                     ($value -is [array]  -and $value.Count -eq 0)
            if ($empty) { throw "'$($field.label)' is required." }
        }

        $resolved[$field.id] = $value
    }

    # Supplied by the shell for every tool. Constrained to known values rather
    # than passed through, so a posted string cannot reach a tool unchecked.
    if ($Submitted.ContainsKey('theme') -and [string]$Submitted['theme'] -eq 'dark') {
        $resolved['theme'] = 'dark'
    } else {
        $resolved['theme'] = 'light'
    }

    return $resolved
}

function Get-SightlineRequiredScopes {
    <#
        The union of every scope the installed tools declare.

        Requesting the minimum and hoping Entra volunteers the rest does not
        work: that behaviour was observed on one shared client and does not
        generalise. A registration returns what you ask for. So ask for what
        the tools need - already-consented scopes are granted silently, and
        anything genuinely missing surfaces as a consent prompt rather than as
        tools that are mysteriously unavailable.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $ToolsRoot)

    $scopes = [System.Collections.Generic.List[string]]::new()

    foreach ($tool in @(Get-SightlineTools -ToolsRoot $ToolsRoot)) {
        $entries = @($tool.RequiredScopes) + @(@($tool.OptionalScopes) | ForEach-Object { @($_.scopes) })
        foreach ($entry in $entries) {
            foreach ($scope in @($entry)) {
                if ($scope -and $scopes -notcontains [string]$scope) { $scopes.Add([string]$scope) }
            }
        }
    }

    # Only ever request what a tool declares. Adding anything else - even a
    # read-only convenience scope - risks including something the tenant has
    # not consented, and sign-in is all-or-nothing: one un-consented scope
    # walls the whole request.
    #
    # Manifests are already validated as read-only, but filter again here so
    # the request itself can never widen beyond reads.
    return @(Select-SightlineReadOnlyScope -Scopes @($scopes))
}
