function Invoke-DeployInfra {
    param(
        [string]$Region, [string]$AccountId, [string]$Prefix,
        [string]$VpcId, [string[]]$SubnetIds, [string]$WorkingDirectory, [string]$ThemeArchive
    )

    $key = Split-Path -Leaf $ThemeArchive
    Set-Resource 'vpcId' $vpcId
    Set-Resource 'subnetIds' $subnetIds

    Write-Event 'INFO' 'Creating S3 theme storage'
    # Create S3 Bucket: store the compressed theme independently of task restarts.
    $bucket = "$prefix-$AccountId-$Region".ToLowerInvariant()
    if ($Region -eq 'us-east-1') { Invoke-Aws @('s3api','create-bucket','--bucket',$bucket,'--output','json') | Out-Null }
    else { Invoke-Aws @('s3api','create-bucket','--bucket',$bucket,'--create-bucket-configuration',"LocationConstraint=$Region",'--output','json') | Out-Null }
    Set-Resource 'bucketName' $bucket
    Invoke-Aws @('s3api','put-public-access-block','--bucket',$bucket,'--public-access-block-configuration','BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true') | Out-Null
    Invoke-Aws @('s3api','put-object','--bucket',$bucket,'--key',$key,'--body',$themeArchive,'--output','json') | Out-Null
    Set-Resource 'themeKey' $key

    Write-Event 'INFO' 'Creating administrator secret in Secrets Manager'
    # Create Administrator Secret: store a random bootstrap password in Secrets Manager.
    # Only its ARN is recorded; ECS retrieves the value at container startup.
    $secretName = "$prefix-admin-password"
    $secretFile = Join-Path $WorkingDirectory 'admin-secret.txt'
    try {
        [System.IO.File]::WriteAllText($secretFile, (Generate-Password), [System.Text.UTF8Encoding]::new($false))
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
    $certKey = Join-Path $WorkingDirectory 'tls.key'
    $certPem = Join-Path $WorkingDirectory 'tls.crt'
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
}
