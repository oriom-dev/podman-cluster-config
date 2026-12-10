# timep-app and its OCI image, built by Nix from the pinned `timep` flake input.
#
# Equivalent to crates/timep-app/Dockerfile, built like containers/timep-ingest:
# - web: `npm ci --ignore-scripts`, then `npm run check && npm run build` (Vite + Svelte).
#   Dependencies come from package-lock.json with their integrity hashes
#   (fetchNpmDeps, pinned by npmDepsHash below), so the build is offline.
# - server: release build of the one crate, with web/dist embedded by rust-embed; the
#   crates come from Cargo.lock with their checksums (cargoLock), like
#   `cargo build --locked`.
# - image: only the binary's closure (glibc, libgcc) and /etc/passwd and /etc/group;
#   no shell. The same image runs `serve`, `build-network`, `backup`, `admin …` and
#   `health`.
# The app makes no outbound connections, so no CA bundle or tzdata is needed.
{ lib, buildNpmPackage, rustPlatform, dockerTools, pkg-config, sqlite, src }:
let
  web = buildNpmPackage {
    pname = "timep-web";
    version = "0.1.0";
    src = "${src}/crates/timep-app/web";
    # Update together with the `timep` input when package-lock.json changes
    # (a mismatch fails the build and prints the new value).
    npmDepsHash = "sha256-H04aJ4rI/ItOVW5yWM1kOY/A2f3znd59LUddlKozobE=";
    # No install scripts from dependencies (as in the Dockerfile); esbuild and
    # rolldown use their prebuilt optionalDependencies.
    npmFlags = [ "--ignore-scripts" ];
    buildPhase = ''
      runHook preBuild
      npm run check
      npm run build
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      cp -r dist $out
      runHook postInstall
    '';
  };

  app = rustPlatform.buildRustPackage {
    pname = "timep-app";
    version = "0.1.0";
    inherit src;
    cargoLock.lockFile = "${src}/Cargo.lock";
    cargoBuildFlags = [ "-p" "timep-app" ];
    cargoTestFlags = [ "-p" "timep-app" ];
    # nixpkgs' cargo setup hook exports LIBSQLITE3_SYS_USE_PKG_CONFIG=1, which
    # overrides rusqlite's `bundled`: the app links nixpkgs' SQLite (kept current by
    # nixpkgs, in the image's closure) instead of the copy in libsqlite3-sys.
    nativeBuildInputs = [ pkg-config ];
    buildInputs = [ sqlite ];
    # rust-embed reads crates/timep-app/web/dist at compile time.
    preBuild = ''
      rm -rf crates/timep-app/web/dist
      cp -r ${web} crates/timep-app/web/dist
      chmod -R u+w crates/timep-app/web/dist
    '';
    passthru = { inherit web; };
    meta.mainProgram = "timep-app";
  };
in
{
  inherit app web;

  # The tag is the image's output hash, so it changes exactly when the image does.
  image = dockerTools.buildLayeredImage {
    name = "localhost/timep-app";
    contents = [ app ];
    # Users as in distroless. Without an entry for 65532 Podman writes its own
    # /etc/passwd and /etc/group into the container at start.
    extraCommands = ''
      mkdir -p etc
      printf 'root:x:0:0:root:/root:/sbin/nologin\nnonroot:x:65532:65532:nonroot:/home/nonroot:/sbin/nologin\n' > etc/passwd
      printf 'root:x:0:\nnonroot:x:65532:\n' > etc/group
    '';
    config = {
      User = "65532:65532";
      Env = [ "TIMEP_DATA_DIR=/var/lib/timep" ];
      Entrypoint = [ (lib.getExe app) ];
      Cmd = [ "serve" ];
    };
  };
}
