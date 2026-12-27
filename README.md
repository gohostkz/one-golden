# one-golden

Version 1.4.1.

Cleanup script for turning an AlmaLinux 10 VM into a golden image. It removes
traces of the machine it ran on, and it removes itself afterwards.

- `prepare-golden-image.sh` — the cleanup script. Dry-run by default; `--apply` runs it.
- `test.sh` — tests on a fake filesystem with stubbed commands. Does not touch the system.
- [INSTALL.md](INSTALL.md) — how to install and run it.

## What it removes

| Area | Removed |
|------|---------|
| Logs | journal, archived and rotated logs; other `/var/log` files are truncated |
| Shell history | root and user `.bash_history`, `.viminfo`, `.lesshst`, `.wget-hsts` |
| Installer and OpenSCAP leftovers | `anaconda-ks.cfg`, one-context RPM, `/root/cis-audit`, `/tmp/oscap.*` |
| Identity and entropy | `/etc/machine-id` (emptied), D-Bus machine ID, random seed, `/etc/shadow-` backup |
| Package history | dnf history database (`/var/lib/dnf/history.sqlite*`); rpmdb is kept |
| Root access | `/root/.ssh/authorized_keys` (clones get their key from the context) |
| Network and cache | NetworkManager state and `enp3s0` profile, dnf cache, AIDE database |
| Itself | the script and `/root/run`, only after a run with no errors and all checks passed |

## What it keeps

- SSH host keys (`/etc/ssh/ssh_host_*`)
- `PermitRootLogin` and `PasswordAuthentication`
- one-context, the CONTEXT ISO, the hostname
- installed packages (see the note below)

Operator decisions stay with the operator. The script does not change them.

**Note on postfix.** The CIS rule `package_postfix_installed` runs
`dnf install -y postfix` during remediation, so a CIS-remediated image contains
postfix. Removing it fails that rule.

## Settings

Set at the top of `prepare-golden-image.sh` (`1` = on, `0` = off):

| Variable | Default | Effect |
|----------|---------|--------|
| `REMOVE_CIS_AUDIT` | `1` | Remove `/root/cis-audit` |
| `CLEAN_NM_PROFILE` | `1` | Remove the static-IP NetworkManager profile |
| `CLEAN_AIDE_DB` | `1` | Remove the AIDE database |
| `REMOVE_SELF` | `1` | Remove the script after a clean run |
| `REMOVE_ROOT_AUTHORIZED_KEYS` | `1` | Remove `/root/.ssh/authorized_keys` |
| `POWEROFF` | `1` | Power off after a clean, verified run (`--no-poweroff` sets it to 0) |

## Behaviour

| Situation | Result |
|-----------|--------|
| No arguments | Dry-run, prints the plan, changes nothing |
| `--apply` succeeds and verification passes | Clears history, removes script, powers off |
| Verification finds a leftover (e.g. `/etc/shadow-` recreated) | `FAIL` line, exit 1, script kept |
| A command fails | Exit 1, script kept for a re-run |
| A component is missing (`auditctl`, `dnf`, `rsyslog`, journald) | Step skipped, not an error |
| Unknown argument | Exit 2 |

## Tests

```bash
bash test.sh     # expects: TOTAL: PASS=72 FAIL=0
```

## Not covered

- First boot of a clone: machine-ID regeneration, host key creation, one-context (it recreates `/etc/shadow-` and the NetworkManager profile on every boot), networking.
- CIS or OpenSCAP compliance.
- Test the full run on a disposable clone before you use the image.
