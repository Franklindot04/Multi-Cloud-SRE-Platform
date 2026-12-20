# syntax=docker/dockerfile:1

# Build stage: pinned toolchain, the same as the gateway and the notifier. Base images are pinned by version tag, not by
# digest, like the services' (see apps/README.md).
FROM golang:1.27.5-alpine3.24 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/remediation ./cmd/remediation

# Final stage: distroless static image. No shell or package manager, the non-root user 65532, and a read-only root
# filesystem works because the service writes nothing to disk: its records go to standard output.
# There is no HEALTHCHECK: the image has no tools to run one, and Kubernetes uses /healthz and /readyz on port 8081.
FROM gcr.io/distroless/static-debian13:nonroot
ARG VERSION=dev
ARG COMMIT=unknown
ENV APP_VERSION=$VERSION APP_COMMIT=$COMMIT
COPY --from=build /out/remediation /remediation
USER 65532:65532
# 8080 receives the Alertmanager webhook; 8081 serves /healthz, /readyz and /metrics.
EXPOSE 8080 8081
ENTRYPOINT ["/remediation"]
