#!/bin/bash
# one-golden 1.8.0: installs, checks and rolls back the OneContext extension.
#
#   install-patch.sh install         install or update; does nothing if everything is in place
#   install-patch.sh verify          exit 0 if the installed files match this version
#   install-patch.sh backup PATH...  save files (or their absence) as one more backup
#   install-patch.sh rollback        undo the most recent backup (repeat to go further back)
#
# A copy stays in /usr/local/lib/one-golden (command: /usr/local/sbin/one-golden-patch; sudo needs the
# full path), so a deployed VM can be checked and rolled back without the repository.
# Files of the one-context package are not changed.
set -u
set -o pipefail
umask 022

VERSION="1.8.0"
ROOT_PREFIX=""   # overridden ONLY in the tests
HERE="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")" && pwd -P)" || exit 1
LIB="/usr/local/lib/one-golden"
COMMAND="/usr/local/sbin/one-golden-patch"
BACKUPS="${ROOT_PREFIX}/var/lib/one-golden/backup"
AIDE_UNIT="one-golden-aide-init.service"
# Scripts of earlier manual setups that this extension replaces
LEGACY=( "/etc/one-context.d/loc-21-set-ssh-group" )

# source name, installed path, mode
FILES=(
    "loc-23-one-golden-access:/etc/one-context.d/loc-23-one-golden-access:0755"
    "${AIDE_UNIT}:/etc/systemd/system/${AIDE_UNIT}:0644"
    "loc-23-one-golden-access:${LIB}/loc-23-one-golden-access:0755"
    "${AIDE_UNIT}:${LIB}/${AIDE_UNIT}:0644"
    "install-patch.sh:${LIB}/install-patch.sh:0755"
)

die() { echo "ERROR: $*" >&2; exit 1; }

# Print what differs from this version; return 1 if anything does
differences() {
    local entry src dst mode path result=0
    for entry in "${FILES[@]}"; do
        IFS=: read -r src dst mode <<< "$entry"
        path="${ROOT_PREFIX}${dst}"
        if [ -L "$path" ] || ! cmp -s -- "$HERE/$src" "$path" || [ "0$(stat -c %a -- "$path")" != "$mode" ]; then
            echo "missing or different: $dst"
            result=1
        fi
    done
    if [ "$(readlink -- "${ROOT_PREFIX}${COMMAND}")" != "$LIB/install-patch.sh" ]; then
        echo "missing or different: $COMMAND"
        result=1
    fi
    if ! systemctl is-enabled --quiet "$AIDE_UNIT" 2>/dev/null; then
        echo "not enabled: $AIDE_UNIT"
        result=1
    fi
    for path in "${LEGACY[@]}"; do
        if [ -e "${ROOT_PREFIX}${path}" ]; then
            echo "replaced by this extension but still present: $path"
            result=1
        fi
    done
    return "$result"
}

# Save the given absolute paths in a new numbered directory: existing ones as a copy under files/,
# missing ones as a line in "absent". A directory is saved and restored as a whole.
backup() {
    local dir last p
    for p in "$@"; do
        [[ "$p" == /*[!/] ]] || { echo "not an absolute path without a final slash: $p" >&2; return 1; }
    done
    mkdir -p "$BACKUPS" && chmod 0700 "$BACKUPS" || return 1
    last="$(find "$BACKUPS" -mindepth 1 -maxdepth 1 -name '[0-9]*' -printf '%f\n' | sort | tail -n 1)"
    printf -v dir '%s/%04d' "$BACKUPS" "$(( 10#${last:-0} + 1 ))"
    mkdir -m 0700 "$dir" "$dir/files" && : > "$dir/absent" && : > "$dir/saved" || return 1
    for p in "$@"; do
        if [ -e "${ROOT_PREFIX}${p}" ] || [ -L "${ROOT_PREFIX}${p}" ]; then
            if ! mkdir -p "$dir/files${p%/*}" || ! cp -a -- "${ROOT_PREFIX}${p}" "$dir/files${p}"; then
                rm -rf --one-file-system -- "$dir"   # an incomplete backup must not be used by rollback
                return 1
            fi
            printf '%s\n' "$p" >> "$dir/saved"
        else
            printf '%s\n' "$p" >> "$dir/absent"
        fi
    done
    echo "Backup: $dir"
}

rollback() {
    local dir p new
    dir="$(find "$BACKUPS" -mindepth 1 -maxdepth 1 -name '[0-9]*' 2>/dev/null | sort | tail -n 1)"
    [ -n "$dir" ] || die "no backup in $BACKUPS"
    systemctl disable "$AIDE_UNIT" >/dev/null 2>&1 || true
    while IFS= read -r p; do
        rm -rf --one-file-system -- "${ROOT_PREFIX}${p}" || die "cannot remove $p"
    done < "$dir/absent"
    while IFS= read -r p; do
        # The current file stays until its replacement is completely written
        new="${ROOT_PREFIX}${p}.one-golden-new"
        rm -rf --one-file-system -- "$new"
        mkdir -p "${ROOT_PREFIX}${p%/*}"
        cp -a -- "$dir/files${p}" "$new" || die "cannot restore $p from $dir"
        # mv replaces a file in one step; a directory has to be removed first
        [ ! -d "${ROOT_PREFIX}${p}" ] || rm -rf --one-file-system -- "${ROOT_PREFIX}${p}" || die "cannot replace $p, its copy is $new"
        mv -fT -- "$new" "${ROOT_PREFIX}${p}" || die "cannot restore $p, its copy is $new"
        restorecon -R -- "${ROOT_PREFIX}${p}" >/dev/null 2>&1 || true
    done < "$dir/saved"
    systemctl daemon-reload >/dev/null 2>&1 || true
    [ ! -e "${ROOT_PREFIX}/etc/systemd/system/${AIDE_UNIT}" ] || systemctl enable "$AIDE_UNIT" >/dev/null 2>&1 || true
    sshd -G >/dev/null || die "sshd rejects the restored configuration; sshd was not reloaded, backup kept: $dir"
    rm -rf --one-file-system -- "$dir"
    echo "Restored from $dir. Check who can log in (sshd -T | grep -i allow) before: systemctl reload sshd"
}

install_all() {
    local entry src dst mode
    local -a paths=()
    [ -d "${ROOT_PREFIX}/etc/one-context.d" ] || die "one-context is not installed (/etc/one-context.d is missing)"
    if differences >/dev/null; then
        echo "one-golden OneContext extension $VERSION is already installed"
        return 0
    fi
    for entry in "${FILES[@]}"; do
        IFS=: read -r src dst mode <<< "$entry"
        [ -f "$HERE/$src" ] || die "$HERE/$src is missing: unpack the whole release"
        paths+=( "$dst" )
    done
    bash -n "$HERE/loc-23-one-golden-access" || die "loc-23-one-golden-access is damaged"
    backup "${paths[@]}" "$COMMAND" "${LEGACY[@]}" || die "cannot create a backup, nothing was changed"
    for entry in "${FILES[@]}"; do
        IFS=: read -r src dst mode <<< "$entry"
        mkdir -p "${ROOT_PREFIX}${dst%/*}"
        # Unchanged when run from the installed copy: source and target are then the same file
        [ "$HERE/$src" -ef "${ROOT_PREFIX}${dst}" ] \
            || install -m "$mode" -- "$HERE/$src" "${ROOT_PREFIX}${dst}" || die "cannot install $dst (undo: $0 rollback)"
        restorecon -- "${ROOT_PREFIX}${dst}" >/dev/null 2>&1 || true
    done
    mkdir -p "${ROOT_PREFIX}${COMMAND%/*}"
    ln -sfn "$LIB/install-patch.sh" "${ROOT_PREFIX}${COMMAND}"
    for dst in "${LEGACY[@]}"; do
        rm -f -- "${ROOT_PREFIX}${dst}"
    done
    systemctl daemon-reload && systemctl enable "$AIDE_UNIT" >/dev/null 2>&1
    differences || die "installation is incomplete (undo: $0 rollback)"
    echo "one-golden OneContext extension $VERSION installed. It acts at the next boot or context change."
}

[ "$(id -u)" -eq 0 ] || die "must run as root"
case "${1:-}" in
    install)  install_all ;;
    verify)   differences && echo "one-golden OneContext extension $VERSION is installed" ;;
    backup)   shift; [ "$#" -gt 0 ] || die "backup needs at least one path"; backup "$@" ;;
    rollback) rollback ;;
    *)        sed -n '2,/^set -u/{/^#/p}' "$0"; [ "${1:-}" = "--help" ] || exit 2 ;;
esac
