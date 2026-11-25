# syntax=docker/dockerfile:1
ARG UBUNTU_VERSION=26.04
ARG PYTHON_VERSION=3.11
ARG PYTHON_VARIANT=slim-trixie
ARG NODE_VERSION=24

# Python from the official image; record the system packages its binaries link against
FROM python:${PYTHON_VERSION}-${PYTHON_VARIANT} AS python
RUN find /usr/local -type f \( -name '*.so*' -o -perm -u+x \) -print0 \
      | xargs -0 ldd 2>/dev/null | awk '$2 == "=>" && $3 ~ /^\// { print $3 }' | sort -u \
      | xargs -r readlink -f | xargs -r -n1 sh -c 'dpkg -S "$1" || dpkg -S "${1#/usr}"' _ 2>/dev/null | cut -d: -f1 | sort -u \
      > /runtime-deps.txt

# Node.js from the official image; record the system packages its binaries link against
FROM node:${NODE_VERSION}-slim AS node
RUN find /usr/local/bin /usr/local/lib/node_modules -type f \( -name '*.node' -o -name '*.so*' -o -perm -u+x \) -print0 \
      | xargs -0 ldd 2>/dev/null | awk '$2 == "=>" && $3 ~ /^\// { print $3 }' | sort -u \
      | xargs -r readlink -f | xargs -r -n1 sh -c 'dpkg -S "$1" || dpkg -S "${1#/usr}"' _ 2>/dev/null | cut -d: -f1 | sort -u \
      > /runtime-deps.txt

FROM ubuntu:${UBUNTU_VERSION} AS builder
ARG DEBIAN_FRONTEND=noninteractive
ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=Etc/UTC

# Minimal system dependencies; add your own here
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      tini \
    ; \
    rm -rf /var/lib/apt/lists/*; \
    # ubuntu images ship an unprivileged `ubuntu` user since 23.04; create it on older releases
    id ubuntu >/dev/null 2>&1 || useradd --create-home --uid 1000 --shell /bin/bash ubuntu

# Install a list of Debian package names on Ubuntu, accounting for the 64-bit time_t (t64) renames
COPY --chmod=755 <<'EOF' /usr/local/sbin/apt-install-from-debian
#!/bin/sh
set -eu
apt-get update
pkgs=""
for p in $(cat "$@"); do
  found=""
  for c in "$p" "${p%t64}" "${p}t64"; do
    if apt-cache show "$c" 2>/dev/null | grep -q "^Package:"; then found="$c"; break; fi
  done
  if [ -n "$found" ]; then pkgs="$pkgs $found"; else echo "skipping unavailable package: $p" >&2; fi
done
apt-get install -y --no-install-recommends $pkgs
rm -rf /var/lib/apt/lists/*
EOF

# Node.js (copied from the official Debian-based image); its runtime libraries are installed
#  from Ubuntu where the package names match, then verified by running node
COPY --from=node /runtime-deps.txt /tmp/node-runtime-deps.txt
COPY --from=node /usr/local/bin/ /usr/local/bin/
COPY --from=node /usr/local/lib/node_modules/ /usr/local/lib/node_modules/
COPY --from=node /usr/local/include/node/ /usr/local/include/node/
RUN set -eux; \
    apt-install-from-debian /tmp/node-runtime-deps.txt; \
    rm /tmp/node-runtime-deps.txt; \
    node --version; \
    npm --version

# Python (copied from the official Debian-based image); its runtime libraries are installed
#  from Ubuntu where the package names match, then verified by importing the stdlib modules that need them
COPY --from=python /runtime-deps.txt /tmp/python-runtime-deps.txt
COPY --from=python /usr/local/bin/ /usr/local/bin/
COPY --from=python /usr/local/lib/ /usr/local/lib/
COPY --from=python /usr/local/include/ /usr/local/include/
ENV VIRTUAL_ENV=/home/ubuntu/.venv \
    PATH=/home/ubuntu/.venv/bin:$PATH
RUN set -eux; \
    apt-install-from-debian /tmp/python-runtime-deps.txt; \
    rm /tmp/python-runtime-deps.txt; \
    ldconfig; \
    python3 -c 'import bz2, ctypes, decimal, hashlib, lzma, readline, sqlite3, ssl, uuid, zlib'; \
    python3 -m venv "${VIRTUAL_ENV}"; \
    chown -R ubuntu:ubuntu "${VIRTUAL_ENV}"

# Run everything from here on as the unprivileged `ubuntu` user (uid 1000)
USER ubuntu
WORKDIR /home/ubuntu/app

# Python dependencies
COPY --chown=ubuntu:ubuntu requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

# Build the static site
COPY --chown=ubuntu:ubuntu ./src .
RUN HOST=0.0.0.0 jupyter book build --html --keep-host

FROM nginx
COPY --from=builder /home/ubuntu/app/_build/html /usr/share/nginx/html/.
