#!/usr/bin/env python3
"""Contract checks for the data layer charts and the Argo CD ordering.

These catch the failures seen when the data layer first ran on a real cluster, none of which a schema check or
a successful `helm template` reveals:

  hooks LABEL         a chart that renders only hook resources. Argo CD compares the live state with the
                      non-hook resources; with none, the Application is Synced and Healthy without ever
                      running a sync, so its hooks never run.
  secret-jobs LABEL   a Job that creates Secrets (it can create or patch Secrets through its service account,
                      or its script posts to the Secrets API) is annotated as a Helm hook. An Argo CD hook is
                      allowed. Helm hooks are translated by Argo CD and do not run when the chart has nothing
                      else to sync.
  postgres-gate LABEL the PostgreSQL chart renders a Cluster whose managed roles use password Secrets, and a
                      PreSync gate Job that waits for every one of them, with a Role that can read them.
  waves APPS_DIR README
                      the sync-wave ordering of the data and observability ApplicationSets is the documented
                      one: secrets before postgres, valkey and rabbitmq; the credential copy after rabbitmq;
                      operators before what they run; the Grafana secret and the Prometheus Operator CRDs before
                      what needs them; every wave agrees with the table in the README.
  server-side-diff APPS_DIR
                      every Application that syncs with ServerSideApply=true is also compared with a server-side dry
                      run: the annotation argocd.argoproj.io/compare-options has ServerSideDiff=true, for an
                      ApplicationSet on its template. Without it Argo CD reports fields that the API server fills in
                      as differences, and an Application with large CRDs stays OutOfSync after a good sync.

The observability charts (platform/observability) add checks on the rendered output:

  restricted LABEL    every pod template (and the Prometheus resource, whose pods the operator creates) meets the
                      restricted Pod Security level that the observability namespace enforces: no host namespaces,
                      host ports or hostPath, no privileged container, privilege escalation off, all capabilities
                      dropped, a non-root user and a seccomp profile
  ephemeral LABEL     the default profile has no persistent storage and no way in: no PersistentVolumeClaim, volume
                      claim template or Prometheus or Alertmanager storage, no Ingress, no LoadBalancer or
                      NodePort Service
  grafana-admin LABEL Grafana reads its admin account from the Secret grafana-admin and no password is set in the
                      rendered output
  digest-pinned LABEL every container image is pinned by digest
  dashboards LABEL DIR STACK_VALUES SOURCE...
                      every Grafana dashboard in DIR is valid JSON with a unique uid (the file name) and title, uses
                      a data source variable (datasource for Prometheus, loki for Loki) and no fixed data source uid,
                      and uses only metric names that are confirmed in a SOURCE (a source directory, a vendored chart
                      tarball, a list of names, or rendered rules: the record and alert names of its PrometheusRules). LogQL queries may use only the log stream labels (namespace, pod,
                      container, app, service, service_name) and the level, and every selector must exclude the empty
                      value, as Loki requires. The
                      rendered ConfigMaps (stdin) carry the label that the Grafana sidecar in STACK_VALUES selects
  scaling LABEL EXPECT
                      the resilience settings of a service render (deploy/helm/service): EXPECT is replicas=N, a fixed
                      count with no autoscaler, or hpa, an autoscaler with the CPU target at 70 percent, a scale-down
                      window of at least five minutes, a minimum of at least two and a maximum above it. A fixed
                      count needs the Deployment to set it; an autoscaler needs the Deployment not to (the two would
                      fight). The PodDisruptionBudget (maxUnavailable 1, selecting the pods) exists if and only if the
                      service starts with more than one replica, so a single replica never blocks a node drain. The pods
                      spread over nodes and zones, selecting their own labels. The rollout never lowers capacity
                      (maxUnavailable 0), and the grace period covers the preStop sleep, the drain and the shutdown time.
                      The EXPECT of each service and profile is in scripts/deploy-check.sh, which keeps a service with
                      in-memory state at one replica
  rollout LABEL DEPLOYMENT_RENDER MODE MONITORS_VALUES
                      the Rollout mode of the service chart (stdin) against the Deployment mode of the same inputs (DEPLOYMENT_RENDER): the same
                      pod template, selector, replicas and other objects, the autoscaler on the Rollout, a progress deadline that aborts, canary
                      steps, no traffic router; MODE analysis adds the background analysis (a success and a failure condition on every metric,
                      limits, the canary pods only, a minimum request count, a no-data value, thresholds at the SLO objectives of
                      MONITORS_VALUES minus a margin, and a decision before the pauses end); MODE no-analysis wants none
  priority LABEL CLASS [EXEMPT...]
                      every pod a render creates or asks an operator to create uses the PriorityClass CLASS: the pod template
                      of each Deployment, StatefulSet, DaemonSet, Job and CronJob, and the Prometheus, Alertmanager,
                      CloudNativePG Cluster and RabbitmqCluster resources. An object that cannot be given the class (a
                      vendored manifest, a hook Job in a chart that has no setting for it) is named as an EXEMPT such as
                      Deployment/rabbitmq-cluster-operator, so the gap is written down where the check runs
  priority-classes LABEL
                      the PriorityClasses are platform-addons-critical, platform-apps and platform-observability, in that
                      order of value, all below the built-in system classes (2 billion) and above zero, none the default
  postgres-ha LABEL N the PostgreSQL Cluster has N instances. With more than one: the operator manages the disruption budget
                      and the chart renders none, the instances avoid one node (preferred or required), spread over zones
                      without leaving a pod Pending unless the mode says so, replicate asynchronously (no synchronous
                      replicas), update the primary by switchover, and carry the priority class; with one, no budget
  delivery-rules LABEL RUNBOOK_MD
                      the PrometheusRule delivery: the seven alerts on canary rollouts, each a ticket with a minimum wait, a summary, a description and
                      a runbook_url that links to a heading of docs/runbooks/progressive-delivery.md, on the metrics of the Argo Rollouts controller only
  scaling-rules LABEL ALERTS_MD
                      the PrometheusRule "scaling" has the four alerts HpaAtMaxReplicas, PodDisruptionBudgetBlocked, PodsPending and
                      PostgresInstancesNotReady, each a ticket (never a page) that waits at least 15, 30, 10 and 10 minutes, with a
                      summary, a description and a runbook_url whose anchor is a heading of ALERTS_MD, and with an expression that
                      uses only the metrics kube-state-metrics 2.20 documents for them
  platform-rules LABEL ALERTS_MD
                      the PrometheusRule "platform" has the four alerts PodCrashLooping, ArgoCDSyncFailed, ArgoCDApplicationUnhealthy and
                      AlertmanagerNotificationsFailing, each a ticket that waits at least 15, 5, 30 and 15 minutes, with a summary, a description
                      and a runbook_url to its heading of ALERTS_MD, on its own metrics and a namespace; with the Argo CD alerts, one PodMonitor
                      scrapes the port metrics of the application controller in argocd
  external-secrets LABEL APPSET
                      the External Secrets Operator install is safe and small: the controller, the webhook and the certificate
                      controller are the only workloads, each container has requests and limits, together under 200m CPU and 300Mi of
                      memory; the validating webhook configurations all fail open (failurePolicy Ignore) and point at the webhook Service
                      in the namespace; the controller's service account is named external-secrets and carries the annotation
                      eks.amazonaws.com/role-arn with a value; no store and no ExternalSecret is rendered; metrics are served on port
                      8080 and exposed by a Service; and, because a CRD is larger than client-side apply can store, the ApplicationSet
                      (APPSET) syncs with ServerSideApply=true, in the namespace external-secrets at the restricted level, for clusters
                      labelled platform.example/external-secrets=true, and passes the role from the cluster annotation
  eso-store LABEL APPSET
                      the store chart renders one ClusterSecretStore aws-parameter-store of external-secrets.io/v1 for Parameter Store,
                      with the region and the web identity (jwt) of the service account external-secrets in the namespace
                      external-secrets, and no credential of any kind (no secretRef, no key pair, no access key); the ApplicationSet
                      skips the dry run for the missing kind and passes the region and the parameter path from cluster annotations
  secrets-external LABEL PREFIX CONTRACT MANIFEST
                      the platform's credential charts rendered in external mode (the passwords come from Parameter Store through
                      ExternalSecrets): no Secret with data, no Job or Role that makes a Secret, no use of the exempt label of
                      the admission policies; every ExternalSecret is external-secrets.io/v1 with the ClusterSecretStore
                      aws-parameter-store, a refresh interval of 1h, creationPolicy Owner and the skip of the dry run; every remote
                      key is PREFIX plus an entry of the seed MANIFEST; each Secret of the CONTRACT is declared once, with its
                      name, namespace, type, labels and keys, and from the parameters the contract names; no other Secret is
                      declared; and every entry of the manifest that is not marked unused is read by one
  secrets-generated LABEL CONTRACT
                      the same charts rendered in the default mode: the generator Job (or the copy Job of the RabbitMQ
                      credentials) names each Secret of the CONTRACT that a chart makes, in its namespace, with its keys, its
                      type and its labels. The Secrets a generator makes exist only when the Job runs, so this reads the script
                      of the Job; a Secret made by an operator has only its name checked in the copy Job
  argo-rollouts LABEL APPSET
                      the Argo Rollouts install is the controller and nothing else, safe and small: one Deployment argo-rollouts
                      with requests and limits (together under 100m CPU and 128Mi of memory per replica), the priority class
                      platform-addons-critical, a pod that is non-root with a RuntimeDefault seccomp profile, no privilege
                      escalation, a read-only root filesystem and every capability dropped, and --leader-elect when it has more than
                      one replica; metrics on the port 8090, exposed by a Service named metrics; the five CRDs of the project; no
                      dashboard, no notifications, no webhook configuration, no Rollout or analysis object and no rights for a
                      traffic router; and, because a CRD is within 20 percent of what client-side apply can store (or over it), the
                      ApplicationSet (APPSET) syncs with ServerSideApply=true, in the namespace argo-rollouts at the restricted level,
                      for clusters labelled platform.example/progressive-delivery=true
  loki LABEL          the Loki configuration is single tenant, uses the TSDB index with schema v13 and the filesystem,
                      has the compactor's retention on with a retention period of at most 168h, and sets ingestion and
                      line size limits
  tempo LABEL         the Tempo configuration is single tenant, stores traces on the local filesystem, deletes them after
                      at most 72h, receives only OTLP (no Jaeger, Zipkin or OpenCensus receiver), has no metrics generator
                      and sends no usage report
  alertmanager LABEL  Alertmanager is on with one replica and resource requests and limits, Prometheus sends its alerts to
                      it, its configuration routes severity page to the receiver page and severity ticket to the
                      receiver ticket (everything else to default), groups by alertname, slo and service, has the two
                      inhibitions (a page alert hides the ticket alerts of the same slo and service; ServiceTargetDown
                      hides the burn-rate alerts of the same service), and its receivers are empty: no URL, token or
                      password is rendered anywhere in the configuration. The one exception is the receiver remediation
                      (docs/adr/0030-automated-remediation.md): exactly one webhook to the remediation Service in
                      observability, with no credentials, sending resolved notifications; its route must be the first,
                      with continue: true and group_by "...", and match by name exactly the assist alerts of
                      docs/remediation/catalogue.md; no other route may continue
  alertmanager-remediation LABEL BASE_RENDER
                      the alertmanager check on the render with values-remediation-true.yaml (stdin), which must have the
                      remediation receiver and route, and the same configuration as BASE_RENDER (the render without the
                      file) once they are taken out
  remediation-rbac LABEL ADR
                      the RBAC the remediation chart renders (stdin) is the RBAC block of ADR exactly: the same
                      ServiceAccount, the same ClusterRole and Role rules (every API group, resource, verb and resource
                      name), the same bindings, no other role or binding, and the Deployment uses that ServiceAccount.
                      Any extra or missing verb or resource is named
  grafana-datasources LABEL
                      the data sources Grafana provisions (the ConfigMap with the label grafana_datasource) are the
                      Prometheus, Alertmanager, Loki and Tempo ones with unique uids; the Loki derived field links to Tempo by uid and
                      its regular expression finds the trace id in a request log line in the format each service
                      writes and in no other; the Tempo trace-to-logs link points at Loki by uid with a time shift on
                      both sides and a query that uses the trace id; no service graph or node graph is turned on
  alloy LABEL         the Alloy configuration reads logs only with loki.source.kubernetes (no file or CRD source), from
                      exactly the namespaces data and shop, turns no part of a log line into a label (the level goes
                      to structured metadata), and its role cannot read Secrets or ConfigMaps
  crds LABEL APPSET   the Prometheus Operator CRDs are rendered and well formed (kubeconform has no schema for the
                      CustomResourceDefinition kind, so this is the check on them): the CRDs the platform relies on
                      exist, each has one storage version and a schema, and, because the large ones exceed what
                      client-side apply can store in an annotation, the ApplicationSet that deploys the chart
                      syncs with ServerSideApply=true
  loki-queries DIR    prints, one per line (dashboard, panel, query type, query, tab separated), every Loki query of the
                      dashboards in DIR with the Grafana variables filled in, with "All" selected and with concrete
                      values; scripts/observability-check.sh runs them against a Loki image
  slo-rules LABEL SOURCE...
                      the PrometheusRule "slo" holds, for every SLO, the recording rules the burn-rate alerts need (the
                      objective, the error budget, the error ratio over 5m, 30m, 1h, 2h, 6h, 1d, 3d and 30d, and the number
                      of events over 1h, 6h, 1d and 3d), named slo:<what>:<unit>[_<window>] with the labels slo and service;
                      objective + budget = 1; the four alerts per SLO (page 14.4x over 1h and 5m, page 6x over 6h and 30m,
                      ticket 3x over 1d and 2h, ticket 1x over 3d and 6h) use exactly those windows and burn rates and have
                      the minimum-event guard, a severity, the service label (and the slo label for burn rates), a summary, a description and a
                      runbook_url that ends in docs/runbooks/alerts.md#<anchor>; the rules use only metric names confirmed
                      in a SOURCE (service code), leave the operational routes out of every gateway HTTP selector, leave
                      client errors out of the availability SLI, and use a histogram threshold (le) that is a bucket
                      boundary of the services' histogram
  network-policies LABEL [aws|gcp]
                      the rendered policies of a namespace or a release: every pod (Deployment, StatefulSet, Job) is
                      selected by a default deny for Ingress and Egress that lists no rule, every allow has a sync wave
                      lower than the deny it goes with, and no rule is empty, without ports, or open to a whole range (the one exception: an
                      egress policy with the annotation platform.example/internet-egress, which says why, and TCP 443 only).
                      A range wider than a /8 counts as open. With gcp one rule without a peer is accepted: egress of the Prometheus
                      pods on TCP 10250, with the reason in the annotation platform.example/any-destination (the kubelets, which no
                      peer identifies on Dataplane V2)
  kyverno LABEL APPSET
                      the Kyverno render (with --include-crds) is safe and small: the four controllers have requests and
                      limits and request under 600m CPU and 1Gi of memory with their replicas; the webhooks fail open
                      (--forceFailurePolicyIgnore) and skip kube-system, kube-node-lease, argocd and kyverno; metrics are on
                      port 8000; no webhook configuration and no Helm pre-delete hook is rendered; and the ApplicationSet (APPSET)
                      syncs with ServerSideApply=true when a CRD is larger than 256 KiB, to the kyverno namespace at the
                      restricted level, for clusters labelled platform.example/policy=true
  policies LABEL MODE IMAGES_YAML VERIFY_SCRIPT
                      the rendered admission policies (platform/security/policies; MODE audit or enforce): ValidatingPolicy and
                      ImageValidatingPolicy of policies.kyverno.io/v1 only; every one scoped to shop, failing open, skipping the exempt
                      label, matching pods and no subresource (the ephemeral debug container) with autogen for Deployments, Jobs and
                      CronJobs; nothing Deny in audit mode, everything but the signature policy Deny in enforce mode; the registry of
                      IMAGES_YAML; and the signature policy with the issuer, identity, transparency log, SBOM and provenance of
                      VERIFY_SCRIPT and nothing looser
  policy-labels LABEL NAMESPACE...
                      read all the charts together (policies, services, data layer, stack, operators): every label a
                      NetworkPolicy selects or names pods by is carried by a pod, Service or monitor selector in the
                      manifests, and every namespace it names is one of NAMESPACE...
  project-fit LABEL PROJECT DEFAULT_NAMESPACE
                      every rendered resource is allowed by the AppProject file: its kind, and its namespace
                      (DEFAULT_NAMESPACE where the manifest names none)

The per-chart checks read a multi-document YAML stream (the output of `helm template`) on stdin.

Usage: helm template ... | chart-contract-check.py hooks|secret-jobs|postgres-gate|restricted|ephemeral|grafana-admin|digest-pinned|loki|tempo|alertmanager|grafana-datasources|alloy LABEL
       helm template ... | chart-contract-check.py network-policies LABEL [aws|gcp]
       helm template ... --include-crds | chart-contract-check.py kyverno LABEL APPLICATIONSET_FILE
       helm template ... | chart-contract-check.py policies LABEL audit|enforce IMAGES_YAML VERIFY_SCRIPT
       helm template ... | chart-contract-check.py policy-labels LABEL NAMESPACE...
       helm template ... | chart-contract-check.py project-fit LABEL PROJECT_FILE DEFAULT_NAMESPACE
       helm template ... --include-crds | chart-contract-check.py crds LABEL APPLICATIONSET_FILE
       helm template ... | chart-contract-check.py dashboards LABEL DASHBOARD_DIR STACK_VALUES SOURCE...
       helm template ... | chart-contract-check.py slo-rules LABEL SOURCE...
       chart-contract-check.py waves platform/argocd/apps platform/argocd/README.md
       chart-contract-check.py server-side-diff platform/argocd/apps
"""

import base64
import glob
import json
import os
import re
import sys
import tarfile

import yaml

# A bare "=" in a CRD (an enum value) is the YAML 1.1 "value" tag, which PyYAML cannot construct. Read it as text.
yaml.SafeLoader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))

HELM_HOOK = "helm.sh/hook"
ARGO_HOOK = "argocd.argoproj.io/hook"
WAVE = "argocd.argoproj.io/sync-wave"
COMPARE_OPTIONS = "argocd.argoproj.io/compare-options"
WRITE_VERBS = {"create", "patch", "update", "*"}


def annotations(doc):
    return (doc.get("metadata") or {}).get("annotations") or {}


def name_of(doc):
    return "{}/{}".format(doc.get("kind", "?"), (doc.get("metadata") or {}).get("name", "?"))


def is_hook(doc):
    ann = annotations(doc)
    return HELM_HOOK in ann or ARGO_HOOK in ann


def load_stdin():
    return [d for d in yaml.safe_load_all(sys.stdin) if isinstance(d, dict) and d.get("kind")]


def pod_template(job):
    return ((job.get("spec") or {}).get("template") or {}).get("spec") or {}


def script_text(job):
    parts = []
    for c in pod_template(job).get("containers", []):
        parts.extend(str(x) for x in (c.get("command") or []))
        parts.extend(str(x) for x in (c.get("args") or []))
    return "\n".join(parts)


def creates_secrets(job, docs):
    """True if the Job's service account may write Secrets, or its script calls the Secrets API to write."""
    sa = pod_template(job).get("serviceAccountName", "default")
    ns = (job.get("metadata") or {}).get("namespace")
    roles = {}
    for d in docs:
        if d["kind"] in ("Role", "ClusterRole"):
            roles[(d["kind"], (d.get("metadata") or {}).get("namespace"), d["metadata"]["name"])] = d
    for d in docs:
        if d["kind"] not in ("RoleBinding", "ClusterRoleBinding"):
            continue
        bound = any(
            s.get("kind") == "ServiceAccount" and s.get("name") == sa and s.get("namespace", ns) == ns
            for s in d.get("subjects") or []
        )
        if not bound:
            continue
        ref = d["roleRef"]
        key = (ref["kind"], (d.get("metadata") or {}).get("namespace") if ref["kind"] == "Role" else None, ref["name"])
        role = roles.get(key)
        for rule in (role or {}).get("rules") or []:
            if "secrets" in (rule.get("resources") or []) and WRITE_VERBS & set(rule.get("verbs") or []):
                return True
    text = script_text(job)
    return bool(re.search(r"secrets", text) and re.search(r"-X +POST|kubectl +(create|apply)|--request +POST", text))


def check_hooks(docs, label):
    regular = [d for d in docs if not is_hook(d)]
    if regular:
        return []
    return [
        "{}: the chart renders only hook resources ({}). Argo CD has nothing to compare, reports the "
        "Application Synced and Healthy without a sync, and the hooks never run. Add at least one "
        "ordinary resource (for example the RBAC objects) so the Application syncs.".format(
            label, ", ".join(sorted(name_of(d) for d in docs)) or "nothing at all"
        )
    ]


def check_secret_jobs(docs, label):
    problems = []
    for d in docs:
        if d["kind"] != "Job" or HELM_HOOK not in annotations(d):
            continue
        if creates_secrets(d, docs):
            problems.append(
                "{}: {} creates Secrets and is a Helm hook ({}). Use an Argo CD hook ({}: Sync or PreSync) "
                "with ordinary RBAC resources in the chart.".format(label, name_of(d), annotations(d)[HELM_HOOK], ARGO_HOOK)
            )
    return problems


def check_postgres_gate(docs, label):
    problems = []
    clusters = [d for d in docs if d["kind"] == "Cluster" and str(d.get("apiVersion", "")).startswith("postgresql.cnpg.io/")]
    if not clusters:
        return ["{}: no CloudNativePG Cluster rendered".format(label)]
    secrets = set()
    for c in clusters:
        for role in ((c.get("spec") or {}).get("managed") or {}).get("roles") or []:
            ref = (role.get("passwordSecret") or {}).get("name")
            if ref:
                secrets.add(ref)
    if not secrets:
        problems.append("{}: the Cluster has no managed role with a passwordSecret; the gate has nothing to wait for".format(label))
    gates = [
        d
        for d in docs
        if d["kind"] == "Job" and "PreSync" in annotations(d).get(ARGO_HOOK, "").replace(" ", "").split(",")
    ]
    if not gates:
        return problems + [
            "{}: the chart has no PreSync gate Job. Without it the Cluster is applied before the role Secrets "
            "exist and the managed roles stay pending-reconciliation (ADR-0018).".format(label)
        ]
    gate = gates[0]
    text = script_text(gate)
    for s in sorted(secrets):
        if s not in text:
            problems.append("{}: the gate {} does not wait for Secret {}".format(label, name_of(gate), s))
    readable = set()
    for d in docs:
        if d["kind"] == "Role":
            for rule in d.get("rules") or []:
                if "secrets" in (rule.get("resources") or []) and "get" in (rule.get("verbs") or []):
                    readable.update(rule.get("resourceNames") or [])
    for s in sorted(secrets - readable):
        problems.append("{}: no Role lets the gate read Secret {}".format(label, s))
    return problems


WORKLOAD_KINDS = ("Deployment", "Rollout", "StatefulSet", "DaemonSet", "ReplicaSet", "Job", "Pod", "CronJob")
CLUSTER_SCOPED = {
    "Namespace",
    "CustomResourceDefinition",
    "ClusterRole",
    "ClusterRoleBinding",
    "PersistentVolume",
    "StorageClass",
    "PriorityClass",
    "APIService",
    "MutatingWebhookConfiguration",
    "ValidatingWebhookConfiguration",
    "IngressClass",
    "ClusterIssuer",
    "ClusterPolicy",
    "ValidatingPolicy",
    "ImageValidatingPolicy",
    "MutatingPolicy",
    "GeneratingPolicy",
    "DeletingPolicy",
    "IngressClassParams",
    "ClusterSecretStore",
    "ClusterExternalSecret",
    "ClusterPushSecret",
    "ClusterGenerator",
}
# Volume types the restricted Pod Security level allows.
RESTRICTED_VOLUMES = {"configMap", "csi", "downwardAPI", "emptyDir", "ephemeral", "persistentVolumeClaim", "projected", "secret"}


def pod_specs(docs):
    """(name, pod spec, pod template metadata) for every workload in the stream."""
    for d in docs:
        kind = d["kind"]
        if kind not in WORKLOAD_KINDS:
            continue
        if kind == "Pod":
            yield name_of(d), d.get("spec") or {}, d.get("metadata") or {}
            continue
        spec = d.get("spec") or {}
        template = (spec.get("jobTemplate") or {}).get("spec", {}).get("template") if kind == "CronJob" else spec.get("template")
        template = template or {}
        yield name_of(d), template.get("spec") or {}, template.get("metadata") or {}


def check_restricted(docs, label):
    problems = []

    def fail(where, message):
        problems.append("{}: {} {}".format(label, where, message))

    for where, spec, _meta in pod_specs(docs):
        for flag in ("hostNetwork", "hostPID", "hostIPC"):
            if spec.get(flag):
                fail(where, "sets {}, which the restricted level does not allow".format(flag))
        for v in spec.get("volumes") or []:
            kinds = set(v) - {"name"}
            if not kinds <= RESTRICTED_VOLUMES:
                fail(where, "uses the volume type {} ({}), which the restricted level does not allow".format(
                    ", ".join(sorted(kinds - RESTRICTED_VOLUMES)), v.get("name")))
        pod_sc = spec.get("securityContext") or {}
        for c in (spec.get("containers") or []) + (spec.get("initContainers") or []):
            sc = c.get("securityContext") or {}
            name = "container " + c.get("name", "?")
            for port in c.get("ports") or []:
                if port.get("hostPort"):
                    fail(where, "{} uses hostPort {}".format(name, port["hostPort"]))
            if sc.get("privileged"):
                fail(where, "{} is privileged".format(name))
            if sc.get("allowPrivilegeEscalation") is not False:
                fail(where, "{}: allowPrivilegeEscalation must be false".format(name))
            caps = sc.get("capabilities") or {}
            if "ALL" not in (caps.get("drop") or []):
                fail(where, "{} must drop ALL capabilities".format(name))
            if set(caps.get("add") or []) - {"NET_BIND_SERVICE"}:
                fail(where, "{} adds capabilities other than NET_BIND_SERVICE".format(name))
            if not (sc.get("runAsNonRoot") is True or pod_sc.get("runAsNonRoot") is True):
                fail(where, "{}: runAsNonRoot must be true".format(name))
            if sc.get("runAsUser", pod_sc.get("runAsUser")) == 0:
                fail(where, "{} runs as user 0".format(name))
            seccomp = (sc.get("seccompProfile") or pod_sc.get("seccompProfile") or {}).get("type")
            if seccomp not in ("RuntimeDefault", "Localhost"):
                fail(where, "{} needs a seccomp profile (RuntimeDefault)".format(name))
    # The pods of a Prometheus resource are created by the operator at run time and cannot be rendered. The pod
    # settings it is given are checked here; the container settings the operator adds are not visible offline.
    for d in docs:
        if d["kind"] not in ("Prometheus", "Alertmanager"):
            continue
        spec = d.get("spec") or {}
        sc = spec.get("securityContext") or {}
        where = name_of(d)
        if sc.get("runAsNonRoot") is not True:
            fail(where, "securityContext.runAsNonRoot must be true")
        if (sc.get("seccompProfile") or {}).get("type") not in ("RuntimeDefault", "Localhost"):
            fail(where, "securityContext needs a seccomp profile (RuntimeDefault)")
        if spec.get("hostNetwork"):
            fail(where, "sets hostNetwork")
    return problems


def check_ephemeral(docs, label):
    problems = []
    for d in docs:
        where = name_of(d)
        if d["kind"] in ("PersistentVolumeClaim", "Ingress"):
            problems.append("{}: {} is rendered, which the default profile must not".format(label, where))
        if d["kind"] == "Service" and (d.get("spec") or {}).get("type") in ("LoadBalancer", "NodePort"):
            problems.append("{}: {} is a {} Service; access is by port-forward only".format(label, where, d["spec"]["type"]))
        if d["kind"] == "StatefulSet" and (d.get("spec") or {}).get("volumeClaimTemplates"):
            problems.append("{}: {} has volume claim templates".format(label, where))
        if d["kind"] in ("Prometheus", "Alertmanager") and (d.get("spec") or {}).get("storage"):
            problems.append("{}: {} has persistent storage configured; the default profile uses emptyDir".format(label, where))
    for where, spec, _meta in pod_specs(docs):
        for v in spec.get("volumes") or []:
            if "persistentVolumeClaim" in v:
                problems.append("{}: {} mounts the claim {}".format(label, where, v["persistentVolumeClaim"].get("claimName")))
    return problems


def check_grafana_admin(docs, label):
    problems = []
    deployments = [d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"].endswith("-grafana")]
    if not deployments:
        return ["{}: no Grafana Deployment rendered".format(label)]
    wanted = {"GF_SECURITY_ADMIN_USER": "admin-user", "GF_SECURITY_ADMIN_PASSWORD": "admin-password"}
    for dep in deployments:
        found = {}
        for c in dep["spec"]["template"]["spec"]["containers"]:
            for e in c.get("env") or []:
                if e["name"] in wanted:
                    found[e["name"]] = e
                if re.search(r"PASSWORD|SECRET", e["name"], re.I) and "value" in e:
                    problems.append("{}: {} sets {} to a literal value".format(label, name_of(dep), e["name"]))
        for var, key in sorted(wanted.items()):
            ref = ((found.get(var) or {}).get("valueFrom") or {}).get("secretKeyRef") or {}
            if ref.get("name") != "grafana-admin" or ref.get("key") != key:
                problems.append("{}: {} must read {} from the key {} of the Secret grafana-admin".format(label, name_of(dep), var, key))
    for d in docs:
        if d["kind"] == "Secret":
            data = dict(d.get("data") or {}, **(d.get("stringData") or {}))
            if any("password" in k.lower() for k in data):
                problems.append("{}: {} carries a password".format(label, name_of(d)))
    return problems


def check_digest_pinned(docs, label):
    problems = []
    for where, spec, _meta in pod_specs(docs):
        for c in (spec.get("containers") or []) + (spec.get("initContainers") or []):
            if not re.search(r"@sha256:[0-9a-f]{64}$", str(c.get("image", ""))):
                problems.append("{}: {} container {} image {} is not pinned by digest".format(label, where, c.get("name"), c.get("image")))
    return problems


def _config_map(docs, name):
    for d in docs:
        if d["kind"] == "ConfigMap" and (d.get("metadata") or {}).get("name") == name:
            return d.get("data") or {}
    return None


def check_loki(docs, label):
    """The Loki configuration the chart renders: one tenant, TSDB schema v13, filesystem storage, retention on."""
    data = _config_map(docs, "loki")
    if data is None or "config.yaml" not in data:
        return ["{}: no ConfigMap loki with a config.yaml".format(label)]
    cfg = yaml.safe_load(data["config.yaml"]) or {}
    problems = []

    def fail(message):
        problems.append("{}: {}".format(label, message))

    if cfg.get("auth_enabled") is not False:
        fail("auth_enabled must be false (single tenant)")
    configs = (cfg.get("schema_config") or {}).get("configs") or []
    if not configs:
        fail("schema_config has no entry")
    else:
        newest = sorted(configs, key=lambda c: str(c.get("from")))[-1]
        if newest.get("store") != "tsdb" or newest.get("schema") != "v13":
            fail("the newest schema entry must be store tsdb, schema v13 (it is {}, {})".format(newest.get("store"), newest.get("schema")))
    if "filesystem" not in ((cfg.get("common") or {}).get("storage") or {}):
        fail("common.storage must be the filesystem; object storage needs a bucket and a role this profile does not have")
    if (cfg.get("compactor") or {}).get("retention_enabled") is not True:
        fail("compactor.retention_enabled must be true")
    limits = cfg.get("limits_config") or {}
    retention = str(limits.get("retention_period", ""))
    if not re.fullmatch(r"\d+h", retention) or int(retention[:-1]) > 168:
        fail("limits_config.retention_period must be set in hours and be at most 168h (it is '{}')".format(retention))
    for key in ("ingestion_rate_mb", "ingestion_burst_size_mb", "per_stream_rate_limit", "max_line_size"):
        if not limits.get(key):
            fail("limits_config.{} must be set".format(key))
    return problems


def check_tempo(docs, label):
    """The Tempo configuration the chart renders: one tenant, local storage, short retention, OTLP only."""
    data = _config_map(docs, "tempo")
    if data is None or "tempo.yaml" not in data:
        return ["{}: no ConfigMap tempo with a tempo.yaml".format(label)]
    cfg = yaml.safe_load(data["tempo.yaml"]) or {}
    problems = []

    def fail(message):
        problems.append("{}: {}".format(label, message))

    if cfg.get("multitenancy_enabled") is not False:
        fail("multitenancy_enabled must be false (single tenant)")
    backend = (((cfg.get("storage") or {}).get("trace")) or {}).get("backend")
    if backend != "local":
        fail("storage.trace.backend must be local; object storage needs a bucket and a role this profile does not have (it is {})".format(backend))
    retention = str((((cfg.get("compactor") or {}).get("compaction")) or {}).get("block_retention", ""))
    if not re.fullmatch(r"\d+h", retention) or int(retention[:-1]) > 72:
        fail("compactor.compaction.block_retention must be set in hours and be at most 72h (it is '{}')".format(retention))
    receivers = ((cfg.get("distributor") or {}).get("receivers")) or {}
    if sorted(receivers) != ["otlp"]:
        fail("the distributor must receive only otlp (it has {})".format(", ".join(sorted(receivers)) or "no receiver"))
    else:
        protocols = sorted((receivers["otlp"] or {}).get("protocols") or {})
        if protocols != ["grpc", "http"]:
            fail("the otlp receiver must have the protocols grpc and http (it has {})".format(", ".join(protocols) or "none"))
    if "metrics_generator" in cfg:
        fail("the metrics generator needs a remote-write endpoint and is off in this profile")
    if (cfg.get("usage_report") or {}).get("reporting_enabled") is not False:
        fail("usage_report.reporting_enabled must be false")
    return problems


# Request log lines in the format the services write (apps/README.md): one compact JSON object, the trace id as
# "trace_id" with 32 lower-case hex digits (the W3C trace id, which every service takes from the traceparent header or
# makes). Go (gateway, notifier), Python (orders) and Java (payments) differ in the timestamp and nothing else that
# matters here.
TRACE_ID_SAMPLES = [
    ("gateway", '{"timestamp":"2026-10-31T22:04:24.479+00:00","level":"info","message":"request","service":"gateway","request_id":"5de8b2f4-9a1d-4983-8621-f5139aa6aeb1","trace_id":"343160a1f0116b35eab91f1166aa2d76","method":"GET","route":"/readyz","status":200,"duration_ms":7.144}',
     "343160a1f0116b35eab91f1166aa2d76"),
    ("orders", '{"timestamp":"2026-10-31T22:04:24.947+00:00","level":"info","message":"request","service":"orders","request_id":"1a106aea-b94a-42c1-a62c-74e1e4bf3b28","trace_id":"4d882ad0c96aa04fd94d935e7fbc3a40","method":"GET","route":"/healthz","status":200,"duration_ms":0.566}',
     "4d882ad0c96aa04fd94d935e7fbc3a40"),
    ("payments", '{"timestamp":"2026-10-31T22:04:25.910Z","level":"info","message":"request","service":"payments","request_id":"70bbda7d-d590-4cf5-a9a5-da0c407e56ec","trace_id":"844318253e7de74d01eb0f1dddc41a7b","method":"GET","route":"/readyz","status":200,"duration_ms":1.21}',
     "844318253e7de74d01eb0f1dddc41a7b"),
]
# Lines that carry something like a trace id and must not match: the notifier's event line (a traceparent, not a
# trace_id), a short id, an upper-case id, a line with spaces after the colon (not what the services write) and a line
# with no trace at all (PostgreSQL).
TRACE_ID_NEGATIVES = [
    '{"level":"info","message":"event","request_id":"abc","traceparent":"00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"}',
    '{"message":"request","trace_id":"4bf92f3577b34da6"}',
    '{"message":"request","trace_id":"4BF92F3577B34DA6A3CE929D0E0E4736"}',
    '{"message":"request", "trace_id": "4bf92f3577b34da6a3ce929d0e0e4736"}',
    '{"message":"request","trace_id":"4bf92f3577b34da6a3ce929d0e0e47360"}',
    "LOG:  checkpoint starting: time",
]


def _unescape(value):
    """Grafana's provisioning turns $$ into a dollar sign; the rendered file has the doubled form."""
    return str(value).replace("$$", "$")


AM_REQUIRED_INHIBITIONS = (
    # (source matchers, target matchers, equal labels)
    ({"severity = \"page\""}, {"severity = \"ticket\""}, ["slo", "service"]),
    ({"alertname = \"ServiceTargetDown\""}, {"alertname =~ \"SLOBurnRate.*\""}, ["service"]),
)
AM_SECRET_WORDS = re.compile(r"(?i)(url|token|password|secret|key|webhook|api_|routing_key|auth|smtp|http_config|_configs)")


AM_REMEDIATION_RECEIVER = "remediation"
AM_REMEDIATION_URL = "http://remediation.observability.svc.cluster.local:8080/v1/alerts"
AM_REMEDIATION_WEBHOOK_KEYS = {"url", "send_resolved", "max_alerts", "timeout"}
CATALOGUE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs", "remediation", "catalogue.md")


def catalogue_verdicts(path=CATALOGUE):
    """{alert: verdict} from the summary table of docs/remediation/catalogue.md."""
    verdicts = {}
    for line in open(path, encoding="utf-8"):
        m = re.match(r"^\| `([A-Za-z]+)` \| [a-z]+ \| (automate|assist|never) \|", line)
        if m:
            verdicts[m.group(1)] = m.group(2)
    return verdicts


def remediation_receiver_problems(receiver):
    """The remediation receiver: one webhook to the service inside the cluster, no credentials, nothing else."""
    problems = []
    extra = set(receiver) - {"name", "webhook_configs"}
    if extra:
        problems.append("the receiver remediation may only have webhook_configs (it also has {})".format(", ".join(sorted(extra))))
    hooks = receiver.get("webhook_configs") or []
    if len(hooks) != 1:
        return problems + ["the receiver remediation must have exactly one webhook (it has {})".format(len(hooks))]
    hook = hooks[0] or {}
    extra = set(hook) - AM_REMEDIATION_WEBHOOK_KEYS
    if extra:
        problems.append("the remediation webhook may only set {} (it also sets {}); no credentials, no url_file".format(
            ", ".join(sorted(AM_REMEDIATION_WEBHOOK_KEYS)), ", ".join(sorted(extra))))
    if hook.get("url") != AM_REMEDIATION_URL:
        problems.append("the remediation webhook must post to {} (it posts to {})".format(AM_REMEDIATION_URL, hook.get("url")))
    if hook.get("send_resolved") is not True:
        problems.append("the remediation webhook must send resolved notifications (send_resolved: true)")
    return problems


def remediation_route_problems(child, verdicts=None):
    """The route to the remediation service: continue, every alert on its own, and a matcher that lists exactly the assist
    alerts of the catalogue by name."""
    problems = []
    verdicts = verdicts if verdicts is not None else catalogue_verdicts()
    assist = sorted(a for a, v in verdicts.items() if v == "assist")
    if child.get("continue") is not True:
        problems.append("the remediation route must have continue: true, or the page and ticket routes stop seeing its alerts")
    if child.get("group_by") != ["..."]:
        problems.append("the remediation route must group by \"...\" so every alert is its own notification (it groups by {})".format(child.get("group_by")))
    if child.get("routes"):
        problems.append("the remediation route has routes of its own")
    matchers = child.get("matchers") or []
    m = re.fullmatch(r'alertname =~ "([^"]+)"', matchers[0]) if len(matchers) == 1 else None
    if not m:
        return problems + ["the remediation route must have exactly one matcher, alertname =~ \"...\" (it has {})".format(matchers)]
    pattern = m.group(1)
    if re.search(r"[.*+?\[\]{}\\^$]", pattern):
        problems.append("the remediation matcher must list alert names, not a pattern that could match others ({})".format(pattern))
    matched = sorted(a for a in verdicts if re.fullmatch(pattern, a))
    missing = sorted(set(assist) - set(matched))
    extra = sorted(set(matched) - set(assist))
    if missing:
        problems.append("the remediation route misses assist alerts of the catalogue: {}".format(", ".join(missing)))
    if extra:
        problems.append("the remediation route matches alerts that are not assist in the catalogue: {}".format(", ".join(extra)))
    return problems


def alertmanager_config(docs):
    """The configuration from the Secret alertmanager-<name> of the rendered Alertmanager, or None."""
    names = [(d.get("metadata") or {}).get("name") for d in docs if d.get("kind") == "Alertmanager"]
    for d in docs:
        if d.get("kind") == "Secret" and names and (d.get("metadata") or {}).get("name") == "alertmanager-" + str(names[0]):
            raw = (d.get("data") or {}).get("alertmanager.yaml")
            text = base64.b64decode(raw).decode("utf-8") if raw else (d.get("stringData") or {}).get("alertmanager.yaml")
            return yaml.safe_load(text) if text else None
    return None


RBAC_KINDS = ("ServiceAccount", "ClusterRole", "ClusterRoleBinding", "Role", "RoleBinding")


def adr_rbac(adr_path):
    """The objects of the first yaml block under the heading "### The RBAC" of the ADR."""
    text = open(adr_path, encoding="utf-8").read()
    m = re.search(r"^### The RBAC\n(.*?)^```yaml\n(.*?)^```", text, re.S | re.M)
    if not m:
        return None
    return [d for d in yaml.safe_load_all(m.group(2)) if d]


def rbac_grants(doc):
    """(apiGroup, resource, resourceName or *, verb) for every combination a ClusterRole or Role rule grants."""
    out = set()
    for rule in doc.get("rules") or []:
        for group in rule.get("apiGroups") or [None]:
            for resource in rule.get("resources") or [None]:
                for name in rule.get("resourceNames") or ["*"]:
                    for verb in rule.get("verbs") or [None]:
                        out.add((group, resource, name, verb))
    return out


def check_remediation_rbac(docs, label, adr_path):
    problems = []

    def fail(message):
        problems.append("{}: {}".format(label, message))

    want = adr_rbac(adr_path)
    if not want:
        return ["{}: no RBAC yaml block under \"### The RBAC\" in {}".format(label, adr_path)]

    def key(d):
        return (d.get("kind"), (d.get("metadata") or {}).get("name"), (d.get("metadata") or {}).get("namespace"))

    rendered = {key(d): d for d in docs if d.get("kind") in RBAC_KINDS}
    expected = {key(d): d for d in want if d.get("kind") in RBAC_KINDS}
    for k in sorted(set(rendered) - set(expected), key=str):
        fail("renders {} {} (namespace {}), which the ADR does not have".format(*k))
    for k in sorted(set(expected) - set(rendered), key=str):
        fail("does not render {} {} (namespace {}) of the ADR".format(*k))
    for k in sorted(set(rendered) & set(expected), key=str):
        got, exp = rendered[k], expected[k]
        if k[0] in ("ClusterRole", "Role"):
            g, e = rbac_grants(got), rbac_grants(exp)
            for group, resource, name, verb in sorted(g - e, key=str):
                fail("{} {} grants the verb {} on {}{}{}, which the ADR does not".format(k[0], k[1], verb, resource,
                     " in the API group " + group if group else " (core API group)", "" if name == "*" else " named " + name))
            for group, resource, name, verb in sorted(e - g, key=str):
                fail("{} {} lacks the verb {} on {}{}{} that the ADR grants".format(k[0], k[1], verb, resource,
                     " in the API group " + group if group else " (core API group)", "" if name == "*" else " named " + name))
            if any(r.get("nonResourceURLs") for r in got.get("rules") or []):
                fail("{} {} grants non-resource URLs".format(k[0], k[1]))
            if got.get("aggregationRule"):
                fail("{} {} has an aggregation rule".format(k[0], k[1]))
        elif k[0] in ("ClusterRoleBinding", "RoleBinding"):
            if got.get("roleRef") != exp.get("roleRef"):
                fail("{} {} refers to {} (the ADR: {})".format(k[0], k[1], got.get("roleRef"), exp.get("roleRef")))
            if got.get("subjects") != exp.get("subjects"):
                fail("{} {} binds {} (the ADR: {})".format(k[0], k[1], got.get("subjects"), exp.get("subjects")))
    accounts = {(d.get("metadata") or {}).get("name") for d in want if d.get("kind") == "ServiceAccount"}
    for d in docs:
        if d.get("kind") == "Deployment":
            spec = ((d.get("spec") or {}).get("template") or {}).get("spec") or {}
            if spec.get("serviceAccountName") not in accounts:
                fail("{} runs as {}, not the ADR's service account".format(name_of(d), spec.get("serviceAccountName")))
    return problems


def check_alertmanager_remediation(docs, label, base_file):
    """The render with values-remediation-true.yaml (stdin) against the render without it (base_file): the same
    configuration plus the remediation receiver and its route first, and nothing else changed."""
    problems = check_alertmanager(docs, label)
    config = alertmanager_config(docs)
    base = alertmanager_config([d for d in yaml.safe_load_all(open(base_file, encoding="utf-8")) if isinstance(d, dict) and d.get("kind")])
    if config is None or base is None:
        return problems + ["{}: no Alertmanager configuration to compare".format(label)]
    receivers = [r for r in config.get("receivers") or [] if r.get("name") != AM_REMEDIATION_RECEIVER]
    if len(receivers) == len(config.get("receivers") or []):
        problems.append("{}: the receiver remediation is not there".format(label))
    routes = list((config.get("route") or {}).get("routes") or [])
    if not routes or routes[0].get("receiver") != AM_REMEDIATION_RECEIVER:
        return problems + ["{}: the first route does not send to the receiver remediation".format(label)]
    stripped = dict(config, receivers=receivers, route=dict(config["route"], routes=routes[1:]))
    for key in sorted(set(stripped) | set(base)):
        if stripped.get(key) != base.get(key):
            problems.append("{}: without the remediation route and receiver, {} differs from the render without values-remediation-true.yaml".format(label, key))
    return problems


def check_alertmanager(docs, label):
    problems = []

    def fail(message):
        problems.append("{}: {}".format(label, message))

    ams = [d for d in docs if d.get("kind") == "Alertmanager"]
    if len(ams) != 1:
        return ["{}: expected exactly one Alertmanager, found {}".format(label, len(ams))]
    am = ams[0]
    name = (am.get("metadata") or {}).get("name")
    spec = am.get("spec") or {}
    if spec.get("replicas") != 1:
        fail("the Alertmanager must have one replica (it has {})".format(spec.get("replicas")))
    res = spec.get("resources") or {}
    for kind in ("requests", "limits"):
        for resource in ("cpu", "memory"):
            if not (res.get(kind) or {}).get(resource):
                fail("the Alertmanager needs resources.{}.{}".format(kind, resource))
    if spec.get("listenLocal"):
        fail("the Alertmanager listens on localhost only, so Prometheus cannot reach it")
    if any(d.get("kind") == "Ingress" for d in docs):
        fail("an Ingress is rendered; access is by port-forward only")
    services = [d for d in docs if d.get("kind") == "Service" and (d.get("metadata") or {}).get("name") == name]
    if not services or (services[0].get("spec") or {}).get("type", "ClusterIP") != "ClusterIP":
        fail("the Alertmanager Service must exist and be a ClusterIP Service")

    # Prometheus sends its alerts to it.
    wired = False
    for d in docs:
        if d.get("kind") == "Prometheus":
            for target in ((d.get("spec") or {}).get("alerting") or {}).get("alertmanagers") or []:
                wired = wired or (target.get("name") == name and target.get("namespace") == (am.get("metadata") or {}).get("namespace"))
    if not wired:
        fail("Prometheus does not send alerts to the Alertmanager {} (spec.alerting.alertmanagers)".format(name))

    # The configuration is held in the Secret alertmanager-<name>.
    secrets = [d for d in docs if d.get("kind") == "Secret" and (d.get("metadata") or {}).get("name") == "alertmanager-" + name]
    if not secrets:
        return problems + ["{}: no Secret alertmanager-{} with the configuration".format(label, name)]
    raw = (secrets[0].get("data") or {}).get("alertmanager.yaml")
    text = base64.b64decode(raw).decode("utf-8") if raw else (secrets[0].get("stringData") or {}).get("alertmanager.yaml")
    if not text:
        return problems + ["{}: the Secret has no alertmanager.yaml".format(label)]
    config = yaml.safe_load(text)

    receivers = {r.get("name"): r for r in config.get("receivers") or []}
    for needed in ("default", "page", "ticket"):
        if needed not in receivers:
            fail("the configuration has no receiver {}".format(needed))
    for rname, receiver in receivers.items():
        if rname == AM_REMEDIATION_RECEIVER:
            problems.extend("{}: {}".format(label, p) for p in remediation_receiver_problems(receiver))
            continue
        extra = set(receiver) - {"name"}
        if extra:
            fail("the receiver {} is not empty (it has {}); a real receiver is added through a Secret, not in this file".format(rname, ", ".join(sorted(extra))))
    unknown = set(receivers) - {"default", "page", "ticket", AM_REMEDIATION_RECEIVER}
    if unknown:
        fail("receivers other than default, page, ticket and remediation: {}".format(", ".join(sorted(str(u) for u in unknown))))
    if AM_SECRET_WORDS.search(yaml.safe_dump(config.get("global") or {})):
        fail("the global section holds something that looks like a URL, token or password")

    route = config.get("route") or {}
    if route.get("receiver") != "default":
        fail("the root route must send to the receiver default (it sends to {})".format(route.get("receiver")))
    if route.get("group_by") != ["alertname", "slo", "service"]:
        fail("the root route must group by alertname, slo and service (it groups by {})".format(route.get("group_by")))
    for key in ("group_wait", "group_interval", "repeat_interval"):
        if not route.get(key):
            fail("the root route needs {}".format(key))
    children = list(route.get("routes") or [])
    to_remediation = [i for i, c in enumerate(children) if c.get("receiver") == AM_REMEDIATION_RECEIVER]
    if to_remediation or AM_REMEDIATION_RECEIVER in receivers:
        if AM_REMEDIATION_RECEIVER not in receivers:
            fail("a route sends to the receiver remediation, which is not defined")
        if to_remediation != [0]:
            fail("exactly one route may send to the receiver remediation, and it must be the first (found at {})".format(to_remediation or "none"))
        else:
            problems.extend("{}: {}".format(label, p) for p in remediation_route_problems(children[0]))
            children = children[1:]
    for i, child in enumerate(children):
        if child.get("continue"):
            fail("only the remediation route may have continue: true (route {} with receiver {} has it)".format(i, child.get("receiver")))
    by_severity = {}
    for child in children:
        for m in child.get("matchers") or []:
            mm = re.fullmatch(r'severity = "(\w+)"', m)
            if mm:
                by_severity[mm.group(1)] = child.get("receiver")
        if child.get("routes"):
            fail("a sub-route has routes of its own; the tree is meant to be two routes deep")
    for severity in ("page", "ticket"):
        if by_severity.get(severity) != severity:
            fail("severity {} must be routed to the receiver {} (it goes to {})".format(severity, severity, by_severity.get(severity)))
    if set(by_severity) - {"page", "ticket"}:
        fail("only the severities page and ticket have routes (found {})".format(", ".join(sorted(by_severity))))

    rules = config.get("inhibit_rules") or []
    for source, target, equal in AM_REQUIRED_INHIBITIONS:
        found = any(set(r.get("source_matchers") or []) == source and set(r.get("target_matchers") or []) == target and sorted(r.get("equal") or []) == sorted(equal) for r in rules)
        if not found:
            fail("the inhibition from {} to {} on {} is missing".format(sorted(source), sorted(target), equal))
    return problems


def check_grafana_datasources(docs, label):
    """The data sources Grafana provisions, and the links between Loki and Tempo."""
    problems = []

    def fail(message):
        problems.append("{}: {}".format(label, message))

    sources = []
    for d in docs:
        if d.get("kind") == "ConfigMap" and ((d.get("metadata") or {}).get("labels") or {}).get("grafana_datasource") == "1":
            for text in (d.get("data") or {}).values():
                sources.extend((yaml.safe_load(text) or {}).get("datasources") or [])
    if not sources:
        return ["{}: no ConfigMap with the label grafana_datasource and a datasources list".format(label)]
    by_uid = {}
    for s in sources:
        uid = s.get("uid")
        if not uid:
            fail("the data source {} has no fixed uid".format(s.get("name")))
        elif uid in by_uid:
            fail("the uid {} is used by two data sources".format(uid))
        by_uid[uid] = s
    for uid, kind in (("prometheus", "prometheus"), ("alertmanager", "alertmanager"), ("loki", "loki"), ("tempo", "tempo")):
        if uid not in by_uid:
            fail("no data source with the uid {}".format(uid))
        elif by_uid[uid].get("type") != kind:
            fail("the data source {} must be of type {} (it is {})".format(uid, kind, by_uid[uid].get("type")))
    if problems:
        return problems

    if ":9093" not in str(by_uid["alertmanager"].get("url", "")):
        fail("the Alertmanager data source must point at port 9093 of the Alertmanager Service (it is {})".format(by_uid["alertmanager"].get("url")))
    if (by_uid["alertmanager"].get("jsonData") or {}).get("handleGrafanaManagedAlerts"):
        fail("the Alertmanager data source must not handle Grafana-managed alerts: Grafana has no alerts of its own here")
    loki, tempo = by_uid["loki"], by_uid["tempo"]
    derived = (loki.get("jsonData") or {}).get("derivedFields") or []
    if len(derived) != 1:
        fail("the Loki data source must have exactly one derived field (it has {})".format(len(derived)))
    for field in derived:
        if field.get("name") != "trace_id":
            fail("the derived field must be named trace_id (it is {})".format(field.get("name")))
        target = by_uid.get(field.get("datasourceUid"))
        if target is None or target.get("type") != "tempo":
            fail("the derived field must link to the Tempo data source by its uid (it links to {})".format(field.get("datasourceUid")))
        if field.get("matcherType") != "regex":
            fail("the derived field must use matcherType regex (it is {})".format(field.get("matcherType")))
        if _unescape(field.get("url", "")) != "${__value.raw}":
            fail("the derived field url must be $${{__value.raw}} in the file, the value the regex captured (it is {})".format(field.get("url")))
        try:
            rx = re.compile(str(field.get("matcherRegex", "")))
        except re.error as e:
            fail("the derived field regular expression does not compile: {}".format(e))
            continue
        if rx.groups != 1:
            fail("the derived field regular expression must have exactly one group, the trace id (it has {})".format(rx.groups))
            continue
        for service, line, want in TRACE_ID_SAMPLES:
            m = rx.search(line)
            if not m or m.group(1) != want:
                fail("the derived field regular expression does not find the trace id in a {} log line".format(service))
        for line in TRACE_ID_NEGATIVES:
            if rx.search(line):
                fail("the derived field regular expression matches a line that has no trace id in the format of the services: {}".format(line))

    tj = tempo.get("jsonData") or {}
    link = tj.get("tracesToLogsV2")
    if not link:
        fail("the Tempo data source has no tracesToLogsV2 (the link from a trace to its logs)")
    else:
        target = by_uid.get(link.get("datasourceUid"))
        if target is None or target.get("type") != "loki":
            fail("the trace to logs link must point at the Loki data source by its uid (it points at {})".format(link.get("datasourceUid")))
        before, after = str(link.get("spanStartTimeShift", "")), str(link.get("spanEndTimeShift", ""))
        if not re.fullmatch(r"-\d+[smh]", before) or not re.fullmatch(r"\d+[smh]", after):
            fail("the trace to logs link needs a time shift before (negative) and after (positive) the span (it has '{}' and '{}')".format(before, after))
        query = _unescape(link.get("query", ""))
        if link.get("customQuery") is not True or "${__trace.traceId}" not in query:
            fail("the trace to logs link must be a custom query that uses ${{__trace.traceId}} (it is '{}')".format(link.get("query")))
        else:
            problems.extend(check_logql(query.replace("${__trace.traceId}", "x"), {}, label + ": the trace to logs query"))
    for key in ("serviceMap", "tracesToMetrics"):
        if tj.get(key):
            fail("{} needs metrics from Tempo's metrics generator, which is off".format(key))
    if (tj.get("nodeGraph") or {}).get("enabled"):
        fail("the node graph needs the metrics generator of Tempo, which is off")
    return problems


ALLOY_NAMESPACES = ["data", "shop"]
ALLOY_REMEDIATION_NAMESPACE = "observability"
ALLOY_REMEDIATION_SELECTOR = "app.kubernetes.io/name=remediation"


def check_alloy(docs, label):
    """The Alloy configuration: logs only through the Kubernetes API, from two namespaces, no log field as a label."""
    data = _config_map(docs, "alloy")
    if data is None or "config.alloy" not in data:
        return ["{}: no ConfigMap alloy with a config.alloy".format(label)]
    text = data["config.alloy"]
    problems = []

    def fail(message):
        problems.append("{}: {}".format(label, message))

    if "loki.source.kubernetes" not in text:
        fail("the logs must be read with loki.source.kubernetes")
    for banned in ("loki.source.file", "local.file_match", "loki.source.podlogs"):
        if banned in text:
            fail("{} reads files or CRDs from the node and is not allowed here".format(banned))
    for banned in ("stage.labels", "stage.label_keep", "stage.static_labels"):
        if banned in text:
            fail("{} would turn parts of a log line into labels; use stage.structured_metadata".format(banned))
    if "stage.structured_metadata" not in text:
        fail("the level must be stored with stage.structured_metadata")
    # Each discovery block on its own: shop and data in full, and observability only in a block that selects the
    # remediation pod by label (its log lines are its records), so no other pod of that namespace is read.
    found = []
    headers = list(re.finditer(r'(?m)^\s*([a-z_]+(?:\.[a-z_]+)+)\s+"[^"]*"\s*\{', text))
    for i, h in enumerate(headers):
        if h.group(1) != "discovery.kubernetes":
            continue
        body = text[h.end():headers[i + 1].start() if i + 1 < len(headers) else len(text)]
        names = []
        for m in re.finditer(r"namespaces\s*\{\s*names\s*=\s*\[([^\]]*)\]", body):
            names.extend(re.findall(r'"([^"]+)"', m.group(1)))
        if names == [ALLOY_REMEDIATION_NAMESPACE]:
            selector = r'selectors\s*\{[^}]*label\s*=\s*"' + re.escape(ALLOY_REMEDIATION_SELECTOR) + '"'
            if not re.search(selector, body):
                fail("the {} namespace may only be read for the pod selected by {}".format(ALLOY_REMEDIATION_NAMESPACE, ALLOY_REMEDIATION_SELECTOR))
            continue
        found.extend(names)
    if sorted(found) != ALLOY_NAMESPACES:
        fail("the collected namespaces must be exactly {} (found {})".format(", ".join(ALLOY_NAMESPACES), ", ".join(sorted(found)) or "none"))
    for d in docs:
        if d["kind"] in ("ClusterRole", "Role"):
            for rule in d.get("rules") or []:
                if set(rule.get("resources") or []) & {"secrets", "configmaps"}:
                    fail("{} can read {}; log collection does not need that".format(name_of(d), ", ".join(sorted(rule["resources"]))))
    return problems


# The annotation that client-side apply stores the last applied configuration in is limited to 256 KiB.
ANNOTATION_LIMIT = 262144
REQUIRED_CRDS = ("alertmanagers", "podmonitors", "probes", "prometheuses", "prometheusrules", "servicemonitors")


def check_crds(docs, label, appset_file):
    crds = [d for d in docs if d["kind"] == "CustomResourceDefinition"]
    if not crds:
        return ["{}: no CustomResourceDefinition rendered (crds.enabled, or render with --include-crds)".format(label)]
    problems = []
    names = {d["metadata"]["name"] for d in crds}
    for plural in REQUIRED_CRDS:
        if "{}.monitoring.coreos.com".format(plural) not in names:
            problems.append("{}: the CRD {}.monitoring.coreos.com is not rendered".format(label, plural))
    for d in crds:
        spec = d.get("spec") or {}
        where = name_of(d)
        if d.get("apiVersion") != "apiextensions.k8s.io/v1":
            problems.append("{}: {} is {}, not apiextensions.k8s.io/v1".format(label, where, d.get("apiVersion")))
        plural = (spec.get("names") or {}).get("plural")
        if d["metadata"]["name"] != "{}.{}".format(plural, spec.get("group")):
            problems.append("{}: {} is not named <plural>.<group>".format(label, where))
        versions = spec.get("versions") or []
        if sum(1 for v in versions if v.get("storage")) != 1:
            problems.append("{}: {} must have exactly one storage version".format(label, where))
        for v in versions:
            if v.get("served") and not (v.get("schema") or {}).get("openAPIV3Schema"):
                problems.append("{}: {} serves {} without a schema".format(label, where, v.get("name")))
    large = [d for d in crds if len(json.dumps(d)) > ANNOTATION_LIMIT]
    if large:
        text = open(appset_file, encoding="utf-8").read()
        if "ServerSideApply=true" not in text:
            problems.append(
                "{}: {} CRD(s) exceed {} bytes ({}), which client-side apply cannot store; {} must sync with "
                "ServerSideApply=true".format(
                    label, len(large), ANNOTATION_LIMIT, ", ".join(sorted(d["metadata"]["name"] for d in large)), appset_file
                )
            )
    return problems


PROMQL_WORDS = {
    "by", "without", "on", "ignoring", "group_left", "group_right", "bool", "offset", "and", "or", "unless",
    "sum", "avg", "min", "max", "count", "group", "topk", "bottomk", "quantile", "stddev", "stdvar",
    "count_values", "limitk", "limit_ratio", "inf", "nan",
}  # fmt: skip
SOURCE_SUFFIXES = (".go", ".py", ".java", ".yaml", ".yml", ".json", ".tpl")
SOURCE_SKIP_DIRS = {".venv", "target", "node_modules", ".git", "__pycache__", ".pytest_cache", ".ruff_cache", "bin", "tests", "test"}


def metrics_in(expr):
    """The metric names a PromQL expression selects. Label names, functions, variables and strings are left out."""
    e = re.sub(r'"(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\'', "", expr)
    e = re.sub(r"\$\{?[A-Za-z_]\w*\}?", "", e)
    e = re.sub(r"\{[^}]*\}", "", e)
    e = re.sub(r"\[[^\]]*\]", "", e)
    e = re.sub(r"\b(?:by|without|on|ignoring|group_left|group_right)\s*\([^)]*\)", "", e)
    names = []
    for m in re.finditer(r"\b([A-Za-z_:][A-Za-z0-9_:]*)\b(\s*\()?", e):
        if m.group(2) or m.group(1) in PROMQL_WORDS:
            continue
        names.append(m.group(1))
    return names


def _is_test_file(name):
    return name.endswith(("_test.go", "Test.java", "Tests.java")) or name.startswith("test_") or name == "conftest.py"


def load_sources(paths):
    """(declared names, text) from source directories, vendored chart tarballs and lists of names."""
    declared, chunks = set(), []
    for path in paths:
        if os.path.isdir(path):
            for root, dirs, files in os.walk(path):
                dirs[:] = [d for d in dirs if d not in SOURCE_SKIP_DIRS]
                for f in files:
                    if f.endswith(SOURCE_SUFFIXES) and not _is_test_file(f):
                        chunks.append(open(os.path.join(root, f), encoding="utf-8", errors="replace").read())
        elif path.endswith((".tgz", ".tar.gz")):
            with tarfile.open(path) as tar:
                for member in tar.getmembers():
                    if member.isfile():
                        chunks.append(tar.extractfile(member).read().decode("utf-8", errors="replace"))
        elif path.endswith((".yaml", ".yml")):
            # Rendered rules: a recording rule defines the series it records, an alert defines ALERTS and its state.
            for doc in yaml.safe_load_all(open(path, encoding="utf-8")):
                if isinstance(doc, dict) and doc.get("kind") == "PrometheusRule":
                    for group in (doc.get("spec") or {}).get("groups") or []:
                        for rule in group.get("rules") or []:
                            if rule.get("record"):
                                declared.add(rule["record"])
        elif path.endswith(".txt"):
            for line in open(path, encoding="utf-8"):
                line = line.split("#", 1)[0].strip()
                if line:
                    declared.add(line)
        else:
            raise ValueError("unknown source: " + path)
    return declared, "\n".join(chunks)


# The data source variable each type of data source must be referenced through: never a fixed uid or a name.
DATASOURCE_VARIABLES = {"prometheus": "datasource", "loki": "loki"}


def _datasource_refs(node, where, problems, used):
    """Check every data source reference in a dashboard; the types referenced are added to the set `used`."""
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "datasource":
                kind = value.get("type") if isinstance(value, dict) else None
                if kind in DATASOURCE_VARIABLES and value.get("uid") == "${" + DATASOURCE_VARIABLES[kind] + "}":
                    used.add(kind)
                else:
                    problems.append(
                        "{} has the data source {!r}; it must be the variable {{type: prometheus, uid: ${{datasource}}}} "
                        "or {{type: loki, uid: ${{loki}}}}".format(where, value)
                    )
            else:
                _datasource_refs(value, where, problems, used)
    elif isinstance(node, list):
        for item in node:
            _datasource_refs(item, where, problems, used)


# Labels that exist on the log streams Alloy sends (platform/observability/alloy) plus service_name, which Loki adds. The
# level is structured metadata taken from JSON lines: it can be filtered on and grouped by, but it is not in the index.
LOKI_STREAM_LABELS = {"namespace", "pod", "container", "app", "service", "service_name"}
LOKI_METADATA_LABELS = {"level"}
GRAFANA_INTERVALS = {"__auto", "__interval", "__interval_ms", "__rate_interval", "__range", "__range_s", "__range_ms", "__from", "__to"}
LOGQL_MATCHER = re.compile(r'([A-Za-z_]\w*)\s*(=~|!~|!=|=)\s*("(?:[^"\\]|\\.)*"|`[^`]*`)')


def _empty_compatible(regex):
    try:
        return re.fullmatch(regex, "") is not None
    except re.error:
        return True


def check_logql(expr, variables, where):
    """Problems with a LogQL expression that can be seen without a server: labels, empty selectors, variables, brackets.
    Whether Loki accepts the syntax is checked against the Loki image by scripts/observability-check.sh."""
    problems = []
    plain = re.sub(r'"(?:[^"\\]|\\.)*"|`[^`]*`', '""', expr)
    for open_, close in (("{", "}"), ("(", ")"), ("[", "]")):
        if plain.count(open_) != plain.count(close):
            problems.append("{}: the query has unbalanced {}{}: {}".format(where, open_, close, expr))
    # Backtick strings are raw: quotes and backslashes inside them are text, so they are looked at first.
    unquoted = re.sub(r"`[^`]*`", "", expr)
    if expr.count("`") % 2:
        problems.append("{}: the query has an unclosed backtick: {}".format(where, expr))
    elif unquoted.count('"') % 2:
        problems.append("{}: the query has an unclosed double quote: {}".format(where, expr))
    for ref in re.findall(r'"(?:[^"\\]|\\.)*"', unquoted):
        if re.search(r"\$\{?search\}?", ref):
            problems.append("{}: the search text is inside a double-quoted string, which breaks on a double quote or a backslash; "
                            "use a backtick string".format(where))
    for name in re.findall(r"\$\{?([A-Za-z_]\w*)\}?", expr):
        if name not in variables and name not in GRAFANA_INTERVALS:
            problems.append("{}: the query uses ${}, which is not a variable of the dashboard".format(where, name))
    selectors = re.findall(r"\{([^{}]*)\}", expr)
    if not selectors:
        problems.append("{}: the query has no stream selector: {}".format(where, expr))
    for selector in selectors:
        counted = False
        for label, op, value in LOGQL_MATCHER.findall(selector):
            if label not in LOKI_STREAM_LABELS:
                problems.append("{}: the selector uses the label {}, which is not a log stream label ({})".format(
                    where, label, ", ".join(sorted(LOKI_STREAM_LABELS))))
            text = value[1:-1]
            if op == "=":
                counted = counted or text != ""
            elif op == "=~":
                ref = re.fullmatch(r"\$\{?([A-Za-z_]\w*)\}?", text)
                if ref and ref.group(1) in variables:
                    var = variables[ref.group(1)]
                    # "All" is the worst case: it must still exclude the empty value.
                    if not var.get("includeAll"):
                        counted = True
                    elif not _empty_compatible(str(var.get("allValue", ".*"))):
                        counted = True
                elif not _empty_compatible(text):
                    counted = True
        if not counted:
            problems.append(
                "{}: the selector {{{}}} has no matcher that excludes the empty value, which Loki refuses "
                "(use an allValue of .+ on the variable, or an equality matcher)".format(where, selector))
    for label, _op in re.findall(r"\|\s*([A-Za-z_]\w*)\s*(=~|!~|!=|==|>=|<=|=|>|<)", plain):
        if label not in LOKI_STREAM_LABELS | LOKI_METADATA_LABELS:
            problems.append("{}: the label filter uses {}, which is not a stream label or the level".format(where, label))
    for group in re.findall(r"\b(?:by|without)\s*\(([^)]*)\)", plain):
        for label in [g.strip() for g in group.split(",") if g.strip()]:
            if label not in LOKI_STREAM_LABELS | LOKI_METADATA_LABELS:
                problems.append("{}: the query groups by {}, which is not a stream label or the level".format(where, label))
    return problems


def loki_queries(files_dir, searches=()):
    """(dashboard, panel or variable, expression with Grafana variables filled in, kind) for every Loki query in the
    dashboards, once with "All" selected and once with concrete values, for scripts/observability-check.sh to run.
    searches is a list of (name, text): the queries that use the search variable are also returned once for each text,
    with the other variables on "All"."""
    out = []
    for path in sorted(glob.glob(files_dir + "/*.json")):
        board = json.load(open(path, encoding="utf-8"))
        variables = {v["name"]: v for v in (board.get("templating") or {}).get("list") or []}
        items = []
        for panel in board.get("panels") or []:
            for target in panel.get("targets") or []:
                ds = target.get("datasource") or panel.get("datasource") or {}
                if ds.get("type") == "loki" and target.get("expr"):
                    items.append((panel.get("title"), target["expr"], target.get("queryType", "range")))
        for v in variables.values():
            q = v.get("query")
            q = q.get("query", "") if isinstance(q, dict) else q
            if v.get("type") == "query" and (v.get("datasource") or {}).get("type") == "loki" and q:
                m = re.match(r"^label_values\((.*),\s*[A-Za-z_]\w*\)$", q.strip(), re.S)
                if m:
                    items.append(("variable " + v["name"], m.group(1), "selector"))
        for title, expr, kind in items:
            modes = [("all", {}), ("concrete", {"namespace": "shop", "service": "gateway|payments", "search": "request"})]
            if re.search(r"\$\{?search\}?", expr):
                modes += [("search " + name, {"search": value}) for name, value in searches]
            for mode, values in modes:
                text = expr
                for name, var in variables.items():
                    if var.get("type") == "datasource":
                        continue
                    if name in values:
                        value = values[name]
                    elif name == "search":
                        value = ""
                    else:
                        value = str(var.get("allValue", ".*"))
                    text = text.replace("${" + name + "}", value).replace("$" + name, value)
                text = re.sub(r"\$(?:__auto|__interval|__rate_interval)", "1m", text)
                out.append((os.path.basename(path), "{} ({})".format(title, mode), text, kind))
    return out


def make_confirmer(sources):
    """(confirmed, text): confirmed(name) is true when a metric name (or its histogram base) appears in a source."""
    declared, text = load_sources(sources)

    def confirmed(name):
        for candidate in (name, re.sub(r"_(bucket|sum|count)$", "", name)):
            if candidate in declared or re.search(r"(?<![A-Za-z0-9_:])" + re.escape(candidate) + r"(?![A-Za-z0-9_:])", text):
                return True
        return False

    return confirmed, text


def check_dashboards(docs, label, files_dir, stack_values, sources):
    problems = []
    confirmed, _text = make_confirmer(sources)

    files = sorted(glob.glob(files_dir + "/*.json"))
    if not files:
        return ["{}: no dashboard JSON in {}".format(label, files_dir)]
    parsed, uids, titles = {}, {}, {}
    for path in files:
        base = os.path.basename(path)
        where = "{}: {}".format(label, base)
        try:
            board = json.load(open(path, encoding="utf-8"))
        except ValueError as e:
            problems.append("{} is not valid JSON ({})".format(where, e))
            continue
        parsed[base] = board
        uid, title = board.get("uid"), board.get("title")
        if not uid or not title:
            problems.append("{} needs a uid and a title".format(where))
            continue
        if uid != base[:-5]:
            problems.append("{}: the uid '{}' must equal the file name '{}'".format(where, uid, base[:-5]))
        if len(uid) > 40:
            problems.append("{}: the uid is longer than 40 characters".format(where))
        if uid in uids:
            problems.append("{}: the uid '{}' is also used by {}".format(where, uid, uids[uid]))
        if title in titles:
            problems.append("{}: the title '{}' is also used by {}".format(where, title, titles[title]))
        uids.setdefault(uid, base)
        titles.setdefault(title, base)

        variables = (board.get("templating") or {}).get("list") or []
        by_name = {v.get("name"): v for v in variables}
        used = set()
        _datasource_refs(board, where, problems, used)
        for kind in sorted(used):
            name = DATASOURCE_VARIABLES[kind]
            if not any(v.get("name") == name and v.get("type") == "datasource" and v.get("query") == kind for v in variables):
                problems.append("{} has no data source variable (name {}, type datasource, query {})".format(where, name, kind))

        exprs, ids = [], set()
        for panel in board.get("panels") or []:
            if panel.get("id") in ids:
                problems.append("{}: panel id {} is used twice".format(where, panel.get("id")))
            ids.add(panel.get("id"))
            pos = panel.get("gridPos") or {}
            if pos.get("x", 0) + pos.get("w", 0) > 24:
                problems.append("{}: panel '{}' is wider than the 24-column grid".format(where, panel.get("title")))
            if panel.get("type") == "row":
                continue
            if not panel.get("title"):
                problems.append("{}: panel {} has no title".format(where, panel.get("id")))
            if not panel.get("targets"):
                problems.append("{}: panel '{}' has no query".format(where, panel.get("title")))
            for target in panel.get("targets") or []:
                if not (target.get("expr") or "").strip():
                    problems.append("{}: panel '{}' has an empty query".format(where, panel.get("title")))
                ds = target.get("datasource") or panel.get("datasource") or {}
                kind = ds.get("type") if isinstance(ds, dict) else None
                if kind == "loki":
                    problems.extend(check_logql(target.get("expr") or "", by_name, "{}: panel '{}'".format(where, panel.get("title"))))
                else:
                    exprs.append(target.get("expr") or "")
        for v in variables:
            if v.get("type") == "query":
                q = (v.get("query") or {}).get("query", "") if isinstance(v.get("query"), dict) else v.get("query", "")
                m = re.match(r"^label_values\((.*),\s*[A-Za-z_]\w*\)$", q.strip(), re.S)
                if not m:
                    problems.append("{}: the variable '{}' must be label_values(<selector>, <label>), not '{}'".format(where, v.get("name"), q))
                elif (v.get("datasource") or {}).get("type") == "loki":
                    problems.extend(check_logql(m.group(1), by_name, "{}: variable '{}'".format(where, v.get("name"))))
                    wanted = re.search(r",\s*([A-Za-z_]\w*)\)\s*$", q.strip()).group(1)
                    if wanted not in LOKI_STREAM_LABELS:
                        problems.append("{}: the variable '{}' lists values of {}, which is not a log stream label".format(where, v.get("name"), wanted))
                else:
                    exprs.append(m.group(1))
        unknown = sorted({n for expr in exprs for n in metrics_in(expr) if not confirmed(n)})
        for name in unknown:
            problems.append("{} uses the metric {}, which is not confirmed in any source (service code, vendored chart, confirmed-upstream list)".format(where, name))

    # The rendered ConfigMaps.
    stack = yaml.safe_load(open(stack_values, encoding="utf-8"))
    side = stack["kube-prometheus-stack"]["grafana"]["sidecar"]["dashboards"]
    want = (side["label"], str(side["labelValue"]))
    maps = [d for d in docs if d["kind"] == "ConfigMap"]
    seen = set()
    for d in maps:
        labels = (d.get("metadata") or {}).get("labels") or {}
        if (want[0], str(labels.get(want[0]))) != want:
            problems.append("{}: {} does not carry the sidecar label {}: \"{}\"".format(label, name_of(d), want[0], want[1]))
        for key, body in (d.get("data") or {}).items():
            seen.add(key)
            if key not in parsed:
                problems.append("{}: {} holds {}, which is not a file in {}".format(label, name_of(d), key, files_dir))
            elif json.loads(body) != parsed[key]:
                problems.append("{}: {} holds {} with different content than the file".format(label, name_of(d), key))
    for base in sorted(set(parsed) - seen):
        problems.append("{}: {} is not in any rendered ConfigMap".format(label, base))
    others = [d for d in docs if d["kind"] != "ConfigMap"]
    for d in others:
        problems.append("{}: {} is rendered; the dashboards chart holds ConfigMaps only".format(label, name_of(d)))
    return problems


SLO_WINDOWS = ("5m", "30m", "1h", "2h", "6h", "1d", "3d", "30d")
SLO_EVENT_WINDOWS = ("1h", "6h", "1d", "3d")
# alert name, severity, burn rate, long window, short window (Google SRE Workbook, multi-window multi-burn-rate)
SLO_ALERTS = (
    ("PageFast", "page", "14.4", "1h", "5m"),
    ("PageSlow", "page", "6", "6h", "30m"),
    ("TicketFast", "ticket", "3", "1d", "2h"),
    ("TicketSlow", "ticket", "1", "3d", "6h"),
)
SLO_OPERATIONAL_ROUTES = ("/healthz", "/readyz", "/metrics")
SLO_MIN_GUARD = 3  # fewer bad events than this at the alert threshold would let one or two failures alert
SLO_RUNBOOK = re.compile(r"^https://\S+/docs/runbooks/alerts\.md#[a-z0-9]+(?:-[a-z0-9]+)*$")
SLO_RECORD = re.compile(r"^slo:(?:objective:ratio|error_budget:ratio|sli_error:ratio_rate(\d+[mhd])|sli_events:increase(\d+[mhd]))$")


def _selectors(expr, metric):
    """The {...} selector bodies that follow a metric name in a PromQL expression."""
    return re.findall(r"(?<![A-Za-z0-9_:])" + re.escape(metric) + r"\{([^}]*)\}", expr)


def check_slo_rules(docs, label, sources):
    problems = []

    def fail(message):
        problems.append("{}: {}".format(label, message))

    rules_docs = [d for d in docs if d.get("kind") == "PrometheusRule" and (d.get("metadata") or {}).get("name") == "slo"]
    if len(rules_docs) != 1:
        return ["{}: expected exactly one PrometheusRule named slo, found {}".format(label, len(rules_docs))]
    groups = (rules_docs[0].get("spec") or {}).get("groups") or []
    rules = [r for g in groups for r in g.get("rules") or []]
    recording = {}  # (name, slo) -> rule
    alerts = {}  # (name, slo) -> rule
    for r in rules:
        labels = r.get("labels") or {}
        if "record" in r:
            m = SLO_RECORD.match(r["record"])
            if not m:
                fail("the recording rule {} does not follow slo:<what>:<unit>[_<window>] (objective:ratio, error_budget:ratio, sli_error:ratio_rate<window>, sli_events:increase<window>)".format(r["record"]))
                continue
            if not labels.get("slo") or not labels.get("service"):
                fail("the recording rule {} needs the labels slo and service".format(r["record"]))
                continue
            recording[(r["record"], labels["slo"])] = r
            window = m.group(1) or m.group(2)
            if window and ("[{}]".format(window) not in r.get("expr", "")):
                fail("{} for {} does not use a [{}] range".format(r["record"], labels["slo"], window))
        elif "alert" in r:
            alerts[(r["alert"], labels.get("slo", ""))] = r

    slos = sorted({slo for (name, slo) in recording if name == "slo:objective:ratio"})
    if not slos:
        return ["{}: no SLO found (no slo:objective:ratio rule)".format(label)]

    confirmed, text = make_confirmer(sources)
    buckets = set()
    for m in re.finditer(r"Buckets\s*=\s*\[\]float64\{([^}]*)\}", text):
        buckets.update(float(x) for x in re.findall(r"[0-9.]+", m.group(1)))

    def vector_value(rule):
        m = re.fullmatch(r"vector\(([0-9.]+)\)", (rule.get("expr") or "").strip())
        return float(m.group(1)) if m else None

    for slo in slos:
        objective = vector_value(recording[("slo:objective:ratio", slo)])
        budget_rule = recording.get(("slo:error_budget:ratio", slo))
        budget = vector_value(budget_rule) if budget_rule else None
        if objective is None or budget is None:
            fail("{}: slo:objective:ratio and slo:error_budget:ratio must be vector(<number>)".format(slo))
        elif abs(objective + budget - 1) > 1e-9:
            fail("{}: the objective {} and the error budget {} do not add up to 1".format(slo, objective, budget))
        for w in SLO_WINDOWS:
            if ("slo:sli_error:ratio_rate" + w, slo) not in recording:
                fail("{} has no recording rule slo:sli_error:ratio_rate{}".format(slo, w))
        for w in SLO_EVENT_WINDOWS:
            if ("slo:sli_events:increase" + w, slo) not in recording:
                fail("{} has no recording rule slo:sli_events:increase{}".format(slo, w))
        for name, severity, burn, long_w, short_w in SLO_ALERTS:
            alert = alerts.get(("SLOBurnRate" + name, slo))
            where = "{} alert SLOBurnRate{}".format(slo, name)
            if alert is None:
                fail("{} has no alert SLOBurnRate{}".format(slo, name))
                continue
            expr = " ".join((alert.get("expr") or "").split())
            labels = alert.get("labels") or {}
            if labels.get("severity") != severity:
                fail("{} must have severity {} (it has {})".format(where, severity, labels.get("severity")))
            if labels.get("slo") != slo or not labels.get("service"):
                fail("{} needs the labels slo ({}) and service".format(where, slo))
            threshold = r"\(" + re.escape(burn) + r" \* slo:error_budget:ratio\{slo=\"" + re.escape(slo) + r"\"\}\)"
            for window in (long_w, short_w):
                pattern = r"slo:sli_error:ratio_rate" + window + r"\{slo=\"" + re.escape(slo) + r"\"\} > " + threshold
                if not re.search(pattern, expr):
                    fail("{} must compare slo:sli_error:ratio_rate{} to {} x the error budget".format(where, window, burn))
            guard = re.search(r"slo:sli_events:increase" + long_w + r"\{slo=\"" + re.escape(slo) + r"\"\} \* " + threshold + r" >= ([0-9.]+)", expr)
            if not guard:
                fail("{} needs the low-traffic guard: slo:sli_events:increase{} x ({} x the error budget) >= a minimum".format(where, long_w, burn))
            elif float(guard.group(1)) < SLO_MIN_GUARD:
                fail("{} has a low-traffic guard of {}, below the minimum of {} bad events".format(where, guard.group(1), SLO_MIN_GUARD))
            if " and " not in expr or expr.count(" and ") != 2:
                fail("{} must join the long window, the short window and the guard with 'and'".format(where))
            if not alert.get("for"):
                fail("{} needs a 'for' duration".format(where))

    for (name, slo), alert in sorted(alerts.items()):
        where = "alert {}".format(name)
        ann = alert.get("annotations") or {}
        for key in ("summary", "description", "runbook_url"):
            if not (ann.get(key) or "").strip():
                fail("{} ({}) needs the annotation {}".format(where, slo or "no slo", key))
        if ann.get("runbook_url") and not SLO_RUNBOOK.match(ann["runbook_url"]):
            fail("{} runbook_url must end in docs/runbooks/alerts.md#<anchor> (lower case, hyphens), it is {}".format(where, ann["runbook_url"]))
        if (alert.get("labels") or {}).get("severity") not in ("page", "ticket"):
            fail("{} needs severity page or ticket".format(where))
        if not (alert.get("labels") or {}).get("service"):
            fail("{} ({}) needs the label service, which the Alertmanager inhibitions and the grouping use".format(where, slo or "no slo"))
        if not name.startswith("SLOBurnRate") and slo:
            fail("{} has an slo label but is not a burn-rate alert".format(where))
    anchors = {}
    for (name, _slo), alert in alerts.items():
        url = (alert.get("annotations") or {}).get("runbook_url") or ""
        anchors.setdefault(name, set()).add(url)
    for name, urls in sorted(anchors.items()):
        if len(urls) > 1:
            fail("alert {} has more than one runbook_url".format(name))
    if len({next(iter(u)) for u in anchors.values() if len(u) == 1}) != len([u for u in anchors.values() if len(u) == 1]):
        fail("two different alerts share a runbook anchor")

    # What the expressions select.
    for r in rules:
        expr = r.get("expr") or ""
        where = r.get("record") or r.get("alert")
        for metric in sorted({n for n in metrics_in(expr) if not n.startswith("slo:") and n not in ("up", "vector")}):
            if not confirmed(metric):
                fail("{} uses the metric {}, which is not confirmed in any source (service code)".format(where, metric))
        for le in re.findall(r'le="([^"]+)"', expr):
            if le != "+Inf" and buckets and float(le) not in buckets:
                fail("{} uses le=\"{}\", which is not a bucket boundary of the services' histogram ({})".format(where, le, ", ".join("{:g}".format(b) for b in sorted(buckets))))
            if not buckets:
                fail("{} uses le=\"{}\", but no histogram buckets were found in the sources".format(where, le))
        if where and where.startswith("slo:sli_"):
            for metric in ("http_requests_total", "http_request_duration_seconds_count", "http_request_duration_seconds_bucket"):
                for body in _selectors(expr, metric):
                    if 'service="gateway"' in body and not all(route in body for route in SLO_OPERATIONAL_ROUTES):
                        fail("{} selects {} without leaving out the routes {}".format(where, metric, ", ".join(SLO_OPERATIONAL_ROUTES)))
    for slo in slos:
        if slo.endswith("availability"):
            rule = recording.get(("slo:sli_error:ratio_rate5m", slo))
            totals = _selectors(re.split(r"\n/\n", (rule or {}).get("expr", ""))[-1], "http_requests_total")
            if rule and not any('status!~"4.."' in body for body in totals):
                fail("{}: the valid events must leave out client errors (status!~\"4..\")".format(slo))
    return problems


def _wildcard(rule, group, kind):
    return rule.get("group") in (group, "*") and rule.get("kind") in (kind, "*")


def check_project_fit(docs, label, project_file, default_namespace):
    project = yaml.safe_load(open(project_file, encoding="utf-8"))
    spec = project["spec"]
    namespaces = {dst.get("namespace") for dst in spec.get("destinations") or []}
    cluster_rules = spec.get("clusterResourceWhitelist") or []
    namespaced_rules = spec.get("namespaceResourceWhitelist") or []
    problems = []
    for d in docs:
        # Argo CD does not apply Helm test hooks, so they need no place in the project.
        if "test" in str(annotations(d).get(HELM_HOOK, "")).split(","):
            continue
        api = str(d.get("apiVersion", ""))
        group = api.split("/")[0] if "/" in api else ""
        kind = d["kind"]
        ns = (d.get("metadata") or {}).get("namespace")
        if kind in CLUSTER_SCOPED:
            if not any(_wildcard(r, group, kind) for r in cluster_rules):
                problems.append("{}: {} ({}) is cluster-scoped and not in clusterResourceWhitelist of {}".format(
                    label, name_of(d), group or "core", project["metadata"]["name"]))
            continue
        ns = ns or default_namespace
        if ns not in namespaces and "*" not in namespaces:
            problems.append("{}: {} is in the namespace {}, which is not a destination of {}".format(
                label, name_of(d), ns, project["metadata"]["name"]))
        if not any(_wildcard(r, group, kind) for r in namespaced_rules):
            problems.append("{}: {} ({}) is not in namespaceResourceWhitelist of {}".format(
                label, name_of(d), group or "core", project["metadata"]["name"]))
    return problems


def check_scaling(docs, label, expect):
    """Replicas, autoscaler, budget, spread, rollout and grace period of one service render."""
    problems = []
    by_kind = {}
    for d in docs:
        by_kind.setdefault(d["kind"], []).append(d)
    deployments = by_kind.get("Deployment", []) + by_kind.get("Rollout", [])
    if len(deployments) != 1:
        return ["{}: expected one Deployment or Rollout, found {}".format(label, len(deployments))]
    dep = deployments[0]
    kind = dep["kind"]
    api = "argoproj.io/v1alpha1" if kind == "Rollout" else "apps/v1"
    spec = dep["spec"]
    pod = spec["template"]["spec"]
    pod_labels = (spec["template"].get("metadata") or {}).get("labels") or {}
    selector = (spec.get("selector") or {}).get("matchLabels") or {}
    hpas = by_kind.get("HorizontalPodAutoscaler", [])
    pdbs = by_kind.get("PodDisruptionBudget", [])

    if len(hpas) > 1:
        problems.append("{}: {} autoscalers".format(label, len(hpas)))
    if expect == "hpa":
        starts = None
        if len(hpas) != 1:
            problems.append("{}: expected an autoscaler".format(label))
        else:
            h = hpas[0]["spec"]
            ref = h.get("scaleTargetRef") or {}
            if (ref.get("kind"), ref.get("name"), ref.get("apiVersion")) != (kind, dep["metadata"]["name"], api):
                problems.append("{}: the autoscaler does not target the {} {}".format(label, kind, dep["metadata"]["name"]))
            starts = h.get("minReplicas")
            if not isinstance(starts, int) or starts < 2:
                problems.append("{}: the autoscaler minimum is {}, it must be at least 2".format(label, starts))
            if not isinstance(h.get("maxReplicas"), int) or h["maxReplicas"] <= (starts if isinstance(starts, int) else 0):
                problems.append("{}: the autoscaler maximum must be above its minimum".format(label))
            targets = [(m.get("resource") or {}) for m in h.get("metrics") or [] if m.get("type") == "Resource"]
            cpu = [t for t in targets if t.get("name") == "cpu"]
            if len(h.get("metrics") or []) != 1 or len(cpu) != 1 or (cpu[0].get("target") or {}).get("type") != "Utilization" \
                    or (cpu[0].get("target") or {}).get("averageUtilization") != 70:
                problems.append("{}: the autoscaler must have one metric, CPU utilisation with a target of 70 percent".format(label))
            window = ((h.get("behavior") or {}).get("scaleDown") or {}).get("stabilizationWindowSeconds")
            if not isinstance(window, int) or window < 300:
                problems.append("{}: the scale-down stabilisation window is {}, it must be at least 300 seconds".format(label, window))
        if "replicas" in spec:
            problems.append("{}: the {} sets replicas ({}) next to an autoscaler; they would fight over the count".format(
                label, kind, spec["replicas"]))
    elif expect.startswith("replicas="):
        starts = int(expect.split("=", 1)[1])
        if hpas:
            problems.append("{}: an autoscaler on a service that is fixed at {} replica(s)".format(label, starts))
        if spec.get("replicas") != starts:
            problems.append("{}: replicas is {}, expected {}".format(label, spec.get("replicas"), starts))
    else:
        return ["{}: unknown expectation {}".format(label, expect)]

    if starts is not None and starts > 1:
        if len(pdbs) != 1:
            problems.append("{}: {} replicas at the start and {} PodDisruptionBudgets, expected one".format(label, starts, len(pdbs)))
    elif pdbs:
        problems.append("{}: a PodDisruptionBudget on a single replica would block every node drain".format(label))
    for b in pdbs:
        if b["spec"].get("maxUnavailable") != 1 or "minAvailable" in b["spec"]:
            problems.append("{}: the budget must be maxUnavailable: 1".format(label))
        match = (b["spec"].get("selector") or {}).get("matchLabels") or {}
        if not match or any(pod_labels.get(k) != v for k, v in match.items()):
            problems.append("{}: the budget does not select the pods of the {}".format(label, kind))

    constraints = pod.get("topologySpreadConstraints") or []
    keys = {c.get("topologyKey"): c for c in constraints}
    for key in ("kubernetes.io/hostname", "topology.kubernetes.io/zone"):
        c = keys.get(key)
        if c is None:
            problems.append("{}: no topology spread constraint over {}".format(label, key))
            continue
        if c.get("whenUnsatisfiable") not in ("ScheduleAnyway", "DoNotSchedule"):
            problems.append("{}: the spread over {} has no valid whenUnsatisfiable".format(label, key))
        sel = (c.get("labelSelector") or {}).get("matchLabels") or {}
        if not sel or any(pod_labels.get(k) != v for k, v in sel.items()):
            problems.append("{}: the spread over {} does not select the pods of the {}".format(label, key, kind))
    if len({c.get("whenUnsatisfiable") for c in constraints}) > 1:
        problems.append("{}: the spread constraints disagree on whenUnsatisfiable".format(label))

    if kind == "Rollout":
        canary = (spec.get("strategy") or {}).get("canary") or {}
        if str(canary.get("maxUnavailable")) != "0" or not canary.get("maxSurge"):
            problems.append("{}: the canary must have maxUnavailable 0 and a surge".format(label))
    else:
        ru = (spec.get("strategy") or {}).get("rollingUpdate") or {}
        if (spec.get("strategy") or {}).get("type") != "RollingUpdate" or str(ru.get("maxUnavailable")) != "0" or not ru.get("maxSurge"):
            problems.append("{}: the rollout must be RollingUpdate with maxUnavailable 0 and a surge".format(label))

    container = pod["containers"][0]
    sleep = (((container.get("lifecycle") or {}).get("preStop") or {}).get("sleep") or {}).get("seconds")
    env = {e["name"]: e.get("value") for e in container.get("env") or []}
    try:
        needed = int(sleep) + int(env["SHUTDOWN_DRAIN_SECONDS"]) + int(env["SHUTDOWN_TIMEOUT_SECONDS"])
    except (TypeError, KeyError, ValueError):
        problems.append("{}: no preStop sleep, or no SHUTDOWN_DRAIN_SECONDS and SHUTDOWN_TIMEOUT_SECONDS".format(label))
        return problems
    grace = pod.get("terminationGracePeriodSeconds")
    if not isinstance(grace, int) or grace < needed:
        problems.append("{}: the grace period {} is shorter than the preStop sleep, the drain and the shutdown time ({}s)".format(
            label, grace, needed))
    return problems


def check_priority(docs, label, klass, exempt):
    """Every pod of a render has the priority class (or is a named exception)."""
    problems = []
    seen = 0
    for d in docs:
        kind = d["kind"]
        name = name_of(d)
        # Helm test pods (helm test) are never created by Argo CD.
        if "test" in str(annotations(d).get(HELM_HOOK, "")).split(","):
            continue
        if kind in WORKLOAD_KINDS:
            specs = [(n, ps) for n, ps, _ in pod_specs([d])]
        elif kind in ("Prometheus", "Alertmanager", "Cluster"):
            if kind == "Cluster" and "postgresql.cnpg.io" not in str(d.get("apiVersion", "")):
                continue
            specs = [(name, d.get("spec") or {})]
        elif kind == "RabbitmqCluster":
            override = ((d.get("spec") or {}).get("override") or {}).get("statefulSet") or {}
            specs = [(name, (((override.get("spec") or {}).get("template") or {}).get("spec")) or {})]
        else:
            continue
        for n, spec in specs:
            seen += 1
            if n in exempt:
                continue
            if spec.get("priorityClassName") != klass:
                problems.append("{}: {} has priorityClassName {!r}, expected {}".format(label, n, spec.get("priorityClassName"), klass))
    for e in exempt:
        if not any(name_of(d) == e for d in docs):
            problems.append("{}: the exception {} is not in the render (remove it from the list)".format(label, e))
    if seen == 0:
        problems.append("{}: no pod or pod-creating resource found; the check would pass on an empty render".format(label))
    return problems


def check_priority_classes(docs, label):
    classes = {d["metadata"]["name"]: d for d in docs if d["kind"] == "PriorityClass"}
    problems = []
    order = ["platform-addons-critical", "platform-apps", "platform-observability"]
    for n in order:
        if n not in classes:
            problems.append("{}: PriorityClass {} is missing".format(label, n))
    if problems:
        return problems
    if set(classes) != set(order):
        problems.append("{}: unexpected PriorityClasses {}".format(label, sorted(set(classes) - set(order))))
    values = [float(classes[n]["value"]) for n in order]  # Helm renders 1000000 as 1e+06, which YAML reads as text
    if not (values[0] > values[1] > values[2] > 0):
        problems.append("{}: the values must fall in the order {} (they are {})".format(label, ", ".join(order), values))
    if values[0] >= 2000000000:
        problems.append("{}: platform-addons-critical must stay below the built-in system classes (2000000000)".format(label))
    for n, c in classes.items():
        if c.get("globalDefault"):
            problems.append("{}: {} is the global default, so every pod with no class would get it".format(label, n))
    return problems


def check_postgres_ha(docs, label, instances):
    problems = []
    clusters = [d for d in docs if d["kind"] == "Cluster" and "postgresql.cnpg.io" in str(d.get("apiVersion", ""))]
    if len(clusters) != 1:
        return ["{}: expected one Cluster, found {}".format(label, len(clusters))]
    spec = clusters[0]["spec"]
    want = int(instances)
    if spec.get("instances") != want:
        problems.append("{}: instances is {}, expected {}".format(label, spec.get("instances"), want))
    if any(d["kind"] == "PodDisruptionBudget" for d in docs):
        problems.append("{}: the chart renders a PodDisruptionBudget; the operator manages the budgets of the cluster and a second one would conflict".format(label))
    if spec.get("priorityClassName") != "platform-addons-critical":
        problems.append("{}: the Cluster must use platform-addons-critical".format(label))
    if want == 1:
        if spec.get("enablePDB") is not False:
            problems.append("{}: a single instance must have enablePDB: false (a budget would block every node drain)".format(label))
        return problems
    if spec.get("enablePDB") is not True:
        problems.append("{}: with {} instances enablePDB must be true (the operator's budgets protect the primary)".format(label, want))
    aff = spec.get("affinity") or {}
    if aff.get("topologyKey") != "kubernetes.io/hostname" or aff.get("podAntiAffinityType") not in ("preferred", "required"):
        problems.append("{}: the instances must avoid sharing a node (affinity over kubernetes.io/hostname, preferred or required)".format(label))
    zones = [c for c in spec.get("topologySpreadConstraints") or [] if c.get("topologyKey") == "topology.kubernetes.io/zone"]
    if len(zones) != 1 or zones[0].get("whenUnsatisfiable") not in ("ScheduleAnyway", "DoNotSchedule"):
        problems.append("{}: the instances need one spread over topology.kubernetes.io/zone".format(label))
    elif ((zones[0].get("labelSelector") or {}).get("matchLabels") or {}).get("cnpg.io/cluster") != clusters[0]["metadata"]["name"]:
        problems.append("{}: the zone spread does not select the pods of the cluster".format(label))
    if spec.get("minSyncReplicas", 0) != 0 or spec.get("maxSyncReplicas", 0) != 0:
        problems.append("{}: synchronous replication is on (minSyncReplicas {}, maxSyncReplicas {}); this profile is asynchronous".format(
            label, spec.get("minSyncReplicas"), spec.get("maxSyncReplicas")))
    if spec.get("primaryUpdateMethod") != "switchover":
        problems.append("{}: primaryUpdateMethod must be switchover, so that the primary is not restarted in place".format(label))
    if spec.get("primaryUpdateStrategy") != "unsupervised":
        problems.append("{}: primaryUpdateStrategy must be unsupervised".format(label))
    delay = spec.get("switchoverDelay")
    if not isinstance(delay, int) or not 0 < delay <= 900:
        problems.append("{}: switchoverDelay {} must be set, and at most 900 seconds".format(label, delay))
    return problems


SCALING_ALERTS = {
    # name: (minimum for in minutes, metrics the expression may use)
    "HpaAtMaxReplicas": (15, {"kube_horizontalpodautoscaler_status_desired_replicas", "kube_horizontalpodautoscaler_spec_max_replicas"}),
    "PodDisruptionBudgetBlocked": (30, {"kube_poddisruptionbudget_status_pod_disruptions_allowed"}),
    "PodsPending": (10, {"kube_pod_status_phase"}),
    "PostgresInstancesNotReady": (10, {"kube_pod_status_ready", "kube_persistentvolumeclaim_info"}),
}


def _minutes(text):
    m = re.match(r"^(\d+)([mh])$", str(text))
    return int(m.group(1)) * (60 if m.group(2) == "h" else 1) if m else None


def check_scaling_rules(docs, label, alerts_md):
    problems = []
    rules_docs = [d for d in docs if d.get("kind") == "PrometheusRule" and (d.get("metadata") or {}).get("name") == "scaling"]
    if len(rules_docs) != 1:
        return ["{}: expected exactly one PrometheusRule named scaling, found {}".format(label, len(rules_docs))]
    rules = [r for g in rules_docs[0]["spec"].get("groups") or [] for r in g.get("rules") or []]
    anchors = set()
    for line in open(alerts_md, encoding="utf-8"):
        if line.startswith("### "):
            anchors.add(re.sub(r"[^a-z0-9 -]", "", line[4:].strip().lower()).replace(" ", "-"))
    by_name = {r.get("alert"): r for r in rules}
    for name, (minimum, metrics) in SCALING_ALERTS.items():
        r = by_name.get(name)
        if r is None:
            problems.append("{}: the alert {} is missing".format(label, name))
            continue
        if (r.get("labels") or {}).get("severity") != "ticket":
            problems.append("{}: {} must have severity ticket".format(label, name))
        waited = _minutes(r.get("for"))
        if waited is None or waited < minimum:
            problems.append("{}: {} waits {} and must wait at least {}m".format(label, name, r.get("for"), minimum))
        ann = r.get("annotations") or {}
        for key in ("summary", "description", "runbook_url"):
            if not ann.get(key):
                problems.append("{}: {} has no {}".format(label, name, key))
        m = re.match(r"^https://\S+/docs/runbooks/alerts\.md#([a-z0-9-]+)$", str(ann.get("runbook_url", "")))
        if not m:
            problems.append("{}: the runbook_url of {} is not a link to docs/runbooks/alerts.md with an anchor".format(label, name))
        elif m.group(1) not in anchors:
            problems.append("{}: the runbook_url of {} points at #{}, which is not a heading of the alerts runbook".format(label, name, m.group(1)))
        used = set(re.findall(r"\b(kube_[a-z_]+)\b", r.get("expr", "")))
        if used != metrics:
            problems.append("{}: {} uses the metrics {} and should use {}".format(label, name, sorted(used), sorted(metrics)))
    for name in by_name:
        if name not in SCALING_ALERTS:
            problems.append("{}: the alert {} is not one the check knows".format(label, name))
    return problems


DELIVERY_ALERTS = {
    # name: (minimum for in minutes, the anchor in the runbook, metrics the expression may use)
    "RolloutAborted": (5, "rollout-aborted", {"rollout_info"}),
    "RolloutDegraded": (10, "rollout-degraded", {"rollout_info"}),
    "RolloutPausedTooLong": (30, "rollout-paused-too-long", {"rollout_info"}),
    "AnalysisRunFailed": (5, "analysis-run-failed", {"analysis_run_info"}),
    "AnalysisRunError": (5, "analysis-run-error", {"analysis_run_metric_phase"}),
    "RolloutsControllerDown": (10, "rollouts-controller-down", {"up", "kube_deployment_status_replicas_available"}),
    "RolloutsControllerNotReconciling": (15, "rollouts-controller-not-reconciling", {"rollout_reconcile_error", "analysis_run_reconcile_error"}),
}


def check_delivery_rules(docs, label, runbook_md):
    """The PrometheusRule "delivery" (monitors chart): the alerts on canary rollouts are the ones listed in DELIVERY_ALERTS, each a ticket
    that waits at least its minimum, with a summary, a description and a runbook_url that is a link to a heading of the progressive
    delivery runbook, on the metrics of the Argo Rollouts controller and no others, and on a namespace (the rollouts and analysis runs of
    shop, or the controller's own)."""
    problems = []
    rules_docs = [d for d in docs if d.get("kind") == "PrometheusRule" and (d.get("metadata") or {}).get("name") == "delivery"]
    if len(rules_docs) != 1:
        return ["{}: expected exactly one PrometheusRule named delivery, found {}".format(label, len(rules_docs))]
    rules = [r for g in rules_docs[0]["spec"].get("groups") or [] for r in g.get("rules") or []]
    anchors = set()
    for line in open(runbook_md, encoding="utf-8"):
        if line.startswith("### "):
            anchors.add(re.sub(r"[^a-z0-9 -]", "", line[4:].strip().lower()).replace(" ", "-"))
    by_name = {r.get("alert"): r for r in rules}
    for name, (minimum, anchor, metrics) in DELIVERY_ALERTS.items():
        r = by_name.get(name)
        if r is None:
            problems.append("{}: the alert {} is missing".format(label, name))
            continue
        if (r.get("labels") or {}).get("severity") != "ticket":
            problems.append("{}: {} must have severity ticket".format(label, name))
        waited = _minutes(r.get("for"))
        if waited is None or waited < minimum:
            problems.append("{}: {} waits {} and must wait at least {}m".format(label, name, r.get("for"), minimum))
        ann = r.get("annotations") or {}
        for key in ("summary", "description", "runbook_url"):
            if not ann.get(key):
                problems.append("{}: {} has no {}".format(label, name, key))
        m = re.match(r"^https://\S+/docs/runbooks/progressive-delivery\.md#([a-z0-9-]+)$", str(ann.get("runbook_url", "")))
        if not m:
            problems.append("{}: the runbook_url of {} is not a link to docs/runbooks/progressive-delivery.md with an anchor".format(label, name))
        elif m.group(1) != anchor:
            problems.append("{}: the runbook_url of {} points at #{}, and should point at #{}".format(label, name, m.group(1), anchor))
        elif anchor not in anchors:
            problems.append("{}: the runbook_url of {} points at #{}, which is not a heading of the progressive delivery runbook".format(label, name, anchor))
        expr = r.get("expr", "")
        used = set(re.findall(r"\b((?:rollout|analysis_run|kube)_[a-z_]+|up)\{", expr))
        if used != metrics:
            problems.append("{}: {} uses the metrics {} and should use {}".format(label, name, sorted(used), sorted(metrics)))
        if 'namespace="' not in expr:
            problems.append("{}: {} does not select a namespace".format(label, name))
    for name in by_name:
        if name not in DELIVERY_ALERTS:
            problems.append("{}: the alert {} is not one the check knows".format(label, name))
    return problems


PLATFORM_ALERTS = {
    # name: (minimum for in minutes, the anchor in the alerts runbook, metrics the expression may use)
    "PodCrashLooping": (15, "pod-crash-looping", {"kube_pod_container_status_waiting_reason"}),
    "ArgoCDSyncFailed": (5, "argo-cd-sync-failed", {"argocd_app_sync_total"}),
    "ArgoCDApplicationUnhealthy": (30, "argo-cd-application-unhealthy", {"argocd_app_info"}),
    "AlertmanagerNotificationsFailing": (15, "alertmanager-notifications-failing", {"alertmanager_notifications_failed_total"}),
}


def check_platform_rules(docs, label, alerts_md):
    """The PrometheusRule "platform" (monitors chart): the alerts are the ones in PLATFORM_ALERTS, each a ticket that waits at least its
    minimum, with a summary, a description and a runbook_url to its heading of the alerts runbook, on its metrics and a namespace. The
    Argo CD alerts need the PodMonitor that scrapes the application controller, so it must be rendered with them."""
    problems = []
    rules_docs = [d for d in docs if d.get("kind") == "PrometheusRule" and (d.get("metadata") or {}).get("name") == "platform"]
    if len(rules_docs) != 1:
        return ["{}: expected exactly one PrometheusRule named platform, found {}".format(label, len(rules_docs))]
    rules = [r for g in rules_docs[0]["spec"].get("groups") or [] for r in g.get("rules") or []]
    anchors = set()
    for line in open(alerts_md, encoding="utf-8"):
        if line.startswith("### "):
            anchors.add(re.sub(r"[^a-z0-9 -]", "", line[4:].strip().lower()).replace(" ", "-"))
    by_name = {r.get("alert"): r for r in rules}
    for name, (minimum, anchor, metrics) in PLATFORM_ALERTS.items():
        r = by_name.get(name)
        if r is None:
            problems.append("{}: the alert {} is missing".format(label, name))
            continue
        if (r.get("labels") or {}).get("severity") != "ticket":
            problems.append("{}: {} must have severity ticket".format(label, name))
        waited = _minutes(r.get("for"))
        if waited is None or waited < minimum:
            problems.append("{}: {} waits {} and must wait at least {}m".format(label, name, r.get("for"), minimum))
        ann = r.get("annotations") or {}
        for key in ("summary", "description", "runbook_url"):
            if not ann.get(key):
                problems.append("{}: {} has no {}".format(label, name, key))
        m = re.match(r"^https://\S+/docs/runbooks/alerts\.md#([a-z0-9-]+)$", str(ann.get("runbook_url", "")))
        if not m:
            problems.append("{}: the runbook_url of {} is not a link to docs/runbooks/alerts.md with an anchor".format(label, name))
        elif m.group(1) != anchor:
            problems.append("{}: the runbook_url of {} points at #{}, and should point at #{}".format(label, name, m.group(1), anchor))
        elif anchor not in anchors:
            problems.append("{}: the runbook_url of {} points at #{}, which is not a heading of the alerts runbook".format(label, name, anchor))
        expr = r.get("expr", "")
        used = set(re.findall(r"\b((?:kube|argocd|alertmanager)_[a-z_]+)\{", expr))
        if used != metrics:
            problems.append("{}: {} uses the metrics {} and should use {}".format(label, name, sorted(used), sorted(metrics)))
        if not re.search(r'namespace=~?"', expr):
            problems.append("{}: {} does not select a namespace".format(label, name))
    for name in by_name:
        if name not in PLATFORM_ALERTS:
            problems.append("{}: the alert {} is not one the check knows".format(label, name))
    if any(n.startswith("ArgoCD") for n in by_name):
        monitors = [d for d in docs if d.get("kind") == "PodMonitor"
                    and ((d.get("spec") or {}).get("selector") or {}).get("matchLabels", {}).get("app.kubernetes.io/name") == "argocd-application-controller"]
        if len(monitors) != 1:
            problems.append("{}: the Argo CD alerts need one PodMonitor for the application controller, found {}".format(label, len(monitors)))
        else:
            spec = monitors[0]["spec"]
            if (spec.get("namespaceSelector") or {}).get("matchNames") != ["argocd"]:
                problems.append("{}: the Argo CD PodMonitor must select the argocd namespace only".format(label))
            ports = [e.get("port") for e in spec.get("podMetricsEndpoints") or []]
            if ports != ["metrics"]:
                problems.append("{}: the Argo CD PodMonitor must scrape the port metrics, not {}".format(label, ports))
    return problems


def table_waves(readme):
    """{ApplicationSet name: wave} from the README table of '| wave | `name`, `name` ... |' rows."""
    waves = {}
    for line in open(readme, encoding="utf-8"):
        m = re.match(r"^\|\s*(-?\d+)\s*\|(.*)\|\s*$", line)
        if not m:
            continue
        for token in re.findall(r"`([a-z0-9-]+)`", m.group(2)):
            waves[token] = int(m.group(1))
    return waves


def check_server_side_diff(apps_dir):
    problems = []
    found = 0
    for path in sorted(glob.glob(apps_dir + "/*.yaml")):
        for d in yaml.safe_load_all(open(path, encoding="utf-8")):
            if not isinstance(d, dict) or d.get("kind") not in ("Application", "ApplicationSet"):
                continue
            # The controller reads the annotation of the Application; on the ApplicationSet itself it does nothing.
            app = d if d["kind"] == "Application" else (d.get("spec") or {}).get("template") or {}
            sync = (app.get("spec") or {}).get("syncPolicy") or {}
            if "ServerSideApply=true" not in (sync.get("syncOptions") or []):
                continue
            found += 1
            options = [o.strip() for o in str(annotations(app).get(COMPARE_OPTIONS, "")).split(",")]
            if "ServerSideDiff=true" not in options:
                problems.append(
                    "{} ({}) syncs with ServerSideApply=true, so its Application needs the annotation {}: ServerSideDiff=true".format(
                        d["metadata"]["name"], path, COMPARE_OPTIONS
                    )
                )
    if not found:
        problems.append("no Application with ServerSideApply=true found in {}".format(apps_dir))
    return problems


def check_waves(apps_dir, readme):
    problems = []
    actual = {}
    for path in sorted(glob.glob(apps_dir + "/*.yaml")):
        for d in yaml.safe_load_all(open(path, encoding="utf-8")):
            if isinstance(d, dict) and d.get("kind") == "ApplicationSet":
                wave = annotations(d).get(WAVE)
                actual[d["metadata"]["name"]] = (int(wave) if wave is not None else None, path)
    documented = table_waves(readme)

    def wave(name):
        w = actual.get(name, (None, ""))[0]
        if w is None:
            problems.append("ApplicationSet {} has no {} annotation (or does not exist)".format(name, WAVE))
        return w

    # Intent: the order the ApplicationSets are created in.
    before = [
        ("data-namespaces", "data-secrets"),
        ("data-storage", "data-postgres"),
        ("data-secrets", "data-postgres"),
        ("data-secrets", "data-valkey"),
        ("data-secrets", "data-rabbitmq"),
        ("data-cnpg-operator", "data-postgres"),
        ("data-rabbitmq-operator", "data-rabbitmq"),
        ("data-rabbitmq", "data-rabbitmq-credentials"),
        ("data-rabbitmq-credentials", "apps-orders"),
        ("data-postgres", "apps-orders"),
        ("data-postgres", "apps-payments"),
        ("observability-secrets", "observability-stack"),
        ("observability-stack", "observability-collector"),
        ("observability-stack", "observability-monitors"),
        ("observability-stack", "observability-dashboards"),
        ("observability-stack", "observability-loki"),
        ("observability-loki", "observability-alloy"),
        ("observability-tempo", "observability-collector"),
        # The policies come after the workloads they cover.
        ("data-rabbitmq-credentials", "data-network-policies"),
        ("observability-alloy", "observability-network-policies"),
        # The policy engine comes before the services, and its network policies after it.
        ("observability-network-policies", "policy-kyverno"),
        ("policy-kyverno", "apps-notifier"),
        ("policy-kyverno", "policy-network-policies"),
        ("policy-network-policies", "policy-policies"),
        ("policy-kyverno", "policy-policies"),
        # The External Secrets Operator and its store come before everything that will read secrets through them, and the store after
        # the operator whose CRDs define its kind.
        ("eso-operator", "eso-store"),
        ("eso-operator", "eso-network-policies"),
        ("eso-store", "data-namespaces"),
        ("eso-store", "data-secrets"),
        ("eso-store", "observability-secrets"),
        ("eso-store", "apps-notifier"),
        # The controller comes after the observability stack (its analyses read Prometheus), its network policies after it, and both before
        # the services that will use Rollouts.
        ("observability-network-policies", "delivery-argo-rollouts"),
        ("delivery-argo-rollouts", "delivery-network-policies"),
        ("delivery-argo-rollouts", "apps-notifier"),
        # The remediation service comes after the stack whose Alertmanager feeds it and whose CRDs its ServiceMonitor needs, and after the
        # network policies of its namespace, which already hold its rules.
        ("observability-stack", "observability-remediation"),
        ("observability-network-policies", "observability-remediation"),
    ]
    for first, second in before:
        a, b = wave(first), wave(second)
        if a is not None and b is not None and not a < b:
            problems.append("sync-wave order: {} (wave {}) must come before {} (wave {})".format(first, a, second, b))

    # The README must say what the files say.
    for name, (w, path) in sorted(actual.items()):
        if not name.startswith(("data-", "apps-", "observability-", "policy-", "eso-", "delivery-")):
            continue
        if name not in documented:
            problems.append("{} ({}) is not in the wave table of {}".format(name, path, readme))
        elif w is not None and documented[name] != w:
            problems.append(
                "{}: wave {} in {} but {} in the table of {}".format(name, w, path, documented[name], readme)
            )
    for name in documented:
        if name.startswith(("data-", "apps-", "observability-", "policy-")) and name not in actual:
            problems.append("{} is in the wave table of {} but no ApplicationSet has that name".format(name, readme))
    return problems


def selects(selector, labels):
    """True if a NetworkPolicy podSelector selects a pod with these labels (matchLabels and matchExpressions In)."""
    for key, value in (selector.get("matchLabels") or {}).items():
        if labels.get(key) != value:
            return False
    for expr in selector.get("matchExpressions") or []:
        if expr.get("operator") == "In":
            if labels.get(expr["key"]) not in (expr.get("values") or []):
                return False
        else:
            return False
    return True


def internet_egress_ok(policy, direction, rule):
    """True for the one kind of policy that may open a /0 range: an egress policy that says why in the annotation
    platform.example/internet-egress and allows TCP 443 and nothing else (public registry and Sigstore addresses)."""
    reason = annotations(policy).get("platform.example/internet-egress", "")
    ports = rule.get("ports") or []
    return (
        direction == "egress"
        and bool(reason.strip())
        and len(ports) == 1
        and ports[0].get("port") == 443
        and ports[0].get("protocol", "TCP") == "TCP"
        and "endPort" not in ports[0]
    )


PROMETHEUS_PODS = {
    "app.kubernetes.io/name": "prometheus",
    "operator.prometheus.io/name": "kube-prometheus-stack-prometheus",
}


def kubelet_rule_ok(policy, direction, rule, cloud):
    """True for the one rule that may have no peer: on GKE, egress of the Prometheus pods on TCP 10250 (the kubelets), in a policy
    that says why in the annotation platform.example/any-destination."""
    return (
        cloud == "gcp"
        and direction == "egress"
        and (policy.get("metadata") or {}).get("namespace") == "observability"
        and (policy.get("spec") or {}).get("podSelector") == {"matchLabels": PROMETHEUS_PODS}
        and bool(annotations(policy).get("platform.example/any-destination", "").strip())
        and rule.get("ports") in ([{"protocol": "TCP", "port": 10250}], [{"port": 10250}])
    )


def is_open_range(cidr):
    """True for a range wider than a /8: 0.0.0.0/0, and the halves and quarters that add up to it."""
    prefix = cidr.rpartition("/")[2]
    return "." in cidr and prefix.isdigit() and int(prefix) < 8 or cidr.endswith("/0")


def check_network_policies(docs, label, cloud="aws"):
    """Network policies: a deny for every pod, allows that come first, nothing open to the world.

    Every pod template (Deployment, StatefulSet, Job) in the render with a policy-controlled namespace must be selected by
    a policy that denies Ingress and Egress and lists no rule; every allow has a sync wave lower than the deny it goes
    with; no rule opens a whole address range or allows everything. The exceptions are the internet rule and, with cloud "gcp",
    the kubelet rule of Prometheus.
    """
    problems = []
    policies = [d for d in docs if d["kind"] == "NetworkPolicy"]
    if not policies:
        return ["{}: no NetworkPolicy is rendered".format(label)]

    def wave(doc):
        return int(annotations(doc).get(WAVE, "0"))

    def is_deny(doc):
        spec = doc.get("spec") or {}
        return set(spec.get("policyTypes") or []) == {"Ingress", "Egress"} and not spec.get("ingress") and not spec.get("egress")

    denies = [d for d in policies if is_deny(d)]
    if not denies:
        problems.append("{}: there is no default deny (a policy for Ingress and Egress with no rule)".format(label))
    allows = [d for d in policies if not is_deny(d)]
    for deny in denies:
        for allow in allows:
            if selects_same(deny, allow) and not wave(allow) < wave(deny):
                problems.append(
                    "{}: {} (wave {}) must have a lower sync wave than {} (wave {})".format(
                        label, name_of(allow), wave(allow), name_of(deny), wave(deny)
                    )
                )

    for d in policies:
        spec = d.get("spec") or {}
        for direction, peer_key in (("ingress", "from"), ("egress", "to")):
            for rule in spec.get(direction) or []:
                if not rule:
                    problems.append("{}: {} has an empty {} rule, which allows everything".format(label, name_of(d), direction))
                    continue
                if not rule.get("ports"):
                    problems.append("{}: {} has an {} rule without ports".format(label, name_of(d), direction))
                if not rule.get(peer_key) and not kubelet_rule_ok(d, direction, rule, cloud):
                    problems.append("{}: {} has an {} rule without a {}, which allows every address".format(label, name_of(d), direction, peer_key))
                for peer in rule.get(peer_key) or []:
                    cidr = (peer.get("ipBlock") or {}).get("cidr", "")
                    if is_open_range(cidr) and not internet_egress_ok(d, direction, rule):
                        problems.append("{}: {} allows the whole range {}".format(label, name_of(d), cidr))

    namespaces = {(d.get("metadata") or {}).get("namespace") for d in policies}
    for d in docs:
        if d["kind"] not in ("Deployment", "Rollout", "StatefulSet", "Job"):
            continue
        template = (d.get("spec") or {}).get("template") or {}
        pod_labels = (template.get("metadata") or {}).get("labels") or {}
        namespace = (d.get("metadata") or {}).get("namespace")
        if namespaces != {None} and namespace not in namespaces and None not in namespaces:
            continue
        if not any(selects(deny["spec"].get("podSelector") or {}, pod_labels) for deny in denies):
            problems.append("{}: the pods of {} are not covered by a default deny".format(label, name_of(d)))
    return problems


def selects_same(deny, allow):
    """True if the allow policy applies to pods that the deny policy also selects (same namespace, overlapping labels)."""
    if (deny.get("metadata") or {}).get("namespace") != (allow.get("metadata") or {}).get("namespace"):
        return False
    deny_sel = (deny.get("spec") or {}).get("podSelector") or {}
    allow_sel = (allow.get("spec") or {}).get("podSelector") or {}
    if not deny_sel.get("matchLabels") and not deny_sel.get("matchExpressions"):
        return True
    return all((allow_sel.get("matchLabels") or {}).get(k) == v for k, v in (deny_sel.get("matchLabels") or {}).items())


def pod_label_sets(docs):
    """Label sets that real pods (or the Services and monitors that select them) carry, from rendered manifests."""
    sets = []
    for d in docs:
        kind = d["kind"]
        name = (d.get("metadata") or {}).get("name")
        spec = d.get("spec") or {}
        if kind in ("Deployment", "Rollout", "StatefulSet", "DaemonSet", "Job"):
            labels = dict(((spec.get("template") or {}).get("metadata") or {}).get("labels") or {})
            if kind == "Job":
                # The Job controller adds this label to its pods.
                labels["batch.kubernetes.io/job-name"] = name
            sets.append(labels)
        elif kind == "Service":
            if spec.get("selector"):
                sets.append(dict(spec["selector"]))
        elif kind in ("ServiceMonitor", "PodMonitor"):
            match = (spec.get("selector") or {}).get("matchLabels")
            if match:
                sets.append(dict(match))
    return sets


def check_policy_labels(docs, label, namespaces):
    """Every label a NetworkPolicy uses to select or name a pod is carried by a pod in the rendered manifests, and every
    namespace it names is one of NAMESPACES. The manifests are all the charts together (the policies, the services, the data
    layer, the observability stack and the operators), so a guessed or outdated label fails here instead of silently
    selecting nothing (a policy that selects no pod denies nothing, and a peer that matches no pod allows nothing).
    """
    problems = []
    sets = pod_label_sets(docs)

    def usable(selector):
        return bool(selector.get("matchLabels") or selector.get("matchExpressions"))

    def carried(selector):
        return any(selects(selector, labels) for labels in sets)

    for d in docs:
        if d["kind"] != "NetworkPolicy":
            continue
        spec = d.get("spec") or {}
        selectors = [("selects", spec.get("podSelector") or {})]
        namespace_names = []
        for direction, key in (("ingress", "from"), ("egress", "to")):
            for rule in spec.get(direction) or []:
                for peer in rule.get(key) or []:
                    if peer.get("podSelector") is not None:
                        selectors.append(("names", peer["podSelector"]))
                    ns = (peer.get("namespaceSelector") or {}).get("matchLabels") or {}
                    if ns:
                        namespace_names.append(ns.get("kubernetes.io/metadata.name"))
        for role, selector in selectors:
            if usable(selector) and not carried(selector):
                problems.append(
                    "{}: {} {} pods with labels {} that no pod in the manifests has".format(
                        label, name_of(d), role, selector.get("matchLabels") or selector.get("matchExpressions")
                    )
                )
        for ns in namespace_names:
            if ns not in namespaces:
                problems.append("{}: {} names the namespace {}, which is not one of {}".format(label, name_of(d), ns, sorted(namespaces)))
    return problems


KYVERNO_CONTROLLERS = {
    "kyverno-admission-controller": "admission",
    "kyverno-background-controller": "background",
    "kyverno-cleanup-controller": "cleanup",
    "kyverno-reports-controller": "reports",
}
KYVERNO_EXCLUDED_NAMESPACES = {"kube-system", "kube-node-lease", "argocd", "kyverno"}
# What client-side apply can store: the last-applied annotation is limited to 256 KiB.
CLIENT_SIDE_APPLY_LIMIT = 262144


def cpu_millicores(text):
    """A CPU quantity in millicores: 100m is 100, 1 is 1000."""
    text = str(text)
    return float(text[:-1]) if text.endswith("m") else float(text) * 1000


def memory_mebibytes(text):
    """A memory quantity in MiB (binary and decimal suffixes)."""
    text = str(text)
    units = {"Ki": 1 / 1024, "Mi": 1, "Gi": 1024, "k": 1000 / 1048576, "M": 1000000 / 1048576, "G": 1000000000 / 1048576}
    for suffix in ("Ki", "Mi", "Gi", "k", "M", "G"):
        if text.endswith(suffix):
            return float(text[: -len(suffix)]) * units[suffix]
    return float(text) / 1048576


def check_kyverno(docs, label, appset_file):
    """The Kyverno install is safe and small: the four controllers have requests and limits and, with their replicas, request
    less than 600m CPU and 1Gi of memory; every webhook fails open and skips kube-system, kube-node-lease, argocd and kyverno;
    metrics are served on port 8000; the chart renders no Helm pre-delete hook (Argo CD does not run it; scripts/teardown-prep.sh
    removes the webhooks) and no webhook configuration (Kyverno makes its own); and, because a CRD is larger than client-side apply
    can store, the ApplicationSet syncs with ServerSideApply=true, in the namespace kyverno at the restricted level.
    """
    problems = []
    deployments = {(d.get("metadata") or {}).get("name"): d for d in docs if d["kind"] == "Deployment"}
    cpu = memory = 0.0
    for name in KYVERNO_CONTROLLERS:
        d = deployments.get(name)
        if d is None:
            problems.append("{}: the Deployment {} is not rendered".format(label, name))
            continue
        replicas = (d.get("spec") or {}).get("replicas") or 1
        pod = ((d.get("spec") or {}).get("template") or {}).get("spec") or {}
        containers = pod.get("containers") or []
        for c in containers + (pod.get("initContainers") or []):
            res = c.get("resources") or {}
            for part in ("requests", "limits"):
                for key in ("cpu", "memory"):
                    if key not in (res.get(part) or {}):
                        problems.append("{}: {} container {} has no {} {}".format(label, name, c["name"], part, key))
        # The long-running containers add up; an init container ends before they start.
        for c in containers:
            req = (c.get("resources") or {}).get("requests") or {}
            if "cpu" in req and "memory" in req:
                cpu += replicas * cpu_millicores(req["cpu"])
                memory += replicas * memory_mebibytes(req["memory"])
        ports = {p.get("containerPort") for c in containers for p in c.get("ports") or []}
        if 8000 not in ports:
            problems.append("{}: {} does not serve metrics on port 8000".format(label, name))
    if cpu >= 600:
        problems.append("{}: the controllers request {:g}m CPU, which is not under 600m".format(label, cpu))
    if memory >= 1024:
        problems.append("{}: the controllers request {:g}Mi of memory, which is not under 1Gi".format(label, memory))

    admission = deployments.get("kyverno-admission-controller")
    if admission is not None:
        args = [a for c in admission["spec"]["template"]["spec"]["containers"] for a in c.get("args") or []]
        if "--forceFailurePolicyIgnore=true" not in args:
            problems.append("{}: the admission controller does not force the webhook failure policy to Ignore (a dead Kyverno could block the cluster)".format(label))
    config = next((d for d in docs if d["kind"] == "ConfigMap" and (d.get("metadata") or {}).get("name") == "kyverno"), None)
    if config is None:
        problems.append("{}: no ConfigMap kyverno with the webhook settings".format(label))
    else:
        webhooks = json.loads((config.get("data") or {}).get("webhooks") or "{}")
        excluded = set()
        for expr in (webhooks.get("namespaceSelector") or {}).get("matchExpressions") or []:
            if expr.get("key") == "kubernetes.io/metadata.name" and expr.get("operator") == "NotIn":
                excluded.update(expr.get("values") or [])
        missing = KYVERNO_EXCLUDED_NAMESPACES - excluded
        if missing:
            problems.append("{}: the webhooks do not exclude the namespaces {}".format(label, ", ".join(sorted(missing))))
    if not any(d["kind"] == "Service" and any(p.get("port") == 8000 for p in (d.get("spec") or {}).get("ports") or []) for d in docs):
        problems.append("{}: no Service exposes the metrics port 8000".format(label))
    for d in docs:
        if d["kind"] in ("ValidatingWebhookConfiguration", "MutatingWebhookConfiguration"):
            problems.append("{}: {} is rendered; Kyverno creates its own webhook configurations".format(label, name_of(d)))
        if "pre-delete" in str(annotations(d).get(HELM_HOOK, "")):
            problems.append("{}: {} is a Helm pre-delete hook, which Argo CD does not run".format(label, name_of(d)))

    crds = [d for d in docs if d["kind"] == "CustomResourceDefinition"]
    appset = yaml.safe_load(open(appset_file, encoding="utf-8"))
    sync = (((appset.get("spec") or {}).get("template") or {}).get("spec") or {}).get("syncPolicy") or {}
    if not crds:
        problems.append("{}: no CRD is rendered; render with --include-crds".format(label))
    big = [d["metadata"]["name"] for d in crds if len(json.dumps(d)) > CLIENT_SIDE_APPLY_LIMIT]
    if big and "ServerSideApply=true" not in (sync.get("syncOptions") or []):
        problems.append(
            "{}: {} is larger than client-side apply can store (256 KiB), so the ApplicationSet needs ServerSideApply=true".format(label, big[0])
        )
    labels = ((sync.get("managedNamespaceMetadata") or {}).get("labels")) or {}
    if labels.get("pod-security.kubernetes.io/enforce") != "restricted":
        problems.append("{}: the kyverno namespace is not created at the restricted Pod Security level".format(label))
    if (((appset.get("spec") or {}).get("template") or {}).get("spec") or {}).get("destination", {}).get("namespace") != "kyverno":
        problems.append("{}: the ApplicationSet does not deploy to the kyverno namespace".format(label))
    match = (((appset.get("spec") or {}).get("generators") or [{}])[0].get("clusters") or {}).get("selector", {}).get("matchLabels", {})
    if match.get("platform.example/policy") != "true":
        problems.append("{}: the ApplicationSet does not select clusters by platform.example/policy=true".format(label))
    return problems


ESO_DEPLOYMENTS = ("external-secrets", "external-secrets-webhook", "external-secrets-cert-controller")
ESO_CREDENTIAL_KEYS = {"secretRef", "accessKeyIDSecretRef", "secretAccessKeySecretRef", "sessionTokenSecretRef", "accessKeyID", "secretAccessKey"}


def check_external_secrets(docs, label, appset_file):
    problems = []
    deployments = {(d.get("metadata") or {}).get("name"): d for d in docs if d["kind"] == "Deployment"}
    for extra in sorted(set(deployments) - set(ESO_DEPLOYMENTS)):
        problems.append("{}: the Deployment {} is not one of the three of the operator".format(label, extra))
    cpu = memory = 0.0
    for name in ESO_DEPLOYMENTS:
        d = deployments.get(name)
        if d is None:
            problems.append("{}: the Deployment {} is not rendered".format(label, name))
            continue
        replicas = (d.get("spec") or {}).get("replicas") or 1
        pod = ((d.get("spec") or {}).get("template") or {}).get("spec") or {}
        for c in (pod.get("containers") or []) + (pod.get("initContainers") or []):
            res = c.get("resources") or {}
            for part in ("requests", "limits"):
                for key in ("cpu", "memory"):
                    if key not in (res.get(part) or {}):
                        problems.append("{}: {} container {} has no {} {}".format(label, name, c["name"], part, key))
        for c in pod.get("containers") or []:
            req = (c.get("resources") or {}).get("requests") or {}
            if "cpu" in req and "memory" in req:
                cpu += replicas * cpu_millicores(req["cpu"])
                memory += replicas * memory_mebibytes(req["memory"])
        ports = {p.get("containerPort") for c in pod.get("containers") or [] for p in c.get("ports") or []}
        if 8080 not in ports:
            problems.append("{}: {} does not serve metrics on port 8080".format(label, name))
    if cpu >= 200:
        problems.append("{}: the operator requests {:g}m CPU, which is not under 200m".format(label, cpu))
    if memory >= 300:
        problems.append("{}: the operator requests {:g}Mi of memory, which is not under 300Mi".format(label, memory))

    controller = deployments.get("external-secrets")
    if controller is not None:
        account = (((controller.get("spec") or {}).get("template") or {}).get("spec") or {}).get("serviceAccountName")
        if account != "external-secrets":
            problems.append("{}: the controller runs as {!r}, not as the service account external-secrets that the IAM role trusts".format(label, account))
        sa = next((d for d in docs if d["kind"] == "ServiceAccount" and (d.get("metadata") or {}).get("name") == "external-secrets"), None)
        role = ((sa or {}).get("metadata") or {}).get("annotations", {}).get("eks.amazonaws.com/role-arn") if sa else None
        if sa is None:
            problems.append("{}: no ServiceAccount external-secrets is rendered".format(label))
        elif not role or not str(role).startswith("arn:"):
            problems.append("{}: the service account external-secrets has no eks.amazonaws.com/role-arn annotation with a role ARN".format(label))

    for d in docs:
        if d["kind"] in ("ValidatingWebhookConfiguration", "MutatingWebhookConfiguration"):
            for hook in d.get("webhooks") or []:
                if hook.get("failurePolicy") != "Ignore":
                    problems.append("{}: the webhook {} of {} fails closed (failurePolicy {}); a dead operator could block the cluster".format(
                        label, hook.get("name"), name_of(d), hook.get("failurePolicy")))
                service = (hook.get("clientConfig") or {}).get("service") or {}
                if service.get("name") != "external-secrets-webhook" or service.get("namespace") != "external-secrets":
                    problems.append("{}: the webhook {} does not call the Service external-secrets-webhook in external-secrets".format(label, hook.get("name")))
        if d["kind"] in ("ClusterSecretStore", "SecretStore", "ExternalSecret", "ClusterExternalSecret"):
            problems.append("{}: {} is rendered; the operator chart holds no store and no ExternalSecret".format(label, name_of(d)))
        if "pre-delete" in str(annotations(d).get(HELM_HOOK, "")):
            problems.append("{}: {} is a Helm pre-delete hook, which Argo CD does not run".format(label, name_of(d)))
    if not any(d["kind"] == "ValidatingWebhookConfiguration" for d in docs):
        problems.append("{}: no validating webhook configuration is rendered".format(label))
    services = [d for d in docs if d["kind"] == "Service" and any(p.get("name") == "metrics" and p.get("port") == 8080 for p in (d.get("spec") or {}).get("ports") or [])]
    if len(services) != 3:
        problems.append("{}: expected a metrics Service (port 8080) for each of the three pods, found {}".format(label, len(services)))

    crds = [d for d in docs if d["kind"] == "CustomResourceDefinition"]
    appset = yaml.safe_load(open(appset_file, encoding="utf-8"))
    tpl = ((appset.get("spec") or {}).get("template") or {}).get("spec") or {}
    sync = tpl.get("syncPolicy") or {}
    if not crds:
        problems.append("{}: no CRD is rendered; render with --include-crds".format(label))
    big = [d["metadata"]["name"] for d in crds if len(json.dumps(d)) > CLIENT_SIDE_APPLY_LIMIT]
    if big and "ServerSideApply=true" not in (sync.get("syncOptions") or []):
        problems.append(
            "{}: {} is larger than client-side apply can store (256 KiB), so the ApplicationSet needs ServerSideApply=true".format(label, big[0])
        )
    labels = ((sync.get("managedNamespaceMetadata") or {}).get("labels")) or {}
    if labels.get("pod-security.kubernetes.io/enforce") != "restricted":
        problems.append("{}: the external-secrets namespace is not created at the restricted Pod Security level".format(label))
    if tpl.get("destination", {}).get("namespace") != "external-secrets":
        problems.append("{}: the ApplicationSet does not deploy to the external-secrets namespace".format(label))
    match = (((appset.get("spec") or {}).get("generators") or [{}])[0].get("clusters") or {}).get("selector", {}).get("matchLabels", {})
    if match.get("platform.example/external-secrets") != "true":
        problems.append("{}: the ApplicationSet does not select clusters by platform.example/external-secrets=true".format(label))
    params = {p.get("name"): p.get("value", "") for p in ((tpl.get("source") or {}).get("helm") or {}).get("parameters") or []}
    if "platform.example/external-secrets-role-arn" not in params.get("roleArn", ""):
        problems.append("{}: the ApplicationSet does not pass roleArn from the annotation platform.example/external-secrets-role-arn".format(label))
    ignored = [i for i in tpl.get("ignoreDifferences") or []]
    if not any(i.get("kind") == "ValidatingWebhookConfiguration" for i in ignored):
        problems.append("{}: the CA bundle that the certificate controller writes into the webhooks is not ignored".format(label))
    if "RespectIgnoreDifferences=true" not in (sync.get("syncOptions") or []):
        problems.append("{}: the ApplicationSet ignores differences but does not respect them in the sync (RespectIgnoreDifferences=true)".format(label))
    return problems


def check_eso_store(docs, label, appset_file):
    problems = []
    stores = [d for d in docs if d["kind"] == "ClusterSecretStore"]
    others = [name_of(d) for d in docs if d["kind"] != "ClusterSecretStore"]
    if len(stores) != 1:
        return ["{}: expected one ClusterSecretStore, found {}".format(label, len(stores))]
    if others:
        problems.append("{}: the store chart renders only the store, not {}".format(label, ", ".join(others)))
    store = stores[0]
    if store.get("apiVersion") != "external-secrets.io/v1":
        problems.append("{}: the store must be external-secrets.io/v1, not {}".format(label, store.get("apiVersion")))
    if store["metadata"]["name"] != "aws-parameter-store":
        problems.append("{}: the store must be named aws-parameter-store".format(label))
    aws = (((store.get("spec") or {}).get("provider")) or {}).get("aws") or {}
    if list(((store.get("spec") or {}).get("provider") or {}).keys()) != ["aws"]:
        problems.append("{}: the store must have the aws provider and no other".format(label))
    if aws.get("service") != "ParameterStore":
        problems.append("{}: the service must be ParameterStore, not {}".format(label, aws.get("service")))
    if not re.fullmatch(r"[a-z]{2}(?:-[a-z]+)+-[0-9]", str(aws.get("region", ""))):
        problems.append("{}: the store has no AWS region".format(label))
    ref = (((aws.get("auth") or {}).get("jwt")) or {}).get("serviceAccountRef") or {}
    if (ref.get("name"), ref.get("namespace")) != ("external-secrets", "external-secrets"):
        problems.append("{}: the store must sign in with the service account external-secrets in the namespace external-secrets (jwt)".format(label))
    if list((aws.get("auth") or {}).keys()) != ["jwt"]:
        problems.append("{}: the only authentication is jwt".format(label))

    def walk(node, path):
        if isinstance(node, dict):
            for k, v in node.items():
                if k in ESO_CREDENTIAL_KEYS:
                    problems.append("{}: the store has {} at {}; it must hold no credential".format(label, k, path))
                walk(v, path + "." + str(k))
        elif isinstance(node, list):
            for i, v in enumerate(node):
                walk(v, "{}[{}]".format(path, i))
        elif isinstance(node, str) and re.search(r"AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}", node):
            problems.append("{}: an AWS access key id is in the store at {}".format(label, path))

    walk(store.get("spec"), "spec")
    if "SkipDryRunOnMissingResource=true" not in str(annotations(store).get("argocd.argoproj.io/sync-options", "")):
        problems.append("{}: the store must carry SkipDryRunOnMissingResource=true (its kind comes from the operator's CRDs)".format(label))
    appset = yaml.safe_load(open(appset_file, encoding="utf-8"))
    tpl = ((appset.get("spec") or {}).get("template") or {}).get("spec") or {}
    params = {p.get("name"): p.get("value", "") for p in ((tpl.get("source") or {}).get("helm") or {}).get("parameters") or []}
    if "platform.example/region" not in params.get("region", ""):
        problems.append("{}: the ApplicationSet does not pass the region from the annotation platform.example/region".format(label))
    if "platform.example/secrets-prefix" not in params.get("parameterPrefix", ""):
        problems.append("{}: the ApplicationSet does not pass the path from the annotation platform.example/secrets-prefix".format(label))
    match = (((appset.get("spec") or {}).get("generators") or [{}])[0].get("clusters") or {}).get("selector", {}).get("matchLabels", {})
    if match.get("platform.example/external-secrets") != "true":
        problems.append("{}: the ApplicationSet does not select clusters by platform.example/external-secrets=true".format(label))
    return problems


SECRETS_STORE = "aws-parameter-store"


def _secrets_contract(contract_file):
    return yaml.safe_load(open(contract_file, encoding="utf-8"))["secrets"]


def _manifest_entries(manifest_file):
    doc = yaml.safe_load(open(manifest_file, encoding="utf-8"))
    return {s["name"]: s for s in doc.get("secrets") or []}


def check_secrets_external(docs, label, prefix, contract_file, manifest_file):
    problems = []
    contract = _secrets_contract(contract_file)
    manifest = _manifest_entries(manifest_file)
    prefix = prefix.rstrip("/")

    def fail(message):
        problems.append("{}: {}".format(label, message))

    for d in docs:
        if d["kind"] == "Secret" and (d.get("data") or d.get("stringData")):
            fail("{} holds data; in external mode no chart renders a Secret with a value".format(name_of(d)))
        elif d["kind"] == "Secret":
            fail("{} is rendered; the Secrets are made by the ExternalSecrets".format(name_of(d)))
        if d["kind"] == "Job" and creates_secrets(d, docs):
            fail("{} makes Secrets; in external mode no Job generates or copies a credential".format(name_of(d)))
        if d["kind"] in ("Role", "ClusterRole"):
            for rule in d.get("rules") or []:
                if "secrets" in (rule.get("resources") or []) and WRITE_VERBS & set(rule.get("verbs") or []):
                    fail("{} may write Secrets; in external mode nothing needs to".format(name_of(d)))
        labels = (d.get("metadata") or {}).get("labels") or {}
        pod_labels = (pod_template(d).get("metadata") or {}).get("labels") or {} if d["kind"] in ("Job", "Deployment", "StatefulSet") else {}
        if "platform.example/policy-exempt" in labels or "platform.example/policy-exempt" in pod_labels:
            fail("{} carries the label platform.example/policy-exempt; in external mode nothing needs the exemption".format(name_of(d)))

    declared = {}
    referenced = set()
    for d in docs:
        if d["kind"] != "ExternalSecret":
            continue
        meta = d["metadata"]
        where = "ExternalSecret {}/{}".format(meta.get("namespace"), meta["name"])
        spec = d.get("spec") or {}
        if d.get("apiVersion") != "external-secrets.io/v1":
            fail("{} is {}, not external-secrets.io/v1".format(where, d.get("apiVersion")))
        ref = spec.get("secretStoreRef") or {}
        if (ref.get("kind"), ref.get("name")) != ("ClusterSecretStore", SECRETS_STORE):
            fail("{} does not use the ClusterSecretStore {}".format(where, SECRETS_STORE))
        if spec.get("refreshInterval") != "1h":
            fail("{} has the refresh interval {}, not 1h".format(where, spec.get("refreshInterval")))
        target = spec.get("target") or {}
        if target.get("creationPolicy") != "Owner":
            fail("{} does not have creationPolicy Owner".format(where))
        if "SkipDryRunOnMissingResource=true" not in str(annotations(d).get("argocd.argoproj.io/sync-options", "")):
            fail("{} does not skip the dry run (its kind comes from the operator's CRDs)".format(where))
        keys = {}
        for item in spec.get("data") or []:
            key = (item.get("remoteRef") or {}).get("key", "")
            keys[item.get("secretKey")] = key
            if not key.startswith(prefix + "/"):
                fail("{} reads {!r}, which is not under {}".format(where, key, prefix))
                continue
            entry = key[len(prefix) + 1:]
            if entry not in manifest:
                fail("{} reads {!r}, which is not an entry of scripts/secrets/manifest.yaml".format(where, key))
            else:
                referenced.add(entry)
        for extra in spec.get("dataFrom") or []:
            fail("{} uses dataFrom; every key must be listed, so that the manifest can be checked".format(where))
        template = target.get("template") or {}
        shown = set((template.get("data") or {}).keys()) or set(keys)
        declared[(meta.get("namespace"), target.get("name", meta["name"]))] = {
            "type": template.get("type", "Opaque"),
            "labels": (template.get("metadata") or {}).get("labels") or {},
            "keys": shown,
            "remote": keys,
            "where": where,
        }
        if target.get("name", meta["name"]) != meta["name"]:
            fail("{} makes a Secret with another name ({}); the object and its Secret are named alike".format(where, target.get("name")))

    expected = {(c["namespace"], c["name"]): c for c in contract}
    for (ns, name), c in expected.items():
        got = declared.get((ns, name))
        if got is None:
            fail("no ExternalSecret makes the Secret {}/{}".format(ns, name))
            continue
        if got["type"] != c["type"]:
            fail("{} makes a Secret of type {}, the contract says {}".format(got["where"], got["type"], c["type"]))
        if got["labels"] != (c.get("labels") or {}):
            fail("{} labels the Secret {}, the contract says {}".format(got["where"], got["labels"], c.get("labels") or {}))
        if got["keys"] != set(c["keys"]):
            missing = sorted(set(c["keys"]) - got["keys"])
            extra = sorted(got["keys"] - set(c["keys"]))
            fail("{} has the keys {}: missing {}, not in the contract {}".format(got["where"], sorted(got["keys"]), missing, extra))
        want = {prefix + "/" + path for path in c.get("remote") or []}
        if set(got["remote"].values()) != want:
            fail("{} reads {}, the contract says {}".format(got["where"], sorted(got["remote"].values()), sorted(want)))
    for (ns, name), got in declared.items():
        if (ns, name) not in expected:
            fail("{} makes the Secret {}/{}, which is not in scripts/secrets/contract.yaml".format(got["where"], ns, name))
    for entry, item in manifest.items():
        if entry not in referenced and not item.get("unused"):
            fail("the manifest entry {} is read by no ExternalSecret (mark it unused: true if nothing reads it yet)".format(entry))
    return problems


def check_secrets_generated(docs, label, contract_file):
    problems = []
    contract = _secrets_contract(contract_file)
    text = ""
    for d in docs:
        if d["kind"] == "Job":
            text += script_text(d) + "\n"
        if d["kind"] == "ConfigMap":
            text += "\n".join(str(v) for v in (d.get("data") or {}).values()) + "\n"
    for c in contract:
        ns, name = c["namespace"], c["name"]
        if c["generator"] == "operator":
            if name not in text:
                problems.append("{}: the copy Job does not read the operator's Secret {}".format(label, name))
            continue
        where = "{}/{}".format(ns, name)
        if not re.search(r"(?<![\w-]){}(?![\w-])".format(re.escape(name)), text):
            problems.append("{}: no generator makes the Secret {}".format(label, where))
            continue
        if not re.search(r"(?<![\w-]){}(?![\w])".format(re.escape(ns)), text):
            problems.append("{}: no generator works in the namespace {} of the Secret {}".format(label, ns, where))
        for key in c["keys"]:
            if not re.search(r"\\?\"{}\\?\"".format(re.escape(key)), text):
                problems.append("{}: the generator of {} does not set the key {}".format(label, where, key))
        if c["type"] != "Opaque" and c["type"] not in text:
            problems.append("{}: the generator of {} does not set the type {}".format(label, where, c["type"]))
        for lk in (c.get("labels") or {}):
            if lk not in text:
                problems.append("{}: the generator of {} does not set the label {}".format(label, where, lk))
    return problems


ROLLOUTS_CRDS = {
    "rollouts.argoproj.io",
    "analysisruns.argoproj.io",
    "analysistemplates.argoproj.io",
    "clusteranalysistemplates.argoproj.io",
    "experiments.argoproj.io",
}
ROLLOUTS_PROVIDER_GROUPS = ("istio.io", "elbv2.k8s.aws", "smi-spec.io", "gateway.networking.k8s.io", "traefik", "getambassador.io", "appmesh", "apisix", "projectcontour", "solo.io")


def check_argo_rollouts(docs, label, appset_file):
    problems = []

    def fail(message):
        problems.append("{}: {}".format(label, message))

    deployments = [d for d in docs if d["kind"] == "Deployment"]
    if [d["metadata"]["name"] for d in deployments] != ["argo-rollouts"]:
        fail("the only Deployment must be argo-rollouts (no dashboard), found {}".format([d["metadata"]["name"] for d in deployments]))
    controller = next((d for d in deployments if d["metadata"]["name"] == "argo-rollouts"), None)
    if controller is not None:
        spec = controller["spec"]
        replicas = spec.get("replicas") or 1
        pod = spec["template"]["spec"]
        if pod.get("priorityClassName") != "platform-addons-critical":
            fail("the controller must use the priority class platform-addons-critical, not {!r}".format(pod.get("priorityClassName")))
        podsc = pod.get("securityContext") or {}
        if podsc.get("runAsNonRoot") is not True:
            fail("the controller pod must set runAsNonRoot: true")
        if pod.get("hostNetwork") or pod.get("hostPID") or pod.get("hostIPC"):
            fail("the controller must not use the host network or the host namespaces")
        cpu = memory = 0.0
        for c in pod.get("containers") or []:
            sc = c.get("securityContext") or {}
            res = c.get("resources") or {}
            for part in ("requests", "limits"):
                for key in ("cpu", "memory"):
                    if key not in (res.get(part) or {}):
                        fail("container {} has no {} {}".format(c["name"], part, key))
            req = res.get("requests") or {}
            if "cpu" in req and "memory" in req:
                cpu += cpu_millicores(req["cpu"])
                memory += memory_mebibytes(req["memory"])
            seccomp = (sc.get("seccompProfile") or podsc.get("seccompProfile") or {}).get("type")
            if seccomp != "RuntimeDefault":
                fail("container {} must have the seccomp profile RuntimeDefault".format(c["name"]))
            if sc.get("allowPrivilegeEscalation") is not False:
                fail("container {} must set allowPrivilegeEscalation: false".format(c["name"]))
            if sc.get("readOnlyRootFilesystem") is not True:
                fail("container {} must have a read-only root filesystem".format(c["name"]))
            if (sc.get("capabilities") or {}).get("drop") != ["ALL"]:
                fail("container {} must drop all capabilities".format(c["name"]))
            if sc.get("privileged"):
                fail("container {} is privileged".format(c["name"]))
            ports = {p.get("containerPort") for p in c.get("ports") or []}
            if 8090 not in ports:
                fail("container {} does not serve metrics on port 8090".format(c["name"]))
            if replicas > 1 and "--leader-elect" not in (c.get("args") or []):
                fail("{} replicas without --leader-elect would all act at once".format(replicas))
        if cpu >= 100:
            fail("the controller requests {:g}m CPU, which is not under 100m".format(cpu))
        if memory >= 128:
            fail("the controller requests {:g}Mi of memory, which is not under 128Mi".format(memory))
    services = [d for d in docs if d["kind"] == "Service" and any(p.get("name") == "metrics" and p.get("port") == 8090 for p in (d.get("spec") or {}).get("ports") or [])]
    if len(services) != 1:
        fail("expected one Service with the port metrics (8090), found {}".format(len(services)))
    for d in docs:
        if d["kind"] in ("ValidatingWebhookConfiguration", "MutatingWebhookConfiguration"):
            fail("{} is rendered; the controller has no webhook".format(name_of(d)))
        if d["kind"] in ("Rollout", "AnalysisTemplate", "ClusterAnalysisTemplate", "AnalysisRun", "Experiment"):
            fail("{} is rendered; the controller chart holds no Rollout and no analysis".format(name_of(d)))
        if d["kind"] == "Secret":
            fail("{} is rendered; there are no notifications to configure".format(name_of(d)))
        if d["kind"] in ("ClusterRole", "Role"):
            for rule in d.get("rules") or []:
                for group in rule.get("apiGroups") or []:
                    if any(g in group for g in ROLLOUTS_PROVIDER_GROUPS):
                        fail("{} has rights on {}; no traffic router is used, so the provider rights stay off".format(name_of(d), group))
    crds = {d["metadata"]["name"]: d for d in docs if d["kind"] == "CustomResourceDefinition"}
    if not crds:
        fail("no CRD is rendered; render with --include-crds")
    else:
        for missing in sorted(ROLLOUTS_CRDS - set(crds)):
            fail("the CRD {} is not rendered".format(missing))
    appset = yaml.safe_load(open(appset_file, encoding="utf-8"))
    tpl = ((appset.get("spec") or {}).get("template") or {}).get("spec") or {}
    sync = tpl.get("syncPolicy") or {}
    near = [n for n, d in crds.items() if len(json.dumps(d)) > CLIENT_SIDE_APPLY_LIMIT * 0.8]
    if near and "ServerSideApply=true" not in (sync.get("syncOptions") or []):
        fail("{} is within 20 percent of what client-side apply can store (256 KiB), or over it, so the ApplicationSet needs ServerSideApply=true".format(near[0]))
    labels = ((sync.get("managedNamespaceMetadata") or {}).get("labels")) or {}
    if labels.get("pod-security.kubernetes.io/enforce") != "restricted":
        fail("the argo-rollouts namespace is not created at the restricted Pod Security level")
    if tpl.get("destination", {}).get("namespace") != "argo-rollouts":
        fail("the ApplicationSet does not deploy to the argo-rollouts namespace")
    if tpl.get("project") != "platform-addons":
        fail("the ApplicationSet does not use the platform-addons project")
    match = (((appset.get("spec") or {}).get("generators") or [{}])[0].get("clusters") or {}).get("selector", {}).get("matchLabels", {})
    if match.get("platform.example/progressive-delivery") != "true":
        fail("the ApplicationSet does not select clusters by platform.example/progressive-delivery=true")
    return problems


def duration_seconds(text):
    """Seconds in a duration such as 90s, 5m or 1h (Rollouts and the analysis use these); None when it is not one."""
    m = re.fullmatch(r"(\d+)([smh])", str(text))
    return int(m.group(1)) * {"s": 1, "m": 60, "h": 3600}[m.group(2)] if m else None


def slo_objective(values_file, name):
    for slo in (yaml.safe_load(open(values_file, encoding="utf-8")).get("slo") or {}).get("slos") or []:
        if slo.get("name") == name:
            return float(slo["objective"])
    return None


ROLLOUT_MAX_MARGIN = 0.10


def check_rollout(docs, label, deployment_file, mode, monitors_values):
    """The Rollout mode of the service chart (rollout.enabled) against the Deployment mode of the same inputs, and the rules for a canary.

    Parity: the pod template (labels, annotations, containers, probes, resources, security context, priority class, topology spread),
    the selector, the replica count and every other object are the same in both modes. The only difference allowed in the pod template
    is the label the topology spread uses to tell the revisions apart (pod-template-hash for a Deployment, rollouts-pod-template-hash
    for a Rollout). The autoscaler targets the Rollout. The Service and the budget select the labels both revisions share.

    Rules: a progress deadline that aborts, steps with a weight, no traffic router, maxUnavailable 0 within the budget, and (MODE
    "analysis") a background analysis whose every metric has a success condition and a failure condition, limits, a query on the canary
    pods only (the pod name holds the pod template hash, which is passed in), a minimum request count and a no-data value, and
    thresholds at the SLO objectives minus a margin of at most ROLLOUT_MAX_MARGIN. The analysis has to decide, as inconclusive or as
    failed, before the pauses of the steps run out, or an idle canary would be promoted without a decision. MODE "no-analysis": no
    AnalysisTemplate and no analysis in the Rollout.
    """
    problems = []

    def fail(message):
        problems.append("{}: {}".format(label, message))

    rollouts = [d for d in docs if d["kind"] == "Rollout"]
    if [d["kind"] for d in docs].count("Deployment"):
        fail("the Rollout render still has a Deployment")
    if len(rollouts) != 1:
        return problems + ["{}: expected one Rollout, found {}".format(label, len(rollouts))]
    ro = rollouts[0]
    spec = ro["spec"]
    other = [d for d in yaml.safe_load_all(open(deployment_file, encoding="utf-8")) if d]
    deployments = [d for d in other if d["kind"] == "Deployment"]
    if len(deployments) != 1 or any(d["kind"] == "Rollout" for d in other):
        return problems + ["{}: {} must hold one Deployment and no Rollout".format(label, deployment_file)]
    dep = deployments[0]

    def template_without_hash_key(t):
        t = yaml.safe_load(yaml.safe_dump(t))
        for c in (t.get("spec") or {}).get("topologySpreadConstraints") or []:
            c.pop("matchLabelKeys", None)
        return t

    dep_t, ro_t = dep["spec"]["template"], spec["template"]
    if template_without_hash_key(dep_t) != template_without_hash_key(ro_t):
        fail("the pod template of the Rollout differs from the pod template of the Deployment (labels, probes, resources, security or spread)")
    for name, t, want in (("Deployment", dep_t, ["pod-template-hash"]), ("Rollout", ro_t, ["rollouts-pod-template-hash"])):
        for c in (t["spec"].get("topologySpreadConstraints") or []):
            if c.get("matchLabelKeys") != want:
                fail("the topology spread of the {} must tell the revisions apart with {}, not {}".format(name, want[0], c.get("matchLabelKeys")))
    if spec.get("selector") != dep["spec"].get("selector"):
        fail("the selector of the Rollout differs from the selector of the Deployment")
    if spec.get("replicas") != dep["spec"].get("replicas"):
        fail("replicas is {} in the Rollout and {} in the Deployment".format(spec.get("replicas"), dep["spec"].get("replicas")))

    def rest(items):
        out = {}
        for d in items:
            if d["kind"] in ("Deployment", "Rollout", "AnalysisTemplate"):
                continue
            d = yaml.safe_load(yaml.safe_dump(d))
            if d["kind"] == "HorizontalPodAutoscaler":
                d["spec"]["scaleTargetRef"] = {"name": d["spec"]["scaleTargetRef"]["name"]}
            out[(d["kind"], d["metadata"]["name"])] = d
        return out

    if rest(docs) != rest(other):
        fail("the objects other than the workload and the analysis are not the same in the Rollout mode and the Deployment mode")
    for h in [d for d in docs if d["kind"] == "HorizontalPodAutoscaler"]:
        ref = h["spec"]["scaleTargetRef"]
        if (ref.get("apiVersion"), ref.get("kind"), ref.get("name")) != ("argoproj.io/v1alpha1", "Rollout", ro["metadata"]["name"]):
            fail("the autoscaler does not target the Rollout {}".format(ro["metadata"]["name"]))
        if "replicas" in spec:
            fail("the Rollout sets replicas next to an autoscaler; they would fight over the count")
    pod_labels = (ro_t.get("metadata") or {}).get("labels") or {}
    for d in docs:
        sel = None
        if d["kind"] == "Service":
            sel = d["spec"].get("selector")
        elif d["kind"] == "PodDisruptionBudget":
            sel = (d["spec"].get("selector") or {}).get("matchLabels")
        if sel is not None and (not sel or any(pod_labels.get(k) != v for k, v in sel.items()) or "rollouts-pod-template-hash" in sel):
            fail("{} must select the labels that the stable and the canary pods share, and not the revision label".format(name_of(d)))

    if not isinstance(spec.get("progressDeadlineSeconds"), int) or spec["progressDeadlineSeconds"] < 1:
        fail("the Rollout has no progress deadline (progressDeadlineSeconds)")
    if spec.get("progressDeadlineAbort") is not True:
        fail("the Rollout does not abort when it passes its progress deadline (progressDeadlineAbort: true)")
    canary = (spec.get("strategy") or {}).get("canary")
    if not canary:
        return problems + ["{}: the Rollout has no canary strategy".format(label)]
    steps = canary.get("steps") or []
    weights = [s["setWeight"] for s in steps if "setWeight" in s]
    if not steps or not weights:
        fail("the canary has no steps with a setWeight: it would be promoted at once")
    if weights != sorted(weights) or any(not 0 < w < 100 for w in weights):
        fail("the canary weights {} must rise and stay between 0 and 100".format(weights))
    if "trafficRouting" in canary:
        fail("the canary sets trafficRouting; this platform has no traffic router, so the weights are replica ratios")
    if str(canary.get("maxUnavailable")) != "0" or not canary.get("maxSurge"):
        fail("the canary must have maxUnavailable 0 and a maxSurge")
    for b in [d for d in docs if d["kind"] == "PodDisruptionBudget"]:
        if isinstance(canary.get("maxUnavailable"), int) and canary["maxUnavailable"] > b["spec"].get("maxUnavailable", 0):
            fail("the canary maxUnavailable is above the budget maxUnavailable")
    if "abortScaleDownDelaySeconds" in canary:
        fail("abortScaleDownDelaySeconds is set; the project documents it only for a canary with a traffic router")

    templates = [d for d in docs if d["kind"] == "AnalysisTemplate"]
    analysis = canary.get("analysis")
    if mode == "no-analysis":
        if templates or analysis:
            fail("the render is asked to have no analysis, but has an AnalysisTemplate or an analysis in the Rollout")
        return problems
    if mode != "analysis":
        return problems + ["{}: unknown mode {}".format(label, mode)]
    if len(templates) != 1:
        return problems + ["{}: expected one AnalysisTemplate, found {}".format(label, len(templates))]
    tpl = templates[0]
    if not analysis:
        return problems + ["{}: the Rollout has no background analysis (strategy.canary.analysis)".format(label)]
    if [t.get("templateName") for t in analysis.get("templates") or []] != [tpl["metadata"]["name"]]:
        fail("the Rollout analysis does not use the AnalysisTemplate {}".format(tpl["metadata"]["name"]))
    if not isinstance(analysis.get("startingStep"), int):
        fail("the background analysis has no startingStep, so it would start before the canary exists")
    args = {a["name"]: a for a in analysis.get("args") or []}
    if (args.get("canary-hash") or {}).get("valueFrom") != {"podTemplateHashValue": "Latest"}:
        fail("the Rollout does not pass the canary pod template hash (canary-hash, podTemplateHashValue: Latest) to the analysis")
    if "canary-hash" not in [a["name"] for a in tpl["spec"].get("args") or []]:
        fail("the AnalysisTemplate does not declare the argument canary-hash")
    metrics = tpl["spec"].get("metrics") or []
    if len(metrics) != 2:
        fail("the AnalysisTemplate must have two metrics (success ratio and fast ratio), found {}".format(len(metrics)))
    objectives = {"success-ratio": slo_objective(monitors_values, "gateway-availability"), "fast-ratio": slo_objective(monitors_values, "gateway-latency")}
    seconds_to_decide = 0
    for m in metrics:
        where = "metric {}".format(m.get("name"))
        success, failure = m.get("successCondition"), m.get("failureCondition")
        if not success:
            fail("{} has no successCondition".format(where))
        if not failure:
            fail("{} has no failureCondition: a bad canary would never fail, only wait".format(where))
        for field in ("failureLimit", "inconclusiveLimit", "consecutiveErrorLimit"):
            if not isinstance(m.get(field), int) or m[field] < 0:
                fail("{} has no {}".format(where, field))
        interval, delay = duration_seconds(m.get("interval")), duration_seconds(m.get("initialDelay"))
        if interval is None or delay is None:
            fail("{} needs an interval and an initialDelay as durations such as 1m".format(where))
        elif isinstance(m.get("failureLimit"), int) and isinstance(m.get("inconclusiveLimit"), int):
            seconds_to_decide = max(seconds_to_decide, delay + (max(m["failureLimit"], m["inconclusiveLimit"]) + 1) * interval)
        threshold = re.fullmatch(r"result\[0\] >= ([0-9.]+)", success or "")
        below = re.fullmatch(r"result\[0\] < ([0-9.]+)", failure or "")
        if success and failure and not (threshold and below and threshold.group(1) == below.group(1)):
            fail("{} must have the conditions result[0] >= T and result[0] < T with the same T, so that only no data is inconclusive".format(where))
        objective = objectives.get(m.get("name"))
        if threshold and objective is not None:
            value = float(threshold.group(1))
            if value > objective or value < objective - ROLLOUT_MAX_MARGIN:
                fail("{} has the threshold {}, which is not between the SLO objective {} minus {:g} and the objective".format(
                    where, value, objective, ROLLOUT_MAX_MARGIN))
        prom = (m.get("provider") or {}).get("prometheus") or {}
        if not re.fullmatch(r"http://[a-z0-9-]+\.[a-z0-9-]+\.svc\.cluster\.local:9090", prom.get("address", "")):
            fail("{} does not query the in-cluster Prometheus Service on port 9090".format(where))
        query = prom.get("query", "")
        if "pod=~\"{}-{{{{args.canary-hash}}}}-".format(ro["metadata"]["name"]) not in query:
            fail("{} does not select the canary pods only (pod=~\"<name>-{{{{args.canary-hash}}}}-...\")".format(where))
        if "vector(NaN)" not in query:
            fail("{} has no no-data value (or vector(NaN)): with no traffic the result would be empty and not inconclusive".format(where))
        if not re.search(r">= \d+\)\) or vector\(NaN\)$", query.strip()):
            fail("{} has no minimum request count in the query".format(where))
        if "/healthz" not in query:
            fail("{} counts the operational routes, which the SLO rules leave out".format(where))
    pause_seconds = sum(duration_seconds((s["pause"] or {}).get("duration")) or 0 for s in steps if "pause" in s)
    if seconds_to_decide and pause_seconds <= seconds_to_decide:
        fail("the pauses of the steps total {}s but the analysis needs up to {}s to fail or turn inconclusive: an idle canary would be "
             "promoted before it is decided".format(pause_seconds, seconds_to_decide))
    return problems


POLICY_NAMES = {
    "require-image-digest",
    "restrict-image-registries",
    "require-resources",
    "require-probes",
    "require-app-name-label",
    "verify-image-signatures",
}
SYSTEM_NAMESPACES = {"kube-system", "kube-node-lease", "argocd", "kyverno", "data", "observability"}


def script_value(text, name):
    m = re.search(r"^{}=\"([^\"]*)\"".format(name), text, re.M)
    return m.group(1) if m else None


def check_policies(docs, label, mode, images_file, verify_script):
    """The admission policies of platform/security/policies, rendered with the default values (mode "audit": nothing is Deny) or with
    values-enforce.yaml (mode "enforce": every policy but the signature one is Deny).

    Every policy is a ValidatingPolicy or ImageValidatingPolicy of policies.kyverno.io/v1 (not the deprecated ClusterPolicy); is
    scoped to the shop namespace only, with no system or platform namespace; fails open; is skipped for the exempt label; matches pods
    and not their subresources (so the ephemeral debug container of the runbook is not stopped) and has autogen for Deployments,
    Jobs and CronJobs, except the probe policy, which matches the controllers it checks; and the registry is the one of IMAGES_FILE.
    The signature policy asks for what scripts/verify-image.sh asks for: keyless, the same issuer and identity, the transparency log,
    the SBOM and the build provenance, for the registry above, and nothing looser.
    """
    problems = []
    images = yaml.safe_load(open(images_file, encoding="utf-8"))
    registry = images["image"]["registry"]
    verify = open(verify_script, encoding="utf-8").read()
    repository = re.search(r"SIGNER_REPOSITORY:-([^}]*)}", verify)
    issuer = script_value(verify, "ISSUER")
    identity_template = script_value(verify, "IDENTITY")
    if not (repository and issuer and identity_template):
        return ["{}: cannot read the issuer and identity from {}".format(label, verify_script)]
    identity = identity_template.replace("${REPOSITORY}", repository.group(1))
    script_registry = re.search(r"IMAGE_REGISTRY:-([^}]*)}", verify).group(1)
    if script_registry != registry:
        problems.append("{}: {} verifies {} and {} says {}".format(label, verify_script, script_registry, images_file, registry))

    policies = {(d.get("metadata") or {}).get("name"): d for d in docs if d.get("apiVersion", "").startswith("policies.kyverno.io/")}
    for d in docs:
        if d["kind"] not in ("ValidatingPolicy", "ImageValidatingPolicy") or d["apiVersion"] != "policies.kyverno.io/v1":
            problems.append("{}: {} ({}) is not a ValidatingPolicy or ImageValidatingPolicy of policies.kyverno.io/v1".format(label, name_of(d), d.get("apiVersion")))
    for name in sorted(POLICY_NAMES - set(policies)):
        problems.append("{}: the policy {} is not rendered".format(label, name))
    for name, d in sorted(policies.items()):
        spec = d.get("spec") or {}
        where = "{}: {}".format(label, name)
        actions = spec.get("validationActions") or []
        expected = ["Deny"] if mode == "enforce" and name != "verify-image-signatures" else ["Audit"]
        if actions != expected:
            problems.append("{} has the action {} (expected {} in {} mode)".format(where, actions, expected, mode))
        if spec.get("failurePolicy") != "Ignore":
            problems.append("{} must fail open (failurePolicy Ignore)".format(where))
        constraints = spec.get("matchConstraints") or {}
        expressions = (constraints.get("namespaceSelector") or {}).get("matchExpressions") or []
        namespaces = set()
        for expr in expressions:
            if expr.get("key") == "kubernetes.io/metadata.name" and expr.get("operator") == "In":
                namespaces.update(expr.get("values") or [])
        if namespaces != {"shop"}:
            problems.append("{} must apply to the namespace shop only (it selects {})".format(where, sorted(namespaces) or "every namespace"))
        if namespaces & SYSTEM_NAMESPACES:
            problems.append("{} selects the system or platform namespaces {}".format(where, sorted(namespaces & SYSTEM_NAMESPACES)))
        if "objectSelector" in constraints:
            problems.append("{} has an objectSelector, which turns off the rules for pod controllers (autogen); use a matchCondition".format(where))
        if not any("platform.example/policy-exempt" in (c.get("expression") or "") for c in spec.get("matchConditions") or []):
            problems.append("{} does not skip the workloads that carry platform.example/policy-exempt".format(where))
        resources = [r for rule in constraints.get("resourceRules") or [] for r in rule.get("resources") or []]
        if name == "require-probes":
            if sorted(resources) != ["daemonsets", "deployments", "rollouts", "statefulsets"]:
                problems.append("{} must match deployments, statefulsets, daemonsets and rollouts only (Jobs are exempt), not {}".format(where, resources))
        else:
            if resources != ["pods"]:
                problems.append("{} must match pods and no subresource, so the ephemeral debug container is not stopped (it matches {})".format(where, resources))
            controllers = (((spec.get("autogen") or {}).get("podControllers") or {}).get("controllers")) or []
            missing = {"deployments", "jobs", "cronjobs"} - set(controllers)
            if missing:
                problems.append("{} has no autogen for {}".format(where, ", ".join(sorted(missing))))
        text = json.dumps(spec)
        if "ephemeralContainers" in text:
            problems.append("{} looks at ephemeral containers, which the debug container of the runbook needs to be free of".format(where))
        expression_text = " ".join((v.get("expression") or "") for v in spec.get("validations") or [])
        if name == "restrict-image-registries" and registry + "/" not in expression_text:
            problems.append("{} does not use the registry {} of {}".format(where, registry, images_file))

    ivp = policies.get("verify-image-signatures")
    if ivp is not None:
        spec = ivp["spec"]
        where = "{}: verify-image-signatures".format(label)
        attestors = spec.get("attestors") or []
        if len(attestors) != 1 or set((attestors[0].get("cosign") or {})) - {"keyless", "ctlog"} or "keyless" not in (attestors[0].get("cosign") or {}):
            problems.append("{} must have one cosign attestor with keyless verification and the transparency log, nothing else".format(where))
        else:
            cosign = attestors[0]["cosign"]
            identities = (cosign["keyless"] or {}).get("identities") or []
            if len(identities) != 1 or identities[0].get("issuer") != issuer or identities[0].get("subject") != identity:
                problems.append("{} must accept one identity: issuer {} and subject {} (as {})".format(where, issuer, identity, verify_script))
            ctlog = cosign.get("ctlog") or {}
            if not ctlog.get("url") or ctlog.get("insecureIgnoreTlog") or ctlog.get("insecureIgnoreSCT"):
                problems.append("{} must require the transparency log entry (a ctlog url, and no insecureIgnoreTlog or insecureIgnoreSCT)".format(where))
        types = {a.get("name"): ((a.get("intoto") or {}).get("type")) for a in spec.get("attestations") or []}
        for name_, wanted in (("sbom", "https://spdx.dev/Document"), ("provenance", "https://slsa.dev/provenance/v1")):
            if types.get(name_) != wanted:
                problems.append("{} must require the {} attestation of type {} (as {})".format(where, name_, wanted, verify_script))
        validations = " ".join((v.get("expression") or "") for v in spec.get("validations") or [])
        for needle in ("verifyImageSignatures(", "verifyAttestationSignatures(image, attestations.sbom", "verifyAttestationSignatures(image, attestations.provenance"):
            if needle not in validations:
                problems.append("{} has no validation that calls {}".format(where, needle))
        if validations.count(".all(e, e > 0)") < 3:
            problems.append("{} must require a verified result (e > 0) for every image in each of its three validations".format(where))
        if "verifyDigest" in json.dumps(spec) and not (spec.get("validationConfigurations") or {}).get("verifyDigest"):
            problems.append("{} turns the digest check off".format(where))
        if (spec.get("matchImageReferences") or [{}])[0].get("glob") != registry + "/*":
            problems.append("{} must match the images of {}/*".format(where, registry))
    return problems


def main(argv):
    per_chart = {
        "hooks": check_hooks,
        "secret-jobs": check_secret_jobs,
        "postgres-gate": check_postgres_gate,
        "restricted": check_restricted,
        "ephemeral": check_ephemeral,
        "grafana-admin": check_grafana_admin,
        "digest-pinned": check_digest_pinned,
        "loki": check_loki,
        "tempo": check_tempo,
        "alertmanager": check_alertmanager,
        "grafana-datasources": check_grafana_datasources,
        "alloy": check_alloy,
        "network-policies": check_network_policies,
    }
    if len(argv) == 3 and argv[1] in per_chart:
        problems = per_chart[argv[1]](load_stdin(), argv[2])
    elif len(argv) == 4 and argv[1] == "network-policies" and argv[3] in ("aws", "gcp"):
        problems = check_network_policies(load_stdin(), argv[2], argv[3])
    elif len(argv) >= 6 and argv[1] == "dashboards":
        problems = check_dashboards(load_stdin(), argv[2], argv[3], argv[4], argv[5:])
    elif len(argv) >= 4 and argv[1] == "slo-rules":
        problems = check_slo_rules(load_stdin(), argv[2], argv[3:])
    elif len(argv) >= 4 and argv[1] == "policy-labels":
        problems = check_policy_labels(load_stdin(), argv[2], set(argv[3:]))
    elif len(argv) == 6 and argv[1] == "policies":
        problems = check_policies(load_stdin(), argv[2], argv[3], argv[4], argv[5])
    elif len(argv) >= 4 and argv[1] == "priority":
        problems = check_priority(load_stdin(), argv[2], argv[3], set(argv[4:]))
    elif len(argv) == 3 and argv[1] == "priority-classes":
        problems = check_priority_classes(load_stdin(), argv[2])
    elif len(argv) == 4 and argv[1] == "delivery-rules":
        problems = check_delivery_rules(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "platform-rules":
        problems = check_platform_rules(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "scaling-rules":
        problems = check_scaling_rules(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "postgres-ha":
        problems = check_postgres_ha(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "scaling":
        problems = check_scaling(load_stdin(), argv[2], argv[3])
    elif len(argv) == 6 and argv[1] == "secrets-external":
        problems = check_secrets_external(load_stdin(), argv[2], argv[3], argv[4], argv[5])
    elif len(argv) == 4 and argv[1] == "secrets-generated":
        problems = check_secrets_generated(load_stdin(), argv[2], argv[3])
    elif len(argv) == 6 and argv[1] == "rollout":
        problems = check_rollout(load_stdin(), argv[2], argv[3], argv[4], argv[5])
    elif len(argv) == 4 and argv[1] == "argo-rollouts":
        problems = check_argo_rollouts(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "external-secrets":
        problems = check_external_secrets(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "eso-store":
        problems = check_eso_store(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "kyverno":
        problems = check_kyverno(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "crds":
        problems = check_crds(load_stdin(), argv[2], argv[3])
    elif len(argv) == 5 and argv[1] == "project-fit":
        problems = check_project_fit(load_stdin(), argv[2], argv[3], argv[4])
    elif len(argv) == 4 and argv[1] == "alertmanager-remediation":
        problems = check_alertmanager_remediation(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "remediation-rbac":
        problems = check_remediation_rbac(load_stdin(), argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "waves":
        problems = check_waves(argv[2], argv[3])
    elif len(argv) == 3 and argv[1] == "server-side-diff":
        problems = check_server_side_diff(argv[2])
    elif len(argv) == 3 and argv[1] == "loki-queries":
        for dashboard, title, expr, kind in loki_queries(argv[2]):
            print("\t".join((dashboard, title, kind, expr)))
        return 0
    else:
        print(__doc__, file=sys.stderr)
        return 2
    for p in problems:
        print("    FAIL " + p)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
