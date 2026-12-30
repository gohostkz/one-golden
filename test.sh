#!/bin/bash
# Tests for prepare-golden-image.sh v1.5.1 on a fake AlmaLinux 10 + OpenNebula + CIS tree.
# The copy under test gets ROOT_PREFIX=<fixture> and no root check; nothing else is rewritten.
# PATH holds only stubs and a few basic tools, so no real system command can be reached.
# Independent test groups run in parallel, each in its own subdirectory.
# shellcheck disable=SC2016,SC2034  # check() takes single-quoted expressions and evals them
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/prepare-golden-image.sh"
W="$(mktemp -d "$HERE/work.XXXX")" || exit 1
trap 'rm -rf "$W"' EXIT
SAFE="$W/safe"
PASS=0
FAIL=0
unset SUDO_USER

mkdir -p "$SAFE"
for tool in bash sh awk sed grep find rm truncate install chmod mv mktemp dirname basename \
            date cat sleep tr wc readlink realpath stat cp md5sum sort flock; do
    path="$(type -P "$tool")" || { echo "missing tool: $tool" >&2; exit 1; }
    ln -s "$path" "$SAFE/$tool"
done
REAL_ID="$(type -P id)"
REAL_INSTALL="$(type -P install)"
REAL_FIND="$(type -P find)"
RUNNER_UID="$("$REAL_ID" -u)"

# Per-group state (set inside each parallel subshell)
GDIR="" FX="" BIN="" STATE="" LOG="" RUNSCRIPT="" out="" rc=0

ok()       { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad()      { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check()    { if eval "$2"; then ok "$1"; else bad "$1 :: $2"; fi; }
has()      { grep -qF -- "$1" <<< "$out"; }
called()   { grep -qE -- "$1" "$LOG"; }
cmp_file() { [ "$(cat "$1")" = "$(cat "$FX/$2")" ]; }
put()      { mkdir -p "$(dirname "$FX/$1")"; cat > "$FX/$1"; }
put_all()  { local c="$1" f; shift; for f in "$@"; do printf '%s\n' "$c" | put "$f"; done; }

stub() {  # $1 = name, body on stdin
    {
        printf '#!/bin/bash\nFX=%q\nSTATE=%q\nLOG=%q\n' "$FX" "$STATE" "$LOG"
        printf 'echo "%s $*" >> "$LOG"\n' "$1"
        printf '%s\n' 'opt_val() { local f="$1"; shift; while [ "$#" -gt 0 ]; do [ "$1" = "$f" ] && { printf "%s" "${2:-}"; return 0; }; shift; done; return 1; }'
        cat
    } > "$BIN/$1"
    chmod +x "$BIN/$1"
}

set_sshd() {  # effective sshd -T lines; defaults added for omitted keys
    local lines=() arg k d
    for d in "permitrootlogin without-password" "pubkeyauthentication yes" "passwordauthentication no"; do
        k="${d%% *}"
        for arg in "$@"; do [ "${arg%% *}" = "$k" ] && { k=""; break; }; done
        [ -z "$k" ] || lines+=( "$d" )
    done
    lines+=( "$@" )
    printf '%s\n' "${lines[@]}" > "$STATE/sshd_t"
}

build_stubs() {
    stub sshd <<'S'
[ "${STUB_FAIL:-}" != sshd ] || exit 1
[[ " $* " == *" -T "* ]] || exit 2
if key="$(opt_val -h "$@")"; then
    [ -s "$key" ] || { echo "no hostkeys available" >&2; exit 1; }
elif ! grep -qs . "$FX"/etc/ssh/ssh_host_*_key 2>/dev/null; then
    echo "no hostkeys available" >&2; exit 1
fi
cat "$STATE/sshd_t"
S
    stub ssh-keygen <<'S'
[ "${STUB_FAIL:-}" != ssh-keygen ] || exit 1
key="$(opt_val -f "$@")" || exit 2
[ -n "$key" ] || exit 2
echo "temp-ed25519" > "$key"
echo "ssh-ed25519 AAAAtemp" > "$key.pub"
S
    stub id <<S
if [ "\${1:-}" = -Gn ]; then
    u="\${2:-root}"
    gid="\$(awk -F: -v u="\$u" '\$1 == u { print \$4; exit }' "\$FX/etc/passwd")"
    [ -n "\$gid" ] || exit 1
    awk -F: -v u="\$u" -v g="\$gid" '
        \$3 == g { out=(out == "" ? \$1 : out " " \$1); next }
        { n = split(\$4, m, ","); for (i = 1; i <= n; i++) if (m[i] == u) { out=(out == "" ? \$1 : out " " \$1); break } }
        END { print out }
    ' "\$FX/etc/group"
    exit 0
fi
exec $REAL_ID "\$@"
S
    stub systemctl <<'S'
case "$1" in
    cat)
        case "$2" in
            one-context*) [ -z "${STUB_NO_ONECTX:-}" ] || exit 1 ;;
            rsyslog.service) [ -z "${STUB_NO_RSYSLOG:-}" ] || exit 1 ;;
            systemd-journald*) [ -z "${STUB_NO_JOURNALD:-}" ] || exit 1 ;;
            systemd-random-seed.service) [ -z "${STUB_NO_RANDOMSEED:-}" ] || exit 1 ;;
        esac ;;
    is-enabled) echo "${STUB_SSHD_ENABLED:-enabled}" ;;
    is-active)
        u="${@: -1}"
        [ ! -e "$STATE/stopped_$u" ] || exit 3
        case "$u" in
            rsyslog.service) [ -z "${STUB_NO_RSYSLOG:-}" ] || exit 3 ;;
            systemd-journald*) [ -z "${STUB_NO_JOURNALD:-}" ] || exit 3 ;;
            systemd-random-seed.service) [ -z "${STUB_NO_RANDOMSEED:-}" ] || exit 3 ;;
        esac ;;
    stop)
        [ "${STUB_FAIL:-}" != systemctl ] || exit 1
        shift
        for u in "$@"; do
            : > "$STATE/stopped_$u"
            [ "$u" != systemd-random-seed.service ] || echo "saved-on-stop" > "$FX/var/lib/systemd/random-seed"
        done ;;
esac
exit 0
S
    stub journalctl <<< '[ ! -e "$STATE/stopped_systemd-journald.service" ] || exit 1'
    stub auditctl <<'S'
mode="${STUB_AUDIT:-1}"
[ "$1" != -s ] || { printf 'enabled %s\nfailure 1\n' "$mode"; exit 0; }
[ "$mode" != 2 ] || exit 1
S
    stub dnf <<< 'mkdir -p "$FX/var/log"; echo "dnf ran" >> "$FX/var/log/dnf.log"'
    stub who <<< '[ ! -f "$STATE/who" ] || cat "$STATE/who"'
    stub loginctl <<'S'
case "$1" in
    list-sessions) [ ! -f "$STATE/sessions" ] || cat "$STATE/sessions" ;;
    terminate-user) rm -f "$STATE/sessions" "$STATE/who" ;;
esac
S
    stub pgrep <<'S'
[ -z "${STUB_PGREP_RC:-}" ] || exit "$STUB_PGREP_RC"
f="$STATE/procs_$2"; [ "$1" != -U ] || f="$STATE/ruprocs_$2"
[ -f "$f" ] || exit 1; cat "$f"
S
    stub pkill <<'S'
f="$STATE/procs_$3"; [ "$2" != -U ] || f="$STATE/ruprocs_$3"
[ -f "$f" ] || exit 1
[ -n "${STUB_UNKILLABLE:-}" ] || rm -f "$f"
S
    stub usermod <<< 'exit 0'
    stub visudo <<'S'
target="$(opt_val -f "$@" || opt_val -cf "$@" || true)"
[ "${STUB_FAIL:-}" != visudo ] || exit 1
[ "${STUB_FAIL:-}" != visudo-full ] || [ "$target" != "$FX/etc/sudoers" ] || exit 1
[ -z "${STUB_FAIL_VISUDO_MATCH:-}" ] || [[ "$target" != *"$STUB_FAIL_VISUDO_MATCH"* ]] || exit 1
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
    stub poweroff <<< '[ "${STUB_FAIL:-}" != poweroff ] || exit 1'
    # install runs at step 10, after logs and backups are cleaned: used to recreate traces
    stub install <<S
[ -z "\${STUB_RECREATE_SHADOW:-}" ] || echo pw > "\$FX/etc/shadow-"
[ -z "\${STUB_AUDIT_WRITE:-}" ] || echo record >> "\$FX/var/log/audit/audit.log"
exec $REAL_INSTALL "\$@"
S
    # Rewrite -uid <N> into GNU find -path predicates from $STATE/uid_<N> (or -false if empty/missing)
    cat > "$BIN/find" <<S
#!/bin/bash
STATE="$STATE"
args=()
while [ "\$#" -gt 0 ]; do
    if [ "\$1" = -uid ]; then
        shift
        map="\$STATE/uid_\${1:-}"
        if [ -s "\$map" ]; then
            args+=( '(' )
            first=1
            while IFS= read -r p; do
                [ -n "\$p" ] || continue
                [ "\$first" -eq 1 ] || args+=( -o )
                args+=( -path "\$p" )
                first=0
            done < "\$map"
            if [ "\$first" -eq 1 ]; then args+=( -false ); fi
            args+=( ')' )
        else
            args+=( -false )
        fi
    else
        args+=( "\$1" )
    fi
    shift
done
exec $REAL_FIND "\${args[@]}"
S
    chmod +x "$BIN/find"
}

build_fixture() {
    rm -rf "$FX" "$BIN" "$STATE" "$LOG"
    mkdir -p "$FX" "$BIN" "$STATE"
    : > "$LOG"

    put etc/os-release <<< $'NAME="AlmaLinux"\nPRETTY_NAME="AlmaLinux 10.3 (Mauve Lion)"\nID="almalinux"'
    put etc/passwd <<'E'
root:x:0:0:root:/root:/bin/bash
daemon:x:2:2:daemon:/sbin:/sbin/nologin
dbus:x:81:81:System Message Bus:/:/usr/sbin/nologin
sshd:x:74:74:Privilege-separated SSH:/usr/share/empty.sshd:/usr/sbin/nologin
postfix:x:89:89::/var/spool/postfix:/sbin/nologin
chrony:x:992:992::/var/lib/chrony:/sbin/nologin
alice:x:5000:5000::/home/alice:/bin/bash
bob:x:5001:5001::/home/bob:/bin/zsh
appsvc:x:5050:5050::/var/lib/appsvc:/sbin/nologin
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
    put etc/group <<< $'root:x:0:\nwheel:x:10:alice\nalice:x:5000:\nbob:x:5001:\nappsvc:x:5050:\nnobody:x:65534:'
    put etc/gshadow <<< $'root:::\nwheel:::alice\nalice:!::\nbob:!::\nappsvc:!::'
    put etc/login.defs <<< $'UID_MIN   1000\nUID_MAX   60000'
    put_all $'alice:524288:65536\nbob:589824:65536' etc/subuid etc/subgid
    put_all old etc/passwd- etc/shadow- etc/group- etc/gshadow- etc/subuid- etc/subgid-
    put etc/security/opasswd <<< 'alice:5000:1:$6$old'

    set_sshd
    put_all '#!/bin/sh' etc/one-context.d/loc-10-network
    put_all hk etc/ssh/ssh_host_ed25519_key etc/ssh/ssh_host_ed25519_key.pub etc/ssh/ssh_host_ed25519_key-cert.pub
    put etc/ssh/sshd_config <<< '# sshd_config marker'
    put etc/sudoers <<< 'root ALL=(ALL) ALL'
    put etc/sudoers.d/alice <<< 'alice ALL=(ALL) NOPASSWD:ALL'
    put etc/sudoers.d/90-mixed <<< $'%wheel ALL=(ALL) ALL\nbob ALL=(ALL) NOPASSWD: /usr/bin/true\nalice2 ALL=(ALL) ALL'

    put root/.ssh/authorized_keys <<< 'ssh-ed25519 AAAAroot'
    put_all x root/.ssh/id_ed25519 root/.ssh/id_ed25519.pub root/.ssh/known_hosts root/.ssh/known_hosts.old root/.ssh/config \
        home/alice/.ssh/authorized_keys home/bob/.ssh/id_ed25519 home/alice/data home/bob/data \
        home/alice/.bash_history home/bob/.zsh_history var/spool/mail/alice var/lib/appsvc/data \
        root/.bash_history root/.viminfo root/.lesshst root/.wget-hsts root/anaconda-ks.cfg \
        root/one-context-6.10.0-1.el10.noarch.rpm root/cis-audit/after.xml root/run/prepare-golden-image.sh \
        var/log/wtmp var/log/btmp var/log/lastlog var/log/messages var/log/secure var/log/messages-20261226 \
        var/log/logrotate.1.gz var/log/wtmp.1 var/log/audit/audit.log var/log/audit/audit.log.1 \
        var/log/anaconda/x.log var/log/journal/oldid/system.journal run/log/journal/oldid/system.journal \
        var/lib/wtmpdb/wtmp.db var/lib/lastlog/lastlog2.db var/lib/rsyslog/imjournal.state \
        var/lib/dnf/history.sqlite var/lib/dnf/history.sqlite-shm var/lib/dnf/history.sqlite-wal var/lib/dnf/rpmdb-marker \
        usr/lib/sysimage/libdnf5/transaction_history.sqlite \
        etc/NetworkManager/system-connections/ens3.nmconnection etc/NetworkManager/system-connections/enp3s0.nmconnection \
        var/lib/NetworkManager/secret_key var/lib/NetworkManager/internal-ens3.lease \
        var/lib/NetworkManager/seen-bssids var/lib/NetworkManager/timestamps \
        var/lib/systemd/random-seed var/lib/systemd/credential.secret \
        var/lib/aide/aide.db.gz var/lib/aide/aide.db.new.gz var/lib/dbus/machine-id \
        var/tmp/oscap.x/f tmp/oscap.y tmp/user-file tmp/.X11-unix/X0 tmp/systemd-private-x/f
    put var/spool/cron/alice <<< '* * * * * true'
    put var/lib/systemd/linger/alice <<< ''
    put root/.bash_profile <<< 'profile'
    put etc/machine-id <<< '0123456789abcdef0123456789abcdef'
    mkdir -p "$FX/tmp/lost+found"
    build_stubs
}

# Change only ROOT_PREFIX and the root check. Abort if either edit did not apply.
make_script() {
    local dst="${1:-$RUNSCRIPT}"
    mkdir -p "$(dirname "$dst")"
    sed -e "s#^ROOT_PREFIX=\"\"\$#ROOT_PREFIX=\"$FX\"#" \
        -e 's#^if \[ "$(id -u)" -ne 0 \]; then$#if false; then#' "$SRC" > "$dst"
    if ! grep -qxF "ROOT_PREFIX=\"$FX\"" "$dst" || ! grep -qxF 'if false; then' "$dst"; then
        echo "ABORT: could not isolate the script copy" >&2; exit 1
    fi
    chmod 700 "$dst"
}

set_opt() {
    sed -i "s#^$1=[^ ]*#$1=$2#" "$RUNSCRIPT"
    grep -q "^$1=$2\( \|\$\)" "$RUNSCRIPT" || { echo "ABORT: cannot set $1" >&2; exit 1; }
}

fresh()       { build_fixture; make_script; }
go()          { out="$(PATH="$BIN:$SAFE" "$SAFE/bash" "$RUNSCRIPT" "$@" 2>&1)"; rc=$?; }
apply_no_po() { go --apply --no-poweroff "$@"; }
snapshot()    {
    (cd "$FX" && "$REAL_FIND" . ! -path ./run ! -path ./run/prepare-golden-image.lock -exec stat -c '%n %s %a %F' {} + | sort
     "$REAL_FIND" . -type f ! -path ./run/prepare-golden-image.lock -exec md5sum {} + | sort)
}
gone()        { local p; for p in "$@"; do [ ! -e "$FX/$p" ] && [ ! -L "$FX/$p" ] || return 1; done; }
kept()        { local p; for p in "$@"; do [ -e "$FX/$p" ] || return 1; done; }
user()        { grep -q "^$1:" "$FX/etc/passwd"; }

blocked() {  # $1 = description, $2 = expected message, $3.. = args
    local desc="$1" msg="$2" before; shift 2
    before="$(snapshot)"
    go --apply "$@"
    check "$desc: exit code 1" '[ "$rc" -eq 1 ]'
    check "$desc: reason reported" 'has "$msg"'
    check "$desc: nothing changed" '[ "$before" = "$(snapshot)" ]'
    check "$desc: no destructive command ran" '! called "^(userdel|usermod|dnf|poweroff|systemctl stop|pkill|loginctl terminate)"'
}

sshd_blocked() { local d="$1" m="$2"; shift 2; fresh; set_sshd "$@"; blocked "$d" "$m"; }
with_opts() {
    fresh
    while [ "$1" != -- ]; do set_opt "${1%%=*}" "${1#*=}"; shift; done
    shift; apply_no_po; check "$1" "$2"
}

# ---------------- Test Groups ----------------

grp_cli() {
    echo "== Real script without root (arguments and root check)"
    out="$(PATH="$SAFE" "$SAFE/bash" "$SRC" --aply 2>&1)"; rc=$?
    check "unknown argument: exit code 2" '[ "$rc" -eq 2 ] && has "Unknown argument"'
    out="$(PATH="$SAFE" "$SAFE/bash" "$SRC" --keep-users 2>&1)"; rc=$?
    check "--keep-users without value: exit code 2" '[ "$rc" -eq 2 ]'
    out="$(PATH="$SAFE" "$SAFE/bash" "$SRC" --help 2>&1)"; rc=$?
    check "--help: exit code 0 and help text" '[ "$rc" -eq 0 ] && has "Golden image preparation" && has "--terminate-user-sessions"'
    if [ "$RUNNER_UID" -ne 0 ]; then
        out="$(PATH="$SAFE" "$SAFE/bash" "$SRC" 2>&1)"; rc=$?
        check "non-root: exit code 1 and message" '[ "$rc" -eq 1 ] && has "Must run as root"'
    else
        echo "  SKIP: non-root check (tests run as root)"
    fi
    for args in "--keep-users=" "--keep-users --apply"; do
        fresh; before="$(snapshot)"
        # shellcheck disable=SC2086
        go $args
        check "$args: exit code 2, nothing changed" '[ "$rc" -eq 2 ] && [ "$before" = "$(snapshot)" ]'
    done
}

grp_dryrun_apply_repeat() {
    echo "== Dry-run"
    fresh; before="$(snapshot)"; go
    check "dry-run: exit code 0" '[ "$rc" -eq 0 ]'
    check "dry-run: nothing changed" '[ "$before" = "$(snapshot)" ]'
    check "dry-run: lists alice and bob for removal" 'has "- alice (uid=5000" && has "- bob (uid=5001"'
    check "dry-run: root, sshd, nobody, appsvc not listed for removal" '! grep -qE -- "- (root|sshd|nobody|appsvc) \(uid=[0-9]+, gid" <<< "$out"'
    check "dry-run: appsvc reported as preserved" 'has "appsvc (uid=5050, shell=/sbin/nologin)"'
    check "dry-run: 8 preserved accounts" 'has "Total preserved system/service accounts: 8"'
    check "dry-run: no mutating command ran" '! called "^(userdel|usermod|groupdel|dnf|poweroff|journalctl|pkill|systemctl stop|auditctl -e|loginctl terminate)"'
    check "dry-run: mentions planned poweroff" 'has "would run: poweroff"'

    echo "== --apply"
    fresh; go --apply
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
    check "apply: archives and anaconda log removed" 'gone var/log/messages-20261226 var/log/logrotate.1.gz var/log/wtmp.1 var/log/audit/audit.log.1 var/log/anaconda'
    check "apply: journals removed" 'gone var/log/journal/oldid run/log/journal/oldid'
    check "apply: logs truncated, dnf.log written before truncation" '[ ! -s "$FX/var/log/wtmp" ] && [ ! -s "$FX/var/log/btmp" ] && [ ! -s "$FX/var/log/audit/audit.log" ] && [ -f "$FX/var/log/dnf.log" ] && [ ! -s "$FX/var/log/dnf.log" ]'
    check "apply: oscap and stray tmp files removed" 'gone var/tmp/oscap.x tmp/oscap.y tmp/user-file'
    check "apply: socket dir, systemd-private, lost+found kept" 'kept tmp/.X11-unix/X0 tmp/systemd-private-x/f tmp/lost+found'
    check "apply: installer and editor traces removed" 'gone root/anaconda-ks.cfg root/one-context-6.10.0-1.el10.noarch.rpm root/.viminfo root/.lesshst root/.wget-hsts root/cis-audit'
    check "apply: random-seed stopped before removal, AIDE, dbus id removed" 'called "^systemctl stop .*systemd-random-seed\\.service" && gone var/lib/systemd/random-seed var/lib/aide/aide.db.gz var/lib/aide/aide.db.new.gz var/lib/dbus/machine-id'
    check "apply: credential.secret removed" 'gone var/lib/systemd/credential.secret'
    check "apply: root private keys and known_hosts removed" 'gone root/.ssh/id_ed25519 root/.ssh/id_ed25519.pub root/.ssh/known_hosts root/.ssh/known_hosts.old'
    check "apply: /root/.ssh directory and config kept" '[ -d "$FX/root/.ssh" ] && kept root/.ssh/config'
    check "apply: machine-id emptied" '[ -f "$FX/etc/machine-id" ] && [ ! -s "$FX/etc/machine-id" ]'
    check "apply: root history empty with mode 0600" '[ ! -s "$FX/root/.bash_history" ] && [ "$(stat -c %a "$FX/root/.bash_history")" = 600 ]'
    check "apply: root authorized_keys removed" 'gone root/.ssh/authorized_keys'
    check "apply: SSH host keys, .pub and cert removed (default)" 'gone etc/ssh/ssh_host_ed25519_key etc/ssh/ssh_host_ed25519_key.pub etc/ssh/ssh_host_ed25519_key-cert.pub'
    check "apply: sshd_config and .bash_profile untouched" 'kept etc/ssh/sshd_config && grep -q profile "$FX/root/.bash_profile"'
    check "apply: no sudoers temp or backup files left" '! compgen -G "$FX/etc/sudoers.d/*.golden-*" >/dev/null && ! compgen -G "$FX/run/.sudoers-bak.*" >/dev/null'
    check "apply: rsyslog, journald stopped, audit disabled" 'called "^systemctl stop .*rsyslog" && called "^systemctl stop .*systemd-journald\\.service" && called "^auditctl -e 0"'
    check "apply: self-removal of /root/run" 'gone root/run'
    check "apply: powered off" 'called "^poweroff"'

    echo "== Repeat --apply (journald still stopped)"
    make_script; : > "$LOG"; apply_no_po
    check "repeat: exit code 0" '[ "$rc" -eq 0 ]'
    check "repeat: stopped journald is skipped, journalctl not called" 'has "not active): systemd-journald" && ! called "^journalctl"'
    check "repeat: no users left to remove" 'has "Regular local users to remove: none" && ! called "^userdel"'
    check "repeat: no host keys, no verification FAIL" '! compgen -G "$FX/etc/ssh/ssh_host_*" >/dev/null && ! has "  FAIL  "'
}

grp_sessions() {
    echo "== Active sessions and processes"
    active() { fresh; echo "alice pts/0" > "$STATE/who"; echo "7 5000 alice seat0" > "$STATE/sessions"; echo 4242 > "$STATE/procs_5000"; }
    active; blocked "active session" "Active session/process for 'alice'"
    active; go
    check "active session: dry-run exits 0 and warns" '[ "$rc" -eq 0 ] && has "--apply will block"'
    active; apply_no_po --terminate-user-sessions
    check "terminate: exit code 0, alice removed" '[ "$rc" -eq 0 ] && ! user alice'
    check "terminate: loginctl and pkill used" 'called "^loginctl terminate-user alice" && called "^pkill -TERM -u 5000"'
    active; STUB_UNKILLABLE=1 go --apply --terminate-user-sessions
    check "unkillable process: exit 1, alice kept" '[ "$rc" -eq 1 ] && user alice && kept home/alice root/.ssh/authorized_keys'
    check "unkillable process: SIGKILL tried, no poweroff" 'called "^pkill -KILL -u 5000" && ! called "^poweroff"'
    fresh; SUDO_USER=alice blocked "SUDO_USER" "matches SUDO_USER"
    fresh; SUDO_USER=alice blocked "SUDO_USER with --terminate-user-sessions" "matches SUDO_USER" --terminate-user-sessions
}

grp_procs_lock() {
    echo "== Regressions: real UID processes, pgrep errors, ancestor PID"
    fresh; echo 4243 > "$STATE/ruprocs_5000"
    blocked "process with target real UID only" "ruid-pids: [4243]"
    fresh; echo 4243 > "$STATE/ruprocs_5000"
    apply_no_po --terminate-user-sessions
    check "real UID process: pkill -U used, alice removed" '[ "$rc" -eq 0 ] && called "^pkill -TERM -U 5000" && [ ! -e "$STATE/ruprocs_5000" ] && ! user alice'
    fresh; STUB_PGREP_RC=2 blocked "pgrep error" "pgrep-euid-error(rc=2)"
    fresh; STUB_PGREP_RC=2 go --apply --terminate-user-sessions
    check "pgrep error with --terminate: exit 1, reported" '[ "$rc" -eq 1 ] && has "pgrep failed checking processes"'
    check "pgrep error with --terminate: nothing of the users removed" 'user alice && user bob && ! called "^userdel" && kept home/alice/.ssh/authorized_keys var/spool/cron/alice root/.ssh/authorized_keys'
    if [ "$RUNNER_UID" -ne 0 ]; then
        fresh
        printf 'owner:x:%s:%s::/home/owner:/bin/bash\n' "$RUNNER_UID" "$RUNNER_UID" >> "$FX/etc/passwd"
        printf 'UID_MIN 100\nUID_MAX 60000\n' > "$FX/etc/login.defs"
        blocked "ancestor process owner" "ancestor process"
    else
        echo "  SKIP: ancestor process owner check (tests run as root)"
    fi

    echo "== Regressions: busy flock"
    fresh; before="$(snapshot)"
    exec 9>"$FX/run/prepare-golden-image.lock"; flock -x 9
    apply_no_po
    exec 9>&-
    check "busy lock: exit code 1, message" '[ "$rc" -eq 1 ] && has "already running"'
    check "busy lock: nothing changed" '[ "$before" = "$(snapshot)" ]'
}

grp_ssh_guards_a() {
    echo "== Root SSH lockout guards (sshd -T: directives)"
    sshd_blocked "PermitRootLogin no" "PermitRootLogin is 'no'" "permitrootlogin no"
    sshd_blocked "forced-commands-only" "PermitRootLogin is 'forced-commands-only'" "permitrootlogin forced-commands-only"
    fresh; STUB_FAIL=sshd blocked "sshd -T failure" "sshd"
    sshd_blocked "DenyUsers root" "DenyUsers blocks root" "denyusers root"
    sshd_blocked "two DenyUsers lines" "DenyUsers blocks root" "denyusers alice" "denyusers root"
    sshd_blocked "DenyUsers !root *" "DenyUsers blocks root" "denyusers !root" "denyusers *"
    fresh; set_sshd "allowusers *" "allowusers !root"; apply_no_po
    check "AllowUsers * !root: allows root" '[ "$rc" -eq 0 ] && ! user alice'
    sshd_blocked "AllowUsers alice" "AllowUsers excludes root" "allowusers alice"
}

grp_ssh_guards_b() {
    echo "== Root SSH lockout guards (sshd -T: groups, auth, glob, R12)"
    fresh; sed -i 's/^wheel:x:10:alice$/wheel:x:10:root,alice/' "$FX/etc/group"
    set_sshd "denygroups wheel"; blocked "DenyGroups supplementary group wheel" "DenyGroups blocks root"
    fresh; sed -i 's/^wheel:x:10:alice$/wheel:x:10:root,alice/' "$FX/etc/group"
    set_sshd "allowgroups wheel"; apply_no_po
    check "AllowGroups supplementary group wheel: allows root" '[ "$rc" -eq 0 ] && ! user alice'
    fresh; rm -rf "$FX/etc/one-context.d"
    STUB_NO_ONECTX=1 blocked "no one-context" "no viable root SSH authentication"
    fresh; STUB_SSHD_ENABLED=masked blocked "sshd masked" "sshd.service is masked"
    fresh; rm -rf "$FX/etc/one-context.d"
    set_sshd "permitrootlogin yes" "pubkeyauthentication no" "passwordauthentication yes"
    sed -i 's#^root:!!:#root:$6$salt$hashroot:#' "$FX/etc/shadow"
    STUB_NO_ONECTX=1 apply_no_po
    check "root password path: guard passes without one-context" '[ "$rc" -eq 0 ] && has "pubkey_viable=0, password_viable=1" && ! user alice'
    mkdir -p "$W/globdir"; : > "$W/globdir/alice"; : > "$W/globdir/bob"
    cd "$W/globdir" || exit 1
    sshd_blocked "DenyUsers * (glob safety)" "DenyUsers blocks root" "denyusers *"
    fresh; apply_no_po --keep-users '*'
    check "KEEP_USERS='*': keeps nobody extra, alice and bob removed" '[ "$rc" -eq 0 ] && ! user alice && ! user bob'
    cd "$HERE" || exit 1
    fresh; set_opt REMOVE_LOCAL_USERS 0; set_opt REMOVE_ROOT_AUTHORIZED_KEYS 0; set_sshd "permitrootlogin no"
    blocked "both toggles 0, PermitRootLogin no (R12)" "PermitRootLogin is 'no'"
}

grp_accounts_poweroff() {
    echo "== Unsafe accounts, empty shell and UID range"
    fresh; echo 'toor:x:0:0::/root:/bin/bash' >> "$FX/etc/passwd"
    blocked "duplicate UID 0" "non-root account with UID 0"
    fresh; echo 'carol:x:5000:5000::/home/carol:/bin/bash' >> "$FX/etc/passwd"
    blocked "duplicate user UID" "Duplicate UID 5000"
    fresh; echo 'carol:x:5002:5002::/home/carol:' >> "$FX/etc/passwd"; echo data | put home/carol/data; apply_no_po
    check "empty shell regular user removed (B5)" '[ "$rc" -eq 0 ] && ! user carol && gone home/carol'
    fresh; sed -i 's#^root:x:0:0:root:/root:/bin/bash$#root:x:0:0:root:/root:#' "$FX/etc/passwd"; apply_no_po
    check "root with empty shell permitted" '[ "$rc" -eq 0 ] && user root'
    fresh; printf 'UID_MIN 5001\nUID_MAX 5001\n' > "$FX/etc/login.defs"; apply_no_po
    check "custom UID range: only bob removed" '[ "$rc" -eq 0 ] && user alice && user appsvc && ! user bob && kept home/alice/data'

    echo "== Power off"
    fresh; apply_no_po
    check "--no-poweroff: exit 0, not powered off, note printed" '[ "$rc" -eq 0 ] && ! called "^poweroff" && has "Power off skipped"'
    fresh; STUB_FAIL=poweroff go --apply
    check "failing poweroff: exit 1 and ERROR" '[ "$rc" -eq 1 ] && has "ERROR: poweroff"'
    check "failing poweroff: cleanup done, script already removed" 'gone root/run root/.ssh/authorized_keys && has "power off the VM manually"'
}

grp_audit_errors() {
    echo "== auditd modes"
    fresh; STUB_AUDIT=2 STUB_AUDIT_WRITE=1 apply_no_po
    check "immutable audit: exit code 0" '[ "$rc" -eq 0 ]'
    check "immutable audit: warning, no auditctl -e" 'has "immutable mode" && has "received new records" && ! called "^auditctl -e"'
    fresh; STUB_AUDIT=0 apply_no_po
    check "audit disabled: exit 0, no auditctl -e" '[ "$rc" -eq 0 ] && has "already disabled" && ! called "^auditctl -e"'
    fresh; STUB_AUDIT_WRITE=1 go --apply
    check "audit.log written while mutable: FAIL, exit 1" '[ "$rc" -eq 1 ] && has "FAIL  audit.log"'

    echo "== Failures keep root access and the script"
    fresh; STUB_FAIL=systemctl go --apply
    check "systemctl failure: exit 1 and ERROR" '[ "$rc" -eq 1 ] && has "ERROR: systemctl stop"'
    check "systemctl failure: root authorized_keys NOT removed" 'kept root/.ssh/authorized_keys && has "NOT removed (preserving SSH access)"'
    check "systemctl failure: script kept, no poweroff" 'kept root/run && ! called "^poweroff"'
    fresh; STUB_RECREATE_SHADOW=1 go --apply
    check "recreated shadow-: exit 1 with FAIL" '[ "$rc" -eq 1 ] && has "FAIL  account backups" && has "verification FAIL"'
    check "recreated shadow-: key and script kept, no poweroff" 'kept root/.ssh/authorized_keys root/run && ! called "^poweroff"'

    echo "== Missing components"
    fresh; rm -f "$BIN/dnf" "$BIN/auditctl"
    STUB_NO_RSYSLOG=1 STUB_NO_JOURNALD=1 STUB_NO_RANDOMSEED=1 go --apply
    check "missing components: exit code 0, no errors" '[ "$rc" -eq 0 ] && ! has "[ERROR]"'
    check "missing components: dnf, auditd, rsyslog, journald skipped" 'has "(not present): dnf" && has "(not present): auditd" && has "(not present): rsyslog" && has "(not present): systemd-journald"'
    check "missing components: cleanup done and self-removed" '[ ! -s "$FX/etc/machine-id" ] && gone root/run'
}

grp_settings_self() {
    echo "== Settings"
    with_opts REMOVE_LOCAL_USERS=0 -- "REMOVE_LOCAL_USERS=0: exit 0, users and homes kept" \
        '[ "$rc" -eq 0 ] && user alice && user bob && kept home/alice/.ssh/authorized_keys etc/sudoers.d/alice && ! called "^userdel"'
    with_opts REMOVE_ROOT_AUTHORIZED_KEYS=0 -- "REMOVE_ROOT_AUTHORIZED_KEYS=0: exit 0, key kept" \
        '[ "$rc" -eq 0 ] && kept root/.ssh/authorized_keys'
    with_opts CLEAN_NM_PROFILE=0 -- "CLEAN_NM_PROFILE=0: exit 0, profiles kept" \
        '[ "$rc" -eq 0 ] && kept etc/NetworkManager/system-connections/ens3.nmconnection etc/NetworkManager/system-connections/enp3s0.nmconnection'
    with_opts CLEAN_AIDE_DB=0 REMOVE_CIS_AUDIT=0 -- "CLEAN_AIDE_DB=0, REMOVE_CIS_AUDIT=0: both kept" \
        '[ "$rc" -eq 0 ] && kept var/lib/aide/aide.db.gz root/cis-audit/after.xml'
    with_opts REMOVE_SSH_HOST_KEYS=0 -- "REMOVE_SSH_HOST_KEYS=0: host keys, .pub and cert kept" \
        '[ "$rc" -eq 0 ] && kept etc/ssh/ssh_host_ed25519_key etc/ssh/ssh_host_ed25519_key.pub etc/ssh/ssh_host_ed25519_key-cert.pub'
    with_opts REMOVE_SELF=0 -- "REMOVE_SELF=0: script kept" \
        '[ "$rc" -eq 0 ] && kept root/run/prepare-golden-image.sh'
    for form in "--keep-users bob" "--keep-users=bob"; do
        fresh
        # shellcheck disable=SC2086
        apply_no_po $form
        check "$form: bob, home, key, sudo rule kept; alice removed" '[ "$rc" -eq 0 ] && user bob && ! user alice && kept home/bob/.ssh/id_ed25519 && grep -q "^bob " "$FX/etc/sudoers.d/90-mixed"'
    done

    echo "== Self-removal outside /root/run"
    build_fixture; RUNSCRIPT="$FX/opt/tools/prepare-golden-image.sh"; make_script
    echo keep > "$FX/opt/tools/other"; apply_no_po
    check "outside /root/run: only the script file removed" '[ "$rc" -eq 0 ] && gone opt/tools/prepare-golden-image.sh && kept opt/tools/other root/run'
    RUNSCRIPT="$FX/root/run/prepare-golden-image.sh"
}

grp_sudoers_a() {
    echo "== Regressions: sudoers"
    fresh
    printf 'alice ALL=(ALL) ALL\n#include /etc/sudoers.extra\n' > "$FX/etc/sudoers.d/alice"
    echo '#includedir /etc/sudoers.more' > "$FX/etc/sudoers.d/bob"
    apply_no_po
    check "#include: exit code 0" '[ "$rc" -eq 0 ]'
    check "#include: mixed drop-in kept, user rule stripped" 'grep -q "^#include " "$FX/etc/sudoers.d/alice" && ! grep -q "^alice " "$FX/etc/sudoers.d/alice"'
    check "#include: include-only drop-in named after user kept" 'grep -q "^#includedir " "$FX/etc/sudoers.d/bob"'

    for rule in 'alice,bob ALL=(ALL) ALL' 'alice ,bob ALL=(ALL) ALL' '#5000,bob ALL=(ALL) ALL'; do
        fresh; echo "$rule" > "$FX/etc/sudoers.d/team"; go --apply
        check "ambiguous '$rule': exit 1, no userdel for either" '[ "$rc" -eq 1 ] && has "ambiguous sudoers rule" && ! called "^userdel" && user alice && user bob'
        check "ambiguous '$rule': rule untouched, root key kept" 'grep -qxF "$rule" "$FX/etc/sudoers.d/team" && kept root/.ssh/authorized_keys'
    done

    fresh; echo '# alice,bob ALL=(ALL) ALL' > "$FX/etc/sudoers.d/comment"; apply_no_po
    check "commented user list does not block removal" '[ "$rc" -eq 0 ] && ! user alice && ! user bob && kept etc/sudoers.d/comment'

    fresh; echo 'alice ALL=(ALL) ALL' > "$FX/etc/sudoers"; apply_no_po
    check "/etc/sudoers with only alice rules kept and emptied" '[ "$rc" -eq 0 ] && kept etc/sudoers && ! grep -q "alice" "$FX/etc/sudoers"'

    fresh; printf 'User_Alias ADMINS = \\\n    alice\n' >> "$FX/etc/sudoers"; go --apply
    check "User_Alias: alice not passed to userdel, bob removed" '[ "$rc" -eq 1 ] && user alice && ! called "^userdel.* alice" && ! user bob'

    fresh; echo 'User_Alias ADMINS = #5000' >> "$FX/etc/sudoers"; go --apply
    check "User_Alias with #UID of alice: alice kept, bob removed" '[ "$rc" -eq 1 ] && user alice && ! user bob'

    # sudo does not continue a comment line, so the rule below it is active
    fresh; printf '# note \\\nalice,bob ALL=(ALL) ALL\n' > "$FX/etc/sudoers.d/note"; go --apply
    check "user list below a comment ending in a backslash: blocked" '[ "$rc" -eq 1 ] && user alice && user bob'
    fresh; printf '# note \\\nalice ALL=(ALL) ALL\n%%wheel ALL=(ALL) ALL\n' > "$FX/etc/sudoers.d/note"; apply_no_po
    check "rule below a comment ending in a backslash: stripped" '[ "$rc" -eq 0 ] && ! grep -q "^alice" "$FX/etc/sudoers.d/note" && grep -q "^%wheel" "$FX/etc/sudoers.d/note"'

    for rule in 'alice\\\nALL=(ALL) ALL' '\\\n alice ALL=(ALL) ALL' '#5000\\\nALL=(ALL) ALL' '"alice" ALL=(ALL) ALL'; do
        fresh; printf "$rule\n%%wheel ALL=(ALL) ALL\n" > "$FX/etc/sudoers.d/split"; apply_no_po
        check "rule '$rule' removed, %wheel kept" '[ "$rc" -eq 0 ] && [ "$(cat "$FX/etc/sudoers.d/split")" = "%wheel ALL=(ALL) ALL" ]'
    done

    fresh; echo 'bob host1, host2=(ALL) ALL' > "$FX/etc/sudoers.d/hosts"; apply_no_po
    check "host list of one user is not a user list: rule removed" '[ "$rc" -eq 0 ] && ! user bob && gone etc/sudoers.d/hosts'

    fresh; echo '#5000 ALL=(ALL) NOPASSWD:ALL' > "$FX/etc/sudoers.d/uidrule"; apply_no_po
    check "#UID sudoers rule removed for alice (5000)" '[ "$rc" -eq 0 ] && gone etc/sudoers.d/uidrule'

    fresh; printf 'alice ALL=(ALL) \\\n    NOPASSWD: /usr/bin/id\n%%wheel ALL=(ALL) ALL\n' > "$FX/etc/sudoers.d/90-cont"; apply_no_po
    check "multi-line sudoers rule stripped cleanly, %wheel kept" '[ "$rc" -eq 0 ] && ! grep -q "alice" "$FX/etc/sudoers.d/90-cont" && ! grep -q "/usr/bin/id" "$FX/etc/sudoers.d/90-cont" && grep -q "^%wheel " "$FX/etc/sudoers.d/90-cont"'
}

grp_sudoers_b() {
    echo "== Regressions: sudoers rollback"
    for mode in visudo visudo-full; do
        fresh
        cp "$FX/etc/sudoers.d/alice" "$GDIR/alice.orig"
        cp "$FX/etc/sudoers.d/90-mixed" "$GDIR/mixed.orig"
        STUB_FAIL=$mode go --apply
        check "$mode failure: exit 1" '[ "$rc" -eq 1 ]'
        check "$mode failure: both sudoers files unchanged" 'cmp_file "$GDIR/alice.orig" etc/sudoers.d/alice && cmp_file "$GDIR/mixed.orig" etc/sudoers.d/90-mixed'
        check "$mode failure: no usermod, userdel or groupdel" '! called "^(usermod|userdel|groupdel)"'
        check "$mode failure: .ssh and cron kept" 'kept home/alice/.ssh/authorized_keys home/bob/.ssh/id_ed25519 var/spool/cron/alice'
        check "$mode failure: no temp or backup files, root key kept" '! compgen -G "$FX/run/.sudoers-bak.*" >/dev/null && ! compgen -G "$FX/etc/sudoers.d/.tmp-clean.*" >/dev/null && ! compgen -G "$FX/etc/sudoers.d/*.golden-*" >/dev/null && kept root/.ssh/authorized_keys'
        if [ "$mode" = visudo ]; then
            check "visudo failure: reason reported" 'has "visudo validation failed"'
            check "visudo failure: bob not passed to userdel, home and rule kept" 'user bob && ! called "^userdel.* bob" && kept home/bob/data && grep -q "^bob " "$FX/etc/sudoers.d/90-mixed"'
            check "visudo failure: root key kept, no poweroff" 'kept root/.ssh/authorized_keys && ! called "^poweroff"'
        fi
    done
    check "visudo-full failure: rollback reported" 'has "rolling back"'

    fresh; echo 'alice ALL=(ALL) NOPASSWD: /usr/bin/ls' >> "$FX/etc/sudoers.d/90-mixed"
    cp "$FX/etc/sudoers.d/alice" "$GDIR/alice2.orig"
    cp "$FX/etc/sudoers.d/90-mixed" "$GDIR/mixed2.orig"
    STUB_FAIL_VISUDO_MATCH=90-mixed go --apply
    check "multi-file rollback: exit 1, BOTH files restored" '[ "$rc" -eq 1 ] && cmp_file "$GDIR/alice2.orig" etc/sudoers.d/alice && cmp_file "$GDIR/mixed2.orig" etc/sudoers.d/90-mixed'
    check "multi-file rollback: no usermod/userdel, no leftover temp files" '! called "^(usermod|userdel)" && ! compgen -G "$FX/etc/sudoers.d/*.golden-*" >/dev/null && kept root/.ssh/authorized_keys'
}

grp_homes_cron() {
    echo "== Regressions: userdel failure and unsafe homes (incl. // and symlink parent)"
    fresh; STUB_FAIL=userdel go --apply
    check "userdel failure: exit 1, accounts kept" '[ "$rc" -eq 1 ] && user alice && user bob'
    check "userdel failure: no fallback removal of homes" 'kept home/alice/data home/bob/data'
    check "userdel failure: no groupdel, root key kept, no poweroff" '! called "^groupdel" && kept root/.ssh/authorized_keys && ! called "^poweroff"'

    fresh
    printf '%s\n' \
        'carol:x:5002:5002::/var/lib/foo:/bin/bash' \
        'dave:x:5003:5003::/data/team:/bin/bash' \
        'teamsvc:x:5004:5004::/data/team/svc:/sbin/nologin' \
        'eve:x:5005:5005:://var/lib/bar:/bin/bash' \
        'frank:x:5006:5006::/home//alice:/bin/bash' >> "$FX/etc/passwd"
    put_all data var/lib/foo/data var/lib/bar/data data/team/data data/team/svc/data
    apply_no_po
    check "unsafe homes: accounts removed without userdel -r" '! user carol && ! user dave && ! user eve && ! user frank && called "^userdel -- carol" && called "^userdel -- dave" && called "^userdel -- eve" && called "^userdel -- frank"'
    check "unsafe home under /var kept" 'kept var/lib/foo/data var/lib/bar/data'
    check "home containing another home kept" 'kept data/team/data data/team/svc/data && user teamsvc'
    check "home with // overlapping alice kept" 'kept home/alice/data && called "^userdel -- alice"'
    check "unsafe homes: warnings, exit code 0" '[ "$rc" -eq 0 ] && has "Refusing to delete shared/overlapping"'

    fresh
    echo 'carol:x:5002:5002::/data/link/carol:/bin/bash' >> "$FX/etc/passwd"
    put_all data data/real/carol/data data/real/carol/.ssh/authorized_keys
    ln -s real "$FX/data/link"
    apply_no_po
    check "symlink parent: warning, exit 0" '[ "$rc" -eq 0 ] && has "symlink parent"'
    check "symlink parent: target data and .ssh kept" 'kept data/real/carol/data data/real/carol/.ssh/authorized_keys'
    check "symlink parent: userdel without -r" 'called "^userdel -- carol" && ! user carol'

    echo "== Regressions: cron.d and at spool by UID"
    fresh
    put_all '* * * * * alice true' etc/cron.d/alice etc/cron.d/byuid_job
    put_all job var/spool/at/a0000101 var/spool/at/.SEQ
    printf '%s\n%s\n' "$FX/etc/cron.d/byuid_job" "$FX/var/spool/at/a0000101" > "$STATE/uid_5000"
    apply_no_po
    check "cron.d (by name and UID) and at job removed; .SEQ kept" '[ "$rc" -eq 0 ] && gone etc/cron.d/alice etc/cron.d/byuid_job var/spool/at/a0000101 && kept var/spool/at/.SEQ'
}

# ---------------- Parallel Runner ----------------

TEST_GROUPS=(
    grp_cli grp_dryrun_apply_repeat grp_sessions grp_procs_lock
    grp_ssh_guards_a grp_ssh_guards_b grp_accounts_poweroff
    grp_audit_errors grp_settings_self grp_sudoers_a grp_sudoers_b grp_homes_cron
)

pids=()
rcs=()
for g in "${TEST_GROUPS[@]}"; do
    (
        GDIR="$W/$g"; FX="$GDIR/fx"; BIN="$GDIR/bin"; STATE="$GDIR/state"; LOG="$GDIR/stublog"
        RUNSCRIPT="$FX/root/run/prepare-golden-image.sh"
        mkdir -p "$GDIR"
        PASS=0; FAIL=0
        "$g" > "$GDIR/out" 2>&1
        printf '%d %d\n' "$PASS" "$FAIL" > "$GDIR/counts"
    ) &
    pids+=( "$!" )
done

for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then rcs[i]=0; else rcs[i]=$?; fi
done

TOTAL_PASS=0
TOTAL_FAIL=0
for i in "${!TEST_GROUPS[@]}"; do
    g="${TEST_GROUPS[$i]}"
    [ ! -f "$W/$g/out" ] || cat "$W/$g/out"
    if [ "${rcs[$i]}" -eq 0 ] && [ -s "$W/$g/counts" ] \
       && read -r gp gf < "$W/$g/counts" \
       && [[ "$gp" =~ ^[0-9]+$ && "$gf" =~ ^[0-9]+$ ]]; then
        TOTAL_PASS=$((TOTAL_PASS + gp))
        TOTAL_FAIL=$((TOTAL_FAIL + gf))
    else
        echo "  FAIL: group $g aborted (exit ${rcs[$i]})"
        TOTAL_FAIL=$((TOTAL_FAIL + 1))
    fi
done

echo
echo "TOTAL: PASS=$TOTAL_PASS FAIL=$TOTAL_FAIL"
[ "$TOTAL_FAIL" -eq 0 ]
