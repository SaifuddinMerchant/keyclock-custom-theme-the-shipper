# The Shipper — Keycloak 26.8.1 on ECS Fargate

Temporary, non-production Keycloak deployment using an existing AWS default VPC, public subnets, an HTTPS Application Load Balancer with a **self-signed** certificate, S3-loaded login theme and one Fargate task with exactly two containers.

## Files

- `Deploy-TheShipper.ps1`: deployment and state tracking.
- `Remove-TheShipper.ps1`: state-based, retryable cleanup.
- `the-shipper-theme.tar.gz`: the exact `the-shipper/login/...` theme tree.
- `the-shipper/`: editable theme source (also included for inspection).
- `deployment-state.json`: **not distributed**. Created on the first deployment step; deleted only after successful cleanup.

## Prerequisites

1. PowerShell 7+, AWS CLI v2, OpenSSL (`openssl` on PATH) and `tar` (`tar` on PATH). Windows PowerShell 5.1 is not supported.
2. AWS CLI credentials with permissions for STS, EC2 (read default VPC/subnets/routes, create/delete security groups), S3, IAM, ECS, ELBv2, ACM, Secrets Manager and CloudWatch Logs; plus IAM `PassRole` for the two created roles. Verify with `aws sts get-caller-identity`.
3. A region with an existing **default VPC** and at least two existing public subnets in different Availability Zones, each having a default IPv4 route through an existing Internet Gateway. Network ACLs must allow HTTP 8080 from the ALB, HTTPS 443 inbound and return traffic; outbound HTTPS 443 and DNS must work for the task.
4. Public IPs on Fargate ENIs, Quay.io, ECR Public and S3 connectivity. Fargate platform 1.4+ supports init-container success dependencies and ephemeral task volumes.
5. AWS quotas for an ALB, target group, public IPv4 address, Fargate vCPU, certificate, S3 bucket and IAM roles. AWS resources, including ALB and public IPv4, can incur charges.

## Deploy

From a terminal in the unpacked directory:

```powershell
# Region defaults to us-east-1
pwsh ./Deploy-TheShipper.ps1
# Override region / bootstrap username if necessary:
pwsh ./Deploy-TheShipper.ps1 -Region us-west-2 -AdminUsername admin
```

The script generates a unique `shipper-<id>` prefix, creates and continuously updates `deployment-state.json`, and prints `https://<alb-dns>/`, `/admin/`, the administrator username and the **Secrets Manager ARN** and the administrator password after healthy startup. **Do not run a second deployment while a state file exists.** Use a separate state path and deployment directory for an independent environment.

**Administrator credentials:** The script generates a random password and stores it as an encrypted AWS Secrets Manager secret using the AWS managed `aws/secretsmanager` key. ECS uses its **execution role** (restricted to `secretsmanager:GetSecretValue` on this secret) to inject the value into `KC_BOOTSTRAP_ADMIN_PASSWORD` through the task definition's `secrets` property. The password is not stored in state, task-definition plaintext environment settings; the password is printed to the deployment console when successful. The username and secret ARN are recorded in state. To retrieve the password intentionally for login, run the following (substitute the actual ARN printed at deployment):

```powershell
aws secretsmanager get-secret-value --secret-id '<secret-arn>' --region us-east-1 --query SecretString --output text
```

The retrieval command prints the password explicitly; keep its output private and avoid committing it to logs. Do not store production credentials in this temporary setup. The cleanup script permanently deletes the deployment's secret with `--force-delete-without-recovery`. Secrets Manager may incur charges.

**TLS warning:** ACM imports the self-signed certificate, but public browsers do not trust it. Browsers display a certificate warning. The certificate contains the **exact generated ALB DNS hostname** in its SAN and is valid for 30 days. Some browsers and SAML service providers will reject self-signed certificates entirely; for production or strict SAML SP integration, use a real DNS domain and trusted certificate. Do not bypass certificate checks with sensitive credentials.

## How the task operates

- Init container: `public.ecr.aws/aws-cli/aws-cli:latest`, using `/bin/sh` + AWS CLI; installs `tar` and `gzip` through `dnf` before extraction. Downloads `s3://<bucket>/the-shipper-theme.tar.gz` using the **task role** with `s3:GetObject` only, extracts the top-level `the-shipper` directory into `/themes`, exits 0. It is nonessential.
- Keycloak container: `quay.io/keycloak/keycloak:26.8.1`, `start-dev`, H2 `dev-file`; mounts the **same task-scoped Fargate ephemeral volume** read-only at `/opt/keycloak/themes` and waits for `theme-init: SUCCESS`. The task runs with 1 vCPU and 2 GiB RAM; it uses a public IPv4 address for external registry pulls and AWS service access. No EFS and no persistent database.
- ALB: internet-facing `443/HTTPS` -> IP target group `8080/HTTP`. ALB health checks call `GET /realms/master/.well-known/openid-configuration` on port 8080, requiring HTTP 200. No port 9000 is exposed. Task SG only accepts 8080 from the ALB SG.
- Keycloak hostname: `KC_HOSTNAME=https://<ALB-DNS>`, `KC_PROXY_HEADERS=xforwarded`, `KC_HTTP_ENABLED=true`, `KC_HOSTNAME_STRICT=true`. These make OIDC and SAML URLs resolve to the external HTTPS hostname. ALB maintains `X-Forwarded-Proto` and passes forwarded connection headers.

## Select the login theme

1. Open `https://<alb-dns>/admin/` and sign in using the administrator username and password printed by the deployment script.
2. Create/select a test realm, then **Realm settings → Themes → Login theme → the-shipper → Save**.
3. Open the realm's login screen through an OIDC client, SAML SP-initiated login or account console. The Keycloak login form is protocol-independent; `the-shipper` also applies to SAML flows invoking username/password authentication.
4. Other Keycloak login screens (OTP, passkeys, reset password, error, etc.) are inherited from the `keycloak.v2` parent. A SAML Service Provider needs a realm SAML client and trust settings configured separately; this solution does not create a realm/client.

**Theme archive layout:**

```
the-shipper/
  login/
    theme.properties
    login.ftl
    resources/css/shipper.css
    resources/img/shipper-logo.svg
```

The logo is an original inline SVG. The theme inherits Keycloak's `keycloak.v2` layout and messages to retain browser flow behavior; `login.ftl` overrides the username/password screen only. The `login` submit action and hidden credential ID are supplied by Keycloak.

## Clean up

```powershell
pwsh ./Remove-TheShipper.ps1
# Optional state path:
pwsh ./Remove-TheShipper.ps1 -StatePath ./deployment-state.json
```

Removal is driven **only by recorded resource IDs/names**. It checks AWS account ID and region; stops the ECS service, deregisters only the created task definition, deletes the ECS cluster, HTTPS listener, ALB, target group, ACM certificate, bootstrap admin secret, security groups, IAM resources, logs, and exact S3 object/bucket. It does not delete the default VPC, subnets, route tables, IGW or other resources. On partial failure, the state file retains resources for another cleanup attempt. Pre-existing AWS resources are never targeted. `-WhatIf` is supported for inspection but is **not a complete AWS dependency simulation**.

S3 bucket deletion fails safely if somebody uploaded additional objects, and security group removal can be retried after lingering ENIs disappear. Failed deployment? Run the cleanup script using the state file written by the failed run. **Never manually replace the state file with a sample.** The cleanup script cannot identify resources if the state file is lost.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| ECS service cannot start | `aws ecs describe-services --cluster <cluster> --services <service> --region <region>`: inspect `events`; check task stop reasons. |
| Init exits non-zero | `/ecs/<id>/init` CloudWatch logs; S3 object exists, `s3:GetObject` task-role policy, outbound networking, package installation (`dnf install -y tar gzip`), archive extraction, and S3 access. Exit code 127 often means an executable is missing. |
| Secret retrieval fails | Check that the ECS execution role has `secretsmanager:GetSecretValue` permission for the recorded secret ARN; verify the task has public egress. |
| Image pull fails | Public subnet default routes, task public IP, task SG egress, DNS, network ACLs, access to `quay.io` and `public.ecr.aws`. |
| Keycloak starts but ALB unhealthy | `/ecs/<id>/keycloak` logs; target health reason; allow time for cold startup; verify health URL returns 200. |
| Redirects to HTTP | Check exact `KC_HOSTNAME` URL and `KC_PROXY_HEADERS=xforwarded`, always enter via the ALB's HTTPS URL. |
| Theme not in dropdown | Check init extracted `/themes/the-shipper/login/theme.properties`; mount path and restart task. Verify archive root does not contain an extra directory. |
| HTTPS trust error | Expected for a self-signed certificate, even if SAN matches ALB hostname. |
| Cleanup reports dependency violation | Retry cleanup after Fargate ENIs/ALB interfaces are removed. State remains intact for retry. |

## Reference documentation

- [Keycloak official Docker image and pinned 26.8.1 tag](https://www.keycloak.org/getting-started/getting-started-docker)
- [Keycloak hostname and reverse proxy](https://www.keycloak.org/server/hostname)
- [Keycloak themes and FreeMarker](https://www.keycloak.org/ui-customization/themes)
- [AWS ECS execution role for Secrets Manager](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task_execution_IAM_role.html)
- [Amazon ECS container dependency](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task_definition_parameters.html#container_definition_dependson)
- [Amazon ECS task volumes](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/using_data_volumes.html)

## Validation status

Generated and archive-structure-checked locally. **Not deployed to AWS and not end-to-end tested**. Validate image startup behavior, SAML SP interoperability and cleanup in a disposable AWS account before relying on this solution.

## Updated deployment behavior

`pwsh ./Deploy-TheShipper.ps1` defaults to **us-east-1**. After the ECS service
becomes stable and the ALB reports a healthy target, the script prints the HTTPS
URL, administrator username, **administrator password**, and Secrets Manager ARN.
The password remains in Secrets Manager and is **not written to deployment-state.json**.
Terminal output and transcript logging may expose it; protect the terminal history.

`pwsh ./Remove-TheShipper.ps1` removes recorded resources, revokes the task
security group's reference to the ALB group, and retries both security-group
deletions for up to approximately 10 minutes to accommodate AWS ENI release delays.
A failed cleanup preserves the state file for a retry.

**Existing deployments:** If a previous cleanup failed, run the updated
`Remove-TheShipper.ps1` with the *original* `deployment-state.json` first.
Only start a fresh deployment after the prior state is removed successfully.
Do not check `deployment-state.json` into Git.


## Per-resource event logging

Both scripts print timestamped lifecycle messages to the console and append them to
`deployment-events.log` in the script directory. Deployment logs each resource identifier
after the AWS create operation succeeds and its state is saved. Cleanup logs deletion
attempts and records successful removals after AWS confirms completion. Errors and
retryable failures are also logged.

```powershell
./Deploy-TheShipper.ps1 -LogPath ./deployment-events.log
./Remove-TheShipper.ps1 -LogPath ./deployment-events.log
```

The log does **not** include the administrator password; the deployment script still
prints the password to the console at the end as requested. Exclude the log file
from Git and restrict access to it if account or infrastructure identifiers are sensitive.

### Theme initialization exit code 127

The official AWS CLI image supplies the AWS CLI but is not guaranteed to include `tar` and `gzip`. The initialization command installs both utilities with `dnf install -y tar gzip` before retrieving the theme archive. The CloudWatch init log prints each phase (`Installing`, `Downloading`, `Extracting`, `ready`). **For existing deployments**, changing local scripts does not update the task definition already registered in ECS: remove the old stack with its original `deployment-state.json` and run the updated deployment script to create a new one.
