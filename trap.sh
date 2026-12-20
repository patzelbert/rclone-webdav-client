#!/usr/bin/env sh
# Signal handler: cleanly detach every rclone mount on container stop.
#
# Uses LAZY unmount (fusermount -uz / umount -l, see clear_mount) rather than
# `umount -f`. The mounts are bind-propagated to the host (rshared); a forced
# unmount that hits "Resource busy", or a container that ends with a mount
# still in place, leaves a stale "Transport endpoint is not connected" mount
# on the host. Lazy unmount detaches immediately and propagates cleanly.
# Needs webdav-mount.sh (unmount_all) sourced by the caller.
exit_script() {
    SIGNAL=$1
    echo ' '
    echo "-----------------Terminating-----------------"
    echo ' '
    unmount_all
    rclone_pid=$(pgrep rclone)
    if [ -n "$rclone_pid" ]; then
        echo "Forwarding $SIGNAL to $rclone_pid"
        for p in $rclone_pid; do
            kill -"$SIGNAL" "$p" 2>/dev/null
        done
    fi
    trap - "$SIGNAL" # clear the trap
    exit 0
}

trap "exit_script INT" INT
trap "exit_script TERM" TERM
