# Paper as an OCI image built by Nix. Sources and licenses: README.md.
#
# nixpkgs' papermc is Paper's "paperclip" jar: on first start it downloads the Mojang
# server jar and its libraries and patches them. Here that happens once, at build time,
# in a fixed-output derivation: paperclip checks every download against the SHA-256
# inside the jar, and the result is pinned by `outputHash`. At run time paperclip finds
# everything in place and downloads nothing.
{ lib, stdenvNoCC, papermc, jdk25_headless, dockerTools, bash, coreutils, gnused, writeShellScript }:
let
  java = jdk25_headless;

  paperclip = papermc.src;

  patched = stdenvNoCC.mkDerivation {
    pname = "paper-patched";
    inherit (papermc) version;
    nativeBuildInputs = [ java ];
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    # Changes with nixpkgs' papermc (flake.lock): build once, copy the "got:" hash here.
    outputHash = "sha256-GBfDD4P59hKF4lAUS4ZoUWz3ug7WqWeif6gxeIJpByQ=";
    buildCommand = ''
      mkdir work && cd work
      export HOME=$PWD
      java -Dpaperclip.patchonly=true -jar ${paperclip}
      mkdir $out
      cp -r cache libraries versions $out/
    '';
  };

  # Data directory (/data, the server's dataDir) holds the worlds and the files Paper
  # keeps (ops, bans, usercache, logs). Settings are written fresh to /run/paper (tmpfs)
  # at every start from the files the module mounts under /etc/paper, so the forwarding
  # secret and the RCON password never land in the data directory or its backups.
  start = writeShellScript "paper-start" ''
    set -eu
    export PATH=${lib.makeBinPath [ coreutils gnused ]}
    cfg=/run/paper
    mkdir -p "$cfg/paper" "$cfg/plugins"
    secret=$(cat /run/secrets/mc-paper/forwarding-secret)
    rcon=$(cat /run/secrets/mc-paper/rcon-password)
    case "$secret$rcon" in *"'"*|*$'\n'*) echo "secrets must be one line without quotes" >&2; exit 1 ;; esac
    # Substituted with sed below: letters and digits only (openssl rand -hex 32).
    case "$secret" in ""|*[!A-Za-z0-9]*) echo "forwarding secret: use letters and digits only" >&2; exit 1 ;; esac
    { cat /etc/paper/server.properties; echo "rcon.password=$rcon"; } > "$cfg/server.properties"
    sed "s|@FORWARDING_SECRET@|$secret|" /etc/paper/paper-global.yml > "$cfg/paper/paper-global.yml"
    cd /data
    # Paperclip's downloads, prepared at build time (see above).
    for d in cache libraries versions; do
      rm -rf "$d"
      ln -s ${patched}/$d "$d"
    done
    eula=""
    if [ "''${PAPER_ACCEPT_EULA:-false}" = true ]; then eula=-Dcom.mojang.eula.agree=true; fi
    exec ${java}/bin/java $JAVA_OPTS $eula -jar ${paperclip} \
      --config "$cfg/server.properties" \
      --bukkit-settings "$cfg/bukkit.yml" \
      --spigot-settings "$cfg/spigot.yml" \
      --commands-settings "$cfg/commands.yml" \
      --paper-settings-directory "$cfg/paper" \
      --plugins "$cfg/plugins" \
      --world-container /data/worlds \
      --nogui
  '';

  image = dockerTools.buildLayeredImage {
    name = "localhost/mc-paper";
    contents = [ bash coreutils ];
    config = {
      Entrypoint = [ "${start}" ];
      User = "25565:25565";
      Env = [ "HOME=/data" ];
    };
  };
in
{
  inherit patched image java;
  version = papermc.version;
}
