#!/bin/bash

# sync-lately.sh
# Syncs "Lately" data from GoodReads, Letterboxd, MyAnimeList,
# Last.fm, and Raindrop.io into data/lately.yaml for use by the Hugo
# landing page, and appends new Raindrop reads to the
# garden/latest-reads.md archive (EN+ES).

set -euo pipefail

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BLOG_DIR="$(dirname "$SCRIPT_DIR")"
DATA_FILE="$BLOG_DIR/data/lately.yaml"
EN_READS_FILE="$BLOG_DIR/content/en/garden/latest-reads.md"
ES_READS_FILE="$BLOG_DIR/content/es/garden/latest-reads.md"
TEMP_DIR="/tmp/sync-lately"
ENV_FILE="$BLOG_DIR/.env"

# ---------------------------------------------------------------------------
# External sources
# ---------------------------------------------------------------------------
GOODREADS_PROFILE="https://www.goodreads.com/user/show/76567849-luis-ortega"
LETTERBOXD_RSS="https://letterboxd.com/linksake/rss/"
MAL_WATCHING_URL="https://myanimelist.net/animelist/LinkSake/load.json?status=1"
LASTFM_USER="LinkSake"   # public library page, no API key (see fetch_track)
RAINDROP_API="https://api.raindrop.io/rest/v1"
RAINDROP_WIDGET_COUNT=1    # shown in the landing page "lately" widget
RAINDROP_ARCHIVE_FETCH=20  # fetched per run to backfill the latest-reads archive
RAINDROP_JSON_FILE="$TEMP_DIR/raindrop.json"  # fetch_links() writes here on success

# ---------------------------------------------------------------------------
# Colours
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log()  { echo -e "${GREEN}[$(date +'%H:%M:%S')]${NC} $1" >&2; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }
error(){ echo -e "${RED}[ERROR]${NC} $1" >&2; exit 1; }

# Escape a value for a single-quoted YAML string (' -> ''). Uses a variable
# for the quote so it behaves the same in bash 3.2 (macOS /bin/bash) and 5.x.
yaml_sq() { local q="'"; printf '%s' "${1//$q/$q$q}"; }

# ---------------------------------------------------------------------------
# Bootstrap
# ---------------------------------------------------------------------------
load_env() {
    if [[ -f "$ENV_FILE" ]]; then
        while IFS='=' read -r key value; do
            [[ $key =~ ^[[:space:]]*# ]] && continue
            [[ -z $key ]] && continue
            if [[ $key =~ ^(RAINDROP|LASTFM)_ ]]; then
                value=$(echo "$value" | sed 's/^["'\'']\|["'\'']$//g')
                export "$key"="$value"
            fi
        done < "$ENV_FILE"
    fi
}

check_deps() {
    for cmd in curl jq python3; do
        command -v "$cmd" &>/dev/null || error "Required tool not found: $cmd"
    done
    log "Dependencies OK"
}

setup() {
    mkdir -p "$TEMP_DIR"
    mkdir -p "$(dirname "$DATA_FILE")"
}

cleanup() { rm -rf "$TEMP_DIR"; }
trap cleanup EXIT

# ---------------------------------------------------------------------------
# XML helper (used for both RSS feeds)
# ---------------------------------------------------------------------------
# Usage: parse_rss <xml_file> <xpath_like_query>
# We use a small inline Python script for reliable XML parsing.
xml_get() {
    local file="$1"
    local query="$2"   # e.g. "channel/item[0]/title"
    python3 - "$file" "$query" <<'PYEOF'
import sys, xml.etree.ElementTree as ET

def find_text(root, path):
    """Navigate a simple path like 'channel/item[0]/title'.
    Supports [N] index notation on any element."""
    parts = path.split('/')
    node = root
    for part in parts:
        idx = 0
        tag = part
        if '[' in part:
            tag, rest = part.split('[', 1)
            idx = int(rest.rstrip(']'))
        children = list(node) if tag == '*' else [c for c in node if c.tag.split('}')[-1] == tag or c.tag == tag]
        if not children or idx >= len(children):
            return ''
        node = children[idx]
    return (node.text or '').strip()

try:
    tree = ET.parse(sys.argv[1])
    root = tree.getroot()
    # Strip namespace from all tags for simpler querying
    for el in root.iter():
        if '}' in el.tag:
            el.tag = el.tag.split('}', 1)[1]
    print(find_text(root, sys.argv[2]))
except Exception as e:
    print('')
PYEOF
}

# ---------------------------------------------------------------------------
# GoodReads — currently-reading shelf
# The list_rss feed has returned 404 since 2026-11-06 and the shelf page
# needs a login, but the public profile page still renders a
# "<name> is Currently Reading" box without signing in. We parse the first
# book from that box (a.bookTitle + the a.authorName that follows it).
# If the markup changes, main() keeps the previous book.
# ---------------------------------------------------------------------------
fetch_book() {
    log "Fetching book from GoodReads..."
    local html_file="$TEMP_DIR/goodreads.html"

    curl -sL --max-time 15 -A "Mozilla/5.0" "$GOODREADS_PROFILE" -o "$html_file" \
        || { warn "GoodReads fetch failed"; echo ""; return; }

    local parsed title author url
    parsed=$(python3 - "$html_file" <<'PYEOF'
import sys
from html.parser import HTMLParser

class CurrentlyReading(HTMLParser):
    """Collect (title, author, href) from the 'Currently Reading' box."""
    def __init__(self):
        super().__init__()
        self.in_box = False      # inside the currently-reading bigBox
        self.capture = None      # 'title' | 'author' while inside that <a>
        self.books = []
        self.text = ""

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        href = a.get("href") or ""
        if tag == "a" and "shelf=currently-reading" in href and not self.books:
            self.in_box = True   # the box's <h2> links to the shelf
        if not self.in_box or tag != "a":
            return
        cls = (a.get("class") or "").split()
        if "bookTitle" in cls:
            self.books.append({"title": "", "author": "", "url": href})
            self.capture, self.text = "title", ""
        elif "authorName" in cls and self.books and not self.books[-1]["author"]:
            self.capture, self.text = "author", ""

    def handle_endtag(self, tag):
        if tag == "a" and self.capture:
            self.books[-1][self.capture] = " ".join(self.text.split())
            self.capture = None

    def handle_data(self, data):
        if self.capture:
            self.text += data

p = CurrentlyReading()
p.feed(open(sys.argv[1], encoding="utf-8", errors="replace").read())
books = [b for b in p.books if b["title"]]
if books:
    b = books[0]
    url = b["url"] if b["url"].startswith("http") else "https://www.goodreads.com" + b["url"]
    print(b["title"], b["author"], url, sep="\t")
PYEOF
    )

    IFS=$'\t' read -r title author url <<< "$parsed"

    if [[ -z "$title" ]]; then
        warn "No currently-reading book found on GoodReads"
        echo ""
        return
    fi

    # Escape for YAML single-quote: double any single quotes
    title=$(yaml_sq "$title")
    author=$(yaml_sq "$author")

    log "Book: $title by $author"
    cat <<YAML
book:
  title: '$title'
  author: '$author'
  url: '$url'
YAML
}

# ---------------------------------------------------------------------------
# Letterboxd — most recently watched film
# ---------------------------------------------------------------------------
fetch_film() {
    log "Fetching film from Letterboxd..."
    local rss_file="$TEMP_DIR/letterboxd.xml"

    curl -s --max-time 15 "$LETTERBOXD_RSS" -o "$rss_file" || { warn "Letterboxd fetch failed"; echo ""; return; }

    local title year rating watched url
    title=$(xml_get "$rss_file" "channel/item[0]/filmTitle")
    year=$(xml_get "$rss_file" "channel/item[0]/filmYear")
    rating=$(xml_get "$rss_file" "channel/item[0]/memberRating")
    watched=$(xml_get "$rss_file" "channel/item[0]/watchedDate")
    url=$(xml_get "$rss_file" "channel/item[0]/link")

    if [[ -z "$title" ]]; then
        warn "No recent film found on Letterboxd"
        echo ""
        return
    fi

    title=$(yaml_sq "$title")

    # Convert rating (e.g. 4.5) to star string (★★★★½)
    local stars
    stars=$(python3 - "$rating" <<'PYEOF'
import sys
try:
    r = float(sys.argv[1])
    full = int(r)
    half = 1 if (r - full) >= 0.5 else 0
    print('★' * full + ('½' if half else '') + '☆' * (5 - full - half))
except:
    print('')
PYEOF
)

    log "Film: $title ($year) $stars"
    cat <<YAML
film:
  title: '$title'
  year: '$year'
  rating: '$rating'
  stars: '$stars'
  watched: '$watched'
  url: '$url'
YAML
}

# ---------------------------------------------------------------------------
# MyAnimeList — currently-watching anime, most recently progressed
# ---------------------------------------------------------------------------
fetch_anime() {
    log "Fetching currently-watching anime from MyAnimeList..."

    local response_file="$TEMP_DIR/mal.json"
    local http_code
    http_code=$(curl -s --max-time 15 -w "%{http_code}" "$MAL_WATCHING_URL" -o "$response_file")

    if [[ "$http_code" != "200" ]]; then
        warn "MyAnimeList returned HTTP $http_code — skipping anime"
        echo ""
        return
    fi

    local title episode anime_path
    title=$(jq -r 'sort_by(-.updated_at) | .[0].anime_title // empty' "$response_file" 2>/dev/null)

    if [[ -z "$title" ]]; then
        warn "No anime currently watching on MyAnimeList"
        echo ""
        return
    fi

    episode=$(jq -r '
        sort_by(-.updated_at) | .[0] |
        if .anime_num_episodes > 0 then "\(.num_watched_episodes)/\(.anime_num_episodes)" else "\(.num_watched_episodes)" end
    ' "$response_file" 2>/dev/null)
    anime_path=$(jq -r 'sort_by(-.updated_at) | .[0].anime_url // empty' "$response_file" 2>/dev/null)

    title=$(yaml_sq "$title")

    log "Anime: $title (ep $episode)"
    cat <<YAML
anime:
  title: '$title'
  episode: '$episode'
  url: 'https://myanimelist.net${anime_path}'
YAML
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Last.fm — most recently scrobbled track
# The API (user.getrecenttracks) stopped working on 2026-12-01: every call
# returns HTTP 403, error 33 ("Pro Required - The owner of this API key
# must have an active Pro subscription to call this method"). The key is
# still recognised; Last.fm gated the whole API behind Pro. We read the
# public library page instead (no key needed). A plain request gets
# Last.fm's JS bot-challenge page, so curl sends full browser headers,
# which return the server-rendered list. The challenge still appears
# intermittently, so we retry a few times; if it never passes, main()
# keeps the previous track.
# ---------------------------------------------------------------------------
fetch_track() {
    log "Fetching latest track from Last.fm..."

    local html_file="$TEMP_DIR/lastfm.html"
    local library_url="https://www.last.fm/user/${LASTFM_USER}/library"

    local attempt
    for attempt in 1 2 3; do
        curl -s --max-time 20 \
            -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36" \
            -H "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8" \
            -H "Accept-Language: en-US,en;q=0.9" \
            -H "Sec-Fetch-Dest: document" \
            -H "Sec-Fetch-Mode: navigate" \
            -H "Sec-Fetch-Site: none" \
            -H "Upgrade-Insecure-Requests: 1" \
            "$library_url" -o "$html_file" || true
        grep -q 'chartlist-row' "$html_file" 2>/dev/null && break
        [[ $attempt -lt 3 ]] && sleep 30
    done

    if [[ ! -f "$html_file" ]]; then
        warn "Last.fm fetch failed"
        echo ""
        return
    fi

    local parsed title artist track_url
    parsed=$(python3 - "$html_file" <<'PYEOF'
import re, sys, html

data = open(sys.argv[1], encoding="utf-8", errors="replace").read()
names = re.findall(
    r'class="chartlist-name"[^>]*>\s*<a[^>]*href="([^"]+)"[^>]*>([^<]+)</a>', data)
artists = re.findall(
    r'class="chartlist-artist"[^>]*>\s*<a[^>]*href="[^"]*"[^>]*>([^<]+)</a>', data)
if names and artists:
    href, name = names[0]
    print(html.unescape(name.strip()),
          html.unescape(artists[0].strip()),
          "https://www.last.fm" + href, sep="\t")
PYEOF
    )

    IFS=$'\t' read -r title artist track_url <<< "$parsed"

    if [[ -z "$title" ]]; then
        warn "No recent track found on Last.fm"
        echo ""
        return
    fi

    title=$(yaml_sq "$title")
    artist=$(yaml_sq "$artist")

    log "Track: $title by $artist"
    cat <<YAML
track:
  title: '$title'
  artist: '$artist'
  url: '$track_url'
YAML
}

# Print a top-level block (e.g. "track") from the existing data file, so a
# failed fetch doesn't blank the last good value.
previous_block() {
    [[ -f "$DATA_FILE" ]] || return 0
    awk -v key="$1:" '$0 == key {p=1} p && /^$/ {exit} p' "$DATA_FILE"
}

# ---------------------------------------------------------------------------
# Raindrop.io — latest N links
# ---------------------------------------------------------------------------
fetch_links() {
    log "Fetching links from Raindrop.io..."

    local token="${RAINDROP_TOKEN:-}"
    local collection="${RAINDROP_COLLECTION_ID:-}"

    if [[ -z "$token" || -z "$collection" ]]; then
        warn "RAINDROP_TOKEN or RAINDROP_COLLECTION_ID not set — skipping links"
        echo ""
        return
    fi

    local response_file="$TEMP_DIR/raindrop.json"
    local url="$RAINDROP_API/raindrops/$collection?sort=-created&perpage=$RAINDROP_ARCHIVE_FETCH"

    local http_code
    http_code=$(curl -s --max-time 15 -w "%{http_code}" \
        -H "Authorization: Bearer $token" \
        -H "Content-Type: application/json" \
        "$url" -o "$response_file")

    if [[ "$http_code" != "200" ]]; then
        warn "Raindrop.io API returned HTTP $http_code — skipping links"
        echo ""
        return
    fi

    # Build YAML list (just the top entries for the widget) using jq
    local links_yaml
    links_yaml=$(jq -r --argjson n "$RAINDROP_WIDGET_COUNT" '
        .items[0:$n][] |
        select(.title != null and .link != null) |
        {
            title: (.title | gsub("[\n\r]"; " ") | gsub("'\''"; "'\\'''\''") ),
            url:   .link,
            date:  (.created | split("T")[0])
        } |
        "  - title: '\''\(.title)'\''\n    url:   '\''\(.url)'\''\n    date:  '\''\(.date)'\''"
    ' "$response_file" 2>/dev/null || echo "")

    if [[ -z "$links_yaml" ]]; then
        warn "No links returned from Raindrop.io"
        echo ""
        return
    fi

    local count
    count=$(echo "$links_yaml" | grep -c "^  - title:" || true)
    log "Links: $count fetched"

    echo "links:"
    echo "$links_yaml"
}

# ---------------------------------------------------------------------------
# Garden archive — append new Raindrop reads to latest-reads.md (EN+ES)
# ---------------------------------------------------------------------------
format_date() {
    local iso_date="$1"
    local date_part="${iso_date%T*}"
    local formatted
    if [[ "$OSTYPE" == "darwin"* ]]; then
        formatted=$(date -j -f "%Y-%m-%d" "$date_part" +"%d/%m/%y" 2>/dev/null)
    else
        formatted=$(date -d "$date_part" +"%d/%m/%y" 2>/dev/null)
    fi
    echo "${formatted:-$(date +"%d/%m/%y")}"
}

prepend_entry() {
    local file="$1" entry="$2"
    local header_end next_line total_lines
    header_end=$(grep -n "^+++" "$file" | tail -1 | cut -d: -f1)
    next_line=$((header_end + 1))
    total_lines=$(wc -l < "$file")

    if [[ $next_line -le $total_lines ]]; then
        sed -i '' "${next_line}i\\
$entry
" "$file"
    else
        sed -i '' "${header_end}a\\
\\
$entry
" "$file"
    fi
}

update_latest_reads() {
    local json_file="$1"
    [[ -n "$json_file" && -f "$json_file" ]] || return 0

    log "Updating garden latest-reads archive..."

    local new_entries=()
    while IFS=$'\t' read -r created title link; do
        [[ -z "$link" ]] && continue
        if grep -qF "$link" "$EN_READS_FILE" 2>/dev/null || grep -qF "$link" "$ES_READS_FILE" 2>/dev/null; then
            continue
        fi
        local date_str escaped_title
        date_str=$(format_date "$created")
        escaped_title="${title//\[/\\[}"
        escaped_title="${escaped_title//\]/\\]}"
        new_entries+=("- ($date_str) [$escaped_title]($link)")
    done < <(jq -r '
        .items[] |
        select(.title != null and .link != null) |
        [.created, (.title | gsub("[\n\r\t]"; " ")), .link] |
        @tsv
    ' "$json_file" 2>/dev/null)

    if [[ ${#new_entries[@]} -eq 0 ]]; then
        log "Latest reads archive: no new entries"
        return
    fi

    # API returns newest-first; insert in reverse so newest ends up first after the front matter
    local i
    for ((i=${#new_entries[@]}-1; i>=0; i--)); do
        prepend_entry "$EN_READS_FILE" "${new_entries[$i]}"
        prepend_entry "$ES_READS_FILE" "${new_entries[$i]}"
    done
    log "Latest reads archive: ${#new_entries[@]} new entries added"
}

# ---------------------------------------------------------------------------
# Assemble and write data/lately.yaml
# ---------------------------------------------------------------------------
write_yaml() {
    local book_yaml="$1"
    local film_yaml="$2"
    local anime_yaml="$3"
    local track_yaml="$4"
    local links_yaml="$5"

    cat > "$DATA_FILE" <<YAML
# Auto-generated by scripts/sync-lately.sh — do not edit by hand
# Last updated: $(date -u +"%Y-%m-%dT%H:%M:%SZ")

$book_yaml

$film_yaml

$anime_yaml

$track_yaml

$links_yaml
YAML

    log "Written to $DATA_FILE"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    log "Starting sync-lately..."
    load_env
    check_deps
    setup

    local book_yaml film_yaml anime_yaml track_yaml links_yaml
    book_yaml=$(fetch_book)
    if [[ -z "$book_yaml" ]]; then
        book_yaml=$(previous_block book)
        [[ -n "$book_yaml" ]] && warn "Keeping previous book from $DATA_FILE"
    fi
    film_yaml=$(fetch_film)
    anime_yaml=$(fetch_anime)
    track_yaml=$(fetch_track)
    if [[ -z "$track_yaml" ]]; then
        track_yaml=$(previous_block track)
        [[ -n "$track_yaml" ]] && warn "Keeping previous track from $DATA_FILE"
    fi
    links_yaml=$(fetch_links)
    if [[ -z "$links_yaml" ]]; then
        links_yaml=$(previous_block links)
        [[ -n "$links_yaml" ]] && warn "Keeping previous links from $DATA_FILE"
    fi
    update_latest_reads "$RAINDROP_JSON_FILE"

    write_yaml "$book_yaml" "$film_yaml" "$anime_yaml" "$track_yaml" "$links_yaml"

    log "Done."
}

main "$@"
