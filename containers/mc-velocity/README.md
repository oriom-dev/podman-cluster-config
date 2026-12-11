# mc-velocity：マイクラの入口（Velocity）

プレイヤーがつなぐ入口です。VPS（kagoya-vps）で動きます。
サインインは `containers/mc-whitelist-auth`、サーバー（Paper）は `containers/mc-paper` にあります。
団体とサーバーの登録は `hosts/common/minecraft.nix` です。

## 構成

```
プレイヤー（Java 版）
  │ mc.oriom.dev:25565 / mc.tompedia.jp:25565（IPv4・IPv6）
  ▼
kagoya-vps
  mc-velocity（host ネットワーク、[::]:25565）
    ├─ 認可：http://127.0.0.1:3005/v1/authorize（mc-whitelist-auth、ループバックだけ、トークン）
    ├─ online-mode（Mojang で本人確認）、ViaVersion / ViaBackwards
    └─ modern forwarding（共有の秘密）で tailnet の向こうへ
  │ tailnet（Headscale、tag:ingress → tag:worker:25601,25602,25612 だけ）
  ▼
home-desktop（desktop-1 の VM）
  mc-oriom-lobby :25601   mc-oriom-main :25602   mc-tompedia-main :25612
  （offline-mode、Velocity からの転送だけ受ける。ポートは tailscale0 にだけ開く）
```

- **つなぎ先は、プレイヤーが打ったホスト名で決まります。** `mc.oriom.dev` なら oriom のロビーへ、
  `mc.tompedia.jp` なら tompedia の本番へ行きます。velocity.toml の forced-hosts に加えて、プラグインが
  認可の答え（`defaultServer`）で最初のサーバーを選びます。
- **ほかの団体のサーバーには行けません。** `try`（フォールバック）は空です。`/server` は自分の団体のサーバー
  だけを出します。移動のたびに認可を取り直します。
- **未認証なら切ります。** 切断画面に、団体のサインインページのワンタイム URL（10 分）を出します。
  認証サービスに届かないときも入れません（fail-closed）。
- **失効は 1 分以内に効きます。** 接続中のプレイヤー全員を 30 秒ごとに認可し直します
  （`oriom.minecraft.proxy.recheckSeconds`）。管理画面で登録や人を止めると、遊んでいる最中でも切れます。
  年度ごとの期限切れも同じです。認証サービスが落ちている間は、接続中の人をそのままにします
  （ログで分かります）。新しいログインとサーバー移動は止まります。
- **desktop-1 が止まっているとき**は、「<サーバー名> は停止中です」と出して切ります。ロビーにいる人が
  本番に行こうとして本番が止まっていたときは、そう伝えてロビーに残します。本番が落ちたときは、
  ロビーが生きていればロビーへ戻します。
- **Velocity のコマンドは、プレイヤーには使えません**（`/velocity`、`/glist`、`/send` など）。
  `/server [名前]` と `/lobby`（`/hub`）はプラグインのもので、自分の団体のサーバーにしか行けません。

## 決めたこと（レビュー 2026-12-11 の S1・S2）

**S1：失効がログインとサーバー移動のときしか効かない件。** Velocity が接続中の全員を 30 秒ごとに認可し直す
ことにしました。認証サービスから Velocity へ知らせる方式は選びませんでした。理由：

- 認可 API を内部のままにでき、新しい口（Velocity 側の受け口や、その認証）を作らずに済みます。
- 年度ごとの期限切れのような「時間で切れる」ものも同じ仕組みで切れます（知らせる方式では別にタイマーが要る）。
- 負荷は小さいです。1 人あたり 30 秒に 1 回の SELECT です。100 人でも 1 秒に 3〜4 回です。

**S2：Velocity を host ネットワークに置くか、mc-whitelist ネットワークに置くか。** host ネットワークにし、
認可 API（3001）を `127.0.0.1:3005` にだけ公開しました。理由：

- 25565 を IPv4 と IPv6 の両方で、プレイヤーの本当のアドレスのまま受けられます。ブリッジだと、
  IPv6 を有効にした Podman のネットワークと、その上での IPv6 の転送（NAT66 か、本当のアドレスを保つ設定）が要り、
  この VPS ではまだ試していません。
- 認可 API はループバックにだけ出て、インターネットには出ません（Caddy も通しません）。守りはトークンです。
  VPS のほかのプロセスからも届くので、トークンは sops で Velocity と認証サービスにだけ渡します。
- tailnet のアドレス（100.64.0.2）へ、ホストの経路でそのまま届きます。
- 管理ポート（3002）が mc-whitelist ネットワーク上の Velocity から届く、という心配（レビュー L2）もなくなります。

**S3：UUID と名前を信じる前提。** Velocity は online-mode（`oriom.minecraft.proxy.onlineMode = true`、
VM テストだけ false）です。Paper は Velocity の modern forwarding しか受けません（秘密が合わない接続は Paper が切る）。
そのうえで、Paper のポートは tailscale0 にだけ開き、ACL は tag:ingress からだけ許します。

## 秘密情報（オーナーが入れる）

| キー | ファイル | 使うノード | 作り方 |
|---|---|---|---|
| `mc-velocity-forwarding-secret` | `containers/mc-velocity/secrets.yaml`（新しく作る） | VPS と home-desktop | `openssl rand -hex 32` |
| `mc-auth-authz-token` | `containers/mc-whitelist-auth/secrets.yaml`（既存） | VPS（認証サービスと Velocity） | `openssl rand -hex 32` |
| `mc-backup-restic-password` | `containers/mc-paper/secrets.yaml`（新しく作る） | home-desktop と VPS | `openssl rand -base64 33` |
| `mc-backup-rest-password` | `containers/mc-paper/secrets.yaml` | home-desktop と VPS | `openssl rand -hex 32` |

1. `.sops.yaml` に、`containers/mc-velocity/secrets.yaml` と `containers/mc-paper/secrets.yaml` の規則を足します。
   宛先は kagoya-vps、home_desktop、オペレーター（PQC の鍵を含む）です。
2. 値を入れます（`./bin/secret-edit.sh mc-velocity` など）。
3. `mc-backup-rest-password` は、home-desktop の restic REST サーバーのユーザー `minecraft` のパスワードです。
   `containers/backup-receiver` の `restic_htpasswd` に `htpasswd -nB minecraft` の行を足します。
4. Nix に、入れたことを書きます：
   - `hosts/kagoya_vps/default.nix`：`services.mc-whitelist-auth.secrets` に `"mc-auth-authz-token"`、
     `services.mc-velocity.secrets = [ "mc-velocity-forwarding-secret" "mc-auth-authz-token" ];`、
     `services.mc-paper.backup.pull.enable = true;`
   - `hosts/home_desktop/default.nix`：`services.mc-paper.secrets = [ "mc-velocity-forwarding-secret" ];`、
     `services.mc-paper.backup.enable = true;`

秘密がそろうまで、Velocity と Paper は起動しません。`mc-velocity-not-ready` と `mc-paper-not-ready` のユニットが、
何が足りないかをログに出します。

## オーナーの OK が要るもの

| | 何 | どこ | いま |
|---|---|---|---|
| 🔓 | 25565（TCP、IPv4・IPv6）をインターネットに開ける | `oriom.minecraft.proxy.openFirewall`（`hosts/common/minecraft.nix`） | `false` |
| 🧱 | home-desktop の tailscale0 で 25601・25602・25612 を開ける | `containers/mc-paper/firewall.nix` | このブランチに入っている（別コミット） |
| 🧱 | Headscale の ACL に tag:ingress → tag:worker:25601,25602,25612 を足す | `containers/headscale/acl.hujson` | このブランチに入っている（別コミット） |
| 📜 | Minecraft の EULA（https://aka.ms/MinecraftEULA）に同意する | `oriom.minecraft.acceptEula` | `false`（Paper は起動しない） |

ファイアウォールと ACL のコミットは、デプロイすると効きます。マージの前に OK をもらってください。
25565 は、OK のあとで `openFirewall = true` にしてデプロイします。

## デプロイと確認

順番：①秘密と EULA → ②home-desktop をデプロイ（Paper が起動する） → ③VPS をデプロイ（ACL、Velocity）
→ ④確認 → ⑤OK をもらって 25565 を開く。

```sh
# home-desktop
systemctl status podman-mc-oriom-lobby podman-mc-oriom-main podman-mc-tompedia-main --no-pager
journalctl -u podman-mc-oriom-lobby -n 30 --no-pager      # Done (…)! が出ている
# VPS
systemctl status podman-mc-velocity --no-pager
journalctl -u podman-mc-velocity -n 30 --no-pager           # authorizing logins at …、Done
cat /run/mc-status/status                                    # velocity=up、各サーバー=up
tailscale ping 100.64.0.2
```

25565 を開く前でも、自分のクライアントで試せます。`ssh -L 25565:127.0.0.1:25565 operator@133.18.180.180` で
トンネルを張り、手元の `hosts` ファイルで `mc.oriom.dev`（または `mc.tompedia.jp`）を `127.0.0.1` に向けてから、
その名前で接続します（打ったホスト名で団体が決まるので、`localhost` では入れません）。確かめること：

1. 未認証で接続すると、URL つきで切られる。URL を開いて認証し、接続し直すと入れる。
2. `mc.oriom.dev` ならロビー、`mc.tompedia.jp` なら tompedia の本番に入る。
3. `/server` に自分の団体のサーバーだけが出る。
4. 管理画面で自分の登録を失効すると、1 分以内に切られる。
5. home-desktop の Paper を止めると「停止中」と出て切られる。

**ロールバック：** `./bin/vps-rollback.sh`（VPS）と、home-desktop の前の世代への `nixos-rebuild switch --rollback`。
ワールドは `dataDir` に残るので、世代を戻しても消えません。25565 を閉じたいだけなら `openFirewall = false` でデプロイします。

## 監視

`mc-status.timer`（VPS、2 分ごと）が、Velocity（127.0.0.1:25565）と各サーバー（tailnet のアドレス）に
Minecraft の status ping を打ちます。結果は `/run/mc-status/status` に `名前=up|down` で書き、変わったときだけ
ログに出します（`journalctl -u mc-status`）。`./bin/vps-status.sh` も、この内容を `mc_` で始まる行で出します。
desktop が止まっていてもユニットは失敗にしません（失敗するとデプロイが止まるため）。

プレイヤーの IP アドレス：Velocity は接続と切断を、接続元の IP アドレスつきでジャーナルに書きます
（`log-player-connections`、`enable-player-address-logging`）。荒らしの調査に使うためです。保存期間は VPS の journald の
設定（今は既定：ディスクの 10% まで、古いものから消える）に従います。tompedia の人には、入るときに
「接続元の IP アドレスを記録します」と伝えてください。短くしたいときは `services.journald.extraConfig` の
`MaxRetentionSec=` で決めます（決めていません）。

`onlineMode = false` は VM テストのためだけの設定です。`openFirewall = true` と一緒にすると、ビルドがエラーで止まります
（誰でも好きな名前と UUID で入れてしまうため）。

## メモリ

- VPS：Velocity は上限 512 MiB（ヒープ 320 MiB）。空きは約 1.98 GiB（2026-12-11 時点）なので収まります。
- home-desktop（7.76 GiB、空き 7.32 GiB、スワップなし、2026-12-11 に実測）：
  oriom のロビー 768 MiB（ヒープ 384 MiB、平らなワールド）、oriom の本番 2.5 GiB（ヒープ 1.75 GiB）、
  tompedia の本番 2.5 GiB（ヒープ 1.75 GiB）で、上限の合計は 5.8 GiB です。残りは約 1.5 GiB で、OS とページキャッシュ、
  backup-receiver、cluster-agent に使います。最初の案の 4 台（7 GiB）は収まらないので、オーナーの決めたとおり、
  tompedia はロビーなしで本番に直接入れます。
- 人数が増えて足りなくなったら、まず本番の `view-distance` を下げ、それでも足りなければ本番の `memory` を
  下げるか、ノードを増やします。

## 出どころとライセンス

すべて Nix がハッシュで固定して取ります。実行中は何もダウンロードしません。

| もの | 版 | 出どころ | ライセンス |
|---|---|---|---|
| Velocity | 4.3.2-unstable-2026-11-03 | nixpkgs の `velocity`（PaperMC/Velocity のソースからビルド。flake.lock で固定） | GPL-3.0-only（プロキシ）と MIT（API） |
| Paper | 26.3-256 | nixpkgs の `papermc`（fill-data.papermc.io の paperclip jar、ハッシュ固定） | GPL-3.0-only |
| Minecraft サーバー | 26.3 | Mojang（piston-data.mojang.com）。paperclip が jar の中の SHA-256 で確かめ、ビルドのときに取って当てる（`containers/mc-paper/package.nix` の固定出力のハッシュ） | Minecraft EULA（再配布しない。オーナーの同意が要る） |
| Paper のライブラリ | paperclip の一覧のとおり | Maven Central ほか（paperclip が SHA-256 で確かめる） | それぞれのライセンス（Apache-2.0、MIT など） |
| ViaVersion | 5.12.3 | github.com/ViaVersion/ViaVersion の Releases（`fetchurl`、ハッシュ固定） | GPL-3.0 |
| ViaBackwards | 5.12.3 | github.com/ViaVersion/ViaBackwards の Releases（同上） | GPL-3.0 |
| Oriom Gate（認可プラグイン） | 1.0.0 | このリポジトリの `plugin/`（Velocity の jar に対してビルド） | このリポジトリと同じ |
| Java | OpenJDK 25（headless） | nixpkgs の `jdk25_headless` | GPL-2.0 with Classpath Exception |

版を上げるのは `nix flake update`（Velocity、Paper、Java）と、`package.nix` の URL とハッシュ（ViaVersion、
ViaBackwards）です。Paper の版が変わると `containers/mc-paper/package.nix` の `outputHash` も変わるので、
一度ビルドして出たハッシュを書きます。ViaVersion が新しい Minecraft の版に対応しているかも確かめます。

## テスト

```sh
nix build .#vmTests.mc-proxy -L     # 3 台の VM（KVM が要る）
```

`tests/mc-proxy.nix`：未認証のキックとワンタイム URL、未知のホストの拒否、認証済みが入ってテナントのサーバーへ
行くこと（Paper に UUID が届く＝modern forwarding）、別の団体のホストでは入れないこと、接続中の失効で切れること、
Velocity を通らない直接の接続を Paper が断ること、tailnet でない口ではポートが閉じていること、status ping、
IPv4・IPv6 での待ち受け。online-mode とバックアップは VM では確かめていません（Mojang と restic のサーバーが要るため）。

## 残っていること（レビュー 2026-12-11 のあと）

- ロビーの看板は作っていません（Paper のプラグインが要る）。代わりにクリックできるチャットのメニュー、`/server`
  （同じ団体のサーバーだけ）、`/lobby` で移ります。
- Headscale の ACL のポートは手で書いています（レジストリから作っていません）。サーバーを足すときは
  `containers/mc-paper/README.md` の手順で直します。レジストリと ACL を `nix flake check` で突き合わせるのは、あとで。
- VM テストにないもの：tompedia の人が `/server oriom-main` を打つケース（コードでは `/server` の一覧と、移動前の
  `server` つきの再認可の 2 か所で止めています）、online-mode、バックアップの実行、ViaVersion での古いクライアント。
  デプロイの前に手で確かめます（レビューの「デプロイ前に手で確かめること」）。
- 30 秒ごとの再確認で認可 API がエラーのときは、接続を保ちます（ログインとサーバー移動は拒否）。認証サービスが
  止まっているあいだは失効が効きません（`containers/mc-whitelist-auth/README.md` の「失効の効き方」）。
- Netty のネイティブの転送は、`/tmp` が noexec なので使わず、Java の NIO で動きます（差は小さい）。
- tompedia のロビーは、メモリに余裕ができたら足します。

## あとで：ノードを増やして、落ちたら切り替える

`containers/mc-whitelist-auth/README.md` の「サーバーの登録と、あとで同期・切り替えに移す方法」に書いた方法で移せます。
このモジュールで関係するところ：

- Velocity の `[servers]` は `oriom.minecraft.nodeAddresses.<node>` から作ります。レジストリに `nodes`（主系と待機系）を
  入れたら、ここで主系のアドレスを選び、プラグインに待機系を渡します（`KickedFromServerEvent` で、主系に届かないとき
  待機系へつなぐ）。
- ワールドは `dataDir` 1 つだけにあり、バックアップ（`containers/mc-paper/backup.nix`）と同じ `save-off` → `save-all flush`
  → コピー → `save-on` の手順で待機系へ写せます。
- Paper のコンテナはノードを問いません（`node` が自分のホスト名のサーバーだけを起動します）。待機系のノードに
  `containers/mc-paper` を入れ、そのノードの tailscale0 と ACL のポートを足します。
