# Security

## Principles

- **No public SSH**: The instance has no inbound SSH rule. All administration uses
  AWS Systems Manager Session Manager over HTTPS.
- **Least-privilege IAM**: The instance role grants only the specific permissions
  needed - SSM, scoped S3, scoped CloudWatch Logs. No wildcard resources or actions.
- **Encryption at rest**: The EBS data volume is encrypted. The S3 backup bucket uses
  SSE-S3 encryption. Both are enforced at the CDK resource level.
- **Encryption in transit**: The S3 bucket policy denies any request that does not use
  HTTPS (`aws:SecureTransport: false` -> `Deny`).
- **No secrets in Git**: AWS credentials, RCON passwords, world files, and player data
  are never committed. The `.gitignore` enforces this.

---

## Network Security

### Security Group

The Minecraft security group has exactly one inbound rule:

| Direction | Protocol | Port | Source | Purpose |
|---|---|---|---|---|
| Inbound | TCP | 25565 | 0.0.0.0/0 | Minecraft Java Edition clients |
| Outbound | All | All | 0.0.0.0/0 | SSM, S3, Mojang, CloudWatch |

There is no inbound rule for SSH (port 22). The default VPC security group is not
attached to the instance.

### IMDSv2

The EC2 instance requires IMDSv2 (`requireImdsv2: true`). This prevents SSRF-based
attacks against the instance metadata service.

---

## Administration: SSM Session Manager

No bastion host or SSH key is needed. To open an interactive shell:

```bash
# Using AWS CLI (requires Session Manager plugin installed)
aws ssm start-session --target <instance-id> --region us-west-2

# Or use the AWS Console:
# EC2 -> Instances -> Select instance -> Connect -> Session Manager -> Connect
```

The instance role includes `AmazonSSMManagedInstanceCore`, which grants the SSM agent
permission to register and receive commands. No inbound ports are opened for this.

### Least-Privilege Session Manager Policy

The `AmazonSSMManagedInstanceCore` managed policy grants:
- `ssm:DescribeAssociation`, `ssm:GetDocument`, `ssm:ListAssociations` (read-only SSM config)
- `ssmmessages:*` (secure channel for Session Manager)
- `ec2messages:*` (Run Command channel)

The operator's IAM user/role (not the instance role) requires `ssm:StartSession`
permission to initiate sessions.

---

## IAM Instance Role

The instance role (`MinecraftInstanceRole`) has the following permissions:

| Scope | Actions | Resource |
|---|---|---|
| SSM agent | Via `AmazonSSMManagedInstanceCore` managed policy | Various SSM/EC2 messages |
| S3 backup bucket | `s3:PutObject`, `s3:GetObject`, `s3:DeleteObject` | `arn:aws:s3:::bucket/*` |
| S3 backup bucket | `s3:ListBucket` | `arn:aws:s3:::bucket` |
| CloudWatch Logs | `logs:CreateLogGroup`, `logs:CreateLogStream`, `logs:PutLogEvents`, `logs:DescribeLogStreams` | `arn:aws:logs:region:account:log-group:/minecraft*` |
| CloudWatch metrics | `cloudwatch:PutMetricData` | `*` (required by CW agent) |
| EC2 metadata | `ec2:DescribeVolumes`, `ec2:DescribeTags` | `*` (required by CW agent) |

The role has **no** `ec2:AttachVolume`, `ec2:DetachVolume`, or any other EC2 control-plane
permissions. EBS attachment is managed by CloudFormation at deploy time via
`CfnVolumeAttachment`.

### Idle Shutdown

Idle shutdown adds no permissions to the instance role. `idle-check.sh` stops the
instance from inside the OS with `systemctl poweroff`, and
`instanceInitiatedShutdownBehavior=stop` turns that into an EC2 stop.
`mc-player-count` only talks to the Minecraft server on `127.0.0.1`.

### Automatic Version Upgrades

Automatic upgrades (off by default) add no permissions to the instance role. When they
are on, the instance installs new Mojang releases that nobody has reviewed. `mc-update.sh`
only downloads over HTTPS from `*.mojang.com` and checks the SHA1 from Mojang's manifest.
That protects against corruption, not against a compromise of Mojang itself. The server
still runs as the unprivileged `minecraft` user. New versions are installed under the
EULA acceptance given at deploy time.

---

## Wake Link (public Lambda function URL)

The wake link is the one new internet-facing endpoint. It is a Lambda function URL
with auth type `NONE`, so access control is the shared token:

- The token lives only in the SSM SecureString `/minecraft/wake-link-token`, created and
  rotated by the operator. It is not in source, config, the template, or the Lambda's
  environment. The Lambda reads it at runtime and compares it in constant time.
- Missing parameter, a token under 16 characters, or a wrong key all get a 403. Denials
  are logged (`WAKE_LINK_DENIED`, with source IP) without the supplied key.
- Generate the token with `openssl rand -hex 16` (128 bits), so guessing it isn't
  feasible.
- The key is in the URL, so the responses send `Referrer-Policy: no-referrer`,
  `Cache-Control: no-store` and `X-Robots-Tag: noindex`, plus a restrictive
  Content-Security-Policy.
- `GET` never changes state. Only `POST` (the **Start server** button) can start the
  instance, so link previews in chat apps can't wake it.
- The public invoke permissions are limited to `lambda:InvokeFunctionUrl` and to
  `lambda:InvokeFunction` with `InvokedViaFunctionUrl`. The function can't be invoked
  directly.

The Lambda role:

| Scope | Actions | Resource |
|---|---|---|
| EC2 | `ec2:DescribeInstances` | `*` (the action does not support resource-level scoping) |
| EC2 | `ec2:StartInstances` | this instance's ARN only |
| SSM | `ssm:GetParameter` | `parameter/minecraft/wake-link-token` only |
| CloudWatch Logs | Basic Lambda execution | its own log group |

**Accepted risk:** anyone holding the link can start the instance. That gives them no
access to the game (the whitelist and `online-mode` still apply) or to AWS. The cost of
each start is bounded by idle shutdown. If the link leaks, overwrite the parameter
with a new token; the old link stops working within 5 minutes.

---

## DNS Wake Lambda (MinecraftWakeStack)

When DNS wake is enabled, a separate Lambda role in us-east-1 has:

| Scope | Actions | Resource / condition |
|---|---|---|
| EC2 | `ec2:DescribeInstances` | `*` (the action does not support resource-level scoping) |
| EC2 | `ec2:StartInstances` | `arn:aws:ec2:<region>:<account>:instance/*` **only if** tagged `minecraft:wake-target=<MinecraftStack name>` |
| CloudWatch Logs | Basic Lambda execution | its own log group, `/minecraft/wake` |

It cannot stop, terminate, or modify instances, or touch volumes. Starting the instance
with its encrypted data volume uses the AWS-managed `aws/ebs` key, whose key policy
already allows use through EC2 by principals in the account.

Route 53 writes query logs through a CloudWatch Logs resource policy scoped to the
`route53.amazonaws.com` principal, with `aws:SourceAccount` and `aws:SourceArn`
(this hosted zone) conditions. The custom resource that enables query logging may only
call `route53:CreateQueryLoggingConfig` on this hosted zone and
`route53:DeleteQueryLoggingConfig`.

**Accepted risk:** anyone who looks up the server's hostname can start the instance,
because a DNS query (and a Minecraft server-list ping) carries no player identity.
That gives them no access: the security group, `online-mode`, and the whitelist are
unchanged. The cost of each unwanted start is bounded by idle shutdown, and the
monthly budget alert still applies.

---

## EBS Encryption

The data volume is encrypted using the AWS-managed EBS key (`aws/ebs`) for the account
and region. This is enforced in the CDK resource (`encrypted: true`). Encryption cannot
be removed after volume creation.

---

## S3 Bucket Security

The backup bucket has the following protections:

- `BlockPublicAccess.BLOCK_ALL` - no public access under any circumstances
- SSE-S3 encryption on all objects
- Bucket policy denying requests that do not use HTTPS (`enforceSSL: true` in CDK)
- No bucket versioning (backups use timestamped keys; versioning adds cost without benefit)
- No public ACLs on objects

---

## Minecraft Whitelist

The whitelist is enforced at the Minecraft server level:

```properties
white-list=true
online-mode=true
enforce-whitelist=true
```

`enforce-whitelist=true` removes connected players who are not on the whitelist
when the whitelist is reloaded. `online-mode=true` requires Minecraft accounts to
be authenticated by Mojang - players cannot connect with cracked/offline accounts.

Managing the whitelist does not require editing files or restarting the server.
See [operations.md](operations.md) for commands.

---

## EULA Compliance

The `minecraftEulaAccepted` configuration flag must be set to `true` before deploying.
The bootstrap script (`install.sh`) exits with an error if this flag is not `true`.

**The repository default is `false`.**

Before deploying, read the Minecraft EULA at https://aka.ms/MinecraftEULA and, if
you accept it, set `minecraftEulaAccepted: true` in `infra/config/server-config.ts`
in your local working copy. Do not commit this change to version control.

---

## Secrets and Credentials

- No RCON password is configured (RCON is disabled).
- No Minecraft server password is configured (`online-mode=true` uses Mojang auth).
- No SSH keys are generated or stored.
- AWS credentials are provided to the instance via the IAM instance role - no
  long-term credentials are stored on disk or in environment variables.
- The `.gitignore` excludes `.env`, `*.pem`, `credentials`, and similar files.
- The budget alert email address lives in AWS Systems Manager Parameter Store
  (`/minecraft/budget-alert-email`), not in source or `.env` - see
  [requirements.md](requirements.md#budget-alert-email) for setup. It's
  referenced via a CloudFormation dynamic reference, so the resolved value
  never appears in the synthesized template or in `describe-stacks` output.

---

## CDK Asset Bucket

The CDK bootstrap process creates an S3 bucket for CDK assets (the bootstrap tarball).
This bucket is managed by CDK and is not accessible to the public. The instance role
has `s3:GetObject` scoped to the specific asset object key - it cannot list or read
other objects in the bucket.
