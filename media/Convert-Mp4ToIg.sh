#!/bin/bash
#
# Batch convert MP4 files for Instagram (macOS twin of Convert-Mp4ToIg.ps1)
#
# Recursively finds .mp4 files under the current directory, writes a 1080x1350
# padded copy as <name>.ig.mp4, then renames the source to <name>.orig.mp4.
# Files already named .ig.mp4 or .orig.mp4 are skipped, so reruns are safe.
#
# Usage: Convert-Mp4ToIg.sh [--ffmpeg PATH]
#
# Differences from the .ps1: forces yuv420p, never overwrites an existing .orig.mp4,
# removes partial output on failure, and exits 1 if any file failed.
# Skips ._* files and the inside of Photos, iMovie, and Final Cut libraries.
#
# Runs on the macOS system bash 3.2. Needs ffmpeg (brew install ffmpeg).

set -uo pipefail

FFMPEG="ffmpeg"
VIDEO_FILTER='fps=30,scale=1080:1350:force_original_aspect_ratio=decrease,pad=1080:1350:(ow-iw)/2:(oh-ih)/2:color=black,format=yuv420p'

usage() {
    sed -n '3,15p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --ffmpeg) [ $# -ge 2 ] || { usage >&2; exit 1; }; FFMPEG="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
    esac
done

command -v "$FFMPEG" >/dev/null || { echo "ffmpeg not found: $FFMPEG (brew install ffmpeg)" >&2; exit 1; }

partial=""
trap '[ -z "$partial" ] || rm -f -- "$partial"' EXIT
trap 'exit 130' INT TERM

# Collect the list first so files renamed or created during the run are not picked up
files=()
while IFS= read -r -d '' file; do
    files+=("$file")
done < <(find "$PWD" \
    -type d \( -iname '*.photoslibrary' -o -iname '*.imovielibrary' -o -iname '*.fcpbundle' \) -prune -o \
    -type f -iname '*.mp4' ! -iname '*.orig.mp4' ! -iname '*.ig.mp4' ! -name '._*' -print0)

if [ "${#files[@]}" -eq 0 ]; then
    echo "No .mp4 files found to process in $PWD and subdirectories."
    exit 0
fi
echo "Found ${#files[@]} .mp4 file(s) to process."

failed=0
for file in "${files[@]}"; do
    base="${file%.*}"
    output="$base.ig.mp4"
    original="$base.orig.mp4"
    echo "--------------------------------------------------"
    echo "Processing: $file"

    if [ -e "$original" ]; then
        echo "Skipped: $original already exists; move it or rename the new file." >&2
        failed=$((failed + 1))
        continue
    fi

    # The .ig.mp4 suffix keeps a leftover partial from being treated as a source
    partial="$base.partial.ig.mp4"
    if "$FFMPEG" -nostdin -hide_banner -loglevel warning -stats -y -i "$file" \
        -c:v libx264 -b:v 3500k -maxrate 5000k -bufsize 5000k -vf "$VIDEO_FILTER" \
        -c:a aac -b:a 128k -ar 44100 -movflags +faststart "$partial" &&
        mv -f -- "$partial" "$output" && mv -n -- "$file" "$original"; then
        echo "  -> $output"
        echo "  Original renamed to $original"
    else
        echo "Failed to convert $file" >&2
        rm -f -- "$partial"
        failed=$((failed + 1))
    fi
    partial=""
done

echo "--------------------------------------------------"
echo "Batch processing finished: $((${#files[@]} - failed)) converted, $failed failed or skipped."
[ "$failed" -eq 0 ]
