# timep-collector and its OCI image, built by Nix from the pinned `timep` flake input.
#
# Equivalent to crates/timep-collector/Dockerfile (release build of one crate, a
# single static-ish binary, uid 65532), without podman build on the node:
# - the image is built where the system is built (the operator workstation for
#   kagoya-vps) and reaches the node with the system closure, so the 3 vCPU / 2.9 GiB
#   VPS never compiles Rust and needs no access to docker.io, gcr.io or crates.io;
# - dependencies come from Cargo.lock with their checksums (cargoLock), so the build
#   is offline and reproducible, like `cargo build --locked`.
# The image holds only the binary's closure (glibc and libgcc) and /etc/passwd and
# /etc/group; there is no shell.
# Root certificates are compiled into the binary (webpki-roots) and the collector uses
# a fixed JST offset, so no CA bundle or tzdata is needed.
{ lib, rustPlatform, dockerTools, pkg-config, sqlite, src }:
let
  collector = rustPlatform.buildRustPackage {
    pname = "timep-collector";
    version = "0.1.0";
    inherit src;
    cargoLock.lockFile = "${src}/Cargo.lock";
    cargoBuildFlags = [ "-p" "timep-collector" ];
    # The crates the collector is made of; their tests need no network.
    cargoTestFlags = [ "-p" "timep-collector" "-p" "timep-ingest" ];
    # Since d61e00b the collector's tests link timep-app (a dev-dependency), which
    # uses rusqlite; nixpkgs' cargo setup hook (LIBSQLITE3_SYS_USE_PKG_CONFIG=1) makes
    # that link against nixpkgs' SQLite. The collector binary itself does not use it.
    nativeBuildInputs = [ pkg-config ];
    buildInputs = [ sqlite ];
    meta.mainProgram = "timep-collector";
  };
in
{
  inherit collector;

  # The tag is the image's output hash, so it changes exactly when the image does.
  image = dockerTools.buildLayeredImage {
    name = "localhost/timep-collector";
    contents = [ collector ];
    # Users as in distroless. Without an entry for 65532 Podman writes its own
    # /etc/passwd and /etc/group into the container at start.
    extraCommands = ''
      mkdir -p etc
      printf 'root:x:0:0:root:/root:/sbin/nologin\nnonroot:x:65532:65532:nonroot:/home/nonroot:/sbin/nologin\n' > etc/passwd
      printf 'root:x:0:\nnonroot:x:65532:\n' > etc/group
    '';
    config = {
      User = "65532:65532";
      Env = [ "TIMEP_DATA_DIR=/data" ];
      Entrypoint = [ (lib.getExe collector) ];
      Cmd = [ "run" ];
    };
  };
}
