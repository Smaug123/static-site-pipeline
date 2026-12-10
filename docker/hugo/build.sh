#!/bin/sh

# Hugo leaves out posts dated after "now", so that's the clock given, such as
# 2026-12-11T00:00:00Z, rather than the time the build happens to run.
SOURCE_DIR=$(readlink -f "$1")
OUTPUT_DIR=$(readlink -f "$2")
CLOCK=$3

if [ -z "$CLOCK" ]; then
  echo "usage: $0 SOURCE_DIR OUTPUT_DIR CLOCK" >&2
  exit 2
fi

rm -rf "${OUTPUT_DIR:?}/*" &&
  hugo --minify --clock "$CLOCK" --source "$SOURCE_DIR" --destination "$OUTPUT_DIR"
