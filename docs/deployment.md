# Self-hosting on a Linux mini PC

This runs This Is You on an always-on Ubuntu Server machine, reachable only from your own devices through Tailscale, on its **own private Tailscale node** (its own hostname, no public domain, no Funnel). Nothing is published to the LAN or the internet, and neither container has a network at all.

**Status: not yet verified with real records on the real machine.** The earlier design was tested on an Ubuntu 24.04 ARM64 virtual machine with a stand-in proxy. The current design (a dedicated userspace tailscaled per deployment publishing a unix socket, containers with no network) replaces an intermediate one that published on the host's shared Tailscale node, ports 8450/8451, which let other apps on the host receive the session cookie (browsers share cookies across ports of one hostname). Several parts need root and a real tailnet and have not run yet: see [section 9](#9-what-must-be-tested-on-the-real-machine). Earlier results: [docs/reports/2026-11-03-linux-verification.md](reports/2026-11-03-linux-verification.md) (describes the older proxy design).

In a hurry? [docs/operations-quickstart.md](operations-quickstart.md) has the one command and the next steps.

## 1. How it fits together

```
your device --tailnet HTTPS--> [own tailscaled, userspace, node "archive": serve, port 443] --unix socket--> [app] --socket + one open file--> [reader]
                                systemd unit tiy-tailscaled-<project>, root           network_mode: none   /data, backups        network_mode: none
```

| Part | Runs as | Can reach | Cannot reach |
|---|---|---|---|
| the deployment's own `tailscaled` | root | The tailnet (as its own node), and the app's socket | Records (it forwards bytes and adds the sender's identity). It has no host network interface, so no local process can dial it |
| `app` | `this-is-you` (10001) | The archive, the backup drive, the reader's socket | Any network, the internet, other containers |
| `reader` | `this-is-you-reader` (10002) | The one open file it is handed | Network, archive, backups, everything else |

Both containers have a read-only filesystem, no capabilities and `no-new-privileges`. No port is published, and there is **no Tailscale key or state in any container**: a separate `tailscaled` service on the host (one per deployment, its state under `<root>/tailscale/`, mode 0700, root only) does the publishing. The host's main Tailscale node and its serve config are never modified. The only thing between a signed-in tailnet device and the app is one unix socket, `/srv/this-is-you/run/app.sock`, in a folder owned by 10001 with mode 0700. Only root and the app can use it. The development account cannot even open it.

**Who may sign in.** Tailscale serve adds the sender's login (`Tailscale-User-Login`) to each request. The app accepts only the logins in `THIS_IS_YOU_ALLOWED_LOGINS` and still asks for the passphrase. A tailnet ACL ([tailscale-acl.md](tailscale-acl.md)) narrows who can connect at all.

**Why the reader has its own container.** Bubblewrap does not run on stock Ubuntu 24.04, on the host or in Docker, even with Docker's seccomp and AppArmor protection turned off. Making it work would mean weakening other protections, so this uses Docker's own isolation instead. The app checks at every start that the reader really has no network and cannot see the archive. If either stops being true, nothing is read. The reader has 2 GB of memory and 64 processes, because local OCR of scanned pages is the heaviest thing it does. Everything else about it stays locked down.

**Its own node, name and port.** Each deployment is a separate tailnet device: production `archive`, staging `archive-staging` (override with `--ts-hostname`). Both are served on HTTPS 443, so the public origin has no port: `https://archive.<tailnet>.ts.net`. The installer reads that name from the node's own `tailscale status --json` after it joins, never guesses it, and requires it to be exactly `<hostname>.<tailnet suffix>`, where the suffix is read (read-only) from the host's main node before anything is changed. A node that joined a different tailnet (for example through a wrong auth key) or that Tailscale renamed (`archive-1`) is logged out and refused before the origin is written or anything is published. The host's main node must therefore be running. The app derives its session cookie name from the origin's port, so the cookie is `__Host-tiy_session_443`; an origin without a port is accepted, and tailscaled's `X-Forwarded-Host` is then the bare hostname. Because the hostname is its own, no other app on this host shares the cookie scope.

Each node listens on its own UDP port (for WireGuard) chosen by the installer from 41642 upward: never the host node's 41641, never one another deployment recorded, never one in use; it is kept in `/etc/tiy/deployments.d/<project>` and reused on re-runs (`TIY_TS_UDP_PORT` to request one). The record also holds the root, data, run and socket paths, the backup parent and the hostname, and a new install refuses any overlap with another record (including an old two-number record, with rewrite instructions).

**Joining.** Interactive by default: `tailscale up --hostname=<name> --advertise-tags=tag:archive --accept-dns=false --accept-routes=false` prints a one-time login link; the installer shows it once and waits (default 600 s, `TIY_TS_LOGIN_TIMEOUT`). For an unattended join, point `TIY_TS_AUTHKEY_FILE` at a root-owned, 0600 file, ideally under the deployment's root-only secrets directory (`<root>/secrets/`). The installer refuses the file unless every directory above it is a real directory (no symlink) owned by root and not writable by group or others, so the development account cannot swap the path between the check and the join; tailscale reads it itself (`--auth-key=file:...`), so the key is never printed, logged or put in a unit or command line. `--shields-up` is deliberately **not** used: it would block the very incoming connections this node exists to serve. The exposure is bounded instead by the ACL, by Funnel being off, and by the node doing only one thing (serving one unix socket); `--accept-dns=false` and `--accept-routes=false` keep it from changing host DNS or routes.

**The service.** `tiy-tailscaled-<project>.service` runs the host's `tailscaled` with `--tun=userspace-networking` (no tun device, no host interface: local processes, including the development account, cannot dial it), its own `--state`, `--statedir`, `--socket` and `--port`, and `--no-logs-no-support`. It is hardened with `NoNewPrivileges`, `ProtectHome`, `PrivateTmp`, `ProtectSystem=strict` with write access only to `<root>/tailscale`, kernel and cgroup protections and a restricted address-family set. It runs **as root on purpose** (a comment in the unit says so): the app's socket sits in a directory owned by uid 10001 with mode 0700, which only root can enter. The unit is generated by the installer and compared by `verify-readiness.sh`. The `ProtectSystem=strict` and address-family lines could not be exercised without root and a real tailnet; if a start fails because of one of them, `journalctl -u tiy-tailscaled-<project>` names it.

**Old design on the same host.** An install made by the earlier design (the host node mapping `:8451` to the staging socket, nft table `inet tiy`, `tiy-nft.service`, a record with `uid` and `port`) is detected and the installer stops until you pass `--retire-legacy-host-mapping`. After the new node is verified, that flag removes only an exactly matching old mapping (host name and port, a single `/` handler, our socket, Funnel off, no foreground override), the firewall file and unit if they are byte-for-byte what the old installer wrote for this one deployment, the table, and the old record. The LIVE `nft list table inet tiy` is compared too: if it differs in any way from what the installer would have rendered (for example a rule added by hand), nothing is removed. The firewall is touched only after the serve read-back confirms the old mapping is gone. If anything differs, nothing is removed and it prints the manual steps. It never runs `tailscale serve reset`, and the host node's remaining config is compared before and after. The uid-1001 firewall rule is not installed for new installs: a userspace node plus the ACL make it unnecessary. When upgrading from the older proxy design (containers `proxy` and `net`), the installer also removes those leftover containers (volumes are kept); remove the old proxy device from the Tailscale admin console yourself.

## 2. Before you start

- Ubuntu Server 24.04, with full-disk encryption if you can arrange it. Remember it is unlocked whenever the machine is running.
- Docker Engine and the Compose plugin. (`nftables` is needed only to retire an install made by the older design.)
- Tailscale installed on the host (the installer uses its `tailscaled` binary and CLI; the host's own node must be running: the installer reads its tailnet from it), with **MagicDNS** and **HTTPS certificates** on in the admin console, and the ACL from [tailscale-acl.md](tailscale-acl.md) applied (it defines `tag:archive`).
- A second physical drive for backups, ideally ext4. On a drive without permissions (exFAT), rely on the encryption.
- The tailnet logins that may sign in, for `--allowed-logins`.

## 3. Set up an account for yourself to run this

Whoever can use Docker can read the archive, because Docker runs as root. Keep that to one admin account.

```sh
sudo adduser archive-admin
sudo usermod -aG docker archive-admin
```

**Do not add anything else to the `docker` group: no agent, no other app, no shared account.** See [section 8](#8-keeping-agents-and-other-apps-away).

## 4. Install

Apply the ACL first ([tailscale-acl.md](tailscale-acl.md)). The backup drive is optional at install time: when you have one, mount it at `/mnt/this-is-you/backup-drive`, by UUID, with `nofail` so a missing drive cannot stop boot:

```
UUID=<uuid>  /mnt/this-is-you/backup-drive  ext4  defaults,nofail,x-systemd.device-timeout=10s  0  2
```

Then try the **staging** copy first. It uses `/srv/this-is-you-staging`, node `archive-staging`, its own env file, Compose project and units, and only synthetic data, so the real thing is untouched. An existing staging install made by the older design needs `--retire-legacy-host-mapping` (see above):

```sh
sudo deploy/install-production.sh --dry-run --staging --allowed-logins YOUR_LOGIN   # read what it would do
sudo deploy/install-production.sh --staging --allowed-logins YOUR_LOGIN             # prints one login link: open it once
sudo deploy/test-restore.sh                                                         # backup, restore, tamper test, synthetic only
```

Then production, which is the same script without `--staging`:

```sh
sudo deploy/install-production.sh --dry-run --allowed-logins YOUR_LOGIN
sudo deploy/install-production.sh --allowed-logins YOUR_LOGIN
```

**Trust: nothing runs as root from an unverified place.** Before it sources any file, the installer checks its own checkout: every file and folder under `deploy/` and the git data must be a plain file or folder (no symlinks), owned by root or by the user who ran `sudo` (`SUDO_UID`), and not writable by group or others, and every parent folder up to `/` must be owned by root or that user and not writable by anyone else. It also refuses to run if the sudo user is the development account. Otherwise it aborts with the offending paths and changes nothing. So run it from a clone that only you own (for example `~/this-is-you` with mode 0755 and the agent account unable to write there), not from an agent's worktree. Then it requires a clean tree, extracts the exact `HEAD` commit (or `--source-ref`) with `git archive` into a root-only folder under `/run`, and re-runs itself from there. `lib.sh`, `example.env` and `verify-readiness.sh` all come from that staged copy, which is also what is copied to `<root>/release/<commit>`. `--dry-run` as an ordinary user only reports what would be refused.

`--allowed-logins` takes one or more comma- or space-separated logins of the form `name@domain`. An empty list (for example `,,`) or a malformed entry is refused, because an empty list would switch the app's login check off.

It is safe to run again. It refuses to run without root, and `--dry-run` prints every action and changes nothing. In order, it:

1. Preflight (read-only): tools, the development account, the unattended-join key file if any (root-owned, no group or other bits), the old-design check, a UDP port for the node, and a snapshot of the host node's serve config so it can be proven unchanged.
2. Creates the accounts (10001 app, 10002 reader, group 10004 shared by both) and the folders: `data` and `run` owned by 10001, `secrets`, `reports` and `tailscale` owned by root, all mode 0700, and writes this deployment's record.
3. Saves the listening sockets to a root-only file, as the baseline for the checks.
4. Installs and starts the deployment's own `tiy-tailscaled-<project>.service`, then joins the node (login link or key file), reads its name and checks that it is Running with `tag:archive`.
5. Copies the committed code into a root-owned folder (`<root>/release/<commit>`), so the stack never runs from a folder another account can edit.
6. Writes `<root>/compose.env` (mode 0600, no secrets) with the origin read from the node, builds the image, starts the stack and waits until it is healthy.
7. Installs the daily backup service and timer. The timer is **enabled only if the backup drive is mounted**; otherwise the installer carries on, says that backups are off until you mount a drive and re-run it, and readiness reports `PENDING-OWNER`.
8. Runs the local half of `deploy/verify-readiness.sh` (`--stage pre`: the development account's isolation, the node's files, container settings, outbound denial). If any check fails it stops **before publishing**.
9. Publishes with `tailscale --socket=<root>/tailscale/tailscaled.sock serve --bg --https=443 unix:<root>/run/app.sock` (this node only), then reads the serve status back and requires exactly that one mapping and Funnel off, and requires the host node's serve config to equal its snapshot.
10. Runs the rest (`--stage post`) and saves the sanitized report under `<root>/reports/`. **If any check fails the installer exits non-zero**, prints the failing check names (never data), and rolls back only what this run created: the mapping (if the read-back proves it is ours) and the node's service (if this run started it; its state is kept so a re-run needs no new login). Checks that only the owner's ACL decides are `PENDING-OWNER`, never failures, and never roll anything back.
11. With `--retire-legacy-host-mapping`: only now, after a verified install, removes the old design as described above.

The backup marker on the drive is created by the service account (`setpriv`), never by root, and a symlink or non-regular file in its place is refused without being followed.

It then prints the two commands you run yourself. **The passphrase is never given to the script**:

```sh
sudo docker compose -p this-is-you --env-file /srv/this-is-you/compose.env -f /srv/this-is-you/release/current/compose.yaml exec app python -m this_is_you set-passphrase
sudo docker compose -p this-is-you --env-file /srv/this-is-you/compose.env -f /srv/this-is-you/release/current/compose.yaml exec app python -m this_is_you backup-key set
```

(For staging, use `-p this-is-you-staging` and `/srv/this-is-you-staging`.) `doctor` should say the reader is in its own container and passed its test. If it says `STOPPED`, files are stored but not read until that is fixed: see the `app` and `reader` logs.

### The tailnet ACL (only the Tailscale owner can do this)

Nothing on this machine can edit your tailnet's access rules, and nothing here tries. Follow [tailscale-acl.md](tailscale-acl.md) (and the machine-readable `deploy/tailscale-acl-snippet.json`) **before the first install**: it defines `tag:archive`, who may assign it, and which of your devices may reach it on 443. Tailscale ACLs only allow, so make sure no broader existing rule already covers the archive node.

What the readiness report does about it: nothing on the host can read the ACL or act as an unapproved device, so everything the ACL decides is `PENDING-OWNER` (never `PASS`, never `FAIL`) with the exact check to run. Specifically: whether the development account can reach `https://archive.<tailnet>.ts.net` is `PASS` when blocked and `PENDING-OWNER` when it answers; the real end-to-end request from this host is `PASS` when it answers as expected and `PENDING-OWNER` when it is refused or times out. From an unapproved device `curl -sk --max-time 8 https://archive.<tailnet>.ts.net/` must fail with curl exit 28 or 7.

**Never run `tailscale funnel`.** It publishes to the public internet. The installer checks that Funnel is off for the deployment's node, and the report repeats it.

## 5. Backups

`backup-key set` asks for a passphrase, stores only a public key, and forgets the passphrase. **This machine can write backups but cannot open them.** Someone in full control of it cannot read backups it already wrote, as long as the passphrase is not stored here. Write it down and keep it elsewhere. **Lose it and those backups are gone for good.**

- **Back up now** on the Import screen writes an encrypted backup to the drive.
- **Every day:** the installer sets up `this-is-you-backup.timer`, which runs `backup` inside the stack, and enables it only when the drive is mounted. **Until a drive is mounted, backups are off**: the installer says so and the report shows `PENDING-OWNER`. Mount the drive and run the installer again.
- **With the drive unplugged,** backups are refused and nothing lands on the system disk. Plug it back in, and it works with no restart. A failed timer run shows in `systemctl status this-is-you-backup`, and **nothing alerts you**, so check it.
- **Testing:** the app checks each backup as it writes it, using that file's own key. Do a full test with your passphrase now and then: **Test restore** on the Import screen, or `docker compose -p this-is-you ... exec app python -m this_is_you verify /mnt/backups/backup-drive/NAME.tiyb`. The passphrase goes to the machine for that one test, used in memory and not stored. If you suspect the machine is compromised, do not type it there.
- **Clearing old ones:** `... exec app python -m this_is_you prune --keep 14` lists what would go. Add `--yes` to remove it.
- **Plain backups** need `backup --plain`. Anyone who can read one can read every record, and it warns you. It needs a prepared destination, so it cannot end up somewhere by accident.
- **Nothing is ever uploaded for you.** No script here sends a backup to any cloud or remote host, and the containers have no network to do it with.
- **Keep one copy off-site.** A drive in the same room does not survive a fire or theft. Encrypted files are safe to copy anywhere, even somewhere you do not trust, but they then leave your control and depend entirely on the passphrase.

## 6. Updating

```sh
D="sudo docker compose -p this-is-you --env-file /srv/this-is-you/compose.env -f /srv/this-is-you/release/current/compose.yaml"
$D exec app python -m this_is_you backup      # 1. A backup first, every time.
git pull                                      # 2. Read what changed, and commit or merge it.
sudo deploy/install-production.sh --allowed-logins YOUR_LOGIN   # 3. Copies the new commit, rebuilds, restarts, re-verifies. Schema changes run on start.
$D exec app python -m this_is_you doctor      # 4. Check.
```

- A schema change first keeps a copy of the database as `archive.sqlite3.before-upgrade-*`. The newest 2 are kept. They are plain copies of your records, inside the private archive folder.
- **Going back:** after a schema change, an older version will not run on the newer database. Stop the stack, restore the `before-upgrade` copy over `archive.sqlite3` with its `-wal` and `-shm` files removed, and go back to the previous commit. Anything added since is lost from the database, so a backup is the safer route.
- **Base images** are pinned by digest in `Dockerfile`, and Python packages by hash in `backend/requirements.prod.lock`, so nothing changes until you change those. **That also means security fixes do not arrive by themselves.** Update them on purpose, about monthly, and after any announced flaw in `pypdf`, Python or Tailscale (now the host's own, updated by apt).
- **Ubuntu:** turn on `unattended-upgrades`. After a kernel update and reboot, the stack returns by itself.

## 7. Disaster recovery

**What you need:** a `.tiyb` file, its backup passphrase, this repository, and a machine with Docker. Keep a note of them somewhere that does not depend on this machine.

**The machine or its disk died:**

1. Follow sections 2 to 4 on the new machine, up to the installer. Do not run `set-passphrase` yet.
2. Mount the backup drive, or copy the `.tiyb` onto a prepared one.
3. Restore into a scratch folder with the stack's own tooling. The app has no network, so nothing else needs to be up:

```sh
D="sudo docker compose -p this-is-you --env-file /srv/this-is-you/compose.env -f /srv/this-is-you/release/current/compose.yaml"
$D stop app
$D run --rm --no-deps app python -m this_is_you restore /mnt/backups/backup-drive/NAME.tiyb --to /data/restored
sudo sh -c 'cd /srv/this-is-you/data && mv restored/* restored/.[!.]* . ; rmdir restored'
$D up -d --wait
```

4. Sign-in details are never in a backup, so set them again:

```sh
$D exec app python -m this_is_you set-passphrase
$D exec app python -m this_is_you backup-key set
$D exec app python -m this_is_you doctor
```

5. Make a new backup, and test it.

**A corrupted archive, with the machine fine:** stop the stack with `down`, move `/srv/this-is-you/data` aside rather than deleting it, run the installer again (it recreates the folder), then follow step 3.

**You think the machine was compromised:**

1. Treat every record on it as read by someone else.
2. Take it off the tailnet in the admin console.
3. Do not type your backup passphrase on it.
4. Rebuild from a clean install, and restore a backup from before the compromise. Choose a new sign-in passphrase and a new backup passphrase.

Older backups stay private, because the machine never held what opens them.

**Lost a phone:** `exec app python -m this_is_you sign-out-everywhere`, and remove the device from your tailnet.

**Forgot the sign-in passphrase:** `set-passphrase` replaces it. Your records are not affected.

**A crash or power cut:** the stack returns by itself, and interrupted reads and imports continue. If something looks wrong, `docker compose ps` and `doctor`. The node and its mapping live in `tiy-tailscaled-<project>.service` and its state directory: both return at boot. Check with `sudo deploy/verify-readiness.sh`.

## 8. Keeping agents and other apps away

The boundary is **operating-system accounts, the unix socket's folder, a firewall rule and Tailscale ACLs**. Instructions and permission settings in a tool are useful, but they are not a boundary.

**Claude Code and other agents** (on this host, the account `agent`):

1. Give them their own account. **Never** the admin account.
2. Never add that account to `docker`, `sudo`, `adm` or `lxd`. Membership of `docker` equals root.
3. They cannot enter `/srv/this-is-you/run`, so they cannot open the socket, nor `/srv/this-is-you/tailscale`, so they cannot read the node's state or use its control socket. The node is userspace-only: it has no network interface on this host, so they cannot dial it from here. Through the host's own Tailscale node they could try `https://archive.<tailnet>.ts.net`; the ACL must stop that (readiness reports it as `PENDING-OWNER` until it provably does). They are not the Tailscale operator, so they cannot change `tailscale serve` or `funnel` on the host's node.
4. Prove it, as that account: `sudo -u agent deploy/check-isolation.sh`. The full check, including the other half from the admin side, is `sudo deploy/verify-readiness.sh`.
5. Best of all, run agents on a different machine. If one must run on this one, it can still see how busy the machine is, and a kernel flaw is the same kernel.
6. Keep agents off your tailnet, or use the ACL ([tailscale-acl.md](tailscale-acl.md)), which allows only your two devices. A tailnet device without your passphrase is refused anyway, but there is no reason to let it try.
7. Never paste records, screenshots, filenames or the env file into an agent conversation, and never give one your backup passphrase or SSH access to the admin account.
8. Develop against fictional archives. `tools/` and `deploy/test/` only ever use fictional data. **`deploy/test/verify-vm.sh` wipes `/srv/this-is-you`, and must never run on the real machine.** It refuses to unless told the machine is disposable. It still targets the older proxy design and needs updating before it is used again; the staging install and `verify-readiness.sh` replace it on the real machine.

**Other hosted apps on this machine:**

- Give each its own Compose project. Do not share volumes.
- Do not mount `/srv/this-is-you` or the backup drive into anything else.
- Do not mount `/var/run/docker.sock` into any container: that hands it the whole machine. That rules out many management dashboards.
- Containers still share one kernel, so an app you would not trust with the machine should go on a different machine.

## Residual risks

- **Cookies.** Browsers scope cookies by host, not port (RFC 6265 section 8.5). The archive now has its own hostname (`archive`), so no other app on this host (Jellyfin, Navidrome, ...) shares its cookie scope, and the cookie is `__Host-tiy_session_443`. Production and staging are different hostnames. A sibling app on another `*.ts.net` name cannot read it. Remaining defence in depth is unchanged: the ACL, the login allowlist on every request, and the passphrase.
- **Public certificate log.** HTTPS certificate issuance puts the archive's hostname (for example `archive.<tailnet>.ts.net`) in the public Certificate Transparency logs. Only the hostname is published, never any content, but the name is then public. If you prefer a less descriptive name, choose it with `--ts-hostname` (one DNS label) before the first install.
- **Path trust.** The installer requires canonical, disjoint destination paths, and refuses any root or backup parent whose existing ancestors are symlinks or writable by anyone but root or the admin. Keep the roots under root-owned parents (the defaults are).

## 9. What must be tested on the real machine

Use fictional records for all of it, **before importing anything real**. The last column says whether the staging run of this milestone (`install-production.sh --staging`, `verify-readiness.sh --staging`, `test-restore.sh`) covers it. "Staging" means the script checks it and you read the report. "Open" means it still needs a person or hardware.

| # | Check | How | Covered by the staging run? |
|---|---|---|---|
| 1 | CPU architecture | `uname -m`. If `x86_64`, earlier VM results were ARM64 | Yes. It builds and runs on the real x86_64 host |
| 2 | Real `tailscale serve` on the own node | The report shows `archive-staging:443` mapped to the socket, one mapping only. Then sign in from a device | Staging for the mapping (needs root and the one-time login link, not run yet). Open for a real device |
| 3 | Host and login headers | `verify-readiness.sh` sends tailscaled-shaped requests over the socket (`Host: localhost`, `X-Forwarded-Host`, `X-Forwarded-Proto`, `Tailscale-User-Login`), plus wrong or missing forwarded host and an unlisted login. It then probes `/` (expects 200 HTML) and a signed-out protected route (expects 401) through the real https URL as root: PASS only if both match, `PENDING-OWNER` if the host's own identity is refused (403) or the URL does not answer. Sign-in failing with "Unrecognized host" means `TIY_PUBLIC_ORIGIN` does not match | Staging for refusals. Open for what Tailscale really sends: open the URL in a browser on an approved device and expect the sign-in page |
| 4 | Funnel stays off | Section d of the report, and try the address from a phone off the tailnet | Staging for the setting. Open for the phone |
| 5 | Nothing on the LAN | Section e of the report (no new TCP listener), plus `nmap -sU -p <node UDP port> <machine's IP>` from another LAN device (only the WireGuard port, open or filtered) | Staging for the host's own addresses. Open for the other device |
| 6 | ACLs | Apply [tailscale-acl.md](tailscale-acl.md), then use the checks in section 4 from an unauthorized device | Open (only the owner can); the report lists them `PENDING-OWNER` |
| 7 | A real phone | Sign in, view a PDF, import. Session expiry. Whether PDFs stay in the browser cache | Open |
| 8 | A real unplugged drive | Pull the USB drive during a backup and while idle. Plug it back in. Boot with it missing | Open |
| 9 | Power loss | Pull the plug during an import and during a backup. Then `doctor`, and check records | Open |
| 10 | Your actual disk encryption | Unlock at boot means typing a passphrase, or a TPM. Decide how this works after a power cut when away | Open |
| 11 | Full disk | Fill the system drive and the backup drive | Open |
| 12 | Long running | A week of uptime: memory, logs, timer runs | Open |
| 13 | The timer | Mount the drive, re-run the installer, `systemctl list-timers`, and a backup appears the next day | Open for production (`PENDING-OWNER` until a drive is mounted). Staging installs the timer but does not enable it |
| 14 | Agent account | `sudo -u agent deploy/check-isolation.sh` with the real agent account, including the socket and tailnet port checks | Yes, section a of the report |
| 15 | Real PDFs | A few first, then more. Keep them out of any AI conversation | Open |
| 16 | No outbound traffic | Section c: connections, DNS and socket tricks from inside both containers, and only the `lo` interface | Yes |
| 17 | Encrypted backup restore and tamper | `test-restore.sh`: synthetic backup, restore, hash comparison, one flipped byte refused | Yes |
| 18 | The host's main node untouched | The installer compares the host node's `serve status --json` before and after, byte for byte (section d repeats it when given the snapshot) | Yes |
| 20 | Userspace node, systemd hardening | `systemctl show`, `journalctl -u tiy-tailscaled-<project>`: the unit starts under `ProtectSystem=strict`, connects to the app socket, and the node reports no tun device | Open until the first root run |
| 19 | Reader under local OCR load | Import a scanned synthetic PDF and watch `docker stats` against the 2 GB and 64-process limits | Open |
