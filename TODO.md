# Ideas for later

## Cross-compile the container image in a single CI job

Replaces the runner matrix, the `manifest` job and the `build-*` tags with one
`docker buildx build --platform linux/amd64,linux/arm64 --push`.

- `Dockerfile`, builder stage:

      FROM --platform=$BUILDPLATFORM caddy:VER-builder-alpine AS builder
      ARG TARGETOS TARGETARCH
      ENV GOOS=$TARGETOS GOARCH=$TARGETARCH

- `tools.sh`: `docker` has to check both platforms, and `pinned_version` must
  still match the changed `FROM` line.
- CI needs QEMU only to run the arm64 checks; arm64 is then no longer tested on
  real hardware.
- Locally the default stays the native architecture, `--platform linux/arm64`
  builds just the other one. Not tried.

## Publish the EL 10 RPM through COPR

Steps are in README-rpm.md, "Publishing through COPR". Not set up or tried.
