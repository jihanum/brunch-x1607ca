#!/bin/sh
# 96-util-updater.sh
# Install pure POSIX sh chromeos-update manual updater, hardened auto-updater
# (/usr/share/brunch-updater/update, /usr/sbin/update, /usr/bin/update),
# and DNS-guarded boot update check (/etc/init/brunch-install-update.conf).

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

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

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_FILE=""
REMOUNTED_RO=0
run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

cleanup() {
    [ -n "${TMP_FILE:-}" ] && run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
    if [ "${REMOUNTED_RO:-0}" -eq 1 ]; then
        run_priv sync 2>/dev/null || true
        run_priv mount -o remount,ro / 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

set_selinux_ctx() {
    dst="$1"; ref="$2"; ctx="$3"
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h --reference="$ref" -- "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h -- "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr -h --only-values -n security.selinux -- "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            run_priv setfattr -h -n security.selinux -v "$ref_ctx" -- "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -h -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || \
        run_priv setfattr -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || true
    fi
    return 0
}

if [ "$LIVE" -eq 1 ]; then
    if awk '$5 == "/" && ($6 ~ /(^|,)ro(,|$)/) { found=1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
        run_priv mount -o remount,rw /
        REMOUNTED_RO=1
    fi
fi

# Brunch versioned rex provisioning v1
# The initramfs rebuilds ROOT-A from ROOT-B, then executes this patch with the new ROOT-A mounted.
patch_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) || exit 1
packages=${patch_dir%/*}/packages
rex_helper=$patch_dir/packages/rex-assets.inc
if [ ! -e "$rex_helper" ] && [ ! -L "$rex_helper" ]; then rex_helper=$packages/rex-assets.inc; fi
if [ ! -f "$rex_helper" ] || [ ! -r "$rex_helper" ] || [ -L "$rex_helper" ]; then
    printf 'Missing or invalid Rex helper: %s\n' "$rex_helper" >&2
    exit 1
fi

apply_cached_rex() (
    case "$(sed -n 's/^CHROMEOS_RELEASE_BOARD=//p' "$ROOT/etc/lsb-release" 2>/dev/null)" in
        volteer|volteer-signed-*) ;; *) exit 0 ;;
    esac
    version=$(sed -n 's/^CHROMEOS_RELEASE_VERSION=//p' "$ROOT/etc/lsb-release")
    . "$rex_helper" || exit 1
    archive=$(rex_cached_archive "$packages" "$version") || exit 0
    rex_assets_current "${ROOT:-/}" "$version" && exit 0
    tmp=$(mktemp -d "$ROOT/usr/share/.rex-boot.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$tmp"' EXIT
    tar -xzf "$archive" -C "$tmp" &&
        rex_install_assets "$tmp" "${ROOT:-/}" "$version"
)

REF_BIN="${ROOT}/usr/sbin/alsactl"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"
[ -e "$REF_BIN" ] || REF_BIN=""
REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
[ -f "$REF_INIT" ] || REF_INIT=""

# 1. Install /usr/sbin/chromeos-update
run_priv mkdir -p "${ROOT}/usr/sbin"
TMP_FILE=$(run_priv mktemp "${ROOT}/usr/sbin/.chromeos-update.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'UPDATE' && run_priv chmod 0755 "$TMP_FILE"
#!/bin/sh
# Pure POSIX sh manual updater for ChromeOS and Brunch partitions (zero-stage streaming).

set -eu
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

usage() {
    printf '\n'
    printf 'Brunch updater: update ChromeOS or brunch in the running environment.\n'
    printf 'Usage: chromeos-update [-f <brunch.tar.gz>] [-e] [-r <recovery.bin> | -z <recovery.bin.zip>] [-n | --activate-only]\n'
    printf -- '-f, --framework (Brunch release archive path): Update brunch (streams rootc.img directly)\n'
    printf -- '-e, --efi: Update the efi partition (to be used in addition to -f flag)\n'
    printf -- '-r, --recovery (unzipped ChromeOS recovery image path): Update chromeos\n'
    printf -- '-z, --recovery-zip (zipped ChromeOS recovery .bin.zip path): Stream ChromeOS ROOT-A directly without extracting .bin\n'
    printf -- '-n, --no-activate: Write partitions without switching KERN-A/KERN-B boot priorities\n'
    printf -- '    --activate-only: Switch KERN-A/KERN-B boot priorities without writing partitions\n'
    printf -- '-h, --help: Display this menu\n'
}

resolve_existing_file() {
    p="$1"
    p_dir=$(dirname -- "$p")
    p_base=$(basename -- "$p")
    abs_dir=$(CDPATH= cd -- "$p_dir" && pwd -P)
    readlink -f "${abs_dir%/}/${p_base}" 2>/dev/null || printf '%s/%s\n' "${abs_dir%/}" "$p_base"
}

tar_member_info() {
    arc="$1"; name="$2"
    if tar -tzf "$arc" -- "$name" >/dev/null 2>&1; then
        mem="$name"
    elif tar -tzf "$arc" -- "./$name" >/dev/null 2>&1; then
        mem="./$name"
    else
        return 1
    fi
    meta=$(tar -tvzf "$arc" -- "$mem" 2>/dev/null | head -n 1 || true)
    case "$meta" in
        -*) ;;
        *) return 1 ;;
    esac
    sz=$(printf '%s\n' "$meta" | awk '{ print $3 }')
    case "$sz" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$sz" -gt 0 ] || return 1
    printf '%s|%s\n' "$mem" "$sz"
}

find_zip_bin_member() {
    zip_p="$1"
    bin_list=$(bsdtar -tf "$zip_p" 2>/dev/null || return 1)
    bin_count=0
    target_member=""
    old_ifs=$IFS
    IFS='
'
    for entry in $bin_list; do
        case "$entry" in
            -*|*/*|*..*) continue ;;
            *.bin)
                bin_count=$((bin_count + 1))
                target_member="$entry"
                ;;
        esac
    done
    IFS=$old_ifs
    if [ "$bin_count" -ne 1 ] || [ -z "$target_member" ]; then
        return 1
    fi
    printf '%s\n' "$target_member"
}

parse_gpt_from_stdin() {
    dd bs=512 count=128 iflag=fullblock 2>/dev/null | od -v -An -tu1 | awk '
    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
    function u32(o) { return b[o] + b[o + 1] * 256 + b[o + 2] * 65536 + b[o + 3] * 16777216 }
    function u64(o) { return u32(o) + u32(o + 4) * 4294967296 }
    END {
        if (n < 1024) exit 1
        sig = sprintf("%c%c%c%c%c%c%c%c", b[512], b[513], b[514], b[515], b[516], b[517], b[518], b[519])
        if (sig != "EFI PART") exit 1
        part_lba = u64(512 + 72)
        num_ent  = u32(512 + 80)
        ent_sz   = u32(512 + 84)
        if (part_lba < 2 || num_ent < 1 || ent_sz < 128) exit 1
        base = part_lba * 512
        for (e = 0; e < num_ent; e++) {
            off = base + e * ent_sz
            if (off + ent_sz > n) break
            nz = 0
            for (k = 0; k < 16; k++) {
                if (b[off + k] != 0) { nz = 1; break }
            }
            if (!nz) continue
            slba = u64(off + 32)
            elba = u64(off + 40)
            if (elba < slba) continue
            name = ""
            for (k = 56; k + 1 < ent_sz && k < 128; k += 2) {
                ch = b[off + k] + b[off + k + 1] * 256
                if (ch == 0) break
                if (ch >= 32 && ch < 127) name = name sprintf("%c", ch)
            }
            printf "PART %d|%s|%.0f|%.0f\n", e + 1, name, slba, (elba - slba + 1)
        }
    }'
}

verify_tar_member_stream() {
    arc="$1"; mem="$2"; exp_bytes="$3"
    rm -f -- "${RUN_TMP}/tar_chk.rc" "${RUN_TMP}/tar_chk.cnt"
    wr_rc=0
    {
        tar -xOzf "$arc" -- "$mem" 2>/dev/null
        printf '%s\n' "$?" > "${RUN_TMP}/tar_chk.rc"
    } | wc -c > "${RUN_TMP}/tar_chk.cnt" || wr_rc=$?
    [ "$wr_rc" -eq 0 ] || return 1
    tar_rc=$(tr -dc '0-9' < "${RUN_TMP}/tar_chk.rc" 2>/dev/null || printf '1')
    tar_cnt=$(tr -dc '0-9' < "${RUN_TMP}/tar_chk.cnt" 2>/dev/null || printf '0')
    [ "${tar_rc:-1}" = "0" ] && [ "${tar_cnt:-0}" = "$exp_bytes" ]
}

stream_tar_member_to_dev() {
    arc="$1"; mem="$2"; exp_bytes="$3"; dst_dev="$4"
    rm -f -- "${RUN_TMP}/tar_wr.rc" "${RUN_TMP}/tar_dd.err"
    wr_rc=0
    {
        tar -xOzf "$arc" -- "$mem" 2>/dev/null
        printf '%s\n' "$?" > "${RUN_TMP}/tar_wr.rc"
    } | dd bs=1048576 iflag=fullblock of="$dst_dev" conv=fsync 2>"${RUN_TMP}/tar_dd.err" || wr_rc=$?
    [ "$wr_rc" -eq 0 ] || return 1
    tar_rc=$(tr -dc '0-9' < "${RUN_TMP}/tar_wr.rc" 2>/dev/null || printf '1')
    [ "${tar_rc:-1}" = "0" ] || return 1
    awk -v exp_sz="$exp_bytes" '/bytes.*copied/ { if ($1 == exp_sz) ok = 1 } END { exit !ok }' "${RUN_TMP}/tar_dd.err" 2>/dev/null
}

recovery=""
recovery_zip=""
framework=""
update_efi=0
no_activate=0
activate_only=0

while [ $# -gt 0 ]; do
    case "$1" in
        -r|--recovery)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            if [ ! -f "$1" ] || [ -L "$1" ]; then
                printf 'ChromeOS recovery image %s not found or invalid\n' "$1" >&2
                exit 1
            fi
            rec_abs=$(resolve_existing_file "$1")
            rec_roota=$(cgpt find -n -l ROOT-A "$rec_abs" 2>/dev/null | head -n 1 || true)
            [ -n "$rec_roota" ] || rec_roota="3"
            rec_efi=$(cgpt find -n -l EFI-SYSTEM "$rec_abs" 2>/dev/null | head -n 1 || true)
            [ -n "$rec_efi" ] || rec_efi="12"
            part_efi_b=$(cgpt show -i "$rec_efi" -b "$rec_abs" 2>/dev/null || printf '0')
            part_roota_lbl=$(cgpt show -i "$rec_roota" -l "$rec_abs" 2>/dev/null || true)
            case "$part_efi_b" in ''|*[!0-9]*) part_efi_b=0 ;; esac
            if [ "$part_efi_b" -eq 0 ] || [ "$part_roota_lbl" != "ROOT-A" ]; then
                printf '%s is not a valid ChromeOS recovery image (have you unzipped it ?)\n' "$1" >&2
                exit 1
            fi
            recovery="$rec_abs"
            ;;
        -z|--recovery-zip)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            if [ ! -f "$1" ] || [ -L "$1" ]; then
                printf 'ChromeOS recovery zip %s not found or invalid\n' "$1" >&2
                exit 1
            fi
            recovery_zip=$(resolve_existing_file "$1")
            ;;
        -f|--framework)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            if [ ! -f "$1" ] || [ -L "$1" ]; then
                printf 'Brunch release archive not found or invalid: %s\n' "$1" >&2
                exit 1
            fi
            fw_abs=$(resolve_existing_file "$1")
            if ! tar_member_info "$fw_abs" "rootc.img" >/dev/null 2>&1; then
                printf '%s is not a valid Brunch release archive\n' "$1" >&2
                exit 1
            fi
            framework="$fw_abs"
            ;;
        -e|--efi)
            update_efi=1
            ;;
        -n|--no-activate)
            no_activate=1
            ;;
        --activate-only)
            activate_only=1
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf '%s argument is not valid\n' "$1" >&2
            usage >&2
            exit 1
            ;;
    esac
    shift
done

if [ -n "$recovery" ] && [ -n "$recovery_zip" ]; then
    printf 'Cannot specify both -r and -z.\n' >&2
    exit 1
fi

if [ "$activate_only" -eq 1 ]; then
    if [ -n "$framework" ] || [ -n "$recovery" ] || [ -n "$recovery_zip" ] || [ "$no_activate" -eq 1 ]; then
        printf -- '--activate-only cannot be combined with -f, -r, -z, or -n.\n' >&2
        exit 1
    fi
elif [ -z "$framework" ] && [ -z "$recovery" ] && [ -z "$recovery_zip" ]; then
    printf 'At least one of -f, -r, -z, or --activate-only must be provided.\n' >&2
    usage >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    printf 'Please run this script with sudo\n' >&2
    exit 1
fi

rootc_mem=""
rootc_img_bytes="0"
if [ -n "$framework" ]; then
    rc_info=$(tar_member_info "$framework" "rootc.img") || {
        printf '%s does not contain a valid rootc.img\n' "$framework" >&2
        exit 1
    }
    rootc_mem=${rc_info%%|*}
    rootc_img_bytes=${rc_info#*|}
fi

efi_mem=""
efi_img_bytes="0"
if [ -n "$framework" ] && [ "$update_efi" -eq 1 ]; then
    ef_info=$(tar_member_info "$framework" "efi_secure.img") || {
        printf '%s does not contain efi_secure.img\n' "$framework" >&2
        exit 1
    }
    efi_mem=${ef_info%%|*}
    efi_img_bytes=${ef_info#*|}
fi

if [ -L /run ] || [ -L /run/chromeos-update.lock ]; then
    printf 'Refusing symlink lock path\n' >&2
    exit 1
fi

RUN_TMP=""
cleanup() {
    [ -n "${RUN_TMP:-}" ] && rm -rf -- "$RUN_TMP" || true
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

exec 9>>/run/chromeos-update.lock
flock -n 9 || { printf 'Another chromeos-update instance is already running.\n' >&2; exit 1; }
chmod 0600 /run/chromeos-update.lock 2>/dev/null || true

RUN_TMP=$(mktemp -d /run/chromeos-update.XXXXXX)
chmod 0700 "$RUN_TMP"

cd /
destination=$(rootdev -d)
case "$destination" in
    *[0-9]) partition="${destination}p" ;;
    *) partition="$destination" ;;
esac
resolve_part_idx() {
    _img="$1"; _lbl="$2"; _fb="$3"
    _idx=$(cgpt find -n -l "$_lbl" "$_img" 2>/dev/null | head -n 1 || true)
    case "$_idx" in
        ''|*[!0-9]*) printf '%s\n' "$_fb" ;;
        *) printf '%s\n' "$_idx" ;;
    esac
}
refuse_if_mounted() {
    _dev="$1"
    _mnt=$(awk -v d="$_dev" '$1 == d { print $2; exit }' /proc/mounts 2>/dev/null || true)
    if [ -n "$_mnt" ]; then
        printf 'Target partition %s is currently mounted at %s; unmount it before updating.\n' "$_dev" "$_mnt" >&2
        exit 1
    fi
}
dest_kerna=$(resolve_part_idx "$destination" "KERN-A" "2")
dest_kernb=$(resolve_part_idx "$destination" "KERN-B" "4")
dest_rootb=$(resolve_part_idx "$destination" "ROOT-B" "5")
dest_rootc=$(resolve_part_idx "$destination" "ROOT-C" "7")
dest_efi=$(resolve_part_idx "$destination" "EFI-SYSTEM" "12")

if [ "$activate_only" -eq 1 ]; then
    sync
    cgpt add -i "$dest_kerna" -S 0 -T 15 -P 0 "$destination"
    cgpt add -i "$dest_kernb" -S 0 -T 15 -P 15 "$destination"
    sync
    printf 'Update complete.\n'
    exit 0
fi

# Pre-validate recovery image & partition fit BEFORE modifying ROOT-C/EFI or KERN-B priorities.
start=""
size=""
rootb_dev="${partition}${dest_rootb}"
zip_bin_member=""

if [ -n "$recovery" ]; then
    rec_roota=$(resolve_part_idx "$recovery" "ROOT-A" "3")
    start=$(cgpt show -i "$rec_roota" -b "$recovery" 2>/dev/null || printf '')
    size=$(cgpt show -i "$rec_roota" -s "$recovery" 2>/dev/null || printf '')
    case "${start}:${size}" in
        ''|*:*[!0-9]*|*[!0-9]*:*) printf 'Could not read partition table of %s\n' "$recovery" >&2; exit 1 ;;
    esac
    [ -n "$start" ] && [ -n "$size" ] && [ "$size" -gt 0 ] || { printf 'Invalid recovery geometry\n' >&2; exit 1; }
    [ -b "$rootb_dev" ] || { printf 'Target partition %s is not a block device\n' "$rootb_dev" >&2; exit 1; }
    rootb_bytes=$(blockdev --getsize64 "$rootb_dev" 2>/dev/null || printf '0')
    case "$rootb_bytes" in ''|*[!0-9]*) rootb_bytes=0 ;; esac
    rec_bytes=$((size * 512))
    if [ "$rec_bytes" -gt "$rootb_bytes" ]; then
        printf 'Recovery ROOT-A (%s bytes) does not fit in ROOT-B (%s bytes)\n' "$rec_bytes" "$rootb_bytes" >&2
        exit 1
    fi
    refuse_if_mounted "$rootb_dev"
fi

if [ -n "$recovery_zip" ]; then
    zip_bin_member=$(find_zip_bin_member "$recovery_zip") || {
        printf '%s does not contain exactly one top-level .bin image\n' "$recovery_zip" >&2
        exit 1
    }
    gpt_lines=$(bsdtar -xOf "$recovery_zip" -- "$zip_bin_member" 2>/dev/null | parse_gpt_from_stdin || true)
    if [ -z "$gpt_lines" ]; then
        printf '%s (%s) does not contain a valid GPT header\n' "$recovery_zip" "$zip_bin_member" >&2
        exit 1
    fi
    efi_b=$(printf '%s\n' "$gpt_lines" | awk -F'|' '$2 == "EFI-SYSTEM" { print $3; exit }')
    roota_pair=$(printf '%s\n' "$gpt_lines" | awk -F'|' '$2 == "ROOT-A" { print $3 ":" $4; exit }')
    case "${efi_b:-0}" in ''|*[!0-9]*) efi_b=0 ;; esac
    start=${roota_pair%%:*}
    size=${roota_pair#*:}
    case "${start}:${size}" in
        ''|*:*[!0-9]*|*[!0-9]*:*) printf 'Could not parse ROOT-A geometry in %s\n' "$zip_bin_member" >&2; exit 1 ;;
    esac
    if [ "$efi_b" -eq 0 ] || [ "$start" -eq 0 ] || [ "$size" -le 0 ]; then
        printf 'Invalid ChromeOS GPT layout inside %s (%s)\n' "$recovery_zip" "$zip_bin_member" >&2
        exit 1
    fi
    [ -b "$rootb_dev" ] || { printf 'Target partition %s is not a block device\n' "$rootb_dev" >&2; exit 1; }
    rootb_bytes=$(blockdev --getsize64 "$rootb_dev" 2>/dev/null || printf '0')
    case "$rootb_bytes" in ''|*[!0-9]*) rootb_bytes=0 ;; esac
    rec_bytes=$((size * 512))
    if [ "$rec_bytes" -gt "$rootb_bytes" ]; then
        printf 'Recovery ROOT-A (%s bytes) does not fit in ROOT-B (%s bytes)\n' "$rec_bytes" "$rootb_bytes" >&2
        exit 1
    fi
    refuse_if_mounted "$rootb_dev"
fi

# Stream ChromeOS recovery BEFORE Brunch when both are requested, or independently.
if [ -n "$recovery" ]; then
    if [ $((start % 2048)) -eq 0 ] && [ $((size % 2048)) -eq 0 ]; then
        dd_bs=1048576
        dd_skip=$((start / 2048))
        dd_cnt=$((size / 2048))
    elif [ $((start % 8)) -eq 0 ] && [ $((size % 8)) -eq 0 ]; then
        dd_bs=4096
        dd_skip=$((start / 8))
        dd_cnt=$((size / 8))
    else
        dd_bs=512
        dd_skip="$start"
        dd_cnt="$size"
    fi
    if ! dd if="$recovery" of="$rootb_dev" bs="$dd_bs" skip="$dd_skip" count="$dd_cnt" conv=fsync 2>"${RUN_TMP}/rec_dd.err"; then
        printf 'Failed to write ROOT-B. ChromeOS was not updated and partition priorities are unchanged.\n' >&2
        exit 1
    fi
    printf 'ChromeOS partition written.\n'
fi

if [ -n "$recovery_zip" ]; then
    skip_mb=$((start / 2048))
    skip_rem=$((start % 2048))
    size_mb=$((size / 2048))
    size_rem=$((size % 2048))
    rm -f -- "${RUN_TMP}/bsdtar.rc" "${RUN_TMP}/dd_main.err" "${RUN_TMP}/dd_rem.err"
    printf 'Streaming %s ROOT-A (%s MB) directly to %s...\n' "$zip_bin_member" "$((size / 2048))" "$rootb_dev"
    pipe_rc=0
    {
        bsdtar -xOf "$recovery_zip" -- "$zip_bin_member" 2>"${RUN_TMP}/bsdtar.err"
        printf '%s\n' "$?" > "${RUN_TMP}/bsdtar.rc"
    } | {
        if [ "$skip_mb" -gt 0 ]; then
            dd bs=1048576 count="$skip_mb" iflag=fullblock of=/dev/null 2>/dev/null || exit 1
        fi
        if [ "$skip_rem" -gt 0 ]; then
            dd bs=512 count="$skip_rem" iflag=fullblock of=/dev/null 2>/dev/null || exit 1
        fi
        if [ "$size_mb" -gt 0 ]; then
            dd bs=1048576 count="$size_mb" iflag=fullblock of="$rootb_dev" conv=fsync 2>"${RUN_TMP}/dd_main.err" || exit 1
        fi
        if [ "$size_rem" -gt 0 ]; then
            dd bs=512 count="$size_rem" iflag=fullblock of="$rootb_dev" seek=$((size_mb * 2048)) conv=notrunc,fsync 2>"${RUN_TMP}/dd_rem.err" || exit 1
        fi
        # Drain remaining archive bytes to EOF so bsdtar completes full ZIP CRC32 validation.
        cat > /dev/null
    } || pipe_rc=$?
    bsdtar_rc=$(tr -dc '0-9' < "${RUN_TMP}/bsdtar.rc" 2>/dev/null || printf '1')
    main_ok=1
    if [ "$size_mb" -gt 0 ]; then
        grep -q "^${size_mb}+0 records out\$" "${RUN_TMP}/dd_main.err" 2>/dev/null || main_ok=0
    fi
    rem_ok=1
    if [ "$size_rem" -gt 0 ]; then
        grep -q "^${size_rem}+0 records out\$" "${RUN_TMP}/dd_rem.err" 2>/dev/null || rem_ok=0
    fi
    if [ "$pipe_rc" -ne 0 ] || [ "${bsdtar_rc:-1}" != "0" ] || [ "$main_ok" -ne 1 ] || [ "$rem_ok" -ne 1 ]; then
        printf 'Failed to stream ROOT-A from %s (pipe=%s, bsdtar=%s). Partition priorities are unchanged.\n' \
            "$recovery_zip" "$pipe_rc" "${bsdtar_rc:-1}" >&2
        [ -s "${RUN_TMP}/bsdtar.err" ] && cat "${RUN_TMP}/bsdtar.err" >&2 || true
        exit 1
    fi
    printf 'ChromeOS partition written (ZIP CRC32 verified).\n'
fi

if [ -n "$framework" ]; then
    rootc_dev="${partition}${dest_rootc}"
    [ -b "$rootc_dev" ] || { printf 'Target partition %s is not a block device\n' "$rootc_dev" >&2; exit 1; }
    rootc_part_bytes=$(blockdev --getsize64 "$rootc_dev" 2>/dev/null || printf '0')
    case "$rootc_part_bytes" in ''|*[!0-9]*) rootc_part_bytes=0 ;; esac
    if [ "$rootc_img_bytes" -le 0 ] || [ "$rootc_img_bytes" -gt "$rootc_part_bytes" ]; then
        printf 'rootc.img (%s bytes) does not fit in %s (%s bytes)\n' "$rootc_img_bytes" "$rootc_dev" "$rootc_part_bytes" >&2
        exit 1
    fi

    if ! verify_tar_member_stream "$framework" "$rootc_mem" "$rootc_img_bytes"; then
        printf 'Integrity check failed while streaming %s from %s\n' "$rootc_mem" "$framework" >&2
        exit 1
    fi
    refuse_if_mounted "$rootc_dev"

    if [ "$update_efi" -eq 1 ]; then
        efi_dev="${partition}${dest_efi}"
        [ -b "$efi_dev" ] || { printf 'Target partition %s is not a block device\n' "$efi_dev" >&2; exit 1; }
        efi_part_bytes=$(blockdev --getsize64 "$efi_dev" 2>/dev/null || printf '0')
        case "$efi_part_bytes" in ''|*[!0-9]*) efi_part_bytes=0 ;; esac
        if [ "$efi_img_bytes" -le 0 ] || [ "$efi_img_bytes" -gt "$efi_part_bytes" ]; then
            printf 'efi_secure.img (%s bytes) does not fit in %s (%s bytes)\n' "$efi_img_bytes" "$efi_dev" "$efi_part_bytes" >&2
            exit 1
        fi
        if ! verify_tar_member_stream "$framework" "$efi_mem" "$efi_img_bytes"; then
            printf 'Integrity check failed while streaming %s from %s\n' "$efi_mem" "$framework" >&2
            exit 1
        fi
        refuse_if_mounted "$efi_dev"
    fi

    printf 'Streaming %s (%s MB) directly to %s...\n' "$rootc_mem" "$((rootc_img_bytes / 1048576))" "$rootc_dev"
    if ! stream_tar_member_to_dev "$framework" "$rootc_mem" "$rootc_img_bytes" "$rootc_dev"; then
        printf 'Failed to write the brunch framework partition.\n' >&2
        exit 1
    fi
    if [ "$update_efi" -eq 1 ]; then
        if ! stream_tar_member_to_dev "$framework" "$efi_mem" "$efi_img_bytes" "$efi_dev"; then
            printf 'Failed to write the EFI partition.\n' >&2
            exit 1
        fi
    fi
    printf 'Brunch partitions written.\n'
fi

if [ "$no_activate" -eq 0 ]; then
    sync
    cgpt add -i "$dest_kerna" -S 0 -T 15 -P 0 "$destination"
    cgpt add -i "$dest_kernb" -S 0 -T 15 -P 15 "$destination"
    sync
    printf 'Update complete.\n'
else
    sync
    printf 'Partitions written (--no-activate; boot priorities unchanged).\n'
fi

exit 0
UPDATE
then
    set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
    if [ -L "${ROOT}/usr/sbin/chromeos-update" ]; then run_priv rm -f -- "${ROOT}/usr/sbin/chromeos-update"; fi
    if run_priv mv -f -- "$TMP_FILE" "${ROOT}/usr/sbin/chromeos-update"; then
        TMP_FILE=""
    else
        run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 1
    fi
else
    run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    mark_err 1
fi

# A developer directory may contain an unrelated command. Never unlink it.
if [ "$LIVE" -eq 1 ] && [ -x /usr/local/bin/update ]; then
    echo "Brunch: check PATH for an update command shadowing /usr/sbin/update" >&2
fi

# 3. Install hardened auto-updater (/usr/share/brunch-updater/update, /usr/sbin/update, /usr/bin/update)
write_update_script() {
    target="$1"
    t_dir=$(dirname -- "$target")
    t_base=$(basename -- "$target")
    run_priv mkdir -p "$t_dir" || return 1
    [ ! -L "$target" ] || run_priv rm -f -- "$target" || return 1
    TMP_FILE=$(run_priv mktemp "${t_dir}/.${t_base}.tmp.XXXXXX") || return 1
    cat << 'UPDATER_EOF' > "$TMP_FILE" || return 1
#!/bin/sh
# Pure POSIX sh Hardened Auto-Updater for ASUS X1607CA (jihanum/brunch-x1607ca + volteer).
# Uses only POSIX /bin/sh, awk, sed, bsdtar, curl, sha1sum, sha256sum, cgpt, od, wc, dd (no Python, Bash, or /usr/local).

set -eu
umask 022

export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

GITHUB_REPO="jihanum/brunch-x1607ca"
REQUIRE_RECOVERY_SHA1="true"

STATE_DIR="${BRUNCH_UPDATER_STATE_DIR:-/mnt/stateful_partition/brunch/updater}"
WORK_DIR="${STATE_DIR}/tmp"
MNT_CHECK="${STATE_DIR}/mnt_verify"
STATE_FILE="${STATE_DIR}/version_state.env"
LOG_FILE="${STATE_DIR}/updater.log"
LOCK_FILE="${BRUNCH_UPDATER_LOCK_FILE:-/run/brunch_updater.lock}"

normalize_int() {
    case "${1:-}" in
        ''|*[!0-9]*) printf '0\n' ;;
        *) printf '%s\n' "$1" ;;
    esac
}

get_lsb_val() {
    file="$1"
    key="$2"
    default_val="$3"
    val=""
    if [ -f "$file" ] && [ ! -L "$file" ]; then
        val=$(LSB_KEY="$key" awk -F= '
            BEGIN { k = ENVIRON["LSB_KEY"] }
            $1 == k {
                v = substr($0, length(k) + 2)
                gsub(/[\r\n"\047]/, "", v)
                if (v != "") { print v; exit }
            }
        ' "$file" 2>/dev/null || true)
    fi
    if [ -n "$val" ]; then
        printf '%s\n' "$val"
    else
        printf '%s\n' "$default_val"
    fi
}

CROS_BOARD="${BRUNCH_UPDATER_BOARD:-$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_BOARD" "volteer")}"
CROS_BOARD=$(printf '%s' "${CROS_BOARD%%-*}" | tr -cd 'A-Za-z0-9_-')
[ -n "$CROS_BOARD" ] || CROS_BOARD="volteer"
CROS_CHANNEL="${BRUNCH_UPDATER_CHANNEL:-$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_TRACK" "stable-channel")}"
CROS_CHANNEL=$(printf '%s' "${CROS_CHANNEL%-channel}" | tr -cd 'A-Za-z0-9_-')
[ -n "$CROS_CHANNEL" ] || CROS_CHANNEL="stable"

parse_brunch_info() {
    BRUNCH_RAW="${1:-}" awk '
    function is_leap(y) {
        return ((y % 4 == 0 && y % 100 != 0) || (y % 400 == 0))
    }
    function valid_date(d,    y, m, day, mdays) {
        if (length(d) != 8 || d !~ /^20[0-9][0-9][0-9][0-9][0-9][0-9]$/) return 0
        y = substr(d, 1, 4) + 0
        m = substr(d, 5, 2) + 0
        day = substr(d, 7, 2) + 0
        if (m < 1 || m > 12 || day < 1) return 0
        if (m == 2) mdays = is_leap(y) ? 29 : 28
        else if (m == 4 || m == 6 || m == 9 || m == 11) mdays = 30
        else mdays = 31
        return (day <= mdays)
    }
    BEGIN {
        raw = ENVIRON["BRUNCH_RAW"]
        milestone = "0"
        s = raw
        while (match(s, /r[0-9][0-9][0-9]?/)) {
            pre = (RSTART > 1) ? substr(s, RSTART - 1, 1) : ""
            post = (RSTART + RLENGTH <= length(s)) ? substr(s, RSTART + RLENGTH, 1) : ""
            if (pre !~ /[a-zA-Z0-9]/ && post !~ /[0-9]/) {
                milestone = substr(s, RSTART + 1, RLENGTH - 1)
                break
            }
            s = substr(s, RSTART + 1)
        }
        best_date = "0"
        s = raw
        while (match(s, /20[0-9][0-9][0-9][0-9][0-9][0-9]/)) {
            cand = substr(s, RSTART, 8)
            if (valid_date(cand)) {
                best_date = cand
            }
            s = substr(s, RSTART + 1)
        }
        printf "%s|%s\n", milestone, best_date
    }'
}

is_newer_version() {
    VER_A="$1" VER_B="$2" awk 'BEGIN {
        a = ENVIRON["VER_A"]; b = ENVIRON["VER_B"]
        if (a == b) exit 1
        na = split(a, pa, ".")
        nb = split(b, pb, ".")
        m = (na > nb) ? na : nb
        for (i = 1; i <= m; i++) {
            va = (i <= na && pa[i] ~ /^[0-9]+$/) ? pa[i] + 0 : 0
            vb = (i <= nb && pb[i] ~ /^[0-9]+$/) ? pb[i] + 0 : 0
            if (va > vb) exit 0
            if (va < vb) exit 1
        }
        exit 1
    }'
}

sanitize_state_val() {
    printf '%s' "$1" | tr -cd 'A-Za-z0-9._+-'
}

load_state_file() {
    sf="$1"
    [ -f "$sf" ] && [ ! -L "$sf" ] || return 0
    while IFS= read -r line; do
        case "$line" in
            ''|\#*) continue ;;
            *=*)
                k="${line%%=*}"
                v="${line#*=}"
                v=$(printf '%s' "$v" | tr -d '"'\''\r\n' | tr -cd 'A-Za-z0-9._+-')
                case "$k" in
                    RECORDED_CROS_MILESTONE) RECORDED_CROS_MILESTONE="$v" ;;
                    RECORDED_CROS_PLATFORM_VERSION) RECORDED_CROS_PLATFORM_VERSION="$v" ;;
                    RECORDED_BRUNCH_RELEASE) RECORDED_BRUNCH_RELEASE="$v" ;;
                    RECORDED_BRUNCH_MILESTONE) RECORDED_BRUNCH_MILESTONE="$v" ;;
                    RECORDED_BRUNCH_DATE) RECORDED_BRUNCH_DATE="$v" ;;
                esac
                ;;
        esac
    done < "$sf"
    return 0
}

parse_github_release_json() {
    awk '
    { buf = buf $0 "\n" }
    function skip_ws() {
        while (pos <= len && substr(buf, pos, 1) ~ /[ \t\r\n]/) pos++
    }
    function read_str(    out, ch, esc) {
        if (substr(buf, pos, 1) != "\"") return ""
        pos++
        out = ""
        while (pos <= len) {
            ch = substr(buf, pos, 1)
            pos++
            if (ch == "\"") break
            if (ch == "\\") {
                esc = substr(buf, pos, 1)
                pos++
                if (esc == "n") out = out "\n"
                else if (esc == "r") out = out "\r"
                else if (esc == "t") out = out "\t"
                else out = out esc
            } else {
                out = out ch
            }
        }
        return out
    }
    function read_num(    s) {
        s = ""
        while (pos <= len && substr(buf, pos, 1) ~ /[0-9.-]/) {
            s = s substr(buf, pos, 1)
            pos++
        }
        return s
    }
    function skip_val(    ch, d) {
        skip_ws()
        ch = substr(buf, pos, 1)
        if (ch == "\"") {
            read_str()
            return
        }
        if (ch == "{" || ch == "[") {
            d = 0
            while (pos <= len) {
                ch = substr(buf, pos, 1)
                if (ch == "\"") { read_str(); continue }
                if (ch == "{" || ch == "[") d++
                else if (ch == "}" || ch == "]") {
                    d--
                    pos++
                    if (d <= 0) break
                    continue
                }
                pos++
            }
            return
        }
        while (pos <= len && substr(buf, pos, 1) !~ /[,\]\} \t\r\n]/) pos++
    }
    function parse_asset_obj(    k, a_name, a_url, a_size, a_dig, ch, score) {
        pos++
        a_name = ""; a_url = ""; a_size = "0"; a_dig = ""
        while (pos <= len) {
            skip_ws()
            ch = substr(buf, pos, 1)
            if (ch == "}") { pos++; break }
            if (ch == ",") { pos++; continue }
            if (ch != "\"") { pos++; continue }
            k = read_str()
            skip_ws()
            if (substr(buf, pos, 1) == ":") pos++
            skip_ws()
            if (k == "name" && substr(buf, pos, 1) == "\"") a_name = read_str()
            else if (k == "browser_download_url" && substr(buf, pos, 1) == "\"") a_url = read_str()
            else if (k == "digest" && substr(buf, pos, 1) == "\"") a_dig = read_str()
            else if (k == "size") a_size = read_num()
            else skip_val()
        }
        if (a_name ~ /\.tar\.gz$/) {
            score = (tolower(a_name) ~ /^brunch/) ? 2 : 1
            if (score > best_score) {
                best_score = score
                best_name = a_name
                best_url = a_url
                best_size = (a_size ~ /^[0-9]+$/) ? a_size : "0"
                best_dig = a_dig
            }
        }
    }
    END {
        len = length(buf)
        pos = 1
        tag = ""; rel_name = ""; body = ""
        best_score = 0; best_name = ""; best_url = ""; best_size = "0"; best_dig = ""
        skip_ws()
        if (substr(buf, pos, 1) != "{") exit 1
        pos++
        while (pos <= len) {
            skip_ws()
            c = substr(buf, pos, 1)
            if (c == "}") break
            if (c == ",") { pos++; continue }
            if (c != "\"") { pos++; continue }
            key = read_str()
            skip_ws()
            if (substr(buf, pos, 1) == ":") pos++
            skip_ws()
            if (key == "tag_name" && substr(buf, pos, 1) == "\"") tag = read_str()
            else if (key == "name" && substr(buf, pos, 1) == "\"") rel_name = read_str()
            else if (key == "body" && substr(buf, pos, 1) == "\"") body = read_str()
            else if (key == "assets" && substr(buf, pos, 1) == "[") {
                pos++
                while (pos <= len) {
                    skip_ws()
                    ac = substr(buf, pos, 1)
                    if (ac == "]") { pos++; break }
                    if (ac == ",") { pos++; continue }
                    if (ac == "{") parse_asset_obj()
                    else skip_val()
                }
            } else {
                skip_val()
            }
        }
        if (tag == "" || best_url == "") exit 1
        body_sha = ""
        b_scan = body
        while (match(b_scan, /release_sha256sum=[0-9a-fA-F]+/)) {
            if (RLENGTH == 82) {
                cand_sha = tolower(substr(b_scan, RSTART + 18, 64))
                if (cand_sha ~ /^[0-9a-f]+$/) {
                    body_sha = cand_sha
                }
            }
            b_scan = substr(b_scan, RSTART + 1)
        }
        asset_sha = ""
        if (index(best_dig, "sha256:") == 1) {
            asset_sha = tolower(substr(best_dig, 8))
        }
        if (body_sha != "" && asset_sha != "" && body_sha != asset_sha) {
            print "ERR_DIGEST_MISMATCH"
            exit 2
        }
        final_sha = (body_sha != "") ? body_sha : asset_sha
        if (length(final_sha) != 64 || final_sha !~ /^[0-9a-f]+$/) {
            print "ERR_NO_VALID_SHA256"
            exit 3
        }
        if (best_url ~ /[|\r\n[:space:]]/ || best_size !~ /^[0-9]+$/) {
            print "ERR_INVALID_METADATA"
            exit 4
        }
        gsub(/[|\r\n]/, " ", tag)
        gsub(/[|\r\n]/, " ", rel_name)
        gsub(/[|\r\n]/, " ", best_name)
        printf "%s|%s|%s|%s|%s %s %s\n", tag, best_url, best_size, final_sha, tag, rel_name, best_name
    }'
}

parse_recovery_sources() {
    rec_json="$1"
    cros_html="$2"
    board="$3"
    channel="$4"
    target_ms="$5"
    dash_json="${6:-}"

    res=$(REC_PLATFORM="${7:-}" REC_BOARD="$board" REC_CHAN="$channel" REC_MS="$target_ms" awk '
    # Parse one recovery object at a time. Large repeated concatenations
    # otherwise cost tens of seconds on the ChromeOS awk implementation.
    BEGIN {
        board = ENVIRON["REC_BOARD"]
        chan = ENVIRON["REC_CHAN"]
        ms = ENVIRON["REC_MS"]
    }
    {
        line = $0
        while (match(line, /"([^"\\]|\\.)*"|[{}]/)) {
            token = substr(line, RSTART, RLENGTH)
            n = RSTART + RLENGTH - 1
            if (depth) buf = buf substr(line, 1, n)
            if (token == "{") {
                if (depth++ == 0) buf = "{"
            } else if (token == "}" && depth && --depth == 0) {
                if (index(buf, "_" board "_recovery_")) {
                    len = length(buf)
                    pos = 1
                    parse_obj()
                }
                buf = ""
            }
            line = substr(line, n+1)
        }
        if (depth) buf = buf line "\n"
    }
    function skip_ws() {
        while (pos <= len && substr(buf, pos, 1) ~ /[ \t\r\n]/) pos++
    }
    function read_str(    out, ch, esc) {
        if (substr(buf, pos, 1) != "\"") return ""
        pos++
        out = ""
        while (pos <= len) {
            ch = substr(buf, pos, 1)
            pos++
            if (ch == "\"") break
            if (ch == "\\") {
                esc = substr(buf, pos, 1)
                pos++
                out = out esc
            } else {
                out = out ch
            }
        }
        return out
    }
    function read_num(    s) {
        s = ""
        while (pos <= len && substr(buf, pos, 1) ~ /[0-9.-]/) {
            s = s substr(buf, pos, 1)
            pos++
        }
        return s
    }
    function skip_val(    ch, d) {
        skip_ws()
        ch = substr(buf, pos, 1)
        if (ch == "\"") { read_str(); return }
        if (ch == "{" || ch == "[") {
            d = 0
            while (pos <= len) {
                ch = substr(buf, pos, 1)
                if (ch == "\"") { read_str(); continue }
                if (ch == "{" || ch == "[") d++
                else if (ch == "}" || ch == "]") {
                    d--; pos++
                    if (d <= 0) break
                    continue
                }
                pos++
            }
            return
        }
        while (pos <= len && substr(buf, pos, 1) !~ /[,\]\} \t\r\n]/) pos++
    }
    function ver_gt(a, b,    pa, pb, na, nb, m, i, va, vb) {
        na = split(a, pa, ".")
        nb = split(b, pb, ".")
        m = (na > nb) ? na : nb
        for (i = 1; i <= m; i++) {
            va = (i <= na && pa[i] ~ /^[0-9]+$/) ? pa[i] + 0 : 0
            vb = (i <= nb && pb[i] ~ /^[0-9]+$/) ? pb[i] + 0 : 0
            if (va > vb) return 1
            if (va < vb) return 0
        }
        return 0
    }
    function parse_obj(    k, u, cv, pv, chn, chn_norm, chn_want, sha, fsz, zfsz, c, chosen_sz) {
        pos++
        u = ""; cv = ""; pv = ""; chn = ""; sha = ""; fsz = "0"; zfsz = "0"
        while (pos <= len) {
            skip_ws()
            c = substr(buf, pos, 1)
            if (c == "}") { pos++; break }
            if (c == ",") { pos++; continue }
            if (c != "\"") { pos++; continue }
            k = read_str()
            skip_ws()
            if (substr(buf, pos, 1) == ":") pos++
            skip_ws()
            if (k == "url" && substr(buf, pos, 1) == "\"") u = read_str()
            else if (k == "chrome_version" && substr(buf, pos, 1) == "\"") cv = read_str()
            else if (k == "version" && substr(buf, pos, 1) == "\"") pv = read_str()
            else if (k == "channel" && substr(buf, pos, 1) == "\"") chn = read_str()
            else if (k == "sha1" && substr(buf, pos, 1) == "\"") sha = read_str()
            else if (k == "zipfilesize") {
                if (substr(buf, pos, 1) == "\"") zfsz = read_str()
                else zfsz = read_num()
            } else if (k == "filesize" || k == "file_size") {
                if (substr(buf, pos, 1) == "\"") fsz = read_str()
                else fsz = read_num()
            } else skip_val()
        }
        chn_want = tolower(chan); sub(/-channel$/, "", chn_want)
        chn_norm = tolower(chn); sub(/-channel$/, "", chn_norm)
        if (index(u, "_" board "_recovery_") > 0 &&
            (cv == ms || index(cv, ms ".") == 1) &&
            (chn_norm == chn_want || index(tolower(u), "_recovery_" chn_want "-channel_") > 0) &&
            pv != "" && (ENVIRON["REC_PLATFORM"] == "" || pv == ENVIRON["REC_PLATFORM"]) &&
            u !~ /[|\r\n[:space:]]/ &&
            pv ~ /^[0-9.]+$/ &&
            sha !~ /[|\r\n[:space:]]/) {
            if (best_pv == "" || ver_gt(pv, best_pv)) {
                best_pv = pv; best_url = u; best_sha = sha
                if (zfsz ~ /^[0-9]+$/ && zfsz + 0 > 0) chosen_sz = zfsz
                else if (fsz ~ /^[0-9]+$/ && fsz + 0 > 0) chosen_sz = fsz
                else chosen_sz = "0"
                best_fsz = chosen_sz
                best_raw_size = fsz
            }
        }
    }
    END {
        if (best_url != "" && best_url !~ /[|\r\n[:space:]]/ && best_pv ~ /^[0-9.]+$/ && best_sha !~ /[|\r\n[:space:]]/ && best_fsz ~ /^[0-9]+$/) {
            printf "recovery2.json|%s|%s|%s|%s", best_url, best_pv, best_sha, best_fsz
            if (ENVIRON["REC_PLATFORM"] != "") printf "|%s", best_raw_size
            printf "\n"
            exit 0
        }
        exit 1
    }' "$rec_json" 2>/dev/null || true)

    if [ -n "$res" ]; then
        printf '%s\n' "$res"
        return 0
    fi

    if [ -s "$cros_html" ]; then
        res=$(REC_BOARD="$board" REC_CHAN="$channel" REC_MS="$target_ms" awk '
        { buf = buf $0 " " }
        function ver_gt(a, b,    pa, pb, na, nb, m, i, va, vb) {
            na = split(a, pa, ".")
            nb = split(b, pb, ".")
            m = (na > nb) ? na : nb
            for (i = 1; i <= m; i++) {
                va = (i <= na && pa[i] ~ /^[0-9]+$/) ? pa[i] + 0 : 0
                vb = (i <= nb && pb[i] ~ /^[0-9]+$/) ? pb[i] + 0 : 0
                if (va > vb) return 1
                if (va < vb) return 0
            }
            return 0
        }
        function has_word(txt, w,    s, pre, post) {
            s = txt
            while (match(s, w)) {
                pre = (RSTART > 1) ? substr(s, RSTART - 1, 1) : ""
                post = (RSTART + RLENGTH <= length(s)) ? substr(s, RSTART + RLENGTH, 1) : ""
                if (pre !~ /[0-9A-Za-z_]/ && post !~ /[0-9A-Za-z_]/) return 1
                s = substr(s, RSTART + 1)
            }
            return 0
        }
        END {
            board = ENVIRON["REC_BOARD"]
            chan = ENVIRON["REC_CHAN"]
            ms = ENVIRON["REC_MS"]
            chn_want = tolower(chan); sub(/-channel$/, "", chn_want)
            url_re = "^https://dl\\.google\\.com/dl/edgedl/chromeos/recovery/chromeos_[0-9.]+_" board "_recovery_" chn_want "-channel_[^[:space:]\"\047<>]+\\.bin\\.zip$"
            best_pv = ""; best_url = ""
            s = buf
            while (match(s, /<[Aa][[:space:]][^>]*>/)) {
                tag = substr(s, RSTART, RLENGTH)
                rest = substr(s, RSTART + RLENGTH)
                end_pos = match(rest, /<\/[Aa]>/)
                if (end_pos == 0) break
                inner = substr(rest, 1, RSTART - 1)
                s = substr(rest, RSTART + RLENGTH)
                href = ""
                if (match(tag, /[Hh][Rr][Ee][Ff]="[^"]*"/)) {
                    href = substr(tag, RSTART + 6, RLENGTH - 7)
                } else if (match(tag, /[Hh][Rr][Ee][Ff]=\047[^\047]*\047/)) {
                    href = substr(tag, RSTART + 6, RLENGTH - 7)
                }
                if (href !~ url_re || href ~ /[|\r\n[:space:]]/) continue
                gsub(/<[^>]*>/, " ", inner)
                if (!has_word(inner, ms)) continue
                tmp = href
                sub(/^.*\/chromeos_/, "", tmp)
                sub("_" board "_recovery_.*$", "", tmp)
                if (tmp ~ /^[0-9.]+$/ && (best_pv == "" || ver_gt(tmp, best_pv))) {
                    best_pv = tmp; best_url = href
                }
            }
            if (best_url != "" && best_url !~ /[|\r\n[:space:]]/ && best_pv ~ /^[0-9.]+$/) {
                printf "cros.tech|%s|%s||0\n", best_url, best_pv
                exit 0
            }
            exit 1
        }' "$cros_html" 2>/dev/null || true)
        if [ -n "$res" ]; then
            printf '%s\n' "$res"
            return 0
        fi
    fi

    if [ -n "$dash_json" ] && [ -s "$dash_json" ]; then
        REC_BOARD="$board" REC_CHAN="$channel" REC_MS="$target_ms" awk '
        { buf = buf $0 }
        END {
            board = ENVIRON["REC_BOARD"]
            chan = ENVIRON["REC_CHAN"]
            ms = ENVIRON["REC_MS"]
            chn_want = tolower(chan); sub(/-channel$/, "", chn_want)
            pat = "\"" board "\":"
            bpos = index(buf, pat)
            if (bpos == 0) exit 1
            sub_buf = substr(buf, bpos)
            pr = index(sub_buf, "\"pushRecoveries\":")
            if (pr == 0) exit 1
            pr_buf = substr(sub_buf, pr)
            ob = index(pr_buf, "{")
            cb = index(pr_buf, "}")
            if (ob == 0 || cb <= ob) exit 1
            block = substr(pr_buf, ob, cb - ob + 1)
            url_pat = "\"" ms "\":[[:space:]]*\"https://dl\\.google\\.com/dl/edgedl/chromeos/recovery/chromeos_[0-9.]+_" board "_recovery_[^\"]+\\.bin\\.zip\""
            if (!match(block, url_pat)) exit 1
            ent = substr(block, RSTART, RLENGTH)
            sub(/^[^\"]*\"[^\"]*\":[[:space:]]*\"/, "", ent)
            sub(/\"$/, "", ent)
            if (ent ~ /[|\r\n[:space:]]/) exit 1
            if (index(tolower(ent), "_recovery_" chn_want "-channel_") == 0) exit 1
            pv = ent; sub(/^.*\/chromeos_/, "", pv); sub("_" board "_recovery_.*$", "", pv)
            if (pv ~ /^[0-9.]+$/) {
                printf "chromiumdash|%s|%s||0\n", ent, pv
                exit 0
            }
            exit 1
        }' "$dash_json" 2>/dev/null
        return $?
    fi
    return 1
}

extract_recovery_bin() {
    zip_path="$1"
    out_dir="$2"
    [ -f "$zip_path" ] && [ ! -L "$zip_path" ] || return 1
    [ -d "$out_dir" ] && [ ! -L "$out_dir" ] || return 1
    bin_list=$(bsdtar -tf "$zip_path" 2>/dev/null || return 1)
    bin_count=0
    target_member=""
    set -f
    old_ifs=$IFS
    IFS='
'
    for entry in $bin_list; do
        case "$entry" in
            -*|*/*|*..*) continue ;;
            *.bin)
                bin_count=$((bin_count + 1))
                target_member="$entry"
                ;;
        esac
    done
    IFS=$old_ifs
    set +f
    if [ "$bin_count" -ne 1 ] || [ -z "$target_member" ]; then
        printf 'ERROR: Expected exactly 1 top-level .bin in ZIP, found %s\n' "$bin_count" >&2
        return 1
    fi
    out_bin="${out_dir}/${target_member}"
    if [ -L "$out_bin" ]; then
        printf 'ERROR: Refusing symlink output path %s\n' "$out_bin" >&2
        return 1
    fi
    if ! bsdtar -xOf "$zip_path" -- "$target_member" > "$out_bin"; then
        rm -f -- "$out_bin"
        printf 'ERROR: ZIP CRC/extraction failed for %s\n' "$target_member" >&2
        return 1
    fi
    if [ ! -f "$out_bin" ] || [ -L "$out_bin" ] || [ ! -s "$out_bin" ]; then
        rm -f -- "$out_bin"
        printf 'ERROR: Extracted .bin is invalid or empty: %s\n' "$out_bin" >&2
        return 1
    fi
    printf '%s\n' "$out_bin"
}

validate_download_url() {
    kind="$1"
    url="$2"
    _SQ="'"; _DQ='"'
    case "$url" in
        -*|*..*|*\\*|*[[:space:][:cntrl:]\<\>\|]*|*"$_SQ"*|*"$_DQ"*) return 1 ;;
    esac
    case "$kind" in
        brunch)
            case "$url" in
                "https://github.com/${GITHUB_REPO}/releases/download/"*) return 0 ;;
            esac ;;
        recovery)
            case "$url" in
                "https://dl.google.com/dl/edgedl/chromeos/recovery/"*) return 0 ;;
            esac ;;
    esac
    return 1
}

DL_TMP_FILE=""
download_with_progress() {
    dl_url="$1"
    dl_dst="$2"
    dl_label="${3:-file}"

    case "$dl_url" in
        https://*) ;;
        *)
            printf 'ERROR: Refusing non-HTTPS download URL for %s.\n' "$dl_label"
            return 1
            ;;
    esac
    case "$dl_url" in
        -*|*[[:space:]]*)
            printf 'ERROR: Invalid download URL for %s.\n' "$dl_label"
            return 1
            ;;
    esac

    if [ -L "$dl_dst" ]; then
        printf 'ERROR: Refusing symlink download destination: %s\n' "$dl_dst"
        return 1
    fi

    dl_tmp_dir=$(dirname -- "$dl_dst")
    if [ ! -d "$dl_tmp_dir" ] || [ -L "$dl_tmp_dir" ]; then
        printf 'ERROR: Invalid download directory: %s\n' "$dl_tmp_dir"
        return 1
    fi

    DL_TMP_FILE=$(mktemp "${dl_tmp_dir}/.dl.XXXXXX")
    chmod 0600 "$DL_TMP_FILE"

    run_curl_transfer() {
        extra_flag="${1:-}"
        if [ -n "${TTY_FD:-}" ]; then
            curl ${CURL_IP_OPT:+"$CURL_IP_OPT"} --proto '=https' --tlsv1.2 ${extra_flag:+"$extra_flag"} \
                --connect-timeout 15 --speed-limit 10240 --speed-time 60 \
                -fL --retry 3 --retry-delay 2 --progress-bar \
                -o "$DL_TMP_FILE" \
                -w '%{http_code}|%{size_download}|%{time_total}|%{speed_download}|%{errormsg}' \
                -- "$dl_url" 2>&3
        elif [ -t 2 ]; then
            curl ${CURL_IP_OPT:+"$CURL_IP_OPT"} --proto '=https' --tlsv1.2 ${extra_flag:+"$extra_flag"} \
                --connect-timeout 15 --speed-limit 10240 --speed-time 60 \
                -fL --retry 3 --retry-delay 2 --progress-bar \
                -o "$DL_TMP_FILE" \
                -w '%{http_code}|%{size_download}|%{time_total}|%{speed_download}|%{errormsg}' \
                -- "$dl_url"
        else
            curl ${CURL_IP_OPT:+"$CURL_IP_OPT"} --proto '=https' --tlsv1.2 ${extra_flag:+"$extra_flag"} \
                --connect-timeout 15 --speed-limit 10240 --speed-time 60 \
                -fLsS --retry 3 --retry-delay 2 \
                -o "$DL_TMP_FILE" \
                -w '%{http_code}|%{size_download}|%{time_total}|%{speed_download}|%{errormsg}' \
                -- "$dl_url"
        fi
    }

    dl_rc=0
    dl_meta=""
    dl_meta=$(run_curl_transfer "") || dl_rc=$?
    case "$dl_rc" in
        18|56|92)
            printf 'Notice: %s hit curl exit %s; retrying over HTTP/1.1...\n' "$dl_label" "$dl_rc"
            : > "$DL_TMP_FILE"
            dl_rc=0
            dl_meta=$(run_curl_transfer "--http1.1") || dl_rc=$?
            ;;
    esac
    dl_http=""
    dl_bytes="0"
    dl_time="0"
    dl_speed="0"
    dl_err=""
    if [ -n "$dl_meta" ]; then
        IFS='|' read -r dl_http dl_bytes dl_time dl_speed dl_err <<EOF || true
$dl_meta
EOF
    fi

    if [ "$dl_rc" -ne 0 ]; then
        rm -f -- "$DL_TMP_FILE"
        DL_TMP_FILE=""
        printf 'ERROR: Failed to download %s (curl exit %s, HTTP %s): %s\n' \
            "$dl_label" "$dl_rc" "${dl_http:-000}" "${dl_err:-transfer failed}"
        return "$dl_rc"
    fi

    if [ ! -s "$DL_TMP_FILE" ]; then
        rm -f -- "$DL_TMP_FILE"
        DL_TMP_FILE=""
        printf 'ERROR: Downloaded %s is empty.\n' "$dl_label"
        return 1
    fi

    if ! mv -f -- "$DL_TMP_FILE" "$dl_dst"; then
        rm -f -- "$DL_TMP_FILE"
        DL_TMP_FILE=""
        printf 'ERROR: Failed to finalize downloaded %s.\n' "$dl_label"
        return 1
    fi
    DL_TMP_FILE=""

    dl_summary=$(LC_ALL=C awk -v b="${dl_bytes:-0}" -v t="${dl_time:-0}" -v sp="${dl_speed:-0}" 'BEGIN {
        if (b !~ /^[0-9.]+$/) b = 0
        if (t !~ /^[0-9.]+$/) t = 0
        if (sp !~ /^[0-9.]+$/) sp = 0
        if (b >= 1048576) sz = sprintf("%.2f MB", b / 1048576)
        else if (b >= 1024) sz = sprintf("%.1f KB", b / 1024)
        else sz = sprintf("%d B", b)
        if (sp >= 1048576) rt = sprintf("%.2f MB/s", sp / 1048576)
        else if (sp >= 1024) rt = sprintf("%.1f KB/s", sp / 1024)
        else rt = sprintf("%d B/s", sp)
        printf "%s in %.1fs (%s)", sz, t, rt
    }')
    printf 'Downloaded %s: %s\n' "$dl_label" "$dl_summary"
    return 0
}

UPDATER_EOF
    cat "$rex_helper" >> "$TMP_FILE" || return 1
    cat << 'UPDATER_EOF' >> "$TMP_FILE" || return 1
tree_unmounted() {
    BRUNCH_CLEAN_DIR="$1" awk '
        {
            path=$5
            gsub(/\\040/, " ", path)
            gsub(/\\011/, "\t", path)
            gsub(/\\012/, "\n", path)
            gsub(/\\134/, "\\\\", path)
            dir=ENVIRON["BRUNCH_CLEAN_DIR"]
            if (path==dir || index(path,dir "/")==1) mounted=1
        }
        END { exit mounted ? 1 : 0 }
    ' /proc/self/mountinfo
}

remove_rex_workspace() (
    dir=$1
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ "$(stat -c %u:%a "$dir")" = 0:700 ] || return 1
    if mountpoint -q "$dir/root"; then
        source=$(findmnt -nro SOURCE --mountpoint "$dir/root") || return 1
        case "$source" in /dev/loop[0-9]*) ;; *) return 1 ;; esac
        backing=$(losetup --list --raw --noheadings --output BACK-FILE -- "$source") || return 1
        case "$backing" in "$dir"/*.bin) ;; *) return 1 ;; esac
        umount "$dir/root" || return 1
    fi
    tree_unmounted "$dir" || return 1
    rm -rf -- "$dir"
)

rex_recovery_record() (
    catalog=$1
    version=$2
    milestone=$3
    # Restrict the existing catalog parser to the selected platform version.
    record=$(parse_recovery_sources "$catalog" /dev/null rex "$CROS_CHANNEL" "$milestone" '' "$version") || {
        # Google rolls the catalog forward while retaining older recoveries.
        # Pin the verified stable R158 archive for this exact platform only.
        if [ "$version:$milestone:$CROS_CHANNEL" = 16868.37.0:158:stable ]; then
            printf '%s|%s|%s|%s\n' \
                'https://dl.google.com/dl/edgedl/chromeos/recovery/chromeos_16868.37.0_rex_recovery_stable-channel_RexMPKeys-v8.bin.zip' \
                ce552b11563c2329cd4118a252d0984a01e30d5e53a262b168673f8d41d63571 2360258782 4621054464
            exit 0
        fi
        echo "Google has no matching rex $version recovery for $CROS_CHANNEL" >&2; exit 1;
    }
    IFS='|' read -r source url platform digest zip_size image_size <<REX_RECORD
$record
REX_RECORD
    [ "$source" = recovery2.json ] && [ "$platform" = "$version" ] || {
        echo "No matching rex recovery for $version" >&2; exit 1;
    }
    validate_download_url recovery "$url" || exit 1
    case "$url" in https://dl.google.com/dl/edgedl/chromeos/recovery/chromeos_${version}_rex_recovery_*.bin.zip) ;; *) exit 1 ;; esac
    printf '%s\n' "$digest" | grep -Eq '^[0-9a-fA-F]{40}$' || exit 1
    case "$zip_size:$image_size" in *[!0-9:]*|:*|*:) exit 1 ;; esac
    [ "$zip_size" -gt 0 ] && [ "$image_size" -gt 0 ] || exit 1
    printf '%s|%s|%s|%s\n' "$url" "$digest" "$zip_size" "$image_size"
)

# Use the same verified recovery mount as the NPU importer. Never run
# donor programs. Keep the donor version separate from the active root.
camera_bundle_ok() (
    base=$1
    [ -d "$base" ] && [ ! -L "$base" ] &&
        grep -Fqx "DONOR_PLATFORM=$2" "$base/donor_meta.env" &&
        grep -Eq '^DONOR_BOARD=rex(-signed-.*)?$' "$base/donor_meta.env" || exit 1
    for f in camera/usr/bin/cros_camera_service camera/usr/lib64/libcros_camera.so \
        camera/usr/share/cros-camera/g3_libs.squash dlc_entries/ml-core-dlc.entry; do
        [ -s "$base/$f" ] && [ -f "$base/$f" ] && [ ! -L "$base/$f" ] || exit 1
    done
)

camera_cached() {
    camera_bundle_ok "$2/packages/rex-camera-$1" "$1" ||
        camera_bundle_ok "$2/packages/cbplus-donor" "$1"
}

stage_rex_camera() (
    src=$1
    out=$2
    version=$3
    milestone=$4
    rex_valid_version "$version" || exit 1
    case "$milestone" in ''|*[!0-9]*) exit 1 ;; esac
    mkdir -m 0700 "$out" || exit 1
    mkdir -p "$out/dlc_entries" "$out/camera" || exit 1
    printf 'DONOR_BOARD=rex\nDONOR_MILESTONE=%s\nDONOR_PLATFORM=%s\n' "$milestone" "$version" > "$out/donor_meta.env" || exit 1
    cd "$src" || exit 1
    for f in usr/bin/cros_camera_service usr/lib64/libcros_camera*.so \
        usr/lib64/libcros_ml_core*.so* usr/share/cros-camera/g3_libs.squash \
        usr/share/cros-camera/ml_models/* etc/camera/effects_config.json; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        case "$f" in
            usr/lib64/libcros_camera.so|usr/lib64/libcros_camera_device_config.so|usr/lib64/libcros_camera_android_deps.so|usr/lib64/libcros_camera_effects*.so) ;;
            usr/lib64/libcros_camera*) continue ;;
        esac
        mkdir -p "$out/camera/${f%/*}" && cp -p "$f" "$out/camera/$f" || exit 1
    done
    LC_ALL=C grep -aqF 'Service built with effects' "$out/camera/usr/lib64/libcros_camera.so" || exit 1
    dlc_metadata_util --metadata_dir="$src/opt/google/dlc" --list > "$out/list" || exit 1
    tr ',"[]' '\n' < "$out/list" | awk '/^(ml-core-dlc|timeofday-dlc|translate-|ml-dlc-)/' |
    while IFS= read -r id; do
        case "$id" in *[!A-Za-z0-9._-]*) continue ;; esac
        dlc_metadata_util --metadata_dir="$src/opt/google/dlc" --get --id="$id" > "$out/entry" || exit 1
        if grep -Eq '"scaled"[[:space:]]*:[[:space:]]*true' "$out/entry"; then
            mv "$out/entry" "$out/dlc_entries/$id.entry" || exit 1
        fi
    done || exit 1
    rm -f -- "$out/list" "$out/entry"
    camera_bundle_ok "$out" "$version"
)

publish_camera() (
    version=$1
    src=$2
    packages=$3/packages
    [ -d "$packages" ] && [ ! -L "$packages" ] && rex_valid_version "$version" || exit 1
    camera_bundle_ok "$src" "$version" || exit 1
    dest="$packages/rex-camera-$version"
    camera_bundle_ok "$dest" "$version" && exit 0
    [ ! -L "$dest" ] && [ ! -e "$dest" ] || exit 1
    stage=$(mktemp -d "$packages/.rex-camera.XXXXXXXX") || exit 1
    trap 'if [ -n "$stage" ]; then rm -rf -- "$stage"; fi' EXIT
    cp -a "$src/." "$stage/" && camera_bundle_ok "$stage" "$version" || exit 1
    mv -T -- "$stage" "$dest" || exit 1
    stage=''
)

download_rex_archive() (
    set -eu
    umask 077
    tmp=$(mktemp -d "$STATE_DIR/.rex.XXXXXXXX")
    cleanup_rex() {
        remove_rex_workspace "$tmp" || {
            echo "Could not clean rex workspace $tmp" >&2
            exit 1
        }
    }
    trap cleanup_rex EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mkdir -m 0700 "$tmp/root" "$tmp/assets"
    version=$1
    milestone=$2
    output=$3
    catalog=${RECOVERY_JSON_FILE:-}
    if [ ! -s "$catalog" ]; then
        catalog="$tmp/recovery.json"
        download_with_progress https://dl.google.com/dl/edgedl/chromeos/recovery/recovery2.json "$catalog" 'Google recovery catalog' || exit 1
    fi
    record=$(rex_recovery_record "$catalog" "$version" "$milestone") || exit 1
    IFS='|' read -r url digest zip_size image_size <<REX_DOWNLOAD
$record
REX_DOWNLOAD
    free_kb=$(df -Pk "$tmp" | awk 'END {print $4}')
    if [ "$free_kb" -lt $(( (zip_size+image_size+1023)/1024+131072 )) ]; then
        echo "Insufficient stateful space for the verified rex ZIP and image" >&2; exit 1
    fi
    download_with_progress "$url" "$tmp/rex.zip" "rex $version" || exit 1
    [ "$(stat -c %s "$tmp/rex.zip")" = "$zip_size" ] || exit 1
    case "${#digest}" in
        40) checker=sha1sum ;;
        64) checker=sha256sum ;;
        *) exit 1 ;;
    esac
    printf '%s  %s\n' "$digest" "$tmp/rex.zip" | "$checker" -c - || exit 1
    image=$(extract_recovery_bin "$tmp/rex.zip" "$tmp") || exit 1
    [ "$(stat -c %s "$image")" = "$image_size" ] || exit 1
    rm -- "$tmp/rex.zip"
    [ "$(cgpt show -i 3 -l "$image")" = ROOT-A ] || exit 1
    start=$(cgpt show -i 3 -b "$image"); sectors=$(cgpt show -i 3 -s "$image")
    [ "$start" -gt 0 ] && [ "$sectors" -gt 0 ] || exit 1
    mount -o "ro,loop,nosuid,nodev,noexec,offset=$((start*512)),sizelimit=$((sectors*512))" "$image" "$tmp/root" || exit 1
    case "$(get_lsb_val "$tmp/root/etc/lsb-release" CHROMEOS_RELEASE_BOARD '')" in rex|rex-signed-*) ;; *) exit 1 ;; esac
    [ "$(get_lsb_val "$tmp/root/etc/lsb-release" CHROMEOS_RELEASE_VERSION '')" = "$version" ] || exit 1
    if [ "${NEED_CAMERA:-0}" = 1 ]; then
        stage_rex_camera "$tmp/root" "$WORK_DIR/rex-camera" "$version" "$milestone" || {
            echo "Could not validate the matching Rex camera and ML metadata" >&2
            exit 1
        }
    fi
    rex_stage_assets "$tmp/root" "$tmp/assets" || exit 1
    tar -czf "$output" -C "$tmp/assets" etc usr || exit 1
)

# Reuse a verified whole-filesystem mount or acquire a private mount.
with_framework() (
    mode=$1
    shift
    dev=$(cgpt find -1 -l ROOT-C "$(rootdev -d)") || exit 1
    [ -b "$dev" ] || exit 1
    existing=$(findmnt -rn -S "$dev" -o TARGET,FSROOT | awk '$2=="/" {print $1; exit}')
    if [ -n "$existing" ]; then
        # Reuse a whole-filesystem mount only after confirming the device at the mount point.
        [ "$(findmnt -nr --mountpoint "$existing" -o MAJ:MIN)" = "$(lsblk -dnro MAJ:MIN "$dev")" ] || exit 1
        if [ "$mode" = rw ]; then
            case ",$(findmnt -nr --mountpoint "$existing" -o OPTIONS)," in *,rw,*) ;; *) exit 1 ;; esac
        fi
        "$@" "$existing"
        exit $?
    fi
    ! mountpoint -q "$MNT_CHECK" || exit 1
    mount -o "$mode,nosuid,nodev,noexec" "$dev" "$MNT_CHECK" || exit 1
    trap 'umount "$MNT_CHECK" || exit 1' EXIT
    trap 'exit 1' INT TERM
    "$@" "$MNT_CHECK"
)

has_cached_rex() { rex_cached_archive "$2/packages" "$1" >/dev/null; }

copy_cached_rex() {
    cached=$(rex_cached_archive "$3/packages" "$1") || return 1
    cp -- "$cached" "$2"
}

prepare_rex_archive() (
    version=$1
    milestone=$2
    output=$3
    rex_valid_version "$version" || exit 1
    assets="$WORK_DIR/rex-assets"
    mkdir -m 0700 "$assets" || exit 1
    if [ "${NEED_CAMERA:-0}" = 0 ] && with_framework ro copy_cached_rex "$version" "$output"; then
        if tar -xzf "$output" -C "$assets" && rex_assets_present "$assets"; then
            echo "Using cached rex libraries for ChromeOS $version."
            exit 0
        fi
        echo "Cached rex archive failed validation; rebuilding it." >&2
        rm -rf -- "$assets" && mkdir -m 0700 "$assets" || exit 1
    fi
    if [ "${NEED_CAMERA:-0}" = 0 ] && [ "$version" = "$SYS_PLATFORM_VER" ] && rex_assets_current / "$version"; then
        tar -czf "$output" -C / -T /etc/ml_core/.brunch-rex-files || exit 1
    else
        download_rex_archive "$version" "$milestone" "$output" || exit 1
    fi
    tar -xzf "$output" -C "$assets" && rex_assets_present "$assets" || exit 1
)

install_running_rex() (
    version=$1
    if rex_assets_current / "$version"; then
        echo "Installed rex $version verified; skipping library installation."
        exit 0
    fi
    options=$(findmnt -nr --mountpoint / -o OPTIONS) || exit 1
    case ",$options," in *,ro,*)
        mount -o remount,rw / || exit 1
        trap 'mount -o remount,ro / || exit 1' EXIT
        trap 'exit 1' INT TERM
        ;;
    esac
    rex_install_assets "$WORK_DIR/rex-assets" / "$version" || exit 1
    echo "Installed and verified rex libraries for running ChromeOS $version."
)

publish_rex_cache() (
    version=$1
    archive=$2
    packages="$3/packages"
    [ -d "$packages" ] && [ ! -L "$packages" ] || exit 1
    old=$(rex_cached_archive "$packages" "$version") || old=''
    for cached in "$packages"/rex-libs-*.tar.gz; do
        [ -f "$cached" ] && [ ! -L "$cached" ] || continue
        name=${cached##*/rex-libs-}
        v=${name%.tar.gz}
        rex_valid_version "$v" || continue
        case "$v" in "$version"|"$SYS_PLATFORM_VER") continue ;; esac
        # Leave a newer staged version intact when repairing the older running root.
        if is_newer_version "$SYS_PLATFORM_VER" "$v"; then rm -f -- "$cached" || exit 1; fi
    done
    if [ -n "$old" ] && [ "$(sha256sum < "$old")" = "$(sha256sum < "$archive")" ]; then exit 0; fi
    tmp=$(mktemp "$packages/.rex-cache.XXXXXXXX") || exit 1
    trap 'rm -f -- "$tmp"' EXIT
    cp -- "$archive" "$tmp" && chmod 0644 "$tmp" &&
        mv -fT -- "$tmp" "$packages/rex-libs-$version.tar.gz"
)

save_rex_integration() (
    source_root=$1
    p="$source_root/patches/96-util-updater.sh"
    h="$source_root/patches/packages/rex-assets.inc"
    if [ ! -e "$h" ] && [ ! -L "$h" ]; then h="$source_root/packages/rex-assets.inc"; fi
    [ -f "$p" ] && [ ! -L "$p" ] && grep -Fqx '# Brunch versioned rex provisioning v1' "$p" &&
        [ -f "$h" ] && [ ! -L "$h" ] &&
        cp -- "$p" "$WORK_DIR/updater-patch" && cp -- "$h" "$WORK_DIR/rex-helper"
)

restore_rex_integration() (
    root=$1
    for dir in "$root/patches" "$root/packages"; do [ -d "$dir" ] && [ ! -L "$dir" ] || exit 1; done
    patch="$root/patches/96-util-updater.sh"
    helper="$root/patches/packages/rex-assets.inc"
    [ ! -L "$root/patches/packages" ] || exit 1
    if [ ! -e "$helper" ] && [ ! -L "$helper" ]; then
        helper="$root/packages/rex-assets.inc"
    fi
    for dest in "$patch" "$helper"; do
        [ ! -L "$dest" ] && { [ ! -e "$dest" ] || [ -f "$dest" ]; } || exit 1
    done
    # Prefer a complete new implementation in the same order the loader uses.
    if grep -Fqx '# Brunch versioned rex provisioning v1' "$patch" 2>/dev/null &&
       grep -Fqx 'rex_cached_archive() (' "$helper" 2>/dev/null; then exit 0; fi

    # Keep backups outside the patch glob and the loader's /rootc/* digest.
    archive=$(mktemp -d "$root/.rex-rollback.XXXXXXXX") || exit 1
    for dest in "$patch" "$helper"; do
        [ -f "$dest" ] || continue
        backup="$archive/${dest##*/}.bak"
        stat -c '%n %u %g %a %x %y' "$dest" >> "$archive/metadata" || exit 1
        cp -a -- "$dest" "$backup" && chmod a-x "$backup" || exit 1
        before=$(sha256sum < "$dest") && saved=$(sha256sum < "$backup") &&
            [ "$before" = "$saved" ] || exit 1
    done
    tmp=''
    trap 'if [ -n "$tmp" ]; then rm -f -- "$tmp"; fi' EXIT
    for dest in "$helper" "$patch"; do
        case "$dest" in "$helper") src="$WORK_DIR/rex-helper"; mode=0644 ;; *) src="$WORK_DIR/updater-patch"; mode=0755 ;; esac
        tmp=$(mktemp "${dest}.tmp.XXXXXXXX") || exit 1
        cp -- "$src" "$tmp" && chmod "$mode" "$tmp" && mv -fT -- "$tmp" "$dest" || exit 1
        tmp=''
    done
)

plan_components() {
    DO_UPDATE_BRUNCH=false
    if [ "$BRUNCH_IS_NEWER" = true ] &&
       { [ "$CROS_IS_NEWER" = true ] || [ "$BRUNCH_MILESTONE" = "$RECORDED_BRUNCH_MILESTONE" ] || [ "$BRUNCH_MILESTONE" = "$SYS_MILESTONE" ]; }; then
        DO_UPDATE_BRUNCH=true
    fi
    DO_UPDATE_CROS=false
    if [ "$CROS_IS_NEWER" = true ] &&
       { [ "$BRUNCH_MILESTONE" = "$RECORDED_BRUNCH_MILESTONE" ] || [ "$DO_UPDATE_BRUNCH" = true ]; }; then
        DO_UPDATE_CROS=true
    fi
    REX_TARGET=$SYS_PLATFORM_VER
    REX_MILESTONE=$SYS_MILESTONE
    if [ "$DO_UPDATE_CROS" = true ]; then
        REX_TARGET=$LATEST_CROS_PLATFORM_VER
        REX_MILESTONE=$BRUNCH_MILESTONE
    elif [ "$DO_UPDATE_BRUNCH" = true ] && is_newer_version "$RECORDED_CROS_PLATFORM_VERSION" "$SYS_PLATFORM_VER"; then
        REX_TARGET=$RECORDED_CROS_PLATFORM_VERSION
        REX_MILESTONE=$RECORDED_CROS_MILESTONE
    fi
}

report_rex_plan() {
    if [ "$CROS_BOARD" != volteer ]; then return 0; fi
    if [ "$REX_TARGET" = "$SYS_PLATFORM_VER" ] && rex_assets_current / "$REX_TARGET"; then
        echo "Rex libraries       : $REX_TARGET verified on running ChromeOS; skip installation."
    elif [ "$REX_TARGET" = "$SYS_PLATFORM_VER" ]; then
        echo "Rex libraries       : install or verify unversioned libraries for ChromeOS $REX_TARGET."
    else
        echo "Rex libraries       : stage $REX_TARGET for the new ChromeOS root on reboot."
    fi
}

if [ "${BRUNCH_UPDATER_LIB_ONLY:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

DRY_RUN=false
REX_ONLY=false
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            printf 'Usage: update [-h|--help] [--rex-lib|--rex-libs] [--check|--dry-run]\n'
            printf 'Hardened Brunch/ChromeOS auto-updater (%s / %s / %s).\n' "$GITHUB_REPO" "$CROS_BOARD" "$CROS_CHANNEL"
            exit 0
            ;;
        --rex-lib|--rex-libs) REX_ONLY=true ;;
        --check|--dry-run)
            DRY_RUN=true
            ;;
        *)
            printf 'ERROR: Unknown option: %s\n' "$1" >&2
            printf 'Usage: update [-h|--help] [--rex-lib|--rex-libs] [--check|--dry-run]\n' >&2
            exit 1
            ;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    printf 'ERROR: This updater must be run as root.\n' >&2
    exit 1
fi

umask 077
trusted_parent_path() (
    path=$1
    case "$path" in /|*/) return 1 ;; /*) ;; *) return 1 ;; esac
    [ "$(realpath -m -- "$path")" = "$path" ] || return 1
    parent=${path%/*}
    while [ -n "$parent" ]; do
        if [ -e "$parent" ]; then
            [ -d "$parent" ] && [ ! -L "$parent" ] || return 1
            [ "$(stat -c %u -- "$parent")" = 0 ] || return 1
            mode=$(stat -c %a -- "$parent") || return 1
            [ "$((0$mode & 022))" -eq 0 ] || return 1
        fi
        parent=${parent%/*}
    done
)
if ! trusted_parent_path "$STATE_DIR" || ! trusted_parent_path "$LOCK_FILE"; then
    echo 'Updater state and lock require canonical paths in root-controlled directories.' >&2
    exit 1
fi
for guard_path in "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK" "$LOCK_FILE" "$LOG_FILE" "$STATE_FILE"; do
    if [ -L "$guard_path" ]; then
        printf 'ERROR: Refusing symlink path: %s\n' "$guard_path" >&2
        exit 1
    fi
done
for req_dir in "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK"; do
    if [ -e "$req_dir" ]; then
        if [ ! -d "$req_dir" ]; then
            printf 'ERROR: Expected directory at %s\n' "$req_dir" >&2
            exit 1
        fi
        st_uid=$(stat -c '%u' -- "$req_dir" 2>/dev/null || printf '')
        if [ "$st_uid" != "0" ]; then
            printf 'ERROR: Untrusted owner (%s) on %s\n' "$st_uid" "$req_dir" >&2
            exit 1
        fi
    fi
done

mkdir -p "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK"
chown 0:0 "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK"
chmod 0700 "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK"
: >> "$LOG_FILE"
chmod 0600 "$LOG_FILE" 2>/dev/null || true

exec 9>> "$LOCK_FILE"
chmod 0600 "$LOCK_FILE" 2>/dev/null || true
if ! flock -n 9; then
    msg="[$(date '+%Y-%m-%d %H:%M:%S')] Updater is already running. Exiting."
    printf '%s\n' "$msg" >> "$LOG_FILE"
    [ -t 1 ] && printf '%s\n' "$msg"
    exit 0
fi

# A hard stop can leave the terminal logger's private FIFO behind.
for stale in "$STATE_DIR"/.fifo.??????; do
    [ -d "$stale" ] && [ ! -L "$stale" ] || continue
    [ "$(stat -c %u:%a "$stale")" = 0:700 ] && tree_unmounted "$stale" || exit 1
    if [ -p "$stale/log.fifo" ] && [ ! -L "$stale/log.fifo" ]; then rm -f -- "$stale/log.fifo"; fi
    rmdir -- "$stale" || exit 1
done

# Recover private rex workspaces from interrupted runs while holding the lock.
for stale in "$STATE_DIR"/.rex.????????; do
    [ -e "$stale" ] || continue
    case "${stale##*/.rex.}" in *[!a-zA-Z0-9]*) continue ;; esac
    remove_rex_workspace "$stale" || { echo "Cannot clean $stale" >&2; exit 1; }
done

TTY_FD=""
TEE_PID=""
FIFO_DIR=""
TMP_STATE=""

cleanup() {
    umount "$MNT_CHECK" 2>/dev/null || true
    if [ -n "${DL_TMP_FILE:-}" ]; then
        rm -f -- "$DL_TMP_FILE" 2>/dev/null || true
        DL_TMP_FILE=""
    fi
    if [ -n "${TMP_STATE:-}" ]; then
        rm -f -- "$TMP_STATE" 2>/dev/null || true
        TMP_STATE=""
    fi
    if [ -n "${TEE_PID:-}" ]; then
        exec >/dev/null 2>&1
        wait "$TEE_PID" 2>/dev/null || true
        TEE_PID=""
    fi
    if [ -n "${FIFO_DIR:-}" ]; then
        rm -rf -- "$FIFO_DIR" 2>/dev/null || true
        FIFO_DIR=""
    fi
    if [ -n "${TTY_FD:-}" ]; then
        exec 3>&- 2>/dev/null || true
        TTY_FD=""
    fi
    if [ -n "${WORK_DIR:-}" ] && [ ! -L "$WORK_DIR" ] && tree_unmounted "$WORK_DIR"; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
        mkdir -p "$WORK_DIR" 2>/dev/null || true
        chmod 0700 "$WORK_DIR" 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

if [ -t 2 ]; then
    exec 3>&2
    TTY_FD=3
elif [ -t 1 ]; then
    exec 3>&1
    TTY_FD=3
fi

if { [ -t 1 ] || [ "$REX_ONLY" = true ]; } && command -v tee >/dev/null 2>&1; then
    FIFO_DIR=$(mktemp -d "${STATE_DIR}/.fifo.XXXXXX")
    chmod 0700 "$FIFO_DIR"
    LOG_FIFO="${FIFO_DIR}/log.fifo"
    mkfifo -m 0600 "$LOG_FIFO"
    if [ -n "$TTY_FD" ]; then
        tee -a "$LOG_FILE" < "$LOG_FIFO" 3>&- 9>&- &
    else
        tee -a "$LOG_FILE" < "$LOG_FIFO" 9>&- &
    fi
    TEE_PID=$!
    exec > "$LOG_FIFO" 2>&1
else
    exec >> "$LOG_FILE" 2>&1
fi

printf '==========================================\n'
printf '[%s] Starting update check (Board: %s, Channel: %s)...\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$CROS_BOARD" "$CROS_CHANNEL"

for cmd in curl bsdtar sed awk tar cgpt rootdev sha1sum sha256sum flock mount umount df od wc dd; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf "ERROR: Required command '%s' is not installed or not in PATH.\n" "$cmd"
        exit 1
    fi
done

# Phase 0 Garbage Collection: remove stale staging/temp leftovers immediately at startup,
# keeping only valid-looking candidate archives (brunch_latest.tar.gz / recovery.bin.zip)
# until their cryptographic hashes are checked in Phase 1.
gc_startup_leftovers() {
    before_kb=$(df -Pk "$STATE_DIR" | awk 'NR == 2 { print $4 }')
    before_kb=$(normalize_int "$before_kb")
    rm -f -- "${STATE_DIR}/.version_state.tmp."* 2>/dev/null || true
    if [ -d "$WORK_DIR" ] && [ ! -L "$WORK_DIR" ]; then
        for entry in "$WORK_DIR"/* "$WORK_DIR"/.*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            ebase=$(basename -- "$entry")
            case "$ebase" in
                .|..) continue ;;
                brunch_latest.tar.gz|recovery.bin.zip)
                    if [ -L "$entry" ] || [ ! -f "$entry" ]; then
                        rm -rf -- "$entry" 2>/dev/null || true
                    fi
                    ;;
                *)
                    rm -rf -- "$entry" 2>/dev/null || true
                    ;;
            esac
        done
    fi
    after_kb=$(df -Pk "$STATE_DIR" | awk 'NR == 2 { print $4 }')
    after_kb=$(normalize_int "$after_kb")
    if [ "$after_kb" -gt "$before_kb" ]; then
        reclaimed_mb=$(( (after_kb - before_kb) / 1024 ))
        if [ "$reclaimed_mb" -gt 0 ]; then
            printf 'Startup GC          : Reclaimed %s MB of stale temporary files.\n' "$reclaimed_mb"
        else
            printf 'Startup GC          : Reclaimed %s KB of stale temporary files.\n' "$((after_kb - before_kb))"
        fi
    fi
}

tree_unmounted "$WORK_DIR" || { echo "Unexpected mount in $WORK_DIR" >&2; exit 1; }
gc_startup_leftovers

CURL_IP_OPT=""
wait_for_dnsproxyd_ready() {
    max_attempts="${BRUNCH_DNS_WAIT_MAX_ATTEMPTS:-30}"
    case "$max_attempts" in
        ''|*[!0-9]*) max_attempts=30 ;;
    esac
    [ "$max_attempts" -ge 1 ] || max_attempts=1
    attempt=1
    last_reason="dnsproxyd not ready"
    while [ "$attempt" -le "$max_attempts" ]; do
        dns_proc_ok=0
        if command -v initctl >/dev/null 2>&1; then
            case "$(initctl status dns-proxy 2>/dev/null || true)" in
                *"start/running"*) dns_proc_ok=1 ;;
            esac
        fi
        if [ "$dns_proc_ok" -eq 0 ] && command -v pgrep >/dev/null 2>&1 && pgrep -x dnsproxyd >/dev/null 2>&1; then
            dns_proc_ok=1
        fi

        resolv_ok=0
        for rf in /run/dns-proxy/resolv.conf /run/shill/resolv.conf; do
            if [ -f "$rf" ] && [ ! -L "$rf" ] && grep -q '^[[:space:]]*nameserver[[:space:]]' "$rf" 2>/dev/null; then
                resolv_ok=1
                break
            fi
        done

        if [ "$dns_proc_ok" -eq 1 ] && [ "$resolv_ok" -eq 1 ]; then
            resolved_ip=""
            probe_rc=0
            resolved_ip=$(curl -4 --proto '=https' --tlsv1.2 --connect-timeout 5 --max-time 8 -fsSI -o /dev/null -w '%{remote_ip}' -- https://api.github.com 2>/dev/null) || probe_rc=$?
            if [ "$probe_rc" -eq 0 ] && [ -n "$resolved_ip" ] && [ "$resolved_ip" != "0.0.0.0" ]; then
                if ! curl --proto '=https' --tlsv1.2 --connect-timeout 3 --max-time 4 -fsSI -o /dev/null -- https://api.github.com >/dev/null 2>&1; then
                    CURL_IP_OPT="-4"
                fi
                printf 'DNS readiness verified via dnsproxyd (api.github.com -> %s, mode=%s)\n' "$resolved_ip" "${CURL_IP_OPT:-dual}"
                return 0
            fi
            probe_rc6=0
            resolved_ip=$(curl -6 --proto '=https' --tlsv1.2 --connect-timeout 5 --max-time 8 -fsSI -o /dev/null -w '%{remote_ip}' -- https://api.github.com 2>/dev/null) || probe_rc6=$?
            if [ "$probe_rc6" -eq 0 ] && [ -n "$resolved_ip" ]; then
                CURL_IP_OPT="-6"
                printf 'DNS readiness verified via dnsproxyd (IPv6: api.github.com -> %s)\n' "$resolved_ip"
                return 0
            fi
            if [ "$probe_rc" -eq 6 ]; then
                last_reason="DNS resolution failed (curl exit 6: could not resolve host)"
            else
                last_reason="HTTPS probe failed (curl exit v4=${probe_rc}/v6=${probe_rc6})"
            fi
        elif [ "$dns_proc_ok" -eq 0 ]; then
            last_reason="dnsproxyd service not running yet"
        else
            last_reason="resolv.conf has no nameserver yet"
        fi

        if [ "$attempt" -eq "$max_attempts" ]; then
            printf 'ERROR: dnsproxyd readiness timed out after %s attempts (%s). Aborting.\n' "$max_attempts" "$last_reason"
            return 1
        fi
        attempt=$((attempt + 1))
        sleep 3
    done
    return 1
}

SYS_MILESTONE=$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_CHROME_MILESTONE" "0")
SYS_PLATFORM_VER=$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_VERSION" "0.0.0")
SYS_BRUNCH_RAW=$(tr -d '\r\n' < /etc/brunch_version 2>/dev/null || printf 'none')

SYS_PARSED=$(parse_brunch_info "$SYS_BRUNCH_RAW")
SYS_BRUNCH_MILESTONE=$(normalize_int "${SYS_PARSED%%|*}")
SYS_BRUNCH_DATE=$(normalize_int "${SYS_PARSED#*|}")
SYS_MILESTONE=$(normalize_int "$SYS_MILESTONE")

# The standalone entry point stages effects as well as the accelerator runtime.
if [ "$REX_ONLY" = true ]; then
    [ "$CROS_BOARD" = volteer ] || { echo 'Standalone rex provisioning requires volteer.' >&2; exit 1; }
    REX_TARGET=$SYS_PLATFORM_VER
    report_rex_plan
    NEED_CAMERA=0
    if ! with_framework ro camera_cached "$REX_TARGET"; then
        NEED_CAMERA=1
        echo "Rex camera and ML metadata required for $REX_TARGET."
    else
        echo "Matching Rex camera and ML metadata already staged."
    fi
    if [ "$DRY_RUN" = true ] || { [ "$NEED_CAMERA" = 0 ] && rex_assets_current / "$REX_TARGET" && with_framework ro has_cached_rex "$REX_TARGET"; }; then exit 0; fi
    prepare_rex_archive "$REX_TARGET" "$SYS_MILESTONE" "$WORK_DIR/rex-libs.tar.gz"
    install_running_rex "$REX_TARGET"
    with_framework rw publish_rex_cache "$REX_TARGET" "$WORK_DIR/rex-libs.tar.gz"
    if [ "$NEED_CAMERA" = 1 ]; then
        with_framework rw publish_camera "$REX_TARGET" "$WORK_DIR/rex-camera"
        echo "Rex effects staged. Reboot to apply the camera stack."
    fi
    exit 0
fi
wait_for_dnsproxyd_ready || exit 1

RECORDED_CROS_MILESTONE=""
RECORDED_CROS_PLATFORM_VERSION=""
RECORDED_BRUNCH_RELEASE=""
RECORDED_BRUNCH_MILESTONE=""
RECORDED_BRUNCH_DATE=""

load_state_file "$STATE_FILE"

if [ -z "${RECORDED_CROS_MILESTONE}" ] || [ "${RECORDED_CROS_MILESTONE}" = "0" ]; then
    RECORDED_CROS_MILESTONE="$SYS_MILESTONE"
fi
if [ -z "${RECORDED_CROS_PLATFORM_VERSION}" ] || [ "${RECORDED_CROS_PLATFORM_VERSION}" = "0.0.0" ]; then
    RECORDED_CROS_PLATFORM_VERSION="$SYS_PLATFORM_VER"
fi
RECORDED_BRUNCH_RELEASE="${RECORDED_BRUNCH_RELEASE:-$SYS_BRUNCH_RAW}"

REC_PARSED=$(parse_brunch_info "$RECORDED_BRUNCH_RELEASE")
PARSED_REC_MS=${REC_PARSED%%|*}
PARSED_REC_DATE=${REC_PARSED#*|}
if [ -z "${RECORDED_BRUNCH_MILESTONE}" ] || [ "${RECORDED_BRUNCH_MILESTONE}" = "0" ]; then
    RECORDED_BRUNCH_MILESTONE="$PARSED_REC_MS"
fi
if [ -z "${RECORDED_BRUNCH_DATE}" ] || [ "${RECORDED_BRUNCH_DATE}" = "0" ]; then
    RECORDED_BRUNCH_DATE="$PARSED_REC_DATE"
fi

RECORDED_CROS_MILESTONE=$(normalize_int "$RECORDED_CROS_MILESTONE")
RECORDED_BRUNCH_MILESTONE=$(normalize_int "$RECORDED_BRUNCH_MILESTONE")
RECORDED_BRUNCH_DATE=$(normalize_int "$RECORDED_BRUNCH_DATE")

STATE_RECONCILED=0
if [ "$SYS_MILESTONE" -gt "$RECORDED_CROS_MILESTONE" ] || \
   { [ "$SYS_MILESTONE" -eq "$RECORDED_CROS_MILESTONE" ] && is_newer_version "$SYS_PLATFORM_VER" "$RECORDED_CROS_PLATFORM_VERSION"; }; then
    RECORDED_CROS_MILESTONE="$SYS_MILESTONE"
    RECORDED_CROS_PLATFORM_VERSION="$SYS_PLATFORM_VER"
    STATE_RECONCILED=1
fi
if [ "$SYS_BRUNCH_MILESTONE" -gt "$RECORDED_BRUNCH_MILESTONE" ] || \
   { [ "$SYS_BRUNCH_MILESTONE" -eq "$RECORDED_BRUNCH_MILESTONE" ] && [ "$SYS_BRUNCH_DATE" -gt "$RECORDED_BRUNCH_DATE" ]; }; then
    RECORDED_BRUNCH_MILESTONE="$SYS_BRUNCH_MILESTONE"
    RECORDED_BRUNCH_DATE="$SYS_BRUNCH_DATE"
    RECORDED_BRUNCH_RELEASE="$SYS_BRUNCH_RAW"
    STATE_RECONCILED=1
fi
# A newer recorded version represents a staged update only while KERN-B is selected.
# After a rollback or a fresh install the stateful receipt may outlive the old installation.
if is_newer_version "$RECORDED_CROS_PLATFORM_VERSION" "$SYS_PLATFORM_VER" ||
   [ "$RECORDED_BRUNCH_MILESTONE" -gt "$SYS_BRUNCH_MILESTONE" ] ||
   { [ "$RECORDED_BRUNCH_MILESTONE" = "$SYS_BRUNCH_MILESTONE" ] && [ "$RECORDED_BRUNCH_DATE" -gt "$SYS_BRUNCH_DATE" ]; }; then
    state_disk=$(rootdev -d)
    a=$(cgpt find -1 -n -l KERN-A "$state_disk")
    b=$(cgpt find -1 -n -l KERN-B "$state_disk")
    if [ "$(cgpt show -i "$b" -P "$state_disk")" -lt "$(cgpt show -i "$a" -P "$state_disk")" ]; then
        RECORDED_CROS_PLATFORM_VERSION=$SYS_PLATFORM_VER
        RECORDED_CROS_MILESTONE=$SYS_MILESTONE
        RECORDED_BRUNCH_MILESTONE=$SYS_BRUNCH_MILESTONE
        RECORDED_BRUNCH_DATE=$SYS_BRUNCH_DATE
        RECORDED_BRUNCH_RELEASE=$SYS_BRUNCH_RAW
        STATE_RECONCILED=1
    fi
fi
if [ "$STATE_RECONCILED" -eq 1 ] && [ "$DRY_RUN" != true ]; then
    TMP_STATE=$(mktemp "${STATE_DIR}/.version_state.tmp.XXXXXX")
    cat <<EOF > "$TMP_STATE"
RECORDED_CROS_MILESTONE="$(sanitize_state_val "$RECORDED_CROS_MILESTONE")"
RECORDED_CROS_PLATFORM_VERSION="$(sanitize_state_val "$RECORDED_CROS_PLATFORM_VERSION")"
RECORDED_BRUNCH_RELEASE="$(sanitize_state_val "$RECORDED_BRUNCH_RELEASE")"
RECORDED_BRUNCH_MILESTONE="$(sanitize_state_val "$RECORDED_BRUNCH_MILESTONE")"
RECORDED_BRUNCH_DATE="$(sanitize_state_val "$RECORDED_BRUNCH_DATE")"
EOF
    chmod 0600 "$TMP_STATE"
    mv -f -- "$TMP_STATE" "$STATE_FILE"
    TMP_STATE=""
fi

printf "Installed System    : ChromeOS r%s (%s) | Brunch '%s' (r%s, Date: %s)\n" \
    "$SYS_MILESTONE" "$SYS_PLATFORM_VER" "$SYS_BRUNCH_RAW" "$SYS_BRUNCH_MILESTONE" "$SYS_BRUNCH_DATE"
printf "Recorded State      : ChromeOS r%s (%s) | Brunch '%s' (r%s, Date: %s)\n" \
    "$RECORDED_CROS_MILESTONE" "$RECORDED_CROS_PLATFORM_VERSION" "$RECORDED_BRUNCH_RELEASE" "$RECORDED_BRUNCH_MILESTONE" "$RECORDED_BRUNCH_DATE"
[ "$STATE_RECONCILED" -eq 1 ] && printf 'Reconciled State    : Using versions from the installed system.\n'

GH_API_URL="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
GH_JSON=$(curl ${CURL_IP_OPT:+"$CURL_IP_OPT"} --proto '=https' --tlsv1.2 --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 2 -fsSL -- "$GH_API_URL")
parse_rc=0
BRUNCH_PARSED=$(printf '%s\n' "$GH_JSON" | parse_github_release_json) || parse_rc=$?
if [ "$parse_rc" -ne 0 ]; then
    printf 'ERROR: GitHub release metadata validation failed (rc=%s, code=%s).\n' "$parse_rc" "${BRUNCH_PARSED:-PARSE_FAILED}"
    exit 1
fi

IFS='|' read -r LATEST_BRUNCH_TAG BRUNCH_TAR_URL BRUNCH_TAR_SIZE BRUNCH_EXPECTED_SHA256 BRUNCH_COMBINED_META <<EOF
$BRUNCH_PARSED
EOF
BRUNCH_INFO=$(parse_brunch_info "$BRUNCH_COMBINED_META")
BRUNCH_MILESTONE=$(normalize_int "${BRUNCH_INFO%%|*}")
BRUNCH_DATE=$(normalize_int "${BRUNCH_INFO#*|}")
BRUNCH_TAR_SIZE=$(normalize_int "${BRUNCH_TAR_SIZE:-0}")
SYS_MILESTONE=$(normalize_int "${SYS_MILESTONE:-0}")
RECORDED_CROS_MILESTONE=$(normalize_int "${RECORDED_CROS_MILESTONE:-0}")
RECORDED_BRUNCH_MILESTONE=$(normalize_int "${RECORDED_BRUNCH_MILESTONE:-0}")
RECORDED_BRUNCH_DATE=$(normalize_int "${RECORDED_BRUNCH_DATE:-0}")

if ! validate_download_url brunch "$BRUNCH_TAR_URL"; then
    printf 'ERROR: Untrusted Brunch release URL: %s\n' "$BRUNCH_TAR_URL"
    exit 1
fi

if [ "$BRUNCH_MILESTONE" = "0" ] || [ "$BRUNCH_DATE" = "0" ]; then
    printf "ERROR: Could not extract valid milestone (rXXX) and build date (YYYYMMDD) from GitHub release '%s'.\n" "$LATEST_BRUNCH_TAG"
    exit 1
fi

printf 'Latest GitHub Brunch: %s (Target: r%s, Build Date: %s)\n' "$LATEST_BRUNCH_TAG" "$BRUNCH_MILESTONE" "$BRUNCH_DATE"
printf 'Brunch SHA-256      : %s\n' "$BRUNCH_EXPECTED_SHA256"

RECOVERY_JSON_FILE="${WORK_DIR}/recovery2.json"
CROS_HTML_FILE="${WORK_DIR}/cros_tech.html"
DASH_JSON_FILE="${WORK_DIR}/chromiumdash.json"
: > "$RECOVERY_JSON_FILE"
: > "$CROS_HTML_FILE"
: > "$DASH_JSON_FILE"

REC_FETCH_OK=0
RECOVERY_PARSED=""

if curl ${CURL_IP_OPT:+"$CURL_IP_OPT"} --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 30 --retry 2 --retry-delay 2 -fsSL "https://dl.google.com/dl/edgedl/chromeos/recovery/recovery2.json" -o "$RECOVERY_JSON_FILE" 2>/dev/null && [ -s "$RECOVERY_JSON_FILE" ]; then
    REC_FETCH_OK=1
    RECOVERY_PARSED=$(parse_recovery_sources "$RECOVERY_JSON_FILE" "" "$CROS_BOARD" "$CROS_CHANNEL" "$BRUNCH_MILESTONE" "" || true)
fi

if [ -z "$RECOVERY_PARSED" ]; then
    if curl ${CURL_IP_OPT:+"$CURL_IP_OPT"} --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 20 --retry 1 -fsSL -A "Mozilla/5.0" "https://cros.tech/device/${CROS_BOARD}/" -o "$CROS_HTML_FILE" 2>/dev/null && [ -s "$CROS_HTML_FILE" ]; then
        REC_FETCH_OK=1
    elif curl ${CURL_IP_OPT:+"$CURL_IP_OPT"} --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 20 --retry 1 -fsSL -A "Mozilla/5.0" "https://cros.tech/board/${CROS_BOARD}/" -o "$CROS_HTML_FILE" 2>/dev/null && [ -s "$CROS_HTML_FILE" ]; then
        REC_FETCH_OK=1
    else
        : > "$CROS_HTML_FILE"
    fi
    if [ -s "$CROS_HTML_FILE" ]; then
        RECOVERY_PARSED=$(parse_recovery_sources "" "$CROS_HTML_FILE" "$CROS_BOARD" "$CROS_CHANNEL" "$BRUNCH_MILESTONE" "" || true)
    fi
fi

if [ -z "$RECOVERY_PARSED" ]; then
    if curl ${CURL_IP_OPT:+"$CURL_IP_OPT"} --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 25 --retry 2 --retry-delay 2 -fsSL "https://chromiumdash.appspot.com/cros/fetch_serving_builds?deviceCategory=ChromeOS" -o "$DASH_JSON_FILE" 2>/dev/null && [ -s "$DASH_JSON_FILE" ]; then
        REC_FETCH_OK=1
        RECOVERY_PARSED=$(parse_recovery_sources "" "" "$CROS_BOARD" "$CROS_CHANNEL" "$BRUNCH_MILESTONE" "$DASH_JSON_FILE" || true)
    else
        : > "$DASH_JSON_FILE"
    fi
fi

# Keep recovery2.json through Rex planning and staging. The existing EXIT trap removes WORK_DIR.
rm -f -- "$CROS_HTML_FILE" "$DASH_JSON_FILE"

RECOVERY_AVAILABLE=true
[ -n "$RECOVERY_PARSED" ] || RECOVERY_AVAILABLE=false

CROS_IS_NEWER=false
BRUNCH_IS_NEWER=false

if [ "$BRUNCH_MILESTONE" -gt "$RECORDED_BRUNCH_MILESTONE" ]; then
    BRUNCH_IS_NEWER=true
elif [ "$BRUNCH_MILESTONE" -eq "$RECORDED_BRUNCH_MILESTONE" ] && [ "$BRUNCH_DATE" -gt "$RECORDED_BRUNCH_DATE" ]; then
    BRUNCH_IS_NEWER=true
fi

RECOVERY_SOURCE=""
RECOVERY_ZIP_URL=""
LATEST_CROS_PLATFORM_VER=""
RECOVERY_SHA1=""
RECOVERY_ZIP_SIZE="0"

if [ "$RECOVERY_AVAILABLE" = "true" ]; then
    IFS='|' read -r RECOVERY_SOURCE RECOVERY_ZIP_URL LATEST_CROS_PLATFORM_VER RECOVERY_SHA1 RECOVERY_ZIP_SIZE _recovery_image_size <<EOF
$RECOVERY_PARSED
EOF
    RECOVERY_ZIP_SIZE=$(normalize_int "${RECOVERY_ZIP_SIZE:-0}")
    printf 'Matched Recovery    : Milestone r%s | Platform %s (Source: %s)\n' "$BRUNCH_MILESTONE" "$LATEST_CROS_PLATFORM_VER" "$RECOVERY_SOURCE"
    if ! validate_download_url recovery "$RECOVERY_ZIP_URL"; then
        printf 'ERROR: Untrusted recovery download URL: %s\n' "$RECOVERY_ZIP_URL"
        exit 1
    fi

    if [ "$BRUNCH_MILESTONE" -gt "$RECORDED_CROS_MILESTONE" ] || \
       { [ "$BRUNCH_MILESTONE" -eq "$RECORDED_CROS_MILESTONE" ] && is_newer_version "$LATEST_CROS_PLATFORM_VER" "$RECORDED_CROS_PLATFORM_VERSION"; }; then
        CROS_IS_NEWER=true
    fi
else
    if [ "$REC_FETCH_OK" -eq 0 ]; then
        printf 'ERROR: Failed to fetch ChromeOS recovery metadata from all endpoints (network/DNS timeout).\n'
        exit 1
    fi
    printf 'Notice              : No recovery image found online for Milestone r%s.\n' "$BRUNCH_MILESTONE"
fi

plan_components
report_rex_plan
if [ "$CROS_BOARD" = volteer ] && [ "$DRY_RUN" = true ] &&
   { [ "$DO_UPDATE_CROS" = true ] || [ "$DO_UPDATE_BRUNCH" = true ] || ! rex_assets_current / "$REX_TARGET"; }; then
    if with_framework ro has_cached_rex "$REX_TARGET"; then
        echo "Rex source          : matching local donor cache."
    else
        rex_recovery_record "$RECOVERY_JSON_FILE" "$REX_TARGET" "$REX_MILESTONE" >/dev/null || exit 1
        echo "Rex source          : exact match in Google's recovery catalog."
    fi
fi
if [ "$DO_UPDATE_CROS" = true ] && [ "$REQUIRE_RECOVERY_SHA1" = true ] && [ -z "${RECOVERY_SHA1:-}" ]; then
    echo 'Cannot stage a ChromeOS recovery without its catalog checksum.' >&2
    exit 1
fi
REX_ARCHIVE="$WORK_DIR/rex-libs.tar.gz"
if [ "$CROS_BOARD" = volteer ] && [ "$DRY_RUN" != true ]; then
    if [ "$DO_UPDATE_CROS" = true ] || [ "$DO_UPDATE_BRUNCH" = true ] ||
       ! rex_assets_current / "$REX_TARGET" || ! with_framework ro has_cached_rex "$REX_TARGET"; then
        prepare_rex_archive "$REX_TARGET" "$REX_MILESTONE" "$REX_ARCHIVE"
        if [ "$REX_TARGET" = "$SYS_PLATFORM_VER" ]; then install_running_rex "$REX_TARGET"; fi
        if [ "$DO_UPDATE_BRUNCH" != true ] && [ "$DO_UPDATE_CROS" != true ]; then
            with_framework rw publish_rex_cache "$REX_TARGET" "$REX_ARCHIVE"
        fi
    fi
fi
if [ "$DO_UPDATE_CROS" != true ] && [ "$DO_UPDATE_BRUNCH" != true ]; then
    if [ "$BRUNCH_IS_NEWER" = true ]; then
        echo 'New Brunch milestone is waiting for a compatible ChromeOS recovery.'
    elif [ -z "$RECOVERY_PARSED" ]; then
        echo "Brunch is current; no compatible ChromeOS recovery was found."
    else
        echo 'ChromeOS and Brunch are current; no partition update required.'
    fi
    exit 0
fi

# Phase 1 Garbage Collection & Hash-Verified Cache Validation
BRUNCH_ARCHIVE="${WORK_DIR}/brunch_latest.tar.gz"
RECOVERY_ZIP="${WORK_DIR}/recovery.bin.zip"
BRUNCH_CACHED=false
RECOVERY_CACHED=false

if [ -e "$BRUNCH_ARCHIVE" ]; then
    if [ "$DO_UPDATE_BRUNCH" = "true" ] && [ -f "$BRUNCH_ARCHIVE" ] && [ ! -L "$BRUNCH_ARCHIVE" ]; then
        CACHED_SHA256=$(sha256sum "$BRUNCH_ARCHIVE" 2>/dev/null | awk '{print tolower($1)}' || true)
        if [ "$CACHED_SHA256" = "$BRUNCH_EXPECTED_SHA256" ] && \
           { tar -tzf "$BRUNCH_ARCHIVE" rootc.img >/dev/null 2>&1 || tar -tzf "$BRUNCH_ARCHIVE" ./rootc.img >/dev/null 2>&1; }; then
            BRUNCH_CACHED=true
            printf 'Cached Brunch       : Verified SHA-256 match; reusing existing archive.\n'
        else
            rm -f -- "$BRUNCH_ARCHIVE"
            printf 'Startup GC          : Removed stale/mismatched cached Brunch archive.\n'
        fi
    else
        rm -f -- "$BRUNCH_ARCHIVE"
    fi
fi

if [ -e "$RECOVERY_ZIP" ]; then
    if [ "$DO_UPDATE_CROS" = "true" ] && [ -n "${RECOVERY_SHA1:-}" ] && [ -f "$RECOVERY_ZIP" ] && [ ! -L "$RECOVERY_ZIP" ]; then
        CACHED_SHA1=$(sha1sum "$RECOVERY_ZIP" 2>/dev/null | awk '{print tolower($1)}' || true)
        EXP_SHA1=$(printf '%s' "$RECOVERY_SHA1" | tr '[:upper:]' '[:lower:]')
        if [ "$CACHED_SHA1" = "$EXP_SHA1" ]; then
            RECOVERY_CACHED=true
            printf 'Cached Recovery     : Verified SHA-1 match; reusing existing archive.\n'
        else
            rm -f -- "$RECOVERY_ZIP"
            printf 'Startup GC          : Removed stale/mismatched cached recovery archive.\n'
        fi
    else
        rm -f -- "$RECOVERY_ZIP"
    fi
fi

printf 'Update Plan         : Flash ChromeOS=%s | Flash Brunch=%s\n' "$DO_UPDATE_CROS" "$DO_UPDATE_BRUNCH"

# Zero-extraction streaming space math:
#   - No 4.73 GB .bin extraction on disk
#   - No 2 GB chromeos-update rootc.img staging on disk
#   - Only remaining archive downloads + 512 MB safety headroom are needed.
HEADROOM_KB=$((512 * 1024))
NEED_BRUNCH_KB=0
if [ "$DO_UPDATE_BRUNCH" = "true" ] && [ "$BRUNCH_CACHED" != "true" ]; then
    if [ "$BRUNCH_TAR_SIZE" -gt 0 ]; then
        NEED_BRUNCH_KB=$(( (BRUNCH_TAR_SIZE + 1048575) / 1024 ))
    else
        NEED_BRUNCH_KB=$((900 * 1024))
    fi
fi

NEED_REC_KB=0
if [ "$DO_UPDATE_CROS" = "true" ] && [ "$RECOVERY_CACHED" != "true" ]; then
    if [ "$RECOVERY_ZIP_SIZE" -gt 0 ]; then
        NEED_REC_KB=$(( (RECOVERY_ZIP_SIZE + 1048575) / 1024 ))
    else
        NEED_REC_KB=$((2100 * 1024))
    fi
fi

DUAL_REQ_KB=$((NEED_BRUNCH_KB + NEED_REC_KB + HEADROOM_KB))
MAX_SINGLE_KB="$NEED_REC_KB"
[ "$NEED_BRUNCH_KB" -gt "$MAX_SINGLE_KB" ] && MAX_SINGLE_KB="$NEED_BRUNCH_KB"
SEQ_REQ_KB=$((MAX_SINGLE_KB + HEADROOM_KB))

STATE_AVAIL_KB=$(normalize_int "$(df -Pk "$STATE_DIR" | awk 'NR == 2 { print $4 }')")
SEQ_MODE=false
MIN_FREE_KB="$DUAL_REQ_KB"

if [ "$STATE_AVAIL_KB" -ge "$DUAL_REQ_KB" ]; then
    SEQ_MODE=false
    MIN_FREE_KB="$DUAL_REQ_KB"
elif [ "$DO_UPDATE_CROS" = "true" ] && [ "$DO_UPDATE_BRUNCH" = "true" ] && [ "$STATE_AVAIL_KB" -ge "$SEQ_REQ_KB" ]; then
    SEQ_MODE=true
    MIN_FREE_KB="$SEQ_REQ_KB"
fi

printf 'Stateful Space      : %s MB free (need %s MB%s)\n' \
    "$((STATE_AVAIL_KB / 1024))" "$((MIN_FREE_KB / 1024))" \
    "$([ "$SEQ_MODE" = "true" ] && printf ', sequential streaming' || printf '')"

if [ "$STATE_AVAIL_KB" -lt "$MIN_FREE_KB" ]; then
    printf 'ERROR: Insufficient stateful partition space: %s MB free, need %s MB.\n' "$((STATE_AVAIL_KB / 1024))" "$((MIN_FREE_KB / 1024))"
    exit 1
fi

if [ "${DRY_RUN:-false}" = "true" ]; then
    printf 'Dry-run (--check) complete: update plan and disk space validated without flashing.\n'
    exit 0
fi

fetch_and_verify_brunch() {
    if [ "$BRUNCH_CACHED" = "true" ]; then
        return 0
    fi
    printf 'Downloading Brunch archive (%s)...\n' "$LATEST_BRUNCH_TAG"
    download_with_progress "$BRUNCH_TAR_URL" "$BRUNCH_ARCHIVE" "Brunch archive (${LATEST_BRUNCH_TAG})"
    ACTUAL_SHA256=$(sha256sum "$BRUNCH_ARCHIVE" | awk '{print tolower($1)}')
    if [ "$ACTUAL_SHA256" != "$BRUNCH_EXPECTED_SHA256" ]; then
        printf 'ERROR: Brunch SHA-256 mismatch! Expected %s, got %s.\n' "$BRUNCH_EXPECTED_SHA256" "$ACTUAL_SHA256"
        exit 1
    fi
    printf 'Brunch SHA-256 verified.\n'
    if ! tar -tzf "$BRUNCH_ARCHIVE" rootc.img >/dev/null 2>&1 && ! tar -tzf "$BRUNCH_ARCHIVE" ./rootc.img >/dev/null 2>&1; then
        printf 'ERROR: Brunch archive does not contain rootc.img.\n'
        exit 1
    fi
    BRUNCH_CACHED=true
}

fetch_and_verify_recovery() {
    if [ "$RECOVERY_CACHED" = "true" ]; then
        return 0
    fi
    printf 'Downloading ChromeOS recovery archive (%s)...\n' "$LATEST_CROS_PLATFORM_VER"
    download_with_progress "$RECOVERY_ZIP_URL" "$RECOVERY_ZIP" "ChromeOS recovery archive (${LATEST_CROS_PLATFORM_VER})"
    if [ -n "${RECOVERY_SHA1:-}" ]; then
        ACTUAL_SHA1=$(sha1sum "$RECOVERY_ZIP" | awk '{print tolower($1)}')
        EXPECTED_SHA1=$(printf '%s' "$RECOVERY_SHA1" | tr '[:upper:]' '[:lower:]')
        if [ "$EXPECTED_SHA1" != "$ACTUAL_SHA1" ]; then
            printf 'ERROR: Recovery ZIP SHA-1 mismatch! Expected %s, got %s.\n' "$RECOVERY_SHA1" "$ACTUAL_SHA1"
            exit 1
        fi
        printf 'Recovery ZIP SHA-1 checksum verified.\n'
    fi
    RECOVERY_CACHED=true
}

DEST_DISK=$(rootdev -d)
case "$DEST_DISK" in
    *[0-9]) PART_PREFIX="${DEST_DISK}p" ;;
    *) PART_PREFIX="${DEST_DISK}" ;;
esac
PART_ROOTB=$(cgpt find -l ROOT-B "$DEST_DISK" 2>/dev/null | head -n 1 || true)
[ -n "$PART_ROOTB" ] && [ -b "$PART_ROOTB" ] || PART_ROOTB="${PART_PREFIX}5"
PART_ROOTC=$(cgpt find -l ROOT-C "$DEST_DISK" 2>/dev/null | head -n 1 || true)
[ -n "$PART_ROOTC" ] && [ -b "$PART_ROOTC" ] || PART_ROOTC="${PART_PREFIX}7"

check_unmounted_target() {
    _dev="$1"
    _mnt=$(awk -v d="$_dev" '$1 == d { print $2; exit }' /proc/mounts 2>/dev/null || true)
    if [ -n "$_mnt" ]; then
        printf 'ERROR: Target partition %s is currently mounted at %s. Unmount it first (sudo umount %s) before updating.\n' "$_dev" "$_mnt" "$_mnt"
        exit 1
    fi
}
[ "$DO_UPDATE_CROS" = "true" ] && check_unmounted_target "$PART_ROOTB"
[ "$DO_UPDATE_BRUNCH" = "true" ] && check_unmounted_target "$PART_ROOTC"

if [ "$CROS_BOARD" = volteer ] && [ "$DO_UPDATE_BRUNCH" = true ]; then
    with_framework ro save_rex_integration
fi

# In normal (dual-archive) mode, verify BOTH downloads before modifying any partition.
if [ "$SEQ_MODE" != "true" ]; then
    [ "$DO_UPDATE_BRUNCH" = "true" ] && fetch_and_verify_brunch
    [ "$DO_UPDATE_CROS" = "true" ] && fetch_and_verify_recovery
fi

if [ "$DO_UPDATE_CROS" = "true" ]; then
    [ "$SEQ_MODE" = "true" ] && fetch_and_verify_recovery

    printf 'Running: /usr/sbin/chromeos-update -z %s --no-activate\n' "$RECOVERY_ZIP"
    /usr/sbin/chromeos-update -z "$RECOVERY_ZIP" --no-activate

    if ! mount -o ro,noload,nosuid,nodev,noexec "$PART_ROOTB" "$MNT_CHECK" 2>/dev/null; then
        mount -o ro,nosuid,nodev,noexec "$PART_ROOTB" "$MNT_CHECK"
    fi
    if [ -L "${MNT_CHECK}/etc" ] || [ ! -d "${MNT_CHECK}/etc" ]; then
        umount "$MNT_CHECK"
        printf 'ERROR: Untrusted /etc directory inside flashed ROOT-B.\n'
        exit 1
    fi
    FLASHED_BOARD=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_BOARD" "none")
    FLASHED_PLATFORM_VER=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_VERSION" "none")
    FLASHED_MILESTONE=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_CHROME_MILESTONE" "0")
    umount "$MNT_CHECK"

    if [ "${FLASHED_BOARD%%-*}" != "$CROS_BOARD" ] || \
       [ "$FLASHED_PLATFORM_VER" != "$LATEST_CROS_PLATFORM_VER" ] || \
       [ "$FLASHED_MILESTONE" != "$BRUNCH_MILESTONE" ]; then
        printf 'ERROR: ROOT-B verification failed! Found board=%s, %s (%s), expected board=%s, %s (%s).\n' \
            "$FLASHED_BOARD" "$FLASHED_MILESTONE" "$FLASHED_PLATFORM_VER" "$CROS_BOARD" "$BRUNCH_MILESTONE" "$LATEST_CROS_PLATFORM_VER"
        exit 1
    fi
    printf 'Verified %s (ROOT-B): ChromeOS %s (%s).\n' "$PART_ROOTB" "$FLASHED_MILESTONE" "$FLASHED_PLATFORM_VER"
    rm -f -- "$RECOVERY_ZIP"
    RECORDED_CROS_MILESTONE="$BRUNCH_MILESTONE"
    RECORDED_CROS_PLATFORM_VERSION="$LATEST_CROS_PLATFORM_VER"
fi

if [ "$DO_UPDATE_BRUNCH" = "true" ]; then
    [ "$SEQ_MODE" = "true" ] && fetch_and_verify_brunch

    printf 'Running: /usr/sbin/chromeos-update -f %s --no-activate\n' "$BRUNCH_ARCHIVE"
    /usr/sbin/chromeos-update -f "$BRUNCH_ARCHIVE" --no-activate
    rm -f -- "$BRUNCH_ARCHIVE"
fi

if [ "$DO_UPDATE_BRUNCH" = "true" ]; then
    if ! mount -o ro,noload,nosuid,nodev,noexec "$PART_ROOTC" "$MNT_CHECK" 2>/dev/null; then
        mount -o ro,nosuid,nodev,noexec "$PART_ROOTC" "$MNT_CHECK"
    fi
    if [ -L "${MNT_CHECK}/packages" ] || [ ! -s "${MNT_CHECK}/initramfs.img" ] || [ ! -s "${MNT_CHECK}/packages/base.tar.gz" ] || [ ! -s "${MNT_CHECK}/kernel" ]; then
        umount "$MNT_CHECK"
        printf 'ERROR: %s (ROOTC) is missing core files (initramfs.img, kernel, or packages/base.tar.gz).\n' "$PART_ROOTC"
        exit 1
    fi

    FLASHED_BRUNCH_VER=$( { tar -xOzf "${MNT_CHECK}/packages/base.tar.gz" etc/brunch_version 2>/dev/null || \
                            tar -xOzf "${MNT_CHECK}/packages/base.tar.gz" ./etc/brunch_version 2>/dev/null; } | tr -d '\r\n' || true )
    umount "$MNT_CHECK"

    FLASHED_INFO=$(parse_brunch_info "$FLASHED_BRUNCH_VER")
    FLASHED_BRUNCH_MS=${FLASHED_INFO%%|*}
    FLASHED_BRUNCH_DATE=${FLASHED_INFO#*|}
    if [ "$FLASHED_BRUNCH_MS" != "$BRUNCH_MILESTONE" ] || [ "$FLASHED_BRUNCH_DATE" != "$BRUNCH_DATE" ]; then
        printf "ERROR: %s (ROOTC) version mismatch! Found '%s' (r%s, %s), expected '%s' (r%s, %s).\n" \
            "$PART_ROOTC" "$FLASHED_BRUNCH_VER" "$FLASHED_BRUNCH_MS" "$FLASHED_BRUNCH_DATE" "$LATEST_BRUNCH_TAG" "$BRUNCH_MILESTONE" "$BRUNCH_DATE"
        exit 1
    fi
    printf "Verified %s (ROOTC): '%s' (r%s, Date: %s) installed.\n" "$PART_ROOTC" "$FLASHED_BRUNCH_VER" "$FLASHED_BRUNCH_MS" "$FLASHED_BRUNCH_DATE"
    RECORDED_BRUNCH_RELEASE="$LATEST_BRUNCH_TAG"
    RECORDED_BRUNCH_MILESTONE="$BRUNCH_MILESTONE"
    RECORDED_BRUNCH_DATE="$BRUNCH_DATE"
fi

if [ "$DO_UPDATE_BRUNCH" = true ] && [ "$CROS_BOARD" = volteer ]; then
    with_framework rw restore_rex_integration
fi
if [ "$CROS_BOARD" = volteer ]; then
    with_framework rw publish_rex_cache "$REX_TARGET" "$REX_ARCHIVE"
fi
# Activate only after the target root, framework and matching rex archive are ready.
sync
/usr/sbin/chromeos-update --activate-only
KERNB_IDX=$(cgpt find -1 -n -l KERN-B "$DEST_DISK")
[ "$(cgpt show -i "$KERNB_IDX" -P "$DEST_DISK")" = 15 ] || {
    echo 'Failed to verify update activation.' >&2
    exit 1
}
TMP_STATE=$(mktemp "${STATE_DIR}/.version_state.tmp.XXXXXX")
cat <<EOF > "$TMP_STATE"
RECORDED_CROS_MILESTONE="$(sanitize_state_val "$RECORDED_CROS_MILESTONE")"
RECORDED_CROS_PLATFORM_VERSION="$(sanitize_state_val "$RECORDED_CROS_PLATFORM_VERSION")"
RECORDED_BRUNCH_RELEASE="$(sanitize_state_val "$RECORDED_BRUNCH_RELEASE")"
RECORDED_BRUNCH_MILESTONE="$(sanitize_state_val "$RECORDED_BRUNCH_MILESTONE")"
RECORDED_BRUNCH_DATE="$(sanitize_state_val "$RECORDED_BRUNCH_DATE")"
EOF
chmod 0600 "$TMP_STATE"
mv -f -- "$TMP_STATE" "$STATE_FILE"
TMP_STATE=""

printf '[%s] Update verified and recorded! Reboot manually whenever ready.\n' "$(date '+%Y-%m-%d %H:%M:%S')"
UPDATER_EOF
    run_priv chown 0:0 "$TMP_FILE" 2>/dev/null || true
    run_priv chmod 0755 "$TMP_FILE"
    set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
    run_priv mv -f -- "$TMP_FILE" "$target" || return 1
    TMP_FILE=""
}

install_update_copy() {
    src_u="$1"; dst_u="$2"; err_b="$3"
    d_dir=$(dirname -- "$dst_u"); d_base=$(basename -- "$dst_u")
    run_priv mkdir -p "$d_dir" || { mark_err "$err_b"; return 1; }
    [ ! -L "$dst_u" ] || run_priv rm -f -- "$dst_u" || { mark_err "$err_b"; return 1; }
    TMP_FILE=$(run_priv mktemp "${d_dir}/.${d_base}.tmp.XXXXXX") || { mark_err "$err_b"; return 1; }
    if run_priv cp -p -- "$src_u" "$TMP_FILE" && run_priv chown 0:0 "$TMP_FILE" && run_priv chmod 0755 "$TMP_FILE"; then
        set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
        if run_priv mv -f -- "$TMP_FILE" "$dst_u"; then
            TMP_FILE=""
        else
            run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
            mark_err "$err_b"
        fi
    else
        run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err "$err_b"
    fi
}

apply_cached_rex || mark_err 16

if write_update_script "${ROOT}/usr/share/brunch-updater/update"; then
    install_update_copy "${ROOT}/usr/share/brunch-updater/update" "${ROOT}/usr/sbin/update" 4 || true
    install_update_copy "${ROOT}/usr/share/brunch-updater/update" "${ROOT}/usr/bin/update" 4 || true
else
    run_priv rm -f -- "${TMP_FILE:-}" 2>/dev/null || true
    TMP_FILE=""
    mark_err 2
fi

# 4. Install /etc/init/brunch-install-update.conf
run_priv mkdir -p "${ROOT}/etc/init"
TMP_FILE=$(run_priv mktemp "${ROOT}/etc/init/.brunch-install-update.conf.tmp.XXXXXX")
if cat << 'UPSTART_EOF' > "$TMP_FILE" && run_priv chmod 0644 "$TMP_FILE"
description "Run bounded DNS-guarded boot update check"
author "Brunch Patch"

start on started boot-services
stop on stopping boot-services

script
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    umask 077

    # The updater already handles locking, DNS readiness, diagnostics and retries.
    # Let Upstart track it directly so a stop reaches the process doing the work.
    if [ ! -x /usr/sbin/update ] || [ -L /usr/sbin/update ]; then
        echo "Brunch: missing or invalid /usr/sbin/update" >&2
        exit 1
    fi
    exec /usr/sbin/update --check
end script
UPSTART_EOF
then
    set_selinux_ctx "$TMP_FILE" "$REF_INIT" "u:object_r:cros_conf_file:s0"
    if [ -L "${ROOT}/etc/init/brunch-install-update.conf" ]; then run_priv rm -f -- "${ROOT}/etc/init/brunch-install-update.conf"; fi
    if run_priv mv -f -- "$TMP_FILE" "${ROOT}/etc/init/brunch-install-update.conf"; then
        TMP_FILE=""
    else
        run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 8
    fi
else
    run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    mark_err 8
fi

exit "$ret"
