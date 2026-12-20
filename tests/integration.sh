#!/usr/bin/env sh
# Integration test for rclone-webdav-client.
#
# Needs a Docker host with /dev/fuse and a shared root mount (rshared bind).
# Starts a throw-away WebDAV server (rclone serve webdav) and several client
# containers, checks mounting, host propagation, password file, VFS cache,
# healthcheck, watchdog self-healing and clean shutdown, then removes
# everything it created. Never touches containers it did not start.
#
# Usage: tests/integration.sh [image-tag]
#   SKIP_BUILD=1   use an existing image instead of building the repo root
# Exit code: number of failed checks (0 = all green).
#
# Helpers are invoked indirectly through check/wait_for and the EXIT trap.
# shellcheck disable=SC2329

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TAG=${1:-rclone-webdav-client:test}
P="rwct$$"
NET="$P-net"
SRV="$P-srv"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/rwct.XXXXXX")
PASS=0
FAIL=0

ok() { echo "PASS $*"; PASS=$((PASS + 1)); }
ko() { echo "FAIL $*"; FAIL=$((FAIL + 1)); }
check() { name=$1; shift; if "$@"; then ok "$name"; else ko "$name"; fi; }

cleanup() {
    ids=$(docker ps -aq --filter "name=^$P-")
    if [ "$FAIL" -gt 0 ] && [ -n "$ids" ]; then
        for id in $ids; do
            echo "---- logs $(docker inspect -f '{{.Name}}' "$id") (tail)"
            docker logs --tail 12 "$id" 2>&1
        done
    fi
    # Graceful stop first so trap.sh detaches the FUSE mounts; rm -f alone
    # SIGKILLs and leaves stale mounts on the host.
    # shellcheck disable=SC2086
    [ -n "$ids" ] && docker stop -t 5 $ids >/dev/null 2>&1
    # shellcheck disable=SC2086
    [ -n "$ids" ] && docker rm -f $ids >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    # Leftovers (e.g. rclone killed with -9) belong to root: detach them via
    # a privileged helper in the host mount namespace, no sudo needed.
    grep " $WORK/" /proc/mounts | cut -d' ' -f2 | while read -r m; do
        docker run --rm --privileged --pid=host alpine \
            nsenter -t 1 -m umount -l "$m" >/dev/null 2>&1 </dev/null
    done
    if grep -q " $WORK/" /proc/mounts; then
        echo "WARN stale mounts left under $WORK:"
        grep " $WORK/" /proc/mounts
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT INT TERM

# wait_for <seconds> <command...>: retry once per second until it succeeds.
wait_for() {
    t=$1; shift
    while [ "$t" -gt 0 ]; do
        "$@" >/dev/null 2>&1 && return 0
        t=$((t - 1)); sleep 1
    done
    return 1
}

health() { docker inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null; }
is_health() { [ "$(health "$1")" = "$2" ]; }
is_exited() { [ "$(docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null)" = exited ]; }
exit_code() { docker inspect -f '{{.State.ExitCode}}' "$1"; }

# run_raw <name> <docker-run-args...> -- [command...]: client without volumes.
run_raw() {
    n=$1; shift
    args=""
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do args="$args $1"; shift; done
    [ "${1:-}" = "--" ] && shift
    # shellcheck disable=SC2086
    docker run -d --name "$P-$n" --network "$NET" \
        --device /dev/fuse --cap-add SYS_ADMIN --security-opt apparmor=unconfined \
        --health-interval 3s --health-start-period 5s \
        -e "WEBDRIVE_URLS=http://$SRV:8080/a,http://$SRV:8080/b" \
        -e WEBDRIVE_USERNAME=tester \
        $args "$TAG" "$@" >/dev/null
}

# run_client <name> <docker-run-args...> -- [command...]
# Recommended layout: the PARENT directory is bind-mounted (rshared) and the
# mounts appear on the host as $WORK/<name>/webdrive1 and .../webdrive2.
run_client() {
    n=$1; shift
    mkdir -p "$WORK/$n"
    run_raw "$n" -v "$WORK/$n:/mnt:rshared" "$@"
}

host_stale() { grep -q " $1 fuse" /proc/mounts && ! timeout 4 stat "$1" >/dev/null 2>&1; }
host_fuse_count() { grep -c " $1 fuse" /proc/mounts; }

echo "== setup ($TAG, work dir $WORK)"
if [ "${SKIP_BUILD:-0}" != 1 ]; then
    docker build -q -t "$TAG" "$ROOT" >/dev/null || { echo "FAIL build"; exit 1; }
fi
ok "image builds"
docker network create "$NET" >/dev/null
docker run -d --name "$SRV" --network "$NET" rclone/rclone:latest \
    serve webdav /data --addr :8080 --user tester --pass s3cret >/dev/null
docker exec "$SRV" sh -c 'mkdir -p /data/a /data/b && echo hello > /data/a/hello.txt && echo world > /data/b/world.txt'
printf 's3cret\n' > "$WORK/pw"

echo "== image metadata"
envs=$(docker image inspect -f '{{json .Config.Env}}' "$TAG")
check "no dead RCLONE_CACHE_CHUNK_* env" sh -c "! echo '$envs' | grep -q RCLONE_CACHE_CHUNK"
check "VFS cache dir is /var/cache/webdav" sh -c "echo '$envs' | grep -q 'RCLONE_CACHE_DIR=/var/cache/webdav'"
check "VFS cache size limited" sh -c "echo '$envs' | grep -q 'RCLONE_VFS_CACHE_MAX_SIZE='"
check "obsolete ls.sh not shipped" sh -c "! docker run --rm --entrypoint test '$TAG' -e /usr/local/bin/ls.sh"
check "docker-compose.yml keeps the image healthcheck" \
    sh -c "! grep -q '^ *healthcheck:' '$ROOT/docker-compose.yml'"

echo "== mount with WEBDRIVE_PASSWORD_FILE"
run_client main -v "$WORK/pw:/run/secrets/webdav_pw:ro" -e WEBDRIVE_PASSWORD_FILE=/run/secrets/webdav_pw
check "container becomes healthy" wait_for 60 is_health "$P-main" healthy
check "mount 1 readable in container" wait_for 10 docker exec "$P-main" grep -q hello /mnt/webdrive1/hello.txt
check "mount 2 readable in container" wait_for 10 docker exec "$P-main" grep -q world /mnt/webdrive2/world.txt
check "mount propagates to host (rshared)" wait_for 10 grep -q hello "$WORK/main/webdrive1/hello.txt"
docker exec "$P-main" sh -c 'echo written > /mnt/webdrive1/new.txt'
check "write reaches the server" wait_for 30 docker exec "$SRV" grep -q written /data/a/new.txt
check "VFS cache lives in /var/cache/webdav" docker exec "$P-main" test -d /var/cache/webdav/vfs

echo "== clean shutdown"
t0=$(date +%s)
docker stop "$P-main" >/dev/null
dt=$(( $(date +%s) - t0 ))
check "docker stop finishes before the 10 s SIGKILL (took ${dt}s)" [ "$dt" -lt 9 ]
check "exit code 0 after SIGTERM (got $(exit_code "$P-main"))" [ "$(exit_code "$P-main")" = 0 ]
check "no stale FUSE mount on the host" sh -c "! grep -q ' $WORK/main/webdrive1 fuse' /proc/mounts"

echo "== missing password file fails loudly"
run_client nopw -e WEBDRIVE_PASSWORD_FILE=/run/secrets/missing
check "container exits" wait_for 30 is_exited "$P-nopw"
check "exit code non-zero" sh -c "[ \"\$(docker inspect -f '{{.State.ExitCode}}' $P-nopw)\" != 0 ]"
check "log names the missing file" sh -c "docker logs $P-nopw 2>&1 | grep -q /run/secrets/missing"

echo "== watchdog: rclone stopped -> container exits for restart"
run_client wd -e WEBDRIVE_PASSWORD=s3cret
wait_for 60 is_health "$P-wd" healthy
docker exec "$P-wd" pkill rclone
check "container exits within 45 s" wait_for 45 is_exited "$P-wd"
check "exit code 1" [ "$(exit_code "$P-wd")" = 1 ]
check "log reports DOWN" sh -c "docker logs $P-wd 2>&1 | grep -q '^DOWN'"

echo "== healthcheck: rclone killed hard -> unhealthy"
run_client hc -e WEBDRIVE_PASSWORD=s3cret -- empty.sh
wait_for 60 is_health "$P-hc" healthy
docker exec "$P-hc" pkill -9 rclone
check "container turns unhealthy within 40 s" wait_for 40 is_health "$P-hc" unhealthy

echo "== watchdog: rclone killed hard -> container exits"
run_client wd9 -e WEBDRIVE_PASSWORD=s3cret
wait_for 60 is_health "$P-wd9" healthy
docker exec "$P-wd9" pkill -9 rclone
check "container exits within 60 s" wait_for 60 is_exited "$P-wd9"

echo "== crash recovery: SIGKILL, then start again (WEBDRIVE_MOUNTS)"
mkdir -p "$WORK/par"
run_raw par -e WEBDRIVE_PASSWORD=s3cret \
    -e WEBDRIVE_MOUNTS=/mnt/webdav/import,/mnt/webdav/originals \
    -v "$WORK/par:/mnt/webdav:rshared"
check "custom mount points: healthy" wait_for 60 is_health "$P-par" healthy
check "custom mount 1 on the host" wait_for 10 grep -q hello "$WORK/par/import/hello.txt"
check "custom mount 2 on the host" wait_for 10 grep -q world "$WORK/par/originals/world.txt"
docker kill "$P-par" >/dev/null
check "SIGKILL leaves a stale mount on the host (precondition)" host_stale "$WORK/par/import"
docker start "$P-par" >/dev/null 2>&1
check "restarts healthy after SIGKILL" wait_for 60 is_health "$P-par" healthy
check "host sees the share again" wait_for 10 grep -q hello "$WORK/par/import/hello.txt"
check "stale mount replaced, not stacked (fuse entries: $(host_fuse_count "$WORK/par/import"))" \
    [ "$(host_fuse_count "$WORK/par/import")" = 1 ]

echo "== failed second mount leaves no mount behind"
mkdir -p "$WORK/half"
run_raw half -e WEBDRIVE_PASSWORD=s3cret \
    -e WEBDRIVE_MOUNTS=/mnt/webdav/import,/proc/forbidden \
    -v "$WORK/half:/mnt/webdav:rshared"
check "container exits" wait_for 60 is_exited "$P-half"
check "exit code non-zero" [ "$(exit_code "$P-half")" != 0 ]
check "first mount detached on the host" sh -c "! grep -q ' $WORK/half/import fuse' /proc/mounts"

echo "== WEBDRIVE_MOUNTS count must match WEBDRIVE_URLS"
run_client cnt -e WEBDRIVE_PASSWORD=s3cret -e WEBDRIVE_MOUNTS=/mnt/only-one
check "container exits" wait_for 30 is_exited "$P-cnt"
check "exit code non-zero" [ "$(exit_code "$P-cnt")" != 0 ]
check "log names WEBDRIVE_MOUNTS" sh -c "docker logs $P-cnt 2>&1 | grep -q WEBDRIVE_MOUNTS"

echo "== legacy layout (mount point itself bind-mounted)"
mkdir -p "$WORK/leg/m1" "$WORK/leg/m2"
run_raw leg -e WEBDRIVE_PASSWORD=s3cret \
    -v "$WORK/leg/m1:/mnt/webdrive1:rshared" -v "$WORK/leg/m2:/mnt/webdrive2:rshared"
check "legacy layout still mounts" wait_for 60 is_health "$P-leg" healthy
check "legacy mount on the host" wait_for 10 grep -q hello "$WORK/leg/m1/hello.txt"
# Characterisation of Docker, not of the image, so reported but not counted:
# after a SIGKILL the stale host mount is the bind SOURCE; Docker 29.10 on
# tnt-server refuses to start, the GitHub runner's Docker starts it. The parent
# bind above recovers on both, which is why it is the recommended layout.
docker kill "$P-leg" >/dev/null
if docker start "$P-leg" >/dev/null 2>&1; then
    echo "INFO legacy layout: this Docker starts again after SIGKILL"
else
    echo "INFO legacy layout: this Docker refuses to start after SIGKILL (stale bind source)"
fi

echo "== result: $PASS passed, $FAIL failed"
exit "$FAIL"
