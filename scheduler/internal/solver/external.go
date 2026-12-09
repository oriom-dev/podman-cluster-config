package solver

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"oriom.dev/annealing-scheduler/internal/qubo"
)

// Neal runs python/neal_solve.py in a subprocess: QUBO JSON in, samples out.
// Keeping neal out of process means the scheduler binary stays pure Go and
// the lab CLI and neal are driven the same way (file in, file out).
type Neal struct {
	Python string // interpreter with dwave-samplers installed
	Script string // path to neal_solve.py
	TmpDir string // "" → os.TempDir()
}

func (Neal) Name() string { return "neal" }

type nealIn struct {
	NumVars   int          `json:"num_vars"`
	Linear    [][2]float64 `json:"linear"`
	Quadratic [][3]float64 `json:"quadratic"`
	Offset    float64      `json:"offset"`
	Params    Params       `json:"params"`
}

type nealOut struct {
	Samples    [][]int8  `json:"samples"`
	Energies   []float64 `json:"energies"`
	SamplingNs int64     `json:"sampling_ns"`
}

func (s Neal) Solve(ctx context.Context, q *qubo.QUBO, p Params) (*Result, error) {
	start := time.Now()
	dir, err := os.MkdirTemp(s.TmpDir, "neal-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(dir)
	in := nealIn{NumVars: q.N, Offset: q.Offset, Params: p, Linear: [][2]float64{}, Quadratic: [][3]float64{}}
	for i, c := range q.Linear {
		if c != 0 {
			in.Linear = append(in.Linear, [2]float64{float64(i), c})
		}
	}
	for _, pr := range q.SortedPairs() {
		in.Quadratic = append(in.Quadratic, [3]float64{float64(pr.I), float64(pr.J), q.Quad[pr]})
	}
	inPath, outPath := filepath.Join(dir, "in.json"), filepath.Join(dir, "out.json")
	b, err := json.Marshal(in)
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(inPath, b, 0o600); err != nil {
		return nil, err
	}
	if err := run(ctx, []string{s.Python, s.Script, inPath, outPath}); err != nil {
		return nil, fmt.Errorf("neal: %w", err)
	}
	b, err = os.ReadFile(outPath)
	if err != nil {
		return nil, fmt.Errorf("neal: %w", err)
	}
	var out nealOut
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, fmt.Errorf("neal output: %w", err)
	}
	if len(out.Samples) == 0 {
		return nil, fmt.Errorf("neal: no samples")
	}
	r := &Result{Solver: "neal", Params: p, Best: out.Samples[0], Energies: out.Energies, Samples: out.Samples,
		NumReads: len(out.Samples), WallTime: time.Since(start), SolverTime: time.Duration(out.SamplingNs)}
	return r, finish(q, r, out.Energies[0], true)
}

// LabCLI drives a lab solver binary through files: it writes the QUBO as a
// rudy/G-set Max-Cut instance (Ising J, linear terms on one auxiliary spin),
// runs Command, and reads a spin vector back.
//
// Command is an argv template; "{input}", "{output}", "{reads}", "{sweeps}"
// and "{seed}" are substituted. If no "{output}" appears, stdout is parsed.
// Example: []string{"sim_cim", "--input", "{input}", "--out", "{output}"}.
type LabCLI struct {
	Command []string
	// WeightSign multiplies every written weight: +1 if the CLI maximizes the
	// cut (G-set convention), −1 if it minimizes Σ w·s_u·s_v directly.
	WeightSign float64
	TmpDir     string
	// KeepFiles leaves the instance on disk (path in Result) for the lab.
	KeepFiles bool
	// LastDir is set when KeepFiles is true.
	LastDir string
}

func (*LabCLI) Name() string { return "lab-cli" }

// WriteInstance writes q as rudy text and returns the Max-Cut model used.
func WriteInstance(path string, q *qubo.QUBO, sign float64) (*qubo.MaxCut, error) {
	mc := q.ToIsing().ToMaxCut()
	var buf bytes.Buffer
	if err := mc.Write(&buf, sign); err != nil {
		return nil, err
	}
	return mc, os.WriteFile(path, buf.Bytes(), 0o600)
}

// ReadSolution reads a spin file for an n-variable QUBO (n+1 spins incl. aux).
func ReadSolution(data []byte, n int) ([]int8, error) {
	s, err := qubo.ReadSpins(bytes.NewReader(data), n+1)
	if err != nil {
		return nil, err
	}
	return qubo.FromMaxCutSpins(s), nil
}

func (s *LabCLI) Solve(ctx context.Context, q *qubo.QUBO, p Params) (*Result, error) {
	if len(s.Command) == 0 {
		return nil, fmt.Errorf("lab-cli: no command configured")
	}
	sign := s.WeightSign
	if sign == 0 {
		sign = 1
	}
	start := time.Now()
	dir, err := os.MkdirTemp(s.TmpDir, "lab-")
	if err != nil {
		return nil, err
	}
	if s.KeepFiles {
		s.LastDir = dir
	} else {
		defer os.RemoveAll(dir)
	}
	inPath, outPath := filepath.Join(dir, "instance.rudy"), filepath.Join(dir, "spins.txt")
	if _, err := WriteInstance(inPath, q, sign); err != nil {
		return nil, err
	}
	argv := make([]string, len(s.Command))
	usesOut := false
	rep := strings.NewReplacer("{input}", inPath, "{output}", outPath,
		"{reads}", fmt.Sprint(p.NumReads), "{sweeps}", fmt.Sprint(p.NumSweeps), "{seed}", fmt.Sprint(p.Seed))
	for i, a := range s.Command {
		usesOut = usesOut || strings.Contains(a, "{output}")
		argv[i] = rep.Replace(a)
	}
	var data []byte
	if usesOut {
		if err := run(ctx, argv); err != nil {
			return nil, fmt.Errorf("lab-cli: %w", err)
		}
		if data, err = os.ReadFile(outPath); err != nil {
			return nil, fmt.Errorf("lab-cli: %w", err)
		}
	} else {
		cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
		var stderr bytes.Buffer
		cmd.Stderr = &stderr
		if data, err = cmd.Output(); err != nil {
			return nil, fmt.Errorf("lab-cli: %w: %s", err, tail(stderr.String()))
		}
	}
	x, err := ReadSolution(data, q.N)
	if err != nil {
		return nil, fmt.Errorf("lab-cli output: %w", err)
	}
	r := &Result{Solver: "lab-cli", Params: p, Best: x, NumReads: 1, WallTime: time.Since(start)}
	if err := finish(q, r, 0, false); err != nil {
		return nil, err
	}
	r.Energies = []float64{r.BestEnergy}
	return r, nil
}

func run(ctx context.Context, argv []string) error {
	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s: %w: %s", argv[0], err, tail(out.String()))
	}
	return nil
}

func tail(s string) string {
	s = strings.TrimSpace(s)
	if len(s) > 2000 {
		return "…" + s[len(s)-2000:]
	}
	return s
}
