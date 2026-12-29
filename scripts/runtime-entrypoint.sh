#!/usr/bin/env bash
# Copyright 2026 Alibaba Group Holding Ltd.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Install mounted wheels, then hand over to the container command.
#
# Two ways this script is used:
#
#   1. As the image ENTRYPOINT with the container command in "$@":
#      install the wheels, then `exec "$@"`.
#   2. As the command the orchestrator wants to run, i.e. the script is put in
#      the Cmd position and passes no further command: install the wheels,
#      then stay alive. The script is PID 1 in that case, so exiting would
#      stop the whole container -- block instead.
#
# The install step never blocks container startup: a failure is logged as a
# warning and the container command still runs.
#
# The install script is called without arguments on purpose -- "$@" is the
# command the container should run, while the package directory is decided by
# $RUNTIME_PKGS_DIR or its default.
#
# Optional user creation: when RUNTIME_UID is set (non-zero), the script
# creates that user/group in the container so execd can resolve the uid/gid
# of commands it is asked to run as that user. RUNTIME_GID defaults to
# RUNTIME_UID. A user that already exists (for example one shipped by the base
# image) is left untouched. The workspace directory (/workspace, overridable
# via RUNTIME_WORKSPACE_DIR) is chowned recursively to that user so it can
# write there. The container command is NOT switched to that
# user -- it keeps running as the container's original user (root).
#
# All output goes to stderr: the container's stdout is the data channel the
# sandbox server collects and must stay free of noise.

set -uo pipefail

INSTALL_PKGS_BIN="${INSTALL_PKGS_BIN:-/usr/local/bin/install-pkgs.sh}"

is_uint() {
	case "$1" in
	'' | *[!0-9]* | 0?*) return 1 ;;
	*) return 0 ;;
	esac
}

skip="$(printf '%s' "${RUNTIME_SKIP_INSTALL:-0}" | tr '[:upper:]' '[:lower:]')"
case "$skip" in
1 | true | yes | on)
	printf '[runtime-entrypoint] RUNTIME_SKIP_INSTALL set, skipping package installation\n' >&2
	;;
*)
	if ! "$INSTALL_PKGS_BIN"; then
		printf '[runtime-entrypoint] WARN: package installation failed, continuing anyway\n' >&2
	fi
	;;
esac

# --- optional user creation ------------------------------------------------

if [ -n "${RUNTIME_UID:-}" ]; then
	if ! is_uint "$RUNTIME_UID"; then
		printf '[runtime-entrypoint] ERROR: RUNTIME_UID must be a non-negative integer, got %q\n' "$RUNTIME_UID" >&2
		exit 1
	fi
	if [ -n "${RUNTIME_GID:-}" ]; then
		if ! is_uint "$RUNTIME_GID"; then
			printf '[runtime-entrypoint] ERROR: RUNTIME_GID must be a non-negative integer, got %q\n' "$RUNTIME_GID" >&2
			exit 1
		fi
		create_gid="$RUNTIME_GID"
	else
		create_gid="$RUNTIME_UID"
	fi
	create_uid="$RUNTIME_UID"

	if [ "$create_uid" -eq 0 ]; then
		printf '[runtime-entrypoint] RUNTIME_UID=0, skipping user creation\n' >&2
	else
		home_dir=/home/sandbox

		if ! getent group "$create_gid" >/dev/null; then
			groupadd -g "$create_gid" sandbox \
				|| printf '[runtime-entrypoint] WARN: groupadd -g %s sandbox failed\n' "$create_gid" >&2
		fi

		if [ -z "$(getent passwd "$create_uid")" ]; then
			if useradd -u "$create_uid" -g "$create_gid" -M -d "$home_dir" -s /bin/sh sandbox; then
				printf '[runtime-entrypoint] created user sandbox (uid=%s gid=%s)\n' "$create_uid" "$create_gid" >&2
			else
				printf '[runtime-entrypoint] WARN: useradd -u %s -g %s sandbox failed\n' "$create_uid" "$create_gid" >&2
			fi
		else
			printf '[runtime-entrypoint] uid=%s already exists in /etc/passwd, skipping useradd\n' "$create_uid" >&2
		fi

		if mkdir -p "$home_dir" 2>/dev/null; then
			chown "$create_uid:$create_gid" "$home_dir" 2>/dev/null \
				|| printf '[runtime-entrypoint] WARN: chown %s:%s %s failed\n' "$create_uid" "$create_gid" "$home_dir" >&2
		else
			printf '[runtime-entrypoint] WARN: cannot create home directory %s\n' "$home_dir" >&2
		fi

		# Hand /workspace to the sandbox user as well so commands run as that
		# user can write to it. Recursive on purpose: files placed into the
		# mount by the orchestrator or a previous run must be writable too.
		# Note: with a host bind mount this also changes the ownership of the
		# host-side files to uid/gid $create_uid:$create_gid.
		workspace_dir="${RUNTIME_WORKSPACE_DIR:-/workspace}"
		if [ -d "$workspace_dir" ]; then
			if chown -R "$create_uid:$create_gid" "$workspace_dir" 2>/dev/null; then
				printf '[runtime-entrypoint] chowned %s to %s:%s\n' "$workspace_dir" "$create_uid" "$create_gid" >&2
			else
				printf '[runtime-entrypoint] WARN: chown -R %s:%s %s failed\n' "$create_uid" "$create_gid" "$workspace_dir" >&2
			fi
		else
			printf '[runtime-entrypoint] WARN: workspace directory %s not found, skipping chown\n' "$workspace_dir" >&2
		fi
	fi
fi

if [ "$#" -gt 0 ]; then
	exec "$@"
fi

# No container command: the orchestrator put this script itself in the Cmd
# position, so it is PID 1. Exiting here would stop the whole container, so
# block instead -- the packages are installed either way.
printf '[runtime-entrypoint] no container command given, staying alive\n' >&2
exec tail -f /dev/null
