# The Kafka client of lab 13-06-kafka. A lab tool, built from main.go with the
# module versions go.sum pins; `go mod verify` checks the downloaded modules
# against it before the build. The final image has one static binary and no
# shell.
# golang:1.26.2
FROM golang:1.26.2@sha256:b54cbf583d390341599d7bcbc062425c081105cc5ef6d170ced98ef9d047c716 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download && go mod verify
COPY main.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags='-s -w' -o /kclient .

FROM scratch
COPY --from=build /kclient /kclient
USER 65532:65532
ENTRYPOINT ["/kclient"]
