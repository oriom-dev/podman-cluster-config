# mc-whitelist-auth

Minecraft サーバーに入れる人を、団体（テナント）ごとに決めるサービスです。
Velocity（段階 C で作る）がログインのたびにここへ問い合わせ、未登録のプレイヤーには
ワンタイムの URL を見せて切断します。プレイヤーがその URL を開き、団体ごとに決められた
方法でサインインすると、その Minecraft アカウントが登録され、接続し直すと入れます。

```
プレイヤー ──(mc.oriom.dev / mc.tompedia.jp)──▶ Velocity ──POST /v1/authorize──▶ mc-whitelist-auth ──▶ PostgreSQL
                                                     │  未登録: 「https://mc.oriom.dev/Ab3dEf を開いてください」で切断
ブラウザ ──https://<団体のドメイン>/<コード>──▶ Caddy ──▶ 公開ポート（確認画面 → サインイン → 登録）
```

## 構成

| ポート | 用途 | 届く範囲 |
|---|---|---|
| 3000 公開 | 認証ページ（Host で団体を決める） | ホストの 127.0.0.1:3003 → Caddy。`publicTenants` に入れた団体のドメインだけ |
| 3001 内部 | `POST /v1/authorize`（Velocity 用） | 公開しない。`mc-whitelist` ネットワークのコンテナだけ。トークン必須 |
| 3002 管理 | 管理画面 | ホストの 127.0.0.1:3004 だけ（SSH トンネル）。管理トークン必須 |

- アプリ：`app/`（Node.js 24、Hono、pg、jose、SimpleWebAuthn）。`package.nix` が Nix で
  オフラインにビルドし、ビルド中にユニットテストと PostgreSQL を使う結合テストを走らせ、
  シェルのない OCI イメージを作ります（`containers/timep-app` と同じ作り方）。
- データ：`containers/mc-whitelist-db`（PostgreSQL 17）。テーブルは `mca_` で始まり、
  起動時に `mca_schema_version` を見て足りない分だけ作ります。毎晩 `pg_dump` され restic へ。
- 団体とサーバーの定義：`hosts/common/minecraft.nix`（形は `modules/minecraft.nix`）。
  Nix が JSON にしてコンテナに読み取り専用で渡します。
- メモリ：コンテナの上限 192 MiB（V8 のヒープは 96 MiB まで）。

## 団体（テナント）

団体ごとに、接続に使うホスト名、認証ページのドメイン、サインイン方法、期限、
入れるサーバーを決めます。

| | oriom | tompedia |
|---|---|---|
| 接続先 / 認証ページ | mc.oriom.dev | mc.tompedia.jp |
| 方法 | 招待コード（1 回限り・7 日、オーナーだけが発行）＋パスキー（RP ID は mc.oriom.dev） | Google Workspace（`hd=tompedia.jp` を ID トークンで確認、`*@tompedia.jp`、拒否リスト） |
| 期限 | なし | 毎年 4 月 1 日 0:00（日本時間）。登録から 30 日以内に来る 4/1 は飛ばす |
| 1 人あたり | 3 アカウントまで | 3 アカウントまで |
| 入れるサーバー | oriom-lobby, oriom-main | tompedia-lobby, tompedia-main |

団体のあいだは見えません。

- ユーザーは団体ごとに別です（同じ人でも oriom と tompedia では別の登録）。
- 認証ページは団体のドメインでだけ開けます。ほかの団体のコードは 404 になります。
- 登録は「団体 × Minecraft UUID」です。ほかの団体のホストで接続しても入れません。
  Velocity がサーバー移動のときに `server` を送れば、団体のサーバー以外へは移れません。
- Cookie は団体のドメインごとです（`__Host-` 付き）。

団体を足すときは `hosts/common/minecraft.nix` に書き、DNS を VPS に向けます。
公開するときは `publicTenants` に入れます（新しい公開なのでオーナーの OK が要ります）。

## 認証の流れと守り

1. Velocity が `authorize` を呼ぶ。未登録・期限切れなら、6 文字のコードを発行して URL を返す。
   - コードは 10 分で切れます。期限が 3 分以上残っていれば同じコードを返します。
     1 人・1 時間あたり 12 個までです。未知のホストにはコードを出しません。
2. プレイヤーが URL を開く（GET）。Minecraft の名前と UUID を見せるだけで、**コードは使いません**。
   画面には「自分の画面に出た URL のときだけ進む」と書いてあります。
3. ボタンを押す（POST）。Origin の確認と CSRF トークン（二重送信 Cookie）がないと 403 になります。
   - oriom：招待コードを確かめてから、パスキーを作ります（ユーザー確認は必須、resident key）。
     登録済みの人は、パスキーでサインインします。
   - tompedia：Google へ移ります（PKCE、state、nonce、`hd` のヒント、`prompt=select_account`）。
4. サインインに成功すると、1 つのトランザクションで次を行います：コードを使い切る、
   招待コードを使い切る、ユーザーとパスキーを作る、Minecraft UUID を結びつける、監査ログを書く。
   - 途中の状態（WebAuthn のチャレンジ、OAuth の state など）は `mca_flow` にあり、1 回しか使えません（10 分）。
   - 別の人の有効な登録になっている UUID は奪えません。停止された人は登録できません。
5. 接続し直すと `allowed: true` になります。

そのほかの守り：

- CSP（スクリプトは自分のファイルだけ）、`Referrer-Policy: no-referrer`（URL のコードを Google に渡さない）、HSTS、フレーム禁止。
- Google の ID トークンは、署名（Google の JWKS）、発行者、audience、期限を確かめます。
  そのうえで、nonce、`hd == tompedia.jp`、`email_verified`、メールのドメインがちょうど `tompedia.jp` であること、
  拒否リストにないことを確かめます。`hd` パラメータは画面の絞り込みだけで、検証には使いません。
- トークンの比較は定数時間です。API トークンはヘッダーでだけ受け取ります。
- レート制限（メモリ上、再起動で戻る）：認証ページ 60 回/分、POST 20 回/分、管理ログイン 5 回/分。
  IPv4 はアドレスごと、IPv6 は /64 ごとに数えます。IP は Caddy からの接続のときだけ X-Forwarded-For を使います
  （コンテナの既定ゲートウェイを自動で見つけます）。詳しくは「IPv4 / IPv6」。

## 認可 API（Velocity 向け）

```
POST http://127.0.0.1:3005/v1/authorize      # VPS の上から（Velocity）
Authorization: Bearer <mc-auth-authz-token>
Content-Type: application/json

{"uuid": "<プレイヤー UUID>", "username": "<名前>", "host": "<接続に使ったホスト名>", "server": "<移動先、任意>"}
```

答えはいつも 200 です。

- 入れる：`{"allowed": true, "tenant": "oriom", "servers": [...], "defaultServer": "oriom-lobby", "expiresAt": null}`
- 入れない：`{"allowed": false, "reason": "...", "message": "<切断画面に出す文>", "url": "...", "code": "...", "expiresAt": "..."}`
  - `reason`：`not_linked` / `expired`（URL あり）、`unknown_host` / `server_not_allowed` / `rate_limited` / `invalid_request`（URL なし）
- トークンが違えば 401、トークンが未設定なら 503 です。Velocity は失敗したら入れない（fail-closed）でください。

Velocity（`containers/mc-velocity`）はホストネットワークで動くので、Podman のネットワークには入れません。
そのため、`services.mc-velocity` を有効にすると、このコンテナは 3001 を **`127.0.0.1:3005` にだけ**公開します
（`authzHostPort`）。Caddy は通らず、ほかのアドレスにも出ません。守りはトークンです。
Velocity のプラグインは、ログイン時、サーバー移動時（`server` 付き）、接続中のプレイヤー全員を 30 秒ごとに呼びます。

## 管理画面

```sh
ssh -L 3004:127.0.0.1:3004 operator@133.18.180.180
# ブラウザで http://127.0.0.1:3004/ を開き、管理トークンでサインイン
```

- 団体ごとに、登録（Minecraft アカウント）・人・招待コードの一覧を見られます。監査ログもあります。
- 登録の失効：その Minecraft アカウントの登録を終わらせます。本人は認証し直せば戻れます。
- 人の停止：その人の登録をすべて失効し、以後その人は認証できません（個人ごとの失効）。
- 団体全体の失効：団体の登録をすべて失効します。全員が認証し直します（確認のため団体 ID を入力）。
- 招待コードの発行（oriom）：発行した画面に 1 回だけ表示されます（DB にはハッシュだけ）。取り消しもできます。
- サインインさせないアドレス（tompedia などの Google の団体）：共有アカウントやグループ用のアカウントを足すと、
  そのアドレスでは Google で登録できなくなります。団体ごとに DB（`mca_deny_email`）に入り、追加・削除は監査ログ
  （`deny_email_added` / `deny_email_removed`）に残ります。団体のドメインのアドレスだけ受け付けます。
  追加するときに「このアドレスの人の今の登録もすぐ失効させる」（既定で選ばれています）を選ぶと、その人の有効な登録がすぐ失効します
  （理由 `denied_email`）。選ばなければ、今の登録は期限（4 月）か別の失効まで残り、次のサインインから断ります。
  外しても、失効した登録は戻りません（もう一度サインインすれば登録できます）。

**失効の効き方**：認可は、ログインとサーバー移動のたびに確かめます。認証サービスだけ（段階 A・B）では、
遊んでいる最中の人は、次のログインかサーバー移動まで切れません。段階 C の Velocity は接続中のプレイヤーを
30 秒ごとに確かめ直すので、失効・停止・期限切れから 1 分以内に切れます（`containers/mc-velocity`）。
ただし、確かめ直しで認可 API がエラーになったとき（認証サービスが止まっている、再起動中など）は、遊んでいる人を
切りません（新しいログインとサーバー移動は拒否します）。**認証サービスが止まっているあいだは、失効しても
遊んでいる人は切れません。** 急いで切りたいときは、認証サービスが動いていることを `./bin/vps-status.sh` で確かめてから
失効させてください。

管理画面は Caddy を通らず、インターネットからは届きません。VPS のほかのアカウントからも
127.0.0.1 には届くので、管理トークンで守っています。セッションはメモリ上（12 時間、再起動で切れます）です。

## 秘密情報（オーナーが入れる）

すべて `containers/mc-whitelist-auth/secrets.yaml` に入れます（`.sops.yaml` で VPS とオペレーター宛て）。

```sh
./bin/secret-edit.sh mc-whitelist-auth
```

| キー | 中身 | 作り方 | 入れないと |
|---|---|---|---|
| `mc-whitelist-auth_env`（既存） | `DB_URL=postgresql://whitelist_auth:<パスワード>@mc-whitelist-db.ts.home.arpa:5432/defaultdb?sslmode=disable` | 既存のまま | `mc-auth-db-password` がないとき起動しない（あるときは使わない） |
| `mc-auth-authz-token` | Velocity との共有トークン | `openssl rand -hex 32` | 認可 API が 503（Velocity ができるまでは不要） |
| `mc-auth-admin-token` | 管理画面のトークン | `openssl rand -base64 33` | 管理画面にサインインできない（招待コードを出せない） |
| `mc-auth-db-password` | アプリ専用の DB ロール `mca_app` のパスワード | `openssl rand -hex 32`（英数字だけ） | スーパーユーザーのまま DB につなぐ |
| `mc-auth-google-client-secret-tompedia` | tompedia の Google OAuth クライアントシークレット | 下の手順 | Google サインインが「準備中」 |

入れたら、そのキーを `hosts/kagoya_vps/default.nix` の `services.mc-whitelist-auth.secrets` に足します
（リストにないキーは読みません。リストにあるのに sops にないとビルドが失敗します）。

`mc-auth-db-password` を足すと、起動の前に `mc-whitelist-auth-db-role.service` が DB にスーパーユーザーでない
ロール `mca_app`（CREATEDB も CREATEROLE もなし）を作り、パスワードを設定し、`mca_` テーブルの持ち主にします。
このときアプリのコンテナには `mc-whitelist-auth_env`（スーパーユーザーの `DB_URL`）を渡しません。
アプリが受け取るのは、資格情報のない `DB_URL=postgresql://mca_app@<dbAddress>` と、`mca_app` のパスワードのファイルだけです
（`dbAddress` の既定は `mc-whitelist-db.ts.home.arpa:5432/defaultdb?sslmode=disable`）。アプリが乗っ取られても、
スーパーユーザーのパスワードは手に入らず、`COPY ... PROGRAM` や DB 全体には届きません。ロールの設定は
`podman exec mc-whitelist-db psql`（コンテナの中のローカル接続）で行い、バックアップ（`pg_dump`）も DB のコンテナ側で行います。
パスワードを替えるときは sops の値を替えてデプロイするだけです。`mc-auth-db-password` がないあいだは、
これまでどおりスーパーユーザーの `DB_URL` でつなぎ、デプロイ時に警告が出ます。

確かめ方（デプロイ後）：`sudo podman inspect mc-whitelist-auth --format '{{range .Config.Env}}{{println .}}{{end}}' | grep DB_URL`
が `postgresql://mca_app@…` だけで、パスワードを含まないこと。

既存の `mc-whitelist-auth_env` には、前のアプリ用の `BETTER_AUTH_SECRET`、`BETTER_AUTH_URL`、`PUBLIC_BASE_URL`、
`GOOGLE_CLIENT_ID`、`GOOGLE_CLIENT_SECRET`、`ADMIN_EMAIL_ALLOWLIST`、`AUTHZ_API_TOKEN` が残っているかもしれません。
新しいアプリは使いません。`mc-auth-db-password` を入れればコンテナには渡りませんが、念のため `DB_URL` の 1 行だけにしてください：

```sh
./bin/secret-edit.sh mc-whitelist-auth
# mc-whitelist-auth_env を次の 1 行だけにする（パスワードは今の値のまま）
# DB_URL=postgresql://whitelist_auth:<今のパスワード>@mc-whitelist-db.ts.home.arpa:5432/defaultdb?sslmode=disable
```

### tompedia の Google OAuth クライアント

1. tompedia.jp の Google Workspace に属する Google Cloud プロジェクトで、OAuth 同意画面を
   **ユーザーの種類「内部」** で作る（tompedia.jp のアカウントしかサインインできなくなり、アプリ側の確認と二重の守りになる）。
   スコープは `openid`、`email`、`profile` だけ。
2. 「OAuth クライアント ID」を「ウェブアプリケーション」で作り、承認済みのリダイレクト URI に
   `https://mc.tompedia.jp/auth/google/callback` を入れる。
3. クライアント ID（秘密ではない）を `hosts/common/minecraft.nix` の `tompedia.google.clientId` に書く。
4. クライアントシークレットを sops の `mc-auth-google-client-secret-tompedia` に入れ、`secrets` に足す。
5. 共有アカウントやグループ用のアカウント（団体の代表アドレスなど）は、管理画面の tompedia のページの
   「サインインさせないアドレス」に足す（リポジトリにはアドレスを書かない）。**最初の 1 件**として、
   団体の代表アドレスを公開する前に入れておく（「最初にやること」の 6）。

## 最初にやること（オーナー、この順番で）

1. **DNS を直す**：`mc.oriom.dev` の CNAME を `oriom.dev.` に（「DNS」の節）。直すまでページは開けません。
2. **秘密情報を入れる**：`mc-auth-admin-token` と `mc-auth-db-password` を sops に入れ、
   `services.mc-whitelist-auth.secrets` に足す。管理トークンがないと招待コードを出せず、oriom の人は誰も登録できません。
   ついでに `mc-whitelist-auth_env` を `DB_URL` の 1 行にする。
3. **デプロイする**（`./bin/vps-deploy.sh`）。
4. **デプロイ直後の確認**（次の節）。
5. **招待コードを出す**：管理画面で発行し、相手に渡す（7 日、1 回だけ）。
6. tompedia は、Google のクライアントを作って `clientId` と秘密を入れ、管理画面で代表アドレスを「サインインさせないアドレス」に
   足してから、オーナーの OK のあと `publicTenants` に足す。
7. Velocity（段階 C）の前に `mc-auth-authz-token` を入れる。

## デプロイ直後の確認

```sh
# ページ（IPv4 と IPv6 の両方）
curl -4 -sI https://mc.oriom.dev/ | head -1     # HTTP/2 200
curl -6 -sI https://mc.oriom.dev/ | head -1     # HTTP/2 200

# VPS で：ユニットとヘルス
systemctl status podman-mc-whitelist-auth mc-whitelist-auth-db-role --no-pager
journalctl -u podman-mc-whitelist-auth -n 20 --no-pager   # tenants …; trusted proxy …、not configured の一覧
```

- **ヘルスチェックの記録が進むか**：`podman inspect --format '{{json .State.Health}}' mc-whitelist-auth` を
  1 分あけて 2 回取り、`Log` の最後の `Start` の時刻が進んでいることを確かめます。VM テストで、手で打った
  `podman healthcheck run` が返らなかったことがあります。進まないときは `--health-cmd` をやめて、systemd のタイマーから
  `curl -sf http://127.0.0.1:3003/healthz` で見る形に替えます（コンテナは止まらないので、急ぎではありません）。
- **Caddy の X-Forwarded-For を信じているか**：起動ログの `trusted proxy <アドレス>` が、
  `podman inspect --format '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' mc-whitelist-auth` と同じことを確かめます。
  次に、VPS の上から 61 回続けて開きます（`for i in $(seq 61); do curl -s -o /dev/null -w '%{http_code}\n' --resolve mc.oriom.dev:443:127.0.0.1 https://mc.oriom.dev/; done | sort | uniq -c`）。
  最後が `429` になったら、すぐに手元の PC から `curl -sI https://mc.oriom.dev/` を開き、`200` なら正しく分かれて数えています。
  手元も `429` なら、全員が 1 つの枠になっています（ゲートウェイがずれている）。`MCA_TRUSTED_PROXY` で Caddy からの
  接続元のアドレスを指定してください。
- **DB のロール**：`podman exec mc-whitelist-db psql -U whitelist_auth -d defaultdb -Atc "SELECT DISTINCT usename FROM pg_stat_activity WHERE datname = 'defaultdb'"` に `mca_app` が出ること。

## バックアップと戻し方

DB は既存の毎晩のバックアップ（`containers/backup`、`pg_dump -d defaultdb`）に入っています（`mca_` テーブルも含みます）。
restic でローカルに取り、home-desktop にも写します。

```sh
sudo restic-daily snapshots
sudo restic-daily restore latest --target /tmp/restore --include /var/lib/backup/staging-daily/mc-whitelist.pgdump
sudo systemctl stop podman-mc-whitelist-auth
sudo podman exec -i mc-whitelist-db pg_restore -U whitelist_auth -d defaultdb --clean --if-exists \
  < /tmp/restore/var/lib/backup/staging-daily/mc-whitelist.pgdump
sudo systemctl restart mc-whitelist-auth-db-role podman-mc-whitelist-auth   # 持ち主を mca_app に戻してから起動
```

## 公開のスイッチ

- `services.mc-whitelist-auth.publicTenants = [ "oriom" "tompedia" ];`（mc.oriom.dev は前から、mc.tompedia.jp は
  2026-12-11 のオーナーの OK で公開）。Caddy が初回アクセスで証明書を取ります（DNS が先に正しく引けること。次の節）。
  Google のクライアント ID と秘密が入るまで、tompedia のページは「準備中」と出ます。
- 25565（Velocity）は `oriom.minecraft.proxy.openFirewall`（hosts/common/minecraft.nix）で開けます。
  2026-12-11 のオーナーの OK で `true` にしました。
  NixOS のファイアウォールは IPv4 と IPv6 の両方に効くので、1 か所で両方開きます。

## IPv4 / IPv6（デュアルスタック）

VPS は IPv4 `133.18.180.180` と IPv6 `2406:8c00:0:3462:133:18:180:180` の両方を持っています。
認証ページも 25565 も、両方で待ち受ける前提です。

- **認証ページ（HTTPS）**：Caddy は `:443` を IPv4 と IPv6 の両方で待ちます（既定）。
  443/tcp と 443/udp（HTTP/3）はすでに両方で開いています。アプリへは Caddy が 127.0.0.1 でつなぐので、
  コンテナのネットワークは IPv4 だけで足ります。
- **接続元 IP**：アプリは Caddy からの `X-Forwarded-For` の先頭を、IPv4 でも IPv6 でも正しく読みます。
  `::ffff:192.0.2.1` は `192.0.2.1` にそろえ、IPv6 は省略なしの小文字にそろえます。
  IPv6 のレート制限は /64 ごとにかけます（1 人が /64 を丸ごと持ち、中でアドレスを変えられるため）。
  IP アドレスの形でない値は使わず、直接の接続元を使います。
- **認可 API**：接続元 IP を見ません（Minecraft の UUID・名前・接続先ホストだけ）。IPv6 の影響はありません。
- **25565（段階 C の Velocity）**：Velocity は `bind = "[::]:25565"`、ホストネットワーク（`--network=host`）で動かします。
  Java は `[::]` で IPv4 と IPv6 の両方を受けます（`net.ipv6.bindv6only=0` が既定）。プレイヤーの本当のアドレスも見えます。
  Podman の `-p 25565:25565` を使う場合は、IPv6 を有効にしたネットワーク（`podman network create --ipv6`）が要ります。
  IPv4 だけのネットワークでは、IPv6 の接続がコンテナに届きません。
  バックエンド（desktop-1 の Paper）へは tailnet でつなぐので、そちらは IPv4 のままで構いません。

### DNS（オーナーが設定する）

| 名前 | 種類 | 値 |
| --- | --- | --- |
| `mc.oriom.dev` | CNAME | `oriom.dev.`（または A `133.18.180.180` と AAAA `2406:8c00:0:3462:133:18:180:180`） |
| `mc.tompedia.jp` | CNAME | `mc.oriom.dev.`（または上と同じ A と AAAA） |

- `oriom.dev` には A と AAAA の両方があるので、CNAME なら AAAA も自動でついてきます。
- **2026-12-11 の確認：`mc.oriom.dev` の CNAME が `orioim.dev.`（綴り違いで、存在しない名前）になっていて、
  A も AAAA も引けません。** `mc.tompedia.jp` はそこを指しているので、同じく引けません。
  公開の前に `oriom.dev.` に直してください。
- AAAA を足すと、Let's Encrypt は IPv6 でも確かめに来ることがあります。AAAA は、VPS に IPv6 で届く状態でだけ置いてください（いまは届きます）。
- Minecraft の SRV レコードは要りません（25565 を使うため）。
- 確かめ方：`dig +short A mc.oriom.dev`、`dig +short AAAA mc.oriom.dev`、
  `curl -6 -sI https://mc.oriom.dev/`、`curl -4 -sI https://mc.oriom.dev/`。

## メール認証の足し方（Stalwart ができてから）

団体の `methods` に `email-otp` を書くと、今は起動時に設定エラーで止まります（入れ忘れ防止）。
足すときは次を作ります。

1. 設定：`modules/minecraft.nix` の団体に `email.domain`（例 `tompedia.jp`）を足し（拒否は管理画面の `mca_deny_email` をそのまま使う）、
   `app/src/config.ts` の `email-otp` の拒否を外して読み込む。SMTP の接続先と認証情報は sops の
   `mc-auth-smtp`（`smtp+starttls://user:pass@mail.oriom.dev:587` の形）にする。
2. ルート（`app/src/web/public.tsx`）：`POST /:code/email/start`（アドレス入力、CSRF）→ 6 桁の数字を送る →
   `POST /:code/email/verify`（コード入力）→ 成功したら kind `email`（subject はアドレス）のユーザーを作り、
   `consumeAndLink` を呼ぶ。途中の状態は今と同じ `mca_flow`（kind `email-otp`。コードはハッシュで持ち、試行 5 回まで、10 分）。
   DB の `mca_user.kind` はすでに `email` を受け付けます。
3. 守り：リンクを開くだけで完了する方式にしない（メールのスキャナーが先に開くため）。
   アドレスごと・IP ごと・コードごとに回数を制限する。アドレスのドメインはちょうど一致、拒否リストを見る。
   送信元は `oriom.dev` 側のアドレス（SPF/DKIM/DMARC を Stalwart で整える。tompedia.jp の名前では送らない）。
4. テスト：`app/src/test/flows.test.ts` に、送信をスタブにした流れを足す。

## サーバーの登録と、あとで同期・切り替えに移す方法

サーバーは `hosts/common/minecraft.nix` の `oriom.minecraft.servers` に論理名で登録します。

```nix
oriom-main = { tenants = [ "oriom" ]; role = "main"; node = "home-desktop"; port = 25602; memory = "2560m"; };
```

- 団体はサーバーを論理名でしか知りません（`servers`、`defaultServer`）。どのノードのどのポートかは
  このレジストリだけが持ちます。Velocity の `[servers]` と forced-hosts、各ノードの Paper コンテナ、
  tailscale0 の許可ポートは、ここから生成します（`containers/mc-velocity`、`containers/mc-paper`）。
  Headscale の ACL（`containers/headscale/acl.hujson`）だけは手で書いたファイルなので、ポートを足したらそこも足します。
- ワールドと設定は、サーバーごとに 1 つのディレクトリ（`dataDir`、既定 `/srv/data/minecraft/<名前>`）だけに置きます。
  ほかのサーバーと共有しません。プラグインの設定もこの中に置くか、Nix で生成して読み取り専用で渡します。
- メモリ（2026-12-11 に実測）：home-desktop は 7.76 GiB で、空きは 7.32 GiB（スワップなし）。最初の案
  （ロビー 1 GiB × 2、本番 2.5 GiB × 2 で 7 GiB）は収まらないので、tompedia はロビーをやめて本番に直接入れ、
  oriom のロビーは小さな平らなワールド（768 MiB）にしました。合計 5.8 GiB です。

いまは 1 台です。desktop-1 が止まったら、Velocity は「停止中」と表示して切ります（`containers/mc-velocity`）。
ノードを増やして「常に別ノードへ同期しておき、落ちたら切り替える」構成にするときは、次だけを変えます。

1. レジストリ：`node = "home-desktop";` を `nodes = [ "home-desktop" "<新ノード>" ];`（先頭が主系）に変える。
   団体の定義と認証サービスは変えません（論理名のままなので）。
2. 同期：`dataDir` を主系から待機系へ定期的に同期するジョブを足す。ワールドは一貫した状態で写す必要があるので、
   主系で `save-off` → `save-all flush` → スナップショット（btrfs/zfs、または rsync）→ `save-on` の順にする。
   向きは「主系 → 待機系」だけにする（ACL の「worker → ingress 禁止」と同じ考え方で、待機系からは取りに行かない）。
3. 切り替え：Velocity の `[servers]` は論理名ごとにアドレスを 1 つ持つので、次のどちらかにする。
   - 簡単な方法：Velocity のプラグインが主系の status ping に失敗したら、待機系のアドレスへつなぐ（レジストリから両方を渡す）。
   - または：論理名ごとに固定のサービスアドレス（HOSTING の service-address 案、k3s なら Service）を作り、その先を切り替える。
   待機系のサーバーを「常に起動しておく」か「切り替えるときに起動する」かは、メモリと切り替え時間の兼ね合いで選ぶ。
4. 戻すとき：同期の向きを逆にしてから主系に戻す（両方で同時に書かない）。

認証サービスの DB は VPS にあり、サーバーの場所とは関係ありません。

## テスト

```sh
# アプリだけ（WSL NixOS など）。PostgreSQL は使い捨てを立てる
cd containers/mc-whitelist-auth/app
nix shell nixpkgs#nodejs_24 nixpkgs#postgresql_17 -c sh -c 'npm ci && npm run build && npm test'

# VM テスト（KVM が要る）。パッケージのビルド中に上と同じテストも走る
nix build .#vmTests.mc-whitelist-auth -L
```

- `app/src/test/unit.test.ts`：ホスト名・UUID・コード、4 月の期限、設定の検証、Google の ID トークンと hd の確認。
- `app/src/test/flows.test.ts`：本物の PostgreSQL で、認可 API、コードの使い回しと回数制限、GET で使わないこと、
  CSRF と Origin、招待コード＋パスキーの登録とサインイン（WebAuthn の検証だけスタブ）、Google の流れ（トークン交換と
  検証だけスタブ）、他人の UUID を奪えないこと、1 人あたりの上限、期限切れ、管理画面からの個人・団体の失効、
  サインインさせないアドレス（団体ごと、監査、すぐ失効させるかどうか、外したあと）。
- `tests/mc-whitelist-auth.nix`：本物のモジュールを VM で動かす。ポートの届く範囲、公開スイッチ、コンテナの制限、
  管理画面（招待、サインインさせないアドレス）、再起動。

## 前のアプリからの移行

- 前のアプリ（Better Auth と HonoX、`src-old/`）と、作りかけの Workers 版（`src/`）は消しました。
  前のアプリのテーブル（`user`、`session`、`account`、`verification`、`minecraft_player_link`、`minecraft_access_challenge`、`user_domain_grant`、`audit_log`）は
  2026-12-11 時点で空でした。残してあるので、落ち着いたら（ロールバックしないと決めたら）消せます：

  ```sh
  sudo podman exec -i mc-whitelist-db psql -U whitelist_auth -d defaultdb -v ON_ERROR_STOP=1 <<'SQL'
  DROP TABLE IF EXISTS user_domain_grant, minecraft_access_challenge, minecraft_player_link,
    audit_log, verification, account, session, "user" CASCADE;
  SQL
  ```

  名前は前のアプリの `schema.pg.hcl` のものです。消す前に `\dt` で確かめてください。
  消したあとは前の世代へのロールバックができなくなります。
- Caddy の `/api/v1/*` を 403 にするルールはなくなりました。API はもう公開ポートにありません。
- ロールバック：前の世代に戻すと、前のアプリが前のテーブルで動きます（新しい `mca_` テーブルには触りません）。
