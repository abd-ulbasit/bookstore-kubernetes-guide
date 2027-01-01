# Formats, vets and tests with the race detector, then copies one static binary
# into an image with no shell. go.sum verifies every module. No credential is in
# any stage.
FROM golang:1.26.12-bookworm@sha256:d82c8c8dab5c865232fec0667bc1d1e7796800739ec1cac0c9ba88dd744adeb0 AS source
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .

# The replay test CI runs on a change to workflow code. RELEASE picks the code
# of this lab's one binary to try against the histories in testdata/.
FROM source AS replay
ARG RELEASE=v2-patched
RUN REPLAY_RELEASE=$RELEASE go test -count=1 -run TestReplay .

# The static check, and a test that waits three days on the SDK's clock.
FROM source AS tools
RUN go install go.temporal.io/sdk/contrib/tools/workflowcheck@v0.7.0

# The acceptance checks of the chapter's "Rebuild it"; rebuild/check.sh puts the
# test file and the reader's returns.go in place first.
FROM source AS rebuild
RUN go test -tags rebuild -count=1 -v -run Return .

FROM source AS build
RUN test -z "$(gofmt -l .)" && go vet ./... && go test -race -count=1 . && \
    CGO_ENABLED=0 go build -trimpath -o /out/fulfilment .

# distroless static-debian12:nonroot
FROM gcr.io/distroless/static-debian12@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
COPY --from=build /out/fulfilment /usr/local/bin/fulfilment
USER 65532:65532
ENTRYPOINT ["fulfilment"]
