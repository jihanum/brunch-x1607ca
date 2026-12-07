#!/bin/sh
# 02-gpu-vulkan.sh
# Patch 2: Enable Native Mesa ANV Vulkan, DrDC, Raw Draw, Skia Graphite & TreesInViz
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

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
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    [ -z "$ROOT" ] && LIVE=1 || LIVE=0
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
            if [ $# -ge 2 ]; then
                case "$2" in
                    --*) ;;
                    *)
                        if [ ! -d "$2" ] || [ -L "$2" ]; then
                            printf 'ERROR: Invalid rollback directory %s\n' "$2" >&2
                            exit 1
                        fi
                        shift
                        BACKUP_RESTORE="$1"
                        ;;
                esac
            fi
            ;;
        *)
            ;;
    esac
    shift
done

WORK_DIR=""
STAGING_TMP=""
run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

cleanup() {
    if [ -n "${STAGING_TMP:-}" ] && [ -e "$STAGING_TMP" ]; then
        run_priv rm -f -- "$STAGING_TMP" 2>/dev/null || true
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

restore_selinux() {
    _rs_dst="$1"
    _rs_ref="$2"
    _rs_ctx="$3"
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

atomic_install_file() {
    src="$1"
    _ai_dst="$2"
    mode="$3"
    ref="$4"
    ctx="$5"
    if [ -L "$_ai_dst" ] || [ -d "$_ai_dst" ]; then
        printf 'ERROR: Refusing symlink/directory target %s\n' "$_ai_dst" >&2
        exit 1
    fi
    d_dir=$(dirname -- "$_ai_dst")
    d_base=$(basename -- "$_ai_dst")
    run_priv mkdir -p -- "$d_dir"
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX")
    run_priv cp -f -- "$src" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod "$mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref" "$ctx"
    run_priv mv -f -- "$STAGING_TMP" "$_ai_dst"
    STAGING_TMP=""
}

find_latest_backup_dir() {
    latest=""
    max_n=-1
    for d in "${ROOTC}/backup"*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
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
    if [ -z "$bdir" ] || [ ! -f "${bdir}/etc/chrome_dev.conf" ] || [ -L "${bdir}/etc/chrome_dev.conf" ]; then
        printf 'ERROR: Valid backup chrome_dev.conf not found in %s\n' "${bdir:-<none>}" >&2
        exit 1
    fi
    dst_conf="${ROOT}/etc/chrome_dev.conf"
    atomic_install_file "${bdir}/etc/chrome_dev.conf" "$dst_conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    printf 'Rolled back %s from %s/etc/chrome_dev.conf\n' "$dst_conf" "$bdir"
}

apply_gpu_flags() {
    [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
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
            /^--enable-hardware-overlays=/ { next }
            !skip { print }
        ' "$conf" > "$tmp_conf"
    else
        : > "$tmp_conf"
    fi

    if [ "$EXPERIMENTAL_COMP" -eq 1 ]; then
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

    atomic_install_file "$tmp_conf" "$conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
}

check_elf_deps() {
    target_bin="$1"
    ld_so="${ROOT}/lib64/ld-linux-x86-64.so.2"
    lib_search="${ROOT}/usr/lib64:${ROOT}/lib64"
    if [ ! -x "$ld_so" ]; then
        printf '[FAIL] Dynamic linker %s missing or not executable\n' "$ld_so" >&2
        return 1
    fi
    if ! out=$(LD_TRACE_LOADED_OBJECTS=1 LD_BIND_NOW=1 "$ld_so" --library-path "$lib_search" "$target_bin" 2>&1); then
        printf '[FAIL] Loader inspection failed for %s: %s\n' "$target_bin" "$out" >&2
        return 1
    fi
    if [ -z "$out" ]; then
        printf '[FAIL] Empty loader output for %s\n' "$target_bin" >&2
        return 1
    fi
    bad=$(printf '%s\n' "$out" | grep -E 'not found|undefined symbol|cannot open|error' || true)
    if [ -n "$bad" ]; then
        printf '[FAIL] Unresolved dependencies in %s:\n%s\n' "$target_bin" "$bad" >&2
        return 1
    fi
    return 0
}

check_feature_token() {
    conf_file="$1"
    prefix="$2"
    tok="$3"
    awk -v pfx="$prefix" -v t="$tok" '
        index($0, pfx) == 1 {
            s = "," substr($0, length(pfx) + 1) ","
            if (index(s, "," t ",") > 0) { found = 1; exit 0 }
        }
        END { exit (found ? 0 : 1) }
    ' "$conf_file"
}

run_live_tests() {
    printf '=== [02-gpu-vulkan] Non-Disruptive Live Verification ===\n'
    err=0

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
        elif check_elf_deps "$full_lib"; then
            printf '[PASS] Vulkan ICD %s -> %s (0 missing deps)\n' "$icd" "$full_lib"
        else
            err=1
        fi
    done

    if [ "$icd_found" -eq 0 ]; then
        printf '[FAIL] No intel_icd.*.json found under %s/usr/share/vulkan/icd.d/\n' "$ROOT" >&2
        err=1
    fi

    if [ -e "${ROOT}/usr/lib64/libvulkan.so.1" ]; then
        if check_elf_deps "${ROOT}/usr/lib64/libvulkan.so.1"; then
            printf '[PASS] Vulkan loader verified: %s/usr/lib64/libvulkan.so.1\n' "$ROOT"
        else
            err=1
        fi
    else
        printf '[FAIL] Vulkan loader libvulkan.so.1 missing\n' >&2
        err=1
    fi

    conf="${ROOT}/etc/chrome_dev.conf"
    if [ ! -f "$conf" ] || [ -L "$conf" ]; then
        printf '[FAIL] %s missing or is symlink\n' "$conf" >&2
        return 1
    fi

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
        req_lines="--use-vulkan=native --enable-skia-graphite"
        req_en="Vulkan EnableDrDc RawDraw SkiaGraphite TreesInViz"
        req_dis="VulkanFromANGLE"
    else
        req_lines="--use-vulkan=native --gr-context-type=gl --disable-vulkan-surface"
        req_en="Vulkan CanvasOopRasterization"
        req_dis="VulkanFromANGLE"
        if grep -qFx -- "--enable-skia-graphite" "$conf"; then
            printf '[FAIL] --enable-skia-graphite present in safe mode\n' >&2
            err=1
        else
            printf '[PASS] Confirmed --enable-skia-graphite disabled in safe hybrid Vulkan mode\n'
        fi
    fi

    for fline in $req_lines; do
        if grep -qFx -- "$fline" "$conf"; then
            printf '[PASS] Verified GPU flag line: %s\n' "$fline"
        else
            printf '[FAIL] Missing GPU flag line: %s\n' "$fline" >&2
            err=1
        fi
    done
    for etok in $req_en; do
        if check_feature_token "$conf" "--enable-features=" "$etok"; then
            printf '[PASS] Verified enabled GPU feature: %s\n' "$etok"
        else
            printf '[FAIL] Missing enabled GPU feature: %s\n' "$etok" >&2
            err=1
        fi
    done
    for dtok in $req_dis; do
        if check_feature_token "$conf" "--disable-features=" "$dtok"; then
            printf '[PASS] Verified disabled GPU feature: %s\n' "$dtok"
        else
            printf '[FAIL] Missing disabled GPU feature: %s\n' "$dtok" >&2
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
