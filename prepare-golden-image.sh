#!/bin/bash
# Golden image preparation for AlmaLinux 10. Version 1.4.2.
#
# Without arguments: dry-run, prints what would be done, changes nothing.
# Apply cleanup:     bash /root/run/prepare-golden-image.sh --apply
# Help:              bash /root/run/prepare-golden-image.sh --help
#
# Removed: /root/.ssh/authorized_keys (REMOVE_ROOT_AUTHORIZED_KEYS=1).
# Kept:    SSH host keys (/etc/ssh/ssh_host_*), so clones get their own keys
#          only if one-context regenerates them. Not changed: PermitRootLogin,
#          PasswordAuthentication, one-context, the CONTEXT ISO, the hostname.
#
# Order: journal and daemons -> logs -> temp files -> artifacts ->
# network/entropy traces -> machine-id -> root shell history (last).
# Exit code with --apply: 0 if no errors, 1 if any command failed.
# After a successful cleanup the script removes itself and /root/run (REMOVE_SELF=1).
# A copy of this script is kept on the development host.

set -u
set -o pipefail

# Settings (1 = do it, 0 = skip)
REMOVE_CIS_AUDIT=1      # remove /root/cis-audit (OpenSCAP reports and scripts)
CLEAN_NM_PROFILE=1      # remove the enp3s0 NetworkManager profile (static host IP)
CLEAN_AIDE_DB=1         # remove the AIDE database (reinitialise on clones)
REMOVE_SELF=1           # after a successful cleanup remove this script and /root/run
REMOVE_ROOT_AUTHORIZED_KEYS=1  # remove /root/.ssh/authorized_keys
POWEROFF=1              # power off after a clean, verified run (--no-poweroff sets 0)

APPLY=0
for arg in "$@"; do
    case "$arg" in
        --apply)        APPLY=1 ;;
        --no-poweroff)  POWEROFF=0 ;;
        -h|--help)  sed -n '2,/^$/p' "$0"; exit 0 ;;
        *)          echo "Unknown argument: $arg (expected --apply or --help)" >&2
                    exit 2 ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    echo "Must run as root" >&2
    exit 1
fi

FAILED=0
VERIFY_FAILED=0

step() { echo; echo "== $*"; }

# act: in dry-run prints the command; with --apply runs it and counts failures.
act() {
    if [ "$APPLY" -eq 1 ]; then
        echo "+ $1"
        if ! bash -c "$1"; then
            echo "  ! ERROR: $1"
            FAILED=$((FAILED + 1))
        fi
    else
        echo "  [dry-run] $1"
    fi
}

# skip_if: runs the action only if the component is present. A missing component
# is skipped (not an error). A real failure of a command that should work counts as an error.
skip_if() {  # $1 = presence check, $2 = description, $3 = command
    if bash -c "$1" >/dev/null 2>&1; then
        act "$3"
    else
        echo "  - skipped (not present): $2"
    fi
}

echo "Mode: $([ "$APPLY" -eq 1 ] && echo APPLY || echo DRY-RUN) (version 1.4.2)"

# ---------------------------------------------------------------
step "0. Sessions and keys (read-only, keys are not touched)"
if command -v who >/dev/null 2>&1; then who; else echo "  - who not available, skipped"; fi
echo "  authorized_keys: $(wc -l < /root/.ssh/authorized_keys 2>/dev/null || echo none) lines (removed in step 6 if enabled)"
echo "  ssh host keys: $(ls /etc/ssh/ssh_host_* 2>/dev/null | wc -l) files (kept)"

# ---------------------------------------------------------------
step "1. journald: rotate and drop archives"
skip_if 'command -v journalctl' 'journalctl' 'journalctl --rotate'
skip_if 'command -v journalctl' 'journalctl' 'journalctl --vacuum-time=1s'

# ---------------------------------------------------------------
step "2. Stop daemons that keep log files open"
skip_if 'command -v auditctl' 'auditd (auditctl)' 'auditctl -e 0'
skip_if 'systemctl cat rsyslog.service' 'rsyslog' 'systemctl stop rsyslog'
skip_if 'systemctl cat systemd-journald.service' 'systemd-journald' 'systemctl stop systemd-journald.service systemd-journald.socket systemd-journald-dev-log.socket systemd-journald-audit.socket'

# ---------------------------------------------------------------
step "3. Journal directories (after journald is stopped)"
act 'rm -rf /var/log/journal/*'
act 'rm -rf /run/log/journal/*'

# ---------------------------------------------------------------
step "4. /var/log: archives removed, other files truncated"
# Dated (messages-20261226), numbered (.1) and compressed archives
act 'find /var/log -type f \( -name "*.gz" -o -name "*.xz" -o -name "*.bz2" -o -regex ".*\.[0-9]+$" -o -name "*-20[0-9][0-9][01][0-9][0-3][0-9]*" \) -delete'
act 'rm -rf /var/log/anaconda'
act 'find /var/log -type f -exec truncate -s 0 {} +'

# ---------------------------------------------------------------
step "5. Temporary files"
act 'rm -rf /tmp/oscap.* /var/tmp/oscap.*'
# X/ICE/font sockets and systemd-private directories are kept: running services need them
act 'for d in /tmp /var/tmp; do [ -d "$d" ] || continue; find "$d" -mindepth 1 -maxdepth 1 ! -name "systemd-private-*" ! -name ".*-unix" ! -name "lost+found" -exec rm -rf {} + || exit 1; done'

# ---------------------------------------------------------------
step "6. Installation and root session artifacts"
act 'rm -f /root/anaconda-ks.cfg /root/one-context-*.rpm'
act 'rm -f /root/.viminfo /root/.lesshst /root/.wget-hsts'
if [ "$REMOVE_ROOT_AUTHORIZED_KEYS" -eq 1 ]; then
    act 'rm -f /root/.ssh/authorized_keys'
fi
if [ "$REMOVE_CIS_AUDIT" -eq 1 ]; then
    act 'rm -rf /root/cis-audit'
fi
act 'for d in /root /home; do [ -d "$d" ] || continue; find "$d" -maxdepth 2 \( -name ".bash_history" -o -name ".python_history" -o -name ".mysql_history" -o -name ".psql_history" -o -name ".viminfo" -o -name ".lesshst" \) -exec rm -f {} + || exit 1; done'

# ---------------------------------------------------------------
step "7. Password backup and dnf history (rpmdb is kept)"
act 'rm -f /etc/shadow-'
act 'rm -f /var/lib/dnf/history.sqlite /var/lib/dnf/history.sqlite-shm /var/lib/dnf/history.sqlite-wal'

# ---------------------------------------------------------------
step "8. Network, entropy and cache traces"
act 'rm -f /var/lib/systemd/random-seed'
act 'rm -f /var/lib/NetworkManager/seen-bssids /var/lib/NetworkManager/timestamps'
if [ "$CLEAN_NM_PROFILE" -eq 1 ]; then
    act 'rm -f /etc/NetworkManager/system-connections/enp3s0.nmconnection'
fi
skip_if 'command -v dnf' 'dnf' 'dnf clean all'
if [ "$CLEAN_AIDE_DB" -eq 1 ]; then
    act 'rm -f /var/lib/aide/aide.db.gz /var/lib/aide/aide.db.new.gz'
fi

# ---------------------------------------------------------------
step "9. Machine ID (systemd creates a new one on first boot)"
act ': > /etc/machine-id'
act 'rm -f /var/lib/dbus/machine-id'

# ---------------------------------------------------------------
step "10. Last: current root shell history"
act ': > /root/.bash_history'
echo "  Before exiting run: history -c"

# ---------------------------------------------------------------
step "11. Verification: every item is checked after cleanup"
# verify: in dry-run only lists the check; with --apply runs it and counts mismatches.
verify() {  # $1 = description, $2 = test expression
    if [ "$APPLY" -eq 0 ]; then
        echo "  [dry-run] check: $1"
    elif bash -c "$2" >/dev/null 2>&1; then
        echo "  PASS  $1"
    else
        echo "  FAIL  $1"
        VERIFY_FAILED=$((VERIFY_FAILED + 1))
    fi
}

verify "root shell history is empty"        '[ -f /root/.bash_history ] && [ ! -s /root/.bash_history ]'
verify "machine-id is empty"                '[ ! -s /etc/machine-id ]'
verify "D-Bus machine-id is absent"         '[ ! -e /var/lib/dbus/machine-id ]'
verify "journal directories are empty"      '[ -z "$(ls -A /var/log/journal 2>/dev/null)" ] && [ -z "$(ls -A /run/log/journal 2>/dev/null)" ]'
verify "wtmp, btmp, lastlog are empty"      '[ ! -s /var/log/wtmp ] && [ ! -s /var/log/btmp ] && [ ! -s /var/log/lastlog ]'
verify "messages, secure are empty"         '[ ! -s /var/log/messages ] && [ ! -s /var/log/secure ]'
verify "audit.log is empty"                 '[ ! -s /var/log/audit/audit.log ]'
verify "/etc/shadow- is absent"             '[ ! -e /etc/shadow- ]'
verify "dnf history database is absent"     '! ls /var/lib/dnf/history.sqlite* >/dev/null 2>&1'
verify "random-seed is absent"              '[ ! -e /var/lib/systemd/random-seed ]'
verify "temporary oscap files are absent"   '! ls -d /tmp/oscap.* /var/tmp/oscap.* >/dev/null 2>&1'
verify "SSH host keys are present (kept)"   'ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1'
verify "rotated and dated log archives are absent" '! find /var/log -type f \( -name "*.gz" -o -name "*.xz" -o -name "*.bz2" -o -regex ".*\.[0-9]+$" -o -name "*-20[0-9][0-9][01][0-9][0-3][0-9]*" \) 2>/dev/null | grep -q .'
verify "/var/log/anaconda is absent"        '[ ! -e /var/log/anaconda ]'
verify "install artifacts are absent"       '[ ! -e /root/anaconda-ks.cfg ] && ! ls /root/one-context-*.rpm >/dev/null 2>&1'
verify "root editor and pager traces absent" '[ ! -e /root/.viminfo ] && [ ! -e /root/.lesshst ] && [ ! -e /root/.wget-hsts ]'
verify "no non-empty shell or tool history in /root or /home" '! find /root /home -maxdepth 2 \( -name ".bash_history" -o -name ".python_history" -o -name ".mysql_history" -o -name ".psql_history" -o -name ".viminfo" -o -name ".lesshst" \) ! -empty 2>/dev/null | grep -q .'
verify "NetworkManager seen-bssids and timestamps absent" '[ ! -e /var/lib/NetworkManager/seen-bssids ] && [ ! -e /var/lib/NetworkManager/timestamps ]'
if [ "$REMOVE_ROOT_AUTHORIZED_KEYS" -eq 1 ]; then
    verify "root authorized_keys is absent" '[ ! -e /root/.ssh/authorized_keys ]'
fi
if [ "$CLEAN_NM_PROFILE" -eq 1 ]; then
    verify "NetworkManager static profile is absent" '[ ! -e /etc/NetworkManager/system-connections/enp3s0.nmconnection ]'
fi
if [ "$CLEAN_AIDE_DB" -eq 1 ]; then
    verify "AIDE database is absent"        '[ ! -e /var/lib/aide/aide.db.gz ] && [ ! -e /var/lib/aide/aide.db.new.gz ]'
fi
if [ "$REMOVE_CIS_AUDIT" -eq 1 ]; then
    verify "/root/cis-audit is absent"      '[ ! -e /root/cis-audit ]'
fi

if [ "$REMOVE_SELF" -eq 1 ]; then
    step "12. Self-removal: this script and /root/run"
    if [ "$APPLY" -eq 0 ]; then
        act 'rm -rf /root/run'
    elif [ "$FAILED" -eq 0 ] && [ "$VERIFY_FAILED" -eq 0 ]; then
        act 'rm -rf /root/run'
    else
        echo "  Errors or verification FAILs: script NOT removed, fix and run again"
    fi
fi

echo
echo "Kept (decisions):"
echo "  - /etc/ssh/ssh_host_* (SSH host keys)"
echo "  - PermitRootLogin, PasswordAuthentication (sshd)"
echo "  - one-context and the CONTEXT ISO, hostname"
echo

if [ "$APPLY" -eq 1 ]; then
    if [ "$FAILED" -gt 0 ] || [ "$VERIFY_FAILED" -gt 0 ]; then
        echo "Finished with $FAILED error(s) and $VERIFY_FAILED verification FAIL(s). Check the output above."
        exit 1
    fi
    echo "Done, no errors and all checks passed."
else
    echo "This was a dry-run, nothing was changed. To clean up: bash /root/run/prepare-golden-image.sh --apply"
fi

# Power off, then clear history as the very last action. Only after a clean, verified --apply run.
# history -c affects only this child shell; the real guard is 'unset HISTFILE' in the
# operator's session (see INSTALL.md).
if [ "$APPLY" -eq 1 ] && [ "$FAILED" -eq 0 ] && [ "$VERIFY_FAILED" -eq 0 ]; then
    if [ "$POWEROFF" -eq 1 ]; then
        step "13. Power off"
        act 'poweroff'
        act 'history -c'
    else
        echo "Power off skipped (--no-poweroff). Power off the VM manually before imaging."
    fi
elif [ "$APPLY" -eq 0 ] && [ "$POWEROFF" -eq 1 ]; then
    echo "  [dry-run] a successful --apply would run: poweroff; history -c (use --no-poweroff to skip)"
fi
# A failed poweroff (or history clear) is an error, not a success.
if [ "$FAILED" -gt 0 ] || [ "$VERIFY_FAILED" -gt 0 ]; then
    echo "Finished with $FAILED error(s) and $VERIFY_FAILED verification FAIL(s)."
    echo "If power off failed: the cleanup is done, power off the VM manually. Do not boot it again."
    exit 1
fi
exit 0
