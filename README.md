# one-golden

Version 1.5.0.

Cleanup script for turning an AlmaLinux 10 VM into a golden image. It removes
local users, SSH host keys and traces of the machine it ran on, and it removes itself afterwards.

- `prepare-golden-image.sh` — the cleanup script. Dry-run by default; `--apply` runs it.
- `test.sh` — tests on a fake filesystem with stubbed commands. Does not touch the system.
- [INSTALL.md](INSTALL.md) — how to install and run it.
- [CHANGELOG.md](CHANGELOG.md) — release history.

**Warning.** `--apply` deletes accounts, home directories, SSH host keys and logs. Run it only on
the VM that will become the golden image, from a direct root session (not `sudo`).

**Read the "Known limits" section before the first run.** One of them changes what the
finished image contains: `random-seed` is written again at poweroff. Another one is that the
one-context check does not prove that clones get an SSH key.

## Requirements and guarantees

**Root must be reachable by SSH afterwards.** The pre-flight check runs on every `--apply`
and on every dry-run when `/etc/passwd` is readable, even if `REMOVE_LOCAL_USERS=0`. With
`--apply` it aborts with exit 1 and changes nothing if any of these hold:

- `root` is missing, is not UID 0, or has a non-login shell.
- `sshd.service` is disabled or masked.
- `PermitRootLogin` is not one of `yes`, `prohibit-password`, `without-password`.
  `no`, `forced-commands-only` and unknown values fail.
- `DenyUsers` or `DenyGroups` match root. `AllowUsers` or `AllowGroups` exclude root.
  Wildcards and negated patterns (`!name`) are evaluated, and no shell globbing is done.
- No viable root login method would remain. Public-key login is viable if one-context
  is present, or if `REMOVE_ROOT_AUTHORIZED_KEYS=0` and `authorized_keys` is non-empty.
  Password login is viable only if `PasswordAuthentication yes`, `PermitRootLogin yes`
  and root has a usable password hash.

**How the sshd settings are read.** On a real host the effective values come from
`sshd -T -C user=root,host=localhost,addr=127.0.0.1`. The list directives (`DenyUsers`,
`AllowUsers`, `DenyGroups`, `AllowGroups`) are joined over all their lines.

If `sshd -T` is not available, the script parses the files itself:

- `/etc/ssh/sshd_config` is read first. Its `Include` lines are followed **in the position they
  have in the file**, so a directive above an `Include` wins over the included files.
- If `sshd_config` has no `Include`, the drop-in directory `/etc/ssh/sshd_config.d/*.conf` is
  read after it, in lexical order.
- The first match wins for single-value directives, and parsing stops at the first `Match` block.

On the standard AlmaLinux layout (`Include` at the top) the result is the same as OpenSSH's.

Without one-context (`REMOVE_ROOT_AUTHORIZED_KEYS=1`), the image needs one of: password
login (`PasswordAuthentication yes`, `PermitRootLogin yes`, and a root password hash), or
`REMOVE_ROOT_AUTHORIZED_KEYS=0` with a non-empty `authorized_keys`.
The OpenSSH default (`prohibit-password`) and removed keys fail the check.

**What the one-context check proves.** It confirms that the component is installed
(`/etc/one-context.d`, `one-contextd`, or the `one-context` units). It does **not** prove that
the CONTEXT ISO of future clones carries your `SSH_PUBLIC_KEY`. If the public-key path is the
only way in, check the context template yourself before you use the image.

`/root/.ssh/authorized_keys` is removed late: only in step 12, after all verification passed.
If anything failed earlier, the key stays and SSH access is kept.

## Regular local users

The script removes regular local users. Everything else is preserved.

**Preserved** (never removed): `root`; any UID 0 account; `nobody`, `nfsnobody`;
UIDs outside `UID_MIN..UID_MAX` from `/etc/login.defs` (defaults 1000..60000);
accounts whose shell is nologin, false, halt, shutdown, sync, or empty (system and service
accounts, even in the UID range); users listed in `KEEP_USERS` (or `--keep-users`).

**Removed**: every other account in the UID range with a login shell. Per user, in this order:

1. **Sudoers first.** Strip the user's individual sudo rules (details below). This runs before
   the account is locked, so a failure here leaves the account untouched.
2. Lock the account (`usermod -L -e 1`).
3. Terminate sessions and processes, only with `--terminate-user-sessions` (see below).
4. Remove `~/.ssh`, `/etc/ssh/authorized_keys/<user>`, `/etc/ssh/authorized_keys.d/<user>`.
5. Remove cron and at jobs: spool files, and `/etc/cron.d` files named after the user, always. On a
   real host only: `crontab -r`, `/etc/cron.d` files owned by its UID, and `at` jobs owned by its UID.
6. Remove linger, mail spool and `/run/user/<uid>`.
7. `userdel -r`. The home directory is removed only if it is safe (see below). Otherwise
   `userdel` runs without `-r`, and the directory stays on disk.
8. Remove the personal group if no member or primary-group user remains.

**Sudoers cleanup.** The script strips the user's individual rules from `/etc/sudoers` and
`/etc/sudoers.d/*`:

- A file that holds only that user's rules is deleted, after a backup is made. If the full
  `visudo -c` check fails after the deletion, the backup is restored.
- A mixed file is edited. **`visudo` is required for this.** The edited copy is checked, and then
  the full sudoers configuration is checked with `visudo -c`. On a failure, the original is restored
  from the backup. If `visudo` is missing, the script refuses to edit the file.
- `Defaults` lines, `%group` rules and other users' rules are kept.
- `#include`, `#includedir`, `@include` and `@includedir` count as active content. A file that
  contains them is never deleted.

**Ambiguous sudoers rules block the user.** A rule the script cannot strip safely is one of:
a comma-separated user list (`alice,bob`), a `User_Alias` line that names the user, or a
`Defaults:<user>` line. The script logs an error and **skips `userdel` for that user**. The run
ends with exit 1. Clean those lines by hand, then run again.

**A home directory is removed only if it is safe.** It must be absolute and not a protected system
path. Protected paths are `/`, `/home`, `/root`, and all subtrees of `/root`, `/etc`, `/usr`, `/var`,
`/bin`, `/sbin`, `/lib`, `/lib64`, `/boot`, `/dev`, `/proc`, `/sys`, `/run`, `/tmp`, and `/opt`,
`/srv`, `/mnt`, `/media`. The check also covers:

- **Symlinks in the path.** None of the parent components may be a symlink, and the home itself
  may not be one. The path is canonicalised with `realpath`, so a disguised path is caught too.
- **Overlaps.** It must not be equal to, a parent of, or a child of another account's home.
- **Mountpoints (real host).** It must not be a mountpoint and must not contain a nested mountpoint.
  If `/proc/self/mountinfo` cannot be read, the check fails closed and the home is kept.

A home outside `/home` (for example `/var/lib/appsvc`) is therefore not deleted.

**Session and process check.** Before removal the script checks `who`, `loginctl` sessions and
the processes of the user. It refuses in these cases:

- The user is `SUDO_USER`. Always a hard block: run from a direct root session.
- The user owns an ancestor process of the script. Always a hard block, but this check runs on a
  real host only. It reads `PPid` from `/proc/<pid>/status`.
- The user has an active session or process, and `--terminate-user-sessions` is not set.
  `--apply` aborts. Close the sessions, or use the flag.

**Processes are checked by both effective and real UID** (`pgrep -u` and `pgrep -U`). If either
`pgrep` call fails with an error (exit code 2 or more), the check fails closed: the user counts as
active, and the run does not remove it.

With `--terminate-user-sessions`, the script runs `loginctl terminate-user`, then
`pkill -TERM -U`, waits about 3 seconds, then `pkill -KILL -U`. If processes survive SIGKILL,
that user is skipped and the run ends with exit 1.

**Verification** checks: no regular local user remains; every preserved system and service
account is still present; no removed user has a home, SSH, cron, sudo, linger, mail or
runtime-dir artifact left; `visudo -c` passes; root SSH still passes the check above.

## What it removes

| Area | Removed |
|------|---------|
| Local users | Regular accounts as described above: home (if safe), SSH keys, cron/at, sudo rules, mail, linger, runtime dir, personal group |
| SSH host keys | `/etc/ssh/ssh_host_*` (default, `REMOVE_SSH_HOST_KEYS=1`). Clones then generate their own keys through `sshd-keygen@`. See the host-keys section below. |
| SSH client files of root | `/root/.ssh/id_*` (private and public client keys), `/root/.ssh/known_hosts`, `/root/.ssh/known_hosts.old`. The `/root/.ssh` directory itself remains. |
| Journal and daemons | `auditctl -e 0` (skipped with a warning if auditd is immutable, see below), rsyslog stopped, journald stopped, journal directories, `imjournal.state`. Journald is treated as active when systemd reports it active. Socket files are not checked, because `RemoveOnStop=no` leaves them behind after a stop. |
| Logs | Rotated and dated archives (`*.gz`, `*.xz`, `*.bz2`, `*.N`, `*-YYYYMMDD*`), `/var/log/anaconda`. Other regular files in `/var/log` are truncated, except SQLite `*.db*` files. Journal directories: only their top-level entries are removed. `wtmpdb` (`/var/lib/wtmpdb/wtmp.db*`, `/var/log/wtmp.db*`) and `lastlog2` (`/var/lib/lastlog/lastlog2.db*`) are deleted. `wtmp`, `btmp`, `lastlog`, `messages`, `secure` and `audit.log` are truncated. |
| Temp files | `/tmp/oscap.*`, `/var/tmp/oscap.*`. Everything else in `/tmp` and `/var/tmp` is removed, **including `ssh-*` agent sockets** of the current session (agent keys are lost, the session itself is not killed). Kept: `systemd-private-*`, `.X11-unix`, `.ICE-unix`, `.font-unix`, `.XIM-unix`, `lost+found`. |
| Installer and OpenSCAP | `anaconda-ks.cfg`, `/root/one-context-*.rpm`, `/root/cis-audit` (if `REMOVE_CIS_AUDIT=1`) |
| Shell and tool history | In `/root` and `/home` (depth 2): `.bash_history`, `.zsh_history`, `.sh_history`, `.python_history`, `.mysql_history`, `.psql_history`, `.viminfo`, `.lesshst`, `.wget-hsts`. Root's `.bash_history` is recreated empty with mode 0600, and verification checks the mode. |
| Account backups | `/etc/shadow-`, `/etc/passwd-`, `/etc/group-`, `/etc/gshadow-`, `/etc/subuid-`, `/etc/subgid-`; `/etc/security/opasswd` is truncated. Live `/etc/shadow` is kept. |
| Package history | DNF4 `/var/lib/dnf/history.sqlite*`; DNF5 `transaction_history.sqlite*` under `/usr/lib/sysimage/libdnf5` and `/var/lib/libdnf5`. The rpmdb is kept. |
| Package cache | `dnf clean all`; `dnf5 clean all` if `dnf5` is a separate binary |
| Identity and entropy | `/etc/machine-id` (emptied; created with mode 0444 if absent), `/var/lib/dbus/machine-id`, `/var/lib/systemd/random-seed` (but see Known limits), `/var/lib/systemd/credential.secret` |
| Network | NetworkManager `seen-bssids`, `timestamps`, `secret_key` and `*.lease` files; all `/etc/NetworkManager/system-connections/*.nmconnection` (if `CLEAN_NM_PROFILE=1`) |
| AIDE | `/var/lib/aide/aide.db.gz`, `aide.db.new.gz` (if `CLEAN_AIDE_DB=1`) |
| SSH | Per-user keys (above). `/root/.ssh/authorized_keys` (late, after verification). |
| Itself | The script. If it lives in `/root/run`, that directory is removed. Otherwise only the script file. |

## What it keeps

- `root` and all system and service accounts (nologin shells, UIDs outside the regular range, `KEEP_USERS`).
- `PermitRootLogin`, `PasswordAuthentication`
- one-context, the CONTEXT ISO, the hostname
- rpmdb and installed packages (see the postfix note in the Not covered section)
- `/etc/shadow`, `/etc/passwd`, `/etc/group` (rewritten by `userdel`, not deleted)
- `/root/.ssh/` (the directory). Only `authorized_keys`, `id_*` and `known_hosts*` are removed.
- SSH host keys **only** if you set `REMOVE_SSH_HOST_KEYS=0` (see below).

**SSH host keys (default: removed).** With the default `REMOVE_SSH_HOST_KEYS=1` the script removes
`/etc/ssh/ssh_host_*`. Each clone then generates its own unique host keys through `sshd-keygen@`
at its first start. Clones with the same keys would let anyone who holds a copy impersonate the
host, and clients would see the same fingerprint on every clone.

Set `REMOVE_SSH_HOST_KEYS=0` only if the keys must stay, for example if clones must keep a known
fingerprint. Then every clone shares these keys. Verify the `sshd-keygen@` behaviour on a clone
before you rely on it.

**Auditd in CIS Level 2 (immutable).** If `auditctl -s` reports `enabled 2`, auditing
cannot be disabled without a reboot. The script warns and continues. Records written
during the run can still reach `audit.log` after its truncation. The verification
logs a warning, not a FAIL. Clean `audit.log` offline if it must be zero bytes.

## Known limits

- **`random-seed` comes back at poweroff.** `systemd-random-seed` writes a new
  `/var/lib/systemd/random-seed` when the system shuts down. The script removes the file and
  verifies that it is absent, but the file is written again after the verification, while the VM
  powers off. The image then contains it. Two options:
  - remove the file offline after poweroff, by mounting the disk in a rescue VM or another VM;
  - mask `systemd-random-seed.service` before the cleanup. This changes how the image boots, so
    decide before you run it.

  Either way, check the finished image for the file before you use it.
- **The one-context check proves only the component.** See the Requirements section. It does not
  prove that clones receive an SSH key from the context. Check the CONTEXT ISO template.
- **Mixed sudoers files need `visudo`.** Without it, the script refuses to edit them, and the
  affected user is not removed. Install `visudo` (package `sudo`) or clean those files by hand.

## Settings

Set at the top of `prepare-golden-image.sh` (`1` = on, `0` = off):

| Variable | Default | Effect |
|----------|---------|--------|
| `REMOVE_LOCAL_USERS` | `1` | Remove regular local users (see above). With `0`, step 1 is skipped. |
| `TERMINATE_USER_SESSIONS` | `0` | Terminate sessions and processes of target users (`--terminate-user-sessions` sets `1`) |
| `KEEP_USERS` | `""` | Extra usernames to keep, comma- or space-separated (`--keep-users` sets it) |
| `REMOVE_CIS_AUDIT` | `1` | Remove `/root/cis-audit` |
| `CLEAN_NM_PROFILE` | `1` | Remove all `*.nmconnection` profiles |
| `CLEAN_AIDE_DB` | `1` | Remove the AIDE database |
| `REMOVE_SELF` | `1` | Remove the script after a successful run (and `/root/run` if the script lives there) |
| `REMOVE_ROOT_AUTHORIZED_KEYS` | `1` | Remove `/root/.ssh/authorized_keys` after verification |
| `REMOVE_SSH_HOST_KEYS` | `1` | Remove `/etc/ssh/ssh_host_*`, so clones generate unique keys. `0` keeps them (shared keys). |
| `POWEROFF` | `1` | Power off after a clean, verified run (`--no-poweroff` sets `0`) |

## Command-line flags

| Flag | Effect |
|------|--------|
| (none) | Dry-run. Prints the plan, changes nothing. |
| `--apply` | Performs the cleanup |
| `--no-poweroff` | Do not power off after a successful run. **The key and the script are already removed by then** (see INSTALL). |
| `--terminate-user-sessions` | Terminate sessions and processes of target users (needed if any are active) |
| `--keep-users <list>` or `--keep-users=<list>` | Keep these users. Comma-separated. Can be given more than once; the lists are merged. An empty value, or one that starts with `-`, is rejected with exit 2. |
| `-h`, `--help` | Print the header |

## Behaviour

| Situation | Result |
|-----------|--------|
| No arguments | Dry-run. Pre-flight issues are shown as warnings. Nothing changes. |
| Not run as root | `Must run as root`, exit 1, nothing changes |
| Unknown argument, `--keep-users` with no value, an empty value, or a value that starts with `-` | Exit 2 |
| `--apply`, pre-flight fails (root SSH not guaranteed, active session without `--terminate-user-sessions`, `SUDO_USER` is a target, duplicate UID, unexpected UID 0, invalid username) | Exit 1, aborted before any change |
| Host is not AlmaLinux | Warning only. The script does not block. Check before `--apply`. |
| A component is missing (`auditctl`, `dnf`, `rsyslog`, journald, `usermod`, …) | Step skipped, not an error |
| `--apply` succeeds and verification passes | Removes `/root/.ssh/authorized_keys` (step 12), removes the script (step 13), powers off (step 14). Exit 0. |
| `--apply --no-poweroff` succeeds and verification passes (default `REMOVE_ROOT_AUTHORIZED_KEYS=1`) | Same as above, but the VM stays on. Exit 0. **A new SSH login by the removed key is no longer possible.** |
| Verification finds a leftover (e.g. `/etc/shadow-` recreated) or a command fails | `FAIL`/`ERROR` line, exit 1. `authorized_keys` and the script are kept. No poweroff. |
| A user's sudoers cleanup fails, or the rules are ambiguous | `ERROR` line, the account is not locked or removed, `userdel` skipped for that user, exit 1 |
| `poweroff` itself fails | **Cleanup, verification, `authorized_keys` removal and self-removal are already done.** The script is gone. Exit 1. Power off the VM manually and do not boot it again. A re-run needs the script copied again (INSTALL, step 2). |

## Tests

```bash
bash test.sh     # expects: TOTAL: PASS=198 FAIL=0
```

Run as root, the non-root check is skipped (one `SKIP` line), so the total is `PASS=197 FAIL=0`.

The tests run on a copy of the script. The copy gets `ROOT_PREFIX` set to a fixture and
its root check removed. Nothing else is rewritten. `PATH` holds only stubs
(`systemctl`, `journalctl`, `auditctl`, `dnf`, `who`, `loginctl`, `pgrep`, `pkill`,
`usermod`, `userdel`, `groupdel`, `visudo`, `install`, `poweroff`) and a few basic tools.

Not covered by the fixture (real-host branches or no stub):

- the ancestor-process block, the `crontab -r` and `at` job removal, `sshd -T`, the mountpoint check,
  the `realpath` check and the lock file: all run only when `ROOT_PREFIX` is empty
- `dnf5 clean all` (no `dnf5` stub)
- symlink guards on the parent path and on the home directory itself
- `AllowGroups` and `DenyGroups`
- `KEEP_USERS` set in the settings variable, and space-separated or repeated `--keep-users`
- the non-AlmaLinux warning, and a failure of `auditctl -e 0` or `journalctl`

## Not covered

- **First boot of a clone**: machine-ID regeneration, host key creation through `sshd-keygen@`, one-context, networking.
- **Login records after logout.** Logging out after the cleanup writes `wtmp`/`btmp`/`lastlog`
  again. Clean the disk offline from another VM or a rescue image to remove them (see INSTALL).
- **CIS or OpenSCAP compliance.** The script does not run remediation.
- **Packages.** Installed packages are kept. CIS `package_postfix_installed` installs
  postfix, so removing it after remediation fails that rule.
- **Free space.** The script does not run `fstrim` or `virt-sparsify` (see INSTALL).
- **Full test on a clone.** Run the whole sequence on a disposable clone before using the image.
  This is where the `random-seed` and SSH-key issues from Known limits show up.
