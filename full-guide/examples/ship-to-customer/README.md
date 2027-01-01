# Shipping the Bookstore into a customer's cluster

The program and the product of chapter 07.10. The lab is
`../security-lab/labs/07-10.sh`.

| Path | What it is |
|---|---|
| `chart/` | The product: the Bookstore chart as a dependency, plus migrations, a smoke hook and an optional worker |
| `releases/1.0`, `1.1`, `1.2` | The schema change each release adds |
| `sizes/` | Three sizes, each with the minimum it states |
| `admin/` | What a cluster administrator applies, once |
| `images.txt` | Every image a supported render can pull |
| `release.sh`, `bundle.sh`, `verify.sh`, `load.sh` | Package, bundle, check offline, load |
| `cmd/preflight` | Read-only checks before an install |
| `cmd/collect` | The support bundle |
| `internal/release` | The release checks: image list, stated minimums, settings |
| `simple-collect.sh` | The collector not to ship; the lab shows why |
| `rebuild/` | One more preflight check for you to write |

```sh
helm dependency build chart   # the release checks render the chart
go test ./...
```
