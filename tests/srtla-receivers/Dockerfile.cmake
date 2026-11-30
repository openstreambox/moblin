# irlserver/srtla and the receivers derived from it share one CMake build.
FROM alpine:3.22 AS build
RUN apk add --no-cache build-base cmake git linux-headers openssl-dev spdlog-dev zlib-dev
ARG REPOSITORY
ARG COMMIT
RUN git clone "$REPOSITORY" /src \
    && git -C /src checkout -q "$COMMIT" \
    && git -C /src submodule update --init --recursive \
    && cmake -S /src -B /src/build -DCMAKE_BUILD_TYPE=Release \
    && cmake --build /src/build -j4 --target srtla_rec

FROM alpine:3.22
RUN apk add --no-cache libstdc++ spdlog fmt openssl zlib
COPY --from=build /src/build/srtla_rec /usr/local/bin/srtla_rec
ENTRYPOINT ["/usr/local/bin/srtla_rec"]
