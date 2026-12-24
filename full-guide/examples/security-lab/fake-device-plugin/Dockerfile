# The fake device plugin of lab 12-11, built in a pinned golang image.
# Both base images are pinned by digest: golang 1.26.12 and distroless static (nonroot).
FROM golang:1.26.12-trixie@sha256:5f240956f965ebed294243ca174e775f8357e25d3a7bce8923d69c0909b08f7f AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags='-s -w' -o /fakegpu .

FROM gcr.io/distroless/static@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /fakegpu /fakegpu
# The image defaults to a non-root user. The lab's manifests set runAsUser: 0 where
# the plugin must write into a root-owned kubelet directory on the host.
USER 65532:65532
ENTRYPOINT ["/fakegpu"]
