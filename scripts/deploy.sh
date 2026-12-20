#!/usr/bin/env bash
# Put one commit on the cluster: its chart, its config.yaml and its images
# together, as a new revision of the Helm release. Then test the release end
# to end, and go back to the previous revision if either step fails.
#
#   deploy.sh <7-character commit SHA>
#
# The SHA may also arrive in SSH_ORIGINAL_COMMAND. That is how the CD workflow
# calls this script: through an SSH key that is allowed to run nothing else
# (README, "Automatic deploys").
#
# The chart comes from a clone of the repository on the server, at REPO
# (default ~/api-gateway). The script fetches main into it and reads the
# commit from there without touching the clone's working tree.
set -euo pipefail

sha="${1:-${SSH_ORIGINAL_COMMAND:-}}"

# Checked before it goes anywhere near a command line: over SSH this value
# comes from outside
if [[ ! "$sha" =~ ^[0-9a-f]{7}$ ]]; then
  echo "usage: deploy.sh <7-character commit SHA>" >&2
  exit 2
fi

repo="${REPO:-$HOME/api-gateway}"
release=gateway
namespace=gateway

git -C "$repo" fetch --quiet origin main

# Only commits on main: CD publishes images for nothing else, and a commit on
# some other branch could carry a chart nobody has reviewed
if ! git -C "$repo" merge-base --is-ancestor "$sha" origin/main; then
  echo "$sha is not a commit on main" >&2
  exit 2
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# That commit's files, exactly as they are in it
git -C "$repo" archive "$sha" | tar -x -C "$work"

# The commit's chart, with the commit's config.yaml, the cluster's values and
# both images pinned to the tags CD pushed for it. Those tags never move, so
# the cluster runs exactly this commit. The description shows in
# `helm history`, so every revision says which commit it is.
#
# --rollback-on-failure waits until the new pods pass their readiness probes.
# A tag that doesn't exist or an image that won't start ends there, and Helm
# puts the previous revision back: the Deployments, the ConfigMap and every
# other object in the chart, not only the pod templates.
#
# --force-conflicts: the repository wins over a change made by hand
# (kubectl scale, kubectl edit), as it did with kubectl apply. Without it,
# server-side apply refuses the deploy until the hand edit is undone.
helm upgrade --install "$release" "$work/charts/api-gateway" \
  --namespace "$namespace" \
  --values "$work/deploy/hetzner.yaml" \
  --set-file config="$work/gateway/config.yaml" \
  --set-string gateway.image.tag="gateway-$sha" \
  --set-string mockService.image.tag="mock-$sha" \
  --rollback-on-failure --timeout 5m \
  --force-conflicts \
  --description "commit $sha"

# Ready is not the same as working: the gateway reports ready without Redis,
# because it fails open. The test sends requests through it to Redis and to
# the mock service (charts/api-gateway/templates/tests/smoke.yaml).
if ! helm test "$release" --namespace "$namespace" --logs --timeout 2m; then
  echo "the end-to-end test failed on $sha, going back to the previous revision" >&2
  # On a first install there is no previous revision, and this fails too
  helm rollback "$release" --namespace "$namespace" --wait --timeout 5m --force-conflicts
  exit 1
fi

echo "deployed $sha"
