package kube

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sort"
	"strconv"
	"strings"
	"time"

	"oriom.dev/annealing-scheduler/internal/placement"
	"oriom.dev/annealing-scheduler/internal/record"
	"oriom.dev/annealing-scheduler/internal/solver"
)

// Annotation and label keys (prefix configurable via Config).
const (
	DefaultPrefix       = "scheduling.oriom.dev/"
	AnnLatency          = "latency"  // "high" | "medium" | "low" | number in [0,1]
	AnnTalksTo          = "talks-to" // "app-a=3,app-b" (weight defaults to 1)
	DefaultIngressLabel = "node-role.oriom.dev/ingress"
)

// Config of the batch scheduler.
type Config struct {
	SchedulerName string
	Interval      time.Duration // batch period (tens of seconds)
	SolveTimeout  time.Duration
	MaxBatch      int // cap on pods per batch (QUBO size); the rest wait
	Options       placement.Options
	Params        solver.Params
	Prefix        string
	IngressLabel  string // node label whose value "true" marks the ingress node
	DryRun        bool   // decide and record, but do not bind
	RecordMatrix  bool
}

// DefaultConfig is used by main unless flags override it.
func DefaultConfig() Config {
	return Config{
		SchedulerName: "annealing-scheduler",
		Interval:      30 * time.Second,
		SolveTimeout:  20 * time.Second,
		MaxBatch:      40,
		Options:       placement.DefaultOptions(),
		Params:        solver.Params{NumReads: 100, NumSweeps: 1000},
		Prefix:        DefaultPrefix,
		IngressLabel:  DefaultIngressLabel,
		RecordMatrix:  true,
	}
}

// Scheduler runs one batch per Interval.
type Scheduler struct {
	Cluster  Cluster
	Solver   solver.Solver
	Fallback solver.Solver // used if Solver fails (e.g. lab host unreachable); may be nil
	Recorder *record.Recorder
	Config   Config
	Log      *slog.Logger
}

// BatchResult summarizes one RunOnce.
type BatchResult struct {
	Pending       int
	Bound         map[string]string // pod key → node
	Unplaced      []string          // pods left pending this round
	BindErrors    map[string]error
	SolverUsed    string
	SolverErr     error
	RecordPath    string
	QUBOVars      int
	Objective     float64
	RawViolations int
}

// Run loops until ctx is done. A batch that fails is logged and retried on
// the next tick; nothing is lost because unbound pods simply stay Pending.
func (s *Scheduler) Run(ctx context.Context) error {
	t := time.NewTicker(s.Config.Interval)
	defer t.Stop()
	for {
		if r, err := s.RunOnce(ctx); err != nil {
			s.Log.Error("batch failed", "err", err)
		} else if r.Pending > 0 {
			s.Log.Info("batch done", "pending", r.Pending, "bound", len(r.Bound), "unplaced", len(r.Unplaced),
				"solver", r.SolverUsed, "vars", r.QUBOVars, "objective", r.Objective, "record", r.RecordPath)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-t.C:
		}
	}
}

// RunOnce collects pending pods, solves one QUBO, and binds the result.
func (s *Scheduler) RunOnce(ctx context.Context) (*BatchResult, error) {
	cfg := s.Config
	nodes, err := s.Cluster.ListNodes(ctx)
	if err != nil {
		return nil, fmt.Errorf("list nodes: %w", err)
	}
	pods, err := s.Cluster.ListPods(ctx)
	if err != nil {
		return nil, fmt.Errorf("list pods: %w", err)
	}
	var pending []*Pod
	for i := range pods {
		p := &pods[i]
		if p.Spec.SchedulerName == cfg.SchedulerName && p.Spec.NodeName == "" &&
			p.Metadata.DeletionTimestamp == nil && !p.Terminal() {
			pending = append(pending, p)
		}
	}
	res := &BatchResult{Pending: len(pending), Bound: map[string]string{}, BindErrors: map[string]error{}}
	if len(pending) == 0 {
		return res, nil
	}
	// Oldest-first by name for determinism; the cap keeps the QUBO small.
	sort.Slice(pending, func(i, j int) bool { return pending[i].Key() < pending[j].Key() })
	if cfg.MaxBatch > 0 && len(pending) > cfg.MaxBatch {
		pending = pending[:cfg.MaxBatch]
	}

	prob, err := s.BuildProblem(nodes, pods, pending)
	if err != nil {
		return nil, err
	}
	if len(prob.Nodes) == 0 {
		return res, errors.New("no ready, schedulable nodes")
	}
	m, err := placement.NewModel(prob, cfg.Options)
	if err != nil {
		return nil, err
	}
	enc := m.Build()
	res.QUBOVars = enc.Q.N

	sres, used, serr := s.solve(ctx, enc)
	res.SolverUsed, res.SolverErr = used, serr
	var raw placement.Decoded
	var final []int
	moves := 0
	if sres != nil {
		raw = enc.Decode(sres.Best)
		res.RawViolations = raw.OneHotViolations + len(raw.CapacityViolations)
		samples := sres.Samples
		if len(samples) == 0 {
			samples = [][]int8{sres.Best}
		}
		final, _, moves = enc.BestOf(samples)
	} else {
		// No solver answered: greedy placement keeps the cluster moving.
		empty := make([]int, len(prob.Pods))
		for i := range empty {
			empty[i] = placement.Unassigned
		}
		final, moves = m.Repair(empty)
		final, _ = m.Polish(final)
	}
	res.Objective = m.Objective(final)

	byKey := map[string]*Pod{}
	for _, p := range pending {
		byKey[p.Key()] = p
	}
	for i, n := range final {
		pod := byKey[prob.Pods[i].Key]
		if n == placement.Unassigned {
			res.Unplaced = append(res.Unplaced, pod.Key())
			if !cfg.DryRun {
				_ = s.Cluster.Event(ctx, pod, "FailedScheduling", "annealing-scheduler: no node has room in this batch; retrying next batch")
			}
			continue
		}
		node := prob.Nodes[n].Name
		if cfg.DryRun {
			res.Bound[pod.Key()] = node
			continue
		}
		if err := s.Cluster.Bind(ctx, pod, node); err != nil {
			res.BindErrors[pod.Key()] = err
			s.Log.Warn("bind failed", "pod", pod.Key(), "node", node, "err", err)
			continue
		}
		res.Bound[pod.Key()] = node
		_ = s.Cluster.Event(ctx, pod, "Scheduled", fmt.Sprintf("annealing-scheduler: assigned to %s (batch of %d, %d QUBO vars)", node, len(prob.Pods), enc.Q.N))
	}

	rec := record.Build(enc, sres, serr, raw, final, moves, cfg.RecordMatrix)
	rec.Scheduler = cfg.SchedulerName
	if path, err := s.Recorder.Write(rec); err != nil {
		s.Log.Warn("record failed", "err", err)
	} else {
		res.RecordPath = path
	}
	return res, nil
}

func (s *Scheduler) solve(ctx context.Context, enc *placement.Encoded) (*solver.Result, string, error) {
	try := func(sv solver.Solver) (*solver.Result, error) {
		c, cancel := context.WithTimeout(ctx, s.Config.SolveTimeout)
		defer cancel()
		p := s.Config.Params
		if p.Seed == 0 {
			p.Seed = time.Now().UnixNano()
		}
		return sv.Solve(c, enc.Q, p)
	}
	r, err := try(s.Solver)
	if err == nil {
		return r, s.Solver.Name(), nil
	}
	s.Log.Warn("solver failed", "solver", s.Solver.Name(), "err", err)
	if s.Fallback != nil {
		if r2, err2 := try(s.Fallback); err2 == nil {
			return r2, s.Fallback.Name(), err
		}
	}
	return nil, "greedy", err
}

// BuildProblem converts API objects to a placement problem.
func (s *Scheduler) BuildProblem(nodes []Node, all []Pod, pending []*Pod) (*placement.Problem, error) {
	cfg := s.Config
	prob := &placement.Problem{}
	nodeIdx := map[string]int{}
	var usable []*Node
	for i := range nodes {
		n := &nodes[i]
		if !n.Ready() || n.Spec.Unschedulable {
			continue
		}
		alloc, err := requestsOf(n.Status.Allocatable)
		if err != nil {
			return nil, fmt.Errorf("node %s: %w", n.Metadata.Name, err)
		}
		nodeIdx[n.Metadata.Name] = len(prob.Nodes)
		usable = append(usable, n)
		prob.Nodes = append(prob.Nodes, placement.Node{
			Name: n.Metadata.Name, Ingress: n.Metadata.Labels[cfg.IngressLabel] == "true", Allocatable: alloc})
	}
	for i := range all {
		p := &all[i]
		if p.Spec.NodeName == "" || p.Terminal() {
			continue
		}
		ni, ok := nodeIdx[p.Spec.NodeName]
		if !ok {
			continue
		}
		req, err := PodRequests(p)
		if err != nil {
			return nil, fmt.Errorf("pod %s: %w", p.Key(), err)
		}
		prob.Nodes[ni].Used = prob.Nodes[ni].Used.Add(req)
		if app := appOf(p); app != "" {
			talks, _ := parseTalks(p.Metadata.Annotations[cfg.Prefix+AnnTalksTo])
			prob.Placed = append(prob.Placed, placement.Placed{App: app, Node: p.Spec.NodeName, TalksTo: talks})
		}
	}
	for _, p := range pending {
		req, err := PodRequests(p)
		if err != nil {
			return nil, fmt.Errorf("pod %s: %w", p.Key(), err)
		}
		lat, err := parseLatency(p.Metadata.Annotations[cfg.Prefix+AnnLatency])
		if err != nil {
			return nil, fmt.Errorf("pod %s: %w", p.Key(), err)
		}
		talks, err := parseTalks(p.Metadata.Annotations[cfg.Prefix+AnnTalksTo])
		if err != nil {
			return nil, fmt.Errorf("pod %s: %w", p.Key(), err)
		}
		allowed := []string{}
		for _, n := range usable {
			if selectorMatches(p.Spec.NodeSelector, n.Metadata.Labels) && tolerates(p.Spec.Tolerations, n.Spec.Taints) {
				allowed = append(allowed, n.Metadata.Name)
			}
		}
		prob.Pods = append(prob.Pods, placement.Pod{Key: p.Key(), App: appOf(p), Req: req,
			Latency: lat, TalksTo: talks, Allowed: allowed})
	}
	return prob, nil
}

func appOf(p *Pod) string {
	if a := p.Metadata.Labels["app.kubernetes.io/name"]; a != "" {
		return a
	}
	return p.Metadata.Labels["app"]
}

func requestsOf(rl ResourceList) (placement.Resources, error) {
	var r placement.Resources
	var err error
	if v, ok := rl["cpu"]; ok {
		if r.MilliCPU, err = ParseQuantity(v, -3); err != nil {
			return r, err
		}
	}
	if v, ok := rl["memory"]; ok {
		if r.MemBytes, err = ParseQuantity(v, 0); err != nil {
			return r, err
		}
	}
	return r, nil
}

// PodRequests follows the kube-scheduler rule: max(Σ containers, max init
// container) + overhead.
func PodRequests(p *Pod) (placement.Resources, error) {
	var sum placement.Resources
	for _, c := range p.Spec.Containers {
		r, err := requestsOf(c.Resources.Requests)
		if err != nil {
			return sum, err
		}
		sum = sum.Add(r)
	}
	for _, c := range p.Spec.InitContainers {
		r, err := requestsOf(c.Resources.Requests)
		if err != nil {
			return sum, err
		}
		sum.MilliCPU = max(sum.MilliCPU, r.MilliCPU)
		sum.MemBytes = max(sum.MemBytes, r.MemBytes)
	}
	o, err := requestsOf(p.Spec.Overhead)
	if err != nil {
		return sum, err
	}
	return sum.Add(o), nil
}

func parseLatency(v string) (float64, error) {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "", "low", "none":
		return 0, nil
	case "medium":
		return 0.5, nil
	case "high":
		return 1, nil
	}
	f, err := strconv.ParseFloat(v, 64)
	if err != nil || f < 0 || f > 1 {
		return 0, fmt.Errorf("latency annotation %q: want high|medium|low or a number in [0,1]", v)
	}
	return f, nil
}

func parseTalks(v string) (map[string]float64, error) {
	v = strings.TrimSpace(v)
	if v == "" {
		return nil, nil
	}
	out := map[string]float64{}
	for _, part := range strings.Split(v, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		app, w, found := strings.Cut(part, "=")
		weight := 1.0
		if found {
			f, err := strconv.ParseFloat(strings.TrimSpace(w), 64)
			if err != nil || f < 0 {
				return nil, fmt.Errorf("talks-to entry %q: bad weight", part)
			}
			weight = f
		}
		out[strings.TrimSpace(app)] += weight
	}
	return out, nil
}

func selectorMatches(sel, labels map[string]string) bool {
	for k, v := range sel {
		if labels[k] != v {
			return false
		}
	}
	return true
}

// tolerates checks NoSchedule and NoExecute taints (PreferNoSchedule is soft
// and ignored here).
func tolerates(tols []Toleration, taints []Taint) bool {
	for _, t := range taints {
		if t.Effect != "NoSchedule" && t.Effect != "NoExecute" {
			continue
		}
		ok := false
		for _, tol := range tols {
			if tol.Effect != "" && tol.Effect != t.Effect {
				continue
			}
			if tol.Operator == "Exists" {
				if tol.Key == "" || tol.Key == t.Key {
					ok = true
				}
			} else if tol.Key == t.Key && tol.Value == t.Value {
				ok = true
			}
		}
		if !ok {
			return false
		}
	}
	return true
}
