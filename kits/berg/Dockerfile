# syntax=docker/dockerfile:1
# bd from its release, and the kit's scripts, under /opt/berg-kit (bd also
# on the PATH at /usr/local/bin). berg itself comes from your hub when the
# sandbox starts: Iceberg isn't public, and the hub serves the berg it runs.
# Downloads are ADDs, and nothing is installed: where sbx builds this on a Mac,
# its builder's network rules may not allow Debian's mirror (apt-get).
FROM debian:trixie-slim AS build
ARG BD_VERSION
ARG TARGETARCH
ADD https://github.com/gastownhall/beads/releases/download/v${BD_VERSION}/beads_${BD_VERSION}_linux_${TARGETARCH}.tar.gz /tmp/
ADD https://github.com/gastownhall/beads/releases/download/v${BD_VERSION}/checksums.txt /tmp/
RUN cd /tmp && archive="beads_${BD_VERSION}_linux_${TARGETARCH}.tar.gz" \
 && grep -E "^[0-9a-f]{64} +\*?${archive}\$" checksums.txt | sed 's/ \*/  /' | sha256sum -c - \
 && mkdir x && tar -xzf "$archive" -C x \
 && install -D -m 0755 "$(find x -type f -name bd | head -1)" /opt/berg-kit/bin/bd

# beads' own skill (SKILL.md and its resources), from the same release's
# source: the release archives hold only bd. Laid out as a Claude Code plugin
# of just that skill — Sandshell's Claude reads your Mac's ~/.claude, not the
# sandbox's, so it's given the plugin; sbx puts the skill itself where other
# agents look (agent-skill@1 in spec.yaml). Not called `beads`: that's the
# plugin beads publishes, which you may have, hooks and all.
FROM debian:trixie-slim AS skill
ARG BD_VERSION
ADD https://github.com/gastownhall/beads/archive/refs/tags/v${BD_VERSION}.tar.gz /tmp/src.tar.gz
RUN mkdir /src && tar -xzf /tmp/src.tar.gz -C /src --strip-components=1 \
 && plugin=/out/usr/share/beads/plugin && mkdir -p "$plugin/.claude-plugin" "$plugin/skills" \
 && cp -R /src/plugins/beads/skills/beads "$plugin/skills/beads" && cp /src/LICENSE "$plugin/" \
 && printf '{"name":"beads-kit","version":"%s","description":"How to use bd (beads), the issue tracker."}\n' "$BD_VERSION" \
      > "$plugin/.claude-plugin/plugin.json" \
 && test -s "$plugin/skills/beads/SKILL.md" && chmod -R a+rX /out

FROM scratch
COPY --from=build /opt/berg-kit/bin/bd /opt/berg-kit/bin/bd
COPY --from=build /opt/berg-kit/bin/bd /usr/local/bin/bd
COPY --from=skill /out/ /
COPY --chmod=0755 scripts/berg-kit-setup /opt/berg-kit/bin/berg-kit-setup
