# singbox-manager user guide

[简体中文](USER_GUIDE.zh-CN.md) · [Project home](../README.en.md)

The interactive menu is currently in Chinese. Menu numbers below match the installed program.

## 1. Install and create the first node

Use a Debian 11+ / Ubuntu 20.04+ VPS with root access, Bash 4+ and systemd. Plan the domain and listening ports. The manager does not automatically change your firewall, SSH, 3X-UI or Xray.

```bash
bash <(curl -fsSL https://github.com/xlp567/singbox-manager/releases/latest/download/install.sh)
```

Install `curl ca-certificates` first if curl is missing. The public repository needs no token. The bootstrap prepares Python 3, util-linux and an OpenSSH client when required, verifies the manager, and asks for `yes` before installation. In the menu that opens, choose **1**.

Select an official runtime version and protocol, then provide the server address, port, authentication and certificate information requested by the wizard. TLS protocols need certificates; Reality and Shadowsocks have their own parameters. Ports occupied by other programs are avoided. Review the final preview and confirm before applying. Invalid configurations are rejected or rolled back.

Run `sbm` for later use. If a download fails, check connectivity, DNS, system time and API limits; do not reinitialize existing nodes to fix a network query failure.

## 2. Protocols and certificates

| Protocol | Typical inputs |
|---|---|
| AnyTLS, Trojan, VLESS TLS | Domain/address, TCP port, password or UUID, TLS certificate |
| VLESS Reality + Vision | Address, port, UUID, handshake target/SNI, Reality key parameters |
| Hysteria2 + Salamander | Address, UDP port, password, obfuscation, TLS certificate |
| TUIC v5 | Address, UDP port, UUID, password, congestion control, TLS certificate |
| VMess WebSocket TLS | Domain, TCP port, UUID, WebSocket path, TLS certificate |
| Shadowsocks | Address, port, cipher and password |
| Naive HTTPS | Domain, TCP port, username/password, TLS; matching Cronet client capabilities |

For ACME, point the domain's A/AAAA records to the server and disable incompatible CDN proxying. HTTP-01 needs public TCP 80; TLS-ALPN-01 needs public TCP 443, including during renewals. Configure the cloud and host firewalls yourself. Use **8** for shared certificates and **12 / 26** for status.

### Certificate checks and renewal alerts

**The built-in sing-box ACME client issues and renews certificates.** Starting with v3.8.0, a separate `sbm-renewal-check.timer` runs an hourly local check. The monitor never requests a certificate, deletes the cache, edits nodes or restarts the proxy. Closing the menu or disconnecting SSH leaves the timer running.

Fresh installations enable the monitor automatically. After upgrading via GitHub or SSH, exit the old menu and reopen `sbm` once. The new manager installs the monitor or adopts a recognized standalone installation. For CLI-only operation, run `sbm cert install` first. Viewing status or checking for manager updates does not install components.

**Automatic repair requires separate consent in v3.8.1.** After installation or upgrade, run **32 → 1** on a host with a managed ACME node. If you accept a brief interruption to sing-box connections during certificate replacement, review **32 → 3** and enter `yes` to opt in. Leave repair disabled if you only want alerts.

| Action | CLI | When to use it |
|---|---|---|
| Open **32** | `sbm cert status` | Inspect the timer and most recent result. A fresh installation may be waiting for its first run. |
| **32 → 1** | `sbm cert check` | Run a check now, including after node changes, restores or troubleshooting. |
| **32 → 2** | `sbm cert install` | Install or repair the monitor. If files conflict, establish who owns them before replacing anything. |
| **32 → 3** | `sbm cert enable` / `sbm cert disable` | Turn automatic repair on or off. Turning it off leaves monitoring and normal sing-box renewal active. |
| **32 → 4** | `sbm cert repair` | Diagnose now and repair if the checks indicate a problem that can be fixed. |
| **32 → 5** | `sbm cert reissue` | Request a replacement certificate manually. Use only when needed, as each attempt counts against the limit. |
| **32 → 6** | `sbm cert history` | Review repair attempts and any conditions blocking renewal. |
| **32 → 7** | `sbm cert backups` / `sbm cert backup` / `sbm cert restore ID` | View the list, then enter `b` to back up, `0` to return or a full backup ID to restore. Replace `ID` in the CLI with a listed ID. |
| **32 → 8** | `sbm cert policy` | View the expiry threshold. Choose 7, 14 (default), or 21 days, for example `sbm cert policy 7`. |
| **32 → 0** | — | Return to the main menu. |

`sbm cert backup` creates a separate backup immediately. The menu and CLI ask for `yes` to enable or disable repair, change policy, run a repair, reissue or restore. An uncommitted draft blocks enabling repair, certificate replacement and restoration. Review and resolve the draft using **22**.

**Reading the result**

- `OK` means the checks available on this host passed. For supported local TCP listeners, the monitor checks the served certificate against the one on disk. On UDP/QUIC-only hosts it verifies the cached chain. Test the actual handshake remotely with a compatible client. Timestamps use UTC.
- `SKIP` means this run was skipped. This can happen when no managed configuration exists, no ACME node is enabled, or the service is stopped. Automatic renewal pauses while sing-box is stopped.
- `ALERT` calls for investigation. Causes include an account mismatch, missing account or certificate cache, renewal errors logged by the current service instance within the last 75 minutes, or 21 days or less until expiry. When the cache contains a scheduled renewal time (ARI), the monitor also warns if the certificate has not changed 24 hours after that time.

**How automatic repair works**

Enabling repair backs up certificate and account data. A separate `sbm-cert-repair.timer` schedules hourly repair checks. Consent covers the current domain, issuer and account settings. After changing a shared certificate or rotating the account key, check **32** and renew consent if prompted.

The monitor warns with **21 days** remaining. Automatic repair defaults to **14 days** remaining. Other reasons to reassess the certificate include a missed ARI renewal time by more than 24 hours, a missing or broken certificate, or an issuing account mismatch. A temporary network error alone does not trigger reissuance.

Automatic repair waits for two observations of the same issue 30 minutes to three hours apart with unchanged configuration and cache. Choose **32 → 4** for an immediate diagnosis. Manual operations still require safety checks. If a TCP listener serves an old certificate while a valid replacement is on disk, the manager tries to load the replacement first. If the account changed, automatic recovery requires a trusted backup linking the previously authorized account to the current certificate. Otherwise repair pauses for review.

Reissuance uses an existing, authorized ACME account and never registers a new account. The manager's automatic and manual requests share rolling limits of one attempt per 24 hours and two per seven days. The issuer's `Retry-After` interval also applies. Keep the records intact to preserve these safeguards. Automatic activation also has a 24-hour cooldown to prevent repeated restarts. If a menu holds the manager lock, the scheduled task defers until the next run.

Reissuance requires an active sing-box service, an idle ACME cache, synchronized system time, sufficient free space and an available challenge port. All A and AAAA records must point to public addresses of this host. For NAT or floating IPs, verify ownership before using `sbm security public-ip add <public IP>` and remove old entries when addresses change. Never register another host's address to bypass a check.

If issuance is blocked, check **32 → 6** and the system logs. The manager leaves DNS and firewall settings unchanged and never stops 3X-UI or Xray to free a port. Passing local checks cannot guarantee public reachability from the issuer.

Before reissuance, the manager backs up certificate and account data. It requests the replacement in an isolated directory and checks the domain, validity, chain, private key and issuing account. If validation fails, the current certificate stays in place. Switching certificates may briefly interrupt sing-box connections. After startup, the manager checks service stability, the certificate served over TCP and the process listening on UDP. If activation fails, the manager attempts to roll back. Run **32 → 1** afterwards and test each affected endpoint from an external client, especially QUIC handshakes.

**Responding to alerts**

1. Read `sbm cert status`. If the result is missing or more than three hours old, inspect the timer and retry with **32 → 1**. SSH warnings depend on the host's login message settings. No external notification is sent.
2. For an account mismatch, first back up `/var/lib/sing-box/acme/` privately. Compare the configured issuer and account with the account that obtained the certificate. Matching email addresses do not prove account identity. Use **32 → 4** to diagnose the problem. If the account or key is missing, check trusted backups first. Keep the cache and client verification intact. Avoid repeated issuance attempts.
3. If validation fails, check DNS, system time, challenge ports and firewalls. Fix the cause before retrying. If the issuer limits requests, wait until it permits another attempt.

Use these commands to review the timer and its log. Menu **13** shows the sing-box log for ACME details. Keep raw logs private.

```bash
systemctl list-timers sbm-renewal-check.timer
journalctl -u sbm-renewal-check.service -n 10 --no-pager
# After enabling automatic repair
systemctl list-timers sbm-cert-repair.timer
journalctl -u sbm-cert-repair.service -n 10 --no-pager
```

**Recovery and removal**

Regular **18 / 19** snapshots exclude the ACME cache. Keep the separate certificate backups in `/var/lib/singbox-manager/cert-repair/backups/` private. They include account data and private keys. Review the backup identifier in **32 → 7** before restoring. The manager rejects a mismatch in the backup digest, domain, issuer or account settings. A restore may also interrupt sing-box briefly.

Rollback can only recover the previous state. If the original certificate had already expired, clients may still reject it after a successful service restart. If recovery is incomplete, preserve the backups and `cert-repair/pending.json`, then run `sbm` again and follow the recovery prompts.

Before using **30 → 3** to return to a version without repair support, disable automatic repair and make sure no recovery is pending. Afterwards check the monitor and certificate separately. An older manager may lack menu **32**. **21** uninstalls the runtime. Avoid using it to resolve a renewal alert.

## 3. Daily node management

Interactive results (node lists, client exports, diagnostics and other actions) remain visible until you enter **0** to return to the main menu. Enter **0** at the main menu to exit. Other input on a result page cannot launch an action. In submenus **22 / 28 / 30 / 31 / 32**, **0** returns directly to the main menu without another acknowledgement; invalid choices retry only the current prompt. Live logs still return with **Ctrl+C**. Direct commands such as `sbm list` print their output and exit without waiting.

Use **2** to list nodes, **3** to add, **4** to edit, **5** to enable/disable, **6** to remove, and **7** to rotate credentials. Use **9** to export client configurations and QR codes, then import a compatible format into your client and perform an actual connection test.

Edits are staged as drafts. Official sing-box checks the compiled configuration before applying it. Review additions, removals, edits, enabled or disabled nodes, and the total enabled count before confirming. The preview identifies nodes by position and omits names, addresses, ports and credentials. On first install or if the previous manager data is invalid, it reports that a comparison is unavailable and shows the proposed state of each node. If a change looks unexpected, enter `no` and review the draft in **22**.

Resolve a pending draft in **22** before starting another edit. A conflict in the draft, existing configuration, candidate runtime or port availability during confirmation stops deployment. After publishing, open **9** to view credentials. Links and QR codes are no longer printed automatically.

For expired certificates, check ACME logs, DNS and challenge ports, renew with your provider and verify with a real client. Keep certificate verification enabled. Some runtimes fail the Reality handshake if the target does not negotiate an HTTP protocol via ALPN. Prefer an HTTP/2 target.

After applying, test an actual client connection. If the service runs but the client cannot connect, check DNS, certificates, cloud and host firewalls, protocol support and the network path.

## 4. Drafts, cleanup and paths

Menu **22** resumes, summarizes or archives drafts, or permanently deletes the current draft and archived drafts. Permanent deletion requires `DELETE`. Purging a draft does not delete the active nodes.

Menu **24** previews old backup/runtime cleanup. Menu **29** or `sbm paths` shows actual locations:

| Purpose | Default location |
|---|---|
| Manager / shortcut | `/root/singbox-manager.sh` / `/usr/local/bin/sbm` |
| Active runtime | `/opt/singbox-manager/current/sing-box` |
| Configuration / node data | `/etc/sing-box/config.json` / `manager.json` |
| Draft | `/var/lib/singbox-manager/draft.json` |
| Complete snapshots | `/var/lib/singbox-manager/backups/` |
| Manager history | `/var/lib/singbox-manager/manager-backups/` |
| ACME certificate and account cache | `/var/lib/sing-box/acme/` |
| Latest certificate check | `/var/lib/sbm-renewal-check/status` |
| Repair policy, history and separate certificate backups | `/var/lib/singbox-manager/cert-repair/` |
| Client exports | `/var/lib/singbox-manager/exports/` |
| Logs | `journalctl -u sing-box -n 100 --no-pager` |

Exports, QR codes, drafts and backups may contain credentials. Keep them private. Editing generated `config.json` by hand triggers external-change protection.

## 5. Update the manager or runtime

Use **30 → 5** or `sbm self-update check` to check the latest signed release online. When versions match, the manager compares the installed script and the `sbm` shortcut individually against the signed SHA-256 digest. Two identical copies can both differ from the release. When versions differ, the check compares the two local copies with each other and reports that the installed version has not been verified against its own signed release. This check does not install files.

**Manager: 30 → 2**, or `sbm self-update github`. The latest formal Release is read anonymously first. The updater verifies its pinned-key signature, manifest and checksums, statically previews the version, then asks for consent before backing up/replacing the manager without restarting the proxy. Exit the old menu before using the new `sbm`. Use **30 → 3** for manager rollback, **30 → 1** for signed files uploaded through SSH, and **30 → 4** for private-repository credentials. Legacy branch settings migrate to the stable Release channel; main is no longer followed.

**sing-box runtime: 11** checks official versions; **10** selects or upgrades. Stable is the usual choice; prereleases require `PREVIEW`. After compatibility/configuration checks and confirmation, runtime changes restart sing-box and may interrupt connections briefly. Failed changes attempt to restore the prior snapshot/runtime.

## 6. Backups and interrupted changes

Use **18** for a complete configuration/runtime snapshot and **19** to select one for restoration. Restoration also requires validation and confirmation and may restart sing-box. After an interrupted transaction, open `sbm` without arguments and follow its recovery message. Do not delete recovery markers such as `pending` manually.

Menu **23** backs up before reinitializing an incomplete installation or external configuration. Use it only when migration/reconfiguration is intended; it is not a remedy for a failed version query.

## 7. Menu reference

| Number | Action | Number | Action |
|---|---|---|---|
| 1 | Initialize / first node | 2 | List nodes |
| 3 | Add node | 4 | Edit node |
| 5 | Enable / disable node | 6 | Remove node |
| 7 | Rotate credentials | 8 | Shared certificates |
| 9 | Client exports | 10 | Select runtime version |
| 11 | Query official releases | 12 | Diagnostics |
| 13 | Live logs | 14 | Connection snapshot |
| 15 / 16 / 17 | Start / stop / restart | 18 / 19 | Backup / restore |
| 20 | Log level | 21 | Uninstall, retain data |
| 22 | Draft management | 23 | Back up and reinitialize |
| 24 | Clean old backups/runtimes | 25 | Install shortcut |
| 26 | Host overview | 27 | BBR switch, host-wide TCP settings |
| 28 | Protocol discovery/modules | 29 | File locations |
| 30 | Manager checks, updates and rollback | 31 | VPS access and egress migration |
| 32 | Certificate checks, repair, reissuance and recovery | 0 | Exit |

## 8. CLI and protocol extensions

```bash
sbm help
sbm status
sbm versions
sbm list
sbm validate
sbm backup
sbm paths --json
sbm cert status
sbm cert check
sbm protocols
sbm protocol discover
sbm protocol create
sbm compat
sbm audit
```

CLI and menus share the same management core and confirmations. Do not log credential-bearing input. Menu **28** reads the running official runtime's Schema and generates forms; it does not guess configurations from web pages. Protocols that lack safe client mapping or runtime capabilities, or fail official validation, still need a dedicated adapter.

## 9. Troubleshooting

| Symptom | Action |
|---|---|
| Another manager is running | Return to its menu and choose 0; do not remove the lock or interrupt another operator |
| GitHub 403/404/timeouts | Check repository URL, visibility, connectivity and limits; only private sources require credentials |
| An older updater returns 401 | An old token may have expired; use SSH upload to update the manager; new public updates prefer anonymous access |
| Certificate issuance fails | Check DNS, time, challenge method and TCP 80/443 availability |
| Service runs, client fails | Check protocol, credentials, TLS, ports, UDP rules and client support; perform an actual client test |
| External change detected | Preserve files and backups, inspect the change, then use a controlled migration path |

When opening an issue, include versions, OS, reproduction steps and sanitized errors. Do not attach tokens, passwords, private keys or complete client profiles.

## 10. Embedded Base64 and building from source

### What is inside `emit_engine()`?

The text between `base64 -d <<'SBM_BUNDLE'` and the closing standalone `SBM_BUNDLE` line is a ZIP archive of the Python management engine, encoded as Base64. Base64 is reversible encoding, not encryption. The archive contains the Python modules under `sbm/` and a generated `__main__.py` entry point for protocol adaptation, configuration compilation, parameter validation, auditing and manager updates.

When a management operation needs this engine, `setup_tmp()` creates a private `/var/lib/singbox-manager/tmp.XXXXXX/` directory and writes the decoded output of `emit_engine()` to `engine.pyz`. The `engine()` helper runs it with `python3`. Normal exit removes the temporary directory; leftover `tmp.*` directories from an interruption are removed after the next manager acquires its lock. The official sing-box proxy runtime is installed separately at `/opt/singbox-manager/current/sing-box`.

### Source and generated files

| File / directory | Purpose |
|---|---|
| [src/manager-core.sh](../src/manager-core.sh) | Bash menu and CLI entry point |
| [src/core/](../src/core/) | Bash modules for runtime versions, transactions, service control and manager updates |
| [src/sbm/](../src/sbm/) | Readable, editable Python management engine source |
| [tools/build.py](../tools/build.py) | Merge Bash modules, create and encode the Python ZIP, generate the manager and checksum |
| [tools/build_install_command.py](../tools/build_install_command.py) | Called by the main build to generate the bootstrap and short installation command |
| [src/bootstrap/install.py](../src/bootstrap/install.py) | Editable installer template; the build embeds the verifier and generates root install.py |
| [src/sbm/core/release_trust.py](../src/sbm/core/release_trust.py) | Shared pinned public key and release verifier |

The builder writes all `.py` files under `src/sbm/` to a ZIP in a fixed order and adds `__main__.py`, which calls `sbm.entrypoint.run()`. It encodes the ZIP as Base64 inside the generated `emit_engine()` function. Bash `# @include core/…` markers are replaced with the corresponding module contents. Finally it writes the complete script and computes its SHA-256. Edit source and rebuild; do not edit the Base64 or modify only the generated script.

### Build the standalone manager

Get the complete repository and run from its root:

```bash
git clone https://github.com/xlp567/singbox-manager.git
cd singbox-manager
python3 tools/build.py
```

To inspect a published version, check out its tag first, for example `git checkout v3.6.0`, then build. The default branch may contain changes made after a release. Building uses the Python 3 standard library, requires no root access, and does not install or restart services. Outputs are:

- `singbox-manager.sh`: the combined Bash management layer and bundled Python engine.
- `singbox-manager.sha256`: the SHA-256 checksum of that script.
- `install.py`, `install.sh` and `新服务器一键安装命令.txt`: generated installation entries and short command.

With Bash, ShellCheck, Git, OpenSSH and Python 3 installed, run `bash tools/test.sh` to rebuild and run syntax checks, ShellCheck, regression tests and distribution checksum validation. To create the full source archive, run `python3 tools/package.py`; this produces the archive and `SHA256SUMS` under `dist/`, separately from building the standalone script. Repeated builds from identical source in the same build environment should produce the same script checksum.

### Read-only comparison of the bundle and source

Run the following from the repository root. It only decodes and reads the ZIP and compares file contents; it does not run bundled code or connect to a VPS. You can read the source directories above directly without decoding; this optional check verifies the generated artifact.

```bash
python3 - <<'PY'
import base64, io, pathlib, zipfile
root = pathlib.Path('.')
script = (root / 'singbox-manager.sh').read_text()
payload = script.split("    base64 -d <<'SBM_BUNDLE'\n", 1)[1].split('\nSBM_BUNDLE\n', 1)[0]
expected = {p.relative_to(root / 'src').as_posix(): p.read_bytes()
            for p in (root / 'src/sbm').rglob('*.py')}
expected['__main__.py'] = b'from sbm.entrypoint import run\nrun()\n'
data = base64.b64decode(''.join(payload.split()), validate=True)
with zipfile.ZipFile(io.BytesIO(data)) as archive:
    assert set(archive.namelist()) == set(expected), 'Bundle file list differs'
    for name, content in expected.items():
        assert archive.read(name) == content, 'Source mismatch: ' + name
print('PASS: bundled Python files match source:', len(expected))
PY
```

## 11. Stopping services and publication privacy (v3.5.5)

Menu 16 shares the transaction entry point with 15 / 17. It saves a full snapshot, then checks ActiveState=inactive and MainPID=0 five times, two seconds apart. Failure or interruption restores the previous state and records an audit event. Stop does not require valid configuration or an available runtime. Start and restart retain their compatibility and configuration checks.

Run `bash tools/test.sh` and `python3 tools/package.py` after building. The publication manifest and archive share a privacy gate. Do not publish runtime directories, node data or raw deployment reports. See the [release procedure](../RELEASING.md) and [public validation summary](../reports/PUBLIC_VALIDATION.md) for each version's actual scope.

## 12. v3.5.6 security and reliability

### Manage the VPS through a node

Starting with v3.7.5, connect to a node and use **the VPS public IP or a hostname resolving to public addresses** to reach the same VPS. Use your existing SSH port and login method or your usual 3X-UI panel URL and account. Route this traffic through the node in your client. Check the client's routing if it normally bypasses the proxy for the node's server address.

**Every user of these nodes** can attempt to reach any accessible service port on the VPS's public addresses, including SSH, the panel and other services. Firewall rules, listening addresses and login requirements still apply. Services bound only to loopback or private addresses remain inaccessible through the node. Hostnames follow DNS after migration, including panel names previously pinned to an IP by an exception.

### Migrate existing egress settings

1. Update the manager with **30 → 2**, exit the old menu and run `sbm` again. The main menu, server overview, **31** and `sbm security status` report the configuration on disk. A manager update alone leaves the running routes in place.
2. Resolve any existing draft in **22**. Choose **31 → 1** or run `sbm security apply`, review the effects and confirm. If the current rules are already in place, the command reports this and exits without restarting sing-box. The next confirmed node configuration also migrates the old rules. Automatic migration requires an exact match to a recognized template. Manual edits block overwriting.
3. The manager backs up the current configuration, briefly restarts sing-box and checks service health and node listeners. It attempts a rollback on failure. After applying, test SSH and the panel through your client. To return to an older manager, first restore the pre-migration configuration and runtime with **19**, then roll back the manager with **30 → 3**.

The per-port SSH and panel exception menus and CLI commands have been retired. NAT and floating-IP hosts can still use `sbm security public-ip` for node address checks, as described in section 16. Starting with v3.8.1, the DNS check before reissuance also uses this list. The list does not change egress rules.

### Remaining egress restrictions

The rules still reject loopback, private, link-local, cloud metadata and multicast addresses. The system resolver resolves hostnames before a further destination check. Failed resolution and answers containing private addresses are blocked. Transition prefixes such as NAT64, 6to4 and Teredo are also restricted. [Official rule actions](https://sing-box.sagernet.org/configuration/route/rule_action/) · [Address matching](https://sing-box.sagernet.org/configuration/route/rule/)

### UDP session binding (v3.6.3)

The `udp_connect` option binds each UDP session to the destination approved for its first packet. Later packets cannot switch to another address or port. This supports most single-destination DNS and QUIC / HTTP3 traffic. Games, P2P and WebRTC hole punching that rely on full-cone NAT may be affected. The migration above also updates older rules without UDP binding.

### Damaged audit log

Failed audit writes warn without blocking operations. Preserve `audit.jsonl`, then run `sbm audit repair` and confirm. The original becomes `audit.jsonl.corrupt-<time>-<id>` with mode 600; the new chain records its digest and last valid hash. Use `sbm audit --json` to verify. Do not silently truncate and claim an intact chain. This detects corruption, not privileged rewriting. From v3.6.0 appends verify only the current segment; see section 16.

### Backup storage

Runtime binaries/libraries are copied once into content-addressed `runtime-objects/`. Snapshots hard-link to that independent immutable copy, never to the live binary; cross-filesystem storage falls back to copies. Snapshots remain restorable after old runtime directories are removed. Successful transactions keep the latest **10** automatic snapshots; manual, legacy and pending-recovery backups remain. Menu 24 previews cleanup and collects unreferenced objects. Free-space checks estimate incremental storage; allow room for configurations, exports and new runtimes.

### Signed releases and initial trust

From v3.5.6, installation/update selects the latest formal Release and rejects prereleases, invalid/missing signatures, tag/manifest mismatches and automatic downgrades. There is no main/stale-cache fallback. OpenSSH Ed25519 signatures use namespace `singbox-manager-release`; the verifier pins the key in `RELEASE_SIGNING.pub`. Fingerprint:

```text
SHA256:iBBDFzAHqEHERHmSi/RbV9IEW8xBeuWcIV3ZkGMotE4
```

Before consent, only signatures, checksums, static version lines and Bash syntax are checked. Candidate `version`/`help` commands are never run, and the candidate is not sourced. SSH updates require the script, checksum, signed manifest and manifest signature; the [helper](../tools/ssh_upgrade.sh) handles all four. Explicit rollback to a local older backup may lack a release signature and lose security fixes.

The initially downloaded bootstrap still relies on GitHub HTTPS and cannot authenticate itself. On a new host, or the first migration from an unsigned old manager, independently verify the public-key fingerprint or bootstrap. A previously trusted pinned key protects subsequent updates, but a replaced initial bootstrap/key or compromised signing private key defeats that trust. The signing private key is never included in source, downloads or VPS deployment.


## 13. v3.5.7 installation compatibility and publication checks

Minimum supported systems are Debian 11+ / Ubuntu 20.04+, with Python 3.8+, OpenSSH client 8.1+, Bash 4+ and running systemd. Debian 10 / Ubuntu 18.04 are unsupported. Old Python/OS versions and tools lacking `ssh-keygen -Y` produce explicit dependency errors. These minimums describe the support boundary; they do not claim live validation on every distribution.

Both menu 30 → 1 SSH uploads and GitHub updates reject older versions before consent. The install function also checks both existing script entry points statically before writing. Equal versions remain allowed and may be a no-op. Intentional rollback uses menu 30 → 3 with a local backup and explicit confirmation; older backups may lose security fixes.

Maintainer releases require `python3 tools/prepare_github.py --require-private --output .cache/publish.json`, `python3 tools/privacy_guard.py --require-private .cache/publish.json` and `python3 tools/package.py --require-private`. A missing, empty or invalid private exact-match list fails these checks. Third-party source copies can still build and run generic checks, with a warning that private matching is unavailable. Never publish the private list. Public test evidence is summarized in [PUBLIC_VALIDATION.md](../reports/PUBLIC_VALIDATION.md).


## 14. v3.5.8 reliability fixes

- Menu 16 stop: systemd may keep a unit in `failed` (for example after an earlier crash). Once the main process has exited (MainPID=0) the service counts as stopped; a remaining main process still fails and rolls back.
- DNS lookups for node names that fail or exceed 15 seconds now report the name and A/AAAA record type. Nothing is committed and the running service is unchanged.
- `.object-*` staging directories left by a hard interruption (power loss / SIGKILL) are removed by the next post-commit cleanup or menu 24.
- Menu 30 manager updates also refresh `/root/singbox-manager.sha256`, backing it up and rolling it back with both script entry points.
- GitHub reads retry network interruptions, timeouts and 408/429/5xx up to 3 attempts. Permission, signature and format errors are not retried, and unverified files are never installed.

See [known issues and limits](KNOWN_ISSUES.md) for outstanding items.


## 15. v3.5.9 truncated-response fix

When a GitHub response ends before its declared length, the read is treated as a transient network failure and retried (up to 3 attempts) instead of returning partial data. If metadata is still incomplete or malformed, menu 30 and both bootstrap entry points report an incomplete/invalid response, change no manager script and install nothing.


## 16. v3.6.0 known-issue fixes

- **BBR (menu 27)**: before enabling, the current congestion control and qdisc are recorded in `/var/lib/singbox-manager/bbr-original.conf` and restored when disabled. Hosts enabled by older versions without a record still fall back to cubic. BBR is host-wide and affects other TCP services while enabled.
- **APT key**: when installing official sing-box, the downloaded SagerNet key must contain exactly one primary key with full fingerprint `2C317FBD5D886B4E89BAE8DA6D9152172A2B2F0C`, otherwise no APT source is written. Menu 12 checks the installed `/etc/apt/keyrings/sagernet.asc`.
- **Audit log**: at 5000 entries or 2 MiB the current segment is sealed as read-only `audit.jsonl.<time>-<id>.gz`; the next segment's first row records the sealed segment's digest and last hash. `sbm audit` reports the current and sealed segments; the newest 20 are kept.
- **Public-address check**: several HTTPS sources are tried and global interface addresses are included. NAT/floating-IP hosts can run `sbm security public-ip add <public IP>`; use `show`, `remove <IP>` and `clear` to manage the list. Only public addresses are accepted; nodes and services are unchanged.

## 17. v3.6.1 boundary fixes and recovery

- **Audit concurrency**: append, rotation, cleanup and repair share the stable `audit.jsonl.lock`; verification takes a shared lock on the same file. Never delete an active lock file or run old independent audit writers alongside this version.
- **Missing segments**: format 4 rotation headers bind the actual retention boundary into the hash chain. Only history at or before that boundary may be pruned. A missing current segment with sealed history present, or missing newest/retained intermediate segments make `sbm audit` fail instead of claiming normal retention. Ordinary appends check the current segment; run `sbm audit` for complete retained-history verification.
- **Legacy logs**: formats 1/2/3 remain readable. A missing older tail after 20 retained legacy segments is explicitly reported as unverified because older versions recorded no boundary. A subsequent successful rotation establishes a new boundary; it cannot retroactively prove why earlier files disappeared. Older managers cannot read format 4; preserve audit files before a rollback, which does not convert the audit format.
- **Audit recovery**: `sbm audit repair` isolates a corrupt current file and preserves its sealed segments under `audit.jsonl.corrupt-<time>-<id>.segments/`, preventing later live retention from destroying evidence. Repair cannot reconstruct missing records. Restore matching private backup material before verifying missing history; do not delete logs to bypass errors. Failed audit writes still warn without blocking service management.
- **BBR recovery**: delete `bbr-original.conf` only after both saved values are written successfully and read back correctly. Incomplete restoration during failed enable or disable keeps the record and returns an explicit failure. Menu 27 offers a confirmed retry; cancellation preserves the record. Do not delete pending recovery records; menu 29 locates them. Normal restoration does not reload unrelated sysctl configuration. Hosts enabled by older versions without a record still fall back to cubic.
- **Public addresses**: detection, interface addresses and operator confirmation accept public unicast only, rejecting multicast, unspecified, loopback, link-local and reserved addresses.

BBR recovery is tested using a sysctl double, not a live kernel. This version has not been deployed to a VPS. A manager update does not apply these network operations automatically.

## v3.6.6: return and cancellation

- Enter `0` on selection screens to return. Node and restore selection also accept an empty cancellation. Invalid choices prompt again.
- Enter `/cancel` in text, password or JSON forms, or press Ctrl+C, to cancel. End of input (EOF) also cancels. Empty input preserves the displayed default: backup cleanup keeps five by default; `0` cancels.
- Enter `no` or empty input at yes/no confirmation, or decline the explicit delete/rotate confirmation word, to cancel. Cancellation returns directly to the main menu without another `0` and is audited as `cancelled`. Normal CLI cancellation returns 0, Ctrl+C remains 130, and actual failures remain nonzero.
- Result pages remain visible; `0`, `/cancel` or Ctrl+C returns. Ctrl+C at the main prompt performs no operation; `0` exits. Menu 30 exits only after successfully installing/restoring the manager; failures retain their result page.
- A draft saved before final apply confirmation remains available in menu 22. Unsaved form edits are discarded; an already completed backup, staged download or independent module creation is not undone by a later cancellation.
- BBR module loading, configuration and parameter changes happen only after consent; BBR is still host-wide. Service start/stop/restart, immediate backup and shortcut installation remain immediate operations. Interrupting an active transaction retains rollback behavior; rollback failure remains an error with its recovery marker preserved.

### v3.6.7 first-installation fix

If the older entry reports `File or stream is not seekable` after signature verification and `sbm` is absent, installation has not reached its write stage. This was a terminal-opening bug; reinstalling the OS, installing similarly named commands or rebooting is unnecessary for this error. Rerun the documented one-line command to fetch the corrected release, then enter `yes` at confirmation. This installs the manager without creating nodes or restarting proxies.

## v3.6.8

Enter `v` in menu 19 to verify all completed backups. Legacy backups without hashes are reported separately. Menu **30 → 5** or `sbm self-update check` shows the signed stable release and both installed file digests. Menu 25 verifies the installed copy against its matching signed release online before repairing the shortcut. Use menu 30 for version changes. The installed manager verifies the signature of SSH uploads.

### v3.6.9 SSH consent and inspection with pending work

The SSH helper verifies the candidate locally and displays its version and digest. Entering `yes` authorizes upload and passes that single confirmation to the installed remote manager. The helper distinguishes a completed installation from already-identical scripts using the installer receipt and verifies both destination files. Cancellation or EOF ends the operation before upload. A remote error or an ambiguous receipt returns failure and leaves uploaded files available for inspection.

An explicit `sbm self-update check`, or **19 → v** or **30 → 5** in an open menu, reports pending configuration or manager recovery and stops. Starting the manager without arguments retains startup recovery. Normal menu actions still use locks, temporary files and audit records.
