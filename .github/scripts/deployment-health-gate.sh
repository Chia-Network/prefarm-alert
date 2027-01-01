#!/bin/sh
# Verify a deployment rollout and then observe pod stability for a short window.
# Restart counts are baselined per pod and container at the start of the window:
# the window fails on restarts that occur during the stability window, while
# previous restarts in an otherwise healthy pod are allowed.
set -u

NAMESPACE="${1:-}"
DEPLOYMENT="${2:-}"
STABILITY_SECONDS="${HEALTH_GATE_STABILITY_SECONDS:-${STABILITY_SECONDS:-${STABILITY_WINDOW_SECONDS:-90}}}"
POLL_SECONDS="${HEALTH_GATE_POLL_SECONDS:-${POLL_SECONDS:-${POLL_INTERVAL_SECONDS:-10}}}"

RESOLVED_RS_NAME=""
RESOLVED_RS_UID=""
RESOLVED_RS_HASH=""
RESOLVED_DESIRED="0"
RESOLVED_PODS_JSON="[]"
BASELINE_FILE=""

trap 'if [ -n "$BASELINE_FILE" ]; then rm -f "$BASELINE_FILE" || true; fi' 0

if [ -z "$NAMESPACE" ] || [ -z "$DEPLOYMENT" ]; then
  echo "usage: $0 <namespace> <deployment>" >&2
  exit 2
fi

resolve_current_pods() {
  RESOLVED_RS_NAME=""
  RESOLVED_RS_UID=""
  RESOLVED_RS_HASH=""
  RESOLVED_DESIRED="0"
  RESOLVED_PODS_JSON="[]"

  dep_json=$(kubectl get deployment "$DEPLOYMENT" -n "$NAMESPACE" -o json) || return 1

  selector=$(printf '%s' "$dep_json" | jq -r '
    (.spec.selector.matchLabels // {})
    | to_entries
    | map("\(.key)=\(.value)")
    | join(",")
  ') || return 1
  if [ -z "$selector" ]; then
    echo "Deployment ${DEPLOYMENT} has no spec.selector.matchLabels" >&2
    return 1
  fi

  RESOLVED_DESIRED=$(printf '%s' "$dep_json" | jq -r '.spec.replicas // 1') || return 1

  rs_json=$(kubectl get replicasets -n "$NAMESPACE" -l "$selector" -o json) || return 1

  current_rs=$(printf '%s' "$rs_json" | jq -c --arg dep "$DEPLOYMENT" '
    [ .items[]
      | select((.metadata.ownerReferences // [])
          | any(.kind == "Deployment" and .name == $dep))
    ]
    | sort_by(((.metadata.annotations["deployment.kubernetes.io/revision"] // "0")
        | tonumber?) // 0)
    | last // empty
  ') || return 1
  if [ -z "$current_rs" ]; then
    echo "No ReplicaSet owned by deployment ${DEPLOYMENT} was found" >&2
    return 1
  fi

  RESOLVED_RS_NAME=$(printf '%s' "$current_rs" | jq -r '.metadata.name // empty') || return 1
  RESOLVED_RS_UID=$(printf '%s' "$current_rs" | jq -r '.metadata.uid // empty') || return 1
  RESOLVED_RS_HASH=$(printf '%s' "$current_rs" | jq -r '
    .spec.template.metadata.labels["pod-template-hash"]
    // .metadata.labels["pod-template-hash"]
    // empty
  ') || return 1
  if [ -z "$RESOLVED_RS_NAME" ]; then
    echo "Current ReplicaSet for deployment ${DEPLOYMENT} has no name" >&2
    return 1
  fi

  rs_selector=$(printf '%s' "$current_rs" | jq -r '
    (.spec.selector.matchLabels // {})
    | to_entries
    | map("\(.key)=\(.value)")
    | join(",")
  ') || return 1
  if [ -z "$rs_selector" ]; then
    rs_selector="$selector"
  fi

  pods_json=$(kubectl get pods -n "$NAMESPACE" -l "$rs_selector" -o json) || return 1

  RESOLVED_PODS_JSON=$(printf '%s' "$pods_json" | jq -c \
    --arg rs "$RESOLVED_RS_NAME" \
    --arg uid "$RESOLVED_RS_UID" \
    --arg hash "$RESOLVED_RS_HASH" '
    [ .items[]
      | select(.metadata.deletionTimestamp == null)
      | select(
          (
            ((.metadata.ownerReferences // [])
              | any(.kind == "ReplicaSet"
                  and (.name == $rs or ($uid != "" and .uid == $uid))))
          )
          or ($hash != "" and ((.metadata.labels // {})["pod-template-hash"] == $hash))
        )
    ]
  ') || return 1
}

check_once() {
  if ! resolve_current_pods; then
    echo "Failed to resolve the current ReplicaSet and pods for ${NAMESPACE}/${DEPLOYMENT}" >&2
    return 1
  fi

  pod_count=$(printf '%s' "$RESOLVED_PODS_JSON" | jq 'length') || return 1
  if [ "$pod_count" -eq 0 ]; then
    echo "No current pods found for ${NAMESPACE}/${DEPLOYMENT} (ReplicaSet ${RESOLVED_RS_NAME})" >&2
    return 1
  fi

  # Compare restart counts to the window baseline; new containers are recorded
  # at their first observed count unless they are in a bad waiting state.
  if [ -z "$BASELINE_FILE" ] || [ ! -r "$BASELINE_FILE" ]; then
    echo "Baseline state file for ${NAMESPACE}/${DEPLOYMENT} is not available" >&2
    return 1
  fi
  baseline_json=$(jq -c 'if type == "object" then . else error("baseline state is not an object") end' "$BASELINE_FILE") || {
    echo "Failed to read baseline state for ${NAMESPACE}/${DEPLOYMENT}" >&2
    return 1
  }

  combined=$(printf '%s' "$RESOLVED_PODS_JSON" | jq -c --argjson baseline "$baseline_json" '
    def bad_waiting:
      ["CrashLoopBackOff", "ImagePullBackOff", "ErrImagePull", "CreateContainerConfigError"];
    def pod_key:
      (.metadata.uid // "") as $uid
      | if $uid != "" then $uid else (.metadata.name // "unknown") end;
    def container_entries($pod):
      ((($pod.status.containerStatuses // [])[] | {kind: "main", status: .}),
       (($pod.status.initContainerStatuses // [])[] | {kind: "init", status: .}));
    def base_count($old; $pk; $kind; $c):
      ($old[$pk][$kind][($c.name // "?")]) as $b
      | if $b == null then 0 else $b end;
    ($baseline // {}) as $old
    | .
    | (reduce (.[] as $pod
        | ($pod | pod_key) as $pk
        | container_entries($pod)
        | {pk: $pk, entry: .}) as $item
        ($old;
          ($item.entry.status.name // "?") as $cn
          | if (.[$item.pk][$item.entry.kind][$cn] == null)
               and ((bad_waiting | index($item.entry.status.state.waiting.reason // "")) == null)
            then .[$item.pk][$item.entry.kind][$cn] = ($item.entry.status.restartCount // 0)
            else .
            end)) as $new_baseline
    | . as $pods
    | [ $pods[]
      | . as $pod
      | ($pod | pod_key) as $pk
      | ($pod.status.containerStatuses // []) as $main
      | ($pod.status.initContainerStatuses // []) as $init
      | {
          name: ($pod.metadata.name // "unknown"),
          issues: [
            (if ($pod.status.phase // "") != "Running"
              then "phase=\($pod.status.phase // "unknown")" else empty end),
            (if ([($pod.status.conditions // [])[]
                  | select(.type == "Ready" and .status == "True")] | length) > 0
              then empty else "pod not Ready" end),
            (if (($pod.spec.containers // []) | length) > ($main | length)
              then "missing main container statuses" else empty end),
            (if ($main | length) == 0
              then "no main container statuses" else empty end),
            ($main[]
              | . as $c
              | if ($c.restartCount // 0) > base_count($new_baseline; $pk; "main"; $c)
                then "main container \($c.name // "?") restartCount=\($c.restartCount)"
                else empty end),
            ($main[]
              | . as $c
              | if (bad_waiting | index($c.state.waiting.reason // "")) != null
                then "main container \($c.name // "?") waiting=\($c.state.waiting.reason)"
                else empty end),
            ($main[]
              | . as $c
              | if $c.ready != true
                then "main container \($c.name // "?") not ready"
                else empty end),
            ($init[]
              | . as $c
              | if ($c.restartCount // 0) > base_count($new_baseline; $pk; "init"; $c)
                then "init container \($c.name // "?") restartCount=\($c.restartCount)"
                else empty end),
            ($init[]
              | . as $c
              | if (bad_waiting | index($c.state.waiting.reason // "")) != null
                then "init container \($c.name // "?") waiting=\($c.state.waiting.reason)"
                else empty end)
          ]
        }
    ] as $reports
    | {
        baseline: $new_baseline,
        result: {
          healthy: ([$reports[] | select((.issues | length) == 0)] | length),
          issues: [$reports[]
            | select((.issues | length) > 0)
            | "\(.name): \(.issues | join("; "))"]
        }
      }
  ') || return 1

  new_baseline=$(printf '%s' "$combined" | jq -c '.baseline') || return 1
  result=$(printf '%s' "$combined" | jq -c '.result') || return 1
  printf '%s\n' "$new_baseline" > "$BASELINE_FILE" || {
    echo "Failed to write baseline state for ${NAMESPACE}/${DEPLOYMENT}" >&2
    return 1
  }

  healthy=$(printf '%s' "$result" | jq -r '.healthy') || return 1
  echo "Health check: ${healthy}/${RESOLVED_DESIRED} healthy current pods (ReplicaSet ${RESOLVED_RS_NAME})"

  if [ "$healthy" -ne "$RESOLVED_DESIRED" ]; then
    echo "Expected ${RESOLVED_DESIRED} healthy current pods but found ${healthy}" >&2
  fi

  issues=$(printf '%s' "$result" | jq -r '.issues[]') || return 1
  if [ -n "$issues" ]; then
    printf '%s\n' "$issues" >&2
  fi

  if [ "$healthy" -ne "$RESOLVED_DESIRED" ] || [ -n "$issues" ]; then
    return 1
  fi
  return 0
}

diagnose() {
  echo "::group::Deployment health diagnostics (${NAMESPACE}/${DEPLOYMENT})" || true

  pod_names=""
  if resolve_current_pods 2>/dev/null; then
    pod_names=$(printf '%s' "$RESOLVED_PODS_JSON" | jq -r '.[].metadata.name' 2>/dev/null) || pod_names=""
  fi

  if [ -z "$pod_names" ]; then
    dep_json=$(kubectl get deployment "$DEPLOYMENT" -n "$NAMESPACE" -o json 2>/dev/null) || dep_json=""
    sel=""
    if [ -n "$dep_json" ]; then
      sel=$(printf '%s' "$dep_json" | jq -r '
        (.spec.selector.matchLabels // {})
        | to_entries
        | map("\(.key)=\(.value)")
        | join(",")
      ' 2>/dev/null) || sel=""
    fi
    if [ -n "$sel" ]; then
      pod_names=$(kubectl get pods -n "$NAMESPACE" -l "$sel" \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null) || pod_names=""
    fi
  fi

  if [ -n "$pod_names" ]; then
    for pod in $pod_names; do
      echo "--- kubectl describe pod ${pod} ---" || true
      kubectl describe pod "$pod" -n "$NAMESPACE" || true
      echo "--- kubectl logs (current) ${pod} ---" || true
      kubectl logs "$pod" -n "$NAMESPACE" --all-containers=true --tail=200 || true
      echo "--- kubectl logs --previous ${pod} ---" || true
      kubectl logs "$pod" -n "$NAMESPACE" --all-containers=true --tail=200 --previous || true
    done
  else
    echo "No current-revision pods were available for diagnostics." || true
  fi

  echo "--- recent namespace events (${NAMESPACE}) ---" || true
  kubectl get events -n "$NAMESPACE" --sort-by=.lastTimestamp 2>/dev/null | tail -n 50 || true
  echo "::endgroup::" || true
}

gate() {
  echo "Waiting for rollout of deployment/${DEPLOYMENT} in ${NAMESPACE}"
  if ! kubectl rollout status "deployment/${DEPLOYMENT}" -n "$NAMESPACE" --timeout=5m; then
    echo "Rollout of deployment/${DEPLOYMENT} in ${NAMESPACE} did not complete" >&2
    return 1
  fi

  BASELINE_FILE=$(mktemp) || {
    echo "Failed to create baseline state for ${NAMESPACE}/${DEPLOYMENT}" >&2
    return 1
  }
  printf '%s\n' '{}' > "$BASELINE_FILE" || {
    echo "Failed to initialize baseline state for ${NAMESPACE}/${DEPLOYMENT}" >&2
    return 1
  }

  if ! check_once; then
    return 1
  fi

  start=$(date +%s) || return 1
  deadline=$((start + STABILITY_SECONDS))
  while :; do
    now=$(date +%s) || return 1
    remaining=$((deadline - now))
    if [ "$remaining" -le 0 ]; then
      break
    fi
    sleep_for="$POLL_SECONDS"
    if [ "$sleep_for" -gt "$remaining" ]; then
      sleep_for="$remaining"
    fi
    sleep "$sleep_for" || return 1
    if ! check_once; then
      return 1
    fi
  done

  if ! check_once; then
    return 1
  fi
  return 0
}

if gate; then
  echo "Deployment ${NAMESPACE}/${DEPLOYMENT} is healthy."
  exit 0
fi

echo "Deployment ${NAMESPACE}/${DEPLOYMENT} failed its health gate." >&2
diagnose || true
exit 1
