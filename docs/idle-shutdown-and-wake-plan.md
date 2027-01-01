# Plan: Idle Auto-Shutdown and Wake Link

Status: **deployed on 2027-01-01; live checks partly done** (see
[Verification](#verification)). DNS wake is built but not enabled.

> The wake link described here was later replaced by the login page. See
> [operations.md](operations.md#login-page).

## Context

The instance was once left running for several days with nobody playing. This plan
adds two things:

1. **Idle shutdown.** When no players have been online for 10 minutes, the server
   saves, backs up, and stops the instance.
2. **Player-triggered start.** Players can start the stopped server themselves,
   without an AWS login.

Both were previously listed as out of scope in [requirements.md](requirements.md).
They are now requirements 4–6 there.

## Decisions

| Question | Decision | Why |
|---|---|---|
| How to count players | Server List Ping to `127.0.0.1` (`mc-player-count`) | Counting TCP connections would mistake internet scanners on :25565 for players |
| How to stop | `systemctl poweroff` from the instance | `instanceInitiatedShutdownBehavior=stop` makes it an EC2 stop; `ExecStop` saves the world; the instance role needs **no** new EC2 permissions |
| Final backup before stopping | Yes, best effort | A world snapshot in S3 for every session, not just hourly |
| Start trigger (default) | **Wake link**: a secret HTTPS Lambda function URL | No domain to buy, costs nothing, same ~2 min wait as the alternatives |
| Start trigger (optional) | DNS wake: Route 53 query log → Lambda | The only trigger that fires from the Minecraft client's server-list refresh, but it needs a domain in Route 53 (about $9–22/yr: $3–16 for the domain, plus $6 for the hosted zone). Built, but dormant until `dnsHostname`/`hostedZoneId` are set |
| Limit starts to whitelisted players? | No (accepted) | A server-list ping or a link click carries no player identity. The whitelist still controls who can join, and idle shutdown limits each unwanted start to about 10 minutes |
| Wake link GET vs POST | GET is read-only; only POST starts | Chat apps (Discord, etc.) fetch pasted links to build previews |
| Where the wake-link secret lives | Operator-created SSM SecureString `/minecraft/wake-link-token` | Not in source, config, template, or Lambda env; can be rotated without a redeploy |
| Rejected alternatives | Free dynamic-DNS names; VPC flow logs on the Elastic IP; an always-on proxy instance | Dynamic DNS provides no query logs. Scanners would keep waking the server, and logs arrive minutes late. A proxy costs about $7/month |

## What was built

### Idle shutdown (on the instance)

- `infra/assets/mc-player-count.py`: an SLP client that prints `players.online` and
  reads the port from `server.properties`.
- `infra/assets/idle-check.sh`: runs every minute.
  - It skips when disabled, when `/opt/minecraft/.no-idle-shutdown` exists, or when
    `minecraft.service` is inactive (e.g. during a restore). The last two also reset
    the idle clock.
  - A failed player query counts as 0 players.
  - The idle clock is kept on tmpfs, so every boot gets a full grace period.
  - At the threshold it runs `minecraft-backup.service`, then `systemctl poweroff`.
- `infra/assets/minecraft-idle.{service,timer}`: run as root, every minute.
- `install.sh` installs and enables them and writes `IDLE_SHUTDOWN_MINUTES` to
  `minecraft-env`. The CloudWatch agent ships `/var/log/minecraft/idle.log`.
- Config: `idleShutdownMinutes` (default `10`; `0` disables it).

### Wake link (`MinecraftStack`, Task 13)

- `infra/lambda/wake-link/index.py` runs behind a function URL with auth type `NONE`.
  - Every request needs `?key=<token>`. The token is read from SSM, cached for 5
    minutes, and compared in constant time. A missing parameter, a token under 16
    characters, or a wrong key all get a 403.
  - GET shows a status page: asleep, starting, almost ready, online with the player
    count, or shutting down.
  - POST starts the instance only if it is `stopped`, then redirects (303) back to
    the status page.
  - Responses send `no-store`, `no-referrer` and `noindex`, plus a strict
    Content-Security-Policy.
- Role: `ec2:DescribeInstances` (`*`), `ec2:StartInstances` (this instance's ARN only),
  and `ssm:GetParameter` (the token parameter only).
- Output: `WakeLinkUrl`. Config: `wakeLinkEnabled` (default `true`).

### DNS wake (optional, `MinecraftWakeStack`, us-east-1)

- It is created only when `dnsHostname`, `hostedZoneId` and `autoStartOnDnsLookup` are
  all set.
- Route 53 query logging is enabled by an `AwsCustomResource`, because CloudFormation
  only supports it on zones it owns.
- A subscription filter sends the logs to a Lambda. The Lambda does a case-insensitive
  hostname match, so the client's SRV lookup also counts.
- `StartInstances` is conditioned on the `minecraft:wake-target` tag. The instance
  carries that tag, and the A-record TTL is lowered to 60 seconds.

## Rollout (operator, after review)

Steps 1 and 2 were done on 2027-01-01. The login page replaced steps 3 and 4: players are
added with `infra/scripts/players.sh` instead of sharing a token. Step 5 is optional and
not started. The original steps are kept for reference.

1. `cd infra && npm run predeploy`, then `npx cdk diff MinecraftStack`. Expect
   instance replacement (the asset/user-data changed; handled by the existing volume
   handoff), plus the new wake-link Lambda, function URL and permissions.
2. Deploy `MinecraftStack` (`npm run deploy:all`).
3. Create the wake-link token:
   ```bash
   aws ssm put-parameter --name /minecraft/wake-link-token \
     --type SecureString --value "$(openssl rand -hex 16)" --region us-west-2
   ```
4. Share `<WakeLinkUrl>?key=<token>` with players. See
   [operations.md](operations.md#login-page).
5. *(Optional, later)* To enable DNS wake: register a domain, set `dnsHostname` and
   `hostedZoneId`, run `cdk bootstrap` for us-east-1, then
   `npx cdk deploy MinecraftWakeStack`.

## Verification

- **Local (done):** tsc, 70 jest tests, 94 bats tests (`idle-check.bats`,
  `player-count.bats` and `wake-link.bats` are new), and `cdk synth`. The wake-link
  asset contains only `index.py`.
- **After deploy** (updated 2027-01-01 for the login page, which replaced the wake link):
  - [x] The idle timer runs: `idle.log` shows "idle clock started (players=0, shutdown
        after 10 min idle)".
  - [x] A player created with `players.sh` can log in to the login page.
  - [ ] Join with a 26.4.1 client and confirm the world is intact.
  - [ ] With nobody online, the instance stops itself about 12 minutes after boot, and
        a fresh backup appears in S3. Not seen yet: on 2027-01-01 the instance was
        stopped by a stop request about 6 minutes after the idle clock started.
  - [ ] Pressing **Start** on the login page starts the stopped instance, and the page
        then shows the server as online.
  - [ ] Pasting the page link in a chat app does not start the server.

## Known limitations

- Wake requires a manual step outside the Minecraft client (open the link and press
  Start). Only DNS wake avoids that, and it needs a domain.
- Anyone with the link can start the server. If it leaks, rotate the token.
- If `install.sh` is re-run by hand over SSM without `IDLE_SHUTDOWN_MINUTES`
  exported, idle shutdown is written as disabled.
- While `.no-idle-shutdown` exists, or `minecraft.service` is stopped, the instance
  never stops itself.
