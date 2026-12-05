# statickit

Static builds of `jq`, `curl`, `xz` in a tiny multi-arch image (`scratch`)
meant to be `COPY`-ed into arbitrary container images (Elasticsearch first
among them).

## Why

A typical Elasticsearch target image is built on old base distributions
(e.g. ubuntu 20.04 / glibc 2.31). Dynamic binaries from fresh distributions
are not portable into them (`GLIBC_2.33+`, `XZ_5.4` symbols), and any `RUN`
in the target Dockerfile breaks foreign-architecture builds on amd64 runners
(no qemu/binfmt). Statically linked (musl) binaries have zero runtime
dependencies and move into the target image with a `COPY` — zero `RUN`, the
target Dockerfile builds for any architecture via `--platform`.

## Version pins

| tool | version | sha256 tarball |
|---|---|---|
| jq (jqlang/jq) | 1.8.2 | `71b8d6e8f5fe81f6c6d0d110e3892251f6ce76ed095abd315e26e6e1193af3af` |
| xz (tukaani-project/xz) | 5.8.4 | `0014c7886930454fe8bd4228665b51af55eeae560ea135c9c4cd33f55b2591d9` |
| curl (curl/curl) | 8.23.0 | `e3de77cfa6367083c776a26647fc9f633b538c06c3baa73d931a252ac8f72b49` |
| OpenSSL (curl TLS stack) | 3.6.5 | `a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98` |

Versions and checksums are ARGs in the Dockerfile; the build downloads each
tarball and fails on a checksum mismatch. The build also has a safety net:
any non-static binary in `/tools` fails the build.

## Publishing the image

1. Set up the repository (Settings → Secrets and variables → Actions):
   - secrets `DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN` (dockerhub token with write);
   - variable `DOCKERHUB_USER` — the dockerhub namespace (`statickit` is
     published there), strictly lowercase (`wuwux`): docker clients parse a
     capitalized name as a registry hostname, which breaks push/pull.
2. `git tag vX.Y.Z && git push origin vX.Y.Z` (or a manual workflow run).
3. The workflow builds images on native amd64 (`ubuntu-24.04`) and arm64
   (`ubuntu-24.04-arm`) runners, stitches a multi-arch manifest `:X.Y.Z` +
   `:latest` (the `v` prefix is stripped from the git tag), and writes the
   digest to the Step Summary.
4. The same is mirrored to `ghcr.io/<lowercase-owner>/statickit` (pushed with
   the built-in `GITHUB_TOKEN`, no extra secrets). A push from a public repo
   makes the package inherit its public visibility; it stays private only for
   manual pushes under a PAT — then switch it to public in package settings.
5. A GitHub Release is created automatically for the same tag: pull links and
   digests of both registries right on the release page.

## Consuming

Pin the multi-arch manifest **by digest** (a floating tag means floating
content):

```dockerfile
ARG TOOLS_REF=<registry>/<user>/statickit@sha256:<digest>
FROM ${TOOLS_REF} AS tools

FROM <target-base-image>
COPY --from=tools /tools/ /usr/local/bin/
```

The builder resolves the manifest index for the build platform by digest;
`COPY` is a file operation and needs no executable. If the target build uses
a registry cache proxy, the image is available through it under the same
digest.

Upgrade: new tag here → new digest from the Step Summary → bump `TOOLS_REF`
in the consumer.

## Local verification

```sh
docker build -t statickit-local .
docker create --name t statickit-local && docker cp t:/tools ./tools && docker rm t
file ./tools/*   # all three: statically linked
# running requires a linux container (musl statics do not run on a macOS host):
docker run --rm -v "$PWD/tools:/tools:ro" alpine:3.22 /tools/jq -n '"ok"'
```

## Licenses

Repository code (Dockerfile, workflows, docs) — MIT (`LICENSE`).

Binaries in the image are a redistribution of upstream components; their
texts live in `LICENSES/` and are copied into the image (`/tools/licenses/`):

| component | license |
|---|---|
| jq (+ bundled oniguruma) | MIT |
| curl | curl license (MIT-like) |
| xz (liblzma and CLI) | 0BSD; the bundled LGPL getopt_long is not linked (musl provides its own) |
| OpenSSL (curl TLS stack) | Apache-2.0 — the license text must ship with the binary, which is exactly why it travels in the image |
