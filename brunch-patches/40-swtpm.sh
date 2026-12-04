#!/bin/sh
# Create an Upstart service for the software TPM simulator using a root-only UNIX control socket.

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

mkdir -p "${ROOT}/etc/init"
TMP_CONF=""
cleanup() { [ -n "${TMP_CONF:-}" ] && rm -f -- "$TMP_CONF" || true; }
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

set_selinux_ctx() {
    dst="$1"
    ref="$2"
    ctx="$3"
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

TMP_CONF=$(mktemp "${ROOT}/etc/init/.tpm2-simulator.conf.tmp.XXXXXX")
if cat > "$TMP_CONF" <<'SWTPM' && chmod 0644 "$TMP_CONF" && mv -f "$TMP_CONF" "${ROOT}/etc/init/tpm2-simulator.conf"
stop on stopping boot-services and stopped trunksd

oom score -100

respawn

pre-start script
  umask 077
  for d in /mnt/stateful_partition/brunch /mnt/stateful_partition/brunch/swtpm /run/swtpm; do
    if [ -L "$d" ]; then
      exit 1
    fi
  done
  mkdir -p -m 0700 /mnt/stateful_partition/brunch/swtpm /run/swtpm
  chown 0:0 /mnt/stateful_partition/brunch /mnt/stateful_partition/brunch/swtpm /run/swtpm
  chmod 0700 /mnt/stateful_partition/brunch /mnt/stateful_partition/brunch/swtpm /run/swtpm
  find /mnt/stateful_partition/brunch/swtpm -maxdepth 1 -type f ! -type l -exec chown 0:0 {} + -exec chmod 0600 {} + 2>/dev/null || true
end script

expect fork

script
  umask 077
  modprobe tpm_vtpm_proxy 2>/dev/null || true
  SWTPM_BIN=""
  for cand in /usr/bin/swtpm /usr/sbin/swtpm; do
    if [ -x "$cand" ]; then
      SWTPM_BIN="$cand"
      break
    fi
  done
  [ -n "$SWTPM_BIN" ] || SWTPM_BIN="swtpm"
  "$SWTPM_BIN" chardev --daemon --vtpm-proxy --tpm2 \
    --tpmstate dir=/mnt/stateful_partition/brunch/swtpm \
    --ctrl type=unixio,path=/run/swtpm/ctrl.sock,mode=0600 \
    --flags startup-clear
  i=0
  while [ ! -c /dev/tpm0 ] && [ ! -c /dev/tpmrm0 ] && [ "$i" -lt 300 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -c /dev/tpm0 ] || [ -c /dev/tpmrm0 ]
end script

post-stop script
  pkill -f 'swtpm chardev.*--vtpm-proxy' 2>/dev/null || true
  rm -f /run/swtpm/ctrl.sock
  sync
end script
SWTPM
then
    TMP_CONF=""
    set_selinux_ctx "${ROOT}/etc/init/tpm2-simulator.conf" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
else
    rm -f -- "$TMP_CONF"
    TMP_CONF=""
    mark_err 1
fi

exit "$ret"
