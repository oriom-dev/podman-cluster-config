// Package placement turns a batch of pending Pods into a QUBO and decodes the
// solver's answer back into Pod → Node assignments.
package placement

import (
	"fmt"
	"math"
)

// Resources are the two dimensions we schedule on.
type Resources struct {
	MilliCPU int64 `json:"milli_cpu"`
	MemBytes int64 `json:"mem_bytes"`
}

// Add returns r + o.
func (r Resources) Add(o Resources) Resources {
	return Resources{r.MilliCPU + o.MilliCPU, r.MemBytes + o.MemBytes}
}

// Node is a schedulable node.
type Node struct {
	Name string `json:"name"`
	// Ingress marks the node that terminates public traffic (the VPS).
	// Latency-sensitive pods prefer it.
	Ingress     bool      `json:"ingress"`
	Allocatable Resources `json:"allocatable"`
	// Used is what already-bound pods request on this node.
	Used Resources `json:"used"`
}

// Free is Allocatable − Used (may be negative if the node is overcommitted).
func (n Node) Free() Resources {
	return Resources{n.Allocatable.MilliCPU - n.Used.MilliCPU, n.Allocatable.MemBytes - n.Used.MemBytes}
}

// Pod is one pending pod in the batch.
type Pod struct {
	Key string `json:"key"` // namespace/name
	// App groups pods for traffic weights (the "app" label).
	App string    `json:"app"`
	Req Resources `json:"requests"`
	// Latency in [0,1]: how much the pod wants to sit next to the ingress.
	Latency float64 `json:"latency"`
	// TalksTo maps app → traffic weight (any non-negative scale, ~1 = "normal").
	TalksTo map[string]float64 `json:"talks_to,omitempty"`
	// Allowed lists node names the pod may use (nodeSelector, taints, ...).
	// nil means every node.
	Allowed []string `json:"allowed,omitempty"`
}

// Placed is a pod that already runs somewhere; it matters only for traffic.
type Placed struct {
	App     string             `json:"app"`
	Node    string             `json:"node"`
	TalksTo map[string]float64 `json:"talks_to,omitempty"`
}

// Problem is one scheduling batch.
type Problem struct {
	Nodes  []Node   `json:"nodes"`
	Pods   []Pod    `json:"pods"`
	Placed []Placed `json:"placed,omitempty"`
}

// Weights of the objective terms. All terms are scaled so that 1.0 is "one
// pod's worth" of preference; see README.md.
type Weights struct {
	Latency float64 `json:"latency"` // per unit Pod.Latency when NOT on an ingress node
	Memory  float64 `json:"memory"`  // per GiB requested when ON an ingress node
	Traffic float64 `json:"traffic"` // per unit traffic weight when NOT co-located (as a bonus when co-located)
	Balance float64 `json:"balance"` // on Σ_nodes Σ_res utilization²
}

// Options control the QUBO construction.
type Options struct {
	Weights Weights `json:"weights"`
	// Capacity is discretized into units; requests round up, free space down.
	MemUnit      int64 `json:"mem_unit_bytes"`
	MilliCPUUnit int64 `json:"cpu_unit_millis"`
	// PenaltyFactor α: A = B = α · max_p M_p (see README.md).
	PenaltyFactor float64 `json:"penalty_factor"`
	// Capacity selects how capacity constraints enter the QUBO.
	Capacity CapacityMode `json:"capacity_mode"`
	// Unbalanced penalization (Capacity == CapacityUnbalanced): with
	// g = (C − Σu·x)/C the penalty is M·(L2·g² − L1·g). No slack bits.
	UnbalancedL1 float64 `json:"unbalanced_l1,omitempty"`
	UnbalancedL2 float64 `json:"unbalanced_l2,omitempty"`
}

// CapacityMode is how capacity constraints are encoded.
type CapacityMode string

const (
	// CapacitySlack: B·(Σu·x + Σc·s − C)², exact, adds ~log2(C) bits per constraint.
	CapacitySlack CapacityMode = "slack"
	// CapacityUnbalanced: M·(L2·g² − L1·g), no extra bits, not exact.
	CapacityUnbalanced CapacityMode = "unbalanced"
)

// DefaultOptions are the values used by the scheduler unless configured.
func DefaultOptions() Options {
	return Options{
		Weights:       Weights{Latency: 1, Memory: 1, Traffic: 0.5, Balance: 2},
		MemUnit:       128 << 20,
		MilliCPUUnit:  200,
		PenaltyFactor: 2,
		Capacity:      CapacitySlack,
		UnbalancedL1:  4,
		UnbalancedL2:  8,
	}
}

const gib = float64(1 << 30)

// resource indices
const (
	resCPU = iota
	resMem
	numRes
)

var resNames = [numRes]string{"cpu", "mem"}

func (r Resources) get(k int) int64 {
	if k == resCPU {
		return r.MilliCPU
	}
	return r.MemBytes
}

func (o Options) unit(k int) int64 {
	if k == resCPU {
		return o.MilliCPUUnit
	}
	return o.MemUnit
}

func ceilDiv(a, b int64) int64 {
	if a <= 0 {
		return 0
	}
	return (a + b - 1) / b
}

func floorDiv(a, b int64) int64 {
	if a <= 0 {
		return 0
	}
	return a / b
}

// Validate checks the inputs for obvious mistakes.
func (p *Problem) Validate() error {
	seen := map[string]bool{}
	for _, n := range p.Nodes {
		if seen[n.Name] {
			return fmt.Errorf("duplicate node %q", n.Name)
		}
		seen[n.Name] = true
	}
	for _, pod := range p.Pods {
		if pod.Latency < 0 || pod.Latency > 1 || math.IsNaN(pod.Latency) {
			return fmt.Errorf("pod %s: latency %v not in [0,1]", pod.Key, pod.Latency)
		}
		for app, w := range pod.TalksTo {
			if w < 0 || math.IsNaN(w) {
				return fmt.Errorf("pod %s: traffic to %s is %v", pod.Key, app, w)
			}
		}
	}
	return nil
}

func (pod Pod) allows(node string) bool {
	if pod.Allowed == nil {
		return true
	}
	for _, a := range pod.Allowed {
		if a == node {
			return true
		}
	}
	return false
}

// traffic returns the symmetric weight between two apps' talk maps.
func traffic(aApp string, aTalks map[string]float64, bApp string, bTalks map[string]float64) float64 {
	return aTalks[bApp] + bTalks[aApp]
}
