check_camera_inputs() {
    cam_cache="${DONOR_CACHE}/camera"
    donor_so="${cam_cache}/usr/lib64/libcros_camera.so"
    donor_svc="${cam_cache}/usr/bin/cros_camera_service"
    donor_sq="${cam_cache}/usr/share/cros-camera/g3_libs.squash"
    for required in "$donor_so" "$donor_svc" "$donor_sq"; do
        [ -s "$required" ] && [ ! -L "$required" ] || {
            echo "Missing camera component $required" >&2; return 1;
        }
    done
    grep -Fqx "DONOR_PLATFORM=$platform" "$DONOR_CACHE/donor_meta.env" || return 1
    ensure_workdir
    mkdir "$WORK_DIR/verified" || return 1
    prepare_camera_pair "$donor_svc" "$donor_so" "$WORK_DIR/verified" || return 1
    donor_svc=$WORK_DIR/verified/cros_camera_service
    donor_so=$WORK_DIR/verified/libcros_camera.so

    donor_ms=""
    if [ -f "${DONOR_CACHE}/donor_meta.env" ]; then
        donor_ms=$(awk -F= '$1=="DONOR_MILESTONE"{print $2; exit}' "${DONOR_CACHE}/donor_meta.env" 2>/dev/null | tr -d ' \t\r\n' || printf '')
    fi
    host_ms=""
    if [ -f "${ROOT}/etc/lsb-release" ]; then
        host_ms=$(awk -F= '$1=="CHROMEOS_RELEASE_CHROME_MILESTONE"{print $2; exit}' "${ROOT}/etc/lsb-release" 2>/dev/null | tr -d ' \t\r\n' || printf '')
    fi
    case "${donor_ms}:${host_ms}" in
        ""|:*|*:|*[!0-9:]*)
            printf 'ERROR: Cannot stage donor camera stack (unverified milestone donor="%s", host="%s")\n' "$donor_ms" "$host_ms" >&2
            return 1
            ;;
        *)
            if [ "$donor_ms" != "$host_ms" ]; then
                printf 'INFO: Skipping donor camera stack (donor r%s != host r%s); stock camera kept intact.\n' \
                    "$donor_ms" "$host_ms"
                return 1
            fi
            ;;
    esac

}

verify_and_install_camera_stack() {
    probe_base="${ROOT}/usr/share/cros-camera"
    run_priv mkdir -p -m 0755 -- "$probe_base"
    EXEC_PROBE_DIR=$(run_priv mktemp -d "${probe_base}/.abi_probe.XXXXXX")
    run_priv chmod 0755 -- "$EXEC_PROBE_DIR"
    run_priv mkdir -p -m 0755 -- "${EXEC_PROBE_DIR}/usr/lib64" "${EXEC_PROBE_DIR}/usr/bin"

    libfs_probe="${ROOT}/usr/share/cros-camera/libfs"
    if [ -f "$donor_sq" ] && [ ! -L "$donor_sq" ]; then
        MNT_LIBFS="${EXEC_PROBE_DIR}/libfs"
        run_priv mkdir -p -m 0755 -- "$MNT_LIBFS"
        if mount_ro_exec_squashfs "$donor_sq" "$MNT_LIBFS"; then
            libfs_probe="$MNT_LIBFS"
        else
            unmount_if_mounted "$MNT_LIBFS" || true
            [ -n "$LOOP_LIBFS" ] && { losetup -d "$LOOP_LIBFS" 2>/dev/null || run_priv losetup -d "$LOOP_LIBFS" 2>/dev/null || true; LOOP_LIBFS=""; }
            run_priv rm -rf -- "$EXEC_PROBE_DIR" 2>/dev/null || true
            EXEC_PROBE_DIR=""
            MNT_LIBFS=""
            printf 'ERROR: Cannot stage donor camera stack (failed to mount %s for ABI probe)\n' "$donor_sq" >&2
            return 1
        fi
    fi

    for p_lib in "${cam_cache}/usr/lib64/"*; do
        [ -f "$p_lib" ] && [ ! -L "$p_lib" ] || continue
        [ "${p_lib##*/}" != libcros_camera.so ] || p_lib=$donor_so
        run_priv cp -f -- "$p_lib" "${EXEC_PROBE_DIR}/usr/lib64/$(basename -- "$p_lib")"
        run_priv chmod 0755 -- "${EXEC_PROBE_DIR}/usr/lib64/$(basename -- "$p_lib")"
    done
    if [ -f "$donor_svc" ] && [ ! -L "$donor_svc" ]; then
        run_priv cp -f -- "$donor_svc" "${EXEC_PROBE_DIR}/usr/bin/cros_camera_service"
        run_priv chmod 0755 -- "${EXEC_PROBE_DIR}/usr/bin/cros_camera_service"
    fi

    lib_search="${libfs_probe}:${EXEC_PROBE_DIR}/usr/lib64:${ROOT}/usr/lib64:${ROOT}/lib64:${ROOT}/usr/lib64/camera_gl_loader"
    missing_deps=""
    for check_bin in \
        "${EXEC_PROBE_DIR}/usr/lib64/libcros_camera.so" \
        "${EXEC_PROBE_DIR}/usr/bin/cros_camera_service" \
        "${EXEC_PROBE_DIR}/usr/lib64/libcros_camera_device_config.so" \
        "${EXEC_PROBE_DIR}/usr/lib64/libcros_camera_android_deps.so" \
        "${EXEC_PROBE_DIR}/usr/lib64/libcros_ml_core"*.so* \
        "${libfs_probe}/libautoframing_cros.so" \
        "${libfs_probe}/libgcam_cros.so" \
        "${libfs_probe}/libfacessd_cros.so" \
        "${libfs_probe}/libdocumentscanner.so"
    do
        [ -f "$check_bin" ] || continue
        m=$(check_elf_abi_relocations "$lib_search" "$check_bin")
        [ -z "$m" ] || missing_deps="${missing_deps}[$(basename -- "$check_bin")]\n${m}\n"
    done

    unmount_if_mounted "$MNT_LIBFS" || true
    MNT_LIBFS=""
    if [ -n "$LOOP_LIBFS" ]; then
        losetup -d "$LOOP_LIBFS" 2>/dev/null || run_priv losetup -d "$LOOP_LIBFS" 2>/dev/null || true
        LOOP_LIBFS=""
    fi
    run_priv rm -rf -- "$EXEC_PROBE_DIR" 2>/dev/null || true
    EXEC_PROBE_DIR=""

    if [ -n "$missing_deps" ]; then
        printf 'ERROR: Cannot stage donor camera stack import due to ABI/symbol mismatch:\n%b' "$missing_deps" >&2
        return 1
    fi

    NEED_CAM_RESTART=0
    if [ "$LIVE" -eq 1 ] && command -v initctl >/dev/null 2>&1; then
        case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
            *"start/running"*)
                NEED_CAM_RESTART=1
                run_priv initctl stop cros-camera >/dev/null 2>&1 || true
                ;;
        esac
    fi

    if [ -f "$donor_sq" ] && [ ! -L "$donor_sq" ]; then
        if [ "$LIVE" -eq 1 ]; then
            unmount_if_mounted /usr/share/cros-camera/libfs || true
        fi
        atomic_install_file "$donor_sq" "${ROOT}/usr/share/cros-camera/g3_libs.squash" 0644 "" "u:object_r:cros_usr_dirs:s0"
        if [ "$LIVE" -eq 1 ]; then
            mount_ro_exec_squashfs "${ROOT}/usr/share/cros-camera/g3_libs.squash" /usr/share/cros-camera/libfs || true
            LOOP_LIBFS=""
        fi
    fi

    for mfile in "${cam_cache}/usr/share/cros-camera/ml_models/"*; do
        [ -f "$mfile" ] && [ ! -L "$mfile" ] || continue
        mb=$(basename -- "$mfile")
        atomic_install_file "$mfile" "${ROOT}/usr/share/cros-camera/ml_models/${mb}" 0644 "${ROOT}/lib64/libc.so.6" "u:object_r:cros_system_file:s0"
    done

    if [ -f "$donor_svc" ]; then
        atomic_install_file "$donor_svc" "${ROOT}/usr/bin/cros_camera_service" 0755 "" "u:object_r:cros_camera_service_exec:s0"
    fi

    for rel_bin in \
        usr/lib64/libcros_camera.so \
        usr/lib64/libcros_camera_device_config.so \
        usr/lib64/libcros_camera_android_deps.so
    do
        src_b="${cam_cache}/${rel_bin}"
        [ "$rel_bin" != usr/lib64/libcros_camera.so ] || src_b=$donor_so
        [ -f "$src_b" ] || continue
        atomic_install_file "$src_b" "${ROOT}/${rel_bin}" 0755 "${ROOT}/lib64/libc.so.6" "u:object_r:cros_system_file:s0"
    done

    for extra_b in "${cam_cache}/usr/lib64/libcros_"*.so*; do
        [ -f "$extra_b" ] && [ ! -L "$extra_b" ] || continue
        eb=$(basename -- "$extra_b")
        case "$eb" in
            libcros_camera.so|libcros_camera_device_config.so|libcros_camera_android_deps.so) continue ;;
        esac
        atomic_install_file "$extra_b" "${ROOT}/usr/lib64/${eb}" 0755 "${ROOT}/lib64/libc.so.6" "u:object_r:cros_system_file:s0"
    done
}
