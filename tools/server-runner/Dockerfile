FROM golang:1.27.5@sha256:69a66737734b5ce5a8fd0d5f4a6f2cfa052d4c5771d9617947b0603680551deb AS server-runner

RUN --mount=type=bind,source=.,target=/go/src \
    go build -C /go/src/ -o /server-runner
