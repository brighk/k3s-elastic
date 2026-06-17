# Elastic Stack on k3s

Elasticsearch + Kibana + Fleet Server + Elastic Agents deployed on k3s using the ECK operator. Collects logs and metrics from both the Kubernetes cluster and a bare-metal host.


'''NOTE:'''
Host where this was deployed had IP 192.168.0.113. The guide includes information how to setup static IP of your device on wlan or eth using NetworkManager.

## Architecture

```
┌─────────────────────────────────────────────────────┐
│  k3s node (192.168.0.113)                           │
│                                                     │
│  ┌─────────────┐   ┌─────────┐   ┌──────────────┐  │
│  │Elasticsearch│   │ Kibana  │   │ Fleet Server │  │
│  │  :9200      │   │  :5601  │   │   :8220      │  │
│  └─────────────┘   └────┬────┘   └──────┬───────┘  │
│         ▲               │               │           │
│         │         Traefik IngressRoute  │           │
│         │         kibana.local          │           │
│                                         │           │
│  ┌──────────────────────────────────┐   │           │
│  │ Elastic Agent (DaemonSet)        │   │           │
│  │ Policy: k8s-nodes                ├───┘           │
│  │ - container logs                 │               │
│  │ - k8s metrics                   │               │
│  └──────────────────────────────────┘               │
│                                                     │
│  ECK Operator (elastic-system namespace)            │
└─────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────┐
│  Bare-metal host (koko-pc, 192.168.0.113)           │
│                                                     │
│  ┌──────────────────────────────────┐               │
│  │ Elastic Agent (systemd service)  │               │
│  │ Policy: koko-pc                  ├──► Fleet Server :8220
│  │ - system logs / journald         │               │
│  │ - auditd logs                    │               │
│  │ - host metrics                   │               │
│  └──────────────────────────────────┘               │
└─────────────────────────────────────────────────────┘
```

## Prerequisites

- k3s running with Traefik (default k3s install includes it)
- `kubectl` configured and working
- `192.168.0.113` — the IP of your k3s node (adjust to yours throughout)
- `kibana.local` resolves to `192.168.0.113` on your machine (see Step 3)

## Step 1 — Install the ECK Operator

The ECK operator manages Elasticsearch, Kibana, and Agent resources as Kubernetes CRDs.

```bash
kubectl create -f https://download.elastic.co/downloads/eck/3.4.0/crds.yaml
kubectl apply -f https://download.elastic.co/downloads/eck/3.4.0/operator.yaml

# Wait for the operator to be ready
kubectl wait --for=condition=ready pod \
  -l control-plane=elastic-operator \
  -n elastic-system \
  --timeout=120s
```

## Step 2 — Deploy the Stack

Apply the manifests in order. Each file is numbered to make the order explicit.

```bash
kubectl apply -f 00-namespace.yaml
kubectl apply -f 01-elasticsearch.yaml
kubectl apply -f 02-kibana.yaml
kubectl apply -f 03-ingress.yaml
kubectl apply -f 04-rbac.yaml
kubectl apply -f 05-fleet-server.yaml
kubectl apply -f 06-elastic-agent.yaml
kubectl apply -f 07-fleet-nodeport.yaml
kubectl apply -f 08-fleet-loadbalancer.yaml
kubectl apply -f 09-elasticsearch-loadbalancer.yaml
```

Wait for everything to come up — Elasticsearch takes the longest (~3-5 minutes):

```bash
watch kubectl get pods -n elastic
```

All pods should show `1/1 Running`. Check the high-level health:

```bash
kubectl get elasticsearch,kibana,agent -n elastic
```

All should show `HEALTH: green` and `AVAILABLE: 1`.

## Step 3 — Local DNS

Add these to `/etc/hosts` on every machine that needs access:

```
192.168.0.113  kibana.local
192.168.0.113  fleet-server-agent-http.elastic.svc
```

The second entry is critical for the bare-metal agent. Fleet Server advertises its k8s-internal DNS name (`fleet-server-agent-http.elastic.svc`) to enrolled agents. Without this entry, the bare-metal host cannot resolve it.

## Step 4 — Get the Elasticsearch Password

ECK generates a random password and stores it in a Secret:

```bash
kubectl get secret elasticsearch-es-elastic-user -n elastic \
  -o jsonpath='{.data.elastic}' | base64 -d && echo
```

Save this — you'll need it for Kibana login and API calls below. Username is `elastic`.

Open Kibana at `https://kibana.local` and log in.

## Step 5 — Initialize Fleet

Fleet must be initialized before agents can enroll. This only needs to be done once.

In Kibana: **Management → Fleet → Settings** → click **Save and deploy changes** if prompted, then wait for the green checkmark. ECK handles Fleet Server enrollment automatically via the `fleetServerEnabled: true` flag in `05-fleet-server.yaml`.

Verify Fleet Server is online:

```bash
curl -sk -u elastic:<PASSWORD> "https://kibana.local/api/fleet/agents?perPage=10" \
  | python3 -m json.tool | grep -E '"status"|"hostname"'
```

## Step 6 — Create Agent Policies

Two policies are needed: one for k8s node monitoring, one for the bare-metal host.

```bash
ES_PASSWORD="<your password from Step 4>"

# Policy for the k8s DaemonSet agent
K8S_POLICY=$(curl -sk -u elastic:$ES_PASSWORD \
  -X POST "https://kibana.local/api/fleet/agent_policies" \
  -H "kbn-xsrf: true" \
  -H "Content-Type: application/json" \
  -d '{"name":"k8s-nodes","namespace":"default","monitoring_enabled":["logs","metrics"]}' \
  | python3 -c "import json,sys; print(json.load(sys.stdin)['item']['id'])")

echo "k8s-nodes policy ID: $K8S_POLICY"

# Policy for the bare-metal host
curl -sk -u elastic:$ES_PASSWORD \
  -X POST "https://kibana.local/api/fleet/agent_policies" \
  -H "kbn-xsrf: true" \
  -H "Content-Type: application/json" \
  -d '{"name":"koko-pc","namespace":"default","monitoring_enabled":["logs","metrics"]}' \
  | python3 -m json.tool | grep '"id"' | head -1
```

**Important:** Take the `k8s-nodes` policy ID from the output and update `06-elastic-agent.yaml`:

```yaml
spec:
  policyID: "<paste k8s-nodes policy ID here>"
```

Then re-apply:

```bash
kubectl apply -f 06-elastic-agent.yaml
```

Add integrations to each policy via **Kibana → Fleet → Agent Policies**:
- **k8s-nodes**: Kubernetes integration (auto-discovers pods, collects container logs and k8s metrics)
- **koko-pc**: System integration (syslog, journald), Auditd Logs integration (`/var/log/audit/audit.log*`)

## Step 7 — Update the Fleet Output

The default Fleet output must point to Elasticsearch's external address so the bare-metal agent can reach it (k8s agents have their output managed by ECK directly and are unaffected by this setting):

```bash
curl -sk -u elastic:$ES_PASSWORD \
  -X PUT "https://kibana.local/api/fleet/outputs/fleet-default-output" \
  -H "kbn-xsrf: true" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "default",
    "type": "elasticsearch",
    "hosts": ["https://192.168.0.113:9200"],
    "is_default": true,
    "is_default_monitoring": true,
    "ssl": {"verification_mode": "none"}
  }'
```

`verification_mode: none` is required because ECK uses a self-signed certificate for Elasticsearch.

## Step 8 — Install the Bare-Metal Agent

Get the enrollment token for the `koko-pc` policy:

```bash
curl -sk -u elastic:$ES_PASSWORD "https://kibana.local/api/fleet/enrollment-api-keys" \
  | python3 -c "
import json, sys
for k in json.load(sys.stdin)['items']:
    if 'koko-pc' in k.get('name','') or k.get('policy_id') == '<koko-pc policy ID>':
        print(k['api_key'])
"
```

Or find it in Kibana under **Fleet → Enrollment Tokens**.

Download and install the agent on the bare-metal host:

```bash
curl -L -O https://artifacts.elastic.co/downloads/beats/elastic-agent/elastic-agent-8.17.10-linux-x86_64.tar.gz
tar xzvf elastic-agent-8.17.10-linux-x86_64.tar.gz
cd elastic-agent-8.17.10-linux-x86_64

sudo ./elastic-agent install \
  --url=https://fleet-server-agent-http.elastic.svc:8220 \
  --enrollment-token=<KOKO_PC_ENROLLMENT_TOKEN> \
  --insecure
```

`--insecure` skips TLS validation for the self-signed Fleet Server cert.

Verify the agent is running:

```bash
sudo systemctl status elastic-agent
```

And check it appears online in Fleet:

```bash
curl -sk -u elastic:$ES_PASSWORD "https://kibana.local/api/fleet/agents?perPage=10" \
  | python3 -c "
import json, sys
for a in json.load(sys.stdin)['items']:
    h = a.get('local_metadata',{}).get('host',{}).get('hostname','?')
    print(f\"{h}: {a['status']} (last checkin: {a.get('last_checkin','never')})\")
"
```

## Step 9 — Static IP (Optional)

If your k3s node is also your host PC and you want a stable IP for the LoadBalancer services:

```bash
# Ethernet (br0 or eth0)
sudo nmcli connection modify br0 \
  ipv4.method manual \
  ipv4.addresses 192.168.0.113/24 \
  ipv4.gateway 192.168.0.1 \
  ipv4.dns "192.168.0.1,8.8.8.8"

# WiFi — higher route metric so ethernet takes priority
sudo nmcli connection modify NET2 \
  ipv4.method manual \
  ipv4.addresses 192.168.0.113/24 \
  ipv4.gateway 192.168.0.1 \
  ipv4.dns "192.168.0.1,8.8.8.8" \
  ipv4.route-metric 600

sudo nmcli connection up br0
```

## Verification

```bash
# All pods running
kubectl get pods -n elastic

# All agents green in ECK
kubectl get agent -n elastic

# Elasticsearch cluster health
curl -sk -u elastic:<PASSWORD> "https://192.168.0.113:9200/_cluster/health" \
  | python3 -m json.tool | grep '"status"'

# All Fleet agents online
curl -sk -u elastic:<PASSWORD> "https://kibana.local/api/fleet/agents?perPage=10" \
  | python3 -m json.tool | grep -E '"status"|"hostname"'
```

## Manifest Reference

| File | What it creates |
|---|---|
| `00-namespace.yaml` | `elastic` namespace |
| `01-elasticsearch.yaml` | Single-node Elasticsearch, 50GB PVC, 4GB RAM |
| `02-kibana.yaml` | Kibana, wired to ES via ECK |
| `03-ingress.yaml` | Traefik IngressRoute for `kibana.local` |
| `04-rbac.yaml` | ServiceAccount + ClusterRole for k8s API access |
| `05-fleet-server.yaml` | Fleet Server (agent management hub) |
| `06-elastic-agent.yaml` | DaemonSet agent for k8s node monitoring |
| `07-fleet-nodeport.yaml` | NodePort for Fleet Server (port 30820) |
| `08-fleet-loadbalancer.yaml` | LoadBalancer for Fleet Server (port 8220) |
| `09-elasticsearch-loadbalancer.yaml` | LoadBalancer for Elasticsearch (port 9200) |

## Notes

- **ECK version:** 3.4.0 — manages Elasticsearch, Kibana, and Agent CRDs
- **Stack version:** 8.17.x — all components must be the same version
- **`node.store.allow_mmap: false`** in `01-elasticsearch.yaml` is required on k3s because the init container that raises `vm.max_map_count` does not work in this environment
- **Two k8s namespaces:** `elastic-system` holds the ECK operator; `elastic` holds your stack
- The k8s DaemonSet agent's output is configured by ECK directly from the CRD — it does not use the Fleet default output. Only the bare-metal agent uses the Fleet output setting
- Fleet Server's internal k8s DNS name (`fleet-server-agent-http.elastic.svc`) is what gets pushed to enrolled agents. The `/etc/hosts` trick avoids having to change this to an external URL, which would break the k8s DaemonSet agent
