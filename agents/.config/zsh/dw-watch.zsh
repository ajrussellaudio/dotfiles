# dw-watch relays a dowork ticket's PR through its review rounds, so you don't
# have to tell each agent what happened on GitHub. dowork starts it in a short
# pane under the implement session.
#
# Every 10s it checks local signals for free: the branch's remote-tracking ref
# (moved by a push from this worktree) and each Claude pane's idle/busy state.
# It reads the PR from GitHub only once the branch is pushed, and then only when
# a local signal changed or 120s have passed, since Copilot, humans and CI leave
# no local trace. Each read acts at most once per commit or review:
#
#   no PR, implementation committed, idle  → ask the implementer for a draft PR
#   draft, new commit, implementer idle    → fresh /deep-review in a reviewer pane
#   deep-review says Request changes       → feedback to the implementer
#   deep-review approves with Nit, Consider → implementer weighs them; a push
#     or Optional findings                   gets a fresh review, none moves on
#   deep-review says Approve, CI green     → gh pr ready (required checks
#                                            passed, nothing failed)
#   PR no longer a draft, reviewer idle    → close the reviewer pane
#   PR no longer a draft                   → implementer moves the ticket to
#                                            In Review
#   Copilot or a human leaves feedback     → feedback to the implementer
#   Copilot approves or wants a closer look → post the PR to Google Chat
#   CI failed                              → feedback to the implementer
#   approved by a human, CI green          → tell you it's ready to merge
#   PR merged                              → implementer moves the ticket to
#                                            Done, then stop
#   PR closed, or window gone              → stop
#
# It never merges: that's for humans only.
#
# Feedback waits for CI to finish so the implementer gets both at once, and
# only goes to an idle pane: the Stop / UserPromptSubmit / PreToolUse hooks in
# ~/.claude/settings.json record each Claude pane as idle or busy.
#
# Google Chat posts go to $DW_GCHAT_SPACE through the Google Chat connector;
# leave it unset to get a notification instead.

_dw_state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/dw"
_dw_max_rounds=7

_dw_log() { print -r -- "$(date +%H:%M) $*" }

# terminal-notifier posts as its own app, so its notifications don't borrow
# the terminal's name and can be set to Alerts (stay until closed) in System
# Settings → Notifications without changing anything else's. The subtitle says
# which watcher sent it.
_dw_notify() {
  _dw_log "$1"
  if command -v terminal-notifier >/dev/null; then
    terminal-notifier -title dw-watch -subtitle "${ticket:-$branch}" -message "$1" >/dev/null 2>&1
  elif command -v osascript >/dev/null; then
    osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "dw-watch" subtitle (item 2 of argv)' -e 'end run' \
      "$1" "${ticket:-$branch}" >/dev/null 2>&1
  fi
}

_dw_pane_exists() { tmux display-message -p -t "$1" '' &>/dev/null }

# A turn can end with background work still running (e.g. /implement's review
# agents), and their tool calls mark the pane busy again only once they start.
# So idle counts only once it has lasted DW_IDLE_GRACE seconds; before that the
# pane is "settling". The change from settling to idle triggers a GitHub read
# like any other local signal.
_dw_pane_state() {
  zmodload -F zsh/stat b:zstat
  zmodload zsh/datetime
  local f="$_dw_state_dir/panes/$1" state
  local -a mtime
  [[ -n "$1" && -r "$f" ]] || return
  state="$(<"$f")"
  zstat -A mtime +mtime -- "$f"
  [[ "$state" == idle ]] && (( EPOCHSECONDS - mtime[1] < ${DW_IDLE_GRACE:-60} )) && state=settling
  print -r -- "$state"
}

_dw_pane_idle() { [[ "$(_dw_pane_state "$1")" == idle ]] }

# A Claude session is running in the pane, not the bare shell.
_dw_pane_has_claude() {
  local cmd
  cmd=$(tmux display-message -p -t "$1" '#{pane_current_command}' 2>/dev/null) || return 1
  [[ "$cmd" != (-|)(zsh|bash|sh) ]]
}

_dw_mark_busy() {
  mkdir -p "$_dw_state_dir/panes"
  print busy >"$_dw_state_dir/panes/$1"
}

# Type a prompt into a Claude pane and submit it.
_dw_send() {
  tmux send-keys -t "$1" -l -- "$2" && sleep 0.5 && tmux send-keys -t "$1" Enter
  _dw_mark_busy "$1"
}

# The helpers below share dw-watch's locals through zsh's dynamic scoping.

_dw_forwarded() { (( ${forwarded[(Ie)$1]} )) }

# Send feedback to the implementer and remember the keys it covers.
_dw_forward() {
  local msg="$1"; shift
  _dw_pane_idle "$impl" || return 1
  [[ "$ci" == fail && "$msg" != CI* ]] && msg+=" CI has failed too."
  _dw_send "$impl" "$msg"
  forwarded+=("$@" "ci:$sha")
  _dw_log "sent to implementer: $msg"
}

_dw_start_review() {
  local prompt
  prompt=$(_deep_review_prompt "$num" "$url" "$base")

  if [[ -n "$reviewer" ]] && _dw_pane_has_claude "$reviewer"; then
    # /clear keeps each round's review at face value, as a new session would
    _dw_pane_idle "$reviewer" || return 1
    _dw_send "$reviewer" "/clear"
    sleep 2
    _dw_send "$reviewer" "$prompt"
  else
    if [[ -z "$reviewer" ]] || ! _dw_pane_exists "$reviewer"; then
      reviewer=$(tmux split-window -h -d -t "$impl" -c '#{pane_current_path}' -P -F '#{pane_id}') || return 1
    fi
    tmux send-keys -t "$reviewer" "claude ${(qq)prompt}" Enter
    _dw_mark_busy "$reviewer"
  fi
  _dw_log "deep-review round $(( rounds + 1 )) on ${sha:0:7}"
}

# A one-line, plain-English summary of the PR, as you'd write it in Chat.
_dw_chat_line() {
  local body line
  body=$(gh pr view "$num" --json body --jq .body 2>/dev/null)
  # No tools, MCP servers or default system prompt: given the run of your
  # setup, the model wanders off to inspect the repo instead of summarising.
  line=$(claude -p "Title: ${title}

Description:
${body:0:3000}" --model haiku --tools "" --strict-mcp-config --system-prompt 'You summarise a pull request in one line for a team chat, as its author would.
The line follows the words "PR to", so start with a lowercase verb, and keep the capitals of names.
Reply with only that line: plain English, at most 10 words, no ticket key, no type prefix like feat: or fix:, no full stop.
Example: add CTAs to a List module' </dev/null) || return 1
  # keep the last non-empty line, in case the model added any preamble
  line=$(print -r -- "$line" | sed '/^[[:space:]]*$/d' | tail -n 1)
  [[ -n "$line" ]] && print -r -- "$line"
}

# Hands the Chat post to the implementer, which sends it to $DW_GCHAT_SPACE
# (spaces/…, set outside this public repo) through the Google Chat connector.
_dw_post_chat() {
  if [[ -z "$DW_GCHAT_SPACE" ]]; then
    _dw_notify "#$num is ready for human review (DW_GCHAT_SPACE unset, not posted)"
    return 0
  fi
  setopt localoptions extendedglob
  local line
  line=$(_dw_chat_line) || line="${title#*: }"
  # the model sometimes writes the "PR to" itself, despite being told not to
  line="${line##(#i)pr to[[:space:]]##}"
  line="${ticket:+[$ticket] }PR to ${(L)line[1]}${line[2,-1]}"
  # one line: a newline typed into Claude's prompt would submit it early
  _dw_send "$impl" "The PR is ready for human review. Post it to the Google Chat conversation ${DW_GCHAT_SPACE} with send_message: the messageText is \"${line}\", then a blank line, then ${url} on its own line. Send nothing else."
  _dw_notify "#$num ready — the implementer is posting it to Google Chat"
}

# /implement ends by committing, so an idle implementer with new commits and
# no uncommitted changes has finished. One that stopped mid-way to ask you
# something fails this, and gets you notified instead. All local git.
_dw_implement_done() {
  local base
  base=$(git rev-parse --verify -q --abbrev-ref refs/remotes/origin/HEAD) || base=origin/main
  (( $(git rev-list --count "$base..HEAD" 2>/dev/null || print 0) > 0 )) && git diff --quiet HEAD
}

# No PR yet: once implementation is done, ask the implementer to open the
# draft (once per commit); if it's idle short of that, it's waiting on you.
_dw_no_pr() {
  [[ -n "$pr_wait_logged" ]] || { pr_wait_logged=1; _dw_log "waiting for a PR on $branch"; }
  if ! _dw_pane_idle "$impl"; then
    idle_notified=""
    return
  fi
  local head
  head=$(git rev-parse HEAD)
  if _dw_implement_done; then
    _dw_forwarded "draft:$head" && return
    forwarded+=("draft:$head")
    _dw_send "$impl" "Implementation is committed. Push the branch and open a draft PR for it."
    _dw_log "asked the implementer to open a draft PR"
  elif [[ -z "$idle_notified" ]]; then
    idle_notified=1
    _dw_notify "$branch: implementer is idle with no PR and uncommitted or no new work — it may be waiting on you"
  fi
}

_dw_draft_tick() {
  local latest id verdict

  latest=$(jq -c --arg me "$me" --arg sha "$sha" \
    '[.[] | select(.login == $me and .verdict != null and .commit == $sha)] | last // empty' <<<"$reviews")

  if [[ -z "$latest" ]]; then
    if [[ "$reviewed_sha" == "$sha" ]]; then
      if [[ -n "$reviewer" ]] && _dw_pane_idle "$reviewer" && ! _dw_forwarded "noverdict:$sha"; then
        forwarded+=("noverdict:$sha")
        _dw_notify "deep-review finished on ${sha:0:7} without posting a verdict"
      fi
      return
    fi
    # an idle implementer has finished pushing, so the review sees the whole change
    _dw_pane_idle "$impl" || return
    if (( rounds >= _dw_max_rounds )); then
      _dw_forwarded "capped:$sha" && return
      forwarded+=("capped:$sha")
      _dw_notify "#$num: $rounds deep-review rounds without approval — over to you"
      return
    fi
    _dw_start_review && reviewed_sha="$sha" && (( ++rounds ))
    return
  fi

  id=$(jq -r .id <<<"$latest")
  verdict=$(jq -r .verdict <<<"$latest")
  [[ "$ci" == pending ]] && return

  # Approved with suggestions: the implementer weighs them first. A push brings
  # a new commit and so a fresh review; with nothing pushed it moves on.
  if [[ "$verdict" == Approve && $(jq -r .suggestions <<<"$latest") == true ]]; then
    if ! _dw_forwarded "$id"; then
      _dw_forward "deep-review approved $url with suggestions (Nit, Consider or Optional). Weigh each one: make and push the changes worth making, and tell me which you're leaving and why." "$id"
      return
    fi
    _dw_pane_idle "$impl" || return
    local head
    head=$(git rev-parse HEAD)
    if [[ "$head" != "$sha" ]]; then
      _dw_forwarded "unpushed:$head" ||
        { forwarded+=("unpushed:$head"); _dw_notify "#$num: implementer is idle with unpushed commits — over to you"; }
      return
    fi
  fi

  if [[ "$verdict" == Approve && "$ci" == pass ]]; then
    gh pr ready "$num" >/dev/null && _dw_notify "#$num approved by deep-review — marked ready" && _dw_close_reviewer
  elif [[ "$verdict" == "Request changes" ]] && ! _dw_forwarded "$id"; then
    _dw_forward "We have PR feedback from deep-review on $url." "$id"
  fi
}

_dw_ready_tick() {
  local latest id heading

  latest=$(jq -c --arg sha "$sha" \
    '[.[] | select(.bot and (.login | test("copilot"; "i")) and .commit == $sha)] | last // empty' <<<"$reviews")
  # Copilot reviews every push to a ready PR; wait for its review of this one
  [[ -z "$latest" || "$ci" == pending ]] && return
  id=$(jq -r .id <<<"$latest")
  # its verdict heading, e.g. "### 🟡 Changes recommended"
  heading=$(jq -r .heading <<<"$latest")

  case "$heading" in
    (*"Changes recommended"*)
      if ! _dw_forwarded "$id"; then
        _dw_forward "We have PR feedback from Copilot on $url." "$id"
        return
      fi ;;
    (*"Approval recommended"*|*[Cc]"loser look"*) ;;
    (*)
      _dw_forwarded "unknown:$id" || { forwarded+=("unknown:$id"); _dw_notify "#$num: unrecognised Copilot verdict '$heading' — over to you"; }
      return ;;
  esac

  # Copilot approves or wants a human, or the implementer answered its
  # changes without pushing: either way it's ready for people.
  if [[ -z "$chat_posted" && "$ci" == pass ]] && _dw_pane_idle "$impl"; then
    _dw_post_chat && chat_posted="$sha"
  fi
}

_dw_tick() {
  setopt localoptions pipefail
  local pr num url title draft prstate sha base decision ci reviews
  local -a human new

  pr=$(gh pr view "$branch" --json number,url,title,isDraft,state,headRefOid,baseRefName,reviewDecision 2>/dev/null) || { _dw_no_pr; return 0 }
  IFS=$'\t' read -r num url draft prstate sha base decision title < <(
    jq -r '[.number, .url, .isDraft, .state, .headRefOid, .baseRefName, (.reviewDecision | if . == null or . == "" then "NONE" end), .title] | @tsv' <<<"$pr")

  [[ "$draft" == false ]] && _dw_close_reviewer

  if [[ "$prstate" != OPEN ]]; then
    if [[ "$prstate" == MERGED && -n "$ticket" ]]; then
      # wait for the implementer, then for it to finish moving the ticket
      _dw_pane_idle "$impl" || return
      if ! _dw_forwarded "jira:done"; then
        forwarded+=("jira:done")
        _dw_send "$impl" "The PR is merged. Move Jira ticket ${ticket} to Done."
        _dw_log "asked the implementer to move $ticket to Done"
        return
      fi
      _dw_notify "#$num merged; the implementer has handled $ticket → Done — check it, then close the session"
    else
      _dw_notify "#$num is ${prstate:l} — stopping"
    fi
    finished=1
    return
  fi

  if [[ "$draft" == false && -n "$ticket" ]] && ! _dw_forwarded "jira:review" && _dw_pane_idle "$impl"; then
    forwarded+=("jira:review")
    _dw_send "$impl" "The PR is out of draft. Move Jira ticket ${ticket} to In Review."
    _dw_log "asked the implementer to move $ticket to In Review"
    return
  fi

  # A failed check anywhere is a failure, but only the checks GitHub requires
  # for merging are waited for. No checks reported yet counts as pending; a
  # repo with no required checks waits for all of them.
  local all_checks required_checks
  all_checks=$(gh pr checks "$num" --json bucket --jq '[.[].bucket]' 2>/dev/null)
  required_checks=$(gh pr checks "$num" --required --json bucket --jq '[.[].bucket]' 2>/dev/null)
  ci=$(jq -rn --argjson all "${all_checks:-[]}" --argjson req "${required_checks:-null}" '
    if ($all | any(. == "fail" or . == "cancel")) then "fail"
    elif ($all | length) == 0 or (($req // $all) | any(. == "pending")) then "pending"
    else "pass" end')

  reviews=$(gh api "repos/{owner}/{repo}/pulls/$num/reviews" --paginate --jq '.[] | {
      id, login: .user.login, bot: (.user.type == "Bot"), state, commit: .commit_id,
      verdict: ((.body // "") | capture("^\\*\\*(?<v>Approve|Request changes)\\*\\*").v // null),
      suggestions: ((.body // "") | split("\n")[0] | test("\\b[1-9][0-9]* (nit|consider|optional)"; "i")),
      heading: ([(.body // "") | split("\n")[] | select(startswith("### "))][0] // "" | ltrimstr("### "))
    }' | jq -s .) || return 0

  # Humans first: a teammate's review outranks the agents'.
  human=(${(f)"$(jq -r --arg me "$me" '.[] | select(.login != $me and (.bot | not)
    and (.state == "CHANGES_REQUESTED" or .state == "COMMENTED")) | .id' <<<"$reviews")"})
  new=(${human:|forwarded})
  if (( ${#new} )) && [[ "$ci" != pending ]]; then
    _dw_forward "We have PR feedback from a human reviewer on $url." "${new[@]}"
    return
  fi

  if [[ "$draft" == true ]]; then
    _dw_draft_tick
  else
    _dw_ready_tick
  fi

  if [[ "$ci" == fail ]] && ! _dw_forwarded "ci:$sha"; then
    _dw_forward "CI failed on $url." || true
  fi

  # Merging is for humans only: say it's their turn, once per approved commit
  # (a push dismisses approvals, so a re-approval notifies again).
  if [[ "$draft" == false && "$decision" == APPROVED && "$ci" == pass ]] && ! _dw_forwarded "approved:$sha"; then
    forwarded+=("approved:$sha")
    _dw_notify "#$num approved — ready for you to merge"
  fi
}

# deep-review only runs on drafts, so once the PR is ready the reviewer is done.
# Closing its pane once its last turn ends means the worktree teardown only
# stops for something unexpected. Only a pane in the implementer's window, in
# case a restarted tmux reused the ID.
_dw_close_reviewer() {
  [[ -n "$reviewer" ]] || return 0
  if _dw_pane_exists "$reviewer"; then
    _dw_pane_idle "$reviewer" || return 0
    [[ "$(tmux display-message -p -t "$reviewer" '#{window_id}')" == "$(tmux display-message -p -t "$impl" '#{window_id}')" ]] &&
      tmux kill-pane -t "$reviewer" && _dw_log "closed reviewer pane $reviewer"
  fi
  reviewer=""
}

# Everything local that should prompt a GitHub read: a push, or either agent
# starting or finishing a turn.
_dw_local_signals() {
  print -r -- "$(git rev-parse --verify -q "refs/remotes/origin/$branch") $(_dw_pane_state "$impl") $(_dw_pane_state "$reviewer")"
}

dw-watch() {
  local impl="$1" branch="$2"
  local -i local_interval="${DW_LOCAL_INTERVAL:-10}" interval="${DW_WATCH_INTERVAL:-120}"
  [[ -z "$impl" || -z "$branch" ]] && { echo "usage: dw-watch <implement-pane-id> <branch>" >&2; return 1 }

  # What has been sent already, so a restarted watcher doesn't send it again.
  local state_file="$_dw_state_dir/${branch//\//-}.state"
  local reviewer="" reviewed_sha="" chat_posted="" me finished="" pr_wait_logged="" idle_notified=""
  # the Jira key, from dowork's <type>/<KEY>-<words> branch name
  local ticket=""
  [[ "$branch" =~ '/([A-Z][A-Z0-9]*-[0-9]+)-' ]] && ticket="${match[1]}"
  local -i rounds=0
  local -a forwarded=()

  mkdir -p "$_dw_state_dir"
  [[ -r "$state_file" ]] && source "$state_file"
  me=$(gh api user --jq .login) || return 1
  _dw_log "watching $branch (implementer $impl; local every ${local_interval}s, GitHub every ${interval}s or on change)"

  local signals last_signals=""
  local -i last_read=$(( SECONDS - interval ))
  while _dw_pane_exists "$impl" && [[ -z "$finished" ]]; do
    signals=$(_dw_local_signals)
    if [[ "$signals" == " "* ]]; then
      _dw_no_pr  # not pushed, so there can't be a PR
      typeset -p reviewer reviewed_sha chat_posted rounds forwarded >"$state_file"
    elif [[ "$signals" != "$last_signals" ]] || (( SECONDS - last_read >= interval )); then
      _dw_tick
      typeset -p reviewer reviewed_sha chat_posted rounds forwarded >"$state_file"
      last_read=$SECONDS
      # read after the tick, so panes it just marked busy don't trigger another
      last_signals=$(_dw_local_signals)
    fi
    [[ -n "$finished" ]] || sleep "$local_interval"
  done
}
