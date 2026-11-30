_dowork_branch_re='^(feat|fix|hotfix|chore|release|docs|test|refactor|dev|spike)/[A-Z][A-Z0-9]*-[0-9]+(-[A-Za-z0-9]+)+$'

# Ask a cheap model to read the ticket and name the branch per twinkl-core:git.
_dowork_branch_name() {
  local ticket="$1" branch

  # The prompt goes before --allowedTools, which would otherwise swallow it as
  # another tool name.
  branch=$(claude -p "Read Jira ticket ${ticket} and reply with only a git branch name for it, no other text.
Format: <type>/${ticket}-<description>
- type: one of feat, fix, hotfix, chore, release, docs, test, refactor, dev, spike — pick the one that fits the work.
- description: 2-5 lowercase hyphen-separated alphanumeric words summarising the ticket title.
Example: feat/${ticket}-add-login" \
    --model haiku \
    --allowedTools mcp__claude_ai_Atlassian_MCP__getAccessibleAtlassianResources mcp__claude_ai_Atlassian_MCP__getJiraIssue) || return 1

  # keep the last non-empty line, in case the model added any preamble
  branch=$(print -r -- "$branch" | sed '/^[[:space:]]*$/d' | tail -n 1 | tr -d '[:space:]`')

  if [[ ! "$branch" =~ $_dowork_branch_re || "$branch" != */${ticket}-* ]]; then
    echo "generated branch name doesn't match the convention: '$branch'" >&2
    return 1
  fi
  print -r -- "$branch"
}

# Jira REST as you, with JIRA_BASE_URL, JIRA_EMAIL and JIRA_API_TOKEN from the
# work package.
_dowork_jira() {
  local method="$1" endpoint="$2"; shift 2
  curl -sSf -X "$method" -u "${JIRA_EMAIL}:${JIRA_API_TOKEN}" \
    -H 'Accept: application/json' -H 'Content-Type: application/json' \
    "$@" "${JIRA_BASE_URL%/}${endpoint}"
}

# Assign the ticket to you, put it in a sprint and move it to In Progress,
# skipping whatever is already so. A ticket already in a sprint (active or
# future) stays there; one that isn't goes into the project's active sprint, or
# with several, the one whose name starts with DW_JIRA_SPRINT (e.g. "CMS Sprint").
# Every check runs before the first write, so a failure never half-claims it.
_dowork_claim_ticket() {
  local ticket="$1" me sprint_field issue scheduled board sprint="" transition=""
  local -a sprints
  [[ -n "$JIRA_BASE_URL" && -n "$JIRA_EMAIL" && -n "$JIRA_API_TOKEN" ]] ||
    { echo "set JIRA_BASE_URL, JIRA_EMAIL and JIRA_API_TOKEN to claim tickets" >&2; return 1 }

  me=$(_dowork_jira GET /rest/api/3/myself | jq -er .accountId) || return 1
  sprint_field=$(_dowork_jira GET /rest/api/3/field |
    jq -er 'first(.[] | select(.schema.custom == "com.pyxis.greenhopper.jira:gh-sprint") | .id)') || return 1
  issue=$(_dowork_jira GET "/rest/api/3/issue/${ticket}?fields=assignee,status,issuetype,parent,project,${sprint_field}") || return 1

  # A subtask's sprint is its parent's: Jira won't schedule a subtask alone.
  scheduled="$issue"
  if [[ $(jq -r .fields.issuetype.subtask <<<"$issue") == true ]]; then
    scheduled=$(_dowork_jira GET "/rest/api/3/issue/$(jq -r .fields.parent.key <<<"$issue")?fields=${sprint_field}") || return 1
  fi
  if ! jq -e --arg f "$sprint_field" 'any(.fields[$f][]?; .state != "closed")' <<<"$scheduled" >/dev/null; then
    if [[ "$scheduled" != "$issue" ]]; then
      echo "${ticket} is a subtask of $(jq -r .key <<<"$scheduled"), which isn't in a sprint; add it, then rerun" >&2
      return 1
    fi
    for board in $(_dowork_jira GET "/rest/agile/1.0/board?projectKeyOrId=$(jq -r .fields.project.key <<<"$issue")" | jq -r '.values[].id'); do
      sprints+=("${(@f)$(_dowork_jira GET "/rest/agile/1.0/board/${board}/sprint?state=active" 2>/dev/null |
        jq -r --arg p "${DW_JIRA_SPRINT:-}" '.values[] | select(.name | startswith($p)) | "\(.id)\t\(.name)"')}")
    done
    sprints=(${(u)sprints:#})
    if (( ${#sprints} != 1 )); then
      echo "can't pick a sprint for ${ticket}${DW_JIRA_SPRINT:+ matching \"$DW_JIRA_SPRINT\"}; active: ${(j:, :)${sprints[@]#*$'\t'}:-none}" >&2
      return 1
    fi
    sprint="${sprints[1]}"
  fi

  # Transition IDs differ between issue types, so find the one into In Progress.
  if [[ $(jq -r .fields.status.name <<<"$issue") != "In Progress" ]]; then
    transition=$(_dowork_jira GET "/rest/api/3/issue/${ticket}/transitions" |
      jq -er 'first(.transitions[] | select(.to.name == "In Progress") | .id)') ||
      { echo "${ticket} has no transition to In Progress from $(jq -r .fields.status.name <<<"$issue")" >&2; return 1 }
  fi

  if [[ $(jq -r '.fields.assignee.accountId // ""' <<<"$issue") != "$me" ]]; then
    _dowork_jira PUT "/rest/api/3/issue/${ticket}/assignee" \
      -d "$(jq -n --arg id "$me" '{accountId: $id}')" >/dev/null || return 1
    echo "Assigned ${ticket} to you"
  fi
  if [[ -n "$sprint" ]]; then
    _dowork_jira POST "/rest/agile/1.0/sprint/${sprint%%$'\t'*}/issue" \
      -d "$(jq -n --arg k "$ticket" '{issues: [$k]}')" >/dev/null || return 1
    echo "Added ${ticket} to ${sprint#*$'\t'}"
  fi
  if [[ -n "$transition" ]]; then
    _dowork_jira POST "/rest/api/3/issue/${ticket}/transitions" \
      -d "$(jq -n --arg id "$transition" '{transition: {id: $id}}')" >/dev/null || return 1
    echo "Moved ${ticket} to In Progress"
  fi
}

dowork() {
  local ticket="$1" extra="${*:2}" branch prompt

  if [[ ! "$ticket" =~ '^[A-Z][A-Z0-9]*-[0-9]+$' ]]; then
    echo "Usage: dowork <ticket-key> [extra prompt]  (e.g. dowork CAPP-1234 \"but with variables in French\")" >&2
    return 1
  fi
  [[ -z "$TMUX" ]] && { echo "dowork needs to run inside tmux" >&2; return 1 }

  echo "Claiming ${ticket}…"
  _dowork_claim_ticket "$ticket" || return 1

  echo "Naming branch for ${ticket}…"
  branch=$(_dowork_branch_name "$ticket") || return 1
  echo "Branch: ${branch}"

  create-worktree "$branch" "$ticket" || return 1

  # Keys buffer in the terminal input until pnpm install finishes and the new
  # shell is ready, so Claude starts only after setup. Once Claude exits, tear
  # down the worktree and its window, as cwrm does. (qq) single-quotes the
  # prompt so quotes or $ in the extra text survive being typed into the shell.
  prompt="/implement ${ticket}${extra:+ $extra}"
  local impl_pane watch_pane
  impl_pane=$(tmux list-panes -t ":${ticket}" -F '#{pane_id}' | head -n 1)
  tmux send-keys -t "$impl_pane" "claude ${(qq)prompt}; remove-current-worktree" Enter

  # A short pane underneath relays review rounds between this session and a
  # fresh-context deep-review once the PR exists (see dw-watch.zsh).
  watch_pane=$(tmux split-window -v -d -l 8 -t "$impl_pane" -c '#{pane_current_path}' -P -F '#{pane_id}') || return 1
  tmux send-keys -t "$watch_pane" "dw-watch ${impl_pane} ${(q)branch} && exit" Enter
}

alias dw=dowork
