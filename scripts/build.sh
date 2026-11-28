#!/usr/bin/env bash
set -euo pipefail

repo=davieldds/esp32ble
workflow=build.yml
mode=${1:-publish}
branch=$(git symbolic-ref --quiet --short HEAD) || {
    echo "Check out a branch that has been pushed to $repo." >&2
    exit 1
}
commit=$(git rev-parse HEAD)

if ! git diff --quiet HEAD -- || [[ -n "$(git ls-files --others --exclude-standard)" ]]; then
    echo "Commit and push your changes before building." >&2
    exit 1
fi

visibility=$(gh repo view "$repo" --json visibility --jq .visibility)
if [[ "$visibility" != "PUBLIC" ]]; then
    echo "Cloud builds require a public repository to use the free standard runner." >&2
    exit 1
fi

remote_commit=$(gh api --method GET "repos/$repo/git/ref/heads/$branch" --jq .object.sha)
if [[ "$remote_commit" != "$commit" ]]; then
    echo "Push the current commit to $repo before building." >&2
    exit 1
fi

publish=false
if [[ "$mode" == "publish" ]]; then
    allowed=$(gh variable get IPA_ARTIFACT_STORAGE_APPROVED --repo "$repo" 2>/dev/null || true)
    if [[ "$allowed" != "true" ]]; then
        echo "IPA upload is disabled until the zero-cost storage safeguard is verified." >&2
        exit 1
    fi
    publish=true
fi

request_id=$(uuidgen)
gh workflow run "$workflow" --repo "$repo" --ref "$branch" \
    -f "commit=$commit" -f "request_id=$request_id" -f "publish=$publish"

run=
for (( attempt=0; attempt<30; attempt++ )); do
    run=$(gh run list --repo "$repo" --workflow "$workflow" --event workflow_dispatch \
        --commit "$commit" --limit 100 --json displayTitle,databaseId \
        --jq ".[] | select(.displayTitle == \"ESP32BLE $request_id\") | .databaseId")
    if [[ -n "$run" ]]; then break; fi
    sleep 2
done
if [[ ! "$run" =~ ^[0-9]+$ ]]; then
    echo "Could not locate the run for build request $request_id." >&2
    exit 1
fi

gh run watch "$run" --repo "$repo" --exit-status
if [[ "$publish" == "false" ]]; then exit 0; fi

mkdir -p build
staging=$(mktemp -d build/ipa.XXXXXX)
trap 'rm -rf "$staging"' EXIT
gh run download "$run" --repo "$repo" --name ESP32BLE-ipa --dir "$staging"
unzip -tq "$staging/ESP32BLE.ipa"
mv -f "$staging/ESP32BLE.ipa" build/ESP32BLE.ipa
printf '%s\n' 'build/ESP32BLE.ipa'
