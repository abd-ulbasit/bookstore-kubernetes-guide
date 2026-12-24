# Checks and builds the programs, then keeps the Go toolchain in the image:
# the lab reads profiles and traces with go tool. go.sum verifies every module.
FROM golang:1.27.5-trixie@sha256:9e90ede802d84ae4c908cea5ebd9751386bd5c925d94e51c45b38844341e4e50
ENV GOTOOLCHAIN=local CGO_ENABLED=0
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN test -z "$(gofmt -l .)" && go vet ./... && CGO_ENABLED=1 go test -race ./... && \
    go build -o /out/ ./cmd/server ./cmd/load && go test -c -o /out/faster.test . && \
    go build -o /out/ cmd/pprof cmd/trace && \
    go build -gcflags=-m . 2>/out/escapes.txt && \
    go build -o /out/benchstat golang.org/x/perf/cmd/benchstat && \
    install -d -o 65532 -g 65532 /data
ENV PATH=/out:$PATH HOME=/tmp GOCACHE=/tmp/gocache GOFLAGS=-buildvcs=false
USER 65532:65532
