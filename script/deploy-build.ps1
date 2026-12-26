function Invoke-DeployBuild {
    param([string]$Region, [string]$StatePath, [string]$ProjectRoot, [string]$ThemeArchive)

    # Verify required tools and ensure this run will not overwrite an existing deployment.
    foreach ($tool in @('aws','openssl','tar')) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Required executable is missing: $tool" }
    }
    if (Test-Path -LiteralPath $StatePath) { throw "State file already exists: $StatePath. Remove or recover that deployment first." }
    $themeProperties = Join-Path $projectRoot 'the-shipper/login/theme.properties'
    if (-not (Test-Path -LiteralPath $themeProperties -PathType Leaf)) { throw "Missing theme source file: $themeProperties" }
    
    # Verify the selected region and AWS identity before making changes.
    if (-not $Region) { throw 'Specify -Region or configure an AWS CLI default region.' }
    $env:AWS_DEFAULT_REGION = $Region
    $identity = Invoke-Aws @('sts','get-caller-identity','--output','json')
    $regionInfo = Invoke-Aws @('ec2','describe-regions','--region-names',$Region,'--output','json')
    if (-not $regionInfo.Regions) { throw "Invalid region: $Region" }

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

    Write-Event 'INFO' 'Packaging the-shipper theme source'
    & tar -czf $themeArchive -C $projectRoot the-shipper
    if ($LASTEXITCODE -ne 0) { throw "Theme packaging failed. tar exited with code $LASTEXITCODE." }
    return @{
        AccountId = [string]$identity.Account
        VpcId = $vpcId
        SubnetIds = $subnetIds
    }
}
