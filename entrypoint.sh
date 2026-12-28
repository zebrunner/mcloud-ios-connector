#!/bin/bash

# shellcheck source=util/debug.sh
. /opt/zebrunner/util/debug.sh
# shellcheck source=util/logger.sh
. /opt/zebrunner/util/logger.sh
# shellcheck source=util/peerfilter.sh
. /opt/zebrunner/util/peerfilter.sh

# the first log line: the image, its version and the device (CONVENTIONS.md#terminal-output)
loggerBanner mcloud-ios-connector "${IMAGE_VERSION:-dev}" "udid ${DEVICE_UDID:--}"

#### Stop
# docker stop sends SIGTERM to the entrypoint, PID 1 of the container: without a handler PID 1 ignores it and docker
# kills the container after its stop timeout. The entrypoint stops its background processes (usbmuxd, the tunnel, WDA,
# the relays) and exits with 0: the container is stopped on purpose

# stopEntrypoint: the handler of SIGTERM and SIGINT
# it is called by the trap
# shellcheck disable=SC2329
stopEntrypoint() {
  local pid
  logger "WARN" "Stopped. Exiting!"
  # the background processes and the children of the background functions (the relays, WDA); the PIDs one per word
  for pid in $(jobs -p); do
    pkill -TERM -P "$pid" 2> /dev/null
    kill -TERM "$pid" 2> /dev/null
  done
  exit 0
}
trap stopEntrypoint TERM INT

# pause <seconds>: sleeps in the background: bash runs the handler of a signal after the foreground command only, so
# a wait for a background process lets a stop end the pause at once
pause() {
  sleep "$1" &
  wait $!
}

#### Preparation steps
# If HOST_OS is null or unset use default value (LINUX or DARWIN, mcloud-agent passes it; MACOS is the same as DARWIN)
HOST_OS="${HOST_OS:-"LINUX"}"
# How the device is reached: usb (default), wireless (lockdown over Wi-Fi), ios-sim (a simulator of the macOS host over
# ssh) or
# proxy (WebDriverAgent published by another tool)
DEVICE_CONNECTION="${DEVICE_CONNECTION:-usb}"
DEVICE_CONNECTION="${DEVICE_CONNECTION,,}"
# The ports of WebDriverAgent on the side of the device: a simulator shares the network of the macOS host, so they
# are unique for every simulator
DEVICE_WDA_PORT="${DEVICE_WDA_PORT:-$WDA_PORT}"
DEVICE_MJPEG_PORT="${DEVICE_MJPEG_PORT:-$MJPEG_PORT}"
# The Developer Disk Images mounted before the ones go-ios downloads (see the Mount DeveloperDiskImage section)
DDI_DIR="${DDI_DIR:-/opt/zebrunner/ddi}"
# false: only the images of DDI_DIR are mounted, go-ios does not download one ('ios image auto')
DDI_DOWNLOAD="${DDI_DOWNLOAD:-true}"
DDI_DOWNLOAD="${DDI_DOWNLOAD,,}"
# A reboot of the device when WDA can't start because testmanagerd of the device does not answer (see handleWdaHang)
ALLOW_REBOOT="${ALLOW_REBOOT:-false}"
ALLOW_REBOOT="${ALLOW_REBOOT,,}"
WDA_FAILURES_BEFORE_REBOOT="${WDA_FAILURES_BEFORE_REBOOT:-3}"
REBOOT_INTERVAL="${REBOOT_INTERVAL:-21600}"
# How long in seconds the device has to show its reboot after 'ios reboot' (see rebootDevice)
REBOOT_CONFIRM_TIMEOUT="${REBOOT_CONFIRM_TIMEOUT:-30}"
# How long in seconds a request of a client may keep WDA busy (it does not answer its status then) before the holder
# counts the unanswered status again (see wdaBusyRequest); 0: every unanswered status counts
WDA_BUSY_TIMEOUT="${WDA_BUSY_TIMEOUT:-300}"
# The address WebDriverAgent listens on (USE_IP of WDA): auto (by the connection), all (every interface) or an IP
# address of the device (of the macOS host for a simulator), see the WebDriverAgent address section
WDA_BIND_ADDRESS="${WDA_BIND_ADDRESS:-auto}"
WDA_BIND_ADDRESS="${WDA_BIND_ADDRESS,,}"
# true: WDA writes its XCTest log to WDA_LOG_FILE, appium shares it with the session (the same variable of appium)
SHARE_WDA_LOG="${SHARE_WDA_LOG:-false}"
SHARE_WDA_LOG="${SHARE_WDA_LOG,,}"
# How often in seconds the holder checks that lockdown of the device accepts the pair record of the host; 0: never
# (see the Lockdown health section)
LOCKDOWN_CHECK_INTERVAL="${LOCKDOWN_CHECK_INTERVAL:-300}"
# The volume of the device with the pair records: it survives a new container
lockdownDir="/var/lib/lockdown"

#### Validate configuration
# A wrong configuration can't be fixed by a restart, so exit with 0 like the other unrecoverable errors
isConfigValid=1
if [[ -z "${DEVICE_UDID}" ]]; then
  logger "ERROR" "DEVICE_UDID is required but empty or unset."
  isConfigValid=0
fi
if [[ ! "${HOST_OS^^}" =~ ^(LINUX|DARWIN|MACOS)$ ]]; then
  logger "ERROR" "HOST_OS must be LINUX, DARWIN or MACOS, but it is '$HOST_OS'."
  isConfigValid=0
fi
if [[ ! "$DEVICE_CONNECTION" =~ ^(usb|wireless|ios-sim|proxy)$ ]]; then
  logger "ERROR" "DEVICE_CONNECTION must be usb, wireless, ios-sim or proxy, but it is '$DEVICE_CONNECTION'."
  isConfigValid=0
fi
# A wireless device is added to the netmuxd of the container by its address, unless an external usbmuxd (the one
# of the macOS host) already knows it; the WebDriverAgent of the proxy connection is published on DEVICE_ADDRESS
if [[ "$DEVICE_CONNECTION" == "proxy" || ("$DEVICE_CONNECTION" == "wireless" && -z "$USBMUXD_SOCKET_ADDRESS") ]] &&
  [[ -z "$DEVICE_ADDRESS" ]]; then
  logger "ERROR" "DEVICE_ADDRESS is required for the '$DEVICE_CONNECTION' connection."
  isConfigValid=0
fi
if [[ "$DEVICE_CONNECTION" == "ios-sim" ]]; then
  if [[ ! "${HOST_OS^^}" =~ ^(DARWIN|MACOS)$ ]]; then
    logger "ERROR" "Simulators run on a macOS host only (HOST_OS=DARWIN), but HOST_OS is '$HOST_OS'."
    isConfigValid=0
  fi
  if [[ -z "$HOST_SSH_USER" ]]; then
    logger "ERROR" "HOST_SSH_USER is required for the ios-sim connection."
    isConfigValid=0
  fi
  # the udid and the bundle id are parts of the commands of the shell of the macOS host
  if [[ -n "$DEVICE_UDID" && ! "$DEVICE_UDID" =~ ^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$ ]]; then
    logger "ERROR" "DEVICE_UDID of a simulator must be a UUID, but it is '$DEVICE_UDID'."
    isConfigValid=0
  fi
  if [[ ! "$WDA_BUNDLEID" =~ ^[A-Za-z0-9.-]+$ ]]; then
    logger "ERROR" "WDA_BUNDLEID must be a bundle identifier (letters, digits, '.' and '-'), but it is '$WDA_BUNDLEID'."
    isConfigValid=0
  fi
fi
numericVars=(POLLING_SEC USBMUXD_PORT WDA_PORT MJPEG_PORT WDA_WAIT_TIMEOUT DEVICE_UNAVAILABLE_TIMEOUT DEVICE_WDA_PORT
  DEVICE_MJPEG_PORT WDA_FAILURES_BEFORE_REBOOT REBOOT_INTERVAL REBOOT_CONFIRM_TIMEOUT WDA_BUSY_TIMEOUT LOCKDOWN_CHECK_INTERVAL)
if [[ "$DEVICE_CONNECTION" == "ios-sim" ]]; then
  numericVars+=(HOST_SSH_PORT HOST_SSH_PROXY_PORT)
fi
for var in "${numericVars[@]}"; do
  if [[ ! "${!var}" =~ ^[0-9]+$ ]]; then
    logger "ERROR" "$var must be a non-negative integer, but it is '${!var}'."
    isConfigValid=0
  fi
done
if [[ ! "$DDI_DOWNLOAD" =~ ^(true|false)$ ]]; then
  logger "ERROR" "DDI_DOWNLOAD must be true or false, but it is '$DDI_DOWNLOAD'."
  isConfigValid=0
fi
if [[ ! "$ALLOW_REBOOT" =~ ^(true|false)$ ]]; then
  logger "ERROR" "ALLOW_REBOOT must be true or false, but it is '$ALLOW_REBOOT'."
  isConfigValid=0
fi
if [[ ! "$SHARE_WDA_LOG" =~ ^(true|false)$ ]]; then
  logger "ERROR" "SHARE_WDA_LOG must be true or false, but it is '$SHARE_WDA_LOG'."
  isConfigValid=0
fi
if [[ "$WDA_FAILURES_BEFORE_REBOOT" =~ ^0+$ ]]; then
  logger "ERROR" "WDA_FAILURES_BEFORE_REBOOT must be 1 or more."
  isConfigValid=0
fi
# the address is a part of the commands of the shell of the macOS host (simulators): an IPv4 or IPv6 literal only
if [[ ! "$WDA_BIND_ADDRESS" =~ ^(auto|all|([0-9]{1,3}\.){3}[0-9]{1,3}|[0-9a-f]*:[0-9a-f:.]*)$ ]]; then
  logger "ERROR" "WDA_BIND_ADDRESS must be auto, all or an IP address, but it is '$WDA_BIND_ADDRESS'."
  isConfigValid=0
fi
if [[ $isConfigValid -eq 0 ]]; then
  logger "ERROR" "Invalid configuration. Exiting!"
  exit 0
fi
logger "Connection of the device: '$DEVICE_CONNECTION'."

#### WebDriverAgent address
# WebDriverAgent has no authentication, so it listens on the loopback of the device wherever the connector reaches it
# there, and no other host of the network of the device reaches it:
# - usb: 'ios forward' connects through usbmuxd (the one of the container or of the macOS host), the device opens the
#   connection on its loopback, also with the tunnel of iOS 17+ (the tunnel is not used for the forwarded ports);
# - ios-sim: the relays reach the macOS host through host.docker.internal, Docker Desktop connects to the loopback of
#   the host; another HOST_SSH_HOST (a remote Mac) reaches the network address of the host;
# - wireless: netmuxd and the usbmuxd of the macOS host connect to the network address of the device, WDA must listen
#   there;
# - proxy: WDA is started by another tool.
# The MJPEG server of WDA follows USE_IP since appium/WebDriverAgent 16.15.3 (and zebrunner/WebDriverAgent after
# 11.4.1), the older builds keep it on every interface
wdaBindIp=""
case "$WDA_BIND_ADDRESS" in
auto)
  if [[ "$DEVICE_CONNECTION" == "usb" ]] ||
    [[ "$DEVICE_CONNECTION" == "ios-sim" && "${HOST_SSH_HOST,,}" == "host.docker.internal" ]]; then
    wdaBindIp="127.0.0.1"
  fi
  ;;
all) ;;
*) wdaBindIp="$WDA_BIND_ADDRESS" ;;
esac

# logWdaAddress: tells the address WebDriverAgent listens on, before its start
logWdaAddress() {
  if [[ -n "$wdaBindIp" ]]; then
    logger "WebDriverAgent listens on ${wdaBindIp} only (USE_IP, WDA_BIND_ADDRESS=${WDA_BIND_ADDRESS}); its MJPEG server too with a WebDriverAgent build that binds it (README.md#webdriveragent-address)."
  elif [[ "$WDA_BIND_ADDRESS" == "all" ]]; then
    logger "WARN" "WebDriverAgent listens on all the interfaces, it has no authentication (WDA_BIND_ADDRESS=all)."
  elif [[ "$DEVICE_CONNECTION" == "ios-sim" ]]; then
    logger "WebDriverAgent listens on all the interfaces of the macOS host: HOST_SSH_HOST '${HOST_SSH_HOST}' reaches it over the network (WDA_BIND_ADDRESS=auto)."
  else
    logger "WebDriverAgent listens on all the interfaces of the device: the '${DEVICE_CONNECTION}' connection reaches it over the network (WDA_BIND_ADDRESS=auto)."
  fi
}

#### Background processes
# The relays, runWda and forwardPort run in the background, so their exit ends only their subshell. A background
# failure is passed to the entrypoint with this file, the entrypoint exits with its content (see exitOnBackgroundFailure)
backgroundExitFile="/tmp/log/background.exit"
rm -f "$backgroundExitFile"

# exitInBackground <code>: ends the background subshell and asks the entrypoint to exit with the code
exitInBackground() {
  echo "$1" > "$backgroundExitFile"
  exit "$1"
}

# exitOnBackgroundFailure: exits with the code of a failed background process, if any
exitOnBackgroundFailure() {
  if [[ -s "$backgroundExitFile" ]]; then
    exit "$(cat "$backgroundExitFile")"
  fi
}

# problemSince <file>: the time of the first failure of a problem kept in the file, now for a new one (it is written)
problemSince() {
  local since
  since=$(cat "$1" 2> /dev/null)
  if [[ ! "$since" =~ ^[0-9]+$ ]]; then
    since=$(date +%s)
    mkdir -p "$(dirname "$1")"
    echo "$since" > "$1"
  fi
  echo "$since"
}

# exitWithinBudget <file> <problem> <hint>: asks for a restart (1) while the problem has lasted less than
# DEVICE_UNAVAILABLE_TIMEOUT seconds over the restarts, then stops them (0). The file keeps the time of its first
# failure: the filesystem of the container survives its restarts; DEVICE_UNAVAILABLE_TIMEOUT=0 restarts forever
exitWithinBudget() {
  local file="$1"
  local now
  local since
  now=$(date +%s)
  since=$(problemSince "$file")
  if [[ "$DEVICE_UNAVAILABLE_TIMEOUT" -gt 0 ]] && [[ $((now - since)) -ge "$DEVICE_UNAVAILABLE_TIMEOUT" ]]; then
    logger "ERROR" "$2 for $((now - since)) seconds (not more than $DEVICE_UNAVAILABLE_TIMEOUT allowed$3). Exiting!"
    exit 0
  fi
  logger "ERROR" "Restarting!"
  exit 1
}

#### Lockdown health
# WDA keeps answering when lockdown of the device refuses the pair record of the host (StartSession: InvalidHostID,
# e.g. the device forgot the host; ClearPasscode of an MDM unpairs every host), but every Appium session fails in a
# second: XCUITest installs the app through InstallationProxy, which needs lockdown. So the holder starts a lockdown
# session every LOCKDOWN_CHECK_INTERVAL seconds (usb and wireless: the pair record of usbmuxd or netmuxd; a simulator and
# the proxy connection have none). While the device refuses the record the connector does not forward the WDA and MJPEG
# ports: STF loses the device as when WDA does not answer, and the hub does not offer it; WDA keeps running on the
# device. A device that refuses the record at the start waits for it in the running container (the poll of the
# device): WDA is not started, no restart, the wait does not count for DEVICE_UNAVAILABLE_TIMEOUT. The state file
# tells the reason: mcloud-agent reads it (docker exec <connector> cat <file>, running connectors only) to pair a
# supervised device again with the supervision identity, and the healthcheck of the image fails while it exists
lockdownRefusedFile="/run/mcloud/lockdown-refused"
# while the device refuses the record, the holder checks lockdown this often: a new pairing is noticed quickly
LOCKDOWN_REFUSED_INTERVAL=30
lockdownChecks=0
if [[ "$DEVICE_CONNECTION" =~ ^(usb|wireless)$ && "$LOCKDOWN_CHECK_INTERVAL" -gt 0 ]]; then
  lockdownChecks=1
else
  rm -f "$lockdownRefusedFile"
fi
# the SECONDS of the last check of the holder, empty: the first check of the holder checks lockdown too
lastLockdownCheck=""

# lockdownRefusal <output>: the reason in the output of go-ios when lockdown of the device refuses the pair record of
# the host (the error of StartSession); nothing for another failure (a USB drop, a timeout, a device that is not found)
lockdownRefusal() {
  grep -oE 'InvalidHostID|InvalidPairRecord' <<< "$1" | head -1
}

# isLockdownRefused: lockdown of the device refuses the pair record of the host (the state file exists)
isLockdownRefused() {
  [[ $lockdownChecks -eq 1 && -e "$lockdownRefusedFile" ]]
}

# lockdownRefused <reason> <output>: writes the state file of the refusal and stops the forwarding of WDA (forwardPort
# waits while the file exists); logged once per refusal: the file survives the restarts of the container
lockdownRefused() {
  if [[ "$(cat "$lockdownRefusedFile" 2> /dev/null)" != "$1" ]]; then
    mkdir -p "$(dirname "$lockdownRefusedFile")"
    echo "$1" > "$lockdownRefusedFile"
    logger "ERROR" "The device does not accept the pair record of this host ($1): ${2//$'\n'/ }"
    logger "ERROR" "A supervised device is paired again by mcloud-agent with the supervision identity (MDM_SUPERVISION_P12 of the agent), by hand: P12_PASSWORD=... ios pair --p12file=<supervision.p12> --udid=${DEVICE_UDID}. A device that is not supervised: unplug and plug it, unlock it and tap Trust. Until then the WDA and MJPEG ports are not forwarded (the device is not offered) and lockdown is checked every ${LOCKDOWN_REFUSED_INTERVAL} seconds (${lockdownRefusedFile})."
  fi
  pkill -f "ios forward ${WDA_PORT} " 2> /dev/null
  pkill -f "ios forward ${MJPEG_PORT} " 2> /dev/null
}

# lockdownAccepted: the device accepts the pair record again (e.g. it was paired again): the state file is removed and
# the new pair record is backed up
lockdownAccepted() {
  [[ -e "$lockdownRefusedFile" ]] || return 0
  rm -f "$lockdownRefusedFile"
  logger "The device accepts the pair record of this host again."
  backupPairRecord
}

# checkLockdown: starts a lockdown session with the pair record of the host (mcloud-ios lockdown) when it is due: every
# LOCKDOWN_CHECK_INTERVAL seconds, at every check of the holder while the device refuses the record. Another failure
# (a USB drop, a timeout) changes nothing
checkLockdown() {
  local output
  local reason
  [[ $lockdownChecks -eq 1 ]] || return 0
  if ! isLockdownRefused && [[ -n "$lastLockdownCheck" ]] &&
    [[ $((SECONDS - lastLockdownCheck)) -lt $LOCKDOWN_CHECK_INTERVAL ]]; then
    return 0
  fi
  lastLockdownCheck=$SECONDS
  if output=$(mcloud-ios lockdown "$DEVICE_UDID" 2>&1); then
    lockdownAccepted
    return 0
  fi
  reason=$(lockdownRefusal "$output")
  if [[ -n "$reason" ]]; then
    lockdownRefused "$reason" "$output"
  else
    logger "WARN" "Lockdown of the device is not checked: ${output//$'\n'/ }"
  fi
}

# the seconds a check waits for the status of WDA
wdaStatusTimeout=5

# isWdaUp: WebDriverAgent answers its status on WDA_HOST:WDA_PORT (GET: the newer WDA builds answer 404 to HEAD)
isWdaUp() {
  curl -s -o /dev/null -w "%{http_code}" --max-time "$wdaStatusTimeout" "http://${WDA_HOST}:${WDA_PORT}/status" |
    grep -q '^200$'
}

# wdaBusyRequest: WebDriverAgent runs one request at a time, so it does not answer its status while it runs a long
# command of a client (a 'GET /source' of a big screen, typing on an old iOS). Prints '<seconds> <peer>' of the oldest
# request to WDA_PORT that waits for its answer (its connection received data after the last data it sent): older
# than the check of the status (so not the healthcheck of the image) and younger than WDA_BUSY_TIMEOUT; fails without one
wdaBusyRequest() {
  [[ "$WDA_BUSY_TIMEOUT" -gt 0 ]] || return 1
  # lastsnd and lastrcv: the milliseconds since the last data sent and received, ss omits the ones that are 0
  ss -HtinO state established "( sport = :${WDA_PORT} )" 2> /dev/null |
    awk -v min="$((wdaStatusTimeout * 1000))" -v max="$((WDA_BUSY_TIMEOUT * 1000))" '
      {
        sent = 0
        received = 0
        for (i = 5; i <= NF; i++) {
          if ($i ~ /^lastsnd:/) sent = substr($i, 9) + 0
          if ($i ~ /^lastrcv:/) received = substr($i, 9) + 0
        }
        if (received < sent && received >= min && received < max && received > age) {
          age = received
          peer = $4
        }
      }
      END {
        if (!age) exit 1
        printf "%d %s\n", age / 1000, peer
      }'
}

#### WDA can't start: testmanagerd of the device does not answer
# WDA hangs at 'loading Accessibility', 'ios runwda' fails with a timeout of the control session of testmanagerd: a
# restart of the containers does not help, a reboot of the device does (iOS 17+ with the path of Xcode 15 of go-ios:
# 'cannot initiate a IDE session'). The output of the last 'ios runwda'
wdaRunOutputFile="/tmp/log/wda-run.out"
wdaHangPattern='initiateControlSessionWithCapabilities|cannot initiate a control session|cannot initiate a IDE session|XCTestManager.*Timed out waiting for response'
# the hang was seen in this start of the container (runWda, in the background)
wdaHangSeenFile="/tmp/zebrunner/wda-hang-seen"
# the number of the starts of the container with the hang in a row: the filesystem of the container survives its
# restarts
wdaHangCountFile="/tmp/zebrunner/wda-hang-starts"
# the time of the last reboot of the device: the lockdown volume survives a new container
rebootFile="${lockdownDir}/reboot/${DEVICE_UDID}"
rm -f "$wdaHangSeenFile" "$wdaRunOutputFile"

# deviceBootTime: the boot time of the device (epoch seconds), the earliest start of its processes ('ios ps'; the
# dates before 2001 are skipped: a kernel process may have none); nothing when the device does not answer
deviceBootTime() {
  ios ps --udid="$DEVICE_UDID" 2> /dev/null |
    jq -r '[.[]? | .StartDate? | strings | sub("\\.[0-9]+"; "") | (try fromdateiso8601 catch empty) | select(. > 978307200)] |
      min // empty' 2> /dev/null
}

# deviceListed: 0 when usbmuxd (netmuxd) lists the device, 1 when its list has no device, 2 when there is no list
deviceListed() {
  local list
  list=$(ios list 2> /dev/null) || return 2
  jq -e --arg udid "$DEVICE_UDID" '.deviceList | index($udid) != null' <<< "$list" > /dev/null 2>&1 && return 0
  jq -e '.deviceList | type == "array"' <<< "$list" > /dev/null 2>&1 && return 1
  return 2
}

# confirmReboot <boot time before the reboot>: waits REBOOT_CONFIRM_TIMEOUT seconds for a sign of the reboot of the
# device: it leaves usbmuxd (USB: it disconnects), it stops answering lockdown ('ios info' fails twice in a row: a
# network device may stay in netmuxd until its heartbeat fails) or its boot time changes. 'ios reboot' may answer
# {"msg":"ok"} without rebooting, so its answer is not a sign. The sign is in rebootSign
confirmReboot() {
  local bootBefore="$1"
  local bootAfter
  local silent=0
  local waited
  local listed
  rebootSign=""
  for ((waited = 0; ; waited += 2)); do
    deviceListed
    listed=$?
    if [[ $listed -eq 1 ]]; then
      rebootSign="it left usbmuxd ${waited} seconds after 'ios reboot'"
      return 0
    fi
    if ios info --udid="$DEVICE_UDID" > /dev/null 2>&1; then
      silent=0
    else
      silent=$((silent + 1))
    fi
    if [[ $silent -ge 2 ]]; then
      rebootSign="it stopped answering ${waited} seconds after 'ios reboot'"
      return 0
    fi
    [[ $waited -lt $REBOOT_CONFIRM_TIMEOUT ]] || break
    pause 2
  done
  bootAfter=$(deviceBootTime)
  if [[ -n "$bootBefore" && -n "$bootAfter" && "$bootAfter" != "$bootBefore" ]]; then
    rebootSign="its boot time changed from $(date -u -d "@${bootBefore}" '+%Y-%m-%d %H:%M:%S' 2> /dev/null || echo "$bootBefore") to $(date -u -d "@${bootAfter}" '+%Y-%m-%d %H:%M:%S' 2> /dev/null || echo "$bootAfter") UTC"
    return 0
  fi
  return 1
}

# rebootDevice: 'ios reboot', then the reboot is confirmed (confirmReboot); a reboot without a sign is asked once more.
# Returns 1 when the device did not reboot
rebootDevice() {
  local attempt
  local bootBefore
  bootBefore=$(deviceBootTime)
  for attempt in 1 2; do
    logger "WARN" "Rebooting the device: 'ios reboot' (attempt ${attempt}/2)."
    ios reboot --udid="$DEVICE_UDID" 2>&1 | jq --raw-input '. as $line | try (fromjson) catch $line'
    if confirmReboot "$bootBefore"; then
      logger "WARN" "The device is rebooting: ${rebootSign}."
      return 0
    fi
    logger "WARN" "'ios reboot' answered, but the device did not reboot within ${REBOOT_CONFIRM_TIMEOUT} seconds: it is still in usbmuxd, it answers and its boot time is the same."
  done
  return 1
}

#### Network device of netmuxd
# netmuxd drops a network device when its heartbeat fails (Wi-Fi drops, the device sleeps or reboots) and does not add
# it again when it is back. The connector adds it again itself: a device that left netmuxd restarts the container (the
# tunnel, WDA and the forwarded ports are of the dropped device), the next start awaits the device in the container
# and adds it to netmuxd again until it answers, within DEVICE_UNAVAILABLE_TIMEOUT
ownNetmuxd=0
if [[ "$DEVICE_CONNECTION" == "wireless" && -z "$USBMUXD_SOCKET_ADDRESS" ]]; then
  ownNetmuxd=1
fi
# the device is added to netmuxd again at most once per this many seconds: netmuxd tries the lockdown of the address
# for each request
READD_INTERVAL=30
lastAdd=""

# addNetworkDevice [<level>]: adds the device to netmuxd by DEVICE_ADDRESS; fails when netmuxd did not add it, its
# reason is logged with the level (WARN by default)
addNetworkDevice() {
  local output
  lastAdd=$SECONDS
  if output=$(mcloud-ios add-network-device "$DEVICE_UDID" "$DEVICE_ADDRESS" 2>&1); then
    logger "netmuxd added the network device '$DEVICE_UDID' at '$DEVICE_ADDRESS'."
    return 0
  fi
  logger "${1:-WARN}" "netmuxd did not add the network device '$DEVICE_UDID' at '$DEVICE_ADDRESS': ${output}"
  return 1
}

# readdNetworkDevice [<level>]: the device that is not in the list of the own netmuxd is added to it again (once per
# READD_INTERVAL), logged with the level (WARN by default)
readdNetworkDevice() {
  local listed
  [[ $ownNetmuxd -eq 1 ]] || return 0
  [[ -z "$lastAdd" || $((SECONDS - lastAdd)) -ge $READD_INTERVAL ]] || return 0
  deviceListed
  listed=$?
  [[ $listed -eq 1 ]] || return 0
  logger "${1:-WARN}" "The network device '$DEVICE_UDID' is not in netmuxd (it drops a device whose heartbeat failed): adding it again."
  addNetworkDevice "${1:-WARN}"
}

# networkDeviceLeft: 0 when the device left the own netmuxd (netmuxd lists other devices or none)
networkDeviceLeft() {
  local listed
  [[ $ownNetmuxd -eq 1 ]] || return 1
  deviceListed
  listed=$?
  [[ $listed -eq 1 ]]
}

# networkDeviceLost: 0 when the device of the own netmuxd left it or does not answer
networkDeviceLost() {
  [[ $ownNetmuxd -eq 1 ]] || return 1
  networkDeviceLeft && return 0
  ! ios info --udid="$DEVICE_UDID" > /dev/null 2>&1
}

# handleWdaHang: WDA did not start in this start of the container. A start with the hang is counted; after
# WDA_FAILURES_BEFORE_REBOOT of them in a row the device is rebooted (ALLOW_REBOOT=true), at most once per
# REBOOT_INTERVAL. It sets wdaHangExit to the exit code of the entrypoint when it decides it, empty otherwise
handleWdaHang() {
  local count
  local now
  local last
  wdaHangExit=""
  [[ "$DEVICE_CONNECTION" =~ ^(usb|wireless)$ ]] || return 0
  if [[ ! -e "$wdaHangSeenFile" ]] && ! grep -qE "$wdaHangPattern" "$wdaRunOutputFile" 2> /dev/null; then
    return 0
  fi
  rm -f "$wdaHangSeenFile"
  count=$(cat "$wdaHangCountFile" 2> /dev/null)
  [[ "$count" =~ ^[0-9]+$ ]] || count=0
  count=$((count + 1))
  mkdir -p "$(dirname "$wdaHangCountFile")"
  echo "$count" > "$wdaHangCountFile"
  if [[ $count -lt $WDA_FAILURES_BEFORE_REBOOT ]]; then
    logger "WARN" "WDA can't start: testmanagerd of the device does not answer (${count}/${WDA_FAILURES_BEFORE_REBOOT} starts in a row)."
    # the starts go on until the reboot
    [[ "$ALLOW_REBOOT" == "true" ]] && wdaHangExit=1
    return 0
  fi
  if [[ "$ALLOW_REBOOT" != "true" ]]; then
    logger "WARN" "WDA can't start: testmanagerd of the device does not answer (${count} starts in a row). Device reboot is recommended (ALLOW_REBOOT=true reboots it)!"
    return 0
  fi
  now=$(date +%s)
  last=$(cat "$rebootFile" 2> /dev/null)
  if [[ "$last" =~ ^[0-9]+$ ]] && [[ $((now - last)) -lt $REBOOT_INTERVAL ]]; then
    logger "ERROR" "WDA can't start: testmanagerd of the device does not answer again, $((now - last)) seconds after its reboot (one per REBOOT_INTERVAL ${REBOOT_INTERVAL} seconds): the device needs a person. Exiting!"
    wdaHangExit=0
    return 0
  fi
  # iOS 17+ with a passcode may lose the pairing on a reboot: only with a backup of the pair record (it is restored)
  if [[ "$ios17plus" -eq 1 && "$deviceInfo" == *'"PasswordProtected":true'* && ! -s "$pairBackup" ]]; then
    logger "WARN" "WDA can't start: testmanagerd of the device does not answer (${count} starts in a row). The device is not rebooted: iOS 17+ with a passcode may lose its pairing and its pair record has no backup, reboot it by hand!"
    return 0
  fi
  rm -f "$wdaHangCountFile"
  logger "WARN" "WDA can't start: testmanagerd of the device does not answer (${count} starts in a row). Rebooting the device!"
  if ! rebootDevice; then
    # no reboot is recorded: it does not count for REBOOT_INTERVAL
    logger "ERROR" "The device did not reboot on 'ios reboot' (2 attempts): the device needs a person, reboot it by hand. Exiting!"
    wdaHangExit=0
    return 0
  fi
  # only a confirmed reboot counts for REBOOT_INTERVAL
  mkdir -p "$(dirname "$rebootFile")"
  date +%s > "$rebootFile"
  wdaHangExit=1
}

# relayPort <port> <host> <target port>: forwards the port of the container to the target, in the background;
# socat ends only when it can't listen on the port, a restart is asked then
relayPort() {
  logger "Relaying port $1 to $2:$3."
  socat TCP-LISTEN:"$1",reuseaddr,fork TCP:"$2":"$3"
  logger "ERROR" "Relay of port $1 to $2:$3 stopped. Restarting!"
  exitInBackground 1
}

# waitForWda: waits WDA_WAIT_TIMEOUT seconds for WebDriverAgent, a restart is asked when it does not answer
waitForWda() {
  local startTime
  startTime=$(date +%s)
  while [[ $((startTime + WDA_WAIT_TIMEOUT)) -gt "$(date +%s)" ]]; do
    exitOnBackgroundFailure
    if isWdaUp; then
      logger "Wda status is OK!"
      rm -f "$wdaHangCountFile"
      return 0
    fi
    logger "WARN" "Bad or no response from 'http://${WDA_HOST}:${WDA_PORT}/status'. One more attempt..."
    pause 2
  done
  handleWdaHang
  [[ "$wdaHangExit" == 0 ]] && exit 0
  logger "ERROR" "No response from WDA, or WDA is unhealthy. Restarting!"
  exit 1
}

# holdWda: the entrypoint holder, WebDriverAgent is checked every 33 seconds, a restart is asked when it does not
# answer 4 times in a row; a check while WDA runs a request of a client (wdaBusyRequest) is not counted. Lockdown is
# checked too (checkLockdown): while the device refuses the pair record WDA is not forwarded and not checked
holdWda() {
  declare -i wdaCount=0
  local busy
  local interval=33
  while :; do
    pause "$interval"
    exitOnBackgroundFailure
    if networkDeviceLeft; then
      logger "ERROR" "The network device '$DEVICE_UDID' left netmuxd (its heartbeat failed: Wi-Fi dropped, the device sleeps or reboots). Restarting to add it again!"
      exit 1
    fi
    checkLockdown
    if isLockdownRefused; then
      interval=$LOCKDOWN_REFUSED_INTERVAL
      wdaCount=0
      continue
    fi
    interval=33
    if isWdaUp; then
      logger "Wda status is OK!"
      wdaCount=0
    elif busy="$(wdaBusyRequest)"; then
      logger "Wda status is BUSY: a request of ${busy#* } waits for its answer for ${busy%% *} s (WDA_BUSY_TIMEOUT=${WDA_BUSY_TIMEOUT})."
    else
      logger "Wda status is BROKEN!"
      if [[ $wdaCount -ge 3 ]]; then
        exit 1
      else
        wdaCount+=1
      fi
    fi
  done
}

#### Peer filter
# usbmuxd (ReadPairRecord gives the pairing keys of the device), the go-ios agent and its userspace tunnel, the forward
# and the relays of WebDriverAgent have no authentication: only the STF and appium containers of the device open
# connections to the connector (CONNECTOR_PEERS, util/peerfilter.sh), before any of them listens
startPeerFilter

#### Proxy connection
# WebDriverAgent of the device is started and published by another tool (e.g. an Apple TV tunnel of the host): the
# connector only relays its ports, so the other containers of the device reach it as usual
if [[ "$DEVICE_CONNECTION" == "proxy" ]]; then
  relayPort "$WDA_PORT" "$DEVICE_ADDRESS" "$DEVICE_WDA_PORT" &
  relayPort "$MJPEG_PORT" "$DEVICE_ADDRESS" "$DEVICE_MJPEG_PORT" &
  waitForWda
  holdWda
fi

#### Simulator connection
# The simulator runs on the macOS host: the connector boots it, installs and launches WebDriverAgent over ssh and relays
# the ports of WebDriverAgent and ssh, so the other containers of the device reach it as usual
if [[ "$DEVICE_CONNECTION" == "ios-sim" ]]; then
  # ssh refuses a private key readable by others, the mounted one is copied
  sshKey="/tmp/zebrunner/ssh_key"
  mkdir -p /tmp/zebrunner
  if ! cp "$HOST_SSH_KEY" "$sshKey" 2> /dev/null; then
    logger "ERROR" "The ssh key '$HOST_SSH_KEY' of the macOS host is not found. Exiting!"
    exit 0
  fi
  chmod 600 "$sshKey"

  # hostSsh <command>: runs the command on the macOS host
  hostSsh() {
    ssh -i "$sshKey" -p "$HOST_SSH_PORT" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
      -o UserKnownHostsFile=/tmp/zebrunner/known_hosts -o ConnectTimeout=10 -o ServerAliveInterval=15 \
      "${HOST_SSH_USER}@${HOST_SSH_HOST}" "$@"
  }

  declare -i index=0
  isHostConnected=0
  while [[ $index -lt 10 ]]; do
    if sshOutput=$(hostSsh true 2>&1); then
      isHostConnected=1
      break
    fi
    if [[ "$sshOutput" == *"Permission denied"* ]]; then
      logger "ERROR" "The macOS host refuses the ssh key of ${HOST_SSH_USER}@${HOST_SSH_HOST}: ${sshOutput}"
      logger "ERROR" "Add the public key to ~/.ssh/authorized_keys of the user. Exiting!"
      exit 0
    fi
    logger "WARN" "The macOS host is not reachable over ssh: ${sshOutput}. One more attempt..."
    pause "${POLLING_SEC}"
    index+=1
  done
  if [[ $isHostConnected -eq 0 ]]; then
    logger "ERROR" "The macOS host ${HOST_SSH_HOST}:${HOST_SSH_PORT} is not reachable over ssh. Restarting!"
    exit 1
  fi
  logger "The macOS host ${HOST_SSH_USER}@${HOST_SSH_HOST} is reachable over ssh."

  # the simulator, its runtime and type
  simulator=$(hostSsh xcrun simctl list devices --json 2> /dev/null | jq -c --arg udid "$DEVICE_UDID" \
    '[.devices | to_entries[] | .key as $runtime | .value[] | select(.udid == $udid) | . + {runtime: $runtime}] | first // empty')
  if [[ -z "$simulator" ]]; then
    logger "ERROR" "Simulator '$DEVICE_UDID' is not found by 'xcrun simctl list devices' on the macOS host. Exiting!"
    exit 0
  fi
  logger "Simulator: $simulator"
  simulatorRuntime=$(echo "$simulator" | jq -r '.runtime')
  case "$simulatorRuntime $(echo "$simulator" | jq -r '.deviceTypeIdentifier')" in
  *tvOS*) deviceType="tvOS" ;;
  *iPad*) deviceType="Tablet" ;;
  *) deviceType="Phone" ;;
  esac
  logger "Detected simulator runtime: '$simulatorRuntime', device type: '$deviceType'"

  logger "Booting the simulator."
  if ! bootOutput=$(hostSsh xcrun simctl bootstatus "$DEVICE_UDID" -b 2>&1); then
    logger "ERROR" "The simulator is not booted: ${bootOutput}. Restarting!"
    exit 1
  fi
  logger "The simulator is booted."

  # WDA_FILE is installed on every start: the installation takes seconds on a simulator and replaces a WDA that can't
  # be launched without xcodebuild (e.g. the one of an earlier xcodebuild session); without it the installed one is used
  if [[ ! -e "$WDA_FILE" ]] && hostSsh xcrun simctl get_app_container "$DEVICE_UDID" "$WDA_BUNDLEID" > /dev/null 2>&1; then
    logger "'$WDA_BUNDLEID' app is already installed, there is no '$WDA_FILE' to replace it"
  else
    if [[ ! -e "$WDA_FILE" ]]; then
      logger "ERROR" "'$WDA_FILE' (a simulator build of WDA: a .app folder or its .zip) does not exist. Exiting!"
      exit 0
    fi
    # the app is copied to the host and installed from there, a .zip is extracted first
    remoteDir="/tmp/zebrunner-wda-${DEVICE_UDID}"
    logger "Installing WDA application on the simulator:"
    if ! tar -C "$(dirname "$WDA_FILE")" -cf - "$(basename "$WDA_FILE")" |
      hostSsh "rm -rf '$remoteDir' && mkdir -p '$remoteDir' && tar -xf - -C '$remoteDir'"; then
      logger "ERROR" "Can't copy '$WDA_FILE' to the macOS host. Restarting!"
      exit 1
    fi
    # the remote commands are expanded by the shell of the host
    # shellcheck disable=SC2016
    wdaInstall=$(hostSsh "cd '$remoteDir' && for f in *.zip; do test -f \"\$f\" && ditto -x -k \"\$f\" .; done; " \
      "app=\$(find . -maxdepth 3 -type d -name '*.app' | head -1); test -n \"\$app\" || { echo 'no .app found'; exit 1; }; " \
      "xcrun simctl install '$DEVICE_UDID' \"\$app\"" 2>&1)
    wdaInstallStatus=$?
    hostSsh "rm -rf '$remoteDir'" > /dev/null 2>&1
    if [[ $wdaInstallStatus -ne 0 ]]; then
      logger "ERROR" "Error while installing WDA_FILE: '$WDA_FILE': ${wdaInstall}. Exiting!"
      exit 0
    fi
  fi

  logger "Starting WebDriverAgent application on port '$DEVICE_WDA_PORT' of the macOS host."
  logWdaAddress
  wdaBindEnv=()
  [[ -n "$wdaBindIp" ]] && wdaBindEnv=("SIMCTL_CHILD_USE_IP=$wdaBindIp")
  if ! wdaLaunch=$(hostSsh "SIMCTL_CHILD_USE_PORT=$DEVICE_WDA_PORT SIMCTL_CHILD_MJPEG_SERVER_PORT=$DEVICE_MJPEG_PORT" \
    "${wdaBindEnv[@]}" \
    "SIMCTL_CHILD_WDA_PRODUCT_BUNDLE_IDENTIFIER='$WDA_BUNDLEID' SIMCTL_CHILD_UITEST_DISABLE_ANIMATIONS=YES" \
    "xcrun simctl launch --terminate-running-process '$DEVICE_UDID' '$WDA_BUNDLEID'" 2>&1); then
    logger "ERROR" "WDA can't be launched: ${wdaLaunch}. Restarting!"
    exit 1
  fi
  logger "WDA is launched: ${wdaLaunch}"

  relayPort "$WDA_PORT" "$HOST_SSH_HOST" "$DEVICE_WDA_PORT" &
  relayPort "$MJPEG_PORT" "$HOST_SSH_HOST" "$DEVICE_MJPEG_PORT" &
  # the appium container runs xcrun of the host over ssh through the connector
  relayPort "$HOST_SSH_PROXY_PORT" "$HOST_SSH_HOST" "$HOST_SSH_PORT" &
  waitForWda
  holdWda
fi

#### Backup of the pair record
# The usbmuxd of the container removes the pair record of the device on any SSL error of its preflight ("The stored
# pair record for device ... is invalid. Removing."), also of a USB connection dropped in the TLS handshake while the
# device still trusts the host; without the record the device needs a person at its Trust dialog. The record of a
# device that answered is kept in the backup folder of the lockdown volume (usbmuxd, netmuxd and go-ios read only the
# files of /var/lib/lockdown) and put back when it is missing. A restored record removed again PAIR_RESTORE_LIMIT
# times before the device answers is rejected by the device (erased, "Reset Location & Privacy"): it is kept as
# rejected and not restored again. Only for the usbmuxd of the container: the one of a macOS host keeps its own records
pairRecord="${lockdownDir}/${DEVICE_UDID}.plist"
pairBackupDir="${lockdownDir}/backup"
pairBackup="${pairBackupDir}/${DEVICE_UDID}.plist"
# the number of the restores of the backup since the device answered last time
pairRestoresFile="${pairBackupDir}/${DEVICE_UDID}.restores"
PAIR_RESTORE_LIMIT=3
ownUsbmuxd=0
if [[ "$DEVICE_CONNECTION" == "usb" && -z "$USBMUXD_SOCKET_ADDRESS" ]]; then
  ownUsbmuxd=1
fi

# backupPairRecord: keeps a copy of the pair record of the device that answered (mode 600, a secret: the private key
# of the host), only when it differs from the copy
backupPairRecord() {
  [[ $ownUsbmuxd -eq 1 && -s "$pairRecord" ]] || return 0
  rm -f "$pairRestoresFile"
  cmp -s "$pairRecord" "$pairBackup" 2> /dev/null && return 0
  if (umask 077 && mkdir -p "$pairBackupDir" && cp "$pairRecord" "${pairBackup}.tmp" && mv "${pairBackup}.tmp" "$pairBackup"); then
    logger "The pair record of '$DEVICE_UDID' is backed up to '$pairBackup'."
  else
    rm -f "${pairBackup}.tmp"
    logger "WARN" "The pair record of '$DEVICE_UDID' is not backed up to '$pairBackup'."
  fi
}

# restorePairRecord: puts the backup back when the pair record is missing; returns 1 when nothing is restored
restorePairRecord() {
  local restores
  local rejected
  [[ $ownUsbmuxd -eq 1 && ! -e "$pairRecord" && -s "$pairBackup" ]] || return 1
  restores=$(cat "$pairRestoresFile" 2> /dev/null)
  [[ "$restores" =~ ^[0-9]+$ ]] || restores=0
  if [[ $restores -ge $PAIR_RESTORE_LIMIT ]]; then
    rejected="${pairBackup}.rejected-$(date +%Y%m%dT%H%M%S)"
    mv "$pairBackup" "$rejected"
    rm -f "$pairRestoresFile"
    logger "ERROR" "The restored pair record of '$DEVICE_UDID' was removed $restores times: the device does not trust this host. The backup is kept as '$rejected' and not restored."
    return 1
  fi
  if (umask 077 && cp "$pairBackup" "${pairRecord}.tmp" && mv "${pairRecord}.tmp" "$pairRecord"); then
    echo $((restores + 1)) > "$pairRestoresFile"
    logger "WARN" "The pair record of '$DEVICE_UDID' was removed (usbmuxd: an SSL error of StartSession, e.g. a USB drop); restored from the backup of $(date -r "$pairBackup" '+%Y-%m-%d %H:%M:%S' 2> /dev/null) ($((restores + 1))/${PAIR_RESTORE_LIMIT})."
    return 0
  fi
  rm -f "${pairRecord}.tmp"
  logger "WARN" "The pair record of '$DEVICE_UDID' is not restored from '$pairBackup'."
  return 1
}

# usbmuxd reads the record in its preflight of the device: it is restored before usbmuxd starts
restorePairRecord

#### Establish and check usbmuxd connection
# Check if $USBMUXD_PORT port is free
declare -i index=0
isLocalPortFree=0
# TODO: adjust timeout based on real usage
while [[ $index -lt 10 ]]; do
  # If we can connect to the port, then someone is already waiting for a connection on this port
  if nc -z 127.0.0.1 "$USBMUXD_PORT"; then
    logger "ERROR" "127.0.0.1 $USBMUXD_PORT port is busy. One more attempt..."
    index+=1
    sleep 1
  else
    isLocalPortFree=1
    break
  fi
done
index=0

if [[ $isLocalPortFree -eq 1 ]]; then
  logger "127.0.0.1 $USBMUXD_PORT port is free."
else
  logger "ERROR" "127.0.0.1 $USBMUXD_PORT port is busy. Exiting!"
  exit 0
fi

# Check if selected usbmuxd socket available
declare -i index=0
isUsbmuxdConnected=0
if [[ -z $USBMUXD_SOCKET_ADDRESS ]]; then
  if [[ "$DEVICE_CONNECTION" == "wireless" ]]; then
    # netmuxd serves the usbmuxd protocol for a device of the network: no mDNS (the docker network does not pass it),
    # the device is added by its address and found by its pair record in /var/lib/lockdown
    logger "Start containerized netmuxd service/process for the network device."
    RUST_LOG="${RUST_LOG:-info}" netmuxd --disable-usb --disable-mdns --plist-storage /var/lib/lockdown &
  else
    logger "Start containerized usbmuxd service/process."
    usbmuxd -f &
  fi
  # Check if '/var/run/usbmuxd' exists
  while [[ $index -lt 10 ]]; do
    if ! socat /dev/null UNIX-CONNECT:/var/run/usbmuxd; then
      logger "ERROR" "Can't connect to '/var/run/usbmuxd'. One more attempt..."
      index+=1
      sleep 1
    else
      isUsbmuxdConnected=1
      socat TCP-LISTEN:"$USBMUXD_PORT",reuseaddr,fork UNIX-CONNECT:/var/run/usbmuxd &
      break
    fi
  done
  index=0
  if [[ $isUsbmuxdConnected -eq 1 && "$DEVICE_CONNECTION" == "wireless" ]]; then
    logger "Adding the network device '$DEVICE_UDID' at '$DEVICE_ADDRESS' to netmuxd."
    if [[ ! -f "/var/lib/lockdown/${DEVICE_UDID}.plist" ]]; then
      logger "WARN" "No pair record /var/lib/lockdown/${DEVICE_UDID}.plist: connect the device over USB once to pair it."
    fi
    # a device that is not reachable yet is added again while it is awaited (see networkDeviceAwaited)
    addNetworkDevice
  fi
else
  # rm /var/run/usbmuxd in advance to be able to start socat and join it to $USBMUXD_SOCKET_ADDRESS
  # rm -f /var/run/usbmuxd
  # socat UNIX-LISTEN:/var/run/usbmuxd,fork,reuseaddr,mode=777 TCP:"$USBMUXD_SOCKET_ADDRESS" &

  # Check if 'USBMUXD_SOCKET_ADDRESS' exists
  while [[ $index -lt 10 ]]; do
    if ! socat /dev/null TCP:"$USBMUXD_SOCKET_ADDRESS"; then
      logger "ERROR" "Can't connect to USBMUXD_SOCKET_ADDRESS: '$USBMUXD_SOCKET_ADDRESS'. One more attempt..."
      index+=1
      sleep 1
    else
      isUsbmuxdConnected=1
      socat TCP-LISTEN:"$USBMUXD_PORT",reuseaddr,fork TCP:"$USBMUXD_SOCKET_ADDRESS" &
      break
    fi
  done
  index=0
fi

if [[ $isUsbmuxdConnected -eq 1 ]]; then
  logger "Usbmuxd socket is available."
else
  logger "ERROR" "Usbmuxd socket is not available. Exiting!"
  exit 0
fi

# Check if 127.0.0.1 $USBMUXD_PORT port is accessible now
declare -i index=0
isPortAccessible=0
while [[ $index -lt 10 ]]; do
  if ! nc -z 127.0.0.1 "$USBMUXD_PORT"; then
    logger "ERROR" "Usbmuxd forwarding is not established. One more attempt..."
    index+=1
    sleep 1
  else
    isPortAccessible=1
    break
  fi
done
index=0

if [[ $isPortAccessible -eq 1 ]]; then
  logger "Usbmuxd forwarding established."
else
  logger "ERROR" "Usbmuxd forwarding is not established. Exiting!"
  exit 0
fi

#### Check device connection
# The file tells for how long the device has been unavailable (e.g. unpaired) over the restarts, see exitWithinBudget
deviceUnavailableFile="/tmp/zebrunner/device-unavailable-since"

# networkDeviceAwaited: a network device of the own netmuxd that does not answer (out of the Wi-Fi, asleep, rebooting)
# is awaited in the container after the 10 polls, added to netmuxd again meanwhile, rather than restarted: as long as
# it has been unavailable for less than DEVICE_UNAVAILABLE_TIMEOUT over the restarts (0: forever); an unpaired device
# is not awaited
networkDeviceAwaited() {
  local since
  [[ $ownNetmuxd -eq 1 ]] || return 1
  [[ "${deviceInfo}" != *"PairRecord"* && "${deviceInfo}" != *"is the device paired"* ]] || return 1
  since=$(problemSince "$deviceUnavailableFile")
  [[ "$DEVICE_UNAVAILABLE_TIMEOUT" -eq 0 || $(($(date +%s) - since)) -lt "$DEVICE_UNAVAILABLE_TIMEOUT" ]] || return 1
  if [[ $index -eq 10 ]]; then
    logger "WARN" "The network device '$DEVICE_UDID' at '$DEVICE_ADDRESS' does not answer: awaiting it in the container, it is added to netmuxd again every ${READD_INTERVAL} seconds (DEVICE_UNAVAILABLE_TIMEOUT ${DEVICE_UNAVAILABLE_TIMEOUT})."
  fi
}

declare -i index=0
isAvailable=0
# quiet: the polls of an awaited network device are logged once per 12
quiet=0
# the device that refuses the pair record is awaited (see Lockdown health): its wait is logged once
refusalAwaited=0
while [[ $index -lt 10 ]] || networkDeviceAwaited; do
  quiet=0
  [[ $index -lt 10 || $((index % 12)) -eq 0 ]] || quiet=1
  if [[ $quiet -eq 1 ]]; then
    readdNetworkDevice DEBUG
  else
    readdNetworkDevice
  fi
  if deviceInfo=$(ios info --udid="$DEVICE_UDID" 2>&1); then
    logger "Device '$DEVICE_UDID' is available."
    logger "Device info:"
    echo "$deviceInfo" | jq --raw-input '. as $line | try (fromjson) catch $line'
    isAvailable=1
    lockdownAccepted
    backupPairRecord
    break
  elif restorePairRecord; then
    # usbmuxd removed the record in its preflight of this start: a new usbmuxd reads the restored one
    logger "ERROR" "Restarting with the restored pair record!"
    exit 1
  elif [[ $lockdownChecks -eq 1 ]] && refusal=$(lockdownRefusal "$deviceInfo") && [[ -n "$refusal" ]]; then
    # the device waits for a new pairing in the running container (mcloud-agent pairs the device of a running
    # connector only): no restart, and the wait does not count for DEVICE_UNAVAILABLE_TIMEOUT
    lockdownRefused "$refusal" "$deviceInfo"
    if [[ $refusalAwaited -eq 0 ]]; then
      logger "WARN" "Waiting for the device to accept the pair record of this host (${refusal}): WDA is not started, lockdown is checked every ${LOCKDOWN_REFUSED_INTERVAL} seconds."
      refusalAwaited=1
    else
      logger "DEBUG" "The device still does not accept the pair record of this host (${refusal})."
    fi
    rm -f "$deviceUnavailableFile"
    index=0
    pause "$LOCKDOWN_REFUSED_INTERVAL"
    continue
  elif [[ "${deviceInfo}" == *"PairRecord"* || "${deviceInfo}" == *"is the device paired"* ]]; then
    logger "WARN" "No pair record of '$DEVICE_UDID'."
  elif [[ "${deviceInfo}" == *"failed getting info"* ]]; then
    logger "WARN" "Failed getting info."
  elif [[ "${deviceInfo}" == *"Timed out waiting for response for message"* ]]; then
    # Timed out error: no device info (the iOS version and the device class), so the device is polled again
    # {"channel_id":"com.apple.instruments.server.services.deviceinfo","error":"Timed out waiting for response for message:5 channel:0","level":"error","msg":"failed requesting channel","time":"2023-09-05T15:19:27Z"}
    logger "WARN" "Timed out waiting for response. Device reboot is recommended!"
  elif [[ $quiet -eq 0 ]]; then
    logger "WARN" "Device is not found '$DEVICE_UDID'!"
  fi

  [[ $quiet -eq 1 ]] || logger "WARN" "Waiting for ${POLLING_SEC} seconds."
  pause "${POLLING_SEC}"
  index+=1
done
index=0

if [[ $isAvailable -eq 0 ]]; then
  logger "ERROR" "Device is not available:"
  echo "$deviceInfo" | jq --raw-input '. as $line | try (fromjson) catch $line'
  if [[ $ownUsbmuxd -eq 1 && ! -e "$pairRecord" ]]; then
    logger "ERROR" "No pair record of '$DEVICE_UDID': the device does not trust this host. Unlock it and accept the Trust dialog (docker exec <connector> ios pair --udid=${DEVICE_UDID})."
  fi

  exitWithinBudget "$deviceUnavailableFile" "Device is unavailable" ", is it unpaired?"
fi
rm -f "$deviceUnavailableFile"

#### Detect device OS version
ios17plus=0
userspaceTunnel=0
deviceOsVersion=$(echo "$deviceInfo" | sed -n 's/.*"ProductVersion":"\([^"]*\).*/\1/p')
logger "Detected device os version: $deviceOsVersion"
# removes everything from the first dot '.' onwards
majorOsVersion="${deviceOsVersion%%.*}"
if [[ "$majorOsVersion" -gt 0 ]] 2> /dev/null; then
  logger "Major os version detected as '$majorOsVersion'"
  if [[ "$majorOsVersion" -ge 17 ]]; then
    ios17plus=1
  fi
  # go-ios runs the tunnel in user space over lockdown (CoreDeviceProxy) for the versions after 17.4.0
  IFS=. read -r _ minorOsVersion patchOsVersion <<< "$deviceOsVersion"
  if [[ "$majorOsVersion" -gt 17 ]] ||
    [[ "$majorOsVersion" -eq 17 && $((10#${minorOsVersion:-0} * 1000 + 10#${patchOsVersion:-0})) -gt 4000 ]]; then
    userspaceTunnel=1
  fi
else
  logger "WARN" "Can't detect major os version: $majorOsVersion"
fi

#### Detect device type
# DeviceClass is iPhone, iPad, iPod or AppleTV
deviceClass=$(echo "$deviceInfo" | sed -n 's/.*"DeviceClass":"\([^"]*\).*/\1/p')
case "$deviceClass" in
iPad) deviceType="Tablet" ;;
AppleTV) deviceType="tvOS" ;;
*) deviceType="Phone" ;;
esac
logger "Detected device class: '$deviceClass', device type: '$deviceType'"
# WDA of tvOS is a separate runner with its own xctest bundle, the bundle ids are the same as for iOS.
# Parameters set manually are never overridden.
if [[ "$deviceType" == "tvOS" ]] && [[ -z "${XCTEST_CONFIG}" ]]; then
  XCTEST_CONFIG="WebDriverAgentRunner_tvOS.xctest"
  logger "XCTEST_CONFIG is not set, using '$XCTEST_CONFIG' for tvOS."
fi

#### Run go-ncm and check connection
# go-ncm (the CDC-NCM network interface of the USB device) is the link of the kernel tunnel of iOS 17.0 - 17.4.0 on the
# usb device of a Linux host; the userspace tunnel after 17.4.0 runs over lockdown and needs none (an Apple TV has no
# USB configuration of NCM, go-ncm fails there)
usbOnLinux=0
if [[ ${HOST_OS^^} = "LINUX" && "$DEVICE_CONNECTION" == "usb" ]]; then
  usbOnLinux=1
fi
if [[ "$ios17plus" -eq 1 && "$usbOnLinux" -eq 1 && "$userspaceTunnel" -eq 0 ]]; then
  logger "Starting go-ncm and its reporting on 3030 port."
  # To check 'curl 127.0.0.1:3030/metrics'
  go-ncm --prometheusport=3030 &
  declare -i index=0
  isNcmConnected=0
  # TODO: adjust timeout based on real usage
  while [[ $index -lt 10 ]]; do
    if ! curl -Is 127.0.0.1:3030/metrics | head -1 | grep -q '200'; then
      logger "Ncm '/metrics' endpoint is not available."
    else
      deviceCount=$(curl -s 127.0.0.1:3030/metrics | grep "^device_count" | cut -d ' ' -f2)
      logger "Found $deviceCount device connected with ncm."
      [[ "$deviceCount" -ge 1 ]] && isNcmConnected=1 && break
    fi
    logger "WARN" "Waiting for ${POLLING_SEC} seconds."
    pause "${POLLING_SEC}"
    index+=1
  done
  index=0

  if [[ $isNcmConnected -eq 0 ]]; then
    logger "ERROR" "Ncm can't connect with device. Restarting!"
    exit 1
  fi
fi

#### Start and check tunnel
if [[ "$ios17plus" -eq 1 && "$usbOnLinux" -eq 0 && "$userspaceTunnel" -eq 0 ]]; then
  logger "WARN" "iOS ${deviceOsVersion} needs the kernel tunnel of go-ncm (usb of a Linux host), the '$DEVICE_CONNECTION' connection has no tunnel: WDA is expected to be started outside the container."
fi
if [[ "$ios17plus" -eq 1 ]] && [[ "$usbOnLinux" -eq 1 || "$userspaceTunnel" -eq 1 ]]; then
  tunnelLogFile="/tmp/log/tunnel.log"
  touch "$tunnelLogFile"

  tunnelArgs=(--pair-record-path=/var/lib/lockdown --udid="$DEVICE_UDID")
  if [[ "$userspaceTunnel" -eq 1 ]]; then
    # The tunnel runs in user space and is shared with the other containers of the device (the STF provider reaches
    # it with GO_IOS_AGENT_HOST=connector): its API listens on all the interfaces, the go-ios commands below find it
    # there too, and its port is forwarded from the address of the container (go-ios listens on localhost only)
    export GO_IOS_AGENT_HOST=0.0.0.0
    tunnelArgs+=(--userspace)
  fi
  logger "Starting tunnel for --udid=$DEVICE_UDID"
  # the identity of the tunnel is written there, without the usbmuxd of the container the folder may be missing
  mkdir -p /var/lib/lockdown 2> /dev/null
  ios tunnel start "${tunnelArgs[@]}" > "$tunnelLogFile" 2>&1 &

  tail -f "$tunnelLogFile" &

  declare -i index=0
  isTunnelStarted=0
  # TODO: adjust timeout based on real usage
  while [[ $index -lt 10 ]]; do
    if ! curl -o /dev/null -s -w "%{http_code}\n" 127.0.0.1:60105/tunnels | grep -q '200'; then
      logger "Go-ios '/tunnels' endpoint is not available."
    else
      logger "Go-ios '/tunnels' endpoint is available:"
      tunnels=$(curl -s 127.0.0.1:60105/tunnels)
      echo "$tunnels"
      echo "$tunnels" | grep -q "$DEVICE_UDID" && isTunnelStarted=1 && break
    fi
    logger "WARN" "Waiting for ${POLLING_SEC} seconds."
    pause "${POLLING_SEC}"
    index+=1
  done
  index=0

  # TODO: add reasons processing and possibly exit
  if [[ $isTunnelStarted -eq 0 ]]; then
    logger "ERROR" "Can't start tunnel to device. Restarting!"
    exit 1
  fi

  if [[ "$userspaceTunnel" -eq 1 ]]; then
    tunnelPort=$(echo "$tunnels" | sed -n 's/.*"userspaceTunPort":\([0-9]*\).*/\1/p')
    containerIp=$(hostname -i 2> /dev/null | tr ' ' '\n' | grep -m1 -E '^[0-9]+(\.[0-9]+){3}$')
    if [[ ! "$tunnelPort" -gt 0 ]] 2> /dev/null || [[ -z "$containerIp" ]]; then
      logger "ERROR" "Can't share the tunnel (port '${tunnelPort}', address '${containerIp}'). Restarting!"
      exit 1
    fi
    socat TCP-LISTEN:"$tunnelPort",bind="$containerIp",reuseaddr,fork TCP:127.0.0.1:"$tunnelPort" &
    logger "The tunnel is shared on ${containerIp}:${tunnelPort}, its API on port 60105."
  fi
fi

#### Mount DeveloperDiskImage
# ddiImage: the Developer Disk Image of DDI_DIR (a checkout of https://github.com/zebrunner/DeveloperDiskImage) for the
# device, the path 'ios image mount' takes; nothing when DDI_DIR has none for it
ddiImage() {
  local dir
  if [[ "$majorOsVersion" -ge 17 ]] 2> /dev/null; then
    # the folder of BuildManifest.plist, personalized by go-ios; the iOS image has no identity of an Apple TV
    dir="${DDI_DIR}/PersonalizedImages/Xcode_iOS_DDI_Personalized"
    if [[ "$deviceType" == "tvOS" ]]; then
      dir="${DDI_DIR}/PersonalizedImages/Xcode_tvOS_DDI_Personalized"
    fi
    if [[ -f "${dir}/BuildManifest.plist" ]]; then
      echo "$dir"
    fi
    return
  fi
  # the images before 17 are of iOS only
  if [[ ! "$majorOsVersion" -gt 0 ]] 2> /dev/null || [[ "$deviceType" == "tvOS" ]]; then
    return
  fi
  local minor patch image name m p key
  IFS=. read -r _ minor patch <<< "$deviceOsVersion"
  [[ "$minor" =~ ^[0-9]+$ ]] || minor=0
  [[ "$patch" =~ ^[0-9]+$ ]] || patch=0
  # the exact version, then major.minor, then the newest lower one of the same major, as go-ios matches its images
  for name in "$deviceOsVersion" "${majorOsVersion}.${minor}"; do
    image="${DDI_DIR}/DeveloperDiskImages/${name}/DeveloperDiskImage.dmg"
    if [[ -f "$image" && -f "${image}.signature" ]]; then
      echo "$image"
      return
    fi
  done
  local deviceKey=$((10#$minor * 1000 + 10#$patch))
  local best=""
  local bestKey=-1
  for image in "${DDI_DIR}/DeveloperDiskImages/${majorOsVersion}".*/DeveloperDiskImage.dmg; do
    [[ -f "$image" && -f "${image}.signature" ]] || continue
    name="$(basename "$(dirname "$image")")"
    IFS=. read -r _ m p <<< "$name"
    [[ "$m" =~ ^[0-9]+$ && "${p:-0}" =~ ^[0-9]+$ ]] || continue
    key=$((10#$m * 1000 + 10#${p:-0}))
    if [[ $key -lt $deviceKey && $key -gt $bestKey ]]; then
      best="$image"
      bestKey=$key
    fi
  done
  if [[ -n "$best" ]]; then
    echo "$best"
  fi
}

# Parse error to detect anomaly with mounting and/or pairing. It might be use case when user cleared already trusted computer
# {"err":"failed connecting to image mounter: Could not start service:com.apple.mobile.mobile_image_mounter with reason:'SessionInactive'. Have you mounted the Developer Image?","image":"/tmp/DeveloperDiskImages/16.4.1/DeveloperDiskImage.dmg","level":"error","msg":"error mounting image","time":"2023-08-04T11:25:53Z","udid":"d6afc6b3a65584ca0813eb8957c6479b9b6ebb11"}
imageMountFailingFile="/tmp/zebrunner/image-mount-failing-since"
res=""
ddiNext=" trying the one of go-ios."
[[ "$DDI_DOWNLOAD" == "true" ]] || ddiNext=" DDI_DOWNLOAD=false: go-ios does not download one."
image=$(ddiImage)
if [[ -n "$image" ]]; then
  logger "Mounting the Developer Image of DDI_DIR: '$image'."
  res=$(ios image mount --path="$image" --udid="$DEVICE_UDID" 2>&1)
  echo "$res" | jq --raw-input '. as $line | try (fromjson) catch $line'
  imageSource="DDI_DIR '$image'"
  if [[ "${res}" != *"success mounting image"* ]]; then
    logger "WARN" "The Developer Image of DDI_DIR is not mounted,${ddiNext}"
  fi
elif [[ -d "$DDI_DIR" ]]; then
  logger "WARN" "DDI_DIR '$DDI_DIR' has no Developer Image of ${deviceType} ${deviceOsVersion},${ddiNext}"
elif [[ "$DDI_DOWNLOAD" != "true" ]]; then
  logger "WARN" "There is no DDI_DIR '$DDI_DIR',${ddiNext}"
fi
if [[ "${res}" != *"success mounting image"* && "$DDI_DOWNLOAD" == "true" ]]; then
  logger "Allow to download and mount DeveloperDiskImages automatically."
  res=$(ios image auto --basedir /opt/zebrunner/devimages/ --udid="$DEVICE_UDID" 2>&1)
  echo "$res" | jq --raw-input '. as $line | try (fromjson) catch $line'
  imageSource="go-ios: downloaded or cached in /opt/zebrunner/devimages/"
fi

if [[ "${res}" == *"success mounting image"* ]]; then
  logger "Developer Image mounted successfully."
  logger "Developer Image source: ${imageSource}."
  sleep 3
#elif [[ "${res}" == *"error mounting image"* ]]; then
#  logger "ERROR" "Developer Image mounting with go-ios is broken."
#  logger "Trying to use pymobiledevice3:"
#  source /opt/zebrunner/venv/bin/activate
#  pyres=$(pymobiledevice3 mounter auto-mount 2>&1)
#  deactivate
#  echo "$pyres"
#  if [[ "${pyres}" == *"mounted successfully"* ]]; then
#    logger "Developer Image mounted successfully with pymobiledevice3."
#    sleep 3
#  else
#    logger "ERROR" "Developer Image mounting is broken with pymobiledevice3:"
#    logger "ERROR" "Exiting!"
#    exit 0
#  fi
else
  # e.g. a failed download of the image or a busy device: a restart mounts it, a lasting failure needs a person
  logger "ERROR" "Developer Image is not mounted."
  exitWithinBudget "$imageMountFailingFile" "Developer Image is not mounted" ""
fi
rm -f "$imageMountFailingFile"

#### Check if WDA is already installed
# the SHA-256 of the WDA_FILE installed by the connector: another WDA_FILE (a new wda_file of mcloud-agent) replaces the
# installed WDA, the lockdown volume survives a new container
wdaHashFile="${lockdownDir}/wda/${DEVICE_UDID}.sha256"
wdaFileHash=""
[[ -f "$WDA_FILE" ]] && wdaFileHash=$(sha256sum < "$WDA_FILE" | cut -d ' ' -f 1)
wdaInstalled=0
ios apps --udid="$DEVICE_UDID" | grep -v grep | grep "$WDA_BUNDLEID" > /dev/null 2>&1 && wdaInstalled=1
if [[ "$wdaInstalled" == 1 && (-z "$wdaFileHash" || "$(cat "$wdaHashFile" 2> /dev/null)" == "$wdaFileHash") ]]; then
  logger "'$WDA_BUNDLEID' app is already installed"
else
  if [[ "$wdaInstalled" == 1 ]]; then
    logger "'$WDA_BUNDLEID' app is installed, but not from this '$WDA_FILE': installing it again"
  else
    logger "'$WDA_BUNDLEID' app is not installed"
  fi
  rm -f "$wdaHashFile"

  # the container installs WDA on every host: on macOS over the usbmuxd of the host
  if [[ ! -f "$WDA_FILE" ]]; then
    logger "ERROR" "'$WDA_FILE' file is not exist or not a regular file. Exiting!"
    exit 0
  fi

  logger "Installing WDA application on device:"
  wdaInstall=$(ios install --path="$WDA_FILE" --udid="$DEVICE_UDID" 2>&1)
  if [[ $wdaInstall == *'"err":'* ]]; then
    logger "ERROR" "Error while installing WDA_FILE: '$WDA_FILE'."
    echo "$wdaInstall" | jq --raw-input '. as $line | try (fromjson) catch $line'
    logger "ERROR" "Trying to uninstall WDA:"
    wdaUninstall=$(ios uninstall "$WDA_BUNDLEID" --udid="$DEVICE_UDID" 2>&1)
    echo "$wdaUninstall" | jq --raw-input '. as $line | try (fromjson) catch $line'
    logger "ERROR" "Exiting!"
    exit 0
  fi
  mkdir -p "$(dirname "$wdaHashFile")"
  echo "$wdaFileHash" > "$wdaHashFile"
fi

#### Start WDA

# runWda: runs WDA with go-ios in the background and again when it ends; 10 failed starts in a row stop the container
runWda() {
  # without --log-output go-ios discards the XCTest log of WDA: it grows by GBs a day and only appium shares it
  local logArgs=()
  if [[ "$SHARE_WDA_LOG" == "true" ]]; then
    logArgs=(--log-output="${WDA_LOG_FILE}")
    touch "${WDA_LOG_FILE}"
    tail -f "${WDA_LOG_FILE}" &
  else
    logger "INFO" "The WDA log is off, SHARE_WDA_LOG=true writes it to '${WDA_LOG_FILE}' and shares it with the sessions."
  fi
  # This is temporary solution for modal dialogs which prevent WDA startup.
  logger "Resetting springboard process and waiting for 5 seconds."
  ios kill com.apple.springboard --udid="$DEVICE_UDID"
  sleep 5

  declare -i index=0
  isWdaStarted=0
  # a run of WDA longer than that was a start: only the failed starts in a row count
  local wdaStableSec=60
  local runStart
  local reason
  local bindArgs=()
  [[ -n "$wdaBindIp" ]] && bindArgs=(--env USE_IP="$wdaBindIp")
  while [[ $index -lt 10 ]]; do
    if isLockdownRefused; then
      # WDA can't start while lockdown refuses the pair record: it starts again when the device accepts the record
      pause 5
      continue
    fi
    if ! (pgrep -f "ios runwda" > /dev/null 2>&1); then
      runStart=$SECONDS
      # The output is also kept to detect the failures that a retry can't fix
      ios runwda \
        --bundleid="${WDA_BUNDLEID:="com.facebook.WebDriverAgentRunner.xctrunner"}" \
        --testrunnerbundleid="${TEST_RUNNER_BUNDLE_ID:=$WDA_BUNDLEID}" \
        --xctestconfig="${XCTEST_CONFIG:="WebDriverAgentRunner.xctest"}" \
        --env USE_PORT="$WDA_PORT" \
        --env MJPEG_SERVER_PORT="$MJPEG_PORT" \
        "${bindArgs[@]}" \
        --env UITEST_DISABLE_ANIMATIONS=YES \
        "${logArgs[@]}" \
        --udid="$DEVICE_UDID" 2>&1 | tee "$wdaRunOutputFile"
      if grep -qi "invalid code signature" "$wdaRunOutputFile"; then
        logger "ERROR" "WDA can't be launched: invalid code signature, inadequate entitlements or its profile is not trusted by the user."
        logger "ERROR" "Re-sign WDA with a valid profile and trust it on the device. Exiting!"
        exitInBackground 0
      fi
      reason=$(lockdownRefusal "$(cat "$wdaRunOutputFile" 2> /dev/null)")
      if [[ $lockdownChecks -eq 1 && -n "$reason" ]]; then
        lockdownRefused "$reason" "$(grep -m1 -E "$reason" "$wdaRunOutputFile")"
        logger "WARN" "'ios runwda' process broke: lockdown refuses the pair record."
        continue
      fi
      if grep -qE "$wdaHangPattern" "$wdaRunOutputFile"; then
        logger "WARN" "WDA can't start: testmanagerd of the device does not answer (e.g. 'loading Accessibility' in the WDA log)."
        mkdir -p "$(dirname "$wdaHangSeenFile")"
        touch "$wdaHangSeenFile"
      fi
      logger "WARN" "'ios runwda' process broke. Attempt to recover."
      isWdaStarted=0
      # SECONDS counts whole seconds: a run that crosses one boundary only is not a start
      if [[ $((SECONDS - runStart)) -gt $wdaStableSec ]]; then
        index=0
      fi
    else
      logger "WARN" "WDA already started"
      isWdaStarted=1
      break
    fi
    sleep 1
    index+=1
  done
  index=0

  if [[ $isWdaStarted -eq 0 ]]; then
    # WDA of a network device that is gone can't run: the next start awaits the device
    if networkDeviceLost; then
      logger "ERROR" "Can't run WDA: the network device '$DEVICE_UDID' left netmuxd or does not answer. Restarting!"
      exitInBackground 1
    fi
    handleWdaHang
    if [[ -n "$wdaHangExit" ]]; then
      [[ "$wdaHangExit" == 0 ]] || logger "ERROR" "Can't run WDA. Restarting!"
      exitInBackground "$wdaHangExit"
    fi
    logger "ERROR" "Can't run WDA. Exiting!"
    exitInBackground 0
  fi
}

# forwardPort <port>: forwards the port of the container to the same port of the device with go-ios, in the background;
# the forwarding is started again when it ends, a restart is asked when it can't be started
forwardPort() {
  local port="$1"
  logger "Forwarding port: $port"

  declare -i index=0
  local isPortForwarded=0
  # TODO: adjust timeout based on real usage
  while [[ $index -lt 30 ]]; do
    if isLockdownRefused; then
      # the port is not forwarded while lockdown refuses the pair record (lockdownRefused)
      pause 5
      continue
    fi
    if ! (pgrep -f "ios forward $port" > /dev/null 2>&1); then
      ios forward "$port" "$port" --udid="$DEVICE_UDID" > /dev/null 2>&1
      if isLockdownRefused; then
        logger "WARN" "Port '$port' is not forwarded while lockdown refuses the pair record."
        continue
      fi
      logger "WARN" "Port '$port' forwarding broke. Attempt to recover."
      isPortForwarded=0
    else
      logger "WARN" "Port '$port' already forwarded"
      isPortForwarded=1
      break
    fi
    sleep 1
    index+=1
  done
  index=0

  if [[ $isPortForwarded -eq 0 ]]; then
    logger "ERROR" "Can't forward port '$port'. Restarting!"
    exitInBackground 1
  fi
}

if [[ ${HOST_OS^^} = "LINUX" ]]; then
  if ! isWdaUp; then
    logger "WARN" "Running WDA not detected."

    logger "Starting WebDriverAgent application on port '$WDA_PORT'."
    logWdaAddress
    runWda &
    sleep 3

    # #148: ios: reuse proxy for redirecting wda requests through appium container
    forwardPort "$WDA_PORT" &
    sleep 1
    forwardPort "$MJPEG_PORT" &
  fi
else
  # On macOS platform reset springboard only for ios version lower than 17
  if [[ "$ios17plus" -eq 0 ]]; then
    logger "Resetting springboard process and waiting for 5 seconds."
    ios kill com.apple.springboard --udid="$DEVICE_UDID"
    sleep 5
  fi
  forwardPort "$WDA_PORT" &
  sleep 1
  forwardPort "$MJPEG_PORT" &
  # WDA started on macOS by the host (Xcode, a script of the host) is used as is, otherwise the container starts it
  declare -i index=0
  while [[ $index -lt 5 ]] && ! isWdaUp; do
    sleep 1
    index+=1
  done
  index=0
  if isWdaUp; then
    logger "WDA started outside the container is used (WDA_BIND_ADDRESS does not apply to it)."
  else
    logger "WARN" "Running WDA not detected."
    logger "Starting WebDriverAgent application on port '$WDA_PORT'."
    logWdaAddress
    runWda &
  fi
fi

#### Wait for WDA start
waitForWda

# TODO: to  improve better 1st super slow session startup we have to investigate extra xcuitest caps: https://github.com/appium/appium-xcuitest-driver
# customSnapshotTimeout, waitForIdleTimeout, animationCoolOffTimeout etc

# TODO: also find a way to override default snapshot generation 60 sec timeout building WebDriverAgent.ipa

#### Entrypoint holder
holdWda
