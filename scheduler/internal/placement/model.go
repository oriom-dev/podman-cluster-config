package placement

import (
	"fmt"
	"math"
	"math/bits"

	"oriom.dev/annealing-scheduler/internal/qubo"
)

// Unassigned marks a pod with no node in an assignment.
const Unassigned = -1

// Model is a Problem with every coefficient precomputed. Objective() and
// Build() read the same numbers, so the QUBO energy of a feasible assignment
// equals its objective exactly (tested).
type Model struct {
	Problem *Problem
	Opt     Options

	reqUnits [][numRes]int64 // per pod, rounded up
	capUnits [][numRes]int64 // per node, free space rounded down
	allowed  [][]bool        // [pod][node]: selector allows it and it fits alone
	frac     [][][numRes]float64
	base     [][numRes]float64
	lin      [][]float64 // [pod][node] latency + memory + traffic-to-placed
	linConst float64     // Σ W·t over placed partners (paid unless co-located)
	pair     [][]float64 // [p][q] W.Traffic·t_pq, symmetric

	// Unschedulable pods (no node can take them even alone) are excluded
	// from the QUBO; the scheduler reports them and retries later.
	Unschedulable []int
}

// NewModel precomputes coefficients.
func NewModel(p *Problem, opt Options) (*Model, error) {
	if err := p.Validate(); err != nil {
		return nil, err
	}
	if opt.MemUnit <= 0 || opt.MilliCPUUnit <= 0 {
		return nil, fmt.Errorf("resource units must be positive")
	}
	P, N := len(p.Pods), len(p.Nodes)
	m := &Model{Problem: p, Opt: opt}
	m.reqUnits = make([][numRes]int64, P)
	m.capUnits = make([][numRes]int64, N)
	m.base = make([][numRes]float64, N)
	for n, node := range p.Nodes {
		free := node.Free()
		for r := 0; r < numRes; r++ {
			m.capUnits[n][r] = floorDiv(free.get(r), opt.unit(r))
			if a := node.Allocatable.get(r); a > 0 {
				m.base[n][r] = float64(node.Used.get(r)) / float64(a)
			}
		}
	}
	w := opt.Weights
	m.allowed = make([][]bool, P)
	m.frac = make([][][numRes]float64, P)
	m.lin = make([][]float64, P)
	m.pair = make([][]float64, P)
	for i, pod := range p.Pods {
		for r := 0; r < numRes; r++ {
			m.reqUnits[i][r] = ceilDiv(pod.Req.get(r), opt.unit(r))
		}
		m.allowed[i] = make([]bool, N)
		m.frac[i] = make([][numRes]float64, N)
		m.lin[i] = make([]float64, N)
		m.pair[i] = make([]float64, P)
		any := false
		for n, node := range p.Nodes {
			fits := pod.allows(node.Name)
			for r := 0; r < numRes; r++ {
				if m.reqUnits[i][r] > m.capUnits[n][r] {
					fits = false
				}
				if a := node.Allocatable.get(r); a > 0 {
					m.frac[i][n][r] = float64(pod.Req.get(r)) / float64(a)
				}
			}
			m.allowed[i][n] = fits
			any = any || fits
			if node.Ingress {
				m.lin[i][n] += w.Memory * float64(pod.Req.MemBytes) / gib
			} else {
				m.lin[i][n] += w.Latency * pod.Latency
			}
		}
		if !any {
			m.Unschedulable = append(m.Unschedulable, i)
		}
		for _, pl := range p.Placed {
			t := w.Traffic * traffic(pod.App, pod.TalksTo, pl.App, pl.TalksTo)
			if t == 0 {
				continue
			}
			// cost t unless the pod lands on pl.Node: t·(1 − x_{p,pl.Node})
			m.linConst += t
			for n, node := range p.Nodes {
				if node.Name == pl.Node {
					m.lin[i][n] -= t
				}
			}
		}
	}
	for i := range p.Pods {
		for j := i + 1; j < P; j++ {
			t := w.Traffic * traffic(p.Pods[i].App, p.Pods[i].TalksTo, p.Pods[j].App, p.Pods[j].TalksTo)
			m.pair[i][j], m.pair[j][i] = t, t
		}
	}
	return m, nil
}

// Allowed reports whether pod i may go to node n.
func (m *Model) Allowed(i, n int) bool { return m.allowed[i][n] }

// Objective is the weighted cost of an assignment (penalties excluded).
// Unassigned pods contribute nothing except lost traffic co-location.
func (m *Model) Objective(assign []int) float64 {
	obj := m.linConst
	for i, n := range assign {
		if n != Unassigned {
			obj += m.lin[i][n]
		}
	}
	for i := range assign {
		for j := i + 1; j < len(assign); j++ {
			if m.pair[i][j] == 0 {
				continue
			}
			if assign[i] == Unassigned || assign[i] != assign[j] {
				obj += m.pair[i][j]
			}
		}
	}
	if w := m.Opt.Weights.Balance; w != 0 {
		load := make([][numRes]float64, len(m.Problem.Nodes))
		copy(load, m.base)
		for i, n := range assign {
			if n != Unassigned {
				for r := 0; r < numRes; r++ {
					load[n][r] += m.frac[i][n][r]
				}
			}
		}
		for n := range load {
			for r := 0; r < numRes; r++ {
				obj += w * load[n][r] * load[n][r]
			}
		}
	}
	return obj
}

// CapacityViolations lists "node/res" pairs whose rounded requests exceed the
// rounded free capacity under assign.
func (m *Model) CapacityViolations(assign []int) []string {
	used := make([][numRes]int64, len(m.Problem.Nodes))
	for i, n := range assign {
		if n != Unassigned {
			for r := 0; r < numRes; r++ {
				used[n][r] += m.reqUnits[i][r]
			}
		}
	}
	var out []string
	for n := range used {
		for r := 0; r < numRes; r++ {
			if used[n][r] > m.capUnits[n][r] {
				out = append(out, m.Problem.Nodes[n].Name+"/"+resNames[r])
			}
		}
	}
	return out
}

// marginalBound is M_p: an upper bound on how much the objective can change
// when pod i is added, removed, or moved (used to size the penalties).
func (m *Model) marginalBound(i int) float64 {
	b := 0.0
	maxLin := 0.0
	for n := range m.Problem.Nodes {
		maxLin = math.Max(maxLin, math.Abs(m.lin[i][n]))
	}
	b += maxLin
	for _, pl := range m.Problem.Placed {
		b += m.Opt.Weights.Traffic * traffic(m.Problem.Pods[i].App, m.Problem.Pods[i].TalksTo, pl.App, pl.TalksTo)
	}
	for j := range m.Problem.Pods {
		b += m.pair[i][j]
	}
	if w := m.Opt.Weights.Balance; w != 0 {
		worst := 0.0
		for n := range m.Problem.Nodes {
			s := 0.0
			for r := 0; r < numRes; r++ {
				lmax := m.base[n][r]
				for j := range m.Problem.Pods {
					lmax += m.frac[j][n][r]
				}
				f := m.frac[i][n][r]
				s += f * (2*lmax + f)
			}
			worst = math.Max(worst, s)
		}
		b += w * worst
	}
	return b
}

// Penalties are the constraint weights used in a QUBO.
type Penalties struct {
	MaxMarginal float64 `json:"max_marginal"` // max_p M_p
	Factor      float64 `json:"factor"`       // α
	OneHot      float64 `json:"one_hot"`      // A
	Capacity    float64 `json:"capacity"`     // B, per unit²
}

// ComputePenalties sizes A and B from the objective scale.
func (m *Model) ComputePenalties() Penalties {
	mp := 0.0
	for i := range m.Problem.Pods {
		mp = math.Max(mp, m.marginalBound(i))
	}
	if mp < 1e-9 {
		mp = 1
	}
	a := m.Opt.PenaltyFactor
	if a <= 1 {
		a = 2
	}
	return Penalties{MaxMarginal: mp, Factor: a, OneHot: a * mp, Capacity: a * mp}
}

// VarKind tells what a QUBO variable means.
type VarKind int

const (
	VarAssign VarKind = iota // x[pod,node]
	VarSlack                 // capacity slack bit
)

// Var describes one QUBO variable.
type Var struct {
	Kind  VarKind
	Pod   int // VarAssign
	Node  int // both
	Res   int // VarSlack
	Coeff int64
}

// Encoded is a QUBO plus the meaning of its variables.
type Encoded struct {
	Q          *qubo.QUBO
	Vars       []Var
	VarOf      [][]int // [pod][node] → var index or −1
	NumAssign  int
	NumSlack   int
	Penalties  Penalties
	Model      *Model
	Constraint []string // human-readable list of capacity constraints that got slack
}

// Build encodes the model as a QUBO.
func (m *Model) Build() *Encoded {
	pen := m.ComputePenalties()
	P, N := len(m.Problem.Pods), len(m.Problem.Nodes)
	q := qubo.New(0)
	e := &Encoded{Q: q, Penalties: pen, Model: m, VarOf: make([][]int, P)}
	for i := 0; i < P; i++ {
		e.VarOf[i] = make([]int, N)
		for n := 0; n < N; n++ {
			e.VarOf[i][n] = -1
			if m.allowed[i][n] {
				e.VarOf[i][n] = q.AddVar(fmt.Sprintf("x[%s,%s]", m.Problem.Pods[i].Key, m.Problem.Nodes[n].Name))
				e.Vars = append(e.Vars, Var{Kind: VarAssign, Pod: i, Node: n})
				e.NumAssign++
			}
		}
	}

	// Objective: linear (latency, memory, traffic to placed pods).
	q.Offset += m.linConst
	for i := 0; i < P; i++ {
		for n := 0; n < N; n++ {
			if v := e.VarOf[i][n]; v >= 0 {
				q.AddLinear(v, m.lin[i][n])
			}
		}
	}
	// Objective: traffic between batch pods, t·(1 − Σ_n x_in·x_jn).
	for i := 0; i < P; i++ {
		for j := i + 1; j < P; j++ {
			t := m.pair[i][j]
			if t == 0 {
				continue
			}
			q.Offset += t
			for n := 0; n < N; n++ {
				if a, b := e.VarOf[i][n], e.VarOf[j][n]; a >= 0 && b >= 0 {
					q.AddQuad(a, b, -t)
				}
			}
		}
	}
	// Objective: load balance, W·Σ_n Σ_r (base + Σ_i f·x)².
	if w := m.Opt.Weights.Balance; w != 0 {
		for n := 0; n < N; n++ {
			for r := 0; r < numRes; r++ {
				var idx []int
				var coef []float64
				for i := 0; i < P; i++ {
					if v := e.VarOf[i][n]; v >= 0 && m.frac[i][n][r] != 0 {
						idx = append(idx, v)
						coef = append(coef, m.frac[i][n][r])
					}
				}
				q.AddSquared(w, m.base[n][r], idx, coef)
			}
		}
	}
	// Constraint: each schedulable pod on exactly one node, A·(1 − Σ_n x)².
	for i := 0; i < P; i++ {
		var idx []int
		var ones []float64
		for n := 0; n < N; n++ {
			if v := e.VarOf[i][n]; v >= 0 {
				idx = append(idx, v)
				ones = append(ones, 1)
			}
		}
		if len(idx) > 0 {
			q.AddSquared(pen.OneHot, -1, idx, ones)
		}
	}
	// Constraint: capacity, B·(Σ_i u_i·x_in + Σ_k c_k·s_k − C)² with
	// bounded binary slack so that Σ c_k ranges exactly over [0, C].
	for n := 0; n < N; n++ {
		for r := 0; r < numRes; r++ {
			var idx []int
			var coef []float64
			total := int64(0)
			for i := 0; i < P; i++ {
				if v := e.VarOf[i][n]; v >= 0 && m.reqUnits[i][r] > 0 {
					idx = append(idx, v)
					coef = append(coef, float64(m.reqUnits[i][r]))
					total += m.reqUnits[i][r]
				}
			}
			c := m.capUnits[n][r]
			if total <= c {
				continue // can never be violated: no slack, no penalty
			}
			if m.Opt.Capacity == CapacityUnbalanced && c > 0 {
				// g = (C − Σu·x)/C; add M·L2·g² − M·L1·g
				cf := float64(c)
				neg := make([]float64, len(coef))
				for k := range coef {
					neg[k] = -coef[k]
				}
				q.AddSquared(pen.MaxMarginal*m.Opt.UnbalancedL2/(cf*cf), cf, idx, neg)
				q.Offset -= pen.MaxMarginal * m.Opt.UnbalancedL1
				for k, v := range idx {
					q.AddLinear(v, pen.MaxMarginal*m.Opt.UnbalancedL1*coef[k]/cf)
				}
				e.Constraint = append(e.Constraint, fmt.Sprintf("%s/%s ≤ %d units (demand %d, unbalanced)", m.Problem.Nodes[n].Name, resNames[r], c, total))
				continue
			}
			for _, sc := range SlackCoefficients(c) {
				v := q.AddVar(fmt.Sprintf("s[%s,%s,%d]", m.Problem.Nodes[n].Name, resNames[r], sc))
				e.Vars = append(e.Vars, Var{Kind: VarSlack, Node: n, Res: r, Coeff: sc})
				e.NumSlack++
				idx = append(idx, v)
				coef = append(coef, float64(sc))
			}
			q.AddSquared(pen.Capacity, -float64(c), idx, coef)
			e.Constraint = append(e.Constraint, fmt.Sprintf("%s/%s ≤ %d units (demand %d)", m.Problem.Nodes[n].Name, resNames[r], c, total))
		}
	}
	return e
}

// SlackCoefficients returns 1, 2, 4, …, 2^(K−2), C − (2^(K−1) − 1): K bits
// whose subset sums cover exactly 0..C.
func SlackCoefficients(c int64) []int64 {
	if c <= 0 {
		return nil
	}
	k := bits.Len64(uint64(c)) // 2^(k−1) ≤ c < 2^k
	out := make([]int64, 0, k)
	sum := int64(0)
	for i := 0; i < k-1; i++ {
		out = append(out, int64(1)<<i)
		sum += int64(1) << i
	}
	return append(out, c-sum)
}

// Decoded is the raw reading of a solver answer.
type Decoded struct {
	Assign             []int    `json:"-"`
	OneHotViolations   int      `json:"one_hot_violations"`
	CapacityViolations []string `json:"capacity_violations"`
}

// Feasible reports zero constraint violations.
func (d Decoded) Feasible() bool {
	return d.OneHotViolations == 0 && len(d.CapacityViolations) == 0
}

// Decode reads x. A pod with zero or several x=1 counts as a one-hot
// violation and is left Unassigned (several → also unassigned). Pods marked
// Unschedulable are not counted.
func (e *Encoded) Decode(x []int8) Decoded {
	m := e.Model
	P, N := len(m.Problem.Pods), len(m.Problem.Nodes)
	d := Decoded{Assign: make([]int, P)}
	unsched := map[int]bool{}
	for _, i := range m.Unschedulable {
		unsched[i] = true
	}
	for i := 0; i < P; i++ {
		d.Assign[i] = Unassigned
		cnt := 0
		for n := 0; n < N; n++ {
			if v := e.VarOf[i][n]; v >= 0 && x[v] != 0 {
				cnt++
				d.Assign[i] = n
			}
		}
		if cnt != 1 {
			d.Assign[i] = Unassigned
			if !unsched[i] {
				d.OneHotViolations++
			}
		}
	}
	d.CapacityViolations = m.CapacityViolations(d.Assign)
	return d
}

// Repair turns any assignment into a feasible one: it unassigns pods from
// overfull nodes (largest objective saving first), then greedily places every
// unassigned pod on the cheapest node that still fits. Pods that fit nowhere
// stay Unassigned. It returns the number of pods it moved/placed.
func (m *Model) Repair(assign []int) ([]int, int) {
	a := append([]int(nil), assign...)
	changed := 0
	for len(m.CapacityViolations(a)) > 0 {
		best, bestObj := -1, math.Inf(1)
		for i, n := range a {
			if n == Unassigned || !m.onOverfullNode(a, i) {
				continue
			}
			a[i] = Unassigned
			if o := m.Objective(a); o < bestObj {
				best, bestObj = i, o
			}
			a[i] = n
		}
		a[best] = Unassigned
		changed++
	}
	for i := range a {
		if a[i] != Unassigned || !m.anyAllowed(i) {
			continue
		}
		bestN, bestObj := Unassigned, math.Inf(1)
		for n := range m.Problem.Nodes {
			if !m.allowed[i][n] {
				continue
			}
			a[i] = n
			if len(m.CapacityViolations(a)) == 0 {
				if o := m.Objective(a); o < bestObj {
					bestN, bestObj = n, o
				}
			}
		}
		a[i] = bestN
		if bestN != Unassigned {
			changed++
		}
	}
	return a, changed
}

func (m *Model) anyAllowed(i int) bool {
	for _, ok := range m.allowed[i] {
		if ok {
			return true
		}
	}
	return false
}

func (m *Model) onOverfullNode(a []int, i int) bool {
	n := a[i]
	for _, v := range m.CapacityViolations(a) {
		if len(v) > len(m.Problem.Nodes[n].Name) && v[:len(m.Problem.Nodes[n].Name)+1] == m.Problem.Nodes[n].Name+"/" {
			return true
		}
	}
	return false
}

// BruteForce enumerates every complete assignment that respects selectors and
// capacity and returns the cheapest one. ok=false if no complete assignment
// exists. Exponential: use only for small tests.
func (m *Model) BruteForce() (best []int, bestObj float64, ok bool) {
	P, N := len(m.Problem.Pods), len(m.Problem.Nodes)
	a := make([]int, P)
	used := make([][numRes]int64, N)
	bestObj = math.Inf(1)
	var rec func(i int)
	rec = func(i int) {
		if i == P {
			if o := m.Objective(a); o < bestObj {
				bestObj = o
				best = append([]int(nil), a...)
			}
			return
		}
		for n := 0; n < N; n++ {
			if !m.allowed[i][n] {
				continue
			}
			fits := true
			for r := 0; r < numRes; r++ {
				if used[n][r]+m.reqUnits[i][r] > m.capUnits[n][r] {
					fits = false
				}
			}
			if !fits {
				continue
			}
			for r := 0; r < numRes; r++ {
				used[n][r] += m.reqUnits[i][r]
			}
			a[i] = n
			rec(i + 1)
			for r := 0; r < numRes; r++ {
				used[n][r] -= m.reqUnits[i][r]
			}
		}
	}
	rec(0)
	return best, bestObj, best != nil
}

// SlackFor returns the slack bits that make every capacity constraint exact
// for a feasible assignment (used to check energy == objective).
func (e *Encoded) SlackFor(assign []int) []int8 {
	m := e.Model
	x := make([]int8, e.Q.N)
	for i, n := range assign {
		if n != Unassigned {
			x[e.VarOf[i][n]] = 1
		}
	}
	// residual per node/res, then greedy from the largest slack coefficient
	type key struct{ n, r int }
	res := map[key]int64{}
	for n := range m.Problem.Nodes {
		for r := 0; r < numRes; r++ {
			res[key{n, r}] = m.capUnits[n][r]
		}
	}
	for i, n := range assign {
		if n != Unassigned {
			for r := 0; r < numRes; r++ {
				res[key{n, r}] -= m.reqUnits[i][r]
			}
		}
	}
	for v := len(e.Vars) - 1; v >= 0; v-- {
		vr := e.Vars[v]
		if vr.Kind != VarSlack {
			continue
		}
		k := key{vr.Node, vr.Res}
		if res[k] >= vr.Coeff {
			x[v] = 1
			res[k] -= vr.Coeff
		}
	}
	return x
}

// Polish is a steepest-descent local search over feasible assignments: single
// pod moves and two-pod swaps, until no move lowers the objective. Unassigned
// pods stay unassigned unless a move places them. Returns the moves made.
func (m *Model) Polish(assign []int) ([]int, int) {
	a := append([]int(nil), assign...)
	moves := 0
	N := len(m.Problem.Nodes)
	for {
		cur := m.Objective(a)
		bestObj, bi, bn, bj, bm := cur-1e-12, -1, 0, -1, 0
		try := func() float64 {
			if len(m.CapacityViolations(a)) > 0 {
				return math.Inf(1)
			}
			return m.Objective(a)
		}
		for i := range a {
			if a[i] == Unassigned {
				continue
			}
			oi := a[i]
			for n := 0; n < N; n++ {
				if n == oi || !m.allowed[i][n] {
					continue
				}
				a[i] = n
				if o := try(); o < bestObj {
					bestObj, bi, bn, bj = o, i, n, -1
				}
				for j := i + 1; j < len(a); j++ {
					if a[j] != n || !m.allowed[j][oi] {
						continue
					}
					a[j] = oi
					if o := try(); o < bestObj {
						bestObj, bi, bn, bj, bm = o, i, n, j, oi
					}
					a[j] = n
				}
			}
			a[i] = oi
		}
		if bi < 0 {
			return a, moves
		}
		a[bi] = bn
		if bj >= 0 {
			a[bj] = bm
		}
		moves++
	}
}

// BestOf decodes every sample, repairs and polishes it, and returns the
// assignment that leaves the fewest pods unplaced and, among those, has the
// lowest objective (identical samples are processed once).
// This is the scheduler's post-processing; the raw best-energy sample is
// recorded separately so the solver itself can be judged.
func (e *Encoded) BestOf(samples [][]int8) (best []int, obj float64, moves int) {
	m := e.Model
	obj = math.Inf(1)
	seen := map[string]bool{}
	for _, x := range samples {
		k := string(func() []byte {
			b := make([]byte, len(x))
			for i, v := range x {
				b[i] = byte(v)
			}
			return b
		}())
		if seen[k] {
			continue
		}
		seen[k] = true
		d := e.Decode(x)
		a, mv := m.Repair(d.Assign)
		a, pm := m.Polish(a)
		o, ua, ub := m.Objective(a), unassigned(a), unassigned(best)
		if ua < ub || (ua == ub && o < obj-1e-12) {
			best, obj, moves = a, o, mv+pm
		}
	}
	return best, obj, moves
}

func unassigned(a []int) int {
	if a == nil {
		return math.MaxInt
	}
	c := 0
	for _, n := range a {
		if n == Unassigned {
			c++
		}
	}
	return c
}
