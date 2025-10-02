# syntax=docker/dockerfile:1.7

############################
# 1) Dependencies cache
############################
ARG GO_VERSION=1.25.1
ARG BUILD_PATH=.
ARG APP_NAME=torvyn
FROM golang:${GO_VERSION}-alpine AS deps
WORKDIR /src
RUN apk add --no-cache git ca-certificates
COPY go.mod go.sum ./
# Cache modules for faster builds
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download && go mod verify
# Ensure the mod cache dir exists even if there are no deps
RUN mkdir -p /go/pkg/mod

############################
# 2) Build (static binary)
############################
FROM golang:${GO_VERSION}-alpine AS build
ARG BUILD_PATH
ARG APP_NAME
WORKDIR /src
RUN apk add --no-cache build-base ca-certificates
COPY --from=deps /go/pkg/mod /go/pkg/mod
COPY . .

# Optional version metadata
ARG VERSION=dev
ARG COMMIT=unknown
ARG DATE
ENV CGO_ENABLED=0

RUN --mount=type=cache,target=/root/.cache/go-build \
    --mount=type=cache,target=/go/pkg/mod \
    go build -trimpath \
      -ldflags "-s -w \
        -X 'main.version=${VERSION}' \
        -X 'main.commit=${COMMIT}' \
        -X 'main.date=${DATE:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}' \
        -extldflags '-static'" \
      -o /out/${APP_NAME} ${BUILD_PATH}

############################
# 3) Minimal runtime (scratch)
############################
FROM scratch AS final
ARG APP_NAME
# TLS certs for HTTPS requests
COPY --from=deps /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
# App binary
COPY --from=build /out/${APP_NAME} /${APP_NAME}

# Run as non-root (UID/GID 65532)
USER 65532:65532
ENTRYPOINT ["/torvyn"]
