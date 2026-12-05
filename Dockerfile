# Static jq/curl/xz builds for COPY into Elasticsearch container images.
#
# Built statically (musl, Alpine), so they are portable into ANY target image
# (incl. ubuntu focal with glibc 2.31) with no runtime dependencies. Image
# architecture = builder architecture; the workflow stitches the multi-arch
# manifest (native GH runners).
#
# Versions and sha256 are pinned in the ARGs below (both a pin and an
# integrity check: the build fails on a checksum mismatch). Upgrade order:
# change the version+checksum pair, run locally, publish the git tag vX.Y.Z.
#
# Local verification: docker build -t statickit-local . (host architecture)

FROM alpine:3.22 AS build

ARG JQ_VERSION=1.8.2
ARG JQ_SHA256=71b8d6e8f5fe81f6c6d0d110e3892251f6ce76ed095abd315e26e6e1193af3af
ARG XZ_VERSION=5.8.5
ARG XZ_SHA256=7393bd41ebac79c9817547f27b599a55db5574978f5902453f5a9e6665fec789
ARG CURL_VERSION=8.23.0
ARG CURL_SHA256=e3de77cfa6367083c776a26647fc9f633b538c06c3baa73d931a252ac8f72b49
ARG OPENSSL_VERSION=3.6.5
ARG OPENSSL_SHA256=a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98

RUN apk add --no-cache \
        build-base linux-headers pkgconf autoconf automake libtool m4 \
        curl ca-certificates tar xz zlib-dev zlib-static

WORKDIR /src

# Downloading with mandatory sha256 verification: a public mirror is not trusted.
RUN set -eu; \
    fetch() { curl -fsSL --retry 3 -o "$2" "$1"; echo "$3  $2" | sha256sum -c -; }; \
    fetch "https://github.com/jqlang/jq/releases/download/jq-${JQ_VERSION}/jq-${JQ_VERSION}.tar.gz" jq.tar.gz "$JQ_SHA256"; \
    fetch "https://github.com/tukaani-project/xz/releases/download/v${XZ_VERSION}/xz-${XZ_VERSION}.tar.gz" xz.tar.gz "$XZ_SHA256"; \
    fetch "https://github.com/curl/curl/releases/download/curl-$(echo "$CURL_VERSION" | tr . _)/curl-${CURL_VERSION}.tar.gz" curl.tar.gz "$CURL_SHA256"; \
    fetch "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz" openssl.tar.gz "$OPENSSL_SHA256"; \
    tar -xf jq.tar.gz; tar -xf xz.tar.gz; tar -xf curl.tar.gz; tar -xf openssl.tar.gz

# OpenSSL — the static TLS backend for curl (no-shared: everything needed
# ends up inside the curl binary). --libdir=lib is mandatory: linux-x86_64
# installs .a and pkgconfig into lib64 by default (aarch64 uses lib), so every
# path below (/opt/ossl/lib, PKG_CONFIG_PATH) would mismatch across the two
# arches (verified: amd64 failed with "cannot find -lssl").
RUN set -eu; cd openssl-${OPENSSL_VERSION}; \
    ./Configure --prefix=/opt/ossl --openssldir=/etc/ssl --libdir=lib no-shared no-tests no-ui-console; \
    make -j"$(nproc)"; make install_sw

# LDFLAGS=-all-static: the binary is linked via libtool, and libtool eats
# -static as its own flag without passing it to gcc (verified: with -static
# the result is a dynamic binary). -all-static, in turn, makes libtool expand
# -static for the compiler — the same trick as in jq's release build.sh.
RUN set -eu; cd xz-${XZ_VERSION}; \
    ./configure --disable-shared --enable-static --disable-xzdec --disable-lzmadec \
        --disable-lzma-links --disable-scripts --disable-doc; \
    make -j"$(nproc)" LDFLAGS=-all-static

RUN set -eu; cd jq-${JQ_VERSION}; \
    ./configure; \
    make -j"$(nproc)" LDFLAGS=-all-static

# Static: curl also links its binary through libtool (--mode=link for
# libcurl.la), hence -all-static instead of -static (libtool eats -static).
# Overriding LDFLAGS in make wipes the baked value — pass -L again. On the
# configure stage -L is needed for openssl detection probes (probes use gcc
# directly, without libtool).
RUN set -eu; cd curl-${CURL_VERSION}; \
    export PKG_CONFIG_PATH=/opt/ossl/lib/pkgconfig; \
    ./configure --enable-static --disable-shared \
        --with-openssl --with-ca-path=/etc/ssl/certs --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt \
        --without-libpsl --without-libidn2 --without-brotli --without-zstd \
        --without-nghttp2 --without-nghttp3 --without-ngtcp2 \
        LDFLAGS="-L/opt/ossl/lib" LIBS="-lssl -lcrypto -lz -lm -lpthread"; \
    make -j"$(nproc)" LDFLAGS="-all-static -L/opt/ossl/lib"

RUN set -eu; mkdir -p /tools; \
    cp xz-${XZ_VERSION}/src/xz/xz /tools/xz; \
    cp jq-${JQ_VERSION}/jq /tools/jq; \
    cp curl-${CURL_VERSION}/src/curl /tools/curl; \
    chmod 0755 /tools/*; \
    file /tools/*; \
    # Safety net: any not-properly-static binary must fail the build,
    # otherwise the target focal image would get a broken file.
    # (file prints 'statically linked' or 'static-pie linked' — both allowed.)
    if file /tools/* | grep -v 'static.*linked'; then echo 'ERROR: non-static binary' >&2; exit 1; fi; \
    /tools/xz --version; /tools/jq --version; /tools/curl --version | head -1

FROM scratch
COPY --from=build /tools/ /tools/
# Component license texts (jq/oniguruma MIT, curl, xz 0BSD, OpenSSL Apache-2.0)
# ship in the image: static linking is distribution, and Apache-2.0 requires
# the license text to accompany the binary.
COPY LICENSES/ /tools/licenses/
LABEL org.opencontainers.image.title="statickit" \
      org.opencontainers.image.description="Static jq/curl/xz tool binaries for container images" \
      org.opencontainers.image.source="https://github.com/Wu-Wu/statickit"
