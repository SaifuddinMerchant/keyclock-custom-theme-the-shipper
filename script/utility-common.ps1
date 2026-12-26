# Run the AWS CLI, throw on failure, and return parsed JSON or raw text.
function Invoke-Aws {
    param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Arguments, [switch]$Raw)
    $output = & aws @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "AWS CLI failed: aws $($Arguments -join ' ')`n$($output -join "`n")" }
    $result = ($output -join "`n").Trim()
    if ($Raw) { return $result }
    if (-not $result -or $result -eq 'None') { return $null }
    return ($result | ConvertFrom-Json -Depth 100)
}

# Write UTF-8 JSON to the deployment working directory and return an AWS CLI file reference.
function Write-JsonFile([string]$Name, $Object) {
    $path = Join-Path $script:workingDirectory $Name
    $Object | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $path -Encoding utf8NoBOM
    return ('file://' + ($path.Replace('\','/')))
}

# Write a timestamped event to the console and append it to the configured log.
# Keep passwords and secret values out of event messages.
function Write-Event {
    param([ValidateSet('INFO','CREATE','DELETE','SUCCESS','WARN','ERROR')][string]$Level, [string]$Message)
    $line = "[$([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))] [$Level] $Message"
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

# Write deployment state to a temporary file before replacing the configured state file.
function Save-State {
    $parent = Split-Path -Parent $StatePath
    if ($parent -and !(Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $tmp = "$StatePath.tmp"
    $script:state | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $StatePath -Force
}

# Look up a resource by name in the deployment state. Missing resources return null.
function Get-Resource([string]$Name) {
    return $script:state.resources[$Name]
}

# Record a resource in state, save it for cleanup, and log its identifier.
function Set-Resource([string]$Name, $Value) {
    $script:state.resources[$Name] = $Value
    Save-State
    Write-Event 'CREATE' "$Name : $($Value -join ', ')"
}

# Generate a bootstrap password using the system's cryptographic random number generator.
function Generate-Password {
    $bytes = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','A').Replace('/','B')
}
