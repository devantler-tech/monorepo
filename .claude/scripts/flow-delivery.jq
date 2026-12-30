# monorepo#5803 — measure the stages that pull request and claim evidence can establish.
def timestamp: if type == "string" then try fromdateiso8601 catch null else null end;

def merged_partition:
  if type != "array" or length == 0 then error("missing search pages") else . end
  | if all(.[]; ((.errors // []) | length) == 0 and (.data.search.nodes | type) == "array")
    then map(.data.search) else error("invalid search page") end
  | (.[0].issueCount) as $count
  | [.[].nodes[]] as $rows
  | if ($count | type) == "number" and $count >= 0 and $count < 1000
      and all(.[]; .issueCount == $count)
      and all(.[0:-1][]; .pageInfo.hasNextPage == true)
      and .[-1].pageInfo.hasNextPage == false
      and ($rows | length) == $count
      and all($rows[];
          (.id | type) == "string" and (.id | length) > 0
          and (.mergedAt | timestamp) != null
          and .repository.isArchived == false
          and (.repository.nameWithOwner | type) == "string"
          and (.repository.nameWithOwner | test("^devantler-tech/[A-Za-z0-9._-]+$")))
      and ([$rows[].id] | unique | length) == $count
    then $rows else error("incomplete merged pull request search") end;

def merged_rows:
  if length == 0 then error("missing search intervals") else [.[] | merged_partition[]] end
  | if ([.[].id] | unique | length) == length then . else error("repeated merge across intervals") end;

def events:
  if .pageInfo.hasPreviousPage != false or (.nodes | type) != "array" then null
  else [.nodes[] | {kind: .__typename, time: (.createdAt | timestamp), label: .label.name}]
    | if all(.[];
        .time != null and (.kind == "AddedToMergeQueueEvent"
          or .kind == "ConvertToDraftEvent" or .kind == "ReadyForReviewEvent"
          or ((.kind == "LabeledEvent" or .kind == "UnlabeledEvent") and (.label | type) == "string")))
      then sort_by(.time) else null end
  end;

def overlap($start; $end; $from; $to):
  [0, ([$end, $to] | min) - ([$start, $from] | max)] | max;

def blocked_seconds($events; $from; $to):
  reduce ($events[] | select(.label == "blocked")) as $event
    ({open: null, seconds: 0, incomplete: false};
      if $event.kind == "LabeledEvent" then .open //= $event.time
      elif .open == null then .incomplete = true
      else .seconds += overlap(.open; $event.time; $from; $to) | .open = null
      end)
  | if .incomplete then null
    elif .open == null then .seconds
    else .seconds + overlap(.open; $to; $from; $to)
    end;

def stage($events; $from; $to):
  blocked_seconds($events; $from; $to) as $blocked
  | if $blocked == null then null else {active: ($to - $from - $blocked), blocked: $blocked} end;

# A first transition out of draft, with no preceding conversion into draft,
# proves the pull request was opened as a draft. With no transition we can't tell.
def draft_opened($events; $created; $merged):
  (first($events[]? | select(.kind == "ReadyForReviewEvent" or .kind == "ConvertToDraftEvent")) // null) as $first
  | if $created == null or $first == null or $first.time < $created or $first.time > $merged then null
    elif $first.kind == "ReadyForReviewEvent" then {at: $created, initial: true}
    else {at: $first.time, initial: false}
    end;

# A receipt is a lookup hint. Only an internal PR by a recognized author, with
# exactly one local issue relationship and one receipt, supplies a candidate.
# GraphQL supplies Botantler's actor type and bare login separately.
def claim_receipt:
  .author as $author
  | select(.isCrossRepository == false and ($author | type) == "object")
  | select(($author.__typename == "User" and $author.login == "devantler")
      or ($author.__typename == "Bot" and ($author.login == "botantler-1" or $author.login == "botantler-2")))
  | select((.body | type) == "string")
  | [.body | split("\n")[] | sub("\r$"; "")] as $lines
  | [$lines[] | capture("^(?:Fixes|Part of) #(?<issue>[1-9][0-9]*)$") | .issue] as $issues
  | [$lines[] | select(startswith("<!-- agent-claim-receipt:"))] as $receipts
  | select(($issues | length) == 1 and ($receipts | length) == 1 and ($issues[0] | tonumber) <= 2147483647)
  | ($receipts[0] | capture("^<!-- agent-claim-receipt: (?<oid>[0-9a-f]{40}) (?<epoch>[0-9]{1,12}) -->$"))
    + {repo: .repository.nameWithOwner, pr: .id, issue: $issues[0]};

def original_claim($proof; $receipt):
  if ($proof | type) != "object" or ($proof.signature | type) != "object" then null
  else ($proof.committedDate | timestamp) as $time
  | if $proof.oid != $receipt.oid or $proof.signature.isValid != true
      or $time == null or $time != ($receipt.epoch | tonumber)
      or ($proof.messageHeadline | type) != "string" then null
    elif ($proof.messageHeadline | test("^chore: agent-claim #" + $receipt.issue + " nonce=[0-9a-f]{32}$"))
    then $time else null
    end
  end;

# Use the board's status immediately before the claim. Adding or removing an
# item starts or ends a board membership, so an earlier Ready period cannot
# supply the start. Timestamps at the same second as the claim are ambiguous.
def ready_entry($issue; $receipt; $claim):
  $issue.timelineItems as $timeline
  | if $issue.number != ($receipt.issue | tonumber)
      or $timeline.pageInfo.hasPreviousPage != false
      or ($timeline.nodes | type) != "array"
      or ($timeline.nodes | length) != $timeline.totalCount
      or any($timeline.nodes[]; (.project.id | type) != "string" or (.createdAt | timestamp) == null)
    then null
    else [ $timeline.nodes[] | select(.project.id == "PVT_kwDOCqQQO84AyVu7")
           | {kind: .__typename, status: .status, at: (.createdAt | timestamp)}
           | select(.at <= $claim) ] as $history
    | ($history | last) as $last
    | if $last.kind == "ProjectV2ItemStatusChangedEvent" and $last.at < $claim
        and (($last.status // "") | test("(^| )Ready$"))
      then $last.at else null end
    end;

# A dependency can stop blocking when its issue closes, even if the link
# remains. Relation history establishes whether that extra state matters.
def native_links:
  reduce (sort_by(.time)[]) as $event
    ({open: {}, removed: [], complete: true};
      .open[$event.blocker] as $since
      | if $event.kind == "BlockedByAddedEvent" and $since == null then
          .open[$event.blocker] = $event.time
        elif $event.kind == "BlockedByRemovedEvent" and $since != null then
          .removed += [{from: $since, to: $event.time}] | del(.open[$event.blocker])
        else .complete = false end);

def issue_blocked($issue; $receipt; $from; $to):
  $issue.timelineItems as $timeline
  | if $issue.number != ($receipt.issue | tonumber)
      or $timeline.pageInfo.hasPreviousPage != false
      or ($timeline.nodes | type) != "array"
      or ($timeline.nodes | length) != $timeline.totalCount
    then null
    else ($timeline | .nodes |= map(select(.__typename == "LabeledEvent" or .__typename == "UnlabeledEvent"))
      | events) as $labels
    | [ $timeline.nodes[]
        | select(.__typename == "BlockedByAddedEvent" or .__typename == "BlockedByRemovedEvent")
        | {kind: .__typename, time: (.createdAt | timestamp), blocker: .blockingIssue.id} ] as $native
    | if $labels == null or ($labels | length) + ($native | length) != $timeline.totalCount
        or any($native[]; .time == null or (.blocker | type) != "string" or .blocker == "")
      then null
      else ($native | native_links) as $links
      | if ($links.complete | not) or ($links.open | length) != $issue.blockedBy.totalCount
          or any($links.removed[]; overlap(.from; .to; $from; $to) > 0)
          or any($links.open[]; overlap(.; $to; $from; $to) > 0)
        then null else blocked_seconds($labels; $from; $to) end
      end
    end;

def elapsed_and_blocked($proof; $receipt; $from; $to):
  if $from == null then null
  else {elapsed: ($to - $from), blocked: (try issue_blocked($proof.blocks; $receipt; $from; $to) catch null)} end;

def claim_stages($draft):
  (claim_receipt // null) as $receipt
  | if $draft.initial != true or $receipt == null then {}
    else (($claims[0] // {})[.id]) as $proof
      | original_claim($proof; $receipt) as $start
      | if $start == null or $start > $draft.at then {}
        else (try ready_entry($proof.issue; $receipt; $start) catch null) as $ready
        | {draft: elapsed_and_blocked($proof; $receipt; $start; $draft.at),
           wait: elapsed_and_blocked($proof; $receipt; $ready; $start)}
        end
    end;

# The first release whose tag stands at the merge commit or after it on the default branch has the change.
# A queue makes the merge commit before it merges, so the commits are compared and never the merge time.
# Default branches are linear and we release only from them, so the later commit has the earlier one.
# Publication must fall between the merge and the report cutoff, including in a historical replay.
# Null also stands for a change that no release has yet, and for a list that was cut short.
def going_live($repo; $landed; $merged; $end):
  (($found[0] // {})[$repo] // null) as $list
  | [$list.nodes[]?
      | select(.isDraft == false and .isPrerelease == false)
      | {tagged: (.tagCommit.committedDate | timestamp), published: (.publishedAt | timestamp)}] as $all
  | if $landed == null or $list.complete != true or any($all[]; .tagged == null or .published == null) then null
    else ([$all[] | select(.tagged >= $landed and .published >= $merged and .published <= $end) | .published] | min) as $live
      | if $live == null then null else {active: ($live - $merged), blocked: 0} end
    end;

# Only merges into main can start these repositories' releases.
# Documentation, tests and chores ride along with the next release.
def releasable: .baseRefName == "main" and (.title | type) == "string"
  and (.title | test("^((feat|fix|perf|revert)(\\([^)]*\\))?!?|[a-z]+(\\([^)]*\\))?!):"));

# GitHub Pages supplies exact revision evidence independently of release tags.
# Among deployments of the merged revision, use the first observed success.
def pages_seconds($merged; $end):
  .mergeCommit.oid as $oid
  | if .baseRefName != "main" or ($oid | type) != "string" or ($oid | test("^[0-9a-f]{40}$") | not) then null
    else [($deployments[0] // [])[]
      | select(.commitOid == $oid and .environment == "github-pages" and .ref.name == "main")
      | {created: (.createdAt | timestamp), statuses} ] as $matches
      | if any($matches[]; .created == null) then null
        else [$matches[] | select(.created >= $merged and .created <= $end)] as $eligible
        | if any($eligible[]; .statuses.pageInfo.hasNextPage != false or (.statuses.nodes | type) != "array"
              or any(.statuses.nodes[]; (.state | type) != "string" or (.createdAt | timestamp) == null)) then null
          else ([$eligible[] | .created as $created | .statuses.nodes[]
            | select(.state == "SUCCESS") | .createdAt | timestamp | select(. >= $created and . <= $end)]
            | min) as $live
          | if $live == null then null else $live - $merged end
          end
        end
    end;

# A queue deployment can finish before GitHub records the merge. The signed
# difference preserves that ordering and only uses the exact merged revision.
def production_seconds($landed; $merged; $end):
  if .baseRefName != "main" or $landed == null then null
  else (($production[0] // {})[(.mergeCommit.oid // "")] // []) as $times
    | ([$times[] | select(type == "number" and . >= $landed and . <= $end)] | min) as $live
    | if $live == null then null else $live - $merged end
  end;

def stages($end):
  .repository.nameWithOwner as $repo
  | releasable as $releasable
  | (.createdAt | timestamp) as $created
  | (.mergedAt | timestamp) as $merged
  | (if $repo == "devantler-tech/khoist" then try (pages_seconds($merged; $end)) catch null else null end) as $pages
  | (.commits.nodes[0].commit.committedDate | timestamp) as $head
  | (.mergeCommit.committedDate | timestamp) as $landed
  | (if $repo == "devantler-tech/platform" then try production_seconds($landed; $merged; $end) catch null else null end) as $platform_production
  | (.timelineItems | events) as $events
  | draft_opened($events; $created; $merged) as $draft
  | claim_stages($draft) as $claim
  | ([$events[]?
      | select(.kind == "AddedToMergeQueueEvent" and .time >= $head and .time <= $merged)
      | .time] | min) as $ready
  | if $head == null or $ready == null or $events == null then
      {repo: $repo, review: null, queue: null}
    else {repo: $repo, review: stage($events; $head; $ready), queue: stage($events; $ready; $merged)}
    end
  # When the final commit predates opening the draft, there were no post-draft commits.
  | .claim = $claim.draft
  | .waiting = $claim.wait
  | .releasable = $releasable
  | .live = if $releasable then going_live($repo; $landed; $merged; $end) else null end
  | .pages = $pages
  | .production = $platform_production
  | .working = if $draft == null or $head == null or $head > $merged then null
    else stage($events; $draft.at; ([$draft.at, $head] | max))
    end;

def percentiles:
  sort as $values | length as $n
  | if $n == 0 then {p50: "UNKNOWN", p90: "UNKNOWN"}
    else {p50: (($values[(($n - 1) / 2 | floor)] + $values[($n / 2 | floor)]) / 2),
      p90: $values[(($n * 0.9 | ceil) - 1)]}
    end;

def summarize:
  length as $total
  | map(select(. != null)) as $known
  | {
      known: ($known | length),
      unknown: ($total - ($known | length)),
      active_seconds: ($known | map(.active) | percentiles),
      blocked_seconds: ($known | map(.blocked) | percentiles)
    };

def summarize_claims:
  length as $total
  | map(select(. != null)) as $known
  | ($known | map(.blocked | select(. != null))) as $blocked
  | {known: ($known | length), unknown: ($total - ($known | length)),
     elapsed_seconds: ($known | map(.elapsed) | percentiles),
     blocked_known: ($blocked | length), blocked_unknown: ($total - ($blocked | length)),
     blocked_seconds: ($blocked | percentiles)};

def summarize_elapsed:
  length as $total
  | map(select(. != null))
  | {known: length, unknown: ($total - length), elapsed_seconds: percentiles};

($now | timestamp) as $end
| ($end - ($days * 86400)) as $start
| merged_rows
| map(select((.mergedAt | timestamp) >= $start and (.mergedAt | timestamp) <= $end))
| if $mode == "claim-batches" then
    [ .[] | claim_receipt ] | group_by([.repo, .oid]) | map(select(length == 1) | .[0])
    | range(0; length; 8) as $offset | .[$offset:$offset+8]
  else map(stages($end)) as $rows | {
    merged: ($rows | length),
    repositories: ($rows | group_by(.repo) | map({
      repository: .[0].repo,
      ready_to_claim: (map(.waiting) | summarize_claims),
      claim_to_first_draft: (map(.claim) | summarize_claims),
      working_and_correcting: (map(.working) | summarize),
      checks_and_review: (map(.review) | summarize),
      merge_queue: (map(.queue) | summarize),
      waiting_for_release: (map(select(.releasable) | .live) | summarize),
      merge_to_pages_deployment: (map(.pages) | summarize_elapsed)
    } + (if .[0].repo == "devantler-tech/platform" then
      {merge_to_production_deployment: (map(.production) | summarize_elapsed)}
    else {} end)))
  } end
