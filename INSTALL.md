# Install and run

Run the cleanup only on the VM that will become the golden image. Details of
what gets removed are in the [README](README.md).

## 1. Test (optional, on your workstation)

```bash
git clone git@github.com:gohostkz/one-golden.git && cd one-golden
bash test.sh                # expects TOTAL: PASS=65 FAIL=0
shellcheck prepare-golden-image.sh test.sh
```

## 2. Install on the VM

```bash
scp prepare-golden-image.sh root@<vm>:/tmp/
ssh root@<vm>
mkdir -p /root/run
install -m 700 /tmp/prepare-golden-image.sh /root/run/
rm -f /tmp/prepare-golden-image.sh
```

## 3. Check the plan

```bash
bash /root/run/prepare-golden-image.sh      # dry-run, changes nothing
```

Review the settings at the top of the script if you want to change them.

## 4. Clean up

Disable history saving first, so bash does not write the old history back on exit:

```bash
unset HISTFILE
bash /root/run/prepare-golden-image.sh --apply
echo $?      # 0 = clean and verified, 1 = errors or FAIL lines, script kept for a re-run
```

Stay in this session for step 5: history is not written while `HISTFILE` is unset.

Logging out still writes login records (`wtmp`, `lastlog`, `secure`, audit)
after the cleanup. To remove them too, clean the disk offline from another VM
or a rescue image.

## 5. Check and shut down

```bash
test ! -e /root/run                          && echo "script removed"
test ! -s /etc/machine-id                    && echo "machine-id empty"
test ! -s /root/.bash_history                && echo "root history empty"
test ! -e /root/.ssh/authorized_keys         && echo "authorized_keys removed"
ls /etc/ssh/ssh_host_* >/dev/null            && echo "host keys kept"
poweroff
```

Do not boot the VM again before imaging. Booting regenerates the machine ID and
writes new logs.
