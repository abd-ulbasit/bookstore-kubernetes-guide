# syntax=docker/dockerfile:1@sha256:4edf897a3ffa55b89f906fc8cc78afdb3f1834cc9c7083565e611a8a7d5fe99e
# Multi-stage build to a static binary in an image FROM scratch: one file and
# nothing else, so the final stage has no base image to pin. The lab builds it
# three times: TAGS=v1 (the old controller), no TAGS (the new one) and
# TAGS=bug (the new one with a planted bug).
# Same builder pattern as examples/bookstore/operator/Dockerfile.

FROM golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674 AS build
WORKDIR /src

# Cache module downloads separately from source for faster rebuilds.
COPY go.mod go.sum ./
RUN go mod download

COPY cmd/shelf-controller/ cmd/shelf-controller/
COPY internal/ internal/
ARG TAGS=""
# CGO disabled => fully static binary that runs on scratch.
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" ${TAGS:+-tags "$TAGS"} -o /out/shelf-controller ./cmd/shelf-controller

FROM scratch
COPY --from=build /out/shelf-controller /shelf-controller
USER 65532:65532
ENTRYPOINT ["/shelf-controller"]
