#!/bin/bash
#
# Tells you why a link sent with ddScan did or did not go out with a preview.
#
# Runs on the Mac the BlueBubbles server runs on, against that server's API. It needs nothing
# a stock macOS lacks (bash 3.2, curl, plutil, lsof, sqlite3) and no checkout, so the one file
# can be sent to somebody else as it is.
#
# What it does, in order:
#
#   1. Environment. The macOS release, the server's own report (server/info), the build of the
#      running app, which ddScan implementation the helper in that build has, and whether the
#      helper Messages has LOADED is that build. Messages keeps the helper it was launched
#      with, so an updated app beside a Messages that was never relaunched runs the old code.
#   2. Sends, each with ddScan on, to the chat you name (three messages by default):
#        text       POST /message/text, the message is only the link
#        mixed      POST /message/text, words around the link
#        multipart  POST /message/multipart, one part that is only the link
#      The official client sends ddScan for any text that CONTAINS a link, and switches to
#      multipart when a message has mentions, so all three are shapes a user produces.
#      One more case runs only when asked for, because it needs you at the keyboard:
#        typed      you paste a link into Messages.app's own compose field and send it
#      It is the comparison: what Messages itself produces on this Mac, with no server involved.
#   3. For each send: whether the server answered, how long it took, and whether the answer
#      carries the tempGuid that was sent. Then it finds every message that actually landed, by
#      a tag on the link, whatever the server answered, and says whether the GUID the server
#      returned is one of them. A send that works in Messages and never answers, or answers
#      with a GUID that never lands, leaves a client with a message it cannot match.
#   4. Reads the landed message back (GET /message/:guid with payloadData and attachments, and
#      chat.db too when this terminal can read it) and classifies it:
#        COMPLETE     a URL balloon whose payload has LPLinkMetadata, with image attachments
#        PLACEHOLDER  a URL balloon with no metadata: the recipient sees "Tap to load preview"
#        PLAIN        no balloon at all: the link went out as text
#   5. The server's own log for the run: every warning and error, and every line about a send
#      or the helper, from when the probe started. The server's log carries no message text,
#      no address and no secret; a group chat's identifier can appear at debug level, so the
#      probe replaces every chat identifier in these lines before they reach the report.
#
# What to expect depends on the helper build, and the probe says which one it found:
#   chatkit  A ddScan send is a ChatKit composition and nothing else, as Messages' own compose
#            field sends it. Measured COMPLETE for all three shapes on macOS 27. On Sequoia
#            "mixed" and "multipart" came out COMPLETE, with the preview arriving a few seconds
#            after the send, and "text" twice came out PLACEHOLDER, each time as the first link
#            sent after a quiet spell; so "text" there is UNSETTLED. NOT MEASURED on Sonoma or
#            Tahoe: there, this run is the measurement.
#   fetch    The build before that: IMCore's scan, plus a preview the helper fetched itself on
#            Sonoma and Sequoia, for the "text" shape only.
#   scan     Older still: IMCore's scan alone, which leaves a placeholder on Sonoma and Sequoia.
#
# A report is written beside where you run it. It holds no password, no chat identifier, no
# server address other than localhost, and no message text other than the test link.
#
# Usage:
#   ddscan-probe.sh --chat 'any;-;someone@example.com' [--url http://localhost:1234]
#                   [--link https://www.apple.com] [--cases text,mixed,multipart,typed]
#                   [--check-only] [--report FILE]
#
# The password is read from BB_PASSWORD, or asked for. It is passed to curl on standard input,
# so it never appears in a process listing.

set -u

SERVER_URL="http://localhost:1234"
CHAT=""
LINK="https://www.apple.com"
CASES="text,mixed,multipart"
CHECK_ONLY=0
REPORT="ddscan-report-$(date +%Y%m%d-%H%M%S).txt"
POLL_SECONDS=30

usage() {
    sed -n '2,/^set -u/p' "$0" | sed -e '/^set -u/d' -e 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --url) SERVER_URL="${2%/}"; shift 2 ;;
        --chat) CHAT="$2"; shift 2 ;;
        --link) LINK="$2"; shift 2 ;;
        --cases) CASES="$2"; shift 2 ;;
        --check-only) CHECK_ONLY=1; shift ;;
        --report) REPORT="$2"; shift 2 ;;
        -h|--help) usage 0 ;;
        *) echo "unknown argument: $1" >&2; usage 2 ;;
    esac
done

if [ "$CHECK_ONLY" -eq 0 ] && [ -z "$CHAT" ]; then
    echo "--chat is required (or pass --check-only to send nothing)" >&2
    exit 2
fi
case "$LINK" in
    http://*|https://*) ;;
    *) echo "--link must be an http(s) URL" >&2; exit 2 ;;
esac

PASSWORD="${BB_PASSWORD:-}"
if [ -z "$PASSWORD" ]; then
    printf "Server password: " >&2
    read -r -s PASSWORD
    echo >&2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ddscan-probe.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
: > "$REPORT"

say() { printf '%s\n' "$*" | tee -a "$REPORT"; }
section() { say ""; say "== $* =="; }

# A JSON string literal. The values passed here are a chat identifier, a URL and a fixed
# sentence, so escaping the backslash and the quote is all that is needed.
json_string() {
    local s="${1//\\/\\\\}"
    printf '"%s"' "${s//\"/\\\"}"
}

# `plutil` reads JSON, and `raw` prints a string, a number, a boolean, or an array's count.
# Prints nothing when the key is missing or null.
json_get() {
    plutil -extract "$2" raw -o - "$1" 2>/dev/null
}

# One API call. The password goes through curl's config on standard input, never argv.
#   api METHOD PATH OUTFILE [BODYFILE]   -> prints the HTTP status
api() {
    local method="$1" path="$2" out="$3" body="${4:-}"
    local args=(-sS -m 120 -X "$method" -o "$out" -w '%{http_code}' -K -)
    if [ -n "$body" ]; then
        args+=(-H 'Content-Type: application/json' --data-binary "@$body")
    fi
    printf 'header = "Authorization: Bearer %s"\n' "$PASSWORD" \
        | curl "${args[@]}" "$SERVER_URL/api/v1/$path" 2>"$WORK/curl.err"
}

# The server address goes in the report only when it is this Mac: a tunnel URL is how a
# server is reached from anywhere, and a report gets passed around.
case "$SERVER_URL" in
    http://localhost*|http://127.0.0.1*|https://localhost*|https://127.0.0.1*)
        SHOWN_URL="$SERVER_URL" ;;
    *) SHOWN_URL="(a remote address, not recorded)" ;;
esac

# Which ddScan implementation a helper dylib has, from the selector names compiled into it.
# The current build calls neither of the first two: it hands the text to ChatKit, whose
# `messagesFromComposition:` every build has (attachments use it), so its presence alone
# proves nothing and the test is the absence of the other two. A build from before ddScan was
# handled at all lacks both too and reads as "chatkit", which is why the report also carries
# the file's digest: whoever sent the build can match it against what they sent.
FETCH_MARKER="dataRepresentationWithOutOfLineAttachments:"
SCAN_MARKER="scanMessage:outgoing:waitUntilDone:completionBlock:"
helper_kind() {
    if [ ! -f "$1" ]; then echo "unknown"
    elif grep -q -a "$FETCH_MARKER" "$1"; then echo "fetch"
    elif grep -q -a "$SCAN_MARKER" "$1"; then echo "scan"
    else echo "chatkit"
    fi
}
describe_kind() {
    case "$1" in
        chatkit) echo "ChatKit composition: no IMCore scan, no fetch of its own (the current build)" ;;
        fetch) echo "IMCore scan plus its own preview fetch (the build before ChatKit)" ;;
        scan) echo "IMCore scan only (an older build)" ;;
        *) echo "unknown (no helper file to read)" ;;
    esac
}
HELPER_KIND="unknown"
LOG_FILE="$HOME/Library/Logs/bluebubbles-server/main.log"
RUN_STARTED="$(date '+%Y-%m-%d %H:%M:%S')"

# ---------------------------------------------------------------------------------------------
section "Environment"

OS_VERSION="$(sw_vers -productVersion)"
OS_MAJOR="${OS_VERSION%%.*}"
say "macOS          $OS_VERSION ($(sw_vers -buildVersion)), $(uname -m)"
say "probe run      $(date -u +%Y-%m-%dT%H:%M:%SZ)"
say "server         $SHOWN_URL"

STATUS="$(api GET server/info "$WORK/info.json")"
if [ "$STATUS" != "200" ]; then
    say "server/info    HTTP ${STATUS:-none}: $(cat "$WORK/curl.err" 2>/dev/null)"
    say "               (is the server running, and is the password right?)"
    exit 1
fi
# server_version is what a client is shown and can be held back for compatibility;
# server_build_version is the build itself.
SERVER_VERSION="$(json_get "$WORK/info.json" data.server_version)"
SERVER_BUILD="$(json_get "$WORK/info.json" data.server_build_version)"
PRIVATE_API="$(json_get "$WORK/info.json" data.private_api)"
HELPER_CONNECTED="$(json_get "$WORK/info.json" data.helper_connected)"
say "server_version $SERVER_VERSION (build version ${SERVER_BUILD:-not reported})"
say "private_api    $PRIVATE_API"
say "helper         ${HELPER_CONNECTED:-unknown} (connected)"

# The running app, found by its process rather than by where it is usually installed.
APP_BUNDLE=""
while read -r path; do
    case "$path" in
        */Contents/MacOS/BlueBubbles|*/Contents/MacOS/bluebubbles-server)
            candidate="${path%/Contents/MacOS/*}"
            # The CLI runs from a bundle nested inside the app; report the outer one.
            case "$candidate" in */Contents/Helpers/*) candidate="${candidate%/Contents/Helpers/*}" ;; esac
            APP_BUNDLE="$candidate"
            break ;;
    esac
done < <(ps -axo comm=)

BUNDLE_HELPER=""
if [ -n "$APP_BUNDLE" ]; then
    BUILD="$(plutil -extract CFBundleVersion raw -o - "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null)"
    SHORT="$(plutil -extract CFBundleShortVersionString raw -o - "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null)"
    say "running app    ${SHORT:-?} (build ${BUILD:-?})"
    BUNDLE_HELPER="$APP_BUNDLE/Contents/Frameworks/libBlueBubblesHelper.dylib"
    if [ -f "$BUNDLE_HELPER" ]; then
        HELPER_KIND="$(helper_kind "$BUNDLE_HELPER")"
        say "app's helper   $(describe_kind "$HELPER_KIND")"
    else
        say "app's helper   not found in the bundle"
    fi
else
    say "running app    not found (a server run from a build directory is not looked for)"
fi

MESSAGES_PID="$(pgrep -x Messages | head -1)"
LOADED_HELPER=""
if [ -n "$MESSAGES_PID" ]; then
    LOADED_HELPER="$(lsof -p "$MESSAGES_PID" -Fn 2>/dev/null | sed -n 's/^n//p' \
        | grep 'libBlueBubblesHelper\.dylib$' | head -1)"
    STARTED="$(ps -o lstart= -p "$MESSAGES_PID" | sed -e 's/^ *//' -e 's/ *$//')"
    STARTED_EPOCH="$(date -j -f "%a %b %e %H:%M:%S %Y" "$STARTED" +%s 2>/dev/null)"
    say "Messages       running since $STARTED"
    if [ -z "$LOADED_HELPER" ]; then
        say "loaded helper  NONE: Messages is running without the helper, so ddScan cannot work"
    else
        if [ "$LOADED_HELPER" = "$BUNDLE_HELPER" ]; then
            say "loaded helper  the running app's"
        else
            say "loaded helper  a different file from the running app's"
        fi
        # What Messages runs is what decides the result, so this one wins over the bundle's.
        HELPER_KIND="$(helper_kind "$LOADED_HELPER")"
        say "               on disk: $(describe_kind "$HELPER_KIND")"
        say "               sha256 $(shasum -a 256 "$LOADED_HELPER" 2>/dev/null | cut -c1-16), modified $(stat -f %Sm "$LOADED_HELPER" 2>/dev/null)"
        MODIFIED="$(stat -f %m "$LOADED_HELPER" 2>/dev/null)"
        if [ -n "$STARTED_EPOCH" ] && [ -n "$MODIFIED" ] && [ "$MODIFIED" -gt "$STARTED_EPOCH" ]; then
            say "               but the file changed AFTER Messages started, so Messages is"
            say "               running the helper that was there before. Restart the server"
            say "               (it relaunches Messages) and run this again."
        fi
    fi
else
    say "Messages       not running"
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    say ""
    say "Report: $REPORT (--check-only: nothing was sent)"
    exit 0
fi

if [ "$PRIVATE_API" != "true" ] || [ "$HELPER_CONNECTED" != "true" ]; then
    say ""
    say "The Private API is not connected, and ddScan needs it. Nothing was sent."
    exit 1
fi

# chat.db, read-only, when this terminal has Full Disk Access. The API answer is enough on its
# own; this is the same row without the server in between.
CHAT_DB="$HOME/Library/Messages/chat.db"
if sqlite3 -readonly "file:$CHAT_DB?mode=ro" "select 1" >/dev/null 2>&1; then
    HAVE_DB=1
else
    HAVE_DB=0
    say "chat.db        not readable from this terminal (no Full Disk Access); using the API only"
fi

# ---------------------------------------------------------------------------------------------
# Classifies one message from the API's answer (and chat.db's, when readable). Prints one of
# COMPLETE, PLACEHOLDER, PLAIN or PENDING, and writes what it saw to $WORK/detail: it runs
# inside a command substitution, so a variable it set would not reach the caller.
#
# A complete payload and a placeholder both carry the richLinkIsPlaceholder key; only the
# complete one archives an LPLinkMetadata, so that class name is the test.
classify() {
    local guid="$1" file="$WORK/msg.json"
    local status balloon attachments has_meta DETAIL
    status="$(api GET "message/$guid?with=payloadData,attachment" "$file")"
    if [ "$status" != "200" ]; then
        echo "api: HTTP ${status:-none} reading the message back" > "$WORK/detail"
        echo "PENDING"
        return
    fi
    balloon="$(json_get "$file" data.balloonBundleId)"
    attachments="$(json_get "$file" data.attachments)"
    grep -q 'LPLinkMetadata' "$file" && has_meta=1 || has_meta=0

    DETAIL="api: balloon=${balloon:-none} attachments=${attachments:-0} metadata=$has_meta"
    if [ "$HAVE_DB" -eq 1 ] && [[ "$guid" =~ ^[A-Za-z0-9:/_-]+$ ]]; then
        local row
        row="$(sqlite3 -readonly "file:$CHAT_DB?mode=ro" \
            "select ifnull(m.balloon_bundle_id,'none'), ifnull(length(m.payload_data),0),
                    (select count(*) from message_attachment_join j where j.message_id = m.ROWID),
                    m.error
             from message m where m.guid = '$guid'" 2>/dev/null)"
        [ -n "$row" ] && DETAIL="$DETAIL | chat.db: balloon|payload bytes|attachments|error = $row"
    fi
    echo "$DETAIL" > "$WORK/detail"

    if [ -z "$balloon" ] || [ "$balloon" != "com.apple.messages.URLBalloonProvider" ]; then
        echo "PLAIN"
    elif [ "$has_meta" -eq 1 ]; then
        echo "COMPLETE"
    else
        echo "PLACEHOLDER"
    fi
}

# Sends one case. Writes what happened to $WORK/sent-<case>: the HTTP status, the seconds the
# server took to answer, the GUID it answered with, and whether its tempGuid is the one sent.
# The send can succeed in Messages and still fail here (no answer, or an answer naming a GUID
# that never lands), which is why the row is looked for separately, by its tag, afterwards.
send_case() {
    # Separate statements: a `local` expands every word before it assigns any, so a path built
    # from `$name` in the same statement would read the caller's variable, not this one.
    local name="$1" tag="$2"
    local body="$WORK/body-$name.json" out="$WORK/send-$name.json"
    local temp link="$LINK" status began elapsed guid echoed reason
    temp="temp-$(uuidgen)"
    # The tag goes on the link as a query, so each case's URL is its own (nothing answered from
    # a cache) and the row can be found by it whatever the API says.
    case "$link" in *\?*) link="$link&bbtest=$tag" ;; *) link="$link?bbtest=$tag" ;; esac
    if [ "$name" = "typed" ]; then
        # Nothing goes through the server: the person sends it from Messages, and the row is
        # found by its tag like any other. The link is put on the clipboard to paste.
        printf '%s' "$link" | pbcopy 2>/dev/null
        {
            echo ""
            echo "  In Messages.app, open the same chat, paste this link into the compose field"
            echo "  (it is on the clipboard), wait for the preview to appear in the field if one"
            echo "  does, and send it:"
            echo ""
            echo "    $link"
            echo ""
            printf "  Press Return here once it is sent... "
        } > /dev/tty
        read -r _ < /dev/tty
        {
            echo "status=typed"
            echo "elapsed=0"
            echo "guid="
            echo "echoed=n/a"
            echo "reason="
        } > "$WORK/sent-$name"
        return
    fi
    case "$name" in
        text)
            printf '{"chatGuid":%s,"tempGuid":%s,"method":"private-api","ddScan":true,"message":%s}' \
                "$(json_string "$CHAT")" "$(json_string "$temp")" "$(json_string "$link")" > "$body"
            route="message/text" ;;
        mixed)
            printf '{"chatGuid":%s,"tempGuid":%s,"method":"private-api","ddScan":true,"message":%s}' \
                "$(json_string "$CHAT")" "$(json_string "$temp")" \
                "$(json_string "BB test ddScan mixed $tag $link")" > "$body"
            route="message/text" ;;
        multipart)
            printf '{"chatGuid":%s,"tempGuid":%s,"method":"private-api","ddScan":true,"parts":[{"partIndex":0,"text":%s}]}' \
                "$(json_string "$CHAT")" "$(json_string "$temp")" "$(json_string "$link")" > "$body"
            route="message/multipart" ;;
    esac
    began="$(date +%s)"
    status="$(api POST "$route" "$out" "$body")"
    elapsed=$(( $(date +%s) - began ))
    guid=""; echoed="n/a"; reason=""
    if [ "$status" = "200" ]; then
        guid="$(json_get "$out" data.guid)"
        case "$(json_get "$out" data.tempGuid)" in
            "$temp") echoed="matches" ;;
            "") echoed="MISSING" ;;
            *) echoed="DIFFERENT" ;;
        esac
    else
        reason="$(json_get "$out" error.message)"
        [ -z "$reason" ] && reason="$(json_get "$out" message)"
        [ -z "$reason" ] && reason="$(cat "$WORK/curl.err" 2>/dev/null)"
    fi
    {
        echo "status=${status:-none}"
        echo "elapsed=$elapsed"
        echo "guid=$guid"
        echo "echoed=$echoed"
        echo "reason=$reason"
    } > "$WORK/sent-$name"
}

# Every message this run sent with `tag` in it, oldest first, one GUID per line: from chat.db
# when it is readable and from the API otherwise. There can be more than one: Messages sends
# words around a link as two messages, the words and then the link on its own. The server
# answers with the first, and announces the second without a tempGuid, as the reference does.
find_rows() {
    local tag="$1" since="$2"
    if [ "$HAVE_DB" -eq 1 ]; then
        sqlite3 -readonly "file:$CHAT_DB?mode=ro" \
            "select guid from message
             where is_from_me = 1
               and date >= ($since - 978307200 - 5) * 1000000000
               and (instr(ifnull(text, ''), '$tag') > 0
                    or instr(ifnull(attributedBody, x''), cast('$tag' as blob)) > 0)
             order by date asc" 2>/dev/null
        return
    fi
    local body="$WORK/query.json" out="$WORK/query-out.json" count i
    printf '{"chatGuid":%s,"after":%s,"limit":15,"sort":"ASC","with":["attributedBody"]}' \
        "$(json_string "$CHAT")" "$(( (since - 5) * 1000 ))" > "$body"
    [ "$(api POST message/query "$out" "$body")" = "200" ] || return
    count="$(json_get "$out" data)"
    i=0
    while [ "$i" -lt "${count:-0}" ]; do
        if plutil -extract "data.$i" json -o - "$out" 2>/dev/null | grep -q "$tag"; then
            json_get "$out" "data.$i.guid"
            echo
        fi
        i=$((i + 1))
    done
}

# What each case should produce, for the helper build found and this release. UNMEASURED is an
# honest answer, not a failure: it means nobody has run this case on this release yet, and the
# result line above it is the first measurement. UNSETTLED means it has been run and the
# results so far disagree with each other or have no explanation yet.
expected_for() {
    local name="$1"
    if [ "$name" = "typed" ]; then
        echo "(Messages itself)"
        return
    fi
    case "$HELPER_KIND" in
        chatkit)
            if [ "$OS_MAJOR" -ge 27 ]; then echo "COMPLETE"
            elif [ "$OS_MAJOR" -eq 15 ] && [ "$name" = "text" ]; then echo "UNSETTLED"
            elif [ "$OS_MAJOR" -eq 15 ]; then echo "COMPLETE"
            else echo "UNMEASURED"; fi ;;
        fetch)
            if [ "$OS_MAJOR" -ge 26 ] || [ "$name" = "text" ]; then echo "COMPLETE"; else echo "PLACEHOLDER"; fi ;;
        scan)
            if [ "$OS_MAJOR" -ge 26 ]; then echo "COMPLETE"; else echo "PLACEHOLDER"; fi ;;
        *) echo "UNKNOWN" ;;
    esac
}

field() { sed -n "s/^$2=//p" "$WORK/sent-$1"; }

# ---------------------------------------------------------------------------------------------
section "Sends (link: $LINK)"
say "Each case sends one real message to the chat you named."

STAMP="$(date +%H%M%S)"
SUMMARY="$(printf '%-10s %-12s %-6s %-22s %-12s %s' case answer rows "returned guid" result expected)\n"
IFS=',' read -r -a CASE_LIST <<< "$CASES"
for name in "${CASE_LIST[@]}"; do
    case "$name" in text|mixed|multipart|typed) ;; *) say "unknown case '$name', skipped"; continue ;; esac
    say ""
    say "[$name]"
    TAG="$STAMP-$name"
    SINCE="$(date +%s)"
    send_case "$name" "$TAG"
    STATUS="$(field "$name" status)"
    ELAPSED="$(field "$name" elapsed)"
    RETURNED="$(field "$name" guid)"
    if [ "$STATUS" = "typed" ]; then
        say "  sent from Messages.app by hand; the server was not involved"
    elif [ "$STATUS" = "200" ]; then
        say "  answer: HTTP 200 after ${ELAPSED}s, tempGuid $(field "$name" echoed)"
        say "  returned guid: ${RETURNED:-NONE}"
    else
        say "  answer: HTTP $STATUS after ${ELAPSED}s: $(field "$name" reason)"
    fi

    # Messages writes a row before its payload, and a second message after the first, so the
    # rows are looked for again on every pass until one is a complete preview or the window
    # closes. The case's result is the best any of its rows reached.
    RESULT="NOT FOUND"
    waited=0
    while :; do
        find_rows "$TAG" "$SINCE" | sed '/^$/d' > "$WORK/rows"
        RESULT="NOT FOUND"
        : > "$WORK/rows-detail"
        while read -r row; do
            kind="$(classify "$row")"
            marker=""
            [ "$row" = "$RETURNED" ] && marker=" (the returned guid)"
            echo "    $row$marker: $kind" >> "$WORK/rows-detail"
            echo "      $(cat "$WORK/detail" 2>/dev/null)" >> "$WORK/rows-detail"
            case "$kind:$RESULT" in
                COMPLETE:*) RESULT="COMPLETE" ;;
                PLACEHOLDER:COMPLETE) ;;
                PLACEHOLDER:*) RESULT="PLACEHOLDER" ;;
                PLAIN:"NOT FOUND"|PENDING:"NOT FOUND") RESULT="$kind" ;;
            esac
        done < "$WORK/rows"
        [ "$RESULT" = "COMPLETE" ] && break
        [ "$waited" -ge "$POLL_SECONDS" ] && break
        sleep 3
        waited=$((waited + 3))
    done

    ROWS="$(wc -l < "$WORK/rows" | tr -d ' ')"
    say "  landed: $ROWS message(s) carrying this run's tag, after ${waited}s"
    [ -s "$WORK/rows-detail" ] && cat "$WORK/rows-detail" | tee -a "$REPORT"
    if [ "$STATUS" = "typed" ]; then
        GUIDS="n/a"
    elif [ -z "$RETURNED" ]; then
        GUIDS="NONE"
    elif grep -qx "$RETURNED" "$WORK/rows"; then
        GUIDS="landed"
    else
        GUIDS="NEVER LANDED"
        say "  the guid the server returned is not any message that landed"
    fi
    if [ "$ROWS" -gt 1 ]; then
        say "  more than one message: Messages split the send. The server answers with one of"
        say "  them; the others are announced without a tempGuid, which is expected, and a client"
        say "  draws them as new messages once its match window passes"
    fi
    EXPECTED="$(expected_for "$name")"
    say "  result: $RESULT; expected on macOS $OS_MAJOR: $EXPECTED"
    SUMMARY="$SUMMARY$(printf '%-10s %-12s %-6s %-22s %-12s %s' "$name" "$STATUS/${ELAPSED}s" "$ROWS" "$GUIDS" "$RESULT" "$EXPECTED")\n"
    # A pause between sends, so the messages do not land as a burst.
    sleep 2
done

# The server's log from when the probe started: what the helper and the send path said,
# including a refusal ("ChatKit will not send this composition") that an HTTP status alone
# does not explain. Lines compare as text because each begins "[YYYY-MM-DD HH:MM:SS".
section "Server log since $RUN_STARTED"
if [ -r "$LOG_FILE" ]; then
    awk -v since="[$RUN_STARTED" 'substr($0, 1, 20) >= since' "$LOG_FILE" \
        | grep -i -E '\]\[(warning|error|critical)\]|send|compos|helper|private.?api|ddscan' \
        | sed -E 's/(chat|chatGuid|guid)=(any|iMessage|SMS|RCS);[^ ]*/\1=(a chat)/g' \
        | tail -80 > "$WORK/log"
    if [ -s "$WORK/log" ]; then
        tee -a "$REPORT" < "$WORK/log"
    else
        say "(nothing relevant; the server may be logging at a level above debug)"
    fi
else
    say "(no log at $LOG_FILE)"
fi

section "Summary"
say "helper build   $HELPER_KIND"
printf '%b' "$SUMMARY" | tee -a "$REPORT"
say ""
say "Report: $REPORT"
