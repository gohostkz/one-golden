#!/bin/bash
# Golden image preparation for AlmaLinux 10. Version 1.5.1.
#
# Without arguments: dry-run, prints what would be done, changes nothing.
# Apply cleanup:     bash /root/run/prepare-golden-image.sh --apply
# Skip power off:    bash /root/run/prepare-golden-image.sh --apply --no-poweroff
# Terminate procs:   bash /root/run/prepare-golden-image.sh --apply --terminate-user-sessions
# Keep users:        bash /root/run/prepare-golden-image.sh --apply --keep-users u1,u2
# Help:              bash /root/run/prepare-golden-image.sh --help
#
# Removes regular local users (except root, system/service accounts, and KEEP_USERS)
# along with their home dirs, SSH keys, cron/at jobs, and individual sudo rules.
# Removes SSH host keys (/etc/ssh/ssh_host_*; set REMOVE_SSH_HOST_KEYS=0 to keep),
# /var/lib/systemd/credential.secret, /root/.ssh/id_*, and /root/.ssh/known_hosts*.
# Guarantees root SSH access before making changes (fail-closed pre-flight).
# Kept by default: PermitRootLogin, PasswordAuthentication, one-context, CONTEXT ISO, hostname, rpmdb.
#
# Order: pre-flight (root/SSH/sessions) -> local user removal -> dnf clean ->
# journald rotate/vacuum -> stop daemons -> journals -> /var/log & login DBs ->
# /tmp & /var/tmp -> artifacts & histories -> account backups & dnf history ->
# network/entropy/AIDE/machine-id -> root history -> verification ->
# late root authorized_keys removal -> self-removal -> poweroff.
#
# Exit codes: 0 = clean and verified, 1 = error or verification FAIL, 2 = bad argument.
# NOTE: On poweroff failure, cleanup and self-removal have already completed; power off manually.

# shellcheck disable=SC2329  # helper functions are invoked indirectly via verify_fn
set -u
set -o pipefail

VERSION="1.5.1"

# Path prefix (always empty on real hosts; overridden ONLY in test.sh's isolated copy)
ROOT_PREFIX=""

# Settings (1 = do it, 0 = skip)
REMOVE_LOCAL_USERS=1           # remove regular local users (except root and system/service accounts)
TERMINATE_USER_SESSIONS=0      # terminate active sessions/processes of target users (--terminate-user-sessions sets 1)
KEEP_USERS=""                  # comma- or space-separated extra usernames to keep (--keep-users sets this)
REMOVE_CIS_AUDIT=1             # remove /root/cis-audit (OpenSCAP reports and scripts)
CLEAN_NM_PROFILE=1             # remove all /etc/NetworkManager/system-connections/*.nmconnection profiles
CLEAN_AIDE_DB=1                # remove the AIDE database (reinitialise on clones)
REMOVE_SELF=1                  # after a successful cleanup remove this script (and /root/run if inside it)
REMOVE_ROOT_AUTHORIZED_KEYS=1  # remove /root/.ssh/authorized_keys (after verification passes)
REMOVE_SSH_HOST_KEYS=1         # 1 removes /etc/ssh/ssh_host_* so clones regenerate unique keys; 0 keeps them
POWEROFF=1                     # power off after a clean, verified run (--no-poweroff sets 0)

# Sanitize PATH on real hosts (do not override test harness PATH when ROOT_PREFIX is set)
if [ -z "$ROOT_PREFIX" ]; then
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
fi

APPLY=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --apply)                   APPLY=1 ;;
        --no-poweroff)             POWEROFF=0 ;;
        --terminate-user-sessions) TERMINATE_USER_SESSIONS=1 ;;
        --keep-users|--keep-users=*)
            if [ "$1" = "--keep-users" ]; then
                shift
                _ku_val="${1-}"
            else
                _ku_val="${1#--keep-users=}"
            fi
            if [ -z "$_ku_val" ] || [[ "$_ku_val" == -* ]]; then
                echo "Missing or invalid value for --keep-users (expected comma-separated usernames)" >&2
                exit 2
            fi
            KEEP_USERS="${KEEP_USERS:+$KEEP_USERS,}$_ku_val"
            ;;
        -h|--help)
            sed -n '2,/^$/p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown argument: $1 (expected --apply, --no-poweroff, --terminate-user-sessions, --keep-users <list>, or --help)" >&2
            exit 2
            ;;
    esac
    shift
done

# Resolve the script directory physically (before any directory changes or self-removal)
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd -P)" || {
    echo "Cannot resolve the script directory" >&2
    exit 1
}
SCRIPT_PATH="${SCRIPT_DIR}/$(basename -- "$0")"

if [ "$(id -u)" -ne 0 ]; then
    echo "Must run as root" >&2
    exit 1
fi

# Single-instance lock during --apply. The lock file lives on tmpfs and is never removed:
# deleting it after close would let a third process lock a new inode next to a waiting one.
if [ "$APPLY" -eq 1 ]; then
    exec 9>"${ROOT_PREFIX}/run/prepare-golden-image.lock" || {
        echo "Cannot open lock file ${ROOT_PREFIX}/run/prepare-golden-image.lock" >&2
        exit 1
    }
    if ! flock -n 9; then
        echo "Another instance of prepare-golden-image.sh is already running" >&2
        exit 1
    fi
fi

FAILED=0
VERIFY_FAILED=0
PREFLIGHT_FAILED=0
AUDIT_IMMUTABLE=0
TARGET_USERS=()           # entries: "uname:uid:gid:home:shell"
REMOVED_USERS=()          # snapshot of TARGET_USERS taken before removal (used by verification)
PRESERVED_USERS=()        # entries: "uname:uid:gid:home:shell"
PRESERVED_SERVICE_HIGH=() # preserved accounts shown in the report
PRESERVED_SNAPSHOT=""     # PRESERVED_USERS as text, compared again during verification
PURGE_DESC=()             # descriptions of purged items, re-checked in step 11
PURGE_SETS=()             # newline-separated absolute patterns for each PURGE_DESC entry
SUDO_EDITED=()            # sudoers files changed for the current user (rolled back on failure)

# Shared find predicates (used for cleanup and for verification)
LOG_ARCHIVE_PRED=( -name '*.gz' -o -name '*.xz' -o -name '*.bz2' -o -regex '.*\.[0-9]+$' -o -name '*-20[0-9][0-9][01][0-9][0-3][0-9]*' )
HISTORY_PRED=( -name .bash_history -o -name .zsh_history -o -name .sh_history -o -name .python_history -o -name .mysql_history -o -name .psql_history -o -name .viminfo -o -name .lesshst -o -name .wget-hsts )
TMP_KEEP_PRED=( ! -name 'systemd-private-*' ! -name .X11-unix ! -name .ICE-unix ! -name .font-unix ! -name .XIM-unix ! -name lost+found )
# A sudoers line is active unless it is a comment; "#include", "@include" and "#<uid>" rules are active
SUDO_ACTIVE_RE='^[[:space:]]*([^#[:space:]]|[#@]include(dir)?[[:space:]]|#[0-9]+([[:space:]]|$))'

ts() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
log_info()  { printf '[%s] [INFO] %s\n' "$(ts)" "$*"; }
log_warn()  { printf '[%s] [WARN] %s\n' "$(ts)" "$*"; }
log_error() { printf '[%s] [ERROR] %s\n' "$(ts)" "$*" >&2; }

step() { echo; echo "== $*"; }

# Count a failure that stops the current operation (apply and dry-run alike)
fail() {
    log_error "ERROR: $*"
    FAILED=$((FAILED + 1))
}

# Count a pre-flight problem (blocks --apply before any change)
pfail() {
    log_error "$*"
    PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
}

has_errors() { [ $((FAILED + VERIFY_FAILED)) -gt 0 ]; }

# Execute argv directly (no bash -c / eval) in apply mode, or print it in dry-run mode
act_cmd() {
    local rendered="" a
    for a in "$@"; do
        printf -v rendered '%s%q ' "$rendered" "$a"
    done
    rendered="${rendered% }"
    if [ "$APPLY" -eq 1 ]; then
        echo "+ $rendered"
        if ! "$@"; then
            fail "$rendered"
            return 1
        fi
    else
        echo "  [dry-run] $rendered"
    fi
    return 0
}

# find(1) inside a real directory (missing or symlinked directories are skipped)
find_in() {
    local d="$1"
    shift
    [ -d "$d" ] && [ ! -L "$d" ] || return 0
    act_cmd find "$d" "$@"
}

# Verify wrapper: runs a command with its arguments (dry-run only prints the check)
verify_fn() {
    local desc="$1"
    shift
    if [ "$APPLY" -eq 0 ]; then
        echo "  [dry-run] check: $desc"
        return 0
    fi
    if "$@"; then
        echo "  PASS  $desc"
        return 0
    fi
    echo "  FAIL  $desc"
    VERIFY_FAILED=$((VERIFY_FAILED + 1))
    return 1
}

# Escape glob metacharacters so a literal file name can be passed to purge
glob_escape() {
    printf '%s' "$1" | sed -e 's/[][*?\\]/\\&/g'
}

# Existing paths that match the absolute patterns, one per line (no word splitting)
purge_expand() {
    local pat path
    for pat in "$@"; do
        path="${ROOT_PREFIX}${pat}"
        case "$pat" in
            *[\*\?\[\\]*) compgen -G "$path" || true ;;
            *) path_is_absent "$path" || printf '%s\n' "$path" ;;
        esac
    done
}

# Remove everything matching the absolute patterns and record them for step 11.
# Usage: purge "description" PATTERN...
purge() {
    local desc="$1" path
    shift
    PURGE_DESC+=( "$desc" )
    PURGE_SETS+=( "$(printf '%s\n' "$@")" )
    while IFS= read -r path; do
        act_cmd rm -rf --one-file-system -- "$path"
    done < <(purge_expand "$@")
}

# Expand recorded set $1 again: nothing may be left
purge_verify() {
    local left
    local -a patterns=()
    mapfile -t patterns <<< "${PURGE_SETS[$1]}"
    left="$(purge_expand "${patterns[@]}")"
    [ -n "$left" ] || return 0
    printf '    still present: %s\n' "$left"
    return 1
}

# Truncate one file without following symlinks
truncate_file_safe() {
    local f="$1"
    if [ -L "$f" ]; then
        fail "refusing to truncate symlink: $f"
        return 1
    fi
    act_cmd truncate -s 0 -- "$f"
}

# Verify helpers
path_is_absent() {
    [ ! -e "$1" ] && [ ! -L "$1" ]
}

file_exists_and_empty() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ ! -s "$1" ]
}

# Verify that no file matches the find expression below DIR (find errors count as failure)
no_matching_files() {
    local dir="$1" out
    shift
    [ -d "$dir" ] || return 0
    out="$(find "$dir" "$@" -print -quit 2>/dev/null)" || return 1
    [ -z "$out" ]
}

# Every path is absent, an empty regular file or an empty directory (a symlink fails)
all_empty_or_absent() {
    local p
    for p in "$@"; do
        if path_is_absent "$p" || file_exists_and_empty "$p"; then
            continue
        fi
        [ -d "$p" ] && [ ! -L "$p" ] || return 1
        no_matching_files "$p" -mindepth 1 -maxdepth 1 || return 1
    done
    return 0
}

# Normalize KEEP_USERS into a lookup check (no glob expansion)
is_in_keep_users() {
    local target="$1" entry
    local -a keep_arr=()
    IFS=', ' read -ra keep_arr <<< "$KEEP_USERS"
    for entry in "${keep_arr[@]}"; do
        [ -n "$entry" ] || continue
        [ "$entry" = "$target" ] && return 0
    done
    return 1
}

# Validate a POSIX/Linux username (rejects option-like names and metacharacters)
is_valid_username() {
    [[ "$1" =~ ^[a-z_][a-z0-9_.-]*\$?$ ]] && [ "${#1}" -le 32 ]
}

# Non-login shells. An empty shell means /bin/sh (a login shell), so it is NOT listed here.
is_nologin_shell() {
    case "$1" in
        /sbin/nologin|/usr/sbin/nologin|/bin/false|/usr/bin/false|/sbin/halt|/sbin/shutdown|/bin/sync)
            return 0 ;;
        *)
            return 1 ;;
    esac
}

# Read an integer setting from /etc/login.defs
read_login_defs_val() {
    local key="$1" default="$2" val=""
    local file="${ROOT_PREFIX}/etc/login.defs"
    if [ -r "$file" ]; then
        val="$(awk -v k="$key" '$1 == k && $2 ~ /^[0-9]+$/ { v = $2 } END { print v }' "$file" 2>/dev/null || true)"
    fi
    printf '%s' "${val:-$default}"
}

# System directories that must never be deleted as a user home
is_protected_path() {
    case "$1" in
        /|/home|/root|/root/*|/etc|/etc/*|/usr|/usr/*|/var|/var/*|/bin|/bin/*|/sbin|/sbin/*|\
        /lib|/lib/*|/lib64|/lib64/*|/boot|/boot/*|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*|\
        /run|/run/*|/tmp|/tmp/*|/opt|/srv|/mnt|/media)
            return 0 ;;
    esac
    return 1
}

# Decide whether a user's home directory may be deleted.
# Rules: plain absolute path; its real path (realpath -m, which resolves symlinks, "." and "..")
# equals the path itself; not a protected system path; not equal to, inside or above another
# user's home; no mount point at or below it (any mountinfo read error counts as unsafe).
is_safe_user_home() {
    local uname="$1" home="$2" clean base canon conflict mrc=0

    if ! [[ "$home" =~ ^(/[A-Za-z0-9._@+-]+)+/?$ ]]; then
        log_warn "Refusing unusual home path for '$uname': $home"
        return 1
    fi
    clean="${home%/}"
    if is_protected_path "$clean"; then
        log_warn "Refusing protected home directory for '$uname': $clean"
        return 1
    fi

    base="$(realpath -m -- "${ROOT_PREFIX:-/}")" || return 1
    base="${base%/}"
    canon="$(realpath -m -- "${ROOT_PREFIX}${clean}")" || { log_warn "Cannot resolve home for '$uname': $clean"; return 1; }
    if [ "$canon" != "${base}${clean}" ]; then
        log_warn "Refusing home directory with symlink parent or non-canonical path for '$uname': $clean"
        return 1
    fi

    if ! conflict="$(awk -F: -v u="$uname" -v h="$clean" '
        $1 != u {
            p = $6
            gsub(/\/+/, "/", p)
            sub(/\/$/, "", p)
            if (p != "" && (p == h || index(p, h "/") == 1 || index(h, p "/") == 1)) c++
        }
        END { print c + 0 }' "${ROOT_PREFIX}/etc/passwd" 2>/dev/null)"; then
        log_warn "Cannot verify home uniqueness for '$uname': $clean"
        return 1
    fi
    if [ "${conflict:-1}" -gt 0 ]; then
        log_warn "Refusing to delete shared/overlapping home directory for '$uname': $clean"
        return 1
    fi

    # Exit 0 = a mount point at or below the path, 1 = none, anything else = unreadable (fail closed)
    awk -v d="$canon" '$5 == d || index($5, d "/") == 1 { found = 1 } END { exit !found }' \
        /proc/self/mountinfo 2>/dev/null || mrc=$?
    if [ "$mrc" -eq 0 ]; then
        log_warn "Refusing home directory containing a mount point for '$uname': $clean"
        return 1
    fi
    if [ "$mrc" -ne 1 ]; then
        log_warn "Cannot read /proc/self/mountinfo to check home directory of '$uname': $clean"
        return 1
    fi
    return 0
}

# OpenNebula one-context: the component is present (this does not prove the CONTEXT ISO carries SSH_PUBLIC_KEY)
has_one_context() {
    if [ -d "${ROOT_PREFIX}/etc/one-context.d" ] || [ -f "${ROOT_PREFIX}/usr/sbin/one-contextd" ]; then
        return 0
    fi
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl cat one-context.service >/dev/null 2>&1 || systemctl cat one-context-local.service >/dev/null 2>&1
}

# Root has a usable password hash (not empty, not locked, not "x")
root_has_usable_password() {
    local shadow="${ROOT_PREFIX}/etc/shadow" hash
    [ -r "$shadow" ] || return 1
    hash="$(awk -F: '$1 == "root" { print $2; exit }' "$shadow" 2>/dev/null || true)"
    case "$hash" in
        ""|"x"|"*"|"!"*) return 1 ;;
        *) return 0 ;;
    esac
}

# Effective sshd configuration for a temporary host key and root's connection context.
# Any failure (no sshd, broken configuration) returns 1, which the caller treats as fail-closed.
sshd_dump() {
    local kdir key out rc=0
    kdir="$(mktemp -d)" || return 1
    key="${kdir}/key"
    if ! ssh-keygen -q -t ed25519 -N '' -f "$key" >/dev/null 2>&1; then
        rm -rf -- "$kdir"
        return 1
    fi
    out="$(sshd -T -h "$key" -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null)" || rc=$?
    rm -rf -- "$kdir"
    [ "$rc" -eq 0 ] || return 1
    printf '%s\n' "$out"
}

# Values of one keyword in sshd -T output (list keywords print one element per line)
sshd_get() {
    awk -v k="$1" '$1 == k { print $2 }' <<< "$2"
}

# list_match LIST NAME...: 0 if a positive element matches any NAME. Negated elements ("!x") are
# ignored: they never match on their own and do not cancel other entries. "@host" is dropped.
list_match() {
    local list="$1" e pat n
    shift
    while IFS= read -r e; do
        [ -n "$e" ] || continue
        [[ "$e" == !* ]] && continue
        pat="${e%%@*}"
        for n in "$@"; do
            # shellcheck disable=SC2053
            [[ "$n" == $pat ]] && return 0
        done
    done <<< "$list"
    return 1
}

ssh_fail() {
    log_error "Root SSH check: $*"
    return 1
}

# Guarantee root SSH access before destructive changes and during final verification.
# Uses only sshd -T output; an unreadable or failing sshd configuration is an error.
check_root_ssh_access() {
    local mode="$1" passwd_file="${ROOT_PREFIX}/etc/passwd"
    local r_uid r_shell sshd_state conf permit_root pubkey_auth pass_auth list
    local pubkey_viable=0 pass_viable=0 one_context=no
    local -a root_groups=()

    # 1. root account
    [ -r "$passwd_file" ] || { ssh_fail "cannot read $passwd_file"; return 1; }
    IFS=: read -r _ _ r_uid _ _ _ r_shell <<< "$(awk -F: '$1 == "root" { print; exit }' "$passwd_file")"
    [ -n "$r_uid" ] || { ssh_fail "'root' account missing from $passwd_file"; return 1; }
    [ "$r_uid" = "0" ] || { ssh_fail "'root' does not have UID 0 (found: $r_uid)"; return 1; }
    if is_nologin_shell "$r_shell"; then
        ssh_fail "'root' has non-login shell ($r_shell)"
        return 1
    fi

    # 2. sshd.service must not be disabled or masked
    if command -v systemctl >/dev/null 2>&1; then
        sshd_state="$(systemctl is-enabled sshd.service 2>/dev/null || true)"
        case "$sshd_state" in
            disabled|masked|masked-runtime) ssh_fail "sshd.service is $sshd_state"; return 1 ;;
        esac
    fi

    # 3. Effective sshd settings
    if ! conf="$(sshd_dump)"; then
        ssh_fail "sshd -T failed (sshd missing or configuration invalid)"
        return 1
    fi
    permit_root="$(sshd_get permitrootlogin "$conf")"
    pubkey_auth="$(sshd_get pubkeyauthentication "$conf")"
    pass_auth="$(sshd_get passwordauthentication "$conf")"
    case "$permit_root" in
        yes|prohibit-password|without-password) ;;
        *) ssh_fail "PermitRootLogin is '$permit_root' (not allowing interactive root login)"; return 1 ;;
    esac

    read -ra root_groups <<< "$(id -Gn root 2>/dev/null)"
    [ "${#root_groups[@]}" -gt 0 ] || { ssh_fail "cannot list groups of root"; return 1; }
    if list_match "$(sshd_get denyusers "$conf")" root; then
        ssh_fail "DenyUsers blocks root"
        return 1
    fi
    if list_match "$(sshd_get denygroups "$conf")" "${root_groups[@]}"; then
        ssh_fail "DenyGroups blocks root"
        return 1
    fi
    list="$(sshd_get allowusers "$conf")"
    if [ -n "$list" ] && ! list_match "$list" root; then
        ssh_fail "AllowUsers excludes root"
        return 1
    fi
    list="$(sshd_get allowgroups "$conf")"
    if [ -n "$list" ] && ! list_match "$list" "${root_groups[@]}"; then
        ssh_fail "AllowGroups excludes root"
        return 1
    fi

    # 4. At least one viable authentication method must remain after cleanup
    if has_one_context; then
        one_context=yes
    fi
    if [ "$pubkey_auth" = "yes" ]; then
        if [ "$one_context" = yes ]; then
            pubkey_viable=1
        elif [ "$REMOVE_ROOT_AUTHORIZED_KEYS" -eq 0 ] && [ -s "${ROOT_PREFIX}/root/.ssh/authorized_keys" ]; then
            pubkey_viable=1
        fi
    fi
    if [ "$pass_auth" = "yes" ] && [ "$permit_root" = "yes" ] && root_has_usable_password; then
        pass_viable=1
    fi
    if [ "$pubkey_viable" -eq 0 ] && [ "$pass_viable" -eq 0 ]; then
        ssh_fail "no viable root SSH authentication method would remain (PermitRootLogin=$permit_root, PubkeyAuthentication=$pubkey_auth, PasswordAuthentication=$pass_auth, REMOVE_ROOT_AUTHORIZED_KEYS=$REMOVE_ROOT_AUTHORIZED_KEYS, one-context=$one_context)"
        return 1
    fi

    if [ "$mode" = "preflight" ]; then
        log_info "Root SSH access guarantee: OK (PermitRootLogin=$permit_root, pubkey_viable=$pubkey_viable, password_viable=$pass_viable)"
    fi
    return 0
}

# Classify local accounts into TARGET_USERS and PRESERVED_USERS
discover_local_users() {
    TARGET_USERS=()
    PRESERVED_USERS=()
    PRESERVED_SERVICE_HIGH=()

    local passwd_file="${ROOT_PREFIX}/etc/passwd"
    if [ ! -r "$passwd_file" ]; then
        pfail "Cannot read $passwd_file"
        return 1
    fi

    local uid_min uid_max line uname _pw uid gid _gecos home shell row
    local -A uid_counts=()
    local -a rows=()
    uid_min="$(read_login_defs_val UID_MIN 1000)"
    uid_max="$(read_login_defs_val UID_MAX 60000)"

    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        case "$line" in \#*) continue ;; esac
        IFS=: read -r uname _pw uid gid _gecos home shell <<< "$line"
        if ! [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]]; then
            log_warn "Skipping malformed passwd entry: $uname"
            continue
        fi
        uid=$((10#$uid))   # "01000" and "1000" are the same UID
        gid=$((10#$gid))
        if [ "$uid" -eq 0 ] && [ "$uname" != "root" ]; then
            pfail "Unexpected non-root account with UID 0: '$uname' (aborting for safety)"
        fi
        uid_counts["$uid"]=$(( ${uid_counts["$uid"]:-0} + 1 ))
        rows+=( "${uname}:${uid}:${gid}:${home}:${shell}" )
    done < "$passwd_file"

    for row in "${rows[@]}"; do
        IFS=: read -r uname uid gid home shell <<< "$row"
        if [ "$uid" -eq 0 ] || [ "$uid" -lt "$uid_min" ] || [ "$uid" -gt "$uid_max" ] \
            || [ "$uname" = "root" ] || [ "$uname" = "nobody" ] || [ "$uname" = "nfsnobody" ]; then
            PRESERVED_USERS+=( "$row" )
            continue
        fi
        if is_nologin_shell "$shell"; then
            PRESERVED_USERS+=( "$row" )
            PRESERVED_SERVICE_HIGH+=( "${uname} (uid=${uid}, shell=${shell})" )
            continue
        fi
        if is_in_keep_users "$uname"; then
            PRESERVED_USERS+=( "$row" )
            PRESERVED_SERVICE_HIGH+=( "${uname} (uid=${uid}, kept via KEEP_USERS)" )
            continue
        fi
        if ! is_valid_username "$uname"; then
            pfail "Invalid/unsafe username syntax in passwd: '$uname'"
            continue
        fi
        if [ "${uid_counts["$uid"]:-0}" -gt 1 ]; then
            pfail "Duplicate UID $uid detected for candidate user '$uname' (aborting for safety)"
            continue
        fi
        TARGET_USERS+=( "$row" )
    done
    return 0
}

# True if any UID in the process chain (real or effective, from /proc/PID/status) equals $1.
# Unreadable or unexpected status data counts as a match (fail closed).
ancestor_owned_by() {
    local uid="$1" pid="$$" fields ppid ruid euid
    while [ "$pid" -gt 1 ]; do
        fields="$(awk '$1 == "PPid:" { p = $2 } $1 == "Uid:" { r = $2; e = $3 } END { print p, r, e }' "/proc/${pid}/status" 2>/dev/null)" || return 0
        read -r ppid ruid euid <<< "$fields"
        [[ "$ppid" =~ ^[0-9]+$ && "$ruid" =~ ^[0-9]+$ && "$euid" =~ ^[0-9]+$ ]] || return 0
        if [ "$ruid" = "$uid" ] || [ "$euid" = "$uid" ]; then
            return 0
        fi
        pid="$ppid"
    done
    return 1
}

# Processes of a UID as text: EUID (pgrep -u) and RUID (pgrep -U).
# Returns 0 = found, 1 = none, 2 = pgrep error (callers fail closed).
user_pids() {
    local uid="$1" flag kind label out prc result=1
    for flag in -u -U; do
        case "$flag" in
            -u) kind=euid; label=pids ;;
            -U) kind=ruid; label="ruid-pids" ;;
        esac
        prc=0
        out="$(pgrep "$flag" "$uid" 2>/dev/null)" || prc=$?
        if [ "$prc" -ge 2 ]; then
            printf 'pgrep-%s-error(rc=%s) ' "$kind" "$prc"
            result=2
        elif [ -n "$out" ]; then
            printf '%s: [%s] ' "$label" "${out//$'\n'/ }"
            [ "$result" -eq 2 ] || result=0
        fi
    done
    return "$result"
}

# Login session IDs of a user, separated by spaces
user_sessions() {
    command -v loginctl >/dev/null 2>&1 || return 0
    loginctl list-sessions --no-legend 2>/dev/null \
        | awk -v u="$1" -v id="$2" '$2 == id || $3 == u { printf "%s%s", sep, $1; sep = " " }'
}

# Sessions and processes of a user as text. Same return codes as user_pids.
user_activity() {
    local uname="$1" uid="$2" sessions terminals="" result=0
    if command -v who >/dev/null 2>&1; then
        terminals="$(who 2>/dev/null | awk -v u="$uname" '$1 == u { printf "%s%s", sep, $2; sep = " " }')"
    fi
    sessions="$(user_sessions "$uname" "$uid")"
    [ -z "$terminals" ] || printf 'who: [%s] ' "$terminals"
    [ -z "$sessions" ] || printf 'loginctl-sessions: [%s] ' "$sessions"
    user_pids "$uid" || result=$?
    if [ "$result" -eq 1 ] && [ -n "${terminals}${sessions}" ]; then
        result=0
    fi
    return "$result"
}

# Signal processes of a UID by EUID and RUID. pkill exit 1 (nothing matched) is not an error.
pkill_user() {
    local sig="$1" uid="$2" flag prc
    for flag in -u -U; do
        echo "+ pkill $sig $flag $uid"
        prc=0
        pkill "$sig" "$flag" "$uid" >/dev/null 2>&1 || prc=$?
        if [ "$prc" -ge 2 ]; then
            fail "pkill $sig $flag $uid (rc=$prc)"
            return 1
        fi
    done
}

# Pre-flight checks for the target users: SUDO_USER, ancestors, sessions and processes
check_user_sessions_and_procs() {
    local row uname uid activity result msg
    for row in "${TARGET_USERS[@]}"; do
        IFS=: read -r uname uid _ <<< "$row"
        if [ "${SUDO_USER:-}" = "$uname" ]; then
            pfail "Cannot remove '$uname': matches SUDO_USER (run from a direct root session, not sudo)"
            continue
        fi
        if ancestor_owned_by "$uid"; then
            pfail "Cannot remove '$uname' (uid=$uid): owns an ancestor process of this script (or its status is unreadable)"
            continue
        fi

        result=0
        activity="$(user_activity "$uname" "$uid")" || result=$?
        msg="Active session/process for '$uname' (uid=$uid): ${activity% }"
        if [ "$result" -eq 1 ]; then
            continue
        elif [ "$result" -eq 2 ]; then
            pfail "pgrep failed checking processes for '$uname' (uid=$uid): ${activity% }"
        elif [ "$TERMINATE_USER_SESSIONS" -eq 1 ]; then
            log_warn "$msg (--apply terminates it before removal)"
        elif [ "$APPLY" -eq 1 ]; then
            pfail "$msg (use --terminate-user-sessions or close sessions first)"
        else
            log_warn "$msg (--apply will block unless --terminate-user-sessions is set)"
        fi
    done
}

# Terminate sessions and processes of a user: TERM, wait up to 3 s, then KILL, then confirm.
terminate_user_activity() {
    local uname="$1" uid="$2" result=0
    if [ -n "$(user_sessions "$uname" "$uid")" ]; then
        act_cmd loginctl terminate-user "$uname" || true
    fi
    user_pids "$uid" >/dev/null || result=$?
    if [ "$result" -eq 0 ]; then
        pkill_user -TERM "$uid" || return 1
        for _ in 1 2 3 4 5 6; do
            user_pids "$uid" >/dev/null || result=$?
            [ "$result" -eq 0 ] || break
            sleep 0.5
        done
    fi
    if [ "$result" -eq 0 ]; then
        pkill_user -KILL "$uid" || return 1
        sleep 0.5
        user_pids "$uid" >/dev/null || result=$?
    fi
    case "$result" in
        1) return 0 ;;
        0) fail "processes still running for '$uname' (uid=$uid) after SIGKILL" ;;
        *) fail "pgrep failed checking processes for '$uname' (uid=$uid)" ;;
    esac
    return 1
}

# Print the sudoers files in scope: /etc/sudoers and /etc/sudoers.d/* (same skip list as before)
sudoers_files() {
    local main="${ROOT_PREFIX}/etc/sudoers" f base
    if [ -f "$main" ] && [ ! -L "$main" ]; then
        printf '%s\n' "$main"
    fi
    for f in "${ROOT_PREFIX}/etc/sudoers.d/"*; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        base="${f##*/}"
        case "$base" in
            README|*~|*.rpmnew|*.rpmsave|*.bak) continue ;;
        esac
        printf '%s\n' "$f"
    done
}

# Shared awk code: calls rule(text, raw, count) for each logical sudoers line. text has the
# continuation lines joined and the quotes removed, raw is the original text, count its lines.
# A backslash at the end of a comment does not continue it (as in sudo).
# shellcheck disable=SC2016  # awk code, not shell expansions
AWK_SUDOERS='
    function flush() {
        gsub(/"/, "", text)
        if (count) rule(text, raw, count)
        text = raw = ""; count = 0
    }
    { raw = raw $0 "\n"; count++ }
    /\\[[:space:]]*$/ && !/(^|[[:space:]])#([^0-9]|$)/ { sub(/\\[[:space:]]*$/, " "); text = text $0; next }
    { text = text $0; flush() }
    END { flush() }
'

# Count logical lines in file $1 that reference user $2 (or "#<uid>", uid $3) without being a plain
# rule of that user: an alias or Defaults line naming the user, or a user list "a,b ALL=...".
sudoers_ambiguous() {
    awk -v u="$2" -v id="#$3" '
        function names_user(text, separators,    part, n, i) {
            n = split(text, part, separators)
            for (i = 1; i <= n; i++) if (part[i] == u || part[i] == id) return 1
            return 0
        }
        function rule(text, raw, count,    word) {
            if (text ~ /^[[:space:]]*#([^0-9]|$)/) return
            gsub(/[[:space:]]*,[[:space:]]*/, ",", text)   # "a , b ALL=" -> "a,b ALL=": word 1 is the user list
            split(text, word)
            if (word[1] ~ /^(User_Alias|Runas_Alias|Defaults)/) total += names_user(text, "[^A-Za-z0-9_.$#-]+")
            else if (word[1] ~ /,/) total += names_user(word[1], ",")
        }
        '"$AWK_SUDOERS"'
        END { print total + 0 }' "$1"
}

# Write the lines of file $1 NOT owned by the user into file $4 (own = the first word of the logical
# line is the name $2 or "#<uid>", uid $3). Prints "removed remaining": removed physical lines and
# kept active logical lines.
sudoers_strip() {
    awk -v u="$2" -v id="#$3" -v out="$4" -v act="$SUDO_ACTIVE_RE" '
        function rule(text, raw, count,    word) {
            split(text, word)
            if (word[1] == u || word[1] == id) { removed += count; return }
            printf "%s", raw > out
            if (text ~ act) remaining++
        }
        BEGIN { printf "" > out }   # create the file even if every line is removed
        '"$AWK_SUDOERS"'
        END { print removed + 0, remaining + 0 }' "$1"
}

# Full sudoers validation. The same check covers the drop-ins and the file modes.
sudoers_valid() {
    visudo -c -O -P -f "${ROOT_PREFIX}/etc/sudoers" >/dev/null 2>&1
}

# Restore every sudoers file changed for the current user from its .golden-old copy
sudoers_rollback() {
    local i f
    for (( i = ${#SUDO_EDITED[@]} - 1; i >= 0; i-- )); do
        f="${SUDO_EDITED[i]}"
        if ! mv -f -- "${f}.golden-old" "$f"; then
            fail "ROLLBACK FAILED: restore $f from ${f}.golden-old by hand"
        fi
    done
    SUDO_EDITED=()
}

# Edit one sudoers file: remove the user's rules. A drop-in left with nothing active is removed;
# /etc/sudoers is never removed. The original stays in .golden-old (recorded in SUDO_EDITED) until
# the whole configuration is validated. sudo ignores file names that contain a dot.
sudoers_edit_file() {
    local f="$1" uname="$2" uid="$3" stats removed remaining drop=0 error=""
    local old="${f}.golden-old" new="${f}.golden-new"

    if ! stats="$(sudoers_strip "$f" "$uname" "$uid" /dev/null)"; then
        fail "cannot read $f"
        return 1
    fi
    read -r removed remaining <<< "$stats"
    if [ "$f" != "${ROOT_PREFIX}/etc/sudoers" ] && [ "$remaining" -eq 0 ]; then
        if [ "$removed" -gt 0 ] || [ "${f##*/}" = "$uname" ]; then
            drop=1
        fi
    fi
    if [ "$removed" -eq 0 ] && [ "$drop" -eq 0 ]; then
        return 0
    fi

    if [ "$APPLY" -eq 0 ]; then
        if [ "$drop" -eq 1 ]; then
            echo "  [dry-run] rm -f -- $f"
        else
            echo "  [dry-run] strip $removed sudo rule line(s) for '$uname' from $f"
        fi
        return 0
    fi
    if [ "$drop" -eq 1 ]; then
        echo "+ remove sudoers drop-in $f (no other rules left)"
        if ! mv -f -- "$f" "$old"; then
            fail "cannot move $f aside"
            return 1
        fi
        SUDO_EDITED+=( "$f" )
        return 0
    fi
    echo "+ strip $removed sudo rule line(s) for '$uname' from $f"
    # cp -a keeps the owner, mode and SELinux context
    if ! cp -a -- "$f" "$old" || ! cp -a -- "$f" "$new"; then
        error="cannot copy $f"
    elif ! sudoers_strip "$f" "$uname" "$uid" "$new" >/dev/null; then
        error="cannot write $new"
    elif ! visudo -c -O -P -f "$new" >/dev/null 2>&1; then
        error="visudo validation failed after stripping '$uname' from $f (original kept)"
    elif ! mv -f -- "$new" "$f"; then
        error="cannot replace $f"
    fi
    if [ -n "$error" ]; then
        rm -f -- "$old" "$new"
        fail "$error"
        return 1
    fi
    SUDO_EDITED+=( "$f" )
}

# Remove or edit all sudo rules of one user. Phase 1 refuses ambiguous rules in every file before
# any change; phase 2 edits file by file; the whole configuration is validated at the end, with
# rollback of every changed file on failure.
clean_user_sudoers() {
    local uname="$1" uid="$2" f n
    local -a files=()
    mapfile -t files < <(sudoers_files)

    for f in "${files[@]}"; do
        if ! n="$(sudoers_ambiguous "$f" "$uname" "$uid")"; then
            fail "cannot read $f"
            return 1
        fi
        if [ "$n" -gt 0 ]; then
            fail "ambiguous sudoers rule (user list, alias or Defaults) references '$uname' in $f — clean manually"
            return 1
        fi
    done

    SUDO_EDITED=()
    for f in "${files[@]}"; do
        if ! sudoers_edit_file "$f" "$uname" "$uid"; then
            sudoers_rollback
            return 1
        fi
    done
    if [ "$APPLY" -eq 0 ] || [ "${#SUDO_EDITED[@]}" -eq 0 ]; then
        return 0
    fi

    if ! sudoers_valid; then
        fail "full visudo validation failed after editing sudoers for '$uname' — rolling back"
        sudoers_rollback
        return 1
    fi
    for f in "${SUDO_EDITED[@]}"; do
        rm -f -- "${f}.golden-old"
        if command -v restorecon >/dev/null 2>&1 && [ -e "$f" ]; then
            restorecon -- "$f" >/dev/null 2>&1 || true
        fi
    done
    SUDO_EDITED=()
    return 0
}

# Remove cron (spool and /etc/cron.d) and at jobs of one user. crontab -r is not used:
# it leaves a backup under /root/.cache, and the spool file is removed directly.
clean_user_cron_at() {
    local uname="$1" uid="$2" f
    local -a paths=( "/var/spool/cron/${uname}" )

    while IFS= read -r -d '' f; do
        paths+=( "$(glob_escape "${f#"$ROOT_PREFIX"}")" )
    done < <(
        find "${ROOT_PREFIX}/etc/cron.d" -maxdepth 1 -type f \( -name "$uname" -o -uid "$uid" \) -print0 2>/dev/null
        find "${ROOT_PREFIX}/var/spool/at" -maxdepth 1 -type f ! -name .SEQ -uid "$uid" -print0 2>/dev/null
    )
    purge "cron and at jobs of '$uname' absent" "${paths[@]}"

    # Warn about other cron files that still name the removed user
    while IFS= read -r -d '' f; do
        if awk -v u="$uname" '$1 !~ /^#/ && $6 == u { found = 1 } END { exit !found }' "$f"; then
            log_warn "Cron file $f references removed user '$uname' — review manually"
        fi
    done < <(find "${ROOT_PREFIX}/etc/cron.d" -maxdepth 1 -type f -print0 2>/dev/null)
}

# Remove SSH keys of one user: authorized_keys files always, the home .ssh only when the home is safe
clean_user_ssh_keys() {
    local uname="$1" home="$2" safe="$3"
    local -a paths=( "/etc/ssh/authorized_keys/${uname}" "/etc/ssh/authorized_keys.d/${uname}" )
    if [ "$safe" -eq 1 ]; then
        paths+=( "${home%/}/.ssh" )
    fi
    purge "SSH keys of '$uname' absent" "${paths[@]}"
}

# Orphaned personal group: non-system, no members, not the primary group of any passwd entry
group_is_empty_orphan() {
    awk -F: -v g="$1" -v min="$(read_login_defs_val UID_MIN 1000)" '
        FNR == NR { if ($1 == g && $4 == "" && $3 >= min + 0) gid = $3; next }
        gid != "" && $4 == gid { used = 1 }
        END { exit !(gid != "" && !used) }' "${ROOT_PREFIX}/etc/group" "${ROOT_PREFIX}/etc/passwd"
}

# Verification: rediscovered regular users are none, and the preserved list is unchanged
verify_users_removed() {
    local saved_pf="$PREFLIGHT_FAILED" row
    discover_local_users || true
    PREFLIGHT_FAILED="$saved_pf"
    if [ "${#TARGET_USERS[@]}" -gt 0 ]; then
        for row in "${TARGET_USERS[@]}"; do
            log_error "Verification: regular local user still present: ${row%%:*}"
        done
        return 1
    fi
    if [ "$(printf '%s\n' "${PRESERVED_USERS[@]}")" != "$PRESERVED_SNAPSHOT" ]; then
        log_error "Verification: the list of preserved accounts changed"
        return 1
    fi
    return 0
}

# Verification: none of the removed users has an individual sudo rule left
verify_sudoers_absent() {
    local row uname uid f removed ok=0
    local -a files=()
    mapfile -t files < <(sudoers_files)
    for row in "${REMOVED_USERS[@]}"; do
        IFS=: read -r uname uid _ <<< "$row"
        for f in "${files[@]}"; do
            removed="$(sudoers_strip "$f" "$uname" "$uid" /dev/null)" || ok=1
            removed="${removed%% *}"
            if [ "${removed:-0}" -gt 0 ]; then
                log_error "Verification: sudo rule of removed user '$uname' remains in $f"
                ok=1
            fi
        done
    done
    return "$ok"
}

# ---------------------------------------------------------------
log_info "Mode: $([ "$APPLY" -eq 1 ] && echo APPLY || echo DRY-RUN) (version $VERSION)"

step "0. Inventory and pre-flight checks (read-only)"
if [ -r "${ROOT_PREFIX}/etc/os-release" ]; then
    os_pretty="$(awk -F= '$1 == "PRETTY_NAME" { gsub(/^"|"$/, "", $2); print $2 }' "${ROOT_PREFIX}/etc/os-release" 2>/dev/null || true)"
    log_info "OS: ${os_pretty:-unknown}"
    if ! grep -qi 'almalinux' "${ROOT_PREFIX}/etc/os-release" 2>/dev/null; then
        log_warn "Host does not appear to be AlmaLinux — verify before running --apply"
    fi
fi

if command -v who >/dev/null 2>&1; then
    who
else
    echo "  - who not available, skipped"
fi

if [ -f "${ROOT_PREFIX}/root/.ssh/authorized_keys" ]; then
    ak_lines="$(wc -l < "${ROOT_PREFIX}/root/.ssh/authorized_keys" 2>/dev/null || echo 0)"
else
    ak_lines="none"
fi
echo "  authorized_keys: $ak_lines lines ($([ "$REMOVE_ROOT_AUTHORIZED_KEYS" -eq 1 ] && echo 'removed in step 12 after verification' || echo 'kept'))"

ssh_host_count="$(compgen -G "${ROOT_PREFIX}/etc/ssh/ssh_host_*" | wc -l || true)"
echo "  ssh host keys: ${ssh_host_count:-0} files ($([ "$REMOVE_SSH_HOST_KEYS" -eq 1 ] && echo 'removed in step 10' || echo 'kept'))"
echo "  one-context detected: $(has_one_context && echo yes || echo no)"

if [ "$REMOVE_LOCAL_USERS" -eq 1 ]; then
    log_info "Account classification range: UID_MIN=$(read_login_defs_val UID_MIN 1000) UID_MAX=$(read_login_defs_val UID_MAX 60000) (from login.defs / defaults)"
    discover_local_users || true
    if [ "${#TARGET_USERS[@]}" -eq 0 ]; then
        log_info "Regular local users to remove: none"
    else
        log_info "Regular local users to remove (${#TARGET_USERS[@]}):"
        for row in "${TARGET_USERS[@]}"; do
            IFS=: read -r uname uid gid home shell <<< "$row"
            echo "  - $uname (uid=$uid, gid=$gid, home=$home, shell=$shell)"
        done
    fi
    if [ "${#PRESERVED_SERVICE_HIGH[@]}" -gt 0 ]; then
        log_info "Preserved high-UID / KEEP_USERS accounts (${#PRESERVED_SERVICE_HIGH[@]}):"
        for s in "${PRESERVED_SERVICE_HIGH[@]}"; do
            echo "  - $s"
        done
    fi
    log_info "Total preserved system/service accounts: ${#PRESERVED_USERS[@]}"
    PRESERVED_SNAPSHOT="$(printf '%s\n' "${PRESERVED_USERS[@]}")"
fi

# Root SSH is checked whether or not users are removed (fail closed if /etc/passwd is unreadable)
check_root_ssh_access preflight || PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
if [ "$REMOVE_LOCAL_USERS" -eq 1 ]; then
    check_user_sessions_and_procs
fi

if [ "$PREFLIGHT_FAILED" -gt 0 ]; then
    if [ "$APPLY" -eq 1 ]; then
        log_error "Pre-flight failed with $PREFLIGHT_FAILED error(s). Aborting BEFORE making any changes."
        exit 1
    fi
    log_warn "Pre-flight reported $PREFLIGHT_FAILED issue(s) (dry-run continues; --apply would abort before changes)."
fi

# ---------------------------------------------------------------
step "1. Regular local users removal (system/service accounts and root preserved)"
if [ "$REMOVE_LOCAL_USERS" -eq 1 ]; then
    if [ "${#TARGET_USERS[@]}" -eq 0 ]; then
        log_info "No regular local users to remove (already clean)"
    else
        REMOVED_USERS=( "${TARGET_USERS[@]}" )
        for row in "${TARGET_USERS[@]}"; do
            IFS=: read -r uname uid gid home shell <<< "$row"
            log_info "Processing user '$uname' (uid=$uid, home=$home)"

            # Sudoers first: a failure here leaves the account untouched (no lock, no SSH/cron changes)
            if ! clean_user_sudoers "$uname" "$uid"; then
                log_error "Skipping '$uname' because sudoers cleanup failed (account untouched; re-run after fixing)"
                continue
            fi

            # The home is checked once, before any change to the account
            home_safe=0
            if is_safe_user_home "$uname" "$home"; then
                home_safe=1
            fi

            act_cmd usermod -L -e 1 -- "$uname" || true

            if [ "$APPLY" -eq 1 ] && [ "$TERMINATE_USER_SESSIONS" -eq 1 ]; then
                terminate_user_activity "$uname" "$uid" || continue
            fi

            clean_user_ssh_keys "$uname" "$home" "$home_safe"
            clean_user_cron_at "$uname" "$uid"
            purge "mail, linger and runtime files of '$uname' absent" \
                "/var/lib/systemd/linger/${uname}" "/var/spool/mail/${uname}" "/run/user/${uid}"

            userdel_args=( userdel )
            if [ "$home_safe" -eq 1 ] && [ -d "${ROOT_PREFIX}${home%/}" ]; then
                userdel_args+=( -r )
            fi
            userdel_ok=0
            if act_cmd "${userdel_args[@]}" -- "$uname"; then
                userdel_ok=1
            fi

            # A home left behind is removed only after a successful userdel and only if it is safe
            if [ "$userdel_ok" -eq 1 ] && [ "$home_safe" -eq 1 ]; then
                purge "home of '$uname' absent" "${home%/}"
            fi

            if [ "$userdel_ok" -eq 1 ] && group_is_empty_orphan "$uname"; then
                act_cmd groupdel -- "$uname"
            fi
        done
    fi
else
    log_info "skipped (REMOVE_LOCAL_USERS=0)"
fi

# ---------------------------------------------------------------
step "2. Package manager cache (run BEFORE log truncation)"
dnf_done=""
for pm in dnf dnf5; do
    if ! command -v "$pm" >/dev/null 2>&1; then
        echo "  - skipped (not present): $pm"
        continue
    fi
    pm_real="$(readlink -f -- "$(command -v "$pm")")"
    if [ "$pm_real" = "$dnf_done" ]; then
        echo "  - skipped ($pm is the same binary as an earlier package manager)"
        continue
    fi
    dnf_done="$pm_real"
    act_cmd "$pm" clean all
done

# ---------------------------------------------------------------
step "3. journald: rotate and drop archives"
if ! command -v journalctl >/dev/null 2>&1; then
    echo "  - skipped (not present): journalctl"
elif command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-journald.service 2>/dev/null; then
    act_cmd journalctl --rotate
    act_cmd journalctl --vacuum-time=1s
else
    echo "  - skipped (not active): systemd-journald"
fi

# ---------------------------------------------------------------
step "4. Stop daemons that keep files open (systemd-random-seed saves its seed on stop)"
if command -v auditctl >/dev/null 2>&1; then
    audit_status="$(auditctl -s 2>/dev/null || true)"
    if printf '%s\n' "$audit_status" | grep -qE '^enabled[[:space:]]+2([[:space:]]|$)'; then
        AUDIT_IMMUTABLE=1
        log_warn "auditd is in immutable mode (enabled=2, CIS Level 2); cannot disable without reboot — skipping 'auditctl -e 0'"
    elif printf '%s\n' "$audit_status" | grep -qE '^enabled[[:space:]]+0([[:space:]]|$)'; then
        log_info "auditd already disabled (enabled=0)"
    else
        act_cmd auditctl -e 0
    fi
else
    echo "  - skipped (not present): auditd (auditctl)"
fi

if command -v systemctl >/dev/null 2>&1; then
    stop_units=()
    for u in rsyslog.service systemd-journald.service systemd-journald.socket \
        systemd-journald-dev-log.socket systemd-journald-audit.socket systemd-random-seed.service; do
        if ! systemctl cat "$u" >/dev/null 2>&1; then
            echo "  - skipped (not present): ${u%.*}"
        elif systemctl is-active --quiet "$u" 2>/dev/null; then
            stop_units+=( "$u" )
        fi
    done
    if [ "${#stop_units[@]}" -gt 0 ]; then
        act_cmd systemctl stop "${stop_units[@]}"
    else
        echo "  - no active daemon to stop (rsyslog, journald, random-seed)"
    fi
else
    echo "  - skipped (not present): systemctl"
fi

# ---------------------------------------------------------------
step "5. Journal directories and rsyslog cursor state"
find_in "${ROOT_PREFIX}/var/log/journal" -xdev -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system -- {} +
find_in "${ROOT_PREFIX}/run/log/journal" -xdev -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system -- {} +
purge "rsyslog imjournal state absent" "/var/lib/rsyslog/imjournal.state"

# ---------------------------------------------------------------
step "6. /var/log archives, truncation, and login databases (wtmpdb/lastlog2)"
# /var/log/audit is commonly a separate CIS partition, so both are handled with -xdev.
for log_root in "/var/log" "/var/log/audit"; do
    find_in "${ROOT_PREFIX}${log_root}" -xdev -type f \( "${LOG_ARCHIVE_PRED[@]}" \) -delete
done

purge "anaconda installation log absent" "/var/log/anaconda"

for log_root in "/var/log" "/var/log/audit"; do
    find_in "${ROOT_PREFIX}${log_root}" -xdev -type f ! -name "*.db" ! -name "*.db-wal" ! -name "*.db-shm" \
        -exec truncate -s 0 -- {} +
done

purge "wtmpdb and lastlog2 databases absent" \
    "/var/lib/wtmpdb/wtmp.db*" "/var/log/wtmp.db*" "/var/lib/lastlog/lastlog2.db*"

# ---------------------------------------------------------------
step "7. Temporary files (/tmp and /var/tmp)"
purge "temporary oscap files absent" "/tmp/oscap.*" "/var/tmp/oscap.*"
for d in "/tmp" "/var/tmp"; do
    find_in "${ROOT_PREFIX}${d}" -xdev -mindepth 1 -maxdepth 1 "${TMP_KEEP_PRED[@]}" \
        -exec rm -rf --one-file-system -- {} +
done

# ---------------------------------------------------------------
step "8. Installation and session artifacts"
purge "installation artifacts absent" "/root/anaconda-ks.cfg" "/root/one-context-*.rpm" \
    "/root/.viminfo" "/root/.lesshst" "/root/.wget-hsts"
purge "root SSH client keys and known_hosts absent" "/root/.ssh/id_*" "/root/.ssh/known_hosts" "/root/.ssh/known_hosts.old"
if [ "$REMOVE_CIS_AUDIT" -eq 1 ]; then
    purge "/root/cis-audit is absent" "/root/cis-audit"
fi
for d in "/root" "/home"; do
    find_in "${ROOT_PREFIX}${d}" -xdev -maxdepth 2 -type f \( "${HISTORY_PRED[@]}" \) -delete
done

# ---------------------------------------------------------------
step "9. Account backups and dnf history (rpmdb is kept)"
# Must run AFTER step 1 (userdel recreates passwd-/shadow-/group-/gshadow-)
purge "account backups (shadow-, passwd-, group-, gshadow-, subuid-, subgid-) absent" \
    /etc/shadow- /etc/passwd- /etc/group- /etc/gshadow- /etc/subuid- /etc/subgid-
if [ -f "${ROOT_PREFIX}/etc/security/opasswd" ] && [ ! -L "${ROOT_PREFIX}/etc/security/opasswd" ]; then
    truncate_file_safe "${ROOT_PREFIX}/etc/security/opasswd"
fi
purge "dnf4/dnf5 history databases absent" \
    "/var/lib/dnf/history.sqlite*" \
    "/usr/lib/sysimage/libdnf5/transaction_history.sqlite*" \
    "/var/lib/libdnf5/transaction_history.sqlite*"

# ---------------------------------------------------------------
step "10. Network, entropy, AIDE, machine ID, and root history"
purge "random-seed and systemd credential.secret absent" \
    "/var/lib/systemd/random-seed" "/var/lib/systemd/credential.secret"
purge "NetworkManager state absent (seen-bssids, timestamps, secret_key, leases)" \
    "/var/lib/NetworkManager/seen-bssids" "/var/lib/NetworkManager/timestamps" \
    "/var/lib/NetworkManager/secret_key" "/var/lib/NetworkManager/*.lease"
if [ "$CLEAN_NM_PROFILE" -eq 1 ]; then
    purge "NetworkManager *.nmconnection profiles absent" "/etc/NetworkManager/system-connections/*.nmconnection"
fi
if [ "$CLEAN_AIDE_DB" -eq 1 ]; then
    purge "AIDE database absent" "/var/lib/aide/aide.db.gz" "/var/lib/aide/aide.db.new.gz"
fi
if [ "$REMOVE_SSH_HOST_KEYS" -eq 1 ]; then
    purge "SSH host keys absent" "/etc/ssh/ssh_host_*"
fi
purge "D-Bus machine-id absent" "/var/lib/dbus/machine-id"

# Machine ID: keep the file (and its mode), empty it; never follow a symlink
if [ -e "${ROOT_PREFIX}/etc/machine-id" ] || [ -L "${ROOT_PREFIX}/etc/machine-id" ]; then
    truncate_file_safe "${ROOT_PREFIX}/etc/machine-id"
else
    act_cmd install -m 0444 /dev/null "${ROOT_PREFIX}/etc/machine-id"
fi

# Last: empty root .bash_history with CIS-compliant 0600 mode
if [ -L "${ROOT_PREFIX}/root/.bash_history" ]; then
    fail "refusing to overwrite symlink ${ROOT_PREFIX}/root/.bash_history"
else
    act_cmd install -m 0600 /dev/null "${ROOT_PREFIX}/root/.bash_history"
    if [ "$APPLY" -eq 1 ] && [ -z "$ROOT_PREFIX" ] && command -v restorecon >/dev/null 2>&1; then
        restorecon -- "${ROOT_PREFIX}/root/.bash_history" >/dev/null 2>&1 || true
    fi
fi
echo "  Note: run 'unset HISTFILE' in your interactive root session before running --apply."

# ---------------------------------------------------------------
step "11. Verification: every item is checked after cleanup"
verify_root_hist() {
    file_exists_and_empty "${ROOT_PREFIX}/root/.bash_history" && \
    [ "$(stat -c '%a' "${ROOT_PREFIX}/root/.bash_history" 2>/dev/null)" = "600" ]
}
verify_audit_log() {
    if [ "$AUDIT_IMMUTABLE" -eq 1 ]; then
        if ! all_empty_or_absent "${ROOT_PREFIX}/var/log/audit/audit.log"; then
            log_warn "audit.log received new records because auditd is immutable (enabled=2, CIS L2); clean offline if zero bytes are required"
        fi
        return 0
    fi
    all_empty_or_absent "${ROOT_PREFIX}/var/log/audit/audit.log"
}
verify_ssh_host_kept() {
    # Only when REMOVE_SSH_HOST_KEYS=0: at least one host private key must remain
    compgen -G "${ROOT_PREFIX}/etc/ssh/ssh_host_*_key" >/dev/null
}
verify_log_archives() {
    local lr
    for lr in "/var/log" "/var/log/audit"; do
        no_matching_files "${ROOT_PREFIX}${lr}" -xdev -type f \( "${LOG_ARCHIVE_PRED[@]}" \) || return 1
    done
    return 0
}
verify_no_histories() {
    local d
    for d in "/root" "/home"; do
        no_matching_files "${ROOT_PREFIX}${d}" -xdev -maxdepth 2 -type f \( "${HISTORY_PRED[@]}" \) ! -empty || return 1
    done
    return 0
}

verify_fn "root shell history is empty (mode 0600)" verify_root_hist
verify_fn "machine-id is empty" file_exists_and_empty "${ROOT_PREFIX}/etc/machine-id"
verify_fn "journal directories are empty" all_empty_or_absent "${ROOT_PREFIX}/var/log/journal" "${ROOT_PREFIX}/run/log/journal"
verify_fn "wtmp, btmp, lastlog are empty" all_empty_or_absent "${ROOT_PREFIX}/var/log/wtmp" "${ROOT_PREFIX}/var/log/btmp" "${ROOT_PREFIX}/var/log/lastlog"
verify_fn "messages, secure are empty" all_empty_or_absent "${ROOT_PREFIX}/var/log/messages" "${ROOT_PREFIX}/var/log/secure"
verify_fn "audit.log is empty (or immutable warning)" verify_audit_log
verify_fn "opasswd is empty" all_empty_or_absent "${ROOT_PREFIX}/etc/security/opasswd"
verify_fn "rotated and dated log archives are absent" verify_log_archives
verify_fn "no non-empty shell or tool history in /root or /home" verify_no_histories
if [ "$REMOVE_SSH_HOST_KEYS" -eq 0 ]; then
    verify_fn "SSH host keys are present (kept)" verify_ssh_host_kept
fi
for ((i = 0; i < ${#PURGE_DESC[@]}; i++)); do
    verify_fn "${PURGE_DESC[i]}" purge_verify "$i"
done
if [ "$REMOVE_LOCAL_USERS" -eq 1 ]; then
    verify_fn "no regular local users remain; preserved accounts unchanged" verify_users_removed
    verify_fn "no individual sudo rules of removed users remain" verify_sudoers_absent
fi
verify_fn "sudoers syntax is valid (visudo -c)" sudoers_valid
verify_fn "root SSH access remains valid" check_root_ssh_access verify

# ---------------------------------------------------------------
# Step 12: Remove /root/.ssh/authorized_keys ONLY AFTER everything else succeeded
if [ "$REMOVE_ROOT_AUTHORIZED_KEYS" -eq 1 ]; then
    step "12. Root authorized_keys removal (after verification)"
    if has_errors; then
        log_warn "Errors or verification FAILs: /root/.ssh/authorized_keys NOT removed (preserving SSH access)"
    else
        act_cmd rm -f -- "${ROOT_PREFIX}/root/.ssh/authorized_keys"
        verify_fn "root authorized_keys is absent" path_is_absent "${ROOT_PREFIX}/root/.ssh/authorized_keys"
    fi
fi

# ---------------------------------------------------------------
# Step 13: Self-removal (the whole /root/run directory if the script is inside it, else only this file)
if [ "$REMOVE_SELF" -eq 1 ]; then
    step "13. Self-removal"
    RUN_DIR="${ROOT_PREFIX}/root/run"
    if [ "$SCRIPT_DIR" = "$RUN_DIR" ]; then
        self_target="$RUN_DIR"
        self_opts=( -rf --one-file-system )
    else
        self_target="$SCRIPT_PATH"
        self_opts=( -f )
    fi
    if has_errors; then
        log_warn "Errors or verification FAILs: script NOT removed, fix and run again"
    else
        act_cmd rm "${self_opts[@]}" -- "$self_target"
    fi
fi

echo
echo "Kept (decisions):"
if [ "$REMOVE_SSH_HOST_KEYS" -eq 0 ]; then
    echo "  - /etc/ssh/ssh_host_* (SSH host keys; set REMOVE_SSH_HOST_KEYS=1 if clones must regenerate)"
fi
echo "  - PermitRootLogin, PasswordAuthentication (sshd)"
echo "  - one-context and the CONTEXT ISO, hostname, rpmdb"
echo "  - root and all system/service accounts"
echo

if has_errors; then
    log_error "Finished with $FAILED error(s) and $VERIFY_FAILED verification FAIL(s). Check the output above."
    exit 1
fi
if [ "$APPLY" -eq 0 ]; then
    log_info "This was a dry-run, nothing was changed. To clean up: bash /root/run/prepare-golden-image.sh --apply"
    [ "$POWEROFF" -eq 1 ] && echo "  [dry-run] a successful --apply would run: poweroff (use --no-poweroff to skip)"
    exit 0
fi
log_info "Done, no errors and all checks passed."

# ---------------------------------------------------------------
# Step 14: Power off (only after a clean, verified --apply run)
if [ "$POWEROFF" -eq 1 ]; then
    step "14. Power off"
    if ! act_cmd poweroff; then
        echo "If power off failed: cleanup and self-removal are already done; power off the VM manually. Do not boot it again."
        exit 1
    fi
else
    log_info "Power off skipped (--no-poweroff). Power off the VM manually before imaging."
fi
exit 0
