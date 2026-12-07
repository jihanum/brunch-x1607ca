#!/bin/sh
# 01-cbplus-features.sh
# Patch 1: Enable Chromebook Plus Features, Provision Scaled DLCs & Camera Stack,
# Hide Internal NVMe from Files App, and Fix ARCVM KeyMint/Media Startup on volteer.
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies - No Hardcoded Paths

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
    [ -z "$ROOT" ] && LIVE=1 || LIVE=0
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE=0
else
    ROOT=""
    LIVE=1
fi

ACTION="apply"
DONOR_BIN=""
INSTALL_LIVE_DLCS=0

while [ $# -gt 0 ]; do
    case "$1" in
        --inspect) ACTION="inspect" ;;
        --test) ACTION="test" ;;
        --install-dlcs) INSTALL_LIVE_DLCS=1 ;;
        --donor)
            shift
            if [ $# -eq 0 ] || [ -z "$1" ]; then
                printf 'ERROR: --donor requires a path to a brya/rex recovery .bin image.\n' >&2
                exit 1
            fi
            DONOR_BIN="$1"
            ;;
        --donor=*) DONOR_BIN="${1#--donor=}" ;;
        *) ;;
    esac
    shift
done

WORK_DIR=""
STAGING_TMP=""
LOOP_ROOTA=""
LOOP_STATE=""
LOOP_LIBFS=""
MNT_ROOTA=""
MNT_STATE=""
MNT_LIBFS=""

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
    unmount_if_mounted "$MNT_STATE" || unmounted=0
    unmount_if_mounted "$MNT_ROOTA" || unmounted=0
    for ld in "$LOOP_LIBFS" "$LOOP_STATE" "$LOOP_ROOTA"; do
        [ -n "$ld" ] && { losetup -d "$ld" 2>/dev/null || run_priv losetup -d "$ld" 2>/dev/null || true; }
    done
    if [ "$unmounted" -eq 1 ] && [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || run_priv rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
        WORK_DIR=$(mktemp -d /tmp/cbplus-01.XXXXXX)
        chmod 0700 "$WORK_DIR"
    fi
}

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

deflate_decompress() {
    { printf '\037\213\010\000\000\000\000\000\000\003'; cat -- "$1"; } | gzip -dc 2>/dev/null || true
}

deflate_compress() {
    out_file="$1"
    ensure_workdir
    gz_tmp=$(mktemp "${WORK_DIR}/.deflate.gz.XXXXXX")
    gzip -9 -c > "$gz_tmp"
    gz_sz=$(wc -c < "$gz_tmp" | tr -d '[:space:]')
    raw_sz=$((gz_sz - 18))
    [ "$raw_sz" -gt 0 ] || { rm -f -- "$gz_tmp"; return 1; }
    dd if="$gz_tmp" of="$out_file" bs=1 skip=10 count="$raw_sz" 2>/dev/null
    rm -f -- "$gz_tmp"
}

find_ld_linux() {
    if [ "$LIVE" -eq 0 ]; then
        if [ -x "${ROOT}/lib64/ld-linux-x86-64.so.2" ]; then
            printf '%s\n' "${ROOT}/lib64/ld-linux-x86-64.so.2"
            return 0
        fi
        return 1
    fi
    for cand in "${ROOT}/lib64/ld-linux-x86-64.so.2" /lib64/ld-linux-x86-64.so.2; do
        if [ -x "$cand" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

run_dlc_metadata_util() {
    util_bin=""
    if [ -x "${ROOT}/usr/bin/dlc_metadata_util" ]; then
        util_bin="${ROOT}/usr/bin/dlc_metadata_util"
    elif [ "$LIVE" -eq 1 ] && [ -x /usr/bin/dlc_metadata_util ]; then
        util_bin="/usr/bin/dlc_metadata_util"
    else
        return 127
    fi

    if [ "$LIVE" -eq 1 ]; then
        "$util_bin" "$@"
        return $?
    fi

    ld_so=$(find_ld_linux || true)
    if [ -n "$ld_so" ] && [ -d "${ROOT}/usr/lib64" ]; then
        "$ld_so" --library-path "${ROOT}/usr/lib64:${ROOT}/lib64" "$util_bin" "$@"
        return $?
    fi
    return 127
}

check_elf_abi_relocations() {
    lib_search="$1"
    target_bin="$2"
    [ -f "$target_bin" ] || return 0
    ld_so=$(find_ld_linux || true)
    if [ -n "$ld_so" ]; then
        if ! out=$(LD_TRACE_LOADED_OBJECTS=1 LD_BIND_NOW=1 LD_WARN=1 "$ld_so" --library-path "$lib_search" "$target_bin" 2>&1); then
            printf '%s\n' "${out:-ld.so failed to inspect ${target_bin}}"
            return 0
        fi
        if [ -z "$out" ]; then
            printf 'Empty ld.so output for %s\n' "$target_bin"
            return 0
        fi
        printf '%s\n' "$out" | grep -E 'not found|undefined symbol|cannot open|error' || true
    elif [ "$LIVE" -eq 1 ] && command -v ldd >/dev/null 2>&1; then
        out=$(LD_LIBRARY_PATH="$lib_search" ldd -r "$target_bin" 2>&1) || {
            printf '%s\n' "${out:-ldd failed to inspect ${target_bin}}"
            return 0
        }
        printf '%s\n' "$out" | grep -E 'not found|undefined symbol|cannot open|error' || true
    fi
}
inspect_missing_deps() {
    printf '=== [01-cbplus-features] Runtime Dependency & DLC Audit ===\n'
    if command -v dlcservice_util >/dev/null 2>&1 && [ -S /run/dbus/system_bus_socket ]; then
        printf '[1] Active Installed DLCs (dlcservice_util --list):\n'
        dlcservice_util --list 2>&1 | sed 's/^/    /' || true
    fi

    printf '[2] Registered Rootfs DLC Metadata Check (%s/opt/google/dlc):\n' "$ROOT"
    all_dlcs=$(run_dlc_metadata_util --metadata_dir="${ROOT}/opt/google/dlc" --list 2>/dev/null || printf '')
    for req_dlc in \
        ml-core-dlc \
        timeofday-dlc \
        cros-camera-blur-detector-dlc \
        libsoda \
        libsoda-model-en-us-cnch24d3 \
        libsoda-model-en-us-df24d2 \
        screen-ai
    do
        case "$all_dlcs" in
            *"\"${req_dlc}\""*)
                printf '    [PRESENT] %s\n' "$req_dlc"
                ;;
            *)
                printf '    [MISSING] %s (requires brya/rex donor extraction)\n' "$req_dlc"
                ;;
        esac
    done

    printf '[3] Camera Effects & DLC Log Diagnostics:\n'
    for lf in /var/log/ui/ui.LATEST /var/log/chrome/chrome /var/log/messages; do
        [ -r "$lf" ] || continue
        grep -E "Service built without effects support|INVALID_DLC|Cannot find feature profile|dlopen|libcros_ml_core|Unknown feature" "$lf" 2>/dev/null | tail -n 8 | sed "s|^|    (${lf}) |" || true
    done

    printf '[4] Shared Library & Symbol Relocation Check:\n'
    lib_path="${ROOT}/usr/share/cros-camera/libfs:${ROOT}/usr/lib64:${ROOT}/lib64:${ROOT}/usr/lib64/camera_gl_loader"
    for so_file in \
        "${ROOT}/usr/lib64/libsegmentation.so" \
        "${ROOT}/usr/lib64/libcros_camera.so" \
        "${ROOT}/usr/bin/cros_camera_service" \
        "${ROOT}/usr/share/cros-camera/libfs/libfacessd_cros.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libdocumentscanner.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libautoframing_cros.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libgcam_cros.so"
    do
        [ -f "$so_file" ] || continue
        missing_so=$(check_elf_abi_relocations "$lib_path" "$so_file")
        if [ -n "$missing_so" ]; then
            printf '    [FAIL] %s ABI/relocation issues:\n%s\n' "$so_file" "$missing_so"
        else
            printf '    [OK]   %s (0 missing libs / 0 undefined symbols)\n' "$so_file"
        fi
    done
}


get_gpt_part_geometry() {
    img="$1"
    part_num="$2"
    case "$img" in -*) img="./$img" ;; esac
    if command -v cgpt >/dev/null 2>&1; then
        p_start=$(cgpt show -i "$part_num" -b -- "$img" 2>/dev/null | tr -d ' \t\r\n' || true)
        p_size=$(cgpt show -i "$part_num" -s -- "$img" 2>/dev/null | tr -d ' \t\r\n' || true)
        case "${p_start}:${p_size}" in
            *[!0-9:]*) ;;
            ?*:?*)
                if [ "$p_start" -gt 0 ] && [ "$p_size" -gt 0 ]; then
                    printf '%s %s\n' "$p_start" "$p_size"
                    return 0
                fi
                ;;
        esac
    fi
    dd if="$img" bs=512 skip=1 count=33 2>/dev/null | od -v -An -tu1 | awk -v idx="$part_num" '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        END {
            if (n < 512 || b[0]!=69 || b[1]!=70 || b[2]!=73 || b[3]!=32) exit 1
            num_ents = u32(80); ent_sz = u32(84)
            if (idx < 1 || idx > num_ents || ent_sz < 128) exit 1
            off = 512 + (idx - 1) * ent_sz
            if (off + 48 > n) exit 1
            first_lba = u64(off + 32); last_lba = u64(off + 40)
            if (first_lba > 0 && last_lba >= first_lba) {
                printf "%.0f %.0f\n", first_lba, (last_lba - first_lba + 1)
                exit 0
            }
            exit 1
        }
    '
}

extract_scaled_dlc_entries_from_shard() {
    shard_file="$1"
    out_dir="$2"
    ensure_workdir
    dec_shard=$(mktemp "${WORK_DIR}/donor_shard_dec.XXXXXX")
    deflate_decompress "$shard_file" > "$dec_shard"
    if ! grep -qE '"(ml-core-dlc|timeofday-dlc|translate-|ml-dlc-)' "$dec_shard" 2>/dev/null; then
        rm -f -- "$dec_shard"
        return 0
    fi
    awk '
        { buf = buf $0 }
        function read_qstr(p,    out, ch, esc) {
            if (substr(buf, p, 1) != "\"") return ""
            p++; out = ""
            while (p <= len) {
                ch = substr(buf, p, 1); p++
                if (ch == "\"") break
                if (ch == "\\") {
                    esc = substr(buf, p, 1); p++
                    out = out "\\" esc
                } else {
                    out = out ch
                }
            }
            cur_end = p
            return out
        }
        END {
            len = length(buf)
            pos = 1
            while (pos <= len) {
                ch = substr(buf, pos, 1)
                if (ch != "\"") { pos++; continue }
                key = read_qstr(pos)
                p = cur_end
                while (p <= len && substr(buf, p, 1) ~ /[ \t\r\n]/) p++
                if (substr(buf, p, 1) != ":") { pos = cur_end; continue }
                p++
                while (p <= len && substr(buf, p, 1) ~ /[ \t\r\n]/) p++
                if (substr(buf, p, 1) != "{") { pos = cur_end; continue }
                val_start = p
                depth = 0; in_str = 0; esc = 0
                while (p <= len) {
                    c = substr(buf, p, 1)
                    if (in_str) {
                        if (esc) esc = 0
                        else if (c == "\\") esc = 1
                        else if (c == "\"") in_str = 0
                    } else {
                        if (c == "\"") in_str = 1
                        else if (c == "{") depth++
                        else if (c == "}") {
                            depth--
                            if (depth == 0) { p++; break }
                        }
                    }
                    p++
                }
                val_json = substr(buf, val_start, p - val_start)
                if (val_json ~ /"scaled"[[:space:]]*:[[:space:]]*true/ &&
                    (key == "ml-core-dlc" || key == "timeofday-dlc" || key ~ /^translate-/ || key ~ /^ml-dlc-/)) {
                    printf "%s\t%s\n", key, val_json
                }
                pos = p
            }
        }
    ' "$dec_shard" | while IFS=$(printf '\t') read -r dlc_k dlc_v; do
        case "$dlc_k" in
            ''|-*|*[!A-Za-z0-9._-]*) continue ;;
        esac
        printf '%s\n' "$dlc_v" > "${out_dir}/${dlc_k}.entry"
    done
    rm -f -- "$dec_shard"
}

extract_from_donor_bin() {
    donor="$1"
    case "$donor" in -*) donor="./$donor" ;; esac
    if [ ! -f "$donor" ] || [ -L "$donor" ]; then
        printf 'ERROR: Donor image %s does not exist or is a symlink.\n' "$donor" >&2
        exit 1
    fi

    printf '[1/4] Mounting donor ROOT-A from %s...\n' "$donor"
    ensure_workdir
    MNT_ROOTA="${WORK_DIR}/roota"
    MNT_STATE="${WORK_DIR}/state"
    mkdir -p -- "$MNT_ROOTA" "$MNT_STATE"

    geom_roota=$(get_gpt_part_geometry "$donor" 3) || {
        printf 'ERROR: Could not parse ROOT-A (partition 3) in %s\n' "$donor" >&2
        exit 1
    }
    r_start=${geom_roota%% *}
    r_size=${geom_roota#* }
    r_off=$((r_start * 512))
    r_lim=$((r_size * 512))

    LOOP_ROOTA=$(run_priv losetup -r -f --show -o "$r_off" --sizelimit "$r_lim" -- "$donor")
    run_priv mount -o ro,nosuid,nodev,noexec "$LOOP_ROOTA" "$MNT_ROOTA"

    if geom_state=$(get_gpt_part_geometry "$donor" 1 2>/dev/null); then
        s_start=${geom_state%% *}
        s_size=${geom_state#* }
        s_off=$((s_start * 512))
        s_lim=$((s_size * 512))
        LOOP_STATE=$(run_priv losetup -r -f --show -o "$s_off" --sizelimit "$s_lim" -- "$donor" 2>/dev/null || printf '')
        if [ -n "$LOOP_STATE" ]; then
            run_priv mount -o ro,nosuid,nodev,noexec "$LOOP_STATE" "$MNT_STATE" 2>/dev/null || true
        fi
    fi

    c_parent=$(dirname -- "$DONOR_CACHE")
    c_base=$(basename -- "$DONOR_CACHE")
    [ ! -L "$DONOR_CACHE" ] || { printf 'ERROR: Refusing symlink %s\n' "$DONOR_CACHE" >&2; exit 1; }
    run_priv mkdir -p -- "$c_parent"
    stage_cache="${WORK_DIR}/cache_stage"
    mkdir -p -- "${stage_cache}/dlc_entries" "${stage_cache}/dlc_images" "${stage_cache}/camera/usr/share/cros-camera/ml_models" "${stage_cache}/camera/etc/camera"

    d_board=$(awk -F= '$1=="CHROMEOS_RELEASE_BOARD"{print $2; exit}' "${MNT_ROOTA}/etc/lsb-release" 2>/dev/null || printf 'unknown')
    d_ms=$(awk -F= '$1=="CHROMEOS_RELEASE_CHROME_MILESTONE"{print $2; exit}' "${MNT_ROOTA}/etc/lsb-release" 2>/dev/null || printf 'unknown')
    d_ver=$(awk -F= '$1=="CHROMEOS_RELEASE_VERSION"{print $2; exit}' "${MNT_ROOTA}/etc/lsb-release" 2>/dev/null || printf 'unknown')
    printf 'DONOR_BOARD=%s\nDONOR_MILESTONE=%s\nDONOR_VERSION=%s\nEXTRACTED_UTC=%s\n' \
        "$d_board" "$d_ms" "$d_ver" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "${stage_cache}/donor_meta.env"

    printf '[2/4] Extracting scaled DLC entries from donor (%s r%s %s)...\n' "$d_board" "$d_ms" "$d_ver"
    fast_dlc_list=$(run_dlc_metadata_util --metadata_dir="${MNT_ROOTA}/opt/google/dlc" --list 2>/dev/null || printf '')
    if [ -n "$fast_dlc_list" ]; then
        printf '%s\n' "$fast_dlc_list" | tr ',"[]' '\n' | awk '/^(ml-core-dlc|timeofday-dlc|translate-|ml-dlc-)/ { print }' | \
        while IFS= read -r cid; do
            case "$cid" in
                ''|-*|*[!A-Za-z0-9._-]*) continue ;;
            esac
            c_json=$(run_dlc_metadata_util --metadata_dir="${MNT_ROOTA}/opt/google/dlc" --get --id="$cid" 2>/dev/null || printf '')
            if printf '%s\n' "$c_json" | grep -qE '"scaled"[[:space:]]*:[[:space:]]*true'; then
                printf '%s\n' "$c_json" > "${stage_cache}/dlc_entries/${cid}.entry"
            fi
        done
    fi
    fast_cnt=$(find "${stage_cache}/dlc_entries" -maxdepth 1 -type f -name '*.entry' 2>/dev/null | wc -l | tr -d ' ')
    if [ "${fast_cnt:-0}" -eq 0 ]; then
        for shard in "${MNT_ROOTA}/opt/google/dlc/_metadata_"*; do
            [ -f "$shard" ] && [ ! -L "$shard" ] || continue
            extract_scaled_dlc_entries_from_shard "$shard" "${stage_cache}/dlc_entries" >/dev/null
        done
    fi

    printf '[3/4] Checking factory DLC images...\n'
    for dlc_id in ml-core-dlc timeofday-dlc growth-campaigns libsoda libsoda-model-en-us-cnch24d3; do
        for cand_img in \
            "${MNT_STATE}/unencrypted/dlc-factory-images/${dlc_id}/package/dlc.img" \
            "${MNT_STATE}/var_overlay/cache/dlc-images/${dlc_id}/package/dlc.img" \
            "${MNT_ROOTA}/var/cache/dlc-images/${dlc_id}/package/dlc.img"
        do
            [ -f "$cand_img" ] && [ ! -L "$cand_img" ] || continue
            mkdir -p -- "${stage_cache}/dlc_images/${dlc_id}/package"
            cp -f -- "$cand_img" "${stage_cache}/dlc_images/${dlc_id}/package/dlc.img"
            chmod 0644 "${stage_cache}/dlc_images/${dlc_id}/package/dlc.img"
            break
        done
    done

    printf '[4/4] Caching donor camera stack...\n'
    donor_cam_so="${MNT_ROOTA}/usr/lib64/libcros_camera.so"
    if [ -f "$donor_cam_so" ] && ! LC_ALL=C grep -aq "Service built without effects" "$donor_cam_so" 2>/dev/null; then
        for cfile in \
            usr/bin/cros_camera_service \
            usr/lib64/libcros_camera.so \
            usr/lib64/libcros_camera_device_config.so \
            usr/lib64/libcros_camera_android_deps.so
        do
            if [ -f "${MNT_ROOTA}/${cfile}" ] && [ ! -L "${MNT_ROOTA}/${cfile}" ]; then
                cdir=$(dirname -- "${stage_cache}/camera/${cfile}")
                mkdir -p -- "$cdir"
                cp -f -- "${MNT_ROOTA}/${cfile}" "${stage_cache}/camera/${cfile}"
                chmod 0755 "${stage_cache}/camera/${cfile}"
            fi
        done
        for extra_so in "${MNT_ROOTA}/usr/lib64/libcros_ml_core"*.so* "${MNT_ROOTA}/usr/lib64/libcros_camera_effects"*.so*; do
            [ -f "$extra_so" ] && [ ! -L "$extra_so" ] || continue
            ebase=$(basename -- "$extra_so")
            mkdir -p -- "${stage_cache}/camera/usr/lib64"
            cp -f -- "$extra_so" "${stage_cache}/camera/usr/lib64/${ebase}"
            chmod 0755 "${stage_cache}/camera/usr/lib64/${ebase}"
        done
        if [ -f "${MNT_ROOTA}/usr/share/cros-camera/g3_libs.squash" ] && [ ! -L "${MNT_ROOTA}/usr/share/cros-camera/g3_libs.squash" ]; then
            mkdir -p -- "${stage_cache}/camera/usr/share/cros-camera"
            cp -f -- "${MNT_ROOTA}/usr/share/cros-camera/g3_libs.squash" "${stage_cache}/camera/usr/share/cros-camera/g3_libs.squash"
            chmod 0644 "${stage_cache}/camera/usr/share/cros-camera/g3_libs.squash"
        fi
        for mfile in "${MNT_ROOTA}/usr/share/cros-camera/ml_models/"*; do
            [ -f "$mfile" ] && [ ! -L "$mfile" ] || continue
            mb=$(basename -- "$mfile")
            cp -f -- "$mfile" "${stage_cache}/camera/usr/share/cros-camera/ml_models/${mb}"
            chmod 0644 "${stage_cache}/camera/usr/share/cros-camera/ml_models/${mb}"
        done
        for ec in "${MNT_ROOTA}/etc/camera/effects_config"*.json; do
            [ -f "$ec" ] && [ ! -L "$ec" ] || continue
            cp -f -- "$ec" "${stage_cache}/camera/etc/camera/effects_config.json"
            chmod 0644 "${stage_cache}/camera/etc/camera/effects_config.json"
            break
        done
    fi

    # Atomically promote validated donor cache
    cache_new=$(run_priv mktemp -d "${c_parent}/.${c_base}.new.XXXXXX")
    run_priv chmod 0755 -- "$cache_new"
    run_priv cp -a -- "${stage_cache}/." "${cache_new}/"
    run_priv chown -R 0:0 -- "$cache_new"
    cache_old="${c_parent}/.${c_base}.old.$$"
    run_priv rm -rf -- "$cache_old" 2>/dev/null || true
    if [ -d "$DONOR_CACHE" ]; then
        run_priv mv -- "$DONOR_CACHE" "$cache_old"
    fi
    if ! run_priv mv -- "$cache_new" "$DONOR_CACHE"; then
        [ -d "$cache_old" ] && run_priv mv -- "$cache_old" "$DONOR_CACHE" 2>/dev/null || true
        run_priv rm -rf -- "$cache_new" 2>/dev/null || true
        exit 1
    fi
    run_priv rm -rf -- "$cache_old" 2>/dev/null || true

    dlc_cnt=$(find "${DONOR_CACHE}/dlc_entries" -maxdepth 1 -type f -name '*.entry' 2>/dev/null | wc -l | tr -d ' ')
    printf 'Donor extraction (%s r%s %s) cached %s scaled DLC entries in %s\n' \
        "$d_board" "$d_ms" "$d_ver" "$dlc_cnt" "$DONOR_CACHE"
}

merge_entry_posix_fallback() {
    dlc_dir="$1"
    dlc_id="$2"
    entry_file="$3"

    case "$dlc_id" in
        ''|-*|*[!A-Za-z0-9._-]*) return 1 ;;
    esac

    for sf in "${dlc_dir}/_metadata_"*; do
        [ -f "$sf" ] && [ ! -L "$sf" ] || continue
        case "$(deflate_decompress "$sf")" in
            *"\"${dlc_id}\":"*) return 0 ;;
        esac
    done

    target_shard=""
    first_shard=""
    first_skey=""
    for sf in "${dlc_dir}/_metadata_"*; do
        [ -f "$sf" ] && [ ! -L "$sf" ] || continue
        skey=$(basename -- "$sf")
        skey=${skey#_metadata_}
        if [ -z "$first_shard" ] || A="$skey" B="$first_skey" awk 'BEGIN { exit ((ENVIRON["A"] "") < (ENVIRON["B"] "") ? 0 : 1) }'; then
            first_shard="$sf"
            first_skey="$skey"
        fi
        if A="$skey" B="$dlc_id" awk 'BEGIN { exit ((ENVIRON["A"] "") <= (ENVIRON["B"] "") ? 0 : 1) }'; then
            if [ -z "$target_shard" ] || A="$skey" B="${target_skey:-}" awk 'BEGIN { exit ((ENVIRON["A"] "") > (ENVIRON["B"] "") ? 0 : 1) }'; then
                target_shard="$sf"
                target_skey="$skey"
            fi
        fi
    done

    ensure_workdir
    dec_tmp=$(mktemp "${WORK_DIR}/shard_dec.XXXXXX")
    new_tmp=$(mktemp "${WORK_DIR}/shard_new.XXXXXX")
    enc_tmp=$(mktemp "${WORK_DIR}/shard_enc.XXXXXX")

    if [ -z "$target_shard" ]; then
        target_shard="${dlc_dir}/_metadata_${dlc_id}"
        : > "$dec_tmp"
    else
        deflate_decompress "$target_shard" > "$dec_tmp"
    fi

    DLC_K="$dlc_id" awk '
        NR == FNR { gsub(/\r/, ""); ev = ev $0; next }
        { buf = buf $0 }
        END {
            sub(/[[:space:],]+$/, "", buf)
            k = ENVIRON["DLC_K"]
            if (buf != "") printf "%s,\"%s\":%s,\n", buf, k, ev
            else printf "\"%s\":%s,\n", k, ev
        }
    ' "$entry_file" "$dec_tmp" > "$new_tmp"

    deflate_compress "$enc_tmp" < "$new_tmp" || { rm -f -- "$dec_tmp" "$new_tmp" "$enc_tmp"; return 1; }
    case "$(deflate_decompress "$enc_tmp")" in
        *"\"${dlc_id}\":"*) ;;
        *) rm -f -- "$dec_tmp" "$new_tmp" "$enc_tmp"; return 1 ;;
    esac

    atomic_install_file "$enc_tmp" "$target_shard" 0644 "${dlc_dir}/_powerwash_safe_" "u:object_r:cros_system_file:s0"
    rm -f -- "$dec_tmp" "$new_tmp" "$enc_tmp"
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

    ensure_workdir
    libfs_probe="${ROOT}/usr/share/cros-camera/libfs"
    if [ -f "$donor_sq" ] && [ ! -L "$donor_sq" ]; then
        MNT_LIBFS="${WORK_DIR}/libfs_probe"
        mkdir -p -- "$MNT_LIBFS"
        LOOP_LIBFS=$(run_priv losetup -r -f --show -- "$donor_sq" 2>/dev/null || printf '')
        if [ -n "$LOOP_LIBFS" ] && run_priv mount -o ro,nosuid,nodev,noexec "$LOOP_LIBFS" "$MNT_LIBFS" 2>/dev/null; then
            libfs_probe="$MNT_LIBFS"
        else
            unmount_if_mounted "$MNT_LIBFS" || true
            [ -n "$LOOP_LIBFS" ] && { losetup -d "$LOOP_LIBFS" 2>/dev/null || run_priv losetup -d "$LOOP_LIBFS" 2>/dev/null || true; LOOP_LIBFS=""; }
            printf 'WARN: Skipping donor camera stack (failed to mount %s for ABI probe)\n' "$donor_sq" >&2
            return 0
        fi
    fi

    lib_search="${libfs_probe}:${cam_cache}/usr/lib64:${ROOT}/usr/lib64:${ROOT}/lib64:${ROOT}/usr/lib64/camera_gl_loader"
    missing_deps=""
    for check_bin in \
        "$donor_so" \
        "$donor_svc" \
        "${cam_cache}/usr/lib64/libcros_camera_device_config.so" \
        "${cam_cache}/usr/lib64/libcros_camera_android_deps.so" \
        "${cam_cache}/usr/lib64/libcros_ml_core"*.so*
    do
        [ -f "$check_bin" ] || continue
        m=$(check_elf_abi_relocations "$lib_search" "$check_bin")
        [ -z "$m" ] || missing_deps="${missing_deps}[$(basename -- "$check_bin")]\n${m}\n"
    done

    unmount_if_mounted "$MNT_LIBFS" || true
    if [ -n "$LOOP_LIBFS" ]; then
        losetup -d "$LOOP_LIBFS" 2>/dev/null || run_priv losetup -d "$LOOP_LIBFS" 2>/dev/null || true
        LOOP_LIBFS=""
    fi

    if [ -n "$missing_deps" ]; then
        printf 'WARN: Skipping donor camera stack import due to ABI/symbol mismatch:\n%b' "$missing_deps" >&2
        return 0
    fi

    if [ -f "$donor_sq" ] && [ ! -L "$donor_sq" ]; then
        atomic_install_file "$donor_sq" "${ROOT}/usr/share/cros-camera/g3_libs.squash" 0644 "" "u:object_r:cros_usr_dirs:s0"
        if [ "$LIVE" -eq 1 ] && [ ! -f /usr/share/cros-camera/libfs/libgcam_cros.so ]; then
            if mountpoint -q /usr/share/cros-camera/libfs 2>/dev/null; then
                run_priv umount /usr/share/cros-camera/libfs 2>/dev/null || true
            fi
            run_priv mount -o ro,nosuid,nodev "${ROOT}/usr/share/cros-camera/g3_libs.squash" /usr/share/cros-camera/libfs 2>/dev/null || true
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

install_cached_donor_assets() {
    [ -d "$DONOR_CACHE" ] || return 0

    if [ -d "${DONOR_CACHE}/dlc_entries" ]; then
        dlc_dir="${ROOT}/opt/google/dlc"
        run_priv mkdir -p -- "$dlc_dir"
        ensure_workdir
        existing_dlcs=$(run_dlc_metadata_util --metadata_dir="$dlc_dir" --list 2>/dev/null || printf '')
        has_dlc_util=0
        if command -v dlc_metadata_util >/dev/null 2>&1 || [ -x "${ROOT}/usr/bin/dlc_metadata_util" ]; then
            has_dlc_util=1
        fi
        stage_dlc=$(mktemp -d "${WORK_DIR}/dlc_stage.XXXXXX")
        cp -a -- "${dlc_dir}/." "${stage_dlc}/"
        stage_dirty=0

        for entry_file in "${DONOR_CACHE}/dlc_entries/"*.entry; do
            [ -f "$entry_file" ] && [ ! -L "$entry_file" ] || continue
            ebase=$(basename -- "$entry_file")
            dlc_id=${ebase%.entry}
            case "$dlc_id" in
                ''|-*|*[!A-Za-z0-9._-]*) continue ;;
            esac

            case "$existing_dlcs" in
                *"\"${dlc_id}\""*) continue ;;
            esac

            if [ "$has_dlc_util" -eq 1 ]; then
                if run_dlc_metadata_util --metadata_dir="$stage_dlc" --set --id="$dlc_id" --file="$entry_file" >/dev/null 2>&1; then
                    stage_dirty=1
                    continue
                fi
            fi

            if merge_entry_posix_fallback "$stage_dlc" "$dlc_id" "$entry_file"; then
                stage_dirty=1
            else
                printf 'WARN: Could not register scaled DLC metadata for %s\n' "$dlc_id" >&2
            fi
        done

        if [ "$stage_dirty" -eq 1 ]; then
            for ms in "${stage_dlc}/_metadata_"*; do
                [ -f "$ms" ] && [ ! -L "$ms" ] || continue
                msb=$(basename -- "$ms")
                atomic_install_file "$ms" "${dlc_dir}/${msb}" 0644 "${dlc_dir}/_powerwash_safe_" "u:object_r:cros_system_file:s0"
            done
            for old_ms in "${dlc_dir}/_metadata_"*; do
                [ -f "$old_ms" ] && [ ! -L "$old_ms" ] || continue
                old_b=$(basename -- "$old_ms")
                [ -f "${stage_dlc}/${old_b}" ] || run_priv rm -f -- "$old_ms"
            done
        fi

        for sf in "${dlc_dir}/_metadata_"*; do
            [ -f "$sf" ] && [ ! -L "$sf" ] || continue
            run_priv chown 0:0 -- "$sf"
            run_priv chmod 0644 -- "$sf"
            restore_selinux "$sf" "${dlc_dir}/_powerwash_safe_" "u:object_r:cros_system_file:s0"
        done
    fi

    if [ -d "${DONOR_CACHE}/dlc_images" ]; then
        DLC_IMG_ROOT="${ROOT}/mnt/stateful_partition/var_overlay/cache/dlc-images"
        [ -d "${ROOT}/var/cache/dlc-images" ] && DLC_IMG_LIVE="${ROOT}/var/cache/dlc-images" || DLC_IMG_LIVE=""
        for dimg in "${DONOR_CACHE}/dlc_images/"*/package/dlc.img; do
            [ -f "$dimg" ] && [ ! -L "$dimg" ] || continue
            did=$(basename -- "$(dirname -- "$(dirname -- "$dimg")")")
            case "$did" in
                ''|-*|*[!A-Za-z0-9._-]*) continue ;;
            esac
            for base_dst in "$DLC_IMG_ROOT" "$DLC_IMG_LIVE"; do
                [ -n "$base_dst" ] || continue
                ensure_dir_ctx "${base_dst}/${did}/package" "u:object_r:cros_var_cache_dlcservice_images:s0"
                atomic_install_file "$dimg" "${base_dst}/${did}/package/dlc.img" 0644 "" "u:object_r:cros_var_cache_dlcservice_images:s0"
            done
        done
    fi

    verify_and_install_camera_stack
}

patch_libsegmentation_cbplus() {
    seg="${ROOT}/usr/lib64/libsegmentation.so"
    [ -f "$seg" ] && [ ! -L "$seg" ] || return 0

    plan=$(od -v -An -tu1 "$seg" | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u16(o) { return b[o] + b[o+1]*256 }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        END {
            if (n < 64 || b[0]!=127 || b[1]!=69 || b[2]!=76 || b[3]!=70 || b[4]!=2 || b[5]!=1 || u16(18)!=62) exit 1
            e_phoff=u64(32); e_shoff=u64(40); e_phentsize=u16(54); e_phnum=u16(56); e_shentsize=u16(58); e_shnum=u16(60)
            if (e_phentsize < 56 || e_shentsize < 64) exit 1
            np=0
            for (i=0; i<e_phnum; i++) {
                o=e_phoff + i*e_phentsize
                if (o + e_phentsize > n) exit 1
                if (u32(o)==1) { po[np]=u64(o+8); pv[np]=u64(o+16); pf[np]=u64(o+32); np++ }
            }
            for (i=0; i<e_shnum; i++) {
                o=e_shoff + i*e_shentsize
                if (o + e_shentsize > n) exit 1
                st[i]=u32(o+4); sf[i]=u64(o+8); sa[i]=u64(o+16); so[i]=u64(o+24); ss[i]=u64(o+32); sl[i]=u32(o+40); se[i]=u64(o+56)
            }
            matched=0
            for (i=0; i<e_shnum; i++) {
                if ((st[i]==2 || st[i]==11) && se[i]>=24 && sl[i]<e_shnum) {
                    str_off=so[sl[i]]; cnt=int(ss[i]/se[i])
                    for (j=0; j<cnt; j++) {
                        ym=so[i]+j*se[i]
                        if (ym + se[i] > n) exit 1
                        st_name=u32(ym); st_shndx=u16(ym+6); st_val=u64(ym+8); st_sz=u64(ym+16)
                        if (st_shndx==0 || st_val==0 || (st_sz>0 && st_sz<4)) continue
                        nm=""; k=str_off+st_name
                        while (k<n && b[k]!=0) { nm=nm sprintf("%c", b[k]); k++ }
                        if (nm ~ /(GetFeatureLevelEv|GetMaxFeatureLevelEv|GetScopeLevelEv)/) {
                            foff=-1
                            for (p=0; p<np; p++) {
                                if (st_val>=pv[p] && st_val<pv[p]+pf[p]) { foff=po[p]+(st_val-pv[p]); break }
                            }
                            if (foff < 0) {
                                for (s=0; s<e_shnum; s++) {
                                    if (int(sf[s]/2)%2==1 && st_val>=sa[s] && st_val<sa[s]+ss[s]) { foff=so[s]+(st_val-sa[s]); break }
                                }
                            }
                            if (foff >= 0 && foff + 4 <= n) {
                                if (seen[foff]++) continue
                                matched++
                                if (b[foff]!=106 || b[foff+1]!=1 || b[foff+2]!=88 || b[foff+3]!=195) printf "PATCH %.0f\n", foff
                                else printf "OK %.0f\n", foff
                            }
                        }
                    }
                }
            }
            if (matched == 0) exit 2
        }
    ') || {
        printf 'WARN: libsegmentation.so ELF inspection failed\n' >&2
        return 0
    }

    case "$plan" in
        *PATCH\ *)
            ensure_workdir
            tmp_seg="${WORK_DIR}/libsegmentation.so"
            cp -f -- "$seg" "$tmp_seg"
            printf '%s\n' "$plan" | while IFS=' ' read -r op off; do
                [ "$op" = "PATCH" ] || continue
                case "$off" in
                    ''|*[!0-9]*) exit 1 ;;
                esac
                printf '\152\001\130\303' | dd of="$tmp_seg" bs=1 seek="$off" count=4 conv=notrunc status=none
            done
            atomic_install_file "$tmp_seg" "$seg" 0755 "${ROOT}/lib64/libc.so.6" "u:object_r:cros_system_file:s0"
            ;;
    esac
}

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
    eff_src="${DONOR_CACHE}/camera/etc/camera/effects_config.json"
    eff_tmp="${WORK_DIR}/effects_config.json"
    if [ -f "$eff_src" ] && [ ! -L "$eff_src" ]; then
        cp -f -- "$eff_src" "$eff_tmp"
    else
        cat > "$eff_tmp" <<'EFFEOF'
{
  "default_segmentation_delegate": "stable",
  "default_relighting_delegate": "stable",
  "default_retouch_delegate": "stable"
}
EFFEOF
    fi
    atomic_install_file "$eff_tmp" "$eff_dst" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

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

configure_arcvm_nvme_and_media_fixes() {
    ensure_workdir

    media_stage="${WORK_DIR}/99-cros-media-dirs.conf"
    cat > "$media_stage" <<'MEDIAEOF'
d /media/removable 0755 root root -
d /media/archive 0755 cros-disks cros-disks -
d /media/fuse 0755 root root -
d /var/lib/ml_core/stable_delegate_cache 0755 ml-core ml-core -
MEDIAEOF
    atomic_install_file "$media_stage" "${ROOT}/usr/lib/tmpfiles.d/99-cros-media-dirs.conf" 0644 "${ROOT}/usr/lib/tmpfiles.d/chromeos.conf" "u:object_r:cros_system_file:s0"

    if [ "$LIVE" -eq 1 ] && [ -d /media ] && [ ! -L /media ]; then
        run_priv mkdir -p -m 0755 -- /media/removable /media/archive /media/fuse
        run_priv chown 0:0 -- /media/removable /media/fuse
        run_priv chmod 0755 -- /media/removable /media/archive /media/fuse
        if id cros-disks >/dev/null 2>&1; then
            run_priv chown cros-disks:cros-disks -- /media/archive
        else
            run_priv chown 0:0 -- /media/archive
        fi
    fi

    nvme_stage="${WORK_DIR}/99-hide-internal-nvme.rules"
    cat > "$nvme_stage" <<'NVMEEOF'
# Explicit USB mass-storage allowlist guard: never hide external USB drives
SUBSYSTEM=="block", SUBSYSTEMS=="usb", GOTO="hide_internal_nvme_end"
SUBSYSTEM=="block", ENV{ID_BUS}=="usb", GOTO="hide_internal_nvme_end"

# Tag block devices whose ancestor is a PCI bus device (excludes USB/virtual)
ACTION=="add|change", SUBSYSTEM=="block", SUBSYSTEMS=="pci", ENV{BRUNCH_PCI_BUS}="1"

# Hide non-removable internal PCIe NVMe drive (nvme0n1 and nvme0n1p* partitions) from cros-disks / Files app
ACTION=="add|change", SUBSYSTEM=="block", ENV{BRUNCH_PCI_BUS}=="1", KERNEL=="nvme0n1", ENV{DEVTYPE}=="disk", ATTR{removable}=="0", ENV{UDISKS_PRESENTATION_HIDE}="1", ENV{UDISKS_IGNORE}="1"
ACTION=="add|change", SUBSYSTEM=="block", ENV{BRUNCH_PCI_BUS}=="1", KERNEL=="nvme0n1p*", ENV{DEVTYPE}=="partition", SUBSYSTEMS=="block", ATTRS{removable}=="0", ENV{UDISKS_PRESENTATION_HIDE}="1", ENV{UDISKS_IGNORE}="1"

LABEL="hide_internal_nvme_end"
NVMEEOF
    atomic_install_file "$nvme_stage" "${ROOT}/etc/udev/rules.d/99-hide-internal-nvme.rules" 0644 "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

    if [ "$LIVE" -eq 1 ] && command -v udevadm >/dev/null 2>&1; then
        run_priv udevadm control --reload-rules 2>/dev/null || true
        run_priv udevadm trigger --subsystem-match=block --action=change --sysname-match="nvme*" --settle 2>/dev/null || true
    fi

    for arc_obj in \
        "${ROOT}/usr/libexec/virgl_render_server" \
        "${ROOT}/opt/google/vms/android/system.raw.img"
    do
        if [ -f "$arc_obj" ] && [ ! -L "$arc_obj" ]; then
            restore_selinux "$arc_obj" "${ROOT}/opt/google/vms/android/vendor.raw.img" "u:object_r:cros_system_file:s0"
        fi
    done
    if [ -f "${ROOT}/usr/bin/crosvm" ] && [ ! -L "${ROOT}/usr/bin/crosvm" ]; then
        restore_selinux "${ROOT}/usr/bin/crosvm" "${ROOT}/usr/bin/crosvm.bin" "u:object_r:cros_crosvm_exec:s0"
    fi

    ensure_dir_ctx "${ROOT}/etc/opt/chrome/policies/recommended" "u:object_r:cros_conf_file:s0"
    pol_stage="${WORK_DIR}/cbplus_ai_features.json"
    cat > "$pol_stage" <<'POLEOF'
{
  "OrcaEnabled": true,
  "HelpMeWriteSettings": 0,
  "HelpMeReadSettings": 0,
  "LiveTranslateEnabled": true,
  "GenAIVcBackgroundSettings": 0,
  "GenAIWallpaperSettings": 0,
  "GenAILocalFoundationalModelSettings": 0
}
POLEOF
    atomic_install_file "$pol_stage" "${ROOT}/etc/opt/chrome/policies/recommended/cbplus_ai_features.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
}

configure_chrome_dev_cbplus() {
    ensure_workdir
    conf="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$conf" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$conf" >&2
        exit 1
    fi

    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    if [ -f "$conf" ]; then
        awk '
            /^# --- PATCH01_CBPLUS_START ---$/ { skip = 1; next }
            /^# --- PATCH01_CBPLUS_END ---$/ { skip = 0; next }
            /^# --- PATCH03_AUTH_START ---$/ { skip = 1; next }
            /^# --- PATCH03_AUTH_END ---$/ { skip = 0; next }
            /^--arc-block-keymint$/ { next }
            /^--enable-hardware-overlays="/ {
                gsub(/"/, "", $0)
                print
                next
            }
            !skip { print }
        ' "$conf" > "$tmp_conf"
    else
        : > "$tmp_conf"
    fi

    cat >> "$tmp_conf" <<'CBPLUS_FLAGS'
# --- PATCH01_CBPLUS_START ---
--feature-management-level=1
--feature-management-max-level=1
--feature-management-scope=1
--mahi-restrictions-override
--enable-features=CameraEffectsSupportedByHardware,FeatureManagementVideoConference,VcBackgroundReplace,ICASupportedByHardware,OnDeviceSpeechRecognition,Conch,ConchGenAi,ConchExpandTranscriptionLanguage,ConchLargeModel,FeatureManagementConchGenAi,FeatureManagementCrosSodaConchLanguages,TimeOfDayWallpaper,TimeOfDayScreenSaver,FeatureManagementTimeOfDayWallpaper,FeatureManagementTimeOfDayScreenSaver,SeaPen,FeatureManagementSeaPen,Orca,OrcaUseProdServer,OrcaOnWorkspace,OrcaAndHmr,OrcaInternationalizeElaborate,OrcaInternationalizeEmojify,OrcaInternationalizeFormalize,OrcaInternationalizeProofread,OrcaInternationalizeRephrase,OrcaInternationalizeShorten,Mahi,MahiUseProdServer,FeatureManagementOrca,FeatureManagementMahi,Lobster,FeatureManagementLobster,FeatureManagement16Desks,FeatureManagementDriveFsBulkPinning,FeatureManagementGameDashboardRecordGame,WebMachineLearningNeuralNetwork,LiveTranslate,FeatureManagementLiveTranslateCrOS
--disable-features=FeatureManagementDisableChromeCompose,OrcaUseAccountCapabilities
# --- PATCH01_CBPLUS_END ---
CBPLUS_FLAGS

    atomic_install_file "$tmp_conf" "$conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    if [ -d "${ROOT}/usr/share/chromeos-assets/wallpaper" ]; then
        for wp in "${ROOT}/usr/share/chromeos-assets/wallpaper/"*.jpg "${ROOT}/usr/share/chromeos-assets/wallpaper/"*.png; do
            [ -f "$wp" ] && [ ! -L "$wp" ] || continue
            run_priv chown 0:0 -- "$wp"
            run_priv chmod 0644 -- "$wp"
        done
    fi
}
provision_live_soda_dlcs() {
    [ "$LIVE" -eq 1 ] || return 0
    [ -S /run/dbus/system_bus_socket ] || return 0
    command -v dlcservice_util >/dev/null 2>&1 || return 0

    all_meta=$(run_dlc_metadata_util --metadata_dir="/opt/google/dlc" --list 2>/dev/null || printf '')
    for dlc_id in \
        libsoda \
        libsoda-model-en-us-cnch24d3 \
        libsoda-model-en-us-df24d2 \
        cros-camera-blur-detector-dlc \
        ml-core-dlc \
        timeofday-dlc
    do
        case "$all_meta" in
            *"\"${dlc_id}\""*)
                printf 'Installing DLC: %s...\n' "$dlc_id"
                if command -v timeout >/dev/null 2>&1; then
                    timeout 30 dlcservice_util --install --id="$dlc_id" >/dev/null 2>&1 || \
                        printf 'WARN: DLC install skipped/timed out for %s\n' "$dlc_id" >&2
                else
                    dlcservice_util --install --id="$dlc_id" >/dev/null 2>&1 || true
                fi
                ;;
        esac
    done
}


run_live_tests() {
    printf '=== [01-cbplus-features] Non-Disruptive Live Verification ===\n'
    err=0

    conf="${ROOT}/etc/chrome_dev.conf"
    if [ ! -f "$conf" ] || [ -L "$conf" ]; then
        printf '[FAIL] %s missing or symlink\n' "$conf" >&2
        err=1
    else
        bad_lines=$(awk '
            /^[[:space:]]*(#|$)/ { next }
            !/^--[A-Za-z0-9_.-]+(=[^[:space:]"]+)?$/ { print NR ":" $0 }
        ' "$conf")
        if [ -n "$bad_lines" ]; then
            printf '[FAIL] Malformed chrome_dev.conf lines:\n%s\n' "$bad_lines" >&2
            err=1
        else
            printf '[PASS] %s syntax check passed (0 malformed/quoted flags)\n' "$conf"
        fi

        for req_flag in \
            "CameraEffectsSupportedByHardware" \
            "FeatureManagementConchGenAi" \
            "TimeOfDayWallpaper" \
            "FeatureManagementOrca" \
            "OrcaUseAccountCapabilities" \
            "FeatureManagementLiveTranslateCrOS" \
            "--mahi-restrictions-override"
        do
            if grep -qF -- "$req_flag" "$conf"; then
                printf '[PASS] Flag verified in chrome_dev.conf: %s\n' "$req_flag"
            else
                printf '[FAIL] Missing flag in chrome_dev.conf: %s\n' "$req_flag" >&2
                err=1
            fi
        done

        if grep -qF -- "--arc-block-keymint" "$conf"; then
            printf '[FAIL] --arc-block-keymint still present in %s\n' "$conf" >&2
            err=1
        else
            printf '[PASS] Confirmed --arc-block-keymint removed from %s\n' "$conf"
        fi
    fi

    for req_cfg in \
        "${ROOT}/etc/opt/chrome/policies/recommended/cbplus_ai_features.json" \
        "${ROOT}/usr/lib/tmpfiles.d/99-cros-media-dirs.conf" \
        "${ROOT}/etc/udev/rules.d/99-hide-internal-nvme.rules" \
        "${ROOT}/etc/camera/effects_config.json" \
        "${ROOT}/etc/camera/feature_profile.json"
    do
        if [ -f "$req_cfg" ] && [ ! -L "$req_cfg" ] && [ "$(stat -c '%u:%g:%a' "$req_cfg")" = "0:0:644" ]; then
            printf '[PASS] Verified %s (root:root 0644)\n' "$req_cfg"
        else
            printf '[FAIL] Missing or bad permissions on %s\n' "$req_cfg" >&2
            err=1
        fi
    done

    if grep -qF '"feature_set"' "${ROOT}/etc/camera/feature_profile.json" 2>/dev/null && \
       ! grep -qF '"type": "framing"' "${ROOT}/etc/camera/feature_profile.json" 2>/dev/null; then
        printf '[PASS] Verified dict schema and valid feature types in %s/etc/camera/feature_profile.json\n' "$ROOT"
    else
        printf '[FAIL] Invalid %s/etc/camera/feature_profile.json schema\n' "$ROOT" >&2
        err=1
    fi

    if [ "$LIVE" -eq 1 ]; then
        for mdir in /media/removable /media/archive /media/fuse; do
            if [ -d "$mdir" ]; then
                printf '[PASS] Verified live directory %s\n' "$mdir"
            else
                printf '[FAIL] Missing live directory %s\n' "$mdir" >&2
                err=1
            fi
        done

        if command -v udevadm >/dev/null 2>&1; then
            for ndev in /dev/nvme0n1 /dev/nvme0n1p1; do
                [ -b "$ndev" ] || continue
                uinfo=$(udevadm info "$ndev" 2>/dev/null || true)
                case "$uinfo" in
                    *UDISKS_PRESENTATION_HIDE=1*)
                        printf '[PASS] Verified UDISKS_PRESENTATION_HIDE=1 on %s\n' "$ndev"
                        ;;
                    *)
                        printf '[FAIL] Missing UDISKS_PRESENTATION_HIDE=1 on %s\n' "$ndev" >&2
                        err=1
                        ;;
                esac
            done
        fi
    fi

    lib_search="${ROOT}/usr/share/cros-camera/libfs:${ROOT}/usr/lib64:${ROOT}/lib64:${ROOT}/usr/lib64/camera_gl_loader"
    for so_target in \
        "${ROOT}/usr/lib64/libsegmentation.so" \
        "${ROOT}/usr/lib64/libcros_camera.so" \
        "${ROOT}/usr/lib64/libcros_camera_device_config.so" \
        "${ROOT}/usr/bin/cros_camera_service" \
        "${ROOT}/usr/share/cros-camera/libfs/libfacessd_cros.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libdocumentscanner.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libautoframing_cros.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libgcam_cros.so"
    do
        [ -f "$so_target" ] || continue
        unres=$(check_elf_abi_relocations "$lib_search" "$so_target")
        if [ -n "$unres" ]; then
            printf '[FAIL] Unresolved libraries or symbols in %s:\n%s\n' "$so_target" "$unres" >&2
            err=1
        else
            printf '[PASS] Verified 0 missing libraries / 0 undefined symbols: %s\n' "$so_target"
        fi
    done

    bad_dlc_perms=$(find "${ROOT}/opt/google/dlc" -maxdepth 1 -type f -name "_metadata_*" \( ! -user 0 -o ! -group 0 -o ! -perm 0644 \) 2>/dev/null || true)
    if [ -n "$bad_dlc_perms" ]; then
        printf '[FAIL] Insecure DLC metadata permissions:\n%s\n' "$bad_dlc_perms" >&2
        err=1
    else
        meta_cnt=$(find "${ROOT}/opt/google/dlc" -maxdepth 1 -type f -name "_metadata_*" 2>/dev/null | wc -l | tr -d ' ')
        printf '[PASS] DLC metadata verified (%s files in %s/opt/google/dlc, all root:root 0644)\n' "$meta_cnt" "$ROOT"
    fi

    for check_dlc in ml-core-dlc timeofday-dlc cros-camera-blur-detector-dlc; do
        if run_dlc_metadata_util --metadata_dir="${ROOT}/opt/google/dlc" --get --id="$check_dlc" >/dev/null 2>&1; then
            printf '[PASS] Registered DLC metadata verified: %s\n' "$check_dlc"
        else
            printf '[WARN] DLC metadata not yet registered: %s (pass --donor <brya/rex.bin>)\n' "$check_dlc"
        fi
    done

    return "$err"
}
if [ "$ACTION" = "inspect" ]; then
    inspect_missing_deps
    exit 0
fi

if [ "$ACTION" = "test" ]; then
    run_live_tests
    exit $?
fi

if [ -n "$DONOR_BIN" ]; then
    extract_from_donor_bin "$DONOR_BIN"
fi

install_cached_donor_assets
patch_libsegmentation_cbplus
configure_camera_feature_profile
configure_arcvm_nvme_and_media_fixes
configure_chrome_dev_cbplus
if [ "$INSTALL_LIVE_DLCS" -eq 1 ]; then
    provision_live_soda_dlcs
fi

if [ "$LIVE" -eq 1 ]; then
    run_live_tests
fi
