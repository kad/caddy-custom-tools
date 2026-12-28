# caddy-custom-tools

Maintenance helper for the custom caddy builds that bundle layer4, dynamicdns,
ratelimit, cloudflare and joker DNS, and wstunnel:

- openSUSE (OBS): `home:kad:branches:server:http/caddy`
- FreeBSD port overlay: https://github.com/kad/caddy-freebsd
- container image: `ghcr.io/kad/caddy-custom`
- RPM for EL 10 (RHEL, AlmaLinux): built locally, see [README-rpm.md](README-rpm.md)

`plugins.txt` is the single list of modules and pinned versions. A module can
follow a branch (for example wstunnel-go `main`) instead of releases, see the
comments in that file: `update-plugins` then pins the branch head as a
pseudo-version, and `check` reports when the branch moved.

    ./tools.sh check                      # newer caddy tag / plugin versions upstream?
    ./tools.sh update-plugins             # pin plugins.txt to the latest versions
    ./tools.sh bump-obs OSC_DIR [VER]     # new caddy version (default: latest tag)
    ./tools.sh bump-freebsd REPO_DIR      # plugins.txt -> www/caddy-custom/Makefile
    ./tools.sh rpm [OUT_DIR] [VER]        # EL 10 RPM and SRPM

## Container image

`Dockerfile` follows the [official image](https://hub.docker.com/_/caddy)
practice: `xcaddy build` in `caddy:VER-builder-alpine`, binary copied into `caddy:VER-alpine`.
Modules come from `plugins.txt`.

    ./tools.sh docker [VER]               # default VER: the one in the Dockerfile
    docker run -p 80:80 -p 443:443 -p 443:443/udp \
        -v $PWD/Caddyfile:/etc/caddy/Caddyfile -v caddy_data:/data \
        ghcr.io/kad/caddy-custom

GitHub Actions publishes `ghcr.io/kad/caddy-custom:VER`, `:VER-alpine`, `:alpine` and `:latest` (amd64 and arm64)
when the image sources change on `master`, and on manual dispatch. Pull requests
are built and checked, not published. The `build-amd64` and `build-arm64` tags
are the per-architecture inputs of those tags.

Dependabot proposes new Caddy images and GitHub Actions versions. It cannot read
`plugins.txt`: modules are still updated with `./tools.sh update-plugins`.

## RPM for EL 10

`./tools.sh rpm` builds it. [README-rpm.md](README-rpm.md) covers building,
installing, and setting up sites (layout, SELinux, SFTP users, PHP, log
rotation). [README-podman.md](README-podman.md) does the same for the container
image run by podman.

## Typical update

    ./tools.sh check
    ./tools.sh update-plugins             # only if plugin updates are wanted

    # openSUSE
    ./tools.sh bump-obs ~/opensuse/home:kad:branches:server:http/caddy
    cd ~/opensuse/home:kad:branches:server:http/caddy && osc addremove && osc diff && osc commit

    # FreeBSD
    ./tools.sh bump-freebsd /work/git/github.com/kad/caddy-freebsd
    # on the build host: update the ports tree, then make package (see that README)

`bump-obs` clones the caddy tag, adds `cmd/caddy/plugins.go`, runs
`go get`/`go mod tidy`/`go mod vendor`, writes `caddy-custom-plugins.patch`,
`caddy-X.Y.Z.tar.gz` and `vendor.tar.gz`, rebuilds from those exact files and
checks the binary version and modules before touching the OBS checkout. It then
updates `Version:`, `golang(API)`, `_service`, `_servicedata` and adds a
changelog entry (author from `git config`, or `CHANGELOG_AUTHOR`). It needs a
local Go at least as new as the `go` line of the resulting `go.mod`.

The FreeBSD port takes the caddy version from `www/caddy` in the ports tree, so
only plugin pins are written there.

Not automated: the example configurations exist in both packages (paths differ)
and are edited by hand.
