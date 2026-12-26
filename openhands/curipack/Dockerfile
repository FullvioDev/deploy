# ============================================================================
# OpenHands + the full Curipet toolchain, in ONE container.
#
# WHY THIS EXISTS
# ---------------
# OpenHands on this box has no Docker socket, and that is deliberate: a socket
# is root on the host, which would undo every guardrail here. But it also meant
# the agent could not start a database, run the Java API, or launch the app --
# so it could edit code and never once verify it. That is not a useful agent.
#
# The fix is to move the whole test instance INSIDE the agent's own container:
# postgres, the Java API, the Node app and a mail sink all run as unprivileged
# processes the agent starts and stops itself. It needs no socket and no sudo
# to drive them, and nothing it does can reach the host.
#
# Built FROM the exact image already in use, so the OpenHands app, its version
# and its settings volume are untouched.
# ============================================================================
ARG BASE_TAG=1.57.0
FROM ghcr.io/openhands/agent-canvas:${BASE_TAG}

USER root
ENV DEBIAN_FRONTEND=noninteractive

# Debian's postgres packaging creates and starts a cluster of its own on
# install, under an init system this container does not run. We run postgres
# as the unprivileged agent user out of a volume instead, so suppress it.
RUN install -d /etc/postgresql-common \
 && echo "create_main_cluster = false" > /etc/postgresql-common/createcluster.conf

# Trixie ships postgres 17; production runs 16. A test instance whose job is to
# catch problems before production should not differ from it, so 16 comes from
# PGDG rather than taking whatever the distro happens to carry.
RUN set -eux; \
    install -d /usr/share/postgresql-common/pgdg; \
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
      -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc; \
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main" \
      > /etc/apt/sources.list.d/pgdg.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        openjdk-21-jdk-headless \
        maven \
        postgresql-16 postgresql-client-16; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*

# Mail sink. Without one, every notification path throws on connect and the
# agent cannot tell a real bug from a missing SMTP server.
RUN set -eux; \
    curl -fsSL https://github.com/axllent/mailpit/releases/latest/download/mailpit-linux-amd64.tar.gz \
      | tar -xz -C /usr/local/bin mailpit; \
    chmod 0755 /usr/local/bin/mailpit; \
    mailpit version

ENV JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 \
    PATH=/usr/lib/postgresql/16/bin:/usr/lib/jvm/java-21-openjdk-amd64/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin \
    PGDATA=/var/lib/curipet-pg \
    CURIPET_SHARED_APP=/projects/Curipet-1 \
    CURIPET_SHARED_API=/projects/CuripetAPI

# These paths become named volumes. Docker seeds a fresh named volume from the
# image's directory *including ownership*, so creating them 10001:10001 here is
# what makes them writable by the agent user at runtime -- otherwise Docker
# creates them root-owned and postgres refuses to start.
RUN install -d -o 10001 -g 10001 -m 0700 /var/lib/curipet-pg \
 && install -d -o 10001 -g 10001 /home/openhands/.m2 /data/uploads \
                                 /var/log/curipet /var/run/curipet

COPY --chmod=0755 openhands/curipet-init.sh /usr/local/bin/curipet-init
COPY --chmod=0755 openhands/curipet.sh      /usr/local/bin/curipet

USER openhands
WORKDIR /
ENTRYPOINT ["tini","--","/usr/local/bin/curipet-init"]
