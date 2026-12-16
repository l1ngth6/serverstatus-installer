# syntax=docker/dockerfile:1
# stat_server image built by .github/workflows/build.yml from the very binaries in the GitHub Release
# (no recompiling). The build context holds stat_server-amd64 / stat_server-arm64.
#
# distroless static: no shell, no package manager; has CA certificates and tzdata (needed for
# Telegram/email/webhook notifications) and runs as the unprivileged user nonroot (65532).
# No config is baked in: mount yours at /config/config.toml (see ssr.sh docker init).
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5

ARG TARGETARCH
COPY --chmod=0755 stat_server-${TARGETARCH} /usr/local/bin/stat_server

USER 65532:65532
WORKDIR /tmp
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/stat_server"]
CMD ["-c", "/config/config.toml"]
