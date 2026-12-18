# meMusic Server. Build from the repository root (it needs Packages/MeMusicCore too):
#   docker build -f Server/Dockerfile -t memusic-server .
# compose.yml does this for you.

FROM swift:6.4-noble AS build
WORKDIR /src

# 1. Fetch the libraries (Hummingbird, SwiftNIO, ArgumentParser…). Only the package manifests go in first, so this
#    layer is reused until the dependencies change, and an update doesn't download ~100 MB of git history again.
#    (The compile itself can't be cached this way: files restored from an image layer look new to the Swift build
#    system. With BuildKit, a cache mount would fix that; plain `docker build` has none.)
COPY Packages/MeMusicCore/Package.swift Packages/MeMusicCore/
COPY Server/Package.swift Server/Package.resolved Server/
RUN mkdir -p Packages/MeMusicCore/Sources/MeMusicCore Packages/MeMusicCore/Tests/MeMusicCoreTests \
        Server/Sources/MemusicPluginKit Server/Sources/MemusicServer Server/Sources/memusic \
    && cd Server && swift package resolve \
    && rm -rf /src/Packages/MeMusicCore/Sources /src/Packages/MeMusicCore/Tests /src/Server/Sources

# 2. Compile everything, once.
COPY Packages/MeMusicCore/Sources Packages/MeMusicCore/Sources
COPY Packages/MeMusicCore/Tests Packages/MeMusicCore/Tests
COPY Server/Sources Server/Sources
COPY Server/Tests Server/Tests
RUN cd Server && swift build -c release --static-swift-stdlib --product memusic \
    && cp "$(swift build -c release --show-bin-path)/memusic" /usr/local/bin/memusic

FROM ubuntu:noble
# ffmpeg decodes downloads for the lossless check; fpcalc (Chromaprint) fingerprints them for the song check;
# libcurl carries Foundation's HTTP client.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg libchromaprint-tools libcurl4 ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /usr/local/bin/memusic /usr/local/bin/memusic
ENV MEMUSIC_DATA=/config MEMUSIC_MUSIC=/music
VOLUME ["/config", "/music"]
EXPOSE 8484
ENTRYPOINT ["memusic"]
CMD ["serve"]
