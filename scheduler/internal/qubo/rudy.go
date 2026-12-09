package qubo

import (
	"bufio"
	"fmt"
	"io"
	"sort"
	"strconv"
	"strings"
)

// MaxCut is a weighted graph in rudy/G-set style: vertices 1..N, edges (u,v,w).
//
// Convention: for spins s ∈ {-1,+1}^N,
//
//	cut(s) = Σ_{edges} w·(1 − s_u·s_v)/2
//
// so maximizing the cut is the same as minimizing Σ w·s_u·s_v. We therefore
// write w = J (same sign) and, for the linear Ising term, add one auxiliary
// vertex A with edges (i, A, h_i): with s_A = +1, h_i·s_i = h_i·s_i·s_A.
// If the solver returns s_A = −1 we flip every spin (the cut is symmetric).
//
//	H_ising(s) = Offset + W_total − 2·cut(s)   (W_total = Σ w)
type MaxCut struct {
	N     int // includes the auxiliary vertex (it is always vertex N)
	Edges []Edge
	// Offset is H_ising − Σ w·s_u·s_v; kept so energies can be reconstructed.
	Offset float64
}

// Edge is one rudy line. U and V are 1-indexed.
type Edge struct {
	U, V int
	W    float64
}

// ToMaxCut builds the Max-Cut instance for an Ising model. The auxiliary vertex
// is N+1 (1-indexed) and is present even when every h_i is zero, so the file
// shape only depends on the QUBO size.
func (is *Ising) ToMaxCut() *MaxCut {
	mc := &MaxCut{N: is.N + 1, Offset: is.Offset}
	aux := is.N + 1
	for i, h := range is.H {
		if h != 0 {
			mc.Edges = append(mc.Edges, Edge{U: i + 1, V: aux, W: h})
		}
	}
	keys := make([]Pair, 0, len(is.J))
	for p := range is.J {
		keys = append(keys, p)
	}
	sortPairs(keys)
	for _, p := range keys {
		if w := is.J[p]; w != 0 {
			mc.Edges = append(mc.Edges, Edge{U: p.I + 1, V: p.J + 1, W: w})
		}
	}
	return mc
}

// TotalWeight is Σ w over all edges.
func (mc *MaxCut) TotalWeight() float64 {
	t := 0.0
	for _, e := range mc.Edges {
		t += e.W
	}
	return t
}

// Cut evaluates the cut value of spins (length N, entries ±1).
func (mc *MaxCut) Cut(s []int8) float64 {
	c := 0.0
	for _, e := range mc.Edges {
		if s[e.U-1] != s[e.V-1] {
			c += e.W
		}
	}
	return c
}

// IsingEnergy reconstructs H_ising from a Max-Cut spin vector (with aux).
func (mc *MaxCut) IsingEnergy(s []int8) float64 {
	return mc.Offset + mc.TotalWeight() - 2*mc.Cut(s)
}

// Write emits the rudy text: "n m" then "u v w" per edge. sign multiplies
// every weight (+1 for the convention above; −1 for a solver that maximizes
// Σ w·s_u·s_v instead of the cut).
func (mc *MaxCut) Write(w io.Writer, sign float64) error {
	bw := bufio.NewWriter(w)
	fmt.Fprintf(bw, "%d %d\n", mc.N, len(mc.Edges))
	for _, e := range mc.Edges {
		fmt.Fprintf(bw, "%d %d %s\n", e.U, e.V, strconv.FormatFloat(sign*e.W, 'g', -1, 64))
	}
	return bw.Flush()
}

// ReadMaxCut parses a rudy file (used by tests and by the fake CLI).
func ReadMaxCut(r io.Reader) (*MaxCut, error) {
	sc := bufio.NewScanner(r)
	mc := &MaxCut{}
	m := -1
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		f := strings.Fields(line)
		if m < 0 {
			if len(f) != 2 {
				return nil, fmt.Errorf("rudy header: want \"n m\", got %q", line)
			}
			n, err1 := strconv.Atoi(f[0])
			mm, err2 := strconv.Atoi(f[1])
			if err1 != nil || err2 != nil {
				return nil, fmt.Errorf("rudy header %q", line)
			}
			mc.N, m = n, mm
			continue
		}
		if len(f) != 3 {
			return nil, fmt.Errorf("rudy edge: want \"u v w\", got %q", line)
		}
		u, err1 := strconv.Atoi(f[0])
		v, err2 := strconv.Atoi(f[1])
		wt, err3 := strconv.ParseFloat(f[2], 64)
		if err1 != nil || err2 != nil || err3 != nil || u < 1 || v < 1 || u > mc.N || v > mc.N {
			return nil, fmt.Errorf("rudy edge %q", line)
		}
		mc.Edges = append(mc.Edges, Edge{U: u, V: v, W: wt})
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if m < 0 {
		return nil, fmt.Errorf("rudy: empty file")
	}
	if len(mc.Edges) != m {
		return nil, fmt.Errorf("rudy: header says %d edges, read %d", m, len(mc.Edges))
	}
	return mc, nil
}

// ReadSpins parses a solver result: whitespace-separated values, '#' comments
// ignored. Values may be ±1 spins or 0/1 partition labels (0 → −1). If the
// file holds more than one solution (one per line), the first one is used.
// The lab's output format is not fixed yet; this accepts both obvious forms.
func ReadSpins(r io.Reader, n int) ([]int8, error) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 1<<20), 1<<26)
	var vals []int
	for sc.Scan() && len(vals) < n {
		line := sc.Text()
		if i := strings.IndexByte(line, '#'); i >= 0 {
			line = line[:i]
		}
		for _, tok := range strings.Fields(line) {
			v, err := strconv.Atoi(tok)
			if err != nil {
				return nil, fmt.Errorf("spin value %q: %w", tok, err)
			}
			vals = append(vals, v)
		}
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if len(vals) < n {
		return nil, fmt.Errorf("want %d spins, got %d", n, len(vals))
	}
	vals = vals[:n]
	zeroOne := true
	for _, v := range vals {
		if v != 0 && v != 1 {
			zeroOne = false
		}
	}
	s := make([]int8, n)
	for i, v := range vals {
		switch {
		case zeroOne && v == 0, v == -1:
			s[i] = -1
		case v == 1:
			s[i] = 1
		default:
			return nil, fmt.Errorf("spin %d: value %d is not ±1 or 0/1", i, v)
		}
	}
	return s, nil
}

// FromMaxCutSpins removes the auxiliary spin (the last one), flipping the
// whole vector first if the auxiliary spin is −1, and returns QUBO bits.
func FromMaxCutSpins(s []int8) []int8 {
	n := len(s) - 1
	out := make([]int8, n)
	flip := s[n] < 0
	for i := 0; i < n; i++ {
		v := s[i]
		if flip {
			v = -v
		}
		out[i] = v
	}
	return SpinsToBits(out)
}

func sortPairs(ps []Pair) {
	sort.Slice(ps, func(a, b int) bool {
		if ps[a].I != ps[b].I {
			return ps[a].I < ps[b].I
		}
		return ps[a].J < ps[b].J
	})
}
