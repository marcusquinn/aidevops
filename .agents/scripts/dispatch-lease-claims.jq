def trusted_author($assoc; $login):
    $assoc == "OWNER" or $assoc == "MEMBER" or $assoc == "COLLABORATOR"
    or (($assoc == "CONTRIBUTOR" or $assoc == "NONE")
        and $login != ""
        and (($ARGS.named.permission_trusted_authors // []) | index($login) != null));

def field($body; $name):
    ((try ($body | capture("(^|[[:space:]])" + $name + "=(?<value>[^[:space:]]+)").value) catch "") // "");

def author_login:
    .author // .user.login // "";

# Encode tuples rather than joining fields: marker values can contain delimiters.
def lease_key($author; $token; $device; $session):
    ["lease", $author, $token, $device, $session] | tojson;

def release_key($author; $id; $nonce; $runner):
    ["release", $author, ($id | tostring), $nonce, $runner] | tojson;

# Only inspect author metadata on comments that actually carry a marker.
def trusted_event_author:
    author_login as $author
    #aidevops:trust-boundary
    | select($author != "" and trusted_author((.author_association // ""); $author))
    | $author;

def lease_event($body):
    select($body | test("(^|[[:space:]])DISPATCH_LEASE[[:space:]]+phase="; "i"))
    | trusted_event_author as $author
    | field($body; "phase") as $phase
    | select($phase == "prelaunch" or $phase == "ready" or $phase == "terminal")
    | field($body; "lease_token") as $token
    | select($token != "")
    | field($body; "attempt_id") as $attempt_id
    | {key:lease_key($author; $token; field($body; "device"); field($body; "session")),
       phase:$phase, expires:(field($body; "expires_at") | tonumber? // 0),
       attempt_id:(if $attempt_id == "" then "unknown" else $attempt_id end)};

def release_event($body):
    select($body | test("(^|[[:space:]])CLAIM_RELEASED([[:space:]]|$)"; "i"))
    | trusted_event_author as $author
    | field($body; "claim_id") as $claim_id
    | field($body; "nonce") as $nonce
    | field($body; "runner") as $runner
    | select($claim_id != "" and $nonce != "" and $runner != "")
    | {key:release_key($author; $claim_id; $nonce; $runner),
       phase:"terminal", expires:0, attempt_id:"release"};

def comment_events:
    . as $comment
    | (.body // "") as $body
    | (lease_event($body), release_event($body))
    | . + {at:($comment.created_at // ""), epoch:($comment.created_at | fromdateiso8601? // 0),
           id:($comment.id | tonumber? // 0)};

input as $claims |
input as $comments |
($claims
 | map(. as $comment
       | ($comment.body // "") as $body
       | select($body | test("(^|[[:space:]])DISPATCH_CLAIM[[:space:]]+nonce="; "i"))
       | (field($body; "nonce")) as $nonce
       | (field($body; "runner")) as $runner
       | (field($body; "ts")) as $ts
       | (field($body; "version")) as $version
       | (field($body; "lease_token")) as $lease_token
       | (field($body; "device")) as $device
       | (field($body; "session")) as $session
       | (field($body; "expires_at")) as $expires
       | {
           id: $comment.id,
           nonce: $nonce,
           runner: $runner,
           ts: $ts,
           version: (if $version == "" then "unknown" else $version end),
           lease_token: $lease_token,
           device: (if $device == "" then "legacy" else $device end),
           session: $session,
            claim_author: ($comment | author_login),
            claim_association: ($comment.author_association // ""),
           lease_expires_at: ($expires | tonumber? // 0),
           created_at: ($comment.created_at // ""),
           created_epoch: ($comment.created_at | fromdateiso8601? // 0)
         }
       #aidevops:trust-boundary
       | select(.nonce != "" and .runner != "" and .ts != "")
       | select(.claim_author != "" and .claim_author == .runner)
        | select(trusted_author(.claim_association; .claim_author))
   )) as $parsed_claims |
# Keep every event in snapshot order, including comments carrying both markers.
([select($parsed_claims != []) | $comments[] | comment_events]
 | group_by(.key)
 | map({key: .[0].key, value: .})
 | from_entries) as $index |
[$parsed_claims[]
 | . as $claim
 | [$claim.created_epoch, ($claim.id | tonumber? // 0)] as $order
 # Lease events precede releases on exact ties, as in the original stable sort.
 | (($index[lease_key(.claim_author; .lease_token; .device; .session)] // [])
    + ($index[release_key(.claim_author; .id; .nonce; .runner)] // [])
    | map(select([.epoch, .id] > $order))
    | sort_by([.epoch, .id])) as $events
  # GH#42979: an exact-match terminal event (CLAIM_RELEASED or DISPATCH_LEASE
  # phase=terminal, already trust-filtered above) retires the claim even after
  # its lease expired, e.g. a release delivered by the retry queue. Terminal
  # only retires a lock; late prelaunch/ready renewals stay ignored.
  | (reduce $events[] as $event
       ({phase:"prelaunch", expires:$claim.lease_expires_at, terminal_at:"", terminal_id:0, terminal_attempt_id:""};
        if .phase == "terminal" then .
        elif $event.phase != "terminal" and .expires > 0 and .expires < $event.epoch then .
       elif $event.phase == "prelaunch" and .phase == "prelaunch" and $event.expires >= $event.epoch
         then .phase="prelaunch" | .expires=$event.expires
       elif $event.phase == "ready" and .phase == "prelaunch" and $event.expires >= $event.epoch
         then .phase="ready" | .expires=$event.expires
       elif $event.phase == "terminal" and (.phase == "prelaunch" or .phase == "ready")
         then .phase="terminal" | .expires=0 | .terminal_at=$event.at | .terminal_id=$event.id | .terminal_attempt_id=$event.attempt_id
       else . end)) as $state
 | $claim + {age_seconds: ($now - $claim.created_epoch), lease_phase:$state.phase,
             lease_expires_at:$state.expires, lease_terminal_at:$state.terminal_at,
             lease_terminal_id:$state.terminal_id, lease_terminal_attempt_id:$state.terminal_attempt_id}
] |
map(select(.age_seconds >= 0 and (.age_seconds <= $max_age or (.lease_phase == "ready" and .lease_expires_at >= $now)))) |
(if $include_terminal then . else
    map(select(.lease_phase != "terminal" and ((.lease_expires_at // 0) == 0 or .lease_expires_at >= $now)))
 end) |
sort_by([.created_at, .nonce])
