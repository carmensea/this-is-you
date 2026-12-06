# Tailscale ACL: only two devices may reach the archive

Goal: the archive is its own tailnet node (hostname `archive`, tag `tag:archive`, no Funnel). Only your laptop and phone may reach it on `tcp:443`. Nothing else changes: the host's main node `voyager` keeps serving its other apps (443, 8443-8449) exactly as today.

All addresses and emails below are placeholders. Machine-usable snippet with the same content: `deploy/tailscale-acl-snippet.json`.

## What the docs confirm, and what they do not

| Claim | Status |
|---|---|
| Access is deny by default; rules only `accept`. | Verified: https://tailscale.com/kb/1337/policy-syntax |
| With no `acls` section, the default allow-all policy applies. | Verified: https://tailscale.com/kb/1018/acls |
| A tag can only be assigned by owners listed in `tagOwners`. | Verified: https://tailscale.com/kb/1068/acl-tags |
| Tagging removes the user identity from the node. | Verified: https://tailscale.com/kb/1068/acl-tags |
| Tagged devices have key expiry disabled by default. | Verified: https://tailscale.com/kb/1085/key-expiry and https://tailscale.com/kb/1068/acl-tags |
| Grants and `acls` can coexist in one file. | Verified: https://tailscale.com/kb/1324/grants |
| `hosts` aliases and `host:port` work in `tests`; `tests` has `accept` and `deny`. | Verified: https://tailscale.com/kb/1337/policy-syntax |
| `autogroup:member` = users who are tailnet members; `autogroup:tagged` = tagged devices. | Verified (definitions only): https://tailscale.com/kb/1337/policy-syntax |
| `"proto": "tcp"` on an `acls` rule, and `proto` in a test entry, limit it to TCP (grants use `"ip": ["tcp:443"]`). | From the policy syntax page; confirm that the console accepts the snippet (Preview) before saving. |
| Whether `*` / `*:*` includes tagged nodes. | NOT stated on the pages read. Assume YES (the default allow-all policy lets every node reach every node). The `deny` tests below prove it either way. |
| Whether `autogroup:member` excludes tagged nodes. | NOT stated. The tests prove it: if the console refuses to save, the narrowing did not work. |
| That the console runs `tests` and refuses to save on failure. | Not on the pages read; the Preview/Save behavior is described in the console itself. Always read the result text before saving. |

Rule of thumb: never trust a claim above that is not "Verified". Trust the tests.

Important limit of tests: until the archive node has joined, `tag:archive` has no members, so a deny test on it passes trivially. The narrowing of the broad rule is therefore proven by the final checks in "After install" (the unapproved-device timeout). Do those.

## Before you start

1. Open https://login.tailscale.com/admin/machines. Write down the `100.x` address of: laptop, phone, `voyager`, and **every other device you own** (the whole list; each needs its own deny test in step 4).
2. Open https://login.tailscale.com/admin/acls/file (Access controls, JSON editor). Copy the whole current text into a safe local file as a backup.

## Step 1: find which starting point you have

Look at the JSON editor.

- (a) No `"acls"` or `"grants"` section at all, or a comment saying default: allow-all. 
- (b) An `"acls"` section.
- (c) A `"grants"` section (it may also have `acls`).

## Step 2: find everything that can already reach the archive (mandatory)

Adding the allow rule does not close anything. Any existing rule can already match the archive's `100.x` address or `tag:archive`, including rules written for one specific third device. Do all of these before you edit:

1. Go through EVERY entry in `"acls"` AND in `"grants"`. For each, look at the destination and ask: could it match the new node's tailnet IP or tag? Count all of these as matches: `*`, `*:*`, `autogroup:*` (`member`, `tagged`, `internet`, ...), `tag:*`, host aliases, CIDRs such as `100.64.0.0/10`, IP ranges, and IP sets.
2. Do not skip a rule because its `src` is a single device. A grant from one device to `100.64.0.0/10` on TCP 443 still reaches the archive.
3. Narrow or delete each matching rule so that it no longer matches the archive (the cases below show how). Write down each change.
4. After the node has joined, repeat the search with the node's real `100.x` address and tag in mind (the tests are vacuous until then).

## Step 3: the edit

Add these in every case (merge into the existing top-level sections; do not make a second `hosts` or `tagOwners`, add keys to the existing one):

```
"tagOwners": { "tag:archive": ["you@example.com"] },
"hosts": {
  "laptop": "100.64.0.1", "phone": "100.64.0.2",
  "voyager": "100.64.0.10", "other-dev": "100.64.0.99"
},
```

Then the case-specific part.

### (a) Default allow-all (no acls section)

An allow-all policy lets every device reach every device, tagged ones included. Adding one rule would turn the file into an explicit-rules file and drop all other access, so write BOTH rules:

```
"acls": [
  { "action": "accept", "src": ["laptop", "phone"], "proto": "tcp", "dst": ["tag:archive:443"] },
  { "action": "accept", "src": ["*"], "dst": ["autogroup:member:*"] }
],
```

The second rule is "everything the default gave you, to every user device, but not to tagged nodes". Why existing services keep working: voyager is a normal user-owned node, so it is in `autogroup:member`; the tests in step 4 check all eight ports.

If you have other tagged nodes or subnet routers you use today, add them to that second rule's `dst`, e.g. `"tag:other:*"` or the subnet CIDR `"192.168.1.0/24:*"`. Otherwise you lose access to them.

### (b) Custom `acls`

Look for any rule whose `dst` is `"*:*"`, `"*"`, `"*:443"`, `"autogroup:tagged:*"`, or a port list that includes 443 with a wildcard host. Those would also reach `tag:archive`.

- Rule has `"dst": ["*:*"]`: change that `dst` to `["autogroup:member:*"]`, plus anything tagged or subnet you use today (see above).
- Rule with `"dst": ["*:443"]` or similar: replace `*` with `autogroup:member`, same idea.
- Rules whose dst are named hosts, users or other tags are fine and need no change.

Then add the new rule to `"acls"`: `{ "action": "accept", "src": ["laptop", "phone"], "proto": "tcp", "dst": ["tag:archive:443"] }`.

Group/user sources (`src: ["you@example.com"]`) are fine for existing rules. Do NOT use your email or `autogroup:member` as `src` of the new rule: that would admit your other devices.

### (c) `grants`

Default grants policy is usually `{"src":["*"],"dst":["*"],"ip":["*"]}`. Same issue; same cure:

- Change that grant's `"dst": ["*"]` to `"dst": ["autogroup:member"]` (keep `ip` as is), plus any tagged nodes you use today.
- Add the allow rule. Because grants and `acls` can coexist (https://tailscale.com/kb/1324/grants), add this to an `"acls"` section (create it if missing):
  `"acls": [ { "action": "accept", "src": ["laptop", "phone"], "proto": "tcp", "dst": ["tag:archive:443"] } ]`
  Using `acls` for this one rule avoids relying on host aliases inside grants, which the docs read did not confirm.
- If the file also has `acls` rules with a broad dst, treat them as (b).

## Step 4: add tests, then Preview and Save

Add the `"tests"` block from `deploy/tailscale-acl-snippet.json` (the block there is the complete one: authorized -> archive on TCP, authorized -> voyager on 443 and 8443-8449, deny UDP 443, deny for `voyager` and the examples -> archive). Then add a deny test for **every other device you own**, the whole list from the Machines page, not just one example. If you already have a `tests` section, merge the entries.

1. In the JSON editor, use the Preview / Tests controls (the panel that shows test results) and run them. Fix any red result.
2. Read what fails: an `accept` test for voyager failing means you narrowed too far (add the missing dst). A `deny` test failing means a broad rule still reaches the archive (narrow it).
3. Click Save only when all tests pass. The console will not save a policy whose tests fail.

Do this BEFORE the archive joins: a node cannot take `tag:archive` until the `tagOwners` entry is saved.

## Roll back

An older policy may be broader than the one you saved (for example allow-all), and restoring it would let every device, including the host's `voyager` node and so the development account, reach the archive while it is published. So stop publication first:

1. `sudo systemctl stop tiy-tailscaled-this-is-you` (staging: `tiy-tailscaled-this-is-you-staging`). The node is then offline and nothing can reach the archive.
2. Admin console, Access controls: use the version history to restore the previous policy, or paste back the backup you made. (The console history feature is not covered by the doc pages I read; the backup paste always works.)
3. Verify: re-run the deny tests and the checks in "After install" against the policy you want to keep. If the old policy is broader than you accept, narrow it (step 2 and 3) before going on.
4. `sudo systemctl start tiy-tailscaled-this-is-you`, then repeat the "After install" checks.

## After install

1. From the laptop (authorized): open `https://archive.<tailnet>.ts.net/`. The archive sign-in page must appear.
2. From EVERY other device you own (the whole Machines list, not one example; even those signed in as you): 
   `curl -sk --max-time 8 https://archive.<tailnet>.ts.net/` 
   must fail with exit code 28 (timeout) or 7 (cannot connect). Any HTML printed means the broad rule still reaches it: stop and narrow it.
3. From the host `voyager` itself, same curl: must also fail. (It is a different node, so it is shut out by the same rule.)
4. Admin console, Machines: `archive` must show the tag `tag:archive` and no user. Open its menu: "Disable key expiry" should be offered, not "Enable" (tagged nodes have expiry off by default; https://tailscale.com/kb/1085/key-expiry). If it shows an expiry date, disable it.
5. Optional hardening of the tests: now the node exists, add its `100.x` address to `hosts` as `archive` and duplicate the archive tests using `archive:443`. They are then no longer vacuous.
6. Check the other apps still load from your laptop (Jellyfin, Navidrome).

## References

- https://tailscale.com/kb/1337/policy-syntax
- https://tailscale.com/kb/1068/acl-tags
- https://tailscale.com/kb/1018/acls
- https://tailscale.com/kb/1085/key-expiry
- https://tailscale.com/kb/1324/grants
