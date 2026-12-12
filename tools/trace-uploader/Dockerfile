FROM golang:1.27.5@sha256:69a66737734b5ce5a8fd0d5f4a6f2cfa052d4c5771d9617947b0603680551deb AS build

WORKDIR /src

# Download dependencies first so they are cached across source changes.
COPY go.mod go.sum ./
RUN go mod download

COPY *.go ./
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /trace-uploader ./ && mkdir /traces

FROM gcr.io/distroless/static:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5 AS trace-uploader

COPY --from=build /trace-uploader /trace-uploader
# The spool mount point, owned like the game server's: a new named volume takes its ownership from
# whichever container mounts it first.
COPY --from=build --chown=1000:1000 /traces /traces

# The game server's user: the spool's files are its, and this deletes and renames them.
USER 1000:1000
ENTRYPOINT ["/trace-uploader"]
