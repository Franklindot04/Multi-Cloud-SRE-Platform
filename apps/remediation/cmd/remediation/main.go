// Command remediation receives alerts from Alertmanager and records, for each alert of the remediation catalogue, a
// read-only snapshot of the cluster at that moment. It changes nothing in the cluster. See ADR-0030.
package main

import (
	"context"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"

	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/audit"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/config"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/kube"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/platform"
	"github.com/Franklindot04/Multi-Cloud-SRE-Platform/apps/remediation/internal/service"
)

const name = "remediation"

func main() {
	cfg, err := config.Load(platform.NewEnv())
	if err != nil {
		fmt.Fprintf(os.Stderr, "invalid configuration:\n%v\n", err)
		os.Exit(2)
	}
	log := platform.NewLogger(os.Stdout, name, cfg.LogLevel)

	api, err := kube.NewInCluster(cfg.APIServer, cfg.TokenFile, cfg.CAFile, cfg.CallTimeout, cfg.MaxResponseBytes)
	if err != nil {
		log.Error("cannot set up the Kubernetes API client", "error", err.Error())
		os.Exit(1)
	}

	reg := prometheus.NewRegistry()
	reg.MustRegister(collectors.NewGoCollector(), collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}))
	httpMetrics := platform.NewMetrics(name, reg)
	metrics := service.NewMetrics(reg)
	rec := audit.New(os.Stdout, name, cfg.MaxLineBytes, nil, func() { metrics.Errors.WithLabelValues("write").Inc() })

	drain := &platform.Drain{}
	svc := service.New(cfg, api, rec, metrics, log, drain, nil)

	webhook := http.NewServeMux()
	svc.Register(webhook)
	ops := http.NewServeMux()
	token := kube.FileToken(cfg.TokenFile)
	platform.RegisterOps(ops, drain, reg, 500*time.Millisecond, platform.Check{Name: "token", Fn: func(context.Context) error {
		_, err := token()
		return err
	}})

	onPanic := func() { metrics.Errors.WithLabelValues("panic").Inc() }
	log.Info("starting", "version", cfg.Version, "commit", cfg.Commit, "mode", cfg.Mode,
		"kill_switch", cfg.Namespace+"/"+cfg.KillSwitch, "workers", cfg.Workers, "queue", cfg.QueueSize)
	err = platform.Run([]platform.Server{
		{Addr: ":" + strconv.Itoa(cfg.WebhookPort), Handler: platform.Wrap(webhook, name, log, httpMetrics, cfg.MaxBodyBytes, onPanic)},
		{Addr: ":" + strconv.Itoa(cfg.OpsPort), Handler: platform.Wrap(ops, name, log, httpMetrics, 0, onPanic)},
	}, drain, cfg.DrainPeriod, cfg.ShutdownTimeout, log, svc)
	if err != nil {
		log.Error("server failed", "error", err.Error())
		os.Exit(1)
	}
}
