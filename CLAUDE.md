# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

AWS CDK (TypeScript) project that provisions a single EC2 instance running a
Minecraft Java Edition server, with a persistent EBS data volume, hourly backups
to S3, a static Elastic IP, and admin access via SSM Session Manager (no SSH).
All CDK code lives under `infra/`; instance-side bash/systemd assets live under
`infra/assets/`; design docs live under `docs/`.

Read `docs/architecture.md` (component design + diagram), `docs/requirements.md`
(authoritative spec), and `docs/security.md` before making infrastructure changes -
they define constraints (e.g. no SSH, least-privilege IAM, `RemovalPolicy.RETAIN`
on stateful resources) that a change should not silently violate.

## Commands

All commands run from `infra/`:

```bash
npm run build          # tsc type-check (noEmit)
npm run watch          # tsc -w
npm test               # jest - CDK assertion tests in infra/test/*.test.ts
npm run test:shell     # bats - backup/restore script tests
npm run predeploy      # all local pre-deploy checks
npx jest -t "<name>"   # run a single test by name
npx cdk synth          # emit CloudFormation template to cdk.out/
npx cdk diff           # compare deployed stack with current code
npx cdk deploy         # deploy - see "Safety" below
```

`npx cdk` and jest are invoked via `npx`/`npm` scripts - there is no global CDK
install assumed. `cdk.json` runs the app as `npx tsc && npx tsx bin/minecraft.ts`,
so `cdk synth`/`diff`/`deploy` type-check first.

## Safety - read before touching infra

- **Never run `cdk deploy` or any AWS-mutating command** (`aws ec2 start/stop-instances`,
  `aws s3`, etc.) without the operator's explicit review and approval. This is a hard
  requirement from `docs/requirements.md`, not just a convention. `cdk synth`/`diff`
  and `npm test` are read-only/local and fine to run freely.
- `infra/config/server-config.ts` has `minecraftEulaAccepted: false` as the committed
  default. Never change this to `true` in a commit - `install.sh` refuses to run the
  server unless it's `true`, and flipping it is a local-only, operator-driven decision
  (see `docs/security.md`).
- Stateful resources (EBS data volume, S3 backup bucket, Elastic IP) use
  `RemovalPolicy.RETAIN` deliberately. Don't change these to `DESTROY`.
- The stack has `terminationProtection = true`. Don't disable it in code as a
  workaround for a blocked `cdk destroy`.
- No SSH: the security group intentionally has exactly one inbound rule (Minecraft's
  port, from `config.minecraftPort`). Don't add a port-22 rule or a KeyPair.

## Architecture

Three CDK stack files exist in `infra/lib/`; two are real:

- `minecraft-stack.ts` - the actual stack, instantiated in `bin/minecraft.ts` as
  `MinecraftStack`. All work happens here.
- `minecraft-wake-stack.ts` - `MinecraftWakeStack`, optional DNS-triggered
  auto-start. Instantiated in `bin/minecraft.ts` only when `dnsHostname` and
  `hostedZoneId` are set and `autoStartOnDnsLookup` is true. It always lives in
  **us-east-1**, because Route 53 only sends query logs there. It finds the instance
  by the `minecraft:wake-target` tag (`WAKE_TARGET_TAG_KEY`), not by a cross-stack
  reference. Keep its Lambda start-only and tag-scoped.
- `infra-stack.ts` - leftover `cdk init` boilerplate (`InfraStack`), not imported
  or deployed anywhere. `test/infra.test.ts` is its matching stub, fully commented
  out. Ignore both unless explicitly asked to clean them up.

`MinecraftStack` (`infra/lib/minecraft-stack.ts`) is organized as one linear
constructor with commented `// Task N` sections; when extending it, follow that
section grouping (VPC/SG, EBS+S3, IAM, bootstrap asset, CloudWatch/budget, EIP+DNS,
EC2 instance, login page, outputs) rather than scattering new resources.

Key design points that shape how changes should be made:

- **Everything server-side is a versioned S3 asset, not inline user-data.** User-data
  (built in `minecraft-stack.ts`) is a small script (<1 KB) that downloads
  `infra/assets/` as a zip, SHA256-verifies it, and runs `install.sh`. To change
  server/backup behavior, edit files under `infra/assets/` (`install.sh`,
  `start-minecraft.sh`, `backup.sh`, `restore.sh`, systemd units,
  `cloudwatch-agent-config.json`) - don't add logic directly into the CDK-generated
  user-data string unless it's a new environment variable to pass through.
- **Config is centralized** in `infra/config/server-config.ts` (`ServerConfig`
  interface + `defaultConfig`). All tunables (instance type, Minecraft version,
  volume size, Java heap, backup retention, budget, optional DNS) flow from there
  into both the CDK stack and, via user-data environment variables, into
  `install.sh`.
- **The EBS volume is identified by Volume ID -> NVMe serial, not by Linux device
  name** (`find-ebs-device.sh`), because Nitro instances don't guarantee `/dev/sdf`
  naming. It's then mounted by filesystem UUID via `/etc/fstab` for stability across
  reboots. The instance role has no `ec2:AttachVolume`; attachment is a
  `CfnVolumeAttachment` done by CloudFormation at deploy time.
- **Minecraft runs as a direct systemd-supervised foreground JVM**, not inside
  tmux/screen. Console input goes through a FIFO at `/run/minecraft/stdin`, opened
  read/write on fd 3 by `start-minecraft.sh` so it doesn't EOF between writers.
  `backup.sh` and `ExecStop` both send commands (`save-off`, `save-all flush`,
  `stop`) through this FIFO rather than RCON.
- **Backups stream directly to S3 with no disk staging**: `tar | aws s3 cp -` piped
  straight up, verified after the fact with `head-object`, and only then are old
  backups (beyond `backupRetentionCount`) pruned - so a failed/unverified upload
  never causes data loss. `backup.sh` uses `flock` to prevent overlapping runs and
  a bash `EXIT` trap to unconditionally send `save-on`, even on failure.
- **Idle shutdown is OS-initiated**: `idle-check.sh` (every minute via
  `minecraft-idle.timer`) asks `mc-player-count` how many players are online. It uses
  Server List Ping, not TCP connection counts, because port scanners would look like
  players. After `idleShutdownMinutes` with nobody online it runs a final backup and
  then `systemctl poweroff`. `instanceInitiatedShutdownBehavior=stop` makes that an
  EC2 stop, so the instance role needs no EC2 permissions. Don't give it any.
- **Automatic upgrades run only at boot**: `mc-update.sh apply` runs before
  `minecraft.service` and `verify` after it. Both must always exit 0, and
  `minecraft.service` must never `Require` them, so a failed check can't stop the server
  from starting. `minecraftVersion` is a minimum: `install.sh` must never downgrade,
  because an older server can't safely open a newer world.
- **The login page is a public Lambda function URL that checks logins itself** (Task 13;
  code in `infra/lambda/wake-link/index.py`, deployed with `Code.fromAsset`). Players are
  SSM SecureStrings under `/minecraft/players/`, created only by `scripts/players.sh` with
  generated passwords. Never put passwords or hashes in source, config, or Lambda env
  vars. The name and scrypt settings must match in both files. GET must stay read-only,
  because chat link previews issue GETs; only a logged-in POST may call `StartInstances`.
  Its role is start-only, scoped to this one instance ARN. The construct IDs keep the old
  "WakeLink" name, because renaming them would change the page's address.
- **Bootstrap is idempotent and safe to re-run**: `install.sh` re-run via SSM
  (documented in `docs/operations.md`) skips already-done steps (existing user,
  formatted filesystem, downloaded jar) and never overwrites operator-modified
  `server.properties`/`whitelist.json`. This is the supported path for applying
  asset changes to a running instance without replacing it.
- Everything administrative goes through **SSM Session Manager**, never SSH -
  `docs/operations.md` has the exact commands for start/stop/status/console/logs/backup.

## Tests

- `infra/test/*.test.ts` - Jest + `aws-cdk-lib/assertions` `Template` snapshots
  against synthesized CloudFormation from `MinecraftStack` (security group rules,
  IAM policy scoping, resource properties, etc.). Use `makeStack(overrides)` helper
  to build a `Template` with a partial `ServerConfig` override.
- `infra/test/minecraft-wake-stack.test.ts` - the same style of assertions for
  `MinecraftWakeStack`.
- `infra/test/*.bats` - bats tests for the instance-side scripts in isolation:
  backup, restore, storage, `idle-check.sh`, `mc-update.sh`, `mc-player-count.py` (against a fake
  SLP server), and the login page with
  `players.sh` (`login-page.bats`, against a fake boto3 and aws CLI; it
  runs python with `-B` so no `__pycache__` ends up in the deployed Lambda
  directory). `npm run test:shell` runs them all;
  they mock `aws`, `systemctl`, and filesystem interactions so no real AWS access or
  running Minecraft server is needed.
