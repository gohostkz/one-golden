# Install and run

Run the cleanup only on the VM that will become the golden image. Details of
what gets removed are in the [README](README.md).

## 1. Test (optional, on your workstation)

```bash
git clone git@github.com:gohostkz/one-golden.git && cd one-golden
bash test.sh                # expects TOTAL: PASS=75 FAIL=0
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

## 4. Clean up and power off

Run in an interactive root session. Disable history saving first, so bash does
not write the old history back on exit:

```bash
unset HISTFILE
bash /root/run/prepare-golden-image.sh --apply
echo $?      # never reached when the VM powers off (see below)
```

After a clean, verified run the script removes itself, powers the VM off, and
clears the history last. Exit codes: `0` = clean and verified, `1` = errors or FAIL
lines (the VM stays on, the script stays in `/root/run`).

To check the result by hand before power-off, add `--no-poweroff`, check, then run `poweroff`:

```bash
bash /root/run/prepare-golden-image.sh --apply --no-poweroff
test ! -s /etc/machine-id && echo "machine-id empty"
poweroff
```

Logging out still writes login records (`wtmp`, `lastlog`, `secure`, audit)
after the cleanup. To remove them too, clean the disk offline from another VM
or a rescue image.

Do not boot the VM again before imaging. Booting regenerates the machine ID and
writes new logs.
