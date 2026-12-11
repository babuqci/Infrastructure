# Asterisk 20 LTS from Ubuntu 24.04's own packages.
FROM ubuntu:24.04
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      asterisk asterisk-core-sounds-en ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /var/run/asterisk \
 && chown asterisk:asterisk /var/run/asterisk
# Starts as root to bind, then drops to the asterisk user.
CMD ["asterisk", "-f", "-U", "asterisk", "-G", "asterisk", "-vvv"]
