#!/bin/bash
# Maintenance helper for the custom caddy packages (openSUSE OBS + FreeBSD port).
#
#   tools.sh check                     what is newer upstream (caddy, plugins)
#   tools.sh update-plugins            pin plugins.txt to the latest versions
#   tools.sh bump-obs OSC_DIR [VER]    regenerate the OBS package sources
#   tools.sh bump-freebsd REPO_DIR     write plugins.txt into the port Makefile
#
# Needs: git, go (>= what go.mod of the new caddy/plugins asks), curl, tar, diff.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PLUGINS=${PLUGINS_FILE:-$HERE/plugins.txt}
CADDY_REPO=https://github.com/caddyserver/caddy

die() { echo "error: $*" >&2; exit 1; }

# prints "module version" lines of plugins.txt, comments removed
plugin_lines() { sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$PLUGINS"; }

latest_caddy() {
	git ls-remote --tags --refs "$CADDY_REPO" 'v2.*' | sed 's#.*refs/tags/##' |
		grep -E '^v2\.[0-9]+\.[0-9]+$' | sort -V | tail -1
}

# latest version of a module as seen by git (GOPROXY=direct: no proxy lag,
# understands nested module tags like pkg/caddy/vX)
latest_module() {
	local d; d=$(mktemp -d)
	( cd "$d" && go mod init x >/dev/null 2>&1 &&
	  GOPROXY=direct GOFLAGS=-mod=mod GOTOOLCHAIN=local go list -m -f '{{.Version}}' "$1@latest" )
	rm -rf "$d"
}

cmd_check() {
	local cur new rc=0 mod ver
	echo "caddy latest tag: $(latest_caddy)"
	while read -r mod ver; do
		new=$(latest_module "$mod" 2>/dev/null) || new="?"
		if [ "$new" = "$ver" ]; then printf '  ok       %-45s %s\n' "$mod" "$ver"
		else printf '  UPDATE   %-45s %s -> %s\n' "$mod" "$ver" "$new"; rc=1; fi
	done < <(plugin_lines)
	return $rc
}

cmd_update_plugins() {
	local tmp mod ver new; tmp=$(mktemp)
	while IFS= read -r line; do
		case "$line" in
		''|'#'*) echo "$line" >>"$tmp" ;;
		*) read -r mod ver <<<"$line"
		   new=$(latest_module "$mod") || die "cannot resolve $mod"
		   echo "$mod $new" >>"$tmp" ;;
		esac
	done <"$PLUGINS"
	mv "$tmp" "$PLUGINS"
	cat "$PLUGINS"
}

cmd_bump_freebsd() {
	local repo=${1:?REPO_DIR}; local mk=$repo/www/caddy-custom/Makefile
	[ -f "$mk" ] || die "$mk not found"
	local list="" mod ver
	while read -r mod ver; do list+="	$mod@$ver \\"$'\n'; done < <(plugin_lines)
	list=${list%$' \\\n'}   # last line without continuation
	python3 -I - "$mk" "$list" <<'PY'
import re, sys
mk, lst = sys.argv[1], sys.argv[2]
s = open(mk).read()
new = "CADDY_CUSTOM_PLUGINS?=\t\\\n" + lst.rstrip("\\\n ") + "\n"
s2, n = re.subn(r"CADDY_CUSTOM_PLUGINS\?=\t\\\n(?:\t.*\\\n)*\t[^\n]*\n", new, s, count=1)
if n != 1:
    sys.exit("CADDY_CUSTOM_PLUGINS block not found in " + mk)
open(mk, "w").write(s2)
PY
	echo "updated $mk"
	echo "caddy itself follows www/caddy in the ports tree; if a plugin needs a newer caddy,"
	echo "update the ports tree first. Then: make package (see README of the port repo)."
}

cmd_bump_obs() {
	local osc=${1:?OSC_DIR}; local ver=${2:-latest}
	[ -f "$osc/caddy.spec" ] || die "$osc/caddy.spec not found"
	[ "$ver" = latest ] && ver=$(latest_caddy)
	ver=${ver#v}
	local w; w=$(mktemp -d); echo "work dir: $w"
	export GOTOOLCHAIN=${GOTOOLCHAIN:-local}

	git clone -q --depth 1 --branch "v$ver" "$CADDY_REPO" "$w/src" 2>/dev/null || die "no caddy tag v$ver"
	local commit; commit=$(git -C "$w/src" rev-parse HEAD)
	rm -rf "$w/src/.git"
	mv "$w/src" "$w/orig"; mkdir "$w/orig-top"; mv "$w/orig" "$w/orig-top/caddy-$ver"
	cp -r "$w/orig-top/caddy-$ver" "$w/new"

	# plugins.go with one blank import per module
	{
		echo 'package main'; echo; echo 'import ('
		echo '	// custom modules bundled by the distribution'
		plugin_lines | awk '{print $1}' | sort | sed 's/.*/	_ "&"/'
		echo ')'
	} >"$w/new/cmd/caddy/plugins.go"

	( cd "$w/new"
	  export GOFLAGS=-mod=mod
	  while read -r mod pver; do go get "$mod@$pver"; done < <(plugin_lines)
	  go mod tidy
	  go mod vendor )

	# patch (go.mod, go.sum, plugins.go) relative to the pristine tree
	mkdir -p "$w/a/cmd/caddy" "$w/b/cmd/caddy"
	cp "$w/orig-top/caddy-$ver/go.mod" "$w/orig-top/caddy-$ver/go.sum" "$w/a/"
	cp "$w/new/go.mod" "$w/new/go.sum" "$w/b/"
	cp "$w/new/cmd/caddy/plugins.go" "$w/b/cmd/caddy/"
	( cd "$w" && diff -uN -r a b || true ) |
		sed -E '/^diff /d; s#^(---|\+\+\+) (a|b)/([^\t]*)\t.*#\1 \2/\3#' >"$w/caddy-custom-plugins.patch"

	# tarballs: pristine source and vendor/
	tar -C "$w/orig-top" -czf "$w/caddy-$ver.tar.gz" "caddy-$ver"
	tar -C "$w/new" -czf "$w/vendor.tar.gz" vendor

	# verify exactly what OBS will do: unpack, vendor, patch, build
	mkdir "$w/verify" && tar -C "$w/verify" -xzf "$w/caddy-$ver.tar.gz"
	( cd "$w/verify/caddy-$ver" && tar -xzf "$w/vendor.tar.gz" && patch -p1 -s <"$w/caddy-custom-plugins.patch" &&
	  unset GOFLAGS && go build -ldflags "-X github.com/caddyserver/caddy/v2.CustomVersion=v$ver" -o "$w/caddy" ./cmd/caddy )
	[ "$("$w/caddy" version)" = "v$ver" ] || die "built binary reports $("$w/caddy" version)"
	echo "modules:"; "$w/caddy" list-modules | grep -E 'layer4$|dynamic_dns$|rate_limit|cloudflare|wstunnel' | sed 's/^/  /'

	# install into the osc checkout
	local gov; gov=$(sed -n 's/^go \([0-9]*\.[0-9]*\).*/\1/p' "$w/new/go.mod" | head -1)
	rm -f "$osc"/caddy-*.tar.gz
	cp "$w/caddy-$ver.tar.gz" "$w/vendor.tar.gz" "$w/caddy-custom-plugins.patch" "$osc/"
	sed -i -E "s/^(Version:[[:space:]]+).*/\1$ver/; s/golang\(API\) >= [0-9.]+/golang(API) >= $gov/" "$osc/caddy.spec"
	sed -i -E "s#(<param name=\"revision\">)[^<]*#\1v$ver#" "$osc/_service"
	sed -i -E "s#(<param name=\"changesrevision\">)[^<]*#\1$commit#" "$osc/_servicedata"

	local who date entry
	who="${CHANGELOG_AUTHOR:-$(git config user.name) - $(git config user.email)}"
	date=$(LC_ALL=C date -u '+%a %b %e %H:%M:%S UTC %Y')
	entry="-------------------------------------------------------------------
$date - $who

- Update to version $ver
- Refresh caddy-custom-plugins.patch and vendor.tar.gz, bundled modules:
$(plugin_lines | awk '{print "  * " $1 " " $2}')
"
	printf '%s\n' "$entry" | cat - "$osc/caddy.changes" >"$w/changes" && mv "$w/changes" "$osc/caddy.changes"

	echo
	echo "OBS sources updated in $osc (caddy $ver, go >= $gov). Review and commit:"
	echo "  cd $osc && osc addremove && osc diff | less && osc commit"
	echo "Note: the changelog header 'Version:' line of the upstream release notes is not"
	echo "generated here; add bullet points if wanted. Work dir kept: $w"
}

case "${1:-}" in
	check) cmd_check ;;
	update-plugins) cmd_update_plugins ;;
	bump-obs) shift; cmd_bump_obs "$@" ;;
	bump-freebsd) shift; cmd_bump_freebsd "$@" ;;
	*) sed -n '2,10p' "$0"; exit 2 ;;
esac
