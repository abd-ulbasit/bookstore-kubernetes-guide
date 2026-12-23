# stockwatch

The Bookstore stock watch of chapter 20.04: a gRPC service with one unary call
and one server stream, client certificates, a bounded queue for each
subscriber and a shutdown that ends streams.

```sh
go test -race ./...
./check-generated.sh   # needs buf 1.76.0; fails when gen/ is out of date
buf generate           # the one command that writes gen/
buf lint

go run ./cmd/labca certs        # throwaway certificates, never commit them
go run ./cmd/stockwatch         # serves on 127.0.0.1:7443
go run ./cmd/stockctl watch     # in a second terminal
```

The whole lab is `full-guide/examples/security-lab/labs/20-04.sh`. The rebuild
exercise is `rebuild/check.sh DIR`; `rebuild/starter` is where to begin.
