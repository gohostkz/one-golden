# Install and run (version 1.6.0)

See [README.md](README.md) for the 1.6.0 access model, SSH policy, required OpenNebula Context
variables (`USERNAME` + `SSH_PUBLIC_KEY`), CIS L2 sudo options, what is removed/kept, and known
limits. Keep hypervisor console access ready before running `--apply`.

## 1. Test (optional, on your workstation)

```bash
git clone https://github.com/gohostkz/one-golden.git
# or: git clone git@github.com:gohostkz/one-golden.git
cd one-golden
bash test.sh                          # expects TOTAL: PASS=279 FAIL=0 (as root: PASS=274, 2 SKIPs)
shellcheck prepare-golden-image.sh test.sh
sha256sum prepare-golden-image.sh     # note this hash for step 2
```

If you change any setting at the top of `prepare-golden-image.sh`, edit it before hashing.

## 2. Stage directly in /root/run

Do not stage in `/tmp` (world-readable and emptied during cleanup):

```bash
ssh <user>@<vm> 'sudo mkdir -p /root/run && sudo chmod 700 /root/run'
scp prepare-golden-image.sh <user>@<vm>:/home/<user>/
ssh <user>@<vm> 'sudo install -m 700 /home/<user>/prepare-golden-image.sh /root/run/prepare-golden-image.sh && rm -f /home/<user>/prepare-golden-image.sh && sudo sha256sum /root/run/prepare-golden-image.sh'
```

Verify the hash matches step 1 before continuing. (From a direct root session, copy straight into
`/root/run/`.)

## 3. Dry-run

Run from the hypervisor console / direct root session, or with `sudo`. Under `sudo` the dry-run
also warns that your own account matches `SUDO_USER`; this is expected, see step 4 for `--apply`.

```bash
bash /root/run/prepare-golden-image.sh
```

Check: `one-context` detected, `sshd -G -dd` OK, whether `00-00-one-golden.conf` would be created, any
`Allow*`/`Deny*` warnings, the list of regular local users to remove (empty shell included), and
active session warnings.

## 4. Clean up

Pick one launch method:

### Option A: Hypervisor console or direct root session

```bash
unset HISTFILE
bash /root/run/prepare-golden-image.sh --apply
```

Open sessions of the removed users are terminated. Add `--keep-users <list>` to keep an account.

### Option B: From an admin user over SSH (`systemd-run`)

Because direct root SSH is disabled (and `SUDO_USER` is blocked), launch as a transient systemd unit
so the parent PID is `1` and `SUDO_USER` is unset.

```bash
sudo systemd-run --unit=one-golden \
  -p StandardOutput=truncate:/run/one-golden.log \
  -p StandardError=inherit \
  /bin/bash /root/run/prepare-golden-image.sh --apply
```

All script output, including errors, goes to `/run/one-golden.log` (in memory, not part of the image).
Your SSH session is closed when your user is removed.

Exit codes: `0` clean and verified (powers off unless `--no-poweroff`); `1` error, verification
FAIL, pre-flight failure, SSH policy unmet after drop-in, non-root, or failed `poweroff`; `2` bad
argument.

If `poweroff` itself fails, cleanup, key removal and self-removal are already complete and
`/root/run` is gone — power off manually and do not boot again. If the run fails earlier,
`/root/.ssh/authorized_keys` and `/root/run/prepare-golden-image.sh` are kept for a re-run.

## 5. Manual checks before power-off (optional)

Add `--no-poweroff` to step 4, keep the console/session open, and verify:

```bash
echo $?
test ! -s /etc/machine-id && echo "machine-id empty"
```

With default `REMOVE_ROOT_AUTHORIZED_KEYS=1`, `--apply --no-poweroff` has already removed
`/root/.ssh/authorized_keys` and `/root/run`. Optional space recovery before `poweroff`:
`fstrim -av`. Offline on the hypervisor: `virt-sparsify --in-place /path/to/disk.qcow2`.
Do not boot the VM again before imaging.

## 6. Save image and configure OpenNebula Sunstone

*(Not yet verified for 1.6.0 on a live deployment.)*

1. **Save disk as golden image:** in Sunstone, wait until the VM is `POWEROFF`, open the VM →
   **Storage**, select the OS disk → **Save As** (type `OS`, non-persistent for cloning).
2. **Create/update VM template:** **Templates → VMs**, attach the saved image, enable
   OpenNebula Context (**Context → Network & SSH**).
3. **Set Context variables:**
   - **Required:** `USERNAME` and `SSH_PUBLIC_KEY`. Without `USERNAME`, `one-context` puts the key
     on `root`, which is blocked by `PermitRootLogin no`.
   - **Sudo (CIS L2 option):** by default `USERNAME_SUDO=YES` grants `NOPASSWD:ALL`. For strict CIS
     L2 (`sudo_remove_nopasswd`), set `USERNAME_SUDO=NO`, `PASSWORD` or `CRYPTED_PASSWORD` (sudo
     only; SSH password auth remains disabled), and `START_SCRIPT="usermod -aG wheel <user>"`.
4. **Verify on a disposable clone:** boot one clone, confirm SSH login as `USERNAME` with
   `SSH_PUBLIC_KEY`, confirm `root` SSH and password auth are refused, and confirm unique
   `machine-id` and SSH host keys.
