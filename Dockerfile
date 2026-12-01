FROM ghcr.io/actions/actions-runner:2.338.2@sha256:6d0b2d80d80f143f77dcb676e50920100bbb547e39e883454d57f45ab8c31300

USER root

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        cloud-image-utils \
        curl \
        genisoimage \
        qemu-system-x86 \
        qemu-utils \
    && rm -rf /var/lib/apt/lists/*

# Ubuntu 24.04 cloud image, pinned by URL and checksum. The build fails if the
# downloaded image does not match.
RUN mkdir -p /opt/vm \
    && curl -fsSL --retry 3 --retry-delay 2 \
        -o /tmp/base.img \
        https://cloud-images.ubuntu.com/releases/noble/release-20261017/ubuntu-24.04-server-cloudimg-amd64.img \
    && printf '%s  %s\n' \
        04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94 \
        /tmp/base.img \
        | sha256sum -c - \
    && install -m 0444 /tmp/base.img /opt/vm/base.img \
    && rm -f /tmp/base.img

COPY vm-run /usr/local/bin/vm-run
RUN chmod 0755 /usr/local/bin/vm-run

USER runner
