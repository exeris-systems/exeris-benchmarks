#!/usr/bin/env bash
# pve-create-loopback-guest.sh — create and start the guest of topology single-guest-loopback, or with
# GUEST_SET=three the three guests that repeat its diagnostic over a bridge on the same host.
#
# Runs on the Proxmox host as root, from standard input; the guest user's public key is an argument:
#   ssh root@<host> "bash -s -- '$(cat ~/.ssh/id_ed25519.pub)'" < scripts/pve-create-loopback-guest.sh
#
# Refuses when the VM id or name is taken, or when the storage would keep less than MIN_FREE_GB after
# the disk is full, when the host has another CPU layout than the pinning assumes, or when the CPUs the
# guest will be pinned to are already in use. It pins nothing: run pve-thread-layout.sh apply after every start of the guest.
set -euo pipefail
# PVE_GUEST_NAME_SUFFIX is appended to every guest name (empty by default): give the value the guests
# of the host were created with.
SFX="${PVE_GUEST_NAME_SUFFIX:-}"

KEY="${1:?usage: pve-create-loopback-guest.sh '<ssh public key>'}"
TAG="${PVE_GUEST_TAG:-exb}"
# vmid|name|vCPUs|memory MB|disk GB|MAC (empty: chosen by Proxmox)
# The three-guest target has the loopback guest's memory, so the JVMs choose the same heap limits.
case "${GUEST_SET:-loopback}" in
  loopback) GUESTS="${VMID:-7811}|exb-loop${SFX}|20|16384|${DISK_GB:-32}|" ;;
  three) GUESTS="7821|exb2-sut${SFX}|4|16384|16|BC:24:11:78:21:01
7822|exb2-db${SFX}|8|8192|16|BC:24:11:78:21:02
7823|exb2-loadgen${SFX}|8|4096|16|BC:24:11:78:21:03" ;;
  *) echo "ERROR: GUEST_SET is loopback or three" >&2; exit 2 ;;
esac
STORAGE="${STORAGE:-local-lvm}"; BRIDGE="${BRIDGE:-vmbr0}"
MIN_FREE_GB="${MIN_FREE_GB:-20}"
IMAGE_BASE=https://cloud-images.ubuntu.com/noble/current
IMAGE_NAME=noble-server-cloudimg-amd64.img
die() { echo "ERROR: $*" >&2; exit 2; }

[[ "$KEY" == ssh-* ]] || die "the argument is not an SSH public key"
DISK_GB=0 MEMORY_MB=0
while IFS='|' read -r id name _ memory disk _; do
  ! compgen -G "/etc/pve/nodes/*/*/${id}.conf" >/dev/null || die "VM id ${id} is taken"
  ! grep -lqs "^name: ${name}$" /etc/pve/nodes/*/qemu-server/*.conf || die "a guest named ${name} exists"
  DISK_GB=$((DISK_GB + disk)) MEMORY_MB=$((MEMORY_MB + memory))
done <<<"$GUESTS"
free_gb="$(pvesm status --storage "$STORAGE" | awk 'NR == 2 { print int($6 / 1048576) }')"
echo "storage ${STORAGE}: ${free_gb} GB free, disk ${DISK_GB} GB"
(( free_gb - DISK_GB >= MIN_FREE_GB )) || die "less than ${MIN_FREE_GB} GB would remain on ${STORAGE}"
available_mb="$(awk '/^MemAvailable/ { print int($2 / 1024) }' /proc/meminfo)"
(( available_mb >= MEMORY_MB + 4096 )) || die "${available_mb} MB memory available, the guests need ${MEMORY_MB} and 4096 for the host"

[[ -d "/sys/class/net/${BRIDGE}/bridge" ]] || die "no bridge ${BRIDGE}"
[[ "$(cat /sys/devices/system/cpu/cpu2/topology/thread_siblings_list)" == 2,18 && "$(nproc)" == 32 ]] \
  || die "CPU 2 and 18 are not siblings on a 32-thread host"
busy() { awk '/^cpu(2|3|8|9|1[0-5]|18|19|2[4-9]|3[01]) / { i += $5 + $6; for (k = 2; k <= 9; k++) t += $k } END { print t, i }' /proc/stat; }
read -r t0 i0 <<<"$(busy)"; sleep 10; read -r t1 i1 <<<"$(busy)"
used=$(( 100 - 100 * (i1 - i0) / (t1 - t0) ))
echo "the guest's host CPUs are ${used} % busy without it"
(( used <= 5 )) || die "other work uses these CPUs"

work="$(mktemp -d /var/tmp/exb-image.XXXXXX)"
trap 'rm -rf "$work"' EXIT
curl -fsS -o "$work/$IMAGE_NAME" "$IMAGE_BASE/$IMAGE_NAME"
curl -fsS "$IMAGE_BASE/SHA256SUMS" | grep " \*\?${IMAGE_NAME}$" > "$work/sum"
(cd "$work" && sha256sum -c sum)
printf '%s\n' "$KEY" > "$work/key"

while IFS='|' read -r id name vcpus memory disk mac; do
  qm create "$id" --name "$name" --tags "$TAG" --ostype l26 \
    --cpu host --sockets 1 --cores "$vcpus" --numa 0 --memory "$memory" --balloon 0 \
    --scsihw virtio-scsi-single --scsi0 "${STORAGE}:0,import-from=${work}/${IMAGE_NAME},iothread=1,discard=on" \
    --net0 "virtio${mac:+=$mac},bridge=${BRIDGE},queues=4" --ide2 "${STORAGE}:cloudinit" --boot order=scsi0 \
    --serial0 socket --vga serial0 --ciuser ubuntu --sshkeys "$work/key" --ipconfig0 ip=dhcp </dev/null
  qm resize "$id" scsi0 "${disk}G" </dev/null
  qm start "$id" </dev/null
  echo "created and started ${name} (${id}), $(qm config "$id" </dev/null | sed -n 's/^net0:.*virtio=\([0-9A-F:]*\).*/MAC \1/p')"
done <<<"$GUESTS"
# The guests get their addresses by DHCP: look the MACs up in the router's lease list, or in the
# neighbour table of a machine on the same network.
