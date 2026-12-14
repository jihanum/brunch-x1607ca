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

ret=0
mark_err() { ret=$((ret | $1)); }

mkdir -p "${ROOT}/usr/sbin"

TMP_STUB=""
cleanup() { [ -n "${TMP_STUB:-}" ] && rm -f -- "$TMP_STUB" || true; }
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

write_stub_at() {
    target_path="$1"
    err_bit="$2"
    ctx="${3:-u:object_r:cros_unconfined_exec:s0}"
    t_dir=$(dirname -- "$target_path")
    t_base=$(basename -- "$target_path")
    if [ -d "$target_path" ] && [ ! -L "$target_path" ]; then
        mark_err "$err_bit"
        return 0
    fi
    if ! TMP_STUB=$(mktemp "${t_dir}/.${t_base}.tmp.XXXXXX"); then
        TMP_STUB=""
        mark_err "$err_bit"
        return 0
    fi
    if chmod 0755 "$TMP_STUB" && cat > "$TMP_STUB" <<'UNSUPPORTED'
#!/bin/sh
echo "Brunch: ${0##*/} unsupported. Maintain ASUS firmware separately." >&2
# Boot-success hooks are acknowledgements only. Brunch manages GPT itself.
case "${0##*/}" in chromeos-setgoodkernel|chromeos-setgoodfirmware) exit 0 ;; esac
exit 69
UNSUPPORTED
    then
        set_selinux_ctx "$TMP_STUB" "" "$ctx"
        if mv -f -- "$TMP_STUB" "$target_path"; then
            TMP_STUB=""
        else
            rm -f -- "$TMP_STUB"
            TMP_STUB=""
            mark_err "$err_bit"
        fi
    else
        rm -f -- "$TMP_STUB"
        TMP_STUB=""
        mark_err "$err_bit"
    fi
}

install_guard() {
    tool="$1"
    err_bit="$2"
    ctx="${3:-u:object_r:cros_unconfined_exec:s0}"
    PATCH_STEP="guard $tool"
    if [ -e "$ROOT/usr/sbin/$tool" ] || [ -L "$ROOT/usr/sbin/$tool" ]; then
        write_stub_at "${ROOT}/usr/sbin/${tool}" "$err_bit" "$ctx"
    fi
    if [ -L "${ROOT}/usr/bin/${tool}" ]; then
        link_tgt=$(readlink "${ROOT}/usr/bin/${tool}" 2>/dev/null || printf '')
        case "$link_tgt" in
            "../sbin/${tool}"|"/usr/sbin/${tool}") ;;
            *) write_stub_at "${ROOT}/usr/bin/${tool}" "$err_bit" "$ctx" ;;
        esac
    elif [ -f "${ROOT}/usr/bin/${tool}" ]; then
        write_stub_at "${ROOT}/usr/bin/${tool}" "$err_bit" "$ctx"
    fi
}

install_guard "chromeos-firmwareupdate" 1
install_guard "chromeos-setgoodfirmware" 2
install_guard "chromeos-setgoodkernel" 4
install_guard "flashrom" 8
install_guard "gsctool" 16 "u:object_r:cros_gsctool_exec:s0"

rm -rf -- "${ROOT}/opt/google/touch" "${ROOT}"/opt/google/modemfwd* || mark_err 32

# Upstart runs scripts with errexit. Keep the stock failure branch reachable
# and let services waiting for the end of the GSC job continue normally.
guard_job() (
    job="$ROOT/etc/init/$1.conf"
    [ -e "$job" ] || [ -L "$job" ] || exit 0
    [ -f "$job" ] && [ ! -L "$job" ] || exit 1
    grep -Fqx '  # Brunch firmware guard' "$job" && exit 0
    t=$(mktemp "$ROOT/etc/init/.firmware.XXXXXXXX") || exit 1
    trap 'rm -f "$t"' EXIT
    awk -v kind="$1" '
        kind=="update-engine" && /^  flashrom -i GBB:.* -r$/ {
            line=$0
            if (getline <= 0 || $0!="  if [ \"$?\" -ne 0 ]; then") exit 1
            sub(/^  /,"  if ! ",line)
            print "  # Brunch firmware guard"
            print line "; then"
            changed++
            next
        }
        {print}
        kind=="cr50-update" && /^  UPDATER="\/usr\/sbin\/gsctool"$/ {
            print "  # Brunch firmware guard"
            print "  logit \"Skipping GSC firmware maintenance on this ASUS\""
            print "  exit 0"
            changed++
        }
        # Keep real gsctool errors, including unrelated status 69, visible.
        kind=="cr50-disable-strongbox" && /^[[:space:]]*strongbox_disable="\$\(gsctool_cmd -a --strongbox disable 2>&1\)" \|\| status="\$\?"[[:space:]]*$/ {
            print "  # Brunch firmware guard"
            print "  if [ \"$status\" = 69 ] && [ \"$strongbox_disable\" = \"Brunch: gsctool unsupported. Maintain ASUS firmware separately.\" ]; then"
            print "    logger -t \"$UPSTART_JOB\" \"Skipped StrongBox setup on ASUS X1607CA (Brunch GSC guard)\""
            print "    exit 0"
            print "  fi"
            changed++
        }
        END {
            if (kind=="cr50-disable-strongbox" && !changed) exit 0
            if (changed!=1) exit 1
        }
    ' "$job" > "$t" || { echo "25: review changed $1 caller" >&2; exit 1; }
    # A future caller can change or disappear. Leave its reporting intact.
    if [ "$1" = cr50-disable-strongbox ] && ! grep -Fqx '  # Brunch firmware guard' "$t"; then
        echo "25 skipped: unrecognized StrongBox caller, keeping original reporting" >&2
        exit 0
    fi
    chmod 0644 "$t" && set_selinux_ctx "$t" u:object_r:cros_conf_file:s0 && mv -fT "$t" "$job"
)
if is_asus_x1607ca; then
    PATCH_STEP="firmware caller compatibility"
    guard_job update-engine || exit 64
    guard_job cr50-update || exit 64
    PATCH_STEP="StrongBox caller reporting"
    guard_job cr50-disable-strongbox || exit 64
fi

exit "$ret"
