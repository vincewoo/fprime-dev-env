#!/bin/bash
# Runs as root via onCreateCommand. Aligns the 'developer' UID/GID to the workspace
# owner so bind-mounted host files are writable, then writes the nss_wrapper map so
# that whoami returns the host username (CONTAINER_USER_NAME) for Wind River licensing.
set -e

WORKSPACE="${CONTAINER_WORKSPACEROOT:-/workspace}"
MAP_DIR="${NSS_WRAPPER_DIR:-/tmp/user-mapping}"
DEV_USER="developer"

# Write a placeholder map immediately so any process that starts under LD_PRELOAD=libnss_wrapper.so
# during this script finds a readable file and doesn't emit NWRAP_ERROR noise to the log.
mkdir -p "$MAP_DIR"
chmod 1777 "$MAP_DIR"
printf 'developer:x:1000:1000::/home/developer:/bin/bash\n' > "$MAP_DIR/passwd"
printf 'developer:x:1000:\n' > "$MAP_DIR/group"

# Determine the UID/GID of the workspace owner (the host user).
WS_UID="$(stat -c '%u' "$WORKSPACE" 2>/dev/null || echo 1000)"
WS_GID="$(stat -c '%g' "$WORKSPACE" 2>/dev/null || echo 1000)"

CURRENT_DEV_UID="$(id -u "$DEV_USER" 2>/dev/null || echo 1000)"
CURRENT_DEV_GID="$(id -g "$DEV_USER" 2>/dev/null || echo 1000)"

# Docker Desktop (macOS/Windows) presents bind mounts as root-owned (0:0): there is no host-UID
# mismatch to reconcile and the container already runs as 'developer', whose image UID is fine.
# Treat a workspace owner of 0 as "no alignment needed" and fall back to developer's existing
# UID/GID — otherwise the chown and nss_wrapper map below would target root, locking 'developer'
# out of its own mode-0700 home and mapping the spoofed user to UID 0. On Linux hosts WS_UID/GID
# are the real host user and the alignment below runs as intended.
[ "$WS_UID" = "0" ] && WS_UID="$CURRENT_DEV_UID"
[ "$WS_GID" = "0" ] && WS_GID="$CURRENT_DEV_GID"

# Align numeric GID first (usermod depends on the group existing at the target gid).
if [ "$WS_GID" != "0" ] && [ "$WS_GID" != "$CURRENT_DEV_GID" ]; then
    # If a different group already owns that GID, move it out of the way.
    CONFLICTING_GROUP="$(getent group "$WS_GID" | cut -d: -f1 || true)"
    if [ -n "$CONFLICTING_GROUP" ] && [ "$CONFLICTING_GROUP" != "$DEV_USER" ]; then
        groupmod --gid "$((WS_GID + 60000))" "$CONFLICTING_GROUP"
    fi
    groupmod --gid "$WS_GID" "$DEV_USER"
fi

# Align numeric UID.
if [ "$WS_UID" != "0" ] && [ "$WS_UID" != "$CURRENT_DEV_UID" ]; then
    CONFLICTING_USER="$(getent passwd "$WS_UID" | cut -d: -f1 || true)"
    if [ -n "$CONFLICTING_USER" ] && [ "$CONFLICTING_USER" != "$DEV_USER" ]; then
        usermod --uid "$((WS_UID + 60000))" "$CONFLICTING_USER"
    fi
    usermod --uid "$WS_UID" --gid "$WS_GID" "$DEV_USER"
fi

# Fix ownership of the developer home after UID shift.
chown -R "${WS_UID}:${WS_GID}" /home/developer 2>/dev/null || true

# Write the nss_wrapper map so the spoofed username is visible to all processes.
# CONTAINER_USER_NAME is set in devcontainer.json containerEnv from ${localEnv:USER}.
SPOOF_NAME="${CONTAINER_USER_NAME:-developer}"
mkdir -p "$MAP_DIR"
chmod 1777 "$MAP_DIR"
printf '%s:x:%s:%s::/home/developer:/bin/bash\n' "$SPOOF_NAME" "$WS_UID" "$WS_GID" > "$MAP_DIR/passwd"
printf '%s:x:%s:\n' "$SPOOF_NAME" "$WS_GID" > "$MAP_DIR/group"

# Mark the workspace safe for git (avoids dubious ownership warnings).
git config --global --add safe.directory "$WORKSPACE" 2>/dev/null || true
