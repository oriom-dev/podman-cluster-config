# net-isolation（k3s のネットワーク分離の VM テスト）

`tests/net-isolation.nix` は、Headscale と 2 つのノードで、本番に近い形の k3s を作る。

| VM | 本番での役 | 中身 |
|---|---|---|
| `headscale` | VPS の Headscale | Headscale（自己署名の TLS、nginx 経由）。入口を外から叩くクライアントも兼ねる |
| `worker` | home-desktop | tailnet の `100.64.0.2`（`tag:worker`）。k3s の server。ダミーのスケジューラ（`dummy-scheduler.service`） |
| `ingress` | kagoya-vps | tailnet の `100.64.0.1`（`tag:ingress`）。k3s の agent。Caddy の Pod（hostPort 80） |

k3s の下の網は tailscale0 だけ（`--flannel-iface tailscale0`、flannel は vxlan）。インターネットにはつながらない。イメージは Nix で作ったものを読み込む（`test.local/net:local` は pause も兼ねる、`test.local/caddy:local`、`test.local/coredns:local`）。k3s の airgap のイメージ一式は使わない（遅いホストで読み込みに 20 分以上かかったため）。

テストの鍵とトークン（k3s のトークン、Headscale の TLS、preauthkey）は、すべてテストの中で作る使い捨て。

## 流し方

```sh
nix build .#vmTests.net-isolation -L
```

KVM が要る。VM 3 台で RAM を 4.5 GB ほど使い、15 分以上かかる。`NETK3S-` で始まる行が測った値。

### flake check に入れない理由

このテストは `checks` ではなく `legacyPackages.x86_64-linux.vmTests` に置いた。

- デプロイのたびに `lib/vps/client.sh` が `nix flake check --no-build` を流す。`checks` に入れると、本番に関係のないこのテストの評価（NixOS 3 台分）が毎回のデプロイに乗り、テスト側の評価エラーで本番のデプロイが止まる。
- `--no-build` なしの `nix flake check` は VM を起動する。KVM と 4.5 GB の RAM と 15 分以上を要するテストを、ふつうの検査で流したくない。
- `nix flake check` は `legacyPackages` を評価しない。名前を指定すれば `nix build` で流せる。

既存の `m3-*` と `omni-tcp-probe` は `checks` に残したまま（この変更の範囲外）。同じ理由で移すかどうかは別に決める。

### Windows の WSL で流すとき

worktree の `.git` が Windows のパスを指していて flake の git 取得が失敗するので、`path:` を使う。

```sh
nix build -L --no-link 'path:.#vmTests.net-isolation'
```

WSL のディスクが HDD にあると、VM が 9p で読む /nix/store と、VM のディスクへの書き込みが遅く、k3s の server が起動しきれずに落ち続ける（2026-12-09 に F: の HDD で起きた）。次の 2 つで、1 回 15 分ほどで通るようになった。

同じ PC で別の VM テストと重ならないように、VM を起動する `nix build` は `flock /tmp/vmtest.lock` で包む（ロックが取られていれば、空くまで待つ）。

```sh
# 1. テストの閉包を先に読んでページキャッシュに載せる（同じ wsl の呼び出しの中で、続けてテストを流す）
d=$(nix build --no-link --print-out-paths 'path:.#vmTests.net-isolation.driver')
nix-store -qR "$d" | xargs -I{} find {} -type f -print0 | xargs -0 cat > /dev/null
# 2. ビルドの作業場所（VM のディスクの qcow2 もここ）を RAM の上に置く。
#    Nix 2.35 では TMPDIR は効かず、/nix/var/nix/builds（HDD）に置かれるので build-dir で指定する。
mkdir -p /dev/shm/nixbuild
flock /tmp/vmtest.lock nix build --option build-dir /dev/shm/nixbuild -L --no-link 'path:.#vmTests.net-isolation'
```

## 対話的に使う（別のスケジューラを試すとき）

```sh
nix build 'path:.#vmTests.net-isolation.driverInteractive'
./result/bin/nixos-test-driver      # Python の REPL が開く
```

REPL では、テストスクリプトの関数がそのまま使える。テストを全部流さずに、クラスタを作るところまでで止めたいときは、`testScript` の (1) の部分を貼るか、次のように打つ。

```python
start_all()
headscale.wait_for_unit("headscale"); headscale.wait_for_open_port(443)
def enroll(m, tag):
    key = headscale.wait_until_succeeds(f"headscale preauthkeys create --reusable --tags {tag} --expiration 10m -o json | jq -er .key", timeout=300).strip()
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
- テストのダミーは管理者の kubeconfig で動く。本番では、`pods` の list/watch と `pods/binding` の create だけを許した ServiceAccount で動かすこと。
- scheduler framework のプラグインとして作るなら、kube-scheduler を別の名前（`profiles[].schedulerName`）で Deployment として動かす形になる。そのイメージも airgap で読み込む必要がある（`services.k3s.images` に足す）。

## 設計で決めたこと

### ホストのファイアウォール（cni0 と flannel.1）

`trustedInterfaces = [ "cni0" "flannel.1" ]` はやめた。これだと、worker（の root か Pod）から、VXLAN の中を通して ingress のホストのどのポートにも届く。tailnet の ACL が見るのは外側の 8472/udp だけなので、ACL では止まらない。

代わりに、両方のインターフェースから来る新しい接続（`--ctstate NEW`）を、INPUT の先頭で捨てる（`networking.firewall.extraCommands`）。例外は server の cni0 → 6443/tcp だけ。

- Pod どうし、Service（DNAT 先が Pod）、hostPort（CNI の portmap が PREROUTING で DNAT する）は FORWARD を通るので、INPUT の規則には当たらない。
- cni0 から INPUT に来るのは、同じノードの Pod からホスト自身への接続。必要なのは、server で Pod が API（`kubernetes` Service の DNAT 先が server 自身の 6443）に行くものだけ。agent の Pod から API への接続は、flannel の masquerade で tailscale0 から出ていく。
- flannel.1 から INPUT に来るのは、別のノードの Pod とホストからの接続。必要なものはない。
- ホストが開いた接続の戻り（kubelet のプローブ）は NEW ではないので通る。
- 全体に開けたポート（sshd の `openFirewall`、80/443 など）も、この規則より後ろなので、Pod や VXLAN からは届かない。本番のホストに k3s を入れるときは、同じ規則が要る。

規則は IPv4 と IPv6 の両方に入れる（NixOS のファイアウォールの `ip46tables`）。ホストの IPv6 は有効で、本番の VPS にはグローバルの IPv6 もある。ICMPv6 の近隣探索は conntrack が追わない（NEW にならない）ので、この規則には当たらない。

テストでは、ingress の tailnet の IP、flannel.1 の IP、cni0 の IP のそれぞれで、9999（テスト用の listener）、22（sshd）、10250（kubelet）に、worker のホストと worker の Pod（ポリシーのない `probe` 名前空間）から届かないことを確かめる。どれも、ingress 自身からは開いていることを対照として先に確かめる。

IPv6 も確かめる（`(1) ... and none over IPv6 either`）。

- cni0、flannel.1、Pod の eth0 の MTU は 1230（tailscale0 の 1280 から VXLAN の分を引いたもの）で、IPv6 の最小の MTU（1280）より小さい。このためカーネルは、これらのインターフェースに IPv6 をそもそも付けない（`/proc/sys/net/ipv6/conf/<if>` がなく、リンクローカルのアドレスもない）。そこに届いた IPv6 は、ファイアウォールの前に捨てられる。VXLAN の中や Pod から ingress のホストへ IPv6 で届く道は、今はない。テストは、両ノードの cni0 と flannel.1、worker と ingress の Pod の eth0 で、IPv6 が付いていないこと、アドレスがないこと、MTU が 1280 より小さいこと、ip6tables に同じ規則が入っていることを確かめる。MTU を上げたり、IPv6 のクラスタ CIDR を足したりして IPv6 が付くと、テストは失敗して、その道（worker のホストから VXLAN 越しに ingress の flannel.1、ingress の Pod から同じリンクの cni0）を試すように直すことを求める。ip6tables の規則は、そのときの備え。
- そのほかの ingress の IPv6 のアドレス（eth1 のテスト網の `2001:db8:1::2` とリンクローカル、tailscale0 の `fd7a:115c:a1e0::1` とリンクローカル。eth0 はテストの駆動用の QEMU の網で、本番にないので除く）について、9999、22、10250 が ingress 自身から開いていることを対照にし（IPv6 で listen していないポートは飛ばして記録する）、worker のホストからは届かないこと（tailnet は ACL、テスト網はファイアウォールで落ちる）、worker の Pod からは接続できないことを確かめる。eth1 はテスト網（本番ではインターネット）なので、そこの 22 は開いていてよく、試すのは 9999 と 10250。

**このテストが示していないこと。** IPv6 については、このテストは「今の VM の条件で、Pod の側のインターフェースに IPv6 が付いていない」ことを確かめているだけで、IPv6 の Pod の経路をファイアウォールが止めることは実証していない。MTU 1230 で IPv6 が付かないのは、この VM の条件（tailscale0 の MTU 1280 の上の VXLAN）によるもので、本番の VPS で同じになる保証はない（MTU、CNI の設定、デュアルスタックの CIDR などで変わる）。本番に移すときは、次のどちらかをすること。

- 本番のノードで、cni0、flannel.1、Pod の eth0 の IPv6 の状態（`/proc/sys/net/ipv6/conf/<if>` があるか、アドレスがあるか）を確かめる。付いているなら、IPv6 を明示的に無効にする（例：`net.ipv6.conf.<if>.disable_ipv6=1` を、インターフェースができたあとに設定する）。
- または、IPv6 が付いている条件で、このテストの IPv6 の部分を広げ、worker のホストから VXLAN 越しに ingress の flannel.1 へ、ingress の Pod から同じリンクの cni0 へ、IPv6 で届かないこと（ip6tables の規則で落ちること）を確かめる。

### VXLAN を通すと、信頼の境界が変わる

本番の ACL に worker → ingress の 8472/udp を足すと、tailnet の ACL は Pod の通信を区別できなくなる。外側は常にノードの IP どうしの 8472/udp で、中身（送信元の Pod の IP、宛先、ポート）は ACL から見えない。

- worker の root は、VXLAN の内側の送信元 IP を自由に作れる。kube-router の NetworkPolicy は Pod の IP で判断するので、worker の root は、許可された Pod のふりをして ingress の Pod に届く。上のファイアウォールで守れるのは ingress のホスト自身だけ。
- k3s の server（worker）は、どのノードにどの Pod を置くか、どのポリシーを配るかを決める。server を握れば、ingress の上で任意のコンテナを動かせる。
- つまり、k3s に移ったあとは、worker（home-desktop）がクラスタ全体の信頼の根になる。今の「ingress から worker へは決めたポートだけ、worker から ingress へは何も通さない」という ACL の向きの非対称は、k3s の Pod の通信については成り立たない。ACL で守れるのは、VXLAN の外のホストのポート（このテストの (1) の ACL の確認）だけになる。

### CoreDNS

k3s 同梱の CoreDNS は `--disable coredns` で止めて、自分のマニフェスト（`tests/lib/net-k3s-workload.nix` の `coredns`、server の `services.k3s.manifests.test-coredns`）で動かす。

- イメージは nixpkgs の `coredns` から作り、名前は `test.local/coredns:local`。中身の版は nixpkgs で決まり、k3s の版を上げても名前を合わせ直す必要はない。版はテストの `NETK3S-COREDNS` の行に出る。
- 2 つのレプリカを、必須の anti-affinity でノードに 1 つずつ置く。`kube-dns` の Service（`10.43.0.10`、k3s の既定の `--cluster-dns`）は `internalTrafficPolicy: Local` なので、Pod は自分のノードのレプリカに聞く。worker（と API server）が消えても、ingress のレプリカが最後に同期した内容で答える（(4b) で確かめる）。
- `forward` は書いていない（このテストはインターネットにつながらない）。本番では足す。
- マニフェストの名前を `coredns` にしないこと。k3s は無効にした部品と同じ名前のマニフェストを消す。

## 確かめていること

テストの冒頭のコメントを見ること。(1) tailnet の上の k3s、MTU、CoreDNS の置き場所、ホストのポートに届かないこと、(2) 既定拒否の NetworkPolicy と、宣言した辺だけの許可、(3) Caddy からの辺が公開になること、(4) server が止まっても入口が動き続けること、(5) ingress の k3s agent のメモリ、(6) 別のスケジューラ。

- 拒否の確認は、名前が引けること（`getent`）を先に確かめ、失敗の理由が `Connection refused`（kube-router の REJECT）であることまで見る。DNS や Pod の不在で失敗しても通らない。
- 受け側だけで拒否できることも確かめる。other-d に一時的に「どこへでも出てよい」egress ポリシーを足し、それが効いていること（ポリシーのない `probe` の Pod に届く）を確かめてから、api-b と db-c に届かないことを見る。
- (4a) は server のプロセスを止めて 45 秒だけ見る。ノードが NotReady になったあとの退避（既定で 40 秒で NotReady、300 秒で Pod の退避）は見ていない。server を止めている間は、退避を決める controller も止まっているので、退避が起きるのは server が戻ったとき。

## 結果（2026-12-09、nixpkgs 26.05.20260409、k3s 1.35.2+k3s1、Headscale 0.28.0、tailscale 1.96.5）

CoreDNS は nixpkgs の 1.14.2。テストスクリプトは 388 秒（HDD の WSL、閉包の先読みと build-dir を /dev/shm に置く形で）。

| # | 結果 |
|---|---|
| (1) | k3s は tailnet の上で組めた（InternalIP は 100.64.0.1 と 100.64.0.2）。flannel は vxlan、公開 IP は tailnet の IP。tailscale0 の MTU は 1280、flannel.1 と Pod の eth0 は 1230。CoreDNS は worker と ingress に 1 つずつ。ACL には worker から ingress への TCP を一つも入れていないが、server から agent の Pod への `kubectl exec` が通る（agent が開いたトンネルを使うため。egress-selector-mode が既定の agent）。ingress の tailnet の IP（100.64.0.1）、flannel.1 の IP（10.42.1.0）、cni0 の IP（10.42.1.1）の 9999、22、10250 の 9 つは、ingress 自身からはすべて開いていて、worker のホストからも worker の Pod からも、すべて応答なし（connect のタイムアウト）。sshd はテスト網（eth1）からは答える。IPv6: cni0、flannel.1、Pod の eth0 は両ノードとも MTU 1230 で IPv6 が付いていない（アドレスなし）。ip6tables にも同じ規則が入っている。ingress のほかの IPv6 のアドレス（eth1 の 2001:db8:1::2 とリンクローカル、tailscale0 の fd7a:115c:a1e0::1 とリンクローカル）の 9999、22、10250（eth1 は 9999 と 10250）は、ingress 自身からはすべて開いていて（kubelet も IPv6 で listen している）、worker のホストからも worker の Pod からも届かない |
| (2) | ポリシーの前は、全部の経路と Caddy の 5 つの名前が通る。既定拒否（ingress と egress）と、辺ごとの 2 つの NetworkPolicy だけで、宣言した辺だけが通る。同じノード、別のノード、どちらの向き（ingress→worker、worker→ingress）でも同じ。Service の名前でつながり、受け側には送り手の Pod の IP がそのまま見える。宣言していない組み合わせは、名前は引けて、接続は `Connection refused`（kube-router の REJECT）。other-d の egress を全部開けても、api-b と db-c は受け側のポリシーで拒否する。2 MB の転送が通る |
| (3) | Caddy は ingress の Pod（hostPort 80）。辺のある web-a と api-b は 200、Caddyfile にあっても辺のない db-c と other-d は 502（ポリシーの前は 200） |
| (4) | server（k3s のプロセス）を止めても、入口の 3 つとも 200。worker の VM ごと止めると、web-a の入口は名前（a.test）でも固定の ClusterIP（a-ip.test）でも 200（ingress の CoreDNS が答える）、上流が worker にある b.test は 502。ingress のコンテナは 7 つとも動き続け、web-a から db-c は `Connection refused` のまま（NetworkPolicy も効いたまま） |
| (5) | ingress の k3s agent: RSS で k3s-agent 193 MiB、containerd 164 MiB、shim 99 MiB（Pod 7 つ。CoreDNS と probe が増えた）。VM の used は k3s を入れる前より約 210 MiB 増えた（245→456 MiB）。cgroup の k3s.service は 1124 MiB だが、大半はイメージの読み込みのページキャッシュ |
| (6) | `schedulerName: dummy-scheduler` の Pod は、既定のスケジューラが置かず Pending のまま。ダミーを動かすと、Binding API で決めたとおり 2 つとも ingress に置かれた（Binding を直接作るので Scheduled のイベントは出ない） |

## 中止した Podman の「サービスアドレス方式」

k3s へ移る決定の前に、Podman のままでサービスごとに /28 を割り当て、tailnet のサブネット経路と Headscale の ACL で分離する案（設計案の案1）を書き始めていた。オプションと Headscale のポリシーの生成までを書いたところで止めた。コードはこのブランチのコミット `c60ddae`（`modules/cluster-net`）に残してあり、main には入れない。

Headscale 0.28 のソースを読んでわかったこと（VM では確かめていない）。

1. **サービスの /28 どうしの ACL だけでは、経路がピアに配られない。** ピアのサブネット経路をあるノードに見せるかどうかは `CanAccessRoute` で決まる。ここで送信元として見るのは、そのノード自身の tailnet IP だけ（`hscontrol/types/node.go:324`、`policy/policy.go:38` の `ReduceRoutes`）。`src = 10.90.1.0/28` の規則は、ノードの IP を含まないので一致しない。経路が配られないと、WireGuard の AllowedIPs にも入らず、送信元 10.90.x の通信は受け側で落ちる。回避するには、「全ノードの tailnet IP → 10.90.0.0/16 の ICMP だけ」のような補助の規則が要る。
2. **承認済みの経路は、ポリシーを変えても取り消されない。** `ApproveRoutesWithPolicy` は「今の承認をすべて残し、足すだけ」（`policy/policy.go:95` のコメント）。サービスを別のノードへ移すと、元のノードの承認が残る。元のノードがまた同じ経路を広告すると、HA の副として使える状態になる。配置から外れた承認を `headscale nodes approve-routes -r ...` で外す後片付けが要る。
3. ポリシーファイルは SIGHUP で読み直す（`hscontrol/app.go:782`）。読み直しのたびに、全ノードの自動承認をやり直す（`state/state.go:234`）。
4. nixpkgs の `services.tailscale.extraSetFlags` が作る `tailscaled-set` は `RemainAfterExit` のない oneshot なので、設定を切り替えても再実行されない。広告する経路を配置に追従させるには、自前のユニットが要る。

1 と 2 は、Headscale のサブネット経路を使う設計なら k3s でも同じく効く（今の k3s の構成は経路を広告しないので関係しない）。
