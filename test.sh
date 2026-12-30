#!/bin/bash
# Tests for prepare-golden-image.sh v1.5.0 on a fake AlmaLinux 10 + OpenNebula + CIS tree.
# The copy under test gets ROOT_PREFIX=<fixture> and no root check; nothing else is rewritten.
# PATH holds only stubs and a few basic tools, so no real system command can be reached.
# shellcheck disable=SC2016,SC2034  # check() takes single-quoted expressions and evals them
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/prepare-golden-image.sh"
W="$(mktemp -d "$HERE/work.XXXX")" || exit 1
trap 'rm -rf "$W"' EXIT
FX="$W/fx"
BIN="$W/bin"
SAFE="$W/safe"
STATE="$W/state"
LOG="$W/stublog"
RUNSCRIPT="$FX/root/run/prepare-golden-image.sh"
PASS=0
FAIL=0
out=""
rc=0
unset SUDO_USER

ok()    { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad()   { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1 :: $2"; fi; }
cmp_file() { [ "$(cat "$1")" = "$(cat "$FX/$2")" ]; }
has()   { grep -qF -- "$1" <<< "$out"; }
called() { grep -qE -- "$1" "$LOG"; }

mkdir -p "$SAFE"
for tool in bash sh awk sed grep find rm truncate install chmod mv mktemp dirname basename \
            date cat sleep tr wc readlink realpath id stat cp md5sum sort; do
    path="$(type -P "$tool")" || { echo "missing tool: $tool" >&2; exit 1; }
    ln -s "$path" "$SAFE/$tool"
done
REAL_INSTALL="$(type -P install)"

put() {  # $1 = path inside fixture, content on stdin
    mkdir -p "$(dirname "$FX/$1")"
    cat > "$FX/$1"
}

stub() {  # $1 = name, body on stdin
    {
        printf '#!/bin/bash\n'
        printf 'FX=%q\nSTATE=%q\nLOG=%q\n' "$FX" "$STATE" "$LOG"
        printf 'echo "%s $*" >> "$LOG"\n' "$1"
        cat
    } > "$BIN/$1"
    chmod +x "$BIN/$1"
}

build_stubs() {
    stub systemctl <<'S'
case "$1" in
    cat)
        case "$2" in
            one-context*) [ -z "${STUB_NO_ONECTX:-}" ] || exit 1 ;;
            rsyslog.service) [ -z "${STUB_NO_RSYSLOG:-}" ] || exit 1 ;;
            systemd-journald*) [ -z "${STUB_NO_JOURNALD:-}" ] || exit 1 ;;
        esac ;;
    is-enabled) echo "${STUB_SSHD_ENABLED:-enabled}" ;;
    is-active) [ ! -e "$STATE/journald_stopped" ] || exit 3 ;;
    stop)
        [ "${STUB_FAIL:-}" != systemctl ] || exit 1
        case " $* " in *" systemd-journald.service "*) : > "$STATE/journald_stopped" ;; esac ;;
esac
exit 0
S
    stub journalctl <<'S'
[ ! -e "$STATE/journald_stopped" ] || exit 1
exit 0
S
    stub auditctl <<'S'
mode="${STUB_AUDIT:-1}"
if [ "$1" = -s ]; then printf 'enabled %s\nfailure 1\n' "$mode"; exit 0; fi
[ "$mode" != 2 ] || exit 1
exit 0
S
    stub dnf <<'S'
mkdir -p "$FX/var/log"; echo "dnf ran" >> "$FX/var/log/dnf.log"
exit 0
S
    stub who <<'S'
[ ! -f "$STATE/who" ] || cat "$STATE/who"
S
    stub loginctl <<'S'
case "$1" in
    list-sessions) [ ! -f "$STATE/sessions" ] || cat "$STATE/sessions" ;;
    terminate-user) rm -f "$STATE/sessions" "$STATE/who" ;;
esac
exit 0
S
    # -u matches effective UID (procs_N), -U matches real UID (ruprocs_N)
    stub pgrep <<'S'
[ -z "${STUB_PGREP_RC:-}" ] || exit "$STUB_PGREP_RC"
f="$STATE/procs_$2"
[ "$1" != -U ] || f="$STATE/ruprocs_$2"
[ -f "$f" ] || exit 1
cat "$f"
S
    stub pkill <<'S'
f="$STATE/procs_$3"
[ "$2" != -U ] || f="$STATE/ruprocs_$3"
[ -f "$f" ] || exit 1
[ -n "${STUB_UNKILLABLE:-}" ] || rm -f "$f"
exit 0
S
    stub usermod <<'S'
exit 0
S
    stub visudo <<'S'
[ "${STUB_FAIL:-}" != visudo ] || exit 1
# visudo-full: only the check of the complete configuration fails (after a file was replaced)
[ "${STUB_FAIL:-}" != visudo-full ] || [ "$2" != "$FX/etc/sudoers" ] || exit 1
exit 0
S
    stub userdel <<'S'
remove=0
[ "$1" != -r ] || { remove=1; shift; }
[ "$1" != -- ] || shift
[ "${STUB_FAIL:-}" != userdel ] || exit 8
home="$(awk -F: -v u="$1" '$1 == u { print $6 }' "$FX/etc/passwd")"
[ -n "$home" ] || exit 6
for f in passwd shadow group gshadow subuid subgid; do cp "$FX/etc/$f" "$FX/etc/$f-"; done
for f in passwd shadow subuid subgid; do sed -i "/^$1:/d" "$FX/etc/$f"; done
[ "$remove" -eq 0 ] || rm -rf "$FX$home"
S
    stub groupdel <<'S'
[ "$1" != -- ] || shift
cp "$FX/etc/group" "$FX/etc/group-"
cp "$FX/etc/gshadow" "$FX/etc/gshadow-"
sed -i "/^$1:/d" "$FX/etc/group" "$FX/etc/gshadow"
S
    stub poweroff <<'S'
[ "${STUB_FAIL:-}" != poweroff ] || exit 1
exit 0
S
    # install runs at step 10, after logs and backups are cleaned: used to recreate traces
    stub install <<S
[ -z "\${STUB_RECREATE_SHADOW:-}" ] || echo pw > "\$FX/etc/shadow-"
[ -z "\${STUB_AUDIT_WRITE:-}" ] || echo record >> "\$FX/var/log/audit/audit.log"
exec $REAL_INSTALL "\$@"
S
}

build_fixture() {
    rm -rf "$FX" "$BIN" "$STATE" "$LOG"
    mkdir -p "$FX" "$BIN" "$STATE"
    : > "$LOG"

    put etc/os-release <<'E'
NAME="AlmaLinux"
PRETTY_NAME="AlmaLinux 10.0 (Purple Lion)"
ID="almalinux"
E
    put etc/passwd <<'E'
root:x:0:0:root:/root:/bin/bash
daemon:x:2:2:daemon:/sbin:/sbin/nologin
dbus:x:81:81:System Message Bus:/:/usr/sbin/nologin
sshd:x:74:74:Privilege-separated SSH:/usr/share/empty.sshd:/usr/sbin/nologin
postfix:x:89:89::/var/spool/postfix:/sbin/nologin
chrony:x:992:992::/var/lib/chrony:/sbin/nologin
alice:x:1000:1000::/home/alice:/bin/bash
bob:x:1001:1001::/home/bob:/bin/zsh
appsvc:x:1050:1050::/var/lib/appsvc:/sbin/nologin
nobody:x:65534:65534:Kernel Overflow User:/:/sbin/nologin
E
    put etc/shadow <<'E'
root:!!:19000:0:99999:7:::
daemon:*:19000:0:99999:7:::
dbus:!!:19000::::::
sshd:!!:19000::::::
postfix:!!:19000::::::
chrony:!!:19000::::::
alice:$6$hashalice:19000:0:99999:7:::
bob:$6$hashbob:19000:0:99999:7:::
appsvc:!!:19000::::::
nobody:*:19000:0:99999:7:::
E
    put etc/group <<'E'
root:x:0:
wheel:x:10:alice
alice:x:1000:
bob:x:1001:
appsvc:x:1050:
nobody:x:65534:
E
    put etc/gshadow <<'E'
root:::
wheel:::alice
alice:!::
bob:!::
appsvc:!::
E
    put etc/login.defs <<'E'
UID_MIN   1000
UID_MAX   60000
E
    local f
    for f in subuid subgid; do printf 'alice:524288:65536\nbob:589824:65536\n' | put "etc/$f"; done
    for f in passwd shadow group gshadow subuid subgid; do echo "old-$f" | put "etc/$f-"; done
    echo 'alice:1000:1:$6$old' | put etc/security/opasswd

    printf 'Include /etc/ssh/sshd_config.d/*.conf\nPasswordAuthentication no\n' | put etc/ssh/sshd_config
    printf 'PermitRootLogin prohibit-password\nPubkeyAuthentication yes\n' | put etc/ssh/sshd_config.d/50-opennebula.conf
    echo hk  | put etc/ssh/ssh_host_ed25519_key
    echo hkp | put etc/ssh/ssh_host_ed25519_key.pub
    echo hkc | put etc/ssh/ssh_host_ed25519_key-cert.pub
    echo '#!/bin/sh' | put etc/one-context.d/loc-10-network

    echo 'root ALL=(ALL) ALL' | put etc/sudoers
    echo 'alice ALL=(ALL) NOPASSWD:ALL' | put etc/sudoers.d/alice
    printf '%%wheel ALL=(ALL) ALL\nbob ALL=(ALL) NOPASSWD: /usr/bin/true\nalice2 ALL=(ALL) ALL\n' | put etc/sudoers.d/90-mixed

    echo 'ssh-ed25519 AAAAroot' | put root/.ssh/authorized_keys
    for f in id_ed25519 id_ed25519.pub known_hosts known_hosts.old config; do echo x | put "root/.ssh/$f"; done
    echo 'ssh-ed25519 AAAAalice' | put home/alice/.ssh/authorized_keys
    echo 'private' | put home/bob/.ssh/id_ed25519
    echo data | put home/alice/data
    echo data | put home/bob/data
    echo hist | put home/alice/.bash_history
    echo hist | put home/bob/.zsh_history
    echo '* * * * * true' | put var/spool/cron/alice
    echo mail | put var/spool/mail/alice
    echo ''   | put var/lib/systemd/linger/alice
    echo svc  | put var/lib/appsvc/data

    echo hist | put root/.bash_history
    echo profile | put root/.bash_profile
    for f in .viminfo .lesshst .wget-hsts anaconda-ks.cfg one-context-6.10.0-1.el10.noarch.rpm cis-audit/after.xml; do
        echo x | put "root/$f"
    done
    echo script | put root/run/prepare-golden-image.sh

    for f in wtmp btmp lastlog messages secure messages-20261226 logrotate.1.gz wtmp.1 \
             audit/audit.log anaconda/x.log journal/oldid/system.journal; do
        echo x | put "var/log/$f"
    done
    echo j | put run/log/journal/oldid/system.journal
    echo db | put var/lib/wtmpdb/wtmp.db
    echo db | put var/lib/lastlog/lastlog2.db
    echo db | put var/lib/rsyslog/imjournal.state
    for f in history.sqlite history.sqlite-shm history.sqlite-wal rpmdb-marker; do
        echo db | put "var/lib/dnf/$f"
    done
    echo db | put usr/lib/sysimage/libdnf5/transaction_history.sqlite
    for f in ens3 enp3s0; do echo nm | put "etc/NetworkManager/system-connections/$f.nmconnection"; done
    for f in secret_key internal-ens3.lease seen-bssids timestamps; do
        echo x | put "var/lib/NetworkManager/$f"
    done
    echo seed | put var/lib/systemd/random-seed
    echo cred | put var/lib/systemd/credential.secret
    echo aide | put var/lib/aide/aide.db.gz
    echo aide | put var/lib/aide/aide.db.new.gz
    echo 0123456789abcdef0123456789abcdef | put etc/machine-id
    echo mid | put var/lib/dbus/machine-id

    echo x | put var/tmp/oscap.x/f
    echo y | put tmp/oscap.y
    echo u | put tmp/user-file
    echo s | put tmp/.X11-unix/X0
    echo s | put tmp/systemd-private-x/f
    mkdir -p "$FX/tmp/lost+found"

    build_stubs
}

# Change only ROOT_PREFIX and the root check. Abort if either edit did not apply:
# an unprefixed copy without the root check must never run.
make_script() {  # $1 = destination (default: inside /root/run)
    local dst="${1:-$RUNSCRIPT}"
    mkdir -p "$(dirname "$dst")"
    sed -e "s#^ROOT_PREFIX=\"\"\$#ROOT_PREFIX=\"$FX\"#" \
        -e 's#^if \[ "$(id -u)" -ne 0 \]; then$#if false; then#' \
        "$SRC" > "$dst"
    if ! grep -qxF "ROOT_PREFIX=\"$FX\"" "$dst" || ! grep -qxF 'if false; then' "$dst"; then
        echo "ABORT: could not isolate the script copy" >&2
        exit 1
    fi
    chmod 700 "$dst"
}

set_opt() {  # $1 = setting, $2 = value
    sed -i "s#^$1=[^ ]*#$1=$2#" "$RUNSCRIPT"
    grep -q "^$1=$2\( \|\$\)" "$RUNSCRIPT" || { echo "ABORT: cannot set $1" >&2; exit 1; }
}

fresh() { build_fixture; make_script; }
go() { out="$(PATH="$BIN:$SAFE" "$SAFE/bash" "$RUNSCRIPT" "$@" 2>&1)"; rc=$?; }
snapshot() { (cd "$FX" && find . -exec stat -c '%n %s %a %F' {} + | sort; find . -type f -exec md5sum {} + | sort); }
gone() { local p; for p in "$@"; do [ ! -e "$FX/$p" ] && [ ! -L "$FX/$p" ] || return 1; done; }
kept() { local p; for p in "$@"; do [ -e "$FX/$p" ] || return 1; done; }
user() { grep -q "^$1:" "$FX/etc/passwd"; }

# Pre-flight must abort --apply before anything changes.
blocked() {  # $1 = description, $2 = expected message, $3.. = arguments
    local desc="$1" msg="$2" before
    shift 2
    before="$(snapshot)"
    go --apply "$@"
    check "$desc: exit code 1" '[ "$rc" -eq 1 ]'
    check "$desc: reason reported" 'has "$msg"'
    check "$desc: nothing changed" '[ "$before" = "$(snapshot)" ]'
    check "$desc: no destructive command ran" '! called "^(userdel|usermod|dnf|poweroff|systemctl stop|pkill|loginctl terminate)"'
}

echo "== Real script without root (arguments and root check)"
out="$(PATH="$SAFE" "$SAFE/bash" "$SRC" --aply 2>&1)"; rc=$?
check "unknown argument: exit code 2" '[ "$rc" -eq 2 ] && has "Unknown argument"'
out="$(PATH="$SAFE" "$SAFE/bash" "$SRC" --keep-users 2>&1)"; rc=$?
check "--keep-users without value: exit code 2" '[ "$rc" -eq 2 ]'
out="$(PATH="$SAFE" "$SAFE/bash" "$SRC" --help 2>&1)"; rc=$?
check "--help: exit code 0 and help text" '[ "$rc" -eq 0 ] && has "Golden image preparation" && has "--terminate-user-sessions"'
if [ "$(id -u)" -ne 0 ]; then
    out="$(PATH="$SAFE" "$SAFE/bash" "$SRC" 2>&1)"; rc=$?
    check "non-root: exit code 1 and message" '[ "$rc" -eq 1 ] && has "Must run as root"'
else
    echo "  SKIP: non-root check (tests run as root)"
fi

echo "== Dry-run"
fresh
before="$(snapshot)"
go
check "dry-run: exit code 0" '[ "$rc" -eq 0 ]'
check "dry-run: nothing changed" '[ "$before" = "$(snapshot)" ]'
check "dry-run: lists alice and bob for removal" 'has "- alice (uid=1000" && has "- bob (uid=1001"'
check "dry-run: root, sshd, nobody, appsvc not listed for removal" '! grep -qE -- "- (root|sshd|nobody|appsvc) \(uid=[0-9]+, gid" <<< "$out"'
check "dry-run: appsvc reported as preserved" 'has "appsvc (uid=1050, shell=/sbin/nologin)"'
check "dry-run: 8 preserved accounts" 'has "Total preserved system/service accounts: 8"'
check "dry-run: no mutating command ran" '! called "^(userdel|usermod|groupdel|dnf|poweroff|journalctl|pkill|systemctl stop|auditctl -e|loginctl terminate)"'
check "dry-run: mentions planned poweroff" 'has "would run: poweroff"'

echo "== --apply"
fresh
go --apply
check "apply: exit code 0" '[ "$rc" -eq 0 ]'
[ "$rc" -eq 0 ] || printf '%s\n' "$out" | sed 's/^/    | /'
check "apply: no FAIL or ERROR lines" '! has "  FAIL  " && ! has "[ERROR]"'
check "apply: alice and bob removed from passwd and shadow" '! user alice && ! user bob && ! grep -qE "^(alice|bob):" "$FX/etc/shadow"'
check "apply: system and service accounts kept" 'user root && user daemon && user sshd && user dbus && user chrony && user postfix && user nobody && user appsvc'
check "apply: appsvc data kept" 'kept var/lib/appsvc/data'
check "apply: homes and SSH keys removed" 'gone home/alice home/bob'
check "apply: personal groups removed" '! grep -qE "^(alice|bob):" "$FX/etc/group"'
check "apply: userdel -r used, never -f" 'called "^userdel -r -- alice" && ! called "^userdel.* -f"'
check "apply: cron, mail, linger removed" 'gone var/spool/cron/alice var/spool/mail/alice var/lib/systemd/linger/alice'
check "apply: sudoers.d/alice removed" 'gone etc/sudoers.d/alice'
check "apply: bob stripped from 90-mixed" '! grep -q "^bob " "$FX/etc/sudoers.d/90-mixed"'
check "apply: %wheel and alice2 rules kept" 'grep -q "^%wheel " "$FX/etc/sudoers.d/90-mixed" && grep -q "^alice2 " "$FX/etc/sudoers.d/90-mixed"'
check "apply: main sudoers root rule kept" 'grep -q "^root " "$FX/etc/sudoers"'
check "apply: account backups removed" 'gone etc/passwd- etc/shadow- etc/group- etc/gshadow- etc/subuid- etc/subgid-'
check "apply: opasswd emptied" '[ -f "$FX/etc/security/opasswd" ] && [ ! -s "$FX/etc/security/opasswd" ]'
check "apply: wtmpdb and lastlog2 removed" 'gone var/lib/wtmpdb/wtmp.db var/lib/lastlog/lastlog2.db'
check "apply: dnf4 and libdnf5 history removed" 'gone var/lib/dnf/history.sqlite var/lib/dnf/history.sqlite-shm var/lib/dnf/history.sqlite-wal usr/lib/sysimage/libdnf5/transaction_history.sqlite'
check "apply: rpmdb marker kept" 'kept var/lib/dnf/rpmdb-marker'
check "apply: NM secret_key, lease, seen-bssids, timestamps removed" 'gone var/lib/NetworkManager/secret_key var/lib/NetworkManager/internal-ens3.lease var/lib/NetworkManager/seen-bssids var/lib/NetworkManager/timestamps'
check "apply: both NM profiles removed" 'gone etc/NetworkManager/system-connections/ens3.nmconnection etc/NetworkManager/system-connections/enp3s0.nmconnection'
check "apply: imjournal.state removed" 'gone var/lib/rsyslog/imjournal.state'
check "apply: archives and anaconda log removed" 'gone var/log/messages-20261226 var/log/logrotate.1.gz var/log/wtmp.1 var/log/anaconda'
check "apply: journals removed" 'gone var/log/journal/oldid run/log/journal/oldid'
check "apply: logs truncated, dnf.log written before truncation" '[ ! -s "$FX/var/log/wtmp" ] && [ ! -s "$FX/var/log/btmp" ] && [ ! -s "$FX/var/log/audit/audit.log" ] && [ -f "$FX/var/log/dnf.log" ] && [ ! -s "$FX/var/log/dnf.log" ]'
check "apply: oscap and stray tmp files removed" 'gone var/tmp/oscap.x tmp/oscap.y tmp/user-file'
check "apply: socket dir, systemd-private, lost+found kept" 'kept tmp/.X11-unix/X0 tmp/systemd-private-x/f tmp/lost+found'
check "apply: installer and editor traces removed" 'gone root/anaconda-ks.cfg root/one-context-6.10.0-1.el10.noarch.rpm root/.viminfo root/.lesshst root/.wget-hsts root/cis-audit'
check "apply: random-seed, AIDE, dbus id removed" 'gone var/lib/systemd/random-seed var/lib/aide/aide.db.gz var/lib/aide/aide.db.new.gz var/lib/dbus/machine-id'
check "apply: credential.secret removed" 'gone var/lib/systemd/credential.secret'
check "apply: root private keys and known_hosts removed" 'gone root/.ssh/id_ed25519 root/.ssh/id_ed25519.pub root/.ssh/known_hosts root/.ssh/known_hosts.old'
check "apply: /root/.ssh directory and config kept" '[ -d "$FX/root/.ssh" ] && kept root/.ssh/config'
check "apply: machine-id emptied" '[ -f "$FX/etc/machine-id" ] && [ ! -s "$FX/etc/machine-id" ]'
check "apply: root history empty with mode 0600" '[ ! -s "$FX/root/.bash_history" ] && [ "$(stat -c %a "$FX/root/.bash_history")" = 600 ]'
check "apply: root authorized_keys removed" 'gone root/.ssh/authorized_keys'
check "apply: SSH host keys, .pub and cert removed (default)" 'gone etc/ssh/ssh_host_ed25519_key etc/ssh/ssh_host_ed25519_key.pub etc/ssh/ssh_host_ed25519_key-cert.pub'
check "apply: sshd_config and .bash_profile untouched" 'kept etc/ssh/sshd_config && grep -q profile "$FX/root/.bash_profile"'
check "apply: no sudoers backups left" '! compgen -G "$FX/run/.sudoers-bak.*" >/dev/null'
check "apply: rsyslog, journald stopped, audit disabled" 'called "^systemctl stop rsyslog" && called "^systemctl stop systemd-journald.service" && called "^auditctl -e 0"'
check "apply: self-removal of /root/run" 'gone root/run'
check "apply: powered off" 'called "^poweroff"'

echo "== Repeat --apply (journald still stopped)"
make_script
: > "$LOG"
go --apply --no-poweroff
check "repeat: exit code 0" '[ "$rc" -eq 0 ]'
check "repeat: stopped journald is skipped, journalctl not called" 'has "not active): systemd-journald" && ! called "^journalctl"'
check "repeat: no users left to remove" 'has "Regular local users to remove: none" && ! called "^userdel"'
check "repeat: no host keys, no verification FAIL" '! compgen -G "$FX/etc/ssh/ssh_host_*" >/dev/null && ! has "  FAIL  "'

echo "== Active sessions and processes"
active() { fresh; echo "alice pts/0" > "$STATE/who"; echo "7 1000 alice seat0" > "$STATE/sessions"; echo 4242 > "$STATE/procs_1000"; }
active
blocked "active session" "Active session/process for 'alice'"
active
go
check "active session: dry-run exits 0 and warns" '[ "$rc" -eq 0 ] && has "--apply will block"'
active
go --apply --no-poweroff --terminate-user-sessions
check "terminate: exit code 0, alice removed" '[ "$rc" -eq 0 ] && ! user alice'
check "terminate: loginctl and pkill used" 'called "^loginctl terminate-user alice" && called "^pkill -TERM -u 1000"'
active
STUB_UNKILLABLE=1 go --apply --terminate-user-sessions
check "unkillable process: exit 1, alice kept" '[ "$rc" -eq 1 ] && user alice && kept home/alice root/.ssh/authorized_keys'
check "unkillable process: SIGKILL tried, no poweroff" 'called "^pkill -KILL -u 1000" && ! called "^poweroff"'
fresh
SUDO_USER=alice blocked "SUDO_USER" "matches SUDO_USER"
fresh
SUDO_USER=alice blocked "SUDO_USER with --terminate-user-sessions" "matches SUDO_USER" --terminate-user-sessions

echo "== Root SSH lockout guards"
fresh
echo 'PermitRootLogin no' > "$FX/etc/ssh/sshd_config.d/50-opennebula.conf"
blocked "PermitRootLogin no" "PermitRootLogin is 'no'"
fresh
echo 'DenyUsers root' >> "$FX/etc/ssh/sshd_config"
blocked "DenyUsers root" "DenyUsers blocks root"
fresh
echo 'AllowUsers alice' >> "$FX/etc/ssh/sshd_config"
blocked "AllowUsers alice" "AllowUsers excludes root"
fresh
rm -rf "$FX/etc/one-context.d"
STUB_NO_ONECTX=1 blocked "no one-context" "no viable root SSH authentication"
fresh
STUB_SSHD_ENABLED=masked blocked "sshd masked" "sshd.service is masked"

echo "== Unsafe accounts"
fresh
echo 'toor:x:0:0::/root:/bin/bash' >> "$FX/etc/passwd"
blocked "duplicate UID 0" "non-root account with UID 0"
fresh
echo 'carol:x:1000:1000::/home/carol:/bin/bash' >> "$FX/etc/passwd"
blocked "duplicate user UID" "Duplicate UID 1000"

echo "== auditd modes"
fresh
STUB_AUDIT=2 STUB_AUDIT_WRITE=1 go --apply --no-poweroff
check "immutable audit: exit code 0" '[ "$rc" -eq 0 ]'
check "immutable audit: warning, no auditctl -e" 'has "immutable mode" && has "received new records" && ! called "^auditctl -e"'
fresh
STUB_AUDIT=0 go --apply --no-poweroff
check "audit disabled: exit 0, no auditctl -e" '[ "$rc" -eq 0 ] && has "already disabled" && ! called "^auditctl -e"'
fresh
STUB_AUDIT_WRITE=1 go --apply
check "audit.log written while mutable: FAIL, exit 1" '[ "$rc" -eq 1 ] && has "FAIL  audit.log"'

echo "== Failures keep root access and the script"
fresh
STUB_FAIL=systemctl go --apply
check "systemctl failure: exit 1 and ERROR" '[ "$rc" -eq 1 ] && has "ERROR: systemctl stop"'
check "systemctl failure: root authorized_keys NOT removed" 'kept root/.ssh/authorized_keys && has "NOT removed (preserving SSH access)"'
check "systemctl failure: script kept, no poweroff" 'kept root/run && ! called "^poweroff"'
fresh
STUB_RECREATE_SHADOW=1 go --apply
check "recreated shadow-: exit 1 with FAIL" '[ "$rc" -eq 1 ] && has "FAIL  account backups" && has "verification FAIL"'
check "recreated shadow-: key and script kept, no poweroff" 'kept root/.ssh/authorized_keys root/run && ! called "^poweroff"'

echo "== Missing components"
fresh
rm -f "$BIN/dnf" "$BIN/auditctl"
STUB_NO_RSYSLOG=1 STUB_NO_JOURNALD=1 go --apply
check "missing components: exit code 0, no errors" '[ "$rc" -eq 0 ] && ! has "[ERROR]"'
check "missing components: dnf, auditd, rsyslog, journald skipped" 'has "(not present): dnf" && has "(not present): auditd" && has "(not present): rsyslog" && has "(not present): systemd-journald"'
check "missing components: cleanup done and self-removed" '[ ! -s "$FX/etc/machine-id" ] && gone root/run'

echo "== Settings"
fresh
set_opt REMOVE_LOCAL_USERS 0
go --apply --no-poweroff
check "REMOVE_LOCAL_USERS=0: exit 0, users and homes kept" '[ "$rc" -eq 0 ] && user alice && user bob && kept home/alice/.ssh/authorized_keys etc/sudoers.d/alice && ! called "^userdel"'
fresh
set_opt REMOVE_ROOT_AUTHORIZED_KEYS 0
go --apply --no-poweroff
check "REMOVE_ROOT_AUTHORIZED_KEYS=0: exit 0, key kept" '[ "$rc" -eq 0 ] && kept root/.ssh/authorized_keys'
fresh
set_opt CLEAN_NM_PROFILE 0
go --apply --no-poweroff
check "CLEAN_NM_PROFILE=0: exit 0, profiles kept" '[ "$rc" -eq 0 ] && kept etc/NetworkManager/system-connections/ens3.nmconnection etc/NetworkManager/system-connections/enp3s0.nmconnection'
fresh
set_opt CLEAN_AIDE_DB 0
set_opt REMOVE_CIS_AUDIT 0
go --apply --no-poweroff
check "CLEAN_AIDE_DB=0, REMOVE_CIS_AUDIT=0: both kept" '[ "$rc" -eq 0 ] && kept var/lib/aide/aide.db.gz root/cis-audit/after.xml'
fresh
set_opt REMOVE_SSH_HOST_KEYS 0
go --apply --no-poweroff
check "REMOVE_SSH_HOST_KEYS=0: host keys, .pub and cert kept" '[ "$rc" -eq 0 ] && kept etc/ssh/ssh_host_ed25519_key etc/ssh/ssh_host_ed25519_key.pub etc/ssh/ssh_host_ed25519_key-cert.pub'
fresh
set_opt REMOVE_SELF 0
go --apply --no-poweroff
check "REMOVE_SELF=0: script kept" '[ "$rc" -eq 0 ] && kept root/run/prepare-golden-image.sh'
for form in "--keep-users bob" "--keep-users=bob"; do
    fresh
    # shellcheck disable=SC2086  # split into separate arguments on purpose
    go --apply --no-poweroff $form
    check "$form: bob, home, key, sudo rule kept; alice removed" '[ "$rc" -eq 0 ] && user bob && ! user alice && kept home/bob/.ssh/id_ed25519 && grep -q "^bob " "$FX/etc/sudoers.d/90-mixed"'
done

echo "== Self-removal outside /root/run"
build_fixture
RUNSCRIPT="$FX/opt/tools/prepare-golden-image.sh"
make_script
echo keep > "$FX/opt/tools/other"
go --apply --no-poweroff
check "outside /root/run: only the script file removed" '[ "$rc" -eq 0 ] && gone opt/tools/prepare-golden-image.sh && kept opt/tools/other root/run'
RUNSCRIPT="$FX/root/run/prepare-golden-image.sh"

echo "== Regressions: root SSH guard"
# Files in the working directory would replace an unquoted '*' during pattern matching.
mkdir -p "$W/globdir"
: > "$W/globdir/alice"
: > "$W/globdir/bob"
cd "$W/globdir" || exit 1
fresh
echo 'DenyUsers *' >> "$FX/etc/ssh/sshd_config"
blocked "DenyUsers *" "DenyUsers blocks root"
fresh
go --apply --no-poweroff --keep-users '*'
check "KEEP_USERS='*': keeps nobody extra, alice and bob removed" '[ "$rc" -eq 0 ] && ! user alice && ! user bob'
cd "$HERE" || exit 1
fresh
echo 'PermitRootLogin forced-commands-only' > "$FX/etc/ssh/sshd_config.d/50-opennebula.conf"
blocked "forced-commands-only" "PermitRootLogin is 'forced-commands-only'"
fresh
rm -rf "$FX/etc/one-context.d"
printf 'PermitRootLogin yes\nPasswordAuthentication yes\n' > "$FX/etc/ssh/sshd_config.d/50-opennebula.conf"
sed -i 's#^root:!!:#root:$6$salt$hashroot:#' "$FX/etc/shadow"
STUB_NO_ONECTX=1 go --apply --no-poweroff
check "root password path: guard passes without one-context" '[ "$rc" -eq 0 ] && has "pubkey_viable=0, password_viable=1" && ! user alice'

echo "== Regressions: arguments"
for args in "--keep-users=" "--keep-users --apply"; do
    fresh
    before="$(snapshot)"
    # shellcheck disable=SC2086  # split into separate arguments on purpose
    go $args
    check "$args: exit code 2, nothing changed" '[ "$rc" -eq 2 ] && [ "$before" = "$(snapshot)" ]'
done

echo "== Regressions: UID range from login.defs"
fresh
printf 'UID_MIN 1001\nUID_MAX 1001\n' > "$FX/etc/login.defs"
go --apply --no-poweroff
check "custom UID range: only bob removed" '[ "$rc" -eq 0 ] && user alice && user appsvc && ! user bob && kept home/alice/data'

echo "== Regressions: sudoers"
fresh
STUB_FAIL=visudo go --apply
check "visudo failure: exit 1, reason reported" '[ "$rc" -eq 1 ] && has "visudo validation failed"'
check "visudo failure: bob not passed to userdel, home and rule kept" 'user bob && ! called "^userdel.* bob" && kept home/bob/data && grep -q "^bob " "$FX/etc/sudoers.d/90-mixed"'
check "visudo failure: root key kept, no poweroff" 'kept root/.ssh/authorized_keys && ! called "^poweroff"'
fresh
printf 'alice ALL=(ALL) ALL\n#include /etc/sudoers.extra\n' > "$FX/etc/sudoers.d/alice"
echo '#includedir /etc/sudoers.more' > "$FX/etc/sudoers.d/bob"
go --apply --no-poweroff
check "#include: exit code 0" '[ "$rc" -eq 0 ]'
check "#include: mixed drop-in kept, user rule stripped" 'grep -q "^#include " "$FX/etc/sudoers.d/alice" && ! grep -q "^alice " "$FX/etc/sudoers.d/alice"'
check "#include: include-only drop-in named after user kept" 'grep -q "^#includedir " "$FX/etc/sudoers.d/bob"'
for rule in 'alice,bob ALL=(ALL) ALL' 'alice ,bob ALL=(ALL) ALL'; do
    fresh
    echo "$rule" > "$FX/etc/sudoers.d/team"
    go --apply
    check "ambiguous '$rule': exit 1, no userdel for either" '[ "$rc" -eq 1 ] && has "ambiguous sudoers rule" && ! called "^userdel" && user alice && user bob'
    check "ambiguous '$rule': rule untouched, root key kept" 'grep -qxF "$rule" "$FX/etc/sudoers.d/team" && kept root/.ssh/authorized_keys'
done
fresh
echo 'User_Alias ADMINS = alice' >> "$FX/etc/sudoers"
go --apply
check "User_Alias: alice not passed to userdel, bob removed" '[ "$rc" -eq 1 ] && user alice && ! called "^userdel.* alice" && ! user bob'

echo "== Regressions: userdel failure and unsafe homes"
fresh
STUB_FAIL=userdel go --apply
check "userdel failure: exit 1, accounts kept" '[ "$rc" -eq 1 ] && user alice && user bob'
check "userdel failure: no fallback removal of homes" 'kept home/alice/data home/bob/data'
check "userdel failure: no groupdel, root key kept, no poweroff" '! called "^groupdel" && kept root/.ssh/authorized_keys && ! called "^poweroff"'
fresh
printf '%s\n' 'carol:x:1002:1002::/var/lib/foo:/bin/bash' \
    'dave:x:1003:1003::/data/team:/bin/bash' \
    'teamsvc:x:1004:1004::/data/team/svc:/sbin/nologin' >> "$FX/etc/passwd"
echo data | put var/lib/foo/data
echo data | put data/team/data
echo data | put data/team/svc/data
go --apply --no-poweroff
check "unsafe homes: accounts removed without userdel -r" '! user carol && ! user dave && called "^userdel -- carol" && called "^userdel -- dave"'
check "unsafe home under /var kept" 'kept var/lib/foo/data'
check "home containing another home kept" 'kept data/team/data data/team/svc/data && user teamsvc'
check "unsafe homes: warnings, exit code 0" '[ "$rc" -eq 0 ] && has "Refusing to delete shared/overlapping"'

echo "== Regressions: fallback sshd parser"
fresh
printf 'DenyUsers alice\nDenyUsers root\n' >> "$FX/etc/ssh/sshd_config"
blocked "two DenyUsers lines" "DenyUsers blocks root"
fresh
printf 'PermitRootLogin no\nInclude /etc/ssh/sshd_config.d/*.conf\n' > "$FX/etc/ssh/sshd_config"
echo 'PermitRootLogin yes' > "$FX/etc/ssh/sshd_config.d/50-opennebula.conf"
blocked "PermitRootLogin no above Include" "PermitRootLogin is 'no'"
fresh
printf 'Include /etc/ssh/sshd_config.d/*.conf\nPermitRootLogin no\n' > "$FX/etc/ssh/sshd_config"
go --apply --no-poweroff
check "drop-in included first wins over later PermitRootLogin no" '[ "$rc" -eq 0 ]'
fresh
echo 'DenyUsers root' > "$FX/etc/ssh/sshd_config.d/60-deny.conf"
echo 'DenyUsers alice' >> "$FX/etc/ssh/sshd_config"
blocked "DenyUsers split between drop-in and main file" "DenyUsers blocks root"

echo "== Regressions: preflight with users and key removal disabled"
fresh
set_opt REMOVE_LOCAL_USERS 0
set_opt REMOVE_ROOT_AUTHORIZED_KEYS 0
echo 'PermitRootLogin no' > "$FX/etc/ssh/sshd_config.d/50-opennebula.conf"
blocked "both toggles 0, PermitRootLogin no" "PermitRootLogin is 'no'"

echo "== Regressions: sudoers order and rollback"
for mode in visudo visudo-full; do
    fresh
    cp "$FX/etc/sudoers.d/alice" "$W/alice.orig"
    cp "$FX/etc/sudoers.d/90-mixed" "$W/mixed.orig"
    STUB_FAIL=$mode go --apply
    check "$mode failure: exit 1" '[ "$rc" -eq 1 ]'
    check "$mode failure: both sudoers files unchanged" 'cmp_file "$W/alice.orig" etc/sudoers.d/alice && cmp_file "$W/mixed.orig" etc/sudoers.d/90-mixed'
    check "$mode failure: no usermod, userdel or groupdel" '! called "^(usermod|userdel|groupdel)"'
    check "$mode failure: .ssh and cron kept" 'kept home/alice/.ssh/authorized_keys home/bob/.ssh/id_ed25519 var/spool/cron/alice'
    check "$mode failure: no temp or backup files, root key kept" '! compgen -G "$FX/run/.sudoers-bak.*" >/dev/null && ! compgen -G "$FX/etc/sudoers.d/.tmp-clean.*" >/dev/null && kept root/.ssh/authorized_keys'
done
check "visudo-full failure: rollback reported" 'has "rolling back"'

echo "== Regressions: real UID processes and pgrep errors"
fresh
echo 4243 > "$STATE/ruprocs_1000"
blocked "process with target real UID only" "ruid-pids: [4243]"
fresh
echo 4243 > "$STATE/ruprocs_1000"
go --apply --no-poweroff --terminate-user-sessions
check "real UID process: pkill -U used, alice removed" '[ "$rc" -eq 0 ] && called "^pkill -TERM -U 1000" && [ ! -e "$STATE/ruprocs_1000" ] && ! user alice'
fresh
STUB_PGREP_RC=2 blocked "pgrep error" "pgrep-euid-error(rc=2)"
fresh
STUB_PGREP_RC=2 go --apply --terminate-user-sessions
check "pgrep error with --terminate: exit 1, reported" '[ "$rc" -eq 1 ] && has "pgrep failed checking processes"'
check "pgrep error with --terminate: nothing of the users removed" 'user alice && user bob && ! called "^userdel" && kept home/alice/.ssh/authorized_keys var/spool/cron/alice root/.ssh/authorized_keys'

echo "== Regressions: symlink in a home parent directory"
fresh
echo 'carol:x:1002:1002::/data/link/carol:/bin/bash' >> "$FX/etc/passwd"
echo data | put data/real/carol/data
echo key | put data/real/carol/.ssh/authorized_keys
ln -s real "$FX/data/link"
go --apply --no-poweroff
check "symlink parent: warning, exit 0" '[ "$rc" -eq 0 ] && has "symlink parent"'
check "symlink parent: target data and .ssh kept" 'kept data/real/carol/data data/real/carol/.ssh/authorized_keys'
check "symlink parent: userdel without -r" 'called "^userdel -- carol" && ! user carol'

echo "== Power off"
fresh
go --apply --no-poweroff
check "--no-poweroff: exit 0, not powered off, note printed" '[ "$rc" -eq 0 ] && ! called "^poweroff" && has "Power off skipped"'
fresh
STUB_FAIL=poweroff go --apply
check "failing poweroff: exit 1 and ERROR" '[ "$rc" -eq 1 ] && has "ERROR: poweroff"'
check "failing poweroff: cleanup done, script already removed" 'gone root/run root/.ssh/authorized_keys && has "power off the VM manually"'

echo
echo "TOTAL: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
