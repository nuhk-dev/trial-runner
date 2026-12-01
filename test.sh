#!/usr/bin/env bash
set -uo pipefail

IMAGE="${1:-}"
if [ -z "$IMAGE" ]; then
  echo "usage: $0 IMAGE" >&2
  exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FAILED=0

pass() { printf 'PASS: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; FAILED=1; }

if [ ! -e /dev/kvm ]; then
  echo "FAIL: /dev/kvm is not present; KVM is required" >&2
  exit 1
fi
if [ "$(stat -c '%a' /dev/kvm 2>/dev/null || echo '')" != "666" ]; then
  sudo chmod 0666 /dev/kvm || true
fi
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "FAIL: /dev/kvm is not readable and writable" >&2
  exit 1
fi

TMP="$(mktemp -d "$ROOT/.vmtest.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

cpath() { printf '/workspace/%s' "${1#"$ROOT"/}"; }

# vmrun HOSTDIR [VM-RUN OPTIONS...] -- COMMAND...
vmrun() {
  local hostdir="$1"
  shift
  local opts=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    opts+=("$1")
    shift
  done
  if [ "$#" -eq 0 ]; then
    echo "internal error: vmrun needs --" >&2
    return 2
  fi
  shift
  docker run --rm --device /dev/kvm \
    --user "$(id -u):$(id -g)" \
    -v "$ROOT:/workspace" \
    --entrypoint /usr/local/bin/vm-run \
    "$IMAGE" "${opts[@]}" "$(cpath "$hostdir")" -- "$@"
}

# Serial console lines may end with CR; normalise before matching.
norm() { tr -d '\r' <"$1" >"$1.norm"; }
has_line() { grep -qx -- "$1" "$2.norm"; }
has_re() { grep -Eq -- "$1" "$2.norm"; }
dump() { sed 's/^/    /' "$1.norm"; }

# 1. Runs as root and sees a file the host placed in DIR.
D="$TMP/root"
mkdir -p "$D"
printf 'hello-from-host\n' >"$D/hostfile"
OUT="$TMP/root.out"
vmrun "$D" -- bash -c 'printf "\nVM_UID=%s\n" "$(id -u)"; printf "VM_HOST=%s\n" "$(cat /job/hostfile)"' >"$OUT" 2>&1
RC=$?
norm "$OUT"
if [ "$RC" -eq 0 ] && has_line 'VM_UID=0' "$OUT" && has_line 'VM_HOST=hello-from-host' "$OUT"; then
  pass "command runs as root and sees the host file at /job"
else
  fail "root/host-file check (rc=$RC)"
  dump "$OUT"
fi

# 2. Root-only ext4 work inside the VM: loop mount, write, EXT4_IOC_SHUTDOWN,
#    unmount and mount again.
D="$TMP/ext4"
mkdir -p "$D"
cat >"$D/ext4.sh" <<'SCRIPT'
#!/bin/bash
set -euo pipefail
cd /tmp
dd if=/dev/zero of=/tmp/ext4.img bs=1M count=64 status=none
mkfs.ext4 -q -F /tmp/ext4.img
mkdir -p /mnt/ext4test
mount -o loop /tmp/ext4.img /mnt/ext4test
printf 'loop-file\n' >/mnt/ext4test/file
sync
python3 - <<'PY'
import fcntl
import os
import struct

fd = os.open('/mnt/ext4test', os.O_RDONLY)
flags = bytearray(struct.pack('I', 2))
fcntl.ioctl(fd, 0x8004587D, flags, False)
os.close(fd)
PY
umount /mnt/ext4test
mount -o loop /tmp/ext4.img /mnt/ext4test
cat /mnt/ext4test/file
umount /mnt/ext4test
printf '\nEXT4_OK\n'
SCRIPT
chmod 0755 "$D/ext4.sh"
OUT="$TMP/ext4.out"
vmrun "$D" -- bash /job/ext4.sh >"$OUT" 2>&1
RC=$?
norm "$OUT"
if [ "$RC" -eq 0 ] && has_line 'EXT4_OK' "$OUT"; then
  pass "loop ext4, EXT4_IOC_SHUTDOWN, unmount and remount"
else
  fail "ext4 check (rc=$RC)"
  dump "$OUT"
fi

# 3. setpriv drops to an ordinary user.
D="$TMP/setpriv"
mkdir -p "$D"
OUT="$TMP/setpriv.out"
vmrun "$D" -- bash -c 'printf "\nVM_NOBODY=%s\n" "$(setpriv --reuid=65534 --regid=65534 --clear-groups id -u)"' >"$OUT" 2>&1
RC=$?
norm "$OUT"
if [ "$RC" -eq 0 ] && has_line 'VM_NOBODY=65534' "$OUT"; then
  pass "setpriv --reuid=65534 --regid=65534 --clear-groups id -u prints 65534"
else
  fail "setpriv check (rc=$RC)"
  dump "$OUT"
fi

# 4. The VM reaches the internet through QEMU user networking.
D="$TMP/net"
mkdir -p "$D"
OUT="$TMP/net.out"
vmrun "$D" -- bash -c 'printf "\nVM_HTTP=%s\n" "$(curl -sS --max-time 30 -o /dev/null -w "%{http_code}" https://github.com)"' >"$OUT" 2>&1
RC=$?
norm "$OUT"
if [ "$RC" -eq 0 ] && has_re '^VM_HTTP=(2[0-9][0-9]|3[0-9][0-9])$' "$OUT"; then
  pass "VM reaches https://github.com"
else
  fail "network check (rc=$RC)"
  dump "$OUT"
fi

# 5. The command's exit status comes back unchanged.
D="$TMP/exit"
mkdir -p "$D"
OUT="$TMP/exit.out"
vmrun "$D" -- bash -c 'exit 7' >"$OUT" 2>&1
RC=$?
if [ "$RC" -eq 7 ]; then
  pass "exit status 7 comes back as 7"
else
  fail "exit-status check (rc=$RC)"
  norm "$OUT"
  dump "$OUT"
fi

# 6. A command past --timeout comes back as 125 quickly.
D="$TMP/timeout"
mkdir -p "$D"
OUT="$TMP/timeout.out"
START=$SECONDS
vmrun "$D" --timeout 20 -- sleep 120 >"$OUT" 2>&1
RC=$?
ELAPSED=$((SECONDS - START))
norm "$OUT"
if [ "$RC" -eq 125 ] && [ "$ELAPSED" -le 60 ] && has_re 'vm-run: timed out after 20s' "$OUT"; then
  pass "timeout returns 125 within 60s (rc=$RC, ${ELAPSED}s)"
else
  fail "timeout check (rc=$RC, ${ELAPSED}s)"
  norm "$OUT"
  dump "$OUT"
fi

# 7. Files written by the VM under /job are readable and removable by the host.
# 8. An argument with spaces, quotes, $(...) and a newline arrives unchanged.
D="$TMP/files"
mkdir -p "$D"
OUT="$TMP/files.out"
NASTY="spaces \"double\" 'single' \$(echo pwned) line1
line2"
printf '%s' "$NASTY" >"$TMP/expected"
vmrun "$D" -- bash -c 'printf "vm-data\n" > /job/vmfile; printf "%s" "$1" > /job/arg.out' _ "$NASTY" >"$OUT" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && [ -f "$D/vmfile" ] && [ "$(cat "$D/vmfile")" = "vm-data" ]; then
  pass "VM-written file is readable by the host user"
else
  fail "VM-written file check (rc=$RC)"
  norm "$OUT"
  dump "$OUT"
fi
if rm -f "$D/vmfile" && [ ! -e "$D/vmfile" ]; then
  pass "VM-written file is removable by the host user"
else
  fail "VM-written file is not removable by the host user"
fi
if [ "$RC" -eq 0 ] && cmp -s "$TMP/expected" "$D/arg.out"; then
  pass "argument with spaces, quotes, \$(...) and a newline arrives unchanged"
else
  fail "argument quoting check (rc=$RC)"
  norm "$OUT"
  dump "$OUT"
  if [ -f "$D/arg.out" ]; then
    echo "    expected: $(cat "$TMP/expected")"
    echo "    actual:   $(cat "$D/arg.out")"
  fi
fi

if [ "$FAILED" -eq 0 ]; then
  echo "ALL CHECKS PASSED"
else
  echo "SOME CHECKS FAILED"
fi
exit "$FAILED"
