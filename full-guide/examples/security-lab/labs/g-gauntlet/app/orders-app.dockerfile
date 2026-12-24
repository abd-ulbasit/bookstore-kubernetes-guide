# syntax=docker/dockerfile:1@sha256:4edf897a3ffa55b89f906fc8cc78afdb3f1834cc9c7083565e611a8a7d5fe99e
# The app pack's image. The build context is a copy of examples/services/orders
# with app_gauntlet.go, cmd/depot and one added line in main.go (app-base.sh
# makes it, and copies this file there as Dockerfile; it cannot build from this
# directory, so it does not carry that name here). Same bases as the chapter's.
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/ . ./cmd/depot

FROM gcr.io/distroless/static:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /out/orders /out/depot /
USER 65532:65532
ENTRYPOINT ["/orders"]
