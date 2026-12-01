ARG SWIFT_IMAGE
FROM ${SWIFT_IMAGE}

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl file git netcat-openbsd python3 xz-utils \
    && rm -rf /var/lib/apt/lists/*
