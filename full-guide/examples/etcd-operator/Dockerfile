# syntax=docker/dockerfile:1@sha256:4edf897a3ffa55b89f906fc8cc78afdb3f1834cc9c7083565e611a8a7d5fe99e
# Multi-stage build to a static binary in an image FROM scratch: one file and
# nothing else, so the final stage has no base image to pin. Same builder as
# examples/controller-engineering.

FROM golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd/etcd-operator/ cmd/etcd-operator/
COPY internal/ internal/
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/etcd-operator ./cmd/etcd-operator

FROM scratch
COPY --from=build /out/etcd-operator /etcd-operator
USER 65532:65532
ENTRYPOINT ["/etcd-operator"]
