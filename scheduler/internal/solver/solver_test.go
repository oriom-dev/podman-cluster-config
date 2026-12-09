package solver

import (
	"context"
	"fmt"
	"math"
	"math/rand"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"oriom.dev/annealing-scheduler/internal/qubo"
)

func randomQUBO(seed int64, n int) *qubo.QUBO {
	rng := rand.New(rand.NewSource(seed))
	q := qubo.New(n)
	q.Offset = 3
	for i := 0; i < n; i++ {
		q.AddLinear(i, rng.NormFloat64()*2)
		for j := i + 1; j < n; j++ {
			if rng.Float64() < 0.6 {
				q.AddQuad(i, j, rng.NormFloat64())
			}
		}
	}
	return q
}

func optimum(t *testing.T, q *qubo.QUBO) float64 {
	r, err := Exhaustive{}.Solve(context.Background(), q, Params{})
	if err != nil {
		t.Fatal(err)
	}
	return r.BestEnergy
}

func TestGoSAFindsOptimum(t *testing.T) {
	for seed := int64(0); seed < 5; seed++ {
		q := randomQUBO(seed, 14)
		r, err := GoSA{}.Solve(context.Background(), q, Params{NumReads: 50, NumSweeps: 500, Seed: seed})
		if err != nil {
			t.Fatal(err)
		}
		if opt := optimum(t, q); math.Abs(r.BestEnergy-opt) > 1e-9 {
			t.Fatalf("seed %d: go-sa %v, optimum %v", seed, r.BestEnergy, opt)
		}
		if len(r.Samples) != 50 || len(r.Energies) != 50 {
			t.Fatalf("samples %d energies %d", len(r.Samples), len(r.Energies))
		}
	}
}

func TestNeal(t *testing.T) {
	py := os.Getenv("NEAL_PYTHON")
	if py == "" {
		t.Skip("NEAL_PYTHON not set")
	}
	_, file, _, _ := runtime.Caller(0)
	s := Neal{Python: py, Script: filepath.Join(filepath.Dir(file), "..", "..", "python", "neal_solve.py"), TmpDir: t.TempDir()}
	q := randomQUBO(42, 14)
	r, err := s.Solve(context.Background(), q, Params{NumReads: 50, NumSweeps: 500, Seed: 7})
	if err != nil {
		t.Fatal(err)
	}
	if opt := optimum(t, q); math.Abs(r.BestEnergy-opt) > 1e-9 {
		t.Fatalf("neal %v, optimum %v", r.BestEnergy, opt)
	}
	if r.NumReads != 50 || r.SolverTime <= 0 {
		t.Fatalf("reads %d sampling %v", r.NumReads, r.SolverTime)
	}
}

// The lab CLI is replaced by this test binary itself (the os/exec helper
// process pattern): it reads the rudy file, finds the maximum cut by brute
// force, and writes the spins in the requested style. Running the real
// LabCLI code path end to end checks the writer, the conversion, the
// auxiliary spin and the reader together.
func TestHelperLabCLI(t *testing.T) {
	if os.Getenv("FAKE_LAB_CLI") != "1" {
		return
	}
	args := os.Args
	for i, a := range args {
		if a == "--" {
			args = args[i+1:]
			break
		}
	}
	// args: style input [output]
	style, in := args[0], args[1]
	f, err := os.Open(in)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(3)
	}
	mc, err := qubo.ReadMaxCut(f)
	f.Close()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(3)
	}
	best, bestCut := make([]int8, mc.N), math.Inf(-1)
	s := make([]int8, mc.N)
	for m := 0; m < 1<<mc.N; m++ {
		for i := range s {
			s[i] = int8(2*(m>>i&1) - 1)
		}
		if c := mc.Cut(s); c > bestCut {
			bestCut = c
			copy(best, s)
		}
	}
	if style == "flipaux" && best[mc.N-1] > 0 { // force the aux spin to −1
		for i := range best {
			best[i] = -best[i]
		}
	}
	var b strings.Builder
	fmt.Fprintf(&b, "# cut %v\n", bestCut)
	for i, v := range best {
		if style == "zeroone" {
			v = (v + 1) / 2
		}
		if i > 0 {
			b.WriteByte(' ')
		}
		fmt.Fprint(&b, v)
	}
	b.WriteByte('\n')
	if len(args) > 2 {
		if err := os.WriteFile(args[2], []byte(b.String()), 0o600); err != nil {
			os.Exit(4)
		}
	} else {
		fmt.Print(b.String())
	}
	os.Exit(0)
}

func TestLabCLIEndToEnd(t *testing.T) {
	t.Setenv("FAKE_LAB_CLI", "1")
	self := os.Args[0]
	cases := map[string][]string{
		"file ±1":     {self, "-test.run=TestHelperLabCLI", "--", "pm1", "{input}", "{output}"},
		"file aux=-1": {self, "-test.run=TestHelperLabCLI", "--", "flipaux", "{input}", "{output}"},
		"stdout 0/1":  {self, "-test.run=TestHelperLabCLI", "--", "zeroone", "{input}"},
	}
	for name, cmd := range cases {
		for seed := int64(0); seed < 4; seed++ {
			q := randomQUBO(100+seed, 9)
			s := &LabCLI{Command: cmd, TmpDir: t.TempDir()}
			r, err := s.Solve(context.Background(), q, Params{Seed: seed})
			if err != nil {
				t.Fatalf("%s: %v", name, err)
			}
			if opt := optimum(t, q); math.Abs(r.BestEnergy-opt) > 1e-9 {
				t.Fatalf("%s seed %d: lab-cli path gives %v, QUBO optimum %v", name, seed, r.BestEnergy, opt)
			}
		}
	}
}

func TestLabCLIKeepsFilesAndReportsErrors(t *testing.T) {
	t.Setenv("FAKE_LAB_CLI", "1")
	q := randomQUBO(1, 4)
	s := &LabCLI{Command: []string{os.Args[0], "-test.run=TestHelperLabCLI", "--", "pm1", "{input}", "{output}"}, TmpDir: t.TempDir(), KeepFiles: true}
	if _, err := s.Solve(context.Background(), q, Params{}); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(s.LastDir, "instance.rudy"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(string(b), "5 ") { // 4 variables + 1 auxiliary spin
		t.Fatalf("instance header: %q", strings.SplitN(string(b), "\n", 2)[0])
	}
	bad := &LabCLI{Command: []string{os.Args[0], "-test.run=TestHelperLabCLI", "--", "pm1", "/nonexistent/x.rudy", "{output}"}}
	if _, err := bad.Solve(context.Background(), q, Params{}); err == nil {
		t.Fatal("want error from failing CLI")
	}
}
