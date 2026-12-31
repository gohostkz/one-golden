# Changelog

All notable changes to this project are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.8.0] - 2026-12-31

### Removed

- **`SSH_PERMIT_ROOT`.** Root cannot log in over SSH in any way, not even with a key: only on the console, or
  through sudo of the context user. If the variable is still in the context, it is ignored and reported. On a
  VM updated from 1.7.0 the keys it added for root and the membership of root in `sshusers` are removed.
- **The temporary sshd for root after a failed final stage.** Use the console.

### Added

- A warning if root has no usable password, because the console is then closed too.

### Changed

- Shorter README and INSTALL: supported systems, requirements, a table of the parameters.

### Tested on real VMs

AlmaLinux 10 in QEMU, SELinux enforcing, immutable audit rules, one-context 6.6.1 and 7.5.80: cleanup and
inspection of the disk, first boot, context changes, root refused over SSH and let in on the console, update
from 1.7.0 with root open, a failing final stage, rollback.

| CIS profile | Source VM | Clone made with 1.8.0 |
|-------------|-----------|-----------------------|
| Level 1 | 288 pass, 6 fail | 290 pass, 4 fail |
| Level 2 | 393 pass, 14 fail | 395 pass, 12 fail |

The remaining failures were there before the cleanup: partitions and audit files of the test VM, and the two
exceptions in the README.

## [1.7.0] - 2026-12-31

Result of an audit of a VM deployed from an image made with 1.6.0.

### Fixed

- **Shell history of the old VM came back into the image.** The script cleaned `/root/.bash_history`, then
  the open root shell wrote it again at power off. The last cleanup now runs in its own systemd unit after
  all terminals are killed, and the VM is powered off without the usual service shutdown.
- **A VM could be closed for everybody at its first boot.** `AllowGroups root wheel` in another sshd file
  stayed in effect while the context user was only in `sshusers`; 1.6.0 only warned. The policy now
  includes `AllowGroups sshusers`, and conflicting lines in other files are commented out and printed.
- **Records of the old VM in `audit.log` and `wtmp`.** auditd with immutable rules was left running. It is
  now stopped by a signal, and nothing writes shutdown records any more.
- **Mail of the old VM in the postfix queue**, its host name in `/etc/hostname` and `/etc/hosts`, name
  servers in `/etc/resolv.conf`, core dumps and one-context temporary files stayed in the image.
- **CIS `sshd_disable_root_login`** failed because of `PermitRootLogin yes` in the CIS drop-in, although
  the effective value was `no`.
- **No AIDE database on deployed VMs**, so the daily check failed. Each VM now creates its own.
- **Logging stayed stopped** after a failed run or `--no-poweroff`. journald and auditd are started again.
- `/root/.ssh/authorized_keys` and the script are removed only after the second verification. Before, a
  failure to power off left a running VM without any SSH access.
- With `REMOVE_LOCAL_USERS=0` or `--keep-users`, the kept users are added to `sshusers`.

### Added

- **OneContext extension** (`one-context/`): sudo with a password by default, `USERNAME_SUDO_NOPASSWD`,
  `SSH_PERMIT_ROOT`, group `sshusers`, SSH policy. A separate file, so updates of one-context keep it.
- `install-patch.sh` with `install`, `verify`, `backup` and `rollback`.
- `AuthenticationMethods publickey` and `AllowGroups sshusers` in the SSH policy.
- `--lock-root-password`, `RESET_HOSTNAME`, a warning about the root password hash shared by all clones.
- If the final stage fails, root can log in with a key again (only if this worked before the run, and only
  until the next boot).
- [ROADMAP.md](ROADMAP.md).

### Changed

- **`one-context/` is required** next to the script. Download the release archive, not the script alone.
- **sudo of the context user needs a password by default.** Set `PASSWORD` or `CRYPTED_PASSWORD`, or
  `USERNAME_SUDO_NOPASSWD=YES`.
- `--apply` closes **all** sessions, not only those of removed users.
- `--no-poweroff` keeps the script and the root keys and does not produce a finished image.
- An existing `00-00-one-golden.conf` that was edited by hand is replaced; a backup is made first.

### Tested on real VMs

AlmaLinux 10 in QEMU, SELinux enforcing, immutable audit rules, one-context 6.6.1, a source VM with the
defects listed above.

- The same scenario with 1.6.0 reproduced them: history, 3 mails, `audit.log`, `wtmp` and the host name
  were in the image, and its clone refused the context user. With 1.7.0 none of this was found.
- Clone: 42 checks of login, sudo, groups, all context variables on the running VM, reboot, AIDE and the
  update of one-context to 7.5.80. All passed.

| CIS profile | Source VM | Clone made with 1.7.0 |
|-------------|-----------|-----------------------|
| Level 1 | 289 pass, 5 fail | 290 pass, 4 fail |
| Level 2 | 396 pass, 11 fail | 397 pass, 10 fail |

The remaining failures come from the test VM itself (one partition, packages of the cloud image) and from
the two exceptions in the README. They are the same before and after.

## [1.6.0] - 2026-12-31

### Changed

- **Access model change (breaking for root SSH workflows):** the golden image no longer guarantees
  root SSH login. Instead, it **enforces** `PermitRootLogin no`, `PasswordAuthentication no`,
  `KbdInteractiveAuthentication no`, and `PubkeyAuthentication yes` so clones are accessed only
  through OpenNebula `one-context` (`USERNAME` + `SSH_PUBLIC_KEY`).
- **Pre-flight checks** now verify only `sshd -G -dd` works, `sshd.service` is not disabled/masked,
  and `one-context` is installed. `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups` log a warning
  with their values instead of blocking.
- **Step 11 verification** checks the SSH policy via `sshd -G -dd`, reading every file reported by
  `debug2: load_server_config: filename` (all `Include` targets and symlinks). `sshd -G` applies
  `Match all` but not blocks for specific users or groups: repeating an exact policy value inside
  `Match` is allowed, while any other value (including synonyms `ChallengeResponseAuthentication`,
  `SkeyAuthentication`, `DSAAuthentication`) or an `Include` inside `Match` fails. `-o` or `-f` in
  `sshd.service` (including overrides via `systemctl cat sshd.service`) or `/etc/sysconfig/sshd`,
  or any `EnvironmentFile` other than `/etc/sysconfig/sshd`, also fails (`-4` and `--foo` are
  allowed); an unreadable `sshd.service` unit fails closed.
  `sshd -G` needs no host keys or `ssh-keygen`, avoiding SELinux denials inside `systemd-run`.
- **Open sessions no longer block `--apply`.** Sessions and processes of the users being removed are
  listed and terminated (`TERMINATE_USER_SESSIONS=1` is the new default; `0` restores the block).
  `--terminate-user-sessions` is still accepted. Running from inside a removed user's own session
  (`SUDO_USER`, ancestor process) is still refused.
- **`SUDO_USER` block message** now hints `systemd-run` (see `INSTALL.md`).

### Added

- **Automatic SSH policy drop-in** (`/etc/ssh/sshd_config.d/00-00-one-golden.conf`, owner `root`,
  mode `0600`, `restorecon`) right after pre-flight when the policy is not already met. It sorts
  before `00-complianceascode-hardening.conf` so first-match wins. An existing
  `00-00-one-golden.conf` is rewritten only if the script wrote it (`# Written by one-golden`);
  a foreign file is left alone and the script exits 1.
  If a newly written drop-in still fails the policy check (set above `Include`, inside a `Match`
  block, or overridden by `sshd.service` / `/etc/sysconfig/sshd`), it is removed and the script
  exits 1 before making any other change. Existing CIS configs are left untouched when the policy
  is already met; `sshd` is not reloaded.

### Removed

- Root SSH availability checks (`check_root_ssh_access`, `ssh_fail`, `list_match`,
  `root_has_usable_password`, `Allow*`/`Deny*` blocking, `id -Gn`, `pubkey_viable`/`password_viable`).
- `ssh-keygen` temporary host key generation for `sshd -T` (replaced with `sshd -G` + `Match` scan
  due to SELinux blocking `ssh-keygen` writes inside `systemd-run`).

### Documentation

- `README.md`: new 1.6.0 access model, required `USERNAME` + `SSH_PUBLIC_KEY` in context, and
  CIS L2 sudo options (`USERNAME_SUDO=NO`, `PASSWORD`/`CRYPTED_PASSWORD`, `START_SCRIPT`).
- `INSTALL.md`: added `systemd-run` launch method, `sudo install -m 700` staging (owner, mode and
  SELinux label), and Sunstone image/template/context steps.

### Tests

- `test.sh` updated for 1.6.0 (`TOTAL: PASS=279 FAIL=0`, 13 parallel groups; as root: `PASS=274`,
  2 `SKIP`s). Upgraded `sshd` stub to `-G -dd` (emitting `debug2: load_server_config: filename`
  for `sshd_config`, drop-ins, symlinks, and `Include` targets, first-match-wins) and `systemctl
  cat sshd.service` (default unit with `EnvironmentFile=-/etc/sysconfig/sshd` and `ExecStart`);
  removed `ssh-keygen` and `id` stubs and obsolete root-SSH-availability tests; added SSH policy,
  drop-in creation/rollback, pre-existing drop-in refusal, `Match` (`User`, `Group`, `all`,
  harmless, policy repeat, `Include`, `SkeyAuthentication`), missing `sshd_config.d`,
  `sshd.service` (`ExecStart` `-o`, extra `EnvironmentFile`, unreadable unit),
  `/etc/sysconfig/sshd` `OPTIONS` (`-o`/`-f` blocked, `-4 --foo` allowed), `AllowGroups` warning,
  dry-run, repeat, and mid-run corruption tests.

- Checked on an AlmaLinux 10.3 KVM guest (OpenNebula, SELinux enforcing, CIS L2): dry-run changes
  nothing; `--apply --no-poweroff` from a root session and through `systemd-run` (33 PASS, 0 FAIL);
  after a reboot one-context created the user, key login and sudo work, root and password logins are
  refused, host keys and machine-id are new. Not checked yet: a new VM from the saved image and the
  strict sudo variant.

## [1.5.1] - 2026-12-31

### Fixed

- **Root SSH check after host key removal.** `check_root_ssh_access` now passes a temporary ed25519
  key (`sshd -T -h <temp_key> -C user=root,host=localhost,addr=127.0.0.1`), so step 11 verification
  uses real `sshd -T` even after step 10 deletes `/etc/ssh/ssh_host_*`. Previously `sshd -T` failed
  with `no hostkeys available` and fell back to the manual parser.
- **OpenSSH `!name` negation semantics.** In `AllowUsers`/`DenyUsers`/`AllowGroups`/`DenyGroups`,
  `!name` never matches and never cancels another pattern (`DenyUsers !root *` denies root;
  `AllowUsers * !root` allows root).
- **`DenyGroups`/`AllowGroups` check all groups of `root`** (`id -Gn root`), not only primary group `root`.
- **Canonical home path checks.** Paths with `//`, `..` or symlinks in any component are checked
  via `realpath -m`; overlap checks normalize `//` (fixing `/home//alice` vs `/home/alice`).
- **Sudoers `#UID` rules and backslash continuations.** Rules matching `#<uid>` and multi-line `\`
  continuations (including `User_Alias`) are parsed and stripped properly.
- **Sudo rights left behind after a successful run.** `#<uid>` rules, `#<uid>` in user lists or
  aliases, and an alias that names the user on a `\` continuation line were missed. A later account
  with the same name or UID inherited them. They are now removed, or block the user if ambiguous.
  A list of hosts (`bob host1,host2=...`) is not mistaken for a list of users.
- **Multi-file sudoers rollback.** Editing uses `FILE.golden-new` / `FILE.golden-old` (`cp -a`) and
  validates each candidate and the full config with `visudo -c -O -P -f`; if validation fails on a
  later file, all previously modified files are restored. Also handles `/etc/sudoers` containing only
  a removed user's rules, treats `# alice,bob` as a comment, and blocks `#UID,other` lists.
- **Crontab copy left in the image.** `crontab -r` saved the removed user's crontab to
  `/root/.cache/crontab/crontab.<user>.bak`. The spool file is now removed directly.
- **Ancestor process check** walks `/proc/<pid>/status` (`PPid` and real/effective `Uid`), failing
  closed if unreadable.
- **`systemd-random-seed.service` stop order.** Step 4 stops the service (whose `ExecStop` writes
  the seed) before step 10 deletes `/var/lib/systemd/random-seed`, so that
  shutdown does not recreate it.

### Changed

- **Empty shell behaviour change (breaking for empty-shell regular accounts):** an empty login shell
  field in `/etc/passwd` defaults to `/bin/sh` (login), so regular users in `UID_MIN..UID_MAX` with
  an empty shell are now **removed** instead of preserved. `root` with an empty shell remains allowed.
- **Single code path for tests and real hosts.** `ROOT_PREFIX` is now only a path prefix (and fixed
  `PATH` trigger); locking (`flock`), journald checks (`systemctl is-active`), `cron.d`/`at` UID
  cleanup, ancestor checks and `visudo` validation run the same way everywhere.
- **Refactored cleanup and verification.** Introduced `purge` to record and verify removed paths
  from a single list, simplified `dnf`/`dnf5` handling, and reduced duplication in
  `prepare-golden-image.sh`.

### Removed

- **Manual `sshd_config` fallback parser.** `sshd -T` is now mandatory; any failure aborts
  fail-closed.
- **`crontab -r` and Debian `/var/spool/cron/crontabs` path.** `/var/spool/cron/<user>` is removed
  directly via `purge`.

### Documentation

- `README.md` notes that one-context gives the SSH key to `USERNAME`, if it is set, instead of root.
- `README.md`, `INSTALL.md` and `CHANGELOG.md` updated for `1.5.1`; removed fallback parser,
  `crontab -r` and "real host only" notes; trimmed repeated text between `README.md` and `INSTALL.md`.

### Tests

- Full cycle on an AlmaLinux 10.3 VM (CIS Level 2, SELinux enforcing, immutable auditd, one-context):
  dry-run, blocked `--apply`, `--apply --terminate-user-sessions`, repeated run, poweroff, next boot.
- `test.sh` parallelized across 12 groups (`TOTAL: PASS=229 FAIL=0`, about 30 s; as root:
  `PASS=224 FAIL=0`, 2 `SKIP`s for non-root and ancestor-process checks). Added stubs for `sshd`
  (enforcing `-h` when host keys are absent), `ssh-keygen`, `id -Gn`, and `find -uid` (rewriting
  to `-path` predicates), plus 1.5.1 regression tests. Removed 3 obsolete Include/fallback parser
  tests (9 checks).

## [1.5.0] - 2026-12-30

### Added

- **Removal of regular local users.** Accounts in `UID_MIN..UID_MAX` (from `/etc/login.defs`,
  defaults 1000..60000) with a login shell are removed. Each one is locked, then its SSH keys,
  cron and at jobs, individual sudo rules, linger, mail, runtime dir, home directory and
  orphaned personal group are removed. Setting: `REMOVE_LOCAL_USERS`.
- **Preserved accounts.** `root`, any UID 0 account, `nobody`, `nfsnobody`, UIDs outside the
  regular range, nologin/false shell accounts, and `KEEP_USERS`. Verification checks that they remain.
- **`--keep-users <list>` / `--keep-users=<list>`** and `KEEP_USERS` (comma- or space-separated).
- **`--terminate-user-sessions`** and `TERMINATE_USER_SESSIONS`: terminate sessions and processes
  of target users (`loginctl terminate-user`, `pkill -TERM`, then `pkill -KILL` after about 3 seconds).
- **Fail-closed pre-flight for root SSH.** Before any change, checks that root is UID 0 with a login
  shell, that `sshd` is not disabled or masked, that the effective sshd config allows root
  (PermitRootLogin, DenyUsers/DenyGroups, AllowUsers/AllowGroups), and that at least one viable login
  method remains. `--apply` aborts with exit 1 and changes nothing if the pre-flight fails.
- **Session and process guard.** Refuses to remove a user who is `SUDO_USER`, who owns an ancestor
  process of the script, or who has active sessions or processes (unless `--terminate-user-sessions`).
- **Late removal of `/root/.ssh/authorized_keys`.** Done in step 12, only after all verification passes.
- **Verification** of users (none left, preserved accounts intact, no artifacts left), `visudo -c`,
  and root SSH access.
- **`REMOVE_SSH_HOST_KEYS`** (default `1`, see Changed below). Removes `/etc/ssh/ssh_host_*` so that
  clones generate their own keys.
- **AlmaLinux 10 coverage:** DNF5 history (`transaction_history.sqlite*` under `/usr/lib/sysimage/libdnf5`
  and `/var/lib/libdnf5`) and `dnf5 clean all`; `wtmpdb` and `lastlog2` databases; rsyslog
  `imjournal.state`; NetworkManager `secret_key` and `*.lease`; all
  `*.nmconnection` profiles (`CLEAN_NM_PROFILE`); `/etc/group-`, `/etc/gshadow-`, `/etc/subuid-`,
  `/etc/subgid-` backups; `/etc/security/opasswd` (truncated); `.zsh_history`, `.sh_history`,
  `.python_history`, `.mysql_history`, `.psql_history` in `/root` and `/home`.
- **CIS Level 2 immutable auditd.** Detects `auditctl -s` `enabled 2`. Does not try `auditctl -e 0`,
  warns, and continues. Verification warns instead of failing.
- **Separate `/var/log/audit` partition & SELinux.** Step 6 and `verify_log_archives` scan both
  `/var/log` and `/var/log/audit` with `-xdev` on each (for CIS separate audit partitions);
  best-effort `restorecon` runs after editing sudoers and recreating `/root/.bash_history`.
- **Single-instance lock** during `--apply` on a real host (`/run/prepare-golden-image.lock`, `flock`).
- **Warning** if the host does not look like AlmaLinux (not blocking).
- **Timestamped log lines** (`[INFO]`, `[WARN]`, `[ERROR]`).
- **Symlink and mountpoint protection:** refuses to truncate symlinks, refuses to delete symlink
  home directories, refuses to delete mountpoint home directories (on a real host), refuses to
  overwrite a symlinked `/root/.bash_history`.
- **Self-removal** removes `/root/run` only if the script lives there; otherwise only the script file.

### Changed

- Commands run as argv, not through `bash -c` or `eval`.
- Root's `.bash_history` is recreated as an empty file with mode 0600 (`install -m 0600`) instead of
  being truncated.
- `/etc/machine-id` is truncated safely (no symlink follow) and created with mode 0444 if absent.
- SSH host keys are counted without `ls` (ShellCheck SC2012 clean).
- `/tmp` and `/var/tmp` cleaning keeps `systemd-private-*`, `.X11-unix`, `.ICE-unix`, `.font-unix`,
  `.XIM-unix` and `lost+found`. Stays on the same filesystem (`-xdev`).
- Step order: pre-flight, local users, dnf clean, journald, daemons, journals, `/var/log`,
  temp files, artifacts and histories, account backups and dnf history, network/entropy/AIDE/machine-id,
  root history, verification, late `authorized_keys` removal, self-removal, poweroff.
- Exit codes: `0` clean and verified, `1` error, verification FAIL, pre-flight failure, not root, or
  failed poweroff; `2` bad argument.
- PATH is set to a fixed value on a real host.

### Removed

- `history -c` as the final step. It ran in a child shell and cleared nothing. The guard is
  `unset HISTFILE` in the operator's session, plus the empty 0600 root history file.

### Fixed after cross-review

- **R1** Multi-line `sshd -T` output. `DenyUsers`, `AllowUsers`, `DenyGroups` and `AllowGroups` are joined over all lines.
- **R2** Journald check on a real host no longer uses socket files. `RemoveOnStop=no` leaves them behind after a stop.
- **R3** `userdel` is skipped if sudoers cleanup fails. `visudo` is required to edit a mixed sudoers file. `#include`, `#includedir`, `@include` and `@includedir` count as active content and are never treated as comments.
- **R4** Documented: `systemd-random-seed` writes `random-seed` again at poweroff, after verification. See README Known limits and INSTALL step 6.
- **R5** `list_matches_root` does no shell globbing. Wildcards and negated patterns are evaluated.
- **R6** Documented: the one-context check proves the component, not that clones get `SSH_PUBLIC_KEY` from the CONTEXT ISO.
- **R7** Ambiguous sudoers rules (comma lists, `User_Alias`, `Defaults:<user>`) block `userdel` for that user and exit 1.
- **R8** `PPid` for the ancestor-process check is read from `/proc/<pid>/status`.
- **R9** Documented in INSTALL: after `--apply --no-poweroff`, `/root/.ssh/authorized_keys` and the script are already removed, so a key login is no longer possible.
- **R11** Stricter `is_safe_user_home`: subtrees of protected system paths are refused, overlapping homes are refused, and on a real host nested mountpoints are refused.
- **R13** `PermitRootLogin` is accepted only as `yes`, `prohibit-password` or `without-password`.
- **R15** `clean_dir_contents` uses `-maxdepth 1`. `verify_root_hist` checks mode 0600.
- `/var/lib/systemd/credential.secret` is removed again (operator decision, see Changed below).
- `--keep-users` rejects an empty value and a value that starts with `-` (exit 2).
- Documented: `visudo` is required when a mixed sudoers file is edited.

### Changed (operator decisions and refactor)

- **`REMOVE_SSH_HOST_KEYS=1` by default.** `/etc/ssh/ssh_host_*` are removed, so each clone
  generates unique host keys through `sshd-keygen@`. Set `0` to keep them (shared keys).
- **More root SSH material removed:** `/var/lib/systemd/credential.secret`, `/root/.ssh/id_*`,
  `/root/.ssh/known_hosts` and `/root/.ssh/known_hosts.old`. The `/root/.ssh` directory remains.
  `authorized_keys` is still removed late, in step 12.
- **Sudoers cleanup runs first in step 1,** before the account is locked (`usermod -L`), before
  terminate, SSH keys, cron, and `userdel`. A failure there leaves the account untouched.
  Each edit has a backup. A full `visudo -c` check runs after the edit. On a failure the backup is
  restored.
- **Process check by EUID and RUID.** `pgrep -u` and `pgrep -U` are both used. `pkill -TERM -U` and
  `pkill -KILL -U` terminate the processes. A `pgrep` error (exit code 2 or more) fails closed.
- **Stricter `is_safe_user_home`.** Parent path components must not be symlinks. The path is
  canonicalised with `realpath`. If `/proc/self/mountinfo` cannot be read, the check fails closed.
- **Root SSH pre-flight and verification always run** when `/etc/passwd` is readable, including
  with `REMOVE_LOCAL_USERS=0`.
- **sshd fallback parser.** Multi-line `DenyUsers`, `AllowUsers`, `DenyGroups` and `AllowGroups`
  are supported. The position of `Include` in `sshd_config` is honoured. Without an `Include`,
  `sshd_config.d/*.conf` is read after `sshd_config`.

### Documentation

- README and INSTALL rewritten for 1.5.0. They describe the actual poweroff-failure behaviour (cleanup
  and self-removal are done before poweroff, so the script is gone), non-root exit 1, shared host keys,
  auditd immutable mode, and the `/tmp/ssh-*` agent socket removal.
- INSTALL: direct staging in `/root/run`, sha256 check, direct root session, `unset HISTFILE`,
  optional manual checks, `fstrim` and `virt-sparsify` as optional steps.

### Tests

- `test.sh`: `TOTAL: PASS=198 FAIL=0` as non-root (as root: `PASS=197`, the non-root check is skipped). Regression tests added for the cross-review fixes. The unused `crontab` stub was removed. Also run in isolation in a real `almalinux:10` container (5/5 tests, APPLY_RC=0, REPEAT_RC=0), reported before the latest changes.

## [1.4.2] - 2026-12-27

Tag: `v1.4.2`.

### Changed

- Verification covers install artifacts, log archives, anaconda logs, `/root` and `/home` history,
  and NetworkManager bssids and timestamps.
- A failed poweroff or history clear exits 1.
- Docs: order is self-removal, poweroff, then history clear.

### Tests

- 75 checks.

## [1.4.1] - 2026-12-27

Tag: `v1.4.1`.

### Changed

- Order: poweroff, then `history -c`. The history clear is the last action.

## [1.4.0] - 2026-12-27

Tag: `v1.4.0`.

### Added

- Built-in history clear and poweroff as the final step, only after a clean and verified `--apply`.
- `--no-poweroff` to disable the power-off for a manual check.
- Dry-run shows the planned poweroff.

### Changed

- No poweroff on failure.
- INSTALL: one section for cleanup and power-off.

### Tests

- 72 checks. Poweroff is stubbed in the fixture.

## [1.3.0] - 2026-12-27

Tag: `v1.3.0`.

### Added

- Step 11 verification. Each cleanup item is checked: history, machine-id, logs, journal, `shadow-`,
  dnf history, random-seed, temp files, host keys, `authorized_keys`, NetworkManager, AIDE, cis-audit.
- Any FAIL → exit 1, script kept for a re-run.

### Documentation

- Docs for 1.3.0 (commit without a tag): verification step, 65 checks.

### Tests

- 65 checks, including a case where a file is recreated during the run.

## [1.2.1] - 2026-12-27

Tag: `v1.2.1` (points at the test commit `6c2928b`).

### Tests

- The script runs from `/root/run` inside the fixture. Checks that bash survives deleting its own
  file and that the exit code stays 0.
- The repeat-apply test copies the script back first, as an operator would.
- 58 checks.

## [1.2.0] - 2026-12-27

Tag: `v1.2.0`.

### Added

- `REMOVE_ROOT_AUTHORIZED_KEYS=1` removes `/root/.ssh/authorized_keys`. Clones get the key from the context.

### Documentation

- README and INSTALL: keep list, settings, and the postfix note (CIS `package_postfix_installed`).

### Tests

- 57 checks.

## [1.1.0] - 2026-12-27

Tag: `v1.1.0`.

### Added

- Removes `/etc/shadow-` (password backup). `/etc/shadow` is kept.
- Removes the dnf history database (`history.sqlite`, `-shm`, `-wal`). The rpmdb is kept.

### Tests

- 58 checks.

## [1.0.0] - 2026-12-27

Tag: `v1.0.0`.

### Added

- Version in the script header (`--help` shows it).

### Fixed

- Missing paths are skipped explicitly. Real command failures return exit 1.
- `--help` prints the full header.
- INSTALL flow: keep the session open for the verification step.
- `test.sh`: host-specific machine-id replaced with a placeholder.

## Before 1.0.0 (untagged)

- `88041cb` — Initial golden image script, tests and documentation. Dry-run by default; `--apply`
  cleans logs, journal, shell history, temp files, machine-id and network/entropy traces, then
  removes itself. 54 checks.
- `8c93e94` — README and INSTALL shortened; duplicated text removed.

[1.7.0]: https://github.com/gohostkz/one-golden/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/gohostkz/one-golden/compare/v1.5.1...v1.6.0
[1.5.1]: https://github.com/gohostkz/one-golden/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/gohostkz/one-golden/compare/v1.4.2...v1.5.0
[1.4.2]: https://github.com/gohostkz/one-golden/compare/v1.4.1...v1.4.2
[1.4.1]: https://github.com/gohostkz/one-golden/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/gohostkz/one-golden/compare/v1.3.0...v1.4.0
[1.3.0]: https://github.com/gohostkz/one-golden/compare/v1.2.1...v1.3.0
[1.2.1]: https://github.com/gohostkz/one-golden/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/gohostkz/one-golden/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/gohostkz/one-golden/compare/v1.0.0...v1.1.0
