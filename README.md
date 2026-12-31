# one-golden

Version 1.8.0. Turns an AlmaLinux 10 VM into a clean golden image for OpenNebula. The result is like a
fresh installation, with your packages and CIS Level 1 and 2 settings kept.

**Warning:** `--apply` deletes local users, their home directories, SSH keys and logs, closes all sessions
and powers the VM off. Do not run it on a VM in use. Take a snapshot first.

Steps: [INSTALL.md](INSTALL.md). Changes: [CHANGELOG.md](CHANGELOG.md). Plans: [ROADMAP.md](ROADMAP.md).

## Supported systems

| System | Status |
|--------|--------|
| AlmaLinux 10 | Supported, tested on VMs with SELinux enforcing and CIS Level 2 |
| Other systems | Not tested. The script only warns |
| one-context | Tested with 6.6.1 and 7.5.80 |

## Requirements

- Root rights, and a root password that works on the hypervisor console.
- `one-context` is installed, `sshd.service` is enabled, the sshd configuration is valid, `visudo` is present.
- The directory `one-context/` is next to the script: use the release archive.
- Your own services that write data are stopped.

Without one-context, a working sshd or the directory `one-context/`, `--apply` stops before any change.

## Parameters

```bash
bash prepare-golden-image.sh [parameters]
```

| Parameter | Effect |
|-----------|--------|
| none | Dry-run: shows what would be done, changes nothing |
| `--apply` | Cleans the VM, checks the result and powers off |
| `--keep-users u1,u2` | Keeps these users and lets them log in with their keys |
| `--lock-root-password` | Locks the root password. Without it all clones have the same root password |
| `--no-poweroff` | For checks: the VM stays on. **The result is not a finished image** |
| `--help` | Shows the help |

Exit codes: `0` success, `1` error or failed check, `2` wrong parameter. If the VM does not power off, the
reason is in `/run/one-golden-final.log`.

Less common settings (`1` = on, `0` = off) are variables at the top of the script:

| Variable | Default | Effect |
|----------|---------|--------|
| `REMOVE_LOCAL_USERS` | `1` | Remove regular local users |
| `TERMINATE_USER_SESSIONS` | `1` | End their sessions; `0`: active sessions stop `--apply` |
| `REMOVE_SSH_HOST_KEYS` | `1` | Remove SSH host keys; `0`: all clones share them |
| `REMOVE_ROOT_AUTHORIZED_KEYS` | `1` | Remove `/root/.ssh/authorized_keys` |
| `RESET_HOSTNAME` | `1` | Remove the host name |
| `CLEAN_NM_PROFILE` | `1` | Remove NetworkManager profiles |
| `CLEAN_AIDE_DB` | `1` | Remove the AIDE database; each VM creates its own |
| `REMOVE_CIS_AUDIT` | `1` | Remove `/root/cis-audit` |
| `REMOVE_SELF` | `1` | Remove the script |

## What is cleaned

- Regular users with their home directories, keys, cron jobs and sudo rules.
- Command histories, logs, login records, mail queues, crash reports, temporary files.
- SSH host keys, machine-id, host name, network state and profiles, AIDE database.
- dnf cache and history, installer files, account backups, the script itself.

Kept: packages, system accounts, the root password, one-context with the extension, CIS settings.

## Access to deployed VMs

- **Root cannot log in over SSH, not even with a key.** Root logs in only on the console, with a password.
- The user from the context logs in over SSH with a key only.
- This user gets root rights through `sudo` with a password.

| Context variable | Default | Effect |
|------------------|---------|--------|
| `USERNAME` | `root` | User to create. **Required** |
| `SSH_PUBLIC_KEY` | none | SSH key of the user. **Required** |
| `PASSWORD` or `CRYPTED_PASSWORD` | none | Password for sudo and the console. **Required for sudo** |
| `USERNAME_SUDO` | `YES` | `NO`: no sudo. `GRANT_SUDO` is the old name |
| `USERNAME_SUDO_NOPASSWD` | `NO` | `YES`: sudo without a password; fails CIS. Added by this project |

The extension `loc-23-one-golden-access` applies this at every boot and context change. It is a separate
file, so updates of one-context keep it. Do not edit `/etc/ssh/sshd_config.d/00-00-one-golden.conf`: it is
written again at every boot.

## Known limits

- After a change of `USERNAME` on a running VM the previous user can still log in.
- If `/` is not the last partition, one-context cannot grow it.
- Deleted data can stay in free blocks if the virtual disk does not support discard.
- CIS rules that stay open: `grub2_password` (agreed exception) and
  `service_systemd-journal-upload_enabled` (needs a log server).
- Not tested: an image build inside OpenNebula itself, LVM, IPv6-only networks.
