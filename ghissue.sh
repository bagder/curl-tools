#!/bin/sh
#
# Submit a GitHub issue using curl, with an optional tarball/file attachment.
#
# Usage:
#   ghissue.sh [options] <markdown-file> [tarball]
#
# Options:
#   -t, --title <title>      Issue title (default: extracted from markdown file)
#   -l, --label <label>      Add a label to the issue (may be repeated)
#   -r, --repo <owner/repo>  Target repository (default: curl/curl)
#   -n, --dry-run            Print what would be done without making API calls
#   -h, --help               Show this help message
#
# Authentication:
#   Uses $GITHUB_TOKEN, $GH_TOKEN, ./.github-token, or <script-dir>/.github-token.

set -eu

repo="curl/curl"
title=""
labels_json='["vuln:ASSESS"]'
dry_run=0
api_url="${GITHUB_API_URL:-https://api.github.com}"
uploads_url="${GITHUB_UPLOADS_URL:-https://uploads.github.com}"
max_body_chars=65536

usage() {
  cat <<'EOF'
Usage: ghissue.sh [options] <markdown-file> [tarball]

Submit a GitHub issue to https://github.com/curl/curl/issues using curl.

Options:
  -t, --title <title>      Issue title (default: extracted from markdown file)
  -l, --label <label>      Add a label to the issue (may be repeated)
  -r, --repo <owner/repo>  Target repository (default: curl/curl)
  -n, --dry-run            Show what would be submitted without calling GitHub
  -h, --help               Show this help message

Authentication:
  Reads token from $GITHUB_TOKEN, $GH_TOKEN, ./.github-token, or
  <script-dir>/.github-token.

Examples:
  ./ghissue.sh curl-20261128-008-findings/low/ANT-2026-1P8PYLKP/REPORT.md \
               curl-20261128-008-findings/low/ANT-2026-1P8PYLKP.tar.gz

  for d in curl-20261128-008-findings/low/ANT-*/; do
    d=${d%/}
    ./ghissue.sh "$d/REPORT.md" "$d.tar.gz"
    sleep 2
  done
EOF
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

warn() {
  printf 'Warning: %s\n' "$*" >&2
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    die "required command '$1' not found in PATH"
  fi
}

# Parse options
while [ $# -gt 0 ]; do
  case "$1" in
    -t|--title)
      [ $# -ge 2 ] || die "$1 requires an argument"
      title=$2
      shift 2
      ;;
    -l|--label)
      [ $# -ge 2 ] || die "$1 requires an argument"
      require_cmd jq
      labels_json=$(printf '%s\n' "$labels_json" | jq -c --arg l "$2" '. + [$l]')
      shift 2
      ;;
    -r|--repo)
      [ $# -ge 2 ] || die "$1 requires an argument"
      repo=$2
      shift 2
      ;;
    -n|--dry-run)
      dry_run=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      die "unknown option: $1 (use --help for usage)"
      ;;
    *)
      break
      ;;
  esac
done

[ $# -ge 1 ] && [ $# -le 2 ] || {
  usage >&2
  exit 1
}

md_file=$1
attachment=${2:-}

require_cmd curl
require_cmd jq

[ -f "$md_file" ] && [ -r "$md_file" ] || die "cannot read markdown file: $md_file"

if [ -n "$attachment" ]; then
  [ -f "$attachment" ] && [ -r "$attachment" ] || die "cannot read attachment: $attachment"
fi

# Extract a title from the markdown file if not explicitly provided:
#   1. Finding report banner (line 2 is '===...===', line 4 is the summary title)
#   2. First Markdown heading (# ...)
#   3. First non-empty, non-fence line
extract_title() {
  awk '
    { sub(/\r$/, "") }
    NR == 2 && /^=+$/ { banner = 1; next }
    banner && NR == 4 && NF > 0 { print; found = 1; exit }
    !banner && /^#+[[:space:]]+/ {
      sub(/^#+[[:space:]]+/, "")
      print
      found = 1
      exit
    }
    !banner && first == "" && NF > 0 && $0 !~ /^```/ {
      first = $0
    }
    END {
      if (!found && first != "") print first
    }
  ' "$1"
}

if [ -z "$title" ]; then
  mtitle=$(extract_title "$md_file")
  [ -n "$mtitle" ] || die "could not extract issue title from $md_file; pass --title"
  title="[vuln] $mtitle"
fi
[ -n "$title" ] || die "issue title must not be empty"

# Determine MIME type for the attachment based on filename extension
detect_mime_type() {
  lower_name=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$lower_name" in
    *.tar.gz|*.tgz|*.gz)  printf '%s' "application/gzip" ;;
    *.zip)                printf '%s' "application/zip" ;;
    *.tar)                printf '%s' "application/x-tar" ;;
    *.txt|*.log|*.md|*.patch|*.diff) printf '%s' "text/plain" ;;
    *.png)                printf '%s' "image/png" ;;
    *.jpg|*.jpeg)         printf '%s' "image/jpeg" ;;
    *.gif)                printf '%s' "image/gif" ;;
    *.webp)               printf '%s' "image/webp" ;;
    *.svg)                printf '%s' "image/svg+xml" ;;
    *.mp4)                printf '%s' "video/mp4" ;;
    *.mov)                printf '%s' "video/quicktime" ;;
    *.webm)               printf '%s' "video/webm" ;;
    *.pdf)                printf '%s' "application/pdf" ;;
    *)
      if command -v file >/dev/null 2>&1; then
        file --brief --mime-type "$2"
      else
        printf '%s' "application/octet-stream"
      fi
      ;;
  esac
}

# GitHub's uploads.github.com/user-attachments/assets endpoint (UserAsset)
# only accepts image and video content types.
is_user_asset_mime() {
  case "$1" in
    image/png|image/jpeg|image/gif|image/webp|image/svg+xml|video/mp4|video/quicktime|video/webm)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Escape a string for safe inclusion inside single quotes in POSIX sh
sh_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Escape minimal HTML entities for <summary>
html_escape() {
  printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
}

# Build a collapsible <details> Markdown block containing a base64-encoded file
build_inline_attachment() {
  src=$1
  name=$2
  size=$3
  out=$4

  require_cmd base64

  escaped_name=$(html_escape "$name")
  quoted_name=$(sh_quote "$name")
  lower_name=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')

  archive_list=""
  if command -v tar >/dev/null 2>&1; then
    case "$lower_name" in
      *.tar.gz|*.tgz)
        archive_list=$(tar -tzf "$src" 2>/dev/null || true)
        ;;
      *.tar)
        archive_list=$(tar -tf "$src" 2>/dev/null || true)
        ;;
    esac
  fi

  {
    printf '\n\n---\n\n'
    printf '<details>\n'
    printf '<summary>Attachment: <code>%s</code> (%s bytes)</summary>\n\n' "$escaped_name" "$size"
    if [ -n "$archive_list" ]; then
      printf 'Archive contents:\n'
      printf '~~~~text\n'
      printf '%s\n' "$archive_list"
      printf '~~~~\n\n'
    fi
    printf 'Decode with:\n'
    printf '```sh\n'
    printf "base64 -d <<'BASE64_EOF' > %s\n" "$quoted_name"
    base64 "$src"
    printf 'BASE64_EOF\n'
    printf '```\n\n'
    printf '</details>\n'
  } > "$out"
}

# Create private temporary directory for intermediate files and API payloads
tmp_dir=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/ghissue.XXXXXX")
cleanup() {
  rm -rf "$tmp_dir"
}
trap cleanup EXIT INT TERM

auth_cfg="$tmp_dir/auth.cfg"
resp_file="$tmp_dir/response.json"
payload_file="$tmp_dir/payload.json"
att_md_file="$tmp_dir/attachment.md"
comment_payload_file="$tmp_dir/comment_payload.json"
: > "$att_md_file"

att_name=""
mime_type=""
att_size=0
att_mode="none"
post_att_as_comment=0

if [ -n "$attachment" ]; then
  att_name=$(basename "$attachment")
  mime_type=$(detect_mime_type "$att_name" "$attachment")
  att_size=$(wc -c < "$attachment" | tr -d ' ')

  # Warn if a .tar.gz/.tgz/.gz file is actually compressed with another format (e.g. bzip2)
  if [ "$mime_type" = "application/gzip" ] && command -v file >/dev/null 2>&1; then
    detected=$(file --brief --mime-type "$attachment" 2>/dev/null || true)
    case "$detected" in
      application/gzip|application/x-gzip|"") ;;
      *)
        warn "$att_name appears to be $detected rather than gzip"
        ;;
    esac
  fi

  if is_user_asset_mime "$mime_type"; then
    att_mode="upload"
    if [ "$att_size" -gt 26214400 ]; then
      warn "$att_name is $att_size bytes (GitHub's file attachment limit is 25 MiB)"
    fi
  else
    att_mode="inline"
    build_inline_attachment "$attachment" "$att_name" "$att_size" "$att_md_file"
  fi
fi

# Check character lengths against GitHub's 65536-character limit
body_chars=$(jq -n --rawfile b "$md_file" '$b | length')
if [ "$body_chars" -gt "$max_body_chars" ]; then
  die "markdown file is $body_chars characters (exceeds GitHub's $max_body_chars-character limit)"
fi

att_chars=0
if [ "$att_mode" = "inline" ]; then
  att_chars=$(jq -n --rawfile s "$att_md_file" '$s | length')
  if [ "$att_chars" -gt "$max_body_chars" ]; then
    die "inline attachment block is $att_chars characters (exceeds GitHub's $max_body_chars-character limit)"
  fi
  if [ $((body_chars + att_chars)) -gt "$max_body_chars" ]; then
    post_att_as_comment=1
  fi
fi

if [ "$dry_run" -eq 1 ]; then
  printf 'Dry run (no requests sent)\n'
  printf '  Repo:       %s\n' "$repo"
  printf '  Title:      %s\n' "$title"
  printf '  Body file:  %s (%s chars)\n' "$md_file" "$body_chars"
  printf '  Labels:     %s\n' "$labels_json"
  case "$att_mode" in
    none)
      printf '  Attachment: (none)\n'
      ;;
    upload)
      printf '  Attachment: %s (mode=upload, name=%s, content_type=%s, %s bytes)\n' \
        "$attachment" "$att_name" "$mime_type" "$att_size"
      ;;
    inline)
      if [ "$post_att_as_comment" -eq 1 ]; then
        printf '  Attachment: %s (mode=inline <details> in follow-up comment, %s bytes -> %s chars)\n' \
          "$attachment" "$att_size" "$att_chars"
      else
        printf '  Attachment: %s (mode=inline <details> in issue body, %s bytes -> %s chars, total=%s chars)\n' \
          "$attachment" "$att_size" "$att_chars" "$((body_chars + att_chars))"
      fi
      ;;
  esac
  exit 0
fi

# Locate GitHub token
token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
if [ -z "$token" ]; then
  script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
  if [ -r ".github-token" ]; then
    token=$(tr -d '\r\n' < ".github-token")
  elif [ -r "$script_dir/.github-token" ]; then
    token=$(tr -d '\r\n' < "$script_dir/.github-token")
  fi
fi
[ -n "$token" ] || die "no GitHub token found (set GITHUB_TOKEN or create .github-token)"

umask 077
printf 'header = "Authorization: Bearer %s"\n' "$token" > "$auth_cfg"

# Step 1: Upload media attachment (if applicable) via GitHub's user-attachments endpoint
if [ "$att_mode" = "upload" ]; then
  http_code=$(curl --silent --show-error \
    -K "$auth_cfg" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    --output "$resp_file" \
    --write-out '%{http_code}' \
    "$api_url/repos/$repo")

  case "$http_code" in
    2*) ;;
    *)
      printf 'Error: failed to fetch repository metadata for %s (HTTP %s):\n' "$repo" "$http_code" >&2
      cat "$resp_file" >&2
      printf '\n' >&2
      exit 1
      ;;
  esac

  repo_id=$(jq -r '.id // empty' "$resp_file")
  [ -n "$repo_id" ] || die "could not determine numeric repository_id for $repo"

  http_code=$(curl --silent --show-error \
    -K "$auth_cfg" \
    -H "Accept: application/json" \
    -H "Content-Type: $mime_type" \
    --url-query "name=$att_name" \
    --url-query "content_type=$mime_type" \
    --url-query "repository_id=$repo_id" \
    --data-binary "@$attachment" \
    --output "$resp_file" \
    --write-out '%{http_code}' \
    "$uploads_url/user-attachments/assets")

  case "$http_code" in
    2*) ;;
    *)
      printf 'Error: failed to upload attachment %s (HTTP %s):\n' "$att_name" "$http_code" >&2
      cat "$resp_file" >&2
      printf '\n' >&2
      exit 1
      ;;
  esac

  attachment_url=$(jq -r '.url // .href // .asset.href // empty' "$resp_file")
  if [ -z "$attachment_url" ]; then
    printf 'Error: upload succeeded (HTTP %s) but no attachment URL was found in response:\n' "$http_code" >&2
    cat "$resp_file" >&2
    printf '\n' >&2
    exit 1
  fi

  printf '\n\n---\nAttachment: [%s](%s)\n' "$att_name" "$attachment_url" > "$att_md_file"
fi

# Step 2: Build the JSON payload and submit the GitHub issue
if [ "$post_att_as_comment" -eq 1 ]; then
  jq -n \
    --arg title "$title" \
    --rawfile body "$md_file" \
    --argjson labels "$labels_json" \
    '{title: $title, body: $body} + (if ($labels | length) > 0 then {labels: $labels} else {} end)' \
    > "$payload_file"
else
  jq -n \
    --arg title "$title" \
    --rawfile body "$md_file" \
    --rawfile suffix "$att_md_file" \
    --argjson labels "$labels_json" \
    '{title: $title, body: ($body + $suffix)} + (if ($labels | length) > 0 then {labels: $labels} else {} end)' \
    > "$payload_file"
fi

body_len=$(jq -r '.body | length' "$payload_file")
if [ "$body_len" -gt "$max_body_chars" ]; then
  die "issue body is $body_len characters (exceeds GitHub's $max_body_chars-character limit)"
fi

http_code=$(curl --silent --show-error \
  -K "$auth_cfg" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  -H "Content-Type: application/json" \
  --data-binary "@$payload_file" \
  --output "$resp_file" \
  --write-out '%{http_code}' \
  "$api_url/repos/$repo/issues")

case "$http_code" in
  2*) ;;
  *)
    printf 'Error: failed to create GitHub issue (HTTP %s):\n' "$http_code" >&2
    cat "$resp_file" >&2
    printf '\n' >&2
    exit 1
    ;;
esac

issue_url=$(jq -r '.html_url // empty' "$resp_file")
issue_number=$(jq -r '.number // empty' "$resp_file")

# Step 3: If inline attachment didn't fit in the issue body, post it as a comment
if [ "$post_att_as_comment" -eq 1 ]; then
  [ -n "$issue_number" ] || die "issue created ($issue_url) but could not determine issue number to post attachment comment"
  jq -n --rawfile body "$att_md_file" '{body: $body}' > "$comment_payload_file"

  comment_resp="$tmp_dir/comment_response.json"
  http_code=$(curl --silent --show-error \
    -K "$auth_cfg" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "Content-Type: application/json" \
    --data-binary "@$comment_payload_file" \
    --output "$comment_resp" \
    --write-out '%{http_code}' \
    "$api_url/repos/$repo/issues/$issue_number/comments")

  case "$http_code" in
    2*) ;;
    *)
      printf 'Error: created issue %s, but failed to post attachment comment (HTTP %s):\n' "$issue_url" "$http_code" >&2
      cat "$comment_resp" >&2
      printf '\n' >&2
      exit 1
      ;;
  esac
fi

if [ -n "$issue_url" ]; then
  printf '%s\n' "$issue_url"
else
  cat "$resp_file"
fi
