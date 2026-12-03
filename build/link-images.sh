#!/bin/bash

# Usage: link-images.sh OUTPUT_DIR ORIGINALS
#
# The built site in OUTPUT_DIR contains a copy of every original image. Replace each copy with a
# symlink into ORIGINALS, whose store path changes only when the images do, so that a change to the
# rest of the site doesn't mean shipping every image again.
#
# This has to happen after Hugo has run: Hugo silently drops symlinks from static/, and its
# readDir (used by the foldergallery shortcode) doesn't look inside symlinked directories.

set -eu

output="$1"
originals="$2"

while IFS= read -r target || [[ -n $target ]]; do
  if [ -z "$target" ]; then
    continue
  fi
  name=$(basename "$target")
  # Hugo copies static/X to X.
  dest="$output/${target#static/}"
  while IFS= read -r -d '' file; do
    relative="${file#"$originals/$name/"}"
    # Fails if the copy is missing, too.
    if ! cmp -s "$file" "$dest/$relative"; then
      echo "$dest/$relative is missing or differs from $file" >&2
      exit 1
    fi
    ln -sf "$file" "$dest/$relative"
  done < <(find "$originals/$name" -type f -print0)
done <"$originals/image-targets.txt"

broken=$(find "$output" -xtype l)
if [ -n "$broken" ]; then
  echo "Broken symlinks: $broken" >&2
  exit 1
fi
