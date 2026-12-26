function Invoke-DeployEcs {
    param([string]$StatePath)

    $deployment = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable
    $resources = $deployment.resources
    $region = $deployment.region
    $prefix = "shipper-$($deployment.deploymentId)"
    $adminUsername = $deployment.keycloak.username
    $keycloakImage = $deployment.keycloak.image
    $clusterName = $resources.clusterName
    $subnetIds = $resources.subnetIds
    $bucket = $resources.bucketName
    $key = $resources.themeKey
    $dnsName = $resources.albDnsName
    $logInit = $resources.initLogGroup
    $logKeycloak = $resources.keycloakLogGroup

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
        cpu='1024';memory='2048';executionRoleArn=$resources.executionRoleArn;taskRoleArn=$resources.taskRoleArn
        volumes=@(@{name='themes'})
        containerDefinitions=@(
            @{name='theme-init';image='public.ecr.aws/aws-cli/aws-cli:latest';essential=$false
              entryPoint=@('/bin/sh','-c');command=@($initCommand)
              mountPoints=@(@{sourceVolume='themes';containerPath='/themes';readOnly=$false})
              logConfiguration=@{logDriver='awslogs';options=$logOptionsInit}},
            @{name='keycloak';image=$keycloakImage;essential=$true
              command=@('start-dev');portMappings=@(@{containerPort=8080;hostPort=8080;protocol='tcp'})
              environment=$envs;secrets=@(@{name='KC_BOOTSTRAP_ADMIN_PASSWORD';valueFrom=$resources.adminSecretArn});dependsOn=@(@{containerName='theme-init';condition='SUCCESS'})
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
    $netConfig = @{awsvpcConfiguration=@{subnets=$subnetIds;securityGroups=@($resources.taskSecurityGroupId);assignPublicIp='ENABLED'}}
    $service = Invoke-Aws @('ecs','create-service','--cluster',$clusterName,'--service-name',$serviceName,'--task-definition',$registered.taskDefinition.taskDefinitionArn,'--desired-count','1','--launch-type','FARGATE','--platform-version','LATEST','--network-configuration',(Write-JsonFile 'network.json' $netConfig),'--load-balancers',"targetGroupArn=$($resources.targetGroupArn),containerName=keycloak,containerPort=8080",'--health-check-grace-period-seconds','300','--output','json')
    Set-Resource 'serviceName' $serviceName
    Set-Resource 'serviceArn' $service.service.serviceArn

    Write-Event 'INFO' 'Waiting for ECS service stability and a healthy ALB target'
    # Wait for service stability and a healthy ALB target before reporting the endpoint.
    Invoke-Aws @('ecs','wait','services-stable','--cluster',$clusterName,'--services',$serviceName) | Out-Null
    $healthy = $false
    for ($i=0; $i -lt 30; $i++) {
        $health = Invoke-Aws @('elbv2','describe-target-health','--target-group-arn',$resources.targetGroupArn,'--output','json')
        if (@($health.TargetHealthDescriptions | Where-Object { $_.TargetHealth.State -eq 'healthy' }).Count -gt 0) { $healthy = $true; break }
        Start-Sleep -Seconds 10
    }
    if (-not $healthy) { throw 'ECS is stable, but no ALB target became healthy; inspect ECS events and CloudWatch logs.' }
}
