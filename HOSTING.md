# サービスを持ち込むときの決まり

このクラスターにサービスを持ち込む人（ほかのプロジェクトの PM やエージェント）向けの要件です。
仕組みの詳細は `containers/README.md`、ノードの詳細は `hosts/<node>/` を見てください。
ここに書いた方針は 2026-12-09 にオーナーが決めたものです。

## ノード

| ノード | 役割 | 大きさ | 置くもの |
|---|---|---|---|
| `kagoya-vps` | 唯一の公開入口（Caddy、Headscale）。Headscale のタグは `tag:ingress` | 3 vCPU、RAM 2.9 GiB（スワップは zram だけ） | **速さが大事なアプリ**（入口と同じ場所なので速い） |
| `home-desktop` | desktop-1 上の Hyper-V VM。`tag:worker`。再起動やスリープで止まることがある（再起動から復帰まで約 3 分） | 4 vCPU、RAM 8 GiB、データディスク 512 GB（`/srv/data`） | **メモリをたくさん使うアプリ** |

- 主系を desktop に移す予定はあまりありません。迷ったら VPS に置き、VPS のメモリに収まらないものを desktop に置きます。
- VPS が落ちると入口も落ちるので、VPS 上のサービスに待機系は作りません。備えはバックアップ（restic、毎日。PDS は毎時）です。

### 2026-12-09 時点の VPS の空き（読み取りだけで確認）

| 項目 | 値 |
|---|---|
| メモリ | 2903 MiB 中、available 約 2080 MiB（ページキャッシュ込み）。zram スワップ 1451 MiB 中 258 MiB 使用 |
| ディスク `/` | 392 GB 中 92 GB 使用、空き 280 GB |
| Nix ストア | 7.7 GB（8,915 パス） |

メモリは新しいサービスを置くたびに減ります。持ち込むときは `--memory` の上限を申告し、合計が収まるかを確かめます。

## 落ちたときの決まり

振り分けは VPS の Caddy だけで行います（`lb_policy first` とアクティブヘルスチェック）。自前のフェイルオーバー制御や k3s は今は使いません。そのため、待機系は「常に起動しておく（ウォーム）」しか選べません。

- **desktop で動くアプリが落ちたときの基本は、一時停止ページです。** VPS の Caddy が `handle_errors` で「一時停止中」の静的ページを返します。VPS には desktop のアプリと同じものを常駐させる余裕がないためです。
- **数百 MiB 以内で動く小さい版があるアプリだけ**、VPS にウォームで置き、`lb_policy first` で切り替えます（先頭が desktop、2 番目が VPS）。desktop が戻れば自動で戻ります。
- **データを持つアプリの複製は、VPS から取りに行くか、VPS から送る向きだけ**です。Headscale の ACL は worker から ingress への接続を許していません（`containers/headscale/acl.hujson`）。この ACL は変えません。
  - 例: Postgres のストリーミング複製は「desktop が主系、VPS がスタンバイ」なら成り立ちます（スタンバイから主系へ接続するため）。逆向きは使えません。
- Caddy から desktop へは tailnet（`100.64.0.2:<port>`）でつなぎます。そのポートについて、ACL の `tag:ingress → tag:worker:<port>` と、desktop の `networking.firewall.interfaces.tailscale0.allowedTCPPorts` の両方が要ります（`containers/backup-receiver/default.nix` と同じ書き方）。

```caddy
example.oriom.dev {
  reverse_proxy 100.64.0.2:3002 127.0.0.1:3002 {
    lb_policy first
    health_uri /health
    health_interval 5s
    health_fails 2
  }
}
```

## Nix の世代と GC

両ノードとも、週 1 回（日曜 19:30 UTC、月曜 04:30 JST）に Nix の世代を整理します（`modules/nix-generation-gc.nix`）。

- 残すのは、system プロファイルの最新 10 世代です。VPS では、ロールバック用の `oriom-deploy-rollback` も 10 世代残します。ブートメニューのエントリも 10 個までです。
- 世代を消したあとで `nix-collect-garbage` を実行します。1 時間後に `nix-store --optimise` も実行します（どちらも低い優先度）。
- 消した世代のブートメニューのエントリは、次の switch まで残ります。選んでも起動できませんが、既定のエントリは今の世代です。
- GC や optimise が失敗しても、ユニットは failed になりません。デプロイのヘルスチェック（`systemctl --failed`、`is-system-running`）を止めないためです。失敗は journal に warning として残ります（`journalctl -u oriom-nix-generation-gc`）。

### VPS のデプロイとの関係

- `./bin/vps-deploy.sh` は、新しいシステムをコピーした直後に `oriom-deploy-candidate` プロファイルで GC ルートにします。コピーしたシステムがその前に GC で消えていたら、もう一度コピーします。デプロイが完了するか、リカバーが成功すると、このプロファイルは消えます。
- GC はデプロイのロックを取りません。デプロイに要るシステムはすべて GC ルートになっているので、同時に走っても消えるものはありません。
- 開いているトランザクション（`~operator/.local/state/oriom-vps/transaction`）が 2 時間より新しいときは、その週の GC をスキップします。2 回続けてスキップすると、journal に error を出します。
- トランザクションが 2 時間より古いとき（クライアントが止まり、ウォッチドッグが戻したあとなど）は、警告を出して GC を実行します。トランザクションを片付けるには `./bin/vps-recover.sh` を実行します。
- `./bin/vps-status.sh` は、GC の最後の結果を `nix_gc_last_run`、`nix_gc_result`、`nix_gc_consecutive_skips` に出します。残っている候補は `candidate_system` に出します。home-desktop では journal だけで確かめます。

## 公開の決まり

- コンテナのポートは **ループバック（`127.0.0.1`）にだけ公開**します。ほかのアドレスへの公開は `nix flake check` で失敗します（`modules/container-policy.nix`）。
- 外への公開は **VPS の Caddy の virtualHost** で行います。サービスのモジュールに `services.caddy.virtualHosts."<name>.oriom.dev"` を書きます（例: `containers/cluster-hello/default.nix`）。証明書は Caddy が ACME で取ります。
- DNS はオーナーが Cloudflare で設定します（**DNS only**、プロキシは使いません）。
- **新しい公開（ドメイン、ポート）にはオーナーの OK が必要**です。Caddy を通らない直接のポート公開は例外で、理由と消し方を README に書きます。

## コンテナの決まり

- レジストリのイメージは **`@sha256:` の digest で固定**します（固定しないと評価が失敗します）。
- このリポジトリでビルドするイメージは **`lib/local-image.nix`** を使います。ホスト上でビルドし、レジストリは使いません。
  - ビルドが重いもの（Rust のコンパイルなど）は、Nix でイメージを作り（`dockerTools.buildLayeredImage`）、`imageFile` で読み込みます。システムと一緒に手元でビルドされ、VPS ではビルドしません（例: `containers/timep-ingest`）。
- `extraOptions` に次を付けます。最小の例は `containers/cluster-hello/default.nix` です。
  - `--memory=<上限>`、`--cpus=<上限>`、`--pids-limit=<上限>`
  - `--cap-drop=ALL`、`--security-opt=no-new-privileges`
  - `--read-only`（書き込みが要る場所だけ tmpfs かボリュームにする）
  - `--log-driver=journald`
- アーキテクチャは `x86_64-linux` だけです。
- ヘルスチェック用のパス（例: `/health`）を用意します。デプロイの確認と切り替えの判定に使います。

## 秘密情報

- sops-nix で配ります。値は **オーナーが入れます**（`./bin/secret-edit.sh <service>`）。PM は変数名と用途を渡し、値はリポジトリにもチャットにも書きません。
- 暗号化の宛先は `.sops.yaml` で **サービスごとに** 決めます。そのサービスを動かす予定のノードなら、基本的に渡してかまいません。全部に当てはまるルールは作りません。

## 静的サイトの決まり

- 中身は **Nix ストアに置き、Caddy の `file_server` で配ります**。イメージやボリュームには入れません（例: `containers/mosimo-web`、`containers/mosimo-gov-web`）。
- Nix ストアのファイルは mtime が 1 に固定されていて、Last-Modified や ETag が中身の変化を表しません。そのため:
  - **HTML（とマニフェスト）は `Cache-Control: no-store`** にし、`If-Modified-Since` を外します。
  - **ファイル名にハッシュが付いた資産は `public, max-age=31536000, immutable`** にします。
- **大きなバイナリ（モデルファイル、圧縮済みのアーカイブなど）には `encode` をかけません。** VPS の CPU を無駄に使い、Range リクエストも効かなくなります。テキストを圧縮したいときは、ビルド時に `.zst`/`.br`/`.gz` を作って `file_server { precompressed }` で配ります。
- 大きなファイルは `pkgs.fetchurl { url; hash; }` などで固定し、元の置き場所を 1 か所に決めます（Nix ストアはバックアップの対象外です）。

```caddy
root * ${root}
encode zstd gzip
header /assets/* Cache-Control "public, max-age=31536000, immutable"
@page not path /assets/*
request_header @page -If-Modified-Since
header @page Cache-Control no-store
file_server
```

## 持ち込みの流れ

1. **要件を聞く。** 必要なメモリと CPU、速さが大事か、データを持つか、公開するドメインとポート、秘密情報の変数名、ヘルスチェックのパス、落ちたときに一時停止ページでよいか。
2. **定義を受け取る。** `containers/<name>/` に、`default.nix`（コンテナ、Caddy の virtualHost、必要ならファイアウォール）、Containerfile とソース、README を置く形で受け取ります。外部リポジトリの実装は、このリポジトリの `containers/<name>/default.nix` から読み込みます（`containers/README.md`）。
3. **別のワーカーがレビューとセキュリティチェックをする。** この文書の決まりに沿っているか、公開範囲、権限、秘密情報の扱いを見ます。`nix flake check` が通ることも確かめます。
4. **デプロイする。** VPS は `./bin/vps-deploy.sh`、desktop は `./bin/home-desktop-deploy.sh`。新しい公開はオーナーの OK を得てから行います。デプロイのスクリプトは、どこで止まっても 0 以外で終わります。成否は終了コードで判断します。`| tail` や `| tee` を付けると、パイプの終了コードはスクリプトのものではなくなるので、`set -o pipefail` を付けるか `${PIPESTATUS[0]}` を見ます。終了コードの扱いは `bash tests/deploy-exit-codes.sh` で確かめられます（ssh などをスタブにするので、VPS にもノードにも触りません）。
5. **動作を確かめ、ロールバック手順を残す。** 外からヘルスチェックのパスを叩いて確かめます。戻すときは `./bin/vps-rollback.sh`（VPS）か、コミットの revert と再デプロイです。

## 将来の計画

VPS のメモリが足りなくなってきたら、アクセスの少ないコンテナを desktop へ退避させるオーケストレーションを入れる予定です。アクセス数は Caddy の `per_host` メトリクスで測れます（`containers/cluster-dashboard/default.nix` で有効）。退避したサービスは、desktop が落ちている間は一時停止ページになります。

そのため、新しく持ち込むサービスは **どちらのノードでも動ける作り** にしておいてください。

- イメージがどちらのノードでもビルドできる。
- 秘密情報を両方のノード宛てに暗号化できる。
- できるだけ状態を持たない。持つなら、ノード間での移し方を README に書く。
- ヘルスチェックのパスがある。
