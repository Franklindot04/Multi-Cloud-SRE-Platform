package platform

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"
)

// Worker is a background task that runs beside the HTTP servers. Run must return once ctx is cancelled.
type Worker interface {
	Run(ctx context.Context) error
}

// Server is one listener and its handler.
type Server struct {
	Addr    string
	Handler http.Handler
}

// Run serves every server until SIGTERM or SIGINT. On a signal it marks the process as draining so /readyz fails,
// waits for the drain period, then stops accepting connections and gives in-flight requests and the workers up to
// shutdownTimeout to finish. If one listener fails, the others are stopped and the error is returned.
func Run(servers []Server, drain *Drain, drainPeriod, shutdownTimeout time.Duration, log *slog.Logger, workers ...Worker) error {
	httpServers := make([]*http.Server, len(servers))
	errCh := make(chan error, len(servers))
	for i, s := range servers {
		srv := &http.Server{
			Addr:              s.Addr,
			Handler:           s.Handler,
			ReadHeaderTimeout: 5 * time.Second,
			ReadTimeout:       15 * time.Second,
			WriteTimeout:      30 * time.Second,
			IdleTimeout:       60 * time.Second,
		}
		httpServers[i] = srv
		go func() {
			log.Info("listening", "addr", srv.Addr)
			if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
				errCh <- err
			}
		}()
	}

	workerCtx, stopWorkers := context.WithCancel(context.Background())
	defer stopWorkers()
	var running sync.WaitGroup
	for _, w := range workers {
		running.Add(1)
		go func() {
			defer running.Done()
			if err := w.Run(workerCtx); err != nil {
				log.Error("worker stopped with an error", "error", err.Error())
			}
		}()
	}

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	var runErr error
	select {
	case runErr = <-errCh:
		log.Error("a listener failed; stopping", "error", runErr.Error())
	case s := <-sig:
		log.Info("shutdown requested", "signal", s.String(), "drain_seconds", drainPeriod.Seconds())
		drain.Start()
		time.Sleep(drainPeriod)
	}

	ctx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()
	stopWorkers()
	for _, srv := range httpServers {
		if err := srv.Shutdown(ctx); err != nil && runErr == nil {
			runErr = err
		}
	}
	done := make(chan struct{})
	go func() { running.Wait(); close(done) }()
	select {
	case <-done:
	case <-ctx.Done():
		log.Warn("workers did not finish before the shutdown timeout")
	}
	log.Info("stopped")
	return runErr
}
