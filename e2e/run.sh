#!/usr/bin/env bash
# End-to-end test: runs every tool against a throwaway kind cluster.
#
# Usage: e2e/run.sh [NODE_IMAGE]   (default: kind's own default image)
#
# Needs docker, kind, kubectl, jq and go. The cluster gets its own temporary
# kubeconfig, so your current kubectl context is never read or changed.
set -euo pipefail

cd "$(dirname "$0")/.."

image=${1:-}
cluster="kutils-e2e-$$"
work=$(mktemp -d)
export KUBECONFIG="$work/kubeconfig"
export NO_COLOR=1
cluster_created=0
passed=0
failures=0
summary_rows=()
failure_details=""

write_summary() {
  local status=$1
  [[ -n ${GITHUB_STEP_SUMMARY:-} ]] || return 0
  local label=${E2E_LABEL:-${image:-kind}}
  local total=$((passed + failures))
  {
    if [[ $total -eq 0 ]]; then
      echo "### ${label} — setup failed ❌ (exit ${status})"
    elif [[ $failures -eq 0 ]]; then
      echo "### ${label} — ${passed}/${total} passed ✅"
    else
      echo "### ${label} — ${passed}/${total} passed, ${failures} failed ❌"
      echo ""
      printf '%s' "$failure_details"
    fi
    if [[ $total -gt 0 ]]; then
      echo ""
      echo "<details>"
      echo "<summary>All ${total} checks</summary>"
      echo ""
      echo "| Status | Check |"
      echo "|---|---|"
      printf '%s\n' "${summary_rows[@]}"
      echo "</details>"
    fi
  } >> "$GITHUB_STEP_SUMMARY"
}

cleanup() {
  status=$?
  write_summary "$status"
  if [[ $status -ne 0 && -f $KUBECONFIG ]]; then
    echo "==> Cluster state at failure"
    kubectl get nodes,pods,pv,pvc -A -o wide || true
    kubectl get events -n e2e || true
  fi
  if [[ $cluster_created -eq 1 ]]; then
    kind delete cluster --name "$cluster" || true
  fi
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT

# check DESCRIPTION REGEX COMMAND...: COMMAND must exit 0 and its output must
# match the extended REGEX. Colors are stripped, since kgc and kgpv always emit them.
check() {
  local desc=$1 regex=$2 out status=0
  shift 2
  out=$("$@" 2>&1) || status=$?
  out=$(sed $'s/\x1b\\[[0-9;]*m//g' <<<"$out")
  if [[ $status -eq 0 ]] && grep -Eq -- "$regex" <<<"$out"; then
    echo "ok   - $desc"
    passed=$((passed + 1))
    summary_rows+=("| ✅ | ${desc} |")
  else
    echo "FAIL - $desc (exit $status, wanted /$regex/)"
    sed 's/^/       /' <<<"$out"
    failures=$((failures + 1))
    summary_rows+=("| ❌ | ${desc} |")
    failure_details+=$'\n'"- **${desc}** (exit ${status}, wanted \`/${regex}/\`)
\`\`\`
${out}
\`\`\`"$'\n'
  fi
}

# check_json DESCRIPTION JQ_FILTER COMMAND...: the filter must be true for stdout.
check_json() {
  local desc=$1 filter=$2 out status=0
  shift 2
  out=$("$@") || status=$?
  if [[ $status -eq 0 ]] && jq -e "$filter" <<<"$out" >/dev/null; then
    echo "ok   - $desc"
    passed=$((passed + 1))
    summary_rows+=("| ✅ | ${desc} |")
  else
    echo "FAIL - $desc (exit $status, wanted $filter)"
    sed 's/^/       /' <<<"$out"
    failures=$((failures + 1))
    summary_rows+=("| ❌ | ${desc} |")
    failure_details+=$'\n'"- **${desc}** (exit ${status}, wanted \`${filter}\`)
\`\`\`
${out}
\`\`\`"$'\n'
  fi
}

echo "==> Building"
for tool in kgc kgpv ksd kgn; do
  go build -ldflags "-X main.version=e2e" -o "$work/bin/$tool" "./cmd/$tool"
done
PATH="$work/bin:$PATH"

# Registries rate-limit CI runners, so download the fixture image once, with
# retries and Docker Hub as a second source, and load it into the cluster below.
echo "==> Downloading the fixture image"
fixture_image=$(awk '$1 == "image:" { print $2; exit }' e2e/fixtures.yaml)
pull_fixture_image() {
  local delay source
  docker image inspect "$fixture_image" >/dev/null 2>&1 && return
  for delay in 5 15 30 60 0; do
    for source in "$fixture_image" "docker.io/${fixture_image#*/docker/}"; do
      if docker pull --quiet "$source"; then
        [[ $source == "$fixture_image" ]] || docker tag "$source" "$fixture_image"
        return
      fi
    done
    sleep "$delay"
  done
  echo "Could not download $fixture_image" >&2
  return 1
}
pull_fixture_image

echo "==> Creating cluster $cluster"
kind_args=(create cluster --name "$cluster" --wait 120s)
if [[ -n $image ]]; then
  kind_args+=(--image "$image")
fi
cluster_created=1
kind "${kind_args[@]}"
node=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
# Not "kind load": it imports every platform of the image, but newer Docker
# versions only download the one for this machine.
docker save "$fixture_image" | docker exec -i "$node" ctr -n k8s.io images import -

echo "==> Applying fixtures"
# The default ServiceAccount appears shortly after the namespace; pods need it.
kubectl create namespace e2e
kubectl wait --for=create serviceaccount/default -n e2e --timeout=60s
kubectl apply -f e2e/fixtures.yaml
kubectl wait --for=jsonpath='{.status.containerStatuses[0].restartCount}'=1 pod/flaky -n e2e --timeout=180s
kubectl wait --for=condition=Ready pod/web pod/flaky -n e2e --timeout=180s

echo "==> Testing"
for tool in kgc kgpv ksd kgn; do
  check "$tool --version" '^e2e$|[^a-z0-9]e2e$' "$tool" --version
  check "$tool bash completions parse" '^parsed$' \
    bash -c "$tool --completions bash >'$work/completion' && test -s '$work/completion' && bash -n '$work/completion' && echo parsed"
done

check "kgc lists a running pod" '^web +app +true +0 ' kgc -n e2e
check "kgc shows the last restart reason" '^flaky +app +true +1 .* Error *$' kgc -n e2e
check "kgc -A adds the namespace" '^e2e +web +app +true' kgc -A
check "kgc --show-image" 'web .*busybox:1\.37' kgc -n e2e --show-image
check "kgc -r hides pods without restarts" '^filtered$' \
  bash -c 'out=$(kgc -n e2e -r) && [[ $out == *flaky* && $out != *web* ]] && echo filtered'

check "kgc rejects a positional argument" '^exit 2: .*use -n e2e$' \
  bash -c 'out=$(kgc e2e 2>&1); echo "exit $?: $out"'

check "kgpv table" '^e2e +web .*1Gi +standard +data' kgpv
check_json "kgpv json: bound volume" \
  'any(.[]; .Namespace == "e2e" and .PVCName == "data" and .Pod == "web" and .SizeGi == "1Gi")' kgpv --output json
check_json "kgpv json: unbound volume" \
  'any(.[]; .PVName == "e2e-unbound" and .PVCName == "UNBOUND")' kgpv --output json
check "kgpv csv" '^e2e,web,.*,1Gi,standard,data$' kgpv --output csv
check "kgpv yaml" '^  pvc: data$' kgpv --output yaml

check "kgpv rejects a positional argument" '^exit 2: .*unexpected argument "e2e"$' \
  bash -c 'out=$(kgpv e2e --output json 2>&1); echo "exit $?: $out"'

check "ksd decodes values" '^ +username: e2e-user$' ksd -n e2e creds
check "ksd -k prints one value" '^e2e-user$' ksd -n e2e creds -k username
check_json "ksd json keeps multi-line values" \
  '.data.username == "e2e-user" and .data.config == "line one\nline two\n"' ksd -n e2e creds -o json
check "ksd completes secret names" '^creds' ksd __complete -n e2e cr

check "kgn lists the node" "^$node " kgn
check "kgn -o wide shows the kubelet version" "^$node .* v1\.[0-9]+\.[0-9]+" kgn -o wide
check "kgn -d reports a ready node" 'Status: +Ready' kgn -d "$node"
check "kgn completes node names" "^$node" kgn __complete "${node:0:6}"
kubectl cordon "$node"
check "kgn -u flags a cordoned node" "^$node " kgn -u

if [[ $failures -gt 0 ]]; then
  echo "==> $failures check(s) failed"
  exit 1
fi
echo "==> All checks passed"
