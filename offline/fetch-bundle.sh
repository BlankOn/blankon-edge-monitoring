#!/bin/bash
# fetch-bundle.sh OUT: download everything blankon-edge-monitoring-setup
# needs, so that blankon-edge-monitoring-offline installs every service with
# no network. debian/rules runs it during the package build, which needs
# network; root is not needed and nothing outside OUT and a temporary
# directory is changed. Build-Depends brings the tools (curl, git, nodejs,
# apt-utils). OUT ends up as /usr/share/blankon-edge-monitoring/offline.
#
# GitHub's API is not used (it limits unauthenticated clients): versions
# come from git ls-remote. KUMA_VERSION or MIKHMON_REF in the environment
# pin Uptime Kuma's release tag or Mikhmon's commit.
#
#   repo/             a flat apt repository: every service's packages with
#                     their whole dependency closure (the BlankOn archive,
#                     ntop's repository for ntopng, Cloudflare's for
#                     cloudflared), plus Pi-hole's dependencies
#   pihole/           Pi-hole's installer, patched to read the files below
#                     instead of GitHub; bare clones of its core and web
#                     repositories; FTL and its MAC vendor database; the
#                     default blocklist
#   uptime-kuma.tar.gz  a ready /opt/uptime-kuma: release, node_modules
#                     (built against the archive's Node.js) and web interface
#   mikhmon.tar.gz    Mikhmon's source
#   keys/             ntop's and Cloudflare's repository keys
#   apt.conf, sources.list  apt settings that use repo/ only
#   VERSIONS          what was bundled
set -euo pipefail
OUT=${1:?usage: fetch-bundle.sh OUT}
DEST=/usr/share/blankon-edge-monitoring/offline  # where OUT is installed
ARCH=$(dpkg --print-architecture)
[ "$ARCH" = amd64 ] || { echo "only amd64 is bundled (FTL, Node.js modules)"; exit 1; }

# The archive the bundle is taken from. It must be the one the installed
# system uses (/etc/blankon/archive.conf, production): ntop's ntopng is built
# for Debian 13 and needs libraries (libsnmp40t64, libsodium23) that a newer
# archive, such as the one a package builder may use, no longer carries. Do
# not take the builder's own sources here.
ARCHIVE_URI=${BUNDLE_ARCHIVE_URI:-https://arsip.blankonlinux.id/sinambung/}
ARCHIVE_SUITE=${BUNDLE_ARCHIVE_SUITE:-sinambung}
ARCHIVE_AREAS=${BUNDLE_ARCHIVE_AREAS:-main restricted extras restricted-firmware}
ARCHIVE_KEYRING=/usr/share/keyrings/blankon-archive-keyring.gpg
NTOP_URL=https://packages.ntop.org/apt-stable/trixie
CF_URL=https://pkg.cloudflare.com
PIHOLE_INSTALLER_URL=https://install.pi-hole.net
KUMA_REPO=louislam/uptime-kuma
MIKHMON_REPO=laksa19/mikhmonv3
BLOCKLIST_URL=https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts

# The packages blankon-edge-monitoring-setup installs (svc_needs), and what
# the offline package itself and Pi-hole's installer need.
SERVICE_PKGS="unbound dns-root-data nodejs iputils-ping ntopng lighttpd php-cgi php-cli
fail2ban nftables cloudflared docker.io docker-cli docker-compose mrtg snmpd"
SELF_PKGS="bash ca-certificates curl iproute2 passwd systemd tar whiptail"

for tool in curl git node apt-ftparchive perl; do
	command -v "$tool" >/dev/null || { echo "fetch-bundle.sh needs $tool (see Build-Depends)"; exit 1; }
done
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME=$TMP/home npm_config_cache=$TMP/npm-cache
mkdir -p "$HOME"
rm -rf "$OUT"
install -d "$OUT/repo" "$OUT/pihole/ftl" "$OUT/keys"
OUT=$(cd "$OUT" && pwd -P)  # absolute: apt needs absolute key paths
fetch() { curl -fsSL --retry 3 --retry-delay 5 "$@"; }
remote_ref() { git ls-remote "$1" "$2" | cut -f1 | head -n1; }  # remote_ref URL REF

echo "== ntop's and Cloudflare's repository keys"
fetch "$NTOP_URL/all/apt-ntop-stable.deb" -o "$TMP/apt-ntop.deb"
dpkg-deb -x "$TMP/apt-ntop.deb" "$TMP/apt-ntop"
install -m 644 "$TMP/apt-ntop/usr/share/keyrings/ntop-archive-keyring.gpg" "$OUT/keys/ntop.gpg"
fetch "$CF_URL/cloudflare-main.gpg" -o "$OUT/keys/cloudflare.gpg"
# Setup adds these repositories too (signed by these keys), so ntopng and
# cloudflared get updates once the machine is online.

echo "== package lists"
# A private apt: the production archive plus ntop's and Cloudflare's, its
# own lists and cache, and an empty dpkg status, so the dependency closure
# below counts nothing as installed.
A=$TMP/apt
install -d "$A/lists/partial" "$A/cache/archives/partial" "$A/sources.list.d"
: > "$A/status"
if [ -f "$ARCHIVE_KEYRING" ]; then ARCHIVE_OPT="signed-by=$ARCHIVE_KEYRING"; else ARCHIVE_OPT="trusted=yes"; fi
echo "deb [$ARCHIVE_OPT] $ARCHIVE_URI $ARCHIVE_SUITE $ARCHIVE_AREAS" > "$A/sources.list"
cat > "$A/sources.list.d/bundle.list" <<EOF
deb [signed-by=$OUT/keys/ntop.gpg] $NTOP_URL/ x64/
deb [signed-by=$OUT/keys/ntop.gpg] $NTOP_URL/ all/
deb [signed-by=$OUT/keys/cloudflare.gpg] $CF_URL/cloudflared any main
EOF
cat > "$A/apt.conf" <<EOF
Dir::State "$A";
Dir::State::Lists "$A/lists";
Dir::State::status "$A/status";
Dir::Cache "$A/cache";
Dir::Etc::SourceList "$A/sources.list";
Dir::Etc::SourceParts "$A/sources.list.d";
Debug::NoLocking "true";
APT::Sandbox::User "$(id -un)";
APT::Architecture "$ARCH";
APT::Architectures { "$ARCH"; };
EOF
export APT_CONFIG=$A/apt.conf
apt-get update -qq

echo "== Pi-hole's installer and its dependencies"
fetch "$PIHOLE_INSTALLER_URL" -o "$TMP/basic-install.sh"
# Depends: of the pihole-meta package it builds; the first of each "a|b".
PIHOLE_PKGS=$(sed -n '/^PIHOLE_META_PACKAGE_CONTROL_APT=/,/^)/s/^Depends: //p' "$TMP/basic-install.sh" \
	| tr ',' '\n' | sed 's/|.*//; s/ //g' | grep . | xargs)
[ -n "$PIHOLE_PKGS" ] || { echo "Pi-hole's dependency list not found in its installer"; exit 1; }

# Some of these names are virtual (Pi-hole asks for "awk", provided by mawk,
# gawk and original-awk). Its pihole-meta package lets apt choose, but apt
# refuses a virtual name with several providers when asked to install it,
# and the closure below skips virtual names. Take one real provider
# instead: the one a stock system has (Priority required or important,
# mawk for awk), else the first.
# apt-cache show exits 0, printing nothing, for a purely virtual name.
pkg_info() { apt-cache show --no-all-versions "$1" 2>/dev/null; }
is_real() { pkg_info "$1" | grep -q '^Package:'; }
real_name() {  # real_name NAME: NAME, or the provider chosen for it
	local p best="" prio
	if is_real "$1"; then echo "$1"; return; fi
	for p in $(apt-cache showpkg "$1" | sed -n '/^Reverse Provides:/,$p' | sed 1d | cut -d' ' -f1 | sort -u); do
		is_real "$p" || continue
		prio=$(pkg_info "$p" | sed -n 's/^Priority: //p')
		case $prio in required|important) best=$p; break ;; esac
		[ -n "$best" ] || best=$p
	done
	[ -n "$best" ] || { echo "no package provides $1" >&2; return 1; }
	echo "virtual $1: bundling $best" >&2
	echo "$best"
}
names=""
for p in $PIHOLE_PKGS; do names+=" $(real_name "$p")" || exit 1; done
PIHOLE_PKGS=${names# }
echo "Pi-hole needs: $PIHOLE_PKGS"

echo "== the dependency closure"
# Everything, installed in this container or not: the target system may
# lack any of it. Virtual names (<...>) and names without a package are
# skipped.
# shellcheck disable=SC2086
apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts --no-breaks \
	--no-replaces --no-enhances $SERVICE_PKGS $PIHOLE_PKGS $SELF_PKGS \
	| grep -v '^ ' | grep -v '^<' | sort -u > "$TMP/closure"
: > "$TMP/real"
while read -r p; do
	is_real "$p" && echo "$p" >> "$TMP/real"
done < "$TMP/closure"
echo "$(wc -l < "$TMP/real") packages"
# Names some package depends on that no source provides: they would be left
# out of the bundle without a word, so say it.
comm -23 "$TMP/closure" <(sort -u "$TMP/real") | sed 's/^/note: no package named /' >&2 || true
(cd "$OUT/repo" && xargs -a "$TMP/real" apt-get download -qq)
(cd "$OUT/repo" && apt-ftparchive packages . > Packages && gzip -9k Packages)
echo "repo: $(du -sh "$OUT/repo" | cut -f1)"

echo "== checking that the bundle installs on its own"
# What setup will do on a machine with nothing installed: install every
# service from repo/ alone. A dependency missing from the bundle fails the
# build here instead of on the user's machine.
V=$TMP/verify
install -d "$V/lists/partial" "$V/cache/archives/partial"
: > "$V/status"
echo "deb [trusted=yes] file:$OUT/repo ./" > "$V/sources.list"
cat > "$V/apt.conf" <<EOF
Dir::State "$V";
Dir::State::Lists "$V/lists";
Dir::State::status "$V/status";
Dir::Cache "$V/cache";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
Dir::Etc::SourceList "$V/sources.list";
Dir::Etc::SourceParts "/nonexistent";
Debug::NoLocking "true";
APT::Sandbox::User "$(id -un)";
APT::Architecture "$ARCH";
APT::Architectures { "$ARCH"; };
EOF
# shellcheck disable=SC2086
if ! APT_CONFIG=$V/apt.conf apt-get update -qq ||
	! APT_CONFIG=$V/apt.conf apt-get install -s --no-install-recommends $SERVICE_PKGS $PIHOLE_PKGS $SELF_PKGS >"$TMP/verify.out" 2>&1; then
	tail -30 "$TMP/verify.out" >&2
	echo "the bundle cannot install its own services (see above)" >&2
	exit 1
fi
echo "ok"

echo "== Pi-hole's repositories, FTL and blocklist"
git clone -q --bare --single-branch --branch master https://github.com/pi-hole/pi-hole.git "$OUT/pihole/pi-hole.git"
git clone -q --bare --single-branch --branch master https://github.com/pi-hole/web.git "$OUT/pihole/web.git"
fetch https://github.com/pi-hole/ftl/releases/latest/download/pihole-FTL-amd64 -o "$OUT/pihole/ftl/pihole-FTL-amd64"
fetch https://github.com/pi-hole/ftl/releases/latest/download/pihole-FTL-amd64.sha1 -o "$OUT/pihole/ftl/pihole-FTL-amd64.sha1"
(cd "$OUT/pihole/ftl" && sha1sum -c pihole-FTL-amd64.sha1)
fetch https://ftl.pi-hole.net/macvendor.db -o "$OUT/pihole/ftl/macvendor.db"
fetch "$BLOCKLIST_URL" -o "$OUT/pihole/blocklist-hosts"

# The installer, reading all of the above from $DEST. Each replacement must
# hit, or the installer changed and this needs a look.
patch_installer() {  # patch_installer OLD NEW
	local n
	n=$(grep -cF -- "$1" "$TMP/basic-install.sh" || true)
	[ "$n" -ge 1 ] || { echo "Pi-hole's installer no longer contains: $1"; exit 1; }
	OLD=$1 NEW=$2 perl -0pi -e 's/\Q$ENV{OLD}\E/$ENV{NEW}/g' "$TMP/basic-install.sh"
}
patch_installer 'piholeGitUrl="https://github.com/pi-hole/pi-hole.git"' "piholeGitUrl=\"file://$DEST/pihole/pi-hole.git\""
patch_installer 'webInterfaceGitUrl="https://github.com/pi-hole/web.git"' "webInterfaceGitUrl=\"file://$DEST/pihole/web.git\""
patch_installer 'url="https://github.com/pi-hole/ftl/releases/latest/download"' "url=\"file://$DEST/pihole/ftl\""
patch_installer '"https://ftl.pi-hole.net/macvendor.db"' "\"file://$DEST/pihole/ftl/macvendor.db\""
patch_installer "$BLOCKLIST_URL" "file://$DEST/pihole/blocklist-hosts"
install -m 755 "$TMP/basic-install.sh" "$OUT/pihole/basic-install.sh"

echo "== Uptime Kuma"
# The highest release tag (x.y.z, no beta). Its modules are built here,
# against the archive's Node.js, the one the target runs.
if [ -z "${KUMA_VERSION:-}" ]; then
	KUMA_VERSION=$(git ls-remote --tags --refs "https://github.com/$KUMA_REPO.git" \
		| sed -n 's#.*refs/tags/\([0-9]*\.[0-9]*\.[0-9]*\)$#\1#p' | sort -V | tail -n1)
fi
[ -n "$KUMA_VERSION" ] || { echo "Uptime Kuma's latest release not found"; exit 1; }
echo "Uptime Kuma $KUMA_VERSION, Node.js $(node --version)"
npm_url=$(fetch https://registry.npmjs.org/npm/latest | node -p 'JSON.parse(require("fs").readFileSync(0, "utf8")).dist.tarball')
install -d "$TMP/npm" "$TMP/kuma"
fetch "$npm_url" | tar -xz -C "$TMP/npm" --strip-components=1
fetch "https://github.com/$KUMA_REPO/archive/refs/tags/$KUMA_VERSION.tar.gz" | tar -xz -C "$TMP/kuma" --strip-components=1
(cd "$TMP/kuma" && node "$TMP/npm/bin/npm-cli.js" ci \
	--omit dev --no-audit --no-fund --no-update-notifier)
(cd "$TMP/kuma" && node extra/download-dist.js)
[ -f "$TMP/kuma/dist/index.html" ] || { echo "Uptime Kuma's dist/ is missing"; exit 1; }
tar -czf "$OUT/uptime-kuma.tar.gz" -C "$TMP/kuma" .

echo "== Mikhmon"
MIKHMON_SHA=${MIKHMON_REF:-$(remote_ref "https://github.com/$MIKHMON_REPO.git" refs/heads/master)}
[ -n "$MIKHMON_SHA" ] || { echo "Mikhmon's latest commit not found"; exit 1; }
fetch "https://github.com/$MIKHMON_REPO/archive/$MIKHMON_SHA.tar.gz" -o "$OUT/mikhmon.tar.gz"

echo "== apt settings"
cat > "$OUT/sources.list" <<EOF
deb [trusted=yes] file:$DEST/repo ./
EOF
cat > "$OUT/apt.conf" <<EOF
// blankon-edge-monitoring-setup installs from the bundled repository only,
// through APT_CONFIG=$DEST/apt.conf, with no network.
Dir::Etc::SourceList "$DEST/sources.list";
Dir::Etc::SourceParts "/nonexistent";
Dir::State::Lists "/var/lib/blankon-edge-monitoring/apt-lists";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
EOF

{
	echo "built=$(date -u +%FT%TZ)"
	echo "pihole_core=$(git -C "$OUT/pihole/pi-hole.git" describe --tags --abbrev=0 master)"
	echo "pihole_web=$(git -C "$OUT/pihole/web.git" describe --tags --abbrev=0 master)"
	echo "pihole_ftl_sha1=$(cut -d' ' -f1 "$OUT/pihole/ftl/pihole-FTL-amd64.sha1")"
	echo "uptime_kuma=$KUMA_VERSION"
	echo "mikhmon=$MIKHMON_SHA"
	for p in ntopng cloudflared nodejs docker.io unbound fail2ban; do
		echo "$p=$(dpkg-deb -f "$(ls "$OUT"/repo/"${p}"_*.deb | head -1)" Version)"
	done
} > "$OUT/VERSIONS"
cat "$OUT/VERSIONS"
echo "bundle: $(du -sh "$OUT" | cut -f1)"
