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


    tmp_cbx=$(run_priv mktemp "$ROOT/usr/sbin/.brunch-cbx.XXXXXXXX")
    STAGING_TMP=$tmp_cbx
    cat > "$tmp_cbx" <<'PATCH_EOF'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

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
    [ -n "$3" ] && setfattr -h -n security.selinux -v "$3" -- "$2"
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

install_studio_mic() (
    root=$CBX_ROOT
    launcher="$root/usr/share/cros/init/cras.sh"
    lib="$root/usr/lib64/libsegmentation.so"
    private="$root/usr/lib64/libsegmentation-cras.so"
    [ -f "$launcher" ] && [ ! -L "$launcher" ] || exit 0
    [ -f "$lib" ] && [ ! -L "$lib" ] || exit 0
    grep -q '^CHROMEOS_RELEASE_BOARD=volteer' "$root/etc/lsb-release" || exit 0
    grep -q 'plugin_processor_create_ast' "$root/etc/cras/processor/style_transfer.txtpb" || exit 0
    [ -s "$root/opt/google/dlc/_metadata_nc-ap-dlc" ] || exit 0
    names=$(LC_ALL=C tr '\000' '\n' < "$root/usr/bin/cras" |
        LC_ALL=C grep -oE 'FeatureManagement[A-Za-z]{3,}' | sort -u)
    [ "$names" = FeatureManagementAPNoiseCancellation ] || exit 1
    bind='        -b /usr/lib64/libsegmentation-cras.so,/usr/lib64/libsegmentation.so'
    if grep -qxF -- "$bind" "$launcher" && [ -s "$private" ] && [ ! -L "$private" ]; then exit 0; fi
    [ "$(grep -Ec '^[[:space:]]+-b[[:space:]]+/run/libsegmentation[[:space:]]*$' "$launcher")" = 1 ] || exit 1
    [ ! -L "$private" ] && { [ ! -e "$private" ] || [ -f "$private" ]; } || exit 1
    dir=$(mktemp -d "$root/usr/lib64/.brunch-cras.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$dir"' EXIT
    cp -a "$lib" "$dir/libsegmentation.so" || exit 1
    patch_libsegmentation "$dir/libsegmentation.so" || exit 1
    sed "/^[[:space:]]*-b[[:space:]][[:space:]]*\\/run\\/libsegmentation[[:space:]]*$/a\\
$bind" "$launcher" > "$dir/launcher" || exit 1
    grep -qxF -- "$bind" "$dir/launcher" || exit 1
    chmod 0644 "$dir/launcher" || exit 1
    copy_selinux_attr "$launcher" "$dir/launcher" "u:object_r:cros_init_shell_scripts:s0"
    if [ -f "$private" ]; then
        [ "$(sha256sum < "$private")" = "$(sha256sum < "$dir/libsegmentation.so")" ] || exit 1
    else
        mv -T "$dir/libsegmentation.so" "$private" || exit 1
    fi
    mv -fT "$dir/launcher" "$launcher" || exit 1
)
if [ "$MODE" = cras_only ]; then
    install_studio_mic
    exit $?
fi

patch_libsegmentation "${CBX_ROOT}/usr/lib64/libsegmentation.so" || exit 1
exit 0
PATCH_EOF
    if [ -z "$MODE_ARG" ]; then
        if [ "$LIVE" -eq 0 ]; then
            CBX_TARGET_ROOT="$ROOT_DIR" sh "$tmp_cbx" cras_only || { echo "CRAS override failed" >&2; mark_err 4; }
        fi
        run_priv rm -f "$tmp_cbx"
        STAGING_TMP=
        return 0
    fi
    atomic_install_file "$tmp_cbx" "${ROOT}/usr/sbin/brunch-cbx-patch" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"

    run_priv rm -f "$tmp_cbx"
    STAGING_TMP=
    if [ -x "${ROOT}/usr/sbin/brunch-cbx-patch" ] && [ -f "${ROOT}/opt/google/chrome/chrome" ]; then
        CBX_TARGET_ROOT="$ROOT_DIR" "${ROOT}/usr/sbin/brunch-cbx-patch" "$MODE_ARG" || mark_err 4
    fi
}

