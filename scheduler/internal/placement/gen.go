package placement

import (
	"fmt"
	"math/rand"
)

// TwoNodeCluster is our cluster as of 2026-12: the VPS (ingress, k3s agent)
// and the home-desktop VM (k3s server). Used counts reflect what runs outside
// the batch (system pods, k3s itself).
func TwoNodeCluster() []Node {
	return []Node{
		{Name: "kagoya-vps", Ingress: true,
			Allocatable: Resources{MilliCPU: 3000, MemBytes: 2900 << 20},
			Used:        Resources{MilliCPU: 600, MemBytes: 820 << 20}},
		{Name: "home-desktop",
			Allocatable: Resources{MilliCPU: 4000, MemBytes: 8 << 30},
			Used:        Resources{MilliCPU: 500, MemBytes: 1 << 30}},
	}
}

// RandomProblem draws a batch of nPods services that looks like ours: a few
// latency-sensitive web front ends, some memory-heavy back ends, sparse
// traffic between them. Deterministic for a given seed.
func RandomProblem(seed int64, nPods int) *Problem {
	rng := rand.New(rand.NewSource(seed))
	mems := []int64{64, 128, 192, 256, 384, 512, 768, 1024, 1536}
	p := &Problem{Nodes: TwoNodeCluster()}
	for i := 0; i < nPods; i++ {
		pod := Pod{
			Key: fmt.Sprintf("default/svc-%02d", i),
			App: fmt.Sprintf("svc-%02d", i),
			Req: Resources{
				MilliCPU: int64(50 * (1 + rng.Intn(8))),
				MemBytes: mems[rng.Intn(len(mems))] << 20,
			},
		}
		switch rng.Intn(3) {
		case 0:
			pod.Latency = 1
		case 1:
			pod.Latency = 0.5
		}
		for j := 0; j < i; j++ {
			if rng.Float64() < 0.2 {
				if pod.TalksTo == nil {
					pod.TalksTo = map[string]float64{}
				}
				pod.TalksTo[fmt.Sprintf("svc-%02d", j)] = float64(1 + rng.Intn(3))
			}
		}
		p.Pods = append(p.Pods, pod)
	}
	return p
}
