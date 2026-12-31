# one-golden

Version 1.7.0.

Turns an AlmaLinux 10 VM into a golden image for OpenNebula, and controls SSH and sudo access on the
VMs deployed from it. The cleanup removes local users, SSH host keys and traces of the machine it ran
on, then removes itself and powers the VM off.

- `prepare-golden-image.sh`: the cleanup script. Dry-run by default; `--apply` runs it.
- `one-context/`: the OneContext extension, installed into the image by the script.
  - `loc-23-one-golden-access`: sudo, group `sshusers` and SSH policy from the VM context.
  - `install-patch.sh`: installs, verifies, backs up and rolls back the extension.
  - `one-golden-aide-init.service`: creates the AIDE database on the first boot of each VM.
- `test.sh`: parallel tests on a fake filesystem with stubbed commands. Does not touch the system.
- [INSTALL.md](INSTALL.md): preparing an image, updating a deployed VM, rollback.
- [CHANGELOG.md](CHANGELOG.md), [ROADMAP.md](ROADMAP.md).

**Warning.** `--apply` deletes accounts, home directories, SSH host keys and logs, closes every open
session and powers the VM off. Read **Access model** and **Known limits** before running, and have the
hypervisor console ready.

## Access model

A finished image has **no regular local users, and SSH accepts only keys of members of `sshusers`**.
On each new VM, `one-context` creates the user from the context, sets the password and the SSH key;
the extension then sets sudo, the group and the SSH policy.

### Context variables

| Variable | Default | Effect | Source |
|----------|---------|--------|--------|
| `USERNAME` | `root` | User to create. **Set it**: without it nobody can log in over SSH | one-context |
| `SSH_PUBLIC_KEY` | none | Keys of `USERNAME`. **Set it** | one-context |
| `PASSWORD`, `CRYPTED_PASSWORD` | none | Password of `USERNAME`: for sudo and the console, never for SSH | one-context |
| `USERNAME_SUDO` | `YES` | `NO`: no sudo rule for `USERNAME` | one-context |
| `GRANT_SUDO` | none | Old name of `USERNAME_SUDO`; `USERNAME_SUDO` wins if both are set | one-context |
| `USERNAME_SUDO_NOPASSWD` | `NO` | `YES`: sudo without a password (fails CIS `sudo_remove_nopasswd`) | **one-golden** |
| `SSH_PERMIT_ROOT` | `NO` | `YES`: root may log in with the keys from `SSH_PUBLIC_KEY`, never with a password | **one-golden** |

- `YES` and `NO` are accepted in any letter case. Any other value of `USERNAME_SUDO`,
  `USERNAME_SUDO_NOPASSWD` or `SSH_PERMIT_ROOT` is reported and counts as `NO`.
- With the defaults, sudo needs a password. If the context sets no password, sudo refuses, and the
  extension reports this in the journal (`journalctl -t one-contextd | grep one-golden`).
- With `SSH_PERMIT_ROOT=YES` the context keys are kept in a marked block of
  `/root/.ssh/authorized_keys`. Changing it back to `NO` removes the block, not other keys.

### SSH policy

```text
PermitRootLogin no                   # prohibit-password with SSH_PERMIT_ROOT=YES
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
AllowGroups sshusers
```

It is one file, `/etc/ssh/sshd_config.d/00-00-one-golden.conf` (mode 0600), which sorts before
`00-complianceascode-hardening.conf`. For most settings the first value wins, but `AllowGroups` and
`AllowUsers` of several files **add up**, so a leftover `AllowGroups root wheel` would stay in effect.

- **In the image**, the script comments out conflicting lines in the other files under `/etc/ssh` that
  sshd reads, and prints each one. The mark is `# one-golden, replaced by 00-00-one-golden.conf:`.
- **On a deployed VM**, the extension writes the drop-in at every boot and context change if its text
  differs, checks it with `sshd -G`, puts the old file back if sshd rejects it, and only then reloads
  sshd. It checks the result for the context user with `sshd -T -C`, which also evaluates `Match`
  blocks, and reports differences. Do not edit the drop-in by hand: the next boot rewrites it.

### Why an extension and not a patch of the vendor files

Files in `/etc/one-context.d` are not marked as configuration in the package, so an edited vendor script
is lost at the next update of `one-context`. `loc-23-one-golden-access` is a separate file that runs
after the vendor scripts `loc-20` (user, password, `NOPASSWD:ALL`) and `loc-22` (keys) and corrects the
result. It survives updates; checked on a VM updated from 6.6.1 to 7.5.80. The installer removes
`/etc/one-context.d/loc-21-set-ssh-group`, a manual predecessor, and keeps it in the backup.

### Checks before any change

`--apply` stops with exit code 1 before any change if `sshd -G -dd` fails, `sshd.service` is disabled or
masked, `one-context` is not installed, or the directory `one-context/` is not next to the script (and
the extension is not installed yet). `DenyUsers` and `DenyGroups` only give a warning.

If the SSH policy cannot be enforced, the extension and all sshd files are restored and the script stops
before deleting anything. This happens if:

- a `Match` block sets a policy keyword to another value, or contains an `Include`;
- `sshd.service` or `/etc/sysconfig/sshd` passes `-o` or `-f`, or the unit has another `EnvironmentFile`;
- a conflicting file cannot be edited.

sshd is not reloaded during the run: open sessions stay until the final stage.

## The final stage

A shell writes its history when it ends, so a cleanup followed by a normal power off puts the commands
of the old VM back into the image. After a verified run the script therefore starts a systemd unit
(`one-golden-final`) that:

1. stops sshd, crond, chronyd and NetworkManager, and kills every process that has a terminal (SIGKILL);
2. stops auditd and journald, cleans everything again and repeats all checks;
3. removes `/root/.ssh/authorized_keys`, the backup of the old sshd files and the script itself (copies stay
   in `/run`, in memory, until the power off);
4. runs `fstrim` if the disk supports it, and powers off without the usual service shutdown.

If anything fails, the VM stays on and **is not a finished image**: the reason is in
`/run/one-golden-final.log`, the script and the root keys are still there, and logging runs again. If
root could log in with a key before the run, a temporary sshd (`one-golden-recovery-sshd`) allows this again
until the next boot; the files on the disk keep the closed policy.

## Regular local users

**Preserved** (never removed): `root`; any UID 0 account; `nobody`, `nfsnobody`; UIDs outside
`UID_MIN..UID_MAX` from `/etc/login.defs` (defaults 1000..60000); accounts whose shell is nologin,
false, halt, shutdown or sync; users in `KEEP_USERS` / `--keep-users`. Kept users (also all regular users with `REMOVE_LOCAL_USERS=0`)
are added to `sshusers`; without that they could not log in over SSH.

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
| Journal and daemons | auditd is stopped by SIGTERM (works with immutable rules too), then rsyslog, journald with its sockets, and `systemd-random-seed`; journal directories and `imjournal.state` are removed. The daemons are started again if the VM stays on. |
| Logs | Rotated/dated archives (`*.gz`, `*.xz`, `*.bz2`, `*.N`, `*-YYYYMMDD*`), `/var/log/anaconda`. Other regular files in `/var/log` and `/var/log/audit` are truncated (except `*.db*`). Deletes `wtmpdb` and `lastlog2` databases; truncates `wtmp`, `btmp`, `lastlog`, `messages`, `secure`, `audit.log`. |
| Temp files | Everything in `/tmp` and `/var/tmp` (including `oscap.*` and session `ssh-*` agent sockets; session stays open, agent keys are lost). Keeps `systemd-private-*`, `.X11-unix`, `.ICE-unix`, `.font-unix`, `.XIM-unix`, `lost+found`. |
| Installer and OpenSCAP | `anaconda-ks.cfg`, `/root/one-context-*.rpm`, `/root/one-golden-*.tar.gz`, `/root/.cache`, `/root/cis-audit` (`REMOVE_CIS_AUDIT=1`) |
| Shell and tool history | In `/root` and `/home` (depth 5): `.*history*`, `fish_history`, `search_history`, `.viminfo*`, `.lesshst`, `.wget-hsts`. Root's `.bash_history` is recreated empty with mode 0600. |
| Mail | Postfix queues (`maildrop`, `incoming`, `active`, `deferred`, ...), `/var/spool/mail/root` |
| Crash reports | `/var/lib/systemd/coredump/*`, `/var/crash/*` |
| one-context | `/var/lib/one-context/tmp/*` |
| Account backups | `/etc/{shadow,passwd,group,gshadow,subuid,subgid}-`; `/etc/security/opasswd` truncated. Live `/etc/shadow` stays. |
| Package history & cache | DNF4 `/var/lib/dnf/history.sqlite*`; DNF5 `transaction_history.sqlite*` under `/usr/lib/sysimage/libdnf5` and `/var/lib/libdnf5`; `dnf clean all` / `dnf5 clean all` (skipped if same binary via `readlink -f`). rpmdb stays. |
| Identity and entropy | `/etc/machine-id` (emptied, mode 0444 if created), `/var/lib/dbus/machine-id`, `/var/lib/systemd/random-seed` (its service is stopped first), `/var/lib/systemd/credential.secret` |
| Network | NM `seen-bssids`, `timestamps`, `secret_key`, `*.lease`; all `*.nmconnection` profiles (`CLEAN_NM_PROFILE=1`); `/etc/resolv.conf` is emptied |
| Hostname | `/etc/hostname` and the `# one-contextd` lines of `/etc/hosts` (`RESET_HOSTNAME=1`) |
| AIDE | `/var/lib/aide/aide.db.gz`, `aide.db.new.gz` (`CLEAN_AIDE_DB=1`) |
| Root SSH key | `/root/.ssh/authorized_keys` (final stage, after verification) |
| Backup of the sshd files | The one made by this run; it describes the old VM |
| Itself | The whole directory if it is `/root/run` or `/root/one-golden*`; otherwise the script file and `one-context/` next to it |

## What it keeps

`root`, **with its password** (see below), and preserved accounts; `one-context`, the extension and its
backup; rpmdb and installed packages (removing postfix fails CIS `package_postfix_installed`); the
directory `/root/.ssh/`; SSH host keys only if `REMOVE_SSH_HOST_KEYS=0` (then all clones share them).

## Known limits

- **`USERNAME` and `SSH_PUBLIC_KEY` cannot be checked in advance.** They come from the VM template.
- **The root password hash stays in the image** and is the same on all clones. It works only on the
  console. `--lock-root-password` locks it; then a VM with a broken context has no console login either.
- **Changing `USERNAME` in the context of a running VM** creates the new user and moves the sudo rule. The
  old user is not deleted, keeps the key and stays in `sshusers`.
- **Partitions.** The script does not change them. If `/` is not the last partition, one-context cannot
  grow it: put `/` last, or on LVM, when the image is built.
- **Deleted data stays in free blocks** if the virtual disk does not support discard (`fstrim` then has
  no effect). Process the powered-off disk with `virt-sparsify --in-place` if that matters.
- **Processes without a terminal.** A service of your own that writes its files all the time may write
  once more between the last check and the power off. Stop it before the run.
- **CIS exceptions**: `grub2_password` (agreed: no GRUB password) and
  `service_systemd-journal-upload_enabled` (needs a remote log server).
- **CIS and `/etc/skel`**: files with mode 0644 fail `file_permission_user_init_files` for the context
  user. Run `chmod 0640 /etc/skel/.bash*` before the cleanup.
- **SELinux with one-context 6.6.1**: `chpasswd` is denied writing to the script output log of
  one-context. This is a vendor defect; the password is still set.
- **Mixed sudoers edits require `visudo`.** Without it, editing is refused and the user stays.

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
| `REMOVE_SELF` | `1` | Remove the script after success |
| `RESET_HOSTNAME` | `1` | Remove `/etc/hostname` and the context lines of `/etc/hosts` |
| `LOCK_ROOT_PASSWORD` | `0` | `1` locks the root password (`--lock-root-password`) |
| `REMOVE_ROOT_AUTHORIZED_KEYS` | `1` | Remove `/root/.ssh/authorized_keys` in the final stage |
| `REMOVE_SSH_HOST_KEYS` | `1` | Remove `/etc/ssh/ssh_host_*` (`0` keeps shared keys) |
| `POWEROFF` | `1` | Power off after clean, verified run (`--no-poweroff` sets `0`) |

## CLI flags and behaviour

Flags: (none) dry-run; `--apply`; `--no-poweroff`; `--lock-root-password`; `--terminate-user-sessions` (default, kept for compatibility);
`--keep-users <list>` / `--keep-users=<list>` (repeatable; empty or `-*` exits 2); `-h` / `--help`.

| Situation | Result |
|-----------|--------|
| Dry-run (no args) | Pre-flight issues shown as warnings; nothing changes; exit 0 |
| Not root | `Must run as root`, exit 1 |
| Bad argument / invalid `--keep-users` | Exit 2 |
| Pre-flight failure on `--apply` | Exit 1 before any change |
| SSH policy cannot be enforced | Extension and sshd files restored, exit 1 before anything is deleted |
| Non-AlmaLinux host | Warning only |
| Missing optional component (`dnf`, `rsyslog`, journald, ...) | Skipped, not an error |
| Clean, verified `--apply` | Exit 0, all sessions are closed, the final stage powers the VM off |
| Clean, verified `--apply --no-poweroff` | Exit 0; the VM, the script and the root keys stay. **Not a finished image**: run again without the flag |
| Error or verification FAIL | Exit 1; root keys and script kept; no final stage, no power off |
| Final stage fails | VM stays on, reason in `/run/one-golden-final.log`; fix it and run again |
| Sudoers failure or ambiguous rule | Exit 1; account untouched and `userdel` skipped |

## Tests

```bash
bash test.sh     # expects: TOTAL: PASS=314 FAIL=0
```

As root, the non-root check and the ancestor-process check are skipped (2 `SKIP` lines): `PASS=309 FAIL=0`.

Tests run on an isolated copy of the script and the extension (only `ROOT_PREFIX` and the root check are
rewritten) with stubbed commands. Fixture UIDs start at 5000 so they do not collide with the runner UID.

Release 1.7.0 was also checked on real AlmaLinux 10 VMs (QEMU, SELinux enforcing, immutable audit rules):
preparation from an interactive root session and through `sudo systemd-run`, inspection of the powered-off
disk, first boot of a clone, all context variables on a running VM, reboot, update of one-context from
6.6.1 to 7.5.80, a failing final stage, rollback, and CIS Level 1 and 2 scans before and after. The
results are in [CHANGELOG.md](CHANGELOG.md). It was **not** checked: `virt-sparsify`, LVM, IPv6-only
networks, an image build inside OpenNebula itself.
