# cluster-net（作りかけ・中止）

2026-12-09 に、Podman の「サービスアドレス方式」（設計案の案1）を確かめる VM テストのために書き始めたモジュール。同じ日に、オーナーの決定で k3s へ段階的に移る方針に変わったため、ここで止めた。どのホストからも、どのテストからも import していない。

## 書いたもの

- 宣言のオプション（`cluster.net.nodes`、`services`、`natives`）。サービスは `id`（10.90.id.0/28）、`placement`（1 ノード）、`listen`、`talksTo`、`expose`、`egress`、`container` を持つ。
- Headscale のポリシーの生成（`cluster.net.generated.headscalePolicy`）。辺ごとの CIDR → CIDR:port、Caddy の辺、autoApprovers（/28 ごとに、置いたノードのタグだけ）。

## Headscale 0.28 のソースを読んでわかったこと（VM では確かめていない）

1. **サービスの /28 どうしの ACL だけでは、経路がピアに配られない。** ピアのサブネット経路をあるノードに見せるかどうかは `CanAccessRoute` で決まる。ここで送信元として見るのは、そのノード自身の tailnet IP だけ（`hscontrol/types/node.go:324`、`policy/policy.go:38` の `ReduceRoutes`）。`src = 10.90.1.0/28` の規則は、ノードの IP を含まないので一致しない。経路が配られないと、WireGuard の AllowedIPs にも入らず、送信元 10.90.x の通信は受け側で落ちる。対策として、「全ノードの tailnet IP → 10.90.0.0/16 の ICMP だけ」を許す補助の規則を生成する形にした（`proto = "icmp"`）。TCP と UDP は、宣言した辺がなければ ACL で落ちる。
2. **承認済みの経路は、ポリシーを変えても取り消されない。** `ApproveRoutesWithPolicy` は「今の承認をすべて残し、足すだけ」（`policy/policy.go:95` のコメント）。サービスを別のノードへ移すと、元のノードの承認が残る。元のノードがまた同じ /28 を広告すると、HA の副として使える状態になる。配置から外れた承認を `headscale nodes approve-routes -r ...` で外す後片付けの仕組みが要る。
3. ポリシーファイルは SIGHUP で読み直す（`hscontrol/app.go:782`）。読み直しのたびに、全ノードの自動承認をやり直す（`state/state.go:234`）。
4. nixpkgs の `services.tailscale.extraSetFlags` が作る `tailscaled-set` は `RemainAfterExit` のない oneshot なので、設定を切り替えても再実行されない。広告する経路を配置に追従させるには、自前のユニットが要る。
