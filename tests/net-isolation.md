# net-isolation（k3s のネットワーク分離の VM テスト）

`tests/net-isolation.nix` は、Headscale と 2 つのノードで、本番に近い形の k3s を作る。

| VM | 本番での役 | 中身 |
|---|---|---|
| `headscale` | VPS の Headscale | Headscale（自己署名の TLS、nginx 経由）。入口を外から叩くクライアントも兼ねる |
| `worker` | home-desktop | tailnet の `100.64.0.2`（`tag:worker`）。k3s の server。ダミーのスケジューラ（`dummy-scheduler.service`） |
| `ingress` | kagoya-vps | tailnet の `100.64.0.1`（`tag:ingress`）。k3s の agent。Caddy の Pod（hostPort 80） |

k3s の下の網は tailscale0 だけ（`--flannel-iface tailscale0`、flannel は vxlan）。インターネットにはつながらない。イメージは Nix で作ったものを読み込む（`test.local/net:local` は pause も兼ねる、`test.local/caddy:local`、CoreDNS は nixpkgs の `coredns` を k3s が求める名前 `rancher/mirrored-coredns-coredns:1.14.1` で作ったもの）。k3s の airgap のイメージ一式は使わない（遅いホストで読み込みに 20 分以上かかったため）。k3s を上げると、CoreDNS の名前を合わせ直す必要がある。

## 普通に流す

```sh
nix build .#checks.x86_64-linux.net-isolation -L
```

KVM が要る。数分〜十数分かかる。`NETK3S-` で始まる行が測った値。

Windows の WSL では、worktree の `.git` が Windows のパスを指していて flake の git 取得が失敗するので、`path:` を使う。

```sh
nix build -L --no-link 'path:.#checks.x86_64-linux.net-isolation'
```

WSL のディスクが HDD にあると、VM が 9p で読む /nix/store と、VM のディスクへの書き込みが遅く、k3s の server が起動しきれずに落ち続ける（2026-12-09 に F: の HDD で起きた）。次の 2 つで、1 回 15 分ほどで通るようになった。

```sh
# 1. テストの閉包を先に読んでページキャッシュに載せる（同じ wsl の呼び出しの中で、続けてテストを流す）
d=$(nix build --no-link --print-out-paths 'path:.#checks.x86_64-linux.net-isolation.driver')
nix-store -qR "$d" | xargs -I{} find {} -type f -print0 | xargs -0 cat > /dev/null
# 2. VM のディスク（qcow2）を RAM の上に置く
mkdir -p /dev/shm/nixbuild
TMPDIR=/dev/shm/nixbuild nix build -L --no-link 'path:.#checks.x86_64-linux.net-isolation'
```

## 対話的に使う（別のスケジューラを試すとき）

```sh
nix build 'path:.#checks.x86_64-linux.net-isolation.driverInteractive'
./result/bin/nixos-test-driver      # Python の REPL が開く
```

REPL では、テストスクリプトの関数がそのまま使える。テストを全部流さずに、クラスタを作るところまでで止めたいときは、`testScript` の (1) の部分を貼るか、次のように打つ。

```python
start_all()
headscale.wait_for_unit("headscale"); headscale.wait_for_open_port(443)
def enroll(m, tag):
    key = headscale.succeed(f"headscale preauthkeys create --tags {tag} --expiration 10m -o json | jq -r .key").strip()
    m.wait_for_unit("tailscaled")
    m.succeed(f"tailscale up --login-server=https://headscale --auth-key={key} --hostname={m.name} --accept-dns=false --netfilter-mode=off --timeout=60s")
enroll(ingress, "tag:ingress")   # 先に ingress（100.64.0.1）
enroll(worker, "tag:worker")     # 次に worker（100.64.0.2）
worker.succeed("systemctl start k3s"); worker.wait_until_succeeds("kubectl get node worker", timeout=900)
ingress.succeed("systemctl start k3s"); worker.wait_until_succeeds("kubectl get node ingress", timeout=900)
```

- `kubectl` は worker で使う（`worker.succeed("kubectl get po -A")`）。管理者の kubeconfig は worker の `/etc/rancher/k3s/k3s.yaml`。
- VM のシェルに入るには `worker.shell_interact()`（Ctrl-D で戻る）。
- テストで使うマニフェストは、`nix eval` で場所がわかる（`tests/lib/net-k3s-workload.nix` の `workloads`、`policies`、`placed`）。REPL からは、テストスクリプトに埋めたパスをそのまま `kubectl apply -f` すればよい。
- 全部のテストを流すなら `test_script()`。

### 別のスケジューラを差し替える

今のダミーは worker の systemd ユニット `dummy-scheduler.service`（テストが起動する。既定では止まっている）。やっていることは、`spec.schedulerName=dummy-scheduler` で、まだノードが決まっていない Pod を探し、Binding API（`POST /api/v1/namespaces/<ns>/pods/<pod>/binding`）で `TARGET`（既定は `ingress`）に置くことだけ。

- 中身を変えるには、`tests/net-isolation.nix` の `systemd.services.dummy-scheduler` の `script` を書き換える。対話的に試すだけなら、REPL から `worker.succeed("systemctl stop dummy-scheduler")` で止めて、自分のスケジューラを worker で動かせばよい（`KUBECONFIG=/etc/rancher/k3s/k3s.yaml`）。
- Pod 側は `spec.schedulerName` を自分のスケジューラの名前にする（`placed.yaml` が例）。既定のスケジューラは、その Pod に触らない（テストの (6) で確かめている）。
- scheduler framework のプラグインとして作るなら、kube-scheduler を別の名前（`profiles[].schedulerName`）で Deployment として動かす形になる。そのイメージも airgap で読み込む必要がある（`services.k3s.images` に足す）。

## 確かめていること

テストの冒頭のコメントを見ること。(1) tailnet の上の k3s と MTU、(2) 既定拒否の NetworkPolicy と、宣言した辺だけの許可、(3) Caddy からの辺が公開になること、(4) server が止まっても入口が動き続けること、(5) ingress の k3s agent のメモリ、(6) 別のスケジューラ。

## 結果（2026-12-09、nixpkgs 26.05.20260409、k3s 1.35.2+k3s1、Headscale 0.28.0、tailscale 1.96.5）

| # | 結果 |
|---|---|
| (1) | k3s は tailnet の上で組めた（InternalIP は 100.64.0.1 と 100.64.0.2）。flannel は vxlan、公開 IP は tailnet の IP。tailscale0 の MTU は 1280、flannel.1 と Pod の eth0 は 1230。2 MB の転送が通る。ACL には worker から ingress への TCP を一つも入れていないが、server から agent の Pod への `kubectl exec` が通る（agent が開いたトンネルを使うため。egress-selector-mode が既定の agent）。ACL にないポート（9999、22）は worker から ingress へ届かない |
| (2) | 既定拒否（ingress と egress）と、辺ごとの 2 つの NetworkPolicy だけで、宣言した辺だけが通る。同じノード、別のノード、どちらの向き（ingress→worker、worker→ingress）でも同じ。Service の名前でつながり、受け側には送り手の Pod の IP がそのまま見える。宣言していない組み合わせは `Connection refused`（kube-router が REJECT する）。名前はどの Pod からも引ける（隠すのは到達だけ） |
| (3) | Caddy は ingress の Pod（hostPort 80）。辺のある web-a と api-b は 200、Caddyfile にあっても辺のない db-c と other-d は 502 |
| (4) | server（k3s のプロセス）を止めても、入口の 3 つとも 200。worker の VM ごと止めると、Service の名前で上流を書いた入口は 502、固定の ClusterIP で書いた入口は 200。CoreDNS が worker にしかないため。ingress のコンテナは 5 つとも動き続け、NetworkPolicy も効いたまま |
| (5) | ingress の k3s agent: RSS で k3s-agent 191 MiB、containerd 159 MiB、shim 70 MiB（Pod 5 つ）。VM の used は k3s を入れる前より約 205 MiB 増えた（245→449 MiB）。cgroup の k3s.service は 1019 MiB だが、大半はイメージの読み込みのページキャッシュ |
| (6) | `schedulerName: dummy-scheduler` の Pod は、既定のスケジューラが置かず Pending のまま。ダミーを動かすと、Binding API で決めたとおり 2 つとも ingress に置かれた（Binding を直接作るので Scheduled のイベントは出ない） |
