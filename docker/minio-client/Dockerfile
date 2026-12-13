# Build MinIO Client from the exact upstream source snapshot.
FROM golang:1.22-alpine AS builder
ARG LDFLAGS
ARG SOURCE_COMMIT
ENV CGO_ENABLED=0 \
    GO111MODULE=on \
    GOMAXPROCS=2
WORKDIR /src
RUN apk add --no-cache ca-certificates
COPY . .
RUN test -n "${LDFLAGS}" \
    && test -n "${SOURCE_COMMIT}" \
    && mkdir -p /out \
    && go build -p 2 -trimpath -tags kqueue --ldflags "${LDFLAGS}" -o /out/mc .

# Runtime image includes /bin/sh for minio-init.
FROM alpine:3.20
ARG RELEASE_TAG
ARG SOURCE_COMMIT
LABEL org.opencontainers.image.title="MinIO Client" \
      org.opencontainers.image.version="${RELEASE_TAG}" \
      org.opencontainers.image.revision="${SOURCE_COMMIT}"
RUN apk add --no-cache ca-certificates && mkdir -p /licenses
COPY --from=builder /out/mc /usr/bin/mc
COPY --from=builder /src/LICENSE /licenses/LICENSE
COPY --from=builder /src/CREDITS /licenses/CREDITS
RUN chmod 0755 /usr/bin/mc
ENTRYPOINT ["mc"]
