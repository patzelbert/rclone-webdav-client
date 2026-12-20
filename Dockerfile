FROM alpine:latest

# Metadata
LABEL org.opencontainers.image.title="patzelbert/rclone-webdav-client"
LABEL org.opencontainers.image.description="Mount WebDAV shares from within a container and expose them to host/containers"
LABEL org.opencontainers.image.authors="Patrick Heydorn"
LABEL org.opencontainers.image.url="https://github.com/patzelbert/rclone-webdav-client"
LABEL org.opencontainers.image.documentation="https://github.com/patzelbert/rclone-webdav-client/blob/main/README.md"
LABEL org.opencontainers.image.source="https://github.com/patzelbert/rclone-webdav-client"
LABEL org.opencontainers.image.licenses="BSD-2-Clause"

# Comma-separated WebDAV URLs plus one username/password for all of them.
# WEBDRIVE_PASSWORD_FILE takes precedence over WEBDRIVE_PASSWORD and reads the
# password from a file (Docker secrets).
ENV WEBDRIVE_URLS=
ENV WEBDRIVE_USERNAME=
ENV WEBDRIVE_PASSWORD=
ENV WEBDRIVE_PASSWORD_FILE=
# Optional container mount points (comma list); default /mnt/webdrive1, ...
ENV WEBDRIVE_MOUNTS=
# Log verbosity for rclone. Valid levels: DEBUG, INFO, NOTICE, ERROR.
# NOTE: do NOT set RCLONE_LOG_FORMAT to a log LEVEL. rclone >=1.72 validates
# RCLONE_LOG_FORMAT strictly against {date,time,microseconds,UTC,longfile,
# shortfile,pid,nolevel,json}; an invalid value (e.g. "LOG_DEBUG") makes rclone
# refuse to start, which silently kills the mount. Leave the format at its
# default and use RCLONE_LOG_LEVEL for verbosity.
ENV RCLONE_LOG_LEVEL=WARNING
# VFS cache of `rclone mount --vfs-cache-mode full`. Without a limit rclone
# fills the container's writable layer; mount a volume on RCLONE_CACHE_DIR to
# keep it on the host. Any rclone flag can be overridden via RCLONE_<FLAG>.
ENV RCLONE_CACHE_DIR=/var/cache/webdav
ENV RCLONE_VFS_CACHE_MAX_SIZE=10G
ENV RCLONE_VFS_CACHE_MAX_AGE=1h
# User ID of share owner
ENV UID=0
ENV GID=0

RUN apk upgrade --no-cache \
    && apk add --no-cache ca-certificates fuse3 tini rclone

COPY --chmod=755 *.sh /usr/local/bin/

# Healthy only while every configured WebDAV mount is actually live.
HEALTHCHECK --interval=30s --timeout=10s --start-period=25s --retries=3 \
    CMD /usr/local/bin/healthcheck.sh

ENTRYPOINT [ "tini", "-g", "--", "/usr/local/bin/docker-entrypoint.sh" ]
CMD [ "watchdog.sh" ]
