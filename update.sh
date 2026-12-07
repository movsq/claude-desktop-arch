#!/usr/bin/env bash
# Bump the PKGBUILD to a Claude Desktop release published in Anthropic's apt
# repository, taking the .deb checksums from the repository's own index rather
# than from a local download.
#
# The index is trusted only after its signature is checked: the signed release
# index -- InRelease, or Release with its detached Release.gpg -- is verified
# against the pinned Anthropic release key, only its signed text is parsed,
# and its Valid-Until is honoured; the Packages files are verified against the
# SHA256 listed in it, and the .deb checksums that land in the PKGBUILD come
# from there.
#
#   ./update.sh              bump to the newest version
#   ./update.sh 1.32352.1    pin a specific version (the only way to go back)
#   ./update.sh --no-verify  skip the OpenPGP check (HTTPS only)
#   ./update.sh --check      report only, change nothing
#
# --check exits 0 when there is nothing to do, 10 when upstream has published
# a version newer than the PKGBUILD, 11 when the PKGBUILD is current but the
# installed package is behind it, 12 when the newest published version is
# older than the PKGBUILD's, and 13 when it would have said 0 or 12 but cannot
# vouch for it: the index has expired, its Valid-Until will not parse, or
# --no-verify skipped the signature check. Any other non-zero exit is an error.

set -euo pipefail

readonly BASE='https://downloads.claude.ai/claude-desktop'
readonly APT="${BASE}/apt/stable"
readonly KEY_URL="${BASE}/key.asc"
# https://code.claude.com/docs/en/desktop-linux
readonly KEY_FPR='31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE'

cd "$(dirname "$(readlink -f "$0")")"

verify=1
check=0
want=''
for arg in "$@"; do
  case "$arg" in
    --no-verify) verify=0 ;;
    --check) check=1 ;;
    # The header comment, up to the first line that is not one.
    -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *) want="$arg" ;;
  esac
done

die() { echo "update.sh: $*" >&2; exit 1; }

# Progress, not output: it belongs on stderr, where it still reaches the
# terminal but stays out of what a caller captures. --check's one line of
# stdout ends up in a desktop notification, where a leading banner would push
# the versions off the end of it.
say() { echo "$*" >&2; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Download $1 to $2. Returns 1 when the server says the file does not exist
# (404 or 410), so the caller can try something else; any other failure, an
# HTTP error or no connection at all, dies naming the URL.
try_fetch() {
  local code
  code=$(curl -sSL -o "$2" -w '%{http_code}' "$1" 2>"$tmp/curl.err") \
    || die "download failed: $1 ($(<"$tmp/curl.err"))"
  case $code in
    2??)     return 0 ;;
    404|410) rm -f "$2"; return 1 ;;
    *)       die "download failed: $1 (HTTP $code)" ;;
  esac
}

fetch() { try_fetch "$1" "$2" || die "download failed: $1 (not found)"; }

# True when version $1 sorts strictly after $2.
newer() { [[ $1 != "$2" && $(printf '%s\n' "$1" "$2" | sort -V | tail -n1) == "$1" ]]; }

# --- signed repository index -------------------------------------------------

# A Debian repository signs its release index either inline, as InRelease, or
# detached, as Release plus Release.gpg (Anthropic switched to the latter in
# late 2026). Like apt, take InRelease whenever it is served and the detached
# pair otherwise. That also means an old InRelease left on the server would win
# over a newer Release until its Valid-Until passes; apt has the same blind spot.
#
# Either way $tmp/Release ends up holding the text everything below parses:
# for the detached form the download itself, which its signature covers whole;
# for InRelease what gpgv extracts from inside the signature.
fetch_detached() {
  fetch "${APT}/dists/stable/Release" "$tmp/Release"
  fetch "${APT}/dists/stable/Release.gpg" "$tmp/Release.gpg"
}
if try_fetch "${APT}/dists/stable/InRelease" "$tmp/InRelease"; then
  form=InRelease
  say "==> inline InRelease index"
else
  form=Release
  say "==> no InRelease (not found); using detached Release + Release.gpg"
  fetch_detached
fi

# Set when the index cannot vouch for being the current one. Before a PKGBUILD
# rewrite an expired or unparsable Valid-Until is fatal; --no-verify, which
# trusts nothing anyway, sets this only for --check's sake. Under --check none
# of it may be fatal: check-update.sh drops errors without a notification, so
# dying would silence the notifier exactly when its answer is least reliable.
# --check instead prints this as a warning and turns the verdicts it
# undermines, 0 and 12, into exit 13.
doubt=''

if (( verify )); then
  command -v gpg >/dev/null || die "gpg not found (install gnupg, or pass --no-verify)"
  fetch "$KEY_URL" "$tmp/key.asc"

  # gpgv accepts a signature from any key in its keyring, so checking the
  # file's first fingerprint is not enough: a key.asc carrying the real key
  # followed by a second one would pass that check and let the second key sign.
  # Refuse more than one primary key here, and below require that the
  # signature itself was made by the pinned key or one of its subkeys.
  npub=$(gpg --show-keys --with-colons "$tmp/key.asc" | awk -F: '$1=="pub"' | wc -l)
  (( npub == 1 )) || die "key file holds $npub primary keys, expected exactly 1"
  got_fpr=$(gpg --show-keys --with-colons "$tmp/key.asc" | awk -F: '$1=="fpr"{print $10; exit}')
  [[ $got_fpr == "$KEY_FPR" ]] \
    || die "signing key fingerprint mismatch: got ${got_fpr:-none}, expected $KEY_FPR"

  gpg --dearmor < "$tmp/key.asc" > "$tmp/keyring.gpg"
  if [[ $form == InRelease ]]; then
    # Parse only what gpgv writes out: a clearsigned file can carry unsigned
    # lines around the signature that gpgv still passes.
    status=$(gpgv --status-fd 1 --keyring "$tmp/keyring.gpg" --output "$tmp/Release" \
               "$tmp/InRelease" 2>/dev/null) \
      || die "InRelease signature verification failed"
  else
    verify_detached() {
      gpgv --status-fd 1 --keyring "$tmp/keyring.gpg" "$tmp/Release.gpg" "$tmp/Release" 2>/dev/null
    }
    # The pair takes two requests, so an index regenerated between them leaves
    # a signature that does not match. Fetch both once more before calling it
    # a bad signature.
    if ! status=$(verify_detached); then
      say "==> Release signature did not verify; fetching the pair again"
      fetch_detached
      status=$(verify_detached) \
        || die "Release signature verification failed, twice in a row"
    fi
  fi
  # VALIDSIG's last field is the fingerprint of the signing key's primary key.
  awk -v want="$KEY_FPR" '$2 == "VALIDSIG" && $NF == want { ok = 1 } END { exit !ok }' \
      <<<"$status" \
    || die "${form} is not signed by the pinned key $KEY_FPR"
  say "==> ${form} signature OK (${KEY_FPR})"

  # A validly signed but old index replayed by a mirror or proxy would hide
  # every release since, so honour the expiry signed into it, as apt does. As
  # in apt, a missing Valid-Until means no expiry; one that will not parse
  # counts as passed, since the index's age is then unknown either way.
  until=$(sed -n 's/^Valid-Until: //p' "$tmp/Release")
  if [[ -n $until ]]; then
    if ! until_s=$(date -d "$until" +%s 2>/dev/null); then
      doubt="cannot parse the index's Valid-Until ($until)"
    elif (( until_s < $(date +%s) )); then
      doubt="the index expired at $until"
    fi
  fi
  if [[ -n $doubt ]]; then
    (( check )) || die "${doubt}; refusing a stale index"
    say "==> WARNING: ${doubt}"
  fi
else
  say "==> skipping signature verification (--no-verify)"
  # Nothing is trusted under --no-verify; an InRelease is parsed as fetched.
  [[ $form == Release ]] || cp "$tmp/InRelease" "$tmp/Release"
  doubt='signature verification was skipped (--no-verify)'
fi

# SHA256 the signed Release text claims for a file under its SHA256: section.
index_sha() {
  awk -v want="$1" '
    /^SHA256:/ { in_sha = 1; next }
    /^[^ ]/    { in_sha = 0 }
    in_sha && $3 == want { print $1; exit }
  ' "$tmp/Release"
}

# --- newest version, and its .deb checksum, per architecture -----------------

declare -A sha_of
version=''
by_hash=$(sed -n 's/^Acquire-By-Hash: //p' "$tmp/Release")

for debarch in amd64 arm64; do
  rel="main/binary-${debarch}/Packages"
  expected=$(index_sha "$rel")
  if (( verify )) && [[ -z $expected ]]; then
    die "${form} does not list $rel"
  fi

  # With Acquire-By-Hash the repository also serves each Packages file under
  # its hash, so this gets the copy the index lists even while the plain path
  # is mid-update. The plain path is the fallback, as in apt.
  if [[ $by_hash == yes && -n $expected ]] \
     && try_fetch "${APT}/dists/stable/main/binary-${debarch}/by-hash/SHA256/${expected}" \
                  "$tmp/Packages.$debarch"; then
    :
  else
    fetch "${APT}/dists/stable/${rel}" "$tmp/Packages.$debarch"
  fi

  if (( verify )); then
    actual=$(sha256sum "$tmp/Packages.$debarch" | cut -d' ' -f1)
    [[ $actual == "$expected" ]] || die "$rel checksum mismatch"
  fi

  # One "version sha256 filename" line per stanza, oldest first.
  awk -v RS='' '
    {
      ver = sha = fn = ""
      n = split($0, line, "\n")
      for (i = 1; i <= n; i++) {
        if (line[i] ~ /^Version: /)  ver = substr(line[i], 10)
        if (line[i] ~ /^SHA256: /)   sha = substr(line[i], 9)
        if (line[i] ~ /^Filename: /) fn  = substr(line[i], 11)
      }
      if (ver != "" && sha != "" && fn != "") print ver, sha, fn
    }
  ' "$tmp/Packages.$debarch" | sort -V > "$tmp/list.$debarch"

  [[ -s $tmp/list.$debarch ]] || die "no packages found for $debarch"

  if [[ -n $want ]]; then
    row=$(awk -v v="$want" '$1 == v' "$tmp/list.$debarch")
    [[ -n $row ]] || die "version $want is not published for $debarch"
  else
    row=$(tail -n1 "$tmp/list.$debarch")
  fi

  read -r ver sha fn <<<"$row"

  # The PKGBUILD builds this URL itself; make sure upstream has not moved the pool.
  [[ $fn == "pool/main/c/claude-desktop/claude-desktop_${ver}_${debarch}.deb" ]] \
    || die "unexpected pool path for $debarch: $fn"

  if [[ -z $version ]]; then
    version=$ver
  elif [[ $version != "$ver" ]]; then
    die "newest version differs per architecture ($version vs $ver); pass one explicitly"
  fi

  sha_of[$debarch]=$sha
done

current=$(awk -F= '$1 == "pkgver" { print $2; exit }' PKGBUILD)

# --- check mode: report, touch nothing ---------------------------------------

if (( check )); then
  # pacman -Q needs no database lock, so this is safe to run while pacman holds
  # one -- which is exactly when check-update.sh calls it. It exits 1 when the
  # package is not installed, which pipefail would turn into set -e ending the
  # script with no output; not installed is an answer here, not an error.
  installed=$(pacman -Q claude-desktop-bin 2>/dev/null | awk '{print $2}') || installed=''
  rel=$(awk -F= '$1 == "pkgrel" { print $2; exit }' PKGBUILD)
  echo "published ${version} | PKGBUILD ${current}-${rel} | installed ${installed:-none}"
  # Second line, so a notification shows it next to the versions.
  if [[ -n $doubt ]]; then
    echo "warning: ${doubt}"
  fi

  # Older than the PKGBUILD: from an index that vouches for itself the likely
  # cause is upstream withdrawing a release; otherwise an old copy of the index
  # explains it just as well.
  if newer "$current" "$version"; then
    if [[ -n $doubt ]]; then
      echo "the index lists an older release than the PKGBUILD, but may be an old copy"
      exit 13
    fi
    echo "the newest published release is older than the PKGBUILD"
    exit 12
  fi
  if [[ $current != "$version" ]]; then
    echo "a newer release has been published"
    exit 10
  fi
  # The whole pkgver-pkgrel: a packaging-only change bumps pkgrel alone, and
  # the installed -1 is then just as stale as an older version would be.
  if [[ $installed != "${version}-${rel}" ]]; then
    echo "the PKGBUILD is current but the installed package is not"
    exit 11
  fi
  # 10 and 11 above are shown with the warning; exit 0 would not be.
  if [[ -n $doubt ]]; then
    echo "no newer release in this index, but it may be an old copy"
    exit 13
  fi
  echo "up to date"
  exit 0
fi

# --- rewrite the PKGBUILD ----------------------------------------------------

# Going back is allowed only when asked for by name: a bare bump that would
# land on an older version means the index changed under us, not that the
# user wants a downgrade.
if newer "$current" "$version"; then
  [[ -n $want ]] || die "newest published version $version is older than the PKGBUILD's $current; pass it explicitly to downgrade"
  say "==> downgrading ${current} -> ${version}"
elif [[ $current == "$version" ]]; then
  say "==> already at $version; refreshing checksums and .SRCINFO"
else
  say "==> ${current} -> ${version}"
fi

sed -i \
  -e "s|^pkgver=.*|pkgver=${version}|" \
  -e "s|^sha256sums_x86_64=.*|sha256sums_x86_64=('${sha_of[amd64]}')|" \
  -e "s|^sha256sums_aarch64=.*|sha256sums_aarch64=('${sha_of[arm64]}')|" \
  PKGBUILD

# A new upstream version always starts back at pkgrel=1; a checksum-only
# refresh leaves the packaging revision alone.
[[ $current == "$version" ]] || sed -i 's|^pkgrel=.*|pkgrel=1|' PKGBUILD

makepkg --printsrcinfo > .SRCINFO

say "==> PKGBUILD and .SRCINFO updated to ${version}"
