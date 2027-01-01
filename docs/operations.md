# Operations

This guide covers day-to-day operations: starting and stopping the server, checking
status, connecting to the console, managing the whitelist, and updating the bootstrap.

All administration commands use **AWS Systems Manager Session Manager**. No SSH key
or bastion host is needed.

---

## Prerequisites

Install the AWS CLI and Session Manager plugin:

```bash
# AWS CLI v2
# https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html

# Session Manager plugin
# https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html

# Verify
aws --version
session-manager-plugin --version
```

Set your default region:

```bash
export AWS_DEFAULT_REGION=us-west-2
```

Get the instance ID and Elastic IP from the CDK stack outputs:

```bash
aws cloudformation describe-stacks \
  --stack-name MinecraftStack \
  --query 'Stacks[0].Outputs' \
  --output table
```

---

## Starting the Server

Players can start the server themselves with the [wake link](#wake-link). If DNS wake
is enabled, refreshing their multiplayer server list also starts it. To start it
manually:

```bash
# Start the EC2 instance
aws ec2 start-instances --instance-ids <InstanceId>

# Wait for it to reach the running state
aws ec2 wait instance-running --instance-ids <InstanceId>

# The Minecraft service starts automatically via systemd.
# Allow ~60-90 seconds for the JVM to fully start.

# Confirm the Elastic IP (it does not change)
aws cloudformation describe-stacks \
  --stack-name MinecraftStack \
  --query 'Stacks[0].Outputs[?OutputKey==`ElasticIpAddress`].OutputValue' \
  --output text
```

The Minecraft connection address is: `<ElasticIpAddress>:25565`

---

## Stopping the Server

With idle shutdown enabled (the default), the instance stops itself 10 minutes after the
last player leaves, so manual stops are optional. Before stopping the EC2 instance, the systemd unit's `ExecStop` sends `save-all flush`
then `stop` to the Minecraft server via the FIFO console, and waits up to 90 seconds
for a clean exit. The world is saved before the instance powers off.

```bash
# Stop the EC2 instance (triggers graceful Minecraft shutdown via systemd)
aws ec2 stop-instances --instance-ids <InstanceId>

# Wait for the instance to reach the stopped state
aws ec2 wait instance-stopped --instance-ids <InstanceId>

echo "Instance stopped. EBS data volume and world data are preserved."
```

> **Note**: `stop-instances` sends ACPI shutdown to the OS, triggering `systemctl poweroff`,
> which runs `ExecStop` before powering off. The world is saved before shutdown completes.

---

## Checking Server Status

### EC2 Instance State

```bash
aws ec2 describe-instances \
  --instance-ids <InstanceId> \
  --query 'Reservations[0].Instances[0].State.Name' \
  --output text
```

### Minecraft Service Status (via SSM)

```bash
aws ssm start-session --target <InstanceId>
# Then in the session:
systemctl status minecraft.service
```

### Bootstrap Verification Checklist

After first boot (or after re-running the installer), verify all components started
correctly. CloudFormation reporting success does **not** prove bootstrap succeeded -
check the marker file.

```bash
# Connect via SSM Session Manager
aws ssm start-session --target <InstanceId>

# Run all checks:
cat /opt/minecraft/.bootstrap-complete     # Must show a timestamp
java -version                              # Must show openjdk version "25...
findmnt /opt/minecraft                     # Must show the EBS volume UUID mount
systemctl status minecraft.service         # Must show: active (running)
systemctl status amazon-cloudwatch-agent   # Must show: active (running)
systemctl status minecraft-backup.timer    # Must show: active (waiting)
systemctl status minecraft-idle.timer      # Must show: active (waiting)
tail -20 /var/log/minecraft/server.log     # Must show server startup messages
```

If the bootstrap marker is missing, check the user-data log:

```bash
cat /var/log/user-data.log
```

---

## Idle Shutdown and Auto-Start

### Idle shutdown

Every minute, `minecraft-idle.timer` checks how many players are online. After
`idleShutdownMinutes` (default 10, set in `infra/config/server-config.ts`) with nobody
online, the instance takes one final backup to S3 and then stops. Every boot starts a
fresh 10-minute grace period.

Idle shutdown never acts while `minecraft.service` is stopped (for example during
`restore.sh`). For any other maintenance where the server must stay up with nobody
online, pause it explicitly:

```bash
# Pause idle shutdown (survives reboots - it lives on the data volume)
sudo touch /opt/minecraft/.no-idle-shutdown

# Resume
sudo rm /opt/minecraft/.no-idle-shutdown

# Or stop the timer until the next boot
sudo systemctl stop minecraft-idle.timer
```

> Remember to remove `.no-idle-shutdown` when you're done. While it exists, the
> instance runs until it is stopped by hand.

Check what it's doing:

```bash
systemctl list-timers minecraft-idle.timer
tail -f /var/log/minecraft/idle.log     # IDLE_SHUTDOWN lines mark auto-stops
mc-player-count                         # current players online, as idle-check sees it
```

### Wake link

A secret HTTPS link that shows the server's status and has a **Start server** button.
No domain is needed. It's part of `MinecraftStack` (`wakeLinkEnabled`, on by default).

**One-time setup (operator, after review):**

```bash
# 1. Create the token (128-bit random hex). Never commit it.
aws ssm put-parameter --name /minecraft/wake-link-token \
  --type SecureString --value "$(openssl rand -hex 16)" \
  --profile <your-profile> --region us-west-2

# 2. Get the link's base URL from the stack outputs
aws cloudformation describe-stacks --stack-name MinecraftStack \
  --query 'Stacks[0].Outputs[?OutputKey==`WakeLinkUrl`].OutputValue' \
  --output text --profile <your-profile> --region us-west-2

# 3. Read the token back to build the link: <WakeLinkUrl>?key=<token>
aws ssm get-parameter --name /minecraft/wake-link-token --with-decryption \
  --query Parameter.Value --output text --profile <your-profile> --region us-west-2
```

The order doesn't matter: until the parameter exists, the link answers 403 to everyone.

**Player instructions:**

1. Open the link (bookmark it).
2. If it says **Server is asleep**, press **Start server**.
3. Wait about 2 minutes. Use **Check again** until it says **Server is online**, then
   join by IP as usual.

Opening the link only shows status. It starts nothing until someone presses the button,
so pasting it in Discord or another chat won't wake the server.

**Rotate the token** (for example, if the link was shared too widely):

```bash
aws ssm put-parameter --name /minecraft/wake-link-token --overwrite \
  --type SecureString --value "$(openssl rand -hex 16)" \
  --profile <your-profile> --region us-west-2
```

The old link stops working within 5 minutes. No redeploy is needed.

**Check what it's doing:**

```bash
# WAKE_LINK_START = started; WAKE_LINK_SKIPPED = already up; WAKE_LINK_DENIED = bad key
aws logs tail "$(aws cloudformation describe-stack-resources --stack-name MinecraftStack \
  --query "StackResources[?starts_with(LogicalResourceId, 'WakeLinkLogGroup')].PhysicalResourceId" \
  --output text)" --follow --region us-west-2
```

To turn the wake link off entirely, set `wakeLinkEnabled: false` and redeploy.

### DNS wake (auto-start, optional, needs a domain)

When `dnsHostname` and `hostedZoneId` are set and `autoStartOnDnsLookup` is `true`,
`cdk synth` also produces `MinecraftWakeStack` in **us-east-1**. Any DNS lookup of the
hostname then starts the stopped instance. The Minecraft client does such a lookup
every time it refreshes the server list.

**Player instructions:**

1. Add the server by **hostname** (e.g. `mc.example.com`), not by IP. Connecting by IP
   still works, but does not wake the server.
2. If the server shows as offline, it's starting. Wait about 2 minutes and refresh
   again.
3. Join once it shows as online.

**One-time setup (operator, after review):**

```bash
cd infra
# CDK must be bootstrapped in us-east-1 as well as the main region
npx cdk bootstrap aws://<account-id>/us-east-1 --profile <your-profile>

npx cdk diff MinecraftWakeStack --profile <your-profile>
npx cdk deploy MinecraftWakeStack --profile <your-profile>
```

Deploy the wake stack with plain `cdk deploy`, not `npm run deploy:all`. That wrapper
is built for `MinecraftStack`: it checks the Elastic IP output and writes
`minecraft-outputs.json`. The wake stack doesn't need redeploying when the instance is
replaced, because it finds the instance by tag.

The hosted zone must not already have a query logging configuration (Route 53 allows
one per zone). If it does, the deploy fails and rolls back cleanly.

**Check what it's doing:**

```bash
# WAKE_TRIGGERED = started the instance; WAKE_SKIPPED = already running/starting, etc.
aws logs tail /minecraft/wake --follow --region us-east-1
```

---

## Connecting to the Minecraft Console

The Minecraft server console is accessible via the FIFO at `/run/minecraft/stdin`.
Connect via SSM Session Manager first.

```bash
aws ssm start-session --target <InstanceId>
# Then in the session (as root or using sudo):
sudo -u minecraft bash

# Send a command to the Minecraft console:
echo "list" > /run/minecraft/stdin

# Watch the server log for output:
tail -f /var/log/minecraft/server.log
```

---

## Managing the Whitelist

The whitelist is managed entirely via Minecraft server console commands. No file
editing or server restart is needed.

```bash
# Connect via SSM Session Manager
aws ssm start-session --target <InstanceId>

# Add a player (by Minecraft username)
echo "whitelist add PlayerName" > /run/minecraft/stdin

# Remove a player
echo "whitelist remove PlayerName" > /run/minecraft/stdin

# List whitelisted players
echo "whitelist list" > /run/minecraft/stdin

# Reload whitelist from whitelist.json (if the file was edited manually)
echo "whitelist reload" > /run/minecraft/stdin

# Watch for confirmation in the server log
tail -20 /var/log/minecraft/server.log
```

> **Note**: Minecraft usernames are case-sensitive. Use the exact username as
> registered with the Mojang/Microsoft account.

---

## Viewing Logs

### On the Instance (via SSM)

```bash
# Live server log
tail -f /var/log/minecraft/server.log

# Backup log
tail -f /var/log/minecraft/backup.log

# Idle-shutdown log
tail -f /var/log/minecraft/idle.log

# User-data bootstrap log
cat /var/log/user-data.log
```

### In CloudWatch Logs (AWS Console or CLI)

```bash
# Tail server logs
aws logs tail /minecraft/server --follow --region us-west-2

# Tail backup logs
aws logs tail /minecraft/backup --follow --region us-west-2

# Idle-shutdown log (stream <instance-id>-idle in /minecraft/server)
aws logs tail /minecraft/server --log-stream-name-prefix i- --filter-pattern IDLE_SHUTDOWN --region us-west-2

# DNS wake decisions (us-east-1)
aws logs tail /minecraft/wake --follow --region us-east-1

# Search for backup failures in the last 24 hours
aws logs filter-log-events \
  --log-group-name /minecraft/backup \
  --filter-pattern "BACKUP_FAILED" \
  --start-time $(date -d '24 hours ago' +%s000) \
  --region us-west-2
```

---

## Running a Manual Backup

```bash
# Connect via SSM Session Manager
aws ssm start-session --target <InstanceId>

# Run backup manually as the minecraft user
sudo -u minecraft /usr/local/bin/backup.sh

# Or trigger via systemd
sudo systemctl start minecraft-backup.service

# Check the result
tail -20 /var/log/minecraft/backup.log
```

---

## Upgrading the Minecraft Version

Players can only join when their client version matches the server.

### Automatic upgrades

With `autoUpgradeEnabled: true` in `infra/config/server-config.ts` (off by default), the
server checks for a new official release at every boot and upgrades before Minecraft
starts. It backs up first, and goes back to the old version if the new one doesn't
start. `minecraftVersion` is then only the minimum version. See
[auto-upgrade-plan.md](auto-upgrade-plan.md) for how it works.

```bash
sudo mc-update.sh --check                     # installed vs latest; changes nothing
tail -50 /var/log/minecraft/upgrade.log       # also in CloudWatch: /minecraft/upgrade
sudo touch /opt/minecraft/.no-auto-upgrade    # pause
sudo rm /opt/minecraft/.no-auto-upgrade       # resume
sudo mc-update.sh --rollback                  # go back to the pre-upgrade copy
sudo rm /opt/minecraft/.update/failed-version # retry a version that was rolled back
```

`--rollback` removes everything played since the upgrade from the live world. The
replaced world is kept in `/opt/minecraft/.update/failed/` until the next upgrade.
If `minecraftVersion` in config is the version you rolled back from, lower it too, or the
next deploy installs it again.

If the upgrade or backup alarm fires, AWS emails the address in
`/minecraft/budget-alert-email`. Click the confirmation link AWS sends after the first
deploy, or no alerts arrive.

### Manual upgrades

To upgrade the server yourself, run this from `infra/` on your local machine:

```bash
scripts/upgrade-minecraft-version.sh 26.4.1
```

The script:

1. Checks that the version is a release in Mojang's manifest and runs on Java 25.
2. Refuses to downgrade. A world opened on a newer version can't be loaded by an
   older one.
3. Sets `minecraftVersion` in `infra/config/server-config.ts`.
4. Takes a verified backup to S3 over SSM, if the instance is running. Use
   `--skip-backup` to skip it.
5. Runs `scripts/deploy-check-and-push.sh`, which shows the change set and asks you
   to confirm. Changing the version changes user-data, so **`MinecraftInstance` is
   replaced**. `MinecraftDataVolume`, `MinecraftBackupBucket` and `MinecraftEip`
   must not appear as replaced.

The deploy should take about 10-20 minutes, with about 5-10 minutes of downtime.
These are estimates, not measured times. Before the volume handoff detaches the
world volume, the old instance is stopped cleanly, which runs `save-all flush` and
`stop`. The new instance's `install.sh` then downloads the new `server.jar`. The
first start on the new version upgrades the world.

Once the deploy finishes, check the new instance (new InstanceId in
`minecraft-outputs.json`):

```bash
cat /opt/minecraft/.minecraft-version     # New version
systemctl status minecraft.service        # active (running)
grep 'Done (' /var/log/minecraft/server.log
```

Commit the `server-config.ts` change.

**Rollback:** you can't just set the version back, because the world has already
been upgraded, and `install.sh` never replaces a newer version with an older one. After
a manual upgrade:

1. On the instance, pause automatic upgrades and remove the version marker, which lets
   `install.sh` install the older version:
   ```bash
   sudo touch /opt/minecraft/.no-auto-upgrade
   sudo rm /opt/minecraft/.minecraft-version
   ```
2. Set `minecraftVersion` back and deploy.
3. Restore the pre-upgrade backup the script took (see `docs/backup-and-restore.md`).

---

## Updating the Bootstrap Installer

User-data runs only on the first boot. To apply changes to the bootstrap scripts,
systemd units, or CloudWatch config after a CDK asset update:

### Option A: Re-run the Installer via SSM (Recommended)

```bash
# 1. Deploy the updated CDK stack (updates the S3 asset)
#    (from your local machine, after review)
cd infra && npx cdk deploy

# 2. Connect via SSM Session Manager
aws ssm start-session --target <InstanceId>

# 3. Download and re-run the installer
ASSET_BUCKET=$(aws cloudformation describe-stacks \
  --stack-name MinecraftStack \
  --query 'Stacks[0].Outputs[?OutputKey==`AssetBucket`].OutputValue' \
  --output text)
# (Obtain ASSET_KEY and ASSET_HASH from cdk.out or stack outputs)

aws s3 cp "s3://${ASSET_BUCKET}/${ASSET_KEY}" /tmp/bootstrap.zip
echo "${ASSET_HASH}  /tmp/bootstrap.zip" | sha256sum --check
unzip -q /tmp/bootstrap.zip -d /tmp/bootstrap
sudo /tmp/bootstrap/install.sh
```

> `install.sh` rewrites `/opt/minecraft/minecraft-env` from its environment. Export
> `IDLE_SHUTDOWN_MINUTES` (e.g. `10`) along with the other bootstrap variables before
> re-running it. If it's missing, idle shutdown is written as `0` (disabled).

### Option B: Replace the EC2 Instance

If a full re-bootstrap is needed (e.g., changing the AMI or instance type):

```bash
# 1. Take a manual backup first
sudo systemctl start minecraft-backup.service

# 2. Update config in server-config.ts, then deploy
cd infra && npx cdk deploy

# CDK will replace the instance. The EBS volume is preserved.
# The new instance downloads and runs the updated bootstrap on first boot.
```

> After instance replacement, the Elastic IP is automatically re-associated by
> CloudFormation. The EBS volume is re-attached. The world data is intact.

---

## Sending Server Commands

Any Minecraft server command can be sent via the FIFO:

```bash
# Announce a message to all players
echo "say Server will restart in 5 minutes" > /run/minecraft/stdin

# Check online players
echo "list" > /run/minecraft/stdin

# Give a player operator permissions
echo "op PlayerName" > /run/minecraft/stdin

# Set the time
echo "time set day" > /run/minecraft/stdin

# Save the world manually
echo "save-all" > /run/minecraft/stdin
```

Always watch `/var/log/minecraft/server.log` to see the output.
