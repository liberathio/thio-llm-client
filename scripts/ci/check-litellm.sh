#!/usr/bin/env bash
# check-litellm-bypass.sh — scan a directory for LiteLLM-bypass patterns.
#
# Exit 0: clean. Exit 1: violations found. Prints hits with file:line.
#
# Invoke on a single directory (a project root), e.g.:
#   ~/.claude/scripts/check-litellm-bypass.sh ~/MyAgent
#
# Or from a repo's pre-commit hook / CI step. The script excludes node_modules,
# dist, build, venv, and common backup/worktree dirs. It understands that some
# files are legitimately not call sites (policy allowlists, API-registry seed
# files, integration-probe routes, UI settings panels, docs) and skips them.
#
# Patterns that count as a bypass (for agents that should route through LiteLLM):
#   - Direct provider URLs inside inference code:
#       api.anthropic.com, openrouter.ai/api, api.openai.com,
#       generativelanguage.googleapis.com
#   - SDK inits without LiteLLM baseURL:
#       new Anthropic(...)             in .ts/.js without LITELLM_BASE_URL
#       new OpenAI(...)                in .ts/.js without LITELLM_BASE_URL
#       anthropic.Anthropic(...)       in .py without base_url=os.environ[...]
#   - N58: IDs de modelo raw (claude-(opus|sonnet|haiku|fable)-<digito>) en
#     .ts .js .mjs .cjs .py fuera de tests. Usa el alias de LiteLLM.
#   Usa rg y, si no existe, grep -rnE.
#
# This is a heuristic, not a parser. Annotate intentional non-inference sites
# with the marker `# litellm-allowed: <reason>` (any comment syntax works) to
# suppress.

set -euo pipefail

TARGET="${1:-.}"
if [[ ! -d "$TARGET" ]]; then
  echo "usage: $0 <directory>" >&2
  exit 2
fi

COMMON_EXCLUDES=(
  --glob '!**/node_modules/**'
  --glob '!**/dist/**'
  --glob '!**/build/**'
  --glob '!**/.apex-backup/**'
  --glob '!**/.claude/worktrees/**'
  --glob '!**/venv/**'
  --glob '!**/.venv/**'
  --glob '!**/.git/**'
)

# Files allowed to mention these domains (not inference call sites)
SAFE_PATTERNS=(
  'policy/allowlist'        # ThioBot: domain allowlist for safety checks
  'policy/.*guards'         # ThioBot: guards tests
  'apiRegistry/seedEndpoints'  # ThioBot: API registry docs
  'mission-control/.*integrations/route'  # BigBoss: integration health probe
  'buddy/settings_panel'    # miniAgent: user-facing settings panel
  'test_creative_3d_pipeline'  # CMOAgent: stub transport test fixture
  'tests/.*test.*\.(ts|js|py)$'  # test files (may stub provider URLs intentionally)
  '\.(test|spec)\.(ts|js|mjs|cjs|py)$'  # co-located tests (src/foo.test.ts)
  '/(tests?|__tests__|spec)/'    # anything under a test directory
  '(^|/)pruebas/'           # D2, 18 dic 2026: Reglaize y otros llaman así a sus tests
  '(^|/)test_[^/]*\.py$'    # pytest fuera de tests/ (test_algo.py)
  '_test\.py$'
)

is_safe_file() {
  local f="$1"
  for pat in "${SAFE_PATTERNS[@]}"; do
    if [[ "$f" =~ $pat ]]; then
      return 0
    fi
  done
  return 1
}

# D2 (18 dic 2026): un comentario o un docstring que cita un ID de modelo o una URL
# no es una llamada. Devuelve 0 si la coincidencia ($4, regex ERE) solo esta en un
# comentario de linea entera, en un comentario al final de la linea o, en .py,
# dentro de un docstring.
solo_en_comentario() {
  local file="$1" line="$2" rest="$3" pat="$4" code n
  [[ "$rest" =~ ^[[:space:]]*(#|//|\*|/\*|<!--) ]] && return 0
  code=$(sed -E 's/[[:space:]]#.*$//; s/(^|[^:])\/\/.*$/\1/' <<< "$rest")
  grep -qE -- "$pat" <<< "$code" || return 0
  if [[ "$file" == *.py ]]; then
    [[ "$rest" =~ ^[[:space:]]*[rbuRBU]?(\"\"\"|\'\'\') ]] && return 0
    n=$(head -n "$((line - 1))" "$file" 2>/dev/null | grep -oE "\"\"\"|'''" | wc -l | tr -d ' ')
    (( n % 2 == 1 )) && return 0
  fi
  return 1
}

# rg si existe; si no (runners WSL), grep -rnE equivalente. Acepta los mismos
# argumentos que usa este script: -g 'glob' / -g '!**/dir/**', -e patron, y el
# directorio como ultimo argumento. Salida: fichero:linea:texto.
if command -v rg >/dev/null 2>&1; then
  scan() { rg "$@"; }
else
  scan() {
    local args=() target="" pats=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -nS|--no-heading) shift ;;
        -g|--glob)
          local g="$2"; shift 2
          if [[ "$g" == '!'* ]]; then
            local d="${g#!}"; d="${d%/\*\*}"; d="${d##*/}"
            args+=(--exclude-dir="$d")
          else
            args+=(--include="$g")
          fi ;;
        -e) pats+=(-e "$2"); shift 2 ;;
        *) if [[ $# -eq 1 ]]; then target="$1"; else pats+=(-e "$1"); fi; shift ;;
      esac
    done
    grep -rnIE "${args[@]}" "${pats[@]}" "$target"
  }
fi

violations=0
tmpfile="$(mktemp)"
trap 'rm -f "$tmpfile"' EXIT

# Pattern 1: direct provider endpoints in code (not allowed outside safe files)
scan -nS --no-heading \
  -g '*.ts' -g '*.js' -g '*.py' \
  "${COMMON_EXCLUDES[@]}" \
  'https?://(api\.anthropic\.com|openrouter\.ai/api|api\.openai\.com|generativelanguage\.googleapis\.com)' \
  "$TARGET" 2>/dev/null > "$tmpfile" || true

while IFS=: read -r file line rest; do
  [[ -z "$file" ]] && continue
  if is_safe_file "$file"; then continue; fi
  if grep -q 'litellm-allowed' <<< "$rest"; then continue; fi
  if solo_en_comentario "$file" "$line" "$rest" 'https?://(api\.anthropic\.com|openrouter\.ai/api|api\.openai\.com|generativelanguage\.googleapis\.com)'; then continue; fi
  echo "  [provider-url] $file:$line — $rest"
  violations=$((violations + 1))
done < "$tmpfile"

# Pattern 2: Anthropic SDK init without baseURL / base_url (TypeScript/JavaScript)
scan -nS --no-heading \
  -g '*.ts' -g '*.js' \
  "${COMMON_EXCLUDES[@]}" \
  'new Anthropic\(' \
  "$TARGET" 2>/dev/null > "$tmpfile" || true

while IFS=: read -r file line rest; do
  [[ -z "$file" ]] && continue
  if is_safe_file "$file"; then continue; fi
  if grep -q 'litellm-allowed' <<< "$rest"; then continue; fi
  if solo_en_comentario "$file" "$line" "$rest" 'new Anthropic\('; then continue; fi
  # Prose in docstrings/comments quotes the constructor in backticks, e.g.
  # ``new Anthropic({...})``. Not a call site.
  [[ "$rest" == *'`'* ]] && continue
  # If the same or adjacent 3 lines contain baseURL or LITELLM_BASE_URL, it's fine.
  context=$(awk -v l="$line" 'NR>=l && NR<=l+3' "$file" 2>/dev/null || true)
  if [[ "$context" == *baseURL* ]] || [[ "$context" == *LITELLM_BASE_URL* ]]; then continue; fi
  echo "  [anthropic-no-baseurl] $file:$line — $rest"
  violations=$((violations + 1))
done < "$tmpfile"

# Pattern 3: OpenAI SDK init without baseURL (TypeScript/JavaScript)
scan -nS --no-heading \
  -g '*.ts' -g '*.js' \
  "${COMMON_EXCLUDES[@]}" \
  'new OpenAI\(' \
  "$TARGET" 2>/dev/null > "$tmpfile" || true

while IFS=: read -r file line rest; do
  [[ -z "$file" ]] && continue
  if is_safe_file "$file"; then continue; fi
  if grep -q 'litellm-allowed' <<< "$rest"; then continue; fi
  if solo_en_comentario "$file" "$line" "$rest" 'new OpenAI\('; then continue; fi
  # Prose in docstrings/comments quotes the constructor in backticks, e.g.
  # ``anthropic.Anthropic(...)``. Not a call site.
  [[ "$rest" == *'`'* ]] && continue
  context=$(awk -v l="$line" 'NR>=l && NR<=l+3' "$file" 2>/dev/null || true)
  if [[ "$context" == *baseURL* ]] || [[ "$context" == *LITELLM_BASE_URL* ]]; then continue; fi
  echo "  [openai-no-baseurl] $file:$line — $rest"
  violations=$((violations + 1))
done < "$tmpfile"

# Pattern 4: Anthropic SDK init without base_url (Python)
scan -nS --no-heading \
  -g '*.py' \
  "${COMMON_EXCLUDES[@]}" \
  'anthropic\.Anthropic\(' \
  "$TARGET" 2>/dev/null > "$tmpfile" || true

while IFS=: read -r file line rest; do
  [[ -z "$file" ]] && continue
  if is_safe_file "$file"; then continue; fi
  if grep -q 'litellm-allowed' <<< "$rest"; then continue; fi
  if solo_en_comentario "$file" "$line" "$rest" 'anthropic\.Anthropic\('; then continue; fi
  # Prose in docstrings/comments quotes the constructor in backticks, e.g.
  # ``anthropic.Anthropic(...)``. Not a call site.
  [[ "$rest" == *'`'* ]] && continue
  context=$(awk -v l="$line" 'NR>=l && NR<=l+3' "$file" 2>/dev/null || true)
  if [[ "$context" == *base_url* ]] || [[ "$context" == *LITELLM_BASE_URL* ]]; then continue; fi
  echo "  [anthropic-py-no-base_url] $file:$line — $rest"
  violations=$((violations + 1))
done < "$tmpfile"

# Pattern 5: master key used for inference without preferring the agent's own
# virtual key. Routing through LiteLLM is not enough — LiteLLM attributes spend
# BY KEY, so master-key traffic lands in a bucket that can't be capped or billed
# to anyone. Every read of LITELLM_MASTER_KEY must be guarded by a
# LITELLM_API_KEY fallback on the same or an adjacent line.
#
# Admin endpoints (/global/spend/*, /key/*, /user/*) genuinely require the
# master key — a virtual key gets 401 there. Annotate those with
# `litellm-allowed: admin endpoint`.
# Only actual READS of the env var count. Log lines, error messages and prose
# that merely name the variable are not call sites and produced most of the
# noise when this rule was first written.
scan -nS --no-heading \
  -g '*.ts' -g '*.js' -g '*.mjs' -g '*.cjs' -g '*.py' -g '*.sh' \
  "${COMMON_EXCLUDES[@]}" \
  -e 'process\.env\.LITELLM_MASTER_KEY' \
  -e 'process\.env\[.LITELLM_MASTER_KEY.\]' \
  -e '(environ|source|env|config)\.get\(.LITELLM_MASTER_KEY.\)' \
  -e 'environ\[.LITELLM_MASTER_KEY.\]' \
  -e '\$\{?LITELLM_MASTER_KEY' \
  -e 'env\(\)\.LITELLM_MASTER_KEY' \
  -e '\benv\.LITELLM_MASTER_KEY' \
  -e '(cfg|conf|config|settings)\.LITELLM_MASTER_KEY' \
  "$TARGET" 2>/dev/null > "$tmpfile" || true

while IFS=: read -r file line rest; do
  [[ -z "$file" ]] && continue
  if is_safe_file "$file"; then continue; fi
  if grep -q 'litellm-allowed' <<< "$rest"; then continue; fi
  if solo_en_comentario "$file" "$line" "$rest" 'LITELLM_MASTER_KEY'; then continue; fi
  [[ "$rest" =~ ^[[:space:]]*(#|//|\*) ]] && continue
  # Admin endpoints (/global/spend/*, /key/*, /user/*) genuinely require the
  # master key — a virtual key gets 401 there. Detect them from the file's own
  # content instead of maintaining a filename allowlist that drifts.
  if grep -qE '/(global/spend|key/(generate|list|update|delete|info)|user/(new|info))' "$file" 2>/dev/null; then
    continue
  fi
  # A LITELLM_API_KEY nearby = proper fallback. The window covers a multi-line
  # `if (!X || !Y)` guard or an `||` chain split across lines.
  context=$(awk -v l="$line" 'NR>=l-4 && NR<=l+4' "$file" 2>/dev/null || true)
  if [[ "$context" == *LITELLM_API_KEY* ]]; then continue; fi
  echo "  [master-key-for-inference] $file:$line — $rest"
  violations=$((violations + 1))
done < "$tmpfile"

# Pattern 6 (N58): modelos por alias, nunca por ID raw. Un ID tipo
# claude-sonnet-4... en codigo de agente salta el alias de LiteLLM. Se ignoran
# tests y docs (.md no se escanea); la config de LiteLLM es yaml y tampoco.
scan -nS --no-heading \
  -g '*.ts' -g '*.js' -g '*.mjs' -g '*.cjs' -g '*.py' \
  "${COMMON_EXCLUDES[@]}" \
  -e 'claude-(opus|sonnet|haiku|fable)-[0-9]' \
  "$TARGET" 2>/dev/null > "$tmpfile" || true

while IFS=: read -r file line rest; do
  [[ -z "$file" ]] && continue
  if is_safe_file "$file"; then continue; fi
  if grep -q 'litellm-allowed' <<< "$rest"; then continue; fi
  if solo_en_comentario "$file" "$line" "$rest" 'claude-(opus|sonnet|haiku|fable)-[0-9]'; then continue; fi
  echo "  [raw-model-id] $file:$line — $rest"
  violations=$((violations + 1))
done < "$tmpfile"

echo ""
if [[ $violations -eq 0 ]]; then
  echo "✅ No LiteLLM bypasses found in $TARGET"
  exit 0
else
  echo "🔴 $violations potential LiteLLM bypass(es) found in $TARGET"
  echo "   See ~/.claude/rules/common/agent-creation.md"
  echo "   Annotate intentional non-inference sites with a 'litellm-allowed: <reason>' comment on the line to suppress."
  exit 1
fi
