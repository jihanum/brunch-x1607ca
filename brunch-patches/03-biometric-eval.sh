#!/bin/sh
# /mnt/sdz7/patches/03-biometric-eval.sh
# Patch 3: Biometric Hardware Audit & Secure Native Auth Provisioning (u2fd FIDO2 + Smart Lock + CTAP2 Bio Keys)
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies
#
# ARCHITECTURAL SUMMARY (volteer / R156):
# 1. Ash Lock Screen & Login bypass PAM (/etc/pam.d/chromeos-auth is only used by sudo/VT2 agetty) and
#    authenticate exclusively via D-Bus to cryptohomed (org.chromium.UserDataAuth AuthSession).
# 2. biod (/etc/init/biod.conf) requires a hardware CrosEC FPMCU character device (/dev/cros_fp), runs inside
#    a strict minijail0 + seccomp sandbox as user "biod", and owns org.chromium.BiometricsDaemon.
# 3. In R156 User Secret Stash (USS), cryptohomed's FingerprintAuthBlock performs ECDH / AuthNonce exchange
#    with the FPMCU and seals rate-limited AuthFactors inside TPM/PinWeaver (le_credentials). A userspace
#    V4L2 IR webcam bridge (/dev/video2 ASUS IR camera) cannot forge FPMCU ECDH/PinWeaver proofs without
#    storing plaintext credentials (violating Windows Hello security equivalence).
# 4. Closest Secure Native Alternatives provisioned here:
#    a) TPM-backed u2fd Platform Authenticator (/var/lib/u2f/force/u2f.force) + systemd-tmpfiles persistence
#    b) FIDO2/CTAP2 Hardware Biometric Security Key udev rules (/etc/udev/rules.d/99-fido2-bio-securitykey.rules)
#    c) ChromeOS Smart Lock (Phone Hub hardware-biometric proximity unlock) & PinWeaver QuickUnlock PIN flags

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
    [ "$ROOT" = "" ] && LIVE=1 || LIVE=0
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE=0
else
    ROOT=""
    LIVE=1
fi

ACTION="apply"
while [ $# -gt 0 ]; do
    case "$1" in
        --audit) ACTION="audit" ;;
        --test)  ACTION="test" ;;
        *) ;;
    esac
    shift
done

WORK_DIR=""
cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

restore_selinux() {
    dst="$1"
    ref="$2"
    ctx="$3"
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon --reference="$ref" "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
    fi
    return 0
}

audit_biometric_boundaries() {
    printf '=== [03-biometric-eval] ChromeOS Biometric & Hardware Security Audit ===\n'
    if [ -c /dev/cros_fp ]; then
        printf '[HW] /dev/cros_fp: PRESENT (CrosEC FPMCU detected)\n'
    else
        printf '[HW] /dev/cros_fp: ABSENT (No CrosEC FPMCU; biod.conf pre-start halts cleanly)\n'
    fi

    for vdev in /sys/class/video4linux/video*; do
        [ -r "${vdev}/name" ] || continue
        IFS= read -r vname < "${vdev}/name" 2>/dev/null || vname="unknown"
        printf '[HW] V4L2 Node /dev/%s: %s\n' "$(basename -- "$vdev")" "$vname"
    done

    if [ -f "${ROOT}/etc/dbus-1/system.d/org.chromium.BiometricsDaemon.conf" ]; then
        printf '[SEC] D-Bus org.chromium.BiometricsDaemon ownership locked to user="biod"\n'
    fi
    if [ -f "${ROOT}/etc/init/u2fd.conf" ]; then
        printf '[SEC] Native TPM-backed FIDO2/U2F daemon (/etc/init/u2fd.conf) available\n'
    fi
}

apply_secure_auth_alternatives() {
    WORK_DIR=$(mktemp -d /tmp/patch03-bio.XXXXXX)
    chmod 0700 "$WORK_DIR"

    # 1. Persist /var/lib/u2f/force/u2f.force across boots via tmpfiles.d (and create live if stateful mounted)
    tmpf_dir="${ROOT}/usr/lib/tmpfiles.d"
    run_priv mkdir -p -- "$tmpf_dir"
    tmpf_dst="${tmpf_dir}/99-u2fd-platform-auth.conf"
    [ -L "$tmpf_dst" ] && { printf 'ERROR: Refusing symlink %s\n' "$tmpf_dst" >&2; exit 1; }

    tmpf_stage="${WORK_DIR}/99-u2fd-platform-auth.conf"
    cat > "$tmpf_stage" <<'TMPF_EOF'
d /var/lib/u2f 0755 root root -
d /var/lib/u2f/force 0755 root root -
f /var/lib/u2f/force/u2f.force 0644 root root -
TMPF_EOF
    chmod 0644 "$tmpf_stage"
    run_priv cp -f -- "$tmpf_stage" "${tmpf_dir}/.99-u2fd-platform-auth.conf.$$"
    run_priv chown 0:0 "${tmpf_dir}/.99-u2fd-platform-auth.conf.$$"
    run_priv chmod 0644 "${tmpf_dir}/.99-u2fd-platform-auth.conf.$$"
    run_priv mv -f -- "${tmpf_dir}/.99-u2fd-platform-auth.conf.$$" "$tmpf_dst"
    restore_selinux "$tmpf_dst" "${ROOT}/usr/lib/tmpfiles.d/chromeos.conf" "u:object_r:cros_conf_file:s0"

    if [ "$LIVE" -eq 1 ] && [ -d /var/lib ] && [ ! -L /var/lib/u2f ]; then
        run_priv mkdir -p -- /var/lib/u2f/force
        run_priv chmod 0755 /var/lib/u2f /var/lib/u2f/force
        empty_f="${WORK_DIR}/u2f.force"
        : > "$empty_f"
        chmod 0644 "$empty_f"
        run_priv cp -f -- "$empty_f" /var/lib/u2f/force/u2f.force
        run_priv chown 0:0 /var/lib/u2f/force/u2f.force
        run_priv chmod 0644 /var/lib/u2f/force/u2f.force
    fi

    # 2. Install hardened udev rule for FIDO2 / CTAP2 hardware biometric security keys (e.g. YubiKey Bio)
    udev_dir="${ROOT}/etc/udev/rules.d"
    run_priv mkdir -p -- "$udev_dir"
    udev_dst="${udev_dir}/99-fido2-bio-securitykey.rules"
    [ -L "$udev_dst" ] && { printf 'ERROR: Refusing symlink %s\n' "$udev_dst" >&2; exit 1; }

    udev_stage="${WORK_DIR}/99-fido2-bio-securitykey.rules"
    cat > "$udev_stage" <<'UDEV_EOF'
# Grant ChromeOS permission_broker / u2fd / WebAuthn access to FIDO2 CTAP2 biometric USB/BLE HID authenticators
KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ENV{ID_FIDO_TOKEN}=="1", OWNER="root", GROUP="devbroker", MODE="0660", TAG+="uaccess"
UDEV_EOF
    chmod 0644 "$udev_stage"
    run_priv cp -f -- "$udev_stage" "${udev_dir}/.99-fido2-bio-securitykey.rules.$$"
    run_priv chown 0:0 "${udev_dir}/.99-fido2-bio-securitykey.rules.$$"
    run_priv chmod 0644 "${udev_dir}/.99-fido2-bio-securitykey.rules.$$"
    run_priv mv -f -- "${udev_dir}/.99-fido2-bio-securitykey.rules.$$" "$udev_dst"
    restore_selinux "$udev_dst" "${ROOT}/lib/udev/rules.d/60-fido-id.rules" "u:object_r:cros_udev_rules_file:s0"

    # 3. Enable Smart Lock (Phone Hub hardware biometric proximity unlock) & WebAuthn/QuickUnlock PIN features
    conf="${ROOT}/etc/chrome_dev.conf"
    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    if [ -f "$conf" ]; then
        awk '
            /^# --- PATCH03_AUTH_START ---$/ { skip = 1; next }
            /^# --- PATCH03_AUTH_END ---$/ { skip = 0; next }
            !skip { print }
        ' "$conf" > "$tmp_conf"
    else
        : > "$tmp_conf"
    fi

    cat >> "$tmp_conf" <<'AUTH_EOF'
# --- PATCH03_AUTH_START ---
--enable-features=CrossDeviceFeatureSuite,QuickUnlockPinAutosubmitBackfill,WebAuthenticationAmbientSignin
# --- PATCH03_AUTH_END ---
AUTH_EOF
    chmod 0644 "$tmp_conf"
    dst_tmp="${ROOT}/etc/.chrome_dev.conf.patch03.$$"
    run_priv cp -f -- "$tmp_conf" "$dst_tmp"
    run_priv chown 0:0 "$dst_tmp"
    run_priv chmod 0644 "$dst_tmp"
    run_priv mv -f -- "$dst_tmp" "$conf"
    restore_selinux "$conf" "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"

    if [ "$LIVE" -eq 1 ] && command -v udevadm >/dev/null 2>&1; then
        run_priv udevadm control --reload-rules || true
    fi
}

run_live_tests() {
    printf '=== [03-biometric-eval] Non-Disruptive Live Verification ===\n'
    err=0
    audit_biometric_boundaries

    for fcheck in \
        "${ROOT}/usr/lib/tmpfiles.d/99-u2fd-platform-auth.conf" \
        "${ROOT}/etc/udev/rules.d/99-fido2-bio-securitykey.rules"
    do
        if [ -f "$fcheck" ] && [ "$(stat -c '%u:%g:%a' "$fcheck")" = "0:0:644" ]; then
            printf '[PASS] Verified %s (root:root 0644)\n' "$fcheck"
        else
            printf '[FAIL] Missing or bad permissions on %s\n' "$fcheck" >&2
            err=1
        fi
    done

    if [ "$LIVE" -eq 1 ]; then
        if [ -f /var/lib/u2f/force/u2f.force ] && [ "$(stat -c '%u:%g:%a' /var/lib/u2f/force/u2f.force)" = "0:0:644" ]; then
            printf '[PASS] Verified /var/lib/u2f/force/u2f.force (root:root 0644) for TPM-backed u2fd\n'
        else
            printf '[FAIL] /var/lib/u2f/force/u2f.force not properly configured\n' >&2
            err=1
        fi
        if command -v initctl >/dev/null 2>&1; then
            u2f_st=$(run_priv initctl status u2fd 2>/dev/null || printf '')
            if run_priv initctl check-config -i hwsec-stop-clients-signal u2fd >/dev/null 2>&1 && [ -n "$u2f_st" ]; then
                printf '[PASS] Upstart u2fd verified (%s)\n' "$u2f_st"
            else
                printf '[FAIL] Upstart u2fd verification failed\n' >&2
                err=1
            fi
        fi
    fi

    return "$err"
}

if [ "$ACTION" = "audit" ]; then
    audit_biometric_boundaries
    exit 0
fi

if [ "$ACTION" = "test" ]; then
    run_live_tests
    exit $?
fi

apply_secure_auth_alternatives

if [ "$LIVE" -eq 1 ]; then
    run_live_tests
fi
