# one-golden

Version 1.6.0.

Cleanup script for turning an AlmaLinux 10 VM into a golden image. It removes
local users, locks down SSH for clones (access only via OpenNebula Context), removes SSH host keys
and traces of the machine it ran on, then removes itself.

- `prepare-golden-image.sh` — cleanup script. Dry-run by default; `--apply` runs it.
- `test.sh` — parallel tests on a fake filesystem with stubbed commands. Does not touch the system.
- [INSTALL.md](INSTALL.md) — staging, run flow (console/root or `systemd-run`), Sunstone steps.
- [CHANGELOG.md](CHANGELOG.md) — release history.

**Warning.** `--apply` deletes accounts, home directories, SSH host keys and logs, and enforces
no direct root SSH login and no SSH passwords. Read **Access model** and **Known limits** before
running.

## Access model (1.6.0)

In a finished golden image, **there are no regular local users, and root SSH and password logins
are disabled.** This is intentional. On each new clone, OpenNebula `one-context` creates the admin
user, installs its SSH key, and grants sudo from the VM context.

**Pre-flight checks** run on every `--apply` and dry-run (even with `REMOVE_LOCAL_USERS=0`).
`--apply` aborts with exit 1 before any change if:

- `sshd -G -dd` is missing or fails (for example, broken config).
- `sshd.service` is disabled or masked.
- `one-context` is not detected (`/etc/one-context.d`, `one-contextd`, or `one-context` units).

If `AllowUsers`, `AllowGroups`, `DenyUsers` or `DenyGroups` are configured, the script logs a
warning with their values (it does not block): make sure the context user is allowed by them.

**SSH policy.** The script enforces these four directives via `sshd -G -dd` (which needs no host keys
and no `ssh-keygen`, so it works under SELinux inside `systemd-run`):

```text
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
```

`sshd -G -dd` lists every file `sshd` loads (`debug2: load_server_config: filename`), including
all `Include` targets and symlinks (not only `sshd_config` and `sshd_config.d`). Because `sshd -G`
applies `Match all` but does not evaluate `Match` blocks for specific users or groups, the script
scans every loaded file:

- Inside a `Match` block, repeating an exact policy value (such as `PermitRootLogin no`) is allowed.
- Any other value for the policy directives or their synonyms (`ChallengeResponseAuthentication`,
  `SkeyAuthentication`, `DSAAuthentication`), or any `Include` inside a `Match` block, fails the policy.
- `-o` or `-f` in `sshd.service` (including overrides, read via `systemctl cat sshd.service`) or in
  `/etc/sysconfig/sshd`, or any `EnvironmentFile` in `sshd.service` other than `/etc/sysconfig/sshd`,
  fails the policy (options such as `-4` and `--foo` are allowed). An unreadable `sshd.service`
  unit also fails closed.

Right after pre-flight (before deleting anything):

- If the policy is already satisfied, no file is created and existing CIS configs are untouched.
- If the policy is not in effect and `/etc/ssh/sshd_config.d/00-00-one-golden.conf` exists but was not
  written by this script (no `# Written by one-golden` line), it exits 1 and leaves the file alone.
  Its own file, for example edited by hand, is rewritten.
- Otherwise the script writes `/etc/ssh/sshd_config.d/00-00-one-golden.conf` (owner `root`,
  mode `0600`, `restorecon`), which sorts before `00-complianceascode-hardening.conf` so first-match
  wins. It re-runs the `sshd -G -dd` check; if the policy still fails (for example, set above
  `Include`, inside a `Match` block, or overridden by `sshd.service` / `/etc/sysconfig/sshd`), it
  deletes the drop-in and exits 1 with nothing else changed.
- `sshd` is **not** reloaded: active sessions stay open, and the policy applies on the next boot.

Step 11 re-checks the SSH policy. Step 12 removes `/root/.ssh/authorized_keys` after verification.

**Required OpenNebula Context variables.** Set **both `USERNAME` and `SSH_PUBLIC_KEY`** in the VM
template:

- Without `USERNAME`, `one-context` writes `SSH_PUBLIC_KEY` to `/root/.ssh/authorized_keys`. Since
  `PermitRootLogin no` is enforced, SSH login will fail and only the hypervisor console will work.
- The `one-context` check proves only that the component is installed, not that the CONTEXT ISO of
  future clones includes `USERNAME` and `SSH_PUBLIC_KEY`.

**Sudo and CIS Level 2.** By default, `one-context` with `USERNAME_SUDO=YES` writes `NOPASSWD:ALL`,
which conflicts with CIS L2 (`sudo_remove_nopasswd`). For strict CIS compliance, set
`USERNAME_SUDO=NO`, provide `PASSWORD` or `CRYPTED_PASSWORD` (used only for `sudo`; SSH password
auth stays disabled), and set `START_SCRIPT="usermod -aG wheel <user>"`. *(Not yet verified on a
live VM deployment.)*

## Regular local users

**Preserved** (never removed): `root`; any UID 0 account; `nobody`, `nfsnobody`; UIDs outside
`UID_MIN..UID_MAX` from `/etc/login.defs` (defaults 1000..60000); accounts whose shell is nologin,
false, halt, shutdown or sync; users in `KEEP_USERS` / `--keep-users`.

**Removed**: every other account in the UID range with a login shell. **An empty shell means
`/bin/sh` (login), so a regular user in range with an empty shell is removed.** Per user, in order:

1. **Sudoers first** (details below), before locking the account, so failures leave it untouched.
2. Lock account (`usermod -L -e 1`).
3. Terminate sessions and processes (unless `TERMINATE_USER_SESSIONS=0`).
4. Remove `~/.ssh` (only if the home directory is safe, see below), `/etc/ssh/authorized_keys/<user>`, `/etc/ssh/authorized_keys.d/<user>`.
5. Remove cron and at jobs: `/var/spool/cron/<user>`, and files in `/etc/cron.d` and `/var/spool/at` matching the username or owned by its UID.
6. Remove linger, mail spool and `/run/user/<uid>`.
7. `userdel -r` (without `-f`) if the home directory is safe; otherwise `userdel` without `-r`, keeping the directory.
8. Remove the personal group if no member or primary-group user remains.

**Sudoers cleanup.** Covers `/etc/sudoers` and `/etc/sudoers.d/*` (skipping `README`, `*~`,
`*.rpmnew`, `*.rpmsave`, `*.bak`):

- **Phase 1 (before any edit):** scans all files, joining `\` continuation lines. Ambiguous rules
  (comma-separated user lists like `alice,bob` or `#5000,bob`, `User_Alias`/`Runas_Alias`/`Defaults`
  mentioning the user or `#<uid>`) log an error and skip `userdel` for that user (exit 1).
  Host lists (`bob host1,host2=...`) are not treated as user lists.
- **Phase 2:** strips rules whose first word is `<user>` or `#<uid>`, including `\`
  continuation lines. `Defaults`, `%group` rules, other users' rules and `#include` / `#includedir`
  / `@include` / `@includedir` lines are kept. A drop-in without active lines is deleted if
  a rule was stripped from it or it is named after the user; other comment-only files stay, and
  `/etc/sudoers` is never deleted.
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
(`pgrep -u` and `pgrep -U`; `rc >= 2` fails closed as active). Hard blocks: `SUDO_USER` (the error
hints `systemd-run`, see [INSTALL.md](INSTALL.md)), or owner of an ancestor process of the script (walks
`/proc/<pid>/status` for `PPid` and real/effective `Uid`; unreadable fails closed). Active
sessions/processes of removed users are listed and terminated by `--apply`; with
`TERMINATE_USER_SESSIONS=0` they block it (`loginctl terminate-user`, `pkill -TERM` and `pkill -KILL` on both `-u` and `-U` with ~3 s wait;
survivors skip that user and exit 1).

**Verification** re-runs user discovery (no regular users left, preserved set unchanged), re-checks
every recorded `purge` target is absent, checks sudoers (`visudo -c -O -P -f`), and re-checks the
SSH policy (`sshd -G -dd`, `Match` blocks, and start options in the
`sshd.service` unit and `/etc/sysconfig/sshd`). Whether `sshd.service` is enabled is checked only in pre-flight.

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
| Identity and entropy | `/etc/machine-id` (emptied, mode 0444 if created), `/var/lib/dbus/machine-id`, `/var/lib/systemd/random-seed` (its service is stopped first), `/var/lib/systemd/credential.secret` |
| Network | NM `seen-bssids`, `timestamps`, `secret_key`, `*.lease`; all `*.nmconnection` profiles (`CLEAN_NM_PROFILE=1`) |
| AIDE | `/var/lib/aide/aide.db.gz`, `aide.db.new.gz` (`CLEAN_AIDE_DB=1`) |
| Root SSH key | `/root/.ssh/authorized_keys` (step 12, after verification) |
| Itself | `/root/run` if the script lives there; otherwise only the script file |

## What it keeps

`root` and preserved accounts; `one-context`, CONTEXT ISO and hostname; rpmdb and installed
packages (removing postfix fails CIS `package_postfix_installed`); `/etc/passwd`, `/etc/shadow`,
`/etc/group`; `/root/.ssh/` directory; existing `sshd` config (unless the SSH policy requires
`/etc/ssh/sshd_config.d/00-00-one-golden.conf`); SSH host keys only if `REMOVE_SSH_HOST_KEYS=0`
(shared across clones).

**CIS Level 2 immutable auditd.** If `auditctl -s` reports `enabled 2`, auditing cannot be disabled
without a reboot. The script warns and continues; verification warns (not FAIL) if new records
reached `audit.log`. Clean `audit.log` offline if it must be zero bytes.

## Known limits

- **One-context check proves only installation.** Verify `USERNAME` and `SSH_PUBLIC_KEY` in the
  CONTEXT ISO template; without `USERNAME`, clones will be unreachable over SSH.
- **CIS scans read every sshd file.** `PermitRootLogin yes` left in another drop-in fails
  `sshd_disable_root_login` although the effective value is `no`; set it to `no` there too.
- **`/etc/skel` files with mode 0644** fail `file_permission_user_init_files` for the context user.
  Set `chmod 0740 /etc/skel/.bash*` in the image before the cleanup.
- **Mixed sudoers edits require `visudo`.** Without `visudo`, editing is refused and the user stays.

## Settings

Top of `prepare-golden-image.sh` (`1` = on, `0` = off):

| Variable | Default | Effect |
|----------|---------|--------|
| `REMOVE_LOCAL_USERS` | `1` | Remove regular local users (step 1) |
| `TERMINATE_USER_SESSIONS` | `1` | Terminate sessions/processes of removed users (`0`: they block `--apply`) |
| `KEEP_USERS` | `""` | Extra users to keep, comma- or space-separated (`--keep-users`) |
| `REMOVE_CIS_AUDIT` | `1` | Remove `/root/cis-audit` |
| `CLEAN_NM_PROFILE` | `1` | Remove `*.nmconnection` profiles |
| `CLEAN_AIDE_DB` | `1` | Remove AIDE database |
| `REMOVE_SELF` | `1` | Remove script after success (and `/root/run` if inside it) |
| `REMOVE_ROOT_AUTHORIZED_KEYS` | `1` | Remove `/root/.ssh/authorized_keys` after verification |
| `REMOVE_SSH_HOST_KEYS` | `1` | Remove `/etc/ssh/ssh_host_*` (`0` keeps shared keys) |
| `POWEROFF` | `1` | Power off after clean, verified run (`--no-poweroff` sets `0`) |

## CLI flags and behaviour

Flags: (none) dry-run; `--apply`; `--no-poweroff`; `--terminate-user-sessions` (default, kept for compatibility);
`--keep-users <list>` / `--keep-users=<list>` (repeatable; empty or `-*` exits 2); `-h` / `--help`.

| Situation | Result |
|-----------|--------|
| Dry-run (no args) | Pre-flight issues shown as warnings; nothing changes (no drop-in written); exit 0 |
| Not root | `Must run as root`, exit 1 |
| Bad argument / invalid `--keep-users` | Exit 2 |
| Pre-flight failure on `--apply` (`sshd -G -dd`, `sshd` disabled/masked, no `one-context`) | Exit 1 before any change |
| SSH policy still unmet after writing drop-in | Drop-in removed, exit 1 before any other change |
| Non-AlmaLinux host | Warning only |
| Missing optional component (`auditctl`, `dnf`, `rsyslog`, journald, …) | Skipped, not an error |
| Clean, verified `--apply` | Step 12 removes `authorized_keys`, step 13 removes script, step 14 powers off; exit 0 |
| Clean, verified `--apply --no-poweroff` | Same, VM stays on; exit 0. With default `REMOVE_ROOT_AUTHORIZED_KEYS=1`, new SSH key logins are no longer possible. |
| Error or verification FAIL | Exit 1; `authorized_keys` and script kept; no poweroff |
| Sudoers failure or ambiguous rule | Exit 1; account untouched and `userdel` skipped |
| `poweroff` itself fails | Cleanup, key removal and self-removal are already done; script is gone; exit 1. Power off manually and do not boot it again (see [INSTALL.md](INSTALL.md)). |

## Tests

```bash
bash test.sh     # expects: TOTAL: PASS=279 FAIL=0 (13 parallel groups)
```

As root, the non-root check and ancestor-process check are skipped (2 `SKIP` lines): `PASS=274 FAIL=0`.

Tests run on an isolated copy of the script (only `ROOT_PREFIX` and the root check rewritten) with
stubbed commands (`sshd`, `systemctl`, `journalctl`, `auditctl`, `dnf`, `who`,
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
