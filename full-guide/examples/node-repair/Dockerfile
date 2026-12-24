# syntax=docker/dockerfile:1@sha256:4edf897a3ffa55b89f906fc8cc78afdb3f1834cc9c7083565e611a8a7d5fe99e
# Two static binaries in images FROM scratch: --build-arg CMD=fakerepair or
# CMD=node-repair (the default). TAGS=owncount builds the deliberately wrong
# limit count. A scratch image has no base image to pin.

FROM golang:1.26.12-alpine@sha256:4d2cf55d41880773be5cf6ad35fbdd53d3555d44e476a7892594482eac973bbe AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY api/ api/
COPY cmd/ cmd/
COPY internal/ internal/
ARG CMD=node-repair
ARG TAGS=
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -tags="${TAGS}" -ldflags="-s -w" -o /out/app ./cmd/${CMD}

FROM scratch
COPY --from=build /out/app /app
USER 65532:65532
ENTRYPOINT ["/app"]
