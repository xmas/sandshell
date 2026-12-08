# syntax=docker/dockerfile:1
# bd from its GitHub release, verified as beads' own installer verifies it
# (the archive's sha256 against the release's checksums.txt), at
# /usr/local/bin/bd with the installer's `beads` alias beside it.
FROM debian:trixie-slim AS build
ARG BD_VERSION
ARG TARGETARCH
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ca-certificates curl >/dev/null \
 && cd /tmp \
 && base="https://github.com/gastownhall/beads/releases/download/v${BD_VERSION}" \
 && archive="beads_${BD_VERSION}_linux_${TARGETARCH}.tar.gz" \
 && curl -fsSLO "$base/$archive" && curl -fsSLO "$base/checksums.txt" \
 && grep -E "^[0-9a-f]{64} +\*?${archive}\$" checksums.txt | sed 's/ \*/  /' | sha256sum -c - \
 && mkdir x && tar -xzf "$archive" -C x \
 && install -D -m 0755 "$(find x -type f -name bd | head -1)" /out/usr/local/bin/bd \
 && ln -s bd /out/usr/local/bin/beads

FROM scratch
COPY --from=build /out/ /
