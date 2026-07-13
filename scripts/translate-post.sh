#!/usr/bin/env bash

set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'usage: %s content/posts/<slug>.md\n' "$0" >&2
  exit 2
fi

source=$1
case $source in
  *.en.md)
    printf 'translate: source must be the Chinese .md file, not an .en.md file\n' >&2
    exit 2
    ;;
  *.md) ;;
  *)
    printf 'translate: source must end in .md\n' >&2
    exit 2
    ;;
esac

if [[ ! -f $source ]]; then
  printf 'translate: source does not exist: %s\n' "$source" >&2
  exit 2
fi

destination="${source%.md}.en.md"
if [[ -e $destination && ${FORCE:-} != 1 ]]; then
  printf 'translate: destination exists: %s (use FORCE=1 to replace it)\n' "$destination" >&2
  exit 2
fi

kimi_bin=${KIMI_BIN:-kimi}
kimi_model=${KIMI_MODEL:-kimi-code/kimi-for-coding}
if ! command -v "$kimi_bin" >/dev/null 2>&1; then
  printf 'translate: Kimi executable not found: %s\n' "$kimi_bin" >&2
  exit 2
fi

source_sha=$(sha256sum "$source" | awk '{print $1}')
source_dir=$(dirname "$source")
source_name=$(basename "$source")
stage_dir=$(mktemp -d "$source_dir/.translation.XXXXXX")
stage_file="$stage_dir/${source_name%.md}.en.md"
cleanup() {
  local status=$?

  if [[ $status -ne 0 && ${KEEP_STAGE:-} == 1 ]]; then
    printf 'translate: retained failed artifact at %s\n' "$stage_dir" >&2
  else
    rm -rf "$stage_dir"
  fi

  return "$status"
}
trap cleanup EXIT

prompt=$(cat <<EOF
Perform one narrowly scoped translation task in this Hugo blog repository.

Source: $source
Destination: $stage_file

Read the source in full, then write the complete English translation to the exact destination path. Do not modify, create, rename, or delete any other repository file. Do not access the web.

Translate all Simplified Chinese prose into precise, natural English. This is a technical article: preserve uncertainty and qualifications exactly. Keep every YAML front-matter key and all non-prose values unchanged; translate only human-language values such as title, summary, tags, and categories. Preserve every numeric value, unit, date, model, algorithm, product name, proper name, citation marker, footnote definition, URL, Markdown link target, heading hierarchy, list structure, blockquote, horizontal rule, inline code, equation, and blank line. Preserve every fenced code block byte-for-byte. Do not add, omit, reinterpret, or fact-check claims.

Write only the translated Markdown document to the destination. Before finishing, reread it and verify that the source is unchanged.
EOF
)

"$kimi_bin" -m "$kimi_model" -p "$prompt"

for _ in {1..15}; do
  [[ -s $stage_file ]] && break
  sleep 1
done
if [[ ! -s $stage_file ]]; then
  printf 'translate: Kimi did not create a translation artifact\n' >&2
  exit 1
fi

if [[ $(sha256sum "$source" | awk '{print $1}') != "$source_sha" ]]; then
  printf 'translate: Kimi modified the source; refusing to publish the artifact\n' >&2
  exit 1
fi

"$(dirname "$0")/check-i18n.sh" --pair "$source" "$stage_file"
mv -f "$stage_file" "$destination"
chmod 644 "$destination"

printf 'translate: wrote %s\n' "$destination"
