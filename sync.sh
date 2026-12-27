#!/usr/bin/env bash
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -f "$tmp/source" "$tmp/target"; rmdir "$tmp"' EXIT
synced=0 skipped=0 failed=0

sync_image() {
    local image=$1 platform="" ref target digest actual
    local -a mode=(--all)
    if [[ ! $image =~ ^[a-z0-9][a-zA-Z0-9._:/-]*$ ]]; then echo "Invalid image reference" >&2; return 1; fi
    case "$#:${2:-}" in
        1:) ;;
        2:--platform=*) platform=${2#*=} ;;
        3:--platform) platform=$3 ;;
        *) echo "Invalid options for $image" >&2; return 1 ;;
    esac
    if [[ $# -gt 1 && ! $platform =~ ^[a-z0-9]+/[a-z0-9_]+(/[a-z0-9]+)?$ ]]; then
        echo "Invalid platform for $image" >&2
        return 1
    fi

    local name=${image##*/} org=${image%/*}
    if [[ $org != "$image" ]]; then name="${org//[:\/]/_}_$name"; fi
    target="$ALIYUN_REGISTRY/$ALIYUN_NAME_SPACE/$name"
    skopeo inspect --raw "docker://$image" > "$tmp/source" || return 1
    digest=$(skopeo manifest-digest "$tmp/source") || return 1
    if [[ -z $platform ]]; then
        # ACR rejects some BuildKit attestations. Keep every runnable platform.
        local single
        single=$(jq -r '
            select((.manifests | length) > 1) |
            [.manifests[] | select(.annotations["vnd.docker.reference.type"] != "attestation-manifest")] |
            select(length == 1) | .[0] |
            select(.platform.os and .platform.architecture and
                   .platform.os != "unknown" and .platform.architecture != "unknown") |
            .digest // empty
        ' "$tmp/source") || return 1
        if [[ -n $single ]]; then
            mode=()
            digest=$single
        fi
    else
        mode=()
        if jq -e '.manifests' "$tmp/source" >/dev/null; then
            digest=$(jq -er --arg platform "$platform" '
                [.manifests[] | select(.platform |
                    (.os + "/" + .architecture == $platform or
                     .os + "/" + .architecture + "/" + .variant == $platform)) | .digest]
                | if length == 1 then .[0] else error("Missing or ambiguous platform: " + $platform) end
            ' "$tmp/source") || return 1
        else
            skopeo inspect --config "docker://$image" | jq -e --arg platform "$platform" '
                .os + "/" + .architecture == $platform or
                .os + "/" + .architecture + "/" + .variant == $platform
            ' >/dev/null || return 1
        fi
    fi

    if skopeo inspect --raw "docker://$target" > "$tmp/target" 2>/dev/null &&
        [[ $(skopeo manifest-digest "$tmp/target") == "$digest" ]]; then
        echo "Unchanged: $image"
        skipped=$((skipped+1))
        return 0
    fi
    # Copy the exact manifest inspected above, even if the source tag moves.
    ref=$image
    if [[ ${ref##*/} == *:* ]]; then ref=${ref%:*}; fi
    skopeo copy --retry-times 3 --preserve-digests "${mode[@]}" \
        "docker://$ref@$digest" "docker://$target" >&2 || return 1
    skopeo inspect --raw "docker://$target" > "$tmp/target" || return 1
    actual=$(skopeo manifest-digest "$tmp/target") || return 1
    if [[ $actual != "$digest" ]]; then
        echo "Digest mismatch for $image: $actual != $digest" >&2
        return 1
    fi
    echo "Verified: $image $digest"
    synced=$((synced+1))
}

while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    read -ra fields <<< "${line%%#*}"
    if (( ${#fields[@]} == 0 )); then continue; fi
    if ! sync_image "${fields[@]}"; then
        echo "Failed: ${fields[0]}"
        failed=$((failed+1))
    fi
done < images.txt

echo "Synced: $synced | Unchanged: $skipped | Failed: $failed"
(( failed == 0 ))
