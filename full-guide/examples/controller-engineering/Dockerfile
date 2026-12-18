# Built from a binary compiled on the host: FROM scratch holds one static file
# and nothing else, so there is no base image to pin.
FROM scratch
COPY shelf-controller /shelf-controller
USER 65532:65532
ENTRYPOINT ["/shelf-controller"]
