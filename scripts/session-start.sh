#!/bin/sh
# As a Claude session starts (.claude/settings.json): commits are checked for
# their issue (scripts/git-hooks), and bd knows this session by its name.
root=$(cd "$(dirname "$0")/.." && pwd)
[ "$(git -C "$root" config core.hooksPath)" = scripts/git-hooks ] || git -C "$root" config core.hooksPath scripts/git-hooks

# Read before each command a session runs. In a sandbox it's one file for all
# of them, so the line works the name out from the session's own environment.
line="[ -n \"\$SANDSHELL_SESSION\" ] && export BEADS_ACTOR=\"\$('$root/scripts/bd-actor' 2>/dev/null)\" || true"
if [ -n "$CLAUDE_ENV_FILE" ] && ! grep -qF "$root/scripts/bd-actor" "$CLAUDE_ENV_FILE" 2>/dev/null; then
  printf '%s\n' "$line" >> "$CLAUDE_ENV_FILE"
fi
exit 0
