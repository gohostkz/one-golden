# one-golden

Version 1.1.0.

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
| Network and cache | NetworkManager state and `enp3s0` profile, dnf cache, AIDE database |
| Itself | the script and `/root/run`, only after a run with no errors |

## What it keeps

- `/root/.ssh/authorized_keys`
- SSH host keys (`/etc/ssh/ssh_host_*`)
- `PermitRootLogin` and `PasswordAuthentication`
- one-context, the CONTEXT ISO, the hostname

These are operator decisions. The script leaves them alone on purpose.

## Settings

Set at the top of `prepare-golden-image.sh` (`1` = on, `0` = off):

| Variable | Default | Effect |
|----------|---------|--------|
| `REMOVE_CIS_AUDIT` | `1` | Remove `/root/cis-audit` |
| `CLEAN_NM_PROFILE` | `1` | Remove the static-IP NetworkManager profile |
| `CLEAN_AIDE_DB` | `1` | Remove the AIDE database |
| `REMOVE_SELF` | `1` | Remove the script after a clean run |

## Behaviour

| Situation | Result |
|-----------|--------|
| No arguments | Dry-run, prints the plan, changes nothing |
| `--apply` succeeds | Exit 0, script removed |
| A command fails | Exit 1, script kept for a re-run |
| A component is missing (`auditctl`, `dnf`, `rsyslog`, journald) | Step skipped, not an error |
| Unknown argument | Exit 2 |

## Tests

```bash
bash test.sh     # expects: TOTAL: PASS=58 FAIL=0
```

## Not covered

- First boot of a clone: machine-ID regeneration, host key creation, one-context, networking.
- CIS or OpenSCAP compliance.
- Test the full run on a disposable clone before you use the image.
