#!/bin/bash

# Create a Proxmox VM with latest ubuntu & cloud_init
# be executed on a Proxmox host
# See also https://pve.proxmox.com/wiki/Cloud-Init_Support

# fail fast: abort on errors, unset variables and pipeline failures
set -euo pipefail

# The snippets dir in Proxmox
SNIPPETS_DIR=/var/lib/vz/snippets/
# ssh for root access
SSH_KEY=ssh_public_keys/my_key.pub
NFS_SERVER_IP=10.10.10.210

# load secrets
source secrets

# the SSH public key is mandatory: without it nobody could enter the VM
check_ssh_public_key() {
  [[ -s "$1" && $(grep -cvE '^\s*(#|$)' "$1") -eq 1 ]] &&
    grep -qE '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-|sk-)' "$1" &&
    ssh-keygen -l -f "$1" > /dev/null 2>&1
}
if ! check_ssh_public_key "$SSH_KEY"
  then
    echo "Error: missing or invalid SSH public key: $SSH_KEY"
    echo "Put there exactly one public key, e.g.: cp ~/.ssh/id_ed25519.pub $SSH_KEY"
    exit 1
fi
# type and key only: the comment could contain characters special for sed/yaml
SSH_PUBLIC_KEY=$(awk '/^(ssh-|ecdsa-|sk-)/ {print $1, $2}' "$SSH_KEY")

if [ $# -eq 0 ]
  then
    script_name=$(basename "$0")
    echo "Error: no arguments supplied"
    echo
    echo "Execute:"
    echo "$script_name 200            # manager: hostname swarm-200"
    echo "$script_name 206 monitor    # worker: hostname swarm-monitor, no keepalived"
    echo "sizes can be set with env vars, e.g. RAM=4096 DOCKER_DISK=30 CONTAINERD_DISK=20 ROOT_ADD=20"
    exit 1
fi

# assure ID is between permitted IP
# see /etc/shorewall/rules
# Check if the first parameter is a number
if ! [[ $1 =~ ^[0-9]+$ ]]; then
  echo "Error: parameter is not a number"
  exit 1
fi

# Check if the number is within the desired range
if (( $1 < 200 || $1 > 209 )); then
  echo "Error: Number is not within the range of 200-209"
  exit 1
fi

# Have the cloud-init snippet ready at something like
# customize: here we choose VMid 200, 201...
IP=$1
VM_ID="${IP}"

# optional name: a named node is a worker (no keepalived: it must not join the VIP election)
NAME="${2:-}"
if [[ -n "$NAME" && ! $NAME =~ ^[a-z][a-z0-9-]*$ ]]; then
  echo "Error: name can only have lowercase letters, digits and -"
  exit 1
fi
NODE_HOSTNAME="swarm-${NAME:-$VM_ID}"
# sizes (disks in GB)
RAM="${RAM:-10240}"
CORES="${CORES:-2}"
ROOT_ADD="${ROOT_ADD:-50}"
DOCKER_DISK="${DOCKER_DISK:-50}"
CONTAINERD_DISK="${CONTAINERD_DISK:-80}"
# 1 = include the docker disk (local volumes) in Proxmox backups
DOCKER_DISK_BACKUP="${DOCKER_DISK_BACKUP:-0}"

# Assure VM is not already present
if qm list | awk '{print $1}' | grep -x "$VM_ID" > /dev/null
  then
    echo "Error: VM with ID $VM_ID is already present"
    echo
    exit 1
fi

# Enable out traffic from Proxmox
iptables -I OUTPUT -j ACCEPT
# restore firewall rules even if the download fails
trap 'shorewall restart' EXIT
# Get image (always download fresh, never reuse a stale /tmp image)
wget --output-document=/tmp/downloaded_image.img https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img
# re-enable firewall rules
shorewall restart
trap - EXIT
qm create $VM_ID --name "swarm${NAME:+-}${NAME:-$IP}" --memory "$RAM" --cores "$CORES" --net0 virtio,bridge=vmbr1 --scsihw virtio-scsi-pci
qm set $VM_ID --scsi0 local-zfs:0,import-from=/tmp/downloaded_image.img,backup=0
# docker disk -> /var/lib/docker (local volumes + swarm raft state)
qm set $VM_ID --scsi1 "local-zfs:${DOCKER_DISK},backup=${DOCKER_DISK_BACKUP}"
# containerd disk -> /var/lib/containerd (Docker 29 image store: layers + build cache)
qm set $VM_ID --scsi2 "local-zfs:${CONTAINERD_DISK},backup=0"
# Use cloud-init
qm set $VM_ID --ide2 local-zfs:cloudinit
qm set $VM_ID --boot order=scsi0
# we may skip this, but is useful to see the output of cloud-init in Proxmox console
qm set $VM_ID --serial0 socket --vga serial0
# set cputype=host
qm set $VM_ID --cpu cputype=host
# key for cloudinit (user: ubuntu)
qm set $VM_ID --sshkey $SSH_KEY
qm set $VM_ID --agent enabled=1
qm set $VM_ID --ipconfig0 ip=10.10.10.${IP}/24,gw=10.10.10.254
# qm set $VM_ID --nameserver 10.64.0.1
qm set $VM_ID --nameserver 1.1.1.1
# start VM at proxmox boot
qm set $VM_ID --onboot 1
# set startup: order=9999020X
qm set $VM_ID --startup order=99990${IP}
# take the latest version of cloud-init
LATEST_CLOUD_INIT=`ls -v cloud-init/cloud_init_ubuntu26_04.yml | tail -n 1`
TEMPLATE_FILENAME=`basename ${LATEST_CLOUD_INIT}`
SNIPPET_FILENAME=VM_${VM_ID}_${TEMPLATE_FILENAME}
SNIPPET=${SNIPPETS_DIR}/${SNIPPET_FILENAME}
# copy template in proxmox snippet dir
# use path for cp to avoid using aliases
/usr/bin/cp $LATEST_CLOUD_INIT $SNIPPET
# customize hostname
sed -i "s/my_hostname/${NODE_HOSTNAME}/g" $SNIPPET
sed -i "s/my_domain/aaahoy.local/g" $SNIPPET
sed -i "s|my_ssh_public_key|${SSH_PUBLIC_KEY}|g" $SNIPPET
sed -i "s/SMB_USERNAME/${SMB_USERNAME}/g" $SNIPPET
sed -i "s/SMB_PASSWORD/${SMB_PASSWORD}/g" $SNIPPET
sed -i "s/NFS_SERVER_IP/${NFS_SERVER_IP}/g" $SNIPPET
if [[ -n "$NAME" ]]; then
  # worker: no keepalived
  sed -i -e '/^  - keepalived$/d' -e '/systemctl enable --now keepalived/d' $SNIPPET
fi
qm set $VM_ID --cicustom "user=local:snippets/${SNIPPET_FILENAME}"
# Resize disk
qm resize $VM_ID scsi0 "+${ROOT_ADD}G"
# Start VM
qm start $VM_ID

# Enter VM
echo
echo "VM $VM_ID created and started, enter with"
echo "ssh ubuntu@10.10.10.${VM_ID}"
echo
echo "check logs with:"
echo "sudo tail -f /var/log/cloud-init-output.log"
echo
echo "see cloudinit in vm with:"
echo "sudo vim /var/lib/cloud/instances/*/cloud-config.txt"
