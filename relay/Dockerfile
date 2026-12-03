FROM alpine:3.20
RUN apk add --no-cache socat \
 && mkdir /sock && chown nobody:nobody /sock
COPY relay.sh /usr/local/bin/relay.sh
USER nobody
# The role comes from the generated compose command: "relay.sh in ..." or "relay.sh out ...".
