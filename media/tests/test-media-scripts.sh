#!/bin/bash
# Offline tests for the macOS media scripts. Stubs ffmpeg, yt-dlp, curl, and brew;
# uses only a temp folder, including a temp HOME.

set -euo pipefail

MEDIA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/media-tests.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT
TESTS_RUN=0

assert() {
    TESTS_RUN=$((TESTS_RUN + 1))
    eval "$1" || { printf 'FAIL: %s\n%s\n' "$2" "${OUT:-}" >&2; exit 1; }
}

# Runs a script from $WORK with stdin from $INPUT; sets EXIT and OUT
run() {
    local script="$1"
    shift
    EXIT=0
    OUT=$(cd "$WORK" && printf '%s' "${INPUT:-}" | /bin/bash "$MEDIA_DIR/$script" "$@" 2>&1) || EXIT=$?
}

mkdir -p "$ROOT/bin" "$ROOT/home"
export HOME="$ROOT/home" PATH="$ROOT/bin:/usr/bin:/bin" STUB_LOG="$ROOT/log" STUB_DIR="$ROOT"
unset MEDIA_VIDEO_DIR MEDIA_AUDIO_DIR

cat >"$ROOT/bin/ffmpeg" <<'STUB'
#!/bin/bash
echo "ffmpeg $*" >>"$STUB_LOG"
output="${!#}"
echo encoded >"$output"
case "$*" in *bad*) exit 1 ;; esac
STUB
cat >"$ROOT/bin/yt-dlp" <<'STUB'
#!/bin/bash
echo "yt-dlp $*" >>"$STUB_LOG"
case "$*" in
    *--cookies-from-browser*)
        while [ "$1" != "--cookies" ]; do shift; done
        printf '# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tA\tyt\n.notyoutube.com\tTRUE\t/\tTRUE\t0\tB\tevil\n.bank.example\tTRUE\t/\tTRUE\t0\tC\tsecret\n' >"$2" ;;
    *"--print filename"*) printf '%s\n1048576\n1:02\n' "$HOME/Downloads/Clip.mp4" ;;
    *-U*) ;;
    *soundcloud.com/gone*) exit 1 ;;
    *soundcloud.com*) ;;
    *)
        if [ -f "$STUB_DIR/fail-once" ]; then rm "$STUB_DIR/fail-once"; exit 1; fi
        echo new >"$HOME/Downloads/Clip.mp4" ;;
esac
STUB
cat >"$ROOT/bin/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >>"$STUB_LOG"
url="${!#}"
while [ "$1" != "--output" ]; do shift; done
case "$url" in
    */metadata/*) cp "$STUB_DIR/item.json" "$2" ;;
    *) printf 'data' >"$2" ;;
esac
STUB
printf '#!/bin/bash\nexit 1\n' >"$ROOT/bin/brew"
chmod +x "$ROOT/bin/"*

# ---- Convert-Mp4ToIg.sh ----
WORK="$ROOT/convert"
mkdir -p "$WORK/sub dir" "$WORK/Photos.photoslibrary"
touch "$WORK/a.mp4" "$WORK/sub dir/B [1].MP4" "$WORK/._a.mp4" "$WORK/Photos.photoslibrary/p.mp4" "$WORK/bad.mp4"
run Convert-Mp4ToIg.sh
assert '[ "$EXIT" -eq 1 ]' "a failed file sets the exit code"
assert '[ -f "$WORK/a.ig.mp4" ] && [ -f "$WORK/a.orig.mp4" ] && [ ! -e "$WORK/a.mp4" ]' "converts and renames"
assert '[ -f "$WORK/sub dir/B [1].ig.mp4" ] && [ -f "$WORK/sub dir/B [1].orig.mp4" ]' "handles spaces, brackets, upper case"
assert '[ -f "$WORK/bad.mp4" ] && [ ! -e "$WORK/bad.ig.mp4" ] && [ ! -e "$WORK/bad.partial.ig.mp4" ]' "failure keeps source, removes partial"
assert '[ -f "$WORK/Photos.photoslibrary/p.mp4" ] && [ -f "$WORK/._a.mp4" ]' "leaves Photos libraries and ._ files alone"
rm "$WORK/bad.mp4"
run Convert-Mp4ToIg.sh
assert '[ "$EXIT" -eq 0 ] && [[ "$OUT" == *"No .mp4 files"* ]]' "rerun is a no-op"
echo precious >"$WORK/a.orig.mp4"; touch "$WORK/a.mp4"
run Convert-Mp4ToIg.sh
assert '[ "$EXIT" -eq 1 ] && [ "$(cat "$WORK/a.orig.mp4")" = precious ] && [ -f "$WORK/a.mp4" ]' "never overwrites an original"

# ---- instagram.sh ----
WORK="$ROOT/ig"
mkdir -p "$WORK/-in"
touch "$WORK/-in/v.MP4" "$WORK/-in/x.png" "$WORK/-in/x.jpg" "$WORK/-in/y.JPEG" "$WORK/-in/._y.jpg"
INPUT="-in"$'\n' run instagram.sh
assert '[ "$EXIT" -eq 0 ]' "prompts for the directory"
assert '[ "$(ls "$WORK/-in/instagram" | tr "\n" " ")" = "v.ig.mp4 x.jpg.jpg x.png.jpg y.jpg " ]' "writes separate outputs for same-stem photos"
touch "$WORK/-in/bad.png"
run instagram.sh "$WORK/-in"
assert '[ "$EXIT" -eq 1 ] && [ ! -e "$WORK/-in/instagram/bad.jpg" ]' "photo failure exits 1 with no partial"

# ---- download.sh: YouTube ----
WORK="$ROOT"
VIDEO="$HOME/Downloads"
STATE="$HOME/Library/Application Support/media-download"
run download.sh 'https://youtu.be/x' --mode video
assert '[ "$EXIT" -eq 0 ] && [ -f "$VIDEO/Clip.mp4" ]' "downloads a video"
assert '[ "$(grep -c "youtube.com" "$STATE/cookies.txt")" -eq 1 ] && ! grep -qE "bank|notyoutube" "$STATE/cookies.txt"' "keeps only YouTube cookies"
assert '[ "$(/usr/bin/stat -f %Lp "$STATE/cookies.txt")" = 600 ]' "cookie file is private"
echo old >"$VIDEO/Clip.mp4"
INPUT=n run download.sh 'https://youtu.be/x' --mode video
assert '[ "$EXIT" -eq 0 ] && [ "$(cat "$VIDEO/Clip.mp4")" = old ]' "declining the overwrite keeps the file"
touch "$VIDEO/Clip.f137.mp4" "$VIDEO/Clip.temp.mp4" "$VIDEO/Clip 2.f137.mp4" "$ROOT/fail-once"
run download.sh 'https://youtu.be/x' --mode video --force
assert '[ "$EXIT" -eq 0 ] && [ "$(cat "$VIDEO/Clip.mp4")" = new ]' "retries once after a failure"
assert '[ ! -e "$VIDEO/Clip.f137.mp4" ] && [ ! -e "$VIDEO/Clip.temp.mp4" ] && [ -e "$VIDEO/Clip 2.f137.mp4" ]' "removes only this title's leftovers"
run download.sh 'https://example.com/?u=youtube.com'
assert '[ "$EXIT" -eq 1 ]' "matches the platform on the host only"

# ---- download.sh: SoundCloud ----
run download.sh 'https://soundcloud.com/a/b'
assert '[ "$EXIT" -eq 0 ] && ! grep "soundcloud.com" "$STUB_LOG" | grep -q -- --cookies' "SoundCloud never gets the YouTube cookies"
run download.sh 'https://soundcloud.com/gone'
assert '[ "$EXIT" -eq 1 ]' "SoundCloud failure sets the exit code"

# ---- download.sh: cleanup ----
rm -f "${VIDEO:?}"/*
touch "$VIDEO/Only.f137.mp4" "$VIDEO/Only.temp.mp4" "$VIDEO/z.webm.part"
echo x >"$VIDEO/Done.mp4"; touch "$VIDEO/Done.f251-drc.webm"
INPUT=y run download.sh --cleanup
assert '[ "$(grep -c "Only.temp.mp4" <<<"$OUT")" -eq 1 ]' "a shared video/audio folder is scanned once"
assert '[ "$(ls "$VIDEO" | tr "\n" " ")" = "Done.mp4 Only.f137.mp4 " ]' "an interrupted merge does not count as a merged copy"

# ---- download.sh: Internet Archive ----
SHA1="$(printf 'data' | shasum -a 1 | cut -d' ' -f1)"
cat >"$ROOT/item.json" <<JSON
{"workable_servers": ["evil.example"], "dir": "/1/items/item", "files": [
 {"name": "d1/t #1.flac", "source": "original", "sha1": "$SHA1", "size": "4"},
 {"name": "d1/t #1.mp3", "source": "derivative", "original": "d1/t #1.flac", "sha1": "$SHA1"},
 {"name": "hidden.mp3", "source": "original", "private": "true"},
 {"name": "notes.txt", "source": "original"}]}
JSON
ITEM="$HOME/Downloads/item"
run download.sh 'https://archive.org/details/item'
assert '[ "$EXIT" -eq 0 ] && [ "$(cd "$ITEM" && find . -type f)" = "./d1/t #1.flac" ]' "prefers public originals"
assert 'grep -q "https://archive.org/download/item/d1/t%20%231.flac" "$STUB_LOG"' "encodes paths and rejects an unknown data server"
run download.sh 'https://archive.org/details/item'
assert '[[ "$OUT" == *"Already verified"* ]]' "skips verified files"
run download.sh 'https://archive.org/details/item' --mode mp3
assert '[ -f "$ITEM/d1/t #1.mp3" ]' "mp3 mode picks the derivative"
printf '{"files": [{"name": "a.mp3", "sha1": "0000"}]}' >"$ROOT/item.json"
run download.sh 'https://archive.org/details/item'
assert '[ "$EXIT" -eq 1 ] && [ ! -e "$ITEM/a.mp3" ] && [ -z "$(find "$ITEM" -name ".archive*")" ]' "a checksum mismatch leaves nothing behind"
printf '{"files": [{"name": "../../a.mp3"}]}' >"$ROOT/item.json"
run download.sh 'https://archive.org/details/item'
assert '[ "$EXIT" -eq 1 ] && [[ "$OUT" == *Unsafe* ]]' "rejects path traversal"

printf 'All %d media script tests passed.\n' "$TESTS_RUN"
