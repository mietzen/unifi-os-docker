#!/usr/bin/env bash
#
# uos-latest.sh - resolve the current UniFi OS Server release from Ubiquiti's
# public firmware feed and keep uos-version.env in sync.
#
# Usage:
#   scripts/uos-latest.sh                 print the generated uos-version.env content
#   scripts/uos-latest.sh --check         compare the feed against uos-version.env
#   scripts/uos-latest.sh --write         rewrite uos-version.env from the feed
#   scripts/uos-latest.sh -w              same as --write
#   scripts/uos-latest.sh --help          show this help
#
# Exit codes:
#   0   success; for --check: uos-version.env already matches the feed, or the pinned
#       version is newer than the one the feed advertises (never auto-downgrade)
#   10  --check only: the feed advertises a newer or republished build
#   1   any other error (network, unexpected feed format, unreadable files, ...)
#
# Environment:
#   UOS_FEED_URL       override the firmware feed URL
#   UOS_FEED_FILE      read the feed JSON from this file instead of the API (offline use)
#   UOS_VERSION_FILE   path of the pinned env file (default: <repo>/uos-version.env)
#
# Requirements: bash, curl, jq (1.6 or newer). Works with the bash 3.2 that
# ships with macOS.

set -Eeuo pipefail

DEFAULT_FEED_URL='https://fw-update.ubnt.com/api/firmware-latest?filter=eq~~product~~unifi-os-server&filter=eq~~channel~~release'
FEED_URL="${UOS_FEED_URL:-${DEFAULT_FEED_URL}}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
VERSION_FILE="${UOS_VERSION_FILE:-${REPO_ROOT}/uos-version.env}"

KEYS='UOS_VERSION UOS_INSTALLER_URL_AMD64 UOS_INSTALLER_SHA256_AMD64 UOS_INSTALLER_URL_ARM64 UOS_INSTALLER_SHA256_ARM64'

VERSION_RE='^[0-9]{1,3}(\.[0-9]{1,3}){2}$'
DIGEST_RE='^[0-9a-f]{64}$'

PROGNAME="$(basename -- "$0")"
TMP_DIR=''

log() { printf '%s: %s\n' "${PROGNAME}" "$*"; }
die() {
  printf '%s: error: %s\n' "${PROGNAME}" "$*" >&2
  exit 1
}

cleanup() {
  if [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ]; then
    rm -rf -- "${TMP_DIR}"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: uos-latest.sh [--check | -w | --write] [--help]

Reads the UniFi OS Server (UOS) release feed published by Ubiquiti and
normalizes it into the UOS_VERSION / UOS_INSTALLER_URL_* /
UOS_INSTALLER_SHA256_* variables used by uos-version.env.

  (no option)  print the generated uos-version.env content to stdout
  --check      compare the feed against uos-version.env; exit 10 when the feed
               advertises a newer or republished build, 0 when the pin is
               current (a pin newer than the feed is never downgraded)
  -w, --write  rewrite uos-version.env from the feed

Environment:
  UOS_FEED_URL      override the firmware feed URL
  UOS_FEED_FILE     read the feed JSON from this file instead of the API
  UOS_VERSION_FILE  path of the pinned env file (default: <repo>/uos-version.env)
EOF
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

fetch_feed() {
  if [ -n "${UOS_FEED_FILE:-}" ]; then
    [ -r "${UOS_FEED_FILE}" ] || die "cannot read UOS_FEED_FILE: ${UOS_FEED_FILE}"
    cat -- "${UOS_FEED_FILE}"
    return 0
  fi
  need_cmd curl
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 120 "${FEED_URL}"
}

# --- firmware feed parsing (jq) ---------------------------------------------

# trim <string> - strip leading and trailing whitespace
trim() {
  printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# platform_fields <feed.json> <platform> - print version, installer URL and
# sha256_checksum of the last firmware entry for that platform, one per line
platform_fields() {
  jq -r --arg p "$2" '
    [ (._embedded? // {}) | (.firmware? // []) | .[]
      | select(type == "object" and .platform == $p) ]
    | .[-1]
    | if . == null then empty
      else ((.version? // "") | tostring),
           ((._links?.data?.href? // "") | tostring),
           ((.sha256_checksum? // "") | tostring)
      end
  ' "$1"
}

# feed_error <message> - the wording of the feed errors predates the jq parser
feed_error() { printf 'uos-latest: error: %s\n' "$*" >&2; exit 1; }

# render_from_feed <feed.json> - print the uos-version.env content for a feed payload
render_from_feed() {
  local feed_json jq_err entry_count arch platform fields version href digest
  local seen_version url_amd64 sha_amd64 url_arm64 sha_arm64
  feed_json="$1"
  jq_err="${TMP_DIR}/jq.err"

  if ! jq '.' "${feed_json}" >/dev/null 2>"${jq_err}"; then
    feed_error "firmware feed is not valid JSON: $(tr '\n' ' ' <"${jq_err}")"
  fi

  entry_count="$(jq -r '((._embedded? // {}) | (.firmware? // [])) | if type == "array" then length else 0 end' "${feed_json}")"
  [ -n "${entry_count}" ] || entry_count=0
  if [ "${entry_count}" -eq 0 ]; then
    feed_error "firmware feed contains no firmware entries"
  fi

  seen_version=''
  url_amd64=''; sha_amd64=''; url_arm64=''; sha_arm64=''

  for arch in AMD64 ARM64; do
    case "${arch}" in
    AMD64) platform='linux-x64' ;;
    ARM64) platform='linux-arm64' ;;
    esac

    fields="$(platform_fields "${feed_json}" "${platform}")" \
      || feed_error "failed to read the firmware feed: ${platform}"
    if [ -z "${fields}" ]; then
      feed_error "firmware feed has no ${platform} build"
    fi

    version=''; href=''; digest=''
    {
      IFS= read -r version || :
      IFS= read -r href || :
      IFS= read -r digest || :
    } <<< "${fields}"

    version="$(trim "${version}")"
    version="${version#[vV]}"
    # Must stay compatible with the release tag that .github/workflows/docker.yml
    # accepts: v<major>.<minor>.<patch>, one to three digits per component.
    if [[ ! "${version}" =~ ${VERSION_RE} ]]; then
      feed_error "unexpected ${platform} version in firmware feed: '${version}'"
    fi

    case "${href}" in
    https://*) ;;
    *) feed_error "unexpected ${platform} installer URL in firmware feed: '${href}'" ;;
    esac

    digest="$(trim "${digest}" | tr 'ABCDEF' 'abcdef')"
    if [[ ! "${digest}" =~ ${DIGEST_RE} ]]; then
      feed_error "unexpected ${platform} sha256_checksum in firmware feed: '${digest}'"
    fi

    if [ -n "${seen_version}" ] && [ "${seen_version}" != "${version}" ]; then
      if [[ "${seen_version}" > "${version}" ]]; then
        feed_error "architectures disagree on the release version: ${version}, ${seen_version}"
      fi
      feed_error "architectures disagree on the release version: ${seen_version}, ${version}"
    fi
    seen_version="${version}"

    case "${arch}" in
    AMD64) url_amd64="${href}"; sha_amd64="${digest}" ;;
    ARM64) url_arm64="${href}"; sha_arm64="${digest}" ;;
    esac
  done

  cat <<'EOF'
# UniFi OS Server (UOS) release pinned for the image build.
#
# Generated by scripts/uos-latest.sh --write from Ubiquiti's firmware feed
# (product "unifi-os-server", channel "release"). Do not edit by hand.
EOF
  printf 'UOS_VERSION=%s\n' "${seen_version}"
  printf 'UOS_INSTALLER_URL_AMD64=%s\n' "${url_amd64}"
  printf 'UOS_INSTALLER_SHA256_AMD64=%s\n' "${sha_amd64}"
  printf 'UOS_INSTALLER_URL_ARM64=%s\n' "${url_arm64}"
  printf 'UOS_INSTALLER_SHA256_ARM64=%s\n' "${sha_arm64}"
}

# env_get <file> <key> - print the value of KEY=... from an env file
env_get() {
  local line
  line="$(grep -E "^$2=" -- "$1" 2>/dev/null | tail -n 1 || :)"
  printf '%s' "${line#*=}"
}

# version_gt <a> <b> - true when dotted version a is numerically greater than b
version_gt() {
  jq -ne --arg a "$1" --arg b "$2" '
    def parts: split(".") | map(tonumber);
    ($a | parts) > ($b | parts)
  ' >/dev/null 2>&1
}

mode='print'
while [ $# -gt 0 ]; do
  case "$1" in
  --check) mode='check' ;;
  -w | --write) mode='write' ;;
  -h | --help)
    usage
    exit 0
    ;;
  --)
    shift
    break
    ;;
  *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done
if [ $# -gt 0 ]; then
  die "unexpected argument: $1 (try --help)"
fi

need_cmd jq

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/uos-latest.XXXXXX")"
feed_json="${TMP_DIR}/feed.json"
rendered="${TMP_DIR}/uos-version.env"

fetch_feed >"${feed_json}"
[ -s "${feed_json}" ] || die "empty response from the firmware feed"
render_from_feed "${feed_json}" >"${rendered}" || exit 1

case "${mode}" in
print)
  cat -- "${rendered}"
  ;;
write)
  new_version="$(env_get "${rendered}" UOS_VERSION)"
  if [ -f "${VERSION_FILE}" ] && cmp -s -- "${rendered}" "${VERSION_FILE}"; then
    log "${VERSION_FILE} is already up to date (UOS_VERSION=${new_version})"
    exit 0
  fi
  tmp_target="${VERSION_FILE}.tmp.$$"
  cp -- "${rendered}" "${tmp_target}"
  mv -f -- "${tmp_target}" "${VERSION_FILE}"
  log "wrote ${VERSION_FILE} (UOS_VERSION=${new_version})"
  ;;
check)
  [ -f "${VERSION_FILE}" ] || die "pinned version file not found: ${VERSION_FILE}"
  diffs=''
  for key in ${KEYS}; do
    expected="$(env_get "${rendered}" "${key}")"
    actual="$(env_get "${VERSION_FILE}" "${key}")"
    if [ "${expected}" != "${actual}" ]; then
      diffs="${diffs}  ${key}: ${actual:-<missing>} -> ${expected}"$'\n'
    fi
  done
  if [ -z "${diffs}" ]; then
    log "${VERSION_FILE} is up to date (UOS_VERSION=$(env_get "${VERSION_FILE}" UOS_VERSION))"
    exit 0
  fi
  new_version="$(env_get "${rendered}" UOS_VERSION)"
  pinned_version="$(env_get "${VERSION_FILE}" UOS_VERSION)"
  if [ -n "${pinned_version}" ] && version_gt "${pinned_version}" "${new_version}"; then
    log "pinned UOS_VERSION=${pinned_version} is newer than the firmware feed (${new_version}), not an update"
    exit 0
  fi
  printf '%s: update available in the firmware feed\n%s' "${PROGNAME}" "${diffs}"
  exit 10
  ;;
*)
  die "unknown mode: ${mode}"
  ;;
esac
