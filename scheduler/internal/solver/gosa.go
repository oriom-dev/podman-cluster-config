package solver

import (
	"context"
	"math"
	"math/rand"
	"time"

	"oriom.dev/annealing-scheduler/internal/qubo"
)

// GoSA is a plain single-spin-flip simulated annealer with a geometric β
// schedule, similar in spirit to neal. It needs no Python and is the fallback
// when the neal helper is not installed.
type GoSA struct{}

func (GoSA) Name() string { return "go-sa" }

type adj struct {
	j int
	c float64
}

func (GoSA) Solve(ctx context.Context, q *qubo.QUBO, p Params) (*Result, error) {
	if p.NumReads <= 0 {
		p.NumReads = 100
	}
	if p.NumSweeps <= 0 {
		p.NumSweeps = 1000
	}
	start := time.Now()
	nb := make([][]adj, q.N)
	for _, pr := range q.SortedPairs() { // sorted: same seed → same result
		c := q.Quad[pr]
		nb[pr.I] = append(nb[pr.I], adj{pr.J, c})
		nb[pr.J] = append(nb[pr.J], adj{pr.I, c})
	}
	// β range from the coefficient scale, as neal does: start where the
	// largest single flip is accepted with p≈0.5, end where the smallest is
	// rejected with p≈0.01.
	maxD, minD := 0.0, math.Inf(1)
	for i := 0; i < q.N; i++ {
		d := math.Abs(q.Linear[i])
		for _, a := range nb[i] {
			d += math.Abs(a.c)
		}
		maxD = math.Max(maxD, d)
		if q.Linear[i] != 0 {
			minD = math.Min(minD, math.Abs(q.Linear[i]))
		}
		for _, a := range nb[i] {
			minD = math.Min(minD, math.Abs(a.c))
		}
	}
	if maxD == 0 {
		maxD = 1
	}
	if math.IsInf(minD, 1) {
		minD = 1
	}
	b0, b1 := math.Log(2)/maxD, math.Log(100)/minD
	rng := rand.New(rand.NewSource(p.Seed))
	res := &Result{Solver: "go-sa", Params: p, NumReads: p.NumReads}
	bestE := math.Inf(1)
	x := make([]int8, q.N)
	field := make([]float64, q.N) // ΔE for flipping 0→1 given the others
	for read := 0; read < p.NumReads; read++ {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		for i := range x {
			x[i] = int8(rng.Intn(2))
		}
		for i := range field {
			field[i] = q.Linear[i]
			for _, a := range nb[i] {
				if x[a.j] != 0 {
					field[i] += a.c
				}
			}
		}
		for s := 0; s < p.NumSweeps; s++ {
			beta := b0 * math.Pow(b1/b0, float64(s)/float64(max(1, p.NumSweeps-1)))
			for i := 0; i < q.N; i++ {
				d := field[i]
				if x[i] != 0 {
					d = -d
				}
				if d <= 0 || rng.Float64() < math.Exp(-beta*d) {
					x[i] ^= 1
					sign := 1.0
					if x[i] == 0 {
						sign = -1
					}
					for _, a := range nb[i] {
						field[a.j] += sign * a.c
					}
				}
			}
		}
		e := q.Energy(x)
		res.Energies = append(res.Energies, e)
		res.Samples = append(res.Samples, append([]int8(nil), x...))
		if e < bestE {
			bestE = e
			res.Best = append(res.Best[:0], x...)
		}
	}
	res.WallTime = time.Since(start)
	res.SolverTime = res.WallTime
	return res, finish(q, res, bestE, true)
}
