#!/bin/sh
# 76-hw-camera.sh
# Consolidated camera stack, OpenGL Effects/no-ANGLE binary patches, Seccomp-BPF policy
# (keeping cros-camera sandboxed with Mesa 25.3.6 syscalls allowed), IR camera USB
# deauthorization udev rule, and cros-camera-v4l2 / cros-camera-ctrl profile daemon.

# The Brunch kernel can start init without a console (console=).
# Keep pipelines and diagnostics usable when PID 1 inherited closed descriptors.
[ -e /proc/self/fd/0 ] || exec </dev/null
[ -e /proc/self/fd/1 ] || exec >/dev/null
if [ ! -e /proc/self/fd/2 ]; then
    if [ -w /dev/kmsg ]; then exec 2>/dev/kmsg; else exec 2>/dev/null; fi
fi

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)

run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

resolve_rootc() {
    if [ -n "${BRUNCH_ROOTC:-}" ] && [ -d "${BRUNCH_ROOTC}/patches" ]; then
        printf '%s\n' "${BRUNCH_ROOTC%/}"
        return 0
    fi
    if [ -d /rootc/patches ]; then
        printf '/rootc\n'
        return 0
    fi
    parent_dir=$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd -P)
    if [ -d "${parent_dir}/patches" ] && [ ! -L "${parent_dir}/patches" ]; then
        printf '%s\n' "$parent_dir"
        return 0
    fi
    if command -v rootdev >/dev/null 2>&1 && command -v cgpt >/dev/null 2>&1; then
        disk=$(rootdev -d 2>/dev/null || true)
        dev=""
        [ -n "$disk" ] && [ -b "$disk" ] && dev=$(cgpt find -l ROOT-C "$disk" 2>/dev/null | head -n 1 || true)
        if [ -n "$dev" ]; then
            mnt=$(awk -v d="$dev" '$1 == d { print $2; exit }' /proc/mounts 2>/dev/null || true)
            if [ -n "$mnt" ] && [ -d "$mnt" ]; then
                printf '%s\n' "${mnt%/}"
                return 0
            fi
        fi
    fi
    printf '%s\n' "$parent_dir"
}

ROOTC=$(resolve_rootc)
DONOR_CACHE="${ROOTC}/packages/cbplus-donor"

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    if [ -z "$ROOT" ] || [ "$TARGET_ROOT" = "/" ]; then
        LIVE="${BRUNCH_LIVE:-1}"
    else
        LIVE="${BRUNCH_LIVE:-0}"
    fi
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE="${BRUNCH_LIVE:-0}"
else
    ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
fi

ACTION="apply"
while [ $# -gt 0 ]; do
    case "$1" in
        --test) ACTION="test" ;;
        *) ;;
    esac
    shift
done

ret=0
mark_err() { ret=$((ret | $1)); }

WORK_DIR=""
STAGING_TMP=""
EXEC_PROBE_DIR=""
LOOP_LIBFS=""
MNT_LIBFS=""
REMOUNTED_RO=0
NEED_CAM_RESTART=0

unmount_if_mounted() {
    target_m="${1:-}"
    [ -n "$target_m" ] || return 0
    if awk -v m="$target_m" '$2 == m { f=1; exit } END { exit !f }' /proc/mounts 2>/dev/null; then
        umount "$target_m" 2>/dev/null || run_priv umount "$target_m" 2>/dev/null || return 1
    fi
    return 0
}

cleanup() {
    if [ -n "${STAGING_TMP:-}" ] && [ -e "$STAGING_TMP" ]; then
        run_priv rm -f -- "$STAGING_TMP" 2>/dev/null || true
    fi
    unmounted=1
    unmount_if_mounted "$MNT_LIBFS" || unmounted=0
    [ -n "$LOOP_LIBFS" ] && { losetup -d "$LOOP_LIBFS" 2>/dev/null || run_priv losetup -d "$LOOP_LIBFS" 2>/dev/null || true; }
    if [ "$unmounted" -eq 1 ] && [ -n "${EXEC_PROBE_DIR:-}" ] && [ -d "$EXEC_PROBE_DIR" ]; then
        run_priv rm -rf -- "$EXEC_PROBE_DIR" 2>/dev/null || true
    fi
    if [ "$unmounted" -eq 1 ] && [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || run_priv rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
    if [ "${REMOUNTED_RO:-0}" -eq 1 ]; then
        run_priv sync 2>/dev/null || true
        run_priv mount -o remount,ro / 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
        WORK_DIR=$(mktemp -d /tmp/patch76-camera.XXXXXX)
        chmod 0700 "$WORK_DIR"
    fi
}

restore_selinux() {
    _rs_dst="$1"; _rs_ref="$2"; _rs_ctx="$3"
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h --reference="$_rs_ref" -- "$_rs_dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h -- "$_rs_ctx" "$_rs_dst" 2>/dev/null && return 0
    fi
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        _rs_rctx=$(getfattr -h --only-values -n security.selinux -- "$_rs_ref" 2>/dev/null || true)
        if [ -n "$_rs_rctx" ]; then
            run_priv setfattr -h -n security.selinux -v "$_rs_rctx" -- "$_rs_dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -h -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || \
        run_priv setfattr -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || true
    fi
    return 0
}

ensure_dir_ctx() {
    dir_p="$1"
    ctx_p="$2"
    if [ -L "$dir_p" ]; then
        printf 'ERROR: Refusing symlink directory %s\n' "$dir_p" >&2
        exit 1
    fi
    if [ ! -d "$dir_p" ]; then
        ( ensure_dir_ctx "$(dirname -- "$dir_p")" "$ctx_p" ) || exit 1
        run_priv mkdir -p -m 0755 -- "$dir_p"
        run_priv chown 0:0 -- "$dir_p"
        restore_selinux "$dir_p" "" "$ctx_p"
    fi
}

atomic_install_file() {
    src="$1"; _ai_dst="$2"; mode="$3"; ref="$4"; ctx="$5"
    if [ -L "$_ai_dst" ] || [ -d "$_ai_dst" ]; then
        printf 'ERROR: Refusing symlink/directory target %s\n' "$_ai_dst" >&2
        exit 1
    fi
    d_dir=$(dirname -- "$_ai_dst")
    d_base=$(basename -- "$_ai_dst")
    ensure_dir_ctx "$d_dir" "$ctx"
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX")
    run_priv cp -f -- "$src" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod "$mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref" "$ctx"
    run_priv mv -f -- "$STAGING_TMP" "$_ai_dst"
    STAGING_TMP=""
}

find_ld_linux() {
    if [ "$LIVE" -eq 0 ]; then
        [ -x "${ROOT}/lib64/ld-linux-x86-64.so.2" ] && { printf '%s\n' "${ROOT}/lib64/ld-linux-x86-64.so.2"; return 0; }
        return 1
    fi
    for cand in "${ROOT}/lib64/ld-linux-x86-64.so.2" /lib64/ld-linux-x86-64.so.2; do
        [ -x "$cand" ] && { printf '%s\n' "$cand"; return 0; }
    done
    return 1
}

check_elf_abi_relocations() {
    lib_search="$1"; target_bin="$2"
    [ -f "$target_bin" ] || return 0
    ld_so=$(find_ld_linux || true)
    if [ -n "$ld_so" ]; then
        if ! out=$(LD_TRACE_LOADED_OBJECTS=1 LD_BIND_NOW=1 LD_WARN=1 "$ld_so" --library-path "$lib_search" "$target_bin" 2>&1); then
            printf '%s\n' "${out:-ld.so failed to inspect ${target_bin}}"
            return 0
        fi
        [ -n "$out" ] || { printf 'Empty ld.so output for %s\n' "$target_bin"; return 0; }
        printf '%s\n' "$out" | grep -E 'not found|undefined symbol|cannot open|error' || true
    elif [ "$LIVE" -eq 1 ] && command -v ldd >/dev/null 2>&1; then
        out=$(LD_LIBRARY_PATH="$lib_search" ldd -r "$target_bin" 2>&1) || {
            printf '%s\n' "${out:-ldd failed to inspect ${target_bin}}"
            return 0
        }
        printf '%s\n' "$out" | grep -E 'not found|undefined symbol|cannot open|error' || true
    fi
}

mount_ro_exec_squashfs() {
    _sq="$1"; _md="$2"
    if run_priv mount -o ro,loop,nosuid,nodev "$_sq" "$_md" 2>/dev/null; then
        return 0
    fi
    if command -v losetup >/dev/null 2>&1; then
        LOOP_LIBFS=$(run_priv losetup -r -f --show -- "$_sq" 2>/dev/null || printf '')
        if [ -n "$LOOP_LIBFS" ] && run_priv mount -o ro,nosuid,nodev "$LOOP_LIBFS" "$_md" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

emit_hex_bin() {
    awk '{
        sub(/#.*/, "")
        gsub(/[^0-9a-fA-F]/, "")
        if (length($0) == 0) next
        if (length($0) % 2 != 0) exit 1
        out = ""
        for (i = 1; i <= length($0); i += 2) {
            hi = index("0123456789abcdef", tolower(substr($0, i, 1))) - 1
            lo = index("0123456789abcdef", tolower(substr($0, i + 1, 1))) - 1
            out = out sprintf("\\0%03o", hi * 16 + lo)
        }
        print out
    }' | while IFS= read -r _oct; do
        printf '%b' "$_oct"
    done
}

verify_and_install_camera_stack() {
    cam_cache="${DONOR_CACHE}/camera"
    donor_so="${cam_cache}/usr/lib64/libcros_camera.so"
    donor_svc="${cam_cache}/usr/bin/cros_camera_service"
    donor_sq="${cam_cache}/usr/share/cros-camera/g3_libs.squash"
    [ -f "$donor_so" ] || return 0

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
            printf 'WARN: Skipping donor camera stack (unverified milestone donor="%s", host="%s")\n' "$donor_ms" "$host_ms" >&2
            return 0
            ;;
        *)
            if [ "$donor_ms" != "$host_ms" ]; then
                printf 'INFO: Skipping donor camera stack (donor r%s != host r%s); stock camera kept intact.\n' \
                    "$donor_ms" "$host_ms"
                return 0
            fi
            ;;
    esac

    # Stage ABI probe on an exec filesystem (/) / /roota so ld-linux-x86-64.so.2 accepts all ELF objects.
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
            printf 'WARN: Skipping donor camera stack (failed to mount %s for ABI probe)\n' "$donor_sq" >&2
            return 0
        fi
    fi

    for p_lib in "${cam_cache}/usr/lib64/"*; do
        [ -f "$p_lib" ] && [ ! -L "$p_lib" ] || continue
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
        printf 'WARN: Skipping donor camera stack import due to ABI/symbol mismatch:\n%b' "$missing_deps" >&2
        return 0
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

inspect_cros_camera_angle_default() {
    _svc="$1"
    [ -f "$_svc" ] && [ ! -L "$_svc" ] || return 1
    od -v -An -tu1 "$_svc" | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u16(o) { return b[o] + b[o+1]*256 }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        function cstr(off,    s, k) {
            s=""; k=off
            while (k < n && b[k] != 0) { s = s sprintf("%c", b[k]); k++ }
            return s
        }
        END {
            if (n < 64 || b[0]!=127 || b[1]!=69 || b[2]!=76 || b[3]!=70 || b[4]!=2 || b[5]!=1 || u16(18)!=62) exit 1
            e_shoff=u64(40); e_shentsize=u16(58); e_shnum=u16(60); e_shstrndx=u16(62)
            if (e_shentsize < 64 || e_shstrndx >= e_shnum) exit 1
            shstr_off = u64(e_shoff + e_shstrndx*e_shentsize + 24)
            ro_va=0; ro_off=0; ro_sz=0; ns=0
            for (i=0; i<e_shnum; i++) {
                o=e_shoff + i*e_shentsize
                if (o + e_shentsize > n) exit 1
                nm = cstr(shstr_off + u32(o))
                if (nm == ".rodata") { ro_va=u64(o+16); ro_off=u64(o+24); ro_sz=u64(o+32) }
                else if (nm == ".data.rel.ro" || nm == ".data") {
                    doff[ns]=u64(o+24); dsz[ns]=u64(o+32); ns++
                }
            }
            if (ro_sz == 0 || ns == 0) exit 2
            tgt = "CrOSLateBootCameraAngleBackend"
            tlen = length(tgt)
            str_va = -1
            for (k=ro_off; k <= ro_off + ro_sz - tlen - 1; k++) {
                if (b[k]==67 && b[k+1]==114 && b[k+2]==79 && b[k+3]==83 && b[k+tlen]==0) {
                    if (cstr(k) == tgt) { str_va = ro_va + (k - ro_off); break }
                }
            }
            if (str_va < 0) exit 3
            matched = 0
            for (s=0; s<ns; s++) {
                for (k=doff[s]; k + 16 <= doff[s] + dsz[s]; k += 8) {
                    if (u64(k) == str_va) {
                        def_off = k + 8
                        def_val = u32(def_off)
                        flags = u32(def_off + 4)
                        if (flags == 0 && (def_val == 0 || def_val == 1)) {
                            matched++
                            if (def_val == 1) printf "PATCH %.0f\n", def_off
                            else printf "OK %.0f\n", def_off
                        }
                    }
                }
            }
            if (matched == 0) exit 4
        }
    '
}

# Flip CrOSLateBootCameraAngleBackend's fallback default_state from 1 to 0 so
# cros_camera_service does not delete /run/camera/angle_disabled when Chrome
# returns InvalidArgs for CrOSLateBootCameraAngleBackend.
patch_cros_camera_disable_angle_default() {
    svc="${ROOT}/usr/bin/cros_camera_service"
    [ -f "$svc" ] && [ ! -L "$svc" ] || return 0

    plan=$(inspect_cros_camera_angle_default "$svc") || {
        printf 'WARN: cros_camera_service ANGLE feature inspection failed\n' >&2
        return 0
    }

    case "$plan" in
        *PATCH\ *)
            if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && command -v initctl >/dev/null 2>&1; then
                case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
                    *"start/running"*) NEED_CAM_RESTART=2 ;;
                esac
            fi
            ensure_workdir
            tmp_svc="${WORK_DIR}/cros_camera_service"
            cp -f -- "$svc" "$tmp_svc"
            printf '%s\n' "$plan" | while IFS=' ' read -r op off; do
                [ "$op" = "PATCH" ] || continue
                case "$off" in
                    ''|*[!0-9]*) exit 1 ;;
                esac
                printf '\000\000\000\000' | dd of="$tmp_svc" bs=1 seek="$off" count=4 conv=notrunc status=none
            done
            atomic_install_file "$tmp_svc" "$svc" 0755 "" "u:object_r:cros_camera_service_exec:s0"
            ;;
    esac
}

inspect_libcros_camera_effects_gpu_api() {
    _cam_so="$1"
    [ -f "$_cam_so" ] && [ ! -L "$_cam_so" ] || return 1
    od -v -An -tu1 "$_cam_so" | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u16(o) { return b[o] + b[o+1]*256 }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        function cstr(off,    s, k) {
            s=""; k=off
            while (k < n && b[k] != 0) { s = s sprintf("%c", b[k]); k++ }
            return s
        }
        function eq_arr(p, arr, len,    i) {
            for (i = 0; i < len; i++) {
                if (arr[i] >= 0 && b[p + i] != arr[i]) return 0
            }
            return 1
        }
        END {
            if (n < 64 || b[0]!=127 || b[1]!=69 || b[2]!=76 || b[3]!=70 || b[4]!=2 || b[5]!=1 || u16(18)!=62) exit 1
            e_shoff=u64(40); e_shentsize=u16(58); e_shnum=u16(60); e_shstrndx=u16(62)
            if (e_shentsize < 64 || e_shstrndx >= e_shnum) exit 1
            shstr_off = u64(e_shoff + e_shstrndx*e_shentsize + 24)
            tx_off = 0; tx_sz = 0
            for (i = 0; i < e_shnum; i++) {
                o = e_shoff + i*e_shentsize
                if (o + e_shentsize > n) exit 1
                if (cstr(shstr_off + u32(o)) == ".text") {
                    tx_off = u64(o + 24); tx_sz = u64(o + 32)
                    break
                }
            }
            if (tx_sz == 0 || tx_off + tx_sz > n) exit 2

            # Type A (18B, 1 site): [rbx+0x54] EffectsConfig (seg=1, rel=1)
            sa[0]=199; sa[1]=67; sa[2]=108; sa[3]=3; sa[4]=0; sa[5]=0; sa[6]=0; sa[7]=72; sa[8]=141; sa[9]=123; sa[10]=112; sa[11]=186; sa[12]=4; sa[13]=2; sa[14]=0; sa[15]=0; sa[16]=49; sa[17]=246
            pa[0]=72; pa[1]=141; pa[2]=123; pa[3]=108; pa[4]=106; pa[5]=1; pa[6]=88; pa[7]=171; pa[8]=176; pa[9]=1; pa[10]=171; pa[11]=186; pa[12]=0; pa[13]=2; pa[14]=0; pa[15]=0; pa[16]=49; pa[17]=246

            # Type B (24B, 1 site): [rbx+0x488] EffectsConfig
            sb[0]=199; sb[1]=131; sb[2]=160; sb[3]=4; sb[4]=0; sb[5]=0; sb[6]=3; sb[7]=0; sb[8]=0; sb[9]=0; sb[10]=72; sb[11]=141; sb[12]=187; sb[13]=164; sb[14]=4; sb[15]=0; sb[16]=0; sb[17]=186; sb[18]=4; sb[19]=2; sb[20]=0; sb[21]=0; sb[22]=49; sb[23]=246
            pb[0]=72; pb[1]=141; pb[2]=187; pb[3]=168; pb[4]=4; pb[5]=0; pb[6]=0; pb[7]=49; pb[8]=246; pb[9]=106; pb[10]=1; pb[11]=88; pb[12]=137; pb[13]=71; pb[14]=248; pb[15]=176; pb[16]=1; pb[17]=137; pb[18]=71; pb[19]=252; pb[20]=49; pb[21]=210; pb[22]=182; pb[23]=2

            # Type C (24B, 2 sites): [rbp-0x468] EffectsConfig (EnsurePipelineSetupOnGlThread & OnOptionsUpdated)
            sc[0]=199; sc[1]=133; sc[2]=176; sc[3]=251; sc[4]=255; sc[5]=255; sc[6]=3; sc[7]=0; sc[8]=0; sc[9]=0; sc[10]=72; sc[11]=141; sc[12]=189; sc[13]=180; sc[14]=251; sc[15]=255; sc[16]=255; sc[17]=186; sc[18]=4; sc[19]=2; sc[20]=0; sc[21]=0; sc[22]=49; sc[23]=246
            pc[0]=72; pc[1]=141; pc[2]=189; pc[3]=184; pc[4]=251; pc[5]=255; pc[6]=255; pc[7]=49; pc[8]=246; pc[9]=106; pc[10]=1; pc[11]=88; pc[12]=137; pc[13]=71; pc[14]=248; pc[15]=176; pc[16]=1; pc[17]=137; pc[18]=71; pc[19]=252; pc[20]=49; pc[21]=210; pc[22]=182; pc[23]=2

            # Type D (25B, 1 site): [r14+0x08] EffectsConfig (RuntimeOptions); bytes 4..7 wildcard RIP disp32
            sd[0]=197; sd[1]=248; sd[2]=40; sd[3]=5; sd[4]=-1; sd[5]=-1; sd[6]=-1; sd[7]=-1; sd[8]=196; sd[9]=193; sd[10]=120; sd[11]=17; sd[12]=70; sd[13]=20; sd[14]=73; sd[15]=141; sd[16]=126; sd[17]=36; sd[18]=186; sd[19]=4; sd[20]=2; sd[21]=0; sd[22]=0; sd[23]=49; sd[24]=246
            pd[0]=49; pd[1]=246; pd[2]=73; pd[3]=141; pd[4]=126; pd[5]=20; pd[6]=49; pd[7]=192; pd[8]=72; pd[9]=171; pd[10]=171; pd[11]=176; pd[12]=1; pd[13]=171; pd[14]=176; pd[15]=1; pd[16]=171; pd[17]=186; pd[18]=0; pd[19]=2; pd[20]=0; pd[21]=0; pd[22]=15; pd[23]=31; pd[24]=0

            ca=0; cb=0; cc=0; cd=0
            tx_end = tx_off + tx_sz - 26
            for (p = tx_off; p <= tx_end; p++) {
                v = b[p]
                if (v == 199) {
                    if (b[p+1]==67 && b[p+18]==232 && eq_arr(p, sa, 18)) { printf "PATCH A %.0f\n", p; ca++ }
                    else if (b[p+1]==131 && b[p+24]==232 && eq_arr(p, sb, 24)) { printf "PATCH B %.0f\n", p; cb++ }
                    else if (b[p+1]==133 && b[p+24]==232 && eq_arr(p, sc, 24)) { printf "PATCH C %.0f\n", p; cc++ }
                } else if (v == 197) {
                    if (b[p+1]==248 && b[p+25]==232 && eq_arr(p, sd, 25)) { printf "PATCH D %.0f\n", p; cd++ }
                } else if (v == 72) {
                    if (b[p+1]==141 && b[p+2]==123 && b[p+18]==232 && eq_arr(p, pa, 18)) { printf "OK A %.0f\n", p; ca++ }
                    else if (b[p+1]==141 && b[p+2]==187 && b[p+24]==232 && eq_arr(p, pb, 24)) { printf "OK B %.0f\n", p; cb++ }
                    else if (b[p+1]==141 && b[p+2]==189 && b[p+24]==232 && eq_arr(p, pc, 24)) { printf "OK C %.0f\n", p; cc++ }
                } else if (v == 49) {
                    if (b[p+1]==246 && b[p+25]==232 && eq_arr(p, pd, 25)) { printf "OK D %.0f\n", p; cd++ }
                }
            }
            if (ca != 1 || cb != 1 || cc != 2 || cd != 1) exit 3
        }
    '
}

# Patch all 5 cros::EffectsConfig default constructor sites in libcros_camera.so so
# segmentation_gpu_api=1 (kOpenGL) and relighting_gpu_api=1 (kOpenGL) instead of
# OpenCL (0) / Vulkan (3). /etc/camera/effects_config.json gpu_api keys are ignored
# unless /run/camera/effects/effects_config_override.json exists, which breaks UI toggles.
patch_libcros_camera_effects_gpu_api() {
    cam_so="${ROOT}/usr/lib64/libcros_camera.so"
    [ -f "$cam_so" ] && [ ! -L "$cam_so" ] || return 0
    if LC_ALL=C grep -aq "Service built without effects" "$cam_so" 2>/dev/null; then
        return 0
    fi

    plan=$(inspect_libcros_camera_effects_gpu_api "$cam_so") || {
        printf 'WARN: libcros_camera.so EffectsConfig inspection failed\n' >&2
        return 0
    }

    case "$plan" in
        *PATCH\ *)
            if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && command -v initctl >/dev/null 2>&1; then
                case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
                    *"start/running"*) NEED_CAM_RESTART=2 ;;
                esac
            fi
            ensure_workdir
            tmp_cam="${WORK_DIR}/libcros_camera.so"
            cp -f -- "$cam_so" "$tmp_cam"
            printf '%s\n' "$plan" | while IFS=' ' read -r op kind off; do
                [ "$op" = "PATCH" ] || continue
                case "$off" in
                    ''|*[!0-9]*) exit 1 ;;
                esac
                case "$kind" in
                    A)
                        printf '\110\215\173\154\152\001\130\253\260\001\253\272\000\002\000\000\061\366' | \
                            dd of="$tmp_cam" bs=1 seek="$off" count=18 conv=notrunc status=none
                        ;;
                    B)
                        printf '\110\215\273\250\004\000\000\061\366\152\001\130\211\107\370\260\001\211\107\374\061\322\266\002' | \
                            dd of="$tmp_cam" bs=1 seek="$off" count=24 conv=notrunc status=none
                        ;;
                    C)
                        printf '\110\215\275\270\373\377\377\061\366\152\001\130\211\107\370\260\001\211\107\374\061\322\266\002' | \
                            dd of="$tmp_cam" bs=1 seek="$off" count=24 conv=notrunc status=none
                        ;;
                    D)
                        printf '\061\366\111\215\176\024\061\300\110\253\253\260\001\253\260\001\253\272\000\002\000\000\017\037\000' | \
                            dd of="$tmp_cam" bs=1 seek="$off" count=25 conv=notrunc status=none
                        ;;
                    *) exit 1 ;;
                esac
            done

            verify_plan=$(inspect_libcros_camera_effects_gpu_api "$tmp_cam" || printf 'ERR')
            case "$verify_plan" in
                *PATCH\ *|*ERR*)
                    printf 'WARN: Post-patch verification of libcros_camera.so EffectsConfig failed\n' >&2
                    return 0
                    ;;
            esac
            ok_cnt=$(printf '%s\n' "$verify_plan" | grep -c '^OK ' || true)
            if [ "$ok_cnt" -ne 5 ]; then
                printf 'WARN: Unexpected OK site count (%s != 5) in patched libcros_camera.so\n' "$ok_cnt" >&2
                return 0
            fi
            atomic_install_file "$tmp_cam" "$cam_so" 0755 "${ROOT}/lib64/libc.so.6" "u:object_r:cros_system_file:s0"
            ;;
    esac
}

install_npu_module() (
    set -eu
    package="$ROOTC/packages/intel-vpu.tar.gz"
    [ -f "$package" ] || exit 0
    # ROOT-C/kernel_version records the previous rebuild. The initramfs has
    # already installed the running kernel's module tree into ROOT-A.
    release=$(uname -r)
    modules="$ROOT/lib/modules/$release"
    [ -d "$modules" ] || exit 0
    ensure_workdir
    ko="$WORK_DIR/intel_vpu.ko"
    tar -xzOf "$package" intel_vpu.ko > "$ko" || exit 1
    magic=$(modinfo -F vermagic "$ko") || exit 1
    if [ "${magic%% *}" != "$release" ]; then
        echo "Skipping intel-vpu.tar.gz built for ${magic%% *}, target is $release" >&2
        exit 0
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
        # ChromeOS kmod looks up both module names and PCI aliases in binary indexes.
        run_priv "$ld_so" --library-path "$ROOT/usr/lib64:$ROOT/lib64" \
            "$ROOT/sbin/modinfo" -b "$ROOT" -k "$release" -F filename intel_vpu >/dev/null
    fi
    if [ "$LIVE" -eq 1 ] && [ "$release" = "$(uname -r)" ]; then
        run_priv modprobe intel_vpu
    fi
)

configure_camera_feature_profile() {
    ensure_workdir
    cam_dir="${ROOT}/etc/camera"
    ensure_dir_ctx "$cam_dir" "u:object_r:cros_conf_file:s0"
    fp_dst="${cam_dir}/feature_profile.json"
    fp_tmp="${WORK_DIR}/feature_profile.json"
    cat > "$fp_tmp" <<'FPEOF'
{
  "brunch": {
    "feature_set": [
      {
        "type": "face_detection",
        "config_file_path": "/etc/camera/face_detection_config.json"
      },
      {
        "type": "auto_framing",
        "config_file_path": "/etc/camera/auto_framing_config.json"
      },
      {
        "type": "effects",
        "config_file_path": "/etc/camera/effects_config.json"
      }
    ]
  },
  "volteer": {
    "feature_set": [
      {
        "type": "face_detection",
        "config_file_path": "/etc/camera/face_detection_config.json"
      },
      {
        "type": "auto_framing",
        "config_file_path": "/etc/camera/auto_framing_config.json"
      },
      {
        "type": "effects",
        "config_file_path": "/etc/camera/effects_config.json"
      }
    ]
  }
}
FPEOF
    atomic_install_file "$fp_tmp" "$fp_dst" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    eff_dst="${cam_dir}/effects_config.json"
    eff_tmp="${WORK_DIR}/effects_config.json"
    # Set gpu_api=opengl and relighting_gpu_api=opengl: in libcros_camera.so OnOptionsUpdated,
    # relighting_gpu_api="vulkan" maps to Api::ANY (0) and omitting gpu_api leaves
    # segmentation_gpu_api at 3 (kVulkan). Explicit "opengl" (1) disables use_vulkan and
    # forces TFLiteGPURunner::InitializeOpenGL() directly without dlopen("libOpenCL.so").
    cat > "$eff_tmp" <<'EFFEOF'
{
  "default_segmentation_delegate": "gpu",
  "default_relighting_delegate": "gpu",
  "default_retouch_delegate": "gpu",
  "gpu_api": "opengl",
  "relighting_gpu_api": "opengl"
}
EFFEOF
    # Bind this file over the default only in a camera jail with a usable Intel NPU.
    # On R158 on this board, setting up the two face models on the NPU
    # stalls every new session even after the model cache is populated.
    dmi_root="${BRUNCH_SYSFS:-/sys}/class/dmi/id"
    if grep -qxF 'ASUSTeK COMPUTER INC.' "$dmi_root/sys_vendor" 2>/dev/null &&
       grep -qxF X1607CA "$dmi_root/board_name" 2>/dev/null &&
       grep -qxF CHROMEOS_RELEASE_CHROME_MILESTONE=158 "${ROOT}/etc/lsb-release"; then
        sed '/"default_segmentation_delegate"/s/"gpu"/"stable"/' "$eff_tmp" > "$WORK_DIR/effects_npu.json"
    else
        sed 's/"gpu"/"stable"/g' "$eff_tmp" > "$WORK_DIR/effects_npu.json"
    fi
    if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] &&
       ! same_camera_file "$WORK_DIR/effects_npu.json" "$cam_dir/effects_npu.json" 2>/dev/null &&
       command -v initctl >/dev/null 2>&1; then
        case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
            *"start/running"*) NEED_CAM_RESTART=2 ;;
        esac
    fi
    atomic_install_file "$WORK_DIR/effects_npu.json" "$cam_dir/effects_npu.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    _eff_changed=0
    if [ ! -f "$eff_dst" ]; then
        _eff_changed=1
    else
        _h_new=$(sha256sum < "$eff_tmp" 2>/dev/null || printf 'new')
        _h_old=$(sha256sum < "$eff_dst" 2>/dev/null || printf 'old')
        [ "$_h_new" = "$_h_old" ] || _eff_changed=1
    fi
    if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && [ "$_eff_changed" -eq 1 ] && \
       command -v initctl >/dev/null 2>&1; then
        case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
            *"start/running"*) NEED_CAM_RESTART=2 ;;
        esac
    fi
    atomic_install_file "$eff_tmp" "$eff_dst" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    # Disable ANGLE-on-Vulkan for cros_camera_service on Arrow Lake Mesa 25.3.6
    # (matching Chrome's --use-angle=gl), so libcamera_{egl,gles}_loader.so load
    # native Mesa libEGL.so.1 + libGLESv2.so.2 (iris) on every cros-camera pre-start.
    shook_dst="${cam_dir}/setup-hooks.sh"
    shook_tmp="${WORK_DIR}/setup-hooks.sh"
    cat > "$shook_tmp" <<'SHOOK_EOF'
#!/bin/sh
# Copyright 2021 The Chromium OS Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

# /run/camera is writable by chronos. Stage in a private sibling so
# root never truncates or changes ownership through a replaceable name.
set -eu
[ -d /run/camera ] && [ ! -L /run/camera ] || exit 1
stage=$(mktemp -d /run/.brunch-camera.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 1' HUP INT TERM
ln -s /etc/camera/camera_config.json "$stage/camera_config.json"
: > "$stage/angle_disabled"
chmod 0644 "$stage/angle_disabled"
chown arc-camera:arc-camera "$stage/angle_disabled"
if [ -e /sys/fs/selinux/enforce ]; then
    chcon -h --reference=/run/camera "$stage/camera_config.json" "$stage/angle_disabled"
fi
mv -fT "$stage/camera_config.json" /run/camera/camera_config.json
mv -fT "$stage/angle_disabled" /run/camera/angle_disabled
SHOOK_EOF
    if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && [ ! -f /run/camera/angle_disabled ] && \
       command -v initctl >/dev/null 2>&1; then
        case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
            *"start/running"*) NEED_CAM_RESTART=2 ;;
        esac
    fi
    atomic_install_file "$shook_tmp" "$shook_dst" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    if [ "$LIVE" -eq 1 ] && [ -d /run/camera ]; then
        run_priv sh "$shook_dst" || mark_err 1
    fi

    af_tmp="${WORK_DIR}/auto_framing_config.json"
    cat > "$af_tmp" <<'AFEOF'
{
  "max_video_width": 1920,
  "max_video_height": 1200
}
AFEOF
    atomic_install_file "$af_tmp" "${cam_dir}/auto_framing_config.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    fd_tmp="${WORK_DIR}/face_detection_config.json"
    cat > "$fd_tmp" <<'FDEOF'
{
  "face_detection_enable": true,
  "fd_frame_interval": 10,
  "log_frame_metadata": false
}
FDEOF
    atomic_install_file "$fd_tmp" "${cam_dir}/face_detection_config.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    ensure_dir_ctx "${ROOT}/var/lib/ml_core" "u:object_r:cros_var_lib_ml_core:s0"
    for mldir in "${ROOT}/var/lib/ml_core/opencl_cache" "${ROOT}/var/lib/ml_core/stable_delegate_cache"; do
        ensure_dir_ctx "$mldir" "u:object_r:cros_var_lib_ml_core:s0"
        if id ml-core >/dev/null 2>&1; then
            run_priv chown ml-core:ml-core -- "$mldir"
        fi
        restore_selinux "$mldir" "" "u:object_r:cros_var_lib_ml_core:s0"
    done
}

same_camera_file() (
    first=$(sha256sum < "$1") && second=$(sha256sum < "$2") && [ "$first" = "$second" ]
)

harden_cros_camera_sandbox() {
    ensure_workdir
    # 1. Add Mesa 25.3.6 & effects syscalls to cros-camera-seccomp.policy idempotently
    sec_policy="${ROOT}/usr/share/policy/cros-camera-seccomp.policy"
    if [ -f "$sec_policy" ] && [ ! -L "$sec_policy" ]; then
        tmp_pol="${WORK_DIR}/cros-camera-seccomp.policy"
        cp -f -- "$sec_policy" "$tmp_pol"
        # Strip any syscalls unsupported by this libminijail build (e.g., futex_waitv, fchmodat2)
        sed -i -E '/^[[:space:]]*(futex_waitv|fchmodat2):/d' "$tmp_pol" 2>/dev/null || true
        for sc in \
            pwrite64 readv preadv pwritev preadv2 pwritev2 \
            fdatasync fsync mkdirat rename renameat renameat2 rmdir \
            chmod fchmod fchmodat close_range \
            getxattr lgetxattr fgetxattr flistxattr umask
        do
            if ! grep -Eq "^[[:space:]]*${sc}:" "$tmp_pol"; then
                printf '%s: 1\n' "$sc" >> "$tmp_pol"
            fi
        done
        if ! same_camera_file "$sec_policy" "$tmp_pol"; then
            atomic_install_file "$tmp_pol" "$sec_policy" 0644 "$sec_policy" "u:object_r:cros_usr_dirs:s0"
            if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && command -v initctl >/dev/null 2>&1; then
                case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
                    *"start/running"*) NEED_CAM_RESTART=1 ;;
                esac
            fi
        fi
    fi

    # 2. Clean up cros-camera.conf while preserving -S "${SECCOMP_POLICY_FILE}" & adding /dev/accel
    cam_conf="${ROOT}/etc/init/cros-camera.conf"
    if [ -f "$cam_conf" ] && [ ! -L "$cam_conf" ]; then
        tmp_cc="${WORK_DIR}/cros-camera.conf"
        awk '
            /# Brunch Intel NPU route/ { in_route=1; next }
            /# End Brunch Intel NPU/ { in_route=0; next }
            in_route { next }
            /^[[:space:]]*exec minijail0/ {
                print "  # Brunch Intel NPU route"
                print "  for node in /sys/class/accel/accel*; do"
                print "    [ -c /dev/accel/${node##*/} ] || continue"
                print "    [ \"$node/device/driver\" -ef /sys/bus/pci/drivers/intel_vpu ] || continue"
                print "    if [ -s /etc/ml_core/stable_delegate_settings.json ] && [ -s /etc/openvino/plugins.xml ] &&"
                print "       [ -s /usr/lib64/libtensorflowlite_intel_openvino_delegate.so ] && [ -s /usr/lib64/libnpu_driver_compiler.so ] &&"
                print "       [ -s /usr/lib64/libopenvino_intel_npu_plugin.so ] && [ -s /usr/lib64/libze_intel_vpu.so.1 ] && [ -s /usr/lib64/libze_loader.so.1 ]; then"
                print "      [ -s /etc/camera/effects_npu.json ] || continue"
                print "      if [ -d /var/lib/ml_core/stable_delegate_cache ]; then"
                print "        export MESA_SHADER_CACHE_DIR=/var/lib/ml_core/stable_delegate_cache"
                print "      fi"
                print "      NPU_ARGS=\"$NPU_ARGS -b /etc/camera/effects_npu.json,/etc/camera/effects_config.json\""
                print "      # Inherit the measured CPU floor only in the tested camera service."
                print "      if [ -x /usr/bin/uclampset ] && grep -qxF X1607CA /sys/class/dmi/id/board_name; then"
                print "        /usr/bin/uclampset -m 768 -p \"$$\" || echo \"Camera CPU floor unavailable\" >&2"
                print "      fi"
                print "      break"
                print "    fi"
                print "  done"
                print "  # End Brunch Intel NPU"
            }
            /LIBGL_ALWAYS_SOFTWARE|MESA_LOADER_DRIVER_OVERRIDE|GALLIUM_DRIVER/ { next }
            /[[:space:]]-S[[:space:]]+"\$\{SECCOMP_POLICY_FILE\}"/ {
                if (has_s && /^[[:space:]]*-S[[:space:]]+/) next
                has_s=1
            }
            !/^[[:space:]]*#/ && /\/dev\/dri/ && !/\/dev\/accel/ {
                gsub(/-b \/dev\/dri/, "-b /dev/dri -b /dev/accel,,1")
            }
            /^[[:space:]]*--[[:space:]]+\/usr\/bin\/cros_camera_service/ && !has_s {
                print "      -S \"${SECCOMP_POLICY_FILE}\" \\"
                has_s = 1
            }
            { print }
        ' "$cam_conf" > "$tmp_cc"
        if [ -s "$tmp_cc" ] && ! same_camera_file "$cam_conf" "$tmp_cc"; then
            atomic_install_file "$tmp_cc" "$cam_conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
            if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && command -v initctl >/dev/null 2>&1; then
                case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
                    *"start/running"*) NEED_CAM_RESTART=1 ;;
                esac
            fi
        fi
    fi
}

install_ir_camera_udev() {
    ensure_workdir
    tmp_udev="${WORK_DIR}/99-x1607ca-hide-ir-camera.rules"
    cat > "$tmp_udev" <<'IREOF'
# Deauthorize ASUS X1607CA IR camera USB interfaces (3277:0018, bInterfaceNumber 02/03)
# so cros_camera_service does not log FillMetadata errors on /dev/video2, while
# keeping the RGB webcam /dev/video0 (bInterfaceNumber 00/01) untouched.
ACTION=="add|change", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", ATTRS{idVendor}=="3277", ATTRS{idProduct}=="0018", ATTR{bInterfaceNumber}=="02", ATTR{interface}=="ASUS IR camera", ATTR{authorized}="0"
ACTION=="add|change", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", ATTRS{idVendor}=="3277", ATTRS{idProduct}=="0018", ATTR{bInterfaceNumber}=="03", ATTR{iad_bFirstInterface}=="02", ATTR{authorized}="0"
IREOF
    ref_udev="${ROOT}/etc/udev/rules.d/50-vgem.rules"
    [ -f "$ref_udev" ] && [ ! -L "$ref_udev" ] || ref_udev="${ROOT}/etc/init/cras.conf"
    [ -f "$ref_udev" ] && [ ! -L "$ref_udev" ] || ref_udev=""
    atomic_install_file "$tmp_udev" "${ROOT}/etc/udev/rules.d/99-x1607ca-hide-ir-camera.rules" 0644 "$ref_udev" "u:object_r:cros_conf_file:s0"
}

install_camera_ctrl_tools() {
    ensure_workdir
    REF_BIN="${ROOT}/usr/sbin/alsactl"
    [ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"
    [ -e "$REF_BIN" ] || REF_BIN=""
    REF_INIT="${ROOT}/etc/init/cras.conf"
    [ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
    [ -f "$REF_INIT" ] || REF_INIT=""
    REF_CONF="${ROOT}/etc/hosts"
    [ -f "$REF_CONF" ] || REF_CONF="$REF_INIT"

    run_priv rm -f -- "${ROOT}/lib/udev/rules.d/99-cros-camera-ctrl.rules" "${ROOT}/etc/ld.so.conf.d/99-usr-local-python.conf"

    EXPECTED_V4L2_SHA256="b206a3b761865f4ce9da4681d20830852d64ce74d90c66d537b40a1b2efc8e99"
    tmp_v4l2="${WORK_DIR}/cros-camera-v4l2"
    if emit_hex_bin > "$tmp_v4l2" << 'V4L2_HEX_EOF'
7f454c4602010100000000000000000002003e00010000007800400000000000
4000000000000000000000000000000000000000400038000100000000000000
0100000005000000000000000000000000004000000000000000400000000000
9808000000000000980800000000000000100000000000004889e5488b5d0048
83fb020f8c4c0000004c8b65104c89e7488d359a070000e8190600004885c00f
85450000004c89e7488d3588070000e8010600004885c00f85130200004c89e7
488d3574070000e8e90500004885c00f8573030000bf01000000b83c0000000f
0531ffb83c0000000f054883fb030f8ce1ffffff48c7c79cffffff488b7518ba
000800004531d2b8010100000f054885c00f88beffffff4989c44881ec000100
0041bd000000804889e731c0b944000000f3aa44892c244c89e7be245644c048
89e2b8100000000f054885c00f8868010000448b34244589f54181cd00000080
8b44240483f8060f84baffffff8b442438f7c0010000000f85aaffffff4c8d7c
24604c89ff4489f6e804060000c6007c48ffc04889c74863742428e8df050000
c6007c48ffc04889c7486374242ce8cc050000c6007c48ffc048637424304883
fe000f8f05000000be010000004889c7e8aa050000c6007c48ffc04889c74863
742434e897050000c6007c48ffc04889c78b742438e897050000c6007c48ffc0
4889c34489742450c7442454000000004c89e7be1b5608c0488d542450b81000
00000f054885c00f88120000004889df4863742454e845050000e913000000c6
034ec643016fc643026ec6430365488d4304c6007c48ffc031c983f9200f8d39
0000000fb6540c0885d20f842c00000083fa200f8c1200000083fa7f0f8d0900
000083fa7c0f8505000000ba20000000881048ffc0ffc1e9beffffffc6000a48
ffc04889c24c29fabf010000004c89fee823050000e96dfeffff4881c4000100
004c89e7b8030000000f05e911feffff4883fb050f8cfbfdffff48c7c79cffff
ff488b7518ba000800004531d2b8010100000f054885c00f883f0100004989c4
4883ec6049c7c503000000498d45014839d80f8d110100004a8b7ced08e8e703
00004885d20f84f50000004989c64a8b7ced10e8d10300004885d20f84df0000
004989c74489342444897c24044c89e7be1c5608c04889e2b8100000000f0548
85c00f88680000004489342444897c24044c89e7be1b5608c04889e2b8100000
000f05488d7c24104489f6e801040000c6007cc640014fc640024bc640037c48
83c0044889c74863742404e8cf030000c6000a48ffc0488d7424104889c24829
f2bf01000000e80d040000e95000000048f7d84989c7488d7c24104489f6e8ae
030000c6007cc6400145c6400252c6400352c640047c4883c0054889c74c89fe
e88c030000c6000a48ffc0488d7424104889c24829f2bf01000000e8b8030000
4983c502e9e2feffff4883c4604c89e7b8030000000f05e9a5fcffffbf020000
00b83c0000000f054883fb030f8c83fcffffbf00000800b8260100000f054885
c00f886efcffff4989c44881ec301000004c89e7488d35c8030000ba00030000
b8fe0000000f0548898424001000004c89e7488d35af030000ba8a030000b8fe
0000000f0548898424081000004c89e7488d3596030000ba8a030000b8fe0000
000f0548898424101000004c89e7488b7518ba8a030000b8fe0000000f054889
84241810000049c7c5030000004939dd0f8d1c0000004c89e74a8b74ed08ba20
040000b8fe0000000f0549ffc5e9dbffffff4c89e74889e6ba0010000031c00f
054883f8fc0f84e7ffffff4883f8000f8e6a0100004989c54531f64531ff498d
46104c39e80f8ff20000004a630c34428b543404428b44340c4d8d46104901c0
4d39e80f8fd40000004e8d4c34104d89c6483b8c24001000000f845400000048
3b8c24081000000f846f000000483b8c24101000000f8461000000483b8c2418
1000000f8453000000f7c2000400000f84090000004183cf01e980fffffff7c2
200000000f8474ffffff4183cf02e96bffffff85c00f8463ffffff4c89cf488d
356d020000e8f50000004885c00f844bffffff4183cf01e942ffffff85c00f84
3affffff4c89cf488d354a020000e8a20000004885c00f85180000004c89cf48
8d3547020000e88a0000004885c00f840affffff4183cf01e901ffffff41f7c7
010000000f8424000000bf01000000488d3536020000ba07000000e878010000
4885c00f8836000000e9a4feffff41f7c7020000000f8497feffffbf01000000
488d350c020000ba05000000e8470100004885c00f8805000000e973feffff48
81c4301000004c89e7b8030000000f05e920faffff0fb6070fb60e39c80f8519
00000085c00f840b00000048ffc748ffc6e9dfffffffb801000000c331c0c30f
b60e85c90f84160000000fb60739c80f851100000048ffc748ffc6e9dfffffff
b801000000c331c0c331c04531c00fb60f85c90f846100000083f92d0f851400
000041b80100000048ffc70fb60f85c90f84440000000fb60f85c90f84270000
0083f9300f8c3000000083f9390f8f2700000083e9304869c00a0000004801c8
48ffc7e9ceffffff4585c00f840300000048f7d8ba01000000c331c031d2c348
85f60f8909000000c6072d48ffc748f7de4883ec204531c04889f048c7c10a00
000031d248f7f183c2304288140449ffc04885c00f85e8ffffff49ffc8420fb6
1404881748ffc74d85c00f85eaffffff4883c4204889f8c3534154415589fb49
89f44989d54d85ed0f842e00000089df4c89e64c89eab8010000000f054883f8
fc0f84deffffff4883f8000f8e130000004901c44929c5e9c9ffffff31c0415d
415c5bc348c7c0ffffffff415d415c5bc3717565727900736574006d6f6e6974
6f72002f646576002f657463002f72756e00766964656f0063616d6572612d63
6f6e74726f6c732e636f6e660063726f732d63616d6572612d6374726c2e6f76
6572726964652e636f6e660052455343414e0a4f50454e0a
V4L2_HEX_EOF
    then
        actual_sha=$(sha256sum "$tmp_v4l2" 2>/dev/null | awk '{print $1}' || true)
        if [ "$actual_sha" = "$EXPECTED_V4L2_SHA256" ]; then
            atomic_install_file "$tmp_v4l2" "${ROOT}/usr/sbin/cros-camera-v4l2" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
        else
            mark_err 8
        fi
    else
        mark_err 8
    fi

    tmp_cconf="${WORK_DIR}/camera-controls.conf"
    cat > "$tmp_cconf" <<'CONFEOF'
USB_VENDOR=3277
USB_PRODUCT=0018

power_line_frequency=2
auto_exposure=3
exposure_dynamic_framerate=1
backlight_compensation=2
white_balance_automatic=1
brightness=8
contrast=36
gamma=140
saturation=74
sharpness=4
gain=0

# To test changes live:
# sudo cros-camera-ctrl --list
# sudo cros-camera-ctrl --set [argument1]=[value] [argument2]=[value] ...
#
# To save live overrides:
# sudo cros-camera-ctrl --set --save brightness=40
#
# To revert to values saved in this file:
# sudo cros-camera-ctrl --reset
CONFEOF
    # Keep the tuned controls specific to their matching module.
    if ! grep -qxF X1607CA "${BRUNCH_SYSFS:-/sys}/class/dmi/id/board_name" 2>/dev/null; then
        printf "%s\n" "# Discover the internal camera at runtime. Use its hardware defaults." > "$tmp_cconf"
    fi
    atomic_install_file "$tmp_cconf" "${ROOT}/etc/camera-controls.conf" 0644 "$REF_CONF" "u:object_r:cros_conf_file:s0"

    tmp_ctrl="${WORK_DIR}/cros-camera-ctrl"
    cat > "$tmp_ctrl" <<'CTRLEOF'
#!/bin/sh
# Pure POSIX sh + awk cros-camera-ctrl frontend + inotify daemon (zero Python / zero /usr/local).

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

DEFAULT_CONF="${CROS_CAMERA_DEFAULT_CONF:-/etc/camera-controls.conf}"
STATEFUL_CONF="${CROS_CAMERA_STATEFUL_CONF:-/mnt/stateful_partition/etc/camera-controls.conf}"
RUNTIME_CONF="${CROS_CAMERA_RUNTIME_CONF:-/run/cros-camera-ctrl.override.conf}"
LOCK_FILE="${CROS_CAMERA_LOCK_FILE:-/run/cros-camera-ctrl.lock}"
SYSFS_ROOT="${CROS_CAMERA_SYSFS:-/sys}"
V4L2_BIN="${CROS_CAMERA_V4L2_BIN:-/usr/sbin/cros-camera-v4l2}"

usage() {
    printf 'Usage: cros-camera-ctrl [--apply | --list | --set [--save] key=val ... | --reset | --daemon | --udev]\n'
}

has_reset=0
has_daemon=0
for _arg in "$@"; do
    case "$_arg" in
        -h|--help)
            usage
            exit 0
            ;;
        --udev)
            exit 0
            ;;
        --reset)
            has_reset=1
            ;;
        --daemon)
            has_daemon=1
            ;;
    esac
done

if [ ! -x "$V4L2_BIN" ]; then
    if [ "$has_reset" -eq 1 ]; then
        for ov in "$RUNTIME_CONF" "$STATEFUL_CONF"; do
            [ ! -L "$ov" ] || { printf 'ERROR: Refusing symlink: %s\n' "$ov" >&2; exit 1; }
            rm -f -- "$ov"
        done
        printf 'Removed camera overrides (%s unavailable).\n' "$V4L2_BIN"
        exit 0
    elif [ "$has_daemon" -eq 1 ]; then
        printf 'cros-camera-ctrl: %s unavailable, daemon exiting.\n' "$V4L2_BIN" >&2
        exit 0
    else
        printf 'ERROR: %s is required for V4L2 camera controls.\n' "$V4L2_BIN" >&2
        exit 1
    fi
fi

normalize_name() {
    RAW_NAME="$1" awk 'BEGIN {
        s = tolower(ENVIRON["RAW_NAME"])
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
        out = ""
        prev_us = 0
        for (i = 1; i <= length(s); i++) {
            ch = substr(s, i, 1)
            if (ch ~ /[a-z0-9]/) {
                out = out ch
                prev_us = 0
            } else if (!prev_us) {
                out = out "_"
                prev_us = 1
            }
        }
        gsub(/^_+|_+$/, "", out)
        print out
    }'
}

has_control_chars() {
    CTRL_VAL="$1" awk 'BEGIN {
        v = ENVIRON["CTRL_VAL"]
        for (i = 1; i <= length(v); i++) {
            c = substr(v, i, 1)
            if (c !~ /[ -~]/) exit 0
        }
        exit 1
    }'
}

get_file_sha256() {
    if [ -f "$1" ] && [ ! -L "$1" ]; then
        sha256sum "$1" 2>/dev/null | awk '{print tolower($1)}' || true
    fi
    return 0
}

_CR=$(printf '\r')
_NL='
'

lower_ascii() {
    _la="$1"
    case "$_la" in
        *[A-Z]*) printf '%s' "$_la" | tr '[:upper:]' '[:lower:]' ;;
        *) printf '%s' "$_la" ;;
    esac
}

# Optimization: zero-fork sysfs reader using POSIX IFS= read and parameter expansion trimming.
read_sysfs() {
    [ -r "$1" ] || return 0
    _rs=""
    IFS= read -r _rs < "$1" 2>/dev/null || true
    _rs=${_rs%"$_CR"}
    _rs=${_rs#"${_rs%%[![:space:]]*}"}
    _rs=${_rs%"${_rs##*[![:space:]]}"}
    printf '%s' "$_rs"
}

# Loads DEFAULT_CONF + valid STATEFUL_CONF + valid RUNTIME_CONF and outputs:
#   VENDOR:<val>
#   PRODUCT:<val>
#   CTRL:<key>=<val>
load_config_lines() {
    skip_stateful=0
    skip_runtime=0
    if [ -e "$STATEFUL_CONF" ] || [ -e "$RUNTIME_CONF" ]; then
        def_hash=$(get_file_sha256 "$DEFAULT_CONF")
        if [ -n "$def_hash" ]; then
            if [ -f "$STATEFUL_CONF" ] && [ ! -L "$STATEFUL_CONF" ]; then
                bhash=$(awk -F= '/^[ \t]*BASE_CONF_HASH[ \t]*=/ { gsub(/[ \t\r\n]/, "", $2); print tolower($2); exit }' "$STATEFUL_CONF" 2>/dev/null || true)
                if [ "$bhash" != "$def_hash" ]; then
                    rm -f -- "$STATEFUL_CONF" 2>/dev/null || true
                    skip_stateful=1
                fi
            fi
            if [ -f "$RUNTIME_CONF" ] && [ ! -L "$RUNTIME_CONF" ]; then
                bhash=$(awk -F= '/^[ \t]*BASE_CONF_HASH[ \t]*=/ { gsub(/[ \t\r\n]/, "", $2); print tolower($2); exit }' "$RUNTIME_CONF" 2>/dev/null || true)
                if [ "$bhash" != "$def_hash" ]; then
                    rm -f -- "$RUNTIME_CONF" 2>/dev/null || true
                    skip_runtime=1
                fi
            fi
        fi
    fi

    set --
    [ -f "$DEFAULT_CONF" ] && [ ! -L "$DEFAULT_CONF" ] && set -- "$@" "$DEFAULT_CONF"
    [ "$skip_stateful" -eq 0 ] && [ -f "$STATEFUL_CONF" ] && [ ! -L "$STATEFUL_CONF" ] && set -- "$@" "$STATEFUL_CONF"
    [ "$skip_runtime" -eq 0 ] && [ -f "$RUNTIME_CONF" ] && [ ! -L "$RUNTIME_CONF" ] && set -- "$@" "$RUNTIME_CONF"
    if [ "$#" -eq 0 ]; then
        printf 'VENDOR:\nPRODUCT:\n'
        return 0
    fi

    awk '
    function norm(raw,    s, out, prev_us, i, ch) {
        s = tolower(raw)
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
        out = ""; prev_us = 0
        for (i = 1; i <= length(s); i++) {
            ch = substr(s, i, 1)
            if (ch ~ /[a-z0-9]/) { out = out ch; prev_us = 0 }
            else if (!prev_us) { out = out "_"; prev_us = 1 }
        }
        gsub(/^_+|_+$/, "", out)
        return out
    }
    BEGIN {
        vendor = ""; product = ""
        canon["auto_white_balance"] = "white_balance_automatic"
        canon["exposure_auto"] = "auto_exposure"
        canon["exposure_absolute"] = "exposure_time_absolute"
        canon["exposure_auto_priority"] = "exposure_dynamic_framerate"
        canon["focus_auto"] = "focus_automatic_continuous"
    }
    {
        sub(/#.*/, "")
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "")
        if ($0 == "" || index($0, "=") == 0) next
        eq = index($0, "=")
        k = substr($0, 1, eq - 1)
        v = substr($0, eq + 1)
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", k)
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", v)
        if (k == "USB_VENDOR") vendor = tolower(v)
        else if (k == "USB_PRODUCT") product = tolower(v)
        else if (k == "BASE_CONF_HASH") next
        else {
            nk = norm(k)
            if (nk == "") next
            c = (nk in canon) ? canon[nk] : nk
            for (ak in canon) {
                if (canon[ak] == c && (ak in ctrls) && ak != nk) delete ctrls[ak]
            }
            if ((c in ctrls) && c != nk) delete ctrls[c]
            ctrls[nk] = v
        }
    }
    END {
        printf "VENDOR:%s\n", vendor
        printf "PRODUCT:%s\n", product
        for (k in ctrls) printf "CTRL:%s=%s\n", k, ctrls[k]
    }' "$@" 2>/dev/null || printf 'VENDOR:\nPRODUCT:\n'
}

save_overrides() {
    target_path="$1"
    shift
    # Security: refuse symlink override targets or parent directories to prevent arbitrary file clobber.
    if [ -L "$target_path" ]; then
        printf 'ERROR: Refusing symlink override path: %s\n' "$target_path" >&2
        return 1
    fi
    target_dir=$(dirname -- "$target_path")
    target_base=$(basename -- "$target_path")
    if [ -L "$target_dir" ]; then
        printf 'ERROR: Refusing symlink override directory: %s\n' "$target_dir" >&2
        return 1
    fi
    mkdir -p "$target_dir"
    def_hash=$(get_file_sha256 "$DEFAULT_CONF")

    existing_file=""
    if [ -f "$target_path" ]; then
        if [ -n "$def_hash" ]; then
            bhash=$(awk -F= '/^[ \t]*BASE_CONF_HASH[ \t]*=/ { gsub(/[ \t\r\n]/, "", $2); print tolower($2); exit }' "$target_path" 2>/dev/null || true)
            if [ "$bhash" = "$def_hash" ]; then
                existing_file="$target_path"
            fi
        else
            existing_file="$target_path"
        fi
    fi

    tmp_ov=""
    trap 'rm -f -- "${tmp_ov:-}" 2>/dev/null || true' EXIT
    trap 'trap - EXIT INT TERM; rm -f -- "${tmp_ov:-}" 2>/dev/null || true; exit 130' INT
    trap 'trap - EXIT INT TERM; rm -f -- "${tmp_ov:-}" 2>/dev/null || true; exit 143' TERM
    tmp_ov=$(mktemp "${target_dir}/.${target_base}.tmp.XXXXXX")
    {
        printf '# Camera control overrides (managed by cros-camera-ctrl)\n'
        if [ -n "$def_hash" ]; then
            printf 'BASE_CONF_HASH=%s\n' "$def_hash"
        fi
        {
            if [ -n "$existing_file" ]; then
                cat "$existing_file"
            fi
            for kv in "$@"; do
                printf '%s\n' "$kv"
            done
        } | awk '
        function norm(raw,    s, out, prev_us, i, ch) {
            s = tolower(raw)
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
            out = ""; prev_us = 0
            for (i = 1; i <= length(s); i++) {
                ch = substr(s, i, 1)
                if (ch ~ /[a-z0-9]/) { out = out ch; prev_us = 0 }
                else if (!prev_us) { out = out "_"; prev_us = 1 }
            }
            gsub(/^_+|_+$/, "", out)
            return out
        }
        BEGIN {
            v = ""; p = ""
            canon["auto_white_balance"] = "white_balance_automatic"
            canon["exposure_auto"] = "auto_exposure"
            canon["exposure_absolute"] = "exposure_time_absolute"
            canon["exposure_auto_priority"] = "exposure_dynamic_framerate"
            canon["focus_auto"] = "focus_automatic_continuous"
        }
        {
            sub(/#.*/, "")
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "")
            if ($0 == "" || index($0, "=") == 0) next
            eq = index($0, "=")
            k = substr($0, 1, eq - 1)
            val = substr($0, eq + 1)
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", k)
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", val)
            if (k == "USB_VENDOR") v = tolower(val)
            else if (k == "USB_PRODUCT") p = tolower(val)
            else if (k == "BASE_CONF_HASH") next
            else {
                nk = norm(k)
                if (nk == "") next
                c = (nk in canon) ? canon[nk] : nk
                for (ak in canon) {
                    if (canon[ak] == c && (ak in ctrls) && ak != nk) delete ctrls[ak]
                }
                if ((c in ctrls) && c != nk) delete ctrls[c]
                ctrls[nk] = val
                order[++n] = nk
            }
        }
        END {
            if (v != "") printf "USB_VENDOR=%s\n", v
            if (p != "") printf "USB_PRODUCT=%s\n", p
            for (i = 1; i <= n; i++) {
                k = order[i]
                if ((k in ctrls) && !(k in printed)) {
                    printf "%s=%s\n", k, ctrls[k]
                    printed[k] = 1
                }
            }
        }'
    } > "$tmp_ov"
    chmod 0644 "$tmp_ov"
    mv -f "$tmp_ov" "$target_path"
    tmp_ov=""
    trap - EXIT INT TERM
    return 0
}

notify_daemon() {
    [ -f "$LOCK_FILE" ] && [ ! -L "$LOCK_FILE" ] || return 0
    dpid=$(read_sysfs "$LOCK_FILE")
    case "$dpid" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ "$dpid" -gt 1 ] || return 0
    if [ -r "/proc/${dpid}/cmdline" ] && tr '\0' ' ' < "/proc/${dpid}/cmdline" 2>/dev/null | grep -q 'cros-camera-ctrl'; then
        kill -HUP "$dpid" 2>/dev/null || true
    fi
    return 0
}

# Optimization: walk sysfs parent chain via string slicing and zero-fork IFS= read instead of tr/dirname subshells.
find_usb_parent_vars() {
    _fup_dir=$(readlink -f "${1}/device" 2>/dev/null || true)
    _usb_dir=""; _usb_v=""; _usb_p=""
    _i=0
    while [ "$_i" -lt 6 ] && [ -n "$_fup_dir" ] && [ "$_fup_dir" != "/" ]; do
        if [ -r "${_fup_dir}/idVendor" ] && [ -r "${_fup_dir}/idProduct" ]; then
            IFS= read -r _usb_v < "${_fup_dir}/idVendor" 2>/dev/null || _usb_v=""
            IFS= read -r _usb_p < "${_fup_dir}/idProduct" 2>/dev/null || _usb_p=""
            _usb_v=${_usb_v%"$_CR"}; _usb_p=${_usb_p%"$_CR"}
            [ -n "$_usb_v" ] && [ -n "$_usb_p" ] && { _usb_dir="$_fup_dir"; return 0; }
        fi
        case "$_fup_dir" in
            */*) _fup_dir=${_fup_dir%/*}; [ -n "$_fup_dir" ] || _fup_dir="/" ;;
            *) break ;;
        esac
        _i=$((_i + 1))
    done
    return 1
}

find_usb_parent() {
    find_usb_parent_vars "$1" || return 1
    case "$_usb_v" in *[A-Z]*) _usb_v=$(lower_ascii "$_usb_v") ;; esac
    case "$_usb_p" in *[A-Z]*) _usb_p=$(lower_ascii "$_usb_p") ;; esac
    printf '%s|%s|%s\n' "$_usb_dir" "$_usb_v" "$_usb_p"
}

apply_camera_power_quirk() {
    usb_dir="$1"
    usb_vid="${2:-}"
    usb_pid="${3:-}"
    [ -n "$usb_dir" ] || return 0
    if [ "$usb_vid" = "3277" ] && [ "$usb_pid" = "0018" ]; then
        # Align with 99-lnl-s2idle.rules: keep power/control="on" so 3277:0018 never drops/resets on resume.
        if [ -w "${usb_dir}/power/control" ]; then
            IFS= read -r _cur_c < "${usb_dir}/power/control" 2>/dev/null || _cur_c=""
            [ "$_cur_c" = "on" ] || printf 'on\n' > "${usb_dir}/power/control" 2>/dev/null || true
        fi
        return 0
    fi
    # Preserve the driver or powerd policy on all other cameras.
    return 0
}

find_camera_nodes() {
    t_vend=${1:-}
    t_prod=${2:-}
    case "$t_vend" in *[A-Z]*) t_vend=$(lower_ascii "$t_vend") ;; esac
    case "$t_prod" in *[A-Z]*) t_prod=$(lower_ascii "$t_prod") ;; esac
    rgb_list=""
    for sys_dir in "${SYSFS_ROOT}/class/video4linux/video"*; do
        [ -e "$sys_dir" ] || continue
        dev_name=${sys_dir##*/}
        dev_path="/dev/${dev_name}"
        [ -e "$dev_path" ] || continue
        # Filter metadata nodes (index != 0) before resolving USB parents to skip extra readlink forks.
        idx_str=""
        [ -r "${sys_dir}/index" ] && IFS= read -r idx_str < "${sys_dir}/index" 2>/dev/null || true
        idx_str=${idx_str%"$_CR"}
        [ -z "$idx_str" ] || [ "$idx_str" = "0" ] || continue
        find_usb_parent_vars "$sys_dir" || continue
        case "$_usb_v" in *[A-Z]*) _usb_v=$(lower_ascii "$_usb_v") ;; esac
        case "$_usb_p" in *[A-Z]*) _usb_p=$(lower_ascii "$_usb_p") ;; esac
        if [ -n "$t_vend" ] && [ -n "$t_prod" ]; then
            if [ "$_usb_v" != "$t_vend" ] || [ "$_usb_p" != "$t_prod" ]; then
                continue
            fi
        fi
        if [ -z "$t_vend$t_prod" ] && [ -e /dev/camera-internal0 ] &&
           [ ! "$dev_path" -ef /dev/camera-internal0 ]; then
            continue
        fi
        v_name=""
        [ -r "${sys_dir}/name" ] && IFS= read -r v_name < "${sys_dir}/name" 2>/dev/null || true
        case "$v_name" in
            *"IR camera"*|*"IR Camera"*|*" IR "*) continue ;;
        esac
        apply_camera_power_quirk "$_usb_dir" "$_usb_v" "$_usb_p"
        rgb_list="${rgb_list:+${rgb_list}$_NL}${dev_path}"
    done
    if [ -n "$rgb_list" ]; then
        printf '%s\n' "$rgb_list"
    fi
    return 0
}

is_held_by_other_process() {
    dev_path="$1"
    found_fd=$(find /proc/[0-9]*/fd -maxdepth 1 ! -path "/proc/$$/fd/*" -lname "$dev_path" -print -quit 2>/dev/null || true)
    [ -n "$found_fd" ]
}

apply_controls_to_node() {
    dev_path="$1"
    cfg_lines="$2"
    only_if_changed="${3:-0}"
    verbose="${4:-0}"

    q_out=$("$V4L2_BIN" query "$dev_path" 2>/dev/null) || {
        if [ "$verbose" -eq 1 ]; then
            printf '[%s] Failed to open device\n' "$dev_path" >&2
        fi
        return 1
    }

    plan=$(DEV="$dev_path" QDATA="$q_out" CDATA="$cfg_lines" awk -v only="$only_if_changed" -v verb="$verbose" '
    function norm(raw,    s, out, prev_us, i, ch) {
        s = tolower(raw)
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
        out = ""; prev_us = 0
        for (i = 1; i <= length(s); i++) {
            ch = substr(s, i, 1)
            if (ch ~ /[a-z0-9]/) { out = out ch; prev_us = 0 }
            else if (!prev_us) { out = out "_"; prev_us = 1 }
        }
        gsub(/^_+|_+$/, "", out)
        return out
    }
    function round_int(x) {
        return (x >= 0) ? int(x + 0.5) : -int(-x + 0.5)
    }
    BEGIN {
        dev = ENVIRON["DEV"]
        qdata = ENVIRON["QDATA"]
        cdata = ENVIRON["CDATA"]
        std["brightness"]                 = 9963776
        std["contrast"]                   = 9963777
        std["saturation"]                 = 9963778
        std["hue"]                        = 9963779
        std["white_balance_automatic"]    = 9963788
        std["auto_white_balance"]         = 9963788
        std["gamma"]                      = 9963792
        std["gain"]                       = 9963795
        std["power_line_frequency"]       = 9963800
        std["hue_auto"]                   = 9963801
        std["white_balance_temperature"]  = 9963802
        std["sharpness"]                  = 9963803
        std["backlight_compensation"]     = 9963804
        std["auto_exposure"]              = 10094849
        std["exposure_auto"]              = 10094849
        std["exposure_time_absolute"]     = 10094850
        std["exposure_absolute"]          = 10094850
        std["exposure_dynamic_framerate"] = 10094851
        std["exposure_auto_priority"]     = 10094851
        std["focus_absolute"]             = 10094858
        std["focus_automatic_continuous"] = 10094860
        std["focus_auto"]                 = 10094860

        alias["auto_white_balance"]     = "white_balance_automatic"
        alias["exposure_auto"]          = "auto_exposure"
        alias["exposure_absolute"]      = "exposure_time_absolute"
        alias["exposure_auto_priority"] = "exposure_dynamic_framerate"
        alias["focus_auto"]             = "focus_automatic_continuous"

        prio["power_line_frequency"] = 1
        prio["auto_exposure"] = 1
        prio["exposure_auto"] = 1
        prio["exposure_dynamic_framerate"] = 1
        prio["exposure_auto_priority"] = 1
        prio["white_balance_automatic"] = 1
        prio["auto_white_balance"] = 1
        prio["hue_auto"] = 1
        prio["focus_automatic_continuous"] = 1
        prio["focus_auto"] = 1

        nq = split(qdata, qlines, "\n")
        for (i = 1; i <= nq; i++) {
            if (qlines[i] == "") continue
            split(qlines[i], f, "|")
            qid = f[1] + 0
            nrm = norm(f[8])
            name_to_id[nrm] = qid
            h_min[qid] = f[2] + 0
            h_max[qid] = f[3] + 0
            h_step[qid] = (f[4] + 0 > 0) ? (f[4] + 0) : 1
            h_flags[qid] = f[6] + 0
            h_cur[qid] = f[7]
        }

        nc = split(cdata, clines, "\n")
        nk = 0
        for (i = 1; i <= nc; i++) {
            if (substr(clines[i], 1, 5) != "CTRL:") continue
            kv = substr(clines[i], 6)
            eq = index(kv, "=")
            if (eq == 0) continue
            ck = substr(kv, 1, eq - 1)
            cv = substr(kv, eq + 1)
            keys[++nk] = ck
            vals[ck] = cv
        }
        # Sort priority keys first, then alphabetical
        for (i = 1; i <= nk; i++) {
            for (j = i + 1; j <= nk; j++) {
                pi = (keys[i] in prio) ? 0 : 1
                pj = (keys[j] in prio) ? 0 : 1
                if (pj < pi || (pj == pi && keys[j] < keys[i])) {
                    t = keys[i]; keys[i] = keys[j]; keys[j] = t
                }
            }
        }

        for (i = 1; i <= nk; i++) {
            k = keys[i]
            spec = vals[k]
            cid = 0
            if (k in name_to_id) cid = name_to_id[k]
            else if ((k in alias) && (alias[k] in name_to_id)) cid = name_to_id[alias[k]]
            else if ((k in std) && (std[k] in h_min)) cid = std[k]

            if (cid == 0) {
                if (verb == 1) {
                    printf "ERR|[%s] Control \"%s\" is not supported by this node (run --list to see valid names)\n", dev, k
                }
                continue
            }

            gsub(/^[ \t]+|[ \t]+$/, "", spec)
            is_pct = (substr(spec, length(spec), 1) == "%")
            num_s = is_pct ? substr(spec, 1, length(spec) - 1) : spec
            gsub(/^[ \t]+|[ \t]+$/, "", num_s)
            if (num_s !~ /^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)$/) {
                if (verb == 1) {
                    printf "ERR|[%s] Invalid value \"%s\" for \"%s\"\n", dev, spec, k
                }
                continue
            }
            num_v = num_s + 0
            if (is_pct) {
                if (num_v < 0) num_v = 0
                if (num_v > 100) num_v = 100
                raw = h_min[cid] + (h_max[cid] - h_min[cid]) * (num_v / 100.0)
            } else {
                raw = num_v
            }
            clamped = round_int(raw)
            if (clamped < h_min[cid]) clamped = h_min[cid]
            if (clamped > h_max[cid]) clamped = h_max[cid]
            st = h_step[cid]
            tgt = h_min[cid] + int((clamped - h_min[cid]) / st) * st

            if (only == 1 && h_cur[cid] != "None" && (h_cur[cid] + 0) == tgt) continue
            printf "%d|%s|%s|%d|%d\n", cid, k, h_cur[cid], tgt, h_flags[cid]
        }
    }')

    [ -n "$plan" ] || return 0

    plan_msgs=$(printf '%s\n' "$plan" | sed -n 's/^ERR|//p')
    if [ -n "$plan_msgs" ]; then
        printf '%s\n' "$plan_msgs" >&2
    fi
    plan=$(printf '%s\n' "$plan" | grep -v '^ERR|' || true)
    [ -n "$plan" ] || return 0

    args=""
    old_ifs=$IFS; IFS="$_NL"; set -f
    for pline in $plan; do
        cid=${pline%%|*}
        rest=${pline#*|}
        k=${rest%%|*}
        rest=${rest#*|}
        oldv=${rest%%|*}
        rest=${rest#*|}
        tgt=${rest%%|*}
        args="${args} ${cid} ${tgt}"
    done
    set +f; IFS=$old_ifs

    # Word splitting of integer args is intentional here.
    set -f; set_out=$("$V4L2_BIN" set "$dev_path" $args 2>/dev/null || true); set +f

    if [ "$verbose" -eq 1 ]; then
        old_ifs=$IFS; IFS="$_NL"; set -f
        for pline in $plan; do
            cid=${pline%%|*}
            rest=${pline#*|}
            k=${rest%%|*}
            rest=${rest#*|}
            oldv=${rest%%|*}
            rest=${rest#*|}
            tgt=${rest%%|*}
            fl=${rest#*|}
            res_line=$(printf '%s\n' "$set_out" | awk -F'|' -v id="$cid" '$1 == id { print $2 "|" $3; exit }')
            status=${res_line%%|*}
            rval=${res_line#*|}
            if [ "$status" = "OK" ]; then
                printf '[%s] %s: %s -> %s (target=%s)\n' "$dev_path" "$k" "$oldv" "$rval" "$tgt"
            elif [ "$status" = "ERR" ]; then
                hint=""
                if [ $((fl & 16)) -ne 0 ]; then
                    hint=" (control is inactive/locked by an auto mode switch)"
                fi
                printf '[%s] Failed to set %s=%s: errno=%s%s\n' "$dev_path" "$k" "$tgt" "$rval" "$hint" >&2
            fi
        done
        set +f; IFS=$old_ifs
    fi
    return 0
}

cmd_list() {
    cfg_lines=$(load_config_lines)
    vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
    product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
    nodes=$(find_camera_nodes "$vendor" "$product")
    if [ -z "$nodes" ]; then
        nodes=$(find_camera_nodes "" "")
    fi
    if [ -z "$nodes" ]; then
        printf 'No V4L2 control-capable camera nodes found.\n'
        return 1
    fi

    old_ifs=$IFS; IFS="$_NL"; set -f
    for dev_path in $nodes; do
        set +f; IFS=$old_ifs
        printf '=== %s (USB %s:%s) ===\n' "$dev_path" "$vendor" "$product"
        q_out=$("$V4L2_BIN" query "$dev_path" 2>/dev/null || true)
        QDATA="$q_out" CDATA="$cfg_lines" awk '
        function norm(raw,    s, out, prev_us, i, ch) {
            s = tolower(raw)
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
            out = ""; prev_us = 0
            for (i = 1; i <= length(s); i++) {
                ch = substr(s, i, 1)
                if (ch ~ /[a-z0-9]/) { out = out ch; prev_us = 0 }
                else if (!prev_us) { out = out "_"; prev_us = 1 }
            }
            gsub(/^_+|_+$/, "", out)
            return out
        }
        BEGIN {
            qdata = ENVIRON["QDATA"]
            cdata = ENVIRON["CDATA"]
            alias["auto_white_balance"]     = "white_balance_automatic"
            alias["exposure_auto"]          = "auto_exposure"
            alias["exposure_absolute"]      = "exposure_time_absolute"
            alias["exposure_auto_priority"] = "exposure_dynamic_framerate"
            alias["focus_auto"]             = "focus_automatic_continuous"

            nc = split(cdata, clines, "\n")
            for (i = 1; i <= nc; i++) {
                if (substr(clines[i], 1, 5) != "CTRL:") continue
                kv = substr(clines[i], 6)
                eq = index(kv, "=")
                if (eq > 0) cfg[substr(kv, 1, eq - 1)] = substr(kv, eq + 1)
            }
            nq = split(qdata, qlines, "\n")
            for (i = 1; i <= nq; i++) {
                if (qlines[i] == "") continue
                split(qlines[i], f, "|")
                qid = f[1] + 0
                nrm = norm(f[8])
                cval = (nrm in cfg) ? cfg[nrm] : "-"
                if (cval == "-") {
                    for (ak in alias) {
                        if (alias[ak] == nrm && (ak in cfg)) { cval = cfg[ak]; break }
                    }
                }
                fl = f[6] + 0
                inact = (int(fl / 16) % 2 == 1) ? " [INACTIVE]" : ""
                printf "  %-30s (0x%08x): cur=%s  min=%s max=%s step=%s def=%s  [conf: %s]%s\n", \
                    nrm, qid, f[7], f[2], f[3], f[4], f[5], cval, inact
            }
        }'
        IFS="$_NL"; set -f
    done
    set +f; IFS=$old_ifs
    return 0
}

cmd_daemon() {
    # Security: refuse symlink lock file / stateful directory and isolate event FIFO inside 0700 mktemp dir.
    if [ -L "$LOCK_FILE" ]; then
        printf 'ERROR: Refusing symlink lock file: %s\n' "$LOCK_FILE" >&2
        return 1
    fi
    lock_dir=$(dirname -- "$LOCK_FILE")
    mkdir -p "$lock_dir"
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9; then
        return 0
    fi
    chmod 0600 "$LOCK_FILE" 2>/dev/null || true
    printf '%s\n' "$$" > "$LOCK_FILE"

    stateful_etc=$(dirname -- "$STATEFUL_CONF")
    if [ -L "$stateful_etc" ]; then
        printf 'ERROR: Refusing symlink dir: %s\n' "$stateful_etc" >&2
        return 1
    fi
    mkdir -p "$stateful_etc"

    EV_DIR=$(mktemp -d "${lock_dir}/.cros-cam-ev.XXXXXX")
    chmod 0700 "$EV_DIR"
    EV_FIFO="${EV_DIR}/events.fifo"
    mkfifo -m 0600 "$EV_FIFO"

    mon_pid=""
    burst_pid=""
    daemon_cleanup() {
        if [ -n "${mon_pid:-}" ]; then
            pkill -P "$mon_pid" 2>/dev/null || true
            kill "$mon_pid" 2>/dev/null || true
            wait "$mon_pid" 2>/dev/null || true
        fi
        if [ -n "${burst_pid:-}" ]; then
            pkill -P "$burst_pid" 2>/dev/null || true
            kill "$burst_pid" 2>/dev/null || true
            wait "$burst_pid" 2>/dev/null || true
        fi
        rm -rf -- "$EV_DIR" 2>/dev/null || true
    }
    exec 8<>"$EV_FIFO"
    trap 'daemon_cleanup' EXIT
    trap 'trap - EXIT INT TERM HUP USR1; daemon_cleanup; exit 0' INT TERM
    trap 'printf "RELOAD\n" >&8 2>/dev/null || true' HUP USR1
    cfg_lines=""
    vendor=""
    product=""
    nodes=""
    ignore_open_until=0

    # Optimization: zero-fork integer seconds from /proc/uptime instead of date/awk subprocesses.
    now_sec() {
        IFS='. ' read -r _up_s _ < /proc/uptime 2>/dev/null || _up_s=""
        [ -n "$_up_s" ] && printf '%s\n' "$_up_s" || date +%s
    }

    refresh_watches() {
        [ -n "${mon_pid:-}" ] && kill "$mon_pid" 2>/dev/null || true
        [ -n "${mon_pid:-}" ] && wait "$mon_pid" 2>/dev/null || true
        mon_pid=""

        cfg_lines=$(load_config_lines)
        vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
        product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
        nodes=$(find_camera_nodes "$vendor" "$product")
        # A missing configured module must not redirect its profile to another camera.

        ignore_open_until=$(( $(now_sec) + 1 ))
        old_ifs=$IFS; IFS="$_NL"; set -f
        for dev_path in $nodes; do
            set +f; IFS=$old_ifs
            apply_controls_to_node "$dev_path" "$cfg_lines" 1 0 || true
            IFS="$_NL"; set -f
        done
        "$V4L2_BIN" monitor "$stateful_etc" $nodes >&8 2>/dev/null &
        set +f; IFS=$old_ifs
        mon_pid=$!
    }

    refresh_watches

    while true; do
        rc=0
        IFS= read -r ev <&8 || rc=$?
        if [ "$rc" -ne 0 ]; then
            [ "$rc" -gt 128 ] && continue
            break
        fi
        case "$ev" in
            RELOAD|RESCAN)
                if [ -n "${burst_pid:-}" ]; then
                    pkill -P "$burst_pid" 2>/dev/null || true
                    kill "$burst_pid" 2>/dev/null || true
                    wait "$burst_pid" 2>/dev/null || true
                fi
                burst_pid=""
                sleep 0.1
                refresh_watches
                ;;
            OPEN)
                cur_t=$(now_sec)
                if [ "$cur_t" -le "$ignore_open_until" ]; then
                    continue
                fi
                if [ -n "${burst_pid:-}" ]; then
                    pkill -P "$burst_pid" 2>/dev/null || true
                    kill "$burst_pid" 2>/dev/null || true
                    wait "$burst_pid" 2>/dev/null || true
                fi
                (
                    sleep 0.20 && printf 'BURST\n' >&8 2>/dev/null || exit 0
                    sleep 0.40 && printf 'BURST\n' >&8 2>/dev/null || exit 0
                    sleep 0.60 && printf 'BURST\n' >&8 2>/dev/null || exit 0
                ) &
                burst_pid=$!
                ;;
            BURST)
                ignore_open_until=$(( $(now_sec) + 1 ))
                old_ifs=$IFS; IFS="$_NL"; set -f
                for dev_path in $nodes; do
                    set +f; IFS=$old_ifs
                    if is_held_by_other_process "$dev_path"; then
                        apply_controls_to_node "$dev_path" "$cfg_lines" 1 0 || true
                    fi
                    IFS="$_NL"; set -f
                done
                set +f; IFS=$old_ifs
                ;;
        esac
    done
    return 0
}

case "${1:-}" in
    ""|--apply)
        cfg_lines=$(load_config_lines)
        vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
        product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
        nodes=$(find_camera_nodes "$vendor" "$product")
        [ -n "$nodes" ] || { echo "No matching camera" >&2; exit 1; }
        old_ifs=$IFS; IFS="$_NL"; set -f
        for dev_path in $nodes; do
            set +f; IFS=$old_ifs
            apply_controls_to_node "$dev_path" "$cfg_lines" 0 1 || true
            IFS="$_NL"; set -f
        done
        set +f; IFS=$old_ifs
        notify_daemon
        exit 0
        ;;
    --list)
        cmd_list
        exit $?
        ;;
    --reset)
        for ov in "$RUNTIME_CONF" "$STATEFUL_CONF"; do
            if [ -L "$ov" ]; then
                printf 'Refusing symlink override path: %s\n' "$ov" >&2
                exit 1
            fi
            if [ -e "$ov" ]; then
                rm -f -- "$ov"
                printf 'Removed overrides in %s.\n' "$ov"
            fi
        done
        cfg_lines=$(load_config_lines)
        vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
        product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
        nodes=$(find_camera_nodes "$vendor" "$product")
        [ -n "$nodes" ] || { echo "No matching camera" >&2; exit 1; }
        old_ifs=$IFS; IFS="$_NL"; set -f
        for dev_path in $nodes; do
            set +f; IFS=$old_ifs
            apply_controls_to_node "$dev_path" "$cfg_lines" 0 1 || true
            IFS="$_NL"; set -f
        done
        set +f; IFS=$old_ifs
        notify_daemon
        exit 0
        ;;
    --set)
        shift
        persist_save=0
        ov_lines=""
        set -- "$@"
        for item in "$@"; do
            if [ "$item" = "--save" ]; then
                persist_save=1
                continue
            fi
            case "$item" in
                *=*)
                    k=${item%%=*}
                    v=${item#*=}
                    nk=$(normalize_name "$k")
                    cv=$(printf '%s' "$v" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
                    if [ -z "$nk" ] || has_control_chars "$cv"; then
                        printf 'Invalid override item: %s\n' "$item" >&2
                        exit 1
                    fi
                    ov_lines="${ov_lines:+${ov_lines}$_NL}${nk}=${cv}"
                    ;;
                *)
                    printf 'Invalid override argument (expected key=value): %s\n' "$item" >&2
                    exit 1
                    ;;
            esac
        done
        if [ -z "$ov_lines" ]; then
            printf 'Usage: cros-camera-ctrl --set [--save] key1=val1 [key2=val2 ...]\n' >&2
            exit 1
        fi

        cfg_lines=$(load_config_lines)
        vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
        product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
        ov_cfg=$(printf '%s\n' "$ov_lines" | sed 's/^/CTRL:/')
        nodes=$(find_camera_nodes "$vendor" "$product")
        [ -n "$nodes" ] || { echo "No matching camera" >&2; exit 1; }
        old_ifs=$IFS; IFS="$_NL"; set -f
        for dev_path in $nodes; do
            set +f; IFS=$old_ifs
            apply_controls_to_node "$dev_path" "$ov_cfg" 0 1 || true
            IFS="$_NL"; set -f
        done
        set +f; IFS=$old_ifs

        target_conf="$RUNTIME_CONF"
        [ "$persist_save" -eq 1 ] && target_conf="$STATEFUL_CONF"
        old_ifs=$IFS
        IFS='
'
        set -f
        set -- $ov_lines
        set +f
        IFS=$old_ifs
        save_overrides "$target_conf" "$@"
        notify_daemon
        exit 0
        ;;
    --daemon)
        cmd_daemon
        exit $?
        ;;
    *)
        usage
        exit 0
        ;;
esac
CTRLEOF
    atomic_install_file "$tmp_ctrl" "${ROOT}/usr/bin/cros-camera-ctrl" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"

    tmp_cinit="${WORK_DIR}/cros-camera-ctrl.conf"
    cat > "$tmp_cinit" <<'INITEOF'
description "Persistent V4L2 camera property daemon for Brunch ChromeOS"
author "brunch-patch"

start on started system-services or started cros-camera
stop on stopping system-services

respawn
respawn limit 10 30

env PATH="/usr/sbin:/usr/bin:/sbin:/bin"

exec /usr/bin/cros-camera-ctrl --daemon
INITEOF
    atomic_install_file "$tmp_cinit" "${ROOT}/etc/init/cros-camera-ctrl.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0"
}

run_tests() {
    err=0
    [ -f "${ROOT}/etc/camera/feature_profile.json" ] || err=1
    [ -f "${ROOT}/etc/camera/effects_config.json" ] || err=1
    [ -f "${ROOT}/etc/udev/rules.d/99-x1607ca-hide-ir-camera.rules" ] || err=1
    [ -x "${ROOT}/usr/sbin/cros-camera-v4l2" ] || err=1
    [ -x "${ROOT}/usr/bin/cros-camera-ctrl" ] || err=1
    grep -q 'SECCOMP_POLICY_FILE' "${ROOT}/etc/init/cros-camera.conf" 2>/dev/null || err=1
    return "$err"
}

if [ "$ACTION" = "test" ]; then
    run_tests
    exit $?
fi

if [ "$LIVE" -eq 1 ]; then
    if awk '$5 == "/" && $6 ~ /(^|,)ro(,|$)/ { found=1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
        run_priv mount -o remount,rw /
        REMOUNTED_RO=1
    fi
fi

# Prefer the exact-version bundle staged by update --rex-lib.
platform=$(sed -n 's/^CHROMEOS_RELEASE_VERSION=//p' "$ROOT/etc/lsb-release" 2>/dev/null || true)
case "$platform" in
    ''|*[!0-9.]*) ;;
    *)
        candidate="$ROOTC/packages/rex-camera-$platform"
        if [ -d "$candidate" ] && [ ! -L "$candidate" ] &&
           grep -Fqx "DONOR_PLATFORM=$platform" "$candidate/donor_meta.env"; then
            DONOR_CACHE=$candidate
        fi
        ;;
esac

verify_and_install_camera_stack
patch_cros_camera_disable_angle_default
patch_libcros_camera_effects_gpu_api
configure_camera_feature_profile
harden_cros_camera_sandbox
install_ir_camera_udev
install_camera_ctrl_tools

# Install acceleration after the working USB HAL and effects configuration.
ensure_workdir
install_npu_module
if [ -f "$DONOR_CACHE/npu.tar.gz" ]; then
    target_version=$(sed -n 's/^CHROMEOS_RELEASE_VERSION=//p' "$ROOT/etc/lsb-release")
    if [ -n "$target_version" ] && grep -Fqx "DONOR_PLATFORM=$target_version" "$DONOR_CACHE/donor_meta.env"; then
        rex_helper="$SCRIPT_DIR/packages/rex-assets.inc"
        if [ ! -e "$rex_helper" ] && [ ! -L "$rex_helper" ]; then rex_helper="$ROOTC/packages/rex-assets.inc"; fi
        [ -f "$rex_helper" ] && [ ! -L "$rex_helper" ] || { echo "Invalid Rex helper: $rex_helper" >&2; exit 1; }
        . "$rex_helper"
        if ! rex_assets_present "${ROOT:-/}"; then
            mkdir -p "$WORK_DIR/rex-npu"
            tar -xzf "$DONOR_CACHE/npu.tar.gz" -C "$WORK_DIR/rex-npu"
            rex_install_assets "$WORK_DIR/rex-npu" "${ROOT:-/}" || exit 1
        fi
    fi
fi

if [ "$LIVE" -eq 1 ]; then
    if command -v udevadm >/dev/null 2>&1; then
        run_priv udevadm control --reload-rules 2>/dev/null || true
        run_priv udevadm trigger --action=change --subsystem-match=usb --attr-match=idVendor=3277 --attr-match=idProduct=0018 2>/dev/null || true
    fi
    if command -v initctl >/dev/null 2>&1; then
        run_priv initctl reload-configuration 2>/dev/null || true
        if [ "$NEED_CAM_RESTART" -eq 1 ]; then
            run_priv initctl stop cros-camera >/dev/null 2>&1 || true
            run_priv initctl start cros-camera >/dev/null 2>&1 || true
        elif [ "$NEED_CAM_RESTART" -eq 2 ]; then
            run_priv initctl start cros-camera >/dev/null 2>&1 || run_priv initctl restart cros-camera >/dev/null 2>&1 || true
        fi
        run_priv initctl stop cros-camera-ctrl 2>/dev/null || true
        run_priv initctl start cros-camera-ctrl 2>/dev/null || true
    fi
    run_tests || mark_err 16
fi

exit "$ret"
