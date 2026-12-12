# The generic node on Hyper-V: node.nix plus the VHDX image (ext4 root, GPT, EFI).
# `nix build .#node-image-hyperv` builds it; nodes/hyperv/provision.ps1 makes the VM.
{ modulesPath, ... }:
{
  imports = [
    ./node.nix
    "${modulesPath}/virtualisation/hyperv-image.nix"
  ];

  virtualisation.hypervGuest.enable = true;
  # Built image size; provision.ps1 grows the VHDX, and the root partition and file
  # system follow on first boot (boot.growPartition, autoResize).
  virtualisation.diskSize = 8 * 1024;
}
