FROM alpine:3.20
RUN apk add --no-cache iw networkmanager-cli tzdata
COPY watchdog.sh /usr/local/bin/watchdog.sh
RUN chmod 755 /usr/local/bin/watchdog.sh
LABEL org.opencontainers.image.source="https://github.com/bidabrain/beelinkOS-wifi-fix" \
      org.opencontainers.image.description="WiFi watchdog for NAS: disables WiFi power saving and reconnects when the link gets stuck"
ENTRYPOINT ["/bin/sh", "/usr/local/bin/watchdog.sh"]
