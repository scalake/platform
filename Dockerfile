FROM debian:bookworm-slim

COPY apps/scalake/zig-out/bin/scalake /usr/local/bin/scalake

ENV SCALAKE_WAREHOUSE=/data
ENV SCALAKE_DOCKER=1

VOLUME /data
EXPOSE 8080

CMD ["scalake", "serve", "--bind", "0.0.0.0", "--port", "8080"]
