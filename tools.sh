#!/bin/bash
# Maintenance helper for the custom caddy packages (openSUSE OBS + FreeBSD port).
#
#   tools.sh check                     what is newer upstream (caddy, plugins)
#   tools.sh update-plugins            pin plugins.txt to the latest versions
#   tools.sh bump-obs OSC_DIR [VER]    regenerate the OBS package sources
#   tools.sh bump-freebsd REPO_DIR     write plugins.txt into the port Makefile
#   tools.sh docker [VER]              build the image $IMAGE (default caddy-custom)
#   tools.sh rpm [OUT_DIR] [VER]       EL 10 RPM + SRPM (default: ./rpm-out)
#
# Needs: git, go (>= what go.mod of the new caddy/plugins asks), curl, tar, diff.
# "docker" needs only git and docker; "rpm" also needs podman (or CONTAINER=docker).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PLUGINS=${PLUGINS_FILE:-$HERE/plugins.txt}
CADDY_REPO=https://github.com/caddyserver/caddy

die() { echo "error: $*" >&2; exit 1; }

# plugins.txt lines:  <module> <version> [<branch>]          bundled (imported) module
#                     dep <module> <version> [<branch>]      go.mod pin only, not imported
#                     pkg <import path>                      imported package, version set by "dep"
# With a branch (e.g. main) "update-plugins" pins the version to the branch head
# (a pseudo-version, still reproducible) and "check" compares against that head.
all_lines() { sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$PLUGINS"; }
# "module version [branch]" of bundled modules
plugin_lines() { all_lines | awk '$1 != "dep" && $1 != "pkg"'; }
# import paths of bundled packages
pkg_lines() { all_lines | awk '$1 == "pkg" {print $2}'; }
# "module version [branch]" of dependency pins
dep_lines() { all_lines | awk '$1 == "dep" {print $2, $3, $4}'; }

latest_caddy() {
	git ls-remote --tags --refs "$CADDY_REPO" 'v2.*' | sed 's#.*refs/tags/##' |
		grep -E '^v2\.[0-9]+\.[0-9]+$' | sort -V | tail -1
}

# latest version of a module as seen by git (GOPROXY=direct: no proxy lag,
# understands nested module tags like pkg/caddy/vX)
latest_module() {
	local d; d=$(mktemp -d)
	( cd "$d" && go mod init x >/dev/null 2>&1 &&
	  GOPROXY=direct GOFLAGS=-mod=mod GOTOOLCHAIN=local go list -m -f '{{.Version}}' "$1@${2:-latest}" )
	rm -rf "$d"
}

cmd_check() {
	local new rc=0 mod ver branch tag
	echo "caddy latest tag: $(latest_caddy)"
	while read -r mod ver branch; do
		new=$(latest_module "$mod" "${branch:-latest}" 2>/dev/null) || new="?"
		tag=${branch:+ [$branch]}
		if [ "$new" = "$ver" ]; then printf '  ok       %-45s %s%s\n' "$mod" "$ver" "$tag"
		else printf '  UPDATE   %-45s %s -> %s%s\n' "$mod" "$ver" "$new" "$tag"; rc=1; fi
	done < <(all_lines | sed -e '/^pkg[[:space:]]/d' -e 's/^dep[[:space:]]\+//')
	return $rc
}

cmd_update_plugins() {
	local tmp mod ver branch prefix new; tmp=$(mktemp)
	while IFS= read -r line; do
		case "$line" in
		''|'#'*|pkg\ *) echo "$line" >>"$tmp" ;;
		*) prefix=""
		   case "$line" in dep\ *) prefix="dep "; line=${line#dep } ;; esac
		   read -r mod ver branch <<<"$line"
		   new=$(latest_module "$mod" "${branch:-latest}") || die "cannot resolve $mod ${branch:-latest}"
		   echo "$prefix$mod $new${branch:+ $branch}" >>"$tmp" ;;
		esac
	done <"$PLUGINS"
	mv "$tmp" "$PLUGINS"
	cat "$PLUGINS"
}

cmd_bump_freebsd() {
	local repo=${1:?REPO_DIR}; local mk=$repo/www/caddy-custom/Makefile
	[ -f "$mk" ] || die "$mk not found"
	local list="" deps="" mod ver branch
	while read -r mod ver branch; do list+="	$mod@$ver \\"$'\n'; done < <(plugin_lines)
	while read -r mod; do list+="	$mod \\"$'\n'; done < <(pkg_lines)
	list=${list%$' \\\n'}   # last line without continuation
	while read -r mod ver branch; do [ -n "$mod" ] && deps+="$mod@$ver "; done < <(dep_lines)
	# xcaddy ignores a pseudo-version given in --with for a nested module (it
	# falls back to the latest tag), so a plugin that follows a branch is pinned
	# with --replace as well
	while read -r mod ver branch; do [ -n "$branch" ] && deps+="$mod@$ver "; done < <(plugin_lines)
	python3 -I - "$mk" "$list" "${deps% }" <<'PY'
import re, sys
mk, lst, deps = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(mk).read()
new = "CADDY_CUSTOM_PLUGINS?=\t\\\n" + lst.rstrip("\\\n ") + "\n"
s2, n = re.subn(r"CADDY_CUSTOM_PLUGINS\?=\t\\\n(?:\t.*\\\n)*\t[^\n]*\n", new, s, count=1)
if n != 1:
    sys.exit("CADDY_CUSTOM_PLUGINS block not found in " + mk)
s2, n = re.subn(r"^CADDY_CUSTOM_DEPS\?=.*$", "CADDY_CUSTOM_DEPS?=\t" + deps, s2, count=1, flags=re.M)
if n != 1:
    sys.exit("CADDY_CUSTOM_DEPS line not found in " + mk)
open(mk, "w").write(s2)
PY
	echo "updated $mk"
	echo "caddy itself follows www/caddy in the ports tree; if a plugin needs a newer caddy,"
	echo "update the ports tree first. Then: make package (see README of the port repo)."
}

# vendor_sources WORKDIR VER: WORKDIR/caddy-VER.tar.gz (pristine source),
# caddy-custom-plugins.patch, new/vendor/ and commit (of the caddy tag)
vendor_sources() {
	local w=$1 ver=$2
	git clone -q --depth 1 --branch "v$ver" "$CADDY_REPO" "$w/src" 2>/dev/null || die "no caddy tag v$ver"
	git -C "$w/src" rev-parse HEAD >"$w/commit"
	rm -rf "$w/src/.git"
	mv "$w/src" "$w/orig"; mkdir "$w/orig-top"; mv "$w/orig" "$w/orig-top/caddy-$ver"
	cp -r "$w/orig-top/caddy-$ver" "$w/new"

	# plugins.go with one blank import per module
	{
		echo 'package main'; echo; echo 'import ('
		echo '	// custom modules bundled by the distribution'
		{ plugin_lines | awk '{print $1}'; pkg_lines; } | sort | sed 's/.*/	_ "&"/'
		echo ')'
	} >"$w/new/cmd/caddy/plugins.go"

	( cd "$w/new"
	  export GOFLAGS=-mod=mod
	  while read -r mod pver _; do go get "$mod@$pver"; done < <(plugin_lines)
	  while read -r mod pver _; do [ -n "$mod" ] && go get "$mod@$pver"; done < <(dep_lines)
	  go mod tidy
	  go mod vendor )

	# patch (go.mod, go.sum, plugins.go) relative to the pristine tree
	mkdir -p "$w/a/cmd/caddy" "$w/b/cmd/caddy"
	cp "$w/orig-top/caddy-$ver/go.mod" "$w/orig-top/caddy-$ver/go.sum" "$w/a/"
	cp "$w/new/go.mod" "$w/new/go.sum" "$w/b/"
	cp "$w/new/cmd/caddy/plugins.go" "$w/b/cmd/caddy/"
	( cd "$w" && diff -uN -r a b || true ) |
		sed -E '/^diff /d; s#^(---|\+\+\+) (a|b)/([^\t]*)\t.*#\1 \2/\3#' >"$w/caddy-custom-plugins.patch"

	# tarball of the pristine source
	tar -C "$w/orig-top" -czf "$w/caddy-$ver.tar.gz" "caddy-$ver"
}

cmd_bump_obs() {
	local osc=${1:?OSC_DIR}; local ver=${2:-latest}
	[ -f "$osc/caddy.spec" ] || die "$osc/caddy.spec not found"
	[ "$ver" = latest ] && ver=$(latest_caddy)
	ver=${ver#v}
	local w; w=$(mktemp -d); echo "work dir: $w"
	export GOTOOLCHAIN=${GOTOOLCHAIN:-local}

	vendor_sources "$w" "$ver"
	local commit; commit=$(cat "$w/commit")
	tar -C "$w/new" -czf "$w/vendor.tar.gz" vendor

	# verify exactly what OBS will do: unpack, vendor, patch, build
	mkdir "$w/verify" && tar -C "$w/verify" -xzf "$w/caddy-$ver.tar.gz"
	( cd "$w/verify/caddy-$ver" && tar -xzf "$w/vendor.tar.gz" && patch -p1 -s <"$w/caddy-custom-plugins.patch" &&
	  unset GOFLAGS && go build -ldflags "-X github.com/caddyserver/caddy/v2.CustomVersion=v$ver" -o "$w/caddy" ./cmd/caddy )
	[ "$("$w/caddy" version)" = "v$ver" ] || die "built binary reports $("$w/caddy" version)"
	echo "modules:"; "$w/caddy" list-modules | grep -E 'layer4$|dynamic_dns$|rate_limit|cloudflare|joker|wstunnel' | sed 's/^/  /'

	# install into the osc checkout
	local gov; gov=$(sed -n 's/^go \([0-9]*\.[0-9]*\).*/\1/p' "$w/new/go.mod" | head -1)
	for f in "$osc"/caddy-*.tar.gz; do [ "$f" = "$osc/caddy-$ver.tar.gz" ] || rm -f "$f"; done
	# keep an existing source tarball of the same version byte for byte (the
	# regenerated one only differs in timestamps and would churn the package)
	[ -f "$osc/caddy-$ver.tar.gz" ] || cp "$w/caddy-$ver.tar.gz" "$osc/"
	cp "$w/vendor.tar.gz" "$w/caddy-custom-plugins.patch" "$osc/"
	local oldver; oldver=$(sed -n 's/^Version:[[:space:]]*//p' "$osc/caddy.spec" | head -1)
	sed -i -E "s/^(Version:[[:space:]]+).*/\1$ver/; s/golang\(API\) >= [0-9.]+/golang(API) >= $gov/" "$osc/caddy.spec"
	sed -i -E "s#(<param name=\"revision\">)[^<]*#\1v$ver#" "$osc/_service"
	sed -i -E "s#(<param name=\"changesrevision\">)[^<]*#\1$commit#" "$osc/_servicedata"

	local who date entry
	who="${CHANGELOG_AUTHOR:-$(git config user.name) - $(git config user.email)}"
	date=$(LC_ALL=C date -u '+%a %b %e %H:%M:%S UTC %Y')
	entry="-------------------------------------------------------------------
$date - $who

$([ "$oldver" = "$ver" ] && echo "- Update bundled modules (caddy stays at $ver)" || echo "- Update to version $ver")
- Refresh caddy-custom-plugins.patch and vendor.tar.gz, bundled modules:
$(plugin_lines | awk '{print "  * " $1 " " $2}')
$(pkg_lines | sed 's/^/  * /')
$(dep_lines | awk 'NF {print "  * (pinned dependency) " $1 " " $2}')
"
	printf '%s\n' "$entry" | cat - "$osc/caddy.changes" >"$w/changes" && mv "$w/changes" "$osc/caddy.changes"

	echo
	echo "OBS sources updated in $osc (caddy $ver, go >= $gov). Review and commit:"
	echo "  cd $osc && osc addremove && osc diff | less && osc commit"
	echo "Note: the changelog header 'Version:' line of the upstream release notes is not"
	echo "generated here; add bullet points if wanted. Work dir kept: $w"
}

# the caddy version the Dockerfile builds (Dependabot bumps it there)
pinned_version() {
	local v; v=$(sed -n 's/^FROM caddy:\([0-9.]*\)-alpine$/\1/p' "$HERE/Dockerfile")
	[ -n "$v" ] || die "no caddy version in the Dockerfile"
	echo "$v"
}

# check_modules CMD...: CMD runs a command where the built caddy is installed
check_modules() {
	local mods mod _
	mods=$("$@" caddy list-modules --packages)
	while read -r mod _; do
		grep -qF " $mod" <<<"$mods" || die "module $mod missing from the build"
	done < <(plugin_lines)
	# packages are not caddy modules, list-modules never names them
	while read -r mod; do
		"$@" grep -qaF "$mod.init" /usr/bin/caddy || die "package $mod missing from the build"
	done < <(pkg_lines)
}

cmd_docker() {
	local image=${IMAGE:-caddy-custom} pinned ver suffix
	pinned=$(pinned_version)
	ver=${1:-$pinned}; ver=${ver#v}
	local args=(-t "$image:$ver" -t "$image:$ver-alpine")
	if [ "$ver" = "$pinned" ]; then
		args+=(-t "$image:latest" -t "$image:alpine")
	else
		# swap the Dockerfile's base images; "latest" stays on the pinned version
		for suffix in builder-alpine alpine; do
			args+=(--build-context "caddy:$pinned-$suffix=docker-image://caddy:$ver-$suffix")
		done
	fi
	docker build --pull "${args[@]}" "$HERE"
	[[ $(docker run --rm "$image:$ver" caddy version) == "v$ver"* ]] || die "image does not report v$ver"
	check_modules docker run --rm "$image:$ver"
	echo "built $image:$ver"
}

# EPEL's own spec, rebuilt with our modules: the package stays "caddy" and keeps
# EPEL's units, SELinux labels, default config and patches
cmd_rpm() {
	local out=${1:-$HERE/rpm-out} ver=${2:-}
	[ -n "$ver" ] || ver=$(pinned_version)
	ver=${ver#v}
	local engine=${CONTAINER:-podman} image=${EL_IMAGE:-docker.io/library/almalinux:10}
	mkdir -p "$out"; out=$(cd "$out" && pwd)
	local w; w=$(mktemp -d); echo "work dir: $w"
	export GOTOOLCHAIN=${GOTOOLCHAIN:-local}

	git clone -q --depth 1 --branch "${EPEL_BRANCH:-epel10}" "${EPEL_REPO:-https://src.fedoraproject.org/rpms/caddy.git}" "$w/rpm" ||
		die "cannot clone the EPEL spec"
	echo "EPEL spec: commit $(git -C "$w/rpm" rev-parse --short HEAD)"
	rm -rf "$w/rpm/.git"

	vendor_sources "$w" "$ver"
	cp "$w/caddy-$ver.tar.gz" "$w/caddy-custom-plugins.patch" "$w/rpm/"
	tar -C "$w/new" -cjf "$w/rpm/caddy-$ver-vendor.tar.bz2" vendor

	# Release 100.* sorts above EPEL's builds of the same version, the timestamp
	# above our own earlier ones. %autorelease/%autochangelog need dist-git history.
	local rel who
	rel="100.kad.$(date -u +%Y%m%d%H%M)"
	who="${CHANGELOG_AUTHOR:-$(git config user.name) - $(git config user.email)}"
	sed -i -e "s/^Version:.*/Version:        $ver/" \
		-e "s/^Release:.*/Release:        $rel%{?dist}/" \
		-e '/^Patch:/a Patch:          caddy-custom-plugins.patch' \
		-e '/^%changelog/,$d' "$w/rpm/caddy.spec"
	{
		echo '%changelog'
		echo "* $(LC_ALL=C date -u '+%a %b %d %Y') $who - $ver-$rel"
		echo '- Rebuild of the EPEL package with bundled modules:'
		plugin_lines | awk '{print "  " $1 " " $2}'
		pkg_lines | sed 's/^/  /'
		dep_lines | awk 'NF {print "  (pinned dependency) " $1 " " $2}'
	} >>"$w/rpm/caddy.spec"

	cat >"$w/rpm/build.sh" <<'SH'
set -euxo pipefail
dnf -y install epel-release dnf-plugins-core
dnf config-manager --set-enabled crb
dnf -y install rpm-build
dnf -y builddep /src/caddy.spec
top=/tmp/rpmbuild
rb() { rpmbuild --define "_topdir $top" --define "_sourcedir /src" "$@" /src/caddy.spec; }
# the modules add licenses: take the License tag from the vendored tree
rb -bp
tree=$(dirname "$(find $top/BUILD -name go.mod -not -path '*/vendor/*' -print -quit)")
lic=$(go_vendor_license --config /src/go-vendor-tools.toml --path "$tree" report expression | tail -1)
sed -i "s|^License:.*|License:        $lic|" /src/caddy.spec
rm -rf $top
rb -ba
cp $top/RPMS/*/*.rpm $top/SRPMS/*.rpm /out/
SH
	"$engine" run --rm --pull=newer -v "$w/rpm:/src:Z" -v "$out:/out:Z" "$image" bash /src/build.sh

	# install into a clean system and check what got installed
	local rpm cid
	rpm=$(cd "$out" && ls caddy-"$ver"-"$rel".*."$(uname -m)".rpm)
	cid=$("$engine" run -d --rm --stop-signal=KILL -v "$out:/out:ro,z" "$image" sleep 600)
	trap "$engine rm -f $cid >/dev/null" EXIT
	"$engine" exec "$cid" bash -c "dnf -q -y install epel-release && dnf -q -y install /out/$rpm"
	[[ $("$engine" exec "$cid" caddy version) == "v$ver"* ]] || die "installed caddy does not report v$ver"
	check_modules "$engine" exec "$cid"
	echo "built and verified: $out/$rpm (SRPM next to it)"
}

case "${1:-}" in
	check) cmd_check ;;
	update-plugins) cmd_update_plugins ;;
	bump-obs) shift; cmd_bump_obs "$@" ;;
	bump-freebsd) shift; cmd_bump_freebsd "$@" ;;
	docker) shift; cmd_docker "$@" ;;
	rpm) shift; cmd_rpm "$@" ;;
	*) sed -n '2,13p' "$0"; exit 2 ;;
esac
