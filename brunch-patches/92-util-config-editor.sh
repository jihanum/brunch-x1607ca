#!/bin/sh

[ -e /proc/self/fd/0 ] || exec </dev/null
[ -e /proc/self/fd/1 ] || exec >/dev/null
if [ ! -e /proc/self/fd/2 ]; then
    if [ -w /dev/kmsg ]; then exec 2>/dev/kmsg; else exec 2>/dev/null; fi
fi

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

TMP_FILE=""
cleanup() { [ -n "${TMP_FILE:-}" ] && rm -f -- "$TMP_FILE" || true; }
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

REF_BIN="${ROOT}/usr/sbin/alsactl"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"

mkdir -p "${ROOT}/usr/sbin"

SETUP_SRC="${ROOT}/sbin/brunch-setup"
[ -f "$SETUP_SRC" ] || SETUP_SRC="${ROOT}/usr/sbin/brunch-setup"
if [ ! -e "$SETUP_SRC" ] && [ ! -L "$SETUP_SRC" ] && [ "$ROOT" = /roota ]; then
    SETUP_SRC=/sbin/brunch-setup
fi
if [ -f "$SETUP_SRC" ] && [ ! -L "$SETUP_SRC" ]; then
    TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.brunch-setup.tmp.XXXXXX")
    if {
        cat <<'SETUP_HEADER'
#!/bin/bash
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
# BEGIN Brunch option preservation
saved_options=
cfg=/mnt/stateful_partition/unencrypted/brunch_config/efi/boot/settings.cfg
if [[ -f $cfg && ! -L $cfg ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
        case "$line" in
            options=*)
                saved_options=${line#options=}
                saved_options=${saved_options#\"}
                saved_options=${saved_options%\"}
                saved_options=${saved_options// /,}
                [[ $saved_options != *[!a-zA-Z0-9_.,=+:/-]* ]] || { echo "Unrecognized options syntax" >&2; exit 1; }
                ;;
        esac
    done < "$cfg"
fi
merge_options() {
    local item
    local -a previous
    IFS=, read -r -a previous <<< "$saved_options"
    for item in "${previous[@]}"; do
        [[ -n $item ]] || continue
        case ";$options_page1;${options_page2:-};" in *";$item;"*) continue ;; esac
        case ",$selected_options," in *",$item,"*) continue ;; esac
        selected_options="${selected_options}${selected_options:+,}$item"
    done
}
# END Brunch option preservation
SETUP_HEADER
        awk '
        NR==1 { next }
        /^# BEGIN Brunch option preservation/ { in_saved=1; next }
        /^# END Brunch option preservation/ { in_saved=0; next }
        in_saved || /^merge_options$/ || /^options_page1\+=";set-battery-limit/ { next }
        /^function multiselect/ { multi=1 }
        /^}/ { multi=0 }
        multi && /selected\+=/ {
            print "      if [[ ,$saved_options, == *,${options[i]},* ]]; then selected+=(true); else selected+=(\"\"); fi"
            next
        }
        /^if \[ -z "\$options_page2" \]; then/ {
            print "options_page1+=\";set-battery-limit;speaker_eq_vscoop\""
        }
        /^echo "options: \$selected_options"/ { print "merge_options" }
        /^export PATH=\/usr\/sbin:\/usr\/bin:\/sbin:\/bin$/ || /^umask 077$/ { next }
        $0 == "unset options" || $0 == "unset options kernel cmdline_params verbose brunch_bootsplash" {
            print "unset options kernel cmdline_params verbose brunch_bootsplash"; next
        }
        $0 == "declare -a options_vals cmdline_vals kernels" { next }
        /source \/mnt\/stateful_partition\/unencrypted\/brunch_config\/efi\/boot\/settings\.cfg/ {
            print "if [ -f /mnt/stateful_partition/unencrypted/brunch_config/efi/boot/settings.cfg ] && [ ! -L /mnt/stateful_partition/unencrypted/brunch_config/efi/boot/settings.cfg ]; then"
            print "  while IFS= read -r _cfg_line || [ -n \"$_cfg_line\" ]; do"
            print "    case \"$_cfg_line\" in"
            print "      options=*) _v=${_cfg_line#options=}; _v=${_v#\\\"}; _v=${_v%\\\"}; options=\"$_v\" ;;"
            print "      kernel=*) _v=${_cfg_line#kernel=}; _v=${_v#\\\"}; _v=${_v%\\\"}; kernel=\"$_v\" ;;"
            print "      cmdline_params=*) _v=${_cfg_line#cmdline_params=}; _v=${_v#\\\"}; _v=${_v%\\\"}; cmdline_params=\"$_v\" ;;"
            print "      verbose=*) _v=${_cfg_line#verbose=}; _v=${_v#\\\"}; _v=${_v%\\\"}; verbose=\"$_v\" ;;"
            print "      brunch_bootsplash=*) _v=${_cfg_line#brunch_bootsplash=}; _v=${_v#\\\"}; _v=${_v%\\\"}; brunch_bootsplash=\"$_v\" ;;"
            print "    esac"
            print "  done < /mnt/stateful_partition/unencrypted/brunch_config/efi/boot/settings.cfg"
            print "fi"
            next
        }
        $0 == "    toggle_option()    {" || $0 == "    toggle_option() {" {
            print "    toggle_option() {"
            print "      local option=$2"
            print "      if [[ ${selected[option]:-} == true ]]; then selected[option]=; else selected[option]=true; fi"
            print "    }"
            in_t = 1; next
        }
        in_t && $0 == "    }" { in_t = 0; next }
        in_t { next }
        $0 == "selected_cmdline_params=\"$selected_cmdline_params $returned_values\"" || $0 == "selected_cmdline_params=\"${_cmd_toks[*]}\"" {
            print "returned_values=$(printf \"%s\" \"$returned_values\" | tr -cd \"A-Za-z0-9_=.,:/+ -\")"
            print "read -r -a _cmd_toks <<< \"$selected_cmdline_params $returned_values\""
            print "selected_cmdline_params=\"${_cmd_toks[*]}\""
            next
        }
        index($0, "/efi/boot/template.cfg ") > 0 {
            print "cfg_tpl=\"/mnt/stateful_partition/unencrypted/brunch_config/efi/boot/template.cfg\""
            print "cfg_dst=\"/mnt/stateful_partition/unencrypted/brunch_config/efi/boot/settings.cfg\""
            print "[ ! -L \"$cfg_tpl\" ] && [ ! -L \"$cfg_dst\" ] || { echo \"Refusing symlink config path.\" >&2; exit 1; }"
            print "umask 077"
            print "cfg_tmp=$(mktemp \"/mnt/stateful_partition/unencrypted/brunch_config/efi/boot/.settings.cfg.tmp.XXXXXX\") || { echo \"Failed to create temp config.\" >&2; exit 1; }"
            print "BRUNCH_OPT=\"$selected_options\" BRUNCH_KERN=\"/kernel-$selected_kernel\" BRUNCH_CMD=\"$selected_cmdline_params\" BRUNCH_VERB=\"$verbose_mode\" BRUNCH_SPLASH=\"$selected_bootsplash\" awk '\''"
            print "  /^options=\"\"/ { print \"options=\\\"\" ENVIRON[\"BRUNCH_OPT\"] \"\\\"\"; next }"
            print "  /^kernel=\"\\/kernel\"/ { print \"kernel=\\\"\" ENVIRON[\"BRUNCH_KERN\"] \"\\\"\"; next }"
            print "  /^cmdline_params=\"\"/ { print \"cmdline_params=\\\"\" ENVIRON[\"BRUNCH_CMD\"] \"\\\"\"; next }"
            print "  /^verbose=0/ { print \"verbose=\" ENVIRON[\"BRUNCH_VERB\"]; next }"
            print "  /^brunch_bootsplash=\"default\"/ { print \"brunch_bootsplash=\\\"\" ENVIRON[\"BRUNCH_SPLASH\"] \"\\\"\"; next }"
            print "  { print }"
            print "'\'' \"$cfg_tpl\" > \"$cfg_tmp\""
            print "if [ $? -ne 0 ]; then rm -f -- \"$cfg_tmp\"; echo \"Failed to generate Brunch configuration.\" >&2; exit 1; fi"
            print "chmod 0600 \"$cfg_tmp\" 2>/dev/null || true"
            print "if ! mv -f -- \"$cfg_tmp\" \"$cfg_dst\"; then rm -f -- \"$cfg_tmp\"; echo \"Failed to save Brunch configuration.\" >&2; exit 1; fi"
            skip_sed = 1; next
        }
        $0 == "returned_values=\"${returned_values//\\\"/}\"" { next }
        $0 == "returned_values=$(printf \"%s\" \"$returned_values\" | tr -cd \"[:print:]\")" { next }
        $0 == "returned_values=$(printf \"%s\" \"$returned_values\" | tr -cd \"A-Za-z0-9_=.,:/+ -\")" { next }
        $0 == "read -r -a _cmd_toks <<< \"$selected_cmdline_params $returned_values\"" { next }
        skip_sed && index($0, "sed -i ") == 1 { next }
        { skip_sed = 0; print }
    ' "$SETUP_SRC"
    } > "$TMP_FILE" &&
        [ "$(grep -cx 'merge_options' "$TMP_FILE")" = 1 ] &&
        [ "$(grep -c 'options_page1+=.*set-battery-limit' "$TMP_FILE")" = 1 ] &&
        [ "$(grep -Fc 'if ! mv -f -- "$cfg_tmp" "$cfg_dst"; then' "$TMP_FILE")" = 1 ] &&
        chmod 0755 "$TMP_FILE"; then
        set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
        if mv -f -- "$TMP_FILE" "${ROOT}/usr/sbin/brunch-setup"; then
            TMP_FILE=""
        else
            rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
            mark_err 2
        fi
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 2
    fi
else
    if [ -L "$SETUP_SRC" ]; then
        printf '99-config_editor: refusing symlink %s\n' "$SETUP_SRC" >&2
        mark_err 1
    else
        printf '99-config_editor: brunch-setup not found in rootfs (%s); skipping wrapper\n' "${ROOT:-/}"
    fi
fi

TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.edit-brunch-config.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'EDITCONFIG' && chmod 0755 "$TMP_FILE"
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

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
            env HOME=/root EXINIT= VIMINIT= "$real_ed" -- "$target_cfg"
            return $?
        fi
    done
    printf 'No editor (nano or vi) available to edit %s\n' "$target_cfg" >&2
    return 1
}

case "$(basename -- "$0")" in
    edit-grub-config) mode="grub" ;;
    *) mode="setup" ;;
esac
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
for pchk in /mnt /mnt/stateful_partition /mnt/stateful_partition/unencrypted "$MNT_CFG" /run; do
    if [ -L "$pchk" ]; then
        printf 'Refusing symlink path: %s\n' "$pchk" >&2
        exit 1
    fi
done

if [ -L /run/edit-brunch-config.lock ]; then
    printf 'Refusing symlink lock file\n' >&2
    exit 1
fi
exec 9>>/run/edit-brunch-config.lock
if ! flock -n 9; then
    printf 'Another edit-brunch-config instance is already running.\n' >&2
    exit 1
fi
chmod 0600 /run/edit-brunch-config.lock 2>/dev/null || true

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
if [ ! -b "$efi_part" ]; then
    printf 'EFI system partition %s not found\n' "$efi_part" >&2
    exit 1
fi

mkdir -p -m 0700 "$MNT_CFG"
chmod 0700 "$MNT_CFG"
if ! mount -o nosuid,nodev,noexec,fmask=0177,dmask=0077,quiet "$efi_part" "$MNT_CFG" 2>/dev/null; then
    mount -o nosuid,nodev,noexec "$efi_part" "$MNT_CFG"
fi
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

if [ "$mode" = "grub" ]; then
    if [ -f "${MNT_CFG}/efi/boot/grub.cfg" ] && [ ! -L "${MNT_CFG}/efi/boot/grub.cfg" ]; then
        open_editor "${MNT_CFG}/efi/boot/grub.cfg"
    else
        print_dualboot_msg
    fi
elif [ "$mode" = "settings" ]; then
    if [ -f "${MNT_CFG}/efi/boot/settings.cfg" ] && [ ! -L "${MNT_CFG}/efi/boot/settings.cfg" ]; then
        open_editor "${MNT_CFG}/efi/boot/settings.cfg"
    else
        print_dualboot_msg
    fi
else
    if [ -f "${MNT_CFG}/efi/boot/settings.cfg" ] && [ ! -L "${MNT_CFG}/efi/boot/settings.cfg" ]; then
        if [ -x /usr/sbin/brunch-setup ]; then
            /usr/sbin/brunch-setup
        else
            open_editor "${MNT_CFG}/efi/boot/settings.cfg"
        fi
    else
        print_dualboot_msg
    fi
fi

exit 0
EDITCONFIG
then
    set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/usr/sbin/edit-brunch-config"; then
        TMP_FILE=""
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 4
    fi
else
    rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    mark_err 4
fi

if ! {
    tmp_l1=$(mktemp "${ROOT}/usr/sbin/.edit-grub-config.lnk.XXXXXX") && rm -f -- "$tmp_l1" && \
    ln -snf edit-brunch-config "$tmp_l1" && set_selinux_ctx "$tmp_l1" "" "u:object_r:cros_unconfined_exec:s0" && \
    mv -f -- "$tmp_l1" "${ROOT}/usr/sbin/edit-grub-config"
}; then
    rm -f -- "${tmp_l1:-}" 2>/dev/null || true
    mark_err 8
fi

if [ -d "${ROOT}/usr/bin" ]; then
    if ! {
        tmp_l2=$(mktemp "${ROOT}/usr/bin/.edit-brunch-config.lnk.XXXXXX") && rm -f -- "$tmp_l2" && \
        ln -snf ../sbin/edit-brunch-config "$tmp_l2" && set_selinux_ctx "$tmp_l2" "" "u:object_r:cros_unconfined_exec:s0" && \
        mv -f -- "$tmp_l2" "${ROOT}/usr/bin/edit-brunch-config"
    }; then
        rm -f -- "${tmp_l2:-}" 2>/dev/null || true
        mark_err 16
    fi
    if ! {
        tmp_l3=$(mktemp "${ROOT}/usr/bin/.edit-grub-config.lnk.XXXXXX") && rm -f -- "$tmp_l3" && \
        ln -snf ../sbin/edit-brunch-config "$tmp_l3" && set_selinux_ctx "$tmp_l3" "" "u:object_r:cros_unconfined_exec:s0" && \
        mv -f -- "$tmp_l3" "${ROOT}/usr/bin/edit-grub-config"
    }; then
        rm -f -- "${tmp_l3:-}" 2>/dev/null || true
        mark_err 32
    fi
fi

exit "$ret"
