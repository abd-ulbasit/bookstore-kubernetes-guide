# The fake device plugin of lab 12-11, built in a pinned golang image.
# Both base images are pinned by digest: golang 1.26.11 and distroless static (nonroot).
FROM golang@sha256:dd1390438221f8eeb6ac8d2c298a22a55a7212a09d2e66bee100f6103e036d62 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags='-s -w' -o /fakegpu .

FROM gcr.io/distroless/static@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /fakegpu /fakegpu
ENTRYPOINT ["/fakegpu"]
