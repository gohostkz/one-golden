# Install and run (version 1.5.1)

Run only from a **direct root session** (`ssh root@<vm>`) on the VM becoming the golden image,
never via `sudo`. Keep a second way in (hypervisor console or second root session).
See [README.md](README.md) for what is removed/kept, SSH host keys, immutable auditd,
`/tmp/ssh-*` sockets, and known limits.

## 1. Test (optional, on your workstation)

```bash
git clone https://github.com/gohostkz/one-golden.git
# or: git clone git@github.com:gohostkz/one-golden.git
cd one-golden
bash test.sh                          # expects TOTAL: PASS=229 FAIL=0 (as root: PASS=224, 2 SKIPs)
shellcheck prepare-golden-image.sh test.sh
sha256sum prepare-golden-image.sh     # note this hash for step 2
```

If you change any setting at the top of `prepare-golden-image.sh`, edit it before hashing.

## 2. Stage directly in /root/run

Do not stage in `/tmp` (world-readable and emptied during cleanup):

```bash
ssh root@<vm> 'mkdir -p /root/run && chmod 700 /root/run'
scp prepare-golden-image.sh root@<vm>:/root/run/
ssh root@<vm> 'chmod 700 /root/run/prepare-golden-image.sh && sha256sum /root/run/prepare-golden-image.sh'
```

Verify the hash matches step 1 before continuing.

## 3. Dry-run

```bash
ssh root@<vm>
bash /root/run/prepare-golden-image.sh
```

Check: `Root SSH access guarantee: OK`, the list of regular local users to remove (note: users
with an empty shell are included), preserved accounts, and any active session/process warnings.
Pre-flight problems warn in dry-run and abort `--apply` with no changes. Use `--keep-users a,b`
if needed.

## 4. Clean up

In the same direct root session, disable shell history persistence first:

```bash
unset HISTFILE
bash /root/run/prepare-golden-image.sh --apply
```

Add `--keep-users <list>` or `--terminate-user-sessions` as needed. Exit codes:
`0` clean and verified (powers off unless `--no-poweroff`); `1` error, verification FAIL,
pre-flight failure, non-root, or failed `poweroff`; `2` bad argument.

If `poweroff` itself fails, cleanup, key removal and self-removal are already complete and
`/root/run` is gone — power off manually and do not boot again. If the run fails earlier,
`/root/.ssh/authorized_keys` and `/root/run/prepare-golden-image.sh` are kept for a re-run.

## 5. Manual checks before power-off (optional)

```bash
unset HISTFILE
bash /root/run/prepare-golden-image.sh --apply --no-poweroff
echo $?
test ! -s /etc/machine-id && echo "machine-id empty"
```

> **Warning:** with default `REMOVE_ROOT_AUTHORIZED_KEYS=1`, `--apply --no-poweroff` has already
> deleted `/root/.ssh/authorized_keys` and `/root/run`. Keep this session open until you finish
> checking; a new SSH key login will no longer work. To come back later, use the hypervisor
> console or a rescue image.

## 6. Free space and power off

Optional, after `--no-poweroff` (or if `poweroff` failed):

```bash
fstrim -av
poweroff
```

Offline on the hypervisor host:

```bash
virt-sparsify --in-place /path/to/disk.qcow2
```

Logout writes `wtmp`/`btmp`/`lastlog` again; clean those offline from a rescue VM if required.

**Do not boot the VM again before imaging.**
