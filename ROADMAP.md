# Roadmap

Ideas in order of use, without dates. Done work is in [CHANGELOG.md](CHANGELOG.md).

## Next

- Check an image build and the first boot inside OpenNebula itself; so far it was checked in QEMU.
- Remove the access of the previous context user when `USERNAME` changes. Today that user stays in
  `sshusers` with the old key.
- Run `test.sh` and shellcheck in GitHub Actions.

## Later

- Warn if `/` is not the last partition, because one-context then cannot grow it.
- Check images with LVM and IPv6-only networks.
- Offer the sudo and SSH variables to the one-apps project.

## Will not be done

- GRUB password: agreed exception for these images.
- Root login over SSH in any form.
- Locking the root password by default: root needs it on the console.
- Disabling CIS rules or changing scan results.
