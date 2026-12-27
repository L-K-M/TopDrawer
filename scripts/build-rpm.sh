#!/usr/bin/env bash
set -euo pipefail
# Repack a release .deb as an .rpm for Fedora, openSUSE and related systems.
# The .rpm installs the files the .deb installs. Usage:
#   scripts/build-rpm.sh path/to/app_1.2.3_amd64.deb [output-directory]
#
# rpm/<package>.spec holds what a .deb cannot supply: the license tag, the
# dependencies under their rpm names and the file list. The libraries the
# programs link are found by rpmbuild. Needs dpkg-deb and rpmbuild
# (apt install rpm; dnf install dpkg rpm-build).
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() { echo "build-rpm.sh: $*" >&2; exit 1; }

(($# == 1 || $# == 2)) || die "usage: scripts/build-rpm.sh app.deb [output-directory]"
[[ -f "$1" ]] || die ".deb not found: $1"
DEB="$1"
OUT="${2:-$(dirname "$DEB")}"
for tool in dpkg-deb rpmbuild; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found"
done

NAME="$(dpkg-deb -f "$DEB" Package)"
SPEC="$ROOT/rpm/$NAME.spec"
[[ -f "$SPEC" ]] || die "$SPEC not found"

DEB_ARCH="$(dpkg-deb -f "$DEB" Architecture)"
case "$DEB_ARCH" in
  amd64) ARCH=x86_64 ;;
  arm64) ARCH=aarch64 ;;
  all) ARCH=noarch ;;
  *) die "unsupported architecture: $DEB_ARCH" ;;
esac

# Drop a Debian revision. rpm keeps '-' for its own release number. '~' sorts
# a prerelease before the final version in both formats.
VERSION="$(dpkg-deb -f "$DEB" Version)"
if [[ "$VERSION" =~ ^(.+)-[0-9]+$ ]]; then VERSION="${BASH_REMATCH[1]}"; fi
VERSION="${VERSION//-/\~}"
[[ "$VERSION" =~ ^[0-9][0-9A-Za-z.~+]*$ ]] || die "unsupported version: $VERSION"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
dpkg-deb -x "$DEB" "$WORK/payload"
# Files only Debian's own tools read.
rm -rf "$WORK/payload/usr/share/doc/$NAME"/changelog*.gz "$WORK/payload/usr/share/lintian"

# Character classes instead of backslashes: rpm macros swallow those.
#
# Debian and Ubuntu version libcurl's symbols and Fedora does not. The program
# runs with either library.
EXCLUDE='libcurl[.]so[.]4[(]CURL_OPENSSL_4[)]'
# The app's own libraries: never ask the system for them.
while IFS= read -r library; do
  EXCLUDE+="|${library//./[.]}"
done < <(find "$WORK/payload" -name '*.so*' -printf '%f\n' | sed 's/[.]so.*/.so/; s/+/[+]/g' | sort -u)

rpmbuild -bb --quiet --target "$ARCH" \
  --define "_topdir $WORK/rpmbuild" \
  --define "_dbpath $WORK/rpmdb" \
  --define "payload $WORK/payload" \
  --define "deb_version $VERSION" \
  --define "debug_package %{nil}" \
  --define "__os_install_post %{nil}" \
  --define "_build_id_links none" \
  --define "_binary_payload w19.zstdio" \
  --define "__provides_exclude_from ^/(opt|usr/lib)/.*[.]so" \
  --define "private_libraries $EXCLUDE" \
  --define "__requires_exclude ^(%{private_libraries}%{?optional_libraries:|%{optional_libraries}})" \
  "$SPEC"

RPM="$NAME-$VERSION-1.$ARCH.rpm"
mkdir -p "$OUT"
install -m 0644 "$WORK/rpmbuild/RPMS/$ARCH/$RPM" "$OUT/$RPM"
echo "Built $OUT/$RPM"
