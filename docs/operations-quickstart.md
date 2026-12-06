# Operations quickstart

For the admin (`boss`). The reasons behind each step are in [deployment.md](deployment.md).

## The one command

From a checkout of this repository that only you (and root) can write, with everything committed (the installer refuses a dirty tree, and refuses to run from a folder the agent account can write; it installs the exact `HEAD` commit):

```sh
sudo deploy/install-production.sh --allowed-logins <your-tailscale-login>
```

Look first with `--dry-run`. `--allowed-logins` takes `name@domain` entries separated by commas; an empty or malformed list is refused. Try the copy that touches nothing real with `--staging` (port 8451, `/srv/this-is-you-staging`, synthetic data only). It is safe to run again. It only adds one `tailscale serve` mapping (port 8450) and never resets the others. It saves a sanitized report under `/srv/this-is-you/reports/`.

## Then

1. The installer exits non-zero if any readiness check fails, and stops before publishing if the local isolation checks fail. Read the report's last line. `RESULT: PASS` is wanted, and `PENDING-OWNER` lines are things only you can do (ACL deny tests from an unapproved device); they are never passes. Any `FAIL` line says what to fix. Run it again any time: `sudo deploy/verify-readiness.sh`.
2. Set the sign-in passphrase and the backup passphrase yourself. The installer prints the two exact commands (`... exec app python -m this_is_you set-passphrase` and `... backup-key set`). Write the backup passphrase down somewhere that is not this machine.
3. Paste `deploy/tailscale-acl-snippet.json` into the Tailscale admin console (only the tailnet owner can). Check it as described in [deployment.md section 4](deployment.md#the-tailnet-acl-only-the-tailscale-owner-can-do-this).
4. Open `https://<machine>.<tailnet>.ts.net:8450` on `macbook-air-2` or `iphone193`, and sign in. Do this on both the phone and the laptop: each must show the sign-in page (not "Forbidden" and not a blank page). `verify-readiness.sh` cannot prove this from the host, so its end-to-end probe is `PENDING-OWNER` unless the host's own tailnet identity is allow-listed; this browser check is the real test.
5. Mount the backup drive and run the installer again so backups are enabled, then check `systemctl list-timers` the next day.

## Staging check of backups

```sh
sudo deploy/install-production.sh --staging --allowed-logins <your-tailscale-login>
deploy/test/test-helpers.sh           # no root needed: self-test of the helper functions
sudo deploy/test-restore.sh          # synthetic data and a made-up passphrase: staging only
```

## Never

- `tailscale serve reset` or `tailscale funnel` on this host.
- Adding the `agent` account to `docker` or `sudo`.
- Typing the real backup passphrase on a machine you do not trust, or into the staging test.
