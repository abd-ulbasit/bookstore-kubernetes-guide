# The Go program of lab 19-02-goruntime, built in a pinned golang image and run
# from scratch. GOLINE is the "go" line of go.mod: with the same toolchain it
# decides which runtime defaults the program gets (go.dev/doc/godebug).
FROM golang:1.27.5-alpine3.25@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build
ARG GOLINE=1.25.0
WORKDIR /src
COPY main.go .
RUN printf 'module gorun\n\ngo %s\n' "$GOLINE" > go.mod \
 && CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /gorun .
FROM scratch
COPY --from=build /gorun /gorun
USER 65532:65532
ENTRYPOINT ["/gorun"]
