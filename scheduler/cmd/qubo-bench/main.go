// qubo-bench solves random placement batches (our 2-node cluster), compares
// each answer with the brute-force optimum, and writes one JSON record per
// batch for the lab.
//
//	go run ./cmd/qubo-bench -solver neal -python .venv/bin/python -records out/
package main

import (
	"context"
	"flag"
	"fmt"
	"math"
	"os"
	"strconv"
	"strings"

	"oriom.dev/annealing-scheduler/internal/placement"
	"oriom.dev/annealing-scheduler/internal/record"
	"oriom.dev/annealing-scheduler/internal/solver"
)

func main() {
	var (
		pods    = flag.String("pods", "5,8,10,12,15", "batch sizes")
		seeds   = flag.Int("seeds", 3, "instances per size")
		which   = flag.String("solver", "go-sa", "go-sa | neal | lab | exhaustive")
		python  = flag.String("python", "python3", "python with dwave-samplers (neal)")
		script  = flag.String("script", "python/neal_solve.py", "neal helper")
		labCmd  = flag.String("lab-cmd", "", "lab CLI argv, space separated, with {input} {output}")
		mode    = flag.String("mode", "slack", "capacity encoding: slack | unbalanced")
		memMiB  = flag.Int64("mem-unit", 128, "memory unit (MiB)")
		cpuUnit = flag.Int64("cpu-unit", 200, "CPU unit (millicores)")
		alpha   = flag.Float64("alpha", 2, "penalty factor α")
		l1      = flag.Float64("l1", 4, "unbalanced λ1 (× M)")
		l2      = flag.Float64("l2", 8, "unbalanced λ2 (× M)")
		reads   = flag.Int("reads", 100, "num_reads")
		sweeps  = flag.Int("sweeps", 1000, "num_sweeps")
		recDir  = flag.String("records", "", "write JSON records here")
		matrix  = flag.Bool("matrix", true, "include the full QUBO in records")
	)
	flag.Parse()

	var s solver.Solver
	switch *which {
	case "go-sa":
		s = solver.GoSA{}
	case "neal":
		s = solver.Neal{Python: *python, Script: *script}
	case "lab":
		s = &solver.LabCLI{Command: strings.Fields(*labCmd)}
	case "exhaustive":
		s = solver.Exhaustive{}
	default:
		fatal("unknown solver %q", *which)
	}
	opt := placement.DefaultOptions()
	opt.Capacity = placement.CapacityMode(*mode)
	opt.MemUnit = *memMiB << 20
	opt.MilliCPUUnit = *cpuUnit
	opt.PenaltyFactor = *alpha
	opt.UnbalancedL1, opt.UnbalancedL2 = *l1, *l2
	rec := &record.Recorder{Dir: *recDir}

	fmt.Printf("solver=%s mode=%s mem-unit=%dMiB cpu-unit=%dm α=%g reads=%d sweeps=%d\n",
		s.Name(), opt.Capacity, *memMiB, *cpuUnit, opt.PenaltyFactor, *reads, *sweeps)
	fmt.Println("pods seed vars  x slack   optimum       raw  gap%  viol  best-of-polished gap%  sample_ms  wall_ms")
	var gaps, pgaps, sms []float64
	viol, total := 0, 0
	for _, ps := range strings.Split(*pods, ",") {
		n, err := strconv.Atoi(strings.TrimSpace(ps))
		if err != nil {
			fatal("bad -pods: %v", err)
		}
		for seed := int64(1); seed <= int64(*seeds); seed++ {
			prob := placement.RandomProblem(seed*1000+int64(n), n)
			m, err := placement.NewModel(prob, opt)
			if err != nil {
				fatal("%v", err)
			}
			_, best, ok := m.BruteForce()
			if !ok {
				fmt.Printf("%4d %4d  infeasible, skipped\n", n, seed)
				continue
			}
			enc := m.Build()
			res, err := s.Solve(context.Background(), enc.Q, solver.Params{NumReads: *reads, NumSweeps: *sweeps, Seed: seed})
			if err != nil {
				fatal("%v", err)
			}
			d := enc.Decode(res.Best)
			samples := res.Samples
			if len(samples) == 0 {
				samples = [][]int8{res.Best}
			}
			polished, _, moves := enc.BestOf(samples)
			for _, a := range polished {
				if a == placement.Unassigned {
					fmt.Printf("%4d %4d  post-processing left a pod unplaced\n", n, seed)
					break
				}
			}
			pm := 0
			raw := m.Objective(d.Assign)
			v := d.OneHotViolations + len(d.CapacityViolations)
			gap := 100 * (raw - best) / math.Abs(best)
			pgap := 100 * (m.Objective(polished) - best) / math.Abs(best)
			if v > 0 {
				gap = math.NaN()
			}
			fmt.Printf("%4d %4d %4d %3d %5d %9.4f %9.4f %5.1f %5d %9.4f %5.1f %10.1f %8.1f\n",
				n, seed, enc.Q.N, enc.NumAssign, enc.NumSlack, best, raw, gap, v,
				m.Objective(polished), pgap, float64(res.SolverTime)/1e6, float64(res.WallTime)/1e6)
			total++
			viol += min(v, 1)
			if v == 0 {
				gaps = append(gaps, gap)
			}
			pgaps = append(pgaps, pgap)
			sms = append(sms, float64(res.SolverTime)/1e6)

			r := record.Build(enc, res, nil, d, polished, moves+pm, *matrix)
			r.Scheduler = "qubo-bench"
			r.Batch = fmt.Sprintf("bench-%s-%s-p%02d-s%d", s.Name(), opt.Capacity, n, seed)
			b := best
			r.Placement.OptimalObjective = &b
			if _, err := rec.Write(r); err != nil {
				fatal("record: %v", err)
			}
		}
	}
	fmt.Printf("summary: %d instances, %d with raw violations, raw gap mean %.2f%% max %.2f%% (feasible only), best-of-polished gap mean %.2f%% max %.2f%%, sampling mean %.1f ms\n",
		total, viol, mean(gaps), maxOf(gaps), mean(pgaps), maxOf(pgaps), mean(sms))
}

func mean(xs []float64) float64 {
	if len(xs) == 0 {
		return math.NaN()
	}
	s := 0.0
	for _, x := range xs {
		s += x
	}
	return s / float64(len(xs))
}

func maxOf(xs []float64) float64 {
	m := math.Inf(-1)
	for _, x := range xs {
		m = math.Max(m, x)
	}
	return m
}

func fatal(f string, a ...any) {
	fmt.Fprintf(os.Stderr, "qubo-bench: "+f+"\n", a...)
	os.Exit(1)
}
