#!/bin/sh
# 50-soc-mesa-graphics.sh
# Install Mesa LNL/ARL graphics stack, build libgbm_m.so / libminigbm bridge with GPU PCI ID patch,
# and configure Intel VPU/NPU (/dev/accel) udev, tmpfiles, and minijail access.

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

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    [ -z "$ROOT" ] && LIVE="${BRUNCH_LIVE:-1}" || LIVE="${BRUNCH_LIVE:-0}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE="${BRUNCH_LIVE:-0}"
else
    ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
fi
ROOT_DIR="${ROOT:-/}"

if [ -n "${BRUNCH_ROOTC:-}" ]; then
    ROOTC="${BRUNCH_ROOTC%/}"
elif [ -d /rootc/packages ]; then
    ROOTC="/rootc"
else
    ROOTC=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
fi
SYSFS_ROOT="${BRUNCH_SYSFS:-/sys}"
KMSG_DEV="${BRUNCH_KMSG:-/dev/kmsg}"
OPTIONS="${1:-}"

log_kmsg() {
    if [ -w "$KMSG_DEV" ]; then
        printf '%s\n' "$1" > "$KMSG_DEV" 2>/dev/null || true
    fi
    return 0
}

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_FILE=""
cleanup() { [ -n "${TMP_FILE:-}" ] && rm -f -- "$TMP_FILE" || true; }
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

set_selinux_ctx() {
    dst="$1"
    ref="$2"
    ctx="$3"
    if [ -L "$dst" ]; then
        if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1 && chcon -h --reference="$ref" -- "$dst" 2>/dev/null; then
            return 0
        fi
        if command -v chcon >/dev/null 2>&1 && chcon -h -- "$ctx" "$dst" 2>/dev/null; then
            return 0
        fi
        if [ -n "$ref" ] && [ -e "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
            ref_ctx=$(getfattr -h --only-values -n security.selinux -- "$ref" 2>/dev/null || true)
            if [ -n "$ref_ctx" ]; then
                setfattr -h -n security.selinux -v "$ref_ctx" -- "$dst" 2>/dev/null && return 0
            fi
        fi
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -h -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || \
            setfattr -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || true
        fi
        return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1 && chcon --reference="$ref" -- "$dst" 2>/dev/null; then
        return 0
    fi
    if command -v chcon >/dev/null 2>&1 && chcon -- "$ctx" "$dst" 2>/dev/null; then
        return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr --only-values -n security.selinux -- "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            setfattr -n security.selinux -v "$ref_ctx" -- "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || true
    fi
    return 0
}

label_extracted_tar() {
    pkg="$1"
    rdir="${2%/}"
    default_ctx="$3"
    [ -f "$pkg" ] || return 0
    tar -ztf "$pkg" 2>/dev/null | while IFS= read -r ent; do
        ent=${ent#./}
        ent=${ent%/}
        case "$ent" in
            ""|.|..|/*|../*|*/..|*/../*) continue ;;
            etc|usr|lib|lib64|usr/bin|usr/sbin|usr/lib|usr/lib64|usr/share) continue ;;
        esac
        tgt="${rdir}/${ent}"
        [ -e "$tgt" ] || [ -L "$tgt" ] || continue
        set_selinux_ctx "$tgt" "" "$default_ctx"
    done
    if [ -d "${rdir}/usr/lib64/gbm" ] && [ ! -L "${rdir}/usr/lib64/gbm" ]; then
        set_selinux_ctx "${rdir}/usr/lib64/gbm" "" "$default_ctx"
    fi
    return 0
}

lnl_mesa=0
for dev in "${SYSFS_ROOT}/bus/pci/devices/"*; do
    [ -r "${dev}/vendor" ] && [ -r "${dev}/device" ] || continue
    IFS= read -r vendor < "${dev}/vendor" 2>/dev/null || vendor=""
    if [ "$vendor" = "0x8086" ]; then
        if [ -r "${dev}/class" ]; then
            IFS= read -r pclass < "${dev}/class" 2>/dev/null || pclass=""
            case "$pclass" in
                0x03*) ;;
                *) continue ;;
            esac
        fi
        IFS= read -r device < "${dev}/device" 2>/dev/null || device=""
        case "$device" in
            0x6420|0x64a0|0x64b0|0x6480|0x7dd1|0x7d51|0x7d41|0x7d67) lnl_mesa=1 ;;
        esac
    fi
done

set -f
OLD_IFS=$IFS
IFS=,
for opt in $OPTIONS; do
    case "$opt" in
        lnl_mesa) lnl_mesa=1 ;;
        no_lnl_mesa) lnl_mesa=0 ;;
    esac
done
IFS=$OLD_IFS
set +f

if [ "$lnl_mesa" -eq 1 ]; then
    log_kmsg "brunch: $0 lnl_mesa enabled"
    if [ "${FORCE_MESA_EXTRACT:-0}" -ne 1 ] && \
       [ -s "${ROOT}/usr/lib64/libgbm_m.so" ] && \
       [ -L "${ROOT}/usr/lib64/libgallium-25.3.6.so" ] && \
       [ -f "${ROOT}/usr/lib64/libgallium_dri.so" ] && \
       [ -f "${ROOT}/usr/lib64/libvulkan_intel.so" ] && \
       [ -f "${ROOT}/usr/lib64/libEGL_mesa.so.0.0.0" ] && \
       [ -f "${ROOT}/usr/lib64/gbm/dri_gbm.so" ]; then
        :
    elif [ ! -f "${ROOTC}/packages/mesa-lnl.tar.gz" ] || ! tar --no-same-owner --no-same-permissions -zxf "${ROOTC}/packages/mesa-lnl.tar.gz" -C "$ROOT_DIR"; then
        mark_err 1
    else
        label_extracted_tar "${ROOTC}/packages/mesa-lnl.tar.gz" "$ROOT" "u:object_r:cros_system_file:s0"
    fi
fi

# Build libgbm_m.so bridge and patch libminigbm.so.1.0.0 with host Intel GPU PCI ID
find_gnu_sed() {
    old_ld="${LD_LIBRARY_PATH:-}"
    test_ld="${ROOT:+${ROOT}/lib64:${ROOT}/usr/lib64}${old_ld:+:${old_ld}}"
    for cand in "${ROOT}/bin/sed" "${ROOT}/usr/bin/sed" /bin/sed /usr/bin/sed; do
        [ -x "$cand" ] || continue
        if [ -n "$ROOT" ] && [ "${cand#"${ROOT}/"}" != "$cand" ]; then
            out_hex=$(printf 'libgbm.so.1\000' | env "LD_LIBRARY_PATH=${test_ld}" LC_ALL=C "$cand" 's/libgbm\.so\.1\x00/libgbm_m.so\x00/g' 2>/dev/null | od -v -An -tx1 | tr -d ' \t\r\n' || true)
        else
            out_hex=$(printf 'libgbm.so.1\000' | env LC_ALL=C "$cand" 's/libgbm\.so\.1\x00/libgbm_m.so\x00/g' 2>/dev/null | od -v -An -tx1 | tr -d ' \t\r\n' || true)
        fi
        if [ "$out_hex" = "6c696267626d5f6d2e736f00" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

GNU_SED=$(find_gnu_sed || true)
GNU_LD_PATH="${ROOT:+${ROOT}/lib64:${ROOT}/usr/lib64}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

find_soname_offsets() {
    bin_p="$1"
    tag="$2"
    od -v -An -tu1 -- "$bin_p" 2>/dev/null | awk -v tag="$tag" '
        BEGIN {
            if (tag == "libgbm.so.1") {
                pat = "108 105 98 103 98 109 46 115 111 46 49 0"
            } else if (tag == "libgbm_m.so") {
                pat = "108 105 98 103 98 109 95 109 46 115 111 0"
            } else if (tag == "libminigbm.so") {
                pat = "108 105 98 109 105 110 105 103 98 109 46 115 111"
            } else {
                exit 2
            }
            plen = split(pat, p, " ")
        }
        {
            for (i = 1; i <= NF; i++) b[n++] = $i + 0
        }
        END {
            for (i = 0; i <= n - plen; i++) {
                if (b[i] != p[1]) continue
                ok = 1
                for (j = 2; j <= plen; j++) {
                    if (b[i + j - 1] != p[j]) { ok = 0; break }
                }
                if (ok) printf "%.0f\n", i
            }
        }
    '
}

has_soname_bytes() {
    [ -n "$(find_soname_offsets "$1" "$2" | head -n 1 || true)" ]
}

patch_gbm_soname_to_tmp() {
    src_f="$1"
    dst_tmp="$2"
    if [ -n "$GNU_SED" ]; then
        sed_ok=0
        if [ -n "$ROOT" ] && [ "${GNU_SED#"${ROOT}/"}" != "$GNU_SED" ]; then
            env "LD_LIBRARY_PATH=${GNU_LD_PATH}" LC_ALL=C "$GNU_SED" 's/libgbm\.so\.1\x00/libgbm_m.so\x00/g' "$src_f" > "$dst_tmp" && sed_ok=1
        else
            env LC_ALL=C "$GNU_SED" 's/libgbm\.so\.1\x00/libgbm_m.so\x00/g' "$src_f" > "$dst_tmp" && sed_ok=1
        fi
        if [ "$sed_ok" -eq 1 ] && [ -s "$dst_tmp" ]; then
            if ! has_soname_bytes "$dst_tmp" "libgbm.so.1" && has_soname_bytes "$dst_tmp" "libgbm_m.so"; then
                return 0
            fi
        fi
    fi

    offs=$(find_soname_offsets "$src_f" "libgbm.so.1" || true)
    [ -n "$offs" ] || return 1
    cp -f -- "$src_f" "$dst_tmp" || return 1
    set -f
    for off in $offs; do
        case "$off" in ''|*[!0-9]*) set +f; return 1 ;; esac
        printf 'libgbm_m.so\000' | dd of="$dst_tmp" bs=1 seek="$off" count=12 conv=notrunc 2>/dev/null || { set +f; return 1; }
    done
    set +f
    ! has_soname_bytes "$dst_tmp" "libgbm.so.1" && has_soname_bytes "$dst_tmp" "libgbm_m.so"
}

LIB64="${ROOT}/usr/lib64"
GBM_CUR="${LIB64}/libgbm.so.1.0.0"
[ -e "$GBM_CUR" ] || GBM_CUR="${LIB64}/libgbm.so.1"
GBM_M="${LIB64}/libgbm_m.so"

MINI="${LIB64}/libminigbm.so.1.0.0"
for cand in "${LIB64}/libminigbm.so.1."*; do
    [ -f "$cand" ] && [ ! -L "$cand" ] && { MINI="$cand"; break; }
done
MINI_BASE=$(basename -- "$MINI")

EGL="${LIB64}/libEGL_mesa.so.0.0.0"
for cand in "${LIB64}/libEGL_mesa.so.0."*; do
    [ -f "$cand" ] && [ ! -L "$cand" ] && { EGL="$cand"; break; }
done
DRI_GBM="${LIB64}/gbm/dri_gbm.so"

REF_LIB="$MINI"
[ ! -f "$REF_LIB" ] && REF_LIB="${ROOT}/lib64/libc.so.6"

if [ -f "$GBM_CUR" ] && [ ! -L "$GBM_CUR" ]; then
    if ! has_soname_bytes "$GBM_CUR" "libminigbm.so" && has_soname_bytes "$GBM_CUR" "libgbm.so.1"; then
        TMP_FILE=$(mktemp "${LIB64}/.libgbm_m.so.tmp.XXXXXX")
        if patch_gbm_soname_to_tmp "$GBM_CUR" "$TMP_FILE"; then
            chmod 0755 "$TMP_FILE"
            set_selinux_ctx "$TMP_FILE" "$REF_LIB" "u:object_r:cros_system_file:s0"
            mv -f -- "$TMP_FILE" "$GBM_M"
            TMP_FILE=""
        else
            rm -f -- "$TMP_FILE"
            TMP_FILE=""
            mark_err 2
        fi
    fi
fi

if [ -s "$GBM_M" ] && [ -f "$MINI" ]; then
    for TARGET in "$EGL" "$DRI_GBM"; do
        [ -e "$TARGET" ] || continue
        REAL_TARGET=$(readlink -f "$TARGET" 2>/dev/null || printf '%s' "$TARGET")
        if [ -n "$ROOT" ]; then
            case "$REAL_TARGET" in
                "${ROOT}/"*) ;;
                *) continue ;;
            esac
        fi
        [ -f "$REAL_TARGET" ] && [ ! -L "$REAL_TARGET" ] || continue
        if ! has_soname_bytes "$REAL_TARGET" "libgbm.so.1"; then
            continue
        fi
        t_dir=$(dirname -- "$REAL_TARGET")
        t_base=$(basename -- "$REAL_TARGET")
        TMP_FILE=$(mktemp "${t_dir}/.${t_base}.tmp.XXXXXX")
        if patch_gbm_soname_to_tmp "$REAL_TARGET" "$TMP_FILE"; then
            chmod 0755 "$TMP_FILE"
            set_selinux_ctx "$TMP_FILE" "$REF_LIB" "u:object_r:cros_system_file:s0"
            mv -f -- "$TMP_FILE" "$REAL_TARGET"
            TMP_FILE=""
        else
            rm -f -- "$TMP_FILE"
            TMP_FILE=""
            mark_err 4
        fi
    done

    for LINK in "${LIB64}/libgbm.so" "${LIB64}/libgbm.so.1" "${LIB64}/libgbm.so.1.0.0"; do
        l_base=$(basename -- "$LINK")
        TMP_FILE=$(mktemp "${LIB64}/.${l_base}.lnk.XXXXXX")
        rm -f -- "$TMP_FILE"
        ln -snf "$MINI_BASE" "$TMP_FILE"
        set_selinux_ctx "$TMP_FILE" "$REF_LIB" "u:object_r:cros_system_file:s0"
        mv -f -- "$TMP_FILE" "$LINK"
        TMP_FILE=""
    done
fi

detect_intel_gpu_id() {
    for dev in "${SYSFS_ROOT}/bus/pci/devices/"*; do
        [ -r "${dev}/vendor" ] && [ -r "${dev}/device" ] || continue
        IFS= read -r v < "${dev}/vendor" 2>/dev/null || v=""
        [ "$v" = "0x8086" ] || continue
        if [ -r "${dev}/class" ]; then
            IFS= read -r c < "${dev}/class" 2>/dev/null || c=""
            case "$c" in
                0x03*) ;;
                *) continue ;;
            esac
        fi
        IFS= read -r d < "${dev}/device" 2>/dev/null || d=""
        case "$d" in
            0x7dd1|0x7d51|0x7d41|0x7d67|0x6420|0x64a0|0x64b0|0x6480)
                printf '%s\n' "${d#0x}"
                return 0
                ;;
        esac
    done
    return 1
}

patch_minigbm_pci_id() {
    mini_p="$1"
    target_hex="$2"
    hi_hex=${target_hex%??}
    lo_hex=${target_hex#??}
    lo_dec=$((0x${lo_hex}))
    hi_dec=$((0x${hi_hex}))
    lo_oct=$(printf '%03o' "0x${lo_hex}")
    hi_oct=$(printf '%03o' "0x${hi_hex}")

    plan=$(od -v -An -tu1 -- "$mini_p" 2>/dev/null | awk -v tlo="$lo_dec" -v thi="$hi_dec" '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u16(o) { return b[o] + b[o + 1] * 256 }
        function u32(o) { return b[o] + b[o + 1] * 256 + b[o + 2] * 65536 + b[o + 3] * 16777216 }
        function u64(o) { return u32(o) + u32(o + 4) * 4294967296 }
        function has_mtl_pair(b0, b1) {
            return (b1 == 125 && (b0 == 64 || b0 == 69 || b0 == 85 || b0 == 96))
        }
        function match_id_at(i, e, lo, hi) {
            if (i + 5 <= e && b[i] == 61 && b[i + 1] == lo && b[i + 2] == hi && b[i + 3] == 0 && b[i + 4] == 0) return i + 1
            if (i + 5 <= e && b[i] == 45 && b[i + 1] == lo && b[i + 2] == hi && b[i + 3] == 0 && b[i + 4] == 0) return i + 1
            if (i + 6 <= e && b[i] == 129 && b[i + 1] >= 248 && b[i + 1] <= 255 && b[i + 2] == lo && b[i + 3] == hi && b[i + 4] == 0 && b[i + 5] == 0) return i + 2
            if (i + 4 <= e && b[i] == 102 && b[i + 1] == 61 && b[i + 2] == lo && b[i + 3] == hi) return i + 2
            if (i + 5 <= e && b[i] == 102 && b[i + 1] == 129 && b[i + 2] >= 248 && b[i + 2] <= 255 && b[i + 3] == lo && b[i + 4] == hi) return i + 3
            return -1
        }
        END {
            if (n < 64 || b[0] != 127 || b[1] != 69 || b[2] != 76 || b[3] != 70 || b[4] != 2) exit 2
            phoff = u64(32); phent = u16(54); phnum = u16(56)
            nex = 0; nro = 0
            for (k = 0; k < phnum; k++) {
                o = phoff + k * phent
                if (o + phent > n) break
                if (u32(o) == 1) {
                    pf = u32(o + 4); po = u64(o + 8); ps = u64(o + 32)
                    if (po + ps > n) ps = n - po
                    if ((pf % 2) == 1) { ex_s[nex] = po; ex_e[nex] = po + ps; nex++ }
                    else { ro_s[nro] = po; ro_e[nro] = po + ps; nro++ }
                }
            }
            if (nex == 0) { ex_s[0] = 0; ex_e[0] = n; nex = 1 }

            found_ok = 0; npatch = 0
            for (r = 0; r < nex; r++) {
                s = ex_s[r]; e = ex_e[r]
                for (i = s; i < e; i++) {
                    if (match_id_at(i, e, tlo, thi) >= 0) found_ok = 1
                    p = match_id_at(i, e, 213, 125)
                    if (p >= 0 && !seen[p]++) patches[npatch++] = p
                }
            }

            if (npatch > 0) {
                for (k = 0; k < npatch; k++) printf "PATCH %.0f\n", patches[k]
                exit 0
            }
            if (found_ok) { print "ALREADY_OK"; exit 0 }

            for (r = 0; r < nro; r++) {
                s = ro_s[r]; e = ro_e[r]
                for (i = s; i + 2 <= e; i += 2) {
                    if (b[i] == 213 && b[i + 1] == 125) {
                        near_mtl = 0
                        lo_w = i - 32; if (lo_w < s) lo_w = s
                        hi_w = i + 32; if (hi_w + 2 > e) hi_w = e - 2
                        for (w = lo_w; w <= hi_w; w += 2) {
                            if (has_mtl_pair(b[w], b[w + 1])) { near_mtl = 1; break }
                        }
                        if (near_mtl && !seen[i]++) patches[npatch++] = i
                    } else if (b[i] == tlo && b[i + 1] == thi) {
                        lo_w = i - 32; if (lo_w < s) lo_w = s
                        hi_w = i + 32; if (hi_w + 2 > e) hi_w = e - 2
                        for (w = lo_w; w <= hi_w; w += 2) {
                            if (has_mtl_pair(b[w], b[w + 1])) { found_ok = 1; break }
                        }
                    }
                }
            }

            if (npatch > 0) {
                for (k = 0; k < npatch; k++) printf "PATCH %.0f\n", patches[k]
                exit 0
            }
            if (found_ok) { print "ALREADY_OK"; exit 0 }
            exit 3
        }
    ' 2>/dev/null) || return 1

    case "$plan" in
        *PATCH\ *) ;;
        *ALREADY_OK*) return 0 ;;
        *) return 1 ;;
    esac

    m_dir=$(dirname -- "$mini_p")
    m_base=$(basename -- "$mini_p")
    TMP_FILE=$(mktemp "${m_dir}/.${m_base}.tmp.XXXXXX")
    cp -a -- "$mini_p" "$TMP_FILE"
    patched_cnt=0
    while read -r op poff; do
        [ "$op" = "PATCH" ] || continue
        case "$poff" in ''|*[!0-9]*) return 1 ;; esac
        printf "\\${lo_oct}\\${hi_oct}" | dd of="$TMP_FILE" bs=1 seek="$poff" count=2 conv=notrunc 2>/dev/null || return 1
        verify_hex=$(dd if="$TMP_FILE" bs=1 skip="$poff" count=2 2>/dev/null | od -v -An -tx1 | tr -d ' \t\r\n' || true)
        [ "$verify_hex" = "${lo_hex}${hi_hex}" ] || return 1
        patched_cnt=$((patched_cnt + 1))
    done <<PLAN_EOF
$plan
PLAN_EOF
    [ "$patched_cnt" -gt 0 ] || return 1

    chmod 0755 "$TMP_FILE"
    set_selinux_ctx "$TMP_FILE" "$REF_LIB" "u:object_r:cros_system_file:s0"
    mv -f -- "$TMP_FILE" "$mini_p"
    TMP_FILE=""
    return 0
}

if [ "$lnl_mesa" -eq 1 ] && [ -f "$MINI" ] && [ ! -L "$MINI" ] && gpu_id=$(detect_intel_gpu_id); then
    if ! patch_minigbm_pci_id "$MINI" "$gpu_id"; then
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 8
    fi
fi

# Intel VPU/NPU (/dev/accel) permissions, tmpfiles, and minijail access
REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] && [ ! -L "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
[ -f "$REF_INIT" ] && [ ! -L "$REF_INIT" ] || REF_INIT=""
REF_UDEV="${ROOT}/lib/udev/rules.d/10-dm.rules"
[ -f "$REF_UDEV" ] && [ ! -L "$REF_UDEV" ] || REF_UDEV=""

if [ -d "${ROOT}/lib/udev/rules.d" ] && [ ! -L "${ROOT}/lib/udev/rules.d" ]; then
    [ ! -L "${ROOT}/lib/udev/rules.d/99-intel-vpu-accel.rules" ] || rm -f -- "${ROOT}/lib/udev/rules.d/99-intel-vpu-accel.rules"
    TMP_FILE=$(mktemp "${ROOT}/lib/udev/rules.d/.99-intel-vpu-accel.rules.tmp.XXXXXX")
    cat <<'UDEVEOF' > "$TMP_FILE"
SUBSYSTEM=="accel", KERNEL=="accel*", OWNER="root", GROUP="video", MODE="0660"
UDEVEOF
    chmod 0644 "$TMP_FILE"
    set_selinux_ctx "$TMP_FILE" "$REF_UDEV" "u:object_r:cros_system_file:s0"
    mv -f -- "$TMP_FILE" "${ROOT}/lib/udev/rules.d/99-intel-vpu-accel.rules"
    TMP_FILE=""
fi

if [ "$LIVE" -eq 1 ]; then
    for acc in /dev/accel/accel*; do
        [ -e "$acc" ] && [ ! -L "$acc" ] || continue
        chgrp video "$acc" 2>/dev/null || true
        chmod 0660 "$acc" 2>/dev/null || true
    done
fi

ML_SVC_CONF="${ROOT}/etc/init/ml-service.conf"
if [ -f "$ML_SVC_CONF" ] && [ ! -L "$ML_SVC_CONF" ] && ! awk '!/^[[:space:]]*#/ && /\/dev\/accel/ { f=1 } END { exit !f }' "$ML_SVC_CONF"; then
    TMP_FILE=$(mktemp "${ROOT}/etc/init/.ml-service.conf.tmp.XXXXXX")
    awk '
        !/^[[:space:]]*#/ && /TASK.*=.*mojo_service/ { in_mojo = 1 }
        in_mojo && /^[[:space:]]*exec[[:space:]]+minijail0/ && !done_accel {
            print "    if [ -d /dev/accel ]; then set -- \"$@\" -b /dev/accel,,1; fi"
            done_accel = 1
            in_mojo = 0
        }
        { print }
    ' "$ML_SVC_CONF" > "$TMP_FILE"
    chmod 0644 "$TMP_FILE"
    set_selinux_ctx "$TMP_FILE" "$REF_INIT" "u:object_r:cros_conf_file:s0"
    mv -f -- "$TMP_FILE" "$ML_SVC_CONF"
    TMP_FILE=""
fi

ML_CACHER_CONF="${ROOT}/usr/share/minijail/ml-core-cacher.conf"
if [ -f "$ML_CACHER_CONF" ] && [ ! -L "$ML_CACHER_CONF" ]; then
    if grep -q '^# -b /dev/dri -b /dev/accel,,1' "$ML_CACHER_CONF" || ! awk '!/^[[:space:]]*#/ && /\/dev\/accel/ { f=1 } END { exit !f }' "$ML_CACHER_CONF"; then
        TMP_FILE=$(mktemp "${ROOT}/usr/share/minijail/.ml-core-cacher.conf.tmp.XXXXXX")
        awk '
            /^# -b \/dev\/dri -b \/dev\/accel,,1/ { sub(/-b \/dev\/accel,,1 /, ""); sub(/ -b \/dev\/accel,,1/, ""); print; next }
            /^[[:space:]]*bind-mount[[:space:]]*=[[:space:]]*\/dev\/accel/ { have_accel = 1 }
            /^[[:space:]]*bind-mount[[:space:]]*=[[:space:]]*\/dev\/dri[[:space:]]*$/ {
                print
                if (!have_accel) {
                    print "bind-mount = /dev/accel,,1"
                    have_accel = 1
                }
                next
            }
            { print }
        ' "$ML_CACHER_CONF" > "$TMP_FILE"
        chmod 0644 "$TMP_FILE"
        set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_system_file:s0"
        mv -f -- "$TMP_FILE" "$ML_CACHER_CONF"
        TMP_FILE=""
    fi
fi

mkdir -p "${ROOT}/usr/lib/tmpfiles.d"
[ ! -L "${ROOT}/usr/lib/tmpfiles.d/99-brunch-accel.conf" ] || rm -f -- "${ROOT}/usr/lib/tmpfiles.d/99-brunch-accel.conf"
TMP_FILE=$(mktemp "${ROOT}/usr/lib/tmpfiles.d/.99-brunch-accel.conf.tmp.XXXXXX")
if printf 'd /dev/accel 0755 root root -\n' > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
    set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_system_file:s0"
    mv -f -- "$TMP_FILE" "${ROOT}/usr/lib/tmpfiles.d/99-brunch-accel.conf"
    TMP_FILE=""
else
    rm -f -- "$TMP_FILE"
    TMP_FILE=""
    mark_err 16
fi

exit "$ret"
