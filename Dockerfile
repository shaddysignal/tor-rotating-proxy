# tor-rotating-proxy: a load-balanced pool of Tor SOCKS5 clients.
#
# Single stage on purpose: there is nothing to compile. Everything (Ruby, Tor,
# HAProxy) comes from the Alpine 3.24 repositories, so one `docker build`
# picks up all of Alpine's security updates, and the image stays ~50 MB.
# The base is pinned by digest; Dependabot keeps the pin current. There is no
# syntax directive on purpose: one would make every build download and run a
# Dockerfile frontend image from a tag that can move. Without it the frontend
# built into BuildKit is used, and CI pins BuildKit itself by digest.
FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

LABEL org.opencontainers.image.title="tor-rotating-proxy" \
      org.opencontainers.image.description="Load-balanced pool of Tor SOCKS5 proxies with automatic circuit rotation" \
      org.opencontainers.image.source="https://github.com/shaddysignal/tor-rotating-proxy" \
      org.opencontainers.image.licenses="Unlicense"

# Package versions follow the Alpine 3.24 branch rather than being pinned
# exactly: Alpine removes superseded packages from its index, so exact pins
# break the build at the very moment a security update lands. apk verifies
# everything it installs against the signing keys inside the pinned base.
# "apk upgrade" keeps the weekly rebuild delivering Alpine's security fixes for
# the packages already in the base image, even while the base digest stays.
# hadolint ignore=DL3017,DL3018
RUN apk upgrade --no-cache \
 && apk add --no-cache ruby tor haproxy \
 && addgroup -S -g 10001 proxy \
 && adduser -S -D -H -u 10001 -G proxy -s /sbin/nologin -g 'tor-rotating-proxy' proxy \
 && install -d -o proxy -g proxy -m 0700 /var/lib/tor /run/tor-proxy

WORKDIR /opt/tor-proxy
COPY --chown=root:root --chmod=0644 tor_proxy.rb haproxy.cfg.erb ./
COPY --chown=root:root --chmod=0755 start.rb healthcheck.rb ./

USER 10001:10001

# 9050: SOCKS5 front end. 4444: HAProxy stats page (publish only where trusted).
EXPOSE 9050/tcp 4444/tcp

# Resolves TEST_HOST through the pool; start-period covers Tor bootstrapping.
HEALTHCHECK --interval=60s --timeout=30s --start-period=120s --retries=3 \
  CMD ["ruby", "/opt/tor-proxy/healthcheck.rb"]

ENTRYPOINT ["ruby", "/opt/tor-proxy/start.rb"]
