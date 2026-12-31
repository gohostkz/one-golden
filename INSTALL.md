# Install and run (version 1.7.0)

See [README.md](README.md) for the access model, context variables, what is removed, and known limits.

## 1. Download

The script needs the directory `one-context/` next to it, so take the archive:

```bash
curl -fLO https://github.com/gohostkz/one-golden/releases/download/v1.7.0/one-golden-1.7.0.tar.gz
curl -fLO https://github.com/gohostkz/one-golden/releases/download/v1.7.0/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
```

## 2. Prepare a golden image

**Before you start:** have the hypervisor console ready, take a snapshot of the VM, and stop your own
services that write data all the time.

As root on the VM (upload the archive to `/root` first):

```bash
cd /root && tar xf one-golden-1.7.0.tar.gz && cd one-golden-1.7.0
bash prepare-golden-image.sh            # dry-run: changes nothing
```

Check in the output: the users to be removed, the sshd lines to be commented out, and all `WARN` lines.
Then choose one way to start:

```bash
# console or a direct root session
bash /root/one-golden-1.7.0/prepare-golden-image.sh --apply

# from an admin user over SSH: a session of a user that is being removed cannot run the script itself
sudo systemd-run --collect --unit=one-golden -p StandardOutput=truncate:/run/one-golden.log \
  -p StandardError=inherit /bin/bash /root/one-golden-1.7.0/prepare-golden-image.sh --apply
```

**All sessions are closed without a message, and the VM powers off** (12 seconds on the test VM). If it is
still on after two minutes, read `/run/one-golden-final.log`, fix the cause and run again; the script and
the root keys are still in place. Root can then log in with a key if this worked before the run, only until
the next boot. If your own user was removed and root had no key, use the console. Do not use such a VM as an
image.

Do not boot the VM again before saving the disk: a boot creates new keys, logs and a machine ID.

## 3. Save the image and set the template

1. When the VM is in the state `POWEROFF`: **Storage**, the OS disk, **Save As** (type `OS`,
   non-persistent).
2. In the VM template, attach the image and enable the network context.
3. Set the context variables:

   ```text
   USERNAME       = "admin1"
   SSH_PUBLIC_KEY = "ssh-ed25519 AAAA..."
   CRYPTED_PASSWORD = "..."        # or PASSWORD; needed for sudo
   ```

4. Deploy one test VM and check: login with the key, `sudo` with the password, `root` refused, and

   ```bash
   sudo journalctl -b -t one-contextd | grep one-golden     # no line with ERROR
   sudo sshd -T -C user=admin1,host=x,addr=127.0.0.1 | grep -E 'permitroot|password|allowgroups'
   ```

## 4. Update an existing image

Deploy a VM from the image, with `SSH_PERMIT_ROOT=YES` if the image already has the extension and you
want to work as root. Then do step 2 and save the disk as a new image. Keep the old image until a VM from
the new one is checked.

## 5. Add the extension to a VM that is already in use

This changes only access, nothing is cleaned.

**Check first, or you may lose access.** The new rules apply at the next boot or context change:

- **SSH:** only the context user `USERNAME` can log in, with the key from `SSH_PUBLIC_KEY`. Both must be
  in the context. For every other user run `usermod -aG sshusers <user>` after the installation. For root
  add `SSH_PERMIT_ROOT=YES` to the context.
- **sudo:** asks for a password. Without `PASSWORD` or `CRYPTED_PASSWORD` in the context sudo stops
  working; or set `USERNAME_SUDO_NOPASSWD=YES`.
- Keep the console and one open root session.

```bash
cd /root && tar xf one-golden-1.7.0.tar.gz
bash one-golden-1.7.0/one-context/install-patch.sh install
/usr/local/sbin/one-golden-patch backup /etc/ssh/sshd_config /etc/ssh/sshd_config.d
grep -rniE '^[^#]*(AllowGroups|AllowUsers|PermitRootLogin|PasswordAuthentication|KbdInteractive|ChallengeResponse|PubkeyAuthentication|AuthenticationMethods|Match|Include)' /etc/ssh/sshd_config*
```

Comment out the lines that contradict the policy in files other than `00-00-one-golden.conf`; on a deployed
VM the extension does not do this. Leave `Include /etc/ssh/sshd_config.d/*.conf`. Then run `sshd -t`, change
the context or reboot, and check from a second terminal as in step 3.

## 6. Rollback

**Image:** use the previous image; the old one is not changed by any step here.

**Extension on a VM:**

```bash
sudo /usr/local/sbin/one-golden-patch rollback    # undoes the most recent backup
```

The full path is needed: `/usr/local/sbin` is not in the search path of sudo.

- **On a VM from step 5** run it twice, in the same open root session: first it restores the sshd files,
  then it removes the extension.
- **On a VM from an image** once is enough. `/etc/ssh/sshd_config.d/00-00-one-golden.conf` stays, so SSH
  keeps the closed policy.
- The vendor rule `NOPASSWD:ALL` returns at the next boot.
- Before you close your session, compare `sudo sshd -T | grep -i allow` with the groups of your user, then
  run `sudo sshd -t && sudo systemctl reload sshd`.

**An interrupted `--apply`** that could not set the SSH policy restores the sshd files itself. Deleted
users and logs can be restored only from the snapshot.

## 7. Tests

```bash
git clone https://github.com/gohostkz/one-golden.git && cd one-golden
bash test.sh        # TOTAL: PASS=314 FAIL=0 (as root: PASS=309, 2 SKIPs)
shellcheck prepare-golden-image.sh test.sh one-context/install-patch.sh one-context/loc-23-one-golden-access
```
