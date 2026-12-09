package kube

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

// Cluster is everything the loop needs from the API server.
type Cluster interface {
	ListNodes(ctx context.Context) ([]Node, error)
	// ListPods returns all non-terminal pods in all namespaces.
	ListPods(ctx context.Context) ([]Pod, error)
	Bind(ctx context.Context, pod *Pod, node string) error
	// Event records a short message on a pod (best effort).
	Event(ctx context.Context, pod *Pod, reason, message string) error
}

// RESTCluster talks to the API server over HTTPS with a bearer token.
type RESTCluster struct {
	Server    string // https://host:port
	Token     string
	HTTP      *http.Client
	PageLimit int
	// Component is the event source name.
	Component string
}

const saDir = "/var/run/secrets/kubernetes.io/serviceaccount"

// InCluster builds a client from the pod's service account.
func InCluster() (*RESTCluster, error) {
	host, port := os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return nil, fmt.Errorf("not running in a cluster (KUBERNETES_SERVICE_HOST unset)")
	}
	return NewREST("https://"+net.JoinHostPort(host, port), saDir+"/token", saDir+"/ca.crt")
}

// NewREST builds a client. tokenFile and caFile may be empty (e.g. for
// `kubectl proxy` on http://127.0.0.1:8001).
func NewREST(server, tokenFile, caFile string) (*RESTCluster, error) {
	c := &RESTCluster{Server: strings.TrimRight(server, "/"), PageLimit: 500}
	tr := &http.Transport{TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12}}
	if caFile != "" {
		pem, err := os.ReadFile(caFile)
		if err != nil {
			return nil, err
		}
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(pem) {
			return nil, fmt.Errorf("%s: no certificates", caFile)
		}
		tr.TLSClientConfig.RootCAs = pool
	}
	if tokenFile != "" {
		b, err := os.ReadFile(tokenFile)
		if err != nil {
			return nil, err
		}
		c.Token = strings.TrimSpace(string(b))
	}
	c.HTTP = &http.Client{Transport: tr, Timeout: 30 * time.Second}
	return c, nil
}

// APIError is a non-2xx answer.
type APIError struct {
	Code int
	Body string
}

func (e *APIError) Error() string { return fmt.Sprintf("api: HTTP %d: %s", e.Code, e.Body) }

// IsConflict reports a 409 (e.g. the pod is already bound).
func IsConflict(err error) bool {
	ae, ok := err.(*APIError)
	return ok && ae.Code == http.StatusConflict
}

func (c *RESTCluster) do(ctx context.Context, method, path string, q url.Values, in, out any) error {
	u := c.Server + path
	if len(q) > 0 {
		u += "?" + q.Encode()
	}
	var body io.Reader
	if in != nil {
		b, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, u, body)
	if err != nil {
		return err
	}
	req.Header.Set("Accept", "application/json")
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if c.Token != "" {
		req.Header.Set("Authorization", "Bearer "+c.Token)
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 64<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode/100 != 2 {
		if len(b) > 500 {
			b = b[:500]
		}
		return &APIError{Code: resp.StatusCode, Body: string(b)}
	}
	if out != nil {
		return json.Unmarshal(b, out)
	}
	return nil
}

func (c *RESTCluster) ListNodes(ctx context.Context) ([]Node, error) {
	var all []Node
	q := url.Values{"limit": {fmt.Sprint(c.PageLimit)}}
	for {
		var l NodeList
		if err := c.do(ctx, http.MethodGet, "/api/v1/nodes", q, nil, &l); err != nil {
			return nil, err
		}
		all = append(all, l.Items...)
		if l.Metadata.Continue == "" {
			return all, nil
		}
		q.Set("continue", l.Metadata.Continue)
	}
}

func (c *RESTCluster) ListPods(ctx context.Context) ([]Pod, error) {
	var all []Pod
	q := url.Values{
		"limit":         {fmt.Sprint(c.PageLimit)},
		"fieldSelector": {"status.phase!=Succeeded,status.phase!=Failed"},
	}
	for {
		var l PodList
		if err := c.do(ctx, http.MethodGet, "/api/v1/pods", q, nil, &l); err != nil {
			return nil, err
		}
		all = append(all, l.Items...)
		if l.Metadata.Continue == "" {
			return all, nil
		}
		q.Set("continue", l.Metadata.Continue)
	}
}

func (c *RESTCluster) Bind(ctx context.Context, pod *Pod, node string) error {
	b := Binding{APIVersion: "v1", Kind: "Binding",
		Metadata: ObjectMeta{Name: pod.Metadata.Name, Namespace: pod.Metadata.Namespace, UID: pod.Metadata.UID},
		Target:   ObjectReference{APIVersion: "v1", Kind: "Node", Name: node}}
	path := "/api/v1/namespaces/" + url.PathEscape(pod.Metadata.Namespace) + "/pods/" + url.PathEscape(pod.Metadata.Name) + "/binding"
	return c.do(ctx, http.MethodPost, path, nil, b, nil)
}

type event struct {
	APIVersion     string          `json:"apiVersion"`
	Kind           string          `json:"kind"`
	Metadata       ObjectMeta      `json:"metadata"`
	InvolvedObject ObjectReference `json:"involvedObject"`
	Reason         string          `json:"reason"`
	Message        string          `json:"message"`
	Type           string          `json:"type"`
	Source         struct {
		Component string `json:"component"`
	} `json:"source"`
	FirstTimestamp time.Time `json:"firstTimestamp"`
	LastTimestamp  time.Time `json:"lastTimestamp"`
	Count          int       `json:"count"`
}

func (c *RESTCluster) Event(ctx context.Context, pod *Pod, reason, message string) error {
	now := time.Now().UTC()
	typ := "Normal"
	if reason == "FailedScheduling" {
		typ = "Warning"
	}
	ev := event{APIVersion: "v1", Kind: "Event",
		Metadata: ObjectMeta{Name: fmt.Sprintf("%s.%x", pod.Metadata.Name, now.UnixNano()), Namespace: pod.Metadata.Namespace},
		InvolvedObject: ObjectReference{APIVersion: "v1", Kind: "Pod", Namespace: pod.Metadata.Namespace,
			Name: pod.Metadata.Name, UID: pod.Metadata.UID},
		Reason: reason, Message: message, Type: typ, FirstTimestamp: now, LastTimestamp: now, Count: 1}
	ev.Source.Component = c.Component
	return c.do(ctx, http.MethodPost, "/api/v1/namespaces/"+url.PathEscape(pod.Metadata.Namespace)+"/events", nil, ev, nil)
}
