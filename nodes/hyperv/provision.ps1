#Requires -RunAsAdministrator
#Requires -PSEdition Desktop
<#
Creates (or re-applies) a node VM on desktop-1 from the generic image
(`nix build .#node-image-hyperv`), and hands it its parameters through Hyper-V KVP.
Run from an administrator Windows PowerShell (5.1). Safe to re-run: an existing VM,
its disks and the switch are kept; settings and port ACLs are re-applied.

  # 1. create and start the VM (once; re-running re-applies the settings)
  powershell -ExecutionPolicy Bypass -File provision.ps1 -NodeName worker-1 `
      -Ipv4 10.250.0.4 -ImagePath S:\HyperV\staging\node-image-hyperv.vhdx
  # 2. after the owner issued the one-time key on the VPS (bin/node-preauth.sh)
  powershell -ExecutionPolicy Bypass -File provision.ps1 -VmName kytos-worker-1 -Action SetJoinKey
  # 3. once the node is on the tailnet
  powershell -ExecutionPolicy Bypass -File provision.ps1 -VmName kytos-worker-1 -Action ClearJoinKey
  # show the state; undo (the VHDX files stay unless -DeleteDisks)
  powershell -ExecutionPolicy Bypass -File provision.ps1 -VmName kytos-worker-1 -Action Status
  powershell -ExecutionPolicy Bypass -File provision.ps1 -VmName kytos-worker-1 -Action Remove

Names: -NodeName is the node's role name (host name, tailnet, nodes/<name>, k3s).
The Hyper-V VM is named "kytos-<node name>" by default, so the host shows what it
belongs to (Kytos, this cluster). For a while a VM can carry a node name that
differs from its VM name: the replacement of home-desktop runs as node
home-desktop-next in VM kytos-home-desktop, and the node is renamed to home-desktop
after the cut-over (nodes/README.md, "Names"). The VM name, its folders and its
VHDX names never change.

Differences from hosts/home_desktop/provision.ps1 (the current home-desktop):
  - No inbound exception at all: management is over the Headscale tailnet
    (tag:admin -> :22). The host cannot reach the VM, as the VM cannot reach the host.
  - Dynamic memory (startup 4 GB, at most 16 GB by default).
  - System VHDX (root and the Nix store) on C: (NVMe), at most 32 GB, so deploys and
    boots stay fast; the data VHDX on S: (WD Black HDD). -SystemDrive S puts the
    system disk on S: too (slower Nix store, nothing on C:).
  - Production checkpoints are allowed (the owner takes them by hand before a risky
    change); no automatic checkpoints. Routine snapshots are btrfs snapshots inside
    the VM (nodes/_base/data-disk.nix).
  - Nothing is registered on Windows: no scheduled task, service or autorun. The VM
    itself starts with the host (Hyper-V automatic start action), like home-desktop.
  - Name, address and the join key go to the VM through KVP; the image is generic.

The port ACLs are the same as for home-desktop: outbound TCP/UDP to public IPv4
only; every private, CGNAT (tailnet), loopback, link-local, multicast and reserved
IPv4 range and all IPv6 denied both ways; DHCP guard, router guard, no MAC spoofing.
#>
param(
    [ValidatePattern('^[a-z0-9-]{1,63}$')]
    [string] $NodeName,
    [ValidatePattern('^[a-z0-9-]{1,63}$')]
    [string] $VmName,
    [ValidateSet('Create', 'SetJoinKey', 'ClearJoinKey', 'Status', 'Remove')]
    [string] $Action = 'Create',
    [string] $Ipv4,
    [string] $ImagePath,
    [string] $ImageSha256,
    [ValidateSet('C', 'S')]
    [string] $SystemDrive = 'C',
    [string] $SystemDir,
    [string] $DataDir,
    [string] $SwitchName = 'oriom-node',
    [string] $Prefix = '10.250.0',
    [int] $ProcessorCount = 4,
    [int] $ProcessorMaximum = 75,
    [long] $MemoryStartupBytes = 4GB,
    [long] $MemoryMinimumBytes = 2GB,
    [long] $MemoryMaximumBytes = 16GB,
    [long] $SystemDiskBytes = 32GB,
    [long] $DataDiskBytes = 512GB,
    [bool] $SecretsHolder = $true,
    [switch] $DeleteDisks
)
$ErrorActionPreference = 'Stop'
if (-not $VmName) {
    if (-not $NodeName) { throw '-NodeName (to create) or -VmName is required' }
    $VmName = "kytos-$NodeName"
}
if (-not $SystemDir) { $SystemDir = "${SystemDrive}:\HyperV\$VmName" }
if (-not $DataDir) { $DataDir = "S:\HyperV\$VmName" }
$ns = 'root\virtualization\v2'

# --- KVP (host -> guest, pool 0) ----------------------------------------------
function Wait-WmiJob($result) {
    if ($result.ReturnValue -eq 0) { return }
    if ($result.ReturnValue -ne 4096) { throw "KVP call failed: $($result.ReturnValue)" }
    $job = [WMI]$result.Job
    while ($job.JobState -in 3, 4) { Start-Sleep -Milliseconds 200; $job = [WMI]$result.Job }
    if ($job.JobState -ne 7) { throw "KVP job failed: $($job.ErrorDescription)" }
}
function Get-KvpTarget {
    $vmms = Get-WmiObject -Namespace $ns -Class Msvm_VirtualSystemManagementService
    $vm = Get-WmiObject -Namespace $ns -Class Msvm_ComputerSystem -Filter "ElementName='$VmName'"
    if (-not $vm) { throw "no VM named $VmName" }
    return $vmms, $vm
}
function New-KvpItem([string] $Name, [string] $Data) {
    $item = ([WMIClass]"\\.\${ns}:Msvm_KvpExchangeDataItem").CreateInstance()
    $item.Name = $Name
    $item.Data = $Data
    $item.Source = 0
    return $item.PSBase.GetText(1)
}
function Remove-Kvp([string] $Name) {
    $vmms, $vm = Get-KvpTarget
    $r = $vmms.RemoveKvpItems($vm, @(New-KvpItem $Name ''))
    # 32773 and similar: the item was not there. Nothing to remove is fine.
    if ($r.ReturnValue -eq 4096) { try { Wait-WmiJob $r } catch { } }
}
function Set-Kvp([string] $Name, [string] $Data) {
    Remove-Kvp $Name
    $vmms, $vm = Get-KvpTarget
    Wait-WmiJob ($vmms.AddKvpItems($vm, @(New-KvpItem $Name $Data)))
}
function Show-Integration {
    Get-VMIntegrationService -VMName $VmName |
        Format-Table Name, Enabled, PrimaryStatusDescription, SecondaryStatusDescription -AutoSize | Out-Host
}
function Set-KvpRetry([string] $Name, [string] $Data) {
    # Hands an item over as soon as Hyper-V accepts it. The heartbeat is no longer a
    # gate: on 2026-12-13 it did not report Ok within 5 minutes while the node sat
    # waiting for its name. Host items are kept in the VM's configuration and reach
    # the guest when its KVP daemon connects.
    $deadline = (Get-Date).AddMinutes(10)
    while ($true) {
        try { Set-Kvp $Name $Data; return }
        catch {
            if ((Get-Date) -gt $deadline) {
                Show-Integration
                throw "KVP item $Name not accepted within 10 minutes: $($_.Exception.Message)"
            }
            Start-Sleep -Seconds 5
        }
    }
}

switch ($Action) {
'SetJoinKey' {
    $secure = Read-Host -AsSecureString "one-time join key for $VmName (tag:pending; input hidden)"
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        if ($plain -notmatch '^[A-Za-z0-9_-]{16,}$') { throw 'that does not look like a Headscale pre-auth key' }
        Set-Kvp 'oriom-join-key' $plain
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        Remove-Variable plain -ErrorAction SilentlyContinue
    }
    Write-Host "join key handed to $VmName. The console shows the node once it has joined; then run -Action ClearJoinKey."
    return
}
'ClearJoinKey' {
    Remove-Kvp 'oriom-join-key'
    Write-Host "join key removed from $VmName"
    return
}
'Status' {
    Get-VM -Name $VmName | Format-List Name, State, Uptime, ProcessorCount, DynamicMemoryEnabled,
        MemoryStartup, MemoryMinimum, MemoryMaximum, MemoryAssigned, MemoryDemand, CheckpointType,
        AutomaticStartAction
    Get-VMHardDiskDrive -VMName $VmName | Format-Table ControllerLocation, Path -AutoSize
    Get-VMNetworkAdapter -VMName $VmName | Format-List SwitchName, MacAddressSpoofing, DhcpGuard, RouterGuard
    Get-VMNetworkAdapterExtendedAcl -VMName $VmName | Sort-Object Weight -Descending |
        Format-Table Direction, Action, RemoteIPAddress, Protocol, LocalPort, Stateful, Weight -AutoSize
    Get-VMSnapshot -VMName $VmName | Format-Table Name, CreationTime -AutoSize
    Show-Integration
    return
}
'Remove' {
    # Undo for this VM only. The switch and NAT are shared with home-desktop and stay.
    $vm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
    if ($vm) {
        $disks = (Get-VMHardDiskDrive -VMName $VmName).Path
        if ($vm.State -ne 'Off') { Stop-VM -Name $VmName -Force }
        Remove-VM -Name $VmName -Force
        Write-Host "removed VM $VmName; disks kept:"
        $disks | ForEach-Object { Write-Host "  $_" }
        if ($DeleteDisks) {
            foreach ($d in $disks) {
                if ((Read-Host "delete $d ? type the VM name to confirm") -eq $VmName) {
                    Remove-Item -LiteralPath $d
                }
            }
        }
    } else {
        Write-Host "no VM named $VmName"
    }
    return
}
}

# --- Create / re-apply -----------------------------------------------------------
if (-not $NodeName) { throw '-NodeName is required to create or re-apply (the node name, for example home-desktop-next)' }
if (-not $Ipv4) { throw '-Ipv4 is required (for example 10.250.0.3)' }
if ($Ipv4 -notmatch "^$([regex]::Escape($Prefix))\.(\d{1,3})$" -or [int]$Matches[1] -lt 2 -or [int]$Matches[1] -gt 254) {
    throw "-Ipv4 must be $Prefix.2 to $Prefix.254"
}
# C: (NVMe, 930 GB, about 136 GB free on 2026-12-12) only takes the small system
# disk: at most 48 GB, and only while C: keeps 64 GB free beyond that maximum.
if ($DataDir -match '^[Cc]:') { throw "the data disk must not be on C: ($DataDir)" }
if ($SystemDir -match '^[Cc]:') {
    if ($SystemDiskBytes -gt 48GB) { throw 'a system disk on C: is limited to 48 GB; use -SystemDrive S for more' }
    $free = (Get-Volume -DriveLetter C).SizeRemaining
    if (-not (Test-Path (Join-Path $SystemDir "$VmName.vhdx")) -and $free -lt ($SystemDiskBytes + 64GB)) {
        throw ("C: has {0:N0} GB free; it needs the disk's maximum plus 64 GB. Use -SystemDrive S" -f ($free / 1GB))
    }
}
# The same address on another VM of the switch would break both.
foreach ($other in Get-VM | Where-Object { $_.Name -ne $VmName }) {
    $ips = (Get-VMNetworkAdapter -VMName $other.Name | Where-Object SwitchName -eq $SwitchName).IPAddresses
    if ($ips -contains $Ipv4) { throw "$Ipv4 is already used by $($other.Name)" }
}

# Network: the existing internal switch behind WinNAT (made by the home-desktop
# script). Created here only when it is missing, with the same settings.
if (-not (Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue)) {
    New-VMSwitch -Name $SwitchName -SwitchType Internal | Out-Null
}
$hostAlias = "vEthernet ($SwitchName)"
if (-not (Get-NetIPAddress -InterfaceAlias $hostAlias -IPAddress "$Prefix.1" -ErrorAction SilentlyContinue)) {
    New-NetIPAddress -InterfaceAlias $hostAlias -IPAddress "$Prefix.1" -PrefixLength 24 | Out-Null
}
if (-not (Get-NetNat -Name $SwitchName -ErrorAction SilentlyContinue)) {
    New-NetNat -Name $SwitchName -InternalIPInterfaceAddressPrefix "$Prefix.0/24" | Out-Null
}
Disable-NetAdapterBinding -Name $hostAlias -ComponentID ms_tcpip6

# Disks.
New-Item -ItemType Directory -Force -Path $SystemDir, $DataDir | Out-Null
$systemDisk = Join-Path $SystemDir "$VmName.vhdx"
if (-not (Test-Path $systemDisk)) {
    if (-not $ImagePath) { throw 'first run needs -ImagePath (nix build .#node-image-hyperv)' }
    if ($ImageSha256) {
        $sum = (Get-FileHash -Algorithm SHA256 -LiteralPath $ImagePath).Hash
        if ($sum -ne $ImageSha256.ToUpper()) { throw "image hash $sum does not match -ImageSha256" }
    }
    Copy-Item -LiteralPath $ImagePath -Destination $systemDisk
    Resize-VHD -Path $systemDisk -SizeBytes $SystemDiskBytes
}
$dataDisk = Join-Path $DataDir "$VmName-data.vhdx"
if (-not (Test-Path $dataDisk)) {
    # Left blank: the node formats it as btrfs on first boot (it never formats a
    # disk that already carries a signature).
    New-VHD -Path $dataDisk -SizeBytes $DataDiskBytes -Dynamic | Out-Null
}

# VM.
$vm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
if (-not $vm) {
    New-VM -Name $VmName -Generation 2 -MemoryStartupBytes $MemoryStartupBytes `
        -VHDPath $systemDisk -SwitchName $SwitchName -Path $SystemDir | Out-Null
    Add-VMHardDiskDrive -VMName $VmName -Path $dataDisk
    $vm = Get-VM -Name $VmName
}
if ($vm.State -eq 'Off') {
    Set-VMMemory -VMName $VmName -DynamicMemoryEnabled $true -StartupBytes $MemoryStartupBytes `
        -MinimumBytes $MemoryMinimumBytes -MaximumBytes $MemoryMaximumBytes -Buffer 20 -Priority 50
    Set-VMProcessor -VMName $VmName -Count $ProcessorCount
} else {
    # Startup memory and the vCPU count need the VM off; the range can change live.
    Set-VMMemory -VMName $VmName -MinimumBytes $MemoryMinimumBytes -MaximumBytes $MemoryMaximumBytes
    Write-Warning "$VmName is running: startup memory and vCPU count are applied at the next run with the VM off"
}
Set-VM -Name $VmName -AutomaticStartAction Start -AutomaticStartDelay 60 -AutomaticStopAction ShutDown `
    -CheckpointType Production -AutomaticCheckpointsEnabled $false
# Host workloads (research simulations) win under contention: half the default
# scheduling weight, and the VM can use at most 75% of its vCPUs.
Set-VMProcessor -VMName $VmName -RelativeWeight 50 -Maximum $ProcessorMaximum
Set-VMFirmware -VMName $VmName -EnableSecureBoot Off
# No host file copy into the guest. Matched by ID: display names are localised.
# KVP (parameters, join key) and VSS stay at their defaults (on).
Get-VMIntegrationService -VMName $VmName |
    Where-Object { $_.Id -like '*6C09BB55-D683-4DA0-8931-C9BF705F6480' } |
    Disable-VMIntegrationService
Set-VMNetworkAdapter -VMName $VmName -DhcpGuard On -RouterGuard On -MacAddressSpoofing Off

# Port ACLs (host-enforced). Rebuilt on every run; the deny-everything guards
# (weight 900+) go in first and come out last, so the VM is never unrestricted.
$guardWeight = 900
foreach ($dir in 'Inbound', 'Outbound') {
    foreach ($any in '0.0.0.0/0', '::/0') {
        Add-VMNetworkAdapterExtendedAcl -VMName $VmName -Direction $dir -Action Deny `
            -RemoteIPAddress $any -Weight $guardWeight
        $guardWeight++
    }
}
Get-VMNetworkAdapterExtendedAcl -VMName $VmName |
    Where-Object { $_.Weight -lt 900 } |
    Remove-VMNetworkAdapterExtendedAcl
function Add-Acl([string] $Direction, [string] $Action, [string] $Remote, [int] $Weight,
                 [string] $Protocol = $null, [bool] $Stateful = $false) {
    $acl = @{ VMName = $VmName; Direction = $Direction; Action = $Action;
               RemoteIPAddress = $Remote; Weight = $Weight }
    if ($Protocol) { $acl.Protocol = $Protocol }
    if ($Stateful) { $acl.Stateful = $true; $acl.IdleSessionTimeout = 3600 }
    Add-VMNetworkAdapterExtendedAcl @acl
}
Add-Acl Outbound Allow '0.0.0.0/0' 1 'TCP' $true
Add-Acl Outbound Allow '0.0.0.0/0' 2 'UDP' $true
Add-Acl Inbound Deny '0.0.0.0/0' 3
Add-Acl Outbound Deny '0.0.0.0/0' 4 'ICMPv4'
$denied = '0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16',
          '172.16.0.0/12', '192.0.0.0/24', '192.168.0.0/16', '198.18.0.0/15',
          '224.0.0.0/4', '240.0.0.0/4'
$w = 10
foreach ($range in $denied) {
    Add-Acl Outbound Deny $range $w
    Add-Acl Inbound Deny $range ($w + 1)
    $w += 2
}
Add-Acl Outbound Deny '::/0' 50
Add-Acl Inbound Deny '::/0' 51
# No management exception (home-desktop has "10.250.0.1 -> :22" at weight 100).
Get-VMNetworkAdapterExtendedAcl -VMName $VmName |
    Where-Object { $_.Weight -ge 900 } |
    Remove-VMNetworkAdapterExtendedAcl

# Start and hand over the parameters.
if ((Get-VM -Name $VmName).State -ne 'Running') { Start-VM -Name $VmName }
# The node keeps the first name it receives; once registered, its configuration
# names it (nodes/_base/identity.nix).
Set-KvpRetry 'oriom-node-name' $NodeName
Set-KvpRetry 'oriom-ipv4' "$Ipv4/24"
Set-KvpRetry 'oriom-gateway' "$Prefix.1"
Set-KvpRetry 'oriom-secrets-holder' ($(if ($SecretsHolder) { '1' } else { '0' }))
Show-Integration

Get-VMNetworkAdapterExtendedAcl -VMName $VmName |
    Sort-Object Weight -Descending |
    Format-Table Direction, Action, RemoteIPAddress, Protocol, LocalPort, Stateful, Weight -AutoSize
Get-VM -Name $VmName | Format-List Name, State, ProcessorCount, DynamicMemoryEnabled, MemoryStartup,
    MemoryMinimum, MemoryMaximum, CheckpointType, AutomaticStartAction
Write-Host "Open the console (vmconnect localhost $VmName): it shows the node name ($NodeName) and its"
Write-Host "registration fingerprint. Write the fingerprint down for the registration PR."
