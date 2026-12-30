#!/usr/bin/env bash
# pve-create-loopback-guest.sh — create and start the guest of topology single-guest-loopback.
#
# Runs on the Proxmox host as root, from standard input; the guest user's public key is an argument:
#   ssh root@<host> "bash -s -- '$(cat ~/.ssh/id_ed25519.pub)'" < scripts/pve-create-loopback-guest.sh
#
# Refuses when the VM id or name is taken, or when the storage would keep less than MIN_FREE_GB after
# the disk is full. It pins nothing: run pve-thread-layout.sh apply after every start of the guest.
set -euo pipefail

KEY="${1:?usage: pve-create-loopback-guest.sh '<ssh public key>'}"
VMID="${VMID:-7811}"; NAME=exb-loop-sw78235; TAG=sw78235
STORAGE="${STORAGE:-local-lvm}"; BRIDGE="${BRIDGE:-vmbr0}"
DISK_GB="${DISK_GB:-32}"; MIN_FREE_GB="${MIN_FREE_GB:-20}"; MEMORY_MB=16384; VCPUS=20
IMAGE_BASE=https://cloud-images.ubuntu.com/noble/current
IMAGE_NAME=noble-server-cloudimg-amd64.img
die() { echo "ERROR: $*" >&2; exit 2; }

[[ "$KEY" == ssh-* ]] || die "the argument is not an SSH public key"
! compgen -G "/etc/pve/nodes/*/*/${VMID}.conf" >/dev/null || die "VM id ${VMID} is taken"
! grep -lqs "^name: ${NAME}$" /etc/pve/nodes/*/qemu-server/*.conf || die "a guest named ${NAME} exists"
free_gb="$(pvesm status --storage "$STORAGE" | awk 'NR == 2 { print int($6 / 1048576) }')"
echo "storage ${STORAGE}: ${free_gb} GB free, disk ${DISK_GB} GB"
(( free_gb - DISK_GB >= MIN_FREE_GB )) || die "less than ${MIN_FREE_GB} GB would remain on ${STORAGE}"
available_mb="$(awk '/^MemAvailable/ { print int($2 / 1024) }' /proc/meminfo)"
(( available_mb >= MEMORY_MB + 4096 )) || die "${available_mb} MB memory available, the guest needs ${MEMORY_MB} and 4096 for the host"

work="$(mktemp -d /var/tmp/exb-image.XXXXXX)"
trap 'rm -rf "$work"' EXIT
curl -fsS -o "$work/$IMAGE_NAME" "$IMAGE_BASE/$IMAGE_NAME"
curl -fsS "$IMAGE_BASE/SHA256SUMS" | grep " \*\?${IMAGE_NAME}$" > "$work/sum"
(cd "$work" && sha256sum -c sum)
printf '%s\n' "$KEY" > "$work/key"

qm create "$VMID" --name "$NAME" --tags "$TAG" --ostype l26 \
  --cpu host --sockets 1 --cores "$VCPUS" --numa 0 --memory "$MEMORY_MB" --balloon 0 \
  --scsihw virtio-scsi-single --scsi0 "${STORAGE}:0,import-from=${work}/${IMAGE_NAME},iothread=1,discard=on" \
  --net0 "virtio,bridge=${BRIDGE},queues=4" --ide2 "${STORAGE}:cloudinit" --boot order=scsi0 \
  --serial0 socket --vga serial0 --ciuser ubuntu --sshkeys "$work/key" --ipconfig0 ip=dhcp
qm resize "$VMID" scsi0 "${DISK_GB}G"
qm start "$VMID"
echo "created and started ${NAME} (${VMID})"
mac="$(qm config "$VMID" | sed -n 's/^net0:.*virtio=\([0-9A-F:]*\).*/\1/p')"
echo "find its address with the router's lease list, MAC ${mac}, or from a machine on the same network"
