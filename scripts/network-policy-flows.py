#!/usr/bin/env python3
"""Offline check of Kubernetes NetworkPolicy behaviour: do the rendered policies allow exactly the flows we intend?

It models the standard semantics of NetworkPolicy, reads the pods from the rendered workloads (and from the matrix, for
the pods that operators create), and evaluates every flow of a matrix file against the rendered policies. It proves that
the policies mean what we intend under the standard semantics. It does not prove that the network plugin (the VPC CNI
policy agent, or GKE Dataplane V2) behaves that way; that is for a cluster (docs/runbooks/network-policies.md).

The semantics that are modelled:

  - A pod is isolated for ingress (egress) once any policy in its namespace selects it and lists Ingress (Egress) in its
    policyTypes. A policy without policyTypes lists Ingress, and Egress too when it has an egress section.
  - What an isolated pod may do is the union of the rules of all the policies that select it. A pod that no policy
    isolates may do anything.
  - A flow is allowed only if the egress of the source allows it AND the ingress of the destination allows it. There is no
    special treatment for traffic inside a namespace. The kubelet's probes and port-forward do not use the pod network and are
    not modelled.
  - Peers: podSelector (matchLabels, matchExpressions In, NotIn, Exists, DoesNotExist) alone selects pods of the policy's
    namespace; namespaceSelector alone selects every pod of the namespaces whose labels match (the label
    kubernetes.io/metadata.name is always there); both in one peer select the pods that match the podSelector in those
    namespaces; ipBlock matches an address in the range and not in "except" (and, with the VPC CNI, applies to a pod's address
    too).
  - Ports: no ports (or an empty list) means every port and protocol; a rule port has a protocol (TCP by default) and an
    optional port, with endPort for a range; no port number means every port of that protocol. Named ports are not
    supported and stop the check.
  - An empty or missing from/to list means every peer; a missing ingress/egress section means no rule, which with the
    policy type means nothing is allowed.

Dataplanes. The network plugins match some addresses differently, so the evaluation has a mode (--dataplane): aws-vpc-cni, the
default, and gke-dataplane-v2. The part of the matrix under "dataplanes" says what is different for a mode: the addresses, the
extra pods, the namespaces whose policies support it, and the namespaces that do not exist there. The next paragraph is the behaviour of aws-vpc-cni.

Connections through a Service. The VPC CNI network policy agent matches an egress rule against the address the pod connects to,
before kube-proxy turns a Service address into a pod address, while an ingress rule is matched against the pod address of the
source. A flow of the matrix that goes through a Service ("via: service") is therefore evaluated with the ClusterIP of the
destination, an address in the Service range of the matrix (serviceCidr), as the destination of the source's egress, and with
the pod as the destination of the ingress. A flow that goes straight to a pod address ("via: pod": Prometheus following the
endpoints of a Service, an operator, replication between pods, a headless Service) is matched against the pod on both sides.
"via" is a name or a list of names, and is required on a flow that is expected to be allowed and goes to a pod; a flow
that is expected to be denied and names no "via" must be denied both ways. Destinations that are not pods (the API server
Service, the nodes, the internet) are addresses and need no "via".

GKE Dataplane V2 (docs/adr/0032-network-policies-on-dataplane-v2.md). A Service address is translated before the policy is
evaluated, so both sides of a flow "via: service" are matched against the pods. An ipBlock never matches a pod or a Service address,
whatever its range. It matches other addresses: the control plane, a load balancer, the internet. A node (an endpoint of the
matrix with "kind: node", which stands for every host-network destination) is the unclear case: the GKE documentation says that no
peer identifies it, and a running cluster has been reported to let an ipBlock through to every node as soon as the range holds one
of them, without regard to "except". The evaluation takes the unfavourable reading each time: a flow that must be allowed cannot
rely on an ipBlock to reach a node, and a flow that must be denied fails if an ipBlock holds the node's address. Only a rule
without a peer is sure to reach a node.

Usage:
  network-policy-flows.py [--dataplane aws-vpc-cni|gke-dataplane-v2] [--profile NAME] [--quiet] MATRIX NAMESPACE:FILE...

Each NAMESPACE:FILE is a rendered multi-document YAML file; documents that name no namespace get NAMESPACE. The matrix is
described in scripts/tests/fixtures/network-policies/README.md.
"""

import ipaddress
import sys

import yaml

# A bare "=" in a CRD (an enum value) is the YAML 1.1 "value" tag, which PyYAML cannot construct. Read it as text.
yaml.SafeLoader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))

WORKLOADS = ("Deployment", "Rollout", "StatefulSet", "DaemonSet", "Job")
METADATA_NAME = "kubernetes.io/metadata.name"
AWS_VPC_CNI = "aws-vpc-cni"
GKE_DATAPLANE_V2 = "gke-dataplane-v2"
DATAPLANES = (AWS_VPC_CNI, GKE_DATAPLANE_V2)
KINDS = ("address", "service", "node")


class ModelError(Exception):
    """The input cannot be evaluated (an unsupported field, an unknown name)."""


class Endpoint:
    """Something that traffic starts at or ends at: a pod or an address.

    kind says what an address that is not a pod belongs to: "address" (anything outside the cluster), "service" (a ClusterIP) or
    "node" (a node, or a pod on the host network). Only gke-dataplane-v2 tells them apart.
    """

    def __init__(self, key, namespace, labels, ip, is_pod, source, kind="address"):
        self.key = key
        self.namespace = namespace
        self.labels = labels
        self.ip = ipaddress.ip_address(ip)
        self.is_pod = is_pod
        self.source = source
        self.kind = "pod" if is_pod else kind


# --- selectors and peers ---


def labels_match(selector, labels):
    """True if a label selector (matchLabels and matchExpressions) selects this label set. An empty selector selects all."""
    selector = selector or {}
    for key, value in (selector.get("matchLabels") or {}).items():
        if labels.get(key) != value:
            return False
    for expr in selector.get("matchExpressions") or []:
        key, op, values = expr["key"], expr["operator"], expr.get("values") or []
        if op == "In":
            if labels.get(key) not in values:
                return False
        elif op == "NotIn":
            if key in labels and labels[key] in values:
                return False
        elif op == "Exists":
            if key not in labels:
                return False
        elif op == "DoesNotExist":
            if key in labels:
                return False
        else:
            raise ModelError("unknown label selector operator {}".format(op))
    return True


def ip_in_block(ip, block):
    network = ipaddress.ip_network(block["cidr"], strict=False)
    if ip.version != network.version or ip not in network:
        return False
    for excluded in block.get("except") or []:
        if ip in ipaddress.ip_network(excluded, strict=False):
            return False
    return True


def block_matches_on_dataplane_v2(block, other, node_blocks):
    """ipBlock on GKE Dataplane V2. node_blocks says whether a range that holds a node's address reaches the nodes (see the top)."""
    if other.kind in ("pod", "service"):
        return False
    if other.kind == "node":
        return node_blocks and ip_in_block(other.ip, {"cidr": block["cidr"]})
    return ip_in_block(other.ip, block)


def peer_matches(peer, policy_namespace, other, namespaces, dataplane=AWS_VPC_CNI, node_blocks=False):
    """True if this NetworkPolicyPeer matches the other endpoint of the flow."""
    if not peer:
        raise ModelError("a policy has an empty peer")
    if "ipBlock" in peer:
        if dataplane == GKE_DATAPLANE_V2:
            return block_matches_on_dataplane_v2(peer["ipBlock"], other, node_blocks)
        return ip_in_block(other.ip, peer["ipBlock"])
    if not other.is_pod:
        return False
    if "namespaceSelector" in peer:
        if not labels_match(peer["namespaceSelector"], namespaces.get(other.namespace, {METADATA_NAME: other.namespace})):
            return False
    elif other.namespace != policy_namespace:
        return False
    if "podSelector" in peer and not labels_match(peer["podSelector"], other.labels):
        return False
    return True


def port_matches(rule_ports, port, protocol):
    if not rule_ports:
        return True
    for p in rule_ports:
        if (p.get("protocol") or "TCP") != protocol:
            continue
        number = p.get("port")
        if number is None:
            return True
        if isinstance(number, str):
            raise ModelError("named ports are not supported ({})".format(number))
        end = p.get("endPort", number)
        if number <= port <= end:
            return True
    return False


def policy_types(spec):
    types = spec.get("policyTypes")
    if types:
        return list(types)
    return ["Ingress"] + (["Egress"] if "egress" in spec else [])


# --- the model ---


class Model:
    def __init__(self, dataplane=AWS_VPC_CNI):
        self.dataplane = dataplane
        self.namespaces = {}
        self.endpoints = {}
        self.policies = []
        # The ClusterIP of the Service in front of each pod (one Service per pod, which is all the egress side needs).
        self.cluster_ips = {}

    def policies_for(self, pod, direction):
        return [
            p
            for p in self.policies
            if p["metadata"]["namespace"] == pod.namespace
            and direction in policy_types(p.get("spec") or {})
            and labels_match((p.get("spec") or {}).get("podSelector"), pod.labels)
        ]

    def decide(self, pod, direction, other, port, protocol, node_blocks=False):
        """(isolated, allowing policy names) for the traffic of this pod in this direction."""
        selecting = self.policies_for(pod, direction)
        if not selecting:
            return False, []
        rule_key, peer_key = ("ingress", "from") if direction == "Ingress" else ("egress", "to")
        allowing = []
        for policy in selecting:
            for rule in (policy.get("spec") or {}).get(rule_key) or []:
                rule = rule or {}
                if not port_matches(rule.get("ports"), port, protocol):
                    continue
                peers = rule.get(peer_key)
                if not peers or any(
                    peer_matches(p, pod.namespace, other, self.namespaces, self.dataplane, node_blocks) for p in peers
                ):
                    allowing.append(policy["metadata"]["name"])
                    break
        return True, allowing

    def evaluate(self, source, destination, port, protocol="TCP", via="pod", node_blocks=False):
        """Evaluate one flow. Returns (allowed, details) where details names what each side decided.

        via "service": with aws-vpc-cni the egress of the source is matched against the ClusterIP of the destination and the
        ingress of the destination against the source pod; with gke-dataplane-v2 it is the same as via "pod". via "pod": both sides
        against the pod addresses. node_blocks matters for gke-dataplane-v2 only: true counts an ipBlock that holds a node's address
        as a way to the nodes.
        """
        details = []
        allowed = True
        if source.is_pod:
            target = destination
            if via == "service" and destination.is_pod and self.dataplane == AWS_VPC_CNI:
                target = Endpoint(destination.key, None, {}, self.cluster_ips[destination.key], False, "")
            isolated, by = self.decide(source, "Egress", target, port, protocol, node_blocks)
            ok = (not isolated) or bool(by)
            allowed = allowed and ok
            if not isolated:
                details.append(("egress of {}".format(source.key), "open: no policy isolates it", ok))
            elif by:
                details.append(("egress of {}".format(source.key), "allowed by " + ", ".join(sorted(set(by))), ok))
            else:
                details.append(("egress of {}".format(source.key), "blocked: no rule of the policies that isolate it allows it", ok))
        if destination.is_pod:
            isolated, by = self.decide(destination, "Ingress", source, port, protocol, node_blocks)
            ok = (not isolated) or bool(by)
            allowed = allowed and ok
            if not isolated:
                details.append(("ingress of {}".format(destination.key), "open: no policy isolates it", ok))
            elif by:
                details.append(("ingress of {}".format(destination.key), "allowed by " + ", ".join(sorted(set(by))), ok))
            else:
                details.append(("ingress of {}".format(destination.key), "blocked: no rule of the policies that isolate it allows it", ok))
        return allowed, details


def pod_labels_of(doc):
    labels = dict((((doc.get("spec") or {}).get("template") or {}).get("metadata") or {}).get("labels") or {})
    if doc["kind"] == "Job":
        # The Job controller puts the name of the Job on its pods.
        name = doc["metadata"]["name"]
        labels["batch.kubernetes.io/job-name"] = name
        labels["job-name"] = name
    return labels


def load_manifests(entries):
    """entries: list of (namespace, path). Returns the documents, each with metadata.namespace filled in."""
    docs = []
    for namespace, path in entries:
        with open(path, encoding="utf-8") as handle:
            for doc in yaml.safe_load_all(handle):
                if not isinstance(doc, dict) or not doc.get("kind"):
                    continue
                if doc["kind"] in WORKLOADS + ("NetworkPolicy",):
                    doc.setdefault("metadata", {}).setdefault("namespace", namespace)
                docs.append(doc)
    return docs


def matrix_for(matrix, dataplane):
    """The matrix as it applies to one dataplane: its own rows, and the changes listed for it under "dataplanes"."""
    if dataplane not in DATAPLANES:
        raise ModelError("unknown dataplane {}: use one of {}".format(dataplane, ", ".join(DATAPLANES)))
    result = dict(matrix)
    for row in matrix.get("flows") or []:
        for name in row.get("dataplanes") or []:
            if name not in DATAPLANES:
                raise ModelError("a flow names the unknown dataplane {}".format(name))
    result["flows"] = [r for r in matrix.get("flows") or [] if dataplane in (r.get("dataplanes") or DATAPLANES)]
    changes = (matrix.get("dataplanes") or {}).get(dataplane) or {}
    for key in ("endpoints", "names"):
        result[key] = {**(matrix.get(key) or {}), **(changes.get(key) or {})}
    result["pods"] = list(matrix.get("pods") or []) + list(changes.get("pods") or [])
    if "enforced" in changes:
        # Only these namespaces have policies for the dataplane, so only the flows that touch them say anything.
        result["enforced"] = changes["enforced"]
        result["onlyEnforced"] = True
    result["absent"] = list(changes.get("absent") or [])
    return result


def build_model(docs, matrix, dataplane=AWS_VPC_CNI):
    """Build the model from rendered documents and the matrix. Returns (model, problems)."""
    problems = []
    model = Model(dataplane)
    cidr = ipaddress.ip_network(matrix["vpcCidr"])
    addresses = iter(cidr.hosts())
    reserved = {ipaddress.ip_address(e["ip"]) for e in (matrix.get("endpoints") or {}).values()}

    def next_ip():
        for candidate in addresses:
            if candidate not in reserved and int(candidate) % 256 >= 100:
                return candidate
        raise ModelError("the VPC range of the matrix has no address left for pods")

    for name, extra in (matrix.get("namespaces") or {}).items():
        labels = {METADATA_NAME: name}
        labels.update(extra or {})
        model.namespaces[name] = labels

    rendered = {}
    for doc in docs:
        if doc["kind"] in WORKLOADS:
            key = "{}/{}".format(doc["metadata"]["namespace"], doc["metadata"]["name"])
            rendered[key] = (doc["metadata"]["namespace"], pod_labels_of(doc))
        elif doc["kind"] == "NetworkPolicy":
            model.policies.append(doc)
        elif doc["kind"] == "Namespace":
            model.namespaces.setdefault(doc["metadata"]["name"], {}).update(
                {METADATA_NAME: doc["metadata"]["name"], **((doc.get("metadata") or {}).get("labels") or {})}
            )

    declared = {}
    for entry in matrix.get("pods") or []:
        namespace, _, _ = entry["name"].partition("/")
        declared[entry["name"]] = (namespace, dict(entry.get("labels") or {}), entry.get("source", ""))

    # A declared pod that a chart also renders must carry labels the chart really puts on its pods.
    for key, (namespace, labels, _) in declared.items():
        if key in rendered:
            real = rendered[key][1]
            wrong = {k: v for k, v in labels.items() if real.get(k) != v}
            if wrong:
                problems.append("the matrix declares {} with labels the chart does not set: {}".format(key, wrong))

    pods = {}
    for key, (namespace, labels) in rendered.items():
        pods[key] = (namespace, labels, "rendered workload")
    for key, value in declared.items():
        if key not in rendered:
            pods[key] = value
    for key in sorted(pods):
        namespace, labels, source = pods[key]
        if namespace not in model.namespaces:
            model.namespaces[namespace] = {METADATA_NAME: namespace}
        model.endpoints[key] = Endpoint(key, namespace, labels, next_ip(), True, source)
    for name, entry in (matrix.get("endpoints") or {}).items():
        kind = entry.get("kind", "address")
        if kind not in KINDS:
            raise ModelError("the endpoint {} has the unknown kind {}".format(name, kind))
        model.endpoints[name] = Endpoint(name, None, {}, entry["ip"], False, entry.get("source", ""), kind)
    service_hosts = iter(ipaddress.ip_network(matrix["serviceCidr"]).hosts())
    for key in sorted(k for k, e in model.endpoints.items() if e.is_pod):
        for candidate in service_hosts:
            if candidate not in reserved:
                model.cluster_ips[key] = candidate
                break
        else:
            raise ModelError("the Service range of the matrix has no address left")
    return model, problems


def resolve(model, matrix, name):
    key = (matrix.get("names") or {}).get(name, name)
    if key not in model.endpoints:
        raise ModelError("the flow names {}, which is not a pod or an endpoint".format(name))
    return model.endpoints[key]


def touches(matrix, which, *names):
    """True if one of these names of the matrix is a pod of a namespace listed under this key ("enforced" or "absent")."""
    keys = [(matrix.get("names") or {}).get(name, name) for name in names]
    return any("/" in key and key.partition("/")[0] in (matrix.get(which) or []) for key in keys)


def expand_flows(matrix, profile):
    """Expand the rows of the matrix into single flows: (source, destination, port, protocol, expect, via, note)."""
    flows = []
    only_enforced = matrix.get("onlyEnforced", False)
    for row in matrix.get("flows") or []:
        if profile not in (row.get("profiles") or ["data"]):
            continue
        sources = row["from"] if isinstance(row["from"], list) else [row["from"]]
        destinations = row["to"] if isinstance(row["to"], list) else [row["to"]]
        ports = row.get("ports") or [row["port"]]
        via = row.get("via")
        via = via if isinstance(via, list) or via is None else [via]
        for source in sources:
            for destination in destinations:
                if only_enforced and not touches(matrix, "enforced", source, destination):
                    continue
                if touches(matrix, "absent", source, destination):
                    continue
                for port in ports:
                    flows.append((source, destination, int(port), row.get("protocol", "TCP"), row["expect"], via, row.get("note", "")))
    return flows


def check_flows(model, matrix, profile):
    """Evaluate the flows of the matrix. Returns (problems, allowed count, denied count); a flow counts once for each way it is evaluated."""
    problems = []
    allowed_count = denied_count = 0
    for source_name, destination_name, port, protocol, expect, via, note in expand_flows(matrix, profile):
        source = resolve(model, matrix, source_name)
        destination = resolve(model, matrix, destination_name)
        if expect not in ("allow", "deny"):
            raise ModelError("a flow expects {}, not allow or deny".format(expect))
        if not destination.is_pod:
            modes = ["address"]
        elif via:
            modes = via
        elif expect == "allow":
            raise ModelError("the flow {} -> {} is expected to be allowed and needs via: service or pod".format(source_name, destination_name))
        else:
            modes = ["service", "pod"]
        for mode in modes:
            if mode not in ("service", "pod", "address"):
                raise ModelError("via is service or pod, not {}".format(mode))
            # An expected deny must hold even if an ipBlock does reach the nodes, an expected allow even if it does not.
            allowed, details = model.evaluate(
                source, destination, port, protocol, "service" if mode == "service" else "pod", node_blocks=expect == "deny"
            )
            if expect == "allow":
                allowed_count += 1
            else:
                denied_count += 1
            if allowed == (expect == "allow"):
                continue
            flow = "{} -> {}:{}/{}{}".format(source_name, destination_name, port, protocol, " through the Service" if mode == "service" else "")
            if expect == "allow":
                blockers = [d for d in details if not d[2]]
                problems.append(
                    "flow {} should be allowed but is blocked: {} ({})".format(
                        flow, "; ".join("{} {}".format(who, why) for who, why, _ in blockers), note
                    )
                )
            else:
                problems.append(
                    "flow {} should be denied but is allowed: {} ({})".format(
                        flow, "; ".join("{} {}".format(who, why) for who, why, _ in details), note
                    )
                )
    return problems, allowed_count, denied_count


def check_isolation(model, matrix):
    """Every pod of the namespaces listed under "enforced" is isolated for ingress and egress."""
    problems = []
    for key, endpoint in sorted(model.endpoints.items()):
        if not endpoint.is_pod or endpoint.namespace not in (matrix.get("enforced") or []):
            continue
        for direction in ("Ingress", "Egress"):
            if not model.policies_for(endpoint, direction):
                problems.append("{} is not isolated for {}: no policy selects it".format(key, direction.lower()))
    return problems


def run(matrix, docs, profile, dataplane=AWS_VPC_CNI):
    """Returns (problems, allowed count, denied count)."""
    matrix = matrix_for(matrix, dataplane)
    model, problems = build_model(docs, matrix, dataplane)
    flow_problems, allowed_count, denied_count = check_flows(model, matrix, profile)
    return problems + check_isolation(model, matrix) + flow_problems, allowed_count, denied_count


def main(argv):
    args = argv[1:]
    profile = "data"
    dataplane = AWS_VPC_CNI
    quiet = False
    while args and args[0].startswith("--"):
        option = args.pop(0)
        if option == "--profile" and args:
            profile = args.pop(0)
        elif option == "--dataplane" and args:
            dataplane = args.pop(0)
        elif option == "--quiet":
            quiet = True
        else:
            print(__doc__, file=sys.stderr)
            return 2
    if len(args) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    with open(args[0], encoding="utf-8") as handle:
        matrix = yaml.safe_load(handle)
    entries = []
    for item in args[1:]:
        namespace, _, path = item.partition(":")
        entries.append((namespace, path))
    try:
        problems, allowed_count, denied_count = run(matrix, load_manifests(entries), profile, dataplane)
    except ModelError as error:
        print("    FAIL {}".format(error))
        return 1
    for problem in problems:
        print("    FAIL " + problem)
    if not quiet:
        print(
            "    {}profile {}: {} flows evaluated, {} expected allowed and {} expected denied".format(
                "" if dataplane == AWS_VPC_CNI else dataplane + ", ",
                profile,
                allowed_count + denied_count,
                allowed_count,
                denied_count,
            )
        )
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
