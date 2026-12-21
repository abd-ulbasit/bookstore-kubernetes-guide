# syntax=docker/dockerfile:1@sha256:4edf897a3ffa55b89f906fc8cc78afdb3f1834cc9c7083565e611a8a7d5fe99e
# One builder, two static binaries in images FROM scratch: --build-arg CMD=fakecloud
# or CMD=bucket-controller (the default, so a plain build works). A scratch
# image has one file and nothing else, so the final stage has no base image to
# pin. Same builder pattern as examples/controller-engineering/Dockerfile.

FROM golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674 AS build
WORKDIR /src

# Cache module downloads separately from source for faster rebuilds.
COPY go.mod go.sum ./
RUN go mod download

COPY cmd/ cmd/
COPY internal/ internal/
ARG CMD=bucket-controller
# CGO disabled => fully static binary that runs on scratch.
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/app ./cmd/${CMD}

FROM scratch
COPY --from=build /out/app /app
USER 65532:65532
ENTRYPOINT ["/app"]
