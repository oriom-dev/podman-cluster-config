# annealing-scheduler（試作）

k3s 用の 2 つめのスケジューラです。数十秒ごとに、まだ配置されていない Pod をまとめて集め、Pod の配置を QUBO にして解き、Binding を作ります。
解くところは差し替えられます。今は dwave-neal（ローカルの SA）を使い、のちに研究室の CIM/SA（CLI にファイルを渡す形）に替えます。

- 2026-12-09 時点では試作です。**どこにもデプロイしていません**。k3s の VM テストのクラスタ（ブランチ `net-isolation-vmtest`）ができたら、そこで試します（最後の節）。
- 言語は Go です（標準ライブラリだけで、外部モジュールはありません）。neal は Python の小さな補助スクリプト（`python/neal_solve.py`）を別プロセスで呼びます。

```
scheduler/
  cmd/annealing-scheduler/  k3s とつなぐ本体（ループ、フラグ）
  cmd/qubo-bench/           ランダムな配置問題を解き、総当たりの最適解と比べ、記録を書く
  internal/qubo/            QUBO、イジングへの変換、rudy/G-set 形式の読み書き
  internal/placement/       配置問題 → QUBO、解の読み取り、修復、局所探索、総当たり
  internal/solver/          ソルバーの共通インターフェースと実装（neal、研究室 CLI、Go の SA、全探索）
  internal/record/          1 バッチ 1 ファイルの JSON 記録
  internal/kube/            API の型（必要な分だけ）、REST クライアント、バッチのループ
  python/neal_solve.py      neal の補助スクリプト（JSON で受け取り、JSON で返す）
  deploy/                   RBAC と Pod の例（まだ適用していない）
  testdata/                 記録 JSON の見本（neal、15 Pod）
```

## 1. k3s への組み込み方

### 比べたもの

| | (A) schedulerName で動く別スケジューラ | (B) scheduler framework のプラグイン |
|---|---|---|
| 形 | Deployment 1 つ。Pod を一覧で集め、`pods/binding` を作る | kube-scheduler を自分でビルドし、プラグイン（PreFilter/Score/Permit/Reserve など）を足す |
| k3s との関係 | k3s の組み込みスケジューラはそのまま。`spec.schedulerName: annealing-scheduler` の Pod だけを受け持つ | k3s はスケジューラを内蔵しているので、`--disable-scheduler` で止めて自前の kube-scheduler を動かすか、2 つめのプロファイルとして別に動かす |
| まとめて解く | そのまま書ける。数十秒ごとに未配置の Pod を集めて 1 回解く | framework は 1 Pod ずつ処理する。まとめるには Permit で Pod を待たせ（coscheduling と同じ手）、待っている Pod がそろったら解く。ただし Permit の前の Filter/Score/Reserve で、もう 1 Pod ずつノードが決まっている。解いた結果と違えば、Reserve を取り消して差し戻す仕組みが要る |
| 依存 | なし（今の実装は標準ライブラリだけ） | `k8s.io/kubernetes` 一式。k3s の版と合わせ続ける必要がある |
| 失敗したとき | 解けなければ Pod は Pending のまま。次の回にまた試す。ほかの Pod（system など）は k3s の既定のスケジューラが扱うので影響しない | スケジューラ全体を自前にすると、壊れたときに system の Pod も止まる |
| 既定のスケジューラとの競合 | 担当する Pod が分かれているので、同じ Pod を取り合わない。空き容量は API から見るので、既定のスケジューラと同時に同じノードへ置くと一時的に詰め込みすぎる可能性はある（下で対策） | 同じ内部キャッシュを使えるので競合しない |

### 選んだもの：(A) schedulerName で動く別スケジューラ

理由は次のとおりです。

1. **数十秒ごとにまとめて解く形にそのまま合う。** (B) は 1 Pod ずつ処理する作りに逆らうことになり、Permit で待たせる仕組みと差し戻しの仕組みが要ります。
2. **k3s を変えずに済む。** 組み込みのスケジューラは system の Pod とほかのサービスを今までどおり扱います。試したいサービスだけ `schedulerName` を変えます。戻すのも `schedulerName` を消すだけです。
3. **依存が小さい。** API は 4 つ（ノードの一覧、Pod の一覧、Binding の作成、Event の作成）しか使わないので、client-go（数百 MB のモジュール）を入れず、必要な型だけ手で書きました（`internal/kube/types.go`）。あとで client-go にしたくなったら、`kube.Cluster` インターフェースの実装を替えるだけです。
4. 研究室のソルバーは 1 回 0.5 秒ほどかかり、計算機につながらないこともあります。外に出しておけば、つながらないときは Go の SA か貪欲法に切り替えられます。

### まとめて解く形との両立

- `-interval`（既定 30 秒）ごとに 1 回動きます（`kube.Scheduler.Run`）。1 回の流れは次のとおりです。
  1. ノードと、終わっていない Pod を全部取る。
  2. `schedulerName` が自分で、`nodeName` が空の Pod を集める（多すぎるときは `-max-batch` 個まで。残りは次の回）。
  3. すでに動いている Pod の requests をノードごとに足して、使用量にする。通信の相手としても使う。
  4. QUBO を作って解く（`-solve-timeout` 既定 20 秒）。
  5. 全サンプルを読み取り、修復と局所探索をかけて、一番よい配置を Binding にする。入らなかった Pod には `FailedScheduling` の Event を出し、Pending のまま次の回に回す。
- Pod は最大で 1 周期（30 秒）待ちます。デプロイの速さが大事なものは、今までどおり既定のスケジューラに任せます。
- 既定のスケジューラとの詰め込みすぎは、どちらも requests で数えるので、起きるのは同じ 30 秒のあいだに両方が同じノードへ置いたときだけです。kubelet が受け付けなければ Pod は失敗し、コントローラが作り直して次の回に回ります。気になるなら、試すあいだは既定のスケジューラ側で新しい Pod を作らない運用にします。

## 2. QUBO の定式化

### 変数

- `x[p,n] ∈ {0,1}`：Pod p をノード n に置くなら 1。
  nodeSelector・taint で置けないノードと、その Pod 1 つだけでも入らないノードの変数は作りません。どのノードにも入らない Pod は QUBO から外し、Pending のまま残します。
- 容量の制約のためのスラック変数 `s[n,r,k]`（下記）。

### 容量の離散化

requests は単位の倍数に**切り上げ**、ノードの空き（allocatable − 動いている Pod の requests）は**切り捨て**ます。
こうすると、詰め込みすぎにはならない側に丸まります。既定の単位はメモリ 128 MiB、CPU 200m です（4. で単位を細かくすると SA が解きにくくなることを示します）。
以下では `u[p,r]` を Pod の要求量、`C[n,r]` をノードの空きとし、どちらも単位の数で表します（r はメモリか CPU）。

### 目的（小さいほどよい）

重みは「1.0 がだいたい Pod 1 つ分の好み」になるようにそろえています。既定値は `placement.DefaultOptions()` です。

| 項 | 式 | 既定の重み |
|---|---|---|
| レイテンシ | `w_lat · Σ_p lat_p · Σ_{n ≠ ingress} x[p,n]`。`lat_p ∈ [0,1]` は注釈 `scheduling.oriom.dev/latency`（high=1、medium=0.5、low=0） | 1 |
| メモリ | `w_mem · Σ_p (mem_p / 1 GiB) · x[p,ingress]`。メモリの多い Pod を VPS に置くと高くつく | 1 |
| 通信 | `w_tr · Σ_{p<q} t_pq · (1 − Σ_n x[p,n]·x[q,n])`。`t_pq` は注釈 `scheduling.oriom.dev/talks-to: "app=重み,..."` を両向き足したもの。すでに動いている Pod が相手なら `w_tr · t · (1 − x[p, 相手のノード])` で 1 次の項になる | 0.5 |
| 負荷の平準化 | `w_bal · Σ_n Σ_r (U0[n,r] + Σ_p f[p,n,r] · x[p,n])²`。`f` は allocatable に対する割合、`U0` は動いている Pod の分。2 乗の和なので、使用率の高いノードを避ける | 2 |

ingress のノードは、ラベル `node-role.oriom.dev/ingress=true` で決めます（`-ingress-label`）。

### 制約

- **各 Pod をちょうど 1 つのノードに置く**：`A · Σ_p (1 − Σ_n x[p,n])²`
- **容量**（スラック変数）：`B · Σ_{n,r} (Σ_p u[p,r]·x[p,n] + Σ_k c_k·s[n,r,k] − C[n,r])²`
  - スラックの係数は `1, 2, 4, …, 2^(K−2), C − (2^(K−1) − 1)`（K = C のビット数）です。部分和でちょうど 0〜C を作れるので、C を超える余分な値は表せません（`SlackCoefficients` とそのテスト）。
  - 候補の Pod を全部載せても C を超えない制約は、破れようがないのでスラックもペナルティも作りません。今の 2 ノードでは、だいたい VPS のメモリと CPU の 2〜3 本だけにスラックが付きます。
- 比べるために、スラックを使わない **unbalanced penalization**（Montañez-Barrera ら 2022）も入れました。`g = (C − Σu·x)/C` として `M · (λ2·g² − λ1·g)` を足します（`-capacity-mode unbalanced`）。厳密ではなく、試した範囲ではスラックより悪かったので、既定にはしていません（4.）。

### ペナルティの大きさの決め方

Pod p を 1 つ足す・外す・動かしたときに目的が変わる量の上限 `M_p` を、係数から計算します（`marginalBound`）。

`M_p = max_n |1 次の係数| + Σ_q w_tr·t_pq + Σ_動いている相手 w_tr·t + w_bal · max_n Σ_r f·(2·L_max + f)`

`M = max_p M_p` とし、`A = B = α · M`（既定 α = 2）とします。

- 各 Pod をちょうど 1 つに置く制約を 1 か所破ると、ペナルティが A 増えます。そのとき目的が得をするのは高々 `M_p` なので、`A > M` なら破るほうが損になります。
- 容量は整数の単位で数えているので、破るときは最小でも 1 単位はみ出し、ペナルティは `B·1² = B` 以上になります。Pod を 1 つ動かして得をするのは高々 M なので、`B > M` で足ります。はみ出しが大きいほど 2 乗で効きます。
- この値で、**QUBO の厳密な最小値が、制約付きの問題の最適解と一致すること**を、5 Pod・16 変数の 6 例で 2^16 通りを全部調べて確かめました（`TestQUBOMinimumIsConstrainedOptimum`）。また、制約を守った配置ではスラックを正しく選べば QUBO のエネルギーが目的の値と一致することも確かめています（`TestEnergyEqualsObjectiveWhenFeasible`）。
- α を大きくすると制約は破られにくくなりますが、目的の差が相対的に小さくなり、SA が目的を最適化しにくくなります。α = 1.2 も試しましたが、制約違反が出る例があり、よくもなりませんでした。

### 大きさ

変数の数は `Σ_p（置けるノードの数）+ スラックのビット数` です。

| Pod の数 | 変数（x + スラック） |
|---|---|
| 5 | 10〜15 |
| 10 | 25〜34（x 20） |
| 15 | 44（x 30 + スラック 14） |

サービス十数個・2 ノードなら 50 変数ほどです。ノードが増えても `P × N + Σ log2(C)` で増えるだけです。
15 Pod の例では、2 次の項が 461 個（密度 0.49）、係数の絶対値は 40〜4800 で、**ダイナミックレンジは約 123 倍（7 ビット）**でした。目的の値そのもの（10 前後）は、ペナルティの係数に比べてずっと小さい数です。±1 の重みしか受け付けない研究室の CLI（sb_dense など）には、そのままでは載りません。実数の重みを受け付ける sim_cim を使います。

## 3. ソルバーの差し替え口

```go
type Solver interface {
    Name() string
    Solve(ctx context.Context, q *qubo.QUBO, p Params) (*Result, error)
}
// Params: NumReads, NumSweeps, Seed
// Result: Best（ビット列）, BestEnergy（Go で計算し直した値）, Energies（各試行）,
//         Samples（全試行）, NumReads, WallTime（プロセス起動込み）, SolverTime（サンプリングだけ）
```

| 実装 | 中身 |
|---|---|
| `solver.Neal` | QUBO を JSON に書き、`python neal_solve.py in.json out.json` を呼ぶ。全試行のサンプルとエネルギー、サンプリングにかかった時間を返す。dwave-samplers（`pip install dwave-neal` で入る）だけが要る |
| `solver.LabCLI` | 研究室の CLI 形式。QUBO → イジング（`x = (1+s)/2`）→ rudy/G-set の Max-Cut ファイル（`n m`、続いて `u v w`）。1 次の項 `h_i` は補助スピン（最後の頂点 n+1）との辺 `(i, n+1, h_i)` で表す。コマンドは `-lab-cmd "sim_cim --in {input} --out {output}"` のような雛形で、`{input} {output} {reads} {sweeps} {seed}` を置き換える。`{output}` がなければ標準出力を読む。結果は ±1 でも 0/1 でもよい（`#` 以降はコメント）。補助スピンが −1 なら全体を反転してから外す |
| `solver.GoSA` | Go で書いた単純な SA。Python がなくても動く。`-fallback` の既定 |
| `solver.Exhaustive` | 2^N を全部調べる。テスト用（N ≤ 26） |

### rudy ファイルの向き（研究室に確かめること）

スピン `s ∈ {±1}` について `cut = Σ w·(1 − s_u·s_v)/2` とすると、カットを最大にすることは `Σ w·s_u·s_v` を最小にすることと同じです。そこで `w = J`（同じ符号）で書き出しています。こうすると `H_ising = 定数 + W_total − 2·cut` になります（`MaxCut.IsingEnergy`、テストで確認）。
CLI が「`Σ w·s·s` を最小化する」向きなら `-lab-weight-sign -1` にします。研究室の CLI がどちらの向きか、出力の形式（スピンの並べ方）はどうかは、まだ決まっていません。

### テストで確かめたこと（研究室の CLI はまだないので）

- 書き出し → 読み込みで辺が一致し、すべての x について Max-Cut から計算したエネルギーと QUBO のエネルギーが一致する（補助スピンが +1 のときも −1 のときも）。
- Max-Cut の最大カットを読み戻すと、QUBO の最小値になる。
- 偽の CLI（テストのバイナリ自身が rudy ファイルを読み、総当たりで最大カットを求めて書く）を `LabCLI` から呼び、最適解が戻ること。出力の形は 3 通り試しました：ファイルに ±1、補助スピンを −1 にしたもの、標準出力に 0/1（`TestLabCLIEndToEnd`）。
- CLI が失敗したときにエラーになること。`KeepFiles` でインスタンスのファイルを残せること。

## 4. テストと結果

```sh
cd scheduler
go test ./...                                   # neal なし（go-sa だけ）
NEAL_PYTHON=/path/to/venv/bin/python go test ./...  # neal も
go run ./cmd/qubo-bench -solver neal -python /path/to/venv/bin/python -records out/
```

問題は `placement.RandomProblem` で作ります。ノードは今のクラスタと同じ 2 つです。VPS は 3 vCPU・2900 MiB で、600m と 820 MiB を使用済み（空き約 2 GiB）。desktop は 4 vCPU・8 GiB で、500m と 1 GiB を使用済み。
Pod は 64 MiB〜1.5 GiB と 50〜400m のものを 5〜15 個作り、1/3 は latency=high、1/3 は medium にし、20% の組に通信を付けます。
大きさごとに 3 例です。容量が足りず置けない例（12 と 15 の seed 3）は飛ばしました。最適解は総当たりで求めています（2 ノード・15 Pod で 2^15 通り）。

### neal（100 試行 × 1000 スイープ、単位 128 MiB / 200m、α = 2）

| Pod | 変数 | 生の SA の最良解と最適との差 | 違反 | 後処理後の差 | サンプリング | 全体 |
|---|---|---|---|---|---|---|
| 5 | 10〜15 | 0.0% / 0.0% / 0.0% | 0 | 0% | 6〜13 ms | 約 0.53 s |
| 8 | 21〜25 | 2.1% / 0.0% / 0.0% | 0 | 0% | 18〜25 ms | 約 0.7 s |
| 10 | 25〜34 | 2.2% / 6.1% / 18.0% | 0 | 0% | 22〜57 ms | 約 0.6 s |
| 12 | 33〜44 | 54.8% / 4.4% | 0 | 0% | 33〜71 ms | 約 0.6 s |
| 15 | 44 | 17.8% / 22.8% | 0 | 0% | 約 83 ms | 約 0.65 s |

- **制約違反：13 例すべてで 0**（最良エネルギーの解を、修復の前に読み取ったもの）。
- **最適との差（生の SA）：平均 9.9%、最大 54.8%。** 後処理（全 100 試行を読み取り、修復し、1 Pod の移動と 2 Pod の入れ替えで局所探索して、一番よいものを選ぶ）をすると、**13 例すべてで最適と一致**しました。
- 時間：サンプリングは 6〜83 ms です。全体では約 0.5〜0.7 s（最初の 1 回だけは 2.4 s）かかりますが、ほとんどは Python の起動です。研究室の CLI の見込み（0.5 s）と同じくらいなので、30 秒ごとにまとめる前提には収まります。
- Go の SA（同じ条件、フォールバック用）：13 例中 1 例（12 Pod・seed 1、44 変数）で、最良エネルギーの解に制約違反が残りました（300 試行でも残ります）。違反のない 12 例の生の差は平均 7.5%・最大 44.9% です。後処理後は全例で最適と一致しました。サンプリングは約 70 ms です。研究室と比べる基準には neal を使います。

### 試したことと、わかったこと

| 条件（neal） | 違反があった例 | 生の差 平均 / 最大 | 後処理後 |
|---|---|---|---|
| スラック、64 MiB / 100m | 0 | 14.9% / 54.7% | 最良 1 つだけ磨くと 7.4% / 30%、全試行を磨くと 0% |
| スラック、64 MiB / 100m、10000 スイープ | 0 | 13.7% / 56.6% | （スイープを増やしても変わらない） |
| **スラック、128 MiB / 200m（既定）** | **0** | **9.9% / 54.8%** | **0%** |
| スラック、256 MiB / 250m | 1 | 10.6% / 55.3% | |
| スラック、256 MiB / 250m、1000 試行 | 0 | 3.5% / 25.2% | |
| unbalanced、λ1 = 4、λ2 = 8 | 0 | 24.9% / 56.9% | |
| unbalanced、λ1 = 1、λ2 = 2 | 0 | 19.3% / 46.4% | |

- **SA の生の解が最適から離れる主な原因は、スラック変数が作る障壁だと考えています。** 大きい Pod を 1 つ動かすと、制約の残りがその Pod の単位数だけ一気に変わり、ペナルティが `B·u²` 跳ねます。スラックの複数のビットが同時に動かないと、その山を越えられません。単位を粗くすると u が小さくなり、よくなります（ただし丸めた分、空きが無駄になります）。スイープを増やしても変わらないので、時間をかければ解ける種類の問題ではありません。
- unbalanced penalization は、スラックのぶんの変数がなくなり速くなりました（12 ms）。しかし制約を守る配置でも目的がゆがむので、生の差はかえって大きくなりました。
- 研究室には、**この「スラック方式の厳密な QUBO で、生の解が最適から平均 10%、最悪 55% 離れる」という neal の数字が比べる基準**になります。CIM/SB がこの障壁をどう越えるかを見たいところです。

### テストの一覧

| テスト | 確かめること |
|---|---|
| `qubo`：`TestIsingMatchesQUBO`、`TestMaxCutRoundTrip`、`TestMaxCutOptimumIsQUBOOptimum`、`TestRudyFormat`、`TestReadSpins` | 変換が正しいこと、ファイルの形 |
| `placement`：`TestSlackCoefficientsCoverRange` | スラックでちょうど 0〜C を作れる（C = 1〜140） |
| `placement`：`TestEnergyEqualsObjectiveWhenFeasible` | 制約を守る配置で エネルギー = 目的 |
| `placement`：`TestQUBOMinimumIsConstrainedOptimum` | QUBO の厳密な最小値 = 制約付きの最適解（全探索） |
| `placement`：`TestSAMatchesBruteForce` | 2 ノード × 5〜15 Pod。neal の最良解に違反がないこと（go-sa は数えて表示するだけ）、後処理後に置けない Pod がなく、差が 1% 以内であること、生の差の平均が 25% 以下であること。neal は `NEAL_PYTHON` があるときだけ動く。テストでは全例でシード 1 を使うので、neal の生の差は平均 10.7%・最大 54.8% と、ベンチと少し違う |
| `placement`：`TestRepairMakesFeasible`、`TestUnschedulableAndSelectors`、`TestTrafficToPlacedPod` | 修復、変数を作らないノード、動いている相手との通信 |
| `solver`：`TestGoSAFindsOptimum`、`TestNeal`、`TestLabCLIEndToEnd`、`TestLabCLIKeepsFilesAndReportsErrors` | 各ソルバーが最適を返すこと、研究室の CLI 形式の全経路 |
| `kube`：`TestRunOnceBindsBatch` ほか | 偽の API でループを回す。自分の Pod だけを Binding にする、latency は VPS、メモリの多い Pod と通信の相手のある Pod は desktop、nodeSelector と taint を守る、入らない Pod は Pending のままにして Event を出す、ソルバーが失敗したら Go の SA か貪欲法に切り替える、dry-run、記録の中身 |
| `kube`：`TestRESTCluster` | httptest の API サーバーを相手に、ページ送り、Bearer トークン、fieldSelector、Binding の中身、409 |

## 5. 記録（研究室向け）

`-records <dir>` を付けると、1 バッチにつき `<dir>/<時刻>-<連番>.json` を 1 つ書きます。見本は `testdata/sample-record-neal-p15.json` です。

| キー | 中身 |
|---|---|
| `problem` | ノード（allocatable、使用量、ingress かどうか）、Pod（requests、latency、通信）、動いている相手 |
| `options`、`penalties` | 重み、単位、容量の扱い方、`max_marginal`（M）、α、A、B |
| `qubo.num_assign_vars`、`num_slack_vars`、`capacity_constraints` | 変数の内訳と、スラックを付けた制約 |
| `qubo.stats` | 変数の数、0 でない 1 次・2 次の項の数、密度、係数の分布（最小、最大、平均、標準偏差、絶対値の中央値と 90%、log10 のヒストグラム）、ダイナミックレンジ |
| `qubo.matrix` | QUBO 全体（上三角の疎行列 `[i, j, Q_ij]`、offset、変数の名前）。`-record-matrix=false` で省ける |
| `solver` | 名前、パラメータ（試行回数、スイープ数、シード）、最良エネルギー、全試行のエネルギーとその統計（最良に達した割合を含む）、全体の時間、サンプリングだけの時間、エラー |
| `placement` | 生の解の違反（各 Pod をちょうど 1 つに置く制約、容量）、生の解の目的の値、修復と局所探索の手数、最終の目的の値、割り当て、置けなかった Pod。ベンチでは `optimal_objective` も入る |

記録の置き場所と形式は、研究室と決めていません（lab-solver.md の「Format/location TBD」）。今は JSON のファイルを書くだけです。

## 6. 使い方（k3s で動かすとき）

```sh
# ビルド（静的なバイナリ 1 つ）
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o annealing-scheduler ./cmd/annealing-scheduler

# クラスタの外から dry-run で 1 回だけ（kubectl proxy を使う）
kubectl proxy &
./annealing-scheduler -server http://127.0.0.1:8001 -once -dry-run -solver go-sa -records ./records

# クラスタの中では service account を使う（-server を付けない）
./annealing-scheduler -solver neal -python /opt/venv/bin/python -neal-script /opt/annealing-scheduler/neal_solve.py \
  -records /var/lib/annealing-scheduler/records
```

- RBAC は `deploy/rbac.yaml` です（nodes の list、pods の list、pods/binding の create、events の create）。
- 対象にする Pod には `spec.schedulerName: annealing-scheduler` を付け、必要なら注釈 `scheduling.oriom.dev/latency` と `scheduling.oriom.dev/talks-to` を付けます（`deploy/example-pod.yaml`）。
- VPS のノードには `node-role.oriom.dev/ingress=true` のラベルを付けます。
- コンテナのイメージ（Nix でビルド）と Deployment はまだ作っていません。HOSTING.md の決まり（digest で固定、`lib/local-image.nix`、`--read-only` など）に合わせて、VM テストのときに作ります。

## 7. 今の制限

- 見るのは requests（CPU とメモリ）、nodeSelector、NoSchedule/NoExecute の taint だけです。affinity・anti-affinity、topology spread、PVC のノードの制約、ポートの衝突は見ません。それが要る Pod は既定のスケジューラに任せます。
- 動いている Pod は動かしません（作り直しや入れ替えはしません）。
- Pod を待たせるのは最大 1 周期です。待つあいだは `PodScheduled` の condition を書かず、Event だけを出します。
- 2 ノードのときは、x を 1 Pod 1 ビットにする書き方（各 Pod をちょうど 1 つに置く制約が消え、変数が半分になる）もできますが、ノードが増えたときの形をそろえるため、今は使っていません。研究室と比べたくなったら足します。
- 研究室の CLI の結果ファイルの形式、重みの向き、置き場所は仮のものです。

## 8. k3s の VM テスト（`tests/annealing-scheduler.nix`）

`tests/net-isolation.nix`（ブランチ `net-isolation-vmtest`）と同じ 3 台（Headscale、worker＝k3s server・home-desktop 役、ingress＝k3s agent・VPS 役）を作り、ダミーのスケジューラの代わりに、このスケジューラを worker の systemd ユニットとして動かします。
ブランチ `annealing-scheduler` には `net-isolation-vmtest` をマージして取り込んでいます。テストは別ファイルにしたので、`net-isolation.nix` は変えていません（クラスタを組む部分は写しています）。

```sh
# WSL の Ubuntu。ほかの VM テストと同時に動かさないよう flock で包む。
# Nix 2.35 では TMPDIR は効かないので、VM のディスクは --option build-dir で RAM に置く。
flock /tmp/vmtest.lock nix build --option build-dir /dev/shm/nixbuild -L 'path:.#checks.x86_64-linux.annealing-scheduler'
```

各 VM は 1 vCPU です。単位を 200m にすると、ingress の CPU の空きは 5 単位です。latency=high の 300m の Pod（2 単位）を 3 つ、700Mi の Pod を 2 つ、どのノードにも入らない 4Gi の Pod を 1 つ置きます。

### 結果（2026-12-09、k3s 1.35.2+k3s1）

| 確かめたこと | 結果 |
|---|---|
| RBAC | service account は nodes と pods の list、pods/binding と events の create ができる。pods の delete と create、secrets の get、nodes の patch はできない |
| 既定のスケジューラは触らない | `schedulerName: annealing-scheduler` の 6 Pod は Pending のまま |
| kubectl proxy での dry-run | 6 Pod を 1 回で解いて計画を立てる。Binding は作らない。記録の allocatable（ingress 1000m・1538023424 B、worker 1000m・2066505728 B）と使用量（worker の CoreDNS 100m・70Mi）が API の値と一致 |
| 実際の Binding | service account のトークンで、起動から 1.9 秒で 5 Pod を Binding した。kubelet は 5 つとも起動した。`Scheduled` の Event が 5 つ出た。`huge` は Pending のままで、`FailedScheduling` の Event が出た |
| メモリと CPU の制約 | ingress は CPU 700/1000m、メモリ 828/1466Mi。worker は CPU 500/1000m、メモリ 834/1970Mi。web は ingress に 2 つ、worker に 1 つ置かれた（CPU の制約）。700Mi の Pod は各ノードに 1 つずつ置かれた（メモリの制約） |
| 30 秒ごとのループ | あとから作った 2 Pod は、作ってから 21.7 秒後の次の回で Binding された。記録の間隔は 30、29、30 秒 |
| 記録 | 1 回目の QUBO は 24 変数（x 10、スラック 14）、2 次の項 113、ダイナミックレンジ 73.5。スラックが付いた制約は 4 本。A = B = 126.8。go-sa の最良エネルギーは 5.2841（100 試行、最良に達した割合 2%、サンプリング 97.9 ms）。生の解に違反はなく、後処理しても目的の値は変わらなかった。記録はテストの出力の `annealing-records/` に残る |
| 資源 | スケジューラのユニットのメモリは 3 MiB |

### わかったこと

- VM は 1 vCPU なので、負荷の平準化の項で使う割合（requests / allocatable）が大きく出ます。そのため M が大きくなり、ペナルティ A = B は 126.8 になりました（本番の大きさを想定したベンチでは 20 前後）。
- 置けない Pod（`huge`）が残っていると、30 秒ごとに 0 変数の記録と `FailedScheduling` の Event が出続けます。研究室に渡す記録からは、0 変数の回を除くほうがよさそうです。

## 9. 次にやること

1. Nix でイメージを作り、kube-system の Deployment として動かす（in-cluster の service account の経路を確かめる。今のテストではトークンをファイルで渡している）。neal の Python を入れるか、Go の SA だけにするかを決める。
2. neal と go-sa を同じ Pod の組で回し、記録を研究室に渡す。研究室の CLI ができたら `-solver lab -lab-cmd ...` に替え、重みの向き（`-lab-weight-sign`）を最初の 1 回で確かめる（`KeepFiles` で残したインスタンスを使う）。
3. 0 変数の回は記録しないようにする。置けない Pod に Event を出す間隔を空ける。
