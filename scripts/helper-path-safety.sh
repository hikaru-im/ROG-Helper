#!/bin/sh
# Shared pre-mutation checks, not a race-free filesystem sandbox. Callers must
# still use trusted directories and must not run concurrent deployments.
rog_reject_symlink_components() {
    rog_path_cursor=$1
    case "$rog_path_cursor" in
        /*) ;;
        *) return 1 ;;
    esac
    while [ "$rog_path_cursor" != / ]; do
        # Strip trailing separators before testing the directory entry itself.
        rog_path_cursor=${rog_path_cursor%/}
        if [ -L "$rog_path_cursor" ]; then
            case "$rog_path_cursor:$(readlink "$rog_path_cursor")" in
                /tmp:private/tmp|/tmp:/private/tmp|/var:private/var|/var:/private/var) ;;
                *)
                    printf 'Unsafe symbolic link: %s\n' "$rog_path_cursor" >&2
                    return 1
                    ;;
            esac
        fi
        rog_path_cursor=${rog_path_cursor%/*}
        if [ -z "$rog_path_cursor" ]; then
            rog_path_cursor=/
        fi
    done
}
