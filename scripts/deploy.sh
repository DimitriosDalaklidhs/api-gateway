#!/usr/bin/env bash
# Put one commit on the cluster: its manifests and its images together. Then
# wait for each Deployment and roll back whichever does not become ready.
#
#   deploy.sh <7-character commit SHA>
#
# The SHA may also arrive in SSH_ORIGINAL_COMMAND. That is how the CD workflow
# calls this script: through an SSH key that is allowed to run nothing else
# (README, "Automatic deploys").
#
# The manifests come from a clone of the repository on the server, at REPO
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
image="ghcr.io/dimitriosdalaklidhs/api-gateway"
namespace="gateway"

git -C "$repo" fetch --quiet origin main

# Only commits on main: CD publishes images for nothing else, and a commit on
# some other branch could carry manifests nobody has reviewed
if ! git -C "$repo" merge-base --is-ancestor "$sha" origin/main; then
  echo "$sha is not a commit on main" >&2
  exit 2
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# That commit's files, exactly as they are in it
mkdir "$work/src" "$work/overlay"
git -C "$repo" archive "$sha" | tar -x -C "$work/src"

# The commit's own Kustomize build, with both images pinned to the tags CD
# pushed for it. Those tags never move, so the cluster runs exactly this commit.
# Patches by Deployment and container name, not an `images:` entry: after the
# commit's build has run, both images share one name and differ only in tag.
cat > "$work/overlay/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../src
patches:
  - patch: |-
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: gateway
        namespace: $namespace
      spec:
        template:
          spec:
            containers:
              - name: gateway
                image: $image:gateway-$sha
  - patch: |-
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: mock-service
        namespace: $namespace
      spec:
        template:
          spec:
            containers:
              - name: mock-service
                image: $image:mock-$sha
EOF

kubectl apply -k "$work/overlay"

# Waits until the new pods pass their readiness probe. A tag that doesn't exist
# or an image that won't start ends here, with the old pods still up. Rolling
# back restores a Deployment's previous pod template, including the ConfigMap
# it used; other objects the commit changed, such as network policies, stay.
failed=0
for deployment in redis mock-service gateway; do
  if ! kubectl -n "$namespace" rollout status "deployment/$deployment" --timeout=180s; then
    echo "$deployment did not become ready on $sha, rolling it back" >&2
    kubectl -n "$namespace" rollout undo "deployment/$deployment"
    failed=1
  fi
done

if [[ $failed -ne 0 ]]; then
  exit 1
fi
echo "deployed $sha"
