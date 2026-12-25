#!/bin/bash
#
# Download audio/video from YouTube, SoundCloud, or Internet Archive
# (macOS twin of download.ps1)
#
# Usage: download.sh URL [--mode mp3|video] [--max-height 1080] [--browser NAME] [--force]
#        download.sh --refresh-cookies [--browser NAME]
#        download.sh --cleanup
#
#   --mode             mp3 or video. YouTube asks if omitted; Internet Archive takes both.
#   --max-height       Cap video resolution. 0 = no cap. Default 1080.
#   --browser          Browser to export YouTube cookies from. Default firefox.
#                      safari needs Full Disk Access; chrome and brave prompt for the Keychain.
#   --force            Overwrite an existing file without asking.
#   --refresh-cookies  Re-export cookies from the browser and exit.
#   --cleanup          List leftover fragments and partials, and offer to delete them.
#
# Folders (override with the environment variable):
#   MEDIA_VIDEO_DIR    YouTube video.             Default ~/Downloads
#   MEDIA_AUDIO_DIR    YouTube MP3 / SoundCloud.  Default ~/Downloads
#   Internet Archive items go to ~/Downloads/<item identifier>.
#
# Differences from the .ps1: only youtube.com cookies are kept, and they live in
# ~/Library/Application Support/media-download (mode 600), outside OneDrive. A video URL
# that carries a playlist (watch?v=...&list=...) downloads only that video.
# SoundCloud playlists and artist pages go in their own subfolder on both.
#
# Runs on the macOS system bash 3.2.
# Needs: brew install yt-dlp ffmpeg; python3 for Internet Archive.

set -uo pipefail

VIDEO_DIR="${MEDIA_VIDEO_DIR:-$HOME/Downloads}"
AUDIO_DIR="${MEDIA_AUDIO_DIR:-$HOME/Downloads}"
STATE_DIR="$HOME/Library/Application Support/media-download"
COOKIES="$STATE_DIR/cookies.txt"
COOKIES_STAMP="$STATE_DIR/cookies.exported"
COOKIE_MAX_AGE_DAYS=14

URL=""
MODE="ask"
MAX_HEIGHT=1080
BROWSER="firefox"
FORCE=0
ACTION="download"

usage() {
    sed -n '3,29p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
    echo "$1" >&2
    exit 1
}

require_tool() {
    command -v "$1" >/dev/null || die "$1 not found on PATH (brew install $1)."
}

confirm() {
    local answer=""
    read -r -p "$1 (y/N) " answer
    case "$answer" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

file_size() {
    /usr/bin/stat -f %z "$1"
}

megabytes() {
    awk -v bytes="$1" 'BEGIN { printf "%.1f MB", bytes / 1048576 }'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --mode|--max-height|--browser)
            [ $# -ge 2 ] || die "$1 needs a value"
            case "$1" in
                --mode) MODE="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" ;;
                --max-height) MAX_HEIGHT="$2" ;;
                --browser) BROWSER="$2" ;;
            esac
            shift 2 ;;
        --force) FORCE=1; shift ;;
        --refresh-cookies) ACTION="cookies"; shift ;;
        --cleanup) ACTION="cleanup"; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) usage >&2; die "Unknown option: $1" ;;
        *) [ -z "$URL" ] || die "Only one URL is supported."; URL="$1"; shift ;;
    esac
done
case "$MODE" in ask|mp3|video) ;; *) die "--mode must be mp3 or video" ;; esac
case "$MAX_HEIGHT" in ''|*[!0-9]*) die "--max-height must be a number" ;; esac
case "$BROWSER" in
    firefox|chrome|safari|brave|edge|chromium|opera|vivaldi) ;;
    *) die "Unsupported browser: $BROWSER" ;;
esac

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/media-download.XXXXXX")" || exit 1
PARTIAL=""
trap 'rm -rf -- "$TMP_DIR"; [ -z "$PARTIAL" ] || rm -f -- "$PARTIAL"' EXIT
trap 'exit 130' INT TERM

# ---- Cookies ----
update_cookies() {
    echo "Exporting YouTube cookies from $BROWSER..."
    yt-dlp --cookies-from-browser "$BROWSER" --cookies "$TMP_DIR/all.txt" --skip-download \
        --no-warnings --playlist-items 0 "https://www.youtube.com/" >/dev/null 2>"$TMP_DIR/cookies.log"
    # yt-dlp exports every site's cookies; keep only YouTube's
    if [ -f "$TMP_DIR/all.txt" ]; then
        { echo "# Netscape HTTP Cookie File"
          awk -F'\t' 'NF >= 7 && $1 ~ /^(#HttpOnly_)?(.*\.)?youtube\.com$/' "$TMP_DIR/all.txt"
        } >"$TMP_DIR/youtube.txt"
        rm -f -- "$TMP_DIR/all.txt"
        if [ "$(wc -l <"$TMP_DIR/youtube.txt")" -gt 1 ]; then
            mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" && chmod 600 "$TMP_DIR/youtube.txt" &&
                mv -f "$TMP_DIR/youtube.txt" "$COOKIES" && touch "$COOKIES_STAMP" || return 1
            echo "Cookies saved to $COOKIES"
            return 0
        fi
    fi
    grep -m 3 'ERROR' "$TMP_DIR/cookies.log" >&2
    echo "Could not export cookies from $BROWSER. Log in to YouTube there, or try another --browser." >&2
    return 1
}

# yt-dlp rewrites the cookie file on every run, so its own mtime cannot show its age
cookies_stale() {
    [ ! -f "$COOKIES" ] || [ ! -f "$COOKIES_STAMP" ] ||
        [ -n "$(find "$COOKIES_STAMP" -mtime +"$COOKIE_MAX_AGE_DAYS")" ]
}

run_ytdlp() {
    if [ -f "$COOKIES" ]; then
        yt-dlp --cookies "$COOKIES" --no-playlist "$@"
    else
        yt-dlp --no-playlist "$@"
    fi
}

update_ytdlp() {
    if command -v brew >/dev/null && brew list --formula yt-dlp >/dev/null 2>&1; then
        brew upgrade yt-dlp
    else
        yt-dlp -U
    fi
}

# ---- Leftovers ----
is_partial() {
    # name.part, name.ytdl, name.part-Frag12, and ffmpeg's name.temp.mp4
    [[ "$1" =~ \.(part|ytdl|temp)$ || "$1" =~ \.part-Frag[0-9]+$ || "$1" =~ \.temp\.[A-Za-z0-9]+$ ]]
}

is_fragment() {
    # name.f137.mp4, name.f251-drc.webm
    [[ "$1" =~ \.f[0-9]+(-[A-Za-z0-9]+)?\.[A-Za-z0-9]+$ ]]
}

has_merged_copy() {
    local base="$1" ext
    for ext in mp4 mkv webm mp3 m4a; do
        [ ! -s "$base.$ext" ] || return 0
    done
    return 1
}

cleanup_leftovers() {
    local dir file base total=0 delete=() dirs=("$VIDEO_DIR")
    [ "$AUDIO_DIR" = "$VIDEO_DIR" ] || dirs+=("$AUDIO_DIR")
    for dir in "${dirs[@]}"; do
        for file in "$dir"/* "$dir"/.[!.]*; do
            [ -f "$file" ] || continue
            if is_partial "$file"; then
                printf '%-46s' "DELETE (incomplete download)"
            elif is_fragment "$file"; then
                base="${file%.*}"
                if has_merged_copy "${base%.f*}"; then
                    printf '%-46s' "DELETE (merged copy exists)"
                else
                    printf '%-46s %10s  %s\n' "KEEP   (no merged copy, may be your only file)" \
                        "$(megabytes "$(file_size "$file")")" "$file"
                    continue
                fi
            else
                continue
            fi
            printf ' %10s  %s\n' "$(megabytes "$(file_size "$file")")" "$file"
            delete+=("$file")
            total=$((total + $(file_size "$file")))
        done
    done
    if [ "${#delete[@]}" -eq 0 ]; then
        echo "Nothing to delete."
    elif confirm "Delete ${#delete[@]} file(s), $(megabytes "$total")?"; then
        rm -f -- "${delete[@]}" && echo "Deleted."
    fi
}

# ---- Internet Archive ----
# Prints the item ID, then the filename when the URL points at one file.
archive_parse_url() {
    python3 - "$1" <<'PY'
import re, sys
from urllib.parse import unquote, urlsplit
match = re.match(r'^/(details|download)/([a-z0-9][a-z0-9_.-]*)(?:/(.*))?$', urlsplit(sys.argv[1]).path, re.I)
if not match:
    sys.exit('Use an Internet Archive item or file URL under /details/ or /download/.')
print(match.group(2))
print(unquote(match.group(3)) if match.group(1).lower() == 'download' and match.group(3) else '')
PY
}

# Prints the base URL, then "size<TAB>sha1<TAB>encoded path<TAB>path" per chosen file.
# Prefers public originals, one file per source, and falls back to derivatives.
archive_select() {
    python3 - "$@" <<'PY'
import json, re, sys
from urllib.parse import quote
sys.stdout.reconfigure(encoding='utf-8')
metadata, item_id, filename, mode = sys.argv[1:]
with open(metadata, encoding='utf-8') as handle:
    item = json.load(handle)
public = [f for f in item.get('files', []) if f.get('name') and f.get('private') != 'true']
base = 'https://archive.org/download/' + item_id
server = next((s for s in item.get('workable_servers', [])
               if re.fullmatch(r'ia[0-9]+(\.[a-z]{2})?\.archive\.org', s)), None)
if server and re.fullmatch(r'/[0-9]+/items/' + re.escape(item_id), item.get('dir', '')):
    base = 'https://' + server + item['dir']

if filename:
    chosen = [f for f in public if f['name'] == filename]
else:
    audio = 'mp3|flac|shn|wav|aiff?|aifc|m4a|aac|ogg|opus|wma'
    video = 'mp4|m4v|webm|mkv|mov|ogv|avi|mpeg|mpg|wmv|m2ts|mxf'
    wanted = {'mp3': 'mp3', 'video': video}.get(mode, audio + '|' + video)
    groups = {}
    for f in public:
        if re.search(r'\.(' + wanted + r')$', f['name'], re.I):
            # Some items list several source files here; a list is not hashable
            groups.setdefault(str(f.get('original') or f['name']), []).append(f)
    chosen = sorted((min(group, key=lambda f: (f.get('source') != 'original',
                                               not re.search(r'\.(mp3|mp4)$', f['name'], re.I), f['name']))
                     for group in groups.values()), key=lambda f: f['name'])
if not chosen:
    sys.exit("No matching public files are available for '%s'." % item_id)
for f in chosen:
    if re.search(r'[\x00-\x1f\x7f]', f['name']) or any(p in ('', '.', '..') for p in f['name'].split('/')):
        sys.exit('Unsafe Archive path: %r' % f['name'])
print(base)
for f in chosen:
    print('\t'.join((str(f.get('size') or '-'), f.get('sha1') or '-', quote(f['name']), f['name'])))
PY
}

# archive_verify FILE SIZE SHA1
archive_verify() {
    if [ "$3" != "-" ]; then
        [ "$(shasum -a 1 <"$1" | cut -d' ' -f1)" = "$3" ]
    else
        [ "$2" != "-" ] && [ "$(file_size "$1")" = "$2" ]
    fi
}

download_archive() {
    local parsed item_id filename folder base size sha1 encoded name target
    require_tool python3
    parsed="$(archive_parse_url "$URL")" || return 1
    { IFS= read -r item_id; IFS= read -r filename; } <<<"$parsed"
    folder="$HOME/Downloads/$item_id"

    curl -q --fail --location --silent --show-error --max-time 30 \
        --output "$TMP_DIR/item.json" "https://archive.org/metadata/$item_id" || return 1
    archive_select "$TMP_DIR/item.json" "$item_id" "$filename" "$MODE" >"$TMP_DIR/files.tsv" || return 1

    # The list is read on fd 3 so the overwrite prompt can still use stdin
    exec 3<"$TMP_DIR/files.tsv"
    IFS= read -r base <&3
    while IFS=$'\t' read -r size sha1 encoded name <&3; do
        target="$folder/$name"
        mkdir -p -- "$(dirname "$target")" || return 1
        if [ -e "$target" ]; then
            [ -f "$target" ] || die "Expected a file at '$target'."
            if archive_verify "$target" "$size" "$sha1"; then
                echo "Already verified: $name"
                continue
            fi
            [ "$FORCE" -eq 1 ] || confirm "Overwrite '$target'?" || continue
        fi
        echo "Downloading $name"
        PARTIAL="$(mktemp "$(dirname "$target")/.archive.XXXXXX")" || return 1
        curl -q --fail --location --silent --show-error --connect-timeout 20 --speed-limit 1 --speed-time 30 \
            --retry 2 --retry-all-errors --output "$PARTIAL" "$base/$encoded" ||
            die "Download failed for '$name'."
        if [ "$size$sha1" != "--" ] && ! archive_verify "$PARTIAL" "$size" "$sha1"; then
            die "Verification failed for '$name'."
        fi
        # mktemp creates 0600; restore the normal umask-based mode
        chmod "$(printf '%o' $((0666 & ~$(umask))))" "$PARTIAL"
        mv -f -- "$PARTIAL" "$target" || return 1
        PARTIAL=""
    done
    exec 3<&-
    echo "Internet Archive destination: $folder"
}

# ---- SoundCloud ----
# scdl --onlymp3 finds no format on AAC-only tracks and still exits 0, so use yt-dlp:
# it takes the MP3 stream when there is one and converts otherwise.
download_soundcloud() {
    local args
    require_tool yt-dlp
    require_tool ffmpeg
    mkdir -p -- "$AUDIO_DIR" || return 1
    args=(--format 'bestaudio[ext=mp3]/bestaudio/best' --extract-audio --audio-format mp3 --audio-quality 0
        --no-mtime -o "$AUDIO_DIR/%(playlist|)s/%(title)s.%(ext)s")
    [ "$FORCE" -eq 0 ] || args+=(--force-overwrites)
    yt-dlp "${args[@]}" -- "$URL"
}

# ---- YouTube ----
download_youtube() {
    local choice="" cap="" args target="" remote_size="" duration="" local_size code file base
    require_tool yt-dlp
    require_tool ffmpeg

    if [ "$MODE" = "ask" ]; then
        echo "Select the download type:"
        echo "1. MP3 (audio only)"
        echo "2. Video (default)"
        read -r -p "Enter your choice (1 or 2, default is 2): " choice
        if [ "$choice" = "1" ]; then MODE="mp3"; else MODE="video"; fi
    fi

    if cookies_stale; then
        echo "Cookies are missing or older than $COOKIE_MAX_AGE_DAYS days, refreshing..."
        update_cookies
    fi

    if [ "$MODE" = "mp3" ]; then
        mkdir -p -- "$AUDIO_DIR" || return 1
        args=(--extract-audio --audio-format mp3 --format 'bestaudio/best'
            -o "$AUDIO_DIR/%(title)s.%(ext)s")
    else
        mkdir -p -- "$VIDEO_DIR" || return 1
        [ "$MAX_HEIGHT" -eq 0 ] || cap="[height<=$MAX_HEIGHT]"
        args=(--format "bestvideo${cap}[ext=mp4]+bestaudio[ext=m4a]/best${cap}[ext=mp4]/best${cap}"
            -o "$VIDEO_DIR/%(title)s.%(ext)s")
    fi

    # Existing file check: compare and ask before overwriting
    { IFS= read -r target; IFS= read -r remote_size; IFS= read -r duration; } < <(
        run_ytdlp --no-warnings --print filename --print filesize_approx --print duration_string \
            "${args[@]}" -- "$URL" 2>/dev/null)
    if [ -n "$target" ] && [ "$MODE" = "mp3" ]; then target="${target%.*}.mp3"; fi
    if [ -n "$target" ] && [ -f "$target" ]; then
        local_size="$(file_size "$target")"
        echo
        echo "Already exists: $target"
        echo "  Local : $(megabytes "$local_size"), modified $(/usr/bin/stat -f %Sm "$target")"
        case "$remote_size" in
            ''|0|*[!0-9]*) ;;
            *) [ "$MODE" != "video" ] ||
                echo "  Remote: ~$(megabytes "$remote_size") estimated (local is $((100 * local_size / remote_size))% of that)" ;;
        esac
        case "$duration" in ''|NA) ;; *) echo "  Remote duration: $duration" ;; esac
        if [ "$FORCE" -eq 1 ]; then
            echo "--force given, overwriting."
        else
            confirm "Overwrite?" || { echo "Skipped."; return 0; }
        fi
        args+=(--force-overwrites)
    fi

    args+=(--retries infinite --fragment-retries infinite --socket-timeout 30 --no-mtime)
    run_ytdlp "${args[@]}" -- "$URL"
    code=$?

    # One automatic retry with fresh cookies and a fresh yt-dlp if the first attempt failed
    if [ "$code" -ne 0 ]; then
        echo "yt-dlp failed (exit $code). Updating yt-dlp and refreshing cookies, then retrying once." >&2
        update_ytdlp
        update_cookies
        run_ytdlp "${args[@]}" -- "$URL"
        code=$?
    fi

    # Remove this title's leftover fragments/partials once the final file is in place
    if [ "$code" -eq 0 ] && [ -n "$target" ] && [ -f "$target" ]; then
        base="${target%.*}"
        for file in "$base".*; do
            if [ -f "$file" ] && [ "$file" != "$target" ] && { is_partial "$file" || is_fragment "$file"; }; then
                echo "Cleaning up ${file##*/}"
                rm -f -- "$file"
            fi
        done
    fi

    [ "$code" -eq 0 ] || echo "Download failed (exit $code)." >&2
    return "$code"
}

case "$ACTION" in
    cookies) require_tool yt-dlp; update_cookies; exit $? ;;
    cleanup) cleanup_leftovers; exit $? ;;
esac

[ -n "$URL" ] || { usage >&2; exit 1; }

# Match on the host, not anywhere in the URL
host="${URL#*://}"
host="$(printf '%s' "${host%%[/?#]*}" | tr '[:upper:]' '[:lower:]')"
case "$host" in
    archive.org|www.archive.org)
        download_archive ;;
    soundcloud.com|*.soundcloud.com)
        download_soundcloud ;;
    youtu.be|youtube.com|*.youtube.com)
        download_youtube ;;
    *)
        die "Could not determine platform from URL." ;;
esac
