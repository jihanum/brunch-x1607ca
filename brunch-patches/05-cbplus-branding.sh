#!/bin/sh
# 05-cbplus-branding.sh
# Patch 5: Import & Apply Chromebook Plus frecon & Ash Boot Splash Assets & Branding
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
    printf '%s\n' "$parent_dir"
}

ROOTC=$(resolve_rootc)
SPLASH_CACHE="${ROOTC}/packages/cbplus-bootsplash"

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
DONOR_RAW_PART=""

while [ $# -gt 0 ]; do
    case "$1" in
        --test)
            ACTION="test"
            ;;
        --self-test-loop)
            ACTION="selftest"
            ;;
        --donor)
            shift
            if [ $# -eq 0 ] || [ -z "$1" ]; then
                printf 'ERROR: --donor requires a path to a brya/rex recovery .bin image.\n' >&2
                exit 1
            fi
            DONOR_BIN="$1"
            ;;
        --donor=*)
            DONOR_BIN="${1#--donor=}"
            ;;
        --donor-part=*)
            DONOR_RAW_PART="${1#--donor-part=}"
            ;;
        *)
            ;;
    esac
    shift
done

WORK_DIR=""
STAGING_TMP=""
LOOP_DEV=""
MNT_DIR=""

cleanup() {
    if [ -n "${STAGING_TMP:-}" ] && [ -e "$STAGING_TMP" ]; then
        run_priv rm -f -- "$STAGING_TMP" 2>/dev/null || true
    fi
    unmounted=1
    if [ -n "$MNT_DIR" ] && awk -v m="$MNT_DIR" '$2 == m { f=1; exit } END { exit !f }' /proc/mounts 2>/dev/null; then
        if ! { umount "$MNT_DIR" 2>/dev/null || run_priv umount "$MNT_DIR" 2>/dev/null; }; then
            unmounted=0
        fi
    fi
    if [ -n "$LOOP_DEV" ]; then
        losetup -d "$LOOP_DEV" 2>/dev/null || run_priv losetup -d "$LOOP_DEV" 2>/dev/null || true
    fi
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
        WORK_DIR=$(mktemp -d /tmp/patch05-splash.XXXXXX)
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

apply_splash_and_branding() {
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

    # Pre-validate every PNG before modifying any destination directory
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
                run_priv chown 0:0 -- "$dst_f"
                run_priv chmod 0644 -- "$dst_f"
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
                run_priv chown 0:0 -- "$dst_f"
                run_priv chmod 0644 -- "$dst_f"
                restore_selinux "$dst_f" "$ref_sys" "u:object_r:cros_system_file:s0"
            fi
        done
    done

    # Purge only obsolete frames not present in validated donor cache
    if [ "$use_cache" -eq 1 ]; then
        for d in "$img_100" "$anim_100"; do
            for oldf in "${d}/boot_splash_frame"*.png; do
                [ -e "$oldf" ] || [ -L "$oldf" ] || continue
                obase=$(basename -- "$oldf")
                [ -f "${src_100}/${obase}" ] || run_priv rm -f -- "$oldf"
            done
        done
        for d in "$img_200" "$anim_200"; do
            for oldf in "${d}/boot_splash_frame"*.png; do
                [ -e "$oldf" ] || [ -L "$oldf" ] || continue
                obase=$(basename -- "$oldf")
                [ -f "${src_200}/${obase}" ] || run_priv rm -f -- "$oldf"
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

    ensure_workdir
    conf="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$conf" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$conf" >&2
        exit 1
    fi
    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    if [ -f "$conf" ]; then
        awk '
            /^# --- PATCH05_BRANDING_START ---$/ { skip = 1; next }
            /^# --- PATCH05_BRANDING_END ---$/ { skip = 0; next }
            !skip { print }
        ' "$conf" > "$tmp_conf"
    else
        : > "$tmp_conf"
    fi

    cat >> "$tmp_conf" <<'BRAND_EOF'
# --- PATCH05_BRANDING_START ---
--enable-features=FeatureManagementOobeSimon,FeatureManagementOobeAiIntro,FeatureManagementOobeGeminiIntro,FeatureManagementShowoff,FeatureManagementGrowthFramework
# --- PATCH05_BRANDING_END ---
BRAND_EOF
    atomic_install_file "$tmp_conf" "$conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
}

run_loop_mount_selftest() {
    printf '=== [05-cbplus-branding] Non-Disruptive losetup + mount + PNG IHDR Self-Test ===\n'
    ensure_workdir
    test_img="${WORK_DIR}/mock_cbplus_roota.ext2"
    MNT_DIR="${WORK_DIR}/mnt"
    out_cache="${WORK_DIR}/cache_out"
    mkdir -p -- "$MNT_DIR" "$out_cache"

    dd if=/dev/zero of="$test_img" bs=1M count=8 status=none
    if command -v mkfs.ext2 >/dev/null 2>&1; then
        mkfs.ext2 -q -F "$test_img"
    elif [ -x /sbin/mkfs.ext2 ]; then
        /sbin/mkfs.ext2 -q -F "$test_img"
    elif command -v mkfs.ext4 >/dev/null 2>&1; then
        mkfs.ext4 -q -F "$test_img"
    else
        printf 'ERROR: No mkfs.ext2/mkfs.ext4 available for loop self-test\n' >&2
        exit 1
    fi

    LOOP_DEV=$(run_priv losetup -f --show -- "$test_img")
    run_priv mount "$LOOP_DEV" "$MNT_DIR"
    run_priv mkdir -p -- \
        "${MNT_DIR}/usr/share/chromeos-assets/animated_splash_screen/splash_100_percent" \
        "${MNT_DIR}/usr/share/chromeos-assets/animated_splash_screen/splash_200_percent"
    run_priv cp -f -- "${ROOT}/usr/share/chromeos-assets/images_100_percent/boot_splash_frame01.png" \
        "${MNT_DIR}/usr/share/chromeos-assets/animated_splash_screen/splash_100_percent/boot_splash_frame01.png"
    run_priv cp -f -- "${ROOT}/usr/share/chromeos-assets/images_200_percent/boot_splash_frame01.png" \
        "${MNT_DIR}/usr/share/chromeos-assets/animated_splash_screen/splash_200_percent/boot_splash_frame01.png"
    run_priv umount "$MNT_DIR"
    run_priv losetup -d "$LOOP_DEV"
    LOOP_DEV=""

    LOOP_DEV=$(run_priv losetup -r -f --show -- "$test_img")
    run_priv mount -o ro,nosuid,nodev,noexec "$LOOP_DEV" "$MNT_DIR"
    extract_splash_from_mounted_root "$MNT_DIR" "$out_cache"
    d100=$(verify_png_ihdr "${out_cache}/images_100_percent/boot_splash_frame01.png")
    d200=$(verify_png_ihdr "${out_cache}/images_200_percent/boot_splash_frame01.png")
    run_priv umount "$MNT_DIR"
    run_priv losetup -d "$LOOP_DEV"
    LOOP_DEV=""
    printf '[PASS] Loop-mount read-only donor extraction & PNG IHDR check succeeded (100%%=%s, 200%%=%s)\n' "$d100" "$d200"
}

run_live_tests() {
    printf '=== [05-cbplus-branding] Non-Disruptive Live Asset & Permission Verification ===\n'
    err=0
    assets="${ROOT}/usr/share/chromeos-assets"

    exp_100=""
    exp_200=""
    if [ -d "${SPLASH_CACHE}/images_100_percent" ]; then
        exp_100=$(find "${SPLASH_CACHE}/images_100_percent" -maxdepth 1 -type f -name 'boot_splash_frame*.png' 2>/dev/null | wc -l | tr -d ' ')
    fi
    if [ -d "${SPLASH_CACHE}/images_200_percent" ]; then
        exp_200=$(find "${SPLASH_CACHE}/images_200_percent" -maxdepth 1 -type f -name 'boot_splash_frame*.png' 2>/dev/null | wc -l | tr -d ' ')
    fi

    for dir_rel in \
        "images_100_percent" \
        "images_200_percent" \
        "animated_splash_screen/splash_100_percent" \
        "animated_splash_screen/splash_200_percent"
    do
        tdir="${assets}/${dir_rel}"
        if [ ! -d "$tdir" ] || [ -L "$tdir" ]; then
            printf '[FAIL] Missing splash asset directory: %s\n' "$tdir" >&2
            err=1
            continue
        fi
        f_count=0
        sample_dim=""
        for pf in "${tdir}/boot_splash_frame"*.png; do
            [ -f "$pf" ] && [ ! -L "$pf" ] || continue
            dim=$(verify_png_ihdr "$pf" || printf '')
            if [ -z "$dim" ]; then
                printf '[FAIL] Corrupted PNG or invalid IHDR: %s\n' "$pf" >&2
                err=1
            fi
            [ -n "$sample_dim" ] || [ "$pf" = "${tdir}/boot_splash_frame00.png" ] || sample_dim="$dim"
            meta=$(stat -c '%u:%g:%a' "$pf")
            if [ "$meta" != "0:0:644" ]; then
                printf '[FAIL] Bad ownership/mode (%s) on %s\n' "$meta" "$pf" >&2
                err=1
            fi
            f_count=$((f_count + 1))
        done

        expected_cnt=""
        case "$dir_rel" in
            *100_percent*) expected_cnt="$exp_100" ;;
            *200_percent*) expected_cnt="$exp_200" ;;
        esac
        if [ "$f_count" -eq 0 ]; then
            printf '[FAIL] Zero boot_splash_frame*.png files in %s\n' "$tdir" >&2
            err=1
        elif [ -n "$expected_cnt" ] && [ "$expected_cnt" -gt 0 ] && [ "$f_count" -ne "$expected_cnt" ]; then
            printf '[FAIL] Frame count mismatch (stale frames) in %s: got %d, expected %d\n' "$tdir" "$f_count" "$expected_cnt" >&2
            err=1
        else
            printf '[PASS] %s: %d valid PNG frames verified (IHDR=%s, root:root 0644)\n' "$tdir" "$f_count" "${sample_dim:-valid}"
        fi
    done

    if [ -f "${SPLASH_CACHE}/splash_animation.json" ]; then
        if [ -f "${assets}/animated_splash_screen/splash_animation.json" ] && \
           [ ! -L "${assets}/animated_splash_screen/splash_animation.json" ] && \
           [ "$(stat -c '%u:%g:%a' "${assets}/animated_splash_screen/splash_animation.json")" = "0:0:644" ]; then
            printf '[PASS] Verified %s/animated_splash_screen/splash_animation.json (root:root 0644)\n' "$assets"
        else
            printf '[FAIL] Missing or bad permissions on splash_animation.json\n' >&2
            err=1
        fi
    fi

    if [ -f "${ROOT}/etc/chrome_dev.conf" ] && \
       grep -qF "FeatureManagementOobeSimon" "${ROOT}/etc/chrome_dev.conf" && \
       ! grep -qF "FeatureManagementRoundedWindows" "${ROOT}/etc/chrome_dev.conf"; then
        printf '[PASS] Chromebook Plus branding flags verified in /etc/chrome_dev.conf (RoundedWindows disabled)\n'
    else
        printf '[FAIL] Chromebook Plus branding flags invalid in /etc/chrome_dev.conf\n' >&2
        err=1
    fi

    return "$err"
}

if [ "$ACTION" = "selftest" ]; then
    run_loop_mount_selftest
    exit $?
fi

if [ "$ACTION" = "test" ]; then
    run_live_tests
    exit $?
fi

if [ -n "$DONOR_BIN" ] || [ -n "$DONOR_RAW_PART" ]; then
    import_from_donor
fi

apply_splash_and_branding

if [ "$LIVE" -eq 1 ]; then
    run_live_tests
fi
