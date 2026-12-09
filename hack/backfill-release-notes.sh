#!/bin/bash

# Copyright 2026 The Kubernetes Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Copies the entries of the retired CHANGELOG.md into the GitHub releases of
# the matching version tags, only where a release lacks release notes.
#
# For every version in CHANGELOG.md (as of CHANGELOG_REV):
#   - no tag:                 reported, skipped.
#   - no release:             a release is created on the existing tag, with
#                             the version's entries as its notes.
#   - release without notes:  the entries are added to its body (a
#                             "**CHANGELOG**: TODO" placeholder is replaced).
#   - release with notes:     left alone. A release counts as having notes when
#                             its body has at least one list item.
#
# Dry run by default: prints the diff of every release it would change.
# Pass --apply to make the changes. Needs git and an authenticated gh.
#
# Usage: hack/backfill-release-notes.sh [--apply]
#
# Environment:
#   REPO            GitHub repository (default kubernetes/node-problem-detector)
#   CHANGELOG_REV   commit holding the last full CHANGELOG.md

set -euo pipefail

REPO="${REPO:-kubernetes/node-problem-detector}"
CHANGELOG_REV="${CHANGELOG_REV:-a5fd95c9827e70a24eb56d5fd0cde5d741e793e9}"
APPLY=0

case "${1:-}" in
  "") ;;
  --apply) APPLY=1 ;;
  *) echo "usage: $0 [--apply]" >&2; exit 2 ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

git show "${CHANGELOG_REV}:CHANGELOG.md" > "${work}/CHANGELOG.md"

# Split the file into one <version>.md per released version, holding the lines
# under its "## [x.y.z] - date" heading, and list the versions newest first.
awk -v dir="${work}" '
  /^## / {
    out = ""
    if (match($0, /[0-9]+\.[0-9]+\.[0-9]+/)) {
      v = substr($0, RSTART, RLENGTH)
      out = dir "/" v ".md"
      print v > (dir "/versions")
    }
    next
  }
  /^\[[^]]+\]: / { out = ""; next }
  out != "" { print > out }
' "${work}/CHANGELOG.md"

# Trim leading and trailing blank lines.
trim() {
  awk 'NF { started = 1 } started { lines[++n] = $0 } END {
    while (n > 0 && lines[n] ~ /^[[:space:]]*$/) n--
    for (i = 1; i <= n; i++) print lines[i]
  }'
}

mapfile -t versions < "${work}/versions"
changed=0

for i in "${!versions[@]}"; do
  v="${versions[$i]}"
  tag="v${v}"
  prev=""
  if (( i + 1 < ${#versions[@]} )); then
    prev="v${versions[$((i + 1))]}"
  fi
  entries="$(trim < "${work}/${v}.md")"

  if ! gh api "repos/${REPO}/git/ref/tags/${tag}" --silent 2>/dev/null; then
    echo "${tag}: no tag, skipped"
    continue
  fi

  old="${work}/${tag}.old"
  new="${work}/${tag}.new"

  if gh release view "${tag}" -R "${REPO}" --json body -q .body > "${old}" 2>/dev/null; then
    action=edit; done_word=edited
    tr -d '\r' < "${old}" > "${old}.lf" && mv "${old}.lf" "${old}"
    if grep -qE '^[[:space:]]*[*-] ' "${old}"; then
      echo "${tag}: release has notes, left alone"
      continue
    fi
    if grep -q '^\*\*CHANGELOG\*\*: *TODO' "${old}"; then
      ENTRIES="${entries}" awk '
        /^\*\*CHANGELOG\*\*: *TODO/ { print "**CHANGELOG**:"; print ""; print ENVIRON["ENTRIES"]; next }
        { print }
      ' "${old}" > "${new}"
    else
      { trim < "${old}"; printf '\n\n**CHANGELOG**:\n\n%s\n' "${entries}"; } > "${new}"
    fi
  else
    action=create; done_word=created
    : > "${old}"
    {
      if [[ -n "${prev}" ]]; then
        printf '**Changes**: https://github.com/%s/compare/%s...%s\n\n' "${REPO}" "${prev}" "${tag}"
      fi
      printf '**CHANGELOG**:\n\n%s\n' "${entries}"
    } > "${new}"
  fi

  echo "${tag}: release would be ${done_word}:"
  diff -u --label "${tag} (current)" --label "${tag} (new)" "${old}" "${new}" || true
  echo
  changed=$((changed + 1))

  if (( APPLY )); then
    if [[ "${action}" == create ]]; then
      gh release create "${tag}" -R "${REPO}" --verify-tag --latest=false \
        --title "NPD ${tag} release" --notes-file "${new}"
    else
      gh release edit "${tag}" -R "${REPO}" --notes-file "${new}"
    fi
    echo "${tag}: release ${done_word}"
  fi
done

if (( changed > 0 && ! APPLY )); then
  echo "Dry run: ${changed} release(s) would change. Rerun with --apply to change them."
fi
