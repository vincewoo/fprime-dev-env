#!/bin/bash
set -e
USER_ID="$(id -u)"
GROUP_ID="$(id -g)"
MAP_DIR="${NSS_WRAPPER_DIR:-/tmp/user-mapping}"
mkdir -p "$MAP_DIR"

if [ "$USER_ID" != "0" ]; then
    export USER="${CONTAINER_USER_NAME:-developer}"
    export LOGNAME="$USER"
    printf '%s:x:%s:%s::/home/developer:/bin/bash\n' "$USER" "$USER_ID" "$GROUP_ID" > "$MAP_DIR/passwd"
    printf '%s:x:%s:\n' "$USER" "$GROUP_ID" > "$MAP_DIR/group"
    export NSS_WRAPPER_PASSWD="$MAP_DIR/passwd"
    export NSS_WRAPPER_GROUP="$MAP_DIR/group"
    exec env LD_PRELOAD=libnss_wrapper.so "$@"
else
    exec "$@"
fi
