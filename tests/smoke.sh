#!/bin/sh
# Smoke test for the tor-rotating-proxy image: starts it hardened, the way the
# README runs it, on a private Docker network and probes it from a client
# container there.
#
#   tests/smoke.sh [IMAGE]        default IMAGE: tor-rotating-proxy:test
#
# Needs a working docker CLI. The checks need no Tor network. With
# TOR_NETWORK_CHECK=1 the script also waits up to three minutes for a working
# circuit and resolves a name through the pool; that part only warns, because
# whether Tor is reachable depends on where the test runs. The script cleans
# up after itself.
set -eu

IMAGE=${1:-tor-rotating-proxy:test}
# The client container uses the digest-pinned base image named in the
# Dockerfile, so the test pulls nothing the build does not already trust.
ALPINE=${ALPINE_IMAGE:-$(awk 'toupper($1) == "FROM" { print $2; exit }' "$(dirname "$0")/../Dockerfile")}
if [ -z "$ALPINE" ]; then
    echo "smoke.sh: no FROM line found in the Dockerfile; set ALPINE_IMAGE" >&2
    exit 1
fi
NET="tor-smoke-$$"
PROXY="tor-proxy-$$"
failures=0

cleanup() {
    if [ "$failures" -gt 0 ]; then
        echo "proxy logs:"
        docker logs "$PROXY" 2>&1 | sed 's/^/    /' || true
    fi
    docker rm -f "$PROXY" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

check() { # check DESCRIPTION COMMAND...
    desc=$1; shift
    if "$@" >/dev/null 2>&1; then
        echo "  PASS  $desc"
    else
        echo "  FAIL  $desc"
        failures=$((failures + 1))
    fi
}
fails() { ! "$@"; }

# Sends what a shell snippet prints to the SOCKS port from a client container
# and prints the reply as hex, e.g. "0500". Prints nothing if there is none.
socks_reply() { # socks_reply SNIPPET
    docker run --rm --network "$NET" "$ALPINE" sh -c \
        "($1; sleep 2) | nc -w 3 $PROXY 9050 | od -An -tx1 | tr -d ' \n'"
}
in_proxy() { docker exec "$PROXY" sh -c "$1"; }
# Is anything listening on this port (four hex digits, as in /proc/net/tcp)?
listening() { in_proxy "cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | grep -q ':$1 [0-9A-F:]* 0A'"; }

echo "# image"
# Each file separately: "ruby -c a.rb b.rb" checks only a.rb.
# shellcheck disable=SC2016  # $f is for the shell inside the image
check "Ruby sources parse with the image's own Ruby" \
    docker run --rm --entrypoint sh "$IMAGE" -c \
    'for f in /opt/tor-proxy/*.rb; do ruby -wc "$f" || exit 1; done'

echo "# hardened start: read-only, no capabilities, no-new-privileges"
set -- -e TORS=2
if [ "${TOR_NETWORK_CHECK:-0}" = 1 ]; then
    set -- "$@" -e TEST_HOST=check.torproject.org
fi
docker network create "$NET" >/dev/null
docker run -d --name "$PROXY" --network "$NET" \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /var/lib/tor:mode=0700,uid=10001,gid=10001 \
    --tmpfs /run/tor-proxy:mode=0700,uid=10001,gid=10001 \
    "$@" "$IMAGE" >/dev/null
# Wait for HAProxy to listen on 9050 (0x235A) without connecting to it.
i=0
until listening 235A; do
    i=$((i + 1))
    if [ "$i" -ge 40 ]; then
        echo "  FAIL  the proxy did not start listening on 9050"
        failures=$((failures + 1))
        exit 1
    fi
    sleep 0.5
done

# Tor's SOCKS ports open a moment after HAProxy's, so give the greeting a few tries.
reply=
i=0
while [ "$i" -lt 15 ]; do
    reply=$(socks_reply 'printf "\005\001\000"') || true
    [ "$reply" = 0500 ] && break
    i=$((i + 1))
    sleep 1
done
check "answers a SOCKS5 greeting with 'no auth' (${reply:-no reply})" test "$reply" = 0500
probe=$(socks_reply 'printf "GET / HTTP/1.0\r\n\r\n"') || true
check "says nothing to an HTTP request${probe:+ (got $probe)}" test -z "$probe"
check "PID 1 runs as uid 10001"              test "$(in_proxy "awk '/^Uid/ { print \$2 }' /proc/1/status")" = 10001
check "every process runs as user proxy"     test "$(in_proxy 'ps -o user | tail -n +2 | sort -u')" = proxy
check "no effective capabilities"            test "$(in_proxy "awk '/^CapEff/ { print \$2 }' /proc/1/status")" = 0000000000000000
# /tmp is world-writable in the image, so only a read-only root stops this.
check "root filesystem is read-only"         fails docker exec "$PROXY" touch /tmp/probe
check "stats page is off without credentials" fails listening 115C

if [ "${TOR_NETWORK_CHECK:-0}" = 1 ]; then
    echo "# through the Tor network (warns only)"
    i=0
    until out=$(docker exec "$PROXY" ruby /opt/tor-proxy/healthcheck.rb 2>&1); do
        i=$((i + 1))
        [ "$i" -lt 36 ] || break
        sleep 5
    done
    case $out in
        healthy:*) echo "  PASS  $out" ;;
        *)         echo "  WARN  no working circuit within three minutes: $out" ;;
    esac
fi

echo "# shutdown"
start=$(date +%s); docker stop -t 10 "$PROXY" >/dev/null; elapsed=$(( $(date +%s) - start ))
check "stops promptly on SIGTERM (${elapsed}s)" test "$elapsed" -lt 10

echo
if [ "$failures" -eq 0 ]; then
    echo "All checks passed."
else
    echo "$failures check(s) failed."
    exit 1
fi
