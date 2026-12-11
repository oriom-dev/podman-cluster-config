# mc-whitelist-auth and its OCI image, built by Nix (offline, like containers/timep-app).
#
# - app: `npm ci --ignore-scripts` from package-lock.json (integrity hashes, pinned by
#   npmDepsHash), `npm run build` (tsc), then the unit and flow tests against a
#   throwaway PostgreSQL (scripts/test.sh), then the runtime dependencies only.
# - image: Node.js (slim, no npm) and the app; no shell. The app reaches Google over
#   HTTPS with Node's bundled CA store, so no CA bundle is added.
{ lib, buildNpmPackage, nodejs_24, nodejs-slim_24, postgresql_17, dockerTools }:
let
  app = buildNpmPackage {
    pname = "mc-whitelist-auth";
    version = "0.2.0";
    src = lib.fileset.toSource {
      root = ./app;
      fileset = lib.fileset.unions [
        ./app/package.json
        ./app/package-lock.json
        ./app/tsconfig.json
        ./app/src
        ./app/static
        ./app/scripts
      ];
    };
    nodejs = nodejs_24;
    # Update with package-lock.json (`prefetch-npm-deps app/package-lock.json`; a
    # mismatch fails the build and prints the new value).
    npmDepsHash = "sha256-nMtRR9hBWhpkPMHIWjuUaaSIJIQk7MyULuNQO2zhZ14=";
    npmFlags = [ "--ignore-scripts" ];

    doCheck = true;
    nativeCheckInputs = [ postgresql_17 ];
    checkPhase = ''
      runHook preCheck
      patchShebangs scripts
      scripts/test.sh
      runHook postCheck
    '';

    installPhase = ''
      runHook preInstall
      npm prune --omit=dev --ignore-scripts --no-audit --no-fund
      dest=$out/lib/mc-whitelist-auth
      mkdir -p $dest
      cp -r package.json dist static node_modules $dest/
      rm -rf $dest/dist/test
      runHook postInstall
    '';
  };

  node = lib.getExe nodejs-slim_24;
  main = "${app}/lib/mc-whitelist-auth/dist/main.js";
  health = "${app}/lib/mc-whitelist-auth/dist/health.js";
in
{
  inherit app node health;

  # The tag is the image's output hash, so it changes exactly when the image does.
  image = dockerTools.buildLayeredImage {
    name = "localhost/mc-whitelist-auth";
    contents = [ nodejs-slim_24 app ];
    # Users as in distroless; without an entry for 65532 Podman writes its own
    # /etc/passwd and /etc/group into the container at start.
    extraCommands = ''
      mkdir -p etc tmp
      chmod 1777 tmp
      printf 'root:x:0:0:root:/root:/sbin/nologin\nnonroot:x:65532:65532:nonroot:/home/nonroot:/sbin/nologin\n' > etc/passwd
      printf 'root:x:0:\nnonroot:x:65532:\n' > etc/group
    '';
    config = {
      User = "65532:65532";
      Env = [ "NODE_ENV=production" ];
      Entrypoint = [ node main ];
    };
  };
}
