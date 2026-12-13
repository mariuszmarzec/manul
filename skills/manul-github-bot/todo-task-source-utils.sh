#!/usr/bin/env bash
# Helpers shared by the independent local and remote Todo MCP source adapters.
# This is transport/normalization support, not a combined Todo adapter.

TODO_TASK_SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

# Standalone Todo source tests and helper invocations still need the same
# instance identity functions as the daemon. Production already loaded this
# canonical path library before entering the Todo adapter.
if ! declare -F manul_instance_display_name >/dev/null 2>&1 ||
   ! declare -F manul_instance_signature >/dev/null 2>&1; then
  source "$TODO_TASK_SOURCE_DIR/manul-paths.sh"
fi

todo_instance_trigger() {
  local name="${MANUL_INSTANCE_NAME:-manul}"
  [[ "$name" =~ ^[a-z][a-z0-9_]*$ ]] || name="manul"
  printf '/%s' "$name"
}

todo_source_trigger() {
  local source_json="$1" fallback
  fallback="$(todo_instance_trigger)"
  jq -r --arg fallback "$fallback" '.trigger // $fallback' <<<"$source_json"
}

todo_mcp_source_url() {
  jq -r '.url // empty' <<<"$1"
}

todo_mcp_source_token_env() {
  jq -r '.tokenEnv // empty' <<<"$1"
}

todo_mcp_source_repository() {
  jq -r '.repository // empty' <<<"$1"
}

todo_mcp_source_repositories() {
  jq -c '
    .repositories
    | if type == "array" then map(select(type == "string")) | unique else [] end
  ' <<<"$1"
}

todo_task_repository_catalog_path() {
  # An explicit override is authoritative (also used by isolated test fixtures).
  if [ -n "${TODO_TASK_REPOSITORY_CATALOG:-}" ]; then
    printf '%s\n' "$TODO_TASK_REPOSITORY_CATALOG"
    return 0
  fi

  # The curated project catalog is part of the canonical agent skills tree.
  # Keep skill discovery fixed to ~/.agents/skills in interactive and daemon
  # processes; no alternate checkout or bundled fallback is supported.
  printf '%s\n' "$HOME/.agents/skills/globalskills-repository/project-repositories.json"
}

# Resolve Todo task targets from the complete task tree. The global
# .repositories list is both the allowlist and the source of configured
# owner/repo names and short repository slugs; the catalog adds optional aliases.
todo_task_resolve_repository_static() {
  local source_json="$1" task_json="$2"
  local catalog_file description explicit_matches candidate_count repository method matched_alias
  local catalog_json="" catalog_valid=false matches_json match_json entry_json="" repositories_json canonical_repository skills_json="[]"
  local configured_matches_json direct_matches_json direct_match_count

  # Inspect the complete Todo tree: the repository may be named in any
  # root/child/grandchild description, not necessarily on the root.
  description="$(jq -r --arg trigger "$(todo_instance_trigger)" '
    def strip_trigger:
      gsub("(?m)^[[:space:]]*" + $trigger + "([[:space:]]+report)?([[:space:]]+|$)"; "");
    def task_descriptions:
      ((.description // "") | strip_trigger),
      (.subTasks[]? | task_descriptions);
    [task_descriptions] | join("\n")
  ' <<<"$task_json")" || return 2

  # The top-level .repositories list is the allowlist and also the source of
  # configured short names. "repo todo" selects mariuszmarzec/todo without
  # requiring a project-catalog alias.
  repositories_json="$(todo_mcp_source_repositories "$source_json")" || return 2
  configured_matches_json='[]'
  local configured_repository configured_owner configured_slug owner_pattern slug_pattern configured_method
  while IFS= read -r configured_repository; do
    [[ "$configured_repository" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || continue
    configured_owner="${configured_repository%%/*}"
    configured_slug="${configured_repository#*/}"
    # Repository path components are restricted above; escape their only ERE
    # metacharacter (dot) before constructing whole-token patterns.
    owner_pattern="${configured_owner//./\\.}"
    slug_pattern="${configured_slug//./\\.}"
    if grep -Eiq "(^|[^[:alnum:]_.-])${owner_pattern}/${slug_pattern}([.]git)?([^[:alnum:]_.-]|[.]([[:space:]]|$)|$)" <<<"$description"; then
      configured_method="explicit_repository_name"
      matched_alias=""
    elif grep -Eiq "(^|[^[:alnum:]_.-])(repo|repository)[[:space:]:=]+${slug_pattern}([^[:alnum:]_.-]|[.]([[:space:]]|$)|$)" <<<"$description"; then
      configured_method="configured_repository_slug"
      matched_alias="$configured_slug"
    else
      continue
    fi
    configured_matches_json="$(jq -cn \
      --argjson existing "$configured_matches_json" \
      --arg repository "$configured_repository" \
      --arg method "$configured_method" \
      --arg matchedAlias "$matched_alias" \
      '$existing + [{repository:$repository,method:$method,matchedAlias:$matchedAlias}]')" || return 2
  done < <(jq -r '.[]' <<<"$repositories_json")

  explicit_matches="$(
    grep -Eo 'https?://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+' <<<"$description" \
      | sed -E 's#^https?://github\.com/##; s#\.git$##' \
      | sort -u || true
  )"

  # URLs and configured names are stronger signals than catalog aliases.
  # Multiple different configured targets in one tree are rejected, never
  # resolved by occurrence order.
  direct_matches_json="$(jq -cn \
    --arg urls "$explicit_matches" \
    --argjson configured "$configured_matches_json" '
      ([
        $urls
        | split("\n")[]
        | select(length > 0)
        | {repository:., method:"explicit_github_url", matchedAlias:"", length:(length)}
      ] + $configured)
      | group_by(.repository)
      | map(
          sort_by(
            if .method == "explicit_github_url" then 0
            elif .method == "explicit_repository_name" then 1
            else 2 end
          )[0]
        )
    ')" || return 2
  direct_match_count="$(jq -r 'length' <<<"$direct_matches_json")" || return 2

  # Explicit GitHub URLs and owner/repo references are hard targets. Never
  # let the semantic resolver replace a target that the user named but which
  # the operator has not allowlisted.
  if ! jq -e --argjson allowed "$repositories_json" '
    all(.[]; (.repository | ascii_downcase) as $candidate
      | any($allowed[]; ascii_downcase == $candidate))
  ' <<<"$direct_matches_json" >/dev/null 2>&1; then
    local direct_candidates
    direct_candidates="$(jq -r '[.[].repository] | join(", ")' <<<"$direct_matches_json")"
    echo "an explicitly referenced repository is excluded by the global .repositories list: $direct_candidates" >&2
    return 1
  fi

  if [ "$direct_match_count" -gt 1 ]; then
    local candidates
    candidates="$(jq -r '[.[].repository] | join(", ")' <<<"$direct_matches_json")"
    echo "Todo task mentions multiple configured repositories; routing is ambiguous ($candidates)" >&2
    return 1
  fi

  # The project catalog is optional when the task names an allowlisted
  # repository directly. It is needed only for project aliases/skill metadata.
  catalog_file="$(todo_task_repository_catalog_path)"
  if [ -r "$catalog_file" ]; then
    catalog_json="$(cat "$catalog_file" 2>/dev/null || true)"
    if jq -e '.repositories | type == "array"' <<<"$catalog_json" >/dev/null 2>&1; then
      catalog_valid=true
    else
      catalog_json=""
    fi
  fi

  matches_json='[]'
  if [ "$catalog_valid" = "true" ]; then
    # Keep every matching alias, including overlapping aliases that may
    # refer to distinct repositories (for example "fiteo" and "fiteo app").
    # Multiple candidates are delegated to the semantic resolver for scope.
    matches_json="$(jq -c --arg description "$description" '
      def norm:
        ascii_downcase
        | gsub("[^a-z0-9]+"; " ")
        | gsub("^ +| +$"; "");
      ($description | norm) as $task_text
      | [
          .repositories[] as $repo
          | (($repo.aliases // []) + [(($repo.name // "") | split("/") | last)])[] as $alias
          | ($alias | norm) as $normalized_alias
          | select($normalized_alias != "")
          | select((" " + $task_text + " ") | contains(" " + $normalized_alias + " "))
          | {repository:$repo.name,alias:$alias,normalizedAlias:$normalized_alias,length:($normalized_alias|length)}
        ] as $all_matches
      | [
          $all_matches[] as $candidate
          | ($all_matches | map(
              select(
                .length > $candidate.length
                and ((" " + .normalizedAlias + " ") | contains(" " + $candidate.normalizedAlias + " "))
              )
            )) as $containing_aliases
          | (reduce ($containing_aliases | map(.normalizedAlias | gsub(" "; " +")))[] as $pattern ($task_text;
              gsub("(^| )" + $pattern + "($| )"; " ")
            )) as $without_longer_aliases
          | select(
              ($containing_aliases | length) == 0
              or ((" " + $without_longer_aliases + " ") | contains(" " + $candidate.normalizedAlias + " "))
            )
          | {repository:$candidate.repository,alias:$candidate.alias,length:$candidate.length}
        ]
      | unique_by(.repository)
    ' <<<"$catalog_json")" || return 2

    # A direct URL plus another project alias may be a coordinated change.
    # Let the semantic resolver distinguish write targets from dependencies.
    if [ "$direct_match_count" -eq 1 ]; then
      local direct_repository alias_other_count
      direct_repository="$(jq -r '.[0].repository' <<<"$direct_matches_json")"
      alias_other_count="$(jq --arg repo "$direct_repository" '
        [.[] | select((.repository | ascii_downcase) != ($repo | ascii_downcase))] | length
      ' <<<"$matches_json")" || return 2
      if [ "$alias_other_count" -gt 0 ]; then
        echo "Todo task contains a direct repository reference and another project alias; write-target scope requires semantic resolution" >&2
        return 1
      fi
    fi

    # An explicit "repo <nickname>" missing from the catalog/allowlist must
    # not be silently ignored (for example, "repo bff").
    local requested_slug slug_known
    while IFS= read -r requested_slug; do
      [ -n "$requested_slug" ] || continue
      # A complete owner/repo path is handled by direct matching above.
      # Do not reinterpret its owner component as a short repository slug.
      [[ "$requested_slug" == */* ]] && continue
      case "$requested_slug" in
        is|for|in|to|the|this|that|with|all|changes|change|code|project|repository|repo|pr|pull|request|branch|github) continue ;;
      esac
      slug_known="$(jq -r --arg slug "$requested_slug" --argjson allowed "$repositories_json" --argjson catalog "$catalog_json" '
        ([ $allowed[] | select((split("/") | last | ascii_downcase) == ($slug|ascii_downcase)) ] | length)
        + ([ $catalog.repositories[]? | select(any((.aliases // [])[]; ascii_downcase == ($slug|ascii_downcase))) ] | length)
      ' <<<"{}")" || return 2
      if [ "$slug_known" = "0" ]; then
        echo "Todo task contains an unmapped repository/project slug '$requested_slug'; semantic routing is required" >&2
        return 1
      fi
    done < <(grep -Eio '(repo|repository)[[:space:]:=]+[A-Za-z0-9_-]+([.][A-Za-z0-9_-]+)*(/[A-Za-z0-9_-]+([.][A-Za-z0-9_-]+)*)?' <<<"$description" | awk '{print $NF}' | tr '[:upper:]' '[:lower:]' | sort -u)
  fi

  if [ "$direct_match_count" -eq 1 ]; then
    match_json="$(jq -c '.[0]' <<<"$direct_matches_json")"
    repository="$(jq -r '.repository' <<<"$match_json")"
    method="$(jq -r '.method' <<<"$match_json")"
    matched_alias="$(jq -r '.matchedAlias // empty' <<<"$match_json")"
  else
    if [ "$catalog_valid" != "true" ]; then
      echo "project catalog is unavailable; alias routing is disabled and this task will be report-only" >&2
      return 3
    fi
    candidate_count="$(jq -r 'length' <<<"$matches_json")"
    if [ "$candidate_count" -eq 0 ]; then
      echo "no project alias matched and no configured repository name was present in the Todo task tree" >&2
      # No project reference remains the informational/report-only fallback.
      # Ambiguous and disallowed repository targets fail closed above/below.
      return 3
    fi
    if [ "$candidate_count" -gt 1 ]; then
      local candidates
      candidates="$(jq -r '[.[].repository] | join(", ")' <<<"$matches_json")"
      echo "Todo task matches multiple projects ($candidates); routing is ambiguous" >&2
      return 1
    fi
    match_json="$(jq -c '.[0]' <<<"$matches_json")"
    repository="$(jq -r '.repository' <<<"$match_json")"
    matched_alias="$(jq -r '.alias' <<<"$match_json")"
    method="catalog_alias"
  fi

  [[ "$repository" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || {
    echo "resolved repository has an invalid owner/name value" >&2
    return 2
  }

  if [ "$catalog_valid" = "true" ]; then
    entry_json="$(jq -c --arg repo "$repository" '
      [.repositories[] | select((.name | ascii_downcase) == ($repo | ascii_downcase))]
      | first // empty
    ' <<<"$catalog_json")" || return 2
  fi
  canonical_repository="$(jq -r '.name // empty' <<<"${entry_json:-}")"
  [ -n "$canonical_repository" ] || canonical_repository="$repository"

  if ! jq -e --arg repo "$canonical_repository" 'any(.[]; ascii_downcase == ($repo | ascii_downcase))' <<<"$repositories_json" >/dev/null 2>&1; then
    echo "repository $canonical_repository is excluded by the global .repositories list" >&2
    return 1
  fi

  if [ -n "$entry_json" ]; then
    skills_json="$(jq -c '.skills // [] | if type == "array" then map(select(type == "string")) else [] end' <<<"$entry_json")" || skills_json="[]"
  fi
  jq -cn \
    --arg repository "$canonical_repository" \
    --arg method "$method" \
    --arg matchedAlias "$matched_alias" \
    --argjson skills "$skills_json" \
    '{repository:$repository,repositories:[$repository],method:$method,matchedAlias:$matchedAlias,skills:$skills}'
}

# Deterministic matching is the fast path. If it cannot safely decide,
# run a one-shot intake through the configured default OpenCode agent. The
# prompt asks only for repository-name inference from the task, allowlist,
# project catalog and installed skills.
todo_task_resolve_repository() {
  local source_json="$1" task_json="$2" static_output static_rc agent_output agent_rc request_json source_type
  source_type="$(jq -r '.type // empty' <<<"$source_json")"

  # Decide whether a Todo task needs a repository before attempting exact-name
  # or catalog-alias matching. A conversational mention of "Manul" can itself
  # match a project alias (including one outside the allowlist); that must not
  # turn an ordinary question into a repository authorization failure.
  if [[ "$source_type" == "todo_local_mcp" || "$source_type" == "todo_remote_mcp" ]] &&
     declare -F todo_task_is_answer_request >/dev/null 2>&1 &&
     todo_task_is_answer_request "$task_json"; then
    echo "Todo task is an informational answer; no repository is required" >&2
    return 3
  fi

  static_output="$(todo_task_resolve_repository_static "$source_json" "$task_json" 2>&1)"
  static_rc=$?
  if [ "$static_rc" -eq 0 ]; then
    printf '%s\n' "$static_output"
    return 0
  fi

  # Explicitly named but disallowed GitHub repositories are authorization
  # errors, not ambiguities. Never let the model substitute another target.
  if [[ "$static_output" == *"excluded by"* ]]; then
    printf '%s\n' "$static_output" >&2
    return "$static_rc"
  fi

  if [ "$static_rc" -eq 1 ] || [ "$static_rc" -eq 3 ]; then
    request_json="$(jq -cn --argjson source "$source_json" --argjson task "$task_json" '{source:$source,task:$task}')" || return 2
    agent_output="$(printf '%s\n' "$request_json" | bash "$TODO_TASK_SOURCE_DIR/repository-resolver.sh" 2>&1)"
    agent_rc=$?
    if [ "$agent_rc" -eq 0 ] &&
       jq -e '.repositories | type == "array" and length > 0' <<<"$agent_output" >/dev/null 2>&1; then
      printf '%s\n' "$agent_output"
      return 0
    fi
    {
      [ -n "$static_output" ] && printf '%s\n' "$static_output"
      [ -n "$agent_output" ] && printf 'OpenCode repository resolver: %s\n' "$agent_output"
    } >&2
    return "$static_rc"
  fi

  printf '%s\n' "$static_output" >&2
  return "$static_rc"
}

todo_task_resolved_skill_context() {
  local resolution_json="$1" skill skill_file skills_dir
  # Mapped project skills have one canonical source and are never loaded from
  # a Manul checkout, runtime directory, or alternate host path.
  skills_dir="$HOME/.agents/skills"
  while IFS= read -r skill; do
    [[ "$skill" =~ ^[a-z0-9][a-z0-9-]*$ ]] || continue
    skill_file="$skills_dir/$skill/SKILL.md"
    [ -r "$skill_file" ] || {
      echo "project skill context is unavailable: $skill" >&2
      continue
    }
    printf '\n## Project skill context: %s\n\n' "$skill"
    cat "$skill_file"
    printf '\n'
  done < <(jq -r '.skills[]? // empty' <<<"$resolution_json")
}

todo_mcp_source_call() {
  local source_json="$1" source_type="$2" tool="$3" arguments="$4"
  local url token_env
  url="$(todo_mcp_source_url "$source_json")"
  [ -n "$url" ] || {
    echo "todo-mcp: source URL is missing" >&2
    return 2
  }
  local -a token_args=()
  if [ "$source_type" = "todo_remote_mcp" ]; then
    token_env="$(todo_mcp_source_token_env "$source_json")"
    [ -n "$token_env" ] || {
      echo "todo-mcp: remote source tokenEnv is missing" >&2
      return 2
    }
    token_args=(--token-env "$token_env")
  elif [ "$source_type" != "todo_local_mcp" ]; then
    echo "todo-mcp: unsupported source type: $source_type" >&2
    return 2
  fi
  local client="${TODO_MCP_CLIENT:-$TODO_TASK_SOURCE_DIR/todo-mcp-client.py}"
  if [ ! -r "$client" ] || ! command -v python3 >/dev/null 2>&1; then
    echo "ERROR: todo-mcp: standalone Todo MCP client is missing or Python 3 is unavailable ($client)" >&2
    return 2
  fi
  python3 "$client" \
    --url "$url" "${token_args[@]}" --tool "$tool" --arguments "$arguments"
}

todo_mcp_source_list_tasks() {
  local source_json="$1" source_type="$2"
  case "$source_type" in
    todo_local_mcp)
      todo_mcp_source_call "$source_json" todo_local_mcp list_tasks '{}' ;;
    todo_remote_mcp)
      todo_mcp_source_call "$source_json" todo_remote_mcp todo_list_tasks '{}' ;;
    *)
      echo "todo-mcp: unsupported source type: $source_type" >&2
      return 2 ;;
  esac
}

todo_task_id_from_source_id() {
  local source_id="$1"
  printf '%s' "${source_id%%@*}"
}

todo_task_version_from_source_id() {
  local source_id="$1"
  [[ "$source_id" == *@* ]] || return 1
  printf '%s' "${source_id#*@}"
}

todo_task_find_root() {
  local tasks_json="$1" task_id="$2"
  [[ "$task_id" =~ ^[0-9]+$ ]] || return 1
  jq -ce --argjson id "$task_id" \
    '[.[] | select(.id == $id)] | first // empty' <<<"$tasks_json"
}

todo_task_fingerprint_raw() {
  jq -cS '
    def stable:
      {
        id,
        description,
        parentTaskId,
        priority,
        scheduler,
        shares:((.shares // []) | sort_by(.userId, .permission)),
        subTasks:([.subTasks[]? | stable] | sort_by([-(.priority // 0), .id]))
      };
    stable
  ' <<<"$1" | sha256sum | awk '{print substr($1, 1, 16)}'
}

# Ignore only one source-version-bound Manul report child whose marker and
# payload digest verify. A changed result or any user-owned subtask remains in
# the structural fingerprint and makes the source stale.
todo_task_strip_verified_generated_update() {
  local task_json="$1" root_id parsed candidate_record candidate_json candidate_source expected_version instance_upper
  local verified_count=0 verified_candidate=""
  instance_upper="$(printf '%s' "${MANUL_INSTANCE_NAME:-manul}" | tr '[:lower:]' '[:upper:]')"
  [[ "$instance_upper" =~ ^[A-Z][A-Z0-9_]*$ ]] || instance_upper="MANUL"
  root_id="$(jq -r '.id // empty' <<<"$task_json")"
  [[ "$root_id" =~ ^[0-9]+$ ]] || { printf '%s\n' "$task_json"; return 0; }
  parsed="$(python3 -c '
import base64, hashlib, json, re, sys
root_id = int(sys.argv[1])
instance_upper = sys.argv[2]
root = json.load(sys.stdin)
valid_positions = []
valid_sources = []
marker_names = sorted({instance_upper, "MANUL"})
marker_name_pattern = "(?:" + "|".join(re.escape(name) for name in marker_names) + ")"
report_marker_pattern = re.compile(
    r"<!-- " + marker_name_pattern + r"_REPORT_RESULT:v1;root=([0-9]+);source=([0-9]+@[0-9a-f]{16});"
    r"sha256=([0-9a-f]{64})(?:;answerSha256=([0-9a-f]{64});"
    r"answerBase64=([A-Za-z0-9+/]*={0,2}))? -->"
)
update_marker_pattern = re.compile(
    r"<!-- " + marker_name_pattern + r"_TASK_UPDATE:v1;root=([0-9]+);source=([0-9]+@[0-9a-f]{16});"
    r"status=(?:needs_input|failed|answered|completed);sha256=([0-9a-f]{64}) -->"
)
for index, child in enumerate(root.get("subTasks") or []):
    description = child.get("description")
    if not isinstance(description, str):
        continue
    lines = description.splitlines()
    marker_positions = [
        position for position, line in enumerate(lines)
        if any(line.startswith(f"<!-- {name}_{kind}:v1;")
               for name in marker_names
               for kind in ("REPORT_RESULT", "TASK_UPDATE"))
    ]
    if len(marker_positions) != 1:
        continue
    marker_position = marker_positions[0]
    marker = lines[marker_position]
    report_match = report_marker_pattern.fullmatch(marker)
    update_match = update_marker_pattern.fullmatch(marker)
    match = report_match or update_match
    if not match or int(match.group(1)) != root_id:
        continue
    if marker_position == 0 and report_match and "\n" in description:
        payload = description.partition("\n")[2]
    elif marker_position == len(lines) - 1 and "\n" in description:
        payload = description.rsplit("\n", 1)[0]
    else:
        continue
    if child.get("parentTaskId") != root_id or child.get("subTasks"):
        continue
    if hashlib.sha256(payload.encode("utf-8")).hexdigest() != match.group(3):
        continue
    if report_match and match.group(4) is not None:
        try:
            raw_answer = base64.b64decode(match.group(5), validate=True)
            raw_answer.decode("utf-8")
        except (ValueError, UnicodeDecodeError):
            continue
        if hashlib.sha256(raw_answer).hexdigest() != match.group(4):
            continue
    valid_positions.append(index)
    valid_sources.append(match.group(2))
if valid_positions:
    candidate = dict(root)
    candidate["subTasks"] = [
        item for position, item in enumerate(root.get("subTasks") or [])
        if position not in set(valid_positions)
    ]
    print(json.dumps([{"task": candidate, "sourceIds": valid_sources}], separators=(",", ":")))
else:
    print("[]")
' "$root_id" "$instance_upper" <<<"$task_json")" || { printf '%s\n' "$task_json"; return 0; }

  # Test each individually valid output record against the source tree that
  # remains when only that record is removed. This keeps historical Manul
  # reports in the user's task tree while excluding exactly the record bound
  # to the current source version. Ambiguous matches fail closed.
  while IFS= read -r candidate_record; do
    candidate_json="$(jq -c '.task' <<<"$candidate_record")"
    expected_version="$(todo_task_fingerprint_raw "$candidate_json")" || continue
    if jq -e --arg sourceId "${root_id}@${expected_version}" '.sourceIds | index($sourceId) != null' <<<"$candidate_record" >/dev/null 2>&1; then
      verified_count=$((verified_count + 1))
      verified_candidate="$candidate_json"
    fi
  done < <(jq -c '.[]' <<<"$parsed")

  if [ "$verified_count" -eq 1 ]; then
    printf '%s\n' "$verified_candidate"
  else
    printf '%s\n' "$task_json"
  fi
}

todo_task_fingerprint() {
  local stable_task
  stable_task="$(todo_task_strip_verified_generated_update "$1")" || return 1
  todo_task_fingerprint_raw "$stable_task"
}

# Provider/database-aware routing deduplication. Todo IDs include a
# structural fingerprint, so edits create a new source identity. Jira issues
# use the upstream updatedAt value and a short retry window for unresolved work.
todo_task_source_already_known() {
  local source_type="$1" source_id="$2"
  local db="${DB:-${MANUL_DB:-$HOME/.manul/state/manul.db}}" safe_type safe_id found
  [ -n "$source_type" ] && [ -n "$source_id" ] && [ -f "$db" ] || return 1
  safe_type="$(printf '%s' "$source_type" | sed "s/'/''/g")"
  safe_id="$(printf '%s' "$source_id" | sed "s/'/''/g")"
  found="$(sqlite3 "$db" "SELECT 1 FROM processed_comments WHERE taskSourceType='$safe_type' AND taskSourceId='$safe_id' LIMIT 1;" 2>/dev/null)" || return 1
  [ "$found" = "1" ]
}

todo_task_routing_attempt_recently() {
  local source_type="$1" source_id="$2" source_updated_at="$3" ttl_seconds="${4:-300}"
  local db="${DB:-${MANUL_DB:-$HOME/.manul/state/manul.db}}" safe_type safe_id safe_updated found
  [ -n "$source_type" ] && [ -n "$source_id" ] && [ -f "$db" ] || return 1
  [[ "$ttl_seconds" =~ ^[1-9][0-9]*$ ]] || ttl_seconds=300
  safe_type="$(printf '%s' "$source_type" | sed "s/'/''/g")"
  safe_id="$(printf '%s' "$source_id" | sed "s/'/''/g")"
  safe_updated="$(printf '%s' "$source_updated_at" | sed "s/'/''/g")"
  sqlite3 "$db" "
    CREATE TABLE IF NOT EXISTS repository_resolution_attempts (
      taskSourceType TEXT NOT NULL,
      taskSourceId TEXT NOT NULL,
      taskSourceUpdatedAt TEXT NOT NULL DEFAULT '',
      attemptedAt TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY(taskSourceType, taskSourceId, taskSourceUpdatedAt)
    );
  " >/dev/null 2>&1 || return 1
  found="$(sqlite3 "$db" "
    SELECT 1 FROM repository_resolution_attempts
    WHERE taskSourceType='$safe_type'
      AND taskSourceId='$safe_id'
      AND taskSourceUpdatedAt='$safe_updated'
      AND (julianday('now') - julianday(attemptedAt)) * 86400 < $ttl_seconds
    LIMIT 1;
  " 2>/dev/null)" || return 1
  [ "$found" = "1" ]
}

todo_task_record_routing_attempt() {
  local source_type="$1" source_id="$2" source_updated_at="$3"
  local db="${DB:-${MANUL_DB:-$HOME/.manul/state/manul.db}}" safe_type safe_id safe_updated
  [ -n "$source_type" ] && [ -n "$source_id" ] && [ -f "$db" ] || return 1
  safe_type="$(printf '%s' "$source_type" | sed "s/'/''/g")"
  safe_id="$(printf '%s' "$source_id" | sed "s/'/''/g")"
  safe_updated="$(printf '%s' "$source_updated_at" | sed "s/'/''/g")"
  sqlite3 "$db" "
    CREATE TABLE IF NOT EXISTS repository_resolution_attempts (
      taskSourceType TEXT NOT NULL,
      taskSourceId TEXT NOT NULL,
      taskSourceUpdatedAt TEXT NOT NULL DEFAULT '',
      attemptedAt TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY(taskSourceType, taskSourceId, taskSourceUpdatedAt)
    );
    INSERT INTO repository_resolution_attempts(taskSourceType,taskSourceId,taskSourceUpdatedAt,attemptedAt)
    VALUES('$safe_type','$safe_id','$safe_updated',CURRENT_TIMESTAMP)
    ON CONFLICT(taskSourceType,taskSourceId,taskSourceUpdatedAt)
    DO UPDATE SET attemptedAt=CURRENT_TIMESTAMP;
  " >/dev/null 2>&1
}

todo_task_has_verified_generated_update() {
  local raw_fingerprint stable_fingerprint
  raw_fingerprint="$(todo_task_fingerprint_raw "$1")" || return 1
  stable_fingerprint="$(todo_task_fingerprint "$1")" || return 1
  [ "$raw_fingerprint" != "$stable_fingerprint" ]
}

todo_task_ids_json() {
  jq -c '
    def ids:
      [.id] + ([.subTasks[]? | ids] | add // []);
    ids
  ' <<<"$1"
}

todo_task_steps_json() {
  local task_json="$1" source_id="${2:-}"
  if [ -n "$source_id" ]; then
    task_json="$(todo_task_strip_verified_generated_update "$task_json")" || return 1
  fi
  jq -c --arg trigger "$(todo_instance_trigger)" '
    def descendants($depth):
      . as $task
      | [{id:$task.id, description:(($task.description // "") | sub("^[[:space:]]*" + $trigger + "([[:space:]]+report)?([[:space:]]+|$)"; "") | gsub("\\n[[:space:]]*" + $trigger + "([[:space:]]+report)?([[:space:]]+|$)"; "\n")), isToDo:(if ($task | has("isToDo")) then $task.isToDo else true end), depth:$depth}]
        + ([ $task.subTasks[]? | descendants($depth + 1) ] | add // []);
    [.subTasks[]? | descendants(0)] | add // []
  ' <<<"$task_json"
}

todo_strip_manul_trigger() {
  local trigger
  trigger="$(todo_instance_trigger)"
  awk -v trigger="$trigger" '
    BEGIN {
      command = "^[[:space:]]*" trigger
      report = command "[[:space:]]+report([[:space:]]|$)"
      team = command "[[:space:]]+team([[:space:]]|$)"
      plain = command "([[:space:]]|$)"
      strip = "^[[:space:]]*/[^[:space:]]+[[:space:]]+[^[:space:]]+([[:space:]]+|$)"
    }
    {
      if (!found && $0 ~ report) {
        sub(command "[[:space:]]+report([[:space:]]+|$)", "")
        found = 1
      } else if (!found && tolower($0) ~ team) {
        sub(strip, "")
        found = 1
      } else if (!found && $0 ~ plain) {
        sub(plain, "")
        found = 1
      }
      print
    }
  ' <<<"$1"
}

# Route clear natural-language questions to the dedicated read-only answer path.
# Repository investigation and delivery requests must go through repository
# resolution even when phrased as questions; they must never be downgraded to
# an informational answer just because the description contains a question mark.
todo_task_is_answer_request() {
  local task_json="$1" description
  # /manul team is an explicit repository-backed orchestration request, never
  # an informational answer, even when its goal is phrased as a question.
  if jq -e --arg trigger "$(todo_instance_trigger)" '
    def nodes: ., (.subTasks[]? | nodes);
    any([nodes | (.description // "")][];
      test("(?m)^[[:space:]]*" + $trigger + "[[:space:]]+team([[:space:]]|$)"; "i"))
  ' <<<"$task_json" >/dev/null 2>&1; then
    return 1
  fi
  description="$(jq -r --arg trigger "$(todo_instance_trigger)" '
    def strip_trigger:
      gsub("(?m)^[[:space:]]*" + $trigger + "([[:space:]]+report)?([[:space:]]+|$)"; "");
    def task_descriptions:
      ((.description // "") | strip_trigger),
      (.subTasks[]? | task_descriptions);
    [task_descriptions] | join("\n")
  ' <<<"$task_json")" || return 1
  [ -n "$(printf '%s' "$description" | tr -d '[:space:]')" ] || return 1

  # Explicit repository identifiers keep a question repository-scoped. This
  # prevents the answer fast path from bypassing the global allowlist when a
  # user names a GitHub URL, owner/repo, or a configured short repo name.
  if grep -Eiq 'https?://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+|(^|[^[:alnum:]_.-])[A-Za-z][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+([^[:alnum:]_.-]|$)' <<<"$description"; then
    return 1
  fi
  local requested_repo
  while IFS= read -r requested_repo; do
    [ -n "$requested_repo" ] || continue
    case "$requested_repo" in
      is|are|am|was|were|be|being|been|for|in|to|of|this|that|the|a|an|my|our|your|which|what|why|how|should|could|would|can|do|does|did|need|needed|use|used|please|with|on|about|available|required|necessary|any|all|one|another|now|not)
        continue
        ;;
    esac
    return 1
  done < <(grep -Eo '(repo|repository)[[:space:]:=]+[A-Za-z0-9_-]+([.][A-Za-z0-9_-]+)*(/[A-Za-z0-9_-]+([.][A-Za-z0-9_-]+)*)?' <<<"$description" | awk '{print tolower($NF)}' | sort -u)

  # Explicit implementation, investigation, verification and delivery requests
  # must never be downgraded to informational answers, even when phrased as
  # questions (for example: "/manul sprawdź dlaczego test nie przechodzi?").
  if grep -Eiq '(^|[^[:alnum:]_])(implement|implementing|fix|fixes|create|add|modify|update|refactor|deploy|merge|commit|investigate|investigation|diagnose|diagnosis|inspect|review|verify|verification|audit|debug|check|trace|reproduce|analy[sz]e|open[[:space:]]+a?[[:space:]]*(pull[[:space:]]+request|pr)|zaimplementuj|implementuj|napraw|dodaj|utw[oó]rz|zmie[nń]|popraw|zrefaktoryzuj|wdro[zż]|scal|merguj|zmergeuj|zbadaj|zdiagnozuj|przeanalizuj|sprawd[zź]|zweryfikuj|przejrzyj|zdebuguj|odtw[oó]rz|napisz[[:space:]]+kod|zmie[nń][[:space:]]+plik)([^[:alnum:]_]|$)' <<<"$description"; then
    return 1
  fi

  # Require a question/explanation cue; arbitrary un-routed work remains blocked.
  grep -Eiq '(^|[[:space:][:punct:]])(what|what.s|which|who|when|where|why|how|is|are|am|can|could|do|does|did|will|would|should|has|have|explain|describe|summari[sz]e|tell[[:space:]]+me|jaki|jaka|jakie|jak|co|kiedy|gdzie|dlaczego|czy|kto|ile|kt[oó]ry|kt[oó]ra|kt[oó]re|wyja[sś]nij|wyt[lł]umacz|opisz|stre[sś][cć]|podsumuj|powiedz|podaj|daj[[:space:]]+zna[cć]|sprawd[zź])([[:space:][:punct:]]|$)|[?？]' <<<"$description"
}

todo_strip_priority_directives() {
  # Priority is queue metadata, not agent-facing task text. Strip valid and
  # malformed directive tokens after the source parser has validated them.
  sed -E 's/(^|[[:space:]])priority=[^[:space:]]+/ /g' <<<"$1"
}

todo_task_priority() {
  # A Todo root may carry its /manul command on any descendant. Treat a
  # priority directive anywhere in that task tree as the root queue priority.
  # Conflicting or out-of-range directives fail closed instead of silently
  # dispatching at normal priority.
  jq -er '
    def nodes: ., (.subTasks[]? | nodes);
    [nodes | (.description // "")
      | scan("(^|[[:space:]])priority=([^[:space:]]+)")
      | .[1]] as $values
    | if ($values | length) == 0 then 3
      elif (all($values[]; test("^[1-5]$")) and ($values | unique | length) == 1)
      then ($values[0] | tonumber)
      else error("Todo task has an invalid or conflicting priority directive (expected one priority=1..5)")
      end
  ' <<<"$1" || return 1
}

todo_task_prompt() {
  local task_json="$1" source_id="${2:-}" execution_kind="${3:-repository}"
  local prompt_text steps_json steps_markdown description task_id answer_current_date instance_display_name
  instance_display_name="$(manul_instance_display_name)"
  description="$(jq -r '.description // ""' <<<"$task_json")"
  task_id="$(jq -r '.id // "unknown"' <<<"$task_json")"
  prompt_text="$(todo_strip_priority_directives "$(todo_strip_manul_trigger "$description")" | sed -E 's#<!-- MANUL_MONITOR_CONTEXT:v1:[a-z0-9][a-z0-9-]{0,62}:[A-Za-z0-9_-]{32,64} -->##g')"
  steps_json="$(todo_task_steps_json "$task_json" "$source_id")"
  steps_markdown="$(jq -r '
    to_entries[]
    | .key as $index
    | .value as $step
    | (([range(0; ($step.depth // 0)) | "  "] | join(""))
       + (($index + 1 | tostring) + ". ")
       + (if $step.isToDo then "[TODO] " else "[DONE] " end)
       + ($step.description // ""))
  ' <<<"$steps_json")"
  steps_markdown="$(todo_strip_priority_directives "$steps_markdown" | sed -E 's#<!-- MANUL_MONITOR_CONTEXT:v1:[a-z0-9][a-z0-9-]{0,62}:[A-Za-z0-9_-]{32,64} -->##g')"

  {
    printf '## Todo task\n\n'
    printf '**Todo task ID:** %s\n\n' "$task_id"
    if [ -n "$prompt_text" ]; then
      printf '%s\n' "$prompt_text"
    else
      printf '%s\n' "${description:-Complete the Todo task.}"
    fi
    if [ -n "$steps_markdown" ]; then
      printf '\n## Ordered subtask steps\n\n%s\n' "$steps_markdown"
      printf '\nExecute pending subtask steps in their exact order. Preserve the existing order; nested subtasks follow their parent step immediately. Steps marked [DONE] are context and must not be repeated.\n'
    fi
    if [ "$execution_kind" = "answer" ]; then
      answer_current_date="$(TZ=Europe/Warsaw LC_ALL=C date '+%A, %Y-%m-%d %H:%M %Z' 2>/dev/null || date '+%A, %Y-%m-%d %H:%M %Z')"
      printf '\n## Direct answer task\n\n'
      printf 'This is a normal informational answer, not repository implementation and not a report-only task.\n'
      printf 'No repository is assigned or needed. Answer the user directly and clearly in the same language as the request. Do not ask for a repository merely because none was supplied.\n'
      printf 'The current date and time in the user timezone (Europe/Warsaw) is: %s. Use this exact date when answering questions such as the current weekday; do not infer today from model training data.\n' "$answer_current_date"
      printf 'When OpenCode is selected, the full configured OpenCode toolset and MCP servers are available, including shell, filesystem, skills, GitHub and MCP tools. Use the tools needed to answer accurately and load relevant skills. Do not create code, branches, commits, PRs, or mutate unrelated task state.\n'
      printf 'Do not create code, branches, commits, or PRs. Do not emit TASK_NEEDS_USER just because there is no repository. When the answer is complete, emit TASK_DONE on a standalone final line and put no prose after it.\n'
    else
      printf '\nTreat this as repository-backed work. Investigate the assigned repository and complete the requested change or analysis there. Create a branch and PR when repository files change; a genuinely read-only answer may finish without a PR.\n'
      printf 'If the repository or other material input is missing, inspect the full task tree and repository context first, then emit TASK_NEEDS_USER_BEGIN/END with a concise summary of what you checked and the exact information needed. %s will save this as an open subtask under the root task. Do not guess a repository or switch execution modes.\n' "$instance_display_name"
      printf 'After verified delivery, %s will mark the root task and its subtasks done. Do not change Todo task completion state yourself.\n' "$instance_display_name"
    fi
  }
}
todo_task_monitor_context_id() {
  local task_json="$1" output trigger
  # The common case has no marker; avoid spawning Python for ordinary Todo tasks.
  # Marker text, including malformed markers, is always validated and fails closed.
  [[ "$task_json" == *"MANUL_MONITOR_CONTEXT"* ]] || return 0
  command -v python3 >/dev/null 2>&1 || {
    echo "Todo monitor context requires python3; refusing to queue an unvalidated workspace reference" >&2
    return 1
  }
  trigger="$(todo_instance_trigger)"
  output="$(printf '%s\n' "$task_json" | python3 "$TODO_TASK_SOURCE_DIR/manul-monitor.py" context-id --trigger "$trigger" --json)" || return 1
  jq -er '.monitorId // ""' <<<"$output"
}

todo_task_to_source_json() {
  local task_json="$1" source_type="$2" resolution_json="${3-}"
  local repository execution_kind task_id fingerprint source_id source_url title body prompt ids created updated matched_alias project_skill_context resolution_method action target_repositories_json target_repository_count target_repository instance_trigger monitor_id priority
  [ -n "$resolution_json" ] || resolution_json='{}'
  repository="$(jq -r '.repository // empty' <<<"$resolution_json")"
  execution_kind="$(jq -r '.executionKind // "repository"' <<<"$resolution_json")"
  if [ "$execution_kind" = "repository" ] && [ -z "$repository" ]; then
    echo "Todo implementation task cannot be queued without an allowlisted repository" >&2
    return 1
  fi
  if [ "$execution_kind" = "answer" ] && [ -n "$repository" ]; then
    echo "Todo answer tasks must not be assigned a repository" >&2
    return 1
  fi
  case "$execution_kind" in repository|answer) ;; *) return 2 ;; esac
  task_id="$(jq -r '.id // empty' <<<"$task_json")"
  [[ "$task_id" =~ ^[0-9]+$ ]] || return 1
  priority="$(todo_task_priority "$task_json")" || return 1
  monitor_id="$(todo_task_monitor_context_id "$task_json")" || return 1
  fingerprint="$(todo_task_fingerprint "$task_json")" || return 1
  source_id="${task_id}@${fingerprint}"
  case "$source_type" in
    todo_local_mcp) source_url="todo-local://task/${source_id}" ;;
    todo_remote_mcp) source_url="fiteo-todo://task/${source_id}" ;;
    *) return 2 ;;
  esac
  title="$(jq -r '.description // "Todo task"' <<<"$task_json" | sed -E 's#<!-- MANUL_MONITOR_CONTEXT:v1:[a-z0-9][a-z0-9-]{0,62}:[A-Za-z0-9_-]{32,64} -->##g')"
  title="$(todo_strip_priority_directives "$title" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
  body="$title"
  prompt="$(todo_task_prompt "$task_json" "$source_id" "$execution_kind")"
  instance_trigger="$(todo_instance_trigger)"
  action="IMPLEMENT"
  local trigger_action
  trigger_action="$(jq -r --arg trigger "$(todo_instance_trigger)" '
    def nodes: ., (.subTasks[]? | nodes);
    [nodes | (.description // "") | split("\n")[]
      | select(test("^[[:space:]]*" + $trigger + "[[:space:]]+[^[:space:]]+"; "i"))][0] // ""
  ' <<<"$task_json" | awk '{print tolower($2)}')"
  case "$trigger_action" in
    team) action="TEAM" ;;
    verify|investigate) action="VERIFY" ;;
    review-fix) action="REVIEW_FIX" ;;
  esac
  target_repositories_json="$(jq -c --arg repository "$repository" '
    if (.repositories | type == "array" and length > 0)
    then (.repositories | map(select(type == "string")) | unique)
    else [$repository]
    end
  ' <<<"$resolution_json")" || return 2
  target_repository_count="$(jq 'length' <<<"$target_repositories_json")" || return 2
  if [ "$target_repository_count" -gt 1 ]; then action="TEAM"; fi
  if [ "$execution_kind" = "answer" ]; then
    action="ANSWER"
  else
    resolution_method="$(jq -r '.method // "unknown"' <<<"$resolution_json")"
    prompt+=$'\n\n## Repository routing\n\n'
    if [ "$target_repository_count" -eq 1 ]; then
      prompt+="Target repository: $repository"
    else
      prompt+="All required write-target repositories (each must receive its own separate PR):"
      while IFS= read -r target_repository; do
        [ -n "$target_repository" ] && prompt+=$'\n- '"$target_repository"
      done < <(jq -r '.[]' <<<"$target_repositories_json")
      prompt+=$'\n\n'
      prompt+="**Mandatory multi-repository execution:** "+instance_display_name+" has automatically selected its existing TEAM workflow. The first target ($repository) is owned by this parent task: implement it in the assigned primary checkout and deliver a verified PR for that repository. Do not create a duplicate child task for the primary target. For every remaining target, create exactly one independent TOP-LEVEL tracker task, each with its exact owner/repo, a bounded implementation request, acceptance criteria, stable work-item marker, and a "+instance_trigger+" run trigger. Each additional child must receive its own workspace and deliver a separate verified branch and PR. Do not put these tasks under the parent as nested Todo subtasks: they must be independent root tasks. Preserve dependencies and coordinate cross-repository API contracts. Wait for all additional children, independently verify every child PR and its CI/review evidence, and include the primary repository PR plus all child PR links in the final report. Do not silently omit or combine targets. Use the canonical team-workflow skill."
    fi
    prompt+=$'\nResolution method: '
    prompt+="$resolution_method"
    matched_alias="$(jq -r '.matchedAlias // empty' <<<"$resolution_json")"
    if [ -n "$matched_alias" ]; then
      prompt+=$'\nMatched project alias: '
      prompt+="$matched_alias"
    fi
    if [ "$target_repository_count" -gt 1 ]; then
      prompt+=$'\nResolver reason: '
      prompt+="$(jq -r '.reason // empty' <<<"$resolution_json")"
    fi
    project_skill_context="$(todo_task_resolved_skill_context "$resolution_json")"
    if [ -n "$project_skill_context" ]; then
      prompt+=$'\n\n## Relevant project skills (included below)\n\n'
      prompt+="$project_skill_context"
    fi
  fi
  ids="$(todo_task_ids_json "$task_json")"
  created="$(jq -r '.addedTime // ""' <<<"$task_json")"
  updated="$(jq -r '.modifiedTime // .addedTime // ""' <<<"$task_json")"
  jq -cn \
    --arg type "$source_type" \
    --arg sourceId "$source_id" \
    --arg sourceUrl "$source_url" \
    --arg title "$title" \
    --arg body "$body" \
    --arg prompt "$prompt" \
    --arg action "$action" \
    --arg created "$created" \
    --arg updated "$updated" \
    --arg repository "$repository" \
    --arg executionKind "$execution_kind" \
    --argjson resolution "$resolution_json" \
    --argjson taskId "$task_id" \
    --argjson stepIds "$ids" \
    --argjson priority "$priority" \
    --arg monitorId "$monitor_id" \
    '{
      taskSourceType:$type,
      taskSourceId:$sourceId,
      taskSourceUrl:$sourceUrl,
      title:$title,
      body:$body,
      prompt:$prompt,
      action:$action,
      priority:$priority,
      createdAt:$created,
      updatedAt:$updated,
      state:"OPEN",
      metadata:({
        issueNumber:0,
        todoTaskId:$taskId,
        stepIds:$stepIds
      } + (if $repository != "" then {
            repository:$repository,
            repositories:($resolution.repositories // [$repository]),
            repositoryResolution:$resolution
          } else {repositoryResolution:$resolution} end)),
      execution:({kind:$executionKind} + (if $monitorId != "" then {monitorId:$monitorId} else {} end))
    }'
}
todo_task_is_active() {
  jq -e '(.isToDo // false) == true and (.scheduler == null)' <<<"$1" >/dev/null 2>&1
}

todo_task_tree_is_done() {
  jq -e '
    def tasks: [.] + ([.subTasks[]? | tasks] | add // []);
    all(tasks[]; .isToDo == false)
  ' <<<"$1" >/dev/null 2>&1
}

todo_task_has_local_trigger() {
  local task_json="$1" trigger="${2:-/manul}"
  jq -e --arg trigger "$trigger" '
    def triggered:
      ((.description // "") | split("\n") | any(.[];
        (sub("^[ \t]*"; "") as $line
         | ($line == $trigger)
           or ($line | startswith($trigger + " "))
           or ($line | startswith($trigger + "\t")))))
      or any(.subTasks[]?; triggered);
    triggered
  ' <<<"$task_json" >/dev/null 2>&1
}

# A remote task is only actionable when the command is present anywhere in
# its task tree. Sharing alone grants visibility, never execution permission.
todo_task_has_remote_trigger() {
  local task_json="$1" trigger="${2:-/manul}"
  jq -e --arg trigger "$trigger" '
    def triggered:
      ((.description // "") | split("\n") | any(.[];
        (sub("^[ \t]*"; "") as $line
         | ($line == $trigger)
           or ($line | startswith($trigger + " "))
           or ($line | startswith($trigger + "\t")))))
      or any(.subTasks[]?; triggered);
    triggered
  ' <<<"$task_json" >/dev/null 2>&1
}

todo_task_has_remote_share() {
  local task_json="$1" user_id="$2"
  [[ "$user_id" =~ ^[0-9]+$ ]] || return 1
  jq -e --arg userId "$user_id" '
    any(.shares[]?;
      ((.userId | tostring) == $userId)
      and .permission == "EDITOR_AND_VIEWER"
    )
  ' <<<"$task_json" >/dev/null 2>&1
}

todo_task_still_current() {
  local source_json="$1" source_type="$2" source_id="$3"
  local task_id expected_version tasks_json task_json actual_version
  task_id="$(todo_task_id_from_source_id "$source_id")"
  expected_version="$(todo_task_version_from_source_id "$source_id")" || return 1
  tasks_json="$(todo_mcp_source_list_tasks "$source_json" "$source_type")" || return 2
  task_json="$(todo_task_find_root "$tasks_json" "$task_id")" || return 1
  case "$source_type" in
    todo_local_mcp)
      todo_task_has_local_trigger "$task_json" "$(todo_source_trigger "$source_json")" || return 1 ;;
    todo_remote_mcp)
      local manul_user_id
      manul_user_id="$(jq -r '.manulUserId // empty' <<<"$source_json")"
      todo_task_has_remote_share "$task_json" "$manul_user_id" || return 1
      todo_task_has_remote_trigger "$task_json" "$(todo_source_trigger "$source_json")" || return 1 ;;
    *)
      return 2 ;;
  esac
  actual_version="$(todo_task_fingerprint "$task_json")"
  [ "$actual_version" = "$expected_version" ] || return 1
  return 0
}

todo_task_mark_done() {
  local source_json="$1" source_type="$2" source_id="$3"
  local task_id expected_version tasks_json task_json actual_version ids_json arguments tool
  task_id="$(todo_task_id_from_source_id "$source_id")"
  expected_version="$(todo_task_version_from_source_id "$source_id")" || return 1
  tasks_json="$(todo_mcp_source_list_tasks "$source_json" "$source_type")" || return 1
  task_json="$(todo_task_find_root "$tasks_json" "$task_id")" || return 1
  case "$source_type" in
    todo_local_mcp)
      todo_task_has_local_trigger "$task_json" "$(todo_source_trigger "$source_json")" || return 1 ;;
    todo_remote_mcp)
      local manul_user_id
      manul_user_id="$(jq -r '.manulUserId // empty' <<<"$source_json")"
      todo_task_has_remote_share "$task_json" "$manul_user_id" || return 1
      todo_task_has_remote_trigger "$task_json" "$(todo_source_trigger "$source_json")" || return 1 ;;
    *)
      return 2 ;;
  esac
  actual_version="$(todo_task_fingerprint "$task_json")"
  [ "$actual_version" = "$expected_version" ] || return 1
  # A lost response after the final root update is still a successful,
  # idempotent completion when the entire tree is already done.
  todo_task_tree_is_done "$task_json" && return 0
  todo_task_is_active "$task_json" || return 1
  ids_json="$(todo_task_ids_json "$task_json")"
  if [ "$source_type" = "todo_local_mcp" ]; then
    arguments="$(jq -c 'reverse' <<<"$ids_json")"
    arguments="$(jq -cn --argjson taskIds "$arguments" '{taskIds:$taskIds}')"
    todo_mcp_source_call "$source_json" "$source_type" "mark_tasks_done" "$arguments" >/dev/null
  else
    # Fiteo's bulk mark tool checks a direct share on every ID. Updating each
    # task individually preserves its existing ancestor-share permission rules.
    # Descendants go first and the root last, so the root stays active if one
    # child update fails and a retry can safely resume the same tree.
    local task_item
    while IFS= read -r task_item; do
      local step_id
      step_id="$(jq -r '.id' <<<"$task_item")"
      arguments="$(jq -cn --argjson id "$step_id" '{id:$id,task:{isToDo:false}}')"
      todo_mcp_source_call "$source_json" "$source_type" "todo_update_task" "$arguments" >/dev/null || return $?
    done < <(jq -c 'def ids: [{id}] + ([.subTasks[]? | ids] | add // []); ids | reverse[]' <<<"$task_json")
  fi
}


# The Todo UI renders descriptions with mikepenz/multiplatform-markdown-renderer.
# Preserve Markdown structure and make ordinary line breaks explicit hard breaks.
todo_task_markdown_format() {
  python3 -c '
import re, sys
text = sys.stdin.read().replace("\r\n", "\n").replace("\r", "\n")
lines = text.split("\n")
result = []
in_fence = False
fence_char = None
fence_length = 0
for index, line in enumerate(lines):
    match = re.match(r"^\s*(\x60{3,}|~{3,})", line)
    if match:
        marker = match.group(1)
        if not in_fence:
            in_fence, fence_char, fence_length = True, marker[0], len(marker)
        elif marker[0] == fence_char and len(marker) >= fence_length:
            in_fence, fence_char, fence_length = False, None, 0
        result.append(line)
        continue
    next_line = lines[index + 1] if index + 1 < len(lines) else ""
    if (
        not in_fence
        and line
        and next_line.strip()
        and not line.endswith(("  ", "\\"))
    ):
        line += "  "
    result.append(line)
sys.stdout.write("\n".join(result))
'
}


# Persist a status update as a verified OPEN child under the Todo root.
# The generated child is source-version-bound and idempotent across retries.
todo_task_publish_update() {
  local source_json="$1" source_type="$2" source_id="$3" status="$4" summary="$5"
  local task_id expected_version tasks_json root_json manul_user_id marker_prefix
  local existing_json existing_count result_json result_id result_description body digest arguments actual_version
  task_id="$(todo_task_id_from_source_id "$source_id")"
  expected_version="$(todo_task_version_from_source_id "$source_id")" || return 1
  [[ "$task_id" =~ ^[0-9]+$ ]] || return 1
  case "$status" in needs_input|failed|answered|completed) ;; *) echo "Unsupported Todo update status: $status" >&2; return 2 ;; esac

  tasks_json="$(todo_mcp_source_list_tasks "$source_json" "$source_type")" || return $?
  root_json="$(todo_task_find_root "$tasks_json" "$task_id")" || return 1
  case "$source_type" in
    todo_local_mcp)
      todo_task_has_local_trigger "$root_json" "$(todo_source_trigger "$source_json")" || return 1 ;;
    todo_remote_mcp)
      manul_user_id="$(jq -r '.manulUserId // empty' <<<"$source_json")"
      todo_task_has_remote_share "$root_json" "$manul_user_id" || return 1
      todo_task_has_remote_trigger "$root_json" "$(todo_source_trigger "$source_json")" || return 1 ;;
    *) return 2 ;;
  esac
  actual_version="$(todo_task_fingerprint "$root_json")" || return 1
  [ "$actual_version" = "$expected_version" ] || {
    echo "Todo source changed before its status update could be saved" >&2
    return 1
  }

  local instance_upper legacy_marker_prefix
  instance_upper="$(printf '%s' "${MANUL_INSTANCE_NAME:-manul}" | tr '[:lower:]' '[:upper:]')"
  [[ "$instance_upper" =~ ^[A-Z][A-Z0-9_]*$ ]] || instance_upper="MANUL"
  marker_prefix="<!-- ${instance_upper}_TASK_UPDATE:v1;root=${task_id};source=${source_id};status=${status};"
  legacy_marker_prefix="<!-- MANUL_TASK_UPDATE:v1;root=${task_id};source=${source_id};status=${status};"
  existing_json="$(jq -c --arg prefix "$marker_prefix" --arg legacyPrefix "$legacy_marker_prefix" --argjson rootId "$task_id" '
    [.subTasks[]? | select(.parentTaskId == $rootId) | select((.description // "") | (contains($prefix) or contains($legacyPrefix)))]
  ' <<<"$root_json")" || return 1
  existing_count="$(jq -r 'length' <<<"$existing_json")"
  if [ "$existing_count" -gt 1 ]; then
    echo "Multiple matching instance status subtasks exist for this Todo source version" >&2
    return 1
  fi
  if ! todo_task_is_active "$root_json"; then
    if [ "$status" != "completed" ] || [ "$existing_count" -ne 1 ] || ! todo_task_tree_is_done "$root_json"; then
      return 1
    fi
  fi

  if [ "$existing_count" -eq 1 ]; then
    result_json="$(jq -c '.[0]' <<<"$existing_json")"
    result_id="$(jq -r '.id // empty' <<<"$result_json")"
    result_description="$(jq -r '.description // empty' <<<"$result_json")"
    [ "$(jq -r '.parentTaskId' <<<"$result_json")" = "$task_id" ] || return 1
    if [ "$status" != "answered" ] && [ "$status" != "completed" ] && [ "$(jq -r '.isToDo // true' <<<"$result_json")" != "true" ]; then
      echo "Generated Todo status subtask is no longer open" >&2
      return 1
    fi
  else
    local heading
    if [ "$status" = "needs_input" ]; then
      heading="Wymagane informacje do kontynuacji"
    elif [ "$status" = "answered" ]; then
      heading="Odpowiedź"
    elif [ "$status" = "completed" ]; then
      heading="Raport wykonania"
    else
      heading="Wykonanie zadania nie powiodło się"
    fi
    body="$(printf '%s\n\n%s' "$heading" "$summary" | todo_task_markdown_format)" || return 1
    digest="$(printf '%s' "$body" | sha256sum | awk '{print $1}')"
    result_description="${body}"$'\n'"${marker_prefix}sha256=${digest} -->"
    case "$source_type" in
      todo_local_mcp)
        arguments="$(jq -cn --arg description "$result_description" --argjson parentTaskId "$task_id" '{description:$description,parentTaskId:$parentTaskId,highestPriorityAsDefault:false}')"
        todo_mcp_source_call "$source_json" "$source_type" create_task "$arguments" >/dev/null || return $? ;;
      todo_remote_mcp)
        arguments="$(jq -cn --arg description "$result_description" --argjson parentTaskId "$task_id" '{task:{description:$description,parentTaskId:$parentTaskId,highestPriorityAsDefault:false}}')"
        todo_mcp_source_call "$source_json" "$source_type" todo_create_task "$arguments" >/dev/null || return $? ;;
    esac
  fi

  # Verify the exact task text, parent link and OPEN state from a fresh provider read.
  tasks_json="$(todo_mcp_source_list_tasks "$source_json" "$source_type")" || return $?
  root_json="$(todo_task_find_root "$tasks_json" "$task_id")" || return 1
  result_json="$(jq -c --arg prefix "$marker_prefix" --argjson rootId "$task_id" '
    [.subTasks[]? | select(.parentTaskId == $rootId) | select((.description // "") | contains($prefix))]
  ' <<<"$root_json")" || return 1
  [ "$(jq -r 'length' <<<"$result_json")" -eq 1 ] || {
    echo "Todo status update was not readable after creation" >&2
    return 1
  }
  result_json="$(jq -c '.[0]' <<<"$result_json")"
  result_id="$(jq -r '.id // empty' <<<"$result_json")"
  result_description="$(jq -r '.description // empty' <<<"$result_json")"
  [[ "$result_id" =~ ^[1-9][0-9]*$ ]] || return 1
  [ "$(jq -r '.parentTaskId' <<<"$result_json")" = "$task_id" ] || return 1
  if [ "$status" != "answered" ] && [ "$status" != "completed" ] && [ "$(jq -r '.isToDo // true' <<<"$result_json")" != "true" ]; then
    return 1
  fi
  actual_version="$(todo_task_fingerprint "$root_json")" || return 1
  [ "$actual_version" = "$expected_version" ] || {
    echo "Todo status update changed the original source identity" >&2
    return 1
  }
  jq -cn --arg sourceId "$source_id" --arg status "$status" --argjson rootTaskId "$task_id" --argjson updateTaskId "$result_id" --arg summary "$summary" \
    '{sourceId:$sourceId,status:$status,rootTaskId:$rootTaskId,updateTaskId:$updateTaskId,summary:$summary}'
}

