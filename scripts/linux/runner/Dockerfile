FROM ubuntu:24.04 AS bundle
# The build context contains only this recipe, its supervisor and a trusted Linux archive.
ADD graftty-linux.tar.gz /bundle/
# The libraries rarely change between releases. Their own layer lets an
# upgrade download only the executables.
RUN mv /bundle/lib /bundle-lib

FROM ubuntu:24.04

LABEL org.opencontainers.image.title="graftty-runner" \
      org.opencontainers.image.description="Graftty remote runner and persistent terminal runtime" \
      org.opencontainers.image.source="https://github.com/btucker/graftty" \
      org.opencontainers.image.licenses="MIT"

# Release builds reuse this layer from the previous image. The year and week
# expire it so Ubuntu's security updates still reach new releases.
ARG PACKAGES_WEEK=
# Use CI's reachable x86 mirror; ARM's ports URI and signing keys stay intact.
RUN : "packages from ${PACKAGES_WEEK:-now}" \
    && sed -E -i.bak 's#http://(archive|security)\.ubuntu\.com/ubuntu/#http://azure.archive.ubuntu.com/ubuntu/#g' /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=20 update \
    && apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=20 install -y --no-install-recommends \
        bash ca-certificates curl gh git glab librsvg2-bin openssh-client tini python3 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 10001 --create-home --shell /bin/bash runner \
    && install -d -o runner -g runner /home/runner/projects

# Reuse the archive's launchers, Swift libraries, resources, and Graftty-patched zmx.
COPY --from=bundle /bundle-lib /opt/graftty-base/lib
COPY --from=bundle /bundle /opt/graftty-base
COPY supervisor.py /opt/supervisor.py
RUN install -d -o runner -g runner /opt/graftty-runtime \
    && ln -s /opt/graftty-base /opt/graftty-runtime/current \
    && ln -s /opt/graftty-runtime/current /opt/graftty

ENV HOME=/home/runner \
    SHELL=/bin/bash \
    PATH=/opt/graftty/bin:/home/runner/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    TERMINFO_DIRS=/opt/graftty/share/terminfo \
    GHOSTTY_RESOURCES_DIR=/opt/graftty/share/ghostty \
    GRAFTTY_STATE_DIR=/home/runner/.local/share/graftty \
    XDG_RUNTIME_DIR=/tmp/graftty-runtime \
    GRAFTTY_SOCK=/tmp/graftty-runtime/graftty/graftty.sock \
    GOGC=50

USER runner
WORKDIR /home/runner/projects
# Probe the Unix admin socket directly with curl instead of booting bash +
# Swift + Tailcat's Go runtime every healthcheck interval.
HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=3 \
    CMD ["sh", "-c", "exec curl -fsS --max-time 3 --noproxy '*' --unix-socket \"${XDG_RUNTIME_DIR:-/tmp/graftty-runtime}/graftty/host-admin.sock\" http://localhost/health"]

# zmx daemons fork; tini reaps them and forwards termination to the runner.
# Keep the non-root supervisor alive when swapping the Graftty bundle.
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/bin/python3", "-I", "/opt/supervisor.py"]
# Macs reach the runner over Tailcat. The direct listener stays on all
# interfaces inside the container's own namespace, so a container paired
# earlier through a published port keeps working; nothing is reachable unless
# the operator publishes it.
CMD ["serve", "--bind-address", "0.0.0.0"]
