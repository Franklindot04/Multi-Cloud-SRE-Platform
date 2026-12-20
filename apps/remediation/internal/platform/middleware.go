package platform

import (
	"fmt"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"
)

type statusWriter struct {
	http.ResponseWriter
	status int
}

func (s *statusWriter) WriteHeader(code int) {
	s.status = code
	s.ResponseWriter.WriteHeader(code)
}

// routeOf returns the matched route template, never the raw path, to keep label cardinality bounded.
func routeOf(r *http.Request) string {
	p := r.Pattern
	if p == "" {
		return "unmatched"
	}
	if i := strings.IndexByte(p, ' '); i >= 0 {
		p = p[i+1:]
	}
	return p
}

// Wrap adds the HTTP metrics every service exposes, a body size limit and panic recovery. A panic in a handler is
// logged and answered with 500; it never stops the process. onPanic, when set, is called after the recovery.
func Wrap(h http.Handler, service string, log *slog.Logger, m *Metrics, maxBody int64, onPanic func()) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		sw := &statusWriter{ResponseWriter: w, status: http.StatusOK}
		m.InFlight.Inc()
		defer func() {
			if v := recover(); v != nil {
				log.Error("handler panic", "panic", strings.TrimSpace(strings.SplitN(fmt.Sprint(v), "\n", 2)[0]))
				sw.status = http.StatusInternalServerError
				http.Error(w, `{"error":{"code":"internal","message":"internal error"}}`, http.StatusInternalServerError)
				if onPanic != nil {
					onPanic()
				}
			}
			m.InFlight.Dec()
			route := routeOf(r)
			m.Requests.WithLabelValues(service, r.Method, route, strconv.Itoa(sw.status)).Inc()
			m.Duration.WithLabelValues(service, r.Method, route).Observe(time.Since(start).Seconds())
		}()
		if maxBody > 0 {
			r.Body = http.MaxBytesReader(sw, r.Body, maxBody)
		}
		h.ServeHTTP(sw, r)
	})
}
