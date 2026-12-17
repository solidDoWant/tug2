FROM golang:1.27.5@sha256:69a66737734b5ce5a8fd0d5f4a6f2cfa052d4c5771d9617947b0603680551deb AS ffmpeg

# FFmpeg for map_playback's videos (issue #151), through go-astiav, which
# needs FFmpeg 9.0. Like media-processor's libav-minimal, only what is used is
# built: libx264 behind the libavcodec encoder, the MP4 muxer and swscale; no
# programs, docs, network or autodetected libraries. Everything is static, so
# the bot binary only needs glibc at run time. The image is built on the
# golang image so the glibc it links against matches distroless/cc-debian13.
RUN apt-get update && \
    apt-get install -y --no-install-recommends nasm pkg-config xz-utils && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /build

# x264's stable branch, pinned by commit.
ARG X264_COMMIT=b35605ace3ddf7c1a5d67a2eb553f034aef41d55
RUN git init -q x264 && cd x264 && \
    git fetch -q --depth 1 https://code.videolan.org/videolan/x264.git ${X264_COMMIT} && \
    git checkout -q FETCH_HEAD && \
    ./configure --prefix=/opt/ffmpeg --enable-static --enable-pic --disable-cli --disable-opencl \
        --bit-depth=8 --chroma-format=420 && \
    make -j"$(nproc)" && make install

ARG FFMPEG_VERSION=9.0.3
ARG FFMPEG_SHA256=ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da
RUN curl -fsSLo ffmpeg.tar.xz https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz && \
    echo "${FFMPEG_SHA256}  ffmpeg.tar.xz" | sha256sum -c - && \
    tar xJf ffmpeg.tar.xz && cd ffmpeg-${FFMPEG_VERSION} && \
    PKG_CONFIG_PATH=/opt/ffmpeg/lib/pkgconfig ./configure --prefix=/opt/ffmpeg --pkg-config-flags=--static \
        --enable-static --disable-shared --enable-pic --enable-gpl --enable-libx264 \
        --disable-programs --disable-doc --disable-network --disable-autodetect --disable-everything \
        --enable-encoder=libx264 --enable-muxer=mp4 --enable-protocol=file --enable-swscale && \
    make -j"$(nproc)" && make install && \
    cd .. && rm -rf ffmpeg-${FFMPEG_VERSION} ffmpeg.tar.xz

FROM ffmpeg AS build

# FFmpeg's static .pc files list x264 and the system libraries in Libs, so
# plain pkg-config links everything (cgo only takes PKG_CONFIG's first word,
# so --static can't be passed that way).
ENV PKG_CONFIG_PATH=/opt/ffmpeg/lib/pkgconfig \
    CGO_ENABLED=1

WORKDIR /src

# Download dependencies first so they are cached across source changes.
COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN go build -tags astiav -ldflags="-s -w" -o /discord-bot ./

# The video tests with the real encoder: docker build --target test .
# (The rest run with plain go test; some read files outside this directory.)
FROM build AS test
RUN go vet -tags astiav ./ && \
    PLAYBACK_TEST_OUT=/playback-test.mp4 go test -tags astiav -count=1 -v -run 'Playback|Faststart' ./

FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd AS discord-bot

COPY --from=build /discord-bot /discord-bot

EXPOSE 8080 9090
USER nonroot:nonroot
ENTRYPOINT ["/discord-bot"]
