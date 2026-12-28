# check=skip=SecretsUsedInArgOrEnv
# HOST_SSH_KEY is the path of the mounted ssh key of the macOS host, not a secret itself
# The helper of the connector (tools/mcloud-ios): the lockdown and usbmuxd requests the go-ios CLI does not have.
# The stage runs on the platform of the builder, the binary is static (no cgo) for the target platform (amd64 or arm64)
FROM --platform=${BUILDPLATFORM} golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS helper

ARG TARGETARCH
WORKDIR /src
COPY tools/mcloud-ios/ ./
RUN env CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH:-amd64} GOTOOLCHAIN=local go build -trimpath -ldflags="-s -w" -o /out/mcloud-ios .

# netmuxd: the usbmuxd of the network (Wi-Fi) devices on Linux, built for musl: the release binaries need glibc 2.38.
# Cargo.lock of the release pins the crates
FROM rust:1.100.1-alpine3.24@sha256:18f976945a72e7862f00f6aa3b3c96e4abb0db4316dbb098498b0eb1b936c915 AS netmuxd

WORKDIR /src
RUN apk add --no-cache \
        musl-dev=1.2.6-r3 cmake=4.2.3-r0 make=4.4.1-r4 perl=5.42.3-r0 git=2.54.1-r0 linux-headers=7.0.0-r1 && \
    wget -q -O /tmp/netmuxd.tar.gz https://github.com/jkcoxson/netmuxd/archive/refs/tags/v0.4.3.tar.gz && \
    echo "0fe1ee362d725f0275a47618eb2ec811c93e1122761b6312bf45a6a60444fdb1  /tmp/netmuxd.tar.gz" > /tmp/netmuxd.sha256 && \
    sha256sum -c /tmp/netmuxd.sha256 && \
    tar -xzf /tmp/netmuxd.tar.gz --strip-components 1 && \
    cargo build --release --locked --no-default-features --bin netmuxd && \
    strip target/release/netmuxd && \
    mkdir -p /out && cp target/release/netmuxd /out/

# usbmuxd: the usbmuxd of the USB devices, the commit 2efa75a of libimobiledevice/usbmuxd (1.1.1-71-g2efa75a: the release
# 1.1.1 of 2020 misses the support of the recent iOS versions), built against the libimobiledevice libraries of the image
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS usbmuxd

WORKDIR /src
RUN apk add --no-cache \
        build-base=0.5-r4 autoconf=2.73-r0 automake=1.18.1-r1 libtool=2.6.2-r1 pkgconf=3.0.11-r0 libusb-dev=1.0.30-r0 \
        libplist-dev=2.7.0-r1 libimobiledevice-dev=1.4.0-r0 libimobiledevice-glue-dev=1.3.2-r0 && \
    wget -q -O /tmp/usbmuxd.tar.gz https://github.com/libimobiledevice/usbmuxd/archive/2efa75a0a9ca73f2a5b6ec71e5ae6cb43cdab580.tar.gz && \
    echo "23636e3ce3d24ddb0e7ff790710a95fa7354b6ee33c3b53dc10ddcabc099e67f  /tmp/usbmuxd.tar.gz" > /tmp/usbmuxd.sha256 && \
    sha256sum -c /tmp/usbmuxd.sha256 && \
    tar -xzf /tmp/usbmuxd.tar.gz --strip-components 1 && \
    # the version of a git checkout: the archive has no .git
    printf '1.1.1-71-g2efa75a' > .tarball-version && \
    ./autogen.sh --prefix=/usr --without-systemd && \
    make -j"$(nproc)" && \
    strip src/usbmuxd && \
    mkdir -p /out && cp src/usbmuxd /out/ && \
    /out/usbmuxd --version

# go-ios: the sources of the release with the patches of patches/go-ios (see README.md#go-ios-patches), go.sum pins the
# modules; the CLI is static (no cgo) for the target platform, its version tells the patched build
FROM --platform=${BUILDPLATFORM} golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS goios

ARG TARGETARCH
WORKDIR /src
COPY patches/go-ios/ /tmp/patches/
RUN apk add --no-cache \
        patch=2.8.1-r0 && \
    wget -q -O /tmp/go-ios.tar.gz https://github.com/danielpaulus/go-ios/archive/refs/tags/v1.3.2.tar.gz && \
    echo "ee5283359650cd7040f785d0eb8c6376b09bca3255cb20bcbfc4e8769f4a25bb  /tmp/go-ios.tar.gz" > /tmp/go-ios.sha256 && \
    sha256sum -c /tmp/go-ios.sha256 && \
    tar -xzf /tmp/go-ios.tar.gz --strip-components 1 && \
    for patch in /tmp/patches/*.patch; do patch -p1 < "$patch" || exit 1; done && \
    sed -i 's/^const version = "local-build"$/const version = "1.3.2-zebrunner"/' main.go && \
    grep -q '^const version = "1.3.2-zebrunner"$' main.go && \
    env CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH:-amd64} GOTOOLCHAIN=local go build -trimpath -ldflags="-s -w" -o /out/ios .

# go-ncm: the CDC-NCM network driver of go-ios (cmd/cdc-ncm) for the USB devices of iOS 17+, from the patched sources of
# the go-ios stage; cgo for libusb
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS ncm

WORKDIR /src
COPY --from=goios /src/ ./
RUN apk add --no-cache \
        build-base=0.5-r4 pkgconf=3.0.11-r0 libusb-dev=1.0.30-r0 && \
    env CGO_ENABLED=1 GOTOOLCHAIN=local go build -trimpath -ldflags="-s -w" -o /out/go-ncm ./cmd/cdc-ncm

FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

ENV DEVICE_UDID="" \
    DEVICE_CONNECTION=usb \
    DEVICE_ADDRESS="" \
    DEVICE_WDA_PORT="" \
    DEVICE_MJPEG_PORT="" \
    # LINUX or DARWIN (MACOS)
    HOST_OS=LINUX \
    POLLING_SEC=5 \
    DEVICE_UNAVAILABLE_TIMEOUT=600 \
    # Debug mode vars
    DEBUG=false \
    DEBUG_TIMEOUT=3600 \
    VERBOSE=false \
    # Logger
    LOGGER_LEVEL=INFO \
    # the log level of netmuxd
    RUST_LOG=info \
    # iOS envs
    WDA_HOST=localhost \
    WDA_PORT=8100 \
    MJPEG_PORT=8101 \
    # the address WDA listens on: auto (the loopback of the device for usb), all or an IP address
    WDA_BIND_ADDRESS=auto \
    WDA_WAIT_TIMEOUT=30 \
    # how long a request of a client may keep WDA busy before the holder counts its unanswered status again
    WDA_BUSY_TIMEOUT=300 \
    # how often the holder checks that lockdown of the device accepts the pair record of the host, 0: never
    LOCKDOWN_CHECK_INTERVAL=300 \
    # a reboot of the device when WDA can't start because testmanagerd of the device does not answer
    ALLOW_REBOOT=false \
    WDA_FAILURES_BEFORE_REBOOT=3 \
    REBOOT_INTERVAL=21600 \
    REBOOT_CONFIRM_TIMEOUT=30 \
    # true: WDA writes its log to WDA_LOG_FILE and appium shares it with the sessions (the same variable of appium)
    WDA_LOG_FILE=/tmp/log/wda.log \
    SHARE_WDA_LOG=false \
    WDA_BUNDLEID=com.facebook.WebDriverAgentRunner.xctrunner \
    TEST_RUNNER_BUNDLE_ID="" \
    XCTEST_CONFIG="" \
    WDA_FILE=/tmp/zebrunner/WebDriverAgent.ipa \
    # the Developer Disk Images of zebrunner/DeveloperDiskImage (a read-only mount, optional)
    DDI_DIR=/opt/zebrunner/ddi \
    # the containers that open connections to the connector, the others are dropped (README.md#peer-filter)
    CONNECTOR_PEERS="" \
    PEER_FILTER_INTERVAL=2 \
    # Usbmuxd settings "host:port"
    USBMUXD_SOCKET_ADDRESS="" \
    USBMUXD_PORT=2222 \
    # Simulators: the macOS host over ssh
    HOST_SSH_USER="" \
    HOST_SSH_HOST=host.docker.internal \
    HOST_SSH_PORT=22 \
    HOST_SSH_KEY=/opt/zebrunner/ssh/id_ed25519 \
    HOST_SSH_PROXY_PORT=22

WORKDIR /opt/zebrunner/

COPY certs/ /usr/local/share/ca-certificates/

RUN mkdir -p /tmp/log /tmp/zebrunner /opt/zebrunner/devimages && \
    # busybox-extras include (unzip, wget, iputils-ping (ping), nc) packages; iptables: the peer filter (util/peerfilter.sh);
    # iproute2-ss: the requests that keep WDA busy (wdaBusyRequest of entrypoint.sh)
    # All the packages are in the main and community repositories of the pinned release, so no edge/testing is needed;
    # busybox-extras needs the busybox of its release: busybox, busybox-binsh and ssl_client of the base image are upgraded
    apk add --no-cache \
        bash=5.3.9-r2 nano=9.4-r0 jq=1.8.2-r0 curl=8.24.0-r0 socat=1.8.1.3-r1 libc6-compat=1.1.0-r5 \
        busybox=1.38.0-r13 busybox-binsh=1.38.0-r13 ssl_client=1.38.0-r13 \
        busybox-extras=1.38.0-r13 libimobiledevice-glue=1.3.2-r0 libusb=1.0.30-r0 libimobiledevice=1.4.0-r0 \
        net-tools=2.10-r3 ca-certificates=20261020-r0 openssh-client-default=10.6_p2-r0 iptables=1.8.13-r0 \
        iproute2-ss=7.3.0-r0 && \
    update-ca-certificates

COPY --from=goios /out/ios /usr/local/bin/
COPY --from=helper /out/mcloud-ios /usr/local/bin/
COPY --from=netmuxd /out/netmuxd /usr/local/bin/
COPY --from=usbmuxd /out/usbmuxd /usr/local/bin/
COPY --from=ncm /out/go-ncm /usr/local/bin/
COPY util/ /opt/zebrunner/util/
COPY entrypoint.sh /opt/zebrunner/

ARG VERSION=dev
# the version of the image in the first log line
ENV IMAGE_VERSION="${VERSION}"
LABEL org.opencontainers.image.title="Zebrunner MCloud iOS Connector" \
      org.opencontainers.image.description="usbmuxd and WebDriverAgent of an iOS device of Zebrunner MCloud" \
      org.opencontainers.image.source="https://github.com/zebrunner/mcloud-ios-connector" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.version="${VERSION}"

ENTRYPOINT ["/opt/zebrunner/entrypoint.sh"]

# every 10 s while the container starts, then every minute: docker does not act on unhealthy, and every check is a
# docker exec of ~60 ms of CPU, which adds up on a host with many devices; unhealthy also while lockdown of the device
# refuses the pair record of the host (the state file of entrypoint.sh)
HEALTHCHECK --interval=60s --timeout=5s --start-period=120s --start-interval=10s --retries=3 \
    CMD ["sh", "-c", "test ! -e /run/mcloud/lockdown-refused && curl -s -o /dev/null -w '%{http_code}' --max-time 4 \"http://${WDA_HOST}:${WDA_PORT}/status\" | grep -q 200 || exit 1"]
