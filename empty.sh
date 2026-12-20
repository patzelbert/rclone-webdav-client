#!/usr/bin/env sh
# Alternative command: keep the container (and its mounts) up without the
# watchdog. Mount health is still reported by healthcheck.sh.

# shellcheck source=webdav-mount.sh
. /usr/local/bin/webdav-mount.sh
# shellcheck source=trap.sh
. /usr/local/bin/trap.sh

tail -f /dev/null &
wait $!
