#!/usr/bin/env bash
set -euo pipefail

# 1. Add elastic helm repo and install the ECK operator
helm repo add elastic https://helm.elastic.co
helm repo update

helm install elastic-operator elastic/eck-operator \
  --namespace elastic-system \
  --create-namespace \
  --wait

# 2. Apply namespace and resources
kubectl apply -f 00-namespace.yaml
kubectl apply -f 01-elasticsearch.yaml
kubectl apply -f 02-kibana.yaml
kubectl apply -f 03-ingress.yaml

echo ""
echo "Waiting for Elasticsearch to become healthy (this takes 2-4 minutes)..."
kubectl wait elasticsearch/elasticsearch \
  --for=jsonpath='{.status.health}'=green \
  --namespace elastic \
  --timeout=300s

echo ""
echo "Elasticsearch is green. Waiting for Kibana..."
kubectl wait kibana/kibana \
  --for=jsonpath='{.status.health}'=green \
  --namespace elastic \
  --timeout=180s

echo ""
echo "=== Done ==="
echo ""
echo "Elastic 'elastic' user password:"
kubectl get secret elasticsearch-es-elastic-user -n elastic -o=jsonpath='{.data.elastic}' | base64 --decode
echo ""
echo ""
echo "Kibana is available at: http://kibana.local"
echo "(Add '192.168.0.113 kibana.local' to /etc/hosts if not using local DNS)"
