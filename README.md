# The Shipper | Custom Keycloak login on AWS Fargate

The Shipper shows how to run Keycloak 26.8.4 on Amazon ECS Fargate with a custom login page. The theme includes a FreeMarker template, CSS, and a logo. An ECS init container loads the theme from Amazon S3 so the deployment can use the official Keycloak image.

This project is for temporary demos and testing. It runs Keycloak in development mode with an embedded H2 database on ephemeral storage. Replacing the task can erase realms, clients, and users. The HTTPS endpoint uses a self-signed certificate, so browsers may warn and some SAML service providers may reject it. AWS resources can incur charges until you clean them up.

## How it works

1. [Deploy-TheShipper.ps1](script/Deploy-TheShipper.ps1) packages the current `the-shipper/` source as `the-shipper-theme.tar.gz` and uploads it to a private S3 bucket. It provisions an HTTPS Application Load Balancer, an ECS Fargate service, and the IAM roles, security groups, and CloudWatch log groups they need. It uses public subnets in the region's existing default VPC.
2. The Fargate task runs two containers. The `theme-init` container downloads the archive from S3 using the ECS task role and extracts it into a shared task volume. It runs each time a new task starts.
3. After `theme-init` succeeds, Keycloak starts and reads the shared volume at `/opt/keycloak/themes`. The load balancer terminates HTTPS and forwards traffic to Keycloak on HTTP port 8080. The task's security group allows that traffic from the load balancer.

## Deployment scripts

[Deploy-TheShipper.ps1](script/Deploy-TheShipper.ps1) is the entry point. It calls three phases in order.

1. [deploy-build.ps1](script/deploy-build.ps1) validates the local tools, theme source, AWS credentials, region, and network, then builds the theme archive.
2. [deploy-infra.ps1](script/deploy-infra.ps1) uploads the archive and sets up the IAM roles, secret, log groups, network security, HTTPS load balancer, and ECS cluster. It saves resource IDs as each resource is created.
3. [deploy-ecs.ps1](script/deploy-ecs.ps1) reads the saved infrastructure IDs and ARNs, registers the task definition, deploys the Fargate service, and waits for a healthy target.

The deploy and cleanup entry points load shared helpers for AWS CLI calls, event logging, and state-file writes from [utility-common.ps1](script/utility-common.ps1).

## Before you deploy

- Install PowerShell 7 or later (`pwsh`), AWS CLI v2, and OpenSSL. Make sure they are on your PATH along with `tar`. On Windows, the script can use the built-in `tar.exe`.
- Configure AWS credentials and check the account with `aws sts get-caller-identity`. The deployment needs access to STS, EC2, S3, IAM (including `iam:PassRole`), ECS, Elastic Load Balancing, ACM, Secrets Manager, and CloudWatch Logs.
- Choose an AWS region with an existing default VPC and at least two public subnets in different Availability Zones. Each subnet needs a default IPv4 route through an internet gateway. The Fargate task uses a public IP and needs outbound connectivity to S3 and the container registries.

## Deploy

Open a PowerShell 7 session (`pwsh`) at the repository root. On Windows, set the execution policy for this session before running the scripts.

```powershell
# Allow scripts to run without execution policy prompts in this session only.
# Closing this PowerShell session clears the bypass.
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

Run the deployment in the same session.

```powershell
./script/Deploy-TheShipper.ps1
```

The defaults are `us-east-1` and the bootstrap administrator username `admin`. Use `-Region` and `-AdminUsername` to override them.

```powershell
./script/Deploy-TheShipper.ps1 -Region us-west-2 -AdminUsername shipper-admin
```

When the service is healthy, the script prints the Keycloak URL, the Admin Console URL, the administrator username and password, and the Secrets Manager ARN. Keep the console output private. The password is stored in Secrets Manager and passed to Keycloak at startup through the ECS task definition.

The script records resource IDs in `deployment-state.json` and writes progress to `deployment-events.log`. Keep the state file for cleanup, even if deployment fails. The deploy script stops if the state file already exists. Both default files stay at the repository root and are ignored by Git. If you override the paths, keep those files outside the repository or add ignore rules for them.

## Select the login theme

1. Open the Admin Console URL printed by the deploy script and sign in with the bootstrap administrator credentials.
2. Create or select the realm whose login page you want to customize.
3. Go to **Realm settings → Themes**, choose **the-shipper** under **Login theme**, and click **Save**.
4. Open that realm's account console at `https://<alb-dns>/realms/<realm-name>/account/` in a private browser window and sign in to see the custom page. You can also test it through an OIDC or SAML client configured in that realm.

The theme overrides the username and password page. Other login screens, such as password reset and one-time password prompts, inherit from Keycloak's `keycloak.v2` theme. Create any application clients you need in the realm.

## Edit and package the theme

Edit [login.ftl](the-shipper/login/login.ftl) for the login form, [shipper.css](the-shipper/login/resources/css/shipper.css) for styling, or [shipper-logo.svg](the-shipper/login/resources/img/shipper-logo.svg) for the logo. [theme.properties](the-shipper/login/theme.properties) defines the parent theme and stylesheet.

After editing the theme, run the deploy script as usual. It invokes `tar` to build a fresh archive in a temporary directory, preserving `the-shipper/` as the top-level folder. Packaging happens before any AWS resources are created, and the script deletes the temporary archive when it exits.

To apply theme edits using these scripts when a deployment already exists, clean up the existing deployment first. Set up the realm and select the theme again after redeploying.

## Clean up

Run [Remove-TheShipper.ps1](script/Remove-TheShipper.ps1) from the repository root with credentials for the account that created the deployment. If you opened a new PowerShell session on Windows, repeat the session-only execution policy step under [Deploy](#deploy).

```powershell
./script/Remove-TheShipper.ps1
```

The script uses the original `deployment-state.json` to remove the resources it recorded, including the Secrets Manager secret, which it deletes permanently. If you deployed with a custom `-StatePath`, pass that same path to the cleanup script. If cleanup fails partway through, keep the state file and rerun the command. The script removes the state file after cleanup succeeds.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Local theme packaging fails | Check that `tar` is on your PATH and that the `the-shipper/` folder at the repository root contains `login/theme.properties`. Review the `tar` error for any unreadable source files or temporary directory issues. |
| The ECS task stops during initialization | Open the `/ecs/<deployment-id>/init` CloudWatch log group. Check whether the failure happened while installing `tar` and `gzip`, downloading from S3, or extracting the archive. |
| `the-shipper` is missing from the theme menu | Check the ECS init logs and confirm that `the-shipper/login/theme.properties` is at the expected path inside the archive. |
| The hostname responds but the load balancer reports an unhealthy target | Check the ECS service events and the `/ecs/<deployment-id>/keycloak` CloudWatch log group for startup errors. |
| Cleanup cannot delete a security group or the S3 bucket | Review `deployment-events.log`. Give AWS time to release task network interfaces. If extra objects were added to the bucket, review those before retrying cleanup. |
| Cleanup reports that the ACM certificate is still in use | Cleanup waits for the ALB to be deleted and retries certificate deletion. If the error persists, check the certificate's **In use by** list in ACM for remaining associations. Keep the state file and rerun cleanup once those associations are gone. |

The archive layout was checked locally. AWS deployment, cleanup, and SAML interoperability still need end-to-end validation.
