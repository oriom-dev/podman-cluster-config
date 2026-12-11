# Velocity with its plugins, as an OCI image built by Nix (no registry, nothing fetched
# at run time). Sources and licenses: README.md, "出どころとライセンス".
{ lib, stdenvNoCC, fetchurl, velocity, jdk25_headless, dockerTools, bash, coreutils, writeShellScript }:
let
  jar = "${velocity}/share/velocity/velocity.jar";

  # The tenant gate (plugin/): compiled against the API inside the Velocity jar.
  gate = stdenvNoCC.mkDerivation {
    pname = "oriom-gate";
    version = "1.0.0";
    src = lib.cleanSource ./plugin;
    nativeBuildInputs = [ jdk25_headless ];
    buildPhase = ''
      runHook preBuild
      mkdir classes
      javac --release 21 -proc:none -Xlint:all,-classfile,-processing -Werror \
        -cp ${jar} -d classes $(find src -name '*.java' | sort)
      cp resources/velocity-plugin.json classes/
      # Reproducible jar: fixed order and timestamps.
      find classes -exec touch -h -d @1 {} +
      (cd classes && find . -type f | sort | jar --create --no-manifest --file ../oriom-gate.jar @/dev/stdin)
      runHook postBuild
    '';
    installPhase = ''
      install -D oriom-gate.jar $out/oriom-gate.jar
    '';
  };

  # Lets newer and older Java clients in (Velocity speaks only its own versions).
  viaVersion = fetchurl {
    url = "https://github.com/ViaVersion/ViaVersion/releases/download/5.12.3/ViaVersion-5.12.3.jar";
    hash = "sha256-9+4uT1vJ/T+pP09a5+iiKS64rfig+9v/v4gIM7tNclk=";
  };
  viaBackwards = fetchurl {
    url = "https://github.com/ViaVersion/ViaBackwards/releases/download/5.12.3/ViaBackwards-5.12.3.jar";
    hash = "sha256-GB86rb0XLdwYGeIRTQwq7MxkDy8a322SFEv77fGpboM=";
  };

  plugins = [ "${gate}/oriom-gate.jar" viaVersion viaBackwards ];

  # Velocity writes next to its config (plugin data, logs), so it runs from a tmpfs
  # filled at every start; nothing persists and nothing is kept between versions.
  start = writeShellScript "velocity-start" ''
    set -eu
    export PATH=${lib.makeBinPath [ coreutils ]}
    dir=/srv/velocity
    mkdir -p "$dir/plugins"
    # Writable: Velocity rewrites the file when it migrates old keys.
    install -m 0600 /etc/velocity/velocity.toml "$dir/velocity.toml"
    ${lib.concatMapStringsSep "\n" (p: ''cp ${p} "$dir/plugins/${baseNameOf (toString p)}"'') plugins}
    cd "$dir"
    exec ${jdk25_headless}/bin/java $JAVA_OPTS -jar ${jar}
  '';

  image = dockerTools.buildLayeredImage {
    name = "localhost/mc-velocity";
    contents = [ bash coreutils ];
    config = {
      Entrypoint = [ "${start}" ];
      User = "25565:25565";
      Env = [ "HOME=/srv/velocity" ];
    };
  };
in
{
  inherit gate image velocity viaVersion viaBackwards;
}
