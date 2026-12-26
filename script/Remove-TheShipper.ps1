# On Windows, run this in PowerShell 7 to allow scripts for the current session only:
# Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
# Then run: ./script/Remove-TheShipper.ps1
# Run with an explicit state path: ./script/Remove-TheShipper.ps1 -StatePath ./deployment-state.json
# Requires PowerShell 7+ and AWS CLI configured for the deployment account.
#Requires -Version 7.0
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$StatePath = (Join-Path $PSScriptRoot '../deployment-state.json'),
    [string]$LogPath = (Join-Path $PSScriptRoot '../deployment-events.log')
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'utility-common.ps1')

if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
    throw 'AWS CLI is required.'
}
if (!(Test-Path -LiteralPath $StatePath)) {
    Write-Host 'No deployment state file exists; nothing to remove.'
    return
}
$script:state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable
if ($script:state.schemaVersion -ne 1 -or !$script:state.region -or !$script:state.accountId) {
    throw 'State file is invalid or incomplete; refusing cleanup.'
}
$regionArguments = @('--region', $script:state.region)
$identity = Invoke-Aws (@('sts','get-caller-identity','--output','json') + $regionArguments)
if ([string]$identity.Account -ne [string]$script:state.accountId) {
    throw 'AWS account does not match state file; refusing cleanup.'
}
$script:failures = [System.Collections.Generic.List[string]]::new()

# Save cleanup progress after a successful delete or a confirmed missing resource.
function Invoke-Remove {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Label,[string[]]$Arguments,[string]$StateKey,[switch]$AllowMissing,[string]$RetryPattern)
    if (!$Arguments -or ($StateKey -and !(Get-Resource $StateKey))) {
        return
    }
    if (!$PSCmdlet.ShouldProcess($Label, 'Remove')) {
        return
    }
    Write-Event 'INFO' "Deleting $Label"
    for ($attempt = 1; $attempt -le 12; $attempt++) {
        $out = & aws @Arguments @regionArguments 2>&1
        $exitCode = $LASTEXITCODE
        $message = $out -join ' '
        if ($exitCode -eq 0 -or !$RetryPattern -or $message -notmatch $RetryPattern -or $attempt -eq 12) {
            break
        }
        Start-Sleep -Seconds 5
    }
    if ($exitCode -ne 0) {
        if ($AllowMissing -and $message -match 'NotFound|NotFoundException|NoSuch|does not exist|not exist|InvalidGroup.NotFound|LoadBalancerNotFound|TargetGroupNotFound|ListenerNotFound|ResourceNotFound|CertificateNotFound|EntityAlreadyDeleted|ServiceNotFound') {
            Write-Event 'SUCCESS' "Already absent: $Label"
        } else {
            $script:failures.Add("$Label : $message")
            Write-Event 'ERROR' "Could not remove $Label : $message"
            return
        }
    }
    if ($StateKey) {
        $script:state.resources.Remove($StateKey)
        Save-State
    }
    Write-Event 'DELETE' "$Label removed"
}

# ECS deletes are asynchronous, so poll until the resource is absent or inactive.
function Wait-UntilGone([string]$Label,[string[]]$Arguments,[string]$MissingPattern,[int]$Retries=40) {
    for ($i = 0; $i -lt $Retries; $i++) {
        $out = & aws @Arguments @regionArguments 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -match $MissingPattern) {
            return $true
        }
        if ($LASTEXITCODE -eq 0) {
            $data = try { ($out -join "`n") | ConvertFrom-Json } catch { $null }
            if ($Label -eq 'ECS service' -and (!$data.services -or @($data.services | Where-Object { $_.status -ne 'INACTIVE' }).Count -eq 0)) {
                return $true
            }
            if ($Label -eq 'ECS cluster' -and (!$data.clusters -or @($data.clusters | Where-Object { $_.status -ne 'INACTIVE' }).Count -eq 0)) {
                return $true
            }
        }
        Start-Sleep -Seconds 5
    }
    $script:failures.Add("Timed out waiting for $Label deletion")
    return $false
}
$script:state.status = 'removing'
Save-State
Write-Event 'INFO' "Cleanup started: $($script:state.deploymentId); account $($script:state.accountId); region $($script:state.region)"
$resources = $script:state.resources

# Stop the Fargate service before removing resources its tasks use.
if (Get-Resource 'serviceName') {
    $clusterName = Get-Resource 'clusterName'
    $serviceName = Get-Resource 'serviceName'
    if ($PSCmdlet.ShouldProcess($serviceName,'Stop and delete ECS service')) {
        Write-Event 'INFO' "Deleting ECS service: $serviceName"
        $out = & aws ecs delete-service --cluster $clusterName --service $serviceName --force --output json @regionArguments 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'ServiceNotFound|ClusterNotFound|not found') {
            $script:failures.Add("Delete ECS service: $out")
        }
        elseif (Wait-UntilGone 'ECS service' @('ecs','describe-services','--cluster',$clusterName,'--services',$serviceName,'--output','json') 'ServiceNotFound|ClusterNotFound|not found' 60) {
            $resources.Remove('serviceName')
            $resources.Remove('serviceArn')
            Save-State
            Write-Event 'DELETE' "ECS service removed: $serviceName"
        }
    }
}

# State can contain a single task definition ARN or a list of revisions.
$taskArns = @((Get-Resource 'taskDefinitionArns')) + @((Get-Resource 'taskDefinitionArn')) | Where-Object { $_ } | Select-Object -Unique
foreach ($arn in $taskArns) {
    if ($PSCmdlet.ShouldProcess($arn,'Deregister ECS task definition')) {
        Write-Event 'INFO' "Deregistering ECS task definition: $arn"
        $out = & aws ecs deregister-task-definition --task-definition $arn --output json @regionArguments 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'not found|ClientException|Unable to describe task definition') {
            $script:failures.Add("Deregister task definition $arn : $out")
        } else {
            $resources.taskDefinitionArns = @((Get-Resource 'taskDefinitionArns') | Where-Object { $_ -and $_ -ne $arn })
            if ((Get-Resource 'taskDefinitionArn') -eq $arn) {
                $resources.Remove('taskDefinitionArn')
            }
            Save-State
            Write-Event 'DELETE' "ECS task definition deregistered: $arn"
        }
    }
}
if ($resources.Contains('taskDefinitionArns') -and @($resources.taskDefinitionArns).Count -eq 0) {
    $resources.Remove('taskDefinitionArns')
    Save-State
}

if ((Get-Resource 'clusterName') -and !(Get-Resource 'serviceName')) {
    $clusterName = Get-Resource 'clusterName'
    if ($PSCmdlet.ShouldProcess($clusterName,'Delete ECS cluster')) {
        Write-Event 'INFO' "Deleting ECS cluster: $clusterName"
        $out = & aws ecs delete-cluster --cluster $clusterName --output json @regionArguments 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'ClusterNotFound|not found') {
            $script:failures.Add("Delete ECS cluster: $out")
        }
        elseif (Wait-UntilGone 'ECS cluster' @('ecs','describe-clusters','--clusters',$clusterName,'--output','json') 'ClusterNotFound|not found') {
            $resources.Remove('clusterName')
            $resources.Remove('clusterArn')
            Save-State
            Write-Event 'DELETE' "ECS cluster removed: $clusterName"
        }
    }
}

if (Get-Resource 'serviceName') {
    throw 'ECS service still exists; cleanup stopped to avoid removing resources under a running task. Retry cleanup.'
}

# Remove the listener and load balancer before deleting the target group and certificate.
Invoke-Remove 'HTTPS listener' @('elbv2','delete-listener','--listener-arn',(Get-Resource 'listenerArn')) 'listenerArn' -AllowMissing

if (Get-Resource 'albArn') {
    $albArn = Get-Resource 'albArn'
    if ($PSCmdlet.ShouldProcess($albArn,'Delete load balancer')) {
        Write-Event 'INFO' "Deleting application load balancer: $albArn"
        $out = & aws elbv2 delete-load-balancer --load-balancer-arn $albArn @regionArguments 2>&1
        if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'LoadBalancerNotFound') {
            $script:failures.Add("Delete ALB: $out")
        }
        else {
            $out = & aws elbv2 wait load-balancers-deleted --load-balancer-arns $albArn @regionArguments 2>&1
            if ($LASTEXITCODE -ne 0) {
                $script:failures.Add("Wait for ALB deletion: $out")
            }
            else {
                $resources.Remove('albArn')
                $resources.Remove('albDnsName')
                Save-State
                Write-Event 'DELETE' "Application load balancer removed: $albArn"
            }
        }
    }
}

if (!(Get-Resource 'albArn')) {
    Invoke-Remove 'Target group' @('elbv2','delete-target-group','--target-group-arn',(Get-Resource 'targetGroupArn')) 'targetGroupArn' -AllowMissing

    # ACM can briefly report the certificate as in use after the ALB is gone.
    Invoke-Remove 'ACM certificate' @('acm','delete-certificate','--certificate-arn',(Get-Resource 'certificateArn')) 'certificateArn' -AllowMissing -RetryPattern 'ResourceInUseException'
}

# Remove the task ingress rule that references the load balancer security group.
if ((Get-Resource 'taskSecurityGroupId') -and (Get-Resource 'albSecurityGroupId') -and $PSCmdlet.ShouldProcess((Get-Resource 'taskSecurityGroupId'),'Revoke ALB-source ingress')) {
    Write-Event 'INFO' "Revoking ALB ingress reference from task security group: $(Get-Resource 'taskSecurityGroupId')"
    $out = & aws ec2 revoke-security-group-ingress --group-id (Get-Resource 'taskSecurityGroupId') --protocol tcp --port 8080 --source-group (Get-Resource 'albSecurityGroupId') @regionArguments 2>&1
    if ($LASTEXITCODE -ne 0 -and ($out -join ' ') -notmatch 'InvalidPermission.NotFound|InvalidGroup.NotFound') {
        $script:failures.Add("Revoke ALB-source ingress: $out")
        Write-Event 'ERROR' "Failed to revoke ALB-source ingress: $out"
    }
    else {
        Write-Event 'DELETE' 'Task security group ALB-source ingress revoked (or already absent)'
    }
}

# ECS and load balancer network interfaces can take time to detach.
function Remove-SecurityGroupRetry([string]$Key) {
    $groupId = Get-Resource $Key
    if (!$groupId -or !$PSCmdlet.ShouldProcess($groupId,'Delete security group')) {
        return
    }
    Write-Event 'INFO' "Deleting security group: $groupId"
    for ($attempt = 1; $attempt -le 60; $attempt++) {
        $output = & aws ec2 delete-security-group --group-id $groupId @regionArguments 2>&1
        if ($LASTEXITCODE -eq 0 -or ($output -join ' ') -match 'InvalidGroup.NotFound') {
            $script:state.resources.Remove($Key)
            Save-State
            Write-Event 'DELETE' "Security group removed: $groupId"
            return
        }
        $message = $output -join ' '
        if ($message -notmatch 'DependencyViolation|InvalidGroup.InUse') {
            $script:failures.Add("Delete SG $groupId : $message")
            Write-Event 'ERROR' "Security group deletion failed: $groupId : $message"
            return
        }
        if ($attempt -eq 60) {
            $script:failures.Add("Timed out deleting SG $groupId (AWS still reports dependencies). Retry cleanup.")
            Write-Event 'ERROR' "Timed out deleting security group: $groupId"
            return
        }
        Start-Sleep -Seconds 10
    }
}
Remove-SecurityGroupRetry 'taskSecurityGroupId'
Remove-SecurityGroupRetry 'albSecurityGroupId'

# Permanently delete the bootstrap password for this temporary deployment.
Invoke-Remove 'Administrator password secret' @('secretsmanager','delete-secret','--secret-id',(Get-Resource 'adminSecretArn'),'--force-delete-without-recovery') 'adminSecretArn' -AllowMissing
if (!(Get-Resource 'adminSecretArn') -and (Get-Resource 'adminSecretName')) {
    $resources.Remove('adminSecretName')
    Save-State
}

# Detach policies before deleting roles and managed policies.
if ((Get-Resource 'taskRoleName') -and (Get-Resource 'taskPolicyArn')) {
    Invoke-Remove 'Detach task S3 policy' @('iam','detach-role-policy','--role-name',(Get-Resource 'taskRoleName'),'--policy-arn',(Get-Resource 'taskPolicyArn')) '' -AllowMissing
}
if (Get-Resource 'taskPolicyArn') {
    Invoke-Remove 'Task S3 policy' @('iam','delete-policy','--policy-arn',(Get-Resource 'taskPolicyArn')) 'taskPolicyArn' -AllowMissing
}
if (Get-Resource 'taskRoleName') {
    Invoke-Remove 'Task role' @('iam','delete-role','--role-name',(Get-Resource 'taskRoleName')) 'taskRoleName' -AllowMissing
    if (!(Get-Resource 'taskRoleName')) {
        $resources.Remove('taskRoleArn')
        Save-State
    }
}
if ((Get-Resource 'executionRoleName') -and (Get-Resource 'executionSecretPolicyArn')) {
    Invoke-Remove 'Detach execution Secrets Manager policy' @('iam','detach-role-policy','--role-name',(Get-Resource 'executionRoleName'),'--policy-arn',(Get-Resource 'executionSecretPolicyArn')) '' -AllowMissing
}
if (Get-Resource 'executionSecretPolicyArn') {
    Invoke-Remove 'Execution Secrets Manager policy' @('iam','delete-policy','--policy-arn',(Get-Resource 'executionSecretPolicyArn')) 'executionSecretPolicyArn' -AllowMissing
}
if (Get-Resource 'executionRoleName') {
    Invoke-Remove 'Detach ECS execution policy' @('iam','detach-role-policy','--role-name',(Get-Resource 'executionRoleName'),'--policy-arn','arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy') '' -AllowMissing
    Invoke-Remove 'ECS execution role' @('iam','delete-role','--role-name',(Get-Resource 'executionRoleName')) 'executionRoleName' -AllowMissing
    if (!(Get-Resource 'executionRoleName')) {
        $resources.Remove('executionRoleArn')
        Save-State
    }
}

Invoke-Remove 'Init log group' @('logs','delete-log-group','--log-group-name',(Get-Resource 'initLogGroup')) 'initLogGroup' -AllowMissing
Invoke-Remove 'Keycloak log group' @('logs','delete-log-group','--log-group-name',(Get-Resource 'keycloakLogGroup')) 'keycloakLogGroup' -AllowMissing

# Delete the recorded theme object before attempting to delete its bucket.
if ((Get-Resource 'bucketName') -and (Get-Resource 'themeKey')) {
    Invoke-Remove 'S3 theme archive' @('s3api','delete-object','--bucket',(Get-Resource 'bucketName'),'--key',(Get-Resource 'themeKey')) 'themeKey' -AllowMissing
}
Invoke-Remove 'S3 theme bucket' @('s3api','delete-bucket','--bucket',(Get-Resource 'bucketName')) 'bucketName' -AllowMissing

# Keep failed resource IDs in state so cleanup can resume.
foreach ($key in @('vpcId','subnetIds')) {
    $resources.Remove($key)
}
if ($script:failures.Count -eq 0 -and $resources.Count -eq 0 -and !$WhatIfPreference) {
    Remove-Item -LiteralPath $StatePath -Force
    Write-Event 'SUCCESS' 'Deployment resources removed successfully; state file deleted.'
} else {
    $script:state.status = 'cleanup-incomplete'
    $script:state.cleanupErrors = @($script:failures)
    Save-State
    Write-Event 'WARN' "Cleanup incomplete or simulated. State preserved: $StatePath"
    foreach ($failure in $script:failures) {
        Write-Warning $failure
    }
    if ($script:failures.Count -gt 0) {
        exit 1
    }
}
