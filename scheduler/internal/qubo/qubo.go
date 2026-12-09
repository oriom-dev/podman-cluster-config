// Package qubo holds a sparse QUBO, its Ising form, and the rudy/G-set
// Max-Cut file format used by the lab's CLI solvers.
package qubo

import (
	"fmt"
	"math"
	"sort"
)

// Pair is an unordered variable pair, always stored with I < J.
type Pair struct{ I, J int }

func pairOf(i, j int) Pair {
	if i > j {
		i, j = j, i
	}
	return Pair{i, j}
}

// QUBO is E(x) = Offset + Σ Linear[i]·x_i + Σ_{i<j} Quad[{i,j}]·x_i·x_j, x ∈ {0,1}.
type QUBO struct {
	N      int
	Linear []float64
	Quad   map[Pair]float64
	Offset float64
	// Names is optional and only used for records and debugging.
	Names []string
}

// New returns an empty QUBO over n variables.
func New(n int) *QUBO {
	return &QUBO{N: n, Linear: make([]float64, n), Quad: map[Pair]float64{}, Names: make([]string, n)}
}

// AddVar appends a variable and returns its index.
func (q *QUBO) AddVar(name string) int {
	q.Linear = append(q.Linear, 0)
	q.Names = append(q.Names, name)
	q.N++
	return q.N - 1
}

// AddLinear adds c·x_i.
func (q *QUBO) AddLinear(i int, c float64) { q.Linear[i] += c }

// AddQuad adds c·x_i·x_j. For i == j it becomes a linear term (x² = x).
func (q *QUBO) AddQuad(i, j int, c float64) {
	if c == 0 {
		return
	}
	if i == j {
		q.Linear[i] += c
		return
	}
	p := pairOf(i, j)
	q.Quad[p] += c
	if q.Quad[p] == 0 {
		delete(q.Quad, p)
	}
}

// AddSquared adds w·(c + Σ a_k·x_k)², expanding it into the QUBO.
func (q *QUBO) AddSquared(w float64, c float64, idx []int, a []float64) {
	q.Offset += w * c * c
	for k := range idx {
		// x² = x, so the square of a single term is linear.
		q.Linear[idx[k]] += w * (a[k]*a[k] + 2*c*a[k])
		for l := k + 1; l < len(idx); l++ {
			q.AddQuad(idx[k], idx[l], 2*w*a[k]*a[l])
		}
	}
}

// Energy evaluates the QUBO at x.
func (q *QUBO) Energy(x []int8) float64 {
	e := q.Offset
	for i, c := range q.Linear {
		if x[i] != 0 {
			e += c
		}
	}
	for p, c := range q.Quad {
		if x[p.I] != 0 && x[p.J] != 0 {
			e += c
		}
	}
	return e
}

// SortedPairs returns the quadratic keys in a stable order.
func (q *QUBO) SortedPairs() []Pair {
	ps := make([]Pair, 0, len(q.Quad))
	for p := range q.Quad {
		ps = append(ps, p)
	}
	sort.Slice(ps, func(a, b int) bool {
		if ps[a].I != ps[b].I {
			return ps[a].I < ps[b].I
		}
		return ps[a].J < ps[b].J
	})
	return ps
}

// Ising is H(s) = Offset + Σ H[i]·s_i + Σ_{i<j} J[{i,j}]·s_i·s_j, s ∈ {-1,+1}.
type Ising struct {
	N      int
	H      []float64
	J      map[Pair]float64
	Offset float64
}

// ToIsing converts with x = (1+s)/2. The energies agree exactly.
func (q *QUBO) ToIsing() *Ising {
	is := &Ising{N: q.N, H: make([]float64, q.N), J: map[Pair]float64{}, Offset: q.Offset}
	for i, c := range q.Linear {
		is.H[i] += c / 2
		is.Offset += c / 2
	}
	for p, c := range q.Quad {
		is.J[p] += c / 4
		is.H[p.I] += c / 4
		is.H[p.J] += c / 4
		is.Offset += c / 4
	}
	return is
}

// Energy evaluates the Ising model at s.
func (is *Ising) Energy(s []int8) float64 {
	e := is.Offset
	for i, h := range is.H {
		e += h * float64(s[i])
	}
	for p, j := range is.J {
		e += j * float64(s[p.I]) * float64(s[p.J])
	}
	return e
}

// SpinsToBits maps s ∈ {-1,+1} to x ∈ {0,1}.
func SpinsToBits(s []int8) []int8 {
	x := make([]int8, len(s))
	for i, v := range s {
		if v > 0 {
			x[i] = 1
		}
	}
	return x
}

// BitsToSpins maps x ∈ {0,1} to s ∈ {-1,+1}.
func BitsToSpins(x []int8) []int8 {
	s := make([]int8, len(x))
	for i, v := range x {
		if v != 0 {
			s[i] = 1
		} else {
			s[i] = -1
		}
	}
	return s
}

// Stats summarizes coefficient magnitudes for the lab records.
type Stats struct {
	NumVars       int          `json:"num_vars"`
	NumLinear     int          `json:"num_linear_nonzero"`
	NumQuadratic  int          `json:"num_quadratic_nonzero"`
	Density       float64      `json:"density"`
	Linear        Distribution `json:"linear"`
	Quadratic     Distribution `json:"quadratic"`
	DynamicRange  float64      `json:"dynamic_range"` // max|c| / min nonzero |c| over all coefficients
	DynamicRangeB float64      `json:"dynamic_range_bits"`
}

// Distribution of coefficient values.
type Distribution struct {
	Count  int       `json:"count"`
	Min    float64   `json:"min"`
	Max    float64   `json:"max"`
	Mean   float64   `json:"mean"`
	Std    float64   `json:"std"`
	AbsP50 float64   `json:"abs_p50"`
	AbsP90 float64   `json:"abs_p90"`
	AbsMax float64   `json:"abs_max"`
	Hist   Histogram `json:"hist_log10_abs"`
}

// Histogram over log10|c| with unit-width bins.
type Histogram struct {
	Lo     int   `json:"lo_exp"` // bin k covers [10^(Lo+k), 10^(Lo+k+1))
	Counts []int `json:"counts"`
}

func distribution(vals []float64) Distribution {
	d := Distribution{Count: len(vals)}
	if len(vals) == 0 {
		return d
	}
	d.Min, d.Max = math.Inf(1), math.Inf(-1)
	abs := make([]float64, len(vals))
	sum := 0.0
	for i, v := range vals {
		d.Min = math.Min(d.Min, v)
		d.Max = math.Max(d.Max, v)
		sum += v
		abs[i] = math.Abs(v)
	}
	d.Mean = sum / float64(len(vals))
	ss := 0.0
	for _, v := range vals {
		ss += (v - d.Mean) * (v - d.Mean)
	}
	d.Std = math.Sqrt(ss / float64(len(vals)))
	sort.Float64s(abs)
	d.AbsP50 = abs[len(abs)/2]
	d.AbsP90 = abs[(len(abs)*9)/10]
	d.AbsMax = abs[len(abs)-1]
	lo, hi := math.MaxInt, math.MinInt
	exps := make([]int, len(abs))
	for i, a := range abs {
		exps[i] = int(math.Floor(math.Log10(a)))
		lo = min(lo, exps[i])
		hi = max(hi, exps[i])
	}
	d.Hist = Histogram{Lo: lo, Counts: make([]int, hi-lo+1)}
	for _, e := range exps {
		d.Hist.Counts[e-lo]++
	}
	return d
}

// ComputeStats returns the coefficient statistics of q.
func (q *QUBO) ComputeStats() Stats {
	var lin, quad []float64
	for _, c := range q.Linear {
		if c != 0 {
			lin = append(lin, c)
		}
	}
	for _, p := range q.SortedPairs() {
		quad = append(quad, q.Quad[p])
	}
	st := Stats{NumVars: q.N, NumLinear: len(lin), NumQuadratic: len(quad),
		Linear: distribution(lin), Quadratic: distribution(quad)}
	if q.N > 1 {
		st.Density = float64(len(quad)) / float64(q.N*(q.N-1)/2)
	}
	minAbs, maxAbs := math.Inf(1), 0.0
	for _, v := range append(lin, quad...) {
		minAbs = math.Min(minAbs, math.Abs(v))
		maxAbs = math.Max(maxAbs, math.Abs(v))
	}
	if maxAbs > 0 {
		st.DynamicRange = maxAbs / minAbs
		st.DynamicRangeB = math.Log2(st.DynamicRange)
	}
	return st
}

func (p Pair) String() string { return fmt.Sprintf("(%d,%d)", p.I, p.J) }
