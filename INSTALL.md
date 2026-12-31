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
sudo systemd-run --unit=one-golden -p StandardOutput=truncate:/run/one-golden.log \
  -p StandardError=inherit /bin/bash /root/one-golden-1.7.0/prepare-golden-image.sh --apply
```

**All sessions are closed without a message, and the VM powers off** (12 seconds on the test VM). If it is
still on after two minutes, read `/run/one-golden-final.log`, fix the cause and run again. Do not use such
a VM as an image.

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

**Check first, or you may lose access:** the VM context must have `USERNAME` and `SSH_PUBLIC_KEY`. If you
log in as root, add `SSH_PERMIT_ROOT=YES`. Keep the console and one open session.

```bash
cd /root && tar xf one-golden-1.7.0.tar.gz
cp -a /etc/ssh /root/ssh-before
bash /root/one-golden-1.7.0/one-context/install-patch.sh install
grep -rnE '^[^#]*(AllowGroups|AllowUsers|PermitRootLogin|PasswordAuthentication)' /etc/ssh/sshd_config*
```

Comment out the lines found in files other than `00-00-one-golden.conf`; on a deployed VM the extension
does not do this. The new rules apply at the next boot or context change. Then check from a second
terminal as in step 3.

## 6. Rollback

**Image:** use the previous image; the old one is not changed by any step here.

**Extension on a VM:**

```bash
sudo /usr/local/sbin/one-golden-patch rollback    # undoes the last installation
```

The full path is needed: `/usr/local/sbin` is not in the search path of sudo. After the rollback:

- the vendor rule `NOPASSWD:ALL` returns at the next boot;
- `/etc/ssh/sshd_config.d/00-00-one-golden.conf` stays as it is. On a VM from step 5, restore
  `/root/ssh-before`, or remove this file, then run `sshd -t && systemctl reload sshd`;
- before you close your session, make sure that your user is in a group allowed by
  `sshd -T | grep allowgroups`.

**An interrupted `--apply`** that could not set the SSH policy restores the sshd files itself. Deleted
users and logs can be restored only from the snapshot.

## 7. Tests

```bash
git clone https://github.com/gohostkz/one-golden.git && cd one-golden
bash test.sh        # TOTAL: PASS=314 FAIL=0 (as root: PASS=309, 2 SKIPs)
shellcheck prepare-golden-image.sh test.sh one-context/install-patch.sh one-context/loc-23-one-golden-access
```
