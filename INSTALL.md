# Install and run (version 1.5.0)

Run the cleanup only on the VM that will become the golden image, from a
**direct root session** (`ssh root@<vm>`), never via `sudo` from a user the script
will remove. The script blocks `SUDO_USER` anyway. Details of what is removed and
kept are in the [README](README.md).

Before you start:

- Have a second way in: the hypervisor console, or a second root session that you keep open.
- Read the warnings in the README: shared SSH host keys, auditd immutable mode, `/tmp/ssh-*` sockets.

## 1. Test (optional, on your workstation)

Clone the repository. Either URL works:

```bash
git clone https://github.com/gohostkz/one-golden.git
# or, with SSH keys configured:
git clone git@github.com:gohostkz/one-golden.git
cd one-golden
bash test.sh                # expects TOTAL: PASS=198 FAIL=0 (as non-root; as root: PASS=197, one SKIP)
shellcheck prepare-golden-image.sh test.sh
sha256sum prepare-golden-image.sh     # note this hash for step 2
```

If you change a setting in the script (for example `REMOVE_SSH_HOST_KEYS=0` to keep the host keys;
the default `1` removes them so that clones generate their own), change it
here, before the copy, and take the hash again after your edit.

## 2. Stage the script directly in /root/run

Copy straight into `/root/run`. Do not stage in `/tmp` (it is world-readable on the VM and
the cleanup empties it anyway):

```bash
ssh root@<vm> 'mkdir -p /root/run && chmod 700 /root/run'
scp prepare-golden-image.sh root@<vm>:/root/run/
ssh root@<vm> 'chmod 700 /root/run/prepare-golden-image.sh && sha256sum /root/run/prepare-golden-image.sh'
```

The `sha256sum` on the VM must match the hash from step 1. If it does not, stop and copy again.

## 3. Check the plan (dry-run)

Open a direct root session and run the dry-run. It changes nothing:

```bash
ssh root@<vm>
bash /root/run/prepare-golden-image.sh
```

Read the output carefully:

- `Root SSH access guarantee: OK`. If it is missing, the script shows the reason
  (for example PermitRootLogin, or no key and no password). Fix it before `--apply`.
- `Regular local users to remove (N)`: every user listed here will be deleted, with its home.
- `Preserved high-UID / KEEP_USERS accounts`: accounts kept on purpose.
- `Active session/process for ...`: a user is logged in or running processes. `--apply` needs
  `--terminate-user-sessions`, or you close those sessions first.

A pre-flight problem is only a warning in dry-run. `--apply` aborts on it before changing anything.

To keep a user, add `--keep-users`. Use a comma-separated list:

```bash
bash /root/run/prepare-golden-image.sh --keep-users alice,bob
```

## 4. Clean up

In the same direct root session, disable history saving first. Then bash does not write
the old history back on exit. This must be done in your interactive shell, not in the script:

```bash
unset HISTFILE
bash /root/run/prepare-golden-image.sh --apply
```

Add flags as needed: `--keep-users <list>`, `--terminate-user-sessions`.

A clean, verified run does this, in order: removes `/root/.ssh/authorized_keys`, removes the
script and `/root/run`, powers the VM off. The shell session ends with it. Exit codes:

| Exit | Meaning |
|------|---------|
| `0` | Clean and verified (VM powers off, unless `--no-poweroff`) |
| `1` | Error, verification FAIL, pre-flight failure, not run as root, or `poweroff` failed |
| `2` | Bad argument |

### If poweroff fails

Cleanup, verification, the `authorized_keys` removal and the self-removal finish **before**
`poweroff` runs. If `poweroff` returns an error, the script exits 1 and the script
is already gone from `/root/run`. The VM is clean. Power it off manually with `poweroff`
or from the hypervisor, and do not boot it again. A re-run needs the script copied again
(step 2).

If the script stops **before** poweroff (an error or a verification FAIL), it keeps
`/root/.ssh/authorized_keys` and the script in `/root/run`, and the VM stays on.
Fix the cause and run again.

## 5. Manual checks before power-off (optional)

Run the cleanup without power-off, check the result, then power off by hand:

```bash
unset HISTFILE
bash /root/run/prepare-golden-image.sh --apply --no-poweroff
echo $?                                     # 0 = clean and verified
test ! -s /etc/machine-id && echo "machine-id empty"
```

> **Warning: after a successful `--apply --no-poweroff`, you cannot log in by SSH key anymore.**
> The run has already removed `/root/.ssh/authorized_keys` (step 12) and the script with
> `/root/run` (step 13). Only the power-off is skipped. Keep the session you are in open until you
> have checked the result. Do not close it: with the key gone, it is the way in you know works. If you need to come back later, use the hypervisor console or a rescue image. Do not
> rely on SSH keys.

Check what you need, then continue with step 6.

## 6. Free space and power off

The script does not run these. They are optional, and they reduce the image size on thin storage.
Run them only after the cleanup has finished cleanly. With the default flow, `--apply` powers off
by itself, so use the `--no-poweroff` flow from step 5 to run them first. If `poweroff` failed,
the cleanup is already done: run them, then power off by hand:

```bash
fstrim -av      # return freed blocks to thin storage (if the disk is thin-provisioned)
poweroff
```

Offline, after the VM is off, on the hypervisor host (libguestfs), zero free blocks
and sparsify the image:

```bash
virt-sparsify --in-place /path/to/disk.qcow2
```

Login records (`wtmp`, `btmp`, `lastlog`) are written again when you log out. To remove
them, mount the disk offline from another VM or a rescue image and clean it there. This is
not done by the script.

**`random-seed` comes back at poweroff.** `systemd-random-seed` writes
`/var/lib/systemd/random-seed` during shutdown, after the script's verification. Remove it
offline with the same rescue image, then check it is absent. The other option is to mask
`systemd-random-seed.service` before step 4. That changes how the image boots, so decide
before the run. Either way, check the finished image.

**One-context and SSH keys.** The script checks that one-context is installed. It does not
check that the CONTEXT ISO of future clones contains your `SSH_PUBLIC_KEY`. Check the context
template before you rely on key login to a clone.

**Do not boot the VM again before imaging.** Booting regenerates the machine ID and writes new logs.
