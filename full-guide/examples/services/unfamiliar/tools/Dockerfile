# The toolbox every program and patch runs in: Go, delve and staticcheck, plus a
# warm build cache for the standard library. It is built from this directory
# only, so no code under review is run while it is built. go.sum verifies every
# module; a mismatch stops the build.
# golang 1.27.5-bookworm
FROM golang@sha256:d545147393d9f53226bb60624f0f53a6173493c9d3eb456ec800e15b9152036e
ENV GOTOOLCHAIN=local GOTELEMETRY=off
WORKDIR /tools
COPY go.mod go.sum ./
RUN go mod download && go mod verify && GOBIN=/usr/local/bin go install tool
RUN GOCACHE=/opt/gocache CGO_ENABLED=1 go build -race \
    bufio context crypto/rand encoding/csv encoding/hex errors flag fmt io \
    os path slices sort strconv strings sync testing time && \
    chmod -R a+rX /opt/gocache
# box.sh sets the user for every run; this is the default for anything else.
USER 65532:65532
