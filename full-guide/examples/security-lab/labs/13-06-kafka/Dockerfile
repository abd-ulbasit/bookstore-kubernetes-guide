# The Kafka client of lab 13-06-kafka. A lab tool, built from main.go with the
# module versions go.sum pins; `go mod verify` checks the downloaded modules
# against it before the build. The final image has one static binary and no
# shell.
# golang:1.26.12-alpine, the Go patch release every builder in these examples
# uses (the CI check Dockerfile Go builders match GO_VERSION enforces it).
FROM golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download && go mod verify
COPY main.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags='-s -w' -o /kclient .

FROM scratch
COPY --from=build /kclient /kclient
USER 65532:65532
ENTRYPOINT ["/kclient"]
