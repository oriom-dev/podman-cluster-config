// annealing-scheduler is a second k3s scheduler: every -interval it collects
// the Pending pods whose spec.schedulerName matches, solves their placement
// as one QUBO, and binds them.
package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"oriom.dev/annealing-scheduler/internal/kube"
	"oriom.dev/annealing-scheduler/internal/placement"
	"oriom.dev/annealing-scheduler/internal/record"
	"oriom.dev/annealing-scheduler/internal/solver"
)

func main() {
	cfg := kube.DefaultConfig()
	var (
		server    = flag.String("server", "", "API server URL (empty: in-cluster service account)")
		tokenFile = flag.String("token-file", "", "bearer token file (with -server)")
		caFile    = flag.String("ca-file", "", "CA bundle (with -server)")
		once      = flag.Bool("once", false, "run one batch and exit")
		which     = flag.String("solver", "neal", "neal | go-sa | lab")
		fallback  = flag.String("fallback", "go-sa", "solver used when -solver fails: go-sa | none")
		python    = flag.String("python", "python3", "python with dwave-samplers (neal)")
		script    = flag.String("neal-script", "/opt/annealing-scheduler/neal_solve.py", "neal helper script")
		labCmd    = flag.String("lab-cmd", "", "lab CLI argv (space separated) with {input} {output} {reads} {sweeps} {seed}")
		labSign   = flag.Float64("lab-weight-sign", 1, "+1: CLI maximizes the cut; -1: CLI minimizes Σw·s·s")
		recDir    = flag.String("records", "", "directory for per-batch JSON records (empty: off)")
		mode      = flag.String("capacity-mode", string(placement.CapacitySlack), "slack | unbalanced")
		memUnit   = flag.Int64("mem-unit-mib", cfg.Options.MemUnit>>20, "memory discretization (MiB)")
		cpuUnit   = flag.Int64("cpu-unit-milli", cfg.Options.MilliCPUUnit, "CPU discretization (millicores)")
	)
	flag.StringVar(&cfg.SchedulerName, "scheduler-name", cfg.SchedulerName, "spec.schedulerName this scheduler serves")
	flag.DurationVar(&cfg.Interval, "interval", cfg.Interval, "batch period")
	flag.DurationVar(&cfg.SolveTimeout, "solve-timeout", cfg.SolveTimeout, "per-solve deadline")
	flag.IntVar(&cfg.MaxBatch, "max-batch", cfg.MaxBatch, "max pods per batch")
	flag.IntVar(&cfg.Params.NumReads, "reads", cfg.Params.NumReads, "num_reads")
	flag.IntVar(&cfg.Params.NumSweeps, "sweeps", cfg.Params.NumSweeps, "num_sweeps")
	flag.Float64Var(&cfg.Options.PenaltyFactor, "penalty-factor", cfg.Options.PenaltyFactor, "α in A = B = α·max M_p")
	flag.Float64Var(&cfg.Options.Weights.Latency, "w-latency", cfg.Options.Weights.Latency, "weight: latency-sensitive pod off the ingress node")
	flag.Float64Var(&cfg.Options.Weights.Memory, "w-memory", cfg.Options.Weights.Memory, "weight per GiB on the ingress node")
	flag.Float64Var(&cfg.Options.Weights.Traffic, "w-traffic", cfg.Options.Weights.Traffic, "weight per unit traffic not co-located")
	flag.Float64Var(&cfg.Options.Weights.Balance, "w-balance", cfg.Options.Weights.Balance, "weight on Σ utilization²")
	flag.StringVar(&cfg.IngressLabel, "ingress-label", cfg.IngressLabel, `node label (value "true") marking the ingress node`)
	flag.StringVar(&cfg.Prefix, "annotation-prefix", cfg.Prefix, "pod annotation prefix")
	flag.BoolVar(&cfg.DryRun, "dry-run", false, "decide and record, but do not bind")
	flag.BoolVar(&cfg.RecordMatrix, "record-matrix", cfg.RecordMatrix, "store the full QUBO in records")
	flag.Parse()

	log := slog.New(slog.NewTextHandler(os.Stderr, nil))
	cfg.Options.Capacity = placement.CapacityMode(*mode)
	cfg.Options.MemUnit = *memUnit << 20
	cfg.Options.MilliCPUUnit = *cpuUnit

	var cl *kube.RESTCluster
	var err error
	if *server == "" {
		cl, err = kube.InCluster()
	} else {
		cl, err = kube.NewREST(*server, *tokenFile, *caFile)
	}
	if err != nil {
		fail(log, "api client", err)
	}
	cl.Component = cfg.SchedulerName

	s := &kube.Scheduler{Cluster: cl, Recorder: &record.Recorder{Dir: *recDir}, Config: cfg, Log: log}
	switch *which {
	case "neal":
		s.Solver = solver.Neal{Python: *python, Script: *script}
	case "go-sa":
		s.Solver = solver.GoSA{}
	case "lab":
		if *labCmd == "" {
			fail(log, "flags", fmt.Errorf("-solver lab needs -lab-cmd"))
		}
		s.Solver = &solver.LabCLI{Command: strings.Fields(*labCmd), WeightSign: *labSign}
	default:
		fail(log, "flags", fmt.Errorf("unknown -solver %q", *which))
	}
	if *fallback == "go-sa" && *which != "go-sa" {
		s.Fallback = solver.GoSA{}
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	log.Info("starting", "scheduler", cfg.SchedulerName, "solver", s.Solver.Name(), "interval", cfg.Interval, "dry-run", cfg.DryRun)
	if *once {
		r, err := s.RunOnce(ctx)
		if err != nil {
			fail(log, "batch", err)
		}
		log.Info("batch done", "pending", r.Pending, "bound", r.Bound, "unplaced", r.Unplaced,
			"solver", r.SolverUsed, "vars", r.QUBOVars, "objective", r.Objective, "record", r.RecordPath)
		return
	}
	if err := s.Run(ctx); err != nil && ctx.Err() == nil {
		fail(log, "run", err)
	}
}

func fail(log *slog.Logger, what string, err error) {
	log.Error(what, "err", err)
	os.Exit(1)
}
