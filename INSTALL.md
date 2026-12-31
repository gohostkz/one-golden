# Install and run (version 1.8.0)

Requirements, parameters and context variables: [README.md](README.md).

## 1. Prepare the image

Take a snapshot of the VM, open its console and check that root can log in there. Then, as root in `/root`:

```bash
cd /root
curl -fLO https://github.com/gohostkz/one-golden/releases/download/v1.8.0/one-golden-1.8.0.tar.gz
curl -fLO https://github.com/gohostkz/one-golden/releases/download/v1.8.0/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
tar xf one-golden-1.8.0.tar.gz
rm SHA256SUMS

bash /root/one-golden-1.8.0/prepare-golden-image.sh            # dry-run, changes nothing
```

Check the list of users to be removed and the `WARN` lines. Then start the cleanup:

```bash
# root on the console
bash /root/one-golden-1.8.0/prepare-golden-image.sh --apply

# a user with sudo over SSH
sudo systemd-run --collect --unit=one-golden -p StandardOutput=truncate:/run/one-golden.log \
  -p StandardError=inherit /bin/bash /root/one-golden-1.8.0/prepare-golden-image.sh --apply
```

All sessions close without a message, and the VM powers off. If it is still on after two minutes, log in as
root on the console, read `/run/one-golden-final.log` (and `/run/one-golden.log`), fix the cause and run again.

**Do not boot the VM again before you save the disk.**

## 2. Save and check

1. In OpenNebula, save the OS disk of the powered-off VM: **Storage**, **Save As**, non-persistent.
2. Attach the image to the VM template, enable the network context and set:

   ```text
   USERNAME         = "admin1"
   SSH_PUBLIC_KEY   = "ssh-ed25519 AAAA..."
   CRYPTED_PASSWORD = "..."
   ```

3. Deploy one VM and check: the user logs in with the key, `sudo` asks for the password, root is refused.

   ```bash
   sudo journalctl -b -t one-contextd | grep one-golden     # no line with ERROR
   ```

## 3. Update an image

Deploy a VM from the image, log in as the context user, and repeat steps 1 and 2. Keep the old image until
the new one is checked.

## 4. Add only the access rules to a VM in use

Nothing is cleaned. **Before you start**, make sure that the context has `USERNAME`, `SSH_PUBLIC_KEY` and a
password, and that the console works: root loses SSH access. As root, with the archive unpacked in `/root`:

```bash
bash /root/one-golden-1.8.0/one-context/install-patch.sh install
/usr/local/sbin/one-golden-patch backup /etc/ssh/sshd_config /etc/ssh/sshd_config.d
grep -rniE '^[^#]*(AllowGroups|AllowUsers|PermitRootLogin|PasswordAuthentication|KbdInteractive|ChallengeResponse|PubkeyAuthentication|AuthenticationMethods|Match)' /etc/ssh/sshd_config*
```

1. Comment out the lines found in files other than `00-00-one-golden.conf`, then run `sshd -t`.
2. For every other user who needs SSH: `usermod -aG sshusers <user>`.
3. Keep this session open, reboot or change the context, and check as in step 2.

## 5. Rollback

- **Image:** use the previous image.
- **Access rules on a VM:** `sudo /usr/local/sbin/one-golden-patch rollback`. After step 4 run it twice: the
  first run restores the sshd files, the second removes the extension. Then run
  `sudo sshd -t && sudo systemctl reload sshd`. Sudo without a password returns at the next boot.

## 6. Tests

```bash
bash test.sh        # the last line must show FAIL=0
```
