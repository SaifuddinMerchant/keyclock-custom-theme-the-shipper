# Run: pwsh ./Remove-TheShipper.ps1
# Run with an explicit state path: pwsh ./Remove-TheShipper.ps1 -StatePath ./deployment-state.json
# Requires PowerShell 7+ and AWS CLI configured for the deployment account.
#Requires -Version 7.0
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$StatePath = (Join-Path $PSScriptRoot 'deployment-state.json'),
    [string]$LogPath = (Join-Path $PSScriptRoot 'deployment-events.log')
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (-not (Get-Command aws -ErrorAction SilentlyContinue)) { throw 'AWS CLI is required.' }
if (!(Test-Path -LiteralPath $StatePath)) { Write-Host 'No deployment state file exists; nothing to remove.'; return }
$script:state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable
if ($script:state.schemaVersion -ne 1 -or !$script:state.region -or !$script:state.accountId) { throw 'State file is invalid or incomplete; refusing cleanup.' }
$env:AWS_DEFAULT_REGION = $script:state.region
$identityOut = & aws sts get-caller-identity --output json 2>&1
if ($LASTEXITCODE -ne 0) { throw "Unable to verify AWS identity: $identityOut" }
$identity = ($identityOut -join "`n") | ConvertFrom-Json
if ([string]$identity.Account -ne [string]$script:state.accountId) { throw 'AWS account does not match state file; refusing cleanup.' }
$script:failures = [System.Collections.Generic.List[string]]::new()
# Record each cleanup action to the console and an append-only local event log.
function Write-Event {
    param([ValidateSet('INFO','CREATE','DELETE','SUCCESS','WARN','ERROR')][string]$Level, [string]$Message)
    $line = "[$([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))] [$Level] $Message"
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}
function Save-State {
    $tmp = "$StatePath.tmp"
    $script:state | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $StatePath -Force
}
function Value([string]$Key) { return $script:state.resources[$Key] }
function Invoke-Remove {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Label,[string[]]$Arguments,[string]$StateKey,[switch]$AllowMissing)
    if (!$Arguments -or ($StateKey -and !(Value $StateKey))) { return }
    if (!$PSCmdlet.ShouldProcess($Label, 'Remove')) { return }
    Write-Event 'INFO' "Deleting $Label"
    $out = & aws @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        $message = ($out -join ' ')
        if ($AllowMissing -and $message -match 'NotFound|NotFoundException|NoSuch|does not exist|not exist|InvalidGroup.NotFound|LoadBalancerNotFound|TargetGroupNotFound|ListenerNotFound|ResourceNotFound|CertificateNotFound|EntityAlreadyDeleted|ServiceNotFound') {
            Write-Event 'SUCCESS' "Already absent: $Label"
        } else {
            $script:failures.Add("$Label : $message"); Write-Event 'ERROR' "Could not remove $Label : $message"; return
        }
    }
    if ($StateKey) { $script:state.resources.Remove($StateKey); Save-State }
    Write-Event 'DELETE' "$Label removed"
}
function Wait-UntilGone([string]$Label,[string[]]$Arguments,[string]$MissingPattern,[int]$Retries=40) {
    for ($i=0; $i -lt $Retries; $i++) {
        $out = & aws @Arguments 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -match $MissingPattern) { return $true }
        if ($LASTEXITCODE -eq 0) {
            $data = try { ($out -join "`n") | ConvertFrom-Json } catch { $null }
            if ($Label -eq 'ECS service' -and (!$data.services -or @($data.services | Where-Object { $_.status -ne 'INACTIVE' }).Count -eq 0)) { return $true }
            if ($Label -eq 'ECS cluster' -and (!$data.clusters -or @($data.clusters | Where-Object { $_.status -ne 'INACTIVE' }).Count -eq 0)) { return $true }
        }
        Start-Sleep -Seconds 5
    }
    $script:failures.Add("Timed out waiting for $Label deletion")
    return $false
}
$script:state.status = 'removing'; Save-State
Write-Event 'INFO' "Cleanup started: $($script:state.deploymentId); account $($script:state.accountId); region $($script:state.region)"
$r = $script:state.resources

# Delete ECS Service: stop the single Fargate task before removing networking.
if (Value 'serviceName') {
    $clusterName = Value 'clusterName'; $serviceName = Value 'serviceName'
    if ($PSCmdlet.ShouldProcess($serviceName,'Stop and delete ECS service')) {
        Write-Event 'INFO' "Deleting ECS service: $serviceName"
        $out = & aws ecs delete-service --cluster $clusterName --service $serviceName --force --output json 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'ServiceNotFound|ClusterNotFound|not found') { $script:failures.Add("Delete ECS service: $out") }
        elseif (Wait-UntilGone 'ECS service' @('ecs','describe-services','--cluster',$clusterName,'--services',$serviceName,'--output','json') 'ServiceNotFound|ClusterNotFound|not found' 60) {
            $r.Remove('serviceName'); $r.Remove('serviceArn'); Save-State
            Write-Event 'DELETE' "ECS service removed: $serviceName"
        }
    }
}

# Deregister Task Definitions: remove all revisions created by deployment and image repair.
$taskArns = @((Value 'taskDefinitionArns')) + @((Value 'taskDefinitionArn')) | Where-Object { $_ } | Select-Object -Unique
foreach ($arn in $taskArns) {
    if ($PSCmdlet.ShouldProcess($arn,'Deregister ECS task definition')) {
        Write-Event 'INFO' "Deregistering ECS task definition: $arn"
        $out = & aws ecs deregister-task-definition --task-definition $arn --output json 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'not found|ClientException|Unable to describe task definition') {
            $script:failures.Add("Deregister task definition $arn : $out")
        } else {
            $r.taskDefinitionArns = @((Value 'taskDefinitionArns') | Where-Object { $_ -ne $arn })
            if ((Value 'taskDefinitionArn') -eq $arn) { $r.Remove('taskDefinitionArn') }
            Save-State
            Write-Event 'DELETE' "ECS task definition deregistered: $arn"
        }
    }
}
if ($r.Contains('taskDefinitionArns') -and @($r.taskDefinitionArns).Count -eq 0) { $r.Remove('taskDefinitionArns'); Save-State }

# Delete ECS Cluster: remove the serverless container grouping after service shutdown.
if ((Value 'clusterName') -and !(Value 'serviceName')) {
    $clusterName = Value 'clusterName'
    if ($PSCmdlet.ShouldProcess($clusterName,'Delete ECS cluster')) {
        Write-Event 'INFO' "Deleting ECS cluster: $clusterName"
        $out = & aws ecs delete-cluster --cluster $clusterName --output json 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'ClusterNotFound|not found') { $script:failures.Add("Delete ECS cluster: $out") }
        elseif (Wait-UntilGone 'ECS cluster' @('ecs','describe-clusters','--clusters',$clusterName,'--output','json') 'ClusterNotFound|not found') {
            $r.Remove('clusterName'); $r.Remove('clusterArn'); Save-State
            Write-Event 'DELETE' "ECS cluster removed: $clusterName"
        }
    }
}

if (Value 'serviceName') { throw 'ECS service still exists; cleanup stopped to avoid removing resources under a running task. Retry cleanup.' }

# Delete HTTPS Listener: release its certificate and load-balancer dependency.
Invoke-Remove 'HTTPS listener' @('elbv2','delete-listener','--listener-arn',(Value 'listenerArn')) 'listenerArn' -AllowMissing

# Delete ALB: remove the internet-facing entry point before network security groups.
if (Value 'albArn') {
    $albArn = Value 'albArn'
    if ($PSCmdlet.ShouldProcess($albArn,'Delete load balancer')) {
        Write-Event 'INFO' "Deleting application load balancer: $albArn"
        $out = & aws elbv2 delete-load-balancer --load-balancer-arn $albArn 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'LoadBalancerNotFound') { $script:failures.Add("Delete ALB: $out") }
        else {
            $out = & aws elbv2 wait load-balancers-deleted --load-balancer-arns $albArn 2>&1
            if ($LASTEXITCODE -ne 0) { $script:failures.Add("Wait for ALB deletion: $out") }
            else { $r.Remove('albArn'); $r.Remove('albDnsName'); Save-State; Write-Event 'DELETE' "Application load balancer removed: $albArn" }
        }
    }
}

# Delete Target Group: remove Keycloak's HTTP target configuration after the ALB.
Invoke-Remove 'Target group' @('elbv2','delete-target-group','--target-group-arn',(Value 'targetGroupArn')) 'targetGroupArn' -AllowMissing

# Delete Certificate: remove only the imported self-signed ACM certificate.
Invoke-Remove 'ACM certificate' @('acm','delete-certificate','--certificate-arn',(Value 'certificateArn')) 'certificateArn' -AllowMissing

# Release Security Group Dependencies: remove the task ingress rule that references the ALB group.
# Wait until AWS has detached ECS/ALB network interfaces before deleting either group.
if ((Value 'taskSecurityGroupId') -and (Value 'albSecurityGroupId') -and $PSCmdlet.ShouldProcess((Value 'taskSecurityGroupId'),'Revoke ALB-source ingress')) {
    Write-Event 'INFO' "Revoking ALB ingress reference from task security group: $(Value 'taskSecurityGroupId')"
    $out = & aws ec2 revoke-security-group-ingress --group-id (Value 'taskSecurityGroupId') --protocol tcp --port 8080 --source-group (Value 'albSecurityGroupId') 2>&1
    if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'InvalidPermission.NotFound|InvalidGroup.NotFound') {
        $script:failures.Add("Revoke ALB-source ingress: $out"); Write-Event 'ERROR' "Failed to revoke ALB-source ingress: $out"
    } else { Write-Event 'DELETE' 'Task security group ALB-source ingress revoked (or already absent)' }
}
function Remove-SecurityGroupRetry([string]$Key) {
    $groupId = Value $Key
    if (!$groupId -or !$PSCmdlet.ShouldProcess($groupId,'Delete security group')) { return }
    Write-Event 'INFO' "Deleting security group: $groupId"
    for ($attempt=1; $attempt -le 60; $attempt++) {
        $output = & aws ec2 delete-security-group --group-id $groupId 2>&1
        if ($LASTEXITCODE -eq 0 -or ($output -join ' ') -match 'InvalidGroup.NotFound') {
            $script:state.resources.Remove($Key); Save-State; Write-Event 'DELETE' "Security group removed: $groupId"; return
        }
        $message = $output -join ' '
        if ($message -notmatch 'DependencyViolation|InvalidGroup.InUse') {
            $script:failures.Add("Delete SG $groupId : $message"); Write-Event 'ERROR' "Security group deletion failed: $groupId : $message"; return
        }
        if ($attempt -eq 60) {
            $script:failures.Add("Timed out deleting SG $groupId (AWS still reports dependencies). Retry cleanup."); Write-Event 'ERROR' "Timed out deleting security group: $groupId"; return
        }
        Start-Sleep -Seconds 10
    }
}
# Delete Security Groups: delete the task group first, then the ALB group after references clear.
Remove-SecurityGroupRetry 'taskSecurityGroupId'
Remove-SecurityGroupRetry 'albSecurityGroupId'

# Delete Administrator Secret: permanently remove the deployment-created password.
# Force deletion avoids a recovery window for this disposable testing environment.
Invoke-Remove 'Administrator password secret' @('secretsmanager','delete-secret','--secret-id',(Value 'adminSecretArn'),'--force-delete-without-recovery') 'adminSecretArn' -AllowMissing
if (!(Value 'adminSecretArn') -and (Value 'adminSecretName')) { $r.Remove('adminSecretName'); Save-State }

# Delete IAM Policy and Roles: detach permissions before deleting dedicated identities.
if ((Value 'taskRoleName') -and (Value 'taskPolicyArn')) {
    Invoke-Remove 'Detach task S3 policy' @('iam','detach-role-policy','--role-name',(Value 'taskRoleName'),'--policy-arn',(Value 'taskPolicyArn')) '' -AllowMissing
}
if (Value 'taskPolicyArn') { Invoke-Remove 'Task S3 policy' @('iam','delete-policy','--policy-arn',(Value 'taskPolicyArn')) 'taskPolicyArn' -AllowMissing }
if (Value 'taskRoleName') { Invoke-Remove 'Task role' @('iam','delete-role','--role-name',(Value 'taskRoleName')) 'taskRoleName' -AllowMissing; if (!(Value 'taskRoleName')) { $r.Remove('taskRoleArn'); Save-State } }
if ((Value 'executionRoleName') -and (Value 'executionSecretPolicyArn')) {
    Invoke-Remove 'Detach execution Secrets Manager policy' @('iam','detach-role-policy','--role-name',(Value 'executionRoleName'),'--policy-arn',(Value 'executionSecretPolicyArn')) '' -AllowMissing
}
if (Value 'executionSecretPolicyArn') { Invoke-Remove 'Execution Secrets Manager policy' @('iam','delete-policy','--policy-arn',(Value 'executionSecretPolicyArn')) 'executionSecretPolicyArn' -AllowMissing }
if (Value 'executionRoleName') {
    Invoke-Remove 'Detach ECS execution policy' @('iam','detach-role-policy','--role-name',(Value 'executionRoleName'),'--policy-arn','arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy') '' -AllowMissing
    Invoke-Remove 'ECS execution role' @('iam','delete-role','--role-name',(Value 'executionRoleName')) 'executionRoleName' -AllowMissing
    if (!(Value 'executionRoleName')) { $r.Remove('executionRoleArn'); Save-State }
}

# Delete Log Groups: remove the two deployment-specific CloudWatch destinations.
Invoke-Remove 'Init log group' @('logs','delete-log-group','--log-group-name',(Value 'initLogGroup')) 'initLogGroup' -AllowMissing
Invoke-Remove 'Keycloak log group' @('logs','delete-log-group','--log-group-name',(Value 'keycloakLogGroup')) 'keycloakLogGroup' -AllowMissing

# Delete S3 Object and Bucket: remove only the exact archive and bucket in state.
if ((Value 'bucketName') -and (Value 'themeKey')) {
    Invoke-Remove 'S3 theme archive' @('s3api','delete-object','--bucket',(Value 'bucketName'),'--key',(Value 'themeKey')) 'themeKey' -AllowMissing
}
Invoke-Remove 'S3 theme bucket' @('s3api','delete-bucket','--bucket',(Value 'bucketName')) 'bucketName' -AllowMissing

# Finalize cleanup: retain any failed identifiers for safe repeated cleanup attempts.
foreach ($key in @('vpcId','subnetIds')) { $r.Remove($key) }
if ($script:failures.Count -eq 0 -and $r.Count -eq 0 -and !$WhatIfPreference) {
    Remove-Item -LiteralPath $StatePath -Force
    Write-Event 'SUCCESS' 'Deployment resources removed successfully; state file deleted.'
} else {
    $script:state.status = 'cleanup-incomplete'; $script:state.cleanupErrors = @($script:failures); Save-State
    Write-Event 'WARN' "Cleanup incomplete or simulated. State preserved: $StatePath"
    foreach ($failure in $script:failures) { Write-Warning $failure }
    if ($script:failures.Count -gt 0) { exit 1 }
}
