// Package kube is the k3s side: the few API objects we read, a small REST
// client, and the batch scheduling loop.
//
// We use only four API calls (list nodes, list pods, create binding, create
// event), so the types below are hand-written subsets of core/v1 instead of
// pulling in client-go (~hundreds of MB of modules). The Cluster interface is
// the seam: a client-go implementation can replace RESTCluster later without
// touching the loop.
package kube

import (
	"fmt"
	"math"
	"math/big"
	"strings"
	"time"
)

// ObjectMeta is the subset of metav1.ObjectMeta we use.
type ObjectMeta struct {
	Name              string            `json:"name"`
	Namespace         string            `json:"namespace,omitempty"`
	UID               string            `json:"uid,omitempty"`
	ResourceVersion   string            `json:"resourceVersion,omitempty"`
	Labels            map[string]string `json:"labels,omitempty"`
	Annotations       map[string]string `json:"annotations,omitempty"`
	DeletionTimestamp *time.Time        `json:"deletionTimestamp,omitempty"`
}

// ListMeta carries pagination.
type ListMeta struct {
	Continue        string `json:"continue,omitempty"`
	ResourceVersion string `json:"resourceVersion,omitempty"`
}

// ResourceList maps resource name → quantity string ("100m", "128Mi").
type ResourceList map[string]string

// ResourceRequirements of a container.
type ResourceRequirements struct {
	Requests ResourceList `json:"requests,omitempty"`
	Limits   ResourceList `json:"limits,omitempty"`
}

// Container is the subset we need.
type Container struct {
	Name      string               `json:"name"`
	Resources ResourceRequirements `json:"resources,omitempty"`
}

// Toleration of a taint.
type Toleration struct {
	Key      string `json:"key,omitempty"`
	Operator string `json:"operator,omitempty"` // Exists | Equal (default)
	Value    string `json:"value,omitempty"`
	Effect   string `json:"effect,omitempty"`
}

// PodSpec subset.
type PodSpec struct {
	SchedulerName  string            `json:"schedulerName,omitempty"`
	NodeName       string            `json:"nodeName,omitempty"`
	NodeSelector   map[string]string `json:"nodeSelector,omitempty"`
	Containers     []Container       `json:"containers"`
	InitContainers []Container       `json:"initContainers,omitempty"`
	Tolerations    []Toleration      `json:"tolerations,omitempty"`
	Overhead       ResourceList      `json:"overhead,omitempty"`
}

// PodStatus subset.
type PodStatus struct {
	Phase string `json:"phase,omitempty"`
}

// Pod subset.
type Pod struct {
	Metadata ObjectMeta `json:"metadata"`
	Spec     PodSpec    `json:"spec"`
	Status   PodStatus  `json:"status,omitempty"`
}

// PodList is GET /api/v1/pods.
type PodList struct {
	Metadata ListMeta `json:"metadata"`
	Items    []Pod    `json:"items"`
}

// Taint on a node.
type Taint struct {
	Key    string `json:"key"`
	Value  string `json:"value,omitempty"`
	Effect string `json:"effect"`
}

// NodeCondition subset.
type NodeCondition struct {
	Type   string `json:"type"`
	Status string `json:"status"`
}

// Node subset.
type Node struct {
	Metadata ObjectMeta `json:"metadata"`
	Spec     struct {
		Unschedulable bool    `json:"unschedulable,omitempty"`
		Taints        []Taint `json:"taints,omitempty"`
	} `json:"spec"`
	Status struct {
		Allocatable ResourceList    `json:"allocatable,omitempty"`
		Conditions  []NodeCondition `json:"conditions,omitempty"`
	} `json:"status"`
}

// NodeList is GET /api/v1/nodes.
type NodeList struct {
	Metadata ListMeta `json:"metadata"`
	Items    []Node   `json:"items"`
}

// ObjectReference for bindings and events.
type ObjectReference struct {
	APIVersion string `json:"apiVersion,omitempty"`
	Kind       string `json:"kind"`
	Namespace  string `json:"namespace,omitempty"`
	Name       string `json:"name"`
	UID        string `json:"uid,omitempty"`
}

// Binding is POSTed to pods/{name}/binding.
type Binding struct {
	APIVersion string          `json:"apiVersion"`
	Kind       string          `json:"kind"`
	Metadata   ObjectMeta      `json:"metadata"`
	Target     ObjectReference `json:"target"`
}

// Ready reports the node's Ready condition.
func (n *Node) Ready() bool {
	for _, c := range n.Status.Conditions {
		if c.Type == "Ready" {
			return c.Status == "True"
		}
	}
	return false
}

// Terminal reports whether the pod no longer uses resources.
func (p *Pod) Terminal() bool {
	return p.Status.Phase == "Succeeded" || p.Status.Phase == "Failed"
}

// Key is namespace/name.
func (p *Pod) Key() string { return p.Metadata.Namespace + "/" + p.Metadata.Name }

// ParseQuantity parses a Kubernetes quantity into a value scaled by
// 10^scaleExp (scaleExp = -3 for millicores, 0 for bytes), rounding up.
// Supported: plain/decimal numbers, exponents (1e3), decimal suffixes
// n u m k M G T P E and binary suffixes Ki Mi Gi Ti Pi Ei.
func ParseQuantity(s string, scaleExp int) (int64, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return 0, fmt.Errorf("empty quantity")
	}
	num, suf := s, ""
	for i, c := range s {
		if (c < '0' || c > '9') && c != '.' && c != '+' && c != '-' {
			if (c == 'e' || c == 'E') && i+1 < len(s) && strings.ContainsRune("0123456789+-", rune(s[i+1])) {
				continue
			}
			num, suf = s[:i], s[i:]
			break
		}
	}
	r, ok := new(big.Rat).SetString(num)
	if !ok {
		return 0, fmt.Errorf("bad quantity %q", s)
	}
	bin := map[string]int64{"Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40, "Pi": 1 << 50, "Ei": 1 << 60}
	dec := map[string]int{"n": -9, "u": -6, "m": -3, "": 0, "k": 3, "M": 6, "G": 9, "T": 12, "P": 15, "E": 18}
	exp := 0
	if m, ok := bin[suf]; ok {
		r.Mul(r, new(big.Rat).SetInt64(m))
	} else if e, ok := dec[suf]; ok {
		exp = e
	} else {
		return 0, fmt.Errorf("bad quantity suffix %q in %q", suf, s)
	}
	exp -= scaleExp
	p := new(big.Rat).SetInt(new(big.Int).Exp(big.NewInt(10), big.NewInt(int64(abs(exp))), nil))
	if exp >= 0 {
		r.Mul(r, p)
	} else {
		r.Quo(r, p)
	}
	// ceil
	q := new(big.Int).Quo(r.Num(), r.Denom())
	if new(big.Rat).SetInt(q).Cmp(r) < 0 {
		q.Add(q, big.NewInt(1))
	}
	if !q.IsInt64() {
		return math.MaxInt64, nil
	}
	return q.Int64(), nil
}

func abs(x int) int {
	if x < 0 {
		return -x
	}
	return x
}
