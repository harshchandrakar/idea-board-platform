#!/usr/bin/env bash
# Install the controllers the progressive canary (strategy=canary) needs:
#   - Argo Rollouts  (Rollout + AnalysisTemplate CRDs + controller)
#   - Prometheus     (the canary success-rate analysis queries it)
# Run once per cluster (e.g. in Cloud Shell). Idempotent.
set -uo pipefail

echo "==> Installing Argo Rollouts ..."
kubectl create namespace argo-rollouts 2>/dev/null || true
kubectl apply -n argo-rollouts \
  -f https://github.com/argoproj/argo-rollouts/releases/latest/download/install.yaml

echo "==> Installing Prometheus ..."
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts 2>/dev/null || true
helm repo update >/dev/null
helm upgrade --install prometheus prometheus-community/prometheus \
  -n prometheus --create-namespace

echo "==> Waiting for the Argo Rollouts CRDs to register ..."
for i in $(seq 1 30); do
  if kubectl get crd rollouts.argoproj.io >/dev/null 2>&1 \
     && kubectl get crd analysistemplates.argoproj.io >/dev/null 2>&1; then
    echo "    CRDs ready ✅"; break
  fi
  sleep 5
done

echo
echo "Done. Now re-run: Deploy backend -> strategy = canary"
echo "Optional live view:  kubectl argo rollouts get rollout backend -n idea --watch"
