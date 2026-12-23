# Checks and builds the service, the lab's tools and the test binary. go.sum
# verifies every module. No credential is in either stage.
# golang 1.27.5-bookworm
FROM golang@sha256:d545147393d9f53226bb60624f0f53a6173493c9d3eb456ec800e15b9152036e AS build
RUN go install honnef.co/go/tools/cmd/staticcheck@v0.8.2
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN test -z "$(gofmt -l .)" && go vet ./... && staticcheck ./... && \
    CGO_ENABLED=0 go build -trimpath -o /out/ . ./cmd/... && \
    go test -race -c -o /out/stock.test .

# distroless cc-debian12:nonroot (the race detector needs a C library)
FROM gcr.io/distroless/cc-debian12@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f
COPY --from=build /out/ /usr/local/bin/
COPY schema.sql rls.sql /sql/
USER 65532:65532
