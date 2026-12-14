export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 022
unset CDPATH ENV BASH_ENV
SCRIPT_DIR=$ROOTC/patches
ROOT=${TARGET_ROOT:-}
if [ -z "$ROOT" ] && [ -d /roota/etc ]; then ROOT=/roota; fi
while [ "${ROOT%/}" != "$ROOT" ]; do ROOT=${ROOT%/}; done
ROOT_DIR=${ROOT:-/}
if [ -n "$ROOT" ]; then
    [ "$(readlink -f "$ROOT")" = "$ROOT" ] && [ -d "$ROOT/etc" ] && [ ! -L "$ROOT/etc" ] ||
        { echo "Invalid offline target $ROOT" >&2; exit 1; }
    LIVE=0
else
    LIVE=1
fi
SYSFS_ROOT=${BRUNCH_SYSFS:-/sys}
is_asus_x1607ca() {
    grep -qxF 'ASUSTeK COMPUTER INC.' "$SYSFS_ROOT/class/dmi/id/sys_vendor" &&
        grep -qxF X1607CA "$SYSFS_ROOT/class/dmi/id/board_name"
}
has_opt() {
    case ",${OPTIONS:-}," in *,"$1",*) return 0 ;; *) return 1 ;; esac
}
_patch_uid=$(id -u) || exit 1
run_priv() {
    if [ "$_patch_uid" = 0 ]; then "$@"; else sudo "$@"; fi
}
set_selinux_ctx() {
    case "${3:-$2}" in u:object_r:*:s0) ;; *) return 1 ;; esac
    run_priv setfattr -h -n security.selinux -v "${3:-$2}" -- "$1" ||
        { echo "Cannot label $1 as ${3:-$2}" >&2; return 1; }
}
restore_selinux() { set_selinux_ctx "$@"; }
patch_include() {
    case "$1" in lib/*.inc|packages/*.inc) ;; *) return 1 ;; esac
    case "$1" in *..*|*[!A-Za-z0-9._/-]*) return 1 ;; esac
    [ -f "$SCRIPT_DIR/$1" ] && [ "$(readlink -f "$SCRIPT_DIR/$1")" = "$SCRIPT_DIR/$1" ] &&
        [ "$(stat -c '%u:%g:%a' "$SCRIPT_DIR/${1%/*}")" = 0:0:755 ] &&
        [ "$(stat -c '%u:%g:%a' "$SCRIPT_DIR/$1")" = 0:0:644 ] ||
        { echo "Untrusted patch include $1" >&2; return 1; }
    . "$SCRIPT_DIR/$1"
}
target_tool() {
    _tool=$ROOT$1
    shift
    [ -x "$_tool" ] || return 127
    if [ "$LIVE" = 1 ]; then "$_tool" "$@"; else
        "$ROOT/lib64/ld-linux-x86-64.so.2" --library-path "$ROOT/usr/lib64:$ROOT/lib64" "$_tool" "$@"
    fi
}
ensure_dir_ctx() {
    dir_p="$1"; ctx_p="${3:-$2}"
    if [ -L "$dir_p" ]; then
        printf 'ERROR: Refusing symlink directory %s\n' "$dir_p" >&2
        exit 1
    fi
    if [ -d "$dir_p" ]; then
        [ "$(readlink -f "$dir_p")" = "$dir_p" ] || exit 1
    else
        ( ensure_dir_ctx "$(dirname -- "$dir_p")" "$ctx_p" ) || exit 1
        run_priv mkdir -p -m 0755 -- "$dir_p" || exit 1
        run_priv chown 0:0 -- "$dir_p" || exit 1
        restore_selinux "$dir_p" "" "$ctx_p" || exit 1
    fi
}

atomic_install_file() (
    set -e
    src="$1"; _ai_dst="$2"; mode="$3"; ref="$4"; ctx="$5"
    if [ -L "$_ai_dst" ] || [ -d "$_ai_dst" ]; then
        printf 'ERROR: Refusing symlink/directory target %s\n' "$_ai_dst" >&2
        exit 1
    fi
    d_dir=$(dirname -- "$_ai_dst"); d_base=$(basename -- "$_ai_dst")
    case "$d_dir" in
        "$ROOT"/etc/*) dir_ctx=u:object_r:cros_conf_file:s0 ;;
        "$ROOT"/usr/share/*) dir_ctx=u:object_r:cros_usr_dirs:s0 ;;
        *) dir_ctx=u:object_r:cros_system_file:s0 ;;
    esac
    ensure_dir_ctx "$d_dir" "${7:-$dir_ctx}" || exit 1
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX") || exit 1
    trap 'rm -f "$STAGING_TMP"' EXIT
    run_priv cp -f -- "$src" "$STAGING_TMP" || exit 1
    run_priv chown 0:0 -- "$STAGING_TMP" || exit 1
    run_priv chmod "$mode" -- "$STAGING_TMP" || exit 1
    restore_selinux "$STAGING_TMP" "$ref" "$ctx" || exit 1
    case "$_ai_dst" in
        "$ROOT"/etc/*|"$ROOT"/lib/udev/*)
            original_hash=$(sha256sum < "$src") || exit 1
            [ "$(sha256sum < "$STAGING_TMP")" = "$original_hash" ] || exit 1 ;;
    esac
    run_priv mv -fT -- "$STAGING_TMP" "$_ai_dst" || exit 1
    trap - EXIT
)

patch_skip() {
    echo "Brunch: ${0##*/} skipped: $*" >&2
    exit 0
}

patch_result() {
    if [ "$1" -ne 0 ]; then
        echo "Brunch: ${0##*/} rc=$1 (${PATCH_STEP:-apply})" >&2
    fi
    if [ "$1" -ne 0 ] && [ "$ROOT" = /roota ] && [ "$ROOTC" = /rootc ]; then
        (
            umask 077
            log=/roota/etc/brunch-patch-failures
            [ ! -L "$log" ] && { [ ! -e "$log" ] || [ -f "$log" ]; } || exit 1
            printf '%s rc=%s\n' "${0##*/}" "$1" >> "$log" &&
                setfattr -h -n security.selinux -v u:object_r:cros_conf_file:s0 "$log"
        ) || echo "Brunch: could not persist failure for $0" >&2
    fi
    return 0
}
trap 'patch_result "$?"' EXIT

find_ld_linux() {
    [ -x "$ROOT/lib64/ld-linux-x86-64.so.2" ] || return 1
    printf '%s\n' "$ROOT/lib64/ld-linux-x86-64.so.2"
}

extract_package() (
    pkg=$1
    shift
    [ -s "$pkg" ] && [ ! -L "$pkg" ] || exit 1
    list=$(mktemp /tmp/brunch-members.XXXXXXXX) || exit 1
    trap 'rm -f -- "$list"' EXIT
    trap 'exit 1' INT HUP TERM
    tar --no-same-owner --no-same-permissions "$@" -zxvf "$pkg" -C "$ROOT_DIR" > "$list" || exit 1
    [ -s "$list" ] || exit 1
    while IFS= read -r ent; do
        ent=${ent#./}
        ent=${ent%/}
        case "$ent" in
            ""|.|etc|usr|lib|lib64|usr/bin|usr/sbin|usr/lib|usr/lib64|usr/share) continue ;;
            ..|/*|../*|*/..|*/../*) exit 1 ;;
            etc/*) ctx=u:object_r:cros_conf_file:s0 ;;
            *) ctx=u:object_r:cros_system_file:s0 ;;
        esac
        set_selinux_ctx "$ROOT/$ent" "$ctx" || exit 1
    done < "$list"
)
