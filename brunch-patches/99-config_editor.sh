#!/bin/sh
# Install brunch-setup and POSIX edit-brunch-config / edit-grub-config helpers.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
fi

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
        if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1; then
            chcon -h --reference="$ref" "$dst" 2>/dev/null && return 0
        fi
        if command -v chcon >/dev/null 2>&1; then
            chcon -h "$ctx" "$dst" 2>/dev/null && return 0
        fi
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -h -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
        fi
        return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1; then
        chcon --reference="$ref" "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr --only-values -n security.selinux "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            setfattr -n security.selinux -v "$ref_ctx" "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
    fi
    return 0
}

REF_BIN="${ROOT}/usr/bin/mawk"
[ -f "$REF_BIN" ] || REF_BIN="${ROOT}/bin/sh"

mkdir -p "${ROOT}/usr/sbin"

SETUP_SRC=""
for cand in /sbin/brunch-setup /usr/sbin/brunch-setup "${ROOT}/usr/sbin/brunch-setup"; do
    if [ -f "$cand" ]; then
        SETUP_SRC="$cand"
        break
    fi
done

if [ -n "$SETUP_SRC" ]; then
    TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.brunch-setup.tmp.XXXXXX")
    if awk '
        $0 == "    toggle_option()    {" || $0 == "    toggle_option() {" {
            print "    toggle_option() {"
            print "      local option=$2"
            print "      if [[ ${selected[option]:-} == true ]]; then selected[option]=; else selected[option]=true; fi"
            print "    }"
            in_t = 1; next
        }
        in_t && $0 == "    }" { in_t = 0; next }
        in_t { next }
        $0 == "selected_cmdline_params=\"$selected_cmdline_params $returned_values\"" {
            print "returned_values=\"${returned_values//\\\"/}\""
            print "returned_values=$(printf \"%s\" \"$returned_values\" | tr -cd \"[:print:]\")"
            print "read -r -a _cmd_toks <<< \"$selected_cmdline_params $returned_values\""
            print "selected_cmdline_params=\"${_cmd_toks[*]}\""
            next
        }
        index($0, "/efi/boot/template.cfg ") > 0 {
            print "cfg_tpl=\"/mnt/stateful_partition/unencrypted/brunch_config/efi/boot/template.cfg\""
            print "cfg_dst=\"/mnt/stateful_partition/unencrypted/brunch_config/efi/boot/settings.cfg\""
            print "[ ! -L \"$cfg_tpl\" ] && [ ! -L \"$cfg_dst\" ] || { echo \"Refusing symlink config path.\" >&2; exit 1; }"
            print "umask 077"
            print "cfg_tmp=$(mktemp \"/mnt/stateful_partition/unencrypted/brunch_config/efi/boot/.settings.cfg.tmp.XXXXXX\")"
            print "BRUNCH_OPT=\"$selected_options\" BRUNCH_KERN=\"/kernel-$selected_kernel\" BRUNCH_CMD=\"$selected_cmdline_params\" BRUNCH_VERB=\"$verbose_mode\" BRUNCH_SPLASH=\"$selected_bootsplash\" awk '\''"
            print "  /^options=\"\"/ { print \"options=\\\"\" ENVIRON[\"BRUNCH_OPT\"] \"\\\"\"; next }"
            print "  /^kernel=\"\\/kernel\"/ { print \"kernel=\\\"\" ENVIRON[\"BRUNCH_KERN\"] \"\\\"\"; next }"
            print "  /^cmdline_params=\"\"/ { print \"cmdline_params=\\\"\" ENVIRON[\"BRUNCH_CMD\"] \"\\\"\"; next }"
            print "  /^verbose=0/ { print \"verbose=\" ENVIRON[\"BRUNCH_VERB\"]; next }"
            print "  /^brunch_bootsplash=\"default\"/ { print \"brunch_bootsplash=\\\"\" ENVIRON[\"BRUNCH_SPLASH\"] \"\\\"\"; next }"
            print "  { print }"
            print "'\'' \"$cfg_tpl\" > \"$cfg_tmp\" && chmod 0600 \"$cfg_tmp\" && mv -f \"$cfg_tmp\" \"$cfg_dst\""
            skip_sed = 1; next
        }
        $0 == "returned_values=\"${returned_values//\\\"/}\"" { next }
        $0 == "returned_values=$(printf \"%s\" \"$returned_values\" | tr -cd \"[:print:]\")" { next }
        $0 == "read -r -a _cmd_toks <<< \"$selected_cmdline_params $returned_values\"" { next }
        skip_sed && index($0, "sed -i ") == 1 { next }
        { skip_sed = 0; print }
    ' "$SETUP_SRC" > "$TMP_FILE" && chmod 0755 "$TMP_FILE" && mv -f "$TMP_FILE" "${ROOT}/usr/sbin/brunch-setup"; then
        TMP_FILE=""
    else
        rm -f -- "$TMP_FILE"
        TMP_FILE=""
        mark_err 2
    fi
    set_selinux_ctx "${ROOT}/usr/sbin/brunch-setup" "$REF_BIN" "u:object_r:cros_system_file:s0"
else
    mark_err 1
fi

TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.edit-brunch-config.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'EDITCONFIG' && chmod 0755 "$TMP_FILE" && mv -f "$TMP_FILE" "${ROOT}/usr/sbin/edit-brunch-config"
#!/bin/sh
# Safely edit Brunch configuration or GRUB config on partition 12.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

usage() {
    printf 'Usage: edit-brunch-config [-m|--manual | -g|--grub | -h|--help]\n'
}

open_editor() {
    target_cfg="$1"
    [ ! -L "$target_cfg" ] || { printf 'Refusing symlink config: %s\n' "$target_cfg" >&2; return 1; }
    for ed in /usr/bin/nano /bin/nano /usr/bin/vi /bin/vi; do
        [ -x "$ed" ] || continue
        real_ed=$(readlink -f "$ed" 2>/dev/null || printf '%s' "$ed")
        if [ -x "$real_ed" ] && [ "$(stat -c '%u' "$real_ed" 2>/dev/null || printf '1')" = "0" ]; then
            "$real_ed" "$target_cfg"
            return $?
        fi
    done
    printf 'No editor (nano or vi) available to edit %s\n' "$target_cfg" >&2
    return 1
}

mode="setup"
while [ $# -gt 0 ]; do
    case "$1" in
        -m|--manual) mode="settings" ;;
        -g|--grub) mode="grub" ;;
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

if [ "$(id -u)" -ne 0 ]; then
    printf 'Please run this script with sudo\n' >&2
    exit 1
fi

MNT_CFG="/mnt/stateful_partition/unencrypted/brunch_config"
if [ -L "/mnt/stateful_partition/unencrypted" ] || [ -L "$MNT_CFG" ]; then
    printf 'Refusing symlink mountpoint: %s\n' "$MNT_CFG" >&2
    exit 1
fi

mounted=0
cleanup_mount() {
    if [ "$mounted" -eq 1 ]; then
        umount "$MNT_CFG" 2>/dev/null || true
    fi
}
trap 'cleanup_mount' EXIT
trap 'trap - EXIT INT TERM; cleanup_mount; printf "\nAborted.\n" >&2; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup_mount; exit 143' TERM

source=$(rootdev -d)
case "$source" in
    *[0-9]) partsource="${source}p" ;;
    *) partsource="$source" ;;
esac

efi_part=""
if command -v cgpt >/dev/null 2>&1; then
    efi_part=$(cgpt find -l EFI-SYSTEM "$source" 2>/dev/null | head -n 1 || true)
fi
[ -n "$efi_part" ] && [ -b "$efi_part" ] || efi_part="${partsource}12"

mkdir -p "$MNT_CFG"
chmod 0700 "$MNT_CFG"
mount -o nosuid,nodev,noexec,fmask=0177,dmask=0077 "$efi_part" "$MNT_CFG"
mounted=1

print_dualboot_msg() {
    cat <<'DUALBOOT'
+--------------------------------------------------------------+
| The grub config cannot be edited from ChromeOS in dual boot. |
| In dual boot, you have to modify the grub config that was    |
| created at the end of the image file installation process.   |
+--------------------------------------------------------------+
DUALBOOT
}

if [ ! -f "${MNT_CFG}/efi/boot/settings.cfg" ]; then
    case "$source" in
        *sdz*)
            umount "$MNT_CFG"
            mounted=0
            print_dualboot_msg
            exit 0
            ;;
        *)
            open_editor "${MNT_CFG}/efi/boot/grub.cfg"
            ;;
    esac
else
    if [ "$mode" = "grub" ]; then
        case "$source" in
            *sdz*)
                umount "$MNT_CFG"
                mounted=0
                print_dualboot_msg
                exit 0
                ;;
            *)
                open_editor "${MNT_CFG}/efi/boot/grub.cfg"
                ;;
        esac
    elif [ "$mode" = "settings" ]; then
        open_editor "${MNT_CFG}/efi/boot/settings.cfg"
    else
        brunch-setup
    fi
fi

umount "$MNT_CFG"
mounted=0
printf 'Press Enter to reboot your computer... '
IFS= read -r _ || exit 130
reboot -f
EDITCONFIG
then
    TMP_FILE=""
    set_selinux_ctx "${ROOT}/usr/sbin/edit-brunch-config" "$REF_BIN" "u:object_r:cros_system_file:s0"
else
    mark_err 4
fi

if ln -snf edit-brunch-config "${ROOT}/usr/sbin/edit-grub-config"; then
    set_selinux_ctx "${ROOT}/usr/sbin/edit-grub-config" "$REF_BIN" "u:object_r:cros_system_file:s0"
else
    mark_err 16
fi

exit "$ret"
