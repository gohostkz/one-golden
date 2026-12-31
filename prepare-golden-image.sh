#!/bin/bash
# Golden image preparation for AlmaLinux 10. Version 1.7.0.
#
# Without arguments: dry-run, prints what would be done, changes nothing.
# Apply cleanup:     bash /root/run/prepare-golden-image.sh --apply
# Skip power off:    bash /root/run/prepare-golden-image.sh --apply --no-poweroff
# Keep users:        bash /root/run/prepare-golden-image.sh --apply --keep-users u1,u2
# Lock root:         bash /root/run/prepare-golden-image.sh --apply --lock-root-password
# Help:              bash /root/run/prepare-golden-image.sh --help
#
# Removes regular local users (except root, system/service accounts, and KEEP_USERS)
# along with their home dirs, SSH keys, cron/at jobs, and individual sudo rules.
# Removes SSH host keys (/etc/ssh/ssh_host_*; set REMOVE_SSH_HOST_KEYS=0 to keep),
# /var/lib/systemd/credential.secret, /root/.ssh/id_*, and /root/.ssh/known_hosts*.
# Access to the image comes only from OpenNebula context (USERNAME, SSH_PUBLIC_KEY, sudo).
# Needs the OneContext extension of this project (directory one-context next to the script, or already
# installed): it puts the context user into the group sshusers, the only one that sshd lets in.
# Sets the sshd policy (root and password login closed, keys only, AllowGroups sshusers) through one
# drop-in and comments out conflicting settings in the other sshd files, before anything is deleted.
# Kept by default: one-context, CONTEXT ISO, rpmdb, the root password, the sshd policy.
#
# Order: pre-flight -> OneContext extension and sshd policy -> local user removal -> dnf clean ->
# journald rotate/vacuum -> stop daemons -> journals, logs, login DBs, /tmp, histories -> artifacts ->
# account backups & dnf history -> network/hostname/entropy/AIDE/machine-id -> verification -> final stage.
# The final stage runs outside of every login session: it kills all terminals (a shell that gets
# SIGHUP at power off would write its history again), cleans and verifies once more, removes the root
# authorized_keys and this script, and powers off without the usual service shutdown, so nothing is
# written after the check. If it fails, the VM stays on and root can log in as before the run.
#
# Exit codes: 0 = clean and verified (final stage started), 1 = error or verification FAIL,
# 2 = bad argument. Result of the final stage: the VM is off, or /run/one-golden-final.log says why not.

# shellcheck disable=SC2329  # helper functions are invoked indirectly via verify_fn
set -u
set -o pipefail

VERSION="1.7.0"

# Path prefix (always empty on real hosts; overridden ONLY in test.sh's isolated copy)
ROOT_PREFIX=""

# Settings (1 = do it, 0 = skip)
REMOVE_LOCAL_USERS=1           # remove regular local users (except root and system/service accounts)
TERMINATE_USER_SESSIONS=1      # terminate active sessions/processes of target users (0: abort --apply if there are any)
KEEP_USERS=""                  # comma- or space-separated extra usernames to keep (--keep-users sets this)
REMOVE_CIS_AUDIT=1             # remove /root/cis-audit (OpenSCAP reports and scripts)
CLEAN_NM_PROFILE=1             # remove all /etc/NetworkManager/system-connections/*.nmconnection profiles
CLEAN_AIDE_DB=1                # remove the AIDE database (reinitialise on clones)
REMOVE_SELF=1                  # after a successful cleanup remove this script (and /root/run if inside it)
REMOVE_ROOT_AUTHORIZED_KEYS=1  # remove /root/.ssh/authorized_keys (after verification passes)
RESET_HOSTNAME=1               # remove /etc/hostname (clones get SET_HOSTNAME from the context, else localhost)
LOCK_ROOT_PASSWORD=0           # 1 locks the root password (--lock-root-password): clones would share its hash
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
        --lock-root-password)      LOCK_ROOT_PASSWORD=1 ;;
        --terminate-user-sessions) TERMINATE_USER_SESSIONS=1 ;;   # already the default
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
            echo "Unknown argument: $1 (expected --apply, --no-poweroff, --lock-root-password, --terminate-user-sessions, --keep-users <list>, or --help)" >&2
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
DAEMONS_STOPPED=0         # 1 while logging daemons are stopped (restarted on exit unless the VM powers off)
PATCH_DIR=""              # directory with the OneContext extension
TARGET_USERS=()           # entries: "uname:uid:gid:home:shell"
REMOVED_USERS=()          # snapshot of TARGET_USERS taken before removal (used by verification)
PRESERVED_USERS=()        # entries: "uname:uid:gid:home:shell"
PRESERVED_SERVICE_HIGH=() # preserved accounts shown in the report
PRESERVED_SNAPSHOT=""     # PRESERVED_USERS as text, compared again during verification
PURGE_DESC=()             # descriptions of purged items, re-checked in step 11
FINAL_LOG="/run/one-golden-final.log"   # in memory, not part of the image
ROOT_SSH_MARK="${ROOT_PREFIX}/run/one-golden-root-ssh"   # exists if root could log in by key before the run
ROOT_KEYS_COPY="${ROOT_PREFIX}/run/one-golden-root-keys"  # in memory, put back if the power off fails
ROOT_SSH_NOW=0
SELF_TARGETS=()           # what self-removal deletes
SELF_COPY="${ROOT_PREFIX}/run/one-golden-script"          # in memory, put back if the power off fails
RECOVERY_UNIT="one-golden-recovery-sshd.service"
FINAL_STOP=( sshd.service crond.service chronyd.service NetworkManager.service )   # they write state or logs
FINAL_VARS=( FINAL_STOP ROOT_PREFIX APPLY FAILED VERIFY_FAILED PREFLIGHT_FAILED DAEMONS_STOPPED REMOVE_LOCAL_USERS KEEP_USERS
    RESET_HOSTNAME LOCK_ROOT_PASSWORD REMOVE_SSH_HOST_KEYS TARGET_USERS REMOVED_USERS PRESERVED_USERS
    PRESERVED_SERVICE_HIGH PRESERVED_SNAPSHOT PURGE_DESC PURGE_SETS SSH_GROUP SSHD_POLICY SSHD_DROPIN AWK_SSHD
    AWK_SUDOERS SUDO_ACTIVE_RE LOG_ARCHIVE_PRED HISTORY_PRED TMP_KEEP_PRED FINAL_LOG
    REMOVE_ROOT_AUTHORIZED_KEYS ROOT_SSH_MARK ROOT_KEYS_COPY SELF_TARGETS SELF_COPY RECOVERY_UNIT )
PURGE_SETS=()             # newline-separated absolute patterns for each PURGE_DESC entry
SUDO_EDITED=()            # sudoers files changed for the current user (rolled back on failure)

# SSH policy of the finished image, the same as in the OneContext extension. The drop-in sorts before
# the CIS hardening one: the first value wins, but AllowGroups of several files add up.
SSH_GROUP="sshusers"
SSHD_POLICY=( "PermitRootLogin no" "PasswordAuthentication no" "KbdInteractiveAuthentication no"
    "PubkeyAuthentication yes" "AuthenticationMethods publickey" "AllowGroups $SSH_GROUP" )
SSHD_DROPIN="${ROOT_PREFIX}/etc/ssh/sshd_config.d/00-00-one-golden.conf"

# Shared find predicates (used for cleanup and for verification)
LOG_ARCHIVE_PRED=( -name '*.gz' -o -name '*.xz' -o -name '*.bz2' -o -regex '.*\.[0-9]+$' -o -name '*-20[0-9][0-9][01][0-9][0-3][0-9]*' )
# .bash_history and its temporary files, .zsh_history, .python_history, .mysql_history, .psql_history, ...
HISTORY_PRED=( -name '.*history*' -o -name fish_history -o -name search_history -o -name '.viminfo*' -o -name .lesshst -o -name .wget-hsts )
POSTFIX_QUEUES=( maildrop incoming active deferred defer bounce corrupt hold flush saved trace )
POSTFIX_QUEUES=( "${POSTFIX_QUEUES[@]/#//var/spool/postfix/}" )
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

# Remove everything recorded by purge once more
purge_again() {
    local set path
    local -a patterns=()
    for set in "${PURGE_SETS[@]}"; do
        mapfile -t patterns <<< "$set"
        while IFS= read -r path; do
            act_cmd rm -rf --one-file-system -- "$path"
        done < <(purge_expand "${patterns[@]}")
    done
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

# Effective global sshd settings, plus one debug line per configuration file that sshd reads
# (every Include and symlink resolved by sshd itself). Needs no host keys; fails on a broken config.
sshd_config_dump() {
    sshd -G -dd 2>&1 | tr -d '\r'
}

# Shared awk code: conflict(raw) is 1 if the line sets a policy keyword (or its old name) to another
# value, or is an AllowUsers line; it also keeps key (the keyword) and in_match. "Key value", "Key=value" and quotes are equal.
# shellcheck disable=SC2016  # awk code, not shell expansions
AWK_SSHD='
    BEGIN {
        n = split(tolower(policy), item, "|")
        for (i = 1; i < n; i++) { split(item[i], word, " "); want[word[1]] = item[i] }
        group = policy; sub(/.*AllowGroups /, "", group); sub(/\|.*/, "", group)
        alias["challengeresponseauthentication"] = alias["skeyauthentication"] = "kbdinteractiveauthentication"
        alias["dsaauthentication"] = "pubkeyauthentication"
    }
    FNR == 1 { in_match = 0 }
    function conflict(raw,    line, word) {
        gsub(/[="[:space:]]+/, " ", raw); gsub(/^ | $/, "", raw)
        line = tolower(raw)
        split(line, word, " ")
        key = word[1]
        if (key == "match") in_match = 1
        if (key == "allowusers") return 1
        if (key == "allowgroups") return substr(raw, 13) != group   # group names are case-sensitive
        if (word[1] in alias) { sub(/^[^ ]+/, alias[word[1]], line); word[1] = alias[word[1]] }
        return (word[1] in want) && line != want[word[1]]
    }
'

# Lines of file $1, outside of Match blocks, that set something else than the policy
sshd_conflict_lines() {
    awk -v policy="$(printf '%s|' "${SSHD_POLICY[@]}")" "$AWK_SSHD"'conflict($0) && !in_match' "$1"
}

# Regular files under /etc/ssh that sshd reads and that have such lines
# (our own drop-in is compared as a whole elsewhere)
sshd_conflicting_files() {
    local conf f
    conf="$(sshd_config_dump)" || return 1
    while IFS= read -r f; do
        [ "$f" != "$SSHD_DROPIN" ] && [ -f "$f" ] && [ ! -L "$f" ] && [[ "$f" == "${ROOT_PREFIX}/etc/ssh/"* ]] || continue
        [ -z "$(sshd_conflict_lines "$f")" ] || printf '%s\n' "$f"
    done < <(sed -n 's/^debug2: load_server_config: filename //p' <<< "$conf" | sort -u)
    return 0
}

# Comment out the conflicting lines of one file. Written through the same inode: mode and label stay.
sshd_comment_conflicts() {
    local new
    new="$(awk -v policy="$(printf '%s|' "${SSHD_POLICY[@]}")" "$AWK_SSHD"'
        conflict($0) && !in_match { print "# one-golden, replaced by 00-00-one-golden.conf: " $0; next }
        { print }' "$1")" && [ -n "$new" ] && printf '%s\n' "$new" > "$1"
}

# 0 if the SSH policy is in effect. The dump leaves out Match blocks for specific users or groups,
# so a Match block may only repeat policy values: another value, or an Include, is a violation.
sshd_policy_ok() {
    local conf line hits unit result=0
    local -a files=()
    if ! conf="$(sshd_config_dump)"; then
        log_error "sshd -G failed (sshd missing or configuration invalid)"
        return 1
    fi
    for line in "${SSHD_POLICY[@]}"; do
        if ! grep -qixF -- "$line" <<< "$conf"; then
            log_warn "SSH policy not in effect: $line"
            result=1
        fi
    done
    hits="$(grep -iE '^allow(users|groups) ' <<< "$conf" | grep -vxF "allowgroups $SSH_GROUP" | tr '\n' ';')"
    if [ -n "$hits" ]; then
        log_warn "Other SSH access lists are in effect: $hits"
        result=1
    fi

    mapfile -t files < <(sed -n 's/^debug2: load_server_config: filename //p' <<< "$conf")
    if [ "${#files[@]}" -eq 0 ] || ! hits="$(awk -v policy="$(printf '%s|' "${SSHD_POLICY[@]}")" "$AWK_SSHD"'
        (conflict($0) || key == "include") && in_match { print FILENAME ": " $0 }
        ' "${files[@]}")"; then
        log_error "Cannot read the sshd configuration files"
        return 1
    fi
    if [ -n "$hits" ]; then
        log_warn "Match block can override the SSH policy: $hits"
        result=1
    fi
    # Command line options win over every file. They come from the unit with its overrides and from
    # /etc/sysconfig/sshd; any other EnvironmentFile is not expected.
    if ! unit="$(systemctl cat sshd.service 2>/dev/null)"; then
        log_error "Cannot read the sshd.service unit"
        return 1
    fi
    hits="$({ printf '%s\n' "$unit"; cat -- "${ROOT_PREFIX}/etc/sysconfig/sshd" 2>/dev/null; } \
        | grep -E "^[^#]*[[:space:]\"'=]-[[:alnum:]]*[of]|^[[:space:]]*EnvironmentFile" \
        | grep -vxE 'EnvironmentFile=-?/etc/sysconfig/sshd' || true)"
    if [ -n "$hits" ]; then
        log_warn "sshd start options can override the SSH policy (-o, -f or another EnvironmentFile): $hits"
        result=1
    fi
    return "$result"
}

# The image is reachable only through the user that one-context creates on deployment, so sshd must
# be able to start, one-context must be installed and our extension must be at hand.
check_ssh_preflight() {
    local conf state limits d
    state="$(systemctl is-enabled sshd.service 2>/dev/null || true)"
    case "$state" in
        disabled|masked|masked-runtime) pfail "sshd.service is $state" ;;
    esac
    if ! has_one_context; then
        pfail "one-context is not installed: a deployed VM would get no user, SSH key or sudo rights"
    fi
    for d in "${SCRIPT_DIR}/one-context" "${ROOT_PREFIX}/usr/local/lib/one-golden"; do
        if [ -f "$d/install-patch.sh" ] && [ -f "$d/loc-23-one-golden-access" ]; then
            PATCH_DIR="$d"
            break
        fi
    done
    if [ -z "$PATCH_DIR" ]; then
        pfail "The OneContext extension is missing: unpack the whole release, so that the directory one-context is next to this script. Without it sshd would refuse the context user (AllowGroups $SSH_GROUP)"
    fi
    if ! conf="$(sshd_config_dump)"; then
        pfail "sshd -G failed (sshd missing or configuration invalid)"
        return
    fi
    # Can root log in by key now? Access lists count only if they name root.
    if [ -s "${ROOT_PREFIX}/root/.ssh/authorized_keys" ] \
        && grep -qxE 'permitrootlogin (yes|without-password|prohibit-password)' <<< "$conf" \
        && grep -qx 'pubkeyauthentication yes' <<< "$conf" \
        && ! grep -qxE 'deny(users|groups) .*root.*' <<< "$conf" \
        && { ! grep -qE '^allow(users|groups) ' <<< "$conf" || grep -qxE 'allow(users|groups) root' <<< "$conf"; }; then
        ROOT_SSH_NOW=1
    fi
    limits="$(grep -E '^deny(users|groups) ' <<< "$conf" | tr '\n' ';')"
    [ -z "$limits" ] || log_warn "sshd refuses some users; the context user must not match: $limits"
}

# Install the OneContext extension and enforce the SSH policy: our drop-in with exactly the text that
# the extension writes on a new VM, and no conflicting setting in any other file. The previous files
# are kept as a backup (one-golden-patch rollback) and restored here if the result is not right.
# sshd is not reloaded: open sessions stay, the policy applies from the next boot.
ensure_ssh_policy() {
    local before
    before="$(count_backups)"
    ! write_ssh_policy || return 0
    [ "$APPLY" -eq 1 ] || return 1
    while [ "$(count_backups)" -gt "$before" ]; do
        if ! act_cmd bash "$PATCH_DIR/install-patch.sh" rollback; then
            log_error "The SSH policy cannot be enforced, and the previous sshd files are NOT fully restored: see /var/lib/one-golden/backup. Nothing was deleted. Keep this session open."
            return 1
        fi
    done
    fail "cannot enforce the SSH policy (reasons above); the previous files are restored, nothing was deleted"
    return 1
}
count_backups() {
    find "${ROOT_PREFIX}/var/lib/one-golden/backup" -mindepth 1 -maxdepth 1 -name '[0-9]*' 2>/dev/null | wc -l
}
write_ssh_policy() {
    local want list f
    local -a conflicts=() extra=()
    act_cmd bash "$PATCH_DIR/install-patch.sh" install || return 1
    if ! want="$(bash "$PATCH_DIR/loc-23-one-golden-access" policy)" || ! list="$(sshd_conflicting_files)"; then
        fail "cannot read the SSH policy or the sshd configuration"
        return 1
    fi
    if ! grep -q "^${SSH_GROUP}:" "${ROOT_PREFIX}/etc/group"; then
        act_cmd groupadd -r "$SSH_GROUP" || return 1
    fi
    if [ -z "$list" ] && [ ! -L "$SSHD_DROPIN" ] && [ "$(cat -- "$SSHD_DROPIN" 2>/dev/null)" = "$want" ] && sshd_policy_ok; then
        log_info "SSH policy is already in effect"
        return 0
    fi
    [ -z "$list" ] || mapfile -t conflicts <<< "$list"
    for f in "${conflicts[@]}"; do
        log_info "Conflicting SSH settings to comment out in $f:"
        sshd_conflict_lines "$f" | sed 's/^/    /'
    done
    if [ "$APPLY" -eq 0 ]; then
        echo "  [dry-run] write $SSHD_DROPIN: ${SSHD_POLICY[*]}"
        return 0
    fi
    list=""
    for f in "${conflicts[@]}"; do   # files of other Include lines are saved one by one
        [[ "$f" == "${ROOT_PREFIX}/etc/ssh/sshd_config" || "$f" == "${SSHD_DROPIN%/*}/"* ]] || list+="${f#"$ROOT_PREFIX"}"$'\n'
    done
    mapfile -t extra < <(printf '%s' "$list")
    act_cmd bash "$PATCH_DIR/install-patch.sh" backup /etc/ssh/sshd_config /etc/ssh/sshd_config.d "${extra[@]}" || return 1
    echo "+ write $SSHD_DROPIN: ${SSHD_POLICY[*]}"
    for f in "${conflicts[@]}"; do
        if ! sshd_comment_conflicts "$f"; then
            log_error "Cannot edit $f"
            return 1
        fi
    done
    rm -f -- "$SSHD_DROPIN"
    [ -d "${SSHD_DROPIN%/*}" ] || mkdir -m 0700 -- "${SSHD_DROPIN%/*}"
    if ( umask 077; printf '%s\n' "$want" > "$SSHD_DROPIN" ) && sshd_policy_ok; then
        restorecon -- "$SSHD_DROPIN" >/dev/null 2>&1 || true
        return 0
    fi
    return 1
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
            pfail "Cannot remove '$uname': matches SUDO_USER (run from a direct root session, or with systemd-run, see INSTALL)"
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
            pfail "$msg (TERMINATE_USER_SESSIONS=0: close the sessions first)"
        else
            log_warn "$msg (--apply will block: TERMINATE_USER_SESSIONS=0)"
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

# Stop the daemons that keep log files open. auditd refuses "systemctl stop", but SIGTERM ends it even
# when the rules are immutable (enabled=2, CIS Level 2); a clean exit is not restarted by systemd.
stop_daemons() {
    local u pid
    local -a units=()
    DAEMONS_STOPPED=1
    pid="$(cat "${ROOT_PREFIX}/run/auditd.pid" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = auditd ]; then
        act_cmd kill -TERM "$pid" || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            [ "$APPLY" -eq 1 ] && [ -d "/proc/$pid" ] || break
            sleep 0.5
        done
    else
        echo "  - skipped (not running): auditd"
    fi
    for u in rsyslog.service systemd-journald.service systemd-journald.socket \
        systemd-journald-dev-log.socket systemd-journald-audit.socket systemd-random-seed.service; do
        if ! systemctl cat "$u" >/dev/null 2>&1; then
            echo "  - skipped (not present): ${u%.*}"
        elif systemctl is-active --quiet "$u" 2>/dev/null; then
            units+=( "$u" )
        fi
    done
    if [ "${#units[@]}" -gt 0 ]; then
        act_cmd systemctl stop "${units[@]}"
    else
        echo "  - no active daemon to stop (rsyslog, journald, random-seed)"
    fi
}

# A VM that stays on must not run without logs and audit
restore_daemons() {
    [ "$DAEMONS_STOPPED" -eq 1 ] && [ "$APPLY" -eq 1 ] || return 0
    DAEMONS_STOPPED=0
    systemctl start systemd-journald.socket systemd-journald-dev-log.socket systemd-journald.service 2>/dev/null || true
    ! systemctl is-enabled --quiet systemd-journald-audit.socket 2>/dev/null || systemctl start systemd-journald-audit.socket || true
    ! systemctl is-enabled --quiet rsyslog.service 2>/dev/null || systemctl start rsyslog.service || true
    ! systemctl is-enabled --quiet auditd.service 2>/dev/null || systemctl start auditd.service || true
    log_info "Logging and audit daemons were started again"
}

# Everything that running sessions and services write again: journals, logs, login databases,
# temporary files, histories. Used by the main run and once more by the final stage.
clean_traces() {
    local d
    for d in "/var/log/journal" "/run/log/journal"; do
        find_in "${ROOT_PREFIX}${d}" -xdev -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system -- {} +
    done
    # /var/log/audit is commonly a separate CIS partition, so both are handled with -xdev
    for d in "/var/log" "/var/log/audit"; do
        find_in "${ROOT_PREFIX}${d}" -xdev -type f \( "${LOG_ARCHIVE_PRED[@]}" \) -delete
        find_in "${ROOT_PREFIX}${d}" -xdev -type f ! -name "*.db" ! -name "*.db-wal" ! -name "*.db-shm" \
            -exec truncate -s 0 -- {} +
    done
    for d in "/tmp" "/var/tmp"; do
        find_in "${ROOT_PREFIX}${d}" -xdev -mindepth 1 -maxdepth 1 "${TMP_KEEP_PRED[@]}" \
            -exec rm -rf --one-file-system -- {} +
    done
    for d in "/root" "/home"; do
        find_in "${ROOT_PREFIX}${d}" -xdev -maxdepth 5 -type f \( "${HISTORY_PRED[@]}" \) -delete
    done
    # Name servers of this VM; NetworkManager may write them again until the final stage stops it
    if [ -f "${ROOT_PREFIX}/etc/resolv.conf" ] && [ ! -L "${ROOT_PREFIX}/etc/resolv.conf" ]; then
        truncate_file_safe "${ROOT_PREFIX}/etc/resolv.conf"
    fi
    # Empty root .bash_history with CIS-compliant 0600 mode
    if [ -L "${ROOT_PREFIX}/root/.bash_history" ]; then
        fail "refusing to overwrite symlink ${ROOT_PREFIX}/root/.bash_history"
    elif act_cmd install -m 0600 /dev/null "${ROOT_PREFIX}/root/.bash_history" && [ "$APPLY" -eq 1 ]; then
        restorecon -- "${ROOT_PREFIX}/root/.bash_history" >/dev/null 2>&1 || true
    fi
}

verify_root_hist() {
    file_exists_and_empty "${ROOT_PREFIX}/root/.bash_history" && \
    [ "$(stat -c '%a' "${ROOT_PREFIX}/root/.bash_history" 2>/dev/null)" = "600" ]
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
        # Only the empty /root/.bash_history may exist; any other file means that something still writes
        no_matching_files "${ROOT_PREFIX}${d}" -xdev -maxdepth 5 -type f \( "${HISTORY_PRED[@]}" \) \
            ! \( -empty -path "${ROOT_PREFIX}/root/.bash_history" \) || return 1
    done
    return 0
}
verify_hosts() {
    ! grep -q '# one-contextd$' "${ROOT_PREFIX}/etc/hosts" 2>/dev/null
}
verify_resolv() {
    [ -L "${ROOT_PREFIX}/etc/resolv.conf" ] || all_empty_or_absent "${ROOT_PREFIX}/etc/resolv.conf"
}
verify_root_locked() {
    grep -qE '^root:[!*]' "${ROOT_PREFIX}/etc/shadow"
}

# Step 11, repeated by the final stage
verify_all() {
    local i
    verify_fn "root shell history is empty (mode 0600)" verify_root_hist
    verify_fn "machine-id is empty" file_exists_and_empty "${ROOT_PREFIX}/etc/machine-id"
    verify_fn "journal directories are empty" all_empty_or_absent "${ROOT_PREFIX}/var/log/journal" "${ROOT_PREFIX}/run/log/journal"
    verify_fn "wtmp, btmp, lastlog are empty" all_empty_or_absent "${ROOT_PREFIX}/var/log/wtmp" "${ROOT_PREFIX}/var/log/btmp" "${ROOT_PREFIX}/var/log/lastlog"
    verify_fn "messages, secure are empty" all_empty_or_absent "${ROOT_PREFIX}/var/log/messages" "${ROOT_PREFIX}/var/log/secure"
    verify_fn "audit.log is empty" all_empty_or_absent "${ROOT_PREFIX}/var/log/audit/audit.log"
    if [ "$RESET_HOSTNAME" -eq 1 ]; then
        verify_fn "no host names of this VM in /etc/hosts" verify_hosts
    fi
    verify_fn "no name servers of this VM in /etc/resolv.conf" verify_resolv
    verify_fn "opasswd is empty" all_empty_or_absent "${ROOT_PREFIX}/etc/security/opasswd"
    verify_fn "rotated and dated log archives are absent" verify_log_archives
    verify_fn "no shell or tool history in /root or /home" verify_no_histories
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
    verify_fn "SSH policy: no root login, no passwords, keys only, group $SSH_GROUP" sshd_policy_ok
}

# Kill every process that has a terminal: SIGKILL leaves a shell no chance to write its history
kill_terminals() {
    local try
    local -a pids=()
    for try in 1 2 3 4 5 6; do
        mapfile -t pids < <(ps -eo pid=,tty=,comm= | awk '$2 != "?" && $3 != "agetty" { print $1 }')
        [ "${#pids[@]}" -gt 0 ] || return 0
        [ "$try" -lt 6 ] || break
        echo "+ kill -KILL ${pids[*]}"
        kill -KILL "${pids[@]}" 2>/dev/null
        sleep 1
    done
    fail "processes with a terminal are still running: ${pids[*]}"
}

# Last changes of a verified image. Until here the script and the root keys stay, for another try.
remove_access_and_self() {
    local d keys="${ROOT_PREFIX}/root/.ssh/authorized_keys"
    if [ "$REMOVE_ROOT_AUTHORIZED_KEYS" -eq 1 ]; then
        if [ -f "$keys" ] && ! cp -p -- "$keys" "$ROOT_KEYS_COPY"; then
            fail "cannot save the root keys in $ROOT_KEYS_COPY"
            return
        fi
        act_cmd rm -f -- "$keys"
        verify_fn "root authorized_keys is absent" path_is_absent "$keys"
    fi
    if [ "$LOCK_ROOT_PASSWORD" -eq 1 ]; then
        if ! verify_root_locked; then
            ! act_cmd usermod -L root || ROOT_LOCKED_NOW=1
        fi
        act_cmd rm -f -- "${ROOT_PREFIX}/etc/shadow-"   # usermod saves the old hash there
        verify_fn "root password is locked" verify_root_locked
    fi
    ! has_errors || return
    # Backups of the sshd files describe this VM; the backup of the extension stays for its rollback
    for d in "${ROOT_PREFIX}/var/lib/one-golden/backup"/[0-9]*; do
        ! grep -qs '^/etc/ssh/' "$d/saved" "$d/absent" || act_cmd rm -rf --one-file-system -- "$d"
    done
    if [ "${#SELF_TARGETS[@]}" -gt 0 ]; then
        if ! mkdir -m 0700 "$SELF_COPY" || ! cp -a -- "${SELF_TARGETS[@]}" "$SELF_COPY/"; then
            log_warn "no copy of the script in $SELF_COPY"
        fi
        act_cmd rm -rf --one-file-system -- "${SELF_TARGETS[@]}"
    fi
}

# The VM stays on after a failure. If root could log in by key before the run, sshd is started so that
# this works again until the next boot; the files on the disk keep the closed policy.
restore_access() {
    local t
    systemctl start "${FINAL_STOP[@]:1}" 2>/dev/null || true
    [ "$ROOT_LOCKED_NOW" -eq 0 ] || usermod -U root || true
    if [ -f "$ROOT_KEYS_COPY" ]; then
        cp -p -- "$ROOT_KEYS_COPY" "${ROOT_PREFIX}/root/.ssh/authorized_keys"
        restorecon -- "${ROOT_PREFIX}/root/.ssh/authorized_keys" >/dev/null 2>&1 || true
    fi
    for t in "${SELF_TARGETS[@]}"; do
        [ -e "$t" ] || [ ! -e "$SELF_COPY/${t##*/}" ] || cp -a -- "$SELF_COPY/${t##*/}" "$t"
    done
    if [ -e "$ROOT_SSH_MARK" ]; then
        systemctl start sshd-keygen.target 2>/dev/null || true
        if systemd-run --quiet --collect --unit="$RECOVERY_UNIT" -p KillMode=process \
            /usr/sbin/sshd -D -o PermitRootLogin=prohibit-password -o AllowGroups=root; then
            sleep 2
            ! systemctl is-active --quiet "$RECOVERY_UNIT" || return 0
        fi
        log_warn "sshd for root did not start, using sshd.service: only the console may work now"
    fi
    systemctl start sshd.service 2>/dev/null || true
}

# Final stage, started by start_final_stage in its own systemd unit
final_stage() {
    local u
    FAILED=0
    VERIFY_FAILED=0
    ROOT_LOCKED_NOW=0
    rm -rf --one-file-system -- "$ROOT_KEYS_COPY" "$SELF_COPY"
    step "12. Final stage: close all sessions, clean again, verify, power off"
    for u in "${FINAL_STOP[@]}" "$RECOVERY_UNIT"; do
        ! systemctl is-active --quiet "$u" 2>/dev/null || act_cmd systemctl stop "$u"
    done
    kill_terminals
    stop_daemons
    clean_traces
    purge_again
    verify_all
    has_errors || remove_access_and_self
    if ! has_errors; then
        # Deleted data stays in free blocks; trimmed only if the virtual disk supports discard
        fstrim --all 2>/dev/null || echo "  - fstrim not possible on this disk (not an error)"
        sync
        # --force: no service is stopped the usual way, so none writes its state, wtmp or logs again.
        # systemd still ends all processes and unmounts the file systems.
        act_cmd systemctl poweroff --force && return 0
    fi
    restore_daemons
    restore_access
    log_error "The final stage failed: the VM stays on and is NOT a finished image."
    wall "one-golden: final stage failed, this VM is NOT a finished image. See $FINAL_LOG" 2>/dev/null || true
    return 1
}

# Hand over to a systemd unit: it survives the end of this session (and of sudo) and has no terminal.
# The functions and settings are copied, because the final stage removes the script file.
start_final_stage() {
    local file="${ROOT_PREFIX}/run/one-golden-final.sh"
    if ! ( umask 077
        {
            printf 'set -u\nset -o pipefail\nexport PATH=%q\n' "$PATH"
            declare -f
            declare -p "${FINAL_VARS[@]}"
            echo final_stage
        } > "$file" ); then
        fail "cannot write $file"
        return 1
    fi
    act_cmd systemd-run --quiet --collect --unit=one-golden-final -p "StandardOutput=truncate:$FINAL_LOG" \
        -p StandardError=inherit /bin/bash "$file"
}

# ---------------------------------------------------------------
trap restore_daemons EXIT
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
echo "  authorized_keys: $ak_lines lines ($([ "$REMOVE_ROOT_AUTHORIZED_KEYS" -eq 1 ] && echo 'removed by the final stage' || echo 'kept'))"

ssh_host_count="$(compgen -G "${ROOT_PREFIX}/etc/ssh/ssh_host_*" | wc -l || true)"
echo "  ssh host keys: ${ssh_host_count:-0} files ($([ "$REMOVE_SSH_HOST_KEYS" -eq 1 ] && echo 'removed in step 10' || echo 'kept'))"
if grep -q '^root:\$' "${ROOT_PREFIX}/etc/shadow" 2>/dev/null; then
    if [ "$LOCK_ROOT_PASSWORD" -eq 1 ]; then
        echo "  root password: set (locked by the final stage)"
    else
        log_warn "root has a password: it stays valid on the console of every clone, and all clones share its hash (--lock-root-password locks it)"
    fi
fi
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

check_ssh_preflight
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
step "0b. OneContext extension and SSH policy: no root login, no passwords, keys only, group $SSH_GROUP"
if [ "$APPLY" -eq 1 ]; then
    # Kept until the next boot: on a repeated run our own policy hides how it was before
    if [ "$ROOT_SSH_NOW" -eq 1 ]; then
        : > "$ROOT_SSH_MARK"
    elif [ ! -f "$SSHD_DROPIN" ]; then
        rm -f -- "$ROOT_SSH_MARK"
    fi
fi
if [ -n "$PATCH_DIR" ]; then
    ensure_ssh_policy || exit 1
fi
# sshd lets in only this group: without it a kept user would lose access
if [ "$REMOVE_LOCAL_USERS" -eq 0 ]; then
    discover_local_users || fail "cannot read the local users, so they are not in $SSH_GROUP"
    kept=( "${TARGET_USERS[@]}" )   # regular users, none of them is removed
    TARGET_USERS=()
else
    kept=()
fi
for row in "${PRESERVED_USERS[@]}"; do
    ! is_in_keep_users "${row%%:*}" || kept+=( "$row" )
done
for row in "${kept[@]}"; do
    [[ "$row" == root:* ]] || act_cmd usermod -aG "$SSH_GROUP" -- "${row%%:*}" || true
done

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
if command -v systemctl >/dev/null 2>&1; then
    stop_daemons
else
    echo "  - skipped (not present): systemctl"
fi

# ---------------------------------------------------------------
step "5. Journals, logs, temporary files, shell and tool histories"
purge "anaconda installation log absent" "/var/log/anaconda"
clean_traces

# ---------------------------------------------------------------
step "6. rsyslog cursor and login databases (wtmpdb/lastlog2)"
purge "rsyslog imjournal state absent" "/var/lib/rsyslog/imjournal.state"
purge "wtmpdb and lastlog2 databases absent" \
    "/var/lib/wtmpdb/wtmp.db*" "/var/log/wtmp.db*" "/var/lib/lastlog/lastlog2.db*"

# ---------------------------------------------------------------
step "7. Mail queues, crash reports, one-context temporary files"
# Without a running postfix every cron message stays in the queue, with command output of this VM
purge "mail queues and root mailbox absent" "${POSTFIX_QUEUES[@]/%//*}" "/var/spool/mail/root"
purge "core dumps and crash reports absent" "/var/lib/systemd/coredump/*" "/var/crash/*"
purge "one-context temporary files absent" "/var/lib/one-context/tmp/*"

# ---------------------------------------------------------------
step "8. Installation and session artifacts"
purge "installation artifacts and root caches absent" "/root/anaconda-ks.cfg" "/root/one-context-*.rpm" \
    "/root/one-golden-*.tar.gz" "/root/.cache"
purge "root SSH client keys and known_hosts absent" "/root/.ssh/id_*" "/root/.ssh/known_hosts" "/root/.ssh/known_hosts.old"
if [ "$REMOVE_CIS_AUDIT" -eq 1 ]; then
    purge "/root/cis-audit is absent" "/root/cis-audit"
fi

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
step "10. Network, hostname, entropy, AIDE, machine ID"
purge "random-seed and systemd credential.secret absent" \
    "/var/lib/systemd/random-seed" "/var/lib/systemd/credential.secret"
purge "NetworkManager state absent (seen-bssids, timestamps, secret_key, leases)" \
    "/var/lib/NetworkManager/seen-bssids" "/var/lib/NetworkManager/timestamps" \
    "/var/lib/NetworkManager/secret_key" "/var/lib/NetworkManager/*.lease"
if [ "$CLEAN_NM_PROFILE" -eq 1 ]; then
    purge "NetworkManager *.nmconnection profiles absent" "/etc/NetworkManager/system-connections/*.nmconnection"
fi
# Host names of this VM. one-context edits the file instead of replacing it, so old entries would stay.
if [ "$RESET_HOSTNAME" -eq 1 ]; then
    purge "static hostname absent" "/etc/hostname"
    if grep -q '# one-contextd$' "${ROOT_PREFIX}/etc/hosts" 2>/dev/null; then
        act_cmd sed -i '/# one-contextd$/d' "${ROOT_PREFIX}/etc/hosts"
    fi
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

# ---------------------------------------------------------------
step "11. Verification: every item is checked after cleanup"
verify_all

# ---------------------------------------------------------------
# Self-removal: the whole /root/run or /root/one-golden* directory if the script is inside it,
# else this file and the directory one-context next to it. Done by the final stage.
if [ "$REMOVE_SELF" -eq 1 ]; then
    SELF_TARGETS=( "$SCRIPT_PATH" )
    if [[ "$SCRIPT_DIR" == "${ROOT_PREFIX}/root/run" || "$SCRIPT_DIR" == "${ROOT_PREFIX}/root/one-golden"* ]]; then
        SELF_TARGETS=( "$SCRIPT_DIR" )
    elif [ "$PATCH_DIR" = "$SCRIPT_DIR/one-context" ]; then
        SELF_TARGETS+=( "$PATCH_DIR" )
    fi
fi

echo
echo "Kept (decisions):"
if [ "$REMOVE_SSH_HOST_KEYS" -eq 0 ]; then
    echo "  - /etc/ssh/ssh_host_* (SSH host keys; set REMOVE_SSH_HOST_KEYS=1 if clones must regenerate)"
fi
echo "  - sshd policy: ${SSHD_POLICY[*]} "
echo "  - one-context with the one-golden extension, the CONTEXT ISO, rpmdb"
echo "  - root and all system/service accounts"
echo

if has_errors; then
    log_error "Finished with $FAILED error(s) and $VERIFY_FAILED verification FAIL(s). Check the output above."
    log_warn "The script and /root/.ssh/authorized_keys are kept: fix the cause and run again"
    exit 1
fi
if [ "$APPLY" -eq 0 ]; then
    log_info "This was a dry-run, nothing was changed. To clean up: bash $SCRIPT_PATH --apply"
    [ "$POWEROFF" -eq 1 ] && echo "  [dry-run] a successful --apply would close all sessions, clean once more, remove root authorized_keys and this script, and power off (use --no-poweroff to skip)"
    exit 0
fi
log_info "Done, no errors and all checks passed."

if [ "$POWEROFF" -eq 0 ]; then
    log_warn "The VM stays on (--no-poweroff), so this is NOT a finished image: open shells write their history when they end, and services and the shutdown write logs. To finish, run again without --no-poweroff."
    exit 0
fi

# ---------------------------------------------------------------
# Step 12: hand over to the final stage (only after a clean, verified --apply run)
step "12. Final stage: all terminals are closed now, then a last cleanup and power off"
echo "This session ends without a message. If the VM is still on after two minutes, the final stage"
echo "failed: the reason is in $FINAL_LOG (console), and the VM must not be used as an image."
start_final_stage || exit 1
trap - EXIT
exit 0
