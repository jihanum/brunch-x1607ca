#!/bin/sh
# 02-gpu-vulkan.sh
# Patch 2: Enable Native Mesa ANV Vulkan, DrDC, Raw Draw, Skia Graphite & TreesInViz
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
resolve_rootc() {
    if [ -n "${BRUNCH_ROOTC:-}" ] && [ -d "${BRUNCH_ROOTC}/patches" ]; then
        printf '%s\n' "${BRUNCH_ROOTC%/}"; return 0
    fi
    if [ -d /rootc/patches ]; then printf '/rootc\n'; return 0; fi
    parent_dir=$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd -P)
    printf '%s\n' "$parent_dir"
}
ROOTC=$(resolve_rootc)

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
    [ "$ROOT" = "" ] && LIVE=1 || LIVE=0
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE=0
else
    ROOT=""
    LIVE=1
fi

ACTION="apply"
BACKUP_RESTORE=""
EXPERIMENTAL_COMP=0

while [ $# -gt 0 ]; do
    case "$1" in
        --test)
            ACTION="test"
            ;;
        --experimental-full-compositor)
            EXPERIMENTAL_COMP=1
            ;;
        --rollback)
            ACTION="rollback"
            if [ $# -ge 2 ] && [ -d "$2" ]; then
                shift
                BACKUP_RESTORE="$1"
            fi
            ;;
        *)
            ;;
    esac
    shift
done

WORK_DIR=""
cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

restore_selinux() {
    dst="$1"
    ref="$2"
    ctx="$3"
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon --reference="$ref" "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
    fi
    return 0
}

find_latest_backup_dir() {
    latest=""
    max_n=0
    for d in "${ROOTC}/backup"*; do
        [ -d "$d" ] || continue
        num=${d#"${ROOTC}/backup"}
        case "$num" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$num" -gt "$max_n" ]; then
            max_n="$num"
            latest="$d"
        fi
    done
    printf '%s\n' "$latest"
}

rollback_gpu_flags() {
    bdir="$BACKUP_RESTORE"
    [ -n "$bdir" ] || bdir=$(find_latest_backup_dir)
    if [ -z "$bdir" ] || [ ! -f "${bdir}/etc/chrome_dev.conf" ]; then
        printf 'ERROR: Backup chrome_dev.conf not found in %s\n' "${bdir:-<none>}" >&2
        exit 1
    fi
    dst_conf="${ROOT}/etc/chrome_dev.conf"
    [ ! -L "$dst_conf" ] || { printf 'ERROR: Refusing symlink %s\n' "$dst_conf" >&2; exit 1; }
    tmp_dst="${ROOT}/etc/.chrome_dev.conf.rollback.$$"
    run_priv cp -f -- "${bdir}/etc/chrome_dev.conf" "$tmp_dst"
    run_priv chown 0:0 "$tmp_dst"
    run_priv chmod 0644 "$tmp_dst"
    run_priv mv -f -- "$tmp_dst" "$dst_conf"
    restore_selinux "$dst_conf" "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"
    printf 'Rolled back %s from %s/etc/chrome_dev.conf\n' "$dst_conf" "$bdir"
}

apply_gpu_flags() {
    [ -d /tmp ] || run_priv mkdir -p -- /tmp
    conf="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$conf" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$conf" >&2
        exit 1
    fi

    WORK_DIR=$(mktemp -d /tmp/patch02-gpu.XXXXXX)
    chmod 0700 "$WORK_DIR"
    tmp_conf="${WORK_DIR}/chrome_dev.conf"

    if [ -f "$conf" ]; then
        awk '
            /^# --- PATCH02_GPU_START ---$/ { skip = 1; next }
            /^# --- PATCH02_GPU_END ---$/ { skip = 0; next }
            # Remove broken quotes or unstable underlay strategy
            /^--enable-hardware-overlays=/ { next }
            !skip { print }
        ' "$conf" > "$tmp_conf"
    else
        : > "$tmp_conf"
    fi

    if [ "$EXPERIMENTAL_COMP" -eq 1 ]; then
        # Experimental full compositor path for native Tiger Lake volteer (without mesa-lnl GL shim)
        cat >> "$tmp_conf" <<'GPU_EXP_EOF'
# --- PATCH02_GPU_START ---
--ignore-gpu-blocklist
--enable-gpu-rasterization
--enable-zero-copy
--enable-native-gpu-memory-buffers
--enable-hardware-overlays=single-fullscreen,single-on-top
--use-vulkan=native
--enable-skia-graphite
--enable-features=Vulkan,EnableDrDc,RawDraw,SkiaGraphite,TreesInViz,CanvasOopRasterization
--disable-features=VulkanFromANGLE,DefaultANGLEVulkan
# --- PATCH02_GPU_END ---
GPU_EXP_EOF
    else
        # Safe Hybrid GL-Skia + Native Mesa ANV Vulkan path (prevents SharedImage SkSurface white-screen under mesa-lnl/minigbm)
        cat >> "$tmp_conf" <<'GPU_EOF'
# --- PATCH02_GPU_START ---
--ignore-gpu-blocklist
--enable-gpu-rasterization
--enable-zero-copy
--enable-native-gpu-memory-buffers
--enable-hardware-overlays=single-fullscreen,single-on-top
--use-vulkan=native
--gr-context-type=gl
--disable-vulkan-surface
--enable-features=Vulkan,CanvasOopRasterization
--disable-features=VulkanFromANGLE,DefaultANGLEVulkan,RawDraw,SkiaGraphite,TreesInViz
# --- PATCH02_GPU_END ---
GPU_EOF
    fi

    chmod 0644 "$tmp_conf"
    dst_tmp="${ROOT}/etc/.chrome_dev.conf.patch02.$$"
    run_priv cp -f -- "$tmp_conf" "$dst_tmp"
    run_priv chown 0:0 "$dst_tmp"
    run_priv chmod 0644 "$dst_tmp"
    run_priv mv -f -- "$dst_tmp" "$conf"
    restore_selinux "$conf" "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"
}

run_live_tests() {
    printf '=== [02-gpu-vulkan] Non-Disruptive Live Verification ===\n'
    err=0

    # 1. Verify Mesa Intel ANV Vulkan ICD JSON & library resolution
    icd_found=0
    for icd in "${ROOT}/usr/share/vulkan/icd.d/intel_icd."*.json; do
        [ -f "$icd" ] && [ ! -L "$icd" ] || continue
        icd_found=1
        lib_path=$(awk -F'"' '/"library_path"/ { print $4; exit }' "$icd")
        case "$lib_path" in
            /*) full_lib="${ROOT}${lib_path}" ;;
            *)  full_lib="${ROOT}/usr/lib64/${lib_path}" ;;
        esac
        if [ ! -f "$full_lib" ]; then
            printf '[FAIL] Vulkan ICD %s points to missing library %s\n' "$icd" "$full_lib" >&2
            err=1
        else
            missing_vk=$(ldd "$full_lib" 2>&1 | grep 'not found' || true)
            if [ -n "$missing_vk" ]; then
                printf '[FAIL] Unresolved dependencies in %s:\n%s\n' "$full_lib" "$missing_vk" >&2
                err=1
            else
                printf '[PASS] Vulkan ICD %s -> %s (ldd 0 missing deps)\n' "$icd" "$full_lib"
            fi
        fi
    done

    if [ "$icd_found" -eq 0 ]; then
        printf '[FAIL] No intel_icd.*.json found under %s/usr/share/vulkan/icd.d/\n' "$ROOT" >&2
        err=1
    fi

    # 2. Verify Vulkan loader (/usr/lib64/libvulkan.so.1)
    if [ -e "${ROOT}/usr/lib64/libvulkan.so.1" ]; then
        unres_ldr=$(ldd "${ROOT}/usr/lib64/libvulkan.so.1" 2>&1 | grep 'not found' || true)
        if [ -n "$unres_ldr" ]; then
            printf '[FAIL] libvulkan.so.1 has unresolved symbols:\n%s\n' "$unres_ldr" >&2
            err=1
        else
            printf '[PASS] Vulkan loader verified: %s/usr/lib64/libvulkan.so.1\n' "$ROOT"
        fi
    else
        printf '[FAIL] Vulkan loader libvulkan.so.1 missing\n' >&2
        err=1
    fi

    # 3. Validate /etc/chrome_dev.conf flag formatting & required GPU features
    conf="${ROOT}/etc/chrome_dev.conf"
    bad_fmt=$(awk '
        /^[[:space:]]*(#|$)/ { next }
        !/^--[A-Za-z0-9_.-]+(=[^[:space:]"]+)?$/ { print NR ":" $0 }
    ' "$conf")
    if [ -n "$bad_fmt" ]; then
        printf '[FAIL] Invalid flag lines in %s:\n%s\n' "$conf" "$bad_fmt" >&2
        err=1
    else
        printf '[PASS] %s formatting validated (0 invalid/quoted lines)\n' "$conf"
    fi

    if [ "$EXPERIMENTAL_COMP" -eq 1 ]; then
        req_toks="--use-vulkan=native --enable-skia-graphite Vulkan EnableDrDc RawDraw SkiaGraphite TreesInViz VulkanFromANGLE"
    else
        req_toks="--use-vulkan=native --gr-context-type=gl --disable-vulkan-surface Vulkan CanvasOopRasterization VulkanFromANGLE"
        if grep -qE '^[[:space:]]*--enable-skia-graphite$' "$conf"; then
            printf '[FAIL] --enable-skia-graphite present in safe mode\n' >&2
            err=1
        else
            printf '[PASS] Confirmed --enable-skia-graphite disabled in safe hybrid Vulkan mode\n'
        fi
    fi

    for gpu_tok in $req_toks
    do
        if grep -qF -- "$gpu_tok" "$conf"; then
            printf '[PASS] Verified GPU token in chrome_dev.conf: %s\n' "$gpu_tok"
        else
            printf '[FAIL] Missing GPU token in chrome_dev.conf: %s\n' "$gpu_tok" >&2
            err=1
        fi
    done

    bdir=$(find_latest_backup_dir)
    printf '[INFO] VT2 Rollback Ready (if needed after manual UI restart): sudo cp -f "%s/etc/chrome_dev.conf" /etc/chrome_dev.conf\n' "${bdir:-${ROOTC}/backup1}"
    return "$err"
}

if [ "$ACTION" = "rollback" ]; then
    rollback_gpu_flags
    exit 0
fi

if [ "$ACTION" = "test" ]; then
    run_live_tests
    exit $?
fi

apply_gpu_flags

if [ "$LIVE" -eq 1 ]; then
    run_live_tests
fi
