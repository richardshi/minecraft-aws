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

## Login Page (public Lambda function URL)

The login page is the one internet-facing endpoint besides the game itself. It is a Lambda
function URL with auth type `NONE`, so the function's own login is the access control:

- **Passwords are generated** by `scripts/players.sh` (16 random characters, about 79
  bits), so guessing one online isn't feasible and no lockout is needed. Players can't
  choose their own, which also keeps reused passwords out.
- **Only salted scrypt hashes are stored**, one SSM SecureString per player under
  `/minecraft/players/`. They are not in source, config, the template, or the Lambda's
  environment.
- **Sessions** are signed cookies, valid for 30 days (`__Host-`, `Secure`, `HttpOnly`,
  `SameSite=Lax`). The signing key is the player's own hash, so `reset` and `remove` end
  that player's sessions within a minute.
- Unknown names and wrong passwords get the same answer after the same work. Failed
  logins are logged (`LOGIN_DENIED`, with source IP) without anything that was typed.
- Forms sent from other sites are refused (`Origin` check and `SameSite`).
- `GET` never changes state, so link previews in chat apps can't start the server.
- Responses send `no-store`, `noindex` and a restrictive Content-Security-Policy.
- The public invoke permissions are limited to `lambda:InvokeFunctionUrl` and to
  `lambda:InvokeFunction` with `InvokedViaFunctionUrl`. The function can't be invoked
  directly.

The Lambda role:

| Scope | Actions | Resource |
|---|---|---|
| EC2 | `ec2:DescribeInstances` | `*` (the action does not support resource-level scoping) |
| EC2 | `ec2:StartInstances` | this instance's ARN only |
| SSM | `ssm:GetParameter` | `parameter/minecraft/players/*` only |
| CloudWatch Logs | Basic Lambda execution | its own log group |

**Accepted risk:** anyone with a player's password can start the instance. That gives them
no access to the game (the whitelist and `online-mode` still apply) or to AWS, and idle
shutdown bounds the cost of each start. Requests to the public page also run the Lambda;
there is no rate limit, and the AWS Budget alert covers unexpected cost.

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
