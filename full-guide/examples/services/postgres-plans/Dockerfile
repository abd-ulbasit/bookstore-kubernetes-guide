# Formats, vets and builds the client program and its test binary with the race
# detector, then copies only those two into an image with a C library and no
# shell. go.sum verifies every module. No credential is in either stage.
# golang 1.26.12-bookworm
FROM golang@sha256:d82c8c8dab5c865232fec0667bc1d1e7796800739ec1cac0c9ba88dd744adeb0 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN test -z "$(gofmt -l .)" && go vet ./... && \
    go test -race -c -o /out/plans.test . && \
    go build -race -o /out/plans ./cmd/plans

# distroless cc-debian12:nonroot
FROM gcr.io/distroless/cc-debian12@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f
COPY --from=build /out/ /usr/local/bin/
USER 65532:65532
