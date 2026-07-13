#!/usr/bin/env bash

set -euo pipefail

failures=0

fail() {
  printf 'check-i18n: %s\n' "$*" >&2
  failures=1
}

front_matter_keys() {
  awk '
    NR == 1 { if ($0 != "---") exit 1; in_front_matter = 1; next }
    in_front_matter && $0 == "---" { exit }
    in_front_matter && /^[A-Za-z][A-Za-z0-9_-]*:/ {
      sub(/:.*/, "")
      print
    }
  ' "$1"
}

front_matter_value() {
  local file=$1
  local key=$2

  awk -v key="$key" '
    NR == 1 { in_front_matter = ($0 == "---"); next }
    in_front_matter && $0 == "---" { exit }
    in_front_matter && index($0, key ":") == 1 { print; exit }
  ' "$file"
}

fenced_code() {
  awk '
    /^```/ { in_code = !in_code; print; next }
    in_code { print }
  ' "$1"
}

sorted_urls() {
  grep -Eo 'https?://[^ )]+' "$1" 2>/dev/null | sort -u || true
}

sorted_footnotes() {
  grep -Eo '\[\^[^]]+\]' "$1" 2>/dev/null | sort -u || true
}

check_pair() {
  local source=$1
  local translation=$2
  local source_keys translation_keys source_headings translation_headings
  local key

  if [[ ! -f "$source" ]]; then
    fail "missing Chinese source for $translation: $source"
    return
  fi
  if [[ ! -f "$translation" ]]; then
    fail "missing translation: $translation"
    return
  fi

  source_keys=$(front_matter_keys "$source" || true)
  translation_keys=$(front_matter_keys "$translation" || true)
  if [[ -z "$source_keys" || -z "$translation_keys" ]]; then
    fail "invalid YAML front matter in $translation"
  elif ! diff -u <(printf '%s\n' "$source_keys") <(printf '%s\n' "$translation_keys") >/dev/null; then
    fail "front-matter keys differ: $translation"
  fi

  for key in date draft math toc; do
    if [[ $(front_matter_value "$source" "$key") != $(front_matter_value "$translation" "$key") ]]; then
      fail "invariant front-matter field '$key' differs: $translation"
    fi
  done

  if ! diff -u <(fenced_code "$source") <(fenced_code "$translation") >/dev/null; then
    fail "fenced code blocks differ: $translation"
  fi
  if ! diff -u <(sorted_urls "$source") <(sorted_urls "$translation") >/dev/null; then
    fail "URLs differ: $translation"
  fi
  if ! diff -u <(sorted_footnotes "$source") <(sorted_footnotes "$translation") >/dev/null; then
    fail "footnote markers differ: $translation"
  fi

  source_headings=$(grep -Ec '^#{1,6} ' "$source" || true)
  translation_headings=$(grep -Ec '^#{1,6} ' "$translation" || true)
  if [[ $source_headings != "$translation_headings" ]]; then
    fail "heading count differs: $translation"
  fi
}

if [[ $# -eq 0 ]]; then
  while IFS= read -r -d '' translation; do
    check_pair "${translation%.en.md}.md" "$translation"
  done < <(find content -type f -name '*.en.md' -print0)
elif [[ $# -eq 1 ]]; then
  translation=$1
  case $translation in
    *.en.md) check_pair "${translation%.en.md}.md" "$translation" ;;
    *)
      printf 'check-i18n: FILE must end in .en.md\n' >&2
      exit 2
      ;;
  esac
elif [[ $# -eq 3 && $1 == "--pair" ]]; then
  check_pair "$2" "$3"
else
  printf 'usage: %s [translation.en.md | --pair source.md translation.en.md]\n' "$0" >&2
  exit 2
fi

if [[ $failures -ne 0 ]]; then
  exit 1
fi

printf 'check-i18n: passed\n'
