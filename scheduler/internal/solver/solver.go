// Package solver is the swappable back end: anything that takes a QUBO and
// returns low-energy bit vectors.
package solver

import (
	"context"
	"fmt"
	"math"
	"time"

	"oriom.dev/annealing-scheduler/internal/qubo"
)

// Params are the knobs every annealer understands. Zero means "solver default".
type Params struct {
	NumReads  int   `json:"num_reads"`
	NumSweeps int   `json:"num_sweeps"`
	Seed      int64 `json:"seed"`
}

// Result of one Solve call.
type Result struct {
	Solver     string    `json:"solver"`
	Params     Params    `json:"params"`
	Best       []int8    `json:"best"`        // QUBO bits, len = q.N
	BestEnergy float64   `json:"best_energy"` // recomputed in Go with q.Energy
	Energies   []float64 `json:"energies"`    // one per read, as reported (QUBO scale)
	NumReads   int       `json:"num_reads"`
	// Samples holds every read (QUBO bits) when the back end returns them;
	// the scheduler post-processes all of them, not only the best.
	Samples [][]int8 `json:"-"`
	// WallTime is measured around the whole call (process start, file I/O).
	WallTime time.Duration `json:"wall_time_ns"`
	// SolverTime is what the back end reports for sampling alone (0 if unknown).
	SolverTime time.Duration `json:"solver_time_ns"`
}

// Solver minimizes a QUBO.
type Solver interface {
	Name() string
	Solve(ctx context.Context, q *qubo.QUBO, p Params) (*Result, error)
}

// finish fills BestEnergy from q so every back end is compared on one scale,
// and checks the reported energy when there is one.
func finish(q *qubo.QUBO, r *Result, reported float64, haveReported bool) error {
	if len(r.Best) != q.N {
		return fmt.Errorf("%s: solution has %d bits, QUBO has %d", r.Solver, len(r.Best), q.N)
	}
	r.BestEnergy = q.Energy(r.Best)
	if haveReported {
		tol := 1e-6 * math.Max(1, math.Abs(r.BestEnergy))
		if math.Abs(reported-r.BestEnergy) > tol {
			return fmt.Errorf("%s: reported energy %v but recomputed %v", r.Solver, reported, r.BestEnergy)
		}
	}
	return nil
}

// Exhaustive tries all 2^N vectors. For tests only (N ≤ 26).
type Exhaustive struct{}

func (Exhaustive) Name() string { return "exhaustive" }

func (Exhaustive) Solve(ctx context.Context, q *qubo.QUBO, p Params) (*Result, error) {
	if q.N > 26 {
		return nil, fmt.Errorf("exhaustive: %d variables is too many", q.N)
	}
	start := time.Now()
	x := make([]int8, q.N)
	best := make([]int8, q.N)
	bestE := math.Inf(1)
	for mask := uint64(0); mask < 1<<q.N; mask++ {
		if mask&0xffff == 0 && ctx.Err() != nil {
			return nil, ctx.Err()
		}
		for i := range x {
			x[i] = int8(mask >> i & 1)
		}
		if e := q.Energy(x); e < bestE {
			bestE = e
			copy(best, x)
		}
	}
	r := &Result{Solver: "exhaustive", Params: p, Best: best, Energies: []float64{bestE}, NumReads: 1, WallTime: time.Since(start)}
	r.SolverTime = r.WallTime
	return r, finish(q, r, bestE, true)
}
