# Architecture

## Overview

A single EC2 instance running Minecraft Java Edition on Amazon Linux 2023, with a
persistent EBS data volume, hourly backups to S3, a static Elastic IP, and administration
via AWS Systems Manager Session Manager. The instance stops itself after 10 minutes with
no players online. Players start it again from a **login page** (a Lambda function
URL). If a Route 53 hostname is configured, it also starts when a player's client looks
up that hostname. All infrastructure is defined in AWS CDK
(TypeScript) under `infra/`.

---

## Architecture Diagram

```
Minecraft Clients                    Admin (SSM Session Manager)
(TCP 25565)                          (HTTPS port 443)
     |                                       |
     v                                       v
 Elastic IP ──────────────────────── SSM Service (AWS managed)
 (static, RemovalPolicy.RETAIN)              |
     |                                       |
     v                                       |
 Security Group                              |
 Inbound: TCP 25565 only                     |
 No port 22                                  |
     |                                       |
     +───────────────────────────────────────+
                         |
                         v
              EC2 t3.medium (Amazon Linux 2023)
              ┌─────────────────────────────────┐
              │  minecraft.service (systemd)     │
              │  ├─ start-minecraft.sh           │
              │  │  ├─ mkfifo /run/minecraft/stdin│
              │  │  ├─ exec 3<>/run/minecraft/stdin│
              │  │  └─ exec java -jar server.jar  │
              │  └─ ExecStop: save-all flush, stop │
              │                                   │
              │  minecraft-backup.timer (hourly)  │
              │  └─ minecraft-backup.service      │
              │     └─ backup.sh                  │
              │        ├─ check service active    │
              │        ├─ flock (no overlap)      │
              │        ├─ save-off / flush        │
              │        ├─ tar | aws s3 cp (stream)│
              │        ├─ head-object (verify)    │
              │        └─ prune old backups       │
              │                                   │
              │  minecraft-idle.timer (1 min)     │
              │  └─ minecraft-idle.service        │
              │     └─ idle-check.sh              │
              │        ├─ mc-player-count (SLP)   │
              │        └─ idle >= 10 min:         │
              │           backup, then poweroff   │
              └─────────────────────────────────┘
                    |                    |
                    v                    v
            EBS gp3 20 GiB         S3 Backup Bucket
            (encrypted)            (private, SSE-S3)
            UUID-mounted           RemovalPolicy.RETAIN
            at /opt/minecraft       5-backup retention
            RemovalPolicy.RETAIN
            DeleteOnTermination=false
                    |
                    v
            CloudWatch Logs
            /minecraft/server    (30-day retention)
            /minecraft/backup    (30-day retention)
                    |
                    v
            CloudWatch Alarms
            ├─ CPU > 90% for 15 min
            └─ BackupFailures >= 1 per hour

            AWS Budget
            └─ Monthly threshold + email alert
```

### Login page flow (MinecraftStack)

```
Player opens https://<id>.lambda-url.us-west-2.on.aws/
     |
     v
Login page Lambda (function URL, auth NONE; players checked against
     |             SSM SecureStrings /minecraft/players/<name>)
     |
     ├─ GET          -> login form, or the server list with its status
     |                  never starts anything (safe for link previews)
     ├─ POST login   -> checks the password, sets a 30-day session cookie
     └─ POST start   -> needs a session; StartInstances if stopped
```

### DNS wake flow (MinecraftWakeStack, us-east-1, optional)

```
Player refreshes server list
     |  DNS lookup of mc.example.com (and _minecraft._tcp.mc.example.com)
     v
Route 53 hosted zone ── query logging ──> CloudWatch Logs (us-east-1)
                                          /aws/route53/<zone-id>, 1-day retention
                                                 |
                                                 | subscription filter
                                                 v
                                          Wake Lambda (/minecraft/wake logs)
                                          ├─ hostname match (case-insensitive)
                                          ├─ DescribeInstances by tag
                                          │  minecraft:wake-target=MinecraftStack
                                          └─ StartInstances if state == stopped
                                                 |
                                                 v
                                          EC2 instance (us-west-2) boots,
                                          minecraft.service starts (~1-2 min)
```

---

## Component Descriptions

### EC2 Instance

- **Type**: `t3.medium` (2 vCPU, 4 GB RAM, Nitro-based)
- **AMI**: Amazon Linux 2023 (latest, resolved at `cdk synth` time)
- **Subnet**: Single public subnet (no NAT gateway)
- **Public IP**: Elastic IP only - no auto-assigned public IP

The instance is treated as **replaceable**. All persistent state lives on the EBS
volume and S3 bucket, both of which survive instance replacement or termination.

### Minecraft Service (systemd)

The Minecraft server runs as a direct foreground process under systemd, supervised by
`minecraft.service`. This means:

- `Restart=on-failure` reliably restarts the JVM after a crash.
- Exit code 0 (clean `/stop`) does not trigger a restart.
- `systemctl status minecraft.service` accurately reflects the JVM state.

A named pipe (FIFO) at `/run/minecraft/stdin` provides a console input channel.
The `start-minecraft.sh` wrapper creates the FIFO, opens it read/write on fd 3 (to
prevent EOF when individual writers close), then `exec`s the JVM with stdin from fd 3.

### EBS Data Volume

- All Minecraft server data lives at `/opt/minecraft` on the EBS volume.
- The volume is identified by its EBS Volume ID (via NVMe serial number in sysfs)
  rather than by Linux device name, which is non-deterministic on Nitro instances.
- The volume is mounted by filesystem UUID (from `/etc/fstab`) for stability across
  reboots.
- The volume is attached out-of-band via `CfnVolumeAttachment` rather than being
  listed in the instance's own block device mapping. `DeleteOnTermination` only
  applies to volumes declared in that mapping - `CfnVolumeAttachment` has no such
  property - so the data volume is never deleted when the instance terminates,
  regardless of how the instance is replaced or torn down.

### Bootstrap Asset

All instance-side files (installer, scripts, systemd units, CloudWatch config) are
packaged as a versioned CDK S3 asset. The EC2 user-data script (under 1 KB) downloads
and runs the installer. Integrity and authenticity come from the download being over
TLS, from the object key itself being content-addressed (a hash of the asset's
contents), and from the instance role being scoped to read only that exact object key
(`MinecraftBootstrapAssetAccess`) - not from a separate checksum step. This keeps
user-data well under the 16 KB limit and allows updates without re-creating the
instance (see [operations.md](operations.md)).

### Elastic IP

A static public IPv4 address allocated to the AWS account. It is associated with the
EC2 instance via a `CfnEIPAssociation` CloudFormation resource. When the instance is
replaced (stack update or manual), CloudFormation automatically re-creates the
association.

`RemovalPolicy.RETAIN` prevents `cdk destroy` from releasing the address. After
decommission, release it manually to stop ongoing charges:

```bash
aws ec2 release-address --allocation-id <EipAllocationId>
```

The allocation ID is a stack output (`EipAllocationId`).

### Idle Shutdown

`minecraft-idle.timer` runs `idle-check.sh` (as root) every minute:

1. Exit if `IDLE_SHUTDOWN_MINUTES` is 0, if `/opt/minecraft/.no-idle-shutdown`
   exists, or if `minecraft.service` is inactive (maintenance or restore). The last two
   also reset the idle clock.
2. Query the player count over the Server List Ping protocol (`mc-player-count`, the
   same request a client's server list makes). A failed query counts as zero players.
3. If players are online, or this is the first check since boot, record the time as
   last-active in `/run/minecraft-idle/` (tmpfs, so it is reset on every boot).
4. When no one has been online for `IDLE_SHUTDOWN_MINUTES`, run
   `minecraft-backup.service` once (best effort), then `systemctl poweroff`.
   `instanceInitiatedShutdownBehavior=stop` makes this an EC2 stop. `ExecStop` saves
   the world.

### Automatic Version Upgrades

Off by default (`autoUpgradeEnabled`). At boot, `minecraft-update.service` runs
`mc-update.sh apply` before `minecraft.service`. If Mojang has a newer release, it backs
up the world, keeps a local copy, and swaps `server.jar`. `minecraft-update-verify.service`
then waits for the server to report ready, and restores the old version and world if it
doesn't. `minecraft.service` is only ordered after the first unit and doesn't require it,
so a failed check never stops the server from starting. See
[auto-upgrade-plan.md](auto-upgrade-plan.md).

### Login Page

A Lambda behind a public function URL (`Task 13` in `minecraft-stack.ts`, code in
`infra/lambda/wake-link/index.py`). The names still say "wake link", which it replaced:
renaming the constructs would change the page's address.

- **Players:** created by the operator with `infra/scripts/players.sh`. Each is an SSM
  SecureString holding a salted scrypt hash of a generated password.
- **Sessions:** a cookie signed with the player's own hash, so there is no session store
  and no extra secret, and changing or removing a player ends their sessions.
- **GET is read-only.** It lists the servers with their state and, when running, asks
  Minecraft for the player count and version (Server List Ping). Chat apps fetch pasted
  links for previews, so GET must never start anything.
- **Starting** needs a session, and only works on a `stopped` instance.
- **Server list:** the `SERVERS` environment variable, with one entry today. Another
  server would also need its instance added to the Lambda's `ec2:StartInstances` scope.
- **Scope:** the Lambda can start only this instance (by ARN) and read only the players.

### DNS Wake (optional)

A Minecraft client resolves the server's hostname whenever it refreshes the server list.
`MinecraftWakeStack` (us-east-1, because Route 53 only delivers query logs there) turns
those lookups into a start:

- Route 53 query logging for the hosted zone is enabled by an `AwsCustomResource`.
  CloudFormation only models query logging on a hosted zone it owns, and this zone is
  referenced by ID.
- A CloudWatch Logs subscription sends every query line to the wake Lambda. The
  hostname match happens in the Lambda, not in the filter pattern, because resolvers
  may randomize letter case (DNS 0x20) and filter patterns are case-sensitive.
- The Lambda finds the instance by tag rather than by ID, so instance replacement
  needs no change to the wake stack. If more than one tagged instance exists (only
  during a deploy that replaces the instance), it does nothing.
- The A record TTL is 60 seconds so lookups reach Route 53 rather than a resolver cache.

### Backup Pipeline

1. systemd timer fires every hour (`OnCalendar=hourly`)
2. `backup.sh` checks `minecraft.service` is active
3. Acquires `flock` - prevents overlapping runs
4. Installs EXIT trap for `save-on`
5. Sends `save-off` and `save-all flush` to the FIFO
6. Polls `server.log` for `"Saved the game"` (30-second timeout)
7. Streams `tar | aws s3 cp` - no disk staging
8. Verifies upload via `head-object` (presence check + non-zero ContentLength)
9. Prunes backups beyond retention count (oldest first) - only on success
10. EXIT trap fires: `save-on` sent unconditionally

---

## Design Decisions

| Decision | Rationale |
|---|---|
| Single EC2 instance | Simplest architecture; meets requirements for a small group |
| EBS for world data | Block storage survives stop/start; lower latency than EFS for Minecraft I/O |
| Systemd direct supervision | Reliable crash detection; no multiplexer (tmux/screen) between systemd and JVM |
| FIFO for console input | Allows ExecStop and backup.sh to send commands without a PTY or RCON |
| CDK S3 asset for bootstrap | Stays under 16 KB user-data limit; supports updates via SSM re-run |
| No disk staging for backups | Eliminates risk of filling the data volume; streams directly to S3 |
| Elastic IP | Stable address across stop/start; eliminates IP-change friction |
| RemovalPolicy.RETAIN everywhere | Protects persistent data from accidental deletion during CDK operations |
| Stack termination protection | Prevents accidental `cdk destroy` from running without explicit override |
| No EC2 API termination protection | Instance is replaceable; data is protected by EBS and S3 retention policies |
| Idle shutdown via OS poweroff | No EC2 permissions needed on the instance role; `ExecStop` saves the world |
| SLP query for player count | TCP connection counting would mistake port scanners for players |
| DNS query logging for wake | Only option that works with the instance stopped and nothing else always-on; costs cents |
| Login page as the default trigger | No domain needed; costs nothing; the same ~2 min wait as DNS wake |
| Login page starts servers only on POST | Chat-app link previews issue GETs and must not wake the server |
| Wake not whitelist-gated | Server-list pings carry no identity; idle shutdown bounds the cost of unwanted wakes |

---

## Estimated Monthly Cost (us-west-2)

| Resource | Rate | 20 hrs/mo | 100 hrs/mo | 730 hrs/mo (24/7) |
|---|---|---|---|---|
| EC2 t3.medium | $0.0464/hr | $0.93 | $4.64 | $33.87 |
| Elastic IP | $0.005/hr flat | $3.65 | $3.65 | $3.65 |
| EBS gp3 20 GiB | $1.60/mo flat | $1.60 | $1.60 | $1.60 |
| S3 storage (~1 GB) | ~$0.023/GB-mo | $0.03 | $0.03 | $0.03 |
| CloudWatch Logs | $0.50/GB | ~$0.05 | ~$0.10 | ~$0.30 |
| Data transfer out | $0.09/GB | ~$0.10 | ~$0.30 | ~$1.00 |
| **Estimated total** | | **~$6.36** | **~$10.32** | **~$40.45** |

The Elastic IP is the dominant cost at low usage (20 hrs/month = ~$3.65 of the total).
It costs $0.005/hr whether the instance is running or stopped.

With idle shutdown, EC2 hours track actual play time plus about 10 minutes per
session, rather than however long the instance is left running. The login page is
effectively free: a few Lambda invocations a month, well inside the free tier.
DNS wake (optional) adds about
$0.50/month for the Route 53 hosted zone (if you don't already have one) and a
negligible amount for query logs and Lambda invocations.

> These are estimates. Actual costs depend on player count, world size, and data transfer.
> The AWS Budget resource in the stack sends an email alert at 80% and 100% of the
> configured monthly threshold.
