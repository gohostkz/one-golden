# one-golden

Version 1.5.1.

Cleanup script for turning an AlmaLinux 10 VM into a golden image. It removes
local users, SSH host keys and traces of the machine it ran on, then removes itself.

- `prepare-golden-image.sh` — cleanup script. Dry-run by default; `--apply` runs it.
- `test.sh` — parallel tests on a fake filesystem with stubbed commands. Does not touch the system.
- [INSTALL.md](INSTALL.md) — staging, run flow, manual checks and post-cleanup steps.
- [CHANGELOG.md](CHANGELOG.md) — release history.

**Warning.** `--apply` deletes accounts, home directories, SSH host keys and logs. Run it only
from a direct root session (not `sudo`) on the VM becoming the golden image. Read **Known limits**
before the first run.

## Requirements and guarantees

**Root SSH access.** The pre-flight check runs on every `--apply` and every dry-run when
`/etc/passwd` is readable, even with `REMOVE_LOCAL_USERS=0`. With `--apply` it aborts with exit 1
and changes nothing if any of these hold:

- `root` is missing, is not UID 0, or has a non-login shell (an empty shell means `/bin/sh` and is permitted).
- `sshd.service` is disabled or masked.
- `sshd -T` is missing or fails (for example, broken config). There is no fallback parser.
- `PermitRootLogin` is not `yes`, `prohibit-password` or `without-password`.
- `DenyUsers` or `DenyGroups` match root, or `AllowUsers` or `AllowGroups` exclude root.
- No viable root login method remains: public-key login requires one-context or
  `REMOVE_ROOT_AUTHORIZED_KEYS=0` with a non-empty `authorized_keys`; password login requires
  `PasswordAuthentication yes`, `PermitRootLogin yes` and a usable root password hash.

**How sshd settings are read.** Each check generates a temporary ed25519 key in `mktemp -d`, runs
`sshd -T -h <temp_key> -C user=root,host=localhost,addr=127.0.0.1`, and deletes the temp directory
immediately. Passing `-h` keeps `sshd -T` working in step 11 verification after step 10 removes
host keys. `sshd` handles `Include`, `Key=value`, quotes and multi-line lists.

- In `DenyUsers`, `AllowUsers`, `DenyGroups` and `AllowGroups`, OpenSSH treats `!name` as never
  matching and never cancelling another pattern (`DenyUsers !root *` still denies root;
  `AllowUsers * !root` still allows root). The script ignores `!` entries and matches patterns
  without shell globbing, stripping any `@host` suffix.
- `DenyGroups` and `AllowGroups` check **all** groups of `root` (`id -Gn root`), not only primary group `root`.

**What the one-context check proves.** It confirms the component is installed (`/etc/one-context.d`,
`one-contextd`, or `one-context` units). It does **not** prove the CONTEXT ISO of future clones
contains your `SSH_PUBLIC_KEY`. Check the context template before relying on key login.

`/root/.ssh/authorized_keys` is removed in step 12, only after verification passes.

## Regular local users

**Preserved** (never removed): `root`; any UID 0 account; `nobody`, `nfsnobody`; UIDs outside
`UID_MIN..UID_MAX` from `/etc/login.defs` (defaults 1000..60000); accounts whose shell is nologin,
false, halt, shutdown or sync; users in `KEEP_USERS` / `--keep-users`.

**Removed**: every other account in the UID range with a login shell. **An empty shell means
`/bin/sh` (login), so a regular user in range with an empty shell is removed.** Per user, in order:

1. **Sudoers first** (details below), before locking the account, so failures leave it untouched.
2. Lock account (`usermod -L -e 1`).
3. Terminate sessions and processes (only with `--terminate-user-sessions`).
4. Remove `~/.ssh` (only if the home directory is safe, see below), `/etc/ssh/authorized_keys/<user>`, `/etc/ssh/authorized_keys.d/<user>`.
5. Remove cron and at jobs: `/var/spool/cron/<user>`, and files in `/etc/cron.d` and `/var/spool/at` matching the username or owned by its UID.
6. Remove linger, mail spool and `/run/user/<uid>`.
7. `userdel -r` (without `-f`) if the home directory is safe; otherwise `userdel` without `-r`, keeping the directory.
8. Remove the personal group if no member or primary-group user remains.

**Sudoers cleanup.** Covers `/etc/sudoers` and `/etc/sudoers.d/*` (skipping `README`, `*~`,
`*.rpmnew`, `*.rpmsave`, `*.bak`):

- **Phase 1 (before any edit):** scans all files, joining `\` continuation lines. Ambiguous rules
  (comma-separated lists like `alice,bob`, `User_Alias`/`Runas_Alias`/`Defaults` mentioning the
  user) log an error and skip `userdel` for that user (exit 1).
- **Phase 2:** strips rules whose first word is `<user>` or `#<uid>`, including `\`
  continuation lines. `Defaults`, `%group` rules, other users' rules and `#include` / `#includedir`
  / `@include` / `@includedir` lines are kept. A drop-in is deleted if no active line
  remains after its rules were stripped, or if it is named after the user and has no active line (`/etc/sudoers` is never deleted).
- **Transaction:** edits use `FILE.golden-new` and `FILE.golden-old` (`cp -a`, preserving owner,
  mode and SELinux context), validate each edited file and the full config with
  `visudo -c -O -P -f`, and restore **all** modified files on failure. Missing `visudo` blocks
  editing and removal.

**Safe home check.** A home directory is removed only if it matches `^(/[A-Za-z0-9._@+-]+)+/?$`,
contains no `.` or `..` components, equals `realpath -m` after trimming a trailing `/` (catching
`//` and symlinks in the home or any parent component), is not a protected system path (`/`,
`/home`, `/opt`, `/srv`, `/mnt`, `/media`, or `/root`, `/etc`, `/usr`, `/var`, `/bin`, `/sbin`,
`/lib`, `/lib64`, `/boot`, `/dev`, `/proc`, `/sys`, `/run`, `/tmp` and their subtrees), does not
equal/contain/sit inside another account's home (after normalizing `//`), and is neither a
mountpoint nor contains one (unreadable `/proc/self/mountinfo` fails closed).

**Session and process check.** Checks `who`, `loginctl`, and both effective and real UID processes
(`pgrep -u` and `pgrep -U`; `rc >= 2` fails closed as active). Hard blocks: `SUDO_USER`, or owner
of an ancestor process of the script (walks `/proc/<pid>/status` for `PPid` and real/effective
`Uid`; unreadable fails closed). Active sessions/processes block `--apply` unless
`--terminate-user-sessions` is set (`loginctl terminate-user`, `pkill -TERM` and `pkill -KILL` on
both `-u` and `-U` with ~3 s wait; survivors skip that user and exit 1).

**Verification** re-runs user discovery (no regular users left, preserved set unchanged), re-checks
every recorded `purge` target is absent, checks sudoers (`visudo -c -O -P -f`), and re-checks root SSH.

## What it removes

| Area | Removed |
|------|---------|
| Local users | Regular accounts as above: home (if safe), SSH keys, cron/at, sudo rules, mail, linger, runtime dir, personal group |
| SSH host keys | `/etc/ssh/ssh_host_*` (`REMOVE_SSH_HOST_KEYS=1`, default). Clones generate unique keys via `sshd-keygen@`. |
| Root SSH client files | `/root/.ssh/id_*`, `/root/.ssh/known_hosts`, `/root/.ssh/known_hosts.old`. `/root/.ssh/` stays. |
| Journal and daemons | `auditctl -e 0` (warns and continues if immutable), stops active units among `rsyslog.service`, `systemd-journald.service` (and its sockets), and `systemd-random-seed.service` before step 10; removes journal directories and `imjournal.state`. |
| Logs | Rotated/dated archives (`*.gz`, `*.xz`, `*.bz2`, `*.N`, `*-YYYYMMDD*`), `/var/log/anaconda`. Other regular files in `/var/log` and `/var/log/audit` are truncated (except `*.db*`). Deletes `wtmpdb` and `lastlog2` databases; truncates `wtmp`, `btmp`, `lastlog`, `messages`, `secure`, `audit.log`. |
| Temp files | Everything in `/tmp` and `/var/tmp` (including `oscap.*` and session `ssh-*` agent sockets; session stays open, agent keys are lost). Keeps `systemd-private-*`, `.X11-unix`, `.ICE-unix`, `.font-unix`, `.XIM-unix`, `lost+found`. |
| Installer and OpenSCAP | `anaconda-ks.cfg`, `/root/one-context-*.rpm`, `/root/cis-audit` (`REMOVE_CIS_AUDIT=1`) |
| Shell and tool history | In `/root` and `/home` (depth 2): `.bash_history`, `.zsh_history`, `.sh_history`, `.python_history`, `.mysql_history`, `.psql_history`, `.viminfo`, `.lesshst`, `.wget-hsts`. Root's `.bash_history` is recreated empty with mode 0600. |
| Account backups | `/etc/{shadow,passwd,group,gshadow,subuid,subgid}-`; `/etc/security/opasswd` truncated. Live `/etc/shadow` stays. |
| Package history & cache | DNF4 `/var/lib/dnf/history.sqlite*`; DNF5 `transaction_history.sqlite*` under `/usr/lib/sysimage/libdnf5` and `/var/lib/libdnf5`; `dnf clean all` / `dnf5 clean all` (skipped if same binary via `readlink -f`). rpmdb stays. |
| Identity and entropy | `/etc/machine-id` (emptied, mode 0444 if created), `/var/lib/dbus/machine-id`, `/var/lib/systemd/random-seed` (its service is stopped first, so poweroff does not write the file again), `/var/lib/systemd/credential.secret` |
| Network | NM `seen-bssids`, `timestamps`, `secret_key`, `*.lease`; all `*.nmconnection` profiles (`CLEAN_NM_PROFILE=1`) |
| AIDE | `/var/lib/aide/aide.db.gz`, `aide.db.new.gz` (`CLEAN_AIDE_DB=1`) |
| Root SSH key | `/root/.ssh/authorized_keys` (step 12, after verification) |
| Itself | `/root/run` if the script lives there; otherwise only the script file |

## What it keeps

`root` and preserved accounts; `PermitRootLogin` and `PasswordAuthentication`; `one-context`,
CONTEXT ISO and hostname; rpmdb and installed packages (removing postfix fails CIS
`package_postfix_installed`); `/etc/passwd`, `/etc/shadow`, `/etc/group`; `/root/.ssh/` directory;
SSH host keys only if `REMOVE_SSH_HOST_KEYS=0` (shared across clones).

**CIS Level 2 immutable auditd.** If `auditctl -s` reports `enabled 2`, auditing cannot be disabled
without a reboot. The script warns and continues; verification warns (not FAIL) if new records
reached `audit.log`. Clean `audit.log` offline if it must be zero bytes.

## Known limits

- **One-context check proves only installation.** Verify `SSH_PUBLIC_KEY` in the CONTEXT ISO template.
  If the template also sets `USERNAME`, one-context creates that user with sudo rights and puts the
  key into that user's `authorized_keys`, not root's.
- **Mixed sudoers edits require `visudo`.** Without `visudo`, editing is refused and the user stays.

## Settings

Top of `prepare-golden-image.sh` (`1` = on, `0` = off):

| Variable | Default | Effect |
|----------|---------|--------|
| `REMOVE_LOCAL_USERS` | `1` | Remove regular local users (step 1) |
| `TERMINATE_USER_SESSIONS` | `0` | Terminate target sessions/processes (`--terminate-user-sessions`) |
| `KEEP_USERS` | `""` | Extra users to keep, comma- or space-separated (`--keep-users`) |
| `REMOVE_CIS_AUDIT` | `1` | Remove `/root/cis-audit` |
| `CLEAN_NM_PROFILE` | `1` | Remove `*.nmconnection` profiles |
| `CLEAN_AIDE_DB` | `1` | Remove AIDE database |
| `REMOVE_SELF` | `1` | Remove script after success (and `/root/run` if inside it) |
| `REMOVE_ROOT_AUTHORIZED_KEYS` | `1` | Remove `/root/.ssh/authorized_keys` after verification |
| `REMOVE_SSH_HOST_KEYS` | `1` | Remove `/etc/ssh/ssh_host_*` (`0` keeps shared keys) |
| `POWEROFF` | `1` | Power off after clean, verified run (`--no-poweroff` sets `0`) |

## CLI flags and behaviour

Flags: (none) dry-run; `--apply`; `--no-poweroff`; `--terminate-user-sessions`;
`--keep-users <list>` / `--keep-users=<list>` (repeatable; empty or `-*` exits 2); `-h` / `--help`.

| Situation | Result |
|-----------|--------|
| Dry-run (no args) | Pre-flight issues shown as warnings; nothing changes; exit 0 |
| Not root | `Must run as root`, exit 1 |
| Bad argument / invalid `--keep-users` | Exit 2 |
| Pre-flight failure on `--apply` | Exit 1 before any change |
| Non-AlmaLinux host | Warning only |
| Missing optional component (`auditctl`, `dnf`, `rsyslog`, journald, …) | Skipped, not an error |
| Clean, verified `--apply` | Step 12 removes `authorized_keys`, step 13 removes script, step 14 powers off; exit 0 |
| Clean, verified `--apply --no-poweroff` | Same, VM stays on; exit 0. With default `REMOVE_ROOT_AUTHORIZED_KEYS=1`, new SSH key logins are no longer possible. |
| Error or verification FAIL | Exit 1; `authorized_keys` and script kept; no poweroff |
| Sudoers failure or ambiguous rule | Exit 1; account untouched and `userdel` skipped |
| `poweroff` itself fails | Cleanup, key removal and self-removal are already done; script is gone; exit 1. Power off manually and do not boot it again (see [INSTALL.md](INSTALL.md)). |

## Tests

```bash
bash test.sh     # expects: TOTAL: PASS=229 FAIL=0 (12 parallel groups, about 30 s)
```

As root, the non-root check and ancestor-process check are skipped (2 `SKIP` lines): `PASS=224 FAIL=0`.

Tests run on an isolated copy of the script (only `ROOT_PREFIX` and the root check rewritten) with
stubbed commands (`sshd`, `ssh-keygen`, `id`, `systemctl`, `journalctl`, `auditctl`, `dnf`, `who`,
`loginctl`, `pgrep`, `pkill`, `usermod`, `userdel`, `groupdel`, `visudo`, `install`, `poweroff`,
`find` with `-uid` shim). Fixture UIDs start at 5000 so they do not collide with the runner UID.

Not covered by the fixture:

- real `/proc/self/mountinfo` mountpoint checks (no mountinfo fixture)
- `dnf5 clean all` (no `dnf5` stub)
- `KEEP_USERS` set in script variable; space-separated or repeated `--keep-users`
- non-AlmaLinux warning; failures of `auditctl -e 0` or `journalctl`

## Not covered

- First boot of a clone (`machine-id`, `sshd-keygen@`, `one-context`, networking).
- Login records written on logout (`wtmp`, `btmp`, `lastlog`); clean offline if needed (see [INSTALL.md](INSTALL.md)).
- CIS/OpenSCAP remediation, `fstrim` or `virt-sparsify`.
- Full test on a disposable clone before production use.
