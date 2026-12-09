# trace-uploader

The sidecar that uploads gg2_trace's per-round traces (issue #113). It runs beside a game server and
shares its spool directory. It assembles each finished round into one human-trace v2 document, gzips
it, uploads it to the private trace bucket and fills in the round's `trace_rounds` row. See
`plugins/sourcemod/scripting/gg2_trace.md` for the whole pipeline.

A round can be hundreds of MB. Neither the spool nor the document is held in memory: assembly keeps
only where each sample and mags line is in the spool, and the document is written from the spool,
gzipped, into a temporary `.upload-*.tmp` file in the spool directory, which the upload streams. A
470 MB round needs about 30 MB of heap.

## Configuration

| Variable | Default | |
| --- | --- | --- |
| `TRACE_SPOOL_DIR` | `/traces` | The spool, shared with the game server (`sm_trace_dir`). |
| `DATABASE_URL` | required | The stats database as the server's own role, so `trace_rounds` resolves in its schema. On the VM that is Envoy, like the server: `postgres://insurgency-test:dummy-value@envoy:5433/sourcemod-insurgency-stats?sslmode=disable` for test. |
| `S3_ENDPOINT` | required | The object gateway, `scheme://host[:port]`. Path-style requests. |
| `S3_BUCKET` | required | The trace bucket. |
| `S3_REGION` | `us-east-1` | For the signature; Ceph accepts the default. |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | required | The bucket's credentials, or files of these names in `S3_CREDENTIALS_DIR`. |
| `S3_CREDENTIALS_DIR` | | A directory holding the two key files: the bucket claim's Secret, mounted. On the VM, `/mnt/trace-bucket`. |
| `TRACE_POLL_INTERVAL` | `15s` | How often the spool is checked. |
| `TRACE_STALE_PART` | `30m` | A `.part` unwritten this long is a round the server never finished: it is closed and uploaded. |
| `TRACE_INDEX_MAX_AGE` | `168h` | How long to keep retrying the `trace_rounds` update when the row has not appeared. |

The image has an empty `/traces` owned by uid 1000, like the game server's, so a new named volume is
writable whichever container mounts it first. It runs as uid 1000, the game server's user, because it renames and deletes the server's
spool files.

## Building and testing

- `make test` runs the Go tests. These cover assembly of a full round and of a cut-off one, the
  spool states, and the request signing (checked against AWS's published SigV4 example). The
  documents must match `testdata/` byte for byte (written by the in-memory assembly the streaming one
  replaced), and a 150 MB round must upload with under 64 MB of heap (`TRACE_LARGE_MB` sets the size;
  `go test -short` skips it).
- `make check` also runs insurgency-mapgen's own validator, `mapgen-trace check`, pinned to a commit,
  in a Python 3.12 container, over the synthetic rounds the tests assemble.
- `make push VERSION=... CONTAINER_REGISTRY=<registry>/tug2` builds and pushes the image.
