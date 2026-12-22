#!/bin/bash
#
# This file is part of VIRL 2
# Copyright (c) 2019-2026, Cisco Systems, Inc.
# All rights reserved.
#

# the sysadmin username in the source server for online migration
DEFAULT_USER="sysadmin"

ME=$(basename "$0")
LOCAL_ME=$0
# Source-side helper is installed root-owned in a root-only directory. The
# per-run upload remains in the sysadmin home until sudo installs it.
OTHER_ME=/root/.virl2-migrate/$ME
RSYNC_BIN=/usr/bin/rsync
DEF_FILE=/etc/default/virl2
source "$DEF_FILE"
: "${IS_CONNECTOR:=1}"
set -euo pipefail

# Version of this script in semver 2.0 format.
_VERSION="2.4.5"

# Supported versions of source and target hosts for upgrade
# The max versions are above last supported version
SOURCE_MIN=2.6.0
SOURCE_MAX=2.12.0
TARGET_MIN=2.8.0
TARGET_MAX=2.12.0

# Flag whether source and target have potential LXC nodes
SOURCE_LXC=false
TARGET_LXC=false

# The branch from which to grab the canonical, stable latest version of the script.
GITHUB_BRANCH="master"

# This is the link to the raw GitHub source for the script itself.
GITHUB_URL="https://raw.githubusercontent.com/CiscoDevNet/cml-community/$GITHUB_BRANCH/scripts/migration-tool/virl2-migrate-data.sh"

# Services which need stopping and restarting
CML_SERVICES=(virl2.target)
# Source directories; the array items are sometimes used unquoted
IMG_DIR="$BASE_DIR/images"
WIRELESS_BASE_IMAGES_DIR="$LIBVIRT_IMAGES/virl-base-images"
WIRELESS_NODE_IMAGES_DIR="$IMG_DIR"
WIRELESS_DIR="$BASE_DIR/wireless"
SRC_DIRS=("$IMG_DIR" "$WIRELESS_DIR")
if [[ "$IS_CONNECTOR" == 1 ]]; then
    # only controllers hold DB, image and node definitions
    SRC_DIRS+=("$CFG_DIR" "$LIBVIRT_IMAGES")
fi

KEY_FILE="migration_key"
CFG_FILE="migration_cfg"
SSH_PORT="1122"
# marker for check_disk_size to calculate required size from list of paths
DU="_calculate_"
# Migration here means upgrade from a supported release to a current one
DOING_MIGRATION=false
HOSTNAME=$(hostname --short)
IOL_RUNNER="iol-runner-*.tar.gz"
# Files that should not be packed up: failed metadata patches, sockets,
# IOL base image, and source-host migration diagnostic dump (would land
# in target's $CFG_DIR with stale source-host info; see prepare_export).
EXCLUDES=("--exclude="{"*."{rej,orig,sock},"netio*/[t0-9]*","$IOL_RUNNER","migration_info.txt"})
# Contains all persistent domains and networks under subdirectories that need not exist
LIBVIRT_XML="/etc/libvirt"
# UEFI variable stores and software TPM state live outside $LIBVIRT_IMAGES.
# These directories are optional: only hosts that have run UEFI/TPM nodes create them.
LIBVIRT_STATE_DIRS=(/var/lib/libvirt/qemu/nvram /var/lib/libvirt/swtpm)

# Compute a timestamp, avoiding colons so that it's easier to use in filenames.
TIMESTAMP=$(printf '%(%Y-%m-%d_%H-%M-%S_%Z)T')

# Progress indicator config for tar. The tar invocations below pass
# --checkpoint=2000; GNU tar fires a checkpoint every 2000 records of
# its 10240-byte default record size, i.e. ~20 MB per checkpoint, and
# exports $TAR_CHECKPOINT as the number of *records* processed so far
# (2000, 4000, ...), not the checkpoint ordinal. With $TOTAL in bytes
# (du -B1) bytes copied = 10240 * $TAR_CHECKPOINT, so the displayed
# percentage actually reaches 100.
tar_checkpoint_action=' printf "\e[1;34m%s of %s copied  %d/100%% complete  \e[0m\r" '
tar_checkpoint_action+='$(numfmt --to=iec-i $((10240*$TAR_CHECKPOINT)) ) '
tar_checkpoint_action+='$(numfmt --to=iec-i $TOTAL)\t'
tar_checkpoint_action+='$((100*10240*$TAR_CHECKPOINT/$TOTAL)) '

# Messages reprinted as a trailer at exit. Callers are expected to have
# already surfaced any captured command output inline so the trailer stays
# a concise recap.
SUMMARY_MESSAGES=()

# show_error / show_warn echo the message inline to stderr and append it
# to the exit trailer. Messages must be self-contained enough that the
# trailer alone is actionable; callers that have a lot of captured output
# (alembic, virsh, tar, rsync) should still printf it inline above the
# show_error call so the operator can see the underlying detail.
show_error() {
    local msg="$1"
    echo "*** ERROR: $msg" >&2
    SUMMARY_MESSAGES+=("ERROR: $msg")
    return $?
}

show_warn() {
    local msg="$1"
    echo "*** WARNING: $msg" >&2
    SUMMARY_MESSAGES+=("WARNING: $msg")
    return $?
}

print_summary() {
    local rc=$?
    # If the script is aborting non-zero with nothing recorded (e.g. an
    # uncaught 'set -e' failure), leave at least a generic hint so the
    # operator knows to look at the log.
    if ((${#SUMMARY_MESSAGES[@]} == 0)); then
        ((rc == 0)) && return 0
        SUMMARY_MESSAGES+=("ERROR: Migration aborted unexpectedly (exit $rc) with no specific error captured. Review the output above and the log at '/var/log/virl2/setup/virl2-migrate-data.log'.")
    fi
    {
        echo
        echo "========================================================================"
        if ((rc != 0)); then
            echo "Migration failed - please read before retrying"
        else
            echo "Migration finished with warnings"
        fi
        echo "========================================================================"
        local i
        for i in "${!SUMMARY_MESSAGES[@]}"; do
            echo
            printf '[%d/%d] %s\n' "$((i + 1))" "${#SUMMARY_MESSAGES[@]}" "${SUMMARY_MESSAGES[$i]}"
        done
        echo
        echo "========================================================================"
    } >&2
    return $?
}
trap print_summary EXIT

check_for_updates() {
    local rc=0 update_file gh_version

    update_file=$(mktemp /var/tmp/virl2-migrate-update.XXXXXX) || return 1
    # -fsS: -f makes HTTP 4xx/5xx fail; keep the target-local download out
    # of OTHER_ME, which is a protected source-host helper path.
    curl -fsS --output "$update_file" "$GITHUB_URL" || rc=$?
    if [[ $rc != 0 ]]; then
        echo "Failed to download GitHub source (curl exit $rc).  Not updating." >&2
        rm -f "$update_file"
        return 0
    fi

    gh_version=$(sed -n -e '/^_VERSION=/{s/.*="\([^"]*\)"/\1/p;q}' "$update_file")
    if [[ -z "$gh_version" ]]; then
        echo "Unable to find version from GitHub source.  Not updating." >&2
        rm -f "$update_file"
        return 1
    fi

    if dpkg --compare-versions "$gh_version" le "$_VERSION"; then
        echo "GitHub source version is not newer than the current version.  Not updating."
        rm -f "$update_file"
        return 0
    fi

    if ! cp -b -S ".$_VERSION" "$update_file" "$LOCAL_ME" || ! chmod +x "$LOCAL_ME"; then
        rm -f "$update_file"
        return 1
    fi
    rm -f "$update_file"

    echo "Successfully updated to $gh_version.  Please re-run $LOCAL_ME."

    return 0
}

grepok() {
    # Exit 0 even if 0 lines are output
    grep "$@" || true
    return $?
}

ask_confirm() {
    local prompt=$1 action=$2
    if ! $NO_CONFIRM; then
        read -r -p "$prompt [y/N] " confirm
        echo
        if [[ "$confirm" != y* ]]; then
            echo "Terminating $action."
            exit 0
        fi
    fi
    return 0
}

cleanup_local() {
    if [[ -n "$WORKING_DIR" && -d "$WORKING_DIR" ]]; then
        rm -rf "$WORKING_DIR" || true
    fi
    return 0
}

# The *_rc arg is used for explicit invocation from guarded failure paths;
# when the function runs as an ERR trap handler, no arg is passed and we
# fall back to $? (the failing command's exit code). Each handler disarms
# its own SIGINT/ERR trap so a failure inside the handler (bash does not
# recurse into a currently-running ERR trap) cannot truncate the cleanup.
_do_cleanup_backup() {
    local rc=${1:-$?}
    trap - SIGINT ERR
    echo
    echo "Cleaning up..."
    echo

    restart_cml_services || true
    cleanup_local

    if [[ $rc != 0 ]]; then
        rm -f "$BACKUP_FILE"
    fi
    return 0
}

# Owner-only: archive holds controller.db; tar keeps an existing file's mode
create_private_backup_file() {
    (umask 077 && : >"$BACKUP_FILE") && chmod 0600 "$BACKUP_FILE"
    return $?
}

cleanup_backup() {
    local rc=${1:-$?}
    _do_cleanup_backup "$rc"
    return "$rc"
}

_do_cleanup_failed_restore() {
    trap - SIGINT ERR
    echo
    echo "Cleaning up..."
    echo

    restart_cml_services || true
    cleanup_local

    return 0
}

cleanup_failed_restore() {
    local rc=${1:-$?}
    _do_cleanup_failed_restore
    return "$rc"
}

acquire_remote_lock() {
    local host=$1 run_id=$2
    shift 2
    local ssh_opts=("$@")
    local output rc=0

    output=$(ssh "${ssh_opts[@]}" "$host" \
        "if mkdir ~/.virl2-migrate.lock 2>/dev/null; then \
            printf '%s\\n' '$run_id' >~/.virl2-migrate.lock/run_id || { rmdir ~/.virl2-migrate.lock; exit 2; }; \
        else \
            printf 'LOCKED:'; cat ~/.virl2-migrate.lock/run_id 2>/dev/null || printf 'unknown'; exit 1; \
        fi") || rc=$?
    if [[ $rc == 0 ]]; then
        return 0
    fi
    if [[ $rc == 1 && "$output" == LOCKED:* ]]; then
        show_error "Source host '$host' is already being migrated (lock holder: ${output#LOCKED:}). Wait for that run to finish or remove its stale ~/.virl2-migrate.lock after confirming it is no longer active."
    else
        show_error "Failed to acquire the migration lock on source host '$host' (ssh exit $rc)."
    fi
    return "$rc"
}

cleanup_remote_from_host() {
    local host=$1 cfg_dir=$2 run_id=$3
    shift 3
    local ssh_opts=("$@")
    local rc=0
    # cfg_dir and WORKING_DIR are pinned into the generated sudoers command.
    # The root-owned helper performs every privileged cleanup operation; this
    # login shell only removes state owned by sysadmin.
    ssh "${ssh_opts[@]}" "$host" \
        "sudo -n $OTHER_ME --start || true; \
        sudo -n $OTHER_ME --cleanup=$WORKING_DIR,$cfg_dir || true; \
        sed -i '/^# BEGIN virl2-migrate $run_id\$/,/^# END virl2-migrate $run_id\$/d' ~/.ssh/authorized_keys || true; \
        if [ -r ~/.virl2-migrate.lock/run_id ] && [ \"\$(cat ~/.virl2-migrate.lock/run_id)\" = \"$run_id\" ]; then rm -f ~/.virl2-migrate.lock/run_id && rmdir ~/.virl2-migrate.lock; fi" || rc=$?
    if [[ $rc != 0 ]]; then
        show_warn "Cleanup of source host '$host' over ssh did not complete cleanly (exit $rc).
The source host may still contain '$WORKING_DIR', '$OTHER_ME', a sudoers
drop-in at '/etc/sudoers.d/cml-migrate', and a stale migration block
between '# BEGIN virl2-migrate $run_id' and '# END virl2-migrate $run_id'
in '~$sysadmin_user/.ssh/authorized_keys'. Review the source host and
remove these manually if needed."
    fi
    return 0
}

# Reads $host, $remote_cfg_dir, $run_id, $ssh_opts (dynamic scope from sync_from_host).
_do_cleanup_failed_from_host() {
    trap - SIGINT ERR
    echo
    echo "Cleaning up on remote host..."
    echo

    cleanup_remote_from_host "$host" "$remote_cfg_dir" "$run_id" "${ssh_opts[@]}"
    restart_cml_services || true
    cleanup_local

    return 0
}

cleanup_failed_from_host() {
    local rc=${1:-$?}
    _do_cleanup_failed_from_host
    return "$rc"
}

set_virl_version() {
    local product_file=${1:-/PRODUCT}
    local version
    version=$(jq -r ".PRODUCT_VERSION" <"$product_file" | sed -e 's/-.*//')

    if [[ $# == 1 ]]; then
        echo "$version"
    else
        VIRL_VERSION=$version
    fi
    return 0
}

copy_xml() {
    find "$origin" -maxdepth 1 -name '*.xml' -print0 | xargs -0 -r cp -t "$target"
    return $?
}

list_persistent_libvirt_dirs() {
    local dir
    for dir in "${LIBVIRT_STATE_DIRS[@]}"; do
        if [[ -d "$dir" ]]; then
            printf '%s\n' "$dir"
        fi
    done
    return 0
}

add_persistent_libvirt_dirs() {
    local dir
    while read -r dir; do
        SRC_DIRS+=("$dir")
    done < <(list_persistent_libvirt_dirs)
    return 0
}

ensure_wireless_dir() {
    if ! mkdir -p "$WIRELESS_DIR"; then
        show_error "Unable to create wireless socket directory '$WIRELESS_DIR'."
        return 1
    fi
    if ! chown virl2:virl2 "$WIRELESS_DIR"; then
        show_error "Unable to set ownership of wireless socket directory '$WIRELESS_DIR' to virl2:virl2."
        return 1
    fi
    return 0
}

valid_migration_working_dir() {
    local dir="$1"
    [[ "$dir" =~ ^/var/tmp/migration\.[A-Za-z0-9]{5,}$ ]]
    return $?
}

safe_migration_working_dir() {
    local dir="$1"
    valid_migration_working_dir "$dir" && [[ -d "$dir" && ! -L "$dir" ]] &&
        [[ $(stat -c '%u' "$dir") == 0 ]]
    return $?
}

create_migration_working_dir() {
    local dir="$1"
    valid_migration_working_dir "$dir" || return 2
    mkdir -m 0700 "$dir" || return $?
    safe_migration_working_dir "$dir"
    return $?
}

prepare_export() {
    {
        printf "# CML2 migration on %s.\n" "$(date)"
        printf "\n## hostname \n"
        hostname
        printf "\n## ip link show \n"
        ip link show
        printf "\n## nmcli \n"
        if nmcli; then
            printf "\n## nmcli con show \n"
            nmcli con show
            printf "\n## nmcli con show bridge0 \n"
            nmcli con show bridge0
        else
            echo "NetworkManager is not available"
        fi
    } >"$CFG_DIR"/migration_info.txt

    mkdir -p "$WORKING_DIR"/{kvm,net}
    local target="$WORKING_DIR/kvm" origin="$LIBVIRT_XML/qemu"
    if [[ -d "$origin" ]]; then
        copy_xml
    fi

    origin="$LIBVIRT_XML/lxc"
    if "$SOURCE_LXC" && [[ -d "$origin" ]]; then
        target="$WORKING_DIR/lxc"
        mkdir -p "$target"
        copy_xml
    fi

    origin="$LIBVIRT_XML/qemu/networks"
    if [[ -d "$origin" ]]; then
        target="$WORKING_DIR/net"
        copy_xml
    fi

    cp "$DEF_FILE" "$WORKING_DIR/$CFG_FILE"
    return $?
}

remote_cleanup() {
    local cleanup_working_dir=$1 cleanup_cfg_dir=$2

    valid_migration_working_dir "$cleanup_working_dir" || return 2
    [[ "$cleanup_cfg_dir" =~ ^/[A-Za-z0-9./_-]+$ ]] || return 2
    rm -f "$cleanup_cfg_dir/migration_info.txt"
    rm -rf "$cleanup_working_dir" /etc/sudoers.d/cml-migrate "$OTHER_ME"
}

remote_disk_usage() {
    local disk_working_dir=$1 state_dir
    local -a source_dirs=("${SRC_DIRS[@]}" "$disk_working_dir")

    safe_migration_working_dir "$disk_working_dir" || return 2
    while read -r state_dir; do
        [[ -n "$state_dir" ]] && source_dirs+=("$state_dir")
    done < <(list_persistent_libvirt_dirs)
    df -B1 --output=target,used "${source_dirs[@]}" 2>/dev/null |
        awk 'NR > 1 && !seen[$1]++ {sum += $2} END {print sum + 0}'
}

is_allowed_rsync_source() {
    local path=$1 allowed state_dir
    local -a allowed_paths=("${SRC_DIRS[@]}")

    [[ -n "$path" && "$path" != / ]] || return 1
    path=${path%/}
    safe_migration_working_dir "$path" && return 0
    while read -r state_dir; do
        [[ -n "$state_dir" ]] && allowed_paths+=("$state_dir")
    done < <(list_persistent_libvirt_dirs)
    for allowed in "${allowed_paths[@]}"; do
        [[ "$path" == "$allowed" ]] && return 0
    done
    return 1
}

is_allowed_rsync_server_options() {
    local raw="$1"
    local options=${raw#-} option_prefix

    # Rsync puts version-dependent protocol capabilities after `e`; they are
    # not command options. Validate only the pre-capability option letters.
    [[ "$raw" == -* && "$options" == *e* ]] || return 1
    option_prefix=${options%%e*}
    [[ "$option_prefix" =~ ^[vlogDtpAXrcR]+$ ]]
    return $?
}

remote_rsync_server() {
    local arg options
    local -a args=("$@")

    [[ ${#args[@]} -ge 5 && "${args[0]}" == "--server" && "${args[1]}" == "--sender" && "${args[3]}" == . ]] || return 2
    options=${args[2]}
    is_allowed_rsync_server_options "$options" || return 2
    shift 4
    for arg in "$@"; do
        is_allowed_rsync_source "$arg" || return 2
    done
    exec "$RSYNC_BIN" --server --sender "$options" . "$@"
}

perform_restore() {
    reconfigure_host || return $?
    import_libvirt_resources || return $?
    if $DOING_MIGRATION; then
        migrate_host || return $?
    fi
    if dpkg --compare-versions "$VIRL_VERSION" ge 2.9.1 && systemctl is-enabled virl2-core-driver &>/dev/null; then
        /usr/local/bin/virl2-core-driver.sh upgrade || return $?
    fi
    /usr/local/bin/virl2-lowlevel-driver.sh upgrade
    return $?
}

migrate_host() {
    # DB migration only on the controller
    if [[ "$IS_CONNECTOR" != 1 ]]; then
        return 0
    fi
    echo "Performing DB migration..."
    local rc=0
    local output
    output=$( (
        chown -R www-data:www-data "$CFG_DIR"
        find "$BASE_DIR"/images -xdev -type f \( -name "*.img" -or -name "nodedisk*" \) -print0 |
            xargs -0 chown libvirt-qemu:kvm 2>/dev/null
        # env vars should match expected variables in postinst alembic upgrade
        cd "$BASE_DIR"/db_migrations &&
            env CFG_DIR="$CFG_DIR" BASE_DIR="$BASE_DIR" VIRL2_DIR="$BASE_DIR" HOME="$BASE_DIR" \
                COMPUTE_ID="$COMPUTE_ID" MIGRATION=1 HOSTNAME="$HOSTNAME" \
                "$BASE_DIR"/.local/bin/alembic upgrade head
    ) 2>&1) || rc=$?
    if [[ $rc != 0 ]]; then
        echo "Failed to execute data upgrade scripts:"
        printf '%s\n\n' "$output"
        show_error "Database migration (alembic upgrade head) failed on this controller.
The full alembic output is printed above. If the error includes
'database disk image is malformed', the on-disk SQLite database is
inconsistent; try restoring the backup this script created on the
target host, or re-run the migration, and contact CML support if the
issue persists."
        return $rc
    fi
    echo "Migration completed SUCCESSFULLY."
    return $?
}

reconfigure_host() {
    local cfg_file="$WORKING_DIR"/"$CFG_FILE"
    local helper="/usr/local/bin/virl2-issue-helper.sh"
    local compute_id
    if [[ ! -r "$cfg_file" ]]; then
        show_error "Required migration configuration '$cfg_file' is missing or unreadable; cannot apply the source COMPUTE_ID."
        return 1
    fi
    compute_id=$(sed -n -E \
        's/^COMPUTE_ID="?([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})"?$/\1/p' \
        "$cfg_file")
    if [[ ! "$compute_id" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
        show_error "Required migration configuration '$cfg_file' does not contain a usable COMPUTE_ID; restore aborted."
        return 1
    fi
    local compute_id_count
    compute_id_count=$(grep -c '^COMPUTE_ID=' "$DEF_FILE" || true)
    if [[ "$compute_id_count" != 1 ]]; then
        show_error "Target defaults '$DEF_FILE' must contain exactly one COMPUTE_ID assignment; restore aborted."
        return 1
    fi
    if ! sed -i -e 's/^\(COMPUTE_ID=\).*/\1"'"$compute_id"'"/' "$DEF_FILE"; then
        show_error "Failed to apply source COMPUTE_ID to '$DEF_FILE'; restore aborted."
        return 1
    fi
    COMPUTE_ID=$compute_id
    if [[ -x "$helper" ]] && ! "$helper"; then
        show_error "Failed to refresh host configuration after applying source COMPUTE_ID."
        return 1
    fi
    echo "Host compute ID has been set to $compute_id"
    return 0
}

import_libvirt_resources() {
    local rc=0
    local resource
    for resource in domain network; do
        local output
        output=$(define_${resource}s 2>&1) || rc=$?
        if [[ $rc != 0 ]]; then
            echo "Libvirt $resource import completed with errors:"
            printf '%s\n\n' "$output"
            show_error "Libvirt $resource import failed during migration.
Full output is printed above. After fixing the underlying cause
(e.g. libvirt not running, duplicate domain/network definitions,
missing storage) re-run the migration."
            return $rc
        fi
    done
    echo "Restore completed SUCCESSFULLY."
    return $?
}

list_resources() {
    local resource=$1
    local resource_dir="$WORKING_DIR/$resource"
    if [[ -d "$resource_dir" ]]; then
        find "$resource_dir" -name '*.xml'
    fi
    return 0
}

define_domains() {
    local resource_xml
    while read -r resource_xml <&3; do
        virsh define "$resource_xml" || return $?
    done 3< <(list_resources kvm)

    if ! "$SOURCE_LXC"; then
        return 0
    fi

    if ! "$TARGET_LXC"; then
        # All LXC nodes are IOL, hence prepare them for conversion to Docker
        local node_id
        local -a node_dirs
        while read -r resource_xml <&3; do
            node_id="$(basename "$resource_xml" .xml)"
            node_dirs=("$BASE_DIR/images/"*"/$node_id/")
            if [[ -d "${node_dirs[0]}" ]]; then
                mv "$resource_xml" "${node_dirs[0]}/domain.xml"
            else
                show_warn "No image directory found for LXC node '$node_id' under '$BASE_DIR/images'; the node will not be re-registered after migration. Archive '$resource_xml' now if you need to inspect it - the migration working directory is removed on exit."
            fi
        done 3< <(list_resources lxc)
        return 0
    fi
    while read -r resource_xml <&3; do
        virsh -c lxc:/// define "$resource_xml" || return $?
    done 3< <(list_resources lxc)
    return $?
}

undefine_network_if_exists() {
    local network="$1"
    local state
    state=$(virsh net-info "$network" 2>/dev/null) || return 0
    if grep -q 'Active:.*yes' <<<"$state"; then
        virsh net-destroy "$network"
    fi
    virsh net-undefine "$network"
    return $?
}

define_networks() {
    local resource_xml
    while read -r resource_xml <&3; do
        local network
        network=$(basename "$resource_xml" .xml)
        if [[ "$network" == default ]] && ! grep -q 'cml:cml' "$resource_xml"; then
            # Maybe we should skip all networks which are not marked by CML
            echo "Skipping import of default network as it is not adjusted for cml"
            continue
        fi
        undefine_network_if_exists "$network"
        virsh net-define "$resource_xml"
        if [[ "$network" != ums-* ]]; then
            virsh net-start "$network"
        fi
    done 3< <(list_resources net)
    return $?
}

prepare_local() {
    stop_cml_services || return $?
    if [[ " ${SRC_DIRS[*]} " == *" /var/lib/docker/volumes "* ]]; then
        find /var/lib/docker/volumes -xdev -mindepth 1 -delete || {
            show_error "Failed to remove pre-existing Docker volumes on this host. The migration cannot safely proceed until the volume data is cleared."
            return 1
        }
    fi
    local rc=0
    delete_libvirt_domains || rc=$?
    delete_libvirt_networks || rc=$?
    if [[ $rc != 0 ]]; then
        show_error "Failed to remove pre-existing node and network resources on this host.
Review the virsh output above. The migration cannot safely proceed until
the existing libvirt domains/networks can be undefined."
        return $rc
    fi

    # Remove stale SQLite WAL/SHM so they are not replayed onto the
    # freshly synced controller.db ("database disk image is malformed").
    if [[ "$IS_CONNECTOR" == 1 ]]; then
        rm -f "$CFG_DIR"/controller.db-wal "$CFG_DIR"/controller.db-shm
    fi
    return 0
}

delete_libvirt_domains() {
    local rc=0
    virsh list --all --name | grepok -v '^ *$' | xargs -rn1 virsh undefine --nvram --tpm >/dev/null || rc=$?
    if "$TARGET_LXC"; then
        virsh -c lxc:/// list --all --name | grepok -v '^ *$' | xargs -rn1 virsh -c lxc:/// undefine >/dev/null || rc=$?
    fi
    return "$rc"
}

delete_libvirt_networks() {
    virsh net-list --all --name | grepok "^ums" | xargs -rn1 virsh net-undefine >/dev/null
    return $?
}

check_disk_space() {
    local target=$1
    local total_needed=$2
    if [[ "$total_needed" == "$DU" ]]; then
        shift 2
        total_needed=$(du -B1 -sc "$@" | sed -n -E -e 's|\s+total||p')
    fi

    local total_available mount_point
    read -r total_available mount_point < <(df -B1 --output=avail,target "$target" | grep '^[0-9]')

    if [[ "$total_needed" -gt "$total_available" ]]; then
        show_error "Insufficient disk space available in $mount_point for $target; $total_needed bytes required but only $total_available bytes available."
        return 1
    fi

    return 0
}

check_no_vms_running() {
    # Daemon-independent: scan node processes via pgrep -f (KVM, LXC, docker).
    local -i total=0
    local -a pids
    local pat
    for pat in '/qemu-system-' '/libvirt_lxc' 'containerd-shim.*-namespace moby'; do
        mapfile -t pids < <(pgrep -f "$pat" 2>/dev/null || true)
        total+=${#pids[@]}
    done
    if ((total == 0)); then
        return 0
    fi
    show_error "Some labs are still running ($total node(s)); stop all labs and re-run."
    return 1
}

stop_cml_services() {
    check_no_vms_running || return $?
    local rc=0
    systemctl stop "${CML_SERVICES[@]}" || rc=$?
    if [[ $rc != 0 ]]; then
        show_error "Failed to stop CML services (systemctl exit $rc). Review the systemctl output above for the specific failing unit."
    fi
    return $rc
}

restart_cml_services() {
    echo "Restarting CML services..."
    systemctl --no-block start "${CML_SERVICES[@]}"
    return $?
}

image_node_definition() {
    local image_id=$1 image_yaml

    # Image IDs originate in libvirt XML. Restrict them before constructing a
    # base-image path; CML image-definition IDs use this character set.
    if [[ ! "$image_id" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
        return 0
    fi
    image_yaml="$WIRELESS_BASE_IMAGES_DIR/$image_id/$image_id.yaml"
    if [[ ! -r "$image_yaml" ]]; then
        return 0
    fi
    sed -n -e '/^[[:space:]]*node_definition_id:/{s/^[^:]*:[[:space:]]*//;s/[[:space:]#].*$//;p;q}' \
        "$image_yaml" | tr -d "\"'"
}

is_incompatible_wireless_node_definition() {
    local node_definition="$1"
    case "$node_definition" in
        vap | wireless-ap | wireless-client) return 0 ;;
        *) return 1 ;;
    esac
}

wireless_incompatible_base_images() {
    local image_dir image_id node_definition

    [[ -d "$WIRELESS_BASE_IMAGES_DIR" ]] || return 0
    while IFS= read -r -d '' image_dir; do
        image_id=$(basename "$image_dir")
        node_definition=$(image_node_definition "$image_id")
        if is_incompatible_wireless_node_definition "$node_definition"; then
            printf '%s\n' "$image_dir"
        fi
    done < <(find "$WIRELESS_BASE_IMAGES_DIR" -xdev -mindepth 1 -maxdepth 1 -type d -print0)
}

wireless_incompatible_node_data() {
    local domain_xml image_id node_definition

    [[ -d "$WIRELESS_NODE_IMAGES_DIR" ]] || return 0
    while IFS= read -r -d '' domain_xml; do
        # Libvirt-generated KVM domain.xml writes cml:image-definition on one
        # line; use its image ID to load the definition YAML.
        image_id=$(sed -n -e '/cml:image-definition/{s|</.*||;s|.*>||;p;q}' "$domain_xml")
        node_definition=$(image_node_definition "$image_id")
        if is_incompatible_wireless_node_definition "$node_definition"; then
            printf '%s\n' "$(dirname "$domain_xml")"
        fi
    done < <(find "$WIRELESS_NODE_IMAGES_DIR" -xdev -mindepth 3 -maxdepth 3 -type f -name domain.xml -print0)
}

# Old wireless content exists only on the 2.10 line; 2.11+ cannot have it.
wireless_preflight_applies() {
    [[ -n "${VIRL_VERSION:-}" ]] || return 1
    dpkg --compare-versions "$VIRL_VERSION" ge 2.10.0 &&
        dpkg --compare-versions "$VIRL_VERSION" lt 2.11.0
}

wireless_preflight() {
    local base_images node_data
    wireless_preflight_applies || return 0

    base_images=$(wireless_incompatible_base_images)
    if [[ -n "$base_images" ]]; then
        show_warn "This host has leftover incompatible wireless AP, VAP, or wireless-client base images. They do not block the migration:
$base_images"
    fi

    node_data=$(wireless_incompatible_node_data)
    if [[ -n "$node_data" ]]; then
        show_warn "This host has deployed incompatible wireless AP, VAP, or wireless-client nodes. They do not block the migration:
$node_data

Wipe these nodes using the CML UI or API if they are no longer needed."
    fi
    return 0
}

docker_storage_driver() {
    docker info 2>/dev/null | sed -n 's/Storage Driver: //p' | head -n1 | xargs
    return $?
}

docker_root_dir() {
    docker info --format '{{.DockerRootDir}}' 2>/dev/null | xargs
    return $?
}

# Keep in sync with builder build/pkg/setup.sh docker_pin_overlay2.
docker_pin_overlay2() {
    local docker_daemon=${1:-/etc/docker/daemon.json} tmp

    echo "Setting Docker storage driver to overlay2..."
    if ! mkdir -p "$(dirname "$docker_daemon")"; then
        show_error "Could not create Docker configuration directory for '$docker_daemon'.

Check filesystem permissions and available disk space, then re-run the migration."
        return 1
    fi
    if ! tmp=$(mktemp "${docker_daemon}.XXXXXX"); then
        show_error "Could not create a temporary Docker configuration beside '$docker_daemon'.

Check filesystem permissions and available disk space, then re-run the migration."
        return 1
    fi
    if [[ -f "$docker_daemon" ]]; then
        if ! jq -e '
            .["storage-driver"] = "overlay2"
            | if (.features | type) == "object" then
                .features |= del(."containerd-snapshotter")
                | if .features == {} then del(.features) else . end
              else . end
        ' "$docker_daemon" >"$tmp"; then
            rm -f "$tmp"
            show_error "Could not update Docker daemon configuration at '$docker_daemon'.

The file must be a valid JSON object. Fix '$docker_daemon' and re-run the migration."
            return 1
        fi
    elif ! jq -n '{"storage-driver":"overlay2"}' >"$tmp"; then
        rm -f "$tmp"
        show_error "Could not create Docker daemon configuration at '$docker_daemon'."
        return 1
    fi
    if [[ -f "$docker_daemon" ]] && cmp -s "$tmp" "$docker_daemon"; then
        rm -f "$tmp"
        return 0
    fi
    if ! mv "$tmp" "$docker_daemon"; then
        rm -f "$tmp"
        show_error "Could not replace Docker daemon configuration at '$docker_daemon'.

Check filesystem permissions and available disk space, then re-run the migration."
        return 1
    fi
    return 0
}

docker_verify_overlay2() {
    local driver attempt

    for attempt in 1 2 3 4 5; do
        if docker info >/dev/null 2>&1; then
            break
        fi
        if [[ "$attempt" == 5 ]]; then
            show_error "Docker did not become reachable after applying overlay2.

Investigate with 'systemctl status docker.service' and 'docker info'."
            return 1
        fi
        sleep 1
    done
    driver=$(docker_storage_driver)
    if [[ "$driver" != overlay2 ]]; then
        show_error "Docker storage driver is '${driver:-unknown}' after applying overlay2; expected overlay2.

Investigate with 'docker info' and /etc/docker/daemon.json."
        return 1
    fi
    return 0
}

docker_verify_data_root() {
    local docker_root expected_root

    docker_root=$(docker_root_dir)
    expected_root=$(realpath -m /var/lib/docker)
    if [[ -z "$docker_root" || $(realpath -m "$docker_root") != "$expected_root" ]]; then
        show_error "Docker data root is '${docker_root:-unknown}' after applying overlay2; expected '$expected_root'.

Migration copies the Docker graph to '$expected_root'. Remove or change Docker's data-root setting before retrying."
        return 1
    fi
    return 0
}

docker_target_preflight() {
    local docker_daemon=${1:-/etc/docker/daemon.json}

    if [[ " ${SRC_DIRS[*]} " != *" /var/lib/docker/overlay2 "* ]]; then
        return 0
    fi
    if [[ -f "$docker_daemon" ]] && ! jq -e 'type == "object"' "$docker_daemon" >/dev/null; then
        show_error "Could not validate Docker daemon configuration at '$docker_daemon'.

The file must be a valid JSON object. Fix '$docker_daemon' and re-run the migration."
        return 1
    fi
    if ! docker info >/dev/null 2>&1; then
        show_error "Docker is not reachable during target migration preflight.

Start Docker and verify 'docker info' succeeds before migrating."
        return 1
    fi
    docker_verify_data_root
}

docker_normalize_overlay2() {
    local docker_daemon=${1:-/etc/docker/daemon.json}

    docker_pin_overlay2 "$docker_daemon" || return $?
    echo "Restarting Docker to apply overlay2..."
    if ! systemctl restart docker.service; then
        show_error "Failed to restart docker.service to apply overlay2.

Investigate with 'systemctl status docker.service' and retry the migration."
        return 1
    fi
    docker_verify_overlay2 || return $?
    docker_verify_data_root
}

docker_overlay2_preflight() {
    local driver image_ids container_ids

    if dpkg --compare-versions "$VIRL_VERSION" lt 2.9.0; then
        return 0
    fi
    if ! command -v docker >/dev/null 2>&1; then
        show_error "Docker is not installed or is not available in PATH.

Install Docker and verify 'docker info' succeeds before migrating."
        return 1
    fi
    if ! docker info >/dev/null 2>&1; then
        show_error "Docker is installed but the daemon is not reachable.

Start Docker and verify 'docker info' succeeds before migrating."
        return 1
    fi

    driver=$(docker_storage_driver)
    if [[ -z "$driver" ]]; then
        show_error "Could not determine Docker storage driver during migration preflight.

Verify Docker is healthy ('docker info' reports Storage Driver) before migrating."
        return 1
    fi
    if [[ "$driver" == overlay2 ]]; then
        return 0
    fi

    if ! image_ids=$(docker images -aq 2>/dev/null); then
        show_error "Could not list Docker images during migration preflight.

Verify Docker is healthy ('docker images -aq') before migrating."
        return 1
    fi
    if ! container_ids=$(docker ps -aq 2>/dev/null); then
        show_error "Could not list Docker containers during migration preflight.

Verify Docker is healthy ('docker ps -aq') before migrating."
        return 1
    fi
    if [[ -n "$image_ids" ]]; then
        show_warn "This host has leftover Docker images using storage driver '$driver'. They will not be transferred (migration copies the overlay2 graph only) and do not block the migration:
$image_ids"
    fi
    if [[ -z "$container_ids" ]]; then
        return 0
    fi

    show_error "This host uses the Docker '$driver' storage driver with local containers:
$container_ids

Migration only transfers the overlay2 Docker graph. Remove the affected Docker nodes, then retry."
    return 1
}

# compatibility checks
# also adjusts DOING_MIGRATION, CML_SERVICES and SRC_DIRS, it needs to be called
# before those variables are used (e.g. prepare_local, check_disk_size)
check_cml_versions() {
    # import and restore
    local source_version=${1:-}
    local target_version=$VIRL_VERSION
    if [[ $# -eq 0 ]]; then
        # export, backup, stop, start
        source_version=$VIRL_VERSION
        if dpkg --compare-versions "$VIRL_VERSION" lt "$TARGET_MIN"; then
            target_version=$TARGET_MIN
        fi
    fi

    if dpkg --compare-versions "$target_version" lt $TARGET_MIN; then
        show_error "This tool no longer supports CML version '$target_version'. Please use the version of this tool matching your target host release."
        return 1
    elif dpkg --compare-versions "$target_version" ge $TARGET_MAX; then
        # We don't know how to migrate onto future releases
        show_error "This tool does not support CML version '$target_version'. Please use the version of this tool matching your target host release."
        return 1
    fi

    if [[ -z "$source_version" ]]; then
        return 0
    fi
    if dpkg --compare-versions "$source_version" lt $SOURCE_MIN; then
        show_error "This tool can no longer migrate CML version '$source_version'."
        return 1
    fi
    if dpkg --compare-versions "$source_version" ge $SOURCE_MAX; then
        show_error "This tool does not support migration from CML version '$source_version' to '$target_version'. Please use the version of this tool matching your target host release."
        return 1
    fi
    if dpkg --compare-versions "${source_version%%[+-]*}" gt "${target_version%%[+-]*}"; then
        show_error "The source host CML version is newer than this host's. Cannot downgrade from '$source_version' to '$target_version'."
        return 1
    fi

    if dpkg --compare-versions "$source_version" lt "$target_version"; then
        DOING_MIGRATION=true
    fi
    if dpkg --compare-versions "$source_version" ge 2.9.0; then
        CML_SERVICES+=(docker{,.socket})
        SRC_DIRS+=(/var/lib/docker/{containers,image,overlay2,volumes})
    fi
    if dpkg --compare-versions "$source_version" lt 2.10.0; then
        SOURCE_LXC=true
    fi
    if dpkg --compare-versions "$target_version" lt 2.10.0; then
        TARGET_LXC=true
    fi

    return 0
}

check_cml_is_connector() {
    local expected="$1"
    if [[ $IS_CONNECTOR == "$expected" ]]; then
        return 0
    fi
    show_error "Only one of this host and the original host is a controller. You must only migrate a controller to a controller, and each compute host to a different compute host."
    return 1
}

resolve_host() {
    # Echo the first A/AAAA address for $1, or empty if unresolvable.
    # Prefers A for backward compatibility; falls back to AAAA so v6-only
    # source hosts work. Uses explicit if/fi rather than `cond && cmd`
    # at the top level so a false LHS does not bubble out as the
    # function's return value under set -euo pipefail.
    local name=$1 addr=""
    if command -v getent >/dev/null 2>&1; then
        addr=$(getent ahostsv4 "$name" 2>/dev/null | awk '{print $1; exit}')
        if [[ -z "$addr" ]]; then
            addr=$(getent ahostsv6 "$name" 2>/dev/null | awk '{print $1; exit}')
        fi
    fi
    if [[ -z "$addr" ]] && command -v host >/dev/null 2>&1; then
        addr=$(host -t A "$name" 2>/dev/null | awk '/has address/ {print $4; exit}')
        if [[ -z "$addr" ]]; then
            addr=$(host -t AAAA "$name" 2>/dev/null | awk '/has IPv6 address/ {print $5; exit}')
        fi
    fi
    if [[ -n "$addr" ]]; then
        printf '%s\n' "$addr"
    fi
    return 0
}

# ip route get takes no %zone suffix on the address; pass the zone as dev instead
route_get() {
    local destination=$1
    if [[ "$destination" == *%* ]]; then
        ip route get "${destination%%\%*}" dev "${destination#*%}"
    else
        ip route get "$destination"
    fi
    return $?
}

is_local_addr() {
    local host_ip=$1
    local -a pipe_status

    # Normalize both the requested address and addresses reported by ip(8).
    # Text comparisons are insufficient for IPv6 because equivalent addresses
    # may differ in case or use compressed versus expanded notation.
    if ! command -v python3 >/dev/null 2>&1; then
        return 2
    fi
    ip -o addr show | python3 -c '
import ipaddress
import sys


def parse_address(value):
    return ipaddress.ip_address(value.split("/", 1)[0].split("%", 1)[0])


try:
    requested = parse_address(sys.argv[1])
except ValueError:
    sys.exit(2)

found = False
for line in sys.stdin:
    fields = line.split()
    if len(fields) < 4 or fields[2] not in ("inet", "inet6"):
        continue
    try:
        if parse_address(fields[3]) == requested:
            found = True
    except ValueError:
        continue

sys.exit(0 if found else 1)
' "$host_ip"
    pipe_status=("${PIPESTATUS[@]}")
    if [[ ${pipe_status[0]} -ne 0 ]]; then
        return 2
    fi
    if [[ ${pipe_status[1]} -ne 1 ]]; then
        return "${pipe_status[1]}"
    fi
    # Not on an interface: loopback aliases (127.0.1.1 for the hostname) are still local
    [[ "$(route_get "$host_ip" 2>/dev/null | head -n 1)" == local\ * ]]
}

sync_from_host() {
    local rc=0 host="$1"
    local host_ip="$host"
    local key key_options is_connector target_ip virl_version
    # Declare early so cleanup_failed_from_host trap never hits unbound vars (set -u).
    local remote_cfg_dir="" run_id="" sudoers_stanza="" remote_stage=""
    local -a ssh_opts rsync_opts
    # used in scp/rsync commands to support ipv6
    local scp_rsync_host="$host"

    # Early cleanup: only local state exists at this point. Upgraded to
    # cleanup_failed_from_host below, once the remote has migration state.
    trap 'rc=$?; cleanup_local; exit $rc' SIGINT ERR

    # Classify the source argument: IPv6 literal (with optional zone-id),
    # IPv4 literal, or hostname. Hostnames resolve via resolve_host()
    # which prefers A and falls back to AAAA. Any IPv6 address - literal
    # or resolved - is bracketed for scp/rsync 'user@host:path' args.
    if [[ "$host_ip" == *:* ]]; then
        if [[ ! "$host_ip" =~ ^[0-9a-fA-F:]+(%[A-Za-z0-9_.-]+)?$ ]]; then
            show_error "Invalid IPv6 literal '$host'. Please specify a valid IP address or resolvable hostname."
            return 1
        fi
        scp_rsync_host="[$host]"
    elif [[ ! "$host_ip" =~ ^[0-9.]+$ ]]; then
        host_ip=$(resolve_host "$host") || rc=$?
        if [[ $rc != 0 || -z "$host_ip" ]]; then
            show_error "Failed to look up host '$host'. Please specify a valid IP address or resolvable hostname."
            return 1
        fi
        if [[ "$host_ip" == *:* ]]; then
            scp_rsync_host="[$host_ip]"
        fi
    fi
    local addr_rc
    if is_local_addr "$host_ip"; then
        show_error "You are trying to migrate from the local host. Please specify another host from which to migrate."
        return 1
    else
        addr_rc=$?
        if [[ $addr_rc -ne 1 ]]; then
            show_error "Could not determine whether '$host_ip' is configured on this host. Refusing migration to prevent self-migration."
            return 1
        fi
    fi
    target_ip=$(route_get "$host_ip" 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }')
    if [[ -z "$target_ip" || ! "$target_ip" =~ ^[0-9a-fA-F:.]+$ ]]; then
        show_error "Could not determine the target IP address used to reach source host '$host'."
        return 1
    fi
    key_options="restrict,from=\"$target_ip\""

    if ! nc -z "$host" "$ssh_port"; then
        show_error "Remote host does not have OpenSSH enabled on port $ssh_port; start the OpenSSH service from Cockpit on the source host."
        return 1
    fi

    # ssh defaults; reused for the probe and (after keygen) for keyed sessions.
    # --no-confirm: BatchMode=yes makes ssh fail fast on unknown host / missing creds.
    ssh_opts=(-o Port="$ssh_port" -o User="$sysadmin_user")
    if $NO_CONFIRM; then
        ssh_opts+=(-o BatchMode=yes)
        printf "\nProbing CML metadata on %s in non-interactive mode (--no-confirm + BatchMode=yes); source must be in ~/.ssh/known_hosts and %s must authenticate without a prompt.\n" \
            "$host" "$sysadmin_user"
    else
        printf "\nProbing CML metadata on %s. You may be prompted to confirm the SSH host key and for %s's password on %s.\n" \
            "$host" "$sysadmin_user" "$host"
    fi
    # This command evaluates source-supplied content; the script trusts
    # /etc/default/virl2 to be system-owned on the source. Do not extend what
    # the probe sources without a separate review.
    # Probe /PRODUCT + /etc/default/virl2 + CFG_DIR so sudoers can drop bash.
    local probe_output probe_product probe_defaults probe_resolved
    probe_output=$(ssh "${ssh_opts[@]}" "$host" \
        "cat /PRODUCT && printf '\n<<<CML_PROBE_SEP>>>\n' && cat /etc/default/virl2 && printf '\n<<<CML_PROBE_SEP>>>\n' && ( . /etc/default/virl2 && printf 'CFG_DIR=%s\n' \"\${CFG_DIR-}\" )") || rc=$?
    if [[ $rc != 0 ]]; then
        show_error "Failed to read CML metadata over ssh from source host '$host' (exit $rc). The user '$sysadmin_user' must have a valid login on '$host', and /PRODUCT and /etc/default/virl2 must be readable (both ship mode 644 on CML hosts)."
        return $rc
    fi
    probe_product=$(printf '%s\n' "$probe_output" | awk '/<<<CML_PROBE_SEP>>>/{exit} {print}')
    probe_defaults=$(printf '%s\n' "$probe_output" | awk 'n==1{print} /<<<CML_PROBE_SEP>>>/{n++}')
    probe_resolved=$(printf '%s\n' "$probe_output" | awk 'n>=2{print} /<<<CML_PROBE_SEP>>>/{n++}')
    printf '%s\n' "$probe_product" >"$WORKING_DIR/remote.product"
    # Surface a malformed /PRODUCT (jq parse error) explicitly, not via set -e.
    virl_version=$(set_virl_version "$WORKING_DIR/remote.product" 2>/dev/null) || rc=$?
    if [[ $rc != 0 || -z "$virl_version" ]]; then
        show_error "Could not parse /PRODUCT from source host '$host'. The file must be valid JSON with a PRODUCT_VERSION field."
        return 1
    fi
    is_connector=$(printf '%s\n' "$probe_defaults" | sed -n -e '/^IS_CONNECTOR/{s/[^01]//gp;q}')
    if [[ -z "$is_connector" ]]; then
        show_error "Could not read IS_CONNECTOR from /etc/default/virl2 on '$host'. The file must contain an IS_CONNECTOR=0 or =1 line."
        return 1
    fi
    remote_cfg_dir=$(printf '%s\n' "$probe_resolved" | sed -n -e '/^CFG_DIR=/{s/^CFG_DIR=//;p;q}')
    # Tight allow-list: cfg_dir hits remote sudo rm -f; reject shell metacharacters.
    if [[ -z "$remote_cfg_dir" || ! "$remote_cfg_dir" =~ ^/[A-Za-z0-9./_-]+$ ]]; then
        show_error "Invalid CFG_DIR from /etc/default/virl2 on '$host' (got '${remote_cfg_dir:-<empty>}'). Must be an absolute path matching ^/[A-Za-z0-9./_-]+\$."
        return 1
    fi
    if ! check_cml_versions "$virl_version" || ! check_cml_is_connector "$is_connector"; then
        return 1
    fi
    if ! docker_target_preflight; then
        return 1
    fi

    ask_confirm "Do you wish to import data from $host (CML $virl_version)? This will replace current local data" "import"

    # Tag this run before touching persistent source state. The lock is taken
    # in the probe/pre-bootstrap phase so only one target can migrate a source.
    run_id="$(hostname --short | tr -dc 'A-Za-z0-9.-')-$$-$(date +%s)"
    acquire_remote_lock "$host" "$run_id" "${ssh_opts[@]}" || return $?
    # From this point, even a local key-generation failure must release the
    # source lock. Bootstrap upgrades this handler to full remote cleanup.
    trap 'rc=$?; cleanup_remote_from_host "$host" "$remote_cfg_dir" "$run_id" "${ssh_opts[@]}"; cleanup_local; exit $rc' SIGINT ERR

    ssh-keygen -b 4096 -q -N "" -f "$WORKING_DIR"/$KEY_FILE
    key=$(<"$WORKING_DIR/$KEY_FILE.pub")
    remote_stage=".virl2-migrate-$run_id.sh"
    # The helper validates rsync's server/sender source paths before exec'ing
    # rsync. Every other permitted command has fixed arguments.
    sudoers_stanza="Cmnd_Alias VIRL2_MIGRATE = $OTHER_ME --stop, $OTHER_ME --start, $OTHER_ME --prepare-export=$WORKING_DIR, $OTHER_ME --list-persistent-libvirt-dirs, $OTHER_ME --disk-usage=$WORKING_DIR, $OTHER_ME --cleanup=$WORKING_DIR\\,$remote_cfg_dir, $OTHER_ME --rsync-server *\n%$sysadmin_user ALL=(ALL) NOPASSWD: VIRL2_MIGRATE"

    printf "\nThe next prompt will be for %s's password on %s.\n" "$sysadmin_user" "$host"
    printf "The prompt following that will be for %s's password on %s to enter sudo mode.\n\n" "$sysadmin_user" "$host"
    # Upload with the initial password/default-key SSH options. The generated
    # migration key is not authorized until bootstrap completes.
    scp "${ssh_opts[@]}" "$LOCAL_ME" "$scp_rsync_host:$remote_stage" >/dev/null || rc=$?
    if [[ $rc != 0 ]]; then
        show_error "Failed to copy '$LOCAL_ME' to source host '$host' (scp exit $rc)."
        cleanup_remote_from_host "$host" "$remote_cfg_dir" "$run_id" "${ssh_opts[@]}"
        return $rc
    fi
    # Bootstrap source helper, sudoers, and the GC'd authorized_keys block.
    trap 'rc=$?; _do_cleanup_failed_from_host; exit $rc' SIGINT ERR
    ssh -t "${ssh_opts[@]}" "$host" "set -e; \
        tmp=\$(mktemp /tmp/cml-migrate.XXXXXX.sudoers) && \
        umask 0177 && printf '%b\n' '$sudoers_stanza' >\"\$tmp\" && \
        sudo visudo -cf \"\$tmp\" >/dev/null && \
        sudo install -d -m 0700 -o root -g root \"$(dirname "$OTHER_ME")\" && \
        sudo install -m 0700 -o root -g root \"$remote_stage\" \"$OTHER_ME\" && \
        rm -f \"$remote_stage\" && \
        sudo install -m 0440 -o root -g root \"\$tmp\" /etc/sudoers.d/cml-migrate && \
        rm -f \"\$tmp\" && \
        mkdir -p ~/.ssh && chmod 0700 ~/.ssh && \
        touch ~/.ssh/authorized_keys && chmod 0600 ~/.ssh/authorized_keys && \
        awk '
            /^# BEGIN virl2-migrate / { in_block=1; buf=\$0 ORS; next }
            in_block && /^# END virl2-migrate / { in_block=0; buf=\"\"; next }
            in_block { buf = buf \$0 ORS; next }
            { print }
            END { if (in_block) printf \"%s\", buf }
        ' ~/.ssh/authorized_keys >~/.ssh/authorized_keys.new && \
        mv ~/.ssh/authorized_keys.new ~/.ssh/authorized_keys && \
        chmod 0600 ~/.ssh/authorized_keys && \
        printf '%s\n%s %s\n%s\n' '# BEGIN virl2-migrate $run_id' '$key_options' '$key' '# END virl2-migrate $run_id' >> ~/.ssh/authorized_keys" || rc=$?
    if [[ $rc != 0 ]]; then
        ssh "${ssh_opts[@]}" "$host" "rm -f '$remote_stage'" || true
        show_error "Failed to prepare source host '$host' for migration over ssh (exit $rc). Check that the '$sysadmin_user' account can sudo on '$host' and visudo accepts the generated /etc/sudoers.d/cml-migrate stanza."
        _do_cleanup_failed_from_host
        return $rc
    fi

    # Identity file can be used only after its source authorized_keys entry exists.
    ssh_opts+=(-i "$WORKING_DIR/$KEY_FILE")

    # Stop CML services on remote host through the protected helper.
    ssh "${ssh_opts[@]}" "$host" "sudo $OTHER_ME --stop" || rc=$?
    if [[ $rc != 0 ]]; then
        show_error "Source migration preflight or CML service shutdown failed on source host '$host' (exit $rc). Review the source output above for the specific cause."
        _do_cleanup_failed_from_host
        exit $rc
    fi

    # Remote cleanup is armed for signals because bootstrap installed persistent
    # state. Explicit guarded failures must still call cleanup_failed_from_host:
    # bash does not fire a function-local ERR trap on `return N`.
    trap 'rc=$?; _do_cleanup_failed_from_host; exit $rc' SIGINT ERR

    # Get the list of domains from virsh.
    ssh "${ssh_opts[@]}" "$host" "sudo $OTHER_ME --prepare-export=$WORKING_DIR" || rc=$?
    if [[ $rc != 0 ]]; then
        show_error "Failed to prepare migration export on source host '$host' (exit $rc)."
        _do_cleanup_failed_from_host
        exit $rc
    fi
    SRC_DIRS+=("$WORKING_DIR")

    # The source may have UEFI NVRAM and swtpm state even when this fresh
    # target does not yet have their directories. Query the source-side copy
    # of this script so rsync and the disk precheck include only existing paths.
    local state_dirs state_dir
    state_dirs=$(ssh "${ssh_opts[@]}" "$host" "sudo $OTHER_ME --list-persistent-libvirt-dirs") || rc=$?
    if [[ $rc != 0 ]]; then
        show_error "Failed to list persistent libvirt state on source host '$host' (exit $rc)."
        _do_cleanup_failed_from_host
        exit $rc
    fi
    while read -r state_dir; do
        [[ -z "$state_dir" ]] && continue
        case "$state_dir" in
            /var/lib/libvirt/qemu/nvram | /var/lib/libvirt/swtpm)
                SRC_DIRS+=("$state_dir")
                ;;
            *)
                show_error "Source host '$host' returned unexpected persistent libvirt path '$state_dir'."
                _do_cleanup_failed_from_host
                exit 1
                ;;
        esac
    done <<<"$state_dirs"

    # df precheck (instant; --no-disk-precheck skips); must run before prepare_local.
    if $NO_DISK_PRECHECK; then
        show_warn "Pre-flight disk space check skipped (--no-disk-precheck). If the target runs out of space mid-rsync the transfer aborts with a 'no space left on device' error."
        output=
    else
        output=$(ssh "${ssh_opts[@]}" "$host" "sudo $OTHER_ME --disk-usage=$WORKING_DIR") || rc=$?
        if [[ $rc != 0 || -z "$output" || "$output" == 0 ]]; then
            show_error "Failed to estimate migrated data size on source host '$host' via df (exit $rc, output '${output:-empty}'). Re-run with --no-disk-precheck to skip the estimate."
            [[ $rc -eq 0 ]] && rc=1
            _do_cleanup_failed_from_host "$rc"
            exit $rc
        fi
    fi

    # Check the target before prepare_local stops services and removes data.
    if [[ -n "$output" ]] && ! check_disk_space "$BASE_DIR" "$output"; then
        _do_cleanup_failed_from_host
        exit 1
    fi

    echo "Preparing this host..."
    prepare_local || rc=$?
    if [[ $rc != 0 ]]; then
        _do_cleanup_failed_from_host
        exit $rc
    fi

    printf "Starting migration.  Please be patient, migration may take a while....\n\n\n"
    # No -z: LAN + already-compressed payload (qcow2/IOL/zst). gzip wastes CPU.
    rsync_opts=("-aAvXR" "--progress" "--checksum" "--rsync-path=sudo $OTHER_ME --rsync-server" "-e" "ssh ${ssh_opts[*]}")
    rsync "${rsync_opts[@]}" "${EXCLUDES[@]}" "${SRC_DIRS[@]/#/$scp_rsync_host:}" / || rc=$?
    if [[ $rc != 0 ]]; then
        show_error "rsync from source host '$host' failed (exit $rc).
Review the rsync output above for the underlying cause (network error,
out-of-disk on target, permission denied, interrupted transfer, etc.).
Services on both hosts will be restarted by the cleanup below; retry
the migration after the underlying issue is fixed."
        _do_cleanup_failed_from_host
        exit $rc
    fi
    printf "\nData transfer completed SUCCESSFULLY.\n"
    if [[ " ${SRC_DIRS[*]} " == *" /var/lib/docker/overlay2 "* ]]; then
        docker_normalize_overlay2 || rc=$?
        if [[ $rc != 0 ]]; then
            _do_cleanup_failed_from_host
            exit $rc
        fi
    fi
    perform_restore || rc=$?
    if [[ $rc != 0 ]]; then
        _do_cleanup_failed_from_host
        exit $rc
    fi

    trap - SIGINT ERR
    restart_cml_services || show_warn "Failed to restart CML services on this host (systemctl exit $?); investigate with 'systemctl status ${CML_SERVICES[*]}' and re-run 'sudo $LOCAL_ME --start'."
    printf "\nFinishing up with the remote host...\n"
    cleanup_remote_from_host "$host" "$remote_cfg_dir" "$run_id" "${ssh_opts[@]}"
    printf "DONE.\n"
    return $rc
}

set_virl_version

if [[ "$EUID" != 0 ]]; then
    show_error "This script must be run as root.  Use 'sudo' to run it."
    exit 1
fi

# rsync appends its server arguments after --rsync-path. Handle this before
# getopt, because --server and --sender are rsync options, not ours.
if [[ "${1:-}" == "--rsync-server" ]]; then
    shift
    check_cml_versions || exit $?
    remote_rsync_server "$@"
    exit $?
fi

if ! opts=$(getopt -o brf:h:vu: --long host:,file:,backup,restore,stop,start,prepare-export:,list-persistent-libvirt-dirs,disk-usage:,cleanup:,no-confirm,no-disk-precheck,user:,port:,version,update -- "$@"); then
    echo "usage: $0 -h|--host HOST_TO_MIGRATE_FROM [-p|--port SSH_PORT=$SSH_PORT] [-u|--user USER=$DEFAULT_USER]"

    echo "       OR"
    echo "       $0 -b|--backup|-r|--restore -f|--file PATH_TO_BACKUP_FILE"
    exit 1
fi

REMOTE_HOST=
BACKUP_FILE=
BACKUP=false
RESTORE=false
NO_CONFIRM=false
NO_DISK_PRECHECK=false

sysadmin_user=$DEFAULT_USER
ssh_port=$SSH_PORT
WORKING_DIR=

eval set -- "$opts"
while true; do
    case "$1" in
        -h | --host)
            shift
            REMOTE_HOST=$1
            ;;
        -f | --file)
            shift
            BACKUP_FILE=$1
            ;;
        -b | --backup)
            BACKUP=true
            ;;
        -r | --restore)
            RESTORE=true
            ;;
        -p | --port)
            shift
            ssh_port=$1
            ;;
        -u | --user)
            shift
            sysadmin_user=$1
            ;;
        --stop)
            # Sub-command invoked over ssh by the local script; suppress the
            # EXIT trailer so it does not leak into the rsync/ssh channel.
            trap - EXIT
            check_cml_versions || exit $?
            wireless_preflight || exit $?
            docker_overlay2_preflight || exit $?
            stop_cml_services
            exit $?
            ;;
        --start)
            trap - EXIT
            check_cml_versions || exit $?
            restart_cml_services
            exit $?
            ;;
        --prepare-export)
            trap - EXIT
            shift
            WORKING_DIR=$1
            create_migration_working_dir "$WORKING_DIR" || exit $?
            check_cml_versions || exit $?
            ensure_wireless_dir || exit $?
            prepare_export
            exit $?
            ;;
        --list-persistent-libvirt-dirs)
            trap - EXIT
            list_persistent_libvirt_dirs
            exit $?
            ;;
        --disk-usage)
            trap - EXIT
            shift
            # Helper starts in a fresh process, so restore version-dependent
            # source paths (notably Docker storage) before estimating space.
            check_cml_versions || exit $?
            remote_disk_usage "$1"
            exit $?
            ;;
        --cleanup)
            trap - EXIT
            shift
            IFS=, read -r cleanup_working_dir cleanup_cfg_dir <<<"$1"
            remote_cleanup "$cleanup_working_dir" "$cleanup_cfg_dir"
            exit $?
            ;;
        --no-confirm)
            NO_CONFIRM=true
            ;;
        --no-disk-precheck)
            # Escape hatch for the partition-level df precheck overestimating.
            NO_DISK_PRECHECK=true
            ;;
        -v | --version)
            echo "$_VERSION"
            exit 0
            ;;
        --update)
            # Soft-failure path (no trailer): check_for_updates only echoes
            # informational messages on failure; a non-zero rc here is not a
            # migration abort. Keep check_for_updates show_error-free -
            # anything it records would be discarded by this trap disarm.
            trap - EXIT
            check_for_updates
            exit $?
            ;;
        --)
            shift
            break
            ;;
        *)
            show_error "Unexpected option parser token '$1'."
            exit 1
            ;;
    esac
    shift
done

# Validate --user against POSIX login regex (used in sudoers, ssh -o User=, banners).
if [[ ! "$sysadmin_user" =~ ^[A-Za-z_][A-Za-z0-9_-]{0,31}$ ]]; then
    show_error "Invalid --user '$sysadmin_user'. Must match ^[A-Za-z_][A-Za-z0-9_-]{0,31}\$."
    exit 1
fi

if [[ -n "$REMOTE_HOST" && -n "$BACKUP_FILE" ]]; then
    show_error "Only one of --host or --file may be specified."
    exit 1
fi

if [[ -z "$REMOTE_HOST" && -z "$BACKUP_FILE" ]]; then
    show_error "One of --host or --file must be specified."
    exit 1
fi

if [[ -z "$WORKING_DIR" ]]; then
    WORKING_DIR=$(mktemp -d /var/tmp/migration.XXXXX)
fi

ensure_wireless_dir || exit $?

rc=0
if [[ -n "$REMOTE_HOST" ]]; then
    # Pre-upgrade guard failures inside sync_from_host use `return N`, which
    # does not fire the function-local ERR trap. Capture with `|| rc=$?` so
    # cleanup_local always runs and the working dir is not leaked.
    sync_from_host "$REMOTE_HOST" || rc=$?
    cleanup_local
    exit $rc
fi

if [[ "$BACKUP" == "$RESTORE" ]]; then
    show_error "Exactly one of --backup or --restore must be specified."
    exit 1
fi

if $RESTORE; then
    if [[ ! -f "$BACKUP_FILE" ]]; then
        show_error "Backup file '$BACKUP_FILE' does not exist or is not a file."
        exit 1
    fi

    # While not all data may go to the product root, the way CML's file system
    # is laid out means it's almost certainly going to be on the same FS.
    if ! check_disk_space "$BASE_DIR" "$DU" "$BACKUP_FILE"; then
        exit 1
    fi

    ask_confirm "Do you wish to restore from $BACKUP_FILE?  This will replace current local data" "restore"

    # First, extract /PRODUCT from the backup and check that the version matches the current version.
    echo "Checking source archive..."
    mkdir -p "$WORKING_DIR"
    output=$(
        tar -C "$WORKING_DIR" --occurrence=1 --acls --selinux \
            --transform="s|^MIGRATION/||" -xpf "$BACKUP_FILE" PRODUCT "MIGRATION/$CFG_FILE" 2>&1
    ) || rc=$?
    if [[ $rc != 0 ]]; then
        printf '%s\n' "$output" >&2
        show_error "Failed to extract metadata ('PRODUCT', 'MIGRATION/$CFG_FILE') from backup archive '$BACKUP_FILE' (tar exit $rc). The archive may be corrupt or created by an incompatible version of this tool."
        exit $rc
    fi

    virl_version=$(set_virl_version "$WORKING_DIR/PRODUCT")
    is_connector=$(sed -n -e '/^IS_CONNECTOR/{s/[^01]//gp;q}' "$WORKING_DIR/$CFG_FILE")
    if check_cml_versions "$virl_version" && check_cml_is_connector "$is_connector"; then
        echo "Preliminary checks pass."
    else
        cleanup_local
        exit 1
    fi
    if ! docker_target_preflight; then
        cleanup_local
        exit 1
    fi

    echo "Preparing this host..."
    # If prepare_local stopped CML services before failing (libvirt teardown),
    # route through cleanup_failed_restore so services are restarted and the
    # working dir is cleaned up instead of being left behind.
    prepare_local || {
        rc=$?
        _do_cleanup_failed_restore
        exit "$rc"
    }
    find "${SRC_DIRS[@]}" -xdev -mindepth 1 "!" -name "$IOL_RUNNER" -delete || rc=$?
    if [[ $rc != 0 ]]; then
        show_warn "Cleanup of existing directories (${SRC_DIRS[*]}) before restore did not complete cleanly (find exit $rc). Restore will proceed on top of possibly stale contents; review the find output above."
        rc=0
    fi
    mkdir -p "$IMG_DIR/at"
    chown virl2:virl2 "$IMG_DIR/at"

    trap 'rc=$?; _do_cleanup_failed_restore; exit $rc' SIGINT ERR

    echo "Extracting $BACKUP_FILE to local CML.  Please be patient, this may take a while..."
    TOTAL=$(du -shc "$BACKUP_FILE" -B1 --apparent-size | tail -1 | cut -f1)
    export TOTAL

    # Past this point every guarded failure path must call
    # cleanup_failed_restore explicitly - bash does not fire the ERR trap
    # on `return`/nested function failures, so a plain fall-through would
    # leave CML services stopped on the target.
    tar -C / --overwrite --acls --selinux --exclude=PRODUCT \
        --checkpoint=2000 --checkpoint-action=exec="$tar_checkpoint_action" \
        --transform="s|^MIGRATION|${WORKING_DIR#/}|" -xvpf "$BACKUP_FILE" || rc=$?
    if [[ $rc != 0 ]]; then
        show_error "Extraction of backup archive '$BACKUP_FILE' failed (tar exit $rc).
Review the tar output above (corrupt archive, missing disk space,
permission denied, etc.). CML services remain stopped; restart them
with 'sudo $LOCAL_ME --start' after the underlying cause is fixed."
        _do_cleanup_failed_restore
        exit $rc
    fi
    echo -e "\nExtraction completed SUCCESSFULLY.\n"
    if [[ " ${SRC_DIRS[*]} " == *" /var/lib/docker/overlay2 "* ]]; then
        docker_normalize_overlay2 || rc=$?
        if [[ $rc != 0 ]]; then
            _do_cleanup_failed_restore
            exit $rc
        fi
    fi
    perform_restore || rc=$?
    if [[ $rc != 0 ]]; then
        _do_cleanup_failed_restore
        exit $rc
    fi

    trap - SIGINT ERR
    restart_cml_services || show_warn "Failed to restart CML services on this host (systemctl exit $?); investigate with 'systemctl status ${CML_SERVICES[*]}' and re-run 'sudo $LOCAL_ME --start'."
    cleanup_local

    exit 0
fi

# Doing Backup

BACKUP_FILE=$(realpath "$BACKUP_FILE")

if [[ -e "$BACKUP_FILE" ]]; then
    show_error "The backup file '$BACKUP_FILE' already exists. Please remove it or use another filename."
    exit 1
fi

# Check if we can back this up. This populates SRC_DIRS before the
# disk-space check so the estimate includes Docker and persistent libvirt data.
if ! check_cml_versions; then
    exit 1
fi
if ! wireless_preflight; then
    exit 1
fi
if ! docker_overlay2_preflight; then
    exit 1
fi
add_persistent_libvirt_dirs

# We are doing a dump to a single tar file.
if ! check_disk_space "$(dirname "$BACKUP_FILE")" "$DU" "${SRC_DIRS[@]}"; then
    exit 1
fi

ask_confirm "Are you sure you want to backup to $BACKUP_FILE?  This will restart CML services" "backup"

# Before stopping the services, fetch the diagnostics and put it in a folder to include in the backup.
if [[ "$IS_CONNECTOR" == 1 ]]; then
    /usr/bin/curl -sk ip6-localhost:8001/api/internal/diagnostics >"$CFG_DIR/diagnostics-$TIMESTAMP.log" || true
fi

stop_cml_services || exit $?

rc=0
trap 'rc=$?; _do_cleanup_backup "$rc"; exit $rc' SIGINT ERR

prepare_export
SRC_DIRS+=("$WORKING_DIR")

echo "Backing up CML data to $BACKUP_FILE.  Please be patient, this may take a while..."
TOTAL=$(du -shc /PRODUCT "${SRC_DIRS[@]}" -B1 --apparent-size | tail -1 | cut -f1)
export TOTAL

create_private_backup_file
tar -C "$WORKING_DIR" --acls --selinux "${EXCLUDES[@]}" \
    --checkpoint=2000 --checkpoint-action=exec="$tar_checkpoint_action" \
    --transform="s|^${WORKING_DIR#/}|MIGRATION|" -cvpf "$BACKUP_FILE" /PRODUCT "${SRC_DIRS[@]}" || rc=$?
if [[ $rc != 0 ]]; then
    echo
    show_error "Creation of backup archive '$BACKUP_FILE' failed (tar exit $rc).
Review the tar output above for the underlying cause (out of disk space,
permission denied, I/O error, etc.). CML services will be restarted by
the cleanup trap; retry the backup after the underlying issue is fixed."
else
    echo
    echo "Backup completed SUCCESSFULLY.  Backup file is $BACKUP_FILE."
fi

cleanup_backup "$rc"
