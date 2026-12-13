# Build MinIO Server from the exact upstream source snapshot.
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
    && go build -p 2 -tags kqueue -trimpath --ldflags "${LDFLAGS}" -o /out/minio .

FROM alpine:3.20
ARG RELEASE_TAG
ARG SOURCE_COMMIT
LABEL org.opencontainers.image.title="MinIO Server" \
      org.opencontainers.image.version="${RELEASE_TAG}" \
      org.opencontainers.image.revision="${SOURCE_COMMIT}"
RUN apk add --no-cache ca-certificates curl && mkdir -p /data /licenses
COPY --from=builder /out/minio /usr/bin/minio
COPY --from=builder /src/dockerscripts/docker-entrypoint.sh /usr/bin/docker-entrypoint.sh
COPY --from=builder /src/LICENSE /licenses/LICENSE
COPY --from=builder /src/CREDITS /licenses/CREDITS
RUN chmod 0755 /usr/bin/minio /usr/bin/docker-entrypoint.sh
EXPOSE 9000 9001
VOLUME ["/data"]
ENTRYPOINT ["/usr/bin/docker-entrypoint.sh"]
CMD ["minio"]
