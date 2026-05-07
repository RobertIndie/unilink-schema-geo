#!/usr/bin/env bash

set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 <cluster-schema-registry-url> <output-yaml-file> [token]" >&2
  echo "Example: $0 \"\$CLUSTER_A\" cluster-a-schemas.yaml \"\$TOKEN\"" >&2
  exit 1
fi

CLUSTER_URL="${1%/}"
OUTPUT_FILE="$2"
TOKEN="${3:-${TOKEN:-}}"

if ! command -v jq >/dev/null 2>&1; then
  echo "jq is required" >&2
  exit 1
fi

AUTH_ARGS=()
if [[ -n "$TOKEN" ]]; then
  AUTH_ARGS=(-H "Authorization: Bearer $TOKEN")
fi

curl_json() {
  curl -fsS "${AUTH_ARGS[@]}" "$1"
}

canonical_schema() {
  local raw="$1"
  if jq -e . >/dev/null 2>&1 <<<"$raw"; then
    jq -S . <<<"$raw"
  else
    printf '%s\n' "$raw"
  fi
}

yaml_quote() {
  jq -Rn --arg v "$1" '$v'
}

yaml_indent() {
  sed 's/^/      /'
}

tmp_items="$(mktemp)"
tmp_subjects="$(mktemp)"
tmp_active_subjects="$(mktemp)"
tmp_entries="$(mktemp)"
trap 'rm -f "$tmp_items" "$tmp_subjects" "$tmp_active_subjects" "$tmp_entries"' EXIT

curl_json "$CLUSTER_URL/subjects?deleted=true" \
  | jq -r '.[]' \
  | LC_ALL=C sort >"$tmp_subjects"

curl_json "$CLUSTER_URL/subjects" \
  | jq -r '.[]' \
  | LC_ALL=C sort >"$tmp_active_subjects"

{
  printf 'cluster: %s\n' "$(yaml_quote "$CLUSTER_URL")"
  printf 'generated_at_utc: %s\n' "$(yaml_quote "$(env TZ=UTC date '+%Y-%m-%dT%H:%M:%SZ')")"
  printf 'includes_deleted: true\n'
  printf 'subjects:\n'
  while IFS= read -r subject; do
    printf '  - %s\n' "$(yaml_quote "$subject")"
  done <"$tmp_subjects"
} >"$OUTPUT_FILE"

if [[ ! -s "$tmp_subjects" ]]; then
  {
    printf 'entries: []\n'
    printf 'schema_id_mapping: []\n'
  } >>"$OUTPUT_FILE"
  printf 'Wrote %s\n' "$OUTPUT_FILE"
  exit 0
fi

printf 'entries:\n' >>"$OUTPUT_FILE"

while IFS= read -r subject; do
  versions_json="$(curl_json "$CLUSTER_URL/subjects/$subject/versions?deleted=true")"
  active_versions_json='[]'

  if grep -Fxq "$subject" "$tmp_active_subjects"; then
    active_versions_json="$(curl_json "$CLUSTER_URL/subjects/$subject/versions")"
  fi

  while IFS= read -r version; do
    version_json="$(curl_json "$CLUSTER_URL/subjects/$subject/versions/$version?deleted=true")"

    schema_id="$(jq -r '.id' <<<"$version_json")"
    schema_type="$(jq -r '.schemaType // "AVRO"' <<<"$version_json")"
    if jq -e --argjson version "$version" 'index($version) != null' <<<"$active_versions_json" >/dev/null 2>&1; then
      deleted=false
    else
      deleted=true
    fi
    references="$(jq -c '(.references // []) | sort_by(.name, .subject, .version)' <<<"$version_json")"
    schema="$(jq -r '.schema' <<<"$version_json")"
    schema_canonical="$(canonical_schema "$schema")"

    {
      printf '  - subject: %s\n' "$(yaml_quote "$subject")"
      printf '    version: %s\n' "$version"
      printf '    schema_id: %s\n' "$schema_id"
      printf '    schema_type: %s\n' "$(yaml_quote "$schema_type")"
      printf '    deleted: %s\n' "$deleted"
      printf '    references:\n'
      jq -r '
        (.references // [])
        | sort_by(.name, .subject, .version)
        | .[]
        | "      - name: " + (.name | @json) + "\n" +
          "        subject: " + (.subject | @json) + "\n" +
          "        version: " + (.version | tostring)
      ' <<<"$version_json"
      printf '    schema: |\n'
      printf '%s\n' "$schema_canonical" | yaml_indent
    } >>"$tmp_entries"

    jq -nc \
      --arg id "$schema_id" \
      --arg subject "$subject" \
      --arg version "$version" \
      '{id: ($id | tonumber), subject: $subject, version: ($version | tonumber)}' \
      >>"$tmp_items"
  done < <(jq -r '.[]' <<<"$versions_json" | sort -n)
done <"$tmp_subjects"

cat "$tmp_entries" >>"$OUTPUT_FILE"

printf 'schema_id_mapping:\n' >>"$OUTPUT_FILE"
while IFS= read -r mapping; do
  schema_id="$(jq -r '.id' <<<"$mapping")"
  printf '  - schema_id: %s\n' "$schema_id" >>"$OUTPUT_FILE"
  printf '    refs:\n' >>"$OUTPUT_FILE"
  while IFS= read -r ref; do
    ref_subject="$(jq -r '.subject' <<<"$ref")"
    ref_version="$(jq -r '.version' <<<"$ref")"
    printf '      - subject: %s\n' "$(yaml_quote "$ref_subject")" >>"$OUTPUT_FILE"
    printf '        version: %s\n' "$ref_version" >>"$OUTPUT_FILE"
  done < <(jq -c '.refs[]' <<<"$mapping")
done < <(
  jq -s '
    sort_by(.id, .subject, .version)
    | group_by(.id)
    | map({
        id: .[0].id,
        refs: (map({subject, version}) | sort_by(.subject, .version))
      })
    | .[]
  ' "$tmp_items" | jq -c '.'
)

printf 'Wrote %s\n' "$OUTPUT_FILE"
