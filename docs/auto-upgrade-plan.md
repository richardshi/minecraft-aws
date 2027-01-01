# Plan: Automatic Minecraft Version Upgrades

Status: **deployed on 2027-01-01, still switched off** (`autoUpgradeEnabled: false`).
Next: step 2 of the [rollout](#rollout).

## Context

The Minecraft launcher updates players' clients as soon as a release comes out. The
server stays on `minecraftVersion` until an operator upgrades it, and until then it
rejects updated clients ("Incompatible client! Please use 26.4"). This happened with
26.4.1, released nine days after 26.4.

The server is off most of the time. It is started only when someone wants to play, so
**startup is when the version matters, and when somebody is waiting to join**.

Goal: every time the server starts, it is already on the latest official release, with
no operator action and no risk to the world.

## Summary

At every boot, before Minecraft starts, a script on the instance (`mc-update.sh`)
compares the installed version with Mojang's latest release. If there is a newer one,
it backs up the world and swaps `server.jar`. Minecraft then starts once, on the new
version. A second step checks that it came up, and rolls back if it didn't.

```
boot
 -> mc-update.sh apply        (before minecraft.service)
      new release? -> Java OK? -> download + verify jar -> back up -> swap jar
 -> minecraft.service starts
 -> mc-update.sh verify       (only if the jar was swapped)
      ready within 5 min: done
      otherwise: restore old jar + world, skip this version, raise alarm
```

There is no timer. Nothing runs while the instance is off, and the check never starts
the instance. Checking is free; it should add a second or two to a normal start.

## Decisions

| Question | Decision | Why |
|---|---|---|
| When to check | Every boot, before Minecraft starts | The server starts only when someone wants to play. Nobody is connected yet, and the world isn't in use |
| Where it runs | On the instance, as systemd units | No new AWS permissions or deploy credentials, and no instance replacement (estimated 5-10 min of downtime) |
| Which versions | `latest.release` in Mojang's manifest | The launcher's "Latest release" uses the same value. Never snapshots or release candidates |
| Waiting period after a release | None | Clients update right away, so waiting prolongs the problem. Backup and rollback cover a release that won't start |
| If the check or the upgrade preparation fails | Start the current version | A Mojang outage must never stop people from playing |
| `minecraftVersion` in config | Becomes the **minimum** version | Otherwise the next deploy would downgrade the server (see below) |
| New Java version required | Don't upgrade; raise an alarm | Changing Java is a reviewed change to `install.sh` |

### Alternatives rejected

- **Daily or more frequent timer.** The instance is usually off at any fixed time. While
  it's on, people are usually playing, so an upgrade would have to wait anyway.
- **Upgrade after Minecraft has started.** Starts the server twice, and anyone who joins
  quickly on the old version would block the upgrade.
- **Scheduled Lambda or GitHub Action that runs `cdk deploy`.** Needs standing deploy
  credentials, replaces the EC2 instance for every patch release, and conflicts with
  the rule that an operator approves every deploy.
- **Bot that opens a version-bump PR.** Safe, but someone still has to merge and
  deploy, so it isn't automatic.

## Why `minecraftVersion` is now a minimum

Before this change, `install.sh` replaced the jar whenever the installed version *differs* from
`MINECRAFT_VERSION`. Suppose the server has upgraded itself to 26.5 while config still
says 26.4.1. The next deploy, for any reason, would put the 26.4.1 jar on a 26.5 world,
which the older version can't safely open.

`install.sh` therefore installs `MINECRAFT_VERSION` only when no version is
installed, or the installed one is **older**. If the installed version is newer, it
keeps it and logs that. The version marker is on the data volume, so it survives
instance replacement.

## Upgrade sequence

**Apply (before `minecraft.service`)**

1. Exit if auto-upgrade is off or `/opt/minecraft/.no-auto-upgrade` exists.
2. Fetch the manifest, with a 10-second limit. Exit if the latest release isn't newer
   than the installed version, or is marked as failed.
3. Confirm that the release runs on the installed Java, and that there is free disk
   space for two more copies of the world (one for the backup copy, one for a rollback)
   plus the jars.
4. Download the jar to a temporary file and verify its SHA1.
5. Back up the world to S3 under a separate `pre-upgrade/` prefix, keeping the last 3.
   Regular backups keep only 5, so hourly backups would soon push this one out.
6. Copy the world and the old jar to `/opt/minecraft/.update/pre-upgrade/`.
7. Write an "upgrade in progress" marker, then swap the jar.

If anything in steps 2-6 fails, the script logs it and exits successfully, and the
current version starts as usual. The unit has an overall time limit, and
`minecraft.service` is ordered after it but doesn't require it.

**Verify (after `minecraft.service`, only if the marker exists)**

8. Wait up to 5 minutes for `Done (` in the server log.
9. **Success:** update the version marker, clear the in-progress marker, and log
   `UPGRADE_SUCCESS`. Keep the local copy until the next upgrade.
10. **Failure:** stop the server, move the new world aside to `.update/failed/` (kept
    until the next upgrade), restore the old world and jar, and start the old version. Mark the new version as failed so it isn't retried, and log
    `UPGRADE_FAILED`. The next release is tried as normal.

Verify is a separate unit because the first step has to finish before Minecraft starts.

Automatic rollback only happens if the server never reported ready. Nobody can have
joined by then, so it can't lose anyone's progress.

If the instance stops mid-upgrade, the in-progress marker is still there at next boot.
What `apply` does next depends on how far the upgrade got:

- Jar not swapped yet: nothing to undo; start the old version.
- Jar swapped, and the log shows that the new version had become ready: keep it, because
  people may have played since.
- Otherwise: restore the pre-upgrade copy and start the old version. The upgrade is
  tried again at the following boot.

## What players see

- **Normal start:** no noticeable change.
- **First start after a release:** estimated 1-3 minutes longer, once. Everyone then
  needs the new version, which the launcher installs by default.
- **Release during a session:** nothing changes for people already playing. Someone
  whose client has already updated can't join until the server is next started.

The login page shows which version the running server uses.

## What changed

| File | Change |
|---|---|
| `infra/assets/mc-update.sh` | New. `apply` and `verify`, plus `--check` (report only) and `--rollback` (operator use) |
| `infra/assets/minecraft-update.service`, `minecraft-update-verify.service` | New. Run as root at boot, before and after `minecraft.service` |
| `infra/assets/install.sh` | Never downgrade; install and enable the new units; run `apply` before the first start on a new instance |
| `infra/assets/backup.sh` | Mode for a stopped server (today it skips the backup); configurable S3 prefix and retention |
| `infra/assets/restore.sh` | Refuse to run while an upgrade is in progress |
| `infra/assets/cloudwatch-agent-config.json` | Ship `upgrade.log` |
| `infra/config/server-config.ts` | `autoUpgradeEnabled` (default `false` until the rollout below is done); `minecraftVersion` documented as a minimum |
| `infra/lib/minecraft-stack.ts` | Pass the setting to user-data; `UPGRADE_FAILED` metric filter and alarm; email notification |
| `infra/scripts/upgrade-minecraft-version.sh` | No change. Still works for manual upgrades |
| `docs/` | Update operations, requirements, architecture and security |

Alarms used to notify nobody, because they had no action attached. The upgrade and
backup-failure alarms now email the address in `/minecraft/budget-alert-email`. AWS
sends a confirmation link first, and **nothing is delivered until it is clicked**. The
upgrade alarm also covers `UPGRADE_BLOCKED`: a release that exists but can't be
installed (newer Java needed, disk full, backup failed).

Idle shutdown needs no change. It ignores the instance while `minecraft.service` is
inactive, and its 10-minute grace period is longer than the 5-minute verify step.

## Security

- No new inbound ports or IAM permissions for the instance. Its role can already write
  to the whole backup bucket.
- The instance will run new Mojang code without anyone reviewing it. Downloads use
  HTTPS and only Mojang hosts, and are checked against the manifest's SHA1. That
  protects against corruption, not against a compromise of Mojang itself.
- The server still runs as the unprivileged `minecraft` user.
- New versions are installed under the operator's existing EULA acceptance. The EULA
  guard in `install.sh` is unchanged.

## Operator controls

```bash
sudo mc-update.sh --check                     # installed vs latest; changes nothing
sudo touch /opt/minecraft/.no-auto-upgrade    # pause
sudo rm /opt/minecraft/.no-auto-upgrade       # resume
sudo mc-update.sh --rollback                  # go back to the pre-upgrade copy
```

`--rollback` removes everything played since the upgrade from the live world, so it asks
for confirmation. The replaced world is kept in `.update/failed/` until the next upgrade.
It also marks the version as failed, so it isn't reinstalled at the next boot.

## Testing

- **bats, with a fake manifest and fake `systemctl`/`aws`:** up to date; newer release;
  snapshot ignored; manifest unreachable or slow; bad SHA1; newer Java needed; low disk
  space; backup fails; server doesn't become ready; failed version skipped; interrupted
  upgrade recovered.
- **`install.sh`:** never downgrades; still installs on an empty volume; still upgrades
  an older version.
- **jest:** setting in user-data, alarm and its email action, no new instance IAM
  permissions.
- **Not covered by the automated tests:** systemd ordering at a real boot, and a real
  Minecraft server converting a real world.
- **Before enabling it for real:** start an older version with a copy of the world,
  let it upgrade, then force a failure and confirm the rollback.

## Rollout

1. **Done (2027-01-01).** Deploy with `autoUpgradeEnabled: false`. This replaces the
   instance. Click the confirmation link in the email from AWS. The server came up on
   26.4.1 and `upgrade.log` says "auto-upgrade is disabled", as expected.
2. **To do.** Run `sudo mc-update.sh --check` on the instance and confirm that the
   result is right.
3. **To do.** Do the upgrade and rollback trial described under [Testing](#testing).
4. **To do.** Set `autoUpgradeEnabled: true` and deploy. This replaces the instance again. Later Minecraft releases need no deploy.

## Known limitations

- A world problem that appears only after the server reports ready isn't rolled back
  automatically. Use `--rollback` or the `pre-upgrade/` backup.
- A server left running continuously doesn't upgrade until it is next started.
- The version in git can lag behind the running one. `mc-update.sh --check` or the
  server list shows the real version.
- A rollback restores the world and the jar, not `server.properties` or the whitelist.
  Those are in the S3 backup.
- Mods and plugins aren't supported, as today.
