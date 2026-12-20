package platform

import (
	"context"
	"net/http"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// Check is a readiness check. A failing check makes /readyz return 503.
type Check struct {
	Name string
	Fn   func(ctx context.Context) error
}

type status struct {
	Status string            `json:"status"`
	Checks map[string]string `json:"checks,omitempty"`
}

// RegisterOps adds /healthz, /readyz and /metrics. They are served on their own port, which only Prometheus and the
// kubelet reach; the webhook port serves the webhook and nothing else.
func RegisterOps(mux *http.ServeMux, drain *Drain, reg *prometheus.Registry, timeout time.Duration, checks ...Check) {
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		WriteJSON(w, http.StatusOK, status{Status: "ok"})
	})

	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		if drain.Draining() {
			WriteJSON(w, http.StatusServiceUnavailable, status{Status: "draining"})
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), timeout)
		defer cancel()
		out := status{Status: "ready"}
		code := http.StatusOK
		for _, c := range checks {
			if out.Checks == nil {
				out.Checks = map[string]string{}
			}
			if err := c.Fn(ctx); err != nil {
				out.Checks[c.Name] = "fail: " + err.Error()
				out.Status = "not_ready"
				code = http.StatusServiceUnavailable
				continue
			}
			out.Checks[c.Name] = "ok"
		}
		WriteJSON(w, code, out)
	})

	mux.Handle("GET /metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{}))
}
