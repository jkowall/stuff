#!/bin/bash
#
# Prepare videos and photos in a directory for Instagram (macOS twin of instagram.ps1)
#
# Scans a directory (non-recursive) for .mp4 videos and .png/.jpg/.jpeg photos and
# writes Instagram-ready versions into an "instagram" subfolder. Sources are untouched.
# Videos become 1080x1350 padded, 30fps, H.264/AAC. Photos keep their aspect ratio
# (no crop, no bars) with the long edge capped, saved as JPEG.
#
# Usage: instagram.sh [DIRECTORY] [--photo-long-edge PX] [--photo-quality N] [--ffmpeg PATH]
#
#   DIRECTORY           Folder with the source files. Prompted for if omitted.
#   --photo-long-edge   Max long edge in pixels. Default 1600.
#   --photo-quality     FFmpeg -q:v, 2 (best) to 31 (worst). Default 2.
#   --ffmpeg            Path to ffmpeg if it is not on PATH.
#
# Differences from the .ps1: photos smaller than the cap are not upscaled, a.png and
# a.jpg get separate outputs (a.png.jpg, a.jpg.jpg), and any failure exits 1.
#
# Runs on the macOS system bash 3.2. Needs ffmpeg (brew install ffmpeg).

set -uo pipefail

DIRECTORY=""
LONG_EDGE=1600
QUALITY=2
FFMPEG="ffmpeg"
VIDEO_FILTER='fps=30,scale=1080:1350:force_original_aspect_ratio=decrease,pad=1080:1350:(ow-iw)/2:(oh-ih)/2:color=black,format=yuv420p'

usage() {
    sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --photo-long-edge|--photo-quality|--ffmpeg)
            [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 1; }
            case "$1" in
                --photo-long-edge) LONG_EDGE="$2" ;;
                --photo-quality) QUALITY="$2" ;;
                --ffmpeg) FFMPEG="$2" ;;
            esac
            shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *) [ -z "$DIRECTORY" ] || { echo "Only one directory is supported; quote paths with spaces." >&2; exit 1; }
            DIRECTORY="$1"; shift ;;
    esac
done

case "$LONG_EDGE$QUALITY" in *[!0-9]*) echo "--photo-long-edge and --photo-quality must be integers" >&2; exit 1 ;; esac
command -v "$FFMPEG" >/dev/null || { echo "ffmpeg not found: $FFMPEG (brew install ffmpeg)" >&2; exit 1; }

if [ -z "$DIRECTORY" ]; then
    read -r -p "Enter the directory containing files to process: " DIRECTORY
fi
[ -d "$DIRECTORY" ] || { echo "The directory does not exist: $DIRECTORY" >&2; exit 1; }
# Absolute path, so a folder name starting with "-" is not read as an option
DIRECTORY="$(cd -- "$DIRECTORY" && pwd)" || exit 1

out_dir="$DIRECTORY/instagram"
mkdir -p -- "$out_dir" || exit 1

partial=""
trap '[ -z "$partial" ] || rm -f -- "$partial"' EXIT
trap 'exit 130' INT TERM
failed=0

# convert INPUT OUTPUT FFMPEG_ARGS...   (writes a temp file, then moves it into place)
convert() {
    local input="$1" output="$2"
    shift 2
    echo "Processing: ${input##*/}"
    partial="$out_dir/.partial.$$.${output##*.}"
    if "$FFMPEG" -nostdin -hide_banner -loglevel warning -y -i "$input" "$@" "$partial" &&
        mv -f -- "$partial" "$output"; then
        echo "  -> $output"
    else
        echo "  FFmpeg failed on ${input##*/}" >&2
        rm -f -- "$partial"
        failed=$((failed + 1))
    fi
    partial=""
}

# Globs skip dotfiles, including the ._* files macOS leaves on exFAT and SMB volumes
shopt -s nullglob nocaseglob
videos=("$DIRECTORY"/*.mp4)
photos=("$DIRECTORY"/*.png "$DIRECTORY"/*.jpg "$DIRECTORY"/*.jpeg)
shopt -u nullglob nocaseglob

echo "Found ${#videos[@]} video(s)."
for file in ${videos[@]+"${videos[@]}"}; do
    name="${file##*/}"
    # -crf sets quality and -maxrate caps it; libx264 ignores -b:v when -crf is set
    convert "$file" "$out_dir/${name%.*}.ig.mp4" \
        -vf "$VIDEO_FILTER" -c:v libx264 -preset slow -crf 18 -maxrate 5000k -bufsize 5000k \
        -c:a aac -b:a 192k -ar 44100 -movflags +faststart
done

echo "Found ${#photos[@]} photo(s)."
for file in ${photos[@]+"${photos[@]}"}; do
    name="${file##*/}"
    stem="${name%.*}"
    output="$out_dir/$stem.jpg"
    same_stem=0
    for ext in png jpg jpeg; do
        [ ! -e "$DIRECTORY/$stem.$ext" ] || same_stem=$((same_stem + 1))
    done
    [ "$same_stem" -le 1 ] || output="$out_dir/$name.jpg"
    convert "$file" "$output" \
        -vf "scale=w='min($LONG_EDGE,iw)':h='min($LONG_EDGE,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2" \
        -q:v "$QUALITY" -pix_fmt yuvj420p -frames:v 1 -update 1
done

echo "--------------------------------------------------"
echo "Done, $failed failed. Instagram-ready files are in: $out_dir"
[ "$failed" -eq 0 ]
