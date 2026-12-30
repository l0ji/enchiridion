# Enchiridion image for amd64 and arm64.

FROM clfoundation/sbcl:2.6.9-bookworm-slim@sha256:67d9dc30fc2f8e208872cfb8c5594368705fc428581e3e75728b428b3436fe24 AS base

# dist-lock.txt records the base, Debian and Quicklisp pins.
ARG DEBIAN_SNAPSHOT=20261027T000000Z

RUN set -eux; \
    printf '%s\n' \
      'Types: deb' \
      "URIs: http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT}" \
      'Suites: bookworm bookworm-updates' \
      'Components: main' \
      'Check-Valid-Until: no' \
      '' \
      'Types: deb' \
      "URIs: http://snapshot.debian.org/archive/debian-security/${DEBIAN_SNAPSHOT}" \
      'Suites: bookworm-security' \
      'Components: main' \
      'Check-Valid-Until: no' \
      > /etc/apt/sources.list.d/debian.sources; \
    rm -f /etc/apt/sources.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      git \
      libssl3 \
      libsqlite3-0 \
      sqlite3 \
      zlib1g \
      libffi8 \
      coreutils \
      grep \
      findutils \
      util-linux; \
    rm -rf /var/lib/apt/lists/*

# The uid-1000 broker reads the compiled cache under /opt.
ENV XDG_CACHE_HOME=/opt/enchiridion-cache \
    XDG_CONFIG_HOME=/opt/enchiridion-config \
    ASDF_OUTPUT_TRANSLATIONS="(:output-translations (t \"/opt/enchiridion-cache/common-lisp/\") :ignore-inherited-configuration)" \
    CL_SOURCE_REGISTRY=/opt/enchiridion//:/opt/quicklisp/dists/quicklisp/software//

WORKDIR /opt/enchiridion

FROM base AS build

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      curl \
      build-essential \
      pkg-config \
      libssl-dev \
      libsqlite3-dev \
      zlib1g-dev \
      libffi-dev \
 && rm -rf /var/lib/apt/lists/*

COPY docker/quicklisp.lsp /tmp/quicklisp.lsp

RUN set -eux; \
    curl -fsSLo /tmp/quicklisp-bootstrap.lisp https://beta.quicklisp.org/quicklisp.lisp; \
    echo "4a7a5c2aebe0716417047854267397e24a44d0cce096127411e9ce9ccfeb2c17  /tmp/quicklisp-bootstrap.lisp" \
      | sha256sum -c -; \
    sbcl --script /tmp/quicklisp.lsp /tmp/quicklisp-bootstrap.lisp /opt/quicklisp 2026-01-01; \
    rm -f /tmp/quicklisp-bootstrap.lisp

# Cache dependencies until enchiridion.asd changes.
COPY enchiridion.asd ./

RUN sbcl --non-interactive --no-userinit --no-sysinit \
      --eval '(load "/opt/quicklisp/setup.lisp")' \
      --eval '(ql:quickload (asdf:system-depends-on (asdf:find-system "enchiridion")))'

COPY src ./src

RUN set -eux; \
    sbcl --non-interactive --no-userinit --no-sysinit \
      --eval '(load "/opt/quicklisp/setup.lisp")' \
      --eval '(asdf:load-system "enchiridion")'; \
    { \
      echo "base-image clfoundation/sbcl:2.6.9-bookworm-slim@sha256:67d9dc30fc2f8e208872cfb8c5594368705fc428581e3e75728b428b3436fe24"; \
      echo "debian-snapshot ${DEBIAN_SNAPSHOT}"; \
      echo "quicklisp-bootstrap sha256:4a7a5c2aebe0716417047854267397e24a44d0cce096127411e9ce9ccfeb2c17"; \
      echo "quicklisp-dist $(cat /opt/quicklisp/pinned-dist.txt)"; \
      echo; \
      dpkg-query -W | sort; \
    } > /opt/enchiridion/dist-lock.txt

FROM base AS runtime

# Install Google Antigravity CLI (agy) for :antigravity ACP support.
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl bash unzip libstdc++6 \
 && curl -fsSL https://antigravity.google/cli/install.sh -o /tmp/agy-install.sh \
 && bash /tmp/agy-install.sh \
 && rm -f /tmp/agy-install.sh \
 && ln -sf /root/.local/bin/agy /usr/local/bin/agy \
 && rm -rf /var/lib/apt/lists/*

COPY --from=build /opt/quicklisp /opt/quicklisp
COPY --from=build /opt/enchiridion /opt/enchiridion
COPY --from=build /opt/enchiridion-cache /opt/enchiridion-cache
COPY --chmod=755 docker/entrypoint.sh docker/isolation-test.sh /usr/local/bin/
COPY --chmod=755 docker/enchiridion.sh /usr/local/bin/enchiridion

ENV ENCHIRIDION_HOME=/var/lib/enchiridion \
    ENCHIRIDION_CONFIG=/etc/enchiridion/config.lsp \
    ENCHIRIDION_OAUTH_STORE=/var/lib/enchiridion/auth/oauth-tokens.json \
    ENCHIRIDION_SOURCE=/opt/enchiridion \
    ENCHIRIDION_SBCL=/usr/local/bin/sbcl \
    ENCHIRIDION_GIT=/usr/bin/git \
    SBCL_HOME=/usr/local/lib/sbcl \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt

WORKDIR /var/lib/enchiridion
USER 0:0
EXPOSE 8787
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]


# Optional browser client; runtime remains the default target.
FROM runtime AS browser-client
USER 0:0
RUN apt-get update \
 && apt-get install -y --no-install-recommends socat \
 && rm -rf /var/lib/apt/lists/*
COPY --chmod=755 docker/browser-client.sh /usr/local/bin/enchiridion-browser-client
ENV ENCHIRIDION_BROWSER_WORKER=/usr/local/bin/enchiridion-browser-client

# The browser process has no application tree, config, secrets, or host mounts.
FROM node:24-bookworm-slim AS browser-worker
COPY --from=base /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list.d/debian.sources
USER 0:0
RUN rm -f /etc/apt/sources.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends socat \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /run/browser /opt/enchiridion/browser \
 && chown 1001:1001 /run/browser
COPY browser/package.json browser/package-lock.json /opt/enchiridion/browser/
COPY browser/worker.mjs browser/proxy.mjs /opt/enchiridion/browser/
RUN npm ci --prefix /opt/enchiridion/browser \
 && PLAYWRIGHT_BROWSERS_PATH=/opt/enchiridion/browser/browsers \
    /opt/enchiridion/browser/node_modules/.bin/playwright install --with-deps --only-shell chromium
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/enchiridion/browser/browsers
WORKDIR /opt/enchiridion/browser
COPY --chmod=755 docker/browser-start.sh /usr/local/bin/browser-start
USER 1001:1001
CMD ["/usr/local/bin/browser-start"]

# Optional self-contained Nix runtime (uid 1000 single-user store, persisted via /nix volume).
FROM runtime AS nix-runtime
ARG NIX_VERSION=2.28.0
ARG NIX_INSTALL_SHA256=c8a3eba46efa6bbaae55b97cf40ff55edcdb7d1425b4f428c7b02df3ab1bf7af
USER 0:0
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends xz-utils; \
    rm -rf /var/lib/apt/lists/*; \
    if ! id agent >/dev/null 2>&1; then \
      echo 'agent:x:1000:1000:agent:/home/agent:/bin/sh' >> /etc/passwd; \
      echo 'agent:x:1000:' >> /etc/group; \
    fi; \
    mkdir -p /home/agent /nix /etc/nix; \
    chown 1000:1000 /home/agent /nix; \
    printf '%s\n' \
      'experimental-features = nix-command flakes' \
      'sandbox = false' \
      'build-users-group =' \
      'auto-optimise-store = true' \
      > /etc/nix/nix.conf; \
    curl -fsSLo /tmp/nix-install "https://releases.nixos.org/nix/nix-${NIX_VERSION}/install"; \
    echo "${NIX_INSTALL_SHA256}  /tmp/nix-install" | sha256sum -c -; \
    su -s /bin/sh agent -c 'sh /tmp/nix-install --no-daemon --no-modify-profile'; \
    rm -f /tmp/nix-install; \
    cp -a /nix /opt/nix-seed
ENV NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    NIX_PATH=nixpkgs=channel:nixos-unstable

# Optional Nix + browser-client combined stage.
FROM nix-runtime AS nix-browser-client
USER 0:0
RUN apt-get update \
 && apt-get install -y --no-install-recommends socat \
 && rm -rf /var/lib/apt/lists/*
COPY --chmod=755 docker/browser-client.sh /usr/local/bin/enchiridion-browser-client
ENV ENCHIRIDION_BROWSER_WORKER=/usr/local/bin/enchiridion-browser-client

FROM runtime AS default
