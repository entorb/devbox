#!/bin/sh
# Tools setup
# Two callers: the image build (seeds the home volume) and `devbox update`
# (re-asserts after ctx7, and repairs a volume seeded under an older home).

set -e
: "${HOME:=/home/t}"

# opencode.json: formatter = true (instructions via AGENTS.md, not the instructions array)

oc=$HOME/.config/opencode/opencode.json
[ -f "$oc" ] || echo '{}' >"$oc"
jq 'del(.instructions) | .formatter = true' "$oc" >"$oc.new"
mv "$oc.new" "$oc"

# antigravity: API-key route, the key arrives as GEMINI_API_KEY from the launcher
ag=$HOME/.gemini/antigravity-cli/settings.json
mkdir -p "${ag%/*}"
[ -f "$ag" ] || echo '{}' >"$ag"
jq '.modelProvider = "gemini"' "$ag" >"$ag.new"
mv "$ag.new" "$ag"

# codegraph MCP (+ prompt hook for claude). Runs after the opencode.json step so it merges into
# that file instead of creating opencode.jsonc. Re-runs are no-ops. Needs the image's codegraph.
codegraph install -t claude,opencode -l global -y </dev/null

# codegraph and ctx7 re-add long instructions on every run; their MCP servers already carry them.
# Runs after both (ctx7 setup precedes tool-config in both callers). Markers stay, so the tools
# keep updating their block in place and the next run shrinks it again.
shrink() { # shrink <file> <start-marker> <end-marker> <line>
  [ -f "$1" ] || return 0
  awk -v s="$2" -v e="$3" -v l="$4" '
    !skip && $0 == s { print; print l; skip = 1; next }
    skip && $0 == e { skip = 0 }
    !skip' "$1" >"$1.new" && mv "$1.new" "$1"
}
# keep tool + CLI names: this block is how subagents and non-MCP harnesses learn codegraph
# shellcheck disable=SC2016  # literal backticks, markdown not command substitution
cg='Repos with `.codegraph/`: `codegraph_explore` (MCP) or `codegraph explore "<query>"` (shell) before grep/Read; no index: skip (indexing is the user'"'"'s decision).'
# opencode prefixes the MCP server key to tool names
# shellcheck disable=SC2016  # as above
cg_oc='Repos with `.codegraph/`: `codegraph_codegraph_explore` (MCP) or `codegraph explore "<query>"` (shell) before grep/Read; no index: skip (indexing is the user'"'"'s decision).'
c7='Context7 for library docs when an API is new to the code or a version changes; not for APIs the code already uses.'
# AGENTS-template.md content → opencode's global AGENTS.md, inside a marker block so re-runs
# update in place. Claude gets it via bind mount (rules/agents.md); opencode and kiro-cli get
# it here, copied from the bind-mounted source at /opt/agents-template.md.
agents_md="$HOME/.config/opencode/AGENTS.md"
[ -f "$agents_md" ] || : >"$agents_md"
agents_tpl=/opt/agents-template.md
if [ -f "$agents_tpl" ]; then
  # wrap in markers for in-place update on re-runs
  agents_wrapped=$(mktemp)
  # shellcheck disable=SC2064
  trap "rm -f $agents_wrapped" EXIT
  printf '<!-- AGENTS_TEMPLATE_START -->\n' >"$agents_wrapped"
  cat "$agents_tpl" >>"$agents_wrapped"
  printf '<!-- AGENTS_TEMPLATE_END -->\n' >>"$agents_wrapped"
  if grep -q '<!-- AGENTS_TEMPLATE_START -->' "$agents_md" 2>/dev/null; then
    awk '
      /<!-- AGENTS_TEMPLATE_START -->/ { system("cat '"$agents_wrapped"'"); skip=1; next }
      /<!-- AGENTS_TEMPLATE_END -->/   { skip=0; next }
      !skip' "$agents_md" >"$agents_md.new" && mv "$agents_md.new" "$agents_md"
  else
    cat "$agents_wrapped" "$agents_md" >"$agents_md.new" && mv "$agents_md.new" "$agents_md"
  fi

  # kiro-cli steering: split into style.md (caveman/ponytail) and agents.md (commit/workflow).
  # Kiro has no marker mechanism — overwrite is fine, re-runs are idempotent.
  mkdir -p "$HOME/.kiro/steering"
  # extract from first "## Caveman" heading to end of file → style.md
  awk '/^## Caveman Speech/{found=1} found' "$agents_tpl" >"$HOME/.kiro/steering/style.md"
  # extract from start to just before "## Caveman" → agents.md
  awk '/^## Caveman Speech/{exit} 1' "$agents_tpl" >"$HOME/.kiro/steering/agents.md"
fi

shrink "$HOME/.claude/CLAUDE.md" '<!-- CODEGRAPH_START -->' '<!-- CODEGRAPH_END -->' "$cg"
shrink "$HOME/.config/opencode/AGENTS.md" '<!-- CODEGRAPH_START -->' '<!-- CODEGRAPH_END -->' "$cg_oc"
shrink "$HOME/.config/opencode/AGENTS.md" '<!-- context7 -->' '<!-- context7 -->' "$c7"
[ ! -f "$HOME/.claude/rules/context7.md" ] || echo "$c7" >"$HOME/.claude/rules/context7.md"

# Kimi Code MCP: user-level HTTP server. At build the URL is OAuth-ready; `devbox update`
# adds the bearer key when one is configured. Re-runs preserve unrelated server settings.
kimi_mcp=$HOME/.kimi-code/mcp.json
mkdir -p "${kimi_mcp%/*}"
[ -f "$kimi_mcp" ] || echo '{}' >"$kimi_mcp"
jq --arg key "${CONTEXT7_KEY:-}" '
  .mcpServers.context7 = (
    (.mcpServers.context7 // {})
    | del(.command, .args, .transport, .headers, .bearerTokenEnvVar)
    | .url = "https://mcp.context7.com/mcp"
    | if $key != "" then .headers = {"Authorization": ("Bearer " + $key)} else . end
  )
' "$kimi_mcp" >"$kimi_mcp.new"
mv "$kimi_mcp.new" "$kimi_mcp"

# kiro-cli MCP: context7 + codegraph. Key only available during `devbox update`, not at build.
# Skip at build time; `devbox update` re-runs tool-config with the key in env.
if [ -n "${CONTEXT7_KEY:-}" ]; then
  mkdir -p "$HOME/.kiro/settings"
  cat >"$HOME/.kiro/settings/mcp.json" <<KIRO_MCP
{
  "mcpServers": {
    "context7": {
      "type": "http",
      "url": "https://mcp.context7.com/mcp",
      "headers": {
        "Authorization": "Bearer ${CONTEXT7_KEY}"
      }
    },
    "codegraph": {
      "type": "stdio",
      "command": "codegraph",
      "args": ["serve", "--mcp"]
    }
  }
}
KIRO_MCP
fi

# git identity, handed in by `devbox update` from the host's global config. Unset at image build,
# so that caller skips it. user.name/user.email cover author and committer both, which the
# GIT_COMMITTER_* the launcher would otherwise have to pass do not do on their own.
if [ -n "${GIT_AUTHOR_NAME:-}" ] && [ -n "${GIT_AUTHOR_EMAIL:-}" ]; then
  git config --global user.name "$GIT_AUTHOR_NAME"
  git config --global user.email "$GIT_AUTHOR_EMAIL"
fi

# ~/bin on PATH: user scripts in the home volume, survive resets.
# devbox starts bash -lc (a login shell), which reads ~/.profile; the base profile adds an
# existing ~/bin to PATH. The explicit line below covers boxes whose profile lacks it.
# Re-run safe: dir created once, PATH line added once.
bin="$HOME/bin"
mkdir -p "$bin"
profile="$HOME/.profile"
[ -f "$profile" ] || : >"$profile"
grep -qxF "PATH=\"\$HOME/bin:\$PATH\"" "$profile" || {
  printf "\n# user scripts in ~/bin\nPATH=\"\$HOME/bin:\$PATH\"\n" >>"$profile"
}

# coderabbit review helper: runs `coderabbit review --include-untracked --fresh > review.txt`
# in the directory it is invoked from.
cat >"$bin/coderabbit.sh" <<'EOF'
#!/bin/sh
coderabbit review --include-untracked --fresh > review.txt
echo "review / fix the code review suggestions in @review.txt regarding the unpushed changes"
EOF
chmod +x "$bin/coderabbit.sh"

# The box's own venv dir. uv puts it at <repo>/.venv-box (UV_PROJECT_ENVIRONMENT), inside a
# bind-mounted host repo, so it must stay out of git without editing every repo's .gitignore.
# ~/.config/git/ignore is git's default excludesFile, no core.excludesFile needed.
gi=$HOME/.config/git/ignore
mkdir -p "$(dirname "$gi")"
[ -f "$gi" ] || : >"$gi"
grep -qx '\.venv-box/' "$gi" || echo '.venv-box/' >>"$gi"
