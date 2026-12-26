# On Windows, run this in PowerShell 7 to allow scripts for the current session only:
# Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
# Then run: ./script/Deploy-TheShipper.ps1  (defaults to us-east-1)
# Or: ./script/Deploy-TheShipper.ps1 -Region us-west-2 -AdminUsername admin
# Requires configured AWS credentials, AWS CLI v2, OpenSSL, tar, and PowerShell 7+.
#Requires -Version 7.0
[CmdletBinding()]
param(
    [string]$Region = 'us-east-1',
    [string]$AdminUsername = 'admin',
    [string]$StatePath = (Join-Path $PSScriptRoot '../deployment-state.json'),
    [string]$LogPath = (Join-Path $PSScriptRoot '../deployment-events.log')
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'utility-common.ps1')

. (Join-Path $PSScriptRoot 'deploy-build.ps1')
. (Join-Path $PSScriptRoot 'deploy-infra.ps1')
. (Join-Path $PSScriptRoot 'deploy-ecs.ps1')

$projectRoot = Split-Path -Parent $PSScriptRoot
$id = [guid]::NewGuid().ToString('N').Substring(0,10)
$prefix = "shipper-$id"
$script:workingDirectory = Join-Path ([System.IO.Path]::GetTempPath()) "shipper-$id"
$key = 'the-shipper-theme.tar.gz'
$themeArchive = Join-Path $script:workingDirectory $key
$keycloakImage = 'quay.io/keycloak/keycloak:26.8.4'
$script:state = $null
try {
    New-Item -ItemType Directory -Path $script:workingDirectory -Force | Out-Null
    $build = Invoke-DeployBuild -Region $Region -StatePath $StatePath -ProjectRoot $projectRoot -ThemeArchive $themeArchive

    $script:state = [ordered]@{
        schemaVersion = 1; deploymentId = $id; region = $Region; accountId = $build.AccountId
        createdUtc = [DateTime]::UtcNow.ToString('o'); status = 'creating'
        keycloak = @{ username = $AdminUsername; image = $keycloakImage }
        resources = [ordered]@{}
    }
    Save-State
    Write-Event 'INFO' "Deployment started: $id; account $($build.AccountId); region $Region"
    Write-Host 'Administrator password is held in Secrets Manager and will be printed after deployment succeeds.'

    Invoke-DeployInfra -Region $Region -AccountId $build.AccountId -Prefix $prefix -VpcId $build.VpcId `
        -SubnetIds $build.SubnetIds -WorkingDirectory $script:workingDirectory -ThemeArchive $themeArchive
    Invoke-DeployEcs -StatePath $StatePath

    $dnsName = Get-Resource 'albDnsName'
    $adminSecretArn = Get-Resource 'adminSecretArn'
    $script:state.status = 'ready'; Save-State
    Write-Event 'SUCCESS' "Deployment ready: https://$dnsName/"
    Write-Host "Keycloak URL: https://$dnsName/" -ForegroundColor Green
    Write-Host "Admin console: https://$dnsName/admin/"
    Write-Host "Admin username: $AdminUsername"
    # Display the requested password only after deployment succeeds; do not record it in state.
    $adminPassword = Invoke-Aws @('secretsmanager','get-secret-value','--secret-id',$adminSecretArn,'--query','SecretString','--output','text') -Raw
    Write-Host "Admin password: $adminPassword" -ForegroundColor Yellow
    Write-Host "Admin password secret ARN: $($adminSecretArn)"
    $adminPassword = $null
    Write-Host "State file: $StatePath"
    Write-Host "Event log: $LogPath"
    Write-Warning 'Self-signed HTTPS certificate: browsers will warn; this deployment is for testing only.'
}
catch {
    if ($null -eq $script:state) { throw }
    $script:state.status = 'failed'; $script:state.lastError = $_.Exception.Message; Save-State
    Write-Event 'ERROR' "Deployment failed: $($_.Exception.Message)"
    Write-Error "Deployment failed: $($_.Exception.Message)`nState preserved at $StatePath. Run script/Remove-TheShipper.ps1 to clean up." -ErrorAction Continue
    exit 1
}
finally {
    if ($script:workingDirectory -and (Test-Path $script:workingDirectory)) { Remove-Item $script:workingDirectory -Recurse -Force }
}
