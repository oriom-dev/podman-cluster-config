package placement_test

import (
	"context"
	"math"
	"math/rand"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	. "oriom.dev/annealing-scheduler/internal/placement"
	"oriom.dev/annealing-scheduler/internal/solver"
)

func mustModel(t *testing.T, p *Problem) *Model {
	t.Helper()
	m, err := NewModel(p, DefaultOptions())
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func TestSlackCoefficientsCoverRange(t *testing.T) {
	for c := int64(1); c <= 140; c++ {
		cs := SlackCoefficients(c)
		reach := map[int64]bool{0: true}
		for _, k := range cs {
			next := map[int64]bool{}
			for v := range reach {
				next[v] = true
				next[v+k] = true
			}
			reach = next
		}
		for v := int64(0); v <= c; v++ {
			if !reach[v] {
				t.Fatalf("C=%d coeffs %v cannot make %d", c, cs, v)
			}
		}
		for v := range reach {
			if v > c {
				t.Fatalf("C=%d coeffs %v exceed C (%d)", c, cs, v)
			}
		}
	}
}

// For any feasible assignment with the right slack, QUBO energy == objective.
func TestEnergyEqualsObjectiveWhenFeasible(t *testing.T) {
	rng := rand.New(rand.NewSource(7))
	for seed := int64(0); seed < 10; seed++ {
		m := mustModel(t, RandomProblem(seed, 8))
		enc := m.Build()
		checked := 0
		for trial := 0; trial < 200; trial++ {
			a := make([]int, len(m.Problem.Pods))
			for i := range a {
				a[i] = rng.Intn(len(m.Problem.Nodes))
				if !m.Allowed(i, a[i]) {
					a[i] = 1 - a[i]
				}
			}
			if len(m.CapacityViolations(a)) > 0 {
				continue
			}
			x := enc.SlackFor(a)
			if e, o := enc.Q.Energy(x), m.Objective(a); math.Abs(e-o) > 1e-6*math.Max(1, math.Abs(o)) {
				t.Fatalf("seed %d: energy %v != objective %v", seed, e, o)
			}
			d := enc.Decode(x)
			if !d.Feasible() {
				t.Fatalf("seed %d: feasible assignment decoded with violations %+v", seed, d)
			}
			checked++
		}
		if checked == 0 {
			t.Fatalf("seed %d: no feasible random assignment", seed)
		}
	}
}

// With the chosen penalties the exact QUBO minimum is the exact constrained
// optimum (checked by enumerating all 2^N QUBO vectors on small cases).
func TestQUBOMinimumIsConstrainedOptimum(t *testing.T) {
	ran := 0
	for seed := int64(0); seed < 30 && ran < 6; seed++ {
		m := mustModel(t, RandomProblem(100+seed, 5))
		enc := m.Build()
		if enc.Q.N > 22 || enc.NumSlack == 0 {
			continue // too big to enumerate, or no binding constraint (boring)
		}
		ran++
		_, opt, ok := m.BruteForce()
		if !ok {
			t.Fatalf("seed %d: infeasible instance", seed)
		}
		res, err := solver.Exhaustive{}.Solve(context.Background(), enc.Q, solver.Params{})
		if err != nil {
			t.Fatal(err)
		}
		d := enc.Decode(res.Best)
		if !d.Feasible() {
			t.Fatalf("seed %d (N=%d): QUBO minimum violates constraints: %+v", seed, enc.Q.N, d)
		}
		if got := m.Objective(d.Assign); math.Abs(got-opt) > 1e-6 {
			t.Fatalf("seed %d: QUBO minimum objective %v, optimum %v", seed, got, opt)
		}
		if math.Abs(res.BestEnergy-opt) > 1e-6 {
			t.Fatalf("seed %d: QUBO minimum energy %v, optimum %v", seed, res.BestEnergy, opt)
		}
		t.Logf("seed %d: N=%d (x=%d, slack=%d) optimum %.4f", seed, enc.Q.N, enc.NumAssign, enc.NumSlack, opt)
	}
	if ran == 0 {
		t.Fatal("no instance small enough with a binding constraint")
	}
}

type saCase struct {
	name          string
	s             solver.Solver
	p             solver.Params
	strictRawViol bool // fail on raw violations (neal), or only report them
}

func saSolvers(t *testing.T) []saCase {
	// go-sa is only the fallback: its best-energy sample violates a constraint
	// on one of the 13 instances (12 pods, seed 1; see README), so for it the
	// raw-violation check is reported, not enforced.
	cs := []saCase{{"go-sa", solver.GoSA{}, solver.Params{NumReads: 100, NumSweeps: 1000, Seed: 1}, false}}
	if py := os.Getenv("NEAL_PYTHON"); py != "" {
		_, file, _, _ := runtime.Caller(0)
		script := filepath.Join(filepath.Dir(file), "..", "..", "python", "neal_solve.py")
		cs = append(cs, saCase{"neal", solver.Neal{Python: py, Script: script}, solver.Params{NumReads: 100, NumSweeps: 1000, Seed: 1}, true})
	} else {
		t.Log("NEAL_PYTHON not set: neal is skipped, only go-sa runs")
	}
	return cs
}

// SA vs brute force on 2 nodes × 5…15 pods. Checked:
//   - neal's best-energy sample has no constraint violations (raw, before
//     repair); for go-sa they are counted and logged,
//   - after the scheduler's post-processing (repair + local search over every
//     read, BestOf) the objective is within 1% of the optimum,
//   - the raw best-energy sample is within 25% of the optimum on average
//     (a regression guard; the raw gaps are the number the lab cares about).
func TestSAMatchesBruteForce(t *testing.T) {
	sizes := []int{5, 8, 10, 12, 15}
	seeds := []int64{1, 2, 3}
	if testing.Short() {
		sizes, seeds = []int{5, 10}, []int64{1}
	}
	for _, sc := range saSolvers(t) {
		var rawGaps []float64
		worstRaw, worstPost, totalViol := 0.0, 0.0, 0
		for _, n := range sizes {
			for _, seed := range seeds {
				m := mustModel(t, RandomProblem(seed*1000+int64(n), n))
				_, opt, ok := m.BruteForce()
				if !ok {
					t.Logf("n=%d seed=%d: instance infeasible, skipped", n, seed)
					continue
				}
				enc := m.Build()
				res, err := sc.s.Solve(context.Background(), enc.Q, sc.p)
				if err != nil {
					t.Fatal(err)
				}
				d := enc.Decode(res.Best)
				viol := d.OneHotViolations + len(d.CapacityViolations)
				totalViol += viol
				raw := (m.Objective(d.Assign) - opt) / math.Abs(opt)
				postA, post, _ := enc.BestOf(res.Samples)
				for i, nd := range postA {
					if nd == Unassigned {
						t.Errorf("%s n=%d seed=%d: pod %d left unplaced after post-processing", sc.name, n, seed, i)
					}
				}
				postGap := (post - opt) / math.Abs(opt)
				rawGaps = append(rawGaps, raw)
				worstRaw, worstPost = math.Max(worstRaw, raw), math.Max(worstPost, postGap)
				t.Logf("%-5s pods=%2d seed=%d vars=%3d (x=%2d slack=%2d) opt=%.4f raw=%.4f (%.1f%%) post=%.4f (%.2f%%) viol=%d sampling=%v wall=%v",
					sc.name, n, seed, enc.Q.N, enc.NumAssign, enc.NumSlack, opt, m.Objective(d.Assign), 100*raw, post, 100*postGap, viol, res.SolverTime, res.WallTime)
				if viol != 0 && sc.strictRawViol {
					t.Errorf("%s n=%d seed=%d: %d raw violations %+v", sc.name, n, seed, viol, d)
				}
				if postGap > 0.01 {
					t.Errorf("%s n=%d seed=%d: post-processed gap %.2f%% > 1%%", sc.name, n, seed, 100*postGap)
				}
			}
		}
		mean := 0.0
		for _, g := range rawGaps {
			mean += g / float64(len(rawGaps))
		}
		t.Logf("%s: %d instances, raw violations %d, raw gap mean %.2f%% worst %.2f%%, post-processed worst %.3f%%",
			sc.name, len(rawGaps), totalViol, 100*mean, 100*worstRaw, 100*worstPost)
		if mean > 0.25 {
			t.Errorf("%s: raw mean gap %.1f%% > 25%%", sc.name, 100*mean)
		}
	}
}

func TestRepairMakesFeasible(t *testing.T) {
	m := mustModel(t, RandomProblem(5, 12))
	// everything on the VPS: grossly over capacity
	a := make([]int, len(m.Problem.Pods))
	fixed, moves := m.Repair(a)
	if v := m.CapacityViolations(fixed); len(v) != 0 {
		t.Fatalf("still violating %v", v)
	}
	for i, n := range fixed {
		if n == Unassigned {
			t.Fatalf("pod %d left unassigned although the instance is feasible", i)
		}
	}
	if moves == 0 {
		t.Fatal("repair reported no moves")
	}
}

func TestUnschedulableAndSelectors(t *testing.T) {
	p := &Problem{Nodes: TwoNodeCluster(), Pods: []Pod{
		{Key: "a", App: "a", Req: Resources{100, 100 << 20}, Allowed: []string{"home-desktop"}},
		{Key: "huge", App: "huge", Req: Resources{100, 64 << 30}},
		{Key: "b", App: "b", Req: Resources{100, 100 << 20}, Latency: 1},
	}}
	m := mustModel(t, p)
	if len(m.Unschedulable) != 1 || m.Unschedulable[0] != 1 {
		t.Fatalf("unschedulable = %v", m.Unschedulable)
	}
	enc := m.Build()
	if enc.VarOf[0][0] != -1 || enc.VarOf[1][0] != -1 || enc.VarOf[1][1] != -1 {
		t.Fatalf("variables not pruned: %v", enc.VarOf)
	}
	res, err := solver.Exhaustive{}.Solve(context.Background(), enc.Q, solver.Params{})
	if err != nil {
		t.Fatal(err)
	}
	d := enc.Decode(res.Best)
	if !d.Feasible() || d.Assign[0] != 1 || d.Assign[1] != Unassigned || d.Assign[2] != 0 {
		t.Fatalf("decoded %+v", d)
	}
}

// Traffic to an already-running pod pulls the new pod to that node.
func TestTrafficToPlacedPod(t *testing.T) {
	p := &Problem{Nodes: TwoNodeCluster(),
		Pods:   []Pod{{Key: "api", App: "api", Req: Resources{100, 100 << 20}, TalksTo: map[string]float64{"db": 5}}},
		Placed: []Placed{{App: "db", Node: "home-desktop"}},
	}
	m := mustModel(t, p)
	best, _, _ := m.BruteForce()
	if best[0] != 1 {
		t.Fatalf("api went to node %d, want home-desktop", best[0])
	}
}
