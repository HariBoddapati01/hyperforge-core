#cloud-config
# Runs on the KVM host at boot: pull the lab guest image and define/start it.
# The AMI (built by hyperforge-bakery/packer/kvm-host) already has
# qemu-system-x86, libvirt, virt-install, and the aws cli installed.
#
# --cpu host-passthrough exposes VT-x to the guest so hypervisor products
# (Nutanix AHV/AOS, HPE VME) can run their own VMs one level deeper.
#
# Sentinel contract, polled over SSM by hyperforge-flows/scripts/wait-for-guest.sh:
#   /var/run/hyperforge-guest-started  every step succeeded and the domain is running
#   /var/run/hyperforge-guest-failed   a step failed; the file names the command
#
# The work is one bash script with fail-fast enabled rather than a list of
# runcmd entries: cloud-init runs runcmd with plain sh and carries on after a
# failed entry, so a sentinel written as its own entry would appear even when
# the image download or virt-install had failed.

write_files:
  - path: /opt/hyperforge/start-guest.sh
    permissions: "0755"
    content: |
      #!/usr/bin/env bash
      set -euo pipefail
      exec > >(tee -a /var/log/hyperforge-start-guest.log) 2>&1
      trap 'echo "start-guest.sh failed at line $${LINENO}: $${BASH_COMMAND}" | tee /var/run/hyperforge-guest-failed' ERR

      rm -f /var/run/hyperforge-guest-started /var/run/hyperforge-guest-failed

      systemctl enable --now libvirtd
      virsh net-list --name | grep -qx default || virsh net-start default

      mkdir -p /var/lib/libvirt/images
      aws s3 cp '${lab_image_s3_uri}' /var/lib/libvirt/images/${guest_name}.qcow2
%{ for idx, size in extra_disk_gb ~}
      qemu-img create -f qcow2 /var/lib/libvirt/images/${guest_name}-data${idx}.qcow2 ${size}G
%{ endfor ~}

      virt-install \
        --name ${guest_name} \
        --memory ${guest_memory_mb} \
        --vcpus ${guest_vcpus} \
        --cpu host-passthrough \
        --disk path=/var/lib/libvirt/images/${guest_name}.qcow2,format=qcow2,bus=virtio \
%{ for idx, size in extra_disk_gb ~}
        --disk path=/var/lib/libvirt/images/${guest_name}-data${idx}.qcow2,format=qcow2,bus=virtio \
%{ endfor ~}
        --import \
        --osinfo detect=on,require=off \
        --network network=default,model=virtio \
        --graphics none \
        --noautoconsole

      # virt-install returns as soon as the domain is defined and started;
      # confirm it is still running before declaring success.
      for _ in $(seq 1 12); do
        [[ "$(virsh domstate ${guest_name})" == "running" ]] && break
        sleep 5
      done
      [[ "$(virsh domstate ${guest_name})" == "running" ]]

      touch /var/run/hyperforge-guest-started
      echo "guest ${guest_name} is running"

runcmd:
  - /opt/hyperforge/start-guest.sh
