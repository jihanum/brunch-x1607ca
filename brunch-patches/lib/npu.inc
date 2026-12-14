install_npu_module() (
    set -eu
    package="$ROOTC/packages/intel-vpu.tar.gz"
    [ -f "$package" ] && [ ! -L "$package" ] || exit 1
    release=$(uname -r)
    modules="$ROOT/lib/modules/$release"
    [ -d "$modules" ] || exit 0
    ensure_workdir
    ko="$WORK_DIR/intel_vpu.ko"
    tar -xzOf "$package" intel_vpu.ko > "$ko" || exit 1
    magic=$(modinfo -F vermagic "$ko") || exit 1
    if [ "${magic%% *}" != "$release" ]; then
        echo "Skipping intel-vpu.tar.gz built for ${magic%% *}, target is $release" >&2
        exit 1
    fi
    [ "$(modinfo -F name "$ko")" = intel_vpu ] || exit 1
    target="$modules/extra/intel_vpu.ko"
    if [ ! -f "$target" ] || [ "$(sha256sum < "$ko")" != "$(sha256sum < "$target")" ]; then
        atomic_install_file "$ko" "$target" 0644 "$modules/modules.dep" "u:object_r:cros_system_file:s0"
    fi
    if [ "$LIVE" -eq 1 ]; then
        run_priv depmod -a "$release"
    else
        ld_so=$(find_ld_linux)
        run_priv "$ld_so" --library-path "$ROOT/usr/lib64:$ROOT/lib64" \
            "$ROOT/sbin/depmod" -b "$ROOT" "$release"
        run_priv "$ld_so" --library-path "$ROOT/usr/lib64:$ROOT/lib64" \
            "$ROOT/sbin/modinfo" -b "$ROOT" -k "$release" -F filename intel_vpu >/dev/null
    fi
    if [ "$LIVE" -eq 1 ] && [ "$release" = "$(uname -r)" ]; then
        run_priv modprobe intel_vpu
    fi
)
