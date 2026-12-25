<powershell>
# Runs at first boot on the Windows (Hyper-V) host. The AMI (built by
# hyperforge-bakery/packer/hyperv-host) already has the Hyper-V role enabled
# and AWS tooling installed, so this only has to pull and start the guest.
#
# EC2Launch v2 runs user data once, on first boot, which is why the bakery
# sysprep-generalizes the host AMI as its last step: without that, instances
# launched from it would skip this script entirely.
#
# Sentinel contract, polled over SSM by hyperforge-flows/scripts/wait-for-guest.sh:
#   C:\hyperforge\guest-started  every step succeeded and the VM is Running
#   C:\hyperforge\guest-failed   a step threw; the file holds the error

$ErrorActionPreference = "Stop"
$hfDir    = "C:\hyperforge"
$imageDir = Join-Path $hfDir "images"
New-Item -ItemType Directory -Force -Path $imageDir | Out-Null
Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $hfDir "guest-started"), (Join-Path $hfDir "guest-failed")

try {
    $vhdx = Join-Path $imageDir "${guest_name}.vhdx"
    Read-S3Object -BucketName ("${lab_image_s3_uri}" -replace '^s3://([^/]+)/.*','$1') `
                  -Key        ("${lab_image_s3_uri}" -replace '^s3://[^/]+/','') `
                  -File       $vhdx | Out-Null

    if (-not (Get-VMSwitch -Name "hyperforge" -ErrorAction SilentlyContinue)) {
        New-VMSwitch -Name "hyperforge" -SwitchType Internal | Out-Null
    }

    New-VM -Name "${guest_name}" `
           -MemoryStartupBytes (${guest_memory_mb} * 1MB) `
           -VHDPath $vhdx `
           -Generation 2 `
           -SwitchName "hyperforge" | Out-Null
    Set-VMProcessor -VMName "${guest_name}" -Count ${guest_vcpus}
    # Expose VT-x to the guest so a hypervisor product can nest its own VMs.
    Set-VMProcessor -VMName "${guest_name}" -ExposeVirtualizationExtensions $true

%{ for idx, size in extra_disk_gb ~}
    New-VHD -Path (Join-Path $imageDir "${guest_name}-data${idx}.vhdx") -SizeBytes (${size} * 1GB) -Dynamic | Out-Null
    Add-VMHardDiskDrive -VMName "${guest_name}" -Path (Join-Path $imageDir "${guest_name}-data${idx}.vhdx")
%{ endfor ~}

    Start-VM -Name "${guest_name}"

    # Start-VM can return while the VM is still starting; confirm it stayed up.
    $deadline = (Get-Date).AddMinutes(2)
    do {
        $state = (Get-VM -Name "${guest_name}").State
        if ($state -eq "Running") { break }
        Start-Sleep -Seconds 5
    } while ((Get-Date) -lt $deadline)
    if ($state -ne "Running") { throw "VM ${guest_name} is in state '$state', expected Running" }

    New-Item -ItemType File -Force -Path (Join-Path $hfDir "guest-started") | Out-Null
    Write-Host "guest ${guest_name} is running"
} catch {
    $msg = "userdata failed: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    Write-Host $msg
    Set-Content -Path (Join-Path $hfDir "guest-failed") -Value $msg
    exit 1
}
</powershell>
