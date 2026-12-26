# one-golden

Tools for preparing an AlmaLinux 10 virtual machine as a golden image: a clean
template that is cloned later. The main tool is a cleanup script that removes
machine-specific traces (logs, shell history, machine ID, temporary files,
network and entropy state) and then removes itself.

## Contents

| File | Purpose |
|------|---------|
| `prepare-golden-image.sh` | Cleanup script. Dry-run by default, `--apply` performs the cleanup. |
| `test.sh` | Test suite. Runs the script against a fake filesystem with stubbed commands. Never touches the real system. |
| `INSTALL.md` | Step-by-step installation and usage instructions. |

## Quick start

```bash
# On the VM, as root
install -m 700 prepare-golden-image.sh /root/run/prepare-golden-image.sh
bash /root/run/prepare-golden-image.sh            # dry-run, shows the plan
bash /root/run/prepare-golden-image.sh --apply    # performs the cleanup
```

See [INSTALL.md](INSTALL.md) for the full procedure, including how to keep the
shell history out of the image.

## What the script does

With `--apply`, in this order:

1. Rotates and vacuums the systemd journal.
2. Disables auditing (`auditctl -e 0`) and stops `rsyslog` and `systemd-journald`.
3. Removes journal directories.
4. Removes rotated and compressed log archives, truncates the remaining files in `/var/log`.
5. Removes OpenSCAP temporary files and other stray files in `/tmp` and `/var/tmp`.
6. Removes installer and session artifacts (`anaconda-ks.cfg`, one-context RPM, `.viminfo`, `.lesshst`, `.wget-hsts`, `/root/cis-audit`, other users' shell history).
7. Removes the random seed, NetworkManager state and profile, the AIDE database and the dnf cache.
8. Empties `/etc/machine-id` and removes the D-Bus machine ID.
9. Empties the root shell history (last).
10. Removes this script and `/root/run` if no errors occurred.

## What the script never removes

- `/root/.ssh/authorized_keys`
- SSH host keys (`/etc/ssh/ssh_host_*`)
- `PermitRootLogin` and `PasswordAuthentication` settings
- one-context and the CONTEXT ISO
- the hostname

These are decisions for the operator and are kept out of the script on purpose.

## Behaviour

- **Dry-run by default.** Without `--apply` nothing is changed; only the planned commands are printed.
- **Missing components are skipped.** If `auditctl`, `dnf`, `rsyslog` or the journal units are not installed, the step is reported as skipped and is not an error.
- **Errors are counted.** If a command that should run fails, the script reports it, exits with code 1 and keeps itself so it can be run again.
- **Unknown arguments are rejected** with exit code 2.

## Configuration

Settings are at the top of `prepare-golden-image.sh` (`1` = do it, `0` = skip):

| Variable | Default | Meaning |
|----------|---------|---------|
| `REMOVE_CIS_AUDIT` | `1` | Remove `/root/cis-audit` |
| `CLEAN_NM_PROFILE` | `1` | Remove the `enp3s0` NetworkManager profile (static IP of the source host) |
| `CLEAN_AIDE_DB` | `1` | Remove AIDE databases (reinitialise on clones) |
| `REMOVE_SELF` | `1` | Remove the script and `/root/run` after a successful run |

## Tests

```bash
bash test.sh
```

The suite runs 54 checks: dry-run safety, argument handling, every cleanup
target, key preservation, idempotence, error reporting and missing components.
It requires only `bash`, `sed`, `find` and `md5sum`. Lint with:

```bash
shellcheck prepare-golden-image.sh test.sh
```

## Limitations

- Tested against a fake filesystem with stubbed commands. Test the full
  procedure on a disposable clone before using the image.
- Does not verify first-boot behaviour of clones (machine ID regeneration,
  SSH host key creation, one-context, network configuration).
- Does not check CIS or OpenSCAP compliance.
