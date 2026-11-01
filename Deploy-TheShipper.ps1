# Run: pwsh ./Deploy-TheShipper.ps1  (defaults to us-east-1)
# Or:  pwsh ./Deploy-TheShipper.ps1 -Region us-west-2 -AdminUsername admin
# Requires configured AWS credentials, AWS CLI v2, OpenSSL, tar, and PowerShell 7+.
#Requires -Version 7.0
[CmdletBinding()]
param(
    [string]$Region = 'us-east-1',
    [string]$AdminUsername = 'admin',
    [string]$StatePath = (Join-Path $PSScriptRoot 'deployment-state.json'),
    [string]$LogPath = (Join-Path $PSScriptRoot 'deployment-events.log')
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Log each infrastructure operation to the console and an append-only local event file.
# Passwords and secret values must never be passed to this function.
function Write-Event {
    param([ValidateSet('INFO','CREATE','DELETE','SUCCESS','WARN','ERROR')][string]$Level, [string]$Message)
    $line = "[$([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))] [$Level] $Message"
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}
function Invoke-Aws {
    param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Arguments, [switch]$Raw)
    $output = & aws @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "AWS CLI failed: aws $($Arguments -join ' ')`n$($output -join "`n")" }
    $result = ($output -join "`n").Trim()
    if ($Raw) { return $result }
    if (-not $result -or $result -eq 'None') { return $null }
    return ($result | ConvertFrom-Json -Depth 100)
}
function Save-State {
    $parent = Split-Path -Parent $StatePath
    if ($parent -and !(Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $tmp = "$StatePath.tmp"
    $script:state | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $StatePath -Force
}
function Set-Resource([string]$Name, $Value) {
    $script:state.resources[$Name] = $Value
    Save-State
    Write-Event 'CREATE' "$Name : $($Value -join ', ')"
}
function Write-JsonFile([string]$Name, $Object) {
    $path = Join-Path $script:workingDirectory $Name
    $Object | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $path -Encoding utf8NoBOM
    return ('file://' + ($path.Replace('\','/')))
}
function New-Password {
    $bytes = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','A').Replace('/','B')
}

# Verify required tools and ensure this run will not overwrite an existing deployment.
foreach ($tool in @('aws','openssl','tar')) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Required executable is missing: $tool" }
}
if (Test-Path -LiteralPath $StatePath) { throw "State file already exists: $StatePath. Remove or recover that deployment first." }
if (-not (Test-Path (Join-Path $PSScriptRoot 'the-shipper-theme.tar.gz'))) { throw 'Missing the-shipper-theme.tar.gz beside the deployment script.' }

# Verify the selected region and AWS identity before making changes.
if (-not $Region) { throw 'Specify -Region or configure an AWS CLI default region.' }
$env:AWS_DEFAULT_REGION = $Region
$identity = Invoke-Aws @('sts','get-caller-identity','--output','json')
$regionInfo = Invoke-Aws @('ec2','describe-regions','--region-names',$Region,'--output','json')
if (-not $regionInfo.Regions) { throw "Invalid region: $Region" }
$id = [guid]::NewGuid().ToString('N').Substring(0,10)
$prefix = "shipper-$id"
$script:workingDirectory = Join-Path ([System.IO.Path]::GetTempPath()) "shipper-$id"
New-Item -ItemType Directory -Path $script:workingDirectory -Force | Out-Null
$script:state = [ordered]@{
    schemaVersion = 1; deploymentId = $id; region = $Region; accountId = [string]$identity.Account
    createdUtc = [DateTime]::UtcNow.ToString('o'); status = 'creating'
    keycloak = @{ username = $AdminUsername; image = 'quay.io/keycloak/keycloak:26.8.1' }
    resources = [ordered]@{}
}
Save-State
Write-Event 'INFO' "Deployment started: $id; account $($identity.Account); region $Region"
Write-Host 'Administrator password is held in Secrets Manager and will be printed after deployment succeeds.'
try {
    Write-Event 'INFO' 'Discovering default VPC and public subnets'
    # Discover the existing default VPC and at least two public subnets in different AZs.
    $vpcs = Invoke-Aws @('ec2','describe-vpcs','--filters','Name=isDefault,Values=true','--output','json')
    if (@($vpcs.Vpcs).Count -ne 1) { throw 'A single default VPC is required in the chosen region.' }
    $vpcId = $vpcs.Vpcs[0].VpcId
    $subnets = Invoke-Aws @('ec2','describe-subnets','--filters',"Name=vpc-id,Values=$vpcId",'--output','json')
    $public = @()
    foreach ($s in $subnets.Subnets) {
        $table = Invoke-Aws @('ec2','describe-route-tables','--filters',"Name=association.subnet-id,Values=$($s.SubnetId)",'--output','json')
        if (@($table.RouteTables).Count -eq 0) {
            $table = Invoke-Aws @('ec2','describe-route-tables','--filters',"Name=vpc-id,Values=$vpcId",'Name=association.main,Values=true','--output','json')
        }
        $hasIgw = @($table.RouteTables | ForEach-Object { $_.Routes } | Where-Object { $_.DestinationCidrBlock -eq '0.0.0.0/0' -and $_.GatewayId -like 'igw-*' }).Count -gt 0
        if ($hasIgw) { $public += $s }
    }
    $selected = @($public | Sort-Object AvailabilityZone, SubnetId | Group-Object AvailabilityZone | ForEach-Object { $_.Group[0] })
    if ($selected.Count -lt 2) { throw 'The default VPC must contain two public subnets in distinct availability zones with routes to an internet gateway.' }
    $subnetIds = @($selected | Select-Object -First 2 | ForEach-Object { $_.SubnetId })
    Set-Resource 'vpcId' $vpcId
    Set-Resource 'subnetIds' $subnetIds

    Write-Event 'INFO' 'Creating S3 theme storage'
    # Create S3 Bucket: store the compressed theme independently of task restarts.
    $bucket = "$prefix-$($identity.Account)-$Region".ToLowerInvariant()
    if ($Region -eq 'us-east-1') { Invoke-Aws @('s3api','create-bucket','--bucket',$bucket,'--output','json') | Out-Null }
    else { Invoke-Aws @('s3api','create-bucket','--bucket',$bucket,'--create-bucket-configuration',"LocationConstraint=$Region",'--output','json') | Out-Null }
    Set-Resource 'bucketName' $bucket
    Invoke-Aws @('s3api','put-public-access-block','--bucket',$bucket,'--public-access-block-configuration','BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true') | Out-Null
    $key = 'the-shipper-theme.tar.gz'
    Invoke-Aws @('s3api','put-object','--bucket',$bucket,'--key',$key,'--body',(Join-Path $PSScriptRoot $key),'--output','json') | Out-Null
    Set-Resource 'themeKey' $key

    Write-Event 'INFO' 'Creating administrator secret in Secrets Manager'
    # Create Administrator Secret: store a random bootstrap password in Secrets Manager.
    # Only its ARN is recorded; ECS retrieves the value at container startup.
    $secretName = "$prefix-admin-password"
    $secretFile = Join-Path $script:workingDirectory 'admin-secret.txt'
    try {
        [System.IO.File]::WriteAllText($secretFile, (New-Password), [System.Text.UTF8Encoding]::new($false))
        $secret = Invoke-Aws @('secretsmanager','create-secret','--name',$secretName,'--description','Temporary The Shipper Keycloak bootstrap admin password','--secret-string',('file://' + $secretFile.Replace('\','/')),'--output','json')
        Set-Resource 'adminSecretArn' $secret.ARN
        Set-Resource 'adminSecretName' $secretName
    }
    finally {
        if (Test-Path -LiteralPath $secretFile) { Remove-Item -LiteralPath $secretFile -Force }
    }

    Write-Event 'INFO' 'Creating dedicated ECS IAM roles and policies'
    # Create IAM Roles: the execution role pulls images/logs; the task role reads one theme object.
    $trust = @{ Version='2012-10-17'; Statement=@(@{Effect='Allow';Principal=@{Service='ecs-tasks.amazonaws.com'};Action='sts:AssumeRole'}) }
    $trustFile = Write-JsonFile 'trust.json' $trust
    $execRoleName = "$prefix-exec"
    $execRole = Invoke-Aws @('iam','create-role','--role-name',$execRoleName,'--assume-role-policy-document',$trustFile,'--output','json')
    Set-Resource 'executionRoleName' $execRoleName
    Set-Resource 'executionRoleArn' $execRole.Role.Arn
    Invoke-Aws @('iam','attach-role-policy','--role-name',$execRoleName,'--policy-arn','arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy') | Out-Null
    # Allow the ECS execution role to retrieve only the bootstrap admin secret.
    $secretPolicyName = "$prefix-secret-read"
    $secretPolicyDoc = @{Version='2012-10-17';Statement=@(@{Effect='Allow';Action=@('secretsmanager:GetSecretValue');Resource=$secret.ARN})}
    $secretPolicy = Invoke-Aws @('iam','create-policy','--policy-name',$secretPolicyName,'--policy-document',(Write-JsonFile 'secret-policy.json' $secretPolicyDoc),'--output','json')
    Set-Resource 'executionSecretPolicyArn' $secretPolicy.Policy.Arn
    Invoke-Aws @('iam','attach-role-policy','--role-name',$execRoleName,'--policy-arn',$secretPolicy.Policy.Arn) | Out-Null
    $taskRoleName = "$prefix-task"
    $taskRole = Invoke-Aws @('iam','create-role','--role-name',$taskRoleName,'--assume-role-policy-document',$trustFile,'--output','json')
    Set-Resource 'taskRoleName' $taskRoleName
    Set-Resource 'taskRoleArn' $taskRole.Role.Arn
    $policyDoc = @{Version='2012-10-17';Statement=@(@{Effect='Allow';Action=@('s3:GetObject');Resource="arn:aws:s3:::$bucket/$key"})}
    $policyName = "$prefix-theme-read"
    $policy = Invoke-Aws @('iam','create-policy','--policy-name',$policyName,'--policy-document',(Write-JsonFile 's3-policy.json' $policyDoc),'--output','json')
    Set-Resource 'taskPolicyArn' $policy.Policy.Arn
    Invoke-Aws @('iam','attach-role-policy','--role-name',$taskRoleName,'--policy-arn',$policy.Policy.Arn) | Out-Null

    Write-Event 'INFO' 'Creating CloudWatch log groups'
    # Create CloudWatch Log Groups: keep init and Keycloak container output visible.
    $logInit = "/ecs/$prefix/init"; $logKeycloak = "/ecs/$prefix/keycloak"
    Invoke-Aws @('logs','create-log-group','--log-group-name',$logInit) | Out-Null
    Set-Resource 'initLogGroup' $logInit
    Invoke-Aws @('logs','create-log-group','--log-group-name',$logKeycloak) | Out-Null
    Set-Resource 'keycloakLogGroup' $logKeycloak
    foreach ($lg in @($logInit,$logKeycloak)) { Invoke-Aws @('logs','put-retention-policy','--log-group-name',$lg,'--retention-in-days','7') | Out-Null }

    Write-Event 'INFO' 'Creating ALB and ECS security groups'
    # Create Security Groups: admit public HTTPS to the ALB and ALB-only port 8080 to the task.
    $albSG = Invoke-Aws @('ec2','create-security-group','--group-name',"$prefix-alb",'--description','Temporary Shipper ALB HTTPS','--vpc-id',$vpcId,'--output','json')
    Set-Resource 'albSecurityGroupId' $albSG.GroupId
    Invoke-Aws @('ec2','authorize-security-group-ingress','--group-id',$albSG.GroupId,'--protocol','tcp','--port','443','--cidr','0.0.0.0/0') | Out-Null
    $taskSG = Invoke-Aws @('ec2','create-security-group','--group-name',"$prefix-task",'--description','Temporary Shipper ECS task','--vpc-id',$vpcId,'--output','json')
    Set-Resource 'taskSecurityGroupId' $taskSG.GroupId
    Invoke-Aws @('ec2','authorize-security-group-ingress','--group-id',$taskSG.GroupId,'--protocol','tcp','--port','8080','--source-group',$albSG.GroupId) | Out-Null

    Write-Event 'INFO' 'Creating application load balancer'
    # Create ALB: provide an internet-facing DNS name in the existing public subnets.
    $alb = Invoke-Aws (@('elbv2','create-load-balancer','--name',"$prefix-alb",'--type','application','--scheme','internet-facing','--ip-address-type','ipv4','--security-groups',$albSG.GroupId,'--subnets') + $subnetIds + @('--output','json'))
    $albArn = $alb.LoadBalancers[0].LoadBalancerArn
    $dnsName = $alb.LoadBalancers[0].DNSName
    Set-Resource 'albArn' $albArn
    Set-Resource 'albDnsName' $dnsName
    Invoke-Aws @('elbv2','wait','load-balancer-available','--load-balancer-arns',$albArn) | Out-Null

    Write-Event 'INFO' 'Creating and importing self-signed ACM certificate'
    # Create ACM Certificate: issue a self-signed certificate with the ALB DNS as SAN.
    $certKey = Join-Path $script:workingDirectory 'tls.key'
    $certPem = Join-Path $script:workingDirectory 'tls.crt'
    $opensslOut = & openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 30 -keyout $certKey -out $certPem -subj "/CN=$dnsName" -addext "subjectAltName=DNS:$dnsName" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "OpenSSL certificate generation failed: $opensslOut" }
    $cert = Invoke-Aws @('acm','import-certificate','--certificate',('fileb://' + $certPem.Replace('\','/')),'--private-key',('fileb://' + $certKey.Replace('\','/')),'--output','json')
    Set-Resource 'certificateArn' $cert.CertificateArn

    Write-Event 'INFO' 'Creating HTTP target group'
    # Create Target Group: send ALB HTTP traffic to the task's port 8080.
    $tg = Invoke-Aws @('elbv2','create-target-group','--name',"$prefix-tg",'--protocol','HTTP','--port','8080','--vpc-id',$vpcId,'--target-type','ip','--health-check-protocol','HTTP','--health-check-path','/realms/master/.well-known/openid-configuration','--matcher','HttpCode=200','--health-check-interval-seconds','30','--health-check-timeout-seconds','10','--healthy-threshold-count','2','--unhealthy-threshold-count','3','--output','json')
    Set-Resource 'targetGroupArn' $tg.TargetGroups[0].TargetGroupArn

    Write-Event 'INFO' 'Creating HTTPS listener'
    # Create HTTPS Listener: terminate TLS at the ALB and forward to the HTTP target group.
    $listener = Invoke-Aws @('elbv2','create-listener','--load-balancer-arn',$albArn,'--protocol','HTTPS','--port','443','--certificates',"CertificateArn=$($cert.CertificateArn)",'--default-actions',"Type=forward,TargetGroupArn=$($tg.TargetGroups[0].TargetGroupArn)",'--output','json')
    Set-Resource 'listenerArn' $listener.Listeners[0].ListenerArn

    Write-Event 'INFO' 'Creating ECS Fargate cluster'
    # Create ECS Cluster: provision a serverless Fargate cluster without EC2 hosts.
    $clusterName = "$prefix-cluster"
    $cluster = Invoke-Aws @('ecs','create-cluster','--cluster-name',$clusterName,'--output','json')
    Set-Resource 'clusterName' $clusterName
    Set-Resource 'clusterArn' $cluster.cluster.clusterArn

    Write-Event 'INFO' 'Registering two-container ECS task definition'
    # Register Task Definition: share ephemeral themes between init and official Keycloak containers.
    $logOptionsInit = @{ 'awslogs-group'=$logInit; 'awslogs-region'=$Region; 'awslogs-stream-prefix'='init' }
    $logOptionsKeycloak = @{ 'awslogs-group'=$logKeycloak; 'awslogs-region'=$Region; 'awslogs-stream-prefix'='keycloak' }
    # The official AWS CLI image does not guarantee tar/gzip; install them before extraction.
    $initCommand = "set -eu; echo '[theme-init] Installing tar and gzip'; dnf install -y tar gzip; echo '[theme-init] Downloading theme from S3'; aws s3 cp 's3://$bucket/$key' /tmp/theme.tar.gz; echo '[theme-init] Extracting theme into shared volume'; tar -xzf /tmp/theme.tar.gz -C /themes; test -f /themes/the-shipper/login/theme.properties; chmod -R a+rX /themes/the-shipper; echo '[theme-init] Theme is ready'"
    $envs = @(
        @{name='KC_DB';value='dev-file'},
        @{name='KC_BOOTSTRAP_ADMIN_USERNAME';value=$AdminUsername},
        @{name='KC_HOSTNAME';value="https://$dnsName"},
        @{name='KC_PROXY_HEADERS';value='xforwarded'},
        @{name='KC_HTTP_ENABLED';value='true'},
        @{name='KC_HOSTNAME_STRICT';value='true'},
        @{name='KC_LOG_LEVEL';value='info'}
    )
    $task = @{
        family="$prefix-task";networkMode='awsvpc';requiresCompatibilities=@('FARGATE')
        cpu='1024';memory='2048';executionRoleArn=$execRole.Role.Arn;taskRoleArn=$taskRole.Role.Arn
        volumes=@(@{name='themes'})
        containerDefinitions=@(
            @{name='theme-init';image='public.ecr.aws/aws-cli/aws-cli:latest';essential=$false
              entryPoint=@('/bin/sh','-c');command=@($initCommand)
              mountPoints=@(@{sourceVolume='themes';containerPath='/themes';readOnly=$false})
              logConfiguration=@{logDriver='awslogs';options=$logOptionsInit}},
            @{name='keycloak';image='quay.io/keycloak/keycloak:26.8.1';essential=$true
              command=@('start-dev');portMappings=@(@{containerPort=8080;hostPort=8080;protocol='tcp'})
              environment=$envs;secrets=@(@{name='KC_BOOTSTRAP_ADMIN_PASSWORD';valueFrom=$secret.ARN});dependsOn=@(@{containerName='theme-init';condition='SUCCESS'})
              mountPoints=@(@{sourceVolume='themes';containerPath='/opt/keycloak/themes';readOnly=$true})
              logConfiguration=@{logDriver='awslogs';options=$logOptionsKeycloak}}
        )
    }
    $registered = Invoke-Aws @('ecs','register-task-definition','--cli-input-json',(Write-JsonFile 'task.json' $task),'--output','json')
    Set-Resource 'taskDefinitionArn' $registered.taskDefinition.taskDefinitionArn
    Start-Sleep -Seconds 12

    Write-Event 'INFO' 'Creating ECS service (desired count 1)'
    # Create ECS Service: run one public-IP task and connect its Keycloak port to the ALB.
    $serviceName = "$prefix-service"
    $netConfig = @{awsvpcConfiguration=@{subnets=$subnetIds;securityGroups=@($taskSG.GroupId);assignPublicIp='ENABLED'}}
    $service = Invoke-Aws @('ecs','create-service','--cluster',$clusterName,'--service-name',$serviceName,'--task-definition',$registered.taskDefinition.taskDefinitionArn,'--desired-count','1','--launch-type','FARGATE','--platform-version','LATEST','--network-configuration',(Write-JsonFile 'network.json' $netConfig),'--load-balancers',"targetGroupArn=$($tg.TargetGroups[0].TargetGroupArn),containerName=keycloak,containerPort=8080",'--health-check-grace-period-seconds','300','--output','json')
    Set-Resource 'serviceName' $serviceName
    Set-Resource 'serviceArn' $service.service.serviceArn

    Write-Event 'INFO' 'Waiting for ECS service stability and a healthy ALB target'
    # Wait for service stability and a healthy ALB target before reporting the endpoint.
    Invoke-Aws @('ecs','wait','services-stable','--cluster',$clusterName,'--services',$serviceName) | Out-Null
    $healthy = $false
    for ($i=0; $i -lt 30; $i++) {
        $health = Invoke-Aws @('elbv2','describe-target-health','--target-group-arn',$tg.TargetGroups[0].TargetGroupArn,'--output','json')
        if (@($health.TargetHealthDescriptions | Where-Object { $_.TargetHealth.State -eq 'healthy' }).Count -gt 0) { $healthy = $true; break }
        Start-Sleep -Seconds 10
    }
    if (-not $healthy) { throw 'ECS is stable, but no ALB target became healthy; inspect ECS events and CloudWatch logs.' }
    $script:state.status = 'ready'; Save-State
    Write-Event 'SUCCESS' "Deployment ready: https://$dnsName/"
    Write-Host "Keycloak URL: https://$dnsName/" -ForegroundColor Green
    Write-Host "Admin console: https://$dnsName/admin/"
    Write-Host "Admin username: $AdminUsername"
    # Display the requested password only after deployment succeeds; do not record it in state.
    $adminPassword = Invoke-Aws @('secretsmanager','get-secret-value','--secret-id',$secret.ARN,'--query','SecretString','--output','text') -Raw
    Write-Host "Admin password: $adminPassword" -ForegroundColor Yellow
    Write-Host "Admin password secret ARN: $($secret.ARN)"
    $adminPassword = $null
    Write-Host "State file: $StatePath"
    Write-Host "Event log: $LogPath"
    Write-Warning 'Self-signed HTTPS certificate: browsers will warn; this deployment is for testing only.'
}
catch {
    $script:state.status = 'failed'; $script:state.lastError = $_.Exception.Message; Save-State
    Write-Event 'ERROR' "Deployment failed: $($_.Exception.Message)"
    Write-Error "Deployment failed: $($_.Exception.Message)`nState preserved at $StatePath. Run Remove-TheShipper.ps1 to clean up." -ErrorAction Continue
    exit 1
}
finally {
    if ($script:workingDirectory -and (Test-Path $script:workingDirectory)) { Remove-Item $script:workingDirectory -Recurse -Force }
}
