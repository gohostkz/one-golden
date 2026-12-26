# Installation and usage

This guide covers installing `prepare-golden-image.sh` on a source VM
(AlmaLinux 10), running the cleanup, and verifying the result. Run the cleanup
only on the VM that will become the golden image.

## Requirements

- AlmaLinux 10 (or compatible) with `bash`, `systemd`, `dnf`.
- Root access on the source VM.
- Optional: `auditd`, `rsyslog`, `NetworkManager`, `aide`. Missing components are skipped.
- For the tests (on any machine): `bash`, `sed`, `find`, `md5sum`, `shellcheck` (lint only).

## 1. Get the files

Clone the repository on a development machine:

```bash
git clone git@github.com:gohostkz/one-golden.git
cd one-golden
```

## 2. Run the tests (recommended)

```bash
bash test.sh
```

Expected output: `TOTAL: PASS=54 FAIL=0`. The tests do not touch the system.

Lint the scripts:

```bash
shellcheck prepare-golden-image.sh test.sh
```

## 3. Install the script on the source VM

Copy the script to the VM and install it with the right permissions:

```bash
scp prepare-golden-image.sh root@<vm-address>:/tmp/
ssh root@<vm-address>
mkdir -p /root/run
install -m 700 /tmp/prepare-golden-image.sh /root/run/prepare-golden-image.sh
rm -f /tmp/prepare-golden-image.sh
bash -n /root/run/prepare-golden-image.sh && echo "syntax OK"
```

Keep a copy of the script on your development machine for reuse.

## 4. Review the plan (dry-run)

Without arguments the script only prints what it would do:

```bash
bash /root/run/prepare-golden-image.sh
```

Check the output. Steps for missing components show `skipped (not present)`.

## 5. Decide the settings

Open the script and review the settings at the top:

```bash
sed -n '1,20p' /root/run/prepare-golden-image.sh
```

Change a value with `sed` or an editor if needed. Defaults:

| Variable | Default | Meaning |
|----------|---------|---------|
| `REMOVE_CIS_AUDIT` | `1` | Remove `/root/cis-audit` |
| `CLEAN_NM_PROFILE` | `1` | Remove the NetworkManager profile of the static IP |
| `CLEAN_AIDE_DB` | `1` | Remove AIDE databases |
| `REMOVE_SELF` | `1` | Remove the script after a successful run |

The script never removes `authorized_keys` or SSH host keys, and it does not
change `PermitRootLogin` or `PasswordAuthentication`. Make those decisions
before the image is built.

## 6. Run the cleanup, keeping shell history out of the image

Bash writes its in-memory history to `~/.bash_history` when the shell exits.
To prevent that, disable history saving in the current shell before running
the cleanup, then exit:

```bash
unset HISTFILE
bash /root/run/prepare-golden-image.sh --apply
echo "exit code: $?"
exit
```

Exit code `0` means no errors. Exit code `1` means at least one command failed:
the script stays on the VM so you can fix the problem and run it again.

Logging out still writes login and logout records (`wtmp`, `lastlog`, `secure`,
audit) after the cleanup. To remove those as well, run the cleanup offline
(mount the disk in another VM or boot a rescue image) instead of from a live session.

## 7. Verify the result

Run these checks after the cleanup, before shutting the VM down:

```bash
test ! -e /root/run && echo "script removed"
test ! -s /etc/machine-id && echo "machine-id empty"
test ! -s /root/.bash_history && echo "root history empty"
test -s /root/.ssh/authorized_keys && echo "authorized_keys kept"
ls /etc/ssh/ssh_host_* >/dev/null && echo "SSH host keys kept"
```

## 8. Shut down and create the image

Shut down the VM without rebooting it. Booting again regenerates the machine ID
and creates new log entries.

```bash
poweroff
```

## Troubleshooting

- **Exit code 1 and `ERROR:` lines.** Read the failing command in the output,
  fix the cause, and run `--apply` again. The script is idempotent.
- **`Must run as root`.** Run the script as the root user.
- **`Unknown argument`.** Only `--apply` and `--help` are accepted.
- **Script still present after a run.** The run had errors. Check the output.
- **Journal empty after cleanup.** Expected: `machine-id` is empty until the next boot, so `journalctl` cannot find the journal directory.
