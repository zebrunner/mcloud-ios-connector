#!/bin/bash
# Checks of the docker image: build, contents and the entrypoint startup without a device.
# IMAGE overrides the tag of the tested image (it is built when missing, REBUILD=true builds it anyway),
# PLATFORM its platform: linux/amd64 (default) or linux/arm64.
source "$(dirname "$0")/lib.sh"
cd "$REPO" || exit 1

IMAGE="${IMAGE:-mcloud-ios-connector:test}"
PLATFORM="${PLATFORM:-linux/amd64}"
PREFIX="mcloud-ios-connector-test-$$"

require_cmd docker
docker info > /dev/null 2>&1 || skip "requires a running docker daemon"

# cleanup: removes the startup and stop containers
# called by the EXIT trap of lib.sh
# shellcheck disable=SC2329
cleanup() {
  docker rm --force "${PREFIX}-startup" "${PREFIX}-stop" > /dev/null 2>&1
}

# in_image <command...>: runs the command in a new container of the image instead of the entrypoint
in_image() {
  docker run --rm --platform "$PLATFORM" --entrypoint "$1" "$IMAGE" "${@:2}" 2>&1
}

section "build"
if [[ "${REBUILD:-false}" != "true" ]] && docker image inspect "$IMAGE" > /dev/null 2>&1; then
  skip_check "image builds" "$IMAGE exists, REBUILD=true builds it again"
elif docker build --progress=plain --platform "$PLATFORM" --provenance=false --tag "$IMAGE" . > "${WORK}/build.log" 2>&1; then
  pass "image builds"
else
  fail "image builds" "docker build failed" "$(tail -100 "${WORK}/build.log")"
  finish
fi

section "contents"
check_contains "go-ios is the patched build of 1.3.2 (patches/go-ios)" '"1.3.2-zebrunner"' "$(in_image ios --version)"
check "usbmuxd is the build of the pinned commit" "usbmuxd 1.1.1-71-g2efa75a" "$(in_image usbmuxd --version)"
check_contains "go-ncm works (the build of the go-ios sources)" "-prometheusport" "$(in_image go-ncm --help)"
for file in /opt/zebrunner/entrypoint.sh /opt/zebrunner/util/logger.sh /opt/zebrunner/util/debug.sh /usr/local/bin/usbmuxd \
  /usr/local/bin/go-ncm /usr/local/bin/netmuxd /usr/local/bin/mcloud-ios; do
  if in_image test -x "$file" > /dev/null; then
    pass "${file} is executable"
  else
    fail "${file} is executable" "not executable" "$(in_image ls -l "$file")"
  fi
done
for tool in bash curl jq nc pkill socat usbmuxd ssh netmuxd mcloud-ios cmp ss; do
  if in_image sh -c "command -v ${tool}" > /dev/null; then
    pass "${tool} is installed"
  else
    fail "${tool} is installed" "${tool} is missing" ""
  fi
done
# wdaBusyRequest of entrypoint.sh: the options and the filter of ss, the local and the peer address in the columns 3-4
# (an IPv6 listener shows the IPv4 addresses as [::ffff:127.0.0.1])
ssOut="$(in_image sh -c 'socat TCP-LISTEN:8100,reuseaddr SYSTEM:"sleep 5" & sleep 1
  sleep 5 | socat - TCP:127.0.0.1:8100 & sleep 1
  ss -HtinO state established "( sport = :8100 )"; echo "--- ss -tan"; ss -tan')"
if grep -qE '^0 +0 +(\[::ffff:)?127\.0\.0\.1\]?:8100 +(\[::ffff:)?127\.0\.0\.1\]?:[0-9]+ ' <<< "$ssOut"; then
  pass "ss lists the connections of the WDA port (wdaBusyRequest)"
else
  fail "ss lists the connections of the WDA port (wdaBusyRequest)" "no connection of port 8100" "$ssOut"
fi
# the backup of the pair record (entrypoint.sh): a copy of mode 600 in a folder of mode 700, the date of the backup
check "the backup of the pair record is a secret" "700 600" \
  "$(in_image sh -c 'umask 077 && mkdir -p /tmp/backup && echo r > /tmp/r && cp /tmp/r /tmp/backup/r && stat -c %a /tmp/backup /tmp/backup/r | tr "\n" " " | sed "s/ $//"')"
check "the date of the backup is read" "true" \
  "$(in_image sh -c 'date -r /etc/passwd "+%Y-%m-%d %H:%M:%S"' | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}$' && echo true || echo false)"
# update-ca-certificates adds the certificate to the CA bundle of the image: its body without the BEGIN and END lines
cert_body="$(grep -v -- '-----' certs/apple-root-ca.crt | tr -d '\r\n')"
check_contains "Apple root certificate is in the CA bundle" "$cert_body" \
  "$(in_image cat /etc/ssl/certs/ca-certificates.crt | tr -d '\r\n')"
check_contains "Apple root certificate is linked by update-ca-certificates" \
  "ca-cert-apple-root-ca.pem -> /usr/local/share/ca-certificates/apple-root-ca.crt" "$(in_image ls -l /etc/ssl/certs)"
check_contains "netmuxd of musl works" "--disable-mdns" "$(in_image netmuxd --help)"
check_contains "the helper works" "usage: mcloud-ios wifi-connections" "$(in_image mcloud-ios)"
check "the image is built for PLATFORM" "${PLATFORM#linux/}" "$(docker image inspect "$IMAGE" --format '{{.Architecture}}')"

section "pinned versions"
# the packages of the 'apk add' command are name=version
installed="$(in_image apk list --installed)"
packages="$(sed -n '/^    apk add --no-cache \\$/,/&& \\$/p' Dockerfile | grep -oE '[a-z0-9][a-z0-9.+_-]*=[^ \\]+')"
for package in $packages; do
  name="${package%%=*}"
  version="${package#*=}"
  # libc6-compat is a provider name of gcompat, its version is the version of the provider
  if [[ "$name" == libc6-compat ]]; then
    check_contains "${name} ${version} is installed" "gcompat-${version}" "$installed"
  else
    check_contains "${name} ${version} is installed" "${name}-${version} " "$installed"
  fi
done

section "configuration"
config="$(docker image inspect "$IMAGE" --format '{{json .Config}}')"
check_contains "entrypoint" '"Entrypoint":["/opt/zebrunner/entrypoint.sh"]' "$config"
# the literal text of the image configuration
# shellcheck disable=SC2016
check_contains "healthcheck checks WDA status" 'WDA_HOST}:${WDA_PORT}/status' "$config"
check_contains "healthcheck fails while lockdown refuses the pair record" 'test ! -e /run/mcloud/lockdown-refused && curl' "$config"
check_contains "healthcheck every minute, every 10 s while the container starts" '"Interval":60000000000,"Timeout":5000000000,"StartPeriod":120000000000,"StartInterval":10000000000' "$config"
for env in POLLING_SEC=5 DEVICE_UNAVAILABLE_TIMEOUT=600 LOGGER_LEVEL=INFO WDA_PORT=8100 MJPEG_PORT=8101 USBMUXD_PORT=2222 \
  WDA_WAIT_TIMEOUT=30 DEBUG=false DEVICE_CONNECTION=usb HOST_SSH_HOST=host.docker.internal HOST_SSH_PORT=22 \
  DDI_DIR=/opt/zebrunner/ddi HOST_OS=LINUX RUST_LOG=info CONNECTOR_PEERS= PEER_FILTER_INTERVAL=2 LOCKDOWN_CHECK_INTERVAL=300; do
  check_contains "default ${env}" "\"${env}\"" "$config"
done

section "peer filter"
# the filter of the image (iptables with NET_ADMIN): localhost is the peer of the check
# the commands run in the container
# shellcheck disable=SC2016
filter='. /opt/zebrunner/util/logger.sh && . /opt/zebrunner/util/peerfilter.sh && startPeerFilter > /dev/null && iptables -S MCLOUD_PEERS && iptables -S INPUT'
output="$(docker run --rm --platform "$PLATFORM" --cap-add NET_ADMIN --env CONNECTOR_PEERS=localhost --entrypoint bash \
  "$IMAGE" -c "$filter" 2>&1)"
check_contains "the filter accepts the peer and drops the others" "-A MCLOUD_PEERS -s 127.0.0.1/32 -j ACCEPT
-A MCLOUD_PEERS -j DROP" "$output"
check_contains "the new connections of the docker networks go through it" \
  "-A INPUT -i eth+ -m conntrack --ctstate NEW -j MCLOUD_PEERS" "$output"
output="$(docker run --rm --platform "$PLATFORM" --env CONNECTOR_PEERS=localhost --entrypoint bash "$IMAGE" -c \
  '. /opt/zebrunner/util/logger.sh && . /opt/zebrunner/util/peerfilter.sh && startPeerFilter; echo "exit $?"' 2>&1)"
check_contains "without NET_ADMIN the filter is a configuration error" "The peer filter of CONNECTOR_PEERS can not be installed" "$output"
check_not_contains "without NET_ADMIN the connector does not go on" "exit 0" "$output"

section "startup"
docker run --detach --name "${PREFIX}-startup" --platform "$PLATFORM" --env DEVICE_UDID=00000000-TEST \
  --env USBMUXD_SOCKET_ADDRESS=127.0.0.1:1 "$IMAGE" > /dev/null
# the unreachable usbmuxd socket is retried 10 times, then the entrypoint exits
docker wait "${PREFIX}-startup" > "${WORK}/exit-code"
logs="$(docker logs "${PREFIX}-startup" 2>&1)"
check_contains "banner" $'\xe2\x94\x81\xe2\x94\x81 mcloud-ios-connector ' "$logs"
check_contains "unreachable usbmuxd is reported" "Usbmuxd socket is not available. Exiting!" "$logs"
check "unreachable usbmuxd exits with 0" "0" "$(cat "${WORK}/exit-code")"

section "configuration validation"
validation="$(docker run --rm --platform "$PLATFORM" --env DEVICE_UDID= "$IMAGE" 2>&1)"
check_contains "empty DEVICE_UDID is reported" "DEVICE_UDID is required" "$validation"
check_contains "invalid configuration ends the entrypoint" "Invalid configuration. Exiting!" "$validation"
validation="$(docker run --rm --platform "$PLATFORM" --env DEVICE_UDID=00000000-TEST --env WDA_PORT=abc "$IMAGE" 2>&1)"
check_contains "invalid WDA_PORT is reported" "WDA_PORT must be a non-negative integer, but it is 'abc'." "$validation"
validation="$(docker run --rm --platform "$PLATFORM" --env DEVICE_UDID=00000000-TEST --env HOST_OS=windows "$IMAGE" 2>&1)"
check_contains "invalid HOST_OS is reported" "HOST_OS must be LINUX, DARWIN or MACOS, but it is 'windows'." "$validation"
validation="$(docker run --rm --platform "$PLATFORM" --env DEVICE_UDID=00000000-TEST --env DEVICE_CONNECTION=bluetooth "$IMAGE" 2>&1)"
check_contains "invalid DEVICE_CONNECTION is reported" "DEVICE_CONNECTION must be usb, wireless, ios-sim or proxy, but it is 'bluetooth'." "$validation"
validation="$(docker run --rm --platform "$PLATFORM" --env DEVICE_UDID=00000000-TEST --env DEVICE_CONNECTION=ios-sim "$IMAGE" 2>&1)"
check_contains "simulator on Linux is reported" "Simulators run on a macOS host only" "$validation"

section "wireless startup"
# netmuxd starts without a device: the device is added, then it is awaited in the container for
# DEVICE_UNAVAILABLE_TIMEOUT seconds
docker run --detach --name "${PREFIX}-wireless" --platform "$PLATFORM" --env DEVICE_UDID=00000000-TEST \
  --env DEVICE_CONNECTION=wireless --env DEVICE_ADDRESS=192.0.2.1 --env POLLING_SEC=1 \
  --env DEVICE_UNAVAILABLE_TIMEOUT=15 "$IMAGE" > /dev/null
docker wait "${PREFIX}-wireless" > "${WORK}/exit-code"
logs="$(docker logs "${PREFIX}-wireless" 2>&1)"
docker rm --force "${PREFIX}-wireless" > /dev/null 2>&1
check_contains "netmuxd is started" "Start containerized netmuxd service/process for the network device." "$logs"
check_contains "netmuxd serves usbmuxd" "Usbmuxd forwarding established." "$logs"
check_contains "the device is added to netmuxd" "Adding the network device '00000000-TEST' at '192.0.2.1' to netmuxd." "$logs"
check_contains "netmuxd that did not add the device is reported" "netmuxd did not add the network device '00000000-TEST' at '192.0.2.1'" "$logs"
check_contains "an unreachable wireless device is awaited in the container" "does not answer: awaiting it in the container" "$logs"
check_contains "an unreachable wireless device stops after DEVICE_UNAVAILABLE_TIMEOUT" "(not more than 15 allowed, is it unpaired?). Exiting!" "$logs"
check "an unreachable wireless device exits with 0 after DEVICE_UNAVAILABLE_TIMEOUT" "0" "$(cat "${WORK}/exit-code")"

section "stop"
# the proxy connection waits for WDA of an unreachable address, its relays run
docker run --detach --name "${PREFIX}-stop" --platform "$PLATFORM" --env DEVICE_UDID=00000000-TEST \
  --env DEVICE_CONNECTION=proxy --env DEVICE_ADDRESS=192.0.2.1 --env WDA_WAIT_TIMEOUT=120 "$IMAGE" > /dev/null
sleep 5
started="$SECONDS"
docker stop --time 30 "${PREFIX}-stop" > /dev/null
check "docker stop ends the entrypoint at once, without SIGKILL" "true" \
  "$([[ $((SECONDS - started)) -lt 10 ]] && echo true || echo false)"
check "docker stop exits with 0" "0" "$(docker inspect "${PREFIX}-stop" --format '{{.State.ExitCode}}')"
check_contains "the stop is logged" "Stopped. Exiting!" "$(docker logs "${PREFIX}-stop" 2>&1)"

finish
