# Formats, vets and builds the client program and its test binary with the race
# detector, then copies only those two into an image with a C library and no
# shell. go.sum verifies every module. No credential is in either stage.
FROM golang:1.26.12-bookworm@sha256:d82c8c8dab5c865232fec0667bc1d1e7796800739ec1cac0c9ba88dd744adeb0 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN test -z "$(gofmt -l .)" && go vet ./... && \
    go test -race -c -o /out/plans.test . && \
    go build -race -o /out/plans ./cmd/plans

# distroless cc-debian13:nonroot
FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd
COPY --from=build /out/ /usr/local/bin/
USER 65532:65532
