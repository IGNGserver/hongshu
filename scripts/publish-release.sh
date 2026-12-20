#!/usr/bin/env bash
set -euo pipefail
# Complete drafts are a recovery journal; version tags are never overwritten.
: "${TAG:?}" "${VERSION:?}" "${RELEASE_SHA:?}" "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_ATTEMPT:?}"
: "${HONGSHU_BUILD_DIR:?}" "${RUNNER_TEMP:?}" "${RELEASE_IMAGE:?}" "${RELEASE_OWNER:?}" "${IS_PRERELEASE:?}" "${GH_TOKEN:?}"
image=$(printf '%s' "$RELEASE_IMAGE" | tr '[:upper:]' '[:lower:]')
package=${image##*/}
release="$HONGSHU_BUILD_DIR/release"
state="$RUNNER_TEMP/publish-state"
mkdir -p "$state"
apk_asset="hongshu-android-v${VERSION}.apk"
ipa_asset="hongshu-ios-v${VERSION}.ipa"
release_notes="${RELEASE_NOTES_FILE:-docs/releases/${TAG}.md}"
assets=("$apk_asset" "$ipa_asset")

validate_asset_set() {
  local directory=$1 asset
  test -d "$directory" || { echo 'Release asset directory is missing' >&2; return 1; }
  for asset in "${assets[@]}"; do
    test -s "$directory/$asset" || { echo "Missing release asset: $asset" >&2; return 1; }
  done
  while IFS= read -r -d '' asset; do
    asset=${asset##*/}
    case " $apk_asset $ipa_asset " in
      *" $asset "*) ;;
      *) echo "Unexpected release asset: $asset" >&2; return 1 ;;
    esac
  done < <(find "$directory" -maxdepth 1 -type f -print0)
  test "$(find "$directory" -maxdepth 1 -type f | wc -l)" -eq 2 || {
    echo 'Release must contain exactly two assets' >&2
    return 1
  }
}

validate_release_notes() {
  local notes=$1
  test -s "$notes" || { echo 'Release notes file is missing' >&2; return 1; }
  grep -Fq '## 本次更新' "$notes" || { echo 'Release notes must contain a 本次更新 section' >&2; return 1; }
  grep -Fq '## 快捷下载' "$notes" || { echo 'Release notes must contain a 快捷下载 section' >&2; return 1; }
  grep -Fq "releases/download/$TAG/$apk_asset" "$notes" || {
    echo 'Release notes must contain a direct Android APK download link' >&2
    return 1
  }
  grep -Fq "releases/download/$TAG/$ipa_asset" "$notes" || {
    echo 'Release notes must contain a direct iOS IPA download link' >&2
    return 1
  }
}

asset_hashes_json() {
  local directory=$1 asset hash result='{}'
  for asset in "${assets[@]}"; do
    hash=$(sha256sum "$directory/$asset" | awk '{print $1}')
    result=$(jq -c --arg name "$asset" --arg hash "$hash" '. + {($name): $hash}' <<<"$result")
  done
  printf '%s\n' "$result"
}

validate_asset_hashes() {
  local directory=$1 metadata_file=$2 asset expected actual
  for asset in "${assets[@]}"; do
    expected=$(jq -er --arg name "$asset" '.assets[$name]' "$metadata_file")
    actual=$(sha256sum "$directory/$asset" | awk '{print $1}')
    test "$actual" = "$expected" || {
      echo "Release asset hash mismatch: $asset" >&2
      return 1
    }
  done
}

metadata_from_body() {
  local body_file=$1 metadata
  metadata=$(sed -n 's/^<!-- hongshu-release-metadata \(.*\) -->$/\1/p' "$body_file")
  test -n "$metadata" || { echo 'Release metadata journal is missing' >&2; return 1; }
  printf '%s\n' "$metadata" | jq -e . > "$state/metadata.json"
  jq -e --arg sha "$RELEASE_SHA" --arg image "$image" --arg version "$VERSION" \
    --arg apk "$apk_asset" --arg ipa "$ipa_asset" \
    '.sha==$sha and .image==$image and .version==$version and (.digest|test("^sha256:[0-9a-f]{64}$")) and
     (.assets|type=="object") and (.assets|length==2) and
     (.assets[$apk]|type=="string") and (.assets[$ipa]|type=="string")' \
    "$state/metadata.json" >/dev/null
}

# GitHub Packages exposes the immutable manifest digest and its tags through the
# GitHub API. This works for private GHCR packages too, while registry inspection
# cannot reliably distinguish a missing private tag from an authorization error.
inspect() {
  local reference=$1 filter output
  if [[ "$reference" == *@sha256:* ]]; then
    local digest=${reference##*@}
    filter=".[] | select(.name == \"$digest\") | .name"
  else
    local tag=${reference##*:}
    filter=".[] | select((.metadata.container.tags // []) | index(\"$tag\")) | .name"
  fi
  if ! output=$(gh api --paginate "/users/$RELEASE_OWNER/packages/container/$package/versions" --jq "$filter" 2>"$state/inspect-error"); then
    echo 'GitHub Packages inspection unavailable; refusing to infer tag state' >&2
    cat "$state/inspect-error" >&2
    return 1
  fi
  if [[ -n "$output" ]]; then
    printf '%s\n' "$output" | head -n 1
  else
    printf 'absent\n'
  fi
}

if gh release view "$TAG" --json isDraft --jq '.isDraft' > "$state/draft" 2>"$state/release-error"; then
  test "$(cat "$state/draft")" = true || { echo 'Published release is immutable' >&2; exit 1; }
  gh release view "$TAG" --json body --jq '.body' > "$state/body"
  validate_release_notes "$state/body"
  metadata_from_body "$state/body"
  release="$state/recovered"
  rm -rf "$release"
  mkdir -p "$release"
  gh release download "$TAG" --dir "$release"
  validate_asset_set "$release"
  validate_asset_hashes "$release" "$state/metadata.json"
  digest=$(jq -r '.digest' "$state/metadata.json")
  test "$(inspect "$image@$digest")" = "$digest"
else
  grep -Eqi 'release not found|HTTP 404' "$state/release-error" || { echo 'Release lookup unavailable; refusing publication' >&2; exit 1; }
  validate_asset_set "$release"
  validate_release_notes "$release_notes"
  existing_digest=absent
  existing_count=0
  for tag in "$VERSION" "$TAG"; do
    existing=$(inspect "$image:$tag")
    if [[ "$existing" != absent ]]; then
      existing_count=$((existing_count + 1))
      if [[ "${GITHUB_EVENT_NAME:-}" != workflow_dispatch ]]; then
        echo 'Existing tag without a recoverable draft; manual reconciliation required' >&2
        exit 1
      fi
      if [[ "$existing_digest" != absent && "$existing_digest" != "$existing" ]]; then
        echo 'Version tags have conflicting existing digests; refusing reconciliation' >&2
        exit 1
      fi
      existing_digest=$existing
    fi
  done
  if [[ "$existing_digest" != absent && "$existing_count" -ne 2 ]]; then
    echo 'Partial unjournaled version tags require manual reconciliation' >&2
    exit 1
  fi
  if [[ -n "${RELEASE_IMAGE_DIGEST:-}" ]]; then
    built_digest=$RELEASE_IMAGE_DIGEST
    [[ "$built_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      echo 'RELEASE_IMAGE_DIGEST is not a sha256 digest' >&2
      exit 1
    }
  else
    staging="$image:staging-${RELEASE_SHA}-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
    docker buildx build --push --platform "${HONGSHU_PLATFORMS:-linux/amd64,linux/arm64}" -t "$staging" --metadata-file "$state/image.json" .
    built_digest=$(jq -er '."containerimage.digest"' "$state/image.json")
    [[ "$built_digest" =~ ^sha256:[0-9a-f]{64}$ ]]
  fi
  digest=$built_digest
  if [[ "$existing_digest" != absent ]]; then
    digest=$existing_digest
    test "$(inspect "$image@$digest")" = "$digest"
  fi
  for tag in "$VERSION" "$TAG"; do
    existing=$(inspect "$image:$tag")
    if [[ "$existing" != absent && "$existing" != "$digest" ]]; then
      echo 'Version tag has another digest; refusing to overwrite' >&2
      exit 1
    fi
  done
  asset_hashes=$(asset_hashes_json "$release")
  jq -n --arg sha "$RELEASE_SHA" --arg image "$image" --arg version "$VERSION" --arg digest "$digest" --argjson assets "$asset_hashes" \
    '{sha:$sha,image:$image,version:$version,digest:$digest,assets:$assets}' > "$state/metadata.json"
  {
    cat "$release_notes"
    printf '\n\n<!-- hongshu-release-metadata %s -->\n' "$(jq -c . "$state/metadata.json")"
  } > "$state/release-notes.md"
  args=("$TAG" "$release/$apk_asset" "$release/$ipa_asset" --verify-tag --draft --title "Hongshu $TAG" --notes-file "$state/release-notes.md")
  if [[ "$IS_PRERELEASE" == true ]]; then args+=(--prerelease); fi
  gh release create "${args[@]}"
fi
for tag in "$VERSION" "$TAG"; do
  existing=$(inspect "$image:$tag")
  if [[ "$existing" == absent ]]; then
    docker buildx imagetools create --prefer-index=false -t "$image:$tag" "$image@$digest"
  elif [[ "$existing" != "$digest" ]]; then
    echo 'Version tag has another digest; refusing to overwrite' >&2
    exit 1
  fi
  test "$(inspect "$image:$tag")" = "$digest"
done
latest_before=''
if [[ "$IS_PRERELEASE" == false ]]; then
  if gh release view --json tagName --jq '.tagName' > "$state/latest-before" 2>"$state/latest-error"; then
    latest_before=$(cat "$state/latest-before")
  else
    grep -Eqi 'release not found|HTTP 404|no releases' "$state/latest-error" || {
      echo 'Latest release lookup unavailable; refusing to infer latest tag state' >&2
      exit 1
    }
  fi
fi
gh release edit "$TAG" --draft=false
if [[ "$IS_PRERELEASE" == false ]]; then
  if [[ -z "$latest_before" ]] || bash scripts/compare-semver.sh "$VERSION" "$latest_before"; then
    docker buildx imagetools create --prefer-index=false -t "$image:latest" "$image@$digest"
  else
    echo "Keeping latest at newer/equal release $latest_before; candidate is $VERSION"
  fi
fi
