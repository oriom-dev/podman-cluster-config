# k3s-stage1-dualstack（tag:orchestrator とデュアルスタック）

`tests/k3s-stage1-dualstack.nix` は、オーナーの 2026-12-13 の決定（`tests/k3s-stage0.md` の「オーナーの決定」）を、`modules/k3s-node.nix` と本番の Headscale のポリシー（k3s のルールつき、`tests/lib/k3s-policy.nix`）の上で確かめる。どのノードの構成も変えない（`modules/k3s-node.nix` はまだどのノードも読み込まない）。

| VM | 本番での役 | 中身 |
|---|---|---|
| `internet` | インターネットと VPS の Headscale | Headscale（tailnet の IPv4 と IPv6、本番と同じ範囲）、A と AAAA を返す DNS、相手のアドレスを返すサーバー（:7000、`198.51.100.1` と網の外の IPv6 `2001:db8:ffff::1`）。私用アドレス `10.250.0.1` |
| `worker` | home-desktop | `hosts/common`、送信フィルター、`tag:worker` と `tag:orchestrator`、k3s server（`uplink = "eth1"`） |
| `ingress` | kagoya-vps | `hosts/common`、グローバルの IPv6 と既定の経路、`tag:ingress`、k3s agent、ホストの Caddy |
| `worker2` | ほかの `tag:worker` のノード | tailscale だけ。`tag:orchestrator` なし |

## 形

- **ACL**：k3s のルールは `tag:orchestrator` に向ける（`tag:ingress → tag:orchestrator:6443/tcp`、`51820/udp` を両方向）。home-desktop は `tag:worker` と `tag:orchestrator` を持つ（`oriom.node.tags`）。
- **アドレス**：Pod は `10.42.0.0/16` と `fd8a:3c5e:9b10:4200::/56`（ノードごとに /24 と /64）、Service は `10.43.0.0/16` と `fd8a:3c5e:9b10:4300::/112`。IPv6 は ULA。ノードの IP は tailnet の IPv4 と IPv6（`--node-ip 100.64.0.x,fd7a:115c:a1e0::x`。k3s はデュアルスタックのクラスタに両方を求める）。
- **flannel**：`--flannel-conf` で wireguard の `"Mode": "ipv4"`。相手の tailnet の IPv4 の 51820 へ 1 本の `flannel-wg` を張り、その中を IPv4 と IPv6 の両方が通る（`flannel-wg-v6` と 51821 は使わない）。`"MTU": 1360` で `flannel-wg` と Pod の eth0 を 1280（IPv6 の最小）にする。flannel の既定（tailscale0 の 1280 − 80 = 1200）では IPv6 が付かない。外側の WireGuard のパケット（1340）は tailscale0（1280）の上で IPv4 のフラグメントに分かれる。
- **外への IPv6**：`--flannel-ipv6-masq`。VPS の Pod は VPS のグローバルのアドレスで出る。
- **home-desktop（`uplink` を指定したノード）**：カーネルを `ipv6.disable_ipv6=1` で起動し（起動時にある NIC はすべて IPv6 なし）、`net.ipv6.conf.default.disable_ipv6=0` で、あとからできる tailscale0、cni0、veth、flannel-wg にだけ IPv6 を付ける。上流の NIC は sysctl でも 1、ip6tables の mangle で入りも出も DROP。`all` は書かない（書くと、switch のたびに全インターフェースを書き換える）。`networking.enableIPv6` は true にする（false だと NixOS のファイアウォールが ip6tables を作らない）。
- **トンネルの番人**：どのノードも、flannel-wg から来たパケットはクラスタの範囲（Pod）宛てだけを通す（mangle の `oriom-k3s-tunnel`、IPv4 と IPv6）。

## 流し方

```sh
nix build .#vmTests.k3s-stage1-dualstack -L
```

WSL では `tests/net-isolation.md` の「Windows の WSL で流すとき」と同じ（`path:`、閉包の先読み、`build-dir` を /dev/shm、`flock /tmp/vmtest.lock`）。VM 4 台で RAM を約 4.9 GB 使い、16 分ほどかかる（k3s の起動待ちが長い）。`K3S1-` で始まる行が測った値。

## 結果（2026-12-13、k3s v1.36.6+k3s1、Headscale 0.29.8、tailscale 1.106.3、カーネル 6.18.67）

| # | 結果 |
|---|---|
| (1) ACL | ingress → worker（orchestrator）：6443/tcp と 51820/udp が通る（tailnet の IPv6 アドレスへの 6443 も）。9999 は落ちる。ingress → worker2（`tag:worker` だけ）：6443 と 51820 は落ち、既存の 8000 は通る（対照）。worker → ingress は 51820/udp だけ、worker2 → ingress の 51820 は落ちる |
| (2) クラスタ | InternalIP は両ノードとも tailnet の IPv4 と IPv6。podCIDRs は `10.42.x.0/24` と `fd8a:3c5e:9b10:420x::/64`。`flannel-wg` は 1 本（`flannel-wg-v6` なし）、endpoint は相手の tailnet の IPv4:51820、allowed-ips は相手の IPv4 と IPv6 の Pod の範囲だけ。MTU は tailscale0 1280、flannel-wg 1280 |
| (3) Pod と Service | どの Pod も IPv4 と IPv6 を持ち、eth0 の MTU は 1280。Service は `RequireDualStack` で固定の 2 つの ClusterIP。ノードをまたぐ Pod → Pod、Pod → Service（IPv6 の ClusterIP）が両方向とも通り、受け手には送り手の Pod の IPv6 がそのまま見える。2 MB の転送も両方向で通る。worker の IPv4 のフラグメントは 718 → 4026（外側のパケットが tailscale0 の上で分かれている） |
| (4) CoreDNS | 両ノードの Pod で、Service の AAAA（IPv6 の ClusterIP）と A、外の名前の AAAA（forward）が引ける |
| (5) VPS の Pod の外への IPv6 | `2001:db8:ffff::1` に届き、相手には ingress のアドレス（`2001:db8:1::2`）に見える（masquerade） |
| (6) home-desktop の隔離 | 上流の NIC（eth1）は `disable_ipv6=1` でアドレスなし。IPv6 があるのは lo、tailscale0、cni0、veth、flannel-wg だけ。IPv6 の既定の経路はなく、Pod からもホストからも外の IPv6 へは届かない（Network is unreachable）。worker の root が外のアドレスをトンネルへ流しても（経路と allowed-ips を書き換え）、ingress の番人が落とす（DROP 3 件）。**番人を外すと届き、ingress のアドレスで外に出る**（だから番人が要る）。テストの間ずっと、網の上に worker の MAC からの IPv6 のフレームは 0（全体では 218、ingress などのもの） |
| (7) ホストの Caddy → Pod（IPv6） | 同じノード（ingress）の Pod へは cni0 の IPv6（`…:4201::1`）、別のノードへは ingress の flannel-wg の IPv6（`…:4201::`）として届く。既定拒否で別ノードの Pod（b6、d6）は 502、同じノードの Pod（a6、c6）は 200 のまま（段 0 の発見と同じ、オーナーの決定 1 で受け入れ）。`ipBlock` で flannel-wg の IPv4 /32 と IPv6 /128 を許すと api-b は IPv4 と IPv6 で 200、other-d は 502 のまま |
| (8) 送信フィルター | worker の Pod から公開の IPv4 へは届き、`10.250.0.1` へは落ちる（IPv4 のフィルターはデュアルスタックでもそのまま） |
| メモリ | server：used 730 MiB（k3s-server 504、containerd 181、shim 78 MiB）。agent：used 424 MiB（k3s-agent 206、containerd 179、shim 79 MiB）。段 0 とほぼ同じ |

## このテストが示していないこと

- 本物の回線の上のフラグメント：tailscale0 の上で分かれた IPv4 のフラグメントは、tailscale の WireGuard の中を通るので、家の回線（PPPoE や IPv4 over IPv6）の MTU には関係しない。tailscale の外側のパケットの大きさは今と同じ（tailscale0 は 1280 のまま）。それでも、本番で大きい転送の速さを一度測る。
- Hyper-V のポート ACL（`::/0` の拒否）は VM テストにはない。テストは OS の側だけで IPv6 が上流に出ないことを示す。ACL は今のまま残す。
