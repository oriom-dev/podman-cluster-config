package kube

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"

	"oriom.dev/annealing-scheduler/internal/placement"
	"oriom.dev/annealing-scheduler/internal/qubo"
	"oriom.dev/annealing-scheduler/internal/record"
	"oriom.dev/annealing-scheduler/internal/solver"
)

func TestParseQuantity(t *testing.T) {
	cases := []struct {
		in    string
		scale int
		want  int64
	}{
		{"100m", -3, 100}, {"1", -3, 1000}, {"0.5", -3, 500}, {"2.5", -3, 2500}, {"1e3m", -3, 1000},
		{"128Mi", 0, 128 << 20}, {"1Gi", 0, 1 << 30}, {"1G", 0, 1e9}, {"500M", 0, 5e8}, {"1024", 0, 1024},
		{"1.5Gi", 0, 3 << 29}, {"1k", 0, 1000}, {"1n", -3, 1}, // rounds up
	}
	for _, c := range cases {
		got, err := ParseQuantity(c.in, c.scale)
		if err != nil || got != c.want {
			t.Errorf("ParseQuantity(%q,%d) = %d, %v; want %d", c.in, c.scale, got, err, c.want)
		}
	}
	for _, bad := range []string{"", "abc", "1Xi", "1.2.3"} {
		if _, err := ParseQuantity(bad, 0); err == nil {
			t.Errorf("ParseQuantity(%q): want error", bad)
		}
	}
}

func TestPodRequests(t *testing.T) {
	p := &Pod{Spec: PodSpec{
		Containers: []Container{
			{Resources: ResourceRequirements{Requests: ResourceList{"cpu": "100m", "memory": "64Mi"}}},
			{Resources: ResourceRequirements{Requests: ResourceList{"cpu": "200m", "memory": "64Mi"}}},
		},
		InitContainers: []Container{{Resources: ResourceRequirements{Requests: ResourceList{"cpu": "1", "memory": "32Mi"}}}},
		Overhead:       ResourceList{"memory": "10Mi"},
	}}
	r, err := PodRequests(p)
	if err != nil || r.MilliCPU != 1000 || r.MemBytes != 138<<20 {
		t.Fatalf("got %+v %v", r, err)
	}
}

func TestTolerations(t *testing.T) {
	taint := []Taint{{Key: "dedicated", Value: "ingress", Effect: "NoSchedule"}}
	if tolerates(nil, taint) {
		t.Fatal("untolerated taint accepted")
	}
	if !tolerates([]Toleration{{Key: "dedicated", Value: "ingress"}}, taint) {
		t.Fatal("Equal toleration rejected")
	}
	if !tolerates([]Toleration{{Operator: "Exists"}}, taint) {
		t.Fatal("wildcard Exists rejected")
	}
	if !tolerates(nil, []Taint{{Key: "x", Effect: "PreferNoSchedule"}}) {
		t.Fatal("soft taint should not block")
	}
}

// fakeCluster is an in-memory API server.
type fakeCluster struct {
	mu      sync.Mutex
	nodes   []Node
	pods    []Pod
	binds   map[string]string
	events  []string
	bindErr map[string]error
}

func (f *fakeCluster) ListNodes(context.Context) ([]Node, error) { return f.nodes, nil }
func (f *fakeCluster) ListPods(context.Context) ([]Pod, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]Pod(nil), f.pods...), nil
}
func (f *fakeCluster) Bind(_ context.Context, p *Pod, node string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := f.bindErr[p.Key()]; err != nil {
		return err
	}
	for i := range f.pods {
		if f.pods[i].Key() == p.Key() {
			if f.pods[i].Spec.NodeName != "" {
				return &APIError{Code: 409, Body: "already bound"}
			}
			f.pods[i].Spec.NodeName = node
			f.pods[i].Status.Phase = "Running"
		}
	}
	if f.binds == nil {
		f.binds = map[string]string{}
	}
	f.binds[p.Key()] = node
	return nil
}
func (f *fakeCluster) Event(_ context.Context, p *Pod, reason, msg string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.events = append(f.events, p.Key()+" "+reason)
	return nil
}

func node(name string, ingress bool, cpu, mem string, taints ...Taint) Node {
	n := Node{Metadata: ObjectMeta{Name: name, Labels: map[string]string{"kubernetes.io/hostname": name}}}
	if ingress {
		n.Metadata.Labels[DefaultIngressLabel] = "true"
	}
	n.Spec.Taints = taints
	n.Status.Allocatable = ResourceList{"cpu": cpu, "memory": mem}
	n.Status.Conditions = []NodeCondition{{Type: "Ready", Status: "True"}}
	return n
}

func pod(name, scheduler, cpu, mem string, ann map[string]string) Pod {
	return Pod{
		Metadata: ObjectMeta{Name: name, Namespace: "default", UID: "uid-" + name,
			Labels: map[string]string{"app": name}, Annotations: ann},
		Spec: PodSpec{SchedulerName: scheduler, Containers: []Container{{Name: "c",
			Resources: ResourceRequirements{Requests: ResourceList{"cpu": cpu, "memory": mem}}}}},
		Status: PodStatus{Phase: "Pending"},
	}
}

func testScheduler(fc *fakeCluster, dir string) *Scheduler {
	cfg := DefaultConfig()
	cfg.Params = solver.Params{NumReads: 50, NumSweeps: 500, Seed: 1}
	return &Scheduler{Cluster: fc, Solver: solver.GoSA{}, Recorder: &record.Recorder{Dir: dir}, Config: cfg,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil))}
}

func ourCluster() *fakeCluster {
	fc := &fakeCluster{nodes: []Node{
		node("kagoya-vps", true, "3", "2900Mi"),
		node("home-desktop", false, "4", "8Gi"),
		{Metadata: ObjectMeta{Name: "notready"}}, // no Ready condition → skipped
	}}
	// system pods already running
	sys := pod("coredns", "default-scheduler", "100m", "70Mi", nil)
	sys.Spec.NodeName, sys.Status.Phase = "kagoya-vps", "Running"
	db := pod("postgres", "default-scheduler", "250m", "512Mi", nil)
	db.Spec.NodeName, db.Status.Phase = "home-desktop", "Running"
	fc.pods = append(fc.pods, sys, db)
	return fc
}

func TestRunOnceBindsBatch(t *testing.T) {
	fc := ourCluster()
	me := "annealing-scheduler"
	fc.pods = append(fc.pods,
		pod("web", me, "100m", "128Mi", map[string]string{DefaultPrefix + AnnLatency: "high"}),
		pod("api", me, "200m", "256Mi", map[string]string{DefaultPrefix + AnnLatency: "medium", DefaultPrefix + AnnTalksTo: "postgres=5,web=1"}),
		pod("ml", me, "500m", "3Gi", nil), // cannot fit on the VPS
		pod("pinned", me, "100m", "128Mi", nil),
		pod("other", "default-scheduler", "100m", "64Mi", nil), // not ours
	)
	fc.pods[5].Spec.NodeSelector = map[string]string{"kubernetes.io/hostname": "home-desktop"}
	dir := t.TempDir()
	s := testScheduler(fc, dir)
	r, err := s.RunOnce(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if r.Pending != 4 || len(r.Bound) != 4 || len(r.Unplaced) != 0 {
		t.Fatalf("result %+v", r)
	}
	want := map[string]string{
		"default/web":    "kagoya-vps",   // latency
		"default/api":    "home-desktop", // traffic to postgres outweighs medium latency
		"default/ml":     "home-desktop", // memory
		"default/pinned": "home-desktop", // nodeSelector
	}
	for k, v := range want {
		if fc.binds[k] != v {
			t.Errorf("%s bound to %q, want %q (all: %v)", k, fc.binds[k], v, fc.binds)
		}
	}
	if _, ok := fc.binds["default/other"]; ok {
		t.Error("bound a pod of another scheduler")
	}
	// record written and parseable
	b, err := os.ReadFile(r.RecordPath)
	if err != nil {
		t.Fatal(err)
	}
	var rec record.Record
	if err := json.Unmarshal(b, &rec); err != nil {
		t.Fatal(err)
	}
	if rec.QUBO.Stats.NumVars != r.QUBOVars || rec.Solver.Name != "go-sa" || rec.Solver.NumReads != 50 ||
		rec.QUBO.Matrix == nil || len(rec.QUBO.Matrix.Entries) == 0 || rec.Penalties.OneHot <= 0 {
		t.Fatalf("record incomplete: %s", b[:min(len(b), 600)])
	}
	if rec.Placement.Assignment["default/web"] != "kagoya-vps" {
		t.Fatalf("record assignment %v", rec.Placement.Assignment)
	}
	// second batch: nothing left
	r2, err := s.RunOnce(context.Background())
	if err != nil || r2.Pending != 0 {
		t.Fatalf("second batch %+v %v", r2, err)
	}
}

func TestRunOnceLeavesUnfittablePending(t *testing.T) {
	fc := ourCluster()
	fc.pods = append(fc.pods, pod("huge", "annealing-scheduler", "100m", "64Gi", nil))
	s := testScheduler(fc, "")
	r, err := s.RunOnce(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Unplaced) != 1 || len(fc.binds) != 0 {
		t.Fatalf("result %+v binds %v", r, fc.binds)
	}
	if len(fc.events) != 1 || !strings.Contains(fc.events[0], "FailedScheduling") {
		t.Fatalf("events %v", fc.events)
	}
}

type failing struct{}

func (failing) Name() string { return "lab-cli" }
func (failing) Solve(context.Context, *qubo.QUBO, solver.Params) (*solver.Result, error) {
	return nil, errors.New("lab host unreachable")
}

func TestSolverFallbackAndGreedy(t *testing.T) {
	for _, fb := range []solver.Solver{solver.GoSA{}, nil} {
		fc := ourCluster()
		fc.pods = append(fc.pods, pod("a", "annealing-scheduler", "100m", "128Mi", nil), pod("b", "annealing-scheduler", "100m", "1Gi", nil))
		s := testScheduler(fc, t.TempDir())
		s.Solver, s.Fallback = failing{}, fb
		r, err := s.RunOnce(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		if len(r.Bound) != 2 || r.SolverErr == nil {
			t.Fatalf("fallback %v: %+v", fb, r)
		}
		wantUsed := "greedy"
		if fb != nil {
			wantUsed = "go-sa"
		}
		if r.SolverUsed != wantUsed {
			t.Fatalf("used %s, want %s", r.SolverUsed, wantUsed)
		}
	}
}

func TestDryRunDoesNotBind(t *testing.T) {
	fc := ourCluster()
	fc.pods = append(fc.pods, pod("a", "annealing-scheduler", "100m", "128Mi", nil))
	s := testScheduler(fc, "")
	s.Config.DryRun = true
	r, err := s.RunOnce(context.Background())
	if err != nil || len(r.Bound) != 1 || len(fc.binds) != 0 {
		t.Fatalf("%+v %v binds=%v", r, err, fc.binds)
	}
}

func TestBuildProblemUsage(t *testing.T) {
	fc := ourCluster()
	fc.nodes[1].Spec.Taints = []Taint{{Key: "gpu", Effect: "NoSchedule"}}
	p := pod("a", "annealing-scheduler", "100m", "128Mi", nil)
	s := testScheduler(fc, "")
	prob, err := s.BuildProblem(fc.nodes, append(fc.pods, p), []*Pod{&p})
	if err != nil {
		t.Fatal(err)
	}
	if len(prob.Nodes) != 2 || !prob.Nodes[0].Ingress || prob.Nodes[0].Used.MemBytes != 70<<20 || prob.Nodes[1].Used.MilliCPU != 250 {
		t.Fatalf("nodes %+v", prob.Nodes)
	}
	if got := prob.Pods[0].Allowed; len(got) != 1 || got[0] != "kagoya-vps" {
		t.Fatalf("allowed %v (desktop is tainted)", got)
	}
	if len(prob.Placed) != 2 {
		t.Fatalf("placed %v", prob.Placed)
	}
	_ = placement.Unassigned
}

func TestRESTCluster(t *testing.T) {
	var bound Binding
	var gotAuth, gotSelector string
	pages := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		switch {
		case r.Method == "GET" && r.URL.Path == "/api/v1/pods":
			gotSelector = r.URL.Query().Get("fieldSelector")
			pages++
			if r.URL.Query().Get("continue") == "" {
				json.NewEncoder(w).Encode(PodList{Metadata: ListMeta{Continue: "tok"}, Items: []Pod{pod("a", "x", "1", "1Mi", nil)}})
			} else {
				json.NewEncoder(w).Encode(PodList{Items: []Pod{pod("b", "x", "1", "1Mi", nil)}})
			}
		case r.Method == "GET" && r.URL.Path == "/api/v1/nodes":
			json.NewEncoder(w).Encode(NodeList{Items: []Node{node("n1", true, "1", "1Gi")}})
		case r.Method == "POST" && r.URL.Path == "/api/v1/namespaces/default/pods/a/binding":
			json.NewDecoder(r.Body).Decode(&bound)
			w.WriteHeader(201)
		case r.Method == "POST" && r.URL.Path == "/api/v1/namespaces/default/pods/b/binding":
			w.WriteHeader(409)
			io.WriteString(w, `{"reason":"Conflict"}`)
		case r.Method == "POST" && r.URL.Path == "/api/v1/namespaces/default/events":
			w.WriteHeader(201)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	tok := t.TempDir() + "/token"
	os.WriteFile(tok, []byte("secret\n"), 0o600)
	c, err := NewREST(srv.URL, tok, "")
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	pods, err := c.ListPods(ctx)
	if err != nil || len(pods) != 2 || pages != 2 {
		t.Fatalf("pods %d pages %d err %v", len(pods), pages, err)
	}
	if gotAuth != "Bearer secret" || gotSelector != "status.phase!=Succeeded,status.phase!=Failed" {
		t.Fatalf("auth %q selector %q", gotAuth, gotSelector)
	}
	nodes, err := c.ListNodes(ctx)
	if err != nil || len(nodes) != 1 || !nodes[0].Ready() {
		t.Fatalf("nodes %+v %v", nodes, err)
	}
	if err := c.Bind(ctx, &pods[0], "n1"); err != nil {
		t.Fatal(err)
	}
	if bound.Kind != "Binding" || bound.Target.Kind != "Node" || bound.Target.Name != "n1" || bound.Metadata.UID != "uid-a" {
		t.Fatalf("binding %+v", bound)
	}
	if err := c.Bind(ctx, &pods[1], "n1"); !IsConflict(err) {
		t.Fatalf("want conflict, got %v", err)
	}
	if err := c.Event(ctx, &pods[0], "Scheduled", "ok"); err != nil {
		t.Fatal(err)
	}
}
