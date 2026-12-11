FROM alpine:3.20
RUN apk add --no-cache iw networkmanager-cli dbus iputils-arping tzdata
COPY watchdog.sh /usr/local/bin/watchdog.sh
RUN chmod 755 /usr/local/bin/watchdog.sh
LABEL org.opencontainers.image.source="https://github.com/bidabrain/beelinkOS-wifi-fix" \
      org.opencontainers.image.description="WiFi watchdog for NAS: disables WiFi power saving, reconnects when the link gets stuck, reboots as last resort"
ENTRYPOINT ["/bin/sh", "/usr/local/bin/watchdog.sh"]
