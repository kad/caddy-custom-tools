# Custom caddy image with the modules from plugins.txt, built the way the
# official image documents it. Use "./tools.sh docker" to build.
# The caddy version is literal in both FROM lines so Dependabot can bump it.

FROM caddy:2.11.9-builder-alpine AS builder
COPY plugins.txt /tmp/
# --replace pins "dep" lines, and branch-tracked modules (xcaddy ignores a
# pseudo-version given in --with for a nested module)
RUN set -eu; \
	args=$(sed 's/#.*//' /tmp/plugins.txt | awk ' \
		$1 == "dep" { print "--replace", $2 "=" $2 "@" $3; next } \
		$1 == "pkg" { print "--with", $2; next } \
		NF { print "--with", $1 "@" $2 } \
		NF > 2 { print "--replace", $1 "=" $1 "@" $2 }'); \
	xcaddy build $args

FROM caddy:2.11.9-alpine
LABEL org.opencontainers.image.source=https://github.com/kad/caddy-custom-tools
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
