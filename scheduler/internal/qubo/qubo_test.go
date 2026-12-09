package qubo

import (
	"bytes"
	"math"
	"math/rand"
	"strings"
	"testing"
)

func randomQUBO(rng *rand.Rand, n int) *QUBO {
	q := New(n)
	q.Offset = rng.NormFloat64()
	for i := 0; i < n; i++ {
		q.AddLinear(i, rng.NormFloat64()*3)
		for j := i + 1; j < n; j++ {
			if rng.Float64() < 0.5 {
				q.AddQuad(i, j, rng.NormFloat64()*2)
			}
		}
	}
	return q
}

func allBits(n int, f func(x []int8)) {
	x := make([]int8, n)
	for m := 0; m < 1<<n; m++ {
		for i := range x {
			x[i] = int8(m >> i & 1)
		}
		f(x)
	}
}

func near(a, b float64) bool { return math.Abs(a-b) <= 1e-9*math.Max(1, math.Abs(a)) }

func TestIsingMatchesQUBO(t *testing.T) {
	rng := rand.New(rand.NewSource(1))
	for trial := 0; trial < 20; trial++ {
		q := randomQUBO(rng, 7)
		is := q.ToIsing()
		allBits(q.N, func(x []int8) {
			if e, h := q.Energy(x), is.Energy(BitsToSpins(x)); !near(e, h) {
				t.Fatalf("x=%v: qubo %v ising %v", x, e, h)
			}
		})
	}
}

func TestAddSquared(t *testing.T) {
	q := New(3)
	q.AddSquared(2, -1.5, []int{0, 1, 2}, []float64{1, 2, 3})
	allBits(3, func(x []int8) {
		v := -1.5 + float64(x[0]) + 2*float64(x[1]) + 3*float64(x[2])
		if !near(q.Energy(x), 2*v*v) {
			t.Fatalf("x=%v: got %v want %v", x, q.Energy(x), 2*v*v)
		}
	})
}

// Every QUBO vector maps to two Max-Cut vectors (aux = ±1, the second the
// global flip of the first); both must give back the QUBO energy and decode to
// the same bits.
func TestMaxCutRoundTrip(t *testing.T) {
	rng := rand.New(rand.NewSource(2))
	for trial := 0; trial < 20; trial++ {
		q := randomQUBO(rng, 6)
		mc := q.ToIsing().ToMaxCut()
		if mc.N != q.N+1 {
			t.Fatalf("N = %d, want %d", mc.N, q.N+1)
		}
		var buf bytes.Buffer
		if err := mc.Write(&buf, 1); err != nil {
			t.Fatal(err)
		}
		back, err := ReadMaxCut(&buf)
		if err != nil {
			t.Fatal(err)
		}
		if len(back.Edges) != len(mc.Edges) {
			t.Fatalf("read %d edges, wrote %d", len(back.Edges), len(mc.Edges))
		}
		back.Offset = mc.Offset // the file has no offset; the caller keeps it
		allBits(q.N, func(x []int8) {
			s := append(BitsToSpins(x), 1)
			flipped := make([]int8, len(s))
			for i, v := range s {
				flipped[i] = -v
			}
			for _, spins := range [][]int8{s, flipped} {
				if e := back.IsingEnergy(spins); !near(e, q.Energy(x)) {
					t.Fatalf("x=%v spins=%v: maxcut energy %v, qubo %v", x, spins, e, q.Energy(x))
				}
				got := FromMaxCutSpins(spins)
				for i := range x {
					if got[i] != x[i] {
						t.Fatalf("decode %v → %v, want %v", spins, got, x)
					}
				}
			}
		})
	}
}

// The maximum cut is the QUBO minimum.
func TestMaxCutOptimumIsQUBOOptimum(t *testing.T) {
	rng := rand.New(rand.NewSource(3))
	q := randomQUBO(rng, 8)
	mc := q.ToIsing().ToMaxCut()
	bestQ := math.Inf(1)
	allBits(q.N, func(x []int8) { bestQ = math.Min(bestQ, q.Energy(x)) })
	bestCut := math.Inf(-1)
	var arg []int8
	allBits(mc.N, func(b []int8) {
		if c := mc.Cut(BitsToSpins(b)); c > bestCut {
			bestCut = c
			arg = BitsToSpins(b)
		}
	})
	if e := q.Energy(FromMaxCutSpins(arg)); !near(e, bestQ) {
		t.Fatalf("max cut decodes to energy %v, QUBO min is %v", e, bestQ)
	}
}

func TestRudyFormat(t *testing.T) {
	q := New(2)
	q.AddLinear(0, 2)  // h0 = 2/2 = 1
	q.AddQuad(0, 1, 4) // J01 = 1; h0 += 1, h1 += 1
	var buf bytes.Buffer
	if err := q.ToIsing().ToMaxCut().Write(&buf, 1); err != nil {
		t.Fatal(err)
	}
	want := "3 3\n1 3 2\n2 3 1\n1 2 1\n"
	if buf.String() != want {
		t.Fatalf("got\n%s\nwant\n%s", buf.String(), want)
	}
	buf.Reset()
	_ = q.ToIsing().ToMaxCut().Write(&buf, -1)
	if !strings.Contains(buf.String(), "1 2 -1\n") {
		t.Fatalf("sign −1 not applied:\n%s", buf.String())
	}
}

func TestReadSpins(t *testing.T) {
	cases := []struct {
		in   string
		want []int8
	}{
		{"1 -1 1\n", []int8{1, -1, 1}},
		{"# best\n1\n-1\n1\n", []int8{1, -1, 1}},
		{"1 0 1", []int8{1, -1, 1}},
		{"-1 1 -1 # energy -3\n1 1 1\n", []int8{-1, 1, -1}},
	}
	for _, c := range cases {
		got, err := ReadSpins(strings.NewReader(c.in), 3)
		if err != nil {
			t.Fatalf("%q: %v", c.in, err)
		}
		for i := range got {
			if got[i] != c.want[i] {
				t.Fatalf("%q: got %v want %v", c.in, got, c.want)
			}
		}
	}
	for _, bad := range []string{"1 2 1", "1 1", "a b c"} {
		if _, err := ReadSpins(strings.NewReader(bad), 3); err == nil {
			t.Fatalf("%q: want error", bad)
		}
	}
}

func TestStats(t *testing.T) {
	q := New(3)
	q.AddLinear(0, -10)
	q.AddLinear(1, 0.5)
	q.AddQuad(0, 2, 100)
	st := q.ComputeStats()
	if st.NumLinear != 2 || st.NumQuadratic != 1 || !near(st.DynamicRange, 200) {
		t.Fatalf("%+v", st)
	}
	if st.Linear.Hist.Lo != -1 || len(st.Linear.Hist.Counts) != 3 {
		t.Fatalf("hist %+v", st.Linear.Hist)
	}
}
