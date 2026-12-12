#!/bin/sh
# 80-cros-cbplus-and-flags.sh
# Consolidated Chromebook Plus features, offline DLC metadata/images provisioning (zero network
# calls unless --donor or --fetch-dlcs is passed), splash/branding assets, AI policies,
# and Chrome feature configuration. The recovery image owns the login command.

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
SPLASH_CACHE="${ROOTC}/packages/cbplus-bootsplash"
if [ ! -d "$SPLASH_CACHE" ] && [ -d "${ROOTC}/packages/cbplus-splash" ]; then
    SPLASH_CACHE="${ROOTC}/packages/cbplus-splash"
fi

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
ROOT_DIR="${ROOT:-/}"
SYSFS_ROOT="${BRUNCH_SYSFS:-/sys}"

ACTION="apply"
OPTIONS=""
DONOR_BIN=""
DONOR_RAW_PART=""
INSTALL_LIVE_DLCS=0
FETCH_DLCS=0
EXPERIMENTAL_COMP=0
MODE_ARG="${CBX_MODE:-}"

while [ $# -gt 0 ]; do
    case "$1" in
        --test) ACTION="test" ;;
        --install-dlcs) INSTALL_LIVE_DLCS=1 ;;
        --fetch-dlcs) FETCH_DLCS=1 ;;
        --experimental-comp) EXPERIMENTAL_COMP=1 ;;
        --donor)
            shift
            [ $# -gt 0 ] && [ -n "$1" ] || { printf 'ERROR: --donor requires a path\n' >&2; exit 1; }
            DONOR_BIN="$1"
            ;;
        --donor=*) DONOR_BIN="${1#--donor=}" ;;
        all|seg_only|chrome_only|webnn_only) MODE_ARG="$1" ;;
        --*) ;;
        *) [ -z "$OPTIONS" ] && OPTIONS="$1" ;;
    esac
    shift
done

case "$MODE_ARG" in
    ""|seg_only) ;;
    all) MODE_ARG=seg_only ;;
    *) echo "Unsupported CBX mode. Chrome warning tables must remain intact." >&2; exit 1 ;;
esac

has_opt() {
    case ",${OPTIONS}," in
        *,"$1",*) return 0 ;;
        *) return 1 ;;
    esac
}

ret=0
mark_err() { ret=$((ret | $1)); }

WORK_DIR=""
STAGING_TMP=""
LOOP_ROOTA=""
LOOP_STATE=""
LOOP_DEV=""
MNT_ROOTA=""
MNT_STATE=""
MNT_DIR=""
REMOUNTED_RO=0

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
    unmount_if_mounted "$MNT_DIR" || unmounted=0
    unmount_if_mounted "$MNT_STATE" || unmounted=0
    unmount_if_mounted "$MNT_ROOTA" || unmounted=0
    for ld in "$LOOP_DEV" "$LOOP_STATE" "$LOOP_ROOTA"; do
        [ -n "$ld" ] && { losetup -d "$ld" 2>/dev/null || run_priv losetup -d "$ld" 2>/dev/null || true; }
    done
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
        WORK_DIR=$(mktemp -d /tmp/patch80-cbplus.XXXXXX)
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
    dir_p="$1"; ctx_p="$2"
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
    d_dir=$(dirname -- "$_ai_dst"); d_base=$(basename -- "$_ai_dst")
    ensure_dir_ctx "$d_dir" "$ctx"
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

    if command -v losetup >/dev/null 2>&1; then
        LOOP_ROOTA=$(run_priv losetup -r -f --show -o "$r_off" --sizelimit "$r_lim" -- "$donor")
        run_priv mount -o ro,nosuid,nodev,noexec "$LOOP_ROOTA" "$MNT_ROOTA"
    else
        run_priv mount -o "ro,loop,offset=${r_off},sizelimit=${r_lim},nosuid,nodev,noexec" "$donor" "$MNT_ROOTA"
    fi

    if geom_state=$(get_gpt_part_geometry "$donor" 1 2>/dev/null); then
        s_start=${geom_state%% *}
        s_size=${geom_state#* }
        s_off=$((s_start * 512))
        s_lim=$((s_size * 512))
        if command -v losetup >/dev/null 2>&1; then
            LOOP_STATE=$(run_priv losetup -r -f --show -o "$s_off" --sizelimit "$s_lim" -- "$donor" 2>/dev/null || printf '')
            if [ -n "$LOOP_STATE" ]; then
                run_priv mount -o ro,nosuid,nodev,noexec "$LOOP_STATE" "$MNT_STATE" 2>/dev/null || true
            fi
        else
            run_priv mount -o "ro,loop,offset=${s_off},sizelimit=${s_lim},nosuid,nodev,noexec" "$donor" "$MNT_STATE" 2>/dev/null || true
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
    printf 'DONOR_BOARD=%s\nDONOR_MILESTONE=%s\nDONOR_PLATFORM=%s\nDONOR_VERSION=%s\nEXTRACTED_UTC=%s\n' \
        "$d_board" "$d_ms" "$d_ver" "$d_ver" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "${stage_cache}/donor_meta.env"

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
    fetch_scaled_donor_dlc_images "$MNT_ROOTA" "$stage_cache" "$d_board" "$d_ms" "$d_ver"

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

    case "$d_board" in
        rex|rex-signed-*)
            mkdir -p "$WORK_DIR/rex-npu"
            rex_helper="$SCRIPT_DIR/packages/rex-assets.inc"
            if [ ! -e "$rex_helper" ] && [ ! -L "$rex_helper" ]; then rex_helper="$ROOTC/packages/rex-assets.inc"; fi
            if [ ! -f "$rex_helper" ] || [ ! -r "$rex_helper" ] || [ -L "$rex_helper" ]; then
                printf 'Missing or invalid Rex helper: %s\n' "$rex_helper" >&2
                return 1
            fi
            . "$rex_helper" || return 1
            rex_stage_assets "$MNT_ROOTA" "$WORK_DIR/rex-npu" || return 1
            tar -czf "$stage_cache/npu.tar.gz" -C "$WORK_DIR/rex-npu" etc usr || return 1
            ;;
    esac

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


get_dlc_meta_fields() {
    _gm_id="$1"
    _gm_root="$2"
    _gm_cache="$3"
    _gm_json=""
    _gm_img_json="${_gm_root}/opt/google/dlc/${_gm_id}/package/imageloader.json"
    if [ -f "$_gm_img_json" ] && [ ! -L "$_gm_img_json" ]; then
        _gm_json=$(cat -- "$_gm_img_json" 2>/dev/null || printf '')
    fi
    if [ -z "$_gm_json" ] && [ -d "${_gm_root}/opt/google/dlc" ]; then
        _gm_json=$(run_dlc_metadata_util --metadata_dir="${_gm_root}/opt/google/dlc" --get --id="$_gm_id" 2>/dev/null || printf '')
    fi
    if [ -z "$_gm_json" ] && [ -n "$_gm_cache" ] && [ -f "${_gm_cache}/dlc_entries/${_gm_id}.entry" ] && [ ! -L "${_gm_cache}/dlc_entries/${_gm_id}.entry" ]; then
        _gm_json=$(cat -- "${_gm_cache}/dlc_entries/${_gm_id}.entry" 2>/dev/null || printf '')
    fi
    [ -n "$_gm_json" ] || return 1

    printf '%s\n' "$_gm_json" | awk '
        { buf = buf $0 }
        END {
            scaled = (buf ~ /"scaled"[[:space:]]*:[[:space:]]*true/) ? 1 : 0
            preload = (buf ~ /"preload-allowed"[[:space:]]*:[[:space:]]*true/) ? 1 : 0
            has_art = (buf ~ /"artifacts-meta"[[:space:]]*:/) ? 1 : 0
            sz = ""
            if (match(buf, /"size"[[:space:]]*:[[:space:]]*"[0-9]+"/)) {
                s = substr(buf, RSTART, RLENGTH)
                sub(/^.*"size"[[:space:]]*:[[:space:]]*"/, "", s)
                sub(/".*$/, "", s)
                sz = s
            }
            sha = ""
            if (match(buf, /"image-sha256-hash"[[:space:]]*:[[:space:]]*"[0-9a-fA-F]+"/)) {
                h = substr(buf, RSTART, RLENGTH)
                sub(/^.*"image-sha256-hash"[[:space:]]*:[[:space:]]*"/, "", h)
                sub(/".*$/, "", h)
                if (length(h) == 64) sha = tolower(h)
            }
            printf "%d %d %d %s %s\n", scaled, preload, has_art, sz, sha
        }
    '
}

fetch_scaled_donor_dlc_images() {
    _fd_root="$1"
    _fd_cache="$2"
    _fd_board="${3%%-signed-*}"
    _fd_ms="$4"
    _fd_plat="$5"

    case "${_fd_board}:${_fd_ms}:${_fd_plat}" in
        ""|:*|*:|*:*:) return 0 ;;
    esac
    case "$_fd_board" in *[!A-Za-z0-9._-]*) return 0 ;; esac
    case "$_fd_ms" in *[!0-9]*) return 0 ;; esac
    case "$_fd_plat" in *[!A-Za-z0-9._-]*) return 0 ;; esac

    command -v curl >/dev/null 2>&1 || return 0
    command -v sha256sum >/dev/null 2>&1 || return 0

    _fd_candidates="timeofday-dlc"
    if [ -d "${_fd_cache}/dlc_entries" ]; then
        for _fd_ent in "${_fd_cache}/dlc_entries/"*.entry; do
            [ -f "$_fd_ent" ] && [ ! -L "$_fd_ent" ] || continue
            _fd_eid=$(basename -- "$_fd_ent")
            _fd_eid=${_fd_eid%.entry}
            [ "$_fd_eid" = "timeofday-dlc" ] && continue
            _fd_candidates="${_fd_candidates} ${_fd_eid}"
        done
    fi

    for _fd_id in $_fd_candidates; do
        case "$_fd_id" in
            ''|-*|*[!A-Za-z0-9._-]*) continue ;;
        esac

        _fd_fields=$(get_dlc_meta_fields "$_fd_id" "$_fd_root" "$_fd_cache" || printf '')
        [ -n "$_fd_fields" ] || continue
        set -- $_fd_fields
        _fd_scaled="${1:-0}"
        _fd_preload="${2:-0}"
        _fd_art="${3:-1}"
        _fd_sz="${4:-}"
        _fd_sha="${5:-}"

        [ "$_fd_scaled" -eq 1 ] && [ "$_fd_preload" -eq 1 ] && [ "$_fd_art" -eq 0 ] || continue
        case "${_fd_sz}:${_fd_sha}" in
            ''|:*|*:) continue ;;
        esac

        _fd_dst="${_fd_cache}/dlc_images/${_fd_id}/package/dlc.img"
        if [ -f "$_fd_dst" ] && [ ! -L "$_fd_dst" ]; then
            _fd_cur_sz=$(stat -c '%s' "$_fd_dst" 2>/dev/null || printf '0')
            _fd_cur_sha=$(sha256sum "$_fd_dst" 2>/dev/null | awk '{print tolower($1)}' || printf '')
            if [ "$_fd_cur_sz" = "$_fd_sz" ] && [ "$_fd_cur_sha" = "$_fd_sha" ]; then
                continue
            fi
        fi

        ensure_workdir
        _fd_tmp=$(mktemp "${WORK_DIR}/dlc_${_fd_id}.XXXXXX")
        _fd_url="https://edgedl.me.gvt1.com/edgedl/dlc/${_fd_board}-release/R${_fd_ms}-${_fd_plat}/dlc-scaled/${_fd_id}/package/dlc.img"
        printf 'Fetching scaled DLC image %s from %s...\n' "$_fd_id" "$_fd_url"
        if ! curl -fsSL --connect-timeout 10 --max-time 120 -o "$_fd_tmp" "$_fd_url" 2>/dev/null; then
            printf 'WARN: Could not download scaled DLC %s (offline or unavailable)\n' "$_fd_id" >&2
            rm -f -- "$_fd_tmp"
            continue
        fi

        _fd_dl_sz=$(stat -c '%s' "$_fd_tmp" 2>/dev/null || printf '0')
        _fd_dl_sha=$(sha256sum "$_fd_tmp" 2>/dev/null | awk '{print tolower($1)}' || printf '')
        if [ "$_fd_dl_sz" != "$_fd_sz" ] || [ "$_fd_dl_sha" != "$_fd_sha" ]; then
            printf 'WARN: Checksum/size mismatch for %s (got %s/%s, expected %s/%s)\n' \
                "$_fd_id" "$_fd_dl_sz" "$_fd_dl_sha" "$_fd_sz" "$_fd_sha" >&2
            rm -f -- "$_fd_tmp"
            continue
        fi

        ensure_dir_ctx "${_fd_cache}/dlc_images/${_fd_id}/package" "u:object_r:cros_browser_tmp_file:s0"
        atomic_install_file "$_fd_tmp" "$_fd_dst" 0644 "" "u:object_r:cros_browser_tmp_file:s0"
        rm -f -- "$_fd_tmp"
    done
}

install_dlc_images() {
    [ -d "$DONOR_CACHE" ] || return 0

    if [ "$FETCH_DLCS" -eq 1 ] && [ -f "${DONOR_CACHE}/donor_meta.env" ] && [ ! -L "${DONOR_CACHE}/donor_meta.env" ]; then
        _id_board=$(awk -F= '$1=="DONOR_BOARD"{print $2; exit}' "${DONOR_CACHE}/donor_meta.env" 2>/dev/null | tr -d ' \t\r\n' || printf '')
        _id_ms=$(awk -F= '$1=="DONOR_MILESTONE"{print $2; exit}' "${DONOR_CACHE}/donor_meta.env" 2>/dev/null | tr -d ' \t\r\n' || printf '')
        _id_plat=$(awk -F= '$1=="DONOR_PLATFORM"{print $2; exit}' "${DONOR_CACHE}/donor_meta.env" 2>/dev/null | tr -d ' \t\r\n' || printf '')
        [ -n "$_id_plat" ] || _id_plat=$(awk -F= '$1=="DONOR_VERSION"{print $2; exit}' "${DONOR_CACHE}/donor_meta.env" 2>/dev/null | tr -d ' \t\r\n' || printf '')
        fetch_scaled_donor_dlc_images "$ROOT" "$DONOR_CACHE" "$_id_board" "$_id_ms" "$_id_plat"
    fi

    [ -d "${DONOR_CACHE}/dlc_images" ] || return 0
    DLC_IMG_VAR="${ROOT}/var/cache/dlc-images"
    DLC_IMG_STATE=""
    if [ "$LIVE" -eq 1 ] && [ -d /mnt/stateful_partition/var_overlay/cache/dlc-images ]; then
        DLC_IMG_STATE="/mnt/stateful_partition/var_overlay/cache/dlc-images"
    elif [ -d "${ROOT}/mnt/stateful_partition/var_overlay/cache/dlc-images" ]; then
        DLC_IMG_STATE="${ROOT}/mnt/stateful_partition/var_overlay/cache/dlc-images"
    fi

    for dimg in "${DONOR_CACHE}/dlc_images/"*/package/dlc.img; do
        [ -f "$dimg" ] && [ ! -L "$dimg" ] || continue
        did=$(basename -- "$(dirname -- "$(dirname -- "$dimg")")")
        case "$did" in
            ''|-*|*[!A-Za-z0-9._-]*) continue ;;
        esac

        ensure_dir_ctx "${DLC_IMG_VAR}/${did}/package" "u:object_r:cros_var_cache_dlcservice_images:s0"
        atomic_install_file "$dimg" "${DLC_IMG_VAR}/${did}/package/dlc.img" 0644 "$DLC_IMG_VAR" "u:object_r:cros_var_cache_dlcservice_images:s0"

        if [ -n "$DLC_IMG_STATE" ]; then
            _v_id=$(stat -c '%d:%i' "$DLC_IMG_VAR" 2>/dev/null || printf 'v')
            _s_id=$(stat -c '%d:%i' "$DLC_IMG_STATE" 2>/dev/null || printf 's')
            if [ "$_v_id" != "$_s_id" ]; then
                ensure_dir_ctx "${DLC_IMG_STATE}/${did}/package" "u:object_r:cros_var_cache_dlcservice_images:s0"
                atomic_install_file "$dimg" "${DLC_IMG_STATE}/${did}/package/dlc.img" 0644 "$DLC_IMG_STATE" "u:object_r:cros_var_cache_dlcservice_images:s0"
            fi
        fi
    done
}

install_cached_dlc_assets() {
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

    install_dlc_images
}

verify_png_ihdr() {
    png_file="$1"
    [ -f "$png_file" ] && [ ! -L "$png_file" ] || return 1

    dims=$(od -v -An -tu1 -N 24 -- "$png_file" 2>/dev/null | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function be32(o) { return ((b[o]*256 + b[o+1])*256 + b[o+2])*256 + b[o+3] }
        END {
            if (n < 24) exit 1
            if (b[0]!=137 || b[1]!=80 || b[2]!=78 || b[3]!=71 || b[4]!=13 || b[5]!=10 || b[6]!=26 || b[7]!=10) exit 1
            if (be32(8) != 13 || b[12]!=73 || b[13]!=72 || b[14]!=68 || b[15]!=82) exit 1
            w = be32(16); h = be32(20)
            if (w < 1 || w > 8192 || h < 1 || h > 8192) exit 1
            printf "%dx%d\n", w, h
        }
    ') || return 1

    iend_hex=$(tail -c 12 -- "$png_file" 2>/dev/null | od -v -An -tx1 | tr -d ' \t\r\n')
    case "$iend_hex" in
        0000000049454e44ae426082)
            printf '%s\n' "$dims"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

get_gpt_roota_geometry() {
    img="$1"
    case "$img" in
        -*) img="./$img" ;;
    esac
    if command -v cgpt >/dev/null 2>&1; then
        p_start=$(cgpt show -i 3 -b -- "$img" 2>/dev/null | tr -d ' \t\r\n' || true)
        p_size=$(cgpt show -i 3 -s -- "$img" 2>/dev/null | tr -d ' \t\r\n' || true)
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
    dd if="$img" bs=512 skip=1 count=33 2>/dev/null | od -v -An -tu1 | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        END {
            if (n < 512 || b[0]!=69 || b[1]!=70 || b[2]!=73 || b[3]!=32) exit 1
            num_ents = u32(80); ent_sz = u32(84)
            if (num_ents < 3 || ent_sz < 128) exit 1
            off = 512 + 2 * ent_sz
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

extract_splash_from_mounted_root() {
    src_root="$1"
    dst_cache="$2"

    if [ -f "${src_root}/usr/share/chromeos-assets/animated_splash_screen/splash_200_percent/boot_splash_frame01.png" ]; then
        src_100="${src_root}/usr/share/chromeos-assets/animated_splash_screen/splash_100_percent"
        src_200="${src_root}/usr/share/chromeos-assets/animated_splash_screen/splash_200_percent"
    else
        src_100="${src_root}/usr/share/chromeos-assets/images_100_percent"
        src_200="${src_root}/usr/share/chromeos-assets/images_200_percent"
    fi

    [ ! -L "$dst_cache" ] || { printf 'ERROR: Refusing symlink cache %s\n' "$dst_cache" >&2; exit 1; }
    c_parent=$(dirname -- "$dst_cache")
    c_base=$(basename -- "$dst_cache")
    run_priv mkdir -p -- "$c_parent"
    stage_new=$(run_priv mktemp -d "${c_parent}/.${c_base}.new.XXXXXX")
    run_priv chmod 0755 -- "$stage_new"
    run_priv mkdir -p -- "${stage_new}/images_100_percent" "${stage_new}/images_200_percent"

    cnt_100=0
    for f100 in "${src_100}/boot_splash_frame"*.png; do
        [ -f "$f100" ] && [ ! -L "$f100" ] || continue
        verify_png_ihdr "$f100" >/dev/null || {
            run_priv rm -rf -- "$stage_new" 2>/dev/null || true
            printf 'ERROR: Donor PNG failed IHDR check: %s\n' "$f100" >&2
            exit 1
        }
        b100=$(basename -- "$f100")
        run_priv cp -f -- "$f100" "${stage_new}/images_100_percent/${b100}"
        run_priv chmod 0644 -- "${stage_new}/images_100_percent/${b100}"
        cnt_100=$((cnt_100 + 1))
    done

    cnt_200=0
    for f200 in "${src_200}/boot_splash_frame"*.png; do
        [ -f "$f200" ] && [ ! -L "$f200" ] || continue
        verify_png_ihdr "$f200" >/dev/null || {
            run_priv rm -rf -- "$stage_new" 2>/dev/null || true
            printf 'ERROR: Donor PNG failed IHDR check: %s\n' "$f200" >&2
            exit 1
        }
        b200=$(basename -- "$f200")
        run_priv cp -f -- "$f200" "${stage_new}/images_200_percent/${b200}"
        run_priv chmod 0644 -- "${stage_new}/images_200_percent/${b200}"
        cnt_200=$((cnt_200 + 1))
    done

    if [ "$cnt_100" -eq 0 ] || [ "$cnt_200" -eq 0 ]; then
        run_priv rm -rf -- "$stage_new" 2>/dev/null || true
        printf 'ERROR: Donor image missing boot_splash_frame*.png assets (100%%=%d, 200%%=%d)\n' "$cnt_100" "$cnt_200" >&2
        exit 1
    fi

    if [ -f "${src_root}/usr/share/chromeos-assets/splash_background" ] && [ ! -L "${src_root}/usr/share/chromeos-assets/splash_background" ]; then
        run_priv cp -f -- "${src_root}/usr/share/chromeos-assets/splash_background" "${stage_new}/splash_background"
        run_priv chmod 0644 -- "${stage_new}/splash_background"
    fi

    for anim_file in splash_animation.json booting_animation.json oobe_wallpaper.jpg; do
        cand="${src_root}/usr/share/chromeos-assets/animated_splash_screen/${anim_file}"
        if [ -f "$cand" ] && [ ! -L "$cand" ]; then
            run_priv cp -f -- "$cand" "${stage_new}/${anim_file}"
            run_priv chmod 0644 -- "${stage_new}/${anim_file}"
        fi
    done

    run_priv chown -R 0:0 -- "$stage_new"
    stage_old="${c_parent}/.${c_base}.old.$$"
    run_priv rm -rf -- "$stage_old" 2>/dev/null || true
    if [ -d "$dst_cache" ]; then
        run_priv mv -- "$dst_cache" "$stage_old"
    fi
    if ! run_priv mv -- "$stage_new" "$dst_cache"; then
        [ -d "$stage_old" ] && run_priv mv -- "$stage_old" "$dst_cache" 2>/dev/null || true
        run_priv rm -rf -- "$stage_new" 2>/dev/null || true
        exit 1
    fi
    run_priv rm -rf -- "$stage_old" 2>/dev/null || true

    printf 'Validated and cached %d (100%%) + %d (200%%) splash frames into %s\n' "$cnt_100" "$cnt_200" "$dst_cache"
}

import_from_donor() {
    ensure_workdir
    MNT_DIR="${WORK_DIR}/mnt"
    mkdir -p -- "$MNT_DIR"

    if [ -n "$DONOR_BIN" ]; then
        case "$DONOR_BIN" in -*) DONOR_BIN="./$DONOR_BIN" ;; esac
        [ -f "$DONOR_BIN" ] && [ ! -L "$DONOR_BIN" ] || { printf 'ERROR: Invalid donor %s\n' "$DONOR_BIN" >&2; exit 1; }
        geom=$(get_gpt_roota_geometry "$DONOR_BIN") || { printf 'ERROR: Invalid GPT ROOT-A in %s\n' "$DONOR_BIN" >&2; exit 1; }
        s_lba=${geom%% *}
        n_lba=${geom#* }
        LOOP_DEV=$(run_priv losetup -r -f --show -o $((s_lba * 512)) --sizelimit $((n_lba * 512)) -- "$DONOR_BIN")
    elif [ -n "$DONOR_RAW_PART" ]; then
        case "$DONOR_RAW_PART" in -*) DONOR_RAW_PART="./$DONOR_RAW_PART" ;; esac
        [ -f "$DONOR_RAW_PART" ] && [ ! -L "$DONOR_RAW_PART" ] || { printf 'ERROR: Invalid donor partition %s\n' "$DONOR_RAW_PART" >&2; exit 1; }
        LOOP_DEV=$(run_priv losetup -r -f --show -- "$DONOR_RAW_PART")
    fi

    run_priv mount -o ro,nosuid,nodev,noexec "$LOOP_DEV" "$MNT_DIR"
    extract_splash_from_mounted_root "$MNT_DIR" "$SPLASH_CACHE"
}


apply_splash_and_policies() {
    assets="${ROOT}/usr/share/chromeos-assets"
    ref_sys="${ROOT}/lib64/libc.so.6"
    anim_root="${assets}/animated_splash_screen"
    anim_100="${anim_root}/splash_100_percent"
    anim_200="${anim_root}/splash_200_percent"
    img_100="${assets}/images_100_percent"
    img_200="${assets}/images_200_percent"

    for d in "$anim_root" "$anim_100" "$anim_200" "$img_100" "$img_200"; do
        [ ! -L "$d" ] || { printf 'ERROR: Refusing symlink asset dir %s\n' "$d" >&2; exit 1; }
        run_priv mkdir -p -m 0755 -- "$d"
        run_priv chown 0:0 -- "$d"
        run_priv chmod 0755 -- "$d"
        restore_selinux "$d" "" "u:object_r:cros_usr_dirs:s0"
    done

    use_cache=0
    if [ -d "${SPLASH_CACHE}/images_100_percent" ] && [ -d "${SPLASH_CACHE}/images_200_percent" ] && \
       [ -f "${SPLASH_CACHE}/images_100_percent/boot_splash_frame01.png" ] && [ ! -L "${SPLASH_CACHE}/images_100_percent/boot_splash_frame01.png" ] && \
       [ -f "${SPLASH_CACHE}/images_200_percent/boot_splash_frame01.png" ] && [ ! -L "${SPLASH_CACHE}/images_200_percent/boot_splash_frame01.png" ]; then
        use_cache=1
        src_100="${SPLASH_CACHE}/images_100_percent"
        src_200="${SPLASH_CACHE}/images_200_percent"
    else
        src_100="$img_100"
        src_200="$img_200"
    fi

    for p100 in "${src_100}/boot_splash_frame"*.png; do
        [ -f "$p100" ] && [ ! -L "$p100" ] || continue
        verify_png_ihdr "$p100" >/dev/null
    done
    for p200 in "${src_200}/boot_splash_frame"*.png; do
        [ -f "$p200" ] && [ ! -L "$p200" ] || continue
        verify_png_ihdr "$p200" >/dev/null
    done

    for p100 in "${src_100}/boot_splash_frame"*.png; do
        [ -f "$p100" ] && [ ! -L "$p100" ] || continue
        base=$(basename -- "$p100")
        for dst_dir in "$img_100" "$anim_100"; do
            dst_f="${dst_dir}/${base}"
            if [ "$p100" != "$dst_f" ]; then
                atomic_install_file "$p100" "$dst_f" 0644 "$ref_sys" "u:object_r:cros_system_file:s0"
            else
                run_priv chown 0:0 -- "$dst_f"; run_priv chmod 0644 -- "$dst_f"
                restore_selinux "$dst_f" "$ref_sys" "u:object_r:cros_system_file:s0"
            fi
        done
    done

    for p200 in "${src_200}/boot_splash_frame"*.png; do
        [ -f "$p200" ] && [ ! -L "$p200" ] || continue
        base=$(basename -- "$p200")
        for dst_dir in "$img_200" "$anim_200"; do
            dst_f="${dst_dir}/${base}"
            if [ "$p200" != "$dst_f" ]; then
                atomic_install_file "$p200" "$dst_f" 0644 "$ref_sys" "u:object_r:cros_system_file:s0"
            else
                run_priv chown 0:0 -- "$dst_f"; run_priv chmod 0644 -- "$dst_f"
                restore_selinux "$dst_f" "$ref_sys" "u:object_r:cros_system_file:s0"
            fi
        done
    done

    if [ "$use_cache" -eq 1 ]; then
        for d in "$img_100" "$anim_100"; do
            for oldf in "${d}/boot_splash_frame"*.png; do
                [ -e "$oldf" ] || [ -L "$oldf" ] || continue
                [ -f "${src_100}/$(basename -- "$oldf")" ] || run_priv rm -f -- "$oldf"
            done
        done
        for d in "$img_200" "$anim_200"; do
            for oldf in "${d}/boot_splash_frame"*.png; do
                [ -e "$oldf" ] || [ -L "$oldf" ] || continue
                [ -f "${src_200}/$(basename -- "$oldf")" ] || run_priv rm -f -- "$oldf"
            done
        done
    fi

    if [ -f "${SPLASH_CACHE}/splash_background" ] && [ ! -L "${SPLASH_CACHE}/splash_background" ]; then
        atomic_install_file "${SPLASH_CACHE}/splash_background" "${assets}/splash_background" 0644 "$ref_sys" "u:object_r:cros_system_file:s0"
    elif [ -f "${assets}/splash_background" ] && [ ! -L "${assets}/splash_background" ]; then
        run_priv chown 0:0 -- "${assets}/splash_background"
        run_priv chmod 0644 -- "${assets}/splash_background"
        restore_selinux "${assets}/splash_background" "$ref_sys" "u:object_r:cros_system_file:s0"
    fi

    for anim_file in splash_animation.json booting_animation.json oobe_wallpaper.jpg; do
        if [ -f "${SPLASH_CACHE}/${anim_file}" ] && [ ! -L "${SPLASH_CACHE}/${anim_file}" ]; then
            atomic_install_file "${SPLASH_CACHE}/${anim_file}" "${anim_root}/${anim_file}" 0644 "$ref_sys" "u:object_r:cros_system_file:s0"
        fi
    done

    if [ -d "${assets}/wallpaper" ]; then
        for wp in "${assets}/wallpaper/"*.jpg "${assets}/wallpaper/"*.png; do
            [ -f "$wp" ] && [ ! -L "$wp" ] || continue
            run_priv chown 0:0 -- "$wp"
            run_priv chmod 0644 -- "$wp"
        done
    fi

    # Install recommended policies
    ensure_workdir
    pol_dir="${ROOT}/etc/opt/chrome/policies/recommended"
    ensure_dir_ctx "$pol_dir" "u:object_r:cros_conf_file:s0"

    pol_ai="${WORK_DIR}/cbplus_ai_features.json"
    cat > "$pol_ai" <<'POLEOF'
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
    atomic_install_file "$pol_ai" "${pol_dir}/cbplus_ai_features.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    pol_act="${WORK_DIR}/cbplus_ai_smart_actions.json"
    cat > "$pol_act" <<'ACTEOF'
{
  "GenAiChromeOsSmartActionsSettings": 0
}
ACTEOF
    atomic_install_file "$pol_act" "${pol_dir}/cbplus_ai_smart_actions.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
}

install_optional_cbx_patcher() {
    ensure_workdir
    run_priv rm -f -- \
        "${ROOT}/etc/init/brunch-live-patch.conf" \
        "${ROOT}/etc/init/brunch-cbx-dlc.conf" \
        "${ROOT}/usr/sbin/brunch-cbx-patch.py"

    REF_BIN="${ROOT}/usr/sbin/alsactl"
    [ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"
    [ -e "$REF_BIN" ] || REF_BIN=""
    run_priv rm -f -- "${ROOT}/etc/init/brunch-pre-ui.conf"


    tmp_cbx="${WORK_DIR}/brunch-cbx-patch"
    cat > "$tmp_cbx" <<'PATCH_EOF'
#!/bin/sh
# Segmentation library only. Browser warning tables are owned by Chrome.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

CBX_ROOT="${CBX_TARGET_ROOT:-}"
CBX_ROOT="${CBX_ROOT%/}"
[ "$CBX_ROOT" = "/" ] && CBX_ROOT=""

MODE=${1:-}
case "$MODE" in cras_only|seg_only) ;; *) exit 1 ;; esac

WORK_TMP=""
cleanup_cbx() { [ -n "${WORK_TMP:-}" ] && rm -f -- "$WORK_TMP" || true; }
trap 'cleanup_cbx' EXIT
trap 'trap - EXIT INT TERM; cleanup_cbx; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup_cbx; exit 143' TERM

copy_selinux_attr() {
    src="$1"
    dst="$2"
    fallback_ctx="${3:-}"
    if [ -n "$src" ] && [ -e "$src" ] && [ ! -L "$src" ] && command -v chcon >/dev/null 2>&1; then
        chcon -h --reference="$src" -- "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$fallback_ctx" ] && command -v chcon >/dev/null 2>&1; then
        chcon -h -- "$fallback_ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$src" ] && [ -e "$src" ] && [ ! -L "$src" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ctx=$(getfattr -h --only-values -n security.selinux -- "$src" 2>/dev/null || true)
        if [ -n "$ctx" ]; then
            setfattr -h -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null && return 0
        fi
    fi
    if [ -n "$fallback_ctx" ] && command -v setfattr >/dev/null 2>&1; then
        setfattr -h -n security.selinux -v "$fallback_ctx" -- "$dst" 2>/dev/null || true
    fi
    return 0
}

patch_libsegmentation() {
    seg_path="$1"
    [ -f "$seg_path" ] && [ ! -L "$seg_path" ] || return 1

    plan=$(od -v -An -tu1 -w16 "$seg_path" | awk -v mode="$MODE" '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u16(o) { return b[o] + b[o + 1] * 256 }
        function u32(o) { return b[o] + b[o + 1] * 256 + b[o + 2] * 65536 + b[o + 3] * 16777216 }
        function u64(o) { return u32(o) + u32(o + 4) * 4294967296 }
        END {
            if (n < 64 || b[0] != 127 || b[1] != 69 || b[2] != 76 || b[3] != 70 || b[4] != 2 || b[5] != 1 || u16(18) != 62) exit 1
            e_phoff = u64(32); e_shoff = u64(40)
            e_phentsize = u16(54); e_phnum = u16(56)
            e_shentsize = u16(58); e_shnum = u16(60)
            if (e_phentsize < 56 || e_phoff + e_phnum * e_phentsize > n) exit 1
            if (e_shentsize < 64 || e_shoff + e_shnum * e_shentsize > n) exit 1
            np = 0
            for (i = 0; i < e_phnum; i++) {
                o = e_phoff + i * e_phentsize
                if (o + e_phentsize > n) break
                if (u32(o) == 1) {
                    po[np] = u64(o + 8); pv[np] = u64(o + 16); pf[np] = u64(o + 32); np++
                }
            }
            for (i = 0; i < e_shnum; i++) {
                o = e_shoff + i * e_shentsize
                if (o + e_shentsize > n) break
                st[i] = u32(o + 4); sf[i] = u64(o + 8); sa[i] = u64(o + 16)
                so[i] = u64(o + 24); ss[i] = u64(o + 32); sl[i] = u32(o + 40); se[i] = u64(o + 56)
            }
            matched = 0
            for (i = 0; i < e_shnum; i++) {
                if ((st[i] == 2 || st[i] == 11) && se[i] >= 24 && sl[i] < e_shnum) {
                    str_off = so[sl[i]]
                    cnt = int(ss[i] / se[i])
                    for (j = 0; j < cnt; j++) {
                        ym = so[i] + j * se[i]
                        if (ym + 24 > n) break
                        st_name = u32(ym); st_shndx = u16(ym + 6); st_val = u64(ym + 8); st_sz = u64(ym + 16)
                        if (st_shndx == 0 || st_val == 0 || (st_sz > 0 && st_sz < 4)) continue
                        nm = ""; k = str_off + st_name
                        if (k < 0 || k >= n) continue
                        while (k < n && b[k] != 0) { nm = nm sprintf("%c", b[k]); k++ }
                        if (mode == "cras_only" && nm !~ /^_ZN12segmentation17FeatureManagement16IsFeatureEnabledERK/) continue
                        if (nm ~ /(GetFeatureLevelEv|GetMaxFeatureLevelEv|GetScopeLevelEv|IsFeatureEnabledERK)/) {
                            foff = -1
                            for (p = 0; p < np; p++) {
                                if (st_val >= pv[p] && st_val < pv[p] + pf[p]) {
                                    foff = po[p] + (st_val - pv[p])
                                    break
                                }
                            }
                            if (foff < 0) {
                                for (s = 0; s < e_shnum; s++) {
                                    if (int(sf[s] / 2) % 2 == 1 && st_val >= sa[s] && st_val < sa[s] + ss[s]) {
                                        foff = so[s] + (st_val - sa[s])
                                        break
                                    }
                                }
                            }
                            if (foff >= 0 && foff + 4 <= n) {
                                matched++
                                if (b[foff] != 106 || b[foff + 1] != 1 || b[foff + 2] != 88 || b[foff + 3] != 195) {
                                    printf "PATCH %.0f\n", foff
                                } else {
                                    printf "OK %.0f\n", foff
                                }
                            }
                        }
                    }
                }
            }
            if (matched == 0) exit 2
        }
    ') || return 1

    need_patch=0
    if printf '%s\n' "$plan" | grep -q '^PATCH '; then
        need_patch=1
    fi
    if [ "$need_patch" -eq 0 ]; then
        copy_selinux_attr "" "$seg_path" "u:object_r:cros_system_file:s0"
        return 0
    fi

    seg_dir=$(dirname -- "$seg_path")
    seg_base=$(basename -- "$seg_path")
    WORK_TMP=$(mktemp "${seg_dir}/.${seg_base}.brunch_tmp.XXXXXX")
    cp -a -- "$seg_path" "$WORK_TMP"
    copy_selinux_attr "$seg_path" "$WORK_TMP" "u:object_r:cros_system_file:s0"

    printf '%s\n' "$plan" | while read -r op foff; do
        [ "$op" = "PATCH" ] || continue
        case "$foff" in
            ''|*[!0-9]*) exit 1 ;;
        esac
        printf '\152\001\130\303' | dd of="$WORK_TMP" bs=1 seek="$foff" count=4 conv=notrunc 2>/dev/null
    done

    mv -f -- "$WORK_TMP" "$seg_path"
    WORK_TMP=""
    copy_selinux_attr "" "$seg_path" "u:object_r:cros_system_file:s0"
    return 0
}

# CRAS reads the segmentation library directly before enumerating the mic.
# Constrain the override to the R158 CRAS mount namespace and only when
# AP noise cancellation is its sole FeatureManagement query.
install_studio_mic() (
    root=$CBX_ROOT
    launcher="$root/usr/share/cros/init/cras.sh"
    lib="$root/usr/lib64/libsegmentation.so"
    private="$root/usr/lib64/libsegmentation-cras.so"
    [ -f "$launcher" ] && [ ! -L "$launcher" ] || exit 0
    [ -f "$lib" ] && [ ! -L "$lib" ] || exit 0
    grep -qx 'CHROMEOS_RELEASE_CHROME_MILESTONE=158' "$root/etc/lsb-release" || exit 0
    grep -q '^CHROMEOS_RELEASE_BOARD=volteer' "$root/etc/lsb-release" || exit 0
    grep -q 'plugin_processor_create_ast' "$root/etc/cras/processor/style_transfer.txtpb" || exit 0
    [ -s "$root/opt/google/dlc/_metadata_nc-ap-dlc" ] || exit 0
    names=$(LC_ALL=C tr '\000' '\n' < "$root/usr/bin/cras" |
        LC_ALL=C grep -oE 'FeatureManagement[A-Za-z]{3,}' | sort -u)
    [ "$names" = FeatureManagementAPNoiseCancellation ] || exit 1
    bind='        -b /usr/lib64/libsegmentation-cras.so,/usr/lib64/libsegmentation.so'
    if grep -qxF -- "$bind" "$launcher" && [ -s "$private" ] && [ ! -L "$private" ]; then exit 0; fi
    [ "$(grep -cx '        -b /run/libsegmentation' "$launcher")" = 1 ] || exit 1
    [ ! -e "$private" ] && [ ! -L "$private" ] || exit 1
    dir=$(mktemp -d "$root/usr/lib64/.brunch-cras.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$dir"' EXIT
    cp -a "$lib" "$dir/libsegmentation.so" || exit 1
    patch_libsegmentation "$dir/libsegmentation.so" || exit 1
    sed "/^        -b \\/run\\/libsegmentation$/a\\
$bind" "$launcher" > "$dir/launcher" || exit 1
    grep -qxF -- "$bind" "$dir/launcher" || exit 1
    chmod 0644 "$dir/launcher" || exit 1
    copy_selinux_attr "$launcher" "$dir/launcher" "u:object_r:cros_init_shell_scripts:s0"
    [ ! -e "$launcher.bak" ] && [ ! -L "$launcher.bak" ] &&
        cp -a "$launcher" "$launcher.bak" && chmod a-x "$launcher.bak" || exit 1
    mv "$dir/libsegmentation.so" "$private" || exit 1
    mv -f "$dir/launcher" "$launcher" || exit 1
)
if [ "$MODE" = cras_only ]; then
    install_studio_mic
    exit $?
fi

patch_libsegmentation "${CBX_ROOT}/usr/lib64/libsegmentation.so" || exit 1
exit 0
PATCH_EOF
    if [ -z "$MODE_ARG" ]; then
        # Only install the scoped CRAS override during a rebuild.
        if [ "$LIVE" -eq 0 ]; then
            CBX_TARGET_ROOT="$ROOT_DIR" sh "$tmp_cbx" cras_only || { echo "CRAS override failed" >&2; mark_err 4; }
        fi
        return 0
    fi
    atomic_install_file "$tmp_cbx" "${ROOT}/usr/sbin/brunch-cbx-patch" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"

    if [ -x "${ROOT}/usr/sbin/brunch-cbx-patch" ] && [ -f "${ROOT}/opt/google/chrome/chrome" ]; then
        CBX_TARGET_ROOT="$ROOT_DIR" "${ROOT}/usr/sbin/brunch-cbx-patch" "$MODE_ARG" || mark_err 4
    fi
}

configure_chrome_dev_and_ui() {
    ensure_workdir
    acpi_power_button=0
    acpi_power_button_sleep=0
    force_tablet_mode=0
    if has_opt "acpi_power_button"; then acpi_power_button=1; fi
    if has_opt "acpi_power_button_sleep"; then acpi_power_button_sleep=1; fi
    if has_opt "force_tablet_mode"; then force_tablet_mode=1; fi

    lnl_mesa=0
    for dev in "${SYSFS_ROOT}/bus/pci/devices/"*; do
        [ -r "${dev}/vendor" ] && [ -r "${dev}/device" ] || continue
        IFS= read -r vendor < "${dev}/vendor" 2>/dev/null || vendor=""
        [ "$vendor" = "0x8086" ] || continue
        if [ -r "${dev}/class" ]; then
            IFS= read -r pclass < "${dev}/class" 2>/dev/null || pclass=""
            case "$pclass" in 0x03*) ;; *) continue ;; esac
        fi
        IFS= read -r device < "${dev}/device" 2>/dev/null || device=""
        case "$device" in
            0x6420|0x64a0|0x64b0|0x6480|0x7dd1|0x7d51|0x7d41|0x7d67) lnl_mesa=1 ;;
        esac
    done
    has_opt "lnl_mesa" && lnl_mesa=1
    has_opt "no_lnl_mesa" && lnl_mesa=0

    # The X1607CA ACPI button synthesizes a release immediately after each press.
    legacy_power_button=0
    board_name=$(cat "${SYSFS_ROOT}/class/dmi/id/board_name" 2>/dev/null || true)
    if [ "$acpi_power_button" -eq 1 ] || [ "$acpi_power_button_sleep" -eq 1 ] ||
       { [ "$board_name" = X1607CA ] && [ "$force_tablet_mode" -eq 0 ]; }; then
        legacy_power_button=1
    fi
    if [ "$legacy_power_button" -eq 1 ]; then
        PM_BASE="${ROOT}/usr/share/power_manager"
        PM_DIR="${PM_BASE}/board_specific"
        if [ ! -L "$PM_BASE" ] && [ ! -L "$PM_DIR" ]; then
            tmp_lpb="${WORK_DIR}/legacy_power_button"
            printf '1\n' > "$tmp_lpb"
            atomic_install_file "$tmp_lpb" "${PM_DIR}/legacy_power_button" 0644 "$PM_DIR" "u:object_r:cros_usr_dirs:s0"
        fi
    fi

    CHROME_DEV="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$CHROME_DEV" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$CHROME_DEV" >&2
        mark_err 8
        return 1
    fi

    # Extract any custom non-managed user flags outside legacy/current blocks and strip managed lines
    custom_lines=""
    if [ -f "$CHROME_DEV" ]; then
        custom_lines=$(awk '
            /^# --- (PATCH[0-9][0-9]_[A-Z0-9_]+|MESA_LNL|CBX_PATCH|BRUNCH_CONSOLIDATED)_(START|END) ---$/ {
                skip = ($0 ~ /_START ---$/) ? 1 : 0
                next
            }
            skip { next }
            /^[[:space:]]*(#|$)/ { next }
            /^--ash-debug-shortcuts$/ { next }
            /^--gpu-sandbox-failures-fatal=no$/ { next }
            /^--enable-hardware-overlays=/ { next }
            /^--aura-legacy-power-button$/ { next }
            /^--force-tablet-power-button$/ { next }
            /^--arc-block-keymint$/ { next }
            /^--feature-management-(level|max-level|scope)=/ { next }
            /^--mahi-restrictions-override$/ { next }
            /^--ignore-gpu-blocklist$/ { next }
            /^--enable-gpu-rasterization$/ { next }
            /^--enable-zero-copy$/ { next }
            /^--enable-native-gpu-memory-buffers$/ { next }
            /^--use-vulkan=/ { next }
            /^--gr-context-type=/ { next }
            /^--disable-vulkan-surface$/ { next }
            /^--enable-skia-graphite$/ { next }
            /^--use-angle=gl$/ { next }
            /^--use-cmd-decoder=passthrough$/ { next }
            /^--disable-gpu-sandbox$/ { next }
            /^--enable-features=/ { next }
            /^--disable-features=/ { next }
            { print }
        ' "$CHROME_DEV")
    fi

    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    {
        printf '# --- BRUNCH_CONSOLIDATED_START ---\n'
        printf '%s\n' '--ash-debug-shortcuts'
        printf '%s\n' '--gpu-sandbox-failures-fatal=no'
        if [ "$legacy_power_button" -eq 1 ]; then
            printf '%s\n' '--aura-legacy-power-button'
        fi
        printf '%s\n' '--feature-management-level=1'
        printf '%s\n' '--feature-management-max-level=1'
        printf '%s\n' '--feature-management-scope=1'
        printf '%s\n' '--mahi-restrictions-override'
        gpu_features=Vulkan,CanvasOopRasterization
        disabled_features=FeatureManagementDisableChromeCompose,OrcaUseAccountCapabilities
        if [ "$lnl_mesa" -eq 1 ] && [ "$EXPERIMENTAL_COMP" -eq 0 ]; then
            # Use the Vulkan features selected by the working volteer session_manager.
            gpu_features=Vulkan,DefaultANGLEVulkan,VulkanFromANGLE
        else
            disabled_features="$disabled_features,VulkanFromANGLE,DefaultANGLEVulkan"
            if [ "$EXPERIMENTAL_COMP" -eq 0 ]; then
                disabled_features="$disabled_features,RawDraw,SkiaGraphite,TreesInViz"
            fi
            printf '%s\n' '--enable-hardware-overlays=single-fullscreen,single-on-top'
            printf '%s\n' '--ignore-gpu-blocklist' '--enable-gpu-rasterization' '--enable-zero-copy'
            printf '%s\n' '--enable-native-gpu-memory-buffers' '--use-vulkan=native'
            if [ "$EXPERIMENTAL_COMP" -eq 1 ]; then
                printf '%s\n' '--enable-skia-graphite'
            else
                printf '%s\n' '--gr-context-type=gl' '--disable-vulkan-surface'
            fi
            if [ "$lnl_mesa" -eq 1 ]; then
                printf '%s\n' '--use-angle=gl' '--use-cmd-decoder=passthrough'
            fi
        fi
        extra_features=""
        if [ "$EXPERIMENTAL_COMP" -eq 1 ]; then
            extra_features=",EnableDrDc,RawDraw,SkiaGraphite,TreesInViz"
        fi
        printf -- '--enable-features=%s\n' "CameraEffectsSupportedByHardware,FeatureManagementVideoConference,VcBackgroundReplace,ICASupportedByHardware,OnDeviceSpeechRecognition,Conch,ConchGenAi,ConchExpandTranscriptionLanguage,ConchLargeModel,FeatureManagementConchGenAi,FeatureManagementCrosSodaConchLanguages,TimeOfDayWallpaper,TimeOfDayScreenSaver,FeatureManagementTimeOfDayWallpaper,FeatureManagementTimeOfDayScreenSaver,SeaPen,FeatureManagementSeaPen,Orca,OrcaUseProdServer,OrcaOnWorkspace,OrcaAndHmr,OrcaInternationalizeElaborate,OrcaInternationalizeEmojify,OrcaInternationalizeFormalize,OrcaInternationalizeProofread,OrcaInternationalizeRephrase,OrcaInternationalizeShorten,Mahi,MahiUseProdServer,FeatureManagementOrca,FeatureManagementMahi,Lobster,FeatureManagementLobster,FeatureManagement16Desks,FeatureManagementDriveFsBulkPinning,FeatureManagementGameDashboardRecordGame,WebMachineLearningNeuralNetwork,LiveTranslate,FeatureManagementLiveTranslateCrOS,${gpu_features},FeatureManagementShowoff,FeatureManagementGrowthFramework,CrOSLateBootAudioAPNoiseCancellation,CrOSLateBootAudioStyleTransfer,VcDlcUi,FeatureManagementScanner,Scanner,SeaPenTextInput,SeaPenTextInputTranslation,SeaPenWallpaperCustomization,FeatureManagementBorealis${extra_features}"
        printf -- '--disable-features=%s\n' "$disabled_features"
        printf '# --- BRUNCH_CONSOLIDATED_END ---\n'
        if [ -n "$custom_lines" ]; then
            printf '%s\n' "$custom_lines"
        fi
    } > "$tmp_conf"

    REF_INIT="${ROOT}/etc/init/cras.conf"
    [ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
    [ -f "$REF_INIT" ] || REF_INIT=""
    atomic_install_file "$tmp_conf" "$CHROME_DEV" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0"

    if [ -f "${ROOT}/var/brunch/chrome_dev.conf" ] && [ ! -L "${ROOT}/var/brunch/chrome_dev.conf" ]; then
        atomic_install_file "$tmp_conf" "${ROOT}/var/brunch/chrome_dev.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0"
    fi

    UI_CONF="${ROOT}/etc/init/ui.conf"
    [ -f "$UI_CONF" ] && [ ! -L "$UI_CONF" ] || return 0
    tmp_ui="${WORK_DIR}/ui.conf"
    crosh_preload=""
    if has_opt enable_crosh_sudo; then
        for lib in /usr/lib/brunch-base/minioverride.so /usr/lib64/brunch-base/minioverride.so; do
            if [ -f "${ROOT}${lib}" ]; then
                crosh_preload="env LD_PRELOAD=${lib}"
                break
            fi
        done
        if [ -z "$crosh_preload" ]; then
            printf '%s\n' 'enable_crosh_sudo requires the Brunch minioverride.so in the target image' >&2
            return 1
        fi
    fi
    awk -v preload="$crosh_preload" '
        $0 == "env LD_PRELOAD=/usr/lib/brunch-base/minioverride.so" ||
        $0 == "env LD_PRELOAD=/usr/lib64/brunch-base/minioverride.so" { next }
        /^[[:space:]]*env[[:space:]]+LD_PRELOAD([[:space:]=]|$)/ && preload != "" {
            exit 42
        }
        /^[[:space:]]*"--chrome-command=\/opt\/google\/chrome\/chrome --ash-debug-shortcuts / &&
        / --feature-management-level=1 / && / --mahi-restrictions-override( |")/ {
            sub(/"--chrome-command=[^"]*"/, "\"${CHROME_COMMAND_FLAG}\"")
        }
        { print }
        END {
            if (preload != "") print preload
        }
    ' "$UI_CONF" > "$tmp_ui" || {
        rc=$?
        if [ "$rc" -eq 42 ]; then
            printf '%s\n' 'enable_crosh_sudo conflicts with the existing LD_PRELOAD in ui.conf' >&2
        fi
        return "$rc"
    }
    if [ "$(sha256sum < "$UI_CONF")" != "$(sha256sum < "$tmp_ui")" ]; then
        atomic_install_file "$tmp_ui" "$UI_CONF" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0"
    fi
}

provision_live_soda_dlcs() {
    [ "$LIVE" -eq 1 ] || return 0
    [ -S /run/dbus/system_bus_socket ] || return 0
    command -v dlcservice_util >/dev/null 2>&1 || return 0
    all_meta=$(run_dlc_metadata_util --metadata_dir="/opt/google/dlc" --list 2>/dev/null || printf '')
    for dlc_id in libsoda libsoda-model-en-us-cnch24d3 libsoda-model-en-us-df24d2 cros-camera-blur-detector-dlc ml-core-dlc timeofday-dlc; do
        case "$all_meta" in
            *"\"${dlc_id}\""*)
                printf 'Installing DLC: %s...\n' "$dlc_id"
                if command -v timeout >/dev/null 2>&1; then
                    timeout 30 dlcservice_util --install --id="$dlc_id" >/dev/null 2>&1 || true
                else
                    dlcservice_util --install --id="$dlc_id" >/dev/null 2>&1 || true
                fi
                ;;
        esac
    done
}

run_tests() {
    err=0
    conf="${ROOT}/etc/chrome_dev.conf"
    [ -f "$conf" ] && [ ! -L "$conf" ] || err=1
    bad_lines=$(awk '/^[[:space:]]*(#|$)/ { next } !/^--[A-Za-z0-9_.-]+(=[^[:space:]"]+)?$/ { print NR ":" $0 }' "$conf" 2>/dev/null || true)
    [ -z "$bad_lines" ] || err=1
    dup_chk=$(awk -F= '/^--enable-features=/ { n=split($2, a, ","); for(i=1;i<=n;i++) if(seen[a[i]]++) print a[i] }' "$conf" 2>/dev/null || true)
    [ -z "$dup_chk" ] || err=1
    if [ -n "$MODE_ARG" ]; then
        [ -x "${ROOT}/usr/sbin/brunch-cbx-patch" ] || err=1
    fi
    [ ! -e "${ROOT}/etc/init/brunch-pre-ui.conf" ] || err=1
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

if [ -n "$DONOR_BIN" ]; then
    DONOR_CACHE="$ROOTC/packages/cbplus-donor"
    extract_from_donor_bin "$DONOR_BIN"
    import_from_donor
fi

install_time_of_day_previews() {
    pak="$ROOT/opt/google/chrome/resources.pak"
    delta="$ROOTC/packages/time-of-day-r158.zstd"
    [ -f "$pak" ] && [ -f "$delta" ] || return 0
    # The resource IDs in the rex and volteer packs differ. Only the
    # Personalization bundle in this exact volteer build may be patched.
    original=5d870ffec317d72a35f56531b458e954f3b8c27b8295db278352b62f933c1e88
    repaired=96c08e7a63de613968724cfe92bb20ffb771405ba965a03fff4f4938034b7695
    case "$(sha256sum < "$pak")" in
        "$repaired "*) return 0 ;;
        "$original "*) ;;
        *) echo "Skipping thumbnail patch for a different Chrome resource pack" >&2; return 0 ;;
    esac
    ensure_workdir
    out="$WORK_DIR/personalization.pak"
    if [ "$LIVE" -eq 0 ]; then
        # ROOT-A ships zstd and its shared libraries. The initramfs does not.
        ld_so=$(find_ld_linux) || return 1
        "$ld_so" --library-path "$ROOT/usr/lib64:$ROOT/lib64" "$ROOT/usr/bin/zstd" \
            -q -d --patch-from="$pak" "$delta" -o "$out" || return 1
    else
        zstd -q -d --patch-from="$pak" "$delta" -o "$out" || return 1
    fi
    case "$(sha256sum < "$out")" in "$repaired "*) ;; *) return 1 ;; esac
    atomic_install_file "$out" "$pak" 0644 "$pak" "u:object_r:cros_system_file:s0"
}

configure_chrome_dev_and_ui
install_cached_dlc_assets
apply_splash_and_policies
install_optional_cbx_patcher

if [ "$INSTALL_LIVE_DLCS" -eq 1 ]; then
    provision_live_soda_dlcs
fi

if [ "$LIVE" -eq 1 ]; then
    run_priv initctl reload-configuration 2>/dev/null || true
    run_tests || mark_err 16
fi

# Preview generation may fail independently of the login job and Plus flags.
install_time_of_day_previews
exit "$ret"
