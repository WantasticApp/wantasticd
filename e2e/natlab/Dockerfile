# natlab: privileged Linux container that builds network namespaces with
# nftables NATs. No Go toolchain inside: the tool is cross-compiled on the
# host (natlab.sh build) and bind-mounted with the scripts at /natlab.
FROM alpine:3.20
RUN apk add --no-cache bash coreutils iproute2 nftables conntrack-tools jq procps findutils \
 && apk add --no-cache -X https://dl-cdn.alpinelinux.org/alpine/edge/testing tayga
WORKDIR /natlab
