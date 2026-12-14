#!/bin/sh

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [ -d /rootc/patches ]; then ROOTC=/rootc; else ROOTC=/mnt/a; fi
for trusted in "$ROOTC" "$ROOTC/patches" "$ROOTC/patches/lib" "$ROOTC/patches/lib/common.inc"; do
    [ ! -L "$trusted" ] && case "$(stat -c '%u:%g:%a' "$trusted")" in 0:0:755|0:0:700|0:0:644) true ;; *) false ;; esac ||
        { echo "Untrusted patch path $trusted" >&2; exit 1; }
done
. "$ROOTC/patches/lib/common.inc" || exit 1

KMSG_DEV="${BRUNCH_KMSG:-/dev/kmsg}"
OPTIONS="${1:-}"

log_kmsg() {
    if [ -w "$KMSG_DEV" ]; then
        printf '%s\n' "$1" > "$KMSG_DEV" 2>/dev/null || true
    fi
    return 0
}

# No PCI ID proves that a seccomp bypass is necessary or safe.
if has_opt arcvm_seccomp; then
    echo "58: arcvm_seccomp requested a sandbox bypass. Remove that obsolete option." >&2
    exit 8
fi
vm=$ROOT/usr/bin/crosvm
if [ -e "$vm" ] || [ -L "$vm" ]; then
    [ -f "$vm" ] && [ ! -L "$vm" ] && [ -x "$vm" ] &&
        [ "$(od -An -N4 -tx1 "$vm" | tr -d '[:space:]')" = 7f454c46 ] ||
        { echo '58: expected native crosvm. Rebuild from a clean recovery.' >&2; exit 8; }
    log_kmsg "brunch: native crosvm retained. Other GPU combinations unverified."
fi

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_WRAP=""
cleanup() { [ -n "${TMP_WRAP:-}" ] && rm -f -- "$TMP_WRAP" || true; }
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

mkdir -p "${ROOT}/usr/lib/tmpfiles.d"
TMP_WRAP=$(mktemp "${ROOT}/usr/lib/tmpfiles.d/.99-cros-media-dirs.conf.tmp.XXXXXX")
if cat > "$TMP_WRAP" <<'MEDIAEOF' && chmod 0644 "$TMP_WRAP"
d /media/removable 0755 root root -
d /media/archive 0755 cros-disks cros-disks -
d /media/fuse 0755 root root -
d /var/lib/ml_core/stable_delegate_cache 2775 ml-core ml-core -
MEDIAEOF
then
    set_selinux_ctx "$TMP_WRAP" "${ROOT}/usr/lib/tmpfiles.d/chromeos.conf" "u:object_r:cros_system_file:s0"
    mv -f -- "$TMP_WRAP" "${ROOT}/usr/lib/tmpfiles.d/99-cros-media-dirs.conf"
    TMP_WRAP=""
else
    rm -f -- "$TMP_WRAP"
    TMP_WRAP=""
    mark_err 16
fi

if [ "$LIVE" -eq 1 ] && [ -d /media ] && [ ! -L /media ]; then
    mkdir -p -m 0755 -- /media/removable /media/archive /media/fuse
    chown 0:0 -- /media/removable /media/fuse
    chmod 0755 -- /media/removable /media/archive /media/fuse
    if id cros-disks >/dev/null 2>&1; then
        chown cros-disks:cros-disks -- /media/archive
    else
        chown 0:0 -- /media/archive
    fi
fi

mkdir -p "${ROOT}/usr/sbin"
TMP_WRAP=$(mktemp "${ROOT}/usr/sbin/.brunch-boot-nvme.XXXXXXXX")
cat > "$TMP_WRAP" <<'NVME_HELPER'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
disk=$(rootdev -d) || exit 1
node=$(readlink -f "/sys/class/block/${disk##*/}") || exit 1
if [ -d "$node/loop" ]; then
    backing=$(losetup -n -O BACK-MAJ:MIN "$disk") || exit 1
    backing=$(printf '%s' "$backing" | tr -d '[:space:]')
    case "$backing" in ''|*[!0-9:]*|:*|*:) exit 1 ;; esac
    node=$(readlink -f "/sys/dev/block/$backing") || exit 1
fi
[ ! -f "$node/partition" ] || node=${node%/*}
[ -r "$node/device/transport" ] && [ "$(cat "$node/device/transport")" = pcie ] || exit 1
[ "$(cat "$node/removable")" = 0 ] || exit 1
if [ "$#" -gt 0 ]; then
    case "$1" in ''|*[!a-zA-Z0-9_-]*) exit 1 ;; esac
    candidate=$(readlink -f "/sys/class/block/$1") || exit 1
    [ ! -f "$candidate/partition" ] || candidate=${candidate%/*}
    [ "$candidate" = "$node" ] || exit 1
fi
printf '%s\n' "${node##*/}"
NVME_HELPER
chmod 0755 "$TMP_WRAP"
set_selinux_ctx "$TMP_WRAP" "${ROOT}/usr/bin/rootdev" "u:object_r:cros_system_file:s0"
mv -f -- "$TMP_WRAP" "${ROOT}/usr/sbin/brunch-boot-nvme"
TMP_WRAP=""

mkdir -p "${ROOT}/etc/udev/rules.d"
TMP_WRAP=$(mktemp "${ROOT}/etc/udev/rules.d/.99-hide-internal-nvme.rules.tmp.XXXXXX")
if cat > "$TMP_WRAP" <<'NVMEEOF' && chmod 0644 "$TMP_WRAP"
SUBSYSTEM=="block", SUBSYSTEMS=="usb", GOTO="hide_internal_nvme_end"
SUBSYSTEM=="block", ENV{ID_BUS}=="usb", GOTO="hide_internal_nvme_end"

SUBSYSTEM=="block", SUBSYSTEMS=="thunderbolt", GOTO="hide_internal_nvme_end"
SUBSYSTEM=="block", ATTRS{external_facing}=="1", GOTO="hide_internal_nvme_end"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="nvme*", SUBSYSTEMS=="pci", PROGRAM=="/usr/sbin/brunch-boot-nvme %k", ENV{UDISKS_PRESENTATION_HIDE}="1", ENV{UDISKS_IGNORE}="1"

LABEL="hide_internal_nvme_end"
NVMEEOF
then
    set_selinux_ctx "$TMP_WRAP" "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"
    mv -f -- "$TMP_WRAP" "${ROOT}/etc/udev/rules.d/99-hide-internal-nvme.rules"
    TMP_WRAP=""
else
    rm -f -- "$TMP_WRAP"
    TMP_WRAP=""
    mark_err 32
fi

if [ "$LIVE" -eq 1 ] && command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules 2>/dev/null || true
    udevadm trigger --subsystem-match=block --action=change --sysname-match="nvme*" --settle 2>/dev/null || true
fi

for arc_obj in \
    "${ROOT}/usr/libexec/virgl_render_server" \
    "${ROOT}/opt/google/vms/android/system.raw.img"
do
    if [ -f "$arc_obj" ] && [ ! -L "$arc_obj" ]; then
        set_selinux_ctx "$arc_obj" "${ROOT}/opt/google/vms/android/vendor.raw.img" "u:object_r:cros_system_file:s0"
    fi
done
if [ -f "${ROOT}/usr/bin/crosvm" ] && [ ! -L "${ROOT}/usr/bin/crosvm" ]; then
    set_selinux_ctx "${ROOT}/usr/bin/crosvm" "${ROOT}/usr/bin/crosvm.bin" "u:object_r:cros_crosvm_exec:s0"
fi

REF_EXEC="${ROOT}/usr/bin/rootdev"
[ -e "$REF_EXEC" ] || REF_EXEC=""
REF_CONF="${ROOT}/etc/init/cras.conf"
[ -f "$REF_CONF" ] || REF_CONF="${ROOT}/etc/init/ui.conf"
[ -f "$REF_CONF" ] || REF_CONF=""

mkdir -p "${ROOT}/usr/sbin" "${ROOT}/etc/init"
TMP_WRAP=$(mktemp "${ROOT}/usr/sbin/.brunch-gpu-boost.tmp.XXXXXX")
cat <<'GPUBOOST' > "$TMP_WRAP"
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
set -eu

SYSFS=/sys
PROC=/proc
RUN_DIR=/run
ACTIVE_FLAG=/run/brunch-gpu-boost-active
LOCK_FILE=/run/brunch-gpu-boost.lock
POWER_BIN=/usr/bin/x1607ca-power
PM_DEST=org.chromium.PowerManager
PM_PATH=/org/chromium/PowerManager
PM_GET_BSM=org.chromium.PowerManager.GetBatterySaverModeState
ENTER_THRESHOLD=2
IDLE_THRESHOLD=5

crosvm_pid=""
virgl_pid=""
rc6_file=""
p_range=""
e_range=""
lpe_range=""
pe_range=""
all_range=""
vcpu_map=""
sleep_pid=""
_rlv=""
_ums=0

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        printf 'ERROR: Run brunch-gpu-boost as root\n' >&2
        exit 1
    fi
}

battery_saver_active() {
    command -v dbus-send >/dev/null 2>&1 || return 1
    _bsm_out=$(dbus-send --system --print-reply --reply-timeout=1000 --dest="$PM_DEST" "$PM_PATH" "$PM_GET_BSM" 2>/dev/null || true)
    [ -n "$_bsm_out" ] || return 1
    printf '%s\n' "$_bsm_out" | awk '
        /array of bytes \[/ { in_arr = 1 }
        in_arr {
            line = $0
            sub(/^.*array of bytes \[/, "", line)
            if (line ~ /\]/) {
                sub(/\].*$/, "", line)
                stop_arr = 1
            }
            m = split(line, tok, /[[:space:]]+/)
            for (i = 1; i <= m; i++) {
                if (tok[i] ~ /^[0-9a-fA-F][0-9a-fA-F]$/) {
                    b[n++] = strtonum_hex(tok[i])
                }
            }
            if (stop_arr) in_arr = 0
        }
        function hex_digit(c,    p) {
            p = index("0123456789abcdef", tolower(c))
            return p > 0 ? p - 1 : 0
        }
        function strtonum_hex(s) {
            return hex_digit(substr(s, 1, 1)) * 16 + hex_digit(substr(s, 2, 1))
        }
        END {
            idx = 0
            enabled = 0
            while (idx < n) {
                tag = 0; mul = 1; ok = 0
                while (idx < n) {
                    byte = b[idx++]
                    tag += (byte % 128) * mul
                    mul *= 128
                    if (byte < 128) { ok = 1; break }
                }
                if (!ok) break
                wire = tag % 8
                field = int(tag / 8)
                if (wire == 0) {
                    nz = 0; ok = 0
                    while (idx < n) {
                        byte = b[idx++]
                        if ((byte % 128) != 0) nz = 1
                        if (byte < 128) { ok = 1; break }
                    }
                    if (!ok) break
                    if (field == 1) enabled = nz
                } else if (wire == 1) {
                    idx += 8
                } else if (wire == 2) {
                    len = 0; mul = 1; ok = 0
                    while (idx < n) {
                        byte = b[idx++]
                        len += (byte % 128) * mul
                        mul *= 128
                        if (byte < 128) { ok = 1; break }
                    }
                    if (!ok) break
                    idx += len
                } else if (wire == 5) {
                    idx += 4
                } else {
                    break
                }
            }
            exit (enabled ? 0 : 1)
        }
    '
}

read_line_var() {
    _rlv=""
    [ -r "$1" ] || return 1
    IFS= read -r _rlv < "$1" 2>/dev/null || true
    [ -n "$_rlv" ]
}

read_all_children() {
    _rac_out=""
    for _cfile in "${PROC}/${1}"/task/*/children; do
        if read_line_var "$_cfile"; then
            _rac_out="${_rac_out}${_rac_out:+ }${_rlv}"
        fi
    done
    printf '%s\n' "$_rac_out"
}

find_rc6_file() {
    if [ -n "$rc6_file" ] && [ -r "$rc6_file" ]; then
        return 0
    fi
    rc6_file=""
    for _rf in "${SYSFS}"/class/drm/card[0-9]*/gt/gt0/rc6_residency_ms; do
        if [ -r "$_rf" ]; then
            rc6_file=$_rf
            return 0
        fi
    done
    for _rf in "${SYSFS}"/class/drm/card[0-9]*/power/rc6_residency_ms; do
        if [ -r "$_rf" ]; then
            rc6_file=$_rf
            return 0
        fi
    done
    return 1
}

read_uptime_ms() {
    read_line_var "${PROC}/uptime" || return 1
    _up=${_rlv%% *}
    case "$_up" in
        *.*)
            _sec=${_up%%.*}
            _frac=${_up#*.}
            ;;
        *)
            _sec=$_up
            _frac=00
            ;;
    esac
    case "$_frac" in
        ?) _cs="${_frac}0" ;;
        ??*) _cs=${_frac%${_frac#??}} ;;
        *) _cs=00 ;;
    esac
    _cs=${_cs#0}
    [ -n "$_cs" ] || _cs=0
    case "${_sec}:${_cs}" in
        ''|*:*[!0-9]*|*[!0-9]*:*) return 1 ;;
    esac
    _ums=$(( _sec * 1000 + _cs * 10 ))
    return 0
}

detect_tiers() {
    p_range=""
    e_range=""
    lpe_range=""
    pe_range=""
    all_range=""
    vcpu_map=""
    tier_info=$(awk '
        function to_ranges(arr, count,    i, s, e, out) {
            out = ""
            if (count == 0) return ""
            s = arr[1]; e = arr[1]
            for (i = 2; i <= count; i++) {
                if (arr[i] == e + 1) {
                    e = arr[i]
                } else {
                    out = out (out ? "," : "") (s == e ? s : s "-" e)
                    s = arr[i]; e = arr[i]
                }
            }
            out = out (out ? "," : "") (s == e ? s : s "-" e)
            return out
        }
        {
            f = FILENAME
            sub(/\/cpu_capacity$/, "", f)
            sub(/^.*\//, "", f)
            sub(/^cpu/, "", f)
            if (f ~ /^[0-9]+$/ && $1 ~ /^[0-9]+$/) {
                c = f + 0
                cap[c] = $1 + 0
                seen[c] = 1
                if (cap[c] > maxc) maxc = cap[c]
                if (!have_min || cap[c] < minc) { minc = cap[c]; have_min = 1 }
            }
        }
        END {
            if (maxc <= 0 || maxc == minc) {
                print "0||||||"
                exit
            }
            np = 0; ne = 0; nlpe = 0; npe = 0; nall = 0
            for (c = 0; c <= 1024; c++) {
                if (!seen[c]) continue
                all_a[++nall] = c
                if (cap[c] == maxc) {
                    p_a[++np] = c
                    pe_a[++npe] = c
                    t[c] = "p"
                } else if (cap[c] * 2 >= maxc) {
                    e_a[++ne] = c
                    pe_a[++npe] = c
                    t[c] = "e"
                } else {
                    lpe_a[++nlpe] = c
                    t[c] = "lpe"
                }
            }
            pr = to_ranges(p_a, np)
            er = to_ranges(e_a, ne)
            lper = to_ranges(lpe_a, nlpe)
            per = to_ranges(pe_a, npe)
            allr = to_ranges(all_a, nall)
            if (np > 0 && npe > 0 && nall > npe) {
                vmap = ""
                for (i = 1; i <= nall; i++) {
                    c = all_a[i]
                    rng = (t[c] == "p") ? pr : ((t[c] == "e") ? er : lper)
                    vmap = vmap (vmap ? " " : "") c "=" rng
                }
                printf "1|%s|%s|%s|%s|%s|%s\n", pr, er, lper, per, allr, vmap
            } else {
                print "0||||||"
            }
        }
    ' "${SYSFS}"/devices/system/cpu/cpu[0-9]*/cpu_capacity 2>/dev/null || printf '0||||||')

    IFS='|' read -r is_hybrid p_range e_range lpe_range pe_range all_range vcpu_map <<EOF
$tier_info
EOF
    [ "${is_hybrid:-0}" = "1" ] && [ -n "$p_range" ] && [ -n "$pe_range" ]
}

native_range_for_vcpu() {
    _nrv_idx=$1
    _nrv_pad=" ${vcpu_map} "
    case "$_nrv_pad" in
        *" ${_nrv_idx}="*)
            _nrv_rest=${_nrv_pad#* ${_nrv_idx}=}
            printf '%s\n' "${_nrv_rest%% *}"
            ;;
        *)
            printf '%s\n' "$all_range"
            ;;
    esac
}

active_range_for_vcpu() {
    _arv_nat=$(native_range_for_vcpu "$1")
    if [ -n "$lpe_range" ] && [ "$_arv_nat" = "$lpe_range" ]; then
        if [ -n "$e_range" ]; then
            printf '%s\n' "$e_range"
        else
            printf '%s\n' "$pe_range"
        fi
    elif [ "$_arv_nat" = "$all_range" ]; then
        printf '%s\n' "$pe_range"
    else
        printf '%s\n' "$_arv_nat"
    fi
}

is_arcvm_crosvm_pid() {
    _iac_pid=$1
    [ -n "$_iac_pid" ] || return 1
    read_line_var "${PROC}/${_iac_pid}/comm" || return 1
    [ "$_rlv" = "crosvm" ] || return 1
    _cmd=$(tr '\0' ' ' < "${PROC}/${_iac_pid}/cmdline" 2>/dev/null || true)
    case " $_cmd " in
        *ARCVM*" run "*) return 0 ;;
        *) return 1 ;;
    esac
}

find_pids() {
    if ! is_arcvm_crosvm_pid "$crosvm_pid"; then
        crosvm_pid=""
        virgl_pid=""
        for pdir in "${PROC}"/[0-9]*; do
            _cand=${pdir##*/}
            if is_arcvm_crosvm_pid "$_cand"; then
                crosvm_pid="$_cand"
                break
            fi
        done
    fi

    if [ -z "$crosvm_pid" ]; then
        virgl_pid=""
        return 0
    fi

    if [ -n "$virgl_pid" ]; then
        read_line_var "${PROC}/${virgl_pid}/comm" || _rlv=""
        _vppid=$(awk '$1 == "PPid:" { print $2; exit }' "${PROC}/${virgl_pid}/status" 2>/dev/null || true)
        if [ "$_rlv" != "virgl_render_se" ] || [ "$_vppid" != "$crosvm_pid" ]; then
            virgl_pid=""
        fi
    fi

    if [ -z "$virgl_pid" ]; then
        _kids=$(read_all_children "$crosvm_pid")
        for _k in $_kids; do
            case "$_k" in ''|*[!0-9]*) continue ;; esac
            read_line_var "${PROC}/${_k}/comm" || continue
            if [ "$_rlv" = "virgl_render_se" ]; then
                virgl_pid="$_k"
                return 0
            fi
        done
    fi
}

read_virgl_ticks() {
    if [ -z "$virgl_pid" ] || [ ! -r "${PROC}/${virgl_pid}/stat" ]; then
        printf '0\n'
        return 0
    fi
    _children=$(read_all_children "$virgl_pid")
    {
        cat "${PROC}/${virgl_pid}/stat" 2>/dev/null || true
        for _ch in $_children; do
            case "$_ch" in ''|*[!0-9]*) continue ;; esac
            cat "${PROC}/${_ch}/stat" 2>/dev/null || true
        done
    } | awk '
        {
            s = $0
            sub(/^.*\) /, "", s)
            split(s, a, " ")
            tot += a[12] + a[13]
        }
        END { printf "%.0f\n", tot + 0 }
    ' 2>/dev/null || printf '0\n'
}

pin_pid_threads() {
    _pp_pid=$1
    _pp_range=$2
    for tdir in "${PROC}/${_pp_pid}"/task/*; do
        [ -r "${tdir}/status" ] || continue
        _aff=$(awk '$1 == "Cpus_allowed_list:" { print $2; exit }' "${tdir}/status" 2>/dev/null || true)
        [ -n "$_aff" ] || continue
        [ "$_aff" = "$_pp_range" ] || taskset -pc "$_pp_range" "${tdir##*/}" >/dev/null 2>&1 || true
    done
}

set_uclamp_min() {
    _sum_val=$1
    for ucf in \
        "${SYSFS}/fs/cgroup/cpu/arcvm/cpu.uclamp.min" \
        "${SYSFS}/fs/cgroup/cpu/arcvm-vcpus/cpu.uclamp.min"
    do
        [ -w "$ucf" ] || continue
        read_line_var "$ucf" || continue
        cur_int=${_rlv%%.*}
        case "$cur_int" in ''|*[!0-9]*) cur_int=0 ;; esac
        if [ "$_sum_val" -gt 0 ]; then
            [ "$cur_int" -lt "$_sum_val" ] && printf '%s\n' "$_sum_val" > "$ucf" 2>/dev/null || true
        else
            [ "$cur_int" -gt 0 ] && printf '0\n' > "$ucf" 2>/dev/null || true
        fi
    done
}

set_active_flag() {
    _saf_want=$1
    _saf_changed=0
    [ -d "$RUN_DIR" ] && [ ! -L "$RUN_DIR" ] || return 0
    if [ "$_saf_want" -eq 1 ]; then
        if [ ! -f "$ACTIVE_FLAG" ] || [ -L "$ACTIVE_FLAG" ]; then
            if [ -L "$ACTIVE_FLAG" ] || [ -d "$ACTIVE_FLAG" ]; then
                rm -rf -- "$ACTIVE_FLAG" 2>/dev/null || return 0
            fi
            _saf_tmp=$(mktemp "${RUN_DIR}/.brunch-gpu-boost-active.XXXXXX" 2>/dev/null || printf '')
            if [ -n "$_saf_tmp" ]; then
                if printf '1\n' > "$_saf_tmp" 2>/dev/null && chmod 0644 "$_saf_tmp" 2>/dev/null && mv -fT -- "$_saf_tmp" "$ACTIVE_FLAG" 2>/dev/null; then
                    _saf_changed=1
                else
                    rm -f -- "$_saf_tmp" 2>/dev/null || true
                fi
            fi
        fi
    else
        if [ -e "$ACTIVE_FLAG" ] || [ -L "$ACTIVE_FLAG" ]; then
            rm -rf -- "$ACTIVE_FLAG" 2>/dev/null || true
            _saf_changed=1
        fi
    fi
    if [ "$_saf_changed" -eq 1 ] && [ -f "$POWER_BIN" ] && [ ! -L "$POWER_BIN" ] && [ -x "$POWER_BIN" ] &&
       [ "$(stat -c '%u' "$POWER_BIN" 2>/dev/null || printf '1')" = "0" ]; then
        "$POWER_BIN" apply >/dev/null 2>&1 || true
    fi
}

apply_active() {
    require_root
    if battery_saver_active; then
        apply_idle
        return 0
    fi
    command -v taskset >/dev/null 2>&1 || return 0
    [ -n "$p_range" ] || detect_tiers || return 0
    find_pids

    if [ -n "$crosvm_pid" ]; then
        for tdir in "${PROC}/${crosvm_pid}"/task/*; do
            [ -r "${tdir}/status" ] || continue
            read_line_var "${tdir}/comm" || continue
            tcomm=$_rlv
            aff=$(awk '$1 == "Cpus_allowed_list:" { print $2; exit }' "${tdir}/status" 2>/dev/null || true)
            [ -n "$aff" ] || continue
            tid=${tdir##*/}
            case "$tcomm" in
                crosvm_vcpu[0-9]*)
                    v_idx=${tcomm#crosvm_vcpu}
                    want=$(active_range_for_vcpu "$v_idx")
                    ;;
                *) want="$pe_range" ;;
            esac
            [ "$aff" = "$want" ] || taskset -pc "$want" "$tid" >/dev/null 2>&1 || true
        done
    fi

    if [ -n "$virgl_pid" ]; then
        pin_pid_threads "$virgl_pid" "$pe_range"
        _children=$(read_all_children "$virgl_pid")
        for _ch in $_children; do
            case "$_ch" in ''|*[!0-9]*) continue ;; esac
            pin_pid_threads "$_ch" "$pe_range"
        done
    fi

    set_uclamp_min 20

    urgent_cpus="${SYSFS}/fs/cgroup/cpuset/chrome/urgent/cpus"
    if [ -w "$urgent_cpus" ] && [ -n "$all_range" ] && [ "$all_range" != "$pe_range" ]; then
        read_line_var "$urgent_cpus" || _rlv=""
        if [ "$_rlv" = "$all_range" ]; then
            printf '%s\n' "$pe_range" > "$urgent_cpus" 2>/dev/null || true
        fi
    fi

    set_active_flag 1
}

apply_idle() {
    require_root
    command -v taskset >/dev/null 2>&1 || return 0
    [ -n "$all_range" ] || detect_tiers || return 0
    find_pids

    if [ -n "$crosvm_pid" ]; then
        for tdir in "${PROC}/${crosvm_pid}"/task/*; do
            [ -r "${tdir}/status" ] || continue
            read_line_var "${tdir}/comm" || continue
            tcomm=$_rlv
            aff=$(awk '$1 == "Cpus_allowed_list:" { print $2; exit }' "${tdir}/status" 2>/dev/null || true)
            [ -n "$aff" ] || continue
            tid=${tdir##*/}
            case "$tcomm" in
                crosvm_vcpu[0-9]*)
                    v_idx=${tcomm#crosvm_vcpu}
                    want=$(native_range_for_vcpu "$v_idx")
                    ;;
                *) want="$all_range" ;;
            esac
            [ "$aff" = "$want" ] || taskset -pc "$want" "$tid" >/dev/null 2>&1 || true
        done
    fi

    if [ -n "$virgl_pid" ]; then
        pin_pid_threads "$virgl_pid" "$all_range"
        _children=$(read_all_children "$virgl_pid")
        for _ch in $_children; do
            case "$_ch" in ''|*[!0-9]*) continue ;; esac
            pin_pid_threads "$_ch" "$all_range"
        done
    fi

    set_uclamp_min 0

    urgent_cpus="${SYSFS}/fs/cgroup/cpuset/chrome/urgent/cpus"
    if [ -w "$urgent_cpus" ] && [ -n "$pe_range" ] && [ "$all_range" != "$pe_range" ]; then
        read_line_var "$urgent_cpus" || _rlv=""
        if [ "$_rlv" = "$pe_range" ]; then
            printf '%s\n' "$all_range" > "$urgent_cpus" 2>/dev/null || true
        fi
    fi

    set_active_flag 0
}

run_daemon() {
    require_root
    [ -d "$RUN_DIR" ] && [ ! -L "$RUN_DIR" ] || exit 1
    if [ -L "$LOCK_FILE" ] || [ -d "$LOCK_FILE" ]; then
        printf 'ERROR: Refusing unsafe lock path %s\n' "$LOCK_FILE" >&2
        exit 1
    fi
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9; then
        exit 0
    fi
    chmod 0600 "$LOCK_FILE" 2>/dev/null || true

    detect_tiers || exit 0
    find_rc6_file || true

    state="idle"
    busy_cnt=0
    idle_cnt=0
    prev_ticks=0
    prev_virgl_pid=""
    have_prev=0
    prev_ums=0
    have_ums=0
    prev_rc6=0
    have_rc6=0
    last_crosvm=""

    cleanup_daemon() {
        [ -n "${sleep_pid:-}" ] && kill "$sleep_pid" 2>/dev/null || true
        apply_idle || true
        exit 0
    }
    trap 'cleanup_daemon' INT TERM

    apply_idle || true

    while true; do
        find_pids
        if [ -n "$crosvm_pid" ] && [ "$crosvm_pid" != "$last_crosvm" ]; then
            last_crosvm="$crosvm_pid"
            [ "$state" = "idle" ] && apply_idle || true
        fi

        if [ "$state" = "idle" ] && [ -f "$ACTIVE_FLAG" ] && [ ! -L "$ACTIVE_FLAG" ]; then
            state="active"
            busy_cnt=0
            idle_cnt=0
        fi

        cur_ticks=$(read_virgl_ticks)
        case "$cur_ticks" in ''|*[!0-9]*) cur_ticks=0 ;; esac

        dt_ms=0
        if read_uptime_ms; then
            if [ "$have_ums" -eq 1 ]; then
                dt_ms=$(( _ums - prev_ums ))
            fi
            prev_ums="$_ums"
            have_ums=1
        fi

        have_gpu=0
        gpu_busy_pct=0
        if find_rc6_file && read_line_var "$rc6_file"; then
            cur_rc6=$_rlv
            case "$cur_rc6" in
                ''|*[!0-9]*) have_rc6=0 ;;
                *)
                    if [ "$have_rc6" -eq 1 ] && [ "$dt_ms" -ge 500 ] && [ "$dt_ms" -le 15000 ] && [ "$cur_rc6" -ge "$prev_rc6" ]; then
                        rc6_delta=$(( cur_rc6 - prev_rc6 ))
                        [ "$rc6_delta" -gt "$dt_ms" ] && rc6_delta=$dt_ms
                        gpu_busy_pct=$(( ((dt_ms - rc6_delta) * 100) / dt_ms ))
                        have_gpu=1
                    fi
                    prev_rc6="$cur_rc6"
                    have_rc6=1
                    ;;
            esac
        else
            have_rc6=0
        fi

        delta=0
        virgl_rate=0
        have_virgl=0
        if [ "$have_prev" -eq 1 ] && [ -n "$virgl_pid" ] && [ "$virgl_pid" = "$prev_virgl_pid" ] &&
           [ "$dt_ms" -ge 500 ] && [ "$dt_ms" -le 15000 ]; then
            delta=$((cur_ticks - prev_ticks))
            [ "$delta" -lt 0 ] && delta=0
            virgl_rate=$(( (delta * 1000) / dt_ms ))
            have_virgl=1
        fi
        prev_ticks="$cur_ticks"
        prev_virgl_pid="$virgl_pid"
        have_prev=1

        if battery_saver_active; then
            busy_cnt=0
            idle_cnt=0
            if [ "$state" = "active" ] || [ -e "$ACTIVE_FLAG" ] || [ -L "$ACTIVE_FLAG" ]; then
                state="idle"
                apply_idle || true
            fi
        elif [ "$have_gpu" -eq 1 ] || [ "$have_virgl" -eq 1 ]; then
            workload_busy=0
            if [ "$state" = "idle" ]; then
                if [ "$have_gpu" -eq 1 ]; then
                    if [ "$gpu_busy_pct" -ge 45 ] ||
                       { [ "$have_virgl" -eq 1 ] && [ "$virgl_rate" -ge 18 ] && [ "$gpu_busy_pct" -ge 20 ]; }; then
                        workload_busy=1
                    fi
                else
                    [ "$virgl_rate" -ge 15 ] && workload_busy=1
                fi
            else
                if [ "$have_gpu" -eq 1 ]; then
                    if [ "$gpu_busy_pct" -ge 25 ] ||
                       { [ "$have_virgl" -eq 1 ] && [ "$virgl_rate" -ge 12 ] && [ "$gpu_busy_pct" -ge 15 ]; }; then
                        workload_busy=1
                    fi
                else
                    [ "$virgl_rate" -ge 10 ] && workload_busy=1
                fi
            fi

            if [ "$workload_busy" -eq 1 ]; then
                idle_cnt=0
                if [ "$state" != "active" ]; then
                    busy_cnt=$((busy_cnt + 1))
                    if [ "$busy_cnt" -ge "$ENTER_THRESHOLD" ]; then
                        state="active"
                        busy_cnt=0
                        apply_active
                    fi
                else
                    apply_active
                fi
            else
                busy_cnt=0
                if [ "$state" = "active" ]; then
                    idle_cnt=$((idle_cnt + 1))
                    if [ "$idle_cnt" -ge "$IDLE_THRESHOLD" ]; then
                        state="idle"
                        idle_cnt=0
                        apply_idle
                    else
                        apply_active
                    fi
                fi
            fi
        else
            busy_cnt=0
        fi

        sleep 3 &
        sleep_pid=$!
        wait "$sleep_pid" 2>/dev/null || break
        sleep_pid=""
    done
}

check_tuning() {
    if ! detect_tiers; then
        printf 'symmetric_cpu (no LPE tier; tuning inactive)\n'
        return 0
    fi
    if find_rc6_file; then
        _rc6="yes"
    else
        _rc6="no"
    fi
    if battery_saver_active; then
        _bsm="on"
        _st="suppressed"
    else
        _bsm="off"
        if [ -f "$ACTIVE_FLAG" ] && [ ! -L "$ACTIVE_FLAG" ]; then
            _st="active"
        else
            _st="idle"
        fi
    fi
    printf 'hybrid_tiers p=%s e=%s lpe=%s rc6=%s bsm=%s state=%s\n' "$p_range" "$e_range" "$lpe_range" "$_rc6" "$_bsm" "$_st"
    return 0
}

case "${1:---once}" in
    --once|--apply-active) apply_active ;;
    --apply-idle) apply_idle ;;
    --has-hybrid) detect_tiers ;;
    --check) check_tuning ;;
    --daemon) run_daemon ;;
    *)
        printf 'Usage: brunch-gpu-boost [--once|--apply-active|--apply-idle|--has-hybrid|--daemon|--check]\n' >&2
        exit 2
        ;;
esac
exit 0
GPUBOOST
chown 0:0 -- "$TMP_WRAP"
chmod 0755 -- "$TMP_WRAP"
set_selinux_ctx "$TMP_WRAP" "$REF_EXEC" "u:object_r:cros_unconfined_exec:s0"
mv -fT -- "$TMP_WRAP" "${ROOT}/usr/sbin/brunch-gpu-boost"
TMP_WRAP=""

TMP_WRAP=$(mktemp "${ROOT}/etc/init/.brunch-gpu-boost.conf.tmp.XXXXXX")
cat <<'GPUBOOSTCONF' > "$TMP_WRAP"
description "Boost hybrid CPU/GPU tuning during intensive GPU workloads"
author "Brunch Patch"

start on started ui
stop on stopping ui

respawn
respawn limit 5 60

pre-start script
    if ! /usr/sbin/brunch-gpu-boost --has-hybrid; then
        stop -n 2>/dev/null || true
        exit 0
    fi
end script

exec /usr/sbin/brunch-gpu-boost --daemon
GPUBOOSTCONF
chown 0:0 -- "$TMP_WRAP"
chmod 0644 -- "$TMP_WRAP"
set_selinux_ctx "$TMP_WRAP" "$REF_CONF" "u:object_r:cros_conf_file:s0"
mv -fT -- "$TMP_WRAP" "${ROOT}/etc/init/brunch-gpu-boost.conf"
TMP_WRAP=""

if [ "$LIVE" -eq 1 ]; then
    if command -v initctl >/dev/null 2>&1; then
        run_priv initctl stop brunch-arcvm-tune 2>/dev/null || true
    fi
    run_priv rm -f -- /run/brunch-arcvm-active /run/brunch-arcvm-tune.lock 2>/dev/null || true
fi
for legacy_obj in \
    "${ROOT}/etc/init/brunch-arcvm-tune.conf" \
    "${ROOT}/usr/sbin/brunch-arcvm-tune"
do
    if [ -e "$legacy_obj" ] || [ -L "$legacy_obj" ]; then
        run_priv rm -f -- "$legacy_obj" 2>/dev/null || mark_err 64
    fi
done

if [ "$LIVE" -eq 1 ] && command -v initctl >/dev/null 2>&1; then
    run_priv initctl reload-configuration 2>/dev/null || true
    run_priv initctl stop brunch-gpu-boost 2>/dev/null || true
    run_priv initctl start brunch-gpu-boost 2>/dev/null || true
fi

exit "$ret"
