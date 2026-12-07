#!/bin/sh
# Configure Chromebook Plus features, NPU permissions (0660 root:video), and pure POSIX sh ELF64 patcher.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ "${1:-}" = "/" ]; then
    TARGET_ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
elif [ -n "${TARGET_ROOT:-}" ]; then
    TARGET_ROOT="${TARGET_ROOT%/}"
    if [ "$TARGET_ROOT" = "" ] || [ "$TARGET_ROOT" = "/" ]; then
        TARGET_ROOT=""
        LIVE="${BRUNCH_LIVE:-1}"
    else
        LIVE="${BRUNCH_LIVE:-0}"
    fi
elif [ -d /roota/opt/google/chrome ]; then
    TARGET_ROOT="/roota"
    LIVE="${BRUNCH_LIVE:-0}"
else
    TARGET_ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
fi
ROOT_DIR="${TARGET_ROOT:-/}"

MODE_ARG="${2:-${CBX_MODE:-all}}"
CONF="${TARGET_ROOT}/etc/chrome_dev.conf"
HELPER_SH="${TARGET_ROOT}/usr/sbin/brunch-cbx-patch"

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
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v chcon >/dev/null 2>&1; then
        chcon -h --reference="$ref" -- "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon -h -- "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr -h --only-values -n security.selinux -- "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            setfattr -h -n security.selinux -v "$ref_ctx" -- "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -h -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || true
    fi
    return 0
}

REF_INIT="${TARGET_ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] && [ ! -L "$REF_INIT" ] || REF_INIT="${TARGET_ROOT}/etc/init/ui.conf"
[ -f "$REF_INIT" ] && [ ! -L "$REF_INIT" ] || REF_INIT=""
REF_CONF="$REF_INIT"
REF_UDEV="${TARGET_ROOT}/lib/udev/rules.d/10-dm.rules"
[ -f "$REF_UDEV" ] && [ ! -L "$REF_UDEV" ] || REF_UDEV=""

if [ "$LIVE" -eq 1 ]; then
    mount -o remount,rw / 2>/dev/null || true
fi

rm -f -- \
    "${TARGET_ROOT}/etc/init/brunch-live-patch.conf" \
    "${TARGET_ROOT}/etc/init/brunch-cbx-dlc.conf" \
    "${TARGET_ROOT}/usr/sbin/brunch-cbx-patch.py"

for CONF_FILE in "$CONF" "${TARGET_ROOT}/var/brunch/chrome_dev.conf"; do
    if [ -f "$CONF_FILE" ] && [ ! -L "$CONF_FILE" ]; then
        c_dir=$(dirname -- "$CONF_FILE")
        c_base=$(basename -- "$CONF_FILE")
        TMP_FILE=$(mktemp "${c_dir}/.${c_base}.tmp.XXXXXX")
        awk '
            /^# --- CBX_PATCH_START ---$/ { skip = 1; next }
            /^# --- CBX_PATCH_END ---$/ { skip = 0; next }
            !skip { print }
        ' "$CONF_FILE" > "$TMP_FILE"
        if ! grep -q '^[[:space:]]*--disable-gpu-sandbox' "$TMP_FILE"; then
            printf '%s\n' '--disable-gpu-sandbox' >> "$TMP_FILE"
        fi
        cat <<'CBXEOF' >> "$TMP_FILE"
# --- CBX_PATCH_START ---
--feature-management-level=1
--feature-management-max-level=1
--feature-management-scope=1
--enable-gpu-rasterization
--enable-zero-copy
--ignore-gpu-blocklist
--enable-features=WebMachineLearningNeuralNetwork,CameraEffectsSupportedByHardware,FeatureManagement16Desks,FeatureManagementBorealis,FeatureManagementMahi,FeatureManagementDriveFsBulkPinning,FeatureManagementGameDashboardRecordGame,FeatureManagementOrca,FeatureManagementSeaPen,FeatureManagementTimeOfDayScreenSaver,FeatureManagementTimeOfDayWallpaper,FeatureManagementVideoConference,ICASupportedByHardware,OnDeviceSpeechRecognition,Conch
# --- CBX_PATCH_END ---
CBXEOF
        chmod 0644 "$TMP_FILE"
        mv -f -- "$TMP_FILE" "$CONF_FILE"
        TMP_FILE=""
        set_selinux_ctx "$CONF_FILE" "$REF_CONF" "u:object_r:cros_conf_file:s0"
        if [ "$CONF_FILE" = "$CONF" ] && [ -f "${TARGET_ROOT}/etc/init/ui.conf" ] && [ ! -L "${TARGET_ROOT}/etc/init/ui.conf" ] && \
           grep -qE '^[[:space:]]*"?--chrome-command=/opt/google/chrome/chrome' "${TARGET_ROOT}/etc/init/ui.conf" 2>/dev/null; then
            ui_flags=$(awk '
                /^[[:space:]]*(#|$)/ { next }
                { gsub(/\r/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
                !/^--[A-Za-z0-9_.,:=+@\/-]+$/ { next }
                /^--enable-features=/ { ef = (ef ? ef "," : "") substr($0, 19); next }
                /^--disable-features=/ { df = (df ? df "," : "") substr($0, 20); next }
                { out = (out ? out " " : "") $0 }
                END {
                    if (ef != "") out = (out ? out " " : "") "--enable-features=" ef
                    if (df != "") out = (out ? out " " : "") "--disable-features=" df
                    printf "%s", out
                }
            ' "$CONF")
            ui_repl="--chrome-command=/opt/google/chrome/chrome${ui_flags:+ ${ui_flags}}"
            TMP_FILE=$(mktemp "${TARGET_ROOT}/etc/init/.ui.conf.tmp.XXXXXX")
            if BRUNCH_UI_REPL="$ui_repl" awk '
                /^[[:space:]]*"?--chrome-command=\/opt\/google\/chrome\/chrome/ {
                    has_bs = ($0 ~ /\\[[:space:]]*$/)
                    printf "  \"%s\"%s\n", ENVIRON["BRUNCH_UI_REPL"], (has_bs ? " \\" : "")
                    next
                }
                { print }
            ' "${TARGET_ROOT}/etc/init/ui.conf" > "$TMP_FILE"; then
                cur_ui_h=$(sha256sum "${TARGET_ROOT}/etc/init/ui.conf" 2>/dev/null | awk '{print $1}' || true)
                new_ui_h=$(sha256sum "$TMP_FILE" 2>/dev/null | awk '{print $1}' || true)
                if [ -n "$new_ui_h" ] && [ "$cur_ui_h" != "$new_ui_h" ]; then
                    chmod 0644 "$TMP_FILE"
                    mv -f -- "$TMP_FILE" "${TARGET_ROOT}/etc/init/ui.conf"
                else
                    rm -f -- "$TMP_FILE"
                fi
                TMP_FILE=""
                set_selinux_ctx "${TARGET_ROOT}/etc/init/ui.conf" "$REF_INIT" "u:object_r:cros_conf_file:s0"
            else
                rm -f -- "$TMP_FILE"
                TMP_FILE=""
            fi
        fi
    fi
done

if [ -d "${TARGET_ROOT}/lib/udev/rules.d" ] && [ ! -L "${TARGET_ROOT}/lib/udev/rules.d" ]; then
    [ ! -L "${TARGET_ROOT}/lib/udev/rules.d/99-intel-vpu-accel.rules" ] || rm -f -- "${TARGET_ROOT}/lib/udev/rules.d/99-intel-vpu-accel.rules"
    TMP_FILE=$(mktemp "${TARGET_ROOT}/lib/udev/rules.d/.99-intel-vpu-accel.rules.tmp.XXXXXX")
    cat <<'UDEVEOF' > "$TMP_FILE"
SUBSYSTEM=="accel", KERNEL=="accel*", OWNER="root", GROUP="video", MODE="0660"
UDEVEOF
    chmod 0644 "$TMP_FILE"
    mv -f -- "$TMP_FILE" "${TARGET_ROOT}/lib/udev/rules.d/99-intel-vpu-accel.rules"
    TMP_FILE=""
    set_selinux_ctx "${TARGET_ROOT}/lib/udev/rules.d/99-intel-vpu-accel.rules" "$REF_UDEV" "u:object_r:cros_system_file:s0"
fi

if [ "$LIVE" -eq 1 ]; then
    for acc in /dev/accel/accel*; do
        [ -e "$acc" ] && [ ! -L "$acc" ] || continue
        chgrp video "$acc" 2>/dev/null || true
        chmod 0660 "$acc" 2>/dev/null || true
    done
fi

for SANDBOX_CONF in "${TARGET_ROOT}/etc/init/cros-camera.conf"; do
    if [ -f "$SANDBOX_CONF" ] && [ ! -L "$SANDBOX_CONF" ] && ! awk '!/^[[:space:]]*#/ && /\/dev\/accel/ { f=1 } END { exit !f }' "$SANDBOX_CONF"; then
        s_dir=$(dirname -- "$SANDBOX_CONF")
        s_base=$(basename -- "$SANDBOX_CONF")
        TMP_FILE=$(mktemp "${s_dir}/.${s_base}.tmp.XXXXXX")
        awk '!/^[[:space:]]*#/ { gsub(/-b \/dev\/dri/, "-b /dev/dri -b /dev/accel,,1") } { print }' "$SANDBOX_CONF" > "$TMP_FILE"
        cur_sc_h=$(sha256sum "$SANDBOX_CONF" 2>/dev/null | awk '{print $1}' || true)
        new_sc_h=$(sha256sum "$TMP_FILE" 2>/dev/null | awk '{print $1}' || true)
        if [ -n "$new_sc_h" ] && [ "$cur_sc_h" != "$new_sc_h" ]; then
            chmod 0644 "$TMP_FILE"
            mv -f -- "$TMP_FILE" "$SANDBOX_CONF"
        else
            rm -f -- "$TMP_FILE"
        fi
        TMP_FILE=""
        set_selinux_ctx "$SANDBOX_CONF" "$REF_INIT" "u:object_r:cros_conf_file:s0"
    fi
done

ML_SVC_CONF="${TARGET_ROOT}/etc/init/ml-service.conf"
if [ -f "$ML_SVC_CONF" ] && [ ! -L "$ML_SVC_CONF" ] && ! awk '!/^[[:space:]]*#/ && /\/dev\/accel/ { f=1 } END { exit !f }' "$ML_SVC_CONF"; then
    TMP_FILE=$(mktemp "${TARGET_ROOT}/etc/init/.ml-service.conf.tmp.XXXXXX")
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
    mv -f -- "$TMP_FILE" "$ML_SVC_CONF"
    TMP_FILE=""
    set_selinux_ctx "$ML_SVC_CONF" "$REF_INIT" "u:object_r:cros_conf_file:s0"
fi

ML_CACHER_CONF="${TARGET_ROOT}/usr/share/minijail/ml-core-cacher.conf"
if [ -f "$ML_CACHER_CONF" ] && [ ! -L "$ML_CACHER_CONF" ]; then
    if grep -q '^# -b /dev/dri -b /dev/accel,,1' "$ML_CACHER_CONF" || ! awk '!/^[[:space:]]*#/ && /\/dev\/accel/ { f=1 } END { exit !f }' "$ML_CACHER_CONF"; then
        TMP_FILE=$(mktemp "${TARGET_ROOT}/usr/share/minijail/.ml-core-cacher.conf.tmp.XXXXXX")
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
        mv -f "$TMP_FILE" "$ML_CACHER_CONF"
        TMP_FILE=""
        set_selinux_ctx "$ML_CACHER_CONF" "" "u:object_r:cros_system_file:s0"
    fi
fi

mkdir -p "${TARGET_ROOT}/usr/lib/tmpfiles.d"
[ ! -L "${TARGET_ROOT}/usr/lib/tmpfiles.d/99-brunch-accel.conf" ] || rm -f -- "${TARGET_ROOT}/usr/lib/tmpfiles.d/99-brunch-accel.conf"
TMP_FILE=$(mktemp "${TARGET_ROOT}/usr/lib/tmpfiles.d/.99-brunch-accel.conf.tmp.XXXXXX")
if printf 'd /dev/accel 0755 root root -\n' > "$TMP_FILE" && chmod 0644 "$TMP_FILE" && mv -f -- "$TMP_FILE" "${TARGET_ROOT}/usr/lib/tmpfiles.d/99-brunch-accel.conf"; then
    TMP_FILE=""
    set_selinux_ctx "${TARGET_ROOT}/usr/lib/tmpfiles.d/99-brunch-accel.conf" "" "u:object_r:cros_system_file:s0"
else
    rm -f -- "$TMP_FILE"
    TMP_FILE=""
fi

mkdir -p "${TARGET_ROOT}/usr/sbin"
[ ! -L "$HELPER_SH" ] || rm -f -- "$HELPER_SH"
TMP_FILE=$(mktemp "${TARGET_ROOT}/usr/sbin/.brunch-cbx-patch.tmp.XXXXXX")
if cat <<'PATCH_EOF' > "$TMP_FILE" && chmod 0755 "$TMP_FILE" && mv -f -- "$TMP_FILE" "$HELPER_SH"
#!/bin/sh
# Pure POSIX sh ELF64 patcher for libsegmentation.so and chrome kBadFlags / WebNN.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

CBX_ROOT="${CBX_TARGET_ROOT:-}"
CBX_ROOT="${CBX_ROOT%/}"
[ "$CBX_ROOT" = "/" ] && CBX_ROOT=""

FORCE_PATCH=0
MODE="all"
for _arg in "$@"; do
    case "$_arg" in
        --force) FORCE_PATCH=1 ;;
        all|seg_only|chrome_only) MODE="$_arg" ;;
    esac
done
STAMP_FILE="${CBX_ROOT}/etc/.brunch-cbx-patch.stamp"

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

find_cstring_offsets() {
    bin_path="$1"
    needle="$2"
    grep_bin=""
    for cand in "${CBX_ROOT}/bin/grep" /bin/grep /usr/bin/grep; do
        [ -x "$cand" ] || continue
        if [ "$(printf 'ab\n' | LC_ALL=C "$cand" -Fabo -- 'b' 2>/dev/null || true)" = "1:b" ]; then
            grep_bin="$cand"
            break
        fi
    done
    if [ -n "$grep_bin" ]; then
        LC_ALL=C "$grep_bin" -Fabo -- "$needle" "$bin_path" 2>/dev/null | cut -d: -f1 || true
        return 0
    fi
    LC_ALL=C tr '\000\012' '\012 ' < "$bin_path" | LC_ALL=C PAT="$needle" awk '
        BEGIN { off = 0; pat = ENVIRON["PAT"]; plen = length(pat) }
        {
            idx = index($0, pat)
            if (idx > 0) {
                cur = $0
                pos = 0
                while ((p = index(cur, pat)) > 0) {
                    printf "%.0f\n", off + pos + p - 1
                    pos += p + plen - 1
                    cur = substr(cur, p + plen)
                }
            }
            off += length($0) + 1
        }
    ' || true
    return 0
}

patch_libsegmentation() {
    seg_path="$1"
    [ -f "$seg_path" ] && [ ! -L "$seg_path" ] || return 1

    plan=$(od -v -An -tu1 -w16 "$seg_path" | awk '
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

parse_pt_loads() {
    dd if="$1" bs=16384 count=1 2>/dev/null | od -v -An -tu1 -w16 | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u16(o) { return b[o] + b[o + 1] * 256 }
        function u32(o) { return b[o] + b[o + 1] * 256 + b[o + 2] * 65536 + b[o + 3] * 16777216 }
        function u64(o) { return u32(o) + u32(o + 4) * 4294967296 }
        END {
            if (n < 64 || b[0] != 127 || b[1] != 69 || b[2] != 76 || b[3] != 70 || b[4] != 2 || b[5] != 1 || u16(18) != 62) exit 1
            phoff = u64(32); phent = u16(54); phnum = u16(56)
            if (phent < 56) exit 1
            for (i = 0; i < phnum; i++) {
                o = phoff + i * phent
                if (o + phent > n) break
                if (u32(o) == 1) {
                    printf "%.0f %.0f %.0f %.0f\n", u32(o + 4), u64(o + 8), u64(o + 32), u64(o + 16)
                }
            }
        }
    '
}

foff_to_hex_vas() {
    foff="$1"
    pt_lines="$2"
    printf '%s\n' "$pt_lines" | awk -v foff="$foff" '
        function hex64(v,    hi, lo) {
            hi = int(v / 4294967296)
            lo = v - hi * 4294967296
            return sprintf("%08x%08x", hi, lo)
        }
        {
            po = $2 + 0; pf = $3 + 0; pv = $4 + 0
            if (foff >= po && foff < po + pf) {
                print hex64(pv + (foff - po))
            }
        }
    '
}

hex_va_to_foff() {
    hex_va="$1"
    pt_lines="$2"
    printf '%s\n' "$pt_lines" | awk -v hva="$hex_va" '
        function parse_hex(s,    i, c, v, k) {
            s = tolower(s)
            v = 0
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                k = index("0123456789abcdef", c) - 1
                if (k < 0) return -1
                v = v * 16 + k
            }
            return v
        }
        BEGIN { va = parse_hex(hva) }
        {
            if (va < 0) next
            po = $2 + 0; pf = $3 + 0; pv = $4 + 0
            if (va >= pv && va < pv + pf) {
                printf "%.0f\n", po + (va - pv)
                exit 0
            }
        }
    '
}

hex64_add1() {
    awk -v hva="$1" '
        function hex64(v,    hi, lo) {
            hi = int(v / 4294967296)
            lo = v - hi * 4294967296
            return sprintf("%08x%08x", hi, lo)
        }
        BEGIN {
            s = tolower(hva); v = 0
            for (i = 1; i <= length(s); i++) {
                k = index("0123456789abcdef", substr(s, i, 1)) - 1
                v = v * 16 + k
            }
            print hex64(v + 1)
        }
    '
}

read_cstring_at_va() {
    chrome_bin="$1"
    pt_lines="$2"
    hex_va="$3"
    foff=$(hex_va_to_foff "$hex_va" "$pt_lines")
    [ -n "$foff" ] || return 0
    dd if="$chrome_bin" bs=1 skip="$foff" count=128 2>/dev/null | od -v -An -tu1 -w16 | awk '
        {
            for (i = 1; i <= NF; i++) {
                c = $i + 0
                if (c == 0) {
                    if (len > 0) print out
                    exit 0
                }
                if (c < 32 || c >= 127) exit 0
                out = out sprintf("%c", c)
                len++
            }
        }
    '
    return 0
}

scan_segments_with_neighbors() {
    chrome_bin="$1"
    pt_lines="$2"
    targets_csv="$3"

    scan_pts=$(printf '%s\n' "$pt_lines" | awk '{ if (int($1 / 2) % 2 == 1) print }')
    [ -n "$scan_pts" ] || scan_pts="$pt_lines"

    printf '%s\n' "$scan_pts" | while read -r _pfl po pf _pv; do
        [ -n "${po:-}" ] || continue
        skip_blk=$(( po / 4096 ))
        base_off=$(( skip_blk * 4096 ))
        end_blk=$(( (po + pf + 4095) / 4096 ))
        cnt=$(( end_blk - skip_blk ))
        dd if="$chrome_bin" bs=4096 skip="$skip_blk" count="$cnt" 2>/dev/null | \
        od -v -An -tx8 -w8 | \
        BASE_OFF="$base_off" TCSV="$targets_csv" awk '
            BEGIN {
                base = ENVIRON["BASE_OFF"] + 0
                nt = split(ENVIRON["TCSV"], arr, ",")
                for (i = 1; i <= nt; i++) {
                    if (arr[i] != "") tgt[tolower(arr[i])] = 1
                }
            }
            {
                val = tolower($1)
                idx = NR - 1
                ring[idx % 25] = val
                if (idx >= 12) {
                    cidx = idx - 12
                    cval = ring[cidx % 25]
                    if (cval in tgt) {
                        out = sprintf("%.0f %s", base + cidx * 8, cval)
                        for (d = -12; d <= 12; d++) {
                            if (d == 0) continue
                            nidx = cidx + d
                            if (nidx >= 0 && nidx <= idx) {
                                out = out " " ring[nidx % 25]
                            }
                        }
                        print out
                    }
                }
            }
            END {
                if (NR > 0) {
                    start_c = (idx >= 12) ? (idx - 11) : 0
                    for (cidx = start_c; cidx <= idx; cidx++) {
                        cval = ring[cidx % 25]
                        if (cval in tgt) {
                            out = sprintf("%.0f %s", base + cidx * 8, cval)
                            for (d = -12; d <= 12; d++) {
                                if (d == 0) continue
                                nidx = cidx + d
                                if (nidx >= 0 && nidx <= idx) {
                                    out = out " " ring[nidx % 25]
                                }
                            }
                            print out
                        }
                    }
                }
            }
        '
    done
    return 0
}

write_le64() {
    target_bin="$1"
    pos="$2"
    hex_va="$3"
    oct_seq=$(HVA="$hex_va" awk '
        BEGIN {
            s = tolower(ENVIRON["HVA"])
            while (length(s) < 16) s = "0" s
            out = ""
            for (i = 15; i >= 1; i -= 2) {
                hi = index("0123456789abcdef", substr(s, i, 1)) - 1
                lo = index("0123456789abcdef", substr(s, i + 1, 1)) - 1
                val = hi * 16 + lo
                out = out sprintf("\\0%03o", val)
            }
            print out
        }
    ')
    err_msg=$(printf '%b' "$oct_seq" | dd of="$target_bin" bs=1 seek="$pos" count=8 conv=notrunc 2>&1) || {
        case "$err_msg" in
            *"Text file busy"*|*"ETXTBSY"*) return 2 ;;
            *) printf '%s\n' "$err_msg" >&2; return 1 ;;
        esac
    }
    return 0
}

patch_chrome_kbadflags() {
    chrome_path="$1"
    [ -f "$chrome_path" ] && [ ! -L "$chrome_path" ] || return 1

    pt_lines=$(parse_pt_loads "$chrome_path") || return 1
    [ -n "$pt_lines" ] || return 1

    set -f
    old_ifs=$IFS

    gpu_hits=$(find_cstring_offsets "$chrome_path" "disable-gpu-sandbox")
    gpu_base_vas=""
    gpu_scan_vas=""
    for foff in $gpu_hits; do
        case "$foff" in
            ''|*[!0-9]*) continue ;;
        esac
        after_b=$(dd if="$chrome_path" bs=1 skip=$((foff + 19)) count=1 2>/dev/null | od -An -tu1 | tr -d ' \t\r\n')
        [ "$after_b" = "0" ] || continue
        if [ "$foff" -gt 0 ]; then
            prev_b=$(dd if="$chrome_path" bs=1 skip=$((foff - 1)) count=1 2>/dev/null | od -An -tu1 | tr -d ' \t\r\n')
            [ "$prev_b" = "0" ] || [ "$prev_b" = "45" ] || continue
        fi
        for hva in $(foff_to_hex_vas "$foff" "$pt_lines"); do
            hva1=$(hex64_add1 "$hva")
            gpu_base_vas="${gpu_base_vas:+${gpu_base_vas},}${hva}"
            gpu_scan_vas="${gpu_scan_vas:+${gpu_scan_vas},}${hva},${hva1}"
        done
    done

    if [ -z "$gpu_scan_vas" ]; then
        set +f
        printf 'chrome: no switch tables referencing disable-gpu-sandbox found\n'
        return 1
    fi

    gpu_candidates=$(scan_segments_with_neighbors "$chrome_path" "$pt_lines" "$gpu_scan_vas")
    if [ -z "$gpu_candidates" ]; then
        set +f
        printf 'chrome: no switch tables referencing disable-gpu-sandbox found\n'
        return 1
    fi

    classified_gpu=""
    has_kbad_marker=0
    max_pos=0

    IFS='
'
    for cand in $gpu_candidates; do
        IFS=$old_ifs
        set -- $cand
        pos="$1"
        cur_va="$2"
        shift 2

        matched_kbad=0
        matched_seccomp=0
        for nva in "$@"; do
            s=$(read_cstring_at_va "$chrome_path" "$pt_lines" "$nva")
            [ -n "$s" ] || continue
            case "$s" in
                disable-seccomp-filter-sandbox) matched_seccomp=1 ;;
                ignore-certificate-errors-spki-list|disable-web-security|disable-setuid-sandbox|extensions-on-chrome-urls|translate-security-origin|unsafely-treat-insecure-origin-as-secure)
                    matched_kbad=1
                    ;;
            esac
        done
        if [ "$matched_seccomp" -eq 1 ] || [ "$matched_kbad" -eq 1 ]; then
            if [ "$matched_kbad" -eq 1 ]; then has_kbad_marker=1; fi
            if [ "$pos" -gt "$max_pos" ]; then max_pos="$pos"; fi
            classified_gpu="${classified_gpu}${pos} ${cur_va} ${matched_kbad}
"
        fi
        IFS='
'
    done
    IFS=$old_ifs

    if [ -z "$classified_gpu" ]; then
        set +f
        printf 'chrome: no switch tables referencing disable-gpu-sandbox found\n'
        return 1
    fi

    writes=""
    base_gpu_va=$(printf '%s' "$gpu_base_vas" | cut -d, -f1)

    IFS='
'
    for line in $classified_gpu; do
        IFS=$old_ifs
        set -- $line
        pos="$1"; cur_va="$2"; is_kbad="$3"
        va_gpu="$base_gpu_va"
        for g in $(printf '%s' "$gpu_base_vas" | tr ',' ' '); do
            g1=$(hex64_add1 "$g")
            if [ "$cur_va" = "$g" ] || [ "$cur_va" = "$g1" ]; then
                va_gpu="$g"
                break
            fi
        done
        va_gpu_shift=$(hex64_add1 "$va_gpu")
        if [ "$is_kbad" -eq 1 ] || { [ "$has_kbad_marker" -eq 0 ] && [ "$pos" -eq "$max_pos" ]; }; then
            tgt_va="$va_gpu_shift"
            role="kBadFlags_SHIFT"
        else
            tgt_va="$va_gpu"
            role="GpuProcessHost_KEEP_INTACT"
        fi
        printf 'chrome: [%s] at 0x%x: cur=0x%s -> target=0x%s\n' "$role" "$pos" "$cur_va" "$tgt_va"
        writes="${writes}${pos} ${cur_va} ${tgt_va} ${role}
"
        IFS='
'
    done
    IFS=$old_ifs

    webnn_hits=$(find_cstring_offsets "$chrome_path" "WebMachineLearningNeuralNetwork")
    webnn_str_vas=""
    for foff in $webnn_hits; do
        case "$foff" in
            ''|*[!0-9]*) continue ;;
        esac
        after_b=$(dd if="$chrome_path" bs=1 skip=$((foff + 31)) count=1 2>/dev/null | od -An -tu1 | tr -d ' \t\r\n')
        [ "$after_b" = "0" ] || continue
        for hva in $(foff_to_hex_vas "$foff" "$pt_lines"); do
            webnn_str_vas="${webnn_str_vas:+${webnn_str_vas},}${hva}"
        done
    done

    webnn_struct_vas=""
    if [ -n "$webnn_str_vas" ]; then
        struct_cands=$(scan_segments_with_neighbors "$chrome_path" "$pt_lines" "$webnn_str_vas")
        IFS='
'
        for sc in $struct_cands; do
            IFS=$old_ifs
            set -- $sc
            spos="$1"
            def_st=$(dd if="$chrome_path" bs=1 skip=$((spos + 8)) count=4 2>/dev/null | od -An -tu4 | tr -d ' \t\r\n')
            if [ "$def_st" = "0" ] || [ "$def_st" = "1" ]; then
                for sva in $(foff_to_hex_vas "$spos" "$pt_lines"); do
                    webnn_struct_vas="${webnn_struct_vas:+${webnn_struct_vas},}${sva}"
                done
            fi
            IFS='
'
        done
        IFS=$old_ifs
    fi

    feat_found=0
    if [ -n "$webnn_struct_vas" ]; then
        feat_cands=$(scan_segments_with_neighbors "$chrome_path" "$pt_lines" "$webnn_struct_vas")
        IFS='
'
        for fc in $feat_cands; do
            IFS=$old_ifs
            set -- $fc
            fpos="$1"; cur_fva="$2"
            shift 2
            donor_name=""
            donor_va=""
            for nfva in "$@"; do
                nffoff=$(hex_va_to_foff "$nfva" "$pt_lines")
                [ -n "$nffoff" ] || continue
                info=$(dd if="$chrome_path" bs=1 skip="$nffoff" count=12 2>/dev/null | od -v -An -tx8 -w8 | head -n 1 || true)
                f_str_va=$(printf '%s' "$info" | tr -d ' \t\r\n')
                f_def=$(dd if="$chrome_path" bs=1 skip=$((nffoff + 8)) count=4 2>/dev/null | od -An -tu4 | tr -d ' \t\r\n')
                [ "$f_def" = "0" ] || [ "$f_def" = "1" ] || continue
                fname=$(read_cstring_at_va "$chrome_path" "$pt_lines" "$f_str_va")
                case "$fname" in
                    IsolatedWebAppDevMode|BypassPepcSecurityForTesting|TestRootStore|UnsafeUnboundedElementOnTheOpenWeb|WebGPUDeveloperFeatures|ExperimentalWebAssembly|EnableWebAssemblyLazyCompilation|OriginTrials|SafeBrowsingSkipSubresources)
                        if [ -z "$donor_name" ] || awk -v a="$fname" -v b="$donor_name" 'BEGIN { exit !(a <= b) }'; then
                            donor_name="$fname"
                            donor_va="$nfva"
                        fi
                        ;;
                esac
            done
            if [ -n "$donor_va" ]; then
                feat_found=1
                role="kBadFeatureFlags_REPLACE_WITH_${donor_name}"
                printf 'chrome: [%s] at 0x%x: cur=0x%s -> target=0x%s\n' "$role" "$fpos" "$cur_fva" "$donor_va"
                writes="${writes}${fpos} ${cur_fva} ${donor_va} ${role}
"
            fi
            IFS='
'
        done
        IFS=$old_ifs
    fi

    if [ "$feat_found" -eq 0 ]; then
        printf 'chrome: kBadFeatureFlagsInAboutFlags entry for WebNN already patched or not found\n'
    fi

    need_write=0
    IFS='
'
    for wline in $writes; do
        IFS=$old_ifs
        set -- $wline
        if [ "$2" != "$3" ]; then
            need_write=1
            break
        fi
        IFS='
'
    done
    IFS=$old_ifs

    if [ "$need_write" -eq 0 ]; then
        set +f
        printf 'chrome: all slots already in desired state\n'
        return 0
    fi

    IFS='
'
    for wline in $writes; do
        IFS=$old_ifs
        set -- $wline
        wpos="$1"; wcur="$2"; wtgt="$3"; wrole="$4"
        if [ "$wcur" != "$wtgt" ]; then
            rc=0
            write_le64 "$chrome_path" "$wpos" "$wtgt" || rc=$?
            if [ "$rc" -eq 2 ]; then
                set +f
                CHROME_DEFERRED=1
                printf 'chrome: busy (ETXTBSY); will be updated by brunch-pre-ui.conf before UI starts\n'
                return 0
            elif [ "$rc" -ne 0 ]; then
                set +f
                return 1
            fi
            printf 'chrome: updated [%s] at 0x%x (0x%s -> 0x%s)\n' "$wrole" "$wpos" "$wcur" "$wtgt"
        fi
        IFS='
'
    done
    IFS=$old_ifs
    set +f

    return 0
}

get_cbx_stamp() {
    stat -c '%n:%d:%i:%s:%Y' "${CBX_ROOT}/usr/lib64/libsegmentation.so" "${CBX_ROOT}/opt/google/chrome/chrome" 2>/dev/null || true
}

if [ "$MODE" = "all" ] && [ "$FORCE_PATCH" -eq 0 ] && [ -f "$STAMP_FILE" ] && [ ! -L "$STAMP_FILE" ]; then
    _st_uid=$(stat -c '%u' -- "$STAMP_FILE" 2>/dev/null || printf '')
    if [ "$_st_uid" = "0" ]; then
        _cur_st=$(get_cbx_stamp)
        _sav_st=$(cat "$STAMP_FILE" 2>/dev/null || true)
        if [ -n "$_cur_st" ] && [ "$_cur_st" = "$_sav_st" ]; then
            printf 'Segmentation patched: libsegmentation=True (cached)\n'
            printf 'Chrome kBadFlags patched: True (cached)\n'
            exit 0
        fi
    fi
fi

if [ -z "$CBX_ROOT" ]; then
    mount -o remount,rw / 2>/dev/null || true
fi

SEG_OK=0
CHROME_DEFERRED=0

if [ "$MODE" = "all" ] || [ "$MODE" = "seg_only" ]; then
    if patch_libsegmentation "${CBX_ROOT}/usr/lib64/libsegmentation.so"; then
        SEG_OK=1
        printf 'Segmentation patched: libsegmentation=True\n'
    else
        printf 'Segmentation patched: libsegmentation=False\n'
    fi
fi

if [ "$MODE" = "all" ] || [ "$MODE" = "chrome_only" ]; then
    if patch_chrome_kbadflags "${CBX_ROOT}/opt/google/chrome/chrome"; then
        if [ "$CHROME_DEFERRED" -eq 1 ]; then
            printf 'Chrome kBadFlags patched: Deferred (ETXTBSY; pending pre-UI)\n'
        else
            printf 'Chrome kBadFlags patched: True\n'
        fi
    else
        printf 'Chrome kBadFlags patched: False\n' >&2
        exit 1
    fi
fi

if [ "$CHROME_DEFERRED" -eq 1 ] && [ -f "$STAMP_FILE" ] && [ ! -L "$STAMP_FILE" ]; then
    rm -f -- "$STAMP_FILE" 2>/dev/null || true
fi

if [ "$MODE" = "all" ] && [ "$SEG_OK" -eq 1 ] && [ "$CHROME_DEFERRED" -eq 0 ] && [ ! -L "$STAMP_FILE" ]; then
    _new_st=$(get_cbx_stamp)
    if [ -n "$_new_st" ]; then
        WORK_TMP=$(mktemp "${CBX_ROOT}/etc/.brunch-cbx-patch.stamp.tmp.XXXXXX")
        printf '%s\n' "$_new_st" > "$WORK_TMP"
        chown 0:0 "$WORK_TMP" 2>/dev/null || true
        chmod 0600 "$WORK_TMP"
        mv -f -- "$WORK_TMP" "$STAMP_FILE"
        WORK_TMP=""
        copy_selinux_attr "${CBX_ROOT}/etc/init/ui.conf" "$STAMP_FILE" "u:object_r:cros_conf_file:s0"
    fi
fi
exit 0
PATCH_EOF
then
    TMP_FILE=""
    set_selinux_ctx "$HELPER_SH" "" "u:object_r:cros_unconfined_exec:s0"
else
    mark_err 1
fi

if [ -d "${TARGET_ROOT}/etc/init" ]; then
    [ ! -L "${TARGET_ROOT}/etc/init/brunch-pre-ui.conf" ] || rm -f -- "${TARGET_ROOT}/etc/init/brunch-pre-ui.conf"
    TMP_FILE=$(mktemp "${TARGET_ROOT}/etc/init/.brunch-pre-ui.conf.tmp.XXXXXX")
    if cat <<'PREUIEOF' > "$TMP_FILE" && chmod 0644 "$TMP_FILE" && mv -f -- "$TMP_FILE" "${TARGET_ROOT}/etc/init/brunch-pre-ui.conf"
description "Ensure Chrome kBadFlags and libsegmentation are patched before Chrome starts"
start on starting ui
task
script
    umask 077
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    for acc in /dev/accel/accel*; do
        [ -e "$acc" ] && [ ! -L "$acc" ] || continue
        chgrp video "$acc" 2>/dev/null || true
        chmod 0660 "$acc" 2>/dev/null || true
    done
    if [ -x /usr/sbin/brunch-cbx-patch ] && [ ! -L /usr/sbin/brunch-cbx-patch ]; then
        (set -o pipefail) 2>/dev/null && set -o pipefail
        if [ -L /var/log/brunch ]; then
            exit 1
        fi
        mkdir -p -m 0700 /var/log/brunch
        chown 0:0 /var/log/brunch 2>/dev/null || true
        chmod 0700 /var/log/brunch 2>/dev/null || true
        if [ -f /var/log/brunch_chrome_patch.log ] && [ ! -L /var/log/brunch_chrome_patch.log ]; then
            rm -f -- /var/log/brunch_chrome_patch.log 2>/dev/null || true
        fi
        if [ -L /var/log/brunch/brunch_chrome_patch.log ]; then
            rm -f -- /var/log/brunch/brunch_chrome_patch.log
        fi
        /usr/sbin/brunch-cbx-patch all >/var/log/brunch/brunch_chrome_patch.log 2>&1 || true
        chmod 0600 /var/log/brunch/brunch_chrome_patch.log 2>/dev/null || true
    fi
end script
PREUIEOF
    then
        TMP_FILE=""
        set_selinux_ctx "${TARGET_ROOT}/etc/init/brunch-pre-ui.conf" "$REF_INIT" "u:object_r:cros_conf_file:s0"
    else
        mark_err 2
    fi
fi

if [ -x "$HELPER_SH" ] && [ -f "${TARGET_ROOT}/opt/google/chrome/chrome" ]; then
    if ! CBX_TARGET_ROOT="$ROOT_DIR" "$HELPER_SH" "$MODE_ARG"; then
        mark_err 4
    fi
fi

exit "$ret"
