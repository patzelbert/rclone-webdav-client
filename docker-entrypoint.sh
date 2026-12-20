#!/usr/bin/env sh
echo "-----------------RClone Webdav Client-----------------"
echo ' '
touch /var/log/rclone.log

SUCCESS_FILE=/usr/local/bin/mounted
rm -f "$SUCCESS_FILE"

export LOG_FILE="/var/log/rclone.log"
export CONFIG_FILE="/root/.config/rclone/rclone.conf"
export REGISTRY="/run/webdav/mounts"

mkdir -p "$(dirname "$CONFIG_FILE")" "$(dirname "$REGISTRY")"
: > "$REGISTRY"

# shellcheck source=webdav-mount.sh
. /usr/local/bin/webdav-mount.sh
# Stop during the mount phase detaches what is already mounted.
# shellcheck source=trap.sh
. /usr/local/bin/trap.sh

# Read in array of URLs; split the string by commas if a comma is present.
URLS=$(echo "$WEBDRIVE_URLS" | tr "," " ")

# Username and password are the same for all URLs. WEBDRIVE_PASSWORD_FILE
# (Docker secret) wins over WEBDRIVE_PASSWORD; a configured but unreadable file
# fails the container instead of mounting with an empty password.
USERNAME="$WEBDRIVE_USERNAME"
PASSWORD="$WEBDRIVE_PASSWORD"
if [ -n "${WEBDRIVE_PASSWORD_FILE:-}" ]; then
    if [ ! -r "$WEBDRIVE_PASSWORD_FILE" ]; then
        echo "ERROR: WEBDRIVE_PASSWORD_FILE=$WEBDRIVE_PASSWORD_FILE is missing or not readable"
        exit 1
    fi
    PASSWORD=$(tr -d '\r' < "$WEBDRIVE_PASSWORD_FILE")
fi

# Optional explicit container mount points, same order as WEBDRIVE_URLS.
# Default: /mnt/webdrive1, /mnt/webdrive2, ...
MOUNTS=$(echo "${WEBDRIVE_MOUNTS:-}" | tr "," " ")
if [ -n "$MOUNTS" ]; then
    # shellcheck disable=SC2086
    n_urls=$(set -- $URLS; echo $#)
    # shellcheck disable=SC2086
    n_mounts=$(set -- $MOUNTS; echo $#)
    if [ "$n_urls" != "$n_mounts" ]; then
        echo "ERROR: WEBDRIVE_MOUNTS has $n_mounts entries but WEBDRIVE_URLS has $n_urls"
        exit 1
    fi
fi

index=1
for url in $URLS; do
    if [ -n "$MOUNTS" ]; then
        MOUNT_POINT=$(echo "$MOUNTS" | cut -d' ' -f"$index")
    else
        MOUNT_POINT="/mnt/webdrive$index"
    fi
    case "$MOUNT_POINT" in
        /*) ;;
        *) echo "ERROR: mount point '$MOUNT_POINT' is not an absolute path"; unmount_all; exit 1 ;;
    esac
    echo ' '
    echo "-----------------------Mounting-----------------------"
    echo ' '
    echo "mounting $url -> $MOUNT_POINT"
    if mount_one "$MOUNT_POINT" "$url" "$USERNAME" "$PASSWORD"; then
        echo "Mounted $url onto $MOUNT_POINT"
        # Record the live mapping so the watchdog can remount if it dies.
        printf '%s\t%s\n' "$MOUNT_POINT" "$url" >> "$REGISTRY"
    else
        # No silent fallback: a failed mount fails the container loudly.
        echo "ERROR: mounting $url onto $MOUNT_POINT failed!"
        tail -n 40 "$LOG_FILE"
        unmount_all
        exit 1
    fi
    index=$((index + 1))
done

MOUNT_POINT=""
trap - INT TERM

# Notify other containers that all mounts are up.
touch "$SUCCESS_FILE"

exec "$@"
