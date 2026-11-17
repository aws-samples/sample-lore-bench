#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Sparse-sync inner step for run-point.sh — kept separate so the whole thing is timed as
# one unit by `timed`. Mechanism (lore ≥ v0.10.1):
#   * `lore clone --view <file>` clones through a client-side view filter, so only the
#     paths the view admits are materialized — and only their fragments are fetched
#     (system-design.md §12.2/§12.5).
#   * The view file is gitignore-style: exclude everything (`*`), then re-include each
#     wanted path (`!<path>`). Matching is case-insensitive; a path-form inclusion also
#     re-opens its ancestor directories so the walk reaches it (lore-revision/src/filter.rs).
# The v0.8.6 sweep results measured sparse sync with another mechanism (`clone --bare` +
# `revision sync --reset --root-file`); timings from the two mechanisms are not comparable.
# Exit 9 = mechanism unsupported, so the harness records "sparse unsupported" rather
# than a bogus timing.
set -euo pipefail
URL=$1 DEST=$2 PATHS=$3
cd "$DEST"
VIEW=$DEST/view.txt
{
  echo '*'
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    # literal path: escape glob metacharacters, and a leading '!' so it is not a negation
    printf '!%s\n' "$(sed -e 's/[][*?\\]/\\&/g' -e 's/^!/\\!/' <<< "$p")"
  done < "$PATHS"
} > "$VIEW"
lore clone --view "$VIEW" "$URL" w 2>/tmp/sparse-clone.err || { cat /tmp/sparse-clone.err >&2; exit 9; }
