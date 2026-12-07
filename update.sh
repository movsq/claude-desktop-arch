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
# older than the PKGBUILD's, and 13 when it would have said 0 or 12 but the
# index has expired or its Valid-Until will not parse, so that verdict cannot
# be trusted. Any other non-zero exit is an error.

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
    # The header comment up to its first non-comment line, rather than a fixed
    # line range that silently truncates the moment the header grows.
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

fetch() { curl -fsSL "$1" -o "$2" || die "download failed: $1"; }

# Same, but "upstream does not publish this" is an answer rather than an error.
# curl reports HTTP errors as exit 22 and transport failures (DNS, connection
# refused, timeout) as other codes; only the former can be an answer, so the
# latter still dies, naming the URL that actually failed rather than the next
# one tried. curl's own message is held back until it turns out to matter, so
# the expected 404 stays quiet. A 5xx is exit 22 too and so also falls back,
# which is harmless: the fallback is signed and announced just the same.
try_fetch() {
  local rc=0 err
  err=$(curl -fsSL "$1" -o "$2" 2>&1) || rc=$?
  (( rc == 0 )) && return 0
  (( rc == 22 )) || die "download failed: $1${err:+ ($err)}"
  return 1
}

# True when version $1 sorts strictly after $2.
newer() { [[ $1 != "$2" && $(printf '%s\n' "$1" "$2" | sort -V | tail -n1) == "$1" ]]; }

# --- signed repository index -------------------------------------------------

# A Debian repository signs its release index either inline as InRelease or
# detached as Release plus Release.gpg. Anthropic published InRelease at least
# until 22 November 2026, and by 7 December had switched to the detached pair;
# apt reads whichever is there and so does this, InRelease first. Which one was
# used is said out loud, so that a later failure cannot be read as the only
# thing that went wrong when the first form was missing too.
#
# Either way $tmp/Release ends up holding the text everything below parses:
# for the detached form the download itself, which its signature covers whole;
# for InRelease what gpgv extracts from inside the signature.
sig=''
if try_fetch "${APT}/dists/stable/InRelease" "$tmp/InRelease"; then
  form=InRelease
  say "==> inline InRelease index"
else
  form=Release
  say "==> no InRelease; falling back to detached Release + Release.gpg"
  fetch "${APT}/dists/stable/Release" "$tmp/Release"
  sig="$tmp/Release.gpg"
  fetch "${APT}/dists/stable/Release.gpg" "$sig"
fi

# Set when the index's freshness cannot be established: fatal before the
# PKGBUILD is rewritten, reported instead under --check (see below).
stale=''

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
  # Everything below reads signed text alone: a clearsigned file can carry
  # unsigned lines around the signature, gpgv still passes it, and parsing the
  # file itself would read those too. For InRelease that means gpgv's --output;
  # a detached signature covers Release whole, so it is read as fetched.
  if [[ -n $sig ]]; then
    status=$(gpgv --status-fd 1 --keyring "$tmp/keyring.gpg" "$sig" "$tmp/Release" 2>/dev/null) \
      || die "${form} signature verification failed"
  else
    status=$(gpgv --status-fd 1 --keyring "$tmp/keyring.gpg" --output "$tmp/Release" \
               "$tmp/InRelease" 2>/dev/null) \
      || die "${form} signature verification failed"
  fi
  # VALIDSIG's last field is the fingerprint of the signing key's primary key.
  awk -v want="$KEY_FPR" '$2 == "VALIDSIG" && $NF == want { ok = 1 } END { exit !ok }' \
      <<<"$status" \
    || die "${form} is not signed by the pinned key $KEY_FPR"
  say "==> ${form} signature OK (${KEY_FPR})"

  # A validly signed but old index replayed by a mirror or proxy would hide
  # every release since, so honour the expiry Anthropic signs into it, as apt
  # does. apt treats a missing Valid-Until as no expiry; so does this. A value
  # that will not parse is treated like a passed one, since either way the
  # index's freshness cannot be established. LC_ALL=C because the index spells
  # its month and day names in English whatever the local locale is.
  #
  # Before a PKGBUILD rewrite that is fatal. Under --check it must not be:
  # check-update.sh drops errors without a notification, so dying here would
  # make the notifier go quiet exactly when its answer is least reliable.
  # --check reports it instead, and turns the verdicts a stale index cannot
  # vouch for into exit 13.
  until=$(sed -n 's/^Valid-Until: //p' "$tmp/Release")
  if [[ -n $until ]]; then
    if ! until_s=$(LC_ALL=C date -d "$until" +%s 2>/dev/null); then
      stale="cannot parse the index's Valid-Until ($until)"
    elif (( until_s < $(date +%s) )); then
      stale="the index expired at $until"
    fi
  fi
  if [[ -n $stale ]]; then
    (( check )) || die "${stale}; refusing a stale index (--no-verify skips this check)"
    say "==> WARNING: ${stale}"
  fi
else
  say "==> skipping signature verification (--no-verify)"
  # Nothing is trusted under --no-verify; an InRelease is parsed as fetched.
  [[ -n $sig ]] || cp "$tmp/InRelease" "$tmp/Release"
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

for debarch in amd64 arm64; do
  rel="main/binary-${debarch}/Packages"
  fetch "${APT}/dists/stable/${rel}" "$tmp/Packages.$debarch"

  if (( verify )); then
    expected=$(index_sha "$rel")
    [[ -n $expected ]] || die "${form} does not list $rel"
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
  # Right under the versions, which is what a notification shows first. Not
  # && : an empty $stale would fail the list and errexit would end the script,
  # turning the warning into the silence it exists to prevent.
  if [[ -n $stale ]]; then
    echo "warning: ${stale}, so this may not reflect the newest release"
  fi

  # Older than the PKGBUILD: with the index verified and unexpired, the likely
  # cause is upstream withdrawing a release, which is worth hearing about. With
  # an expired one, a stale copy explains it just as well, so it is not
  # reported as a withdrawal.
  if newer "$current" "$version"; then
    if [[ -n $stale ]]; then
      echo "the index lists an older release than the PKGBUILD, and its freshness is unconfirmed"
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
  # 10 and 11 above already reach the notification, warning line included; a
  # bare "up to date" (exit 0) would be dropped, and it is exactly the verdict
  # a stale index cannot vouch for.
  if [[ -n $stale ]]; then
    echo "up to date as far as an index of unconfirmed freshness can tell"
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
