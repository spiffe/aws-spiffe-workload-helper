#!/bin/bash -e

SCRIPT="$(readlink -f "$0")"
SCRIPTPATH="$(dirname "${SCRIPT}")"
BASEPATH="${SCRIPTPATH}/../../../"

GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-/tmp/summary}"

# The chart doesn't pin an image (it defaults to "latest"), so pin both.
VERSITYGW_IMAGE_TAG="${VERSITYGW_IMAGE_TAG:-v1.11.0}"
VERSITYGW_CHART_VERSION="${VERSITYGW_CHART_VERSION:-0.4.13}"

teardown() {
cat <<EOF >>"$GITHUB_STEP_SUMMARY"
#### PODS
$(kubectl get pods -A)

#### versitygw gateway
$(kubectl logs -n versitygw -l app.kubernetes.io/name=versitygw --all-containers --prefix --tail=-1)

#### versitygw iam
$(kubectl logs -n versitygw -l app.kubernetes.io/component=iam-server --all-containers --prefix --tail=-1)

#### admin
$(kubectl logs admin-0 --all-containers --prefix --tail=-1)

#### spire-agent
$(kubectl logs -n spire-server -l app.kubernetes.io/name=agent --all-containers --prefix --tail=200)
EOF
}

trap 'EC=$? && trap - SIGTERM && teardown $EC' SIGINT SIGTERM EXIT

kubectl version

helm upgrade --install -n spire-server spire-crds spire-crds --repo https://spiffe.github.io/helm-charts-hardened/ --create-namespace
helm upgrade --install -n spire-server spire spire --repo https://spiffe.github.io/helm-charts-hardened/ -f "${SCRIPTPATH}/spire-values.yaml" --wait

kubectl create namespace --dry-run=client -o yaml versitygw | kubectl apply -f -
kubectl apply -f "${SCRIPTPATH}/configmaps.yaml"
kubectl apply -f "${SCRIPTPATH}/admin.yaml"
kubectl apply -f "${SCRIPTPATH}/test.yaml"

helm upgrade --install versitygw -n versitygw oci://ghcr.io/versity/versitygw/charts/versitygw --version "${VERSITYGW_CHART_VERSION}" -f "${SCRIPTPATH}/versitygw-values.yaml" \
  --set image.tag="${VERSITYGW_IMAGE_TAG}" --wait --timeout 10m

kubectl rollout status statefulset/admin --timeout=300s
kubectl exec -i admin-0 -c main -- bash -c 'until [ -x ~/setup.sh ]; do sleep 1; done; ~/setup.sh'
