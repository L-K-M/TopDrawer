#!/usr/bin/env bash
set -euo pipefail
# Install an .rpm in clean Fedora and openSUSE containers and check it there.
# Usage:
#   scripts/test-rpm.sh app.rpm [command [argument...]]
#
# The command, for example `app --version`, runs after the installation.
# OPTIONAL_LIBRARIES names libraries that may be missing because the app
# loads them only on demand. RPM_TEST_IMAGES replaces the images. Needs Docker.

# The distributions' own registries: Docker Hub rate-limits shared runners.
IMAGES="${RPM_TEST_IMAGES:-quay.io/fedora/fedora:45 registry.opensuse.org/opensuse/tumbleweed}"

(($# >= 1)) || { echo "usage: scripts/test-rpm.sh app.rpm [command...]" >&2; exit 2; }
RPM="$1"
shift

# Runs in the containers, whose images have little more than bash and rpm.
# shellcheck disable=SC2016
CHECK='
cat > /tmp/app.rpm
# Without recommended packages: the hard dependencies have to suffice.
install_app() {
  if command -v dnf >/dev/null; then
    dnf -y -q --setopt=install_weak_deps=False --setopt=tsflags= install /tmp/app.rpm
  else
    zypper --non-interactive --quiet install --no-recommends --allow-unsigned-rpm /tmp/app.rpm
  fi
}
# Package mirrors fail now and then: try three times. openSUSE hands out one
# mirror per region, so after a failure its own server has to do.
for attempt in 1 2 3; do
  if install_app >/tmp/install.log 2>&1; then break; fi
  tail -n 40 /tmp/install.log >&2
  ((attempt < 3)) || exit 1
  echo "could not install the package (attempt $attempt)" >&2
  sleep $((attempt * 15))
  if [[ -d /etc/zypp/repos.d ]]; then
    sed -i "s#//download\.opensuse\.org/#//downloadcontent.opensuse.org/#" /etc/zypp/repos.d/*.repo
  fi
done

name=$(rpm -qp --qf "%{NAME}" /tmp/app.rpm)
rpm -V "$name"
mapfile -t files < <(rpm -ql "$name")

# The app finds its own libraries itself; ldd needs to be told.
declare -A directories=()
for file in "${files[@]}"; do
  if [[ "$file" == *.so* ]]; then directories["${file%/*}"]=1; fi
done
LD_LIBRARY_PATH=$(IFS=:; echo "${!directories[*]}")

missing=0
for file in "${files[@]}"; do
  [[ -f "$file" ]] || continue
  while read -r library arrow state; do
    [[ "$arrow $state" == "=> not found" ]] || continue
    [[ " ${OPTIONAL_LIBRARIES:-} " != *" $library "* ]] || continue
    echo "$file needs the missing library $library" >&2
    missing=1
  done < <(LD_LIBRARY_PATH="$LD_LIBRARY_PATH" ldd "$file" 2>/dev/null)
done
((missing == 0)) || exit 1
unset LD_LIBRARY_PATH

if (($#)); then "$@"; fi
echo "installed and checked $(rpm -q "$name")"
'

# Registries time out now and then: try three times.
download() {
  local attempt
  if docker image inspect "$1" >/dev/null 2>&1; then return; fi
  for attempt in 1 2 3; do
    docker pull --quiet "$1" >/dev/null && return
    echo "could not download $1 (attempt $attempt)" >&2
    sleep $((attempt * 15))
  done
  return 1
}

for image in $IMAGES; do
  echo "== $image: $(basename "$RPM")"
  download "$image"
  docker run --rm -i -e OPTIONAL_LIBRARIES "$image" bash -euo pipefail -c "$CHECK" bash "$@" < "$RPM"
done
