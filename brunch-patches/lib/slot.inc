# Serialize both front ends. Inherited descriptor 8 is the same open
# file description in the child, so its flock is reentrant.
slot_lock() {
    if [ ! /proc/self/fd/8 -ef /usr/sbin/chromeos-update ]; then
        exec 8</usr/sbin/chromeos-update
    fi
    flock -n 8 || { echo 'Another Brunch transaction is running' >&2; return 1; }
}

write_state() (
    state=$1/.brunch-update
    [ ! -L "$state" ] && [ ! -d "$state" ] || exit 1
    t=$(mktemp "$1/.txn.XXXXXXXX") || exit 1
    trap 'rm -f "$t"' EXIT
    printf '%s\n' "$2" > "$t" && chmod 0600 "$t" &&
        sync -f "$t" && mv -fT "$t" "$state" && sync -f "$1"
)

framework_ok() (
    cd "$1" || exit 1
    [ ! -e .brunch-copy ] && [ ! -L .brunch-copy ] &&
        [ -s .brunch-framework ] && [ ! -L .brunch-framework ] &&
        [ "$(stat -c %u:%g:%a .brunch-framework)" = 0:0:600 ] &&
        [ -s "packages/kernel-$(uname -r).tar.gz" ] &&
        sha256sum -c .brunch-framework >/dev/null ||
        { echo 'Missing transactional loader, changed framework or interrupted ROOT-A publish. Inspect ROOT-C.' >&2; exit 1; }
)

camera_recipe() (
    dir=$(mktemp -d "$2/camera.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$dir"' EXIT
    prepare_camera_pair "$1/camera/usr/bin/cros_camera_service" "$1/camera/usr/lib64/libcros_camera.so" "$dir" ||
        { echo 'Rex camera input/output mismatch. Review patches/lib/camera-compat.inc for this release.' >&2; exit 1; }
)
