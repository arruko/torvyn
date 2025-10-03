# syntax=docker/dockerfile:1.7

############################
# 1) Dependencies cache
############################
ARG GO_VERSION=1.25.1
ARG BUILD_PATH=.
ARG APP_NAME=torvyn
ARG HEALTHCHECK_URL=/health

FROM golang:${GO_VERSION}-alpine AS deps
WORKDIR /src

# Install only necessary dependencies
RUN apk add --no-cache git ca-certificates tzdata

# Copy module files
COPY go.mod go.sum ./

# Cache modules for faster builds
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download && go mod verify

# Ensure mod directory exists even without external dependencies
RUN mkdir -p /go/pkg/mod

############################
# 2) Build (static binary)
############################
FROM golang:${GO_VERSION}-alpine AS build
ARG BUILD_PATH
ARG APP_NAME

# Set shell options for hadolint compliance
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

WORKDIR /src

RUN apk add --no-cache ca-certificates tzdata

# Copy module cache (will be empty if no external dependencies)
COPY --from=deps /go/pkg/mod /go/pkg/mod
COPY . .

# Version metadata
ARG VERSION=dev
ARG COMMIT=unknown
ARG DATE

# Build optimized static binary
ENV CGO_ENABLED=0 \
    GOOS=linux

RUN --mount=type=cache,target=/root/.cache/go-build \
    --mount=type=cache,target=/go/pkg/mod \
    go build -trimpath \
      -ldflags "-s -w \
        -X 'main.version=${VERSION}' \
        -X 'main.commit=${COMMIT}' \
        -X 'main.date=${DATE:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}' \
        -extldflags '-static'" \
      -tags 'osusergo,netgo' \
      -o /out/${APP_NAME} ${BUILD_PATH}

# Verify binary is truly static (with debug output)
RUN set -eo pipefail && \
    echo "=== Binary Information ===" && \
    file /out/${APP_NAME} && \
    echo "=== LDD Output ===" && \
    ldd /out/${APP_NAME} 2>&1 || true && \
    echo "=== Checking static compilation ===" && \
    (ldd /out/${APP_NAME} 2>&1 | grep -q "not a dynamic executable" || \
     ldd /out/${APP_NAME} 2>&1 | grep -q "statically linked" || \
     echo "⚠️  Warning: Binary may not be fully static")

# Calculate binary hash
RUN set -eo pipefail && \
    sha256sum /out/${APP_NAME} | awk '{print $1}' > /out/${APP_NAME}.sha256

############################
# 3) Healthcheck helper
############################
FROM golang:${GO_VERSION}-alpine AS healthcheck-builder
ARG HEALTHCHECK_URL=/health

# Set shell options for hadolint compliance
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

WORKDIR /healthcheck

# Create minimal healthcheck binary with configurable URL
RUN cat > main.go <<EOF
package main
import (
    "net/http"
    "os"
    "time"
)
func main() {
    port := os.Getenv("PORT")
    if port == "" { port = "5500" }
    path := os.Getenv("HEALTHCHECK_URL")
    if path == "" { path = "${HEALTHCHECK_URL}" }
    client := &http.Client{Timeout: 2 * time.Second}
    resp, err := client.Get("http://localhost:" + port + path)
    if err != nil || resp.StatusCode != 200 {
        os.Exit(1)
    }
}
EOF

ENV CGO_ENABLED=0
RUN go build -ldflags="-s -w" -o healthcheck main.go

# Calculate healthcheck binary hash
RUN set -eo pipefail && \
    sha256sum healthcheck | awk '{print $1}' > healthcheck.sha256

############################
# 4) Minimal runtime
############################
FROM scratch AS final
ARG APP_NAME

# Build arguments for labels
ARG VERSION=dev
ARG COMMIT=unknown
ARG DATE
ARG REPO_URL
ARG BRANCH
ARG HEALTHCHECK_URL=/health

COPY --from=healthcheck-builder /healthcheck/healthcheck.sha256 /tmp/healthcheck.sha256
RUN set -eo pipefail && \
    export HEALTHCHECK_HASH=$(cat /tmp/healthcheck.sha256)

COPY --from=build /out/${APP_NAME}.sha256 /tmp/${APP_NAME}.sha256
RUN set -eo pipefail && \
    export APP_HASH=$(cat /tmp/${APP_NAME}.sha256)

# OCI image labels
LABEL org.opencontainers.image.title="${APP_NAME}" \
      org.opencontainers.image.description="Torvyn application" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.created="${DATE}" \
      org.opencontainers.image.revision="${COMMIT}" \
      org.opencontainers.image.source="${REPO_URL}" \
      org.opencontainers.image.vendor="torvyn.dev" \
      org.opencontainers.image.licenses="MIT" \
      com.torvyn.binary.sha256="${APP_HASH}" \
      com.torvyn.healthcheck.sha256="${HEALTHCHECK_HASH}"

# Copy TLS certificates for HTTPS requests
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/

# Copy timezone data (useful if using time.LoadLocation)
COPY --from=build /usr/share/zoneinfo /usr/share/zoneinfo

# Copy healthcheck binary
COPY --from=healthcheck-builder /healthcheck/healthcheck /healthcheck

# Copy main binary
COPY --from=build /out/${APP_NAME} /${APP_NAME}

# Expose default port
EXPOSE 5500

# Run as non-root user (nobody:nobody)
USER 65532:65532

# Environment variable for configurable port
ENV PORT=5500

# Environment variable for healthcheck URL path
ENV HEALTHCHECK_URL=${HEALTHCHECK_URL}

# Healthcheck using HTTP call
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD ["/healthcheck"]

# Entrypoint using array form (safer)
ENTRYPOINT ["/${APP_NAME}"]