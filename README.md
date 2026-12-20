# Dockerised rclone WebDAV client

This Docker [image] and its [project] mount one or more remote WebDAV shares
inside a container with [rclone] (FUSE) and bind-mount them back to the host,
so processes on the host and other containers can use the files. It is a
docker [volume] on the cheap. The container checks that every mount is live,
restarts itself when one dies, and unmounts cleanly when it stops.

  [image]: https://hub.docker.com/r/patzelbert/rclone-webdav-client
  [project]: https://github.com/patzelbert/rclone-webdav-client
  [rclone]: https://rclone.org/
  [volume]: https://docs.docker.com/storage/

## Example

Each URL in `WEBDRIVE_URLS` is mounted on `/mnt/webdrive1`, `/mnt/webdrive2`,
… in order. Bind the PARENT directory with `rshared`: the mounts then appear
on the host as `/srv/webdav/webdrive1`, `/srv/webdav/webdrive2`, … and reach
every container that binds that directory.

```shell
docker run -d --name webdav \
    --device /dev/fuse \
    --cap-add SYS_ADMIN \
    --security-opt apparmor=unconfined \
    --env "WEBDRIVE_URLS=https://dav.example.com/a,https://dav.example.com/b" \
    --env "WEBDRIVE_USERNAME=<user>" \
    --env "WEBDRIVE_PASSWORD_FILE=/run/secrets/webdav_password" \
    -v /srv/secrets/webdav_password:/run/secrets/webdav_password:ro \
    -v /srv/webdav:/mnt:rshared \
    patzelbert/rclone-webdav-client
```

`--device`, `--cap-add` and `--security-opt` allow FUSE inside the container
(`privileged: true` works as well). The host directory must sit on a shared
mount (`findmnt -o PROPAGATION /` shows `shared`). Why the parent and not each
mount point: see [Restart after a crash](#restart-after-a-crash).

## Docker Compose

```yaml
services:
  webdav-client:
    image: patzelbert/rclone-webdav-client:latest
    restart: always
    privileged: true
    environment:
      WEBDRIVE_URLS: $WEBDAV_URLS
      WEBDRIVE_USERNAME: $WEBDAV_USERNAME
      WEBDRIVE_PASSWORD: $WEBDAV_PASSWORD
      UID: 1000
      GID: 1000
    volumes:
      - ./data:/mnt:rshared            # host: ./data/webdrive1, ./data/webdrive2
      - ./cache:/var/cache/webdav:rw
```

Do not override `healthcheck:` in Compose: the image's own check is the one
that detects a dead mount (see [Health and self-healing](#health-and-self-healing)).
A consumer container can wait for the mounts with
`depends_on: { webdav-client: { condition: service_healthy } }`.

## Container options

| Variable | Default | Meaning |
| --- | --- | --- |
| `WEBDRIVE_URLS` | – | Comma-separated WebDAV URLs, mounted on `/mnt/webdriveN` |
| `WEBDRIVE_USERNAME` | – | User for all URLs |
| `WEBDRIVE_PASSWORD` | – | Password for all URLs |
| `WEBDRIVE_MOUNTS` | `/mnt/webdrive1`, … | Comma-separated container mount points, same order and count as `WEBDRIVE_URLS`, e.g. `/mnt/webdav/import,/mnt/webdav/originals`. A count mismatch stops the container with an error. |
| `WEBDRIVE_PASSWORD_FILE` | – | File with the password (Docker [secrets]); wins over `WEBDRIVE_PASSWORD`. A missing or unreadable file stops the container with an error. |
| `UID`, `GID` | `0` | Owner of the files in the mount |
| `RCLONE_CACHE_DIR` | `/var/cache/webdav` | VFS cache location; mount a volume here to keep it on the host |
| `RCLONE_VFS_CACHE_MAX_SIZE` | `10G` | Upper limit of the VFS cache |
| `RCLONE_VFS_CACHE_MAX_AGE` | `1h` | How long unused files stay in the cache |
| `RCLONE_LOG_LEVEL` | `WARNING` | rclone log level (`DEBUG`, `INFO`, `NOTICE`, `ERROR`); the log is `/var/log/rclone.log` |

  [secrets]: https://docs.docker.com/engine/swarm/secrets/

## rclone options

rclone reads every command-line flag from an environment variable: upper-case
the flag name, replace `-` with `_` and prefix `RCLONE_`. To set
`--dir-cache-time 30m`, set `RCLONE_DIR_CACHE_TIME=30m`. The mount runs with
`--vfs-cache-mode full`, generous timeouts and retries for slow servers; see
[webdav-mount.sh](webdav-mount.sh) and the [rclone flags] reference.

  [rclone flags]: https://rclone.org/flags/

## Health and self-healing

- **Healthcheck:** [healthcheck.sh](healthcheck.sh) reports healthy only while
  every mount has a rclone FUSE entry that also answers a `stat`. A bind
  mount without rclone behind it, or a FUSE mount whose rclone process died
  ("Transport endpoint is not connected"), turns the container unhealthy.
- **Watchdog:** the default command [watchdog.sh](watchdog.sh) runs the same
  check every 30 s. When a mount is down it detaches all mounts and exits
  with code 1, so `restart: always` mounts everything fresh. A restart, not an
  in-place remount, is what re-propagates the mount into already running
  consumer containers.
- **Without watchdog:** pass `empty.sh` as the command to keep the container
  running without restarts; the healthcheck still reports dead mounts.
- **Shutdown:** on `SIGTERM` [trap.sh](trap.sh) lazily unmounts every mount
  and stops rclone, so no stale mount stays on the host. [tini] forwards the
  signal to the whole process group. A mount that fails at start-up detaches
  the mounts placed before it, too.

  [tini]: https://github.com/krallin/tini

## Restart after a crash

When the container is killed before it can unmount (SIGKILL after the stop
timeout, out of memory, Docker daemon restart), the kernel leaves its FUSE
mount on the host as a dead entry ("Transport endpoint is not connected").

- **Parent bind (recommended):** the dead entry sits *below* the bind source.
  The next start sees it, detaches it and mounts again; nothing to clean up.
- **Mount point bound directly** (`./data:/mnt/webdrive1:rshared`, the layout
  of older versions): the dead entry *is* the bind source, and depending on
  the Docker version Docker refuses to start the container ("error while
  creating mount source path … file exists"). Free it on the host with `sudo umount -l <host dir>`, then switch
  to the parent bind: move the host directories one level down, or keep their
  names with `WEBDRIVE_MOUNTS`. For example `data/import` and
  `data/originals` become `- ./data:/mnt/webdav:rshared` with
  `WEBDRIVE_MOUNTS: /mnt/webdav/import,/mnt/webdav/originals`.

## Development

- **Lint:** `shellcheck -s sh -x *.sh tests/*.sh`
- **Integration test:** `sh tests/integration.sh` on a Docker host with
  `/dev/fuse`. It builds the image, starts a throw-away WebDAV server and
  checks mounting, host propagation, password file, VFS cache, healthcheck,
  watchdog and shutdown, then removes everything it created. The exit code is
  the number of failed checks.
- **CI:** [images.yml](.github/workflows/images.yml) runs both on every push
  and pull request, pushes the multi-arch image (amd64, arm64) from `main`,
  and rebuilds weekly for Alpine and rclone updates.

Special thanks to [efrecon], whose WebDAV client this project started from.

  [efrecon]: https://github.com/efrecon
