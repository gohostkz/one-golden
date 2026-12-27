#!/bin/bash
# Tests for prepare-golden-image.sh on a fake filesystem.
# Script paths are rewritten to the fixture and systemctl/journalctl/auditctl/dnf/who
# are replaced by stubs. Nothing touches the real host.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/prepare-golden-image.sh"
W="$(mktemp -d "$HERE/work.XXXX")"
FX="$W/fx"
BIN="$W/bin"
LOG="$W/stublog"
RUNSCRIPT="$FX/root/run/prepare-golden-image.sh"  # run from inside /root/run, like on the VM
PASS=0
FAIL=0

ok()    { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad()   { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1 :: $2"; fi; }

build_fixture() {
    rm -rf "$FX" "$BIN" "$LOG"
    mkdir -p "$FX"/var/log/{audit,anaconda,journal/oldid} "$FX"/var/tmp/oscap.x \
             "$FX"/var/lib/{systemd,aide,dbus,NetworkManager} "$FX"/var/cache/dnf \
             "$FX"/tmp/{systemd-private-x,.X11-unix,lost+found} \
             "$FX"/run/log/journal/oldid \
             "$FX"/root/{.ssh,cis-audit,run} "$FX"/home/u \
             "$FX"/etc/{ssh,NetworkManager/system-connections}
    echo "w" > "$FX"/var/log/wtmp
    echo "b" > "$FX"/var/log/btmp
    echo "m" > "$FX"/var/log/messages
    echo "m-old" > "$FX"/var/log/messages-20261226
    echo "s" > "$FX"/var/log/secure
    echo "rot" > "$FX"/var/log/logrotate.1.gz
    echo "w1" > "$FX"/var/log/wtmp.1
    echo "a" > "$FX"/var/log/audit/audit.log
    echo "an" > "$FX"/var/log/anaconda/x.log
    echo "j" > "$FX"/var/log/journal/oldid/system.journal
    echo "x" > "$FX"/var/tmp/oscap.x/f
    echo "y" > "$FX"/tmp/oscap.y
    echo "u" > "$FX"/tmp/user-file
    echo "keep-socket" > "$FX"/tmp/.X11-unix/X0
    echo "sd" > "$FX"/tmp/systemd-private-x/f
    printf 'ssh-ed25519 AAAAkeyone\nssh-rsa AAAAkeytwo\n' > "$FX"/root/.ssh/authorized_keys
    echo "hk" > "$FX"/etc/ssh/ssh_host_ed25519_key
    echo "hkp" > "$FX"/etc/ssh/ssh_host_ed25519_key.pub
    echo "hist" > "$FX"/root/.bash_history
    echo "hist-u" > "$FX"/home/u/.bash_history
    echo "vi" > "$FX"/root/.viminfo
    echo "ks" > "$FX"/root/anaconda-ks.cfg
    echo "rpm" > "$FX"/root/one-context-6.6.1-1.el9.noarch.rpm
    echo "audit" > "$FX"/root/cis-audit/after.xml
    echo "script" > "$FX"/root/run/prepare-golden-image.sh
    echo "profile" > "$FX"/root/.bash_profile
    echo "seed" > "$FX"/var/lib/systemd/random-seed
    echo "aide" > "$FX"/var/lib/aide/aide.db.gz
    echo "aide-new" > "$FX"/var/lib/aide/aide.db.new.gz
    echo "bssid" > "$FX"/var/lib/NetworkManager/seen-bssids
    echo "mid-dbus" > "$FX"/var/lib/dbus/machine-id
    echo "nm" > "$FX"/etc/NetworkManager/system-connections/enp3s0.nmconnection
    echo "0123456789abcdef0123456789abcdef" > "$FX"/etc/machine-id
    echo "cache" > "$FX"/var/cache/dnf/x
    echo "pw-backup" > "$FX"/etc/shadow-
    echo "pw-live" > "$FX"/etc/shadow
    mkdir -p "$FX"/var/lib/dnf
    echo "dnfdb" > "$FX"/var/lib/dnf/history.sqlite
    echo "dnfshm" > "$FX"/var/lib/dnf/history.sqlite-shm
    echo "dnfwal" > "$FX"/var/lib/dnf/history.sqlite-wal
    echo "rpmdb" > "$FX"/var/lib/dnf/rpmdb-marker

    mkdir -p "$BIN"
    for cmd in systemctl journalctl auditctl dnf who poweroff; do
        cat > "$BIN/$cmd" <<STUB
#!/bin/bash
echo "$cmd \$*" >> "$LOG"
if [ "\${STUB_FAIL:-}" = "$cmd" ] && [ "\$1" != cat ]; then exit 1; fi
exit 0
STUB
        chmod +x "$BIN/$cmd"
    done
    : > "$LOG"
}

# Rewrites absolute paths in the script to the fixture and bypasses the root check.
make_script() {
    mkdir -p "$(dirname "$RUNSCRIPT")"
    sed -e 's#if \[ "$(id -u)" -ne 0 \]#if false#' \
        -e 's#\(^\|[^A-Za-z0-9_./$-]\)/\(var\|root\|etc\|tmp\|home\|run\|boot\)\b#\1'"$FX"'/\2#g' \
        "$SRC" > "$RUNSCRIPT.tmp"
    mv "$RUNSCRIPT.tmp" "$RUNSCRIPT"
    chmod 700 "$RUNSCRIPT"
}

run_script() {  # $@ = script arguments
    PATH="$BIN:$PATH" bash "$RUNSCRIPT" "$@"
}

snapshot() { (cd "$FX" && find . -exec stat -c '%n %s %F' {} + | sort; find . -type f -exec md5sum {} + | sort); }

echo "== Fixture and dry-run"
build_fixture
make_script
# shellcheck disable=SC2034
before="$(snapshot)"
out="$(run_script 2>&1)"; rc=$?
# shellcheck disable=SC2034
after="$(snapshot)"
check "dry-run: exit code 0" "[ $rc -eq 0 ]"
check "dry-run: nothing changed" "[ \"\$before\" = \"\$after\" ]"
check "dry-run: prints [dry-run]" "echo \"\$out\" | grep -q '\[dry-run\]'"
check "dry-run: only who and existence checks (systemctl cat) ran" "! grep -v -E '^(who |systemctl cat )' '$LOG' | grep -q ."
check "dry-run: SSH host keys never in a destructive action" "! echo \"\$out\" | grep '\[dry-run\]' | grep 'ssh_host' | grep -qE 'rm |truncate|: >'"

echo "== Arguments"
: > "$LOG"
out="$(run_script --aply 2>&1)"; rc=$?
check "unknown argument: exit code 2" "[ $rc -eq 2 ]"
check "unknown argument: nothing executed" "[ ! -s '$LOG' ]"
out="$(run_script --help 2>&1)"; rc=$?
check "--help: exit code 0 and help text" "[ $rc -eq 0 ] && echo \"\$out\" | grep -q 'Golden image preparation'"

echo "== --apply on fixture"
build_fixture
make_script
out="$(run_script --apply 2>&1)"; rc=$?
echo "$out" | sed 's/^/    | /' | head -60
check "apply: exit code 0" "[ $rc -eq 0 ]"
check "apply: dated archive messages-20261226 removed" "[ ! -e '$FX/var/log/messages-20261226' ]"
check "apply: logrotate.1.gz removed" "[ ! -e '$FX/var/log/logrotate.1.gz' ]"
check "apply: wtmp.1 removed" "[ ! -e '$FX/var/log/wtmp.1' ]"
check "apply: /var/log/anaconda removed" "[ ! -e '$FX/var/log/anaconda' ]"
check "apply: journal directories removed" "[ ! -e '$FX/var/log/journal/oldid' ] && [ ! -e '$FX/run/log/journal/oldid' ]"
check "apply: wtmp truncated" "[ ! -s '$FX/var/log/wtmp' ]"
check "apply: btmp truncated" "[ ! -s '$FX/var/log/btmp' ]"
check "apply: audit.log truncated" "[ ! -s '$FX/var/log/audit/audit.log' ]"
check "apply: /var/tmp/oscap removed" "[ ! -e '$FX/var/tmp/oscap.x' ]"
check "apply: /tmp/oscap removed" "[ ! -e '$FX/tmp/oscap.y' ]"
check "apply: stray file in /tmp removed" "[ ! -e '$FX/tmp/user-file' ]"
check "apply: .X11-unix socket kept" "[ -e '$FX/tmp/.X11-unix/X0' ]"
check "apply: systemd-private kept" "[ -e '$FX/tmp/systemd-private-x/f' ]"
check "apply: lost+found kept" "[ -d '$FX/tmp/lost+found' ]"
check "apply: anaconda-ks removed" "[ ! -e '$FX/root/anaconda-ks.cfg' ]"
check "apply: one-context rpm removed" "[ ! -e '$FX/root/one-context-6.6.1-1.el9.noarch.rpm' ]"
check "apply: viminfo removed" "[ ! -e '$FX/root/.viminfo' ]"
check "apply: cis-audit removed" "[ ! -e '$FX/root/cis-audit' ]"
check "apply: user u history removed" "[ ! -e '$FX/home/u/.bash_history' ]"
check "apply: random-seed removed" "[ ! -e '$FX/var/lib/systemd/random-seed' ]"
check "apply: NM profile removed" "[ ! -e '$FX/etc/NetworkManager/system-connections/enp3s0.nmconnection' ]"
check "apply: seen-bssids removed" "[ ! -e '$FX/var/lib/NetworkManager/seen-bssids' ]"
check "apply: AIDE database removed" "[ ! -e '$FX/var/lib/aide/aide.db.gz' ] && [ ! -e '$FX/var/lib/aide/aide.db.new.gz' ]"
check "apply: dbus machine-id removed" "[ ! -e '$FX/var/lib/dbus/machine-id' ]"
check "apply: /etc/shadow- removed" "[ ! -e '$FX/etc/shadow-' ]"
check "apply: /etc/shadow kept" "[ -s '$FX/etc/shadow' ]"
check "apply: dnf history database removed (db, shm, wal)" "[ ! -e '$FX/var/lib/dnf/history.sqlite' ] && [ ! -e '$FX/var/lib/dnf/history.sqlite-shm' ] && [ ! -e '$FX/var/lib/dnf/history.sqlite-wal' ]"
check "apply: rpmdb-marker kept" "[ -s '$FX/var/lib/dnf/rpmdb-marker' ]"
check "apply: machine-id emptied" "[ ! -s '$FX/etc/machine-id' ]"
check "apply: root history emptied" "[ -f '$FX/root/.bash_history' ] && [ ! -s '$FX/root/.bash_history' ]"
check "apply: root authorized_keys removed (REMOVE_ROOT_AUTHORIZED_KEYS=1)" "[ ! -e '$FX/root/.ssh/authorized_keys' ]"
check "apply: KEYS: ssh_host_ed25519_key kept" "[ -s '$FX/etc/ssh/ssh_host_ed25519_key' ]"
check "apply: KEYS: ssh_host_ed25519_key.pub kept" "[ -s '$FX/etc/ssh/ssh_host_ed25519_key.pub' ]"
check "apply: .bash_profile untouched" "grep -q profile '$FX/root/.bash_profile'"
check "apply: exit code 0 after self-removal (bash survives deleting its own file)" "[ $rc -eq 0 ]"
check "apply: /root/run removed after success (self-removal)" "[ ! -e '$FX/root/run' ]"
check "apply: journald, rsyslog stopped and audit disabled" "grep -q 'systemctl stop rsyslog' '$LOG' && grep -q 'systemctl stop systemd-journald.service' '$LOG' && grep -q 'auditctl -e 0' '$LOG'"
check "apply: no command touches ssh_host" "! grep -q 'ssh_host' '$LOG'"

echo "== Repeat apply (idempotence; script is copied back, as an operator would)"
make_script
out="$(run_script --apply 2>&1)"; rc=$?
check "repeat apply: exit code 0" "[ $rc -eq 0 ]"
check "repeat apply: SSH host keys still present" "[ -s '$FX/etc/ssh/ssh_host_ed25519_key' ]"

echo "== Failing command gives exit code 1"
build_fixture
make_script
out="$(STUB_FAIL=systemctl run_script --apply 2>&1)"; rc=$?
check "systemctl failure: exit code 1" "[ $rc -eq 1 ]"
check "systemctl failure: error message" "echo \"\$out\" | grep -q 'ERROR'"
check "systemctl failure: /root/run NOT removed (can be re-run)" "[ -d '$FX/root/run' ]"

echo "== No auditctl, dnf and rsyslog unit: skipped, not errors"
build_fixture
make_script
MBIN="$W/minbin"
rm -rf "$MBIN"; mkdir -p "$MBIN"
for cmd in journalctl who poweroff; do printf '#!/bin/bash\necho "%s $*" >> "%s"\nexit 0\n' "$cmd" "$LOG" > "$MBIN/$cmd"; chmod +x "$MBIN/$cmd"; done
printf '#!/bin/bash\necho "systemctl $*" >> "%s"\nif [ "$1" = cat ] && [ "$2" = rsyslog.service ]; then exit 1; fi\nexit 0\n' "$LOG" > "$MBIN/systemctl"; chmod +x "$MBIN/systemctl"
: > "$LOG"
out="$(PATH="$MBIN:/usr/bin:/bin" bash "$RUNSCRIPT" --apply 2>&1)"; rc=$?
check "missing components: exit code 0" "[ $rc -eq 0 ]"
check "missing components: auditd skipped with message" "echo \"\$out\" | grep -q 'skipped (not present): auditd'"
check "missing components: rsyslog skipped with message" "echo \"\$out\" | grep -q 'skipped (not present): rsyslog'"
check "missing components: no errors reported" "! echo \"\$out\" | grep -q 'ERROR'"
check "missing components: cleanup still done (machine-id emptied)" "[ ! -s '$FX/etc/machine-id' ]"
check "missing components: script self-removed" "[ ! -e '$FX/root/run' ]"

echo "== Verification step"
build_fixture
make_script
out="$(run_script --apply 2>&1)"; rc=$?
check "verification: no FAIL lines on clean run" "! echo \"\$out\" | grep -q '  FAIL  '"
check "verification: prints PASS lines" "echo \"\$out\" | grep -q '  PASS  shadow-\\|  PASS  .*shadow'"
check "verification: clean run exit 0" "[ $rc -eq 0 ]"

echo "== Verification catches a file recreated during the run"
build_fixture
make_script
# dnf stub recreates /etc/shadow- after cleanup started, as one-context does on boot
cat > "$BIN/dnf" <<STUB
#!/bin/bash
echo "dnf \$*" >> "$LOG"
echo "pw" > "$FX/etc/shadow-"
exit 0
STUB
chmod +x "$BIN/dnf"
out="$(run_script --apply 2>&1)"; rc=$?
check "recreated shadow-: exit code 1" "[ $rc -eq 1 ]"
check "recreated shadow-: FAIL reported for shadow-" "echo \"\$out\" | grep -q '  FAIL  .*shadow- is absent'"
check "recreated shadow-: script kept in /root/run" "[ -d '$FX/root/run' ]"
check "recreated shadow-: reported as verification failure" "echo \"\$out\" | grep -q 'verification FAIL'"

echo "== Power off"
build_fixture
make_script
: > "$LOG"
out="$(run_script --apply 2>&1)"; rc=$?
check "poweroff: default --apply powers off after success" "grep -q '^poweroff' '$LOG'"
check "poweroff: exit code 0 on success" "[ $rc -eq 0 ]"
build_fixture
make_script
: > "$LOG"
out="$(run_script --apply --no-poweroff 2>&1)"; rc=$?
check "poweroff: --no-poweroff does not power off" "! grep -q '^poweroff' '$LOG'"
check "poweroff: --no-poweroff still exits 0 and prints skip note" "[ $rc -eq 0 ] && echo \"\$out\" | grep -q 'Power off skipped'"
build_fixture
make_script
: > "$LOG"
out="$(STUB_FAIL=systemctl run_script --apply 2>&1)"; rc=$?
check "poweroff: not run after a failed step" "! grep -q '^poweroff' '$LOG'"
build_fixture
make_script
: > "$LOG"
out="$(run_script 2>&1)"
check "poweroff: dry-run never powers off" "! grep -q '^poweroff' '$LOG'"
check "poweroff: dry-run mentions the planned poweroff" "echo \"\$out\" | grep -q 'would run: poweroff; history -c'"

echo "== Failing poweroff is an error"
build_fixture
make_script
printf '#!/bin/bash\necho "poweroff $*" >> "%s"\nexit 1\n' "$LOG" > "$BIN/poweroff"; chmod +x "$BIN/poweroff"
: > "$LOG"
out="$(run_script --apply 2>&1)"; rc=$?
check "failing poweroff: exit code 1" "[ $rc -eq 1 ]"
check "failing poweroff: error reported" "echo \"\$out\" | grep -q 'ERROR: poweroff'"
check "failing poweroff: cleanup verified, script already removed (power off manually)" "[ ! -e '$FX/root/run' ]"

echo
echo "TOTAL: PASS=$PASS FAIL=$FAIL"
rm -rf "$W"
[ "$FAIL" -eq 0 ]
