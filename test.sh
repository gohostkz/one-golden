#!/bin/bash
# Tests for prepare-golden-image.sh v1.8.0 and the OneContext extension on a fake AlmaLinux 10 + OpenNebula + CIS tree.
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
for tool in bash sh awk sed grep find rm truncate install chmod mv mkdir mktemp dirname basename \
            date cat sleep tr wc readlink realpath stat cp md5sum sort flock cmp ln tail head cut env touch; do
    path="$(type -P "$tool")" || { echo "missing tool: $tool" >&2; exit 1; }
    ln -s "$path" "$SAFE/$tool"
done
REAL_ID="$(type -P id)"
REAL_SED="$(type -P sed)"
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

DROPIN="etc/ssh/sshd_config.d/00-00-one-golden.conf"

set_sshd() {  # effective sshd -G lines; defaults added for omitted SSHD_POLICY keys
    local lines=() arg k d
    for d in "permitrootlogin no" "passwordauthentication no" "kbdinteractiveauthentication no" "pubkeyauthentication yes" "authenticationmethods publickey"; do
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
[[ " $* " == *" -G "* || " $* " == *" -T "* ]] || exit 2
want_dd=0
[[ " $* " != *" -dd "* ]] || want_dd=1
declare -A seen=() seen_file=()
out_lines=()
emit_file() {
    local f="$1"
    [ -f "$f" ] || return 0
    [ -z "${seen_file[$f]:-}" ] || return 0
    seen_file["$f"]=1
    [ "$want_dd" -eq 0 ] || printf 'debug2: load_server_config: filename %s\n' "$f" >&2
}
add_file() {
    local f="$1" line low k v tok in_match=0
    [ -f "$f" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        low="${line,,}"
        [[ "$low" =~ ^[[:space:]]*match([[:space:]=]|$) ]] && in_match=1
        [[ "$line" =~ ^[[:space:]]*([^[:space:]=]+)[[:space:]=]+(.+)$ ]] || continue
        k="${BASH_REMATCH[1],,}"; v="${BASH_REMATCH[2]}"
        v="${v%"${v##*[![:space:]]}"}"
        if [ "$k" = include ]; then
            local inc_pat inc_f
            for inc_pat in $v; do
                while IFS= read -r inc_f; do
                    [ -f "$inc_f" ] || continue
                    inc_files+=( "$inc_f" )
                done < <(compgen -G "${FX}${inc_pat}" || true)
            done
            continue
        fi
        [ "$in_match" -eq 0 ] || continue
        case "$k" in
            allowusers|denyusers|allowgroups|denygroups)
                for tok in $v; do out_lines+=( "$k $tok" ); done ;;
            *)
                [ "${v,,}" != prohibit-password ] || v=without-password   # as real sshd prints it
                [ -n "${seen[$k]:-}" ] || { seen[$k]=1; out_lines+=( "$k ${v,,}" ); } ;;
        esac
    done < "$f"
}
inc_files=()
add_file "$STATE/sshd_pre"
for df in "$FX"/etc/ssh/sshd_config.d/*.conf; do
    [ -f "$df" ] || continue
    emit_file "$df"
    add_file "$df"
done
if [ -f "$FX/etc/ssh/sshd_config" ]; then
    emit_file "$FX/etc/ssh/sshd_config"
    add_file "$FX/etc/ssh/sshd_config"
fi
for inc_f in "${inc_files[@]}"; do
    emit_file "$inc_f"
    add_file "$inc_f"
done
add_file "$STATE/sshd_t"
printf '%s\n' "${out_lines[@]}"
S
    stub systemctl <<'S'
case "$1" in
    cat)
        case "$2" in
            sshd.service)
                [ -z "${STUB_FAIL_SSHD_UNIT:-}" ] || exit 1
                if [ -f "$STATE/sshd_unit" ]; then
                    cat "$STATE/sshd_unit"
                else
                    printf '[Service]\nEnvironmentFile=-/etc/sysconfig/sshd\nExecStart=/usr/sbin/sshd -D $OPTIONS\n'
                fi ;;
            one-context*) [ -z "${STUB_NO_ONECTX:-}" ] || exit 1 ;;
            rsyslog.service) [ -z "${STUB_NO_RSYSLOG:-}" ] || exit 1 ;;
            systemd-journald*) [ -z "${STUB_NO_JOURNALD:-}" ] || exit 1 ;;
            systemd-random-seed.service) [ -z "${STUB_NO_RANDOMSEED:-}" ] || exit 1 ;;
        esac ;;
    is-enabled)
        u="${@: -1}"
        if [ "$u" = one-golden-aide-init.service ]; then [ -e "$STATE/enabled_$u" ] || exit 1
        else echo "${STUB_SSHD_ENABLED:-enabled}"; fi ;;
    enable) : > "$STATE/enabled_$2" ;;
    disable) rm -f "$STATE/enabled_$2" ;;
    start) shift; for u in "$@"; do rm -f "$STATE/stopped_$u"; done ;;
    poweroff) [ "${STUB_FAIL:-}" != poweroff ] || exit 1 ;;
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
    stub usermod <<'S'
case "$1" in
    -aG) u="${@: -1}"; sed -i -E "s/^($2:.*:)\$/\1$u/; t; s/^($2:.*)\$/\1,$u/" "$FX/etc/group" ;;
    -L) [ "$2" != root ] || { cp "$FX/etc/shadow" "$FX/etc/shadow-"; sed -i 's/^root:/root:!/' "$FX/etc/shadow"; } ;;
    -U) sed -i 's/^root:!/root:/' "$FX/etc/shadow" ;;
esac
S
    stub gpasswd <<< 'sed -i -E "/^$3:/s/(:|,)$2(,|\$)/\1/; /^$3:/s/,\$//" "$FX/etc/group"'
    stub groupadd <<< 'echo "${@: -1}:x:990:" >> "$FX/etc/group"'
    stub getent <<'S'
[ "$1" != passwd ] || [ -n "$2" ] || exit 1
grep "^$2:" "$FX/etc/$1"
S
    stub id <<'S'
case "$1" in
    -u) echo 0 ;;
    -nG) u="${@: -1}"; echo "$u $(awk -F: -v u="$u" '{ n = split($4, m, ","); for (i = 1; i <= n; i++) if (m[i] == u) printf "%s ", $1 }' "$FX/etc/group")" ;;
esac
S
    # The final stage really runs here, in place of a separate unit
    stub systemd-run <<'S'
[ "${STUB_FAIL:-}" != systemd-run ] || exit 1
bash "${@: -1}"; echo "$?" > "$STATE/final_rc"
S
    stub ps <<< '[ ! -s "$STATE/tty_pid" ] || { kill -0 "$(cat "$STATE/tty_pid")" 2>/dev/null && echo "$(cat "$STATE/tty_pid") pts/7 bash"; }; echo "1 ? systemd"; echo "2 tty1 agetty"'
    stub wall <<< 'exit 0'
    stub sync <<< 'exit 0'
    stub fstrim <<< 'exit 1'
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
    # Step 10 edits /etc/hosts with sed, after logs and backups are cleaned: used to recreate traces
    stub sed <<S
if [[ "\$*" == *one-contextd* ]]; then   # step 10
    [ -z "\${STUB_RECREATE_SHADOW:-}" ] || echo pw > "\$FX/etc/shadow-"
    [ -z "\${STUB_AUDIT_WRITE:-}" ] || echo record >> "\$FX/var/log/audit/audit.log"
    [ -z "\${STUB_CORRUPT_SSHD:-}" ] || echo "permitrootlogin yes" > "\$STATE/sshd_pre"
fi
exec $REAL_SED "\$@"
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
    mkdir -p "$FX/etc/ssh/sshd_config.d"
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
        var/spool/postfix/maildrop/7FF9610 var/spool/postfix/deferred/A/AB12 var/spool/postfix/pid/master.pid \
        var/spool/mail/root var/lib/systemd/coredump/core.x var/lib/one-context/tmp/script-output.log \
        root/.cache/x root/one-golden-1.7.0.tar.gz root/.local/share/fish/fish_history root/.bash_history-01234.tmp \
        etc/hostname etc/resolv.conf \
        var/tmp/oscap.x/f tmp/oscap.y tmp/user-file tmp/.X11-unix/X0 tmp/systemd-private-x/f
    put var/spool/cron/alice <<< '* * * * * true'
    put var/lib/systemd/linger/alice <<< ''
    put etc/hosts <<< $'127.0.0.1 localhost\n192.0.2.5 old.example old  # one-contextd'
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
    # The extension next to the script, isolated in the same way
    rm -rf "$(dirname "$dst")/one-context"
    cp -r "$HERE/one-context" "$(dirname "$dst")/one-context"
    for f in "$(dirname "$dst")"/one-context/{install-patch.sh,loc-23-one-golden-access}; do
        sed -i "s#^ROOT_PREFIX=\"\"#ROOT_PREFIX=\"$FX\"#" "$f"
        grep -qF "ROOT_PREFIX=\"$FX\"" "$f" || { echo "ABORT: could not isolate $f" >&2; exit 1; }
    done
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
    check "$desc: no destructive command ran" '! called "^(userdel|usermod|dnf|systemctl (poweroff|stop)|systemd-run|pkill|loginctl terminate)"'
}

# Like blocked, but the check runs after the extension is installed: only that may be new
refused() {  # $1 = description, $2 = expected message
    local desc="$1" msg="$2" before; before="$(snapshot | grep -vE 'one-golden|/usr/local|/etc/systemd|/etc/one-context.d |/var/lib |/etc |/usr |/etc/group|^\. ')"
    go --apply
    check "$desc: exit code 1, reason reported" '[ "$rc" -eq 1 ] && has "$msg" && has "nothing was deleted"'
    check "$desc: sshd files and everything else unchanged" '[ "$before" = "$(snapshot | grep -vE "one-golden|/usr/local|/etc/systemd|/etc/one-context.d |/var/lib |/etc |/usr |/etc/group|^\. ")" ]'
    check "$desc: no drop-in, no destructive command" 'gone "$DROPIN" && ! called "^(userdel|usermod|dnf|systemctl (poweroff|stop)|systemd-run|pkill)"'
}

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
    check "--help: exit code 0 and help text" '[ "$rc" -eq 0 ] && has "Golden image preparation" && has "--keep-users"'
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
    check "dry-run: no mutating command ran" '! called "^(userdel|usermod|groupdel|dnf|journalctl|pkill|systemctl (stop|enable|poweroff)|systemd-run|groupadd|kill|loginctl terminate)"'
    check "dry-run: mentions planned poweroff" 'has "would close all sessions"'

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
    check "apply: drop-in is exactly the policy of the extension" 'cmp_file <(bash "$HERE/one-context/loc-23-one-golden-access" policy) "$DROPIN" && [ "$(stat -c %a "$FX/$DROPIN")" = 600 ]'
    check "apply: extension installed and enabled" 'cmp -s "$FX/etc/one-context.d/loc-23-one-golden-access" "$FX/usr/local/lib/one-golden/loc-23-one-golden-access" && [ -x "$FX/etc/one-context.d/loc-23-one-golden-access" ] && [ -e "$STATE/enabled_one-golden-aide-init.service" ]'
    check "apply: group sshusers created" 'grep -q "^sshusers:" "$FX/etc/group"'
    check "apply: mail queues, root mailbox, core dumps, one-context output removed" 'gone var/spool/postfix/maildrop/7FF9610 var/spool/postfix/deferred/A var/spool/mail/root var/lib/systemd/coredump/core.x var/lib/one-context/tmp/script-output.log && kept var/spool/postfix/maildrop var/spool/postfix/pid/master.pid'
    check "apply: root cache, tarball, nested and temporary histories removed" 'gone root/.cache root/one-golden-1.7.0.tar.gz root/.local/share/fish/fish_history root/.bash_history-01234.tmp'
    check "apply: old hostname, name servers and one-context hosts entry removed" 'gone etc/hostname && [ ! -s "$FX/etc/resolv.conf" ] && [ "$(cat "$FX/etc/hosts")" = "127.0.0.1 localhost" ]'
    check "apply: no sudoers temp or backup files left" '! compgen -G "$FX/etc/sudoers.d/*.golden-*" >/dev/null && ! compgen -G "$FX/run/.sudoers-bak.*" >/dev/null'
    check "apply: rsyslog, journald stopped" 'called "^systemctl stop .*rsyslog" && called "^systemctl stop .*systemd-journald\\.service"'
    check "apply: self-removal of /root/run" 'gone root/run'
    check "apply: powered off by the final stage" 'called "^systemctl poweroff --force" && [ "$(cat "$STATE/final_rc")" = 0 ]'

    echo "== Repeat --apply (journald still stopped)"
    make_script; : > "$LOG"; : > "$STATE/stopped_systemd-journald.service"; apply_no_po
    check "repeat: exit code 0" '[ "$rc" -eq 0 ]'
    check "repeat: stopped journald is skipped, journalctl not called" 'has "not active): systemd-journald" && ! called "^journalctl"'
    check "repeat: no users left to remove" 'has "Regular local users to remove: none" && ! called "^userdel"'
    check "repeat: no host keys, no verification FAIL" '! compgen -G "$FX/etc/ssh/ssh_host_*" >/dev/null && ! has "  FAIL  "'
}

grp_sessions() {
    echo "== Active sessions and processes"
    active() { fresh; echo "alice pts/0" > "$STATE/who"; echo "7 5000 alice seat0" > "$STATE/sessions"; echo 4242 > "$STATE/procs_5000"; }
    active; go
    check "active session: dry-run exits 0, warns, alice kept" '[ "$rc" -eq 0 ] && has "--apply terminates it" && user alice && ! called "^pkill"'
    active; set_opt TERMINATE_USER_SESSIONS 0; blocked "active session with TERMINATE_USER_SESSIONS=0" "Active session/process for 'alice'"
    active; apply_no_po
    check "terminate: exit code 0, alice removed" '[ "$rc" -eq 0 ] && ! user alice'
    check "terminate: loginctl and pkill used" 'called "^loginctl terminate-user alice" && called "^pkill -TERM -u 5000"'
    active; STUB_UNKILLABLE=1 go --apply
    check "unkillable process: exit 1, alice kept" '[ "$rc" -eq 1 ] && user alice && kept home/alice root/.ssh/authorized_keys'
    check "unkillable process: SIGKILL tried, no poweroff" 'called "^pkill -KILL -u 5000" && ! called "^systemctl poweroff"'
    fresh; SUDO_USER=alice blocked "SUDO_USER" "matches SUDO_USER"
    check "SUDO_USER message hints systemd-run" 'has "systemd-run"'
    active; apply_no_po --terminate-user-sessions
    check "--terminate-user-sessions is still accepted" '[ "$rc" -eq 0 ] && ! user alice'
}

grp_procs_lock() {
    echo "== Regressions: real UID processes, pgrep errors, ancestor PID"
    fresh; echo 4243 > "$STATE/ruprocs_5000"
    apply_no_po
    check "real UID process: reported" 'has "ruid-pids: [4243]"'
    check "real UID process: pkill -U used, alice removed" '[ "$rc" -eq 0 ] && called "^pkill -TERM -U 5000" && [ ! -e "$STATE/ruprocs_5000" ] && ! user alice'
    fresh; STUB_PGREP_RC=2 blocked "pgrep error" "pgrep-euid-error(rc=2)"
    fresh; STUB_PGREP_RC=2 go --apply
    check "pgrep error: exit 1, reported" '[ "$rc" -eq 1 ] && has "pgrep failed checking processes"'
    check "pgrep error: nothing of the users removed" 'user alice && user bob && ! called "^userdel" && kept home/alice/.ssh/authorized_keys var/spool/cron/alice root/.ssh/authorized_keys'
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

grp_ssh_policy_a() {
    echo "== SSH policy: compliant, drop-in creation, dry-run, repeat"
    fresh
    sed -i '/^\(alice\|bob\):/d' "$FX/etc/passwd"
    put etc/ssh/sshd_config.d/00-complianceascode-hardening.conf <<< 'PermitRootLogin no'
    apply_no_po
    check "policy already met + no users: exit code 0" '[ "$rc" -eq 0 ]'
    check "policy already met: CIS drop-in untouched" 'grep -qxF "PermitRootLogin no" "$FX/etc/ssh/sshd_config.d/00-complianceascode-hardening.conf"'

    fresh
    set_sshd "permitrootlogin yes" "passwordauthentication yes" "kbdinteractiveauthentication yes" "pubkeyauthentication no"
    before="$(snapshot)"; go
    check "policy unmet dry-run: exit code 0" '[ "$rc" -eq 0 ]'
    check "policy unmet dry-run: nothing changed, drop-in not created" '[ "$before" = "$(snapshot)" ]'
    check "policy unmet dry-run: mentions planned drop-in" 'has "00-00-one-golden.conf"'

    fresh
    set_sshd "permitrootlogin yes" "passwordauthentication yes" "kbdinteractiveauthentication yes" "pubkeyauthentication no"
    put etc/ssh/sshd_config.d/00-complianceascode-hardening.conf <<< 'PermitRootLogin yes'
    apply_no_po
    check "policy unmet apply: exit code 0, users removed" '[ "$rc" -eq 0 ] && ! user alice && ! user bob'
    check "policy unmet apply: drop-in created with mode 0600" '[ -f "$FX/$DROPIN" ] && [ "$(stat -c %a "$FX/$DROPIN")" = 600 ]'
    check "policy unmet apply: conflicting CIS line commented out, no active one left" \
        'grep -q "^# one-golden.*PermitRootLogin yes$" "$FX/etc/ssh/sshd_config.d/00-complianceascode-hardening.conf" && ! grep -qi "^PermitRootLogin" "$FX/etc/ssh/sshd_config.d/00-complianceascode-hardening.conf"'
    check "policy unmet apply: no FAIL, sshd not reloaded" '! has "  FAIL  " && ! called "^systemctl (reload|restart).*sshd"'

    make_script; : > "$LOG"
    cp "$FX/$DROPIN" "$GDIR/dropin.orig"
    apply_no_po
    check "repeat with drop-in: exit code 0, drop-in unchanged" '[ "$rc" -eq 0 ] && cmp_file "$GDIR/dropin.orig" "$DROPIN" && ! has "  FAIL  "'
    check "repeat: nothing installed or backed up twice" 'has "already installed" && has "SSH policy is already in effect" && [ "$(ls "$FX/var/lib/one-golden/backup")" = $'"'"'0001\n0002'"'"' ] && [ "$(grep -c one-golden, "$FX/etc/ssh/sshd_config.d/00-complianceascode-hardening.conf")" = 1 ]'

    fresh
    printf 'X11Forwarding yes\nAllowGroups root wheel\nAllowUsers bob\nPermitRootLogin yes\nPubkeyAuthentication yes\n' | put etc/ssh/sshd_config.d/10-ssh-access.conf
    printf 'PasswordAuthentication yes\nChallengeResponseAuthentication yes\nInclude /etc/ssh/sshd_config.d/*.conf\n' | put etc/ssh/sshd_config
    go
    check "conflicts dry-run: both files reported" 'has "comment out in $FX/etc/ssh/sshd_config.d/10-ssh-access.conf:" && has "comment out in $FX/etc/ssh/sshd_config:" && has "    AllowGroups root wheel"'
    apply_no_po
    check "AllowGroups root wheel, AllowUsers, lines above Include: exit 0" '[ "$rc" -eq 0 ] && ! has "  FAIL  "'
    check "conflicts commented, other lines kept" '[ "$(grep -v "^#" "$FX/etc/ssh/sshd_config.d/10-ssh-access.conf")" = $'"'"'X11Forwarding yes\nPubkeyAuthentication yes'"'"' ] && [ "$(grep -v "^#" "$FX/etc/ssh/sshd_config")" = "Include /etc/ssh/sshd_config.d/*.conf" ]'
    PATH="$BIN:$SAFE" bash "$FX/root/run/one-context/install-patch.sh" rollback > "$GDIR/rb" 2>&1; rc=$?
    check "rollback: sshd files are the original ones" '[ "$rc" -eq 0 ] && gone "$DROPIN" && grep -qx "AllowGroups root wheel" "$FX/etc/ssh/sshd_config.d/10-ssh-access.conf" && grep -qx "PasswordAuthentication yes" "$FX/etc/ssh/sshd_config"'
    PATH="$BIN:$SAFE" bash "$FX/root/run/one-context/install-patch.sh" rollback > "$GDIR/rb" 2>&1; rc=$?
    check "second rollback: extension removed" '[ "$rc" -eq 0 ] && gone etc/one-context.d/loc-23-one-golden-access usr/local/sbin/one-golden-patch etc/systemd/system/one-golden-aide-init.service && [ -z "$(ls "$FX/var/lib/one-golden/backup")" ]'

    fresh; printf 'Include /etc/ssh/extra.conf\n' >> "$FX/etc/ssh/sshd_config"
    printf 'AllowGroups SSHUSERS\n' | put etc/ssh/sshd_config.d/10-ssh-access.conf
    go
    check "AllowGroups in another letter case is a conflict" 'has "    AllowGroups SSHUSERS"'

    fresh; put etc/ssh/sshd_config.d/00-complianceascode-hardening.conf <<< 'PermitRootLogin yes'
    set_sshd "permitrootlogin yes" "passwordauthentication yes" "kbdinteractiveauthentication yes" "pubkeyauthentication yes"
    STUB_FAIL=poweroff go --apply
    check "failed final stage: root stays closed over SSH, sshd runs with the policy" '! has "PermitRootLogin=" && ! called "PermitRootLogin|recovery" && grep -qx "PermitRootLogin no" "$FX/$DROPIN" && called "^systemctl start sshd.service"'
    fresh; sed -i 's/^root:[^:]*:/root:$y$hash:/' "$FX/etc/shadow"; go
    check "root with a password: no warning about the console" '! has "no usable password"'
    sed -i 's/^root:[^:]*:/root:!!:/' "$FX/etc/shadow"; go
    check "root without a password: warning about the console" 'has "root has no usable password"'
    fresh; put etc/ssh/sshd_config.d/10-ssh-access.conf <<< 'AllowGroups root wheel'; go --apply
    check "finished image: no backup of the sshd files, extension backup kept" '[ "$rc" -eq 0 ] && [ "$(ls "$FX/var/lib/one-golden/backup")" = 0001 ]'

    fresh
    STUB_CORRUPT_SSHD=1 go --apply
    check "policy corrupted mid-run: verify FAIL, exit 1" '[ "$rc" -eq 1 ] && has "  FAIL  " && has "SSH policy"'
    check "policy corrupted mid-run: key and script kept, no poweroff" 'kept root/.ssh/authorized_keys root/run && ! called "^systemctl poweroff"'
}

grp_ssh_policy_b() {
    echo "== SSH policy: rollback, Match, pre-flight guards, warnings"
    fresh; echo "permitrootlogin yes" > "$STATE/sshd_pre"
    refused "policy overridden from an unknown place" "cannot enforce the SSH policy"

    fresh; printf 'Match User root\n    PermitRootLogin yes\n' >> "$FX/etc/ssh/sshd_config"
    refused "Match User root with policy directive" "Match"

    fresh; printf 'Match User root\n    "Include" /etc/ssh/extra.conf\n' >> "$FX/etc/ssh/sshd_config"
    refused "Match with a quoted Include" "Match"
    check "refused: extension and its backups are undone too" 'gone etc/one-context.d/loc-23-one-golden-access && [ -z "$(ls "$FX/var/lib/one-golden/backup")" ]'

    fresh; printf 'Match Group wheel\n    PasswordAuthentication=yes\n' | put etc/ssh/sshd_config.d/50-match.conf
    refused "Match Group wheel with PasswordAuthentication=" "Match"

    fresh; printf 'Match all\n    "ChallengeResponseAuthentication" "yes"\n' | put etc/ssh/sshd_config.d/50-match.conf
    refused "Match all with quoted ChallengeResponseAuthentication" "Match"

    fresh
    printf 'Match User bob\n    X11Forwarding no\n' | put etc/ssh/sshd_config.d/10-match.conf
    printf 'PermitRootLogin no\n' | put etc/ssh/sshd_config.d/20-global.conf
    apply_no_po
    check "harmless Match + per-file reset: exit 0, users removed" '[ "$rc" -eq 0 ] && ! user alice && ! user bob'

    fresh; STUB_FAIL=sshd blocked "sshd -G failure" "sshd"
    fresh; rm -rf "$FX/etc/one-context.d"; STUB_NO_ONECTX=1 blocked "no one-context" "one-context"
    fresh; STUB_SSHD_ENABLED=masked blocked "sshd masked" "sshd.service is masked"

    fresh; set_sshd "allowgroups wheel"
    refused "AllowGroups from an unknown place" "Other SSH access lists are in effect"
    fresh; set_sshd "denyusers bob"; apply_no_po
    check "DenyUsers: warning, exit 0" '[ "$rc" -eq 0 ] && has "sshd refuses some users" && has "denyusers bob"'
    fresh; rm -rf "$FX/root/run/one-context"; blocked "no extension next to the script" "The OneContext extension is missing"

    fresh; apply_no_po --keep-users '*'
    check "KEEP_USERS='*': keeps nobody extra, alice and bob removed" '[ "$rc" -eq 0 ] && ! user alice && ! user bob'

    fresh; set_opt REMOVE_LOCAL_USERS 0; set_opt REMOVE_ROOT_AUTHORIZED_KEYS 0
    rm -rf "$FX/etc/one-context.d"; STUB_NO_ONECTX=1 blocked "both toggles 0, no one-context" "one-context"
}

grp_ssh_policy_c() {
    echo "== SSH policy: sshd -G -dd (symlinks, Include, Match repeat, pre-existing drop-in)"
    fresh
    printf 'Match User root\n    PermitRootLogin yes\n' | put etc/ssh_extra/r.conf
    ln -s "$FX/etc/ssh_extra/r.conf" "$FX/etc/ssh/sshd_config.d/99-link.conf"
    refused "symlinked drop-in with Match User root" "Match block"

    fresh
    printf 'Match User root\n    PermitRootLogin yes\n' | put etc/ssh_extra/r.conf
    printf '\nInclude /etc/ssh_extra/*.conf\n' >> "$FX/etc/ssh/sshd_config"
    refused "custom Include with Match User root" "Match block"

    fresh
    printf 'PermitRootLogin yes\n' | put etc/ssh_extra/r.conf
    printf '\nMatch User root\n    Include /etc/ssh_extra/r.conf\n' >> "$FX/etc/ssh/sshd_config"
    refused "Include inside Match block" "Match block"

    fresh
    printf 'Match User root\n    PermitRootLogin no\n    PasswordAuthentication no\n' | put etc/ssh/sshd_config.d/50-repeat.conf
    apply_no_po
    check "Match repeating policy values: exit 0, users removed" '[ "$rc" -eq 0 ] && ! user alice && ! user bob'

    fresh
    printf 'PermitRootLogin yes\n' | put "$DROPIN"
    chmod 0644 "$FX/$DROPIN"
    apply_no_po
    check "drop-in without our marker: replaced, original in the backup" '[ "$rc" -eq 0 ] && grep -qx "PermitRootLogin no" "$FX/$DROPIN" && grep -qx "PermitRootLogin yes" "$FX/var/lib/one-golden/backup/0002/files/$DROPIN"'

    fresh
    set_sshd "passwordauthentication yes"
    printf '# Written by one-golden\nPermitRootLogin yes\nPasswordAuthentication yes\n' | put "$DROPIN"
    chmod 0644 "$FX/$DROPIN"
    apply_no_po
    check "own drop-in edited by hand: rewritten with the policy, mode 0600" '[ "$rc" -eq 0 ] && grep -qx "PermitRootLogin no" "$FX/$DROPIN" && ! grep -q yes$ <(grep -v Pubkey "$FX/$DROPIN") && [ "$(stat -c %a "$FX/$DROPIN")" = 600 ]'

    fresh
    rm -rf "$FX/etc/ssh/sshd_config.d"
    apply_no_po
    check "valid image without sshd_config.d: exit 0, users removed" '[ "$rc" -eq 0 ] && ! user alice && ! user bob'

    fresh
    printf 'Match User root\n    SkeyAuthentication yes\n' | put etc/ssh/sshd_config.d/50-skey.conf
    refused "Match with SkeyAuthentication" "Match block"

    for opts in 'OPTIONS="-o PermitRootLogin=yes"' 'OPTIONS="-f /etc/ssh/alt"'; do
        fresh
        printf '%s\n' "$opts" | put etc/sysconfig/sshd
        refused "sysconfig sshd $opts" "sshd start options can override the SSH policy"
    done

    fresh
    printf 'OPTIONS="-4 --foo"\n' | put etc/sysconfig/sshd
    apply_no_po
    check "sysconfig sshd OPTIONS=-4 --foo: exit 0, users removed" '[ "$rc" -eq 0 ] && ! user alice && ! user bob'

    fresh
    printf '[Service]\nExecStart=/usr/sbin/sshd -D -o PermitRootLogin=yes\n' > "$STATE/sshd_unit"
    refused "sshd.service ExecStart with -o" "sshd start options can override the SSH policy"

    fresh
    printf '[Service]\nEnvironmentFile=-/root/sshd-opts\nExecStart=/usr/sbin/sshd -D $OPTIONS\n' > "$STATE/sshd_unit"
    refused "sshd.service extra EnvironmentFile" "sshd start options can override the SSH policy"

    fresh
    STUB_FAIL_SSHD_UNIT=1 refused "unreadable sshd.service unit" "Cannot read the sshd.service unit"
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
    check "--no-poweroff: exit 0, not powered off, script kept, not called a finished image" '[ "$rc" -eq 0 ] && ! called "^systemctl poweroff|^systemd-run" && has "NOT a finished image" && kept root/run'
    check "--no-poweroff: logging daemons started again" 'called "^systemctl start .*systemd-journald" && [ ! -e "$STATE/stopped_systemd-journald.service" ]'
    fresh; sed -i 's/^root:!!:/root:$y$hash:/' "$FX/etc/shadow"; STUB_FAIL=poweroff go --apply --lock-root-password
    check "failing poweroff: script and root password are back" 'kept root/run/prepare-golden-image.sh root/run/one-context/install-patch.sh && grep -q "^root:\$y" "$FX/etc/shadow"'
    check "failing poweroff: reported, VM is not called an image" '[ "$(cat "$STATE/final_rc")" = 1 ] && has "ERROR: systemctl poweroff" && has "NOT a finished image"'
}

grp_audit_errors() {
    echo "== auditd"
    fresh; STUB_AUDIT_WRITE=1 go --apply
    check "audit.log written after cleaning: FAIL, exit 1" '[ "$rc" -eq 1 ] && has "FAIL  audit.log"'
    check "failure: logging daemons started again, no final stage" 'called "^systemctl start .*systemd-journald" && has "started again" && ! called "^systemd-run"'

    echo "== Final stage"
    fresh; go --apply
    check "final stage: everything verified twice" '[ "$rc" -eq 0 ] && [ "$(grep -c "PASS  root shell history" <<< "$out")" = 2 ] && called "^sync"'
    fresh; sleep 300 & disown; echo "$!" > "$STATE/tty_pid"; go --apply
    check "final stage: process with a terminal is killed" '[ "$(cat "$STATE/final_rc")" = 0 ] && ! kill -0 "$(cat "$STATE/tty_pid")" 2>/dev/null'
    fresh
    stub ps <<< 'echo rm-rf >> "$FX/root/.bash_history"; mkdir -p "$FX/var/spool/postfix/maildrop"; echo m > "$FX/var/spool/postfix/maildrop/NEW"; echo x > "$FX/var/log/wtmp"; echo "2 tty1 agetty"'
    go --apply
    check "final stage: traces written by closing sessions are removed" '[ "$(cat "$STATE/final_rc")" = 0 ] && [ ! -s "$FX/root/.bash_history" ] && [ ! -s "$FX/var/log/wtmp" ] && gone var/spool/postfix/maildrop/NEW && called "^systemctl poweroff --force"'
    fresh
    stub sync <<< 'exit 0'
    stub wall <<< 'exit 0'
    stub ps <<< 'echo "permitrootlogin yes" > "$STATE/sshd_pre"; echo "2 tty1 agetty"'
    go --apply
    check "final stage: failed verification keeps the VM on" '[ "$(cat "$STATE/final_rc")" = 1 ] && ! called "^systemctl poweroff" && has "NOT a finished image" && called "^systemctl start sshd" && kept root/.ssh/authorized_keys root/run'
    fresh; STUB_FAIL=systemd-run go --apply
    check "final stage cannot start: root key and script kept" 'kept root/.ssh/authorized_keys root/run'
    check "final stage cannot start: exit 1, no poweroff" '[ "$rc" -eq 1 ] && ! called "^systemctl poweroff" && has "ERROR: systemd-run"'

    echo "== Root password"
    fresh; sed -i 's/^root:!!:/root:$y$hash:/' "$FX/etc/shadow"; apply_no_po
    check "root password: warning, kept by default" '[ "$rc" -eq 0 ] && has "root has a password" && grep -q "^root:\$y" "$FX/etc/shadow"'
    make_script; go --apply --lock-root-password
    check "--lock-root-password: locked and verified" '[ "$rc" -eq 0 ] && grep -q "^root:!" "$FX/etc/shadow" && has "PASS  root password is locked" && gone etc/shadow-'

    echo "== Failures keep root access and the script"
    fresh; STUB_FAIL=systemctl go --apply
    check "systemctl failure: exit 1 and ERROR" '[ "$rc" -eq 1 ] && has "ERROR: systemctl stop"'
    check "systemctl failure: root authorized_keys NOT removed" 'kept root/.ssh/authorized_keys && has "authorized_keys are kept"'
    check "systemctl failure: script kept, no poweroff" 'kept root/run && ! called "^systemctl poweroff"'
    fresh; STUB_RECREATE_SHADOW=1 go --apply
    check "recreated shadow-: exit 1 with FAIL" '[ "$rc" -eq 1 ] && has "FAIL  account backups" && has "verification FAIL"'
    check "recreated shadow-: key and script kept, no poweroff" 'kept root/.ssh/authorized_keys root/run && ! called "^systemctl poweroff"'

    echo "== Missing components"
    fresh; rm -f "$BIN/dnf"
    STUB_NO_RSYSLOG=1 STUB_NO_JOURNALD=1 STUB_NO_RANDOMSEED=1 go --apply
    check "missing components: exit code 0, no errors" '[ "$rc" -eq 0 ] && ! has "[ERROR]"'
    check "missing components: dnf, auditd, rsyslog, journald skipped" 'has "(not present): dnf" && has "(not running): auditd" && has "(not present): rsyslog" && has "(not present): systemd-journald"'
    check "missing components: cleanup done and self-removed" '[ ! -s "$FX/etc/machine-id" ] && gone root/run'
}

grp_settings_self() {
    echo "== Settings"
    with_opts REMOVE_LOCAL_USERS=0 -- "REMOVE_LOCAL_USERS=0: exit 0, users and homes kept" \
        '[ "$rc" -eq 0 ] && user alice && user bob && kept home/alice/.ssh/authorized_keys etc/sudoers.d/alice && grep -q "^sshusers:.*alice" "$FX/etc/group" && grep -q "^sshusers:.*bob" "$FX/etc/group" && ! called "^userdel"'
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
        check "$form: bob, home, key, sudo rule kept; alice removed" '[ "$rc" -eq 0 ] && user bob && grep -q "^sshusers:.*bob" "$FX/etc/group" && ! user alice && kept home/bob/.ssh/id_ed25519 && grep -q "^bob " "$FX/etc/sudoers.d/90-mixed"'
    done

    echo "== Self-removal outside /root/run"
    build_fixture; RUNSCRIPT="$FX/opt/tools/prepare-golden-image.sh"; make_script
    echo keep > "$FX/opt/tools/other"; go --apply
    check "outside /root/run: only the script and the extension removed" '[ "$rc" -eq 0 ] && gone opt/tools/prepare-golden-image.sh opt/tools/one-context && kept opt/tools/other root/run'
    build_fixture; RUNSCRIPT="$FX/root/one-golden-1.7.0/prepare-golden-image.sh"; make_script; go --apply
    check "unpacked release under /root: whole directory removed" '[ "$rc" -eq 0 ] && gone root/one-golden-1.7.0'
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
            check "visudo failure: root key kept, no poweroff" 'kept root/.ssh/authorized_keys && ! called "^systemctl poweroff"'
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
    check "userdel failure: no groupdel, root key kept, no poweroff" '! called "^groupdel" && kept root/.ssh/authorized_keys && ! called "^systemctl poweroff"'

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

grp_extension() {
    echo "== OneContext extension: loc-23-one-golden-access"
    ctx() {  # NAME=VALUE... : one contextualization
        out="$(env -i PATH="$BIN:$SAFE" HOME=/ "$@" bash "$FX/root/run/one-context/loc-23-one-golden-access" local 2>&1)"; rc=$?
    }
    # shellcheck disable=SC2329  # used inside check expressions
    rule() { cat "$FX/etc/sudoers.d/one-context" 2>/dev/null; }
    fresh; rm -f "$FX/root/.ssh/authorized_keys"
    ctx USERNAME=alice
    check "defaults: sudo with a password, mode 0440" '[ "$rc" -eq 0 ] && [ "$(rule)" = "alice ALL=(ALL) ALL" ] && [ "$(stat -c %a "$FX/etc/sudoers.d/one-context")" = 440 ]'
    check "defaults: user in sshusers, root closed" 'grep -q "^sshusers:.*alice" "$FX/etc/group" && grep -qx "PermitRootLogin no" "$FX/$DROPIN" && grep -qx "AllowGroups sshusers" "$FX/$DROPIN"'
    check "defaults: active sshd reloaded" 'called "^systemctl reload sshd"'
    : > "$LOG"; before="$(snapshot)"; ctx USERNAME=alice
    check "same context again: nothing changed, no reload" '[ "$rc" -eq 0 ] && [ "$before" = "$(snapshot)" ] && ! called "reload|usermod|groupadd"'
    ctx USERNAME=alice USERNAME_SUDO_NOPASSWD=yes
    check "USERNAME_SUDO_NOPASSWD=yes" '[ "$(rule)" = "alice ALL=(ALL) NOPASSWD:ALL" ]'
    ctx USERNAME=alice USERNAME_SUDO_NOPASSWD=true
    check "unknown value counts as NO and is reported" '[ "$rc" -eq 1 ] && [ "$(rule)" = "alice ALL=(ALL) ALL" ] && has "must be YES or NO"'
    ctx USERNAME=alice USERNAME_SUDO=NO USERNAME_SUDO_NOPASSWD=YES
    check "USERNAME_SUDO=NO wins: no rule" '[ "$rc" -eq 0 ] && gone etc/sudoers.d/one-context'
    ctx USERNAME=alice GRANT_SUDO=NO
    check "GRANT_SUDO=NO is still honoured" 'gone etc/sudoers.d/one-context'
    ctx USERNAME=alice GRANT_SUDO=NO USERNAME_SUDO=YES
    check "USERNAME_SUDO wins over GRANT_SUDO" '[ "$(rule)" = "alice ALL=(ALL) ALL" ]'
    sed -i 's/^alice:[^:]*:/alice:*:/' "$FX/etc/shadow"; ctx USERNAME=alice
    check "no password: reported, no fallback to NOPASSWD" '[ "$rc" -eq 1 ] && has "has no password" && [ "$(rule)" = "alice ALL=(ALL) ALL" ]'
    printf 'own key\n' | put root/.ssh/authorized_keys
    # State left by 1.7.0 with SSH_PERMIT_ROOT=YES
    printf '%s\n' 'own key' '# --- BEGIN one-golden SSH_PERMIT_ROOT keys ---' k1 k2 '# --- END one-golden SSH_PERMIT_ROOT keys ---' | put root/.ssh/authorized_keys
    sed -i '/^sshusers:/s/$/,root/' "$FX/etc/group"; sed -i 's/^PermitRootLogin no/PermitRootLogin prohibit-password/' "$FX/$DROPIN"
    ctx USERNAME=bob SSH_PERMIT_ROOT=YES SSH_PUBLIC_KEY=$'k1\nk2'
    check "SSH_PERMIT_ROOT=YES: ignored and reported, root closed" '[ "$rc" -eq 1 ] && has "not supported any more" && grep -qx "PermitRootLogin no" "$FX/$DROPIN" && ! grep -q "^sshusers:.*root" "$FX/etc/group"'
    check "update from 1.7.0: keys of root from the context removed, own key kept" '[ "$(cat "$FX/root/.ssh/authorized_keys")" = "own key" ]'
    before="$(snapshot)"; ctx USERNAME=bob SSH_PERMIT_ROOT=NO SSH_PUBLIC_KEY=$'k1\nk2'
    check "SSH_PERMIT_ROOT=NO: no error, nothing changed" '[ "$rc" -eq 0 ] && [ "$before" = "$(snapshot)" ]'
    ctx USERNAME=root SSH_PUBLIC_KEY=k1
    check "USERNAME=root: root closed, reported" '[ "$rc" -eq 1 ] && has "nobody can log in" && grep -qx "PermitRootLogin no" "$FX/$DROPIN" && ! grep -q "^sshusers:.*root" "$FX/etc/group"'
    for name in 'ALL' '%wheel' 'a b' $'x ALL=(ALL) NOPASSWD:ALL\nbob' ghost; do
        rm -f "$FX/etc/sudoers.d/one-context"; echo stale > "$FX/etc/sudoers.d/one-context"; ctx USERNAME="$name"
        check "USERNAME '${name//$'"'"'\n'"'"'/|}': refused, no sudo rule" '[ "$rc" -eq 1 ] && gone etc/sudoers.d/one-context'
    done
    ctx
    check "no USERNAME: reported, no sudo rule" '[ "$rc" -eq 1 ] && has "nobody can log in" && gone etc/sudoers.d/one-context'
    echo "# edited" >> "$FX/$DROPIN"; cp "$FX/$DROPIN" "$GDIR/keep"; ctx USERNAME=bob STUB_FAIL=sshd
    check "sshd rejects the configuration: previous drop-in restored" '[ "$rc" -eq 1 ] && cmp_file "$GDIR/keep" "$DROPIN" && has "is restored"'
    ctx USERNAME=bob STUB_FAIL=visudo
    check "visudo rejects the rule: no rule left" '[ "$rc" -eq 1 ] && gone etc/sudoers.d/one-context'
    before="$(snapshot)"; out="$(PATH="$BIN:$SAFE" bash "$FX/root/run/one-context/loc-23-one-golden-access" online)"
    check "other context stages do nothing" '[ "$before" = "$(snapshot)" ]'
    check "policy of the script and of the extension are the same" '[ "$(PATH="$SAFE" bash -c "$(sed -n "/^SSH_GROUP=/,/^    .*PubkeyAuth/p" "$SRC"); printf \"%s\n\" \"\${SSHD_POLICY[@]}\"")" = "$(bash "$HERE/one-context/loc-23-one-golden-access" policy | grep -v "^#")" ]'

    echo "== OneContext extension: installer"
    fresh; put etc/one-context.d/loc-21-set-ssh-group <<< 'legacy'
    patch() { out="$(PATH="$BIN:$SAFE" bash "${P:-$FX/root/run/one-context/install-patch.sh}" "$@" 2>&1)"; rc=$?; }
    patch verify; check "verify before install: exit 1" '[ "$rc" -eq 1 ]'
    patch install; check "install: exit 0, old loc-21 replaced" '[ "$rc" -eq 0 ] && gone etc/one-context.d/loc-21-set-ssh-group'
    patch verify; check "verify: exit 0" '[ "$rc" -eq 0 ]'
    before="$(snapshot)"; patch install; check "install again: nothing changed" '[ "$rc" -eq 0 ] && [ "$before" = "$(snapshot)" ]'
    echo damaged >> "$FX/etc/one-context.d/loc-23-one-golden-access"
    P="$FX/usr/local/lib/one-golden/install-patch.sh"; patch verify; check "verify finds a changed file" '[ "$rc" -eq 1 ] && has "loc-23-one-golden-access"'
    patch install; check "repair from the installed copy" '[ "$rc" -eq 0 ] && ! grep -q damaged "$FX/etc/one-context.d/loc-23-one-golden-access"'
    patch rollback; patch rollback
    check "rollback to the start: old loc-21 is back, extension gone" '[ "$rc" -eq 0 ] && kept etc/one-context.d/loc-21-set-ssh-group && gone etc/one-context.d/loc-23-one-golden-access usr/local/lib/one-golden/install-patch.sh'
}

# ---------------- Parallel Runner ----------------

TEST_GROUPS=(
    grp_cli grp_dryrun_apply_repeat grp_sessions grp_procs_lock
    grp_ssh_policy_a grp_ssh_policy_b grp_ssh_policy_c grp_accounts_poweroff
    grp_audit_errors grp_settings_self grp_sudoers_a grp_sudoers_b grp_homes_cron grp_extension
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
