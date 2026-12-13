# k3s-stage0（k3s の本番の前に確かめること）

`tests/k3s-stage0.nix` は、移行の計画（§6）の「本番の前に VM テストで確かめること」を、本番の Headscale のポリシーの上で確かめる。どのノードの構成も変えない。

| VM | 本番での役 | 中身 |
|---|---|---|
| `internet` | インターネットと VPS の Headscale | Headscale（`containers/headscale/acl.hujson`）、1.1.1.1 と 9.9.9.9 の DNS、Web サーバー。worker にとっての私用アドレス `10.250.0.1` も持つ |
| `worker` | home-desktop | `hosts/common`、IPv6 なし、`nodes/_base/egress.nix` の送信フィルター（あれば）、`tag:worker` と `tag:orchestrator`、k3s の server |
| `ingress` | kagoya-vps | `hosts/common`、IPv6 あり、`tag:ingress`、k3s の agent、ホストの Caddy |

テスト網のアドレスは TEST-NET-2（198.51.100.0/24）。テストの既定の 192.168.1.0/24 は、送信フィルターが落とす範囲なので使えない。

## オーナーの決定（2026-12-13、この結果を見て）

1. **VPS のホストのプロセスから同じノードの Pod へのすり抜け**（下の (7)）は、今は受け入れる（対策しない）。いずれ Caddy、メール、headscale も k3s に入れる。
2. **headscale の k3s のルール**は、home-desktop で k3s server を動かす直前に本番に入れる。それまでは入れない。
3. **k3s サーバー用に `tag:orchestrator` を分ける。** 6443 と 51820 は `tag:orchestrator` にだけ向け、ほかの `tag:worker` のノードには向けない。home-desktop は `tag:worker` と `tag:orchestrator` の両方を持つ。
4. **k3s の中はデュアルスタックにする。** home-desktop の red ゾーンの隔離（Hyper-V の ACL で `::/0` を拒否、OS で IPv6 無効）は緩めない。形と確かめた結果は `tests/k3s-stage1-dualstack.md`（Pod と Service の IPv6 は ULA、tailnet の上の 1 本の flannel で運び、外への IPv6 は VPS の Pod だけ）。

このため、下の (5) の「クラスタは IPv4 だけ」は、次の段（`vmTests.k3s-stage1-dualstack`、`modules/k3s-node.nix`）で置き換わる。

## ACL

`tests/lib/k3s-policy.nix` が作るポリシーを使う。`acl.hujson` に k3s のルール（`tag:orchestrator:6443`）がまだなければ、`tests/lib/k3s-acl-rules.hujson`（案）を末尾に足し、`tag:orchestrator` を tagOwners に足す。本番に入れたら `acl.hujson` をそのまま使う（そのときは `k3s-acl-rules.hujson` と足す処理を消す）。worker は `tag:worker,tag:orchestrator` で参加する。

## 流し方

```sh
nix build .#vmTests.k3s-stage0 -L
```

WSL では net-isolation.md の「Windows の WSL で流すとき」と同じ（`path:`、閉包の先読み、`build-dir` を /dev/shm、`flock /tmp/vmtest.lock`）。VM 3 台で RAM を約 4.4 GB 使い、7 分ほどかかる。`K3S0-` で始まる行が測った値。

送信フィルターのモジュール（`nodes/_base/egress.nix`）がない木では、(9) のフィルターの確認を飛ばして `K3S0-EGRESS ... not in this tree` と出す。

## 結果（2026-12-13、k3s v1.36.6+k3s1、Headscale 0.29.8、tailscale 1.106.3、カーネル 6.18.67、CoreDNS 1.15.0、送信フィルターあり）

| # | 結果 |
|---|---|
| (1) ACL | ingress → worker：6443/tcp と 51820/udp が通り、既存の 8000 と 9925 も通る。22、9999、10250、51820/tcp、9998/udp は落ちる。worker → ingress：51820/udp だけが通り、6443、10250、22、8000、9925、9999、51820/tcp、9998/udp は落ちる。どれも、宛先のノード自身からは開いていることを対照にした |
| (2) クラスタ | tailnet の上で組めた（InternalIP は 100.64.0.1 と 100.64.0.2）。flannel は wireguard（`flannel-wg`、51820、keepalive 25 秒）。相手の endpoint は相手の tailnet の IP、allowed-ips は相手の Pod の範囲だけ。MTU は tailscale0 1280、flannel-wg と Pod の eth0 は 1200。ACL に 10250 がなくても、server から ingress の Pod への `exec` と `logs` が通る |
| (3) なりすまし | worker の root が、ingress の Pod の範囲のアドレス（10.42.x.250）を名乗って ingress の Pod に送ると届かない（WireGuard の allowed-ips）。対照：自分の範囲のアドレス（cni0）からは届き、受け手にそのアドレスが見える。worker の NAT は root が外せるので、テストでも外して試した。2 MB の転送は両方向とも通る |
| (4) CoreDNS | `forward . 1.1.1.1 9.9.9.9` で、両ノードの Pod からクラスタの名前と外の名前（`upstream.test`）が引ける。ループはない |
| (5) IPv6 | ingress（グローバルの IPv6 あり）の flannel-wg、cni0、Pod の eth0 は MTU 1200 で IPv6 が付かない（アドレスなし）。ip6tables にも規則が入っている。worker は IPv6 が無効（`disable_ipv6=1`）。クラスタは IPv4 だけ |
| (6) ホストのポート | worker のホストと worker の Pod から、ingress の flannel-wg と cni0 の IP の 9999、22、10250 に届かない（12 件とも落ちる） |
| (7) ホストの Caddy | 既定拒否のあと、別ノード（worker）の Pod へは落ちる（502）。Caddy は ingress の flannel-wg の IP（10.42.x.0）として見えるので、`ipBlock` のその /32 で許可すると通る。**同じノード（ingress）の Pod へは、ポリシーに関係なく通る**（kube-router は Pod と同じノードから来たものを受け入れる）。ingress の Pod から api-b へは、その許可があっても通らない |
| (8) 認可 | ingress の kubelet の資格では、ingress の Pod が使わない Secret は読めず、ほかのノードは読めず、ラベルも付けられず、消せない（Node authorizer と NodeRestriction）。`--secrets-encryption` は有効で（AES-CBC）、Secret の値は state.db に平文で残らない |
| (9) 送信フィルター | worker の Pod から公開のアドレスへは届き、私用のアドレス（10.250.0.1）へは落ちる（対照：ingress の Pod からは届く）。落ちたのはそれだけで、100.64/10、10.42/10.43、6443、51820 は 1 つも落ちていない |
| (10) メモリ | 2 回の実行で。server（worker、VM 2 GiB）：VM の used は k3s の前より約 455〜480 MiB 増えた（260→716、266→745 MiB）。RSS は k3s-server 494〜519、containerd 174、shim 77〜78 MiB（Pod 4 つ）。agent（ingress、VM 1.5 GiB）：used は約 157〜165 MiB 増えた（271→436、278→435 MiB）。RSS は k3s-agent 198〜199、containerd 174〜175、shim 78〜79 MiB（Pod 4 つ）。k3s.service の cgroup は 1337〜1359 MiB と 1024〜1027 MiB だが、大半はイメージの読み込みのページキャッシュ |
