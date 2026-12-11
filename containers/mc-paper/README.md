# mc-paper：マイクラのサーバー（Paper）

`oriom.minecraft.servers`（`hosts/common/minecraft.nix`）のうち、`node` が自分のホスト名のサーバーを、
1 台ずつコンテナ `mc-<名前>` で動かします。いまは home-desktop の 3 台です（oriom-lobby、oriom-main、tompedia-main）。
入口の Velocity、秘密情報、オーナーの OK が要るもの、出どころとライセンス、メモリの見積もりは
`containers/mc-velocity/README.md` にまとめてあります。

## 作り

- イメージは Nix で作ります（`package.nix`）。nixpkgs の paperclip jar を、ビルドのときに一度だけ動かして
  Mojang のサーバー jar とライブラリを取り、当てておきます（固定出力のハッシュで固定）。実行中は何も取りません。
- host ネットワーク。ゲームのポートは `firewall.nix` が tailscale0 にだけ開きます。RCON のポート
  （`rconPort`、既定はゲームのポート + 10000）は開けません。RCON のパスワードは起動のたびに作り直します
  （`/run/mc-paper/<名前>/rcon-password`、root とサーバーだけが読める）。
- offline-mode で、Velocity の modern forwarding だけを受けます（`paper-global.yml` の `proxies.velocity`）。
  秘密が合わない接続は Paper が切ります。
- 設定（`server.properties`、`paper-global.yml` など）は、起動のたびに Nix から tmpfs（`/run/paper`）に書きます。
  forwarding の秘密と RCON のパスワードは、データのディレクトリにもバックアップにも入りません。
  `server.properties` を変えるときは、レジストリの `properties` に書きます。
- データ：`dataDir`（既定 `/srv/data/minecraft/<名前>`）。ワールドは `worlds/` の下です。
  ほかに、Paper が持つファイル（ops、bans、usercache、logs）があります。
- 止めるとき：Paper は SIGTERM でワールドを保存します（`--stop-timeout=90`、systemd は 120 秒待つ）。
- EULA：`oriom.minecraft.acceptEula = true`（オーナーの同意）でないと起動しません。

## バックアップ（`backup.nix`）

- **home-desktop：** 毎日 04:00 JST。動いているサーバーごとに RCON で `save-off` → `save-all flush`、
  全サーバーの `dataDir` を restic でスナップショット、最後に `save-on`（失敗しても必ず戻す）。
  保存先は home-desktop の restic REST サーバー（`containers/backup-receiver`、`/srv/data/restic/minecraft`）で、
  ユーザー `minecraft` です。追記だけなので、home-desktop からは消せません。古いものを消す（prune）のは、
  VPS 側のコピーだけです。
- **オフサイト（VPS）：** 毎日 06:00 JST。VPS が home-desktop から取りに行き（`restic copy`）、
  `/var/lib/backup/restic-minecraft` に置きます。7 日・8 週・12 か月を残します。
  - オーナーは「オフサイト（`containers/backup/offsite.nix` の行き先）にも」と決めました。offsite.nix の行き先は
    home-desktop そのものなので、home-desktop にあるワールドにとっては同じ機械です。そこで、もう 1 台の機械である
    VPS に写すことにしました。向きは「VPS が取りに行く」だけです（Headscale の ACL は worker から ingress への接続を
    許しません。この決まりは変えません）。
  - home-desktop に 72 時間届かないと、このジョブは失敗します（それまではログだけ）。
- 戻し方：

  ```sh
  # VPS のコピーから（home-desktop の REST サーバーからでも同じ）
  sudo restic -r /var/lib/backup/restic-minecraft snapshots      # パスワードは sops の mc-backup-restic-password
  sudo restic -r /var/lib/backup/restic-minecraft restore latest --target /tmp/mc-restore --include /srv/data/minecraft/oriom-main
  # home-desktop で：サーバーを止め、dataDir を入れ替え、所有者を 25565 にして起動
  sudo systemctl stop podman-mc-oriom-main
  sudo rsync -a --delete /tmp/mc-restore/srv/data/minecraft/oriom-main/ /srv/data/minecraft/oriom-main/
  sudo chown -R 25565:25565 /srv/data/minecraft/oriom-main
  sudo systemctl start podman-mc-oriom-main
  ```

## サーバーを足す・移す

1. `hosts/common/minecraft.nix` の `oriom.minecraft.servers` に足す（`tenants`、`role`、`node`、`port`、`memory`）。
2. `containers/headscale/acl.hujson` の Minecraft の行にポートを足す（手で書いたファイルです）。🧱
3. 両方のノードをデプロイする。Velocity の `[servers]`、Paper のコンテナ、tailscale0 のポートは自動で変わります。

ほかのノードへ移すときは `node` を変え、`dataDir` を移してからデプロイします（あとで同期と切り替えにする方法は
`containers/mc-whitelist-auth/README.md`）。
