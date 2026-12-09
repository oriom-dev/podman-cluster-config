// Package record writes one JSON file per solved batch, for the lab.
package record

import (
	"encoding/json"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"sort"
	"sync/atomic"
	"time"

	"oriom.dev/annealing-scheduler/internal/placement"
	"oriom.dev/annealing-scheduler/internal/qubo"
	"oriom.dev/annealing-scheduler/internal/solver"
)

// SchemaVersion is bumped whenever a field changes meaning.
const SchemaVersion = 1

// Record is one batch.
type Record struct {
	Schema    int       `json:"schema"`
	Time      time.Time `json:"time"`
	Batch     string    `json:"batch"`
	Scheduler string    `json:"scheduler,omitempty"`

	Problem   *placement.Problem  `json:"problem"`
	Options   placement.Options   `json:"options"`
	Penalties placement.Penalties `json:"penalties"`

	QUBO QUBOInfo `json:"qubo"`

	Solver SolverInfo `json:"solver"`

	Placement PlacementInfo `json:"placement"`
}

// QUBOInfo describes the model handed to the solver.
type QUBOInfo struct {
	NumAssignVars int        `json:"num_assign_vars"`
	NumSlackVars  int        `json:"num_slack_vars"`
	Stats         qubo.Stats `json:"stats"`
	Constraints   []string   `json:"capacity_constraints"`
	// Matrix is the full sparse QUBO (upper triangle, diagonal = linear).
	Matrix *Matrix `json:"matrix,omitempty"`
}

// Matrix is a sparse upper-triangular QUBO.
type Matrix struct {
	N       int          `json:"n"`
	Offset  float64      `json:"offset"`
	Entries [][3]float64 `json:"entries"` // [i, j, Q_ij], i ≤ j
	Names   []string     `json:"names"`
}

// SolverInfo is the sampling side.
type SolverInfo struct {
	Name         string        `json:"name"`
	Params       solver.Params `json:"params"`
	NumReads     int           `json:"num_reads"`
	BestEnergy   float64       `json:"best_energy"`
	Energies     EnergyStats   `json:"energies"`
	WallTimeMs   float64       `json:"wall_time_ms"`
	SolverTimeMs float64       `json:"solver_time_ms"`
	Error        string        `json:"error,omitempty"`
}

// EnergyStats summarizes the energies of all reads.
type EnergyStats struct {
	Min    float64 `json:"min"`
	Max    float64 `json:"max"`
	Mean   float64 `json:"mean"`
	Median float64 `json:"median"`
	// FracAtBest is the fraction of reads within 1e-9 of the best energy.
	FracAtBest float64   `json:"frac_at_best"`
	All        []float64 `json:"all,omitempty"`
}

// PlacementInfo is the real-world side: did we get a good, valid placement?
type PlacementInfo struct {
	RawOneHotViolations   int               `json:"raw_one_hot_violations"`
	RawCapacityViolations []string          `json:"raw_capacity_violations"`
	RawObjective          float64           `json:"raw_objective"`
	RepairMoves           int               `json:"repair_moves"`
	FinalObjective        float64           `json:"final_objective"`
	Assignment            map[string]string `json:"assignment"` // pod → node ("" = left pending)
	Unschedulable         []string          `json:"unschedulable,omitempty"`
	// OptimalObjective is filled by tests/benchmarks that know the optimum.
	OptimalObjective *float64 `json:"optimal_objective,omitempty"`
}

// Build assembles a record. res may be nil when the solver failed (solveErr).
func Build(enc *placement.Encoded, res *solver.Result, solveErr error, raw placement.Decoded, final []int, moves int, withMatrix bool) *Record {
	m := enc.Model
	r := &Record{
		Schema: SchemaVersion, Time: time.Now().UTC(),
		Problem: m.Problem, Options: m.Opt, Penalties: enc.Penalties,
		QUBO: QUBOInfo{NumAssignVars: enc.NumAssign, NumSlackVars: enc.NumSlack,
			Stats: enc.Q.ComputeStats(), Constraints: enc.Constraint},
	}
	if withMatrix {
		r.QUBO.Matrix = MatrixOf(enc.Q)
	}
	if res != nil {
		r.Solver = SolverInfo{Name: res.Solver, Params: res.Params, NumReads: res.NumReads,
			BestEnergy: res.BestEnergy, Energies: energyStats(res.Energies, res.BestEnergy),
			WallTimeMs:   float64(res.WallTime) / 1e6,
			SolverTimeMs: float64(res.SolverTime) / 1e6}
	}
	if solveErr != nil {
		r.Solver.Error = solveErr.Error()
	}
	pl := PlacementInfo{RawOneHotViolations: raw.OneHotViolations, RawCapacityViolations: raw.CapacityViolations,
		RepairMoves: moves, Assignment: map[string]string{}}
	if pl.RawCapacityViolations == nil {
		pl.RawCapacityViolations = []string{}
	}
	if raw.Assign != nil {
		pl.RawObjective = m.Objective(raw.Assign)
	}
	if final != nil {
		pl.FinalObjective = m.Objective(final)
		for i, n := range final {
			name := ""
			if n != placement.Unassigned {
				name = m.Problem.Nodes[n].Name
			}
			pl.Assignment[m.Problem.Pods[i].Key] = name
		}
	}
	for _, i := range m.Unschedulable {
		pl.Unschedulable = append(pl.Unschedulable, m.Problem.Pods[i].Key)
	}
	r.Placement = pl
	return r
}

// MatrixOf converts q to the sparse JSON matrix.
func MatrixOf(q *qubo.QUBO) *Matrix {
	mx := &Matrix{N: q.N, Offset: q.Offset, Names: q.Names, Entries: [][3]float64{}}
	for i, c := range q.Linear {
		if c != 0 {
			mx.Entries = append(mx.Entries, [3]float64{float64(i), float64(i), c})
		}
	}
	for _, p := range q.SortedPairs() {
		mx.Entries = append(mx.Entries, [3]float64{float64(p.I), float64(p.J), q.Quad[p]})
	}
	return mx
}

func energyStats(es []float64, best float64) EnergyStats {
	st := EnergyStats{All: es}
	if len(es) == 0 {
		return st
	}
	s := append([]float64(nil), es...)
	sort.Float64s(s)
	st.Min, st.Max, st.Median = s[0], s[len(s)-1], s[len(s)/2]
	sum, at := 0.0, 0
	for _, e := range s {
		sum += e
		if math.Abs(e-best) <= 1e-9*math.Max(1, math.Abs(best)) {
			at++
		}
	}
	st.Mean = sum / float64(len(s))
	st.FracAtBest = float64(at) / float64(len(s))
	return st
}

// Recorder writes records into Dir. A nil *Recorder or empty Dir is a no-op.
type Recorder struct {
	Dir string
	seq atomic.Int64
}

// Write stores rec as <Dir>/<UTC time>-<seq>.json and returns the path.
func (rc *Recorder) Write(rec *Record) (string, error) {
	if rc == nil || rc.Dir == "" {
		return "", nil
	}
	if err := os.MkdirAll(rc.Dir, 0o755); err != nil {
		return "", err
	}
	n := rc.seq.Add(1)
	if rec.Batch == "" {
		rec.Batch = fmt.Sprintf("%s-%04d", rec.Time.Format("20060102T150405Z"), n)
	}
	path := filepath.Join(rc.Dir, rec.Batch+".json")
	b, err := json.MarshalIndent(rec, "", "  ")
	if err != nil {
		return "", err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o644); err != nil {
		return "", err
	}
	return path, os.Rename(tmp, path)
}
