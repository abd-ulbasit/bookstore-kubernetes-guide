# Formats, vets and tests with the race detector, then copies one static binary
# into an image with no shell. go.sum verifies every module. No credential is in
# any stage.
# golang 1.26.12-bookworm
FROM golang@sha256:d82c8c8dab5c865232fec0667bc1d1e7796800739ec1cac0c9ba88dd744adeb0 AS source
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .

# The check CI runs on a change to an event: docker build --target compat
FROM source AS compat
RUN go test -count=1 -run 'Golden|Compatible|Rename' -v .

FROM source AS build
RUN test -z "$(gofmt -l .)" && go vet ./... && go test -race -count=1 ./... && \
    CGO_ENABLED=0 go build -trimpath -o /out/consumer ./cmd/consumer

# distroless static-debian12:nonroot
FROM gcr.io/distroless/static-debian12@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
COPY --from=build /out/consumer /usr/local/bin/consumer
USER 65532:65532
ENTRYPOINT ["consumer"]
