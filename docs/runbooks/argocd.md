# Argo CD

Installs the Argo CD hub on the EKS cluster, registers the cluster, and lets Argo CD deploy the baseline add-ons from Git. Covers verification, recovering a stuck operation, registering GKE later, upgrades and teardown.

In the GCP stage the same script installs Argo CD on the GKE cluster as its own hub, with `--cloud gcp` ([ADR-0031](../adr/0031-argocd-hub-on-gke.md)). The prerequisites, commands and differences are in the [GCP GKE runbook](gcp-gke.md#bootstrap-argo-cd); the commands on this page that call `aws` are for EKS.

## Prerequisites

- The EKS cluster and network applied ([AWS network](aws-network.md) and [EKS](aws-eks.md) runbooks), with the `aws-eks` and `aws-network` outputs available.
- `kubectl`, `helm`, `aws`, `jq` and `terraform` installed, and a kubeconfig context for the cluster (`terraform output -raw kubeconfig_command`).
- Your IP in `public_access_cidrs` so `kubectl` can reach the control plane.
- The GitOps definitions **merged to `main` on GitHub** (`https://github.com/Franklindot04/Multi-Cloud-SRE-Platform`). Argo CD reads Git, not your working tree, and the repository is public so no credentials are needed.
- Terraform applied with the add-on IAM roles you need. The load balancer controller role is created by default; the DNS roles are off until a domain exists.

## Apply order

1. **Terraform** (cluster, network, add-on roles):

   ```bash
   cd infra/terraform/environments/aws
   terraform init -backend-config=backend.dev.hcl
   terraform plan -var environment=dev -out=tfplan   # plus your usual -var values
   terraform apply tfplan
   terraform output cluster_name region account_id vpc_id aws_load_balancer_controller_role_arn
   ```

2. **Check the definitions** (optional but recommended):

   ```bash
   make argocd-check
   make addons-check
   ```

3. **Bootstrap Argo CD** from the repository root. First do a dry run, which changes nothing and does not call any cluster or cloud API:

   ```bash
   ./scripts/bootstrap-argocd.sh --context <EKS_CONTEXT> --dry-run
   ./scripts/bootstrap-argocd.sh --context <EKS_CONTEXT>
   ```

   The script reads the Terraform outputs, confirms that the context points at the EKS cluster and that your AWS credentials belong to the same account, asks for confirmation, installs the pinned Argo CD chart, waits for it, writes the cluster Secret (labels and annotations only, including the VPC address range and the Service address range that the network policies need; Terraform must have been applied first, so that the outputs `vpc_cidr_block` and `service_cidr_block` exist, and the script is run again on an existing cluster to add them), and applies the AppProjects and the root Application. It prints the access instructions at the end and never prints the password.

   `--cloud aws|gcp` says which cloud the cluster runs in. The default is `aws`, so the commands above need no flag. With `gcp` the script reads the GCP stack, checks the target with `gcloud`, needs no AWS CLI, and labels the cluster `platform.example/cloud: gcp`; it refuses `--enable-external-secrets`, `--enable-external-dns`, `--enable-dns01` and `--hosted-zone-id`, and warns about the namespaces that have no default-deny network policy there yet.

   Optional flags: `--enable-policy` (Kyverno and the admission policies, in Audit; see the [Kyverno runbook](kyverno.md)), `--enable-external-secrets` (the External Secrets Operator and the store, with the passwords in Parameter Store; needs `scripts/seed-secrets.sh` and the Terraform outputs `external_secrets_role_arn` and `secrets_parameter_prefix`; see the [secrets runbook](secrets.md)), `--enable-progressive-delivery` (the Argo Rollouts controller and, with `--enable-apps --apps-profile data`, the canary of the gateway; see the [progressive delivery runbook](progressive-delivery.md)), `--enable-data` (the data layer, see the [data layer runbook](data-layer.md)), `--enable-observability` (Prometheus, Grafana and an OpenTelemetry Collector in the `observability` namespace, no volumes and no ingress; see [`platform/observability`](../../platform/observability/README.md)), `--enable-remediation` (the read-only remediation service and its Alertmanager route; needs `--enable-observability` and warns until a release pins its image digest; see the [remediation runbook](remediation.md)), `--enable-apps` with `--apps-profile memory|data` (the sample services; needs published images, see the [service deployment runbook](service-deployment.md)), `--enable-external-dns --dns-domain example.com` and `--enable-dns01 --acme-email you@example.com` once a domain exists and the DNS roles are applied (see [global DNS](global-dns.md)).

4. **Open the UI** (no ingress; port-forward only):

   ```bash
   kubectl --context <EKS_CONTEXT> -n argocd port-forward svc/argocd-server 8080:80
   ```

   Browse to `http://localhost:8080` and sign in as `admin`.

5. **Rotate the admin password** and delete the initial secret:

   ```bash
   kubectl --context <EKS_CONTEXT> -n argocd get secret argocd-initial-admin-secret \
     -o jsonpath='{.data.password}' | base64 -d; echo
   argocd login localhost:8080 --username admin --plaintext
   argocd account update-password
   kubectl --context <EKS_CONTEXT> -n argocd delete secret argocd-initial-admin-secret
   ```

## Verify

```bash
kubectl --context <EKS_CONTEXT> -n argocd get applications
```

Within a few minutes every Application should be `Synced` and `Healthy`: `argocd`, `priority-classes-*`, `cert-manager-aws-*`, `cert-manager-issuers-aws-*`, `metrics-server-*` and `aws-load-balancer-controller-*` (external-dns only if enabled; `data-*` only with `--enable-data`; `data-rabbitmq-credentials-*` and `apps-gateway-*`, `apps-orders-*`, `apps-payments-*`, `apps-notifier-*` only with `--enable-apps`; `observability-remediation-*` only with `--enable-remediation`). If an Application is stuck, run `kubectl -n argocd describe application <name>` and see the troubleshooting section.

Then check the add-ons:

```bash
kubectl top nodes                       # metrics-server answering
kubectl get clusterissuer               # selfsigned and internal-ca Ready
```

**Test Certificate** from the self-signed issuer:

```bash
kubectl apply -f - <<'YAML'
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: argocd-test
  namespace: default
spec:
  secretName: argocd-test-tls
  dnsNames: [argocd-test.local]
  issuerRef: {name: selfsigned, kind: ClusterIssuer}
YAML
kubectl wait --for=condition=Ready certificate/argocd-test --timeout=60s
kubectl delete certificate argocd-test && kubectl delete secret argocd-test-tls
```

**Test Ingress** (creates an ALB, which bills hourly, so delete it when done):

```bash
kubectl create deployment web --image=public.ecr.aws/nginx/nginx:stable --port=80
kubectl expose deployment web --port=80 --target-port=80
kubectl apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: web
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
spec:
  ingressClassName: alb
  defaultBackend:
    service: {name: web, port: {number: 80}}
YAML
kubectl get ingress web -w     # wait for an ALB host name in ADDRESS, then Ctrl-C
curl -sI "http://$(kubectl get ingress web -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')" | head -1

kubectl delete ingress web
kubectl delete service web
kubectl delete deployment web
# Wait until the ALB and its target group are gone
aws elbv2 describe-load-balancers --region <REGION> --query 'LoadBalancers[].LoadBalancerName'
aws elbv2 describe-target-groups --region <REGION> --query 'TargetGroups[].TargetGroupName'
```

## Recover a stuck operation

When the application controller or the repo server is killed in the middle of a sync, the operation can stay in `Retrying` and no new sync starts. It happened in the first GKE session, where both ran out of memory ([notes](gcp-gke.md#first-session-notes)). A retry also keeps the commit and the sync options the operation started with, so a fix merged since then does not reach it.

1. **See it.** The first command lists the restarts and the reason of the last one, the second every Application with an operation in progress:

   ```bash
   kubectl --context <CTX> -n argocd get pods -l 'app.kubernetes.io/name in (argocd-application-controller, argocd-repo-server)' \
     -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.containerStatuses[0].restartCount}{" "}{.status.containerStatuses[0].lastState.terminated.reason}{"\n"}{end}'
   kubectl --context <CTX> -n argocd get applications -o json \
     | jq -r '.items[] | select(.operation != null) | [.metadata.name, .status.operationState.phase, .status.operationState.startedAt, .status.operationState.message] | @tsv'
   ```

   An operation is stuck when its message does not change and the time of its next attempt has passed. `OOMKilled` as the reason means the memory limit has to go up first (`platform/argocd/install/values.yaml`), or it happens again.

2. **Remove it,** once both pods are ready. **Terminate** in the UI, or `argocd app terminate-op <APPLICATION>`, is the normal way. If that does not end it, take it off the Application:

   ```bash
   APP=<APPLICATION>     # for example policy-kyverno-in-cluster
   kubectl --context <CTX> -n argocd patch application "$APP" --type merge \
     -p '{"operation":null,"status":{"operationState":null}}'
   kubectl --context <CTX> -n argocd get application "$APP" -o jsonpath='{.operation}{"\n"}{.status.operationState.phase}{"\n"}'
   ```

   Both fields have to go. The controller resumes from `status.operationState` while its phase is `Running`, with the old options, even when a new operation was written. This removes the record of the operation and no resource. Expected: two empty lines, or a new operation, because an Application with automated sync that is `OutOfSync` starts one by itself with its own options. In that case skip the next step.

3. **Start a sync by hand,** only when no operation is left. The controller takes the sync options from the operation and not from the Application: with an empty or missing `syncOptions` it applies without any. Kyverno's CRDs were then applied client-side and failed on the annotation limit of 262144 bytes. So copy the options from the Application:

   ```bash
   OPERATION="$(kubectl --context <CTX> -n argocd get application "$APP" -o json | jq -c '{operation: {
     initiatedBy: {username: "kubectl"},
     sync: {prune: (.spec.syncPolicy.automated.prune // false), syncOptions: (.spec.syncPolicy.syncOptions // [])},
     retry: (.spec.syncPolicy.retry // {})}}')"
   echo "$OPERATION"
   kubectl --context <CTX> -n argocd patch application "$APP" --type merge -p "$OPERATION"
   ```

   Read the printed operation before the patch: for Kyverno the list has to hold `ServerSideApply=true`. **Sync** in the UI with the options left as they are, and `argocd app sync`, take them from the Application too.

4. **Check it:**

   ```bash
   kubectl --context <CTX> -n argocd get application "$APP" \
     -o jsonpath='{.status.operationState.phase}{" "}{.status.operationState.operation.sync.syncOptions}{"\n"}{.status.sync.status}{" "}{.status.health.status}{"\n"}'
   ```

   Expected: `Succeeded` and the options of the Application, then `Synced Healthy`.

## Register GKE later

This is for one hub that manages both clouds, which the cross-cloud stage may return to. **Do not register a GKE cluster that runs its own Argo CD** (`--cloud gcp`): two controllers would sync and prune the same objects. Remove Argo CD from it first ([ADR-0031](../adr/0031-argocd-hub-on-gke.md)).

No file in the repository changes. Create a cluster Secret for the GKE cluster with the labels `platform.example/managed=true` and `platform.example/cloud=gcp`, and these annotations (prefix `platform.example/`) taken from the GCP stack outputs and your configuration: `cluster-name`, `project-id`, `cert-manager-sa-email`, the address ranges `vpc-cidr` (output `vpc_cidr`), `service-cidr` (`services_cidr`) and `control-plane-cidr` (`master_ipv4_cidr`), and for the optional add-ons `external-dns-sa-email`, `dns-domain` and `acme-email`. Set the label `platform.example/external-dns=true` to deploy external-dns there.

With the Argo CD CLI (logged in through the port-forward), adding a cluster creates the Secret with credentials and metadata together:

```bash
argocd cluster add <GKE_CONTEXT> --name gke-dev \
  --label platform.example/managed=true --label platform.example/cloud=gcp \
  --annotation platform.example/cluster-name=<NAME> --annotation platform.example/project-id=<PROJECT_ID> \
  --annotation platform.example/cert-manager-sa-email=<EMAIL> \
  --annotation platform.example/vpc-cidr=<VPC_CIDR> --annotation platform.example/service-cidr=<SERVICES_CIDR> \
  --annotation platform.example/control-plane-cidr=<MASTER_IPV4_CIDR>
```

`argocd cluster add` creates a service account and a long-lived token in the target cluster and stores it in the hub. Treat that credential as sensitive; replacing it with short-lived exec-based authentication is a later hardening step. The GKE control plane endpoint must also be reachable from the hub: add the hub's egress address (the EKS NAT gateway IP) to `master_authorized_cidrs` for the GKE cluster. The ApplicationSets then create the GKE applications automatically (cert-manager, issuers, and external-dns if labelled). The load balancer controller and metrics-server are EKS-only and are not created there.

## Upgrade and roll back

Argo CD manages itself, so upgrades go through Git:

1. Read the argo-helm changelog and the Argo CD upgrade notes for the target version, especially for major versions and CRD changes.
2. In a pull request, bump the version in `platform/argocd/install/Chart.yaml`, regenerate `Chart.lock` (`cd platform/argocd/install && helm dependency update`), update the version table in `platform/argocd/README.md`, and run `make argocd-check`.
3. Merge. The `argocd` Application syncs the new version. Watch with `kubectl -n argocd get pods -w`.

To roll back, revert the pull request and let the Application sync, or in the UI use **History and Rollback** on the `argocd` Application. A rollback of the chart does not roll back CRD changes already applied; check the upgrade notes before moving across a CRD change. If Argo CD is unreachable, the manual fallback is `helm upgrade --install argocd platform/argocd/install -n argocd -f platform/argocd/install/values.yaml` with the previous revision checked out.

Add-on upgrades follow the same pattern through `platform/addons` (see the add-ons README).

## Teardown

Delete everything that makes AWS create load balancers **while the load balancer controller is still running**, and wait until the ALBs and target groups are gone, **before** removing the controller and before Terraform destroys the cluster. Otherwise ALBs, target groups and network interfaces are left behind, keep billing and block deletion of the subnets and the VPC.

1. **Delete workloads that create load balancers or volumes, labels first.** Deleting an Application of an ApplicationSet by hand only makes the ApplicationSet create it again while the cluster Secret still has the labels that select the cluster. Delete the label keys (this switches off the services and the data layer on the cluster; setting them to `false` also works, see the [data layer teardown](data-layer.md#teardown)), then delete what is left:

   ```bash
   kubectl -n argocd label secret cluster-in-cluster platform.example/apps- platform.example/data- platform.example/observability- platform.example/policy-
   kubectl -n argocd get applications | grep -E 'apps-|data-|observability-|policy-'     # wait until they are gone
   kubectl -n shop get deployments,statefulsets,jobs,ingresses,pods   # wait until the namespace is empty
   kubectl delete ingress --all -A
   kubectl delete svc -A --field-selector spec.type=LoadBalancer
   ```

   Then tear the data layer down as its runbook says: delete the `Cluster`, the `RabbitmqCluster` and its StatefulSet (a RabbitMQ pod survives the `RabbitmqCluster`), the claims including `platform-valkey`, and confirm the cloud volumes are gone. `scripts/teardown-prep.sh --context <CTX> --region <REGION>` (on GKE `--cloud gcp --context <CTX>`, see the [GCP GKE teardown](gcp-gke.md#teardown)) runs that whole order, including the label and workload commands above, with waits (you do not need to run those yourself) ([data layer teardown](data-layer.md#teardown)). Do not skip it: volumes outlive the cluster.

   The RabbitMQ operator is usually already gone when its cluster is deleted, because the Applications are removed first. The `RabbitmqCluster` then cannot finish deleting, and `teardown-prep.sh` handles that by removing only the operator's own finalizer from it, and saying so.

2. **Wait until the ALBs and target groups are gone:**

   ```bash
   aws elbv2 describe-load-balancers --region <REGION> --query 'LoadBalancers[].LoadBalancerName'
   aws elbv2 describe-target-groups --region <REGION> --query 'TargetGroups[].TargetGroupName'
   ```

   Both must come back empty, or list nothing that belongs to the cluster, before you continue. Also check for security groups the controller created (`aws ec2 describe-security-groups --filters Name=tag:elbv2.k8s.aws/cluster,Values=<CLUSTER_NAME>`); they block deletion of the VPC.
3. **Remove the rest of the cluster setup and Argo CD with the script**, after `scripts/teardown-prep.sh` has finished and before `terraform destroy`:

   ```bash
   scripts/teardown-argocd.sh --context <CTX> --dry-run     # print every step, change nothing
   scripts/teardown-argocd.sh --context <CTX>
   ```

   It refuses to start while `kubectl get pv` lists a volume, a claim is left in the `data` namespace, a Kyverno policy or a Kyverno webhook configuration (a name that starts with `kyverno`) is left, or an External Secrets object (`ExternalSecret`, `ClusterExternalSecret`, `SecretStore`, `ClusterSecretStore`) or one of the two webhook configurations `secretstore-validate` and `externalsecret-validate` is left; `teardown-prep.sh` removes those. Then it deletes the `data`, `shop` and `observability` namespaces and the `platform-data` storage class, deletes `platform-root` and the ApplicationSets, waits for the Applications to go, runs `helm uninstall argocd`, and deletes the `argocd` namespace. Every step waits (`--timeout`, 600 seconds by default) and stops at the first one that does not finish; running it again continues from there. Argo CD's CRDs are kept by design; they go with the cluster. Delete them (`kubectl delete crd applications.argoproj.io applicationsets.argoproj.io appprojects.argoproj.io`) only when you are removing Argo CD from a cluster that stays.

   **Why the script exists, and the one finalizer it removes.** When `platform-root` is deleted, Argo CD also deletes its own Application and removes itself. The `argocd` Application and the AppProjects then keep the finalizer `resources-finalizer.argocd.argoproj.io` with no controller left to clear it, and the `argocd` namespace stays in `Terminating` until that one finalizer is removed. The script removes it, and only when the application controller (pods labelled `app.kubernetes.io/name=argocd-application-controller`) is no longer running. It does that for Applications that are being deleted and for AppProjects left in the namespace, with a JSON patch that first tests the finalizer value at its position, so nothing else can change. It never uses `--force`, never touches another finalizer or object, and with the controller still running it only waits.

   **By hand**, if you cannot use the script (the same order):

   ```bash
   kubectl --context <CTX> -n argocd delete application platform-root --wait=false
   kubectl --context <CTX> -n argocd delete applicationset --all --wait=false
   kubectl --context <CTX> -n argocd get applications     # wait until none remain
   helm --kube-context <CTX> uninstall argocd -n argocd
   kubectl --context <CTX> -n argocd get pods -l app.kubernetes.io/name=argocd-application-controller     # must list nothing
   kubectl --context <CTX> -n argocd get applications.argoproj.io,appprojects.argoproj.io -o name
   kubectl --context <CTX> -n argocd get <OBJECT> -o jsonpath='{.metadata.finalizers}'     # for each object listed
   kubectl --context <CTX> -n argocd patch <OBJECT> --type=json \
     -p '[{"op":"test","path":"/metadata/finalizers/0","value":"resources-finalizer.argocd.argoproj.io"},{"op":"remove","path":"/metadata/finalizers/0"}]'
   kubectl --context <CTX> delete namespace argocd --wait=false
   ```

   Use `<OBJECT>` as `application.argoproj.io/<NAME>` or `appproject.argoproj.io/<NAME>`. Use the index where `resources-finalizer.argocd.argoproj.io` appears in the list instead of `0` if another finalizer comes first. Remove the finalizer only while the controller pod list is empty, and never use `--force`.
4. **Destroy with Terraform**, following the [EKS](aws-eks.md) runbook: the cluster and add-on roles first (set `enable_*_iam=false` or run `terraform destroy`), then the network.

### Teardown checklist

- [ ] Ingress and `LoadBalancer` Services deleted; no PVCs left
- [ ] The `platform.example/apps`, `platform.example/data`, `platform.example/observability` and `platform.example/policy` labels removed from the cluster Secret before anything was deleted (`scripts/teardown-prep.sh` does this)
- [ ] If the data layer was enabled: all PersistentVolumeClaims deleted, `kubectl get pv` empty and the cloud volumes confirmed gone ([data layer teardown](data-layer.md#teardown)); volumes are not removed by Terraform
- [ ] No load balancers, target groups or controller-created security groups from the cluster (`aws elbv2 ...`, `aws ec2 describe-security-groups` on the `elbv2.k8s.aws/cluster` tag)
- [ ] `scripts/teardown-argocd.sh` finished: the namespaces `data`, `shop`, `observability` and `argocd` and the `platform-data` storage class are gone, `platform-root` and the ApplicationSets deleted, Applications gone, Argo CD uninstalled
- [ ] Terraform destroy of the stack completed
- [ ] NAT gateways, Elastic IPs, KMS key (pending deletion) and log groups checked, per the EKS runbook

## Troubleshooting

- **Application `OutOfSync` with a CRD error:** the CRD may not exist yet; the issuers chart waits for cert-manager, and retries with backoff clear the rest. Check `kubectl -n argocd describe application <name>`.
- **An Application stays in `Retrying`, or a sync started by hand fails with `metadata.annotations: Too long`:** see [recover a stuck operation](#recover-a-stuck-operation).
- **`OutOfSync` right after a successful sync, on CRDs:** the Application syncs with `ServerSideApply=true` and has no `ServerSideDiff=true` ([why](../../platform/argocd/README.md#server-side-apply-and-diff)).
- **`cert-manager-issuers` stuck in PreSync:** the wait Job could not find cert-manager's CRDs or webhook. Check `kubectl -n cert-manager get jobs,pods` and that the `cert-manager` Application is Healthy.
- **No Applications appear:** the cluster Secret is missing labels. Check `kubectl -n argocd get secret cluster-in-cluster --show-labels` for `platform.example/managed=true` and `platform.example/cloud=aws` (`gcp` on GKE).
- **Load balancer controller crash-loops:** the `cluster-name`, `region`, `vpc-id` or `lbc-role-arn` annotation is empty; re-run the bootstrap script after fixing the Terraform outputs.
- **`ComparisonError` pulling the repository:** the definitions are not on `main`, or the repository URL is wrong. The repository is public, so no credentials are involved.
- **The `argocd` namespace stays `Terminating`:** `kubectl get namespace argocd -o jsonpath='{.status.conditions}'` shows `NamespaceFinalizersRemaining` with a message that names `resources-finalizer.argocd.argoproj.io` on `appprojects`. Cause: Argo CD removed itself, so nothing is left to clear that finalizer on the AppProjects. Fix: run `scripts/teardown-argocd.sh --context <CTX>` again, which removes that one finalizer once the controller is gone, or use the patch in the by-hand block of the [teardown](#teardown). Never use `--force`.
- **Cannot reach the UI:** use the port-forward; there is no ingress by design.
