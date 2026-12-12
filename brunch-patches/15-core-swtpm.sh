#!/bin/sh
# Create an Upstart service for the software TPM simulator using a root-only UNIX control socket.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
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
        chcon -h --reference="$ref" -- "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon -h -- "$ctx" "$dst" 2>/dev/null && return 0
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
}

if ! TMP_CONF=$(mktemp "${ROOT}/etc/init/.tpm2-simulator.conf.tmp.XXXXXX"); then
    TMP_CONF=""
    mark_err 1
else
    if cat > "$TMP_CONF" <<'SWTPM' && chmod 0644 "$TMP_CONF"
stop on stopping boot-services and stopped trunksd

oom score -100

respawn
respawn limit 5 30

pre-start script
  umask 077
  export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
  for d in /mnt/stateful_partition/brunch /mnt/stateful_partition/brunch/swtpm /run/swtpm; do
    [ ! -L "$d" ] || exit 1
  done
  mkdir -p -m 0700 /mnt/stateful_partition/brunch/swtpm /run/swtpm
  chown 0:0 /mnt/stateful_partition/brunch /mnt/stateful_partition/brunch/swtpm /run/swtpm
  chmod 0700 /mnt/stateful_partition/brunch /mnt/stateful_partition/brunch/swtpm /run/swtpm
  find /mnt/stateful_partition/brunch/swtpm -maxdepth 1 -type f -exec chown 0:0 -- {} + -exec chmod 0600 -- {} + 2>/dev/null || true
  if [ -L /run/swtpm/ctrl.sock ] || [ -S /run/swtpm/ctrl.sock ] || [ -f /run/swtpm/ctrl.sock ]; then
    rm -f -- /run/swtpm/ctrl.sock
  fi
  modprobe tpm_vtpm_proxy 2>/dev/null || true
end script

script
  umask 077
  export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
  SWTPM_BIN=""
  for cand in /usr/bin/swtpm /usr/sbin/swtpm; do
    if [ -x "$cand" ] && [ ! -d "$cand" ]; then
      SWTPM_BIN="$cand"
      break
    fi
  done
  [ -n "$SWTPM_BIN" ] || exit 1
  exec "$SWTPM_BIN" chardev --vtpm-proxy --tpm2 \
    --tpmstate dir=/mnt/stateful_partition/brunch/swtpm \
    --ctrl type=unixio,path=/run/swtpm/ctrl.sock,mode=0600 \
    --flags startup-clear
end script

post-start script
  i=0
  while [ ! -c /dev/tpm0 ] && [ ! -c /dev/tpmrm0 ] && [ "$i" -lt 300 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -c /dev/tpm0 ] || [ -c /dev/tpmrm0 ]
end script

post-stop script
  rm -f -- /run/swtpm/ctrl.sock
  sync
end script
SWTPM
    then
        set_selinux_ctx "$TMP_CONF" "" "u:object_r:cros_conf_file:s0"
        if mv -f -- "$TMP_CONF" "${ROOT}/etc/init/tpm2-simulator.conf"; then
            TMP_CONF=""
        else
            rm -f -- "$TMP_CONF"
            TMP_CONF=""
            mark_err 1
        fi
    else
        rm -f -- "$TMP_CONF"
        TMP_CONF=""
        mark_err 1
    fi
fi

exit "$ret"
