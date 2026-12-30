#!/bin/bash
# Golden image preparation for AlmaLinux 10. Version 1.5.0.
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

# shellcheck disable=SC2329  # helper functions are invoked indirectly via verify_fn and trap
set -u
set -o pipefail

VERSION="1.5.0"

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
        --apply)
            APPLY=1
            ;;
        --no-poweroff)
            POWEROFF=0
            ;;
        --terminate-user-sessions)
            TERMINATE_USER_SESSIONS=1
            ;;
        --keep-users)
            shift
            if [ "$#" -eq 0 ] || [ -z "$1" ] || [[ "$1" == -* ]]; then
                echo "Missing or invalid value for --keep-users (expected comma-separated usernames)" >&2
                exit 2
            fi
            KEEP_USERS="${KEEP_USERS:+$KEEP_USERS,}$1"
            ;;
        --keep-users=*)
            _ku_val="${1#--keep-users=}"
            if [ -z "$_ku_val" ] || [[ "$_ku_val" == -* ]]; then
                echo "Missing or invalid value for --keep-users= (expected comma-separated usernames)" >&2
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

# Resolve script path early (before any directory changes or self-removal)
SCRIPT_PATH="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")"

if [ "$(id -u)" -ne 0 ]; then
    echo "Must run as root" >&2
    exit 1
fi

# Single-instance lock on real hosts during --apply
LOCK_FD=""
cleanup_lock() {
    if [ -n "$LOCK_FD" ]; then
        exec 9>&- 2>/dev/null || true
        rm -f -- "${ROOT_PREFIX}/run/prepare-golden-image.lock" 2>/dev/null || true
        LOCK_FD=""
    fi
}
trap cleanup_lock EXIT

if [ "$APPLY" -eq 1 ] && [ -z "$ROOT_PREFIX" ] && command -v flock >/dev/null 2>&1; then
    exec 9>"${ROOT_PREFIX}/run/prepare-golden-image.lock" || {
        echo "Cannot open lock file /run/prepare-golden-image.lock" >&2
        exit 1
    }
    if ! flock -n 9; then
        echo "Another instance of prepare-golden-image.sh is already running" >&2
        exit 1
    fi
    LOCK_FD=9
fi

FAILED=0
VERIFY_FAILED=0
PREFLIGHT_FAILED=0
AUDIT_IMMUTABLE=0
TARGET_USERS=()          # entries: "uname:uid:gid:home:shell"
PRESERVED_USERS=()       # entries: "uname:uid:gid:home:shell"
PRESERVED_SERVICE_HIGH=() # UID>=UID_MIN preserved accounts (for visibility)

ts() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
log_info()  { printf '[%s] [INFO] %s\n' "$(ts)" "$*"; }
log_warn()  { printf '[%s] [WARN] %s\n' "$(ts)" "$*"; }
log_error() { printf '[%s] [ERROR] %s\n' "$(ts)" "$*" >&2; }

step() { echo; echo "== $*"; }

# Format command argv safely for logging
fmt_cmd() {
    local out="" arg
    for arg in "$@"; do
        printf -v out '%s%q ' "$out" "$arg"
    done
    printf '%s' "${out% }"
}

# Execute argv directly (no bash -c / eval) in apply mode, or print in dry-run mode
act_cmd() {
    local rendered
    rendered="$(fmt_cmd "$@")"
    if [ "$APPLY" -eq 1 ]; then
        echo "+ $rendered"
        if ! "$@"; then
            log_error "ERROR: $rendered"
            FAILED=$((FAILED + 1))
            return 1
        fi
    else
        echo "  [dry-run] $rendered"
    fi
    return 0
}

# Helper for conditional file removal (missing file is a no-op, not an error)
rm_file_if_exists() {
    local p="$1"
    if [ -e "$p" ] || [ -L "$p" ]; then
        act_cmd rm -f -- "$p"
    fi
}

# Helper for conditional directory contents removal (handles dotfiles and missing dirs)
clean_dir_contents() {
    local dir="$1"
    if [ ! -d "$dir" ] || [ -L "$dir" ]; then
        return 0
    fi
    if [ "$APPLY" -eq 1 ]; then
        echo "+ clean contents of $dir"
        if ! find "$dir" -mindepth 1 -maxdepth 1 -xdev -exec rm -rf --one-file-system -- {} +; then
            log_error "ERROR: failed cleaning contents of $dir"
            FAILED=$((FAILED + 1))
            return 1
        fi
    else
        echo "  [dry-run] clean contents of $dir (find -mindepth 1 -maxdepth 1 -xdev -exec rm -rf --one-file-system -- {} +)"
    fi
    return 0
}

# Helper for truncating a single file without following symlinks
truncate_file_safe() {
    local f="$1"
    if [ -L "$f" ]; then
        log_warn "Refusing to truncate symlink: $f"
        FAILED=$((FAILED + 1))
        return 1
    fi
    act_cmd truncate -s 0 -- "$f"
}

# Verify helper: runs a shell function with args directly (no bash -c)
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
    else
        echo "  FAIL  $desc"
        VERIFY_FAILED=$((VERIFY_FAILED + 1))
        return 1
    fi
}

# Verify that a directory is empty (fails if unreadable or non-empty; passes if absent or empty)
dir_is_empty_or_absent() {
    local dir="$1"
    if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then
        return 0
    fi
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        return 1
    fi
    local out
    if ! out="$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)"; then
        return 1
    fi
    [ -z "$out" ]
}

# Verify file is absent (including dangling symlink)
path_is_absent() {
    [ ! -e "$1" ] && [ ! -L "$1" ]
}

# Verify file is absent or empty regular file (fails on symlink or unreadable non-empty file)
file_is_empty_or_absent() {
    local f="$1"
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then
        return 0
    fi
    [ -f "$f" ] && [ ! -L "$f" ] && [ ! -s "$f" ]
}

# Verify file exists as regular non-symlink and is empty
file_exists_and_empty() {
    local f="$1"
    [ -f "$f" ] && [ ! -L "$f" ] && [ ! -s "$f" ]
}

# Verify no matching files exist under a directory (checks find exit status separately!)
no_matching_files() {
    local dir="$1"
    shift
    if [ ! -d "$dir" ]; then
        return 0
    fi
    local out
    if ! out="$(find "$dir" "$@" -print -quit 2>/dev/null)"; then
        return 1
    fi
    [ -z "$out" ]
}

# Verify no glob matches exist (safe with spaces, zero eval)
no_glob_matches() {
    ! compgen -G "$1" >/dev/null
}

# Escape regex metacharacters for grep -E
escape_ere() {
    printf '%s' "$1" | sed -e 's/[][\.^$*+?(){}|]/\\&/g'
}

# Normalize KEEP_USERS into lookup check (no glob expansion)
is_in_keep_users() {
    local target="$1"
    local entry
    local -a keep_arr=()
    IFS=', ' read -ra keep_arr <<< "$KEEP_USERS"
    for entry in "${keep_arr[@]}"; do
        [ -n "$entry" ] || continue
        if [ "$entry" = "$target" ]; then
            return 0
        fi
    done
    return 1
}

# Validate POSIX/Linux username strictly (rejects option-like names and metacharacters)
is_valid_username() {
    [[ "$1" =~ ^[a-z_][a-z0-9_.-]*\$?$ ]] && [ "${#1}" -le 32 ]
}

# Check whether a shell indicates a non-login system/service account
is_nologin_shell() {
    local sh_path="$1"
    case "$sh_path" in
        /sbin/nologin|/usr/sbin/nologin|/bin/false|/usr/bin/false|/sbin/halt|/sbin/shutdown|/bin/sync|"")
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Read integer setting from /etc/login.defs
read_login_defs_val() {
    local key="$1" default="$2"
    local file="${ROOT_PREFIX}/etc/login.defs"
    local val=""
    if [ -r "$file" ]; then
        val="$(awk -v k="$key" '$1 == k && $2 ~ /^[0-9]+$/ { v=$2 } END { print v }' "$file" 2>/dev/null || true)"
    fi
    if [ -n "$val" ]; then
        printf '%s' "$val"
    else
        printf '%s' "$default"
    fi
}

# Validate user home directory before deleting it or its .ssh dir
is_safe_user_home() {
    local uname="$1" home="$2"
    # Must be absolute, no .., no ./, no control chars
    case "$home" in
        /*) ;;
        *) return 1 ;;
    esac
    case "$home" in
        */../*|*/..|../*|*/./*|*/.) return 1 ;;
    esac
    # Strip all trailing slashes (preserve root "/")
    local clean="$home"
    while [[ "$clean" == */ && "$clean" != "/" ]]; do
        clean="${clean%/}"
    done
    [ -n "$clean" ] || return 1
    # Reject protected system roots and subtrees
    case "$clean" in
        /|/home|/root|/root/*|/etc|/etc/*|/usr|/usr/*|/var|/var/*|\
        /bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|/lib64|/lib64/*|\
        /boot|/boot/*|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*|\
        /run|/run/*|/tmp|/tmp/*|/opt|/srv|/mnt|/media)
            return 1
            ;;
    esac
    # Verify no parent path component inside ROOT_PREFIX is a symlink
    local rel_dir="" part
    local -a parts=()
    IFS='/' read -ra parts <<< "${clean#/}"
    local idx last_idx=$(( ${#parts[@]} - 1 ))
    for (( idx = 0; idx < last_idx; idx++ )); do
        part="${parts[$idx]}"
        [ -n "$part" ] || continue
        rel_dir="${rel_dir}/${part}"
        if [ -L "${ROOT_PREFIX}${rel_dir}" ]; then
            log_warn "Refusing to delete home directory with symlink parent for '$uname': ${rel_dir} (in $clean)"
            return 1
        fi
    done
    # Never delete symlinks as home dirs
    local full="${ROOT_PREFIX}${clean}"
    if [ -L "$full" ]; then
        log_warn "Refusing to delete symlink home directory for '$uname': $clean"
        return 1
    fi
    # Canonical check via realpath when available (catches disguised paths)
    if command -v realpath >/dev/null 2>&1; then
        local canon root_canon rel_canon
        root_canon="$(realpath -m -- "${ROOT_PREFIX:-/}" 2>/dev/null || true)"
        canon="$(realpath -m -- "$full" 2>/dev/null || true)"
        if [ -n "$canon" ] && [ -n "$root_canon" ]; then
            if [ -n "$ROOT_PREFIX" ]; then
                case "$canon" in
                    "${root_canon}/"*) rel_canon="/${canon#"${root_canon}/"}" ;;
                    *)
                        log_warn "Refusing home directory escaping ROOT_PREFIX for '$uname': $clean"
                        return 1
                        ;;
                esac
            else
                rel_canon="$canon"
            fi
            case "$rel_canon" in
                /|/home|/root|/root/*|/etc|/etc/*|/usr|/usr/*|/var|/var/*|\
                /bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|/lib64|/lib64/*|\
                /boot|/boot/*|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*|\
                /run|/run/*|/tmp|/tmp/*|/opt|/srv|/mnt|/media)
                    log_warn "Refusing canonical protected home directory for '$uname': $rel_canon"
                    return 1
                    ;;
            esac
        fi
    fi
    # Must not be equal to, parent of, or child of any other user's home in /etc/passwd
    local conflict
    if ! conflict="$(awk -F: -v u="$uname" -v h="$clean" '
        {
            p=$6;
            while (length(p) > 1 && substr(p, length(p), 1) == "/") p=substr(p, 1, length(p)-1);
            if ($1 == u || p == "" || p == "/") next;
            if (p == h || index(p, h "/") == 1 || index(h, p "/") == 1) { c++; }
        }
        END { print c+0 }
    ' "${ROOT_PREFIX}/etc/passwd" 2>/dev/null)"; then
        log_warn "Cannot verify home uniqueness for '$uname': $clean"
        return 1
    fi
    if [ "${conflict:-1}" -gt 0 ]; then
        log_warn "Refusing to delete shared/overlapping home directory for '$uname': $clean"
        return 1
    fi
    # Refuse if mountpoint or contains a nested mountpoint on real host (fail closed on mountinfo read error)
    if [ -z "$ROOT_PREFIX" ] && [ -d "$full" ]; then
        if command -v mountpoint >/dev/null 2>&1 && mountpoint -q -- "$full"; then
            log_warn "Refusing to delete mountpoint home directory for '$uname': $clean"
            return 1
        fi
        if [ -e /proc/self/mountinfo ]; then
            if [ ! -r /proc/self/mountinfo ]; then
                log_warn "Cannot read /proc/self/mountinfo to verify home directory safety for '$uname': $clean"
                return 1
            fi
            local mrc=0
            awk -v d="$full" '$5 == d || index($5, d "/") == 1 { f=1 } END { exit !f }' /proc/self/mountinfo 2>/dev/null && mrc=0 || mrc=$?
            if [ "$mrc" -eq 0 ]; then
                log_warn "Refusing to delete home directory containing mountpoint for '$uname': $clean"
                return 1
            fi
        fi
    fi
    return 0
}

# Detect OpenNebula one-context presence
has_one_context() {
    if [ -d "${ROOT_PREFIX}/etc/one-context.d" ] || [ -x "${ROOT_PREFIX}/usr/sbin/one-contextd" ] || [ -f "${ROOT_PREFIX}/usr/sbin/one-contextd" ]; then
        return 0
    fi
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl cat one-context.service >/dev/null 2>&1 || systemctl cat one-context-local.service >/dev/null 2>&1; then
            return 0
        fi
    fi
    return 1
}

# Check if root has a non-locked, non-empty password hash in /etc/shadow
root_has_usable_password() {
    local shadow="${ROOT_PREFIX}/etc/shadow"
    [ -r "$shadow" ] || return 1
    local hash
    hash="$(awk -F: '$1 == "root" { print $2; exit }' "$shadow" 2>/dev/null || true)"
    case "$hash" in
        ""|"!"|"*"|"!!"|"!*"|"x")
            return 1
            ;;
        !*)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

# Parse a single OpenSSH config file honoring Include position and Match boundaries.
# Uses globals: _SSHD_KEY_LC, _SSHD_MULTI, _SSHD_ACC, _SSHD_FOUND, _SSHD_SAW_INCLUDE
_parse_sshd_file() {
    local f="$1" depth="${2:-0}"
    [ -r "$f" ] || return 0
    [ "$depth" -le 8 ] || return 0

    local line k v inc_pat inc_full
    local -a inc_pats=() inc_matches=()
    local was_ng
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        [ -n "$line" ] || continue
        k="${line%%[[:space:]]*}"
        v="${line#"$k"}"
        v="${v#"${v%%[![:space:]]*}"}"
        v="${v%"${v##*[![:space:]]}"}"
        k="${k,,}"
        if [ "$k" = "match" ]; then
            break
        fi
        if [ "$k" = "include" ]; then
            _SSHD_SAW_INCLUDE=1
            read -ra inc_pats <<< "$v"
            for inc_pat in "${inc_pats[@]}"; do
                [ -n "$inc_pat" ] || continue
                case "$inc_pat" in
                    /*) inc_full="${ROOT_PREFIX}${inc_pat}" ;;
                    *)  inc_full="${ROOT_PREFIX}/etc/ssh/${inc_pat}" ;;
                esac
                was_ng=0
                shopt -q nullglob && was_ng=1
                shopt -s nullglob
                # shellcheck disable=SC2206
                inc_matches=( $inc_full )
                [ "$was_ng" -eq 0 ] && shopt -u nullglob
                # Lexical order per OpenSSH Include semantics
                if [ "${#inc_matches[@]}" -gt 0 ]; then
                    local sorted_f
                    while IFS= read -r sorted_f; do
                        [ -n "$sorted_f" ] || continue
                        _parse_sshd_file "$sorted_f" $((depth + 1))
                        if [ "$_SSHD_MULTI" != "multi" ] && [ "$_SSHD_FOUND" -eq 1 ]; then
                            return 0
                        fi
                    done < <(printf '%s\n' "${inc_matches[@]}" | sort)
                fi
            done
            continue
        fi
        if [ "$k" = "$_SSHD_KEY_LC" ]; then
            _SSHD_FOUND=1
            if [ "$_SSHD_MULTI" = "multi" ]; then
                _SSHD_ACC="${_SSHD_ACC:+$_SSHD_ACC }$v"
            else
                _SSHD_ACC="$v"
                return 0
            fi
        fi
    done < "$f"
    return 0
}

# Parse effective OpenSSH directive (first match wins for single-value; joins all lines for multi="multi";
# honors Include placement inside sshd_config; falls back to sshd_config.d/*.conf before sshd_config if no Include exists)
parse_sshd_config_files() {
    _SSHD_KEY_LC="$1"
    _SSHD_MULTI="${2:-}"
    _SSHD_ACC=""
    _SSHD_FOUND=0
    _SSHD_SAW_INCLUDE=0

    local main_cfg="${ROOT_PREFIX}/etc/ssh/sshd_config"
    if [ -r "$main_cfg" ]; then
        _parse_sshd_file "$main_cfg" 0
    fi

    # If sshd_config had no Include directive (or was absent), also scan sshd_config.d/*.conf lexically
    if [ "$_SSHD_SAW_INCLUDE" -eq 0 ] && { [ "$_SSHD_MULTI" = "multi" ] || [ "$_SSHD_FOUND" -eq 0 ]; }; then
        local drop_acc=""
        local orig_acc="$_SSHD_ACC" orig_found="$_SSHD_FOUND"
        _SSHD_ACC=""
        _SSHD_FOUND=0
        local was_ng=0
        shopt -q nullglob && was_ng=1
        shopt -s nullglob
        local files=( "${ROOT_PREFIX}/etc/ssh/sshd_config.d/"*.conf )
        [ "$was_ng" -eq 0 ] && shopt -u nullglob
        local f
        for f in "${files[@]}"; do
            _parse_sshd_file "$f" 1
            if [ "$_SSHD_MULTI" != "multi" ] && [ "$_SSHD_FOUND" -eq 1 ]; then
                break
            fi
        done
        if [ "$_SSHD_MULTI" = "multi" ]; then
            drop_acc="$_SSHD_ACC"
            _SSHD_ACC="${drop_acc:+$drop_acc }${orig_acc}"
            _SSHD_ACC="${_SSHD_ACC% }"
            if [ "$orig_found" -eq 1 ] || [ "$_SSHD_FOUND" -eq 1 ]; then
                _SSHD_FOUND=1
            fi
        elif [ "$_SSHD_FOUND" -eq 0 ]; then
            _SSHD_ACC="$orig_acc"
            _SSHD_FOUND="$orig_found"
        fi
    fi

    if [ "$_SSHD_FOUND" -eq 1 ]; then
        printf '%s' "$_SSHD_ACC"
        return 0
    fi
    return 1
}

# Check effective sshd value (prefers sshd -T on real host, falls back to config parser)
# Pass optional 2nd arg "multi" to join all matching lines (for DenyUsers/AllowUsers/DenyGroups/AllowGroups)
get_sshd_effective() {
    local key_lc="$1"
    local multi="${2:-}"
    if [ -z "$ROOT_PREFIX" ] && command -v sshd >/dev/null 2>&1; then
        local out
        if out="$(sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null)"; then
            local val
            if [ "$multi" = "multi" ]; then
                val="$(awk -v k="$key_lc" 'tolower($1) == k { $1=""; sub(/^[[:space:]]+/, ""); out=(out == "" ? $0 : out " " $0) } END { print out }' <<< "$out")"
            else
                val="$(awk -v k="$key_lc" 'tolower($1) == k { $1=""; sub(/^[[:space:]]+/, ""); print; exit }' <<< "$out")"
            fi
            if [ -n "$val" ]; then
                printf '%s' "$val"
                return 0
            fi
        fi
    fi
    parse_sshd_config_files "$key_lc" "$multi"
}

# Helper: check if OpenSSH pattern list matches root (no glob expansion, handles wildcards & negation)
list_matches_root() {
    local list="$1"
    local token pat
    local -a tokens=()
    read -ra tokens <<< "$list"
    for token in "${tokens[@]}"; do
        [ -n "$token" ] || continue
        case "$token" in
            !*)
                # Negated pattern: if it matches root, it explicitly excludes root
                pat="${token#!}"
                pat="${pat%%@*}"
                # shellcheck disable=SC2053
                if [[ "root" == $pat ]]; then
                    return 1
                fi
                continue
                ;;
        esac
        pat="${token%%@*}"
        # shellcheck disable=SC2053
        if [[ "root" == $pat ]]; then
            return 0
        fi
    done
    return 1
}

# Guarantee root SSH access before destructive changes and during final verification
check_root_ssh_access() {
    local mode="${1:-preflight}" # preflight | verify
    local ok=0

    # 1. Verify root account in /etc/passwd
    local passwd_file="${ROOT_PREFIX}/etc/passwd"
    if [ ! -r "$passwd_file" ]; then
        log_error "Root SSH check: cannot read $passwd_file"
        return 1
    fi
    local root_line
    root_line="$(awk -F: '$1 == "root" { print; exit }' "$passwd_file")"
    if [ -z "$root_line" ]; then
        log_error "Root SSH check: 'root' account missing from $passwd_file"
        return 1
    fi
    local _r_user _r_pw r_uid _r_gid _r_gecos _r_home r_shell
    IFS=: read -r _r_user _r_pw r_uid _r_gid _r_gecos _r_home r_shell <<< "$root_line"
    if [ "$r_uid" != "0" ]; then
        log_error "Root SSH check: 'root' does not have UID 0 (found: $r_uid)"
        return 1
    fi
    if is_nologin_shell "$r_shell"; then
        log_error "Root SSH check: 'root' has non-login shell ($r_shell)"
        return 1
    fi

    # 2. Check sshd.service unit state (if systemd is available)
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl cat sshd.service >/dev/null 2>&1; then
            local sshd_state
            sshd_state="$(systemctl is-enabled sshd.service 2>/dev/null || true)"
            case "$sshd_state" in
                disabled|masked|masked-runtime)
                    log_error "Root SSH check: sshd.service is $sshd_state"
                    return 1
                    ;;
            esac
        fi
    fi

    # 3. Inspect effective sshd settings
    local permit_root pubkey_auth pass_auth allow_users allow_groups deny_users deny_groups
    permit_root="$(get_sshd_effective permitrootlogin 2>/dev/null || true)"
    permit_root="${permit_root,,}"
    # OpenSSH default for PermitRootLogin is prohibit-password
    [ -n "$permit_root" ] || permit_root="prohibit-password"

    pubkey_auth="$(get_sshd_effective pubkeyauthentication 2>/dev/null || true)"
    pubkey_auth="${pubkey_auth,,}"
    [ -n "$pubkey_auth" ] || pubkey_auth="yes"

    pass_auth="$(get_sshd_effective passwordauthentication 2>/dev/null || true)"
    pass_auth="${pass_auth,,}"
    [ -n "$pass_auth" ] || pass_auth="yes"

    deny_users="$(get_sshd_effective denyusers multi 2>/dev/null || true)"
    deny_groups="$(get_sshd_effective denygroups multi 2>/dev/null || true)"
    allow_users="$(get_sshd_effective allowusers multi 2>/dev/null || true)"
    allow_groups="$(get_sshd_effective allowgroups multi 2>/dev/null || true)"

    case "$permit_root" in
        yes|prohibit-password|without-password) ;;
        *)
            log_error "Root SSH check: PermitRootLogin is '$permit_root' (not allowing interactive root login)"
            return 1
            ;;
    esac
    if [ -n "$deny_users" ] && list_matches_root "$deny_users"; then
        log_error "Root SSH check: DenyUsers blocks root ($deny_users)"
        return 1
    fi
    if [ -n "$deny_groups" ] && list_matches_root "$deny_groups"; then
        log_error "Root SSH check: DenyGroups blocks root ($deny_groups)"
        return 1
    fi
    if [ -n "$allow_users" ] && ! list_matches_root "$allow_users"; then
        log_error "Root SSH check: AllowUsers excludes root ($allow_users)"
        return 1
    fi
    if [ -n "$allow_groups" ] && ! list_matches_root "$allow_groups"; then
        log_error "Root SSH check: AllowGroups excludes root ($allow_groups)"
        return 1
    fi

    # 4. Ensure at least one viable authentication path remains after cleanup
    local pubkey_viable=0 pass_viable=0
    if [ "$pubkey_auth" != "no" ]; then
        if has_one_context; then
            pubkey_viable=1
        elif [ "$REMOVE_ROOT_AUTHORIZED_KEYS" -eq 0 ] && [ -s "${ROOT_PREFIX}/root/.ssh/authorized_keys" ]; then
            pubkey_viable=1
        fi
    fi

    if [ "$pass_auth" = "yes" ] && [ "$permit_root" = "yes" ] && root_has_usable_password; then
        pass_viable=1
    fi

    if [ "$pubkey_viable" -eq 1 ] || [ "$pass_viable" -eq 1 ]; then
        ok=1
    fi

    if [ "$ok" -ne 1 ]; then
        log_error "Root SSH check: no viable root SSH authentication method would remain (PermitRootLogin=$permit_root, PubkeyAuthentication=$pubkey_auth, PasswordAuthentication=$pass_auth, REMOVE_ROOT_AUTHORIZED_KEYS=$REMOVE_ROOT_AUTHORIZED_KEYS, one-context=$(has_one_context && echo yes || echo no))"
        return 1
    fi

    if [ "$mode" = "preflight" ]; then
        log_info "Root SSH access guarantee: OK (PermitRootLogin=$permit_root, pubkey_viable=$pubkey_viable, password_viable=$pass_viable)"
    fi
    return 0
}

# Discover local accounts and classify into TARGET_USERS vs PRESERVED_USERS
discover_local_users() {
    TARGET_USERS=()
    PRESERVED_USERS=()
    PRESERVED_SERVICE_HIGH=()

    local passwd_file="${ROOT_PREFIX}/etc/passwd"
    if [ ! -r "$passwd_file" ]; then
        log_error "Cannot read $passwd_file"
        PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
        return 1
    fi

    local uid_min uid_max
    uid_min="$(read_login_defs_val UID_MIN 1000)"
    uid_max="$(read_login_defs_val UID_MAX 60000)"
    log_info "Account classification range: UID_MIN=$uid_min UID_MAX=$uid_max (from login.defs / defaults)"

    local -A uid_counts=()
    local -a all_rows=()
    local line uname _pw uid gid _gecos home shell
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        case "$line" in
            \#*) continue ;;
        esac
        IFS=: read -r uname _pw uid gid _gecos home shell <<< "$line"
        if ! [[ "$uid" =~ ^[0-9]+$ ]] || ! [[ "$gid" =~ ^[0-9]+$ ]]; then
            log_warn "Skipping malformed passwd entry: $uname"
            continue
        fi
        # Extra UID 0 account check (fail-closed)
        if [ "$uid" -eq 0 ] && [ "$uname" != "root" ]; then
            log_error "Unexpected non-root account with UID 0: '$uname' (aborting for safety)"
            PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
        fi
        uid_counts["$uid"]=$(( ${uid_counts["$uid"]:-0} + 1 ))
        all_rows+=( "${uname}:${uid}:${gid}:${home}:${shell}" )
    done < "$passwd_file"

    local row
    for row in "${all_rows[@]}"; do
        IFS=: read -r uname uid gid home shell <<< "$row"

        # Always preserve root, UID 0, nobody, nfsnobody, out-of-range UIDs, non-login shells, KEEP_USERS
        if [ "$uname" = "root" ] || [ "$uid" -eq 0 ] || [ "$uname" = "nobody" ] || [ "$uname" = "nfsnobody" ]; then
            PRESERVED_USERS+=( "$row" )
            continue
        fi
        if [ "$uid" -lt "$uid_min" ] || [ "$uid" -gt "$uid_max" ]; then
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
            log_error "Invalid/unsafe username syntax in passwd: '$uname'"
            PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
            continue
        fi
        if [ "${uid_counts["$uid"]:-0}" -gt 1 ]; then
            log_error "Duplicate UID $uid detected for candidate user '$uname' (aborting for safety)"
            PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
            continue
        fi
        TARGET_USERS+=( "$row" )
    done

    return 0
}

# Collect ancestor PIDs of the current script (to avoid deleting the invoking user)
get_ancestor_pids() {
    local pid="$$" ppid
    while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
        printf '%s\n' "$pid"
        if [ -r "/proc/$pid/status" ]; then
            ppid="$(awk '$1 == "PPid:" { print $2; exit }' "/proc/$pid/status" 2>/dev/null || true)"
        elif [ -r "/proc/$pid/stat" ]; then
            # Parse after last ')' so spaces inside comm (e.g. "(tmux: server)") do not shift fields
            ppid="$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | awk '{print $2}' || true)"
        elif command -v ps >/dev/null 2>&1; then
            ppid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
        else
            break
        fi
        [ "$ppid" = "$pid" ] && break
        pid="$ppid"
    done
}

# Check if a target user owns an ancestor PID of the script (real host only)
user_owns_ancestor_pid() {
    local target_uid="$1"
    [ -z "$ROOT_PREFIX" ] || return 1
    command -v ps >/dev/null 2>&1 || return 1
    local apid owner_uid
    while IFS= read -r apid; do
        [ -n "$apid" ] || continue
        owner_uid="$(ps -o uid= -p "$apid" 2>/dev/null | tr -d ' ' || true)"
        if [ "$owner_uid" = "$target_uid" ]; then
            return 0
        fi
    done < <(get_ancestor_pids)
    return 1
}

# List active sessions/processes for a user (returns 0 if any active found, 1 if clean)
get_user_activity() {
    local uname="$1" uid="$2"
    local found=0 details=""

    if command -v who >/dev/null 2>&1; then
        local who_out
        who_out="$(who 2>/dev/null | awk -v u="$uname" '$1 == u { print }' || true)"
        if [ -n "$who_out" ]; then
            found=1
            details+="who: $(tr '\n' '; ' <<< "$who_out") "
        fi
    fi

    if command -v loginctl >/dev/null 2>&1; then
        local sess_out
        sess_out="$(loginctl list-sessions --no-legend 2>/dev/null | awk -v u="$uname" -v id="$uid" '$2 == id || $3 == u { print $1 }' | tr '\n' ' ' || true)"
        sess_out="${sess_out% }"
        if [ -n "$sess_out" ]; then
            found=1
            details+="loginctl-sessions: [$sess_out] "
        fi
    fi

    if command -v pgrep >/dev/null 2>&1; then
        local pids_e="" pids_r="" prc=0
        pids_e="$(pgrep -u "$uid" 2>/dev/null)" || prc=$?
        if [ "$prc" -ge 2 ]; then
            found=1
            details+="pgrep-euid-error(rc=$prc) "
        elif [ -n "$pids_e" ]; then
            found=1
            pids_e="$(tr '\n' ' ' <<< "$pids_e")"
            details+="pids: [${pids_e% }] "
        fi
        prc=0
        pids_r="$(pgrep -U "$uid" 2>/dev/null)" || prc=$?
        if [ "$prc" -ge 2 ]; then
            found=1
            details+="pgrep-ruid-error(rc=$prc) "
        elif [ -n "$pids_r" ] && [ -z "$pids_e" ]; then
            found=1
            pids_r="$(tr '\n' ' ' <<< "$pids_r")"
            details+="ruid-pids: [${pids_r% }] "
        fi
    fi

    if [ "$found" -eq 1 ]; then
        printf '%s' "${details% }"
        return 0
    fi
    return 1
}

# Pre-flight check for invoking user & active sessions/processes
check_user_sessions_and_procs() {
    local row uname uid gid home shell activity
    for row in "${TARGET_USERS[@]}"; do
        IFS=: read -r uname uid gid home shell <<< "$row"

        # Hard block if target user is SUDO_USER or owns an ancestor process
        if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" = "$uname" ]; then
            log_error "Cannot remove '$uname': matches SUDO_USER (run from a direct root session, not sudo)"
            PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
            continue
        fi
        if user_owns_ancestor_pid "$uid"; then
            log_error "Cannot remove '$uname' (uid=$uid): owns an ancestor process of this script"
            PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
            continue
        fi

        if activity="$(get_user_activity "$uname" "$uid")"; then
            if [ "$APPLY" -eq 0 ]; then
                if [ "$TERMINATE_USER_SESSIONS" -eq 1 ]; then
                    log_warn "Active session/process for '$uname' (uid=$uid): $activity (would be terminated in --apply)"
                else
                    log_warn "Active session/process for '$uname' (uid=$uid): $activity (--apply will block unless --terminate-user-sessions is set)"
                fi
            elif [ "$TERMINATE_USER_SESSIONS" -eq 0 ]; then
                log_error "Active session/process for '$uname' (uid=$uid): $activity (use --terminate-user-sessions or close sessions first)"
                PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
            else
                log_warn "Active session/process for '$uname' (uid=$uid): $activity (will terminate before removal)"
            fi
        fi
    done
}

# Check whether a UID has any running processes by EUID (-u) or RUID (-U).
# Returns: 0 = processes found, 1 = confirmed none, 2 = pgrep error (fail-closed).
user_has_procs() {
    local uid="$1"
    local rc_e=0 rc_r=0
    pgrep -u "$uid" >/dev/null 2>&1 || rc_e=$?
    pgrep -U "$uid" >/dev/null 2>&1 || rc_r=$?
    if [ "$rc_e" -ge 2 ] || [ "$rc_r" -ge 2 ]; then
        return 2
    fi
    if [ "$rc_e" -eq 0 ] || [ "$rc_r" -eq 0 ]; then
        return 0
    fi
    return 1
}

# Send signal via pkill; exit 1 ("no processes matched") is NOT an error, exit >=2 is.
pkill_uid_safe() {
    local sig="$1" flag="$2" uid="$3" prc=0
    echo "+ pkill $sig $flag $uid"
    pkill "$sig" "$flag" "$uid" >/dev/null 2>&1 || prc=$?
    if [ "$prc" -ge 2 ]; then
        log_error "ERROR: pkill $sig $flag $uid (rc=$prc)"
        FAILED=$((FAILED + 1))
        return 1
    fi
    return 0
}

# Terminate user sessions & processes (only called in --apply with TERMINATE_USER_SESSIONS=1)
terminate_user_activity() {
    local uname="$1" uid="$2"
    if command -v loginctl >/dev/null 2>&1; then
        local has_sess
        has_sess="$(loginctl list-sessions --no-legend 2>/dev/null | awk -v u="$uname" -v id="$uid" '$2 == id || $3 == u { print $1 }' || true)"
        if [ -n "$has_sess" ]; then
            act_cmd loginctl terminate-user "$uname" || true
        fi
    fi
    if command -v pkill >/dev/null 2>&1 && command -v pgrep >/dev/null 2>&1; then
        local st=0
        user_has_procs "$uid" || st=$?
        if [ "$st" -eq 2 ]; then
            log_error "ERROR: pgrep failed checking processes for '$uname' (uid=$uid)"
            FAILED=$((FAILED + 1))
            return 1
        fi
        if [ "$st" -eq 0 ]; then
            pkill_uid_safe -TERM -u "$uid" || return 1
            pkill_uid_safe -TERM -U "$uid" || return 1
            local i=0
            while [ "$i" -lt 6 ]; do
                st=0
                user_has_procs "$uid" || st=$?
                [ "$st" -ne 0 ] && break
                sleep 0.5
                i=$((i + 1))
            done
            if [ "$st" -eq 2 ]; then
                log_error "ERROR: pgrep failed verifying termination for '$uname' (uid=$uid)"
                FAILED=$((FAILED + 1))
                return 1
            fi
            if [ "$st" -eq 0 ]; then
                pkill_uid_safe -KILL -u "$uid" || return 1
                pkill_uid_safe -KILL -U "$uid" || return 1
                sleep 0.5
                st=0
                user_has_procs "$uid" || st=$?
            fi
            if [ "$st" -eq 0 ]; then
                log_error "Processes still running for '$uname' (uid=$uid) after SIGKILL"
                FAILED=$((FAILED + 1))
                return 1
            elif [ "$st" -eq 2 ]; then
                log_error "ERROR: pgrep failed confirming termination for '$uname' (uid=$uid)"
                FAILED=$((FAILED + 1))
                return 1
            fi
        fi
    fi
    return 0
}

# Validate full sudoers configuration (rollback helper)
validate_full_sudoers() {
    if ! command -v visudo >/dev/null 2>&1; then
        return 0
    fi
    if [ -n "$ROOT_PREFIX" ]; then
        if [ -f "${ROOT_PREFIX}/etc/sudoers" ]; then
            visudo -cf "${ROOT_PREFIX}/etc/sudoers" >/dev/null 2>&1
        else
            return 0
        fi
    else
        visudo -c >/dev/null 2>&1
    fi
}

# Safely remove/edit sudoers rules for a single user with full visudo validation and rollback
clean_user_sudoers() {
    local uname="$1"
    local rc=0
    local uname_re
    uname_re="$(escape_ere "$uname")"
    # Match standalone single-user rule lines (never %group, User_Alias, #include, or comma lists like "alice,bob" / "alice ,bob")
    local line_re="^[[:space:]]*${uname_re}[[:space:]]+[^,]"
    local ambig_re="^[[:space:]]*(User_Alias[[:space:]].*\b${uname_re}\b|Defaults:${uname_re}\b|${uname_re}[[:space:]]*,|[^#[:space:]].*,[[:space:]]*${uname_re}[[:space:],])"
    local include_re='^[[:space:]]*[#@]include(dir)?[[:space:]]'

    local sudoers_dir="${ROOT_PREFIX}/etc/sudoers.d"
    if [ -d "$sudoers_dir" ]; then
        local was_nullglob=0
        shopt -q nullglob && was_nullglob=1
        shopt -s nullglob
        local files=( "$sudoers_dir/"* )
        [ "$was_nullglob" -eq 0 ] && shopt -u nullglob

        local f base matching_lines other_lines inc_lines backup_f
        for f in "${files[@]}"; do
            [ -f "$f" ] && [ ! -L "$f" ] || continue
            base="$(basename "$f")"
            case "$base" in
                README|*~|*.rpmnew|*.rpmsave|*.bak) continue ;;
            esac
            if grep -qE "$ambig_re" "$f" 2>/dev/null; then
                log_error "ERROR: ambiguous sudoers rule (list/alias/Defaults) references '$uname' in $f — clean manually"
                FAILED=$((FAILED + 1))
                rc=1
                continue
            fi
            matching_lines="$(grep -cE "$line_re" "$f" 2>/dev/null || true)"
            if [ "${matching_lines:-0}" -gt 0 ]; then
                # Count non-comment, non-blank lines (TREATING #include/#includedir/@include/@includedir AS ACTIVE!)
                inc_lines="$(grep -cE "$include_re" "$f" 2>/dev/null || true)"
                other_lines="$(grep -vE '^[[:space:]]*(#|$)' "$f" | grep -cvE "$line_re" 2>/dev/null || true)"
                if [ "${other_lines:-0}" -eq 0 ] && [ "${inc_lines:-0}" -eq 0 ]; then
                    if [ "$APPLY" -eq 1 ]; then
                        backup_f="$(mktemp "${ROOT_PREFIX}/run/.sudoers-bak.XXXXXX" 2>/dev/null || mktemp)" || {
                            log_error "ERROR: mktemp failed for backup of $f"
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        }
                        if ! cp -p -- "$f" "$backup_f"; then
                            rm -f -- "$backup_f"
                            log_error "ERROR: failed backing up $f"
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        fi
                        if act_cmd rm -f -- "$f"; then
                            if command -v visudo >/dev/null 2>&1 && ! validate_full_sudoers; then
                                log_error "ERROR: full visudo validation failed after removing $f — rolling back"
                                mv -f -- "$backup_f" "$f" || true
                                FAILED=$((FAILED + 1))
                                rc=1
                                continue
                            fi
                        else
                            rc=1
                        fi
                        rm -f -- "$backup_f"
                    else
                        echo "  [dry-run] rm -f -- $f"
                    fi
                else
                    if [ "$APPLY" -eq 1 ]; then
                        if ! command -v visudo >/dev/null 2>&1; then
                            log_error "ERROR: visudo not available; refusing to edit mixed sudoers file $f"
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        fi
                        local tmpf
                        tmpf="$(mktemp "${sudoers_dir}/.tmp-clean.XXXXXX")" || {
                            log_error "ERROR: mktemp failed in $sudoers_dir"
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        }
                        backup_f="$(mktemp "${ROOT_PREFIX}/run/.sudoers-bak.XXXXXX" 2>/dev/null || mktemp)" || {
                            rm -f -- "$tmpf"
                            log_error "ERROR: mktemp failed for backup of $f"
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        }
                        if ! cp -p -- "$f" "$backup_f"; then
                            rm -f -- "$tmpf" "$backup_f"
                            log_error "ERROR: failed backing up $f"
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        fi
                        if ! grep -vE "$line_re" "$f" > "$tmpf"; then
                            : > "$tmpf"
                        fi
                        if ! chmod 0440 "$tmpf"; then
                            log_error "ERROR: chmod 0440 failed on $tmpf"
                            rm -f -- "$tmpf" "$backup_f"
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        fi
                        if ! visudo -cf "$tmpf" >/dev/null 2>&1; then
                            log_error "ERROR: visudo validation failed after stripping '$uname' from $f (original kept)"
                            rm -f -- "$tmpf" "$backup_f"
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        fi
                        echo "+ strip individual sudo rules for '$uname' from $f"
                        if ! mv -f -- "$tmpf" "$f"; then
                            log_error "ERROR: failed updating $f"
                            rm -f -- "$tmpf" "$backup_f"
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        fi
                        if ! validate_full_sudoers; then
                            log_error "ERROR: full visudo validation failed after updating $f — rolling back"
                            mv -f -- "$backup_f" "$f" || true
                            FAILED=$((FAILED + 1))
                            rc=1
                            continue
                        fi
                        if [ -z "$ROOT_PREFIX" ] && command -v restorecon >/dev/null 2>&1; then
                            restorecon -- "$f" >/dev/null 2>&1 || true
                        fi
                        rm -f -- "$backup_f"
                    else
                        echo "  [dry-run] strip $matching_lines sudo rule line(s) for '$uname' from $f"
                    fi
                fi
            elif [ "$base" = "$uname" ]; then
                # Remove only if file has no active rules and no #include/@include directives
                inc_lines="$(grep -cE "$include_re" "$f" 2>/dev/null || true)"
                other_lines="$(grep -cvE '^[[:space:]]*(#|$)' "$f" 2>/dev/null || true)"
                if [ "${other_lines:-0}" -eq 0 ] && [ "${inc_lines:-0}" -eq 0 ]; then
                    act_cmd rm -f -- "$f" || rc=1
                fi
            fi
        done
    fi

    # Check main /etc/sudoers for individual rule lines belonging to this user
    local main_sudoers="${ROOT_PREFIX}/etc/sudoers"
    if [ -f "$main_sudoers" ] && [ ! -L "$main_sudoers" ]; then
        if grep -qE "$ambig_re" "$main_sudoers" 2>/dev/null; then
            log_error "ERROR: ambiguous sudoers rule (list/alias/Defaults) references '$uname' in $main_sudoers — clean manually"
            FAILED=$((FAILED + 1))
            return 1
        fi
        local main_matches
        main_matches="$(grep -cE "$line_re" "$main_sudoers" 2>/dev/null || true)"
        if [ "${main_matches:-0}" -gt 0 ]; then
            if [ "$APPLY" -eq 1 ]; then
                if ! command -v visudo >/dev/null 2>&1; then
                    log_error "ERROR: visudo not available; refusing to edit $main_sudoers"
                    FAILED=$((FAILED + 1))
                    return 1
                fi
                local tmp_main backup_main
                tmp_main="$(mktemp "${ROOT_PREFIX}/etc/.sudoers-clean.XXXXXX")" || {
                    log_error "ERROR: mktemp failed for $main_sudoers"
                    FAILED=$((FAILED + 1))
                    return 1
                }
                backup_main="$(mktemp "${ROOT_PREFIX}/run/.sudoers-bak.XXXXXX" 2>/dev/null || mktemp)" || {
                    rm -f -- "$tmp_main"
                    log_error "ERROR: mktemp failed for backup of $main_sudoers"
                    FAILED=$((FAILED + 1))
                    return 1
                }
                if ! cp -p -- "$main_sudoers" "$backup_main"; then
                    rm -f -- "$tmp_main" "$backup_main"
                    log_error "ERROR: failed backing up $main_sudoers"
                    FAILED=$((FAILED + 1))
                    return 1
                fi
                grep -vE "$line_re" "$main_sudoers" > "$tmp_main" || true
                if ! chmod 0440 "$tmp_main"; then
                    log_error "ERROR: chmod 0440 failed on $tmp_main"
                    rm -f -- "$tmp_main" "$backup_main"
                    FAILED=$((FAILED + 1))
                    return 1
                fi
                if ! visudo -cf "$tmp_main" >/dev/null 2>&1; then
                    log_error "ERROR: visudo validation failed after stripping '$uname' from $main_sudoers (original kept)"
                    rm -f -- "$tmp_main" "$backup_main"
                    FAILED=$((FAILED + 1))
                    return 1
                fi
                echo "+ strip individual sudo rules for '$uname' from $main_sudoers"
                if ! mv -f -- "$tmp_main" "$main_sudoers"; then
                    log_error "ERROR: failed updating $main_sudoers"
                    rm -f -- "$tmp_main" "$backup_main"
                    FAILED=$((FAILED + 1))
                    return 1
                fi
                if ! validate_full_sudoers; then
                    log_error "ERROR: full visudo validation failed after updating $main_sudoers — rolling back"
                    mv -f -- "$backup_main" "$main_sudoers" || true
                    FAILED=$((FAILED + 1))
                    return 1
                fi
                rm -f -- "$backup_main"
            else
                echo "  [dry-run] strip $main_matches sudo rule line(s) for '$uname' from $main_sudoers"
            fi
        fi
    fi
    return "$rc"
}

# Remove cron and at jobs for a single user
clean_user_cron_at() {
    local uname="$1" uid="$2"
    if [ -z "$ROOT_PREFIX" ] && command -v crontab >/dev/null 2>&1; then
        if crontab -l -u "$uname" >/dev/null 2>&1; then
            act_cmd crontab -r -u "$uname" || true
        fi
    fi
    rm_file_if_exists "${ROOT_PREFIX}/var/spool/cron/${uname}"
    rm_file_if_exists "${ROOT_PREFIX}/var/spool/cron/crontabs/${uname}"

    # Remove per-user drop-in in /etc/cron.d or warn if a root-owned file references the user
    local crond="${ROOT_PREFIX}/etc/cron.d"
    if [ -d "$crond" ]; then
        local was_nullglob=0
        shopt -q nullglob && was_nullglob=1
        shopt -s nullglob
        local cfiles=( "$crond/"* )
        [ "$was_nullglob" -eq 0 ] && shopt -u nullglob
        local cf cbase fuid
        for cf in "${cfiles[@]}"; do
            [ -f "$cf" ] && [ ! -L "$cf" ] || continue
            cbase="$(basename "$cf")"
            fuid=""
            if [ -z "$ROOT_PREFIX" ]; then
                fuid="$(stat -c '%u' "$cf" 2>/dev/null || true)"
            fi
            if [ "$cbase" = "$uname" ] || { [ -n "$fuid" ] && [ "$fuid" = "$uid" ]; }; then
                act_cmd rm -f -- "$cf"
            else
                local uname_re
                uname_re="$(escape_ere "$uname")"
                if grep -qE "^[[:space:]]*[^#[:space:]]+([[:space:]]+[^[:space:]]+){4}[[:space:]]+${uname_re}[[:space:]]+" "$cf" 2>/dev/null; then
                    log_warn "Cron file $cf references removed user '$uname' — review manually"
                fi
            fi
        done
    fi

    # Remove queued at jobs owned by $uid (real host only, skipping .SEQ)
    local atdir="${ROOT_PREFIX}/var/spool/at"
    if [ -z "$ROOT_PREFIX" ] && [ -d "$atdir" ]; then
        local af
        while IFS= read -r af; do
            [ -n "$af" ] || continue
            act_cmd rm -f -- "$af"
        done < <(find "$atdir" -maxdepth 1 -type f ! -name '.SEQ' -user "$uid" 2>/dev/null || true)
    fi
}

# Remove SSH keys for a single user
clean_user_ssh_keys() {
    local uname="$1" home="$2"
    if is_safe_user_home "$uname" "$home"; then
        local sshdir="${ROOT_PREFIX}${home%/}/.ssh"
        if [ -e "$sshdir" ] || [ -L "$sshdir" ]; then
            act_cmd rm -rf --one-file-system -- "$sshdir"
        fi
    fi
    rm_file_if_exists "${ROOT_PREFIX}/etc/ssh/authorized_keys/${uname}"
    rm_file_if_exists "${ROOT_PREFIX}/etc/ssh/authorized_keys.d/${uname}"
}

# Check if a group exists in /etc/group with no members and is not a primary group of any passwd user
group_is_empty_orphan() {
    local gname="$1"
    local gfile="${ROOT_PREFIX}/etc/group"
    local pfile="${ROOT_PREFIX}/etc/passwd"
    [ -r "$gfile" ] && [ -r "$pfile" ] || return 1
    local gline
    gline="$(awk -F: -v g="$gname" '$1 == g { print; exit }' "$gfile")"
    [ -n "$gline" ] || return 1
    local _gn _gp gid members
    IFS=: read -r _gn _gp gid members <<< "$gline"
    # Refuse system groups or groups with explicit members
    [ -z "$members" ] || return 1
    local uid_min
    uid_min="$(read_login_defs_val UID_MIN 1000)"
    [ "$gid" -ge "$uid_min" ] 2>/dev/null || return 1
    # Check no remaining passwd entry uses this GID as primary group
    local used
    used="$(awk -F: -v id="$gid" '$4 == id { c++ } END { print c+0 }' "$pfile")"
    [ "$used" -eq 0 ]
}

# Verify user is absent from /etc/passwd and artifacts removed
verify_users_removed() {
    local passwd_file="${ROOT_PREFIX}/etc/passwd"
    [ -r "$passwd_file" ] || return 1

    # Explicitly confirm none of the targeted usernames still exist
    local row tu
    for row in "${TARGET_USERS[@]}"; do
        IFS=: read -r tu _ <<< "$row"
        if awk -F: -v u="$tu" '$1 == u { f=1 } END { exit !f }' "$passwd_file"; then
            log_error "Verification: targeted user '$tu' still present in $passwd_file"
            return 1
        fi
    done

    # Check 0 regular local users remain
    local uid_min uid_max
    uid_min="$(read_login_defs_val UID_MIN 1000)"
    uid_max="$(read_login_defs_val UID_MAX 60000)"
    local line uname _pw uid _gid _gecos _home shell
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        case "$line" in \#*) continue ;; esac
        IFS=: read -r uname _pw uid _gid _gecos _home shell <<< "$line"
        [ -n "$uname" ] && [[ "$uid" =~ ^[0-9]+$ ]] || continue
        if [ "$uname" = "root" ] || [ "$uid" -eq 0 ] || [ "$uname" = "nobody" ] || [ "$uname" = "nfsnobody" ]; then
            continue
        fi
        if [ "$uid" -lt "$uid_min" ] || [ "$uid" -gt "$uid_max" ]; then
            continue
        fi
        if is_nologin_shell "$shell" || is_in_keep_users "$uname"; then
            continue
        fi
        log_error "Verification: regular local user '$uname' (uid=$uid) still present in $passwd_file"
        return 1
    done < "$passwd_file"
    return 0
}

verify_preserved_users_intact() {
    local passwd_file="${ROOT_PREFIX}/etc/passwd"
    [ -r "$passwd_file" ] || return 1
    local row uname uid
    for row in "${PRESERVED_USERS[@]}"; do
        IFS=: read -r uname uid _ <<< "$row"
        if ! awk -F: -v u="$uname" -v id="$uid" '$1 == u && $3 == id { f=1 } END { exit !f }' "$passwd_file"; then
            log_error "Verification: preserved system/service account '$uname' (uid=$uid) is MISSING from $passwd_file"
            return 1
        fi
    done
    return 0
}

verify_user_artifacts_absent() {
    local row uname uid _gid home _shell
    for row in "${TARGET_USERS[@]}"; do
        IFS=: read -r uname uid _gid home _shell <<< "$row"
        if is_safe_user_home "$uname" "$home"; then
            if [ -e "${ROOT_PREFIX}${home%/}" ] || [ -L "${ROOT_PREFIX}${home%/}" ]; then
                return 1
            fi
        fi
        if [ -e "${ROOT_PREFIX}/var/spool/cron/${uname}" ] || [ -e "${ROOT_PREFIX}/var/spool/cron/crontabs/${uname}" ]; then
            return 1
        fi
        if [ -e "${ROOT_PREFIX}/var/lib/systemd/linger/${uname}" ]; then
            return 1
        fi
        if [ -e "${ROOT_PREFIX}/var/spool/mail/${uname}" ] || [ -e "${ROOT_PREFIX}/var/mail/${uname}" ]; then
            return 1
        fi
        if [ -e "${ROOT_PREFIX}/run/user/${uid}" ]; then
            return 1
        fi
        if [ -e "${ROOT_PREFIX}/etc/ssh/authorized_keys/${uname}" ] || [ -e "${ROOT_PREFIX}/etc/ssh/authorized_keys.d/${uname}" ]; then
            return 1
        fi
        # Ensure no remaining individual sudoers rule lines for $uname
        local uname_re line_re
        uname_re="$(escape_ere "$uname")"
        line_re="^[[:space:]]*${uname_re}[[:space:]]+"
        if [ -f "${ROOT_PREFIX}/etc/sudoers" ] && grep -qE "$line_re" "${ROOT_PREFIX}/etc/sudoers" 2>/dev/null; then
            return 1
        fi
        if [ -d "${ROOT_PREFIX}/etc/sudoers.d" ]; then
            local was_nullglob=0 sf sbase
            shopt -q nullglob && was_nullglob=1
            shopt -s nullglob
            local sfiles=( "${ROOT_PREFIX}/etc/sudoers.d/"* )
            [ "$was_nullglob" -eq 0 ] && shopt -u nullglob
            for sf in "${sfiles[@]}"; do
                [ -f "$sf" ] && [ ! -L "$sf" ] || continue
                sbase="$(basename "$sf")"
                case "$sbase" in
                    README|*~|*.rpmnew|*.rpmsave|*.bak) continue ;;
                esac
                if grep -qE "$line_re" "$sf" 2>/dev/null; then
                    return 1
                fi
            done
        fi
    done
    return 0
}

verify_visudo_ok() {
    if ! command -v visudo >/dev/null 2>&1; then
        return 0
    fi
    if [ -n "$ROOT_PREFIX" ]; then
        if [ -f "${ROOT_PREFIX}/etc/sudoers" ]; then
            visudo -cf "${ROOT_PREFIX}/etc/sudoers" >/dev/null 2>&1
        else
            return 0
        fi
    else
        visudo -c >/dev/null 2>&1
    fi
}

log_info "Mode: $([ "$APPLY" -eq 1 ] && echo APPLY || echo DRY-RUN) (version $VERSION)"

# ---------------------------------------------------------------
step "0. Inventory and pre-flight checks (read-only)"
if [ -r "${ROOT_PREFIX}/etc/os-release" ]; then
    os_pretty="$(awk -F= '$1=="PRETTY_NAME" { gsub(/^"|"$/, "", $2); print $2 }' "${ROOT_PREFIX}/etc/os-release" 2>/dev/null || true)"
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

# Count SSH host keys without ls (ShellCheck SC2012 clean, zero eval)
was_ng=0
shopt -q nullglob && was_ng=1
shopt -s nullglob
ssh_host_files=( "${ROOT_PREFIX}/etc/ssh/ssh_host_"* )
[ "$was_ng" -eq 0 ] && shopt -u nullglob
echo "  ssh host keys: ${#ssh_host_files[@]} files ($([ "$REMOVE_SSH_HOST_KEYS" -eq 1 ] && echo 'removed in step 10' || echo 'kept'))"
echo "  one-context detected: $(has_one_context && echo yes || echo no)"

if [ "$REMOVE_LOCAL_USERS" -eq 1 ]; then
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

    if ! check_root_ssh_access preflight; then
        PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
    fi
    check_user_sessions_and_procs
else
    # R12: always run root SSH pre-flight when /etc/passwd exists
    if [ -r "${ROOT_PREFIX}/etc/passwd" ]; then
        if ! check_root_ssh_access preflight; then
            PREFLIGHT_FAILED=$((PREFLIGHT_FAILED + 1))
        fi
    fi
fi

# Fail closed BEFORE any destructive operations if pre-flight failed
if [ "$PREFLIGHT_FAILED" -gt 0 ]; then
    if [ "$APPLY" -eq 1 ]; then
        log_error "Pre-flight failed with $PREFLIGHT_FAILED error(s). Aborting BEFORE making any changes."
        exit 1
    else
        log_warn "Pre-flight reported $PREFLIGHT_FAILED issue(s) (dry-run continues; --apply would abort before changes)."
    fi
fi

# ---------------------------------------------------------------
step "1. Regular local users removal (system/service accounts and root preserved)"
if [ "$REMOVE_LOCAL_USERS" -eq 1 ]; then
    if [ "${#TARGET_USERS[@]}" -eq 0 ]; then
        log_info "No regular local users to remove (already clean)"
    else
        for row in "${TARGET_USERS[@]}"; do
            IFS=: read -r uname uid gid home shell <<< "$row"
            log_info "Processing user '$uname' (uid=$uid, home=$home)"

            # Clean & validate sudoers FIRST so a sudoers error never leaves the user locked or stripped of SSH/cron (R10)
            if ! clean_user_sudoers "$uname"; then
                log_error "Skipping '$uname' because sudoers cleanup failed (account untouched; re-run after fixing)"
                continue
            fi

            # Lock account before terminating sessions/processes (if usermod is available)
            if command -v usermod >/dev/null 2>&1; then
                act_cmd usermod -L -e 1 -- "$uname" || true
            fi

            # Terminate active sessions/processes when explicitly requested
            if [ "$APPLY" -eq 1 ] && [ "$TERMINATE_USER_SESSIONS" -eq 1 ]; then
                terminate_user_activity "$uname" "$uid" || continue
            fi

            # Remove SSH keys, cron/at jobs, linger, mail, runtime dir
            clean_user_ssh_keys "$uname" "$home"
            clean_user_cron_at "$uname" "$uid"
            rm_file_if_exists "${ROOT_PREFIX}/var/lib/systemd/linger/${uname}"
            rm_file_if_exists "${ROOT_PREFIX}/var/spool/mail/${uname}"
            rm_file_if_exists "${ROOT_PREFIX}/var/mail/${uname}"
            if [ -d "${ROOT_PREFIX}/run/user/${uid}" ] && [ ! -L "${ROOT_PREFIX}/run/user/${uid}" ]; then
                act_cmd rm -rf --one-file-system -- "${ROOT_PREFIX}/run/user/${uid}"
            fi

            # Delete user account via userdel (no -f!)
            userdel_ok=0
            if command -v userdel >/dev/null 2>&1; then
                if is_safe_user_home "$uname" "$home" && [ -d "${ROOT_PREFIX}${home%/}" ]; then
                    if act_cmd userdel -r -- "$uname"; then userdel_ok=1; fi
                else
                    if act_cmd userdel -- "$uname"; then userdel_ok=1; fi
                fi
            else
                log_error "ERROR: userdel command not found; cannot remove '$uname'"
                FAILED=$((FAILED + 1))
                continue
            fi

            # Ensure safe home directory is gone ONLY if userdel succeeded (never after a failed userdel)
            if [ "$APPLY" -eq 1 ] && [ "$userdel_ok" -eq 1 ] && is_safe_user_home "$uname" "$home"; then
                if [ -e "${ROOT_PREFIX}${home%/}" ] || [ -L "${ROOT_PREFIX}${home%/}" ]; then
                    act_cmd rm -rf --one-file-system -- "${ROOT_PREFIX}${home%/}"
                fi
            fi

            # Clean orphaned personal group if no members remain
            if [ "$userdel_ok" -eq 1 ] && command -v groupdel >/dev/null 2>&1 && group_is_empty_orphan "$uname"; then
                act_cmd groupdel -- "$uname"
            fi
        done

        # Validate sudoers after all user edits
        if command -v visudo >/dev/null 2>&1; then
            if [ -n "$ROOT_PREFIX" ] && [ -f "${ROOT_PREFIX}/etc/sudoers" ]; then
                act_cmd visudo -cf "${ROOT_PREFIX}/etc/sudoers"
            elif [ -z "$ROOT_PREFIX" ]; then
                act_cmd visudo -c
            fi
        fi
    fi
else
    log_info "skipped (REMOVE_LOCAL_USERS=0)"
fi

# ---------------------------------------------------------------
step "2. Package manager cache (run BEFORE log truncation)"
if command -v dnf >/dev/null 2>&1; then
    act_cmd dnf clean all
else
    echo "  - skipped (not present): dnf"
fi
if command -v dnf5 >/dev/null 2>&1; then
    dnf_path="$(command -v dnf || true)"
    dnf5_path="$(command -v dnf5 || true)"
    if [ -z "$dnf_path" ] || [ "$(readlink -f "$dnf_path" 2>/dev/null || echo "$dnf_path")" != "$(readlink -f "$dnf5_path" 2>/dev/null || echo "$dnf5_path")" ]; then
        act_cmd dnf5 clean all
    fi
fi

# ---------------------------------------------------------------
step "3. journald: rotate and drop archives"
if command -v journalctl >/dev/null 2>&1; then
    journald_active=0
    if [ -n "$ROOT_PREFIX" ]; then
        # Fixture/test mode: rely on stubbed systemctl
        if command -v systemctl >/dev/null 2>&1 && systemctl cat systemd-journald.service >/dev/null 2>&1; then
            if systemctl is-active --quiet systemd-journald.service 2>/dev/null; then
                journald_active=1
            fi
        elif ! command -v systemctl >/dev/null 2>&1; then
            journald_active=1
        fi
    else
        # Real host/container mode: require live systemd AND active journald
        # (do NOT check socket files with -S: RemoveOnStop=no leaves them behind after stop)
        if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-journald.service 2>/dev/null; then
            journald_active=1
        fi
    fi
    if [ "$journald_active" -eq 1 ]; then
        act_cmd journalctl --rotate
        act_cmd journalctl --vacuum-time=1s
    else
        echo "  - skipped (not active): systemd-journald"
    fi
else
    echo "  - skipped (not present): journalctl"
fi

# ---------------------------------------------------------------
step "4. Stop daemons that keep log files open"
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
    if systemctl cat rsyslog.service >/dev/null 2>&1; then
        act_cmd systemctl stop rsyslog
    else
        echo "  - skipped (not present): rsyslog"
    fi

    journald_units=()
    for u in systemd-journald.service systemd-journald.socket systemd-journald-dev-log.socket systemd-journald-audit.socket; do
        if systemctl cat "$u" >/dev/null 2>&1; then
            journald_units+=( "$u" )
        fi
    done
    if [ "${#journald_units[@]}" -gt 0 ]; then
        act_cmd systemctl stop "${journald_units[@]}"
    else
        echo "  - skipped (not present): systemd-journald"
    fi
else
    echo "  - skipped (not present): systemctl"
fi

# ---------------------------------------------------------------
step "5. Journal directories and rsyslog cursor state"
clean_dir_contents "${ROOT_PREFIX}/var/log/journal"
clean_dir_contents "${ROOT_PREFIX}/run/log/journal"
rm_file_if_exists "${ROOT_PREFIX}/var/lib/rsyslog/imjournal.state"

# ---------------------------------------------------------------
step "6. /var/log archives, truncation, and login databases (wtmpdb/lastlog2)"
# /var/log/audit is commonly a separate CIS partition, so iterate both with -xdev on each.
for log_root in "${ROOT_PREFIX}/var/log" "${ROOT_PREFIX}/var/log/audit"; do
    [ -d "$log_root" ] && [ ! -L "$log_root" ] || continue
    if [ "$APPLY" -eq 1 ]; then
        echo "+ delete rotated/dated archives in $log_root"
        if ! find "$log_root" -xdev -type f \( -name "*.gz" -o -name "*.xz" -o -name "*.bz2" -o -regex '.*\.[0-9]+$' -o -name "*-20[0-9][0-9][01][0-9][0-3][0-9]*" \) -delete; then
            log_error "ERROR: failed removing rotated/dated archives in $log_root"
            FAILED=$((FAILED + 1))
        fi
    else
        echo "  [dry-run] delete rotated/dated archives in $log_root"
    fi
done

if [ -e "${ROOT_PREFIX}/var/log/anaconda" ] || [ -L "${ROOT_PREFIX}/var/log/anaconda" ]; then
    act_cmd rm -rf --one-file-system -- "${ROOT_PREFIX}/var/log/anaconda"
fi

for log_root in "${ROOT_PREFIX}/var/log" "${ROOT_PREFIX}/var/log/audit"; do
    [ -d "$log_root" ] && [ ! -L "$log_root" ] || continue
    if [ "$APPLY" -eq 1 ]; then
        echo "+ truncate regular log files in $log_root (skipping SQLite *.db*)"
        if ! find "$log_root" -xdev -type f ! -name "*.db" ! -name "*.db-wal" ! -name "*.db-shm" -exec truncate -s 0 -- {} +; then
            log_error "ERROR: failed truncating log files in $log_root"
            FAILED=$((FAILED + 1))
        fi
    else
        echo "  [dry-run] truncate regular log files in $log_root (skipping SQLite *.db*)"
    fi
done

# Clean AlmaLinux 10 / modern SQLite login databases if present (wtmpdb, lastlog2)
for db_pattern in \
    "${ROOT_PREFIX}/var/lib/wtmpdb/wtmp.db"* \
    "${ROOT_PREFIX}/var/log/wtmp.db"* \
    "${ROOT_PREFIX}/var/lib/lastlog/lastlog2.db"*; do
    rm_file_if_exists "$db_pattern"
done

# ---------------------------------------------------------------
step "7. Temporary files (/tmp and /var/tmp)"
for tmp_root in "${ROOT_PREFIX}/tmp" "${ROOT_PREFIX}/var/tmp"; do
    [ -d "$tmp_root" ] && [ ! -L "$tmp_root" ] || continue
    for oscap_path in "${tmp_root}/oscap."*; do
        if [ -e "$oscap_path" ] || [ -L "$oscap_path" ]; then
            act_cmd rm -rf --one-file-system -- "$oscap_path"
        fi
    done
done

for d in "${ROOT_PREFIX}/tmp" "${ROOT_PREFIX}/var/tmp"; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    if [ "$APPLY" -eq 1 ]; then
        echo "+ clean $d (keeping systemd-private-*, .X11-unix, .ICE-unix, .font-unix, .XIM-unix, lost+found)"
        if ! find "$d" -xdev -mindepth 1 -maxdepth 1 \
            ! -name "systemd-private-*" \
            ! -name ".X11-unix" \
            ! -name ".ICE-unix" \
            ! -name ".font-unix" \
            ! -name ".XIM-unix" \
            ! -name "lost+found" \
            -exec rm -rf --one-file-system -- {} +; then
            log_error "ERROR: failed cleaning $d"
            FAILED=$((FAILED + 1))
        fi
    else
        echo "  [dry-run] clean $d (keeping systemd-private-*, .X11-unix, .ICE-unix, .font-unix, .XIM-unix, lost+found)"
    fi
done

# ---------------------------------------------------------------
step "8. Installation and session artifacts"
rm_file_if_exists "${ROOT_PREFIX}/root/anaconda-ks.cfg"
for rpm_path in "${ROOT_PREFIX}/root/one-context-"*.rpm; do
    rm_file_if_exists "$rpm_path"
done
rm_file_if_exists "${ROOT_PREFIX}/root/.viminfo"
rm_file_if_exists "${ROOT_PREFIX}/root/.lesshst"
rm_file_if_exists "${ROOT_PREFIX}/root/.wget-hsts"
for root_ssh_art in "${ROOT_PREFIX}/root/.ssh/id_"*; do
    rm_file_if_exists "$root_ssh_art"
done
rm_file_if_exists "${ROOT_PREFIX}/root/.ssh/known_hosts"
rm_file_if_exists "${ROOT_PREFIX}/root/.ssh/known_hosts.old"
if [ "$REMOVE_CIS_AUDIT" -eq 1 ]; then
    if [ -e "${ROOT_PREFIX}/root/cis-audit" ] || [ -L "${ROOT_PREFIX}/root/cis-audit" ]; then
        act_cmd rm -rf --one-file-system -- "${ROOT_PREFIX}/root/cis-audit"
    fi
fi

for d in "${ROOT_PREFIX}/root" "${ROOT_PREFIX}/home"; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    if [ "$APPLY" -eq 1 ]; then
        echo "+ remove shell/tool history files in $d"
        if ! find "$d" -xdev -maxdepth 2 -type f \( \
            -name ".bash_history" -o -name ".zsh_history" -o -name ".sh_history" \
            -o -name ".python_history" -o -name ".mysql_history" -o -name ".psql_history" \
            -o -name ".viminfo" -o -name ".lesshst" -o -name ".wget-hsts" \
            \) -delete; then
            log_error "ERROR: failed removing history files in $d"
            FAILED=$((FAILED + 1))
        fi
    else
        echo "  [dry-run] remove shell/tool history files in $d"
    fi
done

# ---------------------------------------------------------------
step "9. Account backups and dnf history (rpmdb is kept)"
# Must run AFTER step 1 (userdel recreates passwd-/shadow-/group-/gshadow-)
for bak in shadow- passwd- group- gshadow- subuid- subgid-; do
    rm_file_if_exists "${ROOT_PREFIX}/etc/${bak}"
done
if [ -f "${ROOT_PREFIX}/etc/security/opasswd" ] && [ ! -L "${ROOT_PREFIX}/etc/security/opasswd" ]; then
    truncate_file_safe "${ROOT_PREFIX}/etc/security/opasswd"
fi

# DNF4 history (AlmaLinux 10 default) and DNF5 history (if present)
for hdb in \
    "${ROOT_PREFIX}/var/lib/dnf/history.sqlite" \
    "${ROOT_PREFIX}/var/lib/dnf/history.sqlite-shm" \
    "${ROOT_PREFIX}/var/lib/dnf/history.sqlite-wal" \
    "${ROOT_PREFIX}/usr/lib/sysimage/libdnf5/transaction_history.sqlite" \
    "${ROOT_PREFIX}/usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm" \
    "${ROOT_PREFIX}/usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal" \
    "${ROOT_PREFIX}/var/lib/libdnf5/transaction_history.sqlite" \
    "${ROOT_PREFIX}/var/lib/libdnf5/transaction_history.sqlite-shm" \
    "${ROOT_PREFIX}/var/lib/libdnf5/transaction_history.sqlite-wal"; do
    rm_file_if_exists "$hdb"
done

# ---------------------------------------------------------------
step "10. Network, entropy, AIDE, machine ID, and root history"
rm_file_if_exists "${ROOT_PREFIX}/var/lib/systemd/random-seed"
rm_file_if_exists "${ROOT_PREFIX}/var/lib/systemd/credential.secret"
rm_file_if_exists "${ROOT_PREFIX}/var/lib/NetworkManager/seen-bssids"
rm_file_if_exists "${ROOT_PREFIX}/var/lib/NetworkManager/timestamps"
rm_file_if_exists "${ROOT_PREFIX}/var/lib/NetworkManager/secret_key"
for lease in "${ROOT_PREFIX}/var/lib/NetworkManager/"*.lease; do
    rm_file_if_exists "$lease"
done
if [ "$CLEAN_NM_PROFILE" -eq 1 ]; then
    for nmc in "${ROOT_PREFIX}/etc/NetworkManager/system-connections/"*.nmconnection; do
        rm_file_if_exists "$nmc"
    done
fi
if [ "$CLEAN_AIDE_DB" -eq 1 ]; then
    rm_file_if_exists "${ROOT_PREFIX}/var/lib/aide/aide.db.gz"
    rm_file_if_exists "${ROOT_PREFIX}/var/lib/aide/aide.db.new.gz"
fi
if [ "$REMOVE_SSH_HOST_KEYS" -eq 1 ]; then
    for hk in "${ROOT_PREFIX}/etc/ssh/ssh_host_"*; do
        rm_file_if_exists "$hk"
    done
fi

# Machine ID (preserve file and permissions; avoid symlink follow and no-op truncate)
if [ -f "${ROOT_PREFIX}/etc/machine-id" ] && [ ! -L "${ROOT_PREFIX}/etc/machine-id" ] && [ ! -s "${ROOT_PREFIX}/etc/machine-id" ]; then
    log_info "/etc/machine-id already empty"
elif [ -e "${ROOT_PREFIX}/etc/machine-id" ] || [ -L "${ROOT_PREFIX}/etc/machine-id" ]; then
    truncate_file_safe "${ROOT_PREFIX}/etc/machine-id"
else
    act_cmd install -m 0444 /dev/null "${ROOT_PREFIX}/etc/machine-id"
fi
rm_file_if_exists "${ROOT_PREFIX}/var/lib/dbus/machine-id"

# Last: empty root .bash_history with CIS-compliant 0600 mode
if [ -L "${ROOT_PREFIX}/root/.bash_history" ]; then
    log_warn "Refusing to overwrite symlink ${ROOT_PREFIX}/root/.bash_history"
    FAILED=$((FAILED + 1))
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
verify_machine_id()      { file_exists_and_empty "${ROOT_PREFIX}/etc/machine-id"; }
verify_dbus_mid()        { path_is_absent "${ROOT_PREFIX}/var/lib/dbus/machine-id"; }
verify_journals_empty()  { dir_is_empty_or_absent "${ROOT_PREFIX}/var/log/journal" && dir_is_empty_or_absent "${ROOT_PREFIX}/run/log/journal"; }
verify_login_logs()      { file_is_empty_or_absent "${ROOT_PREFIX}/var/log/wtmp" && file_is_empty_or_absent "${ROOT_PREFIX}/var/log/btmp" && file_is_empty_or_absent "${ROOT_PREFIX}/var/log/lastlog"; }
verify_login_dbs()       { no_glob_matches "${ROOT_PREFIX}/var/lib/wtmpdb/wtmp.db*" && no_glob_matches "${ROOT_PREFIX}/var/log/wtmp.db*" && no_glob_matches "${ROOT_PREFIX}/var/lib/lastlog/lastlog2.db*"; }
verify_sys_logs()        { file_is_empty_or_absent "${ROOT_PREFIX}/var/log/messages" && file_is_empty_or_absent "${ROOT_PREFIX}/var/log/secure"; }
verify_audit_log() {
    if [ "$AUDIT_IMMUTABLE" -eq 1 ]; then
        if ! file_is_empty_or_absent "${ROOT_PREFIX}/var/log/audit/audit.log"; then
            log_warn "audit.log received new records because auditd is immutable (enabled=2, CIS L2); clean offline if zero bytes are required"
        fi
        return 0
    fi
    file_is_empty_or_absent "${ROOT_PREFIX}/var/log/audit/audit.log"
}
verify_account_backups() {
    local b
    for b in shadow- passwd- group- gshadow- subuid- subgid-; do
        path_is_absent "${ROOT_PREFIX}/etc/${b}" || return 1
    done
    file_is_empty_or_absent "${ROOT_PREFIX}/etc/security/opasswd"
}
verify_dnf_history() {
    no_glob_matches "${ROOT_PREFIX}/var/lib/dnf/history.sqlite*" && \
    no_glob_matches "${ROOT_PREFIX}/usr/lib/sysimage/libdnf5/transaction_history.sqlite*" && \
    no_glob_matches "${ROOT_PREFIX}/var/lib/libdnf5/transaction_history.sqlite*"
}
verify_random_seed()     { path_is_absent "${ROOT_PREFIX}/var/lib/systemd/random-seed"; }
verify_cred_secret()     { path_is_absent "${ROOT_PREFIX}/var/lib/systemd/credential.secret"; }
verify_oscap_tmp()       { no_glob_matches "${ROOT_PREFIX}/tmp/oscap.*" && no_glob_matches "${ROOT_PREFIX}/var/tmp/oscap.*"; }
verify_ssh_host_keys() {
    if [ "$REMOVE_SSH_HOST_KEYS" -eq 1 ]; then
        no_glob_matches "${ROOT_PREFIX}/etc/ssh/ssh_host_*"
    else
        ! no_glob_matches "${ROOT_PREFIX}/etc/ssh/ssh_host_*_key"
    fi
}
verify_root_ssh_client() {
    no_glob_matches "${ROOT_PREFIX}/root/.ssh/id_*" && \
    path_is_absent "${ROOT_PREFIX}/root/.ssh/known_hosts" && \
    path_is_absent "${ROOT_PREFIX}/root/.ssh/known_hosts.old"
}
verify_log_archives() {
    local lr
    for lr in "${ROOT_PREFIX}/var/log" "${ROOT_PREFIX}/var/log/audit"; do
        no_matching_files "$lr" -xdev -type f \( -name "*.gz" -o -name "*.xz" -o -name "*.bz2" -o -regex '.*\.[0-9]+$' -o -name "*-20[0-9][0-9][01][0-9][0-3][0-9]*" \) || return 1
    done
    return 0
}
verify_anaconda_log()    { path_is_absent "${ROOT_PREFIX}/var/log/anaconda"; }
verify_install_arts()    { path_is_absent "${ROOT_PREFIX}/root/anaconda-ks.cfg" && no_glob_matches "${ROOT_PREFIX}/root/one-context-*.rpm"; }
verify_root_traces()     { path_is_absent "${ROOT_PREFIX}/root/.viminfo" && path_is_absent "${ROOT_PREFIX}/root/.lesshst" && path_is_absent "${ROOT_PREFIX}/root/.wget-hsts"; }
verify_no_histories() {
    local d
    for d in "${ROOT_PREFIX}/root" "${ROOT_PREFIX}/home"; do
        no_matching_files "$d" -xdev -maxdepth 2 -type f \( \
            -name ".bash_history" -o -name ".zsh_history" -o -name ".sh_history" \
            -o -name ".python_history" -o -name ".mysql_history" -o -name ".psql_history" \
            -o -name ".viminfo" -o -name ".lesshst" -o -name ".wget-hsts" \
            \) ! -empty || return 1
    done
    return 0
}
verify_nm_state() {
    path_is_absent "${ROOT_PREFIX}/var/lib/NetworkManager/seen-bssids" && \
    path_is_absent "${ROOT_PREFIX}/var/lib/NetworkManager/timestamps" && \
    path_is_absent "${ROOT_PREFIX}/var/lib/NetworkManager/secret_key" && \
    no_glob_matches "${ROOT_PREFIX}/var/lib/NetworkManager/*.lease"
}
verify_nm_profiles()     { no_glob_matches "${ROOT_PREFIX}/etc/NetworkManager/system-connections/*.nmconnection"; }
verify_aide_db()         { path_is_absent "${ROOT_PREFIX}/var/lib/aide/aide.db.gz" && path_is_absent "${ROOT_PREFIX}/var/lib/aide/aide.db.new.gz"; }
verify_cis_audit()       { path_is_absent "${ROOT_PREFIX}/root/cis-audit"; }
verify_root_ssh()        { check_root_ssh_access verify; }

verify_fn "root shell history is empty (mode 0600)"       verify_root_hist
verify_fn "machine-id is empty"                           verify_machine_id
verify_fn "D-Bus machine-id is absent"                    verify_dbus_mid
verify_fn "journal directories are empty"                 verify_journals_empty
verify_fn "wtmp, btmp, lastlog are empty"                 verify_login_logs
verify_fn "wtmpdb and lastlog2 databases are absent"      verify_login_dbs
verify_fn "messages, secure are empty"                    verify_sys_logs
verify_fn "audit.log is empty (or immutable warning)"     verify_audit_log
verify_fn "account backups (shadow-/passwd-/group-/gshadow-/subuid-/subgid-/opasswd) clean" verify_account_backups
verify_fn "dnf4/dnf5 history databases are absent"        verify_dnf_history
verify_fn "random-seed is absent"                         verify_random_seed
verify_fn "systemd credential.secret is absent"           verify_cred_secret
verify_fn "temporary oscap files are absent"              verify_oscap_tmp
verify_fn "root SSH client keys and known_hosts absent"   verify_root_ssh_client
if [ "$REMOVE_SSH_HOST_KEYS" -eq 1 ]; then
    verify_fn "SSH host keys are removed"                 verify_ssh_host_keys
else
    verify_fn "SSH host keys are present (kept)"          verify_ssh_host_keys
fi
verify_fn "rotated and dated log archives are absent"     verify_log_archives
verify_fn "/var/log/anaconda is absent"                   verify_anaconda_log
verify_fn "install artifacts are absent"                  verify_install_arts
verify_fn "root editor and pager traces absent"           verify_root_traces
verify_fn "no non-empty shell or tool history in /root or /home" verify_no_histories
verify_fn "NetworkManager state (seen-bssids, timestamps, secret_key, leases) absent" verify_nm_state
if [ "$CLEAN_NM_PROFILE" -eq 1 ]; then
    verify_fn "NetworkManager *.nmconnection profiles are absent" verify_nm_profiles
fi
if [ "$CLEAN_AIDE_DB" -eq 1 ]; then
    verify_fn "AIDE database is absent"                   verify_aide_db
fi
if [ "$REMOVE_CIS_AUDIT" -eq 1 ]; then
    verify_fn "/root/cis-audit is absent"                 verify_cis_audit
fi
if [ "$REMOVE_LOCAL_USERS" -eq 1 ]; then
    verify_fn "no regular local users remain in /etc/passwd" verify_users_removed
    verify_fn "all preserved system/service accounts intact" verify_preserved_users_intact
    verify_fn "removed users' homes, SSH, cron, and sudoers absent" verify_user_artifacts_absent
    verify_fn "sudoers syntax is valid (visudo -c)"       verify_visudo_ok
    verify_fn "root SSH access remains valid"             verify_root_ssh
elif [ -r "${ROOT_PREFIX}/etc/passwd" ]; then
    verify_fn "root SSH access remains valid"             verify_root_ssh
fi

# ---------------------------------------------------------------
# Step 12: Remove /root/.ssh/authorized_keys ONLY AFTER everything else succeeded
if [ "$REMOVE_ROOT_AUTHORIZED_KEYS" -eq 1 ]; then
    step "12. Root authorized_keys removal (after verification)"
    if [ "$APPLY" -eq 0 ]; then
        echo "  [dry-run] rm -f -- ${ROOT_PREFIX}/root/.ssh/authorized_keys"
        echo "  [dry-run] check: root authorized_keys is absent"
    elif [ "$FAILED" -eq 0 ] && [ "$VERIFY_FAILED" -eq 0 ]; then
        rm_file_if_exists "${ROOT_PREFIX}/root/.ssh/authorized_keys"
        verify_fn "root authorized_keys is absent" path_is_absent "${ROOT_PREFIX}/root/.ssh/authorized_keys"
    else
        log_warn "Errors or verification FAILs: /root/.ssh/authorized_keys NOT removed (preserving SSH access)"
    fi
fi

# ---------------------------------------------------------------
# Step 13: Self-removal (only inside /root/run, else remove only this script file)
if [ "$REMOVE_SELF" -eq 1 ]; then
    step "13. Self-removal"
    RUN_DIR="${ROOT_PREFIX}/root/run"
    if [ "$(dirname -- "$SCRIPT_PATH")" = "$RUN_DIR" ]; then
        if [ "$APPLY" -eq 0 ]; then
            echo "  [dry-run] rm -rf --one-file-system -- $RUN_DIR"
        elif [ "$FAILED" -eq 0 ] && [ "$VERIFY_FAILED" -eq 0 ]; then
            act_cmd rm -rf --one-file-system -- "$RUN_DIR"
        else
            log_warn "Errors or verification FAILs: script NOT removed, fix and run again"
        fi
    else
        if [ "$APPLY" -eq 0 ]; then
            echo "  [dry-run] rm -f -- $SCRIPT_PATH (outside $RUN_DIR; directory kept)"
        elif [ "$FAILED" -eq 0 ] && [ "$VERIFY_FAILED" -eq 0 ]; then
            act_cmd rm -f -- "$SCRIPT_PATH"
        else
            log_warn "Errors or verification FAILs: script NOT removed, fix and run again"
        fi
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

if [ "$APPLY" -eq 1 ]; then
    if [ "$FAILED" -gt 0 ] || [ "$VERIFY_FAILED" -gt 0 ]; then
        log_error "Finished with $FAILED error(s) and $VERIFY_FAILED verification FAIL(s). Check the output above."
        exit 1
    fi
    log_info "Done, no errors and all checks passed."
else
    log_info "This was a dry-run, nothing was changed. To clean up: bash /root/run/prepare-golden-image.sh --apply"
fi

# ---------------------------------------------------------------
# Step 14: Power off (only after a clean, verified --apply run)
if [ "$APPLY" -eq 1 ] && [ "$FAILED" -eq 0 ] && [ "$VERIFY_FAILED" -eq 0 ]; then
    if [ "$POWEROFF" -eq 1 ]; then
        step "14. Power off"
        act_cmd poweroff
    else
        log_info "Power off skipped (--no-poweroff). Power off the VM manually before imaging."
    fi
elif [ "$APPLY" -eq 0 ] && [ "$POWEROFF" -eq 1 ]; then
    echo "  [dry-run] a successful --apply would run: poweroff (use --no-poweroff to skip)"
fi

if [ "$FAILED" -gt 0 ] || [ "$VERIFY_FAILED" -gt 0 ]; then
    log_error "Finished with $FAILED error(s) and $VERIFY_FAILED verification FAIL(s)."
    echo "If power off failed: cleanup and self-removal are already done; power off the VM manually. Do not boot it again."
    exit 1
fi
exit 0
