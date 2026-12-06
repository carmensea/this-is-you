# Operations quickstart

For the admin (`boss`). The reasons behind each step are in [deployment.md](deployment.md).

The archive is published on its **own private Tailscale node** (its own hostname, no public domain, no Funnel), not on the host's shared node. Production is `https://archive.<tailnet>.ts.net`, staging is `https://archive-staging.<tailnet>.ts.net`. Both are on port 443, so browsers never share a cookie with Jellyfin, Navidrome or anything else on the host. Run everything from a checkout that only you (and root) can write, with everything committed (the installer refuses a dirty tree, and refuses to run from a folder the agent account can write; it installs the exact `HEAD` commit). `--allowed-logins` takes `name@domain` entries separated by commas.

## 1. Apply the ACL first

Follow [tailscale-acl.md](tailscale-acl.md) (only the tailnet owner can). It defines `tag:archive`, who owns it, and which two devices may reach it. Do this **before** installing anything: the installer joins the node with `--advertise-tags=tag:archive`, which the tailnet refuses until the tag exists and you own it.

## 2. Re-validate with staging, in the new mode

```sh
deploy/install-production.sh --dry-run --staging --retire-legacy-host-mapping --allowed-logins <your-tailscale-login>   # read it first, changes nothing
sudo deploy/install-production.sh --staging --retire-legacy-host-mapping --allowed-logins <your-tailscale-login>
```

- It starts a dedicated `tiy-tailscaled-this-is-you-staging` service and prints **one login link**. Open it once in a browser, signed in as the tailnet owner, and approve the device `archive-staging`. It waits up to 10 minutes (`TIY_TS_LOGIN_TIMEOUT` seconds). For an unattended join put an auth key in a root-only file (`chmod 600`, owned by root, ideally under `<root>/secrets/`; every directory above it must be root-owned, not group/other-writable, no symlinks, or the installer refuses it) and run with `TIY_TS_AUTHKEY_FILE=/path/to/file`; the key is never printed or logged.
- `--retire-legacy-host-mapping` is for the existing staging install that was published the old way (the host node's `:8451` mapping, the `inet tiy` firewall table, `tiy-nft.service`, the old record). After the new node is verified it removes **only** that exact mapping and its own firewall table, unit and record. If anything does not match exactly it removes nothing and prints what to do by hand. It never runs `tailscale serve reset`, and the host node's other mappings are compared before and after.
- Then: `sudo deploy/verify-readiness.sh --staging`, `deploy/test/test-helpers.sh` (no root needed) and `sudo deploy/test-restore.sh` (synthetic data only).
- `PENDING-OWNER` lines are things only you can do (ACL checks from other devices, a browser sign-in check). They are never passes and never failures. Open `https://archive-staging.<tailnet>.ts.net` on your laptop and phone: each must show the sign-in page, not "Forbidden".

## 3. Production (not run yet)

```sh
sudo deploy/install-production.sh --dry-run --allowed-logins <your-tailscale-login>
sudo deploy/install-production.sh --allowed-logins <your-tailscale-login>
```

Same login-link click, for the device `archive`. It saves a sanitized report under `/srv/this-is-you/reports/`, and exits non-zero if any check fails (rolling back only what that run created: its own node's mapping and, if that run started it, the node's service). Then set the two passphrases yourself; the installer prints the exact commands.

## 4. Backups are pending

The installer succeeds with no backup drive mounted. It installs the backup service and timer but does **not** enable the timer, says "backups are off until you mount a drive and re-run", and the readiness report lists backups as `PENDING-OWNER`. Mount the drive at `/mnt/this-is-you/backup-drive` and run the production installer again; then check `systemctl list-timers` the next day.

## Never

- `tailscale serve reset` or `tailscale funnel` on this host.
- Adding the `agent` account to `docker` or `sudo`.
- Running the installer from a folder the agent can write, or letting an agent run it. Typing the real backup passphrase on a machine you do not trust, or into the staging test.
