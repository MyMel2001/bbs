#!/usr/bin/env bash
# bbs.sh - a telnet bulletin board for macOS and Linux (ncat + bash + awk)
#
#   bash bbs.sh            start listening (creates any missing files first)
#   bash bbs.sh session    internal: ncat runs this once per caller
#
# Needs: ncat (nmap), awk, curl, jq.   Optional: Ollama, for the sysop bot.

export LC_ALL=C
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR" || exit 1

# ============================================================ helpers
lower()        { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
say()          { printf '%s\r\n' "$*"; }
clear_screen() { printf '\033[2J\033[H'; }
log_event()    { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$DIR/logs/access.log"; }
seed()         { [ -e "$1" ] || cat > "$1"; }   # create a file from stdin if it is missing

# Print a text file with CRLF endings, substituting {BBS_NAME} {USER} {BOT}
show_file() {
  local line
  [ -f "$DIR/$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line//'{BBS_NAME}'/$BBS_NAME}
    line=${line//'{USER}'/$USER_NAME}
    line=${line//'{BOT}'/$BOT_USER}
    printf '%s\r\n' "$line"
  done < "$DIR/$1"
}

# Read one caller line into REPLY_LINE. Strips CR and control bytes (telnet IAC noise).
readline() {
  local l
  IFS= read -r -t "${IDLE_TIMEOUT:-900}" l || return 1
  l=${l%$'\r'}
  REPLY_LINE=$(printf '%s' "$l" | tr -cd '\040-\176')
}
ask() {
  printf '%s' "$1"
  readline || { log_event "DROP ${USER_NAME:-anon} ${NCAT_REMOTE_ADDR:-?}"; exit 0; }
}
ask_secret() {                         # ask the server to echo for us, so the client stays quiet
  printf '\377\373\001'                # IAC WILL ECHO
  printf '%s' "$1"
  readline || exit 0
  printf '\377\374\001\r\n'            # IAC WONT ECHO
}
pause() { ask "[ press ENTER ]"; }

# Tiny cross-platform lock (macOS has no flock by default)
acquire() {
  local n=0
  until mkdir "$1" 2>/dev/null; do
    n=$((n + 1))
    [ "$n" -gt 100 ] && rmdir "$1" 2>/dev/null
    sleep 0.05
  done
}
release() { rmdir "$1" 2>/dev/null; }

sha256_hex() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then sha256sum | awk '{print $1}'
  else openssl dgst -sha256 | awk '{print $NF}'; fi
}
hash_pw()    { printf '%s:%s' "$1" "$2" | sha256_hex; }
random_hex() { head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# ============================================================ setup
load_config() {
  . "$DIR/config.env"
  : "${BBS_NAME:=NodeMixaholic BBS}" "${PORT:=8444}" "${BOT_USER:=Samantha}" "${BOT_MODEL:=sparksammy/samantha-4-combo:small}"
  : "${OLLAMA_URL:=http://localhost:11434}" "${COOLDOWN_MIN:=15}" "${COOLDOWN_MAX:=45}"
  : "${IDLE_TIMEOUT:=900}" "${BASIC_MAX_STEPS:=2000000}" "${BASIC_MAX_OUTPUT:=200000}"
  : "${FILES_ENABLED:=1}" "${UPLOADS_DIR:=uploads}" "${MAX_UPLOAD_KB:=512}"
  : "${WEB_ENABLED:=1}" "${WEB_HOME:=https://wiby.me/}" "${WEB_TIMEOUT:=120}"
  BOT_LC=$(lower "$BOT_USER")
  case "$UPLOADS_DIR" in
    /*) UPL=$UPLOADS_DIR ;;
    *)  UPL="$DIR/$UPLOADS_DIR" ;;
  esac
}

init_files() {
  mkdir -p "$DIR/doors" "$DIR/boards" "$DIR/inbox" "$DIR/cooldown" "$DIR/logs"

  seed "$DIR/config.env" <<'EOF'
# BBS settings. Read fresh for every caller, so edits apply immediately.
BBS_NAME="NodeMixaholic BBS"
PORT=8444
BOT_USER="Samantha"              # the sysop bot's username (reserved; @mention it in topics)
BOT_MODEL="sparksammy/samantha-4-combo:small"          # any model you have pulled into Ollama
OLLAMA_URL="http://localhost:11434"
COOLDOWN_MIN=15               # seconds between posts (random between MIN and MAX)
COOLDOWN_MAX=45
IDLE_TIMEOUT=900              # disconnect after this many idle seconds
BASIC_MAX_STEPS=2000000       # sandbox: statements allowed per run
BASIC_MAX_OUTPUT=200000       # sandbox: bytes of output allowed per run
FILES_ENABLED=1               # 0 turns file sharing off completely
UPLOADS_DIR="uploads"         # relative to the BBS folder, or an absolute path
MAX_UPLOAD_KB=512             # largest file a user may share, in kilobytes
EOF

  seed "$DIR/login-screen.txt" <<'EOF'
  +--------------------------------------------------+
  |        W E L C O M E   T O   {BBS_NAME}
  |        dial-up nostalgia, one line at a time
  +--------------------------------------------------+
EOF

  seed "$DIR/welcome.txt" <<'EOF'
Welcome back, {USER}!

  - Mention someone with @name in a topic and they get an inbox notice.
  - Mention @{BOT} in a topic to chat with the sysop's AI bot.
  - You may post once every 15-45 seconds. Be kind.
  - Doors (C64 BASIC programs) live in doors/. The BASIC prompt is a safe sandbox.
  - File sharing is in the [F] menu. Type QUIT at the BASIC prompt to come back.
EOF

  seed "$DIR/goodbye.txt" <<'EOF'
Thanks for calling {BBS_NAME}. Hang up and come back soon!
EOF

  seed "$DIR/ops.txt" <<'EOF'
# Sysops: one lowercase username per line. Lines starting with # are ignored.
# The first account ever registered is added here automatically.
nodemixaholic
EOF

  seed "$DIR/users.db" </dev/null          # username|salt|hash|date
  seed "$DIR/files.db" </dev/null          # filename|uploader|date|bytes

  seed "$DIR/topics.txt" <<'EOF'
# Topics: slug|Title|Description   (edit freely; lines starting with # are ignored)
general|General Chat|Say hello, talk about anything.
retro|Retro Computing|C64, Amiga, Apple II and friends.
tech|Technology|Code, hardware, software and the internet.
linux|Linux|Linux software, kernels, and help.
techhelp|Tech Help|Get tech help from tech nerds.
EOF
  awk -F'|' '!/^[ \t]*#/ && NF >= 2 {print $1}' "$DIR/topics.txt" | while read -r s; do
    [ -e "$DIR/boards/$s.txt" ] || : > "$DIR/boards/$s.txt"
  done

  seed "$DIR/doors/hello.bas" <<'EOF'
10 REM HELLO WORLD DOOR
20 PRINT CHR$(147)
30 PRINT "HELLO FROM C64 BASIC!"
40 PRINT
50 FOR I=1 TO 5
60 PRINT "  ";I;" SQUARED IS ";I*I
70 NEXT I
80 PRINT
90 PRINT "THAT'S ALL, FOLKS."
EOF

  seed "$DIR/doors/guess.bas" <<'EOF'
10 REM GUESS THE NUMBER GAME (1-100)
20 PRINT CHR$(147)
30 N=INT(RND(1)*100)+1
40 T=0
50 PRINT "I'M THINKING OF A NUMBER FROM 1 TO 100."
60 INPUT "YOUR GUESS: ";G
70 T=T+1
80 IF G<N THEN PRINT "TOO LOW.":GOTO 60
90 IF G>N THEN PRINT "TOO HIGH.":GOTO 60
100 PRINT "GOT IT IN";T;"TRIES!"
110 END
EOF
}

# ============================================================ users and login
user_exists() { awk -F'|' -v u="$1" '$1 == u {found = 1} END {exit !found}' "$DIR/users.db"; }

is_op() {
  awk -v u="$USER_NAME" '/^[ \t]*#/ {next} {sub(/[ \t\r]+$/, "")} tolower($0) == u {f = 1} END {exit !f}' "$DIR/ops.txt"
}

inbox_count() {
  local n
  n=$(awk 'END {print NR + 0}' "$DIR/inbox/$USER_NAME.txt" 2>/dev/null)
  echo "${n:-0}"
}

do_login() {
  local u pw rec salt want
  ask "Username: "; u=$(lower "$REPLY_LINE")
  ask_secret "Password: "; pw=$(lower "$REPLY_LINE")
  rec=$(awk -F'|' -v u="$u" '$1 == u {print $2 "|" $3; exit}' "$DIR/users.db")
  if [ -n "$rec" ]; then
    salt=${rec%%|*}; want=${rec#*|}
    if [ "$(hash_pw "$salt" "$pw")" = "$want" ]; then USER_NAME=$u; return 0; fi
  fi
  say "Invalid username or password."
  sleep 1
  return 1
}

do_register() {
  local u p1 p2 salt count
  ask "Pick a username (3-16 letters, digits or _): "; u=$(lower "$REPLY_LINE")
  if [[ ! "$u" =~ ^[a-z0-9_]+$ ]] || [ "${#u}" -lt 3 ] || [ "${#u}" -gt 16 ]; then
    say "Usernames are 3-16 characters: a-z, 0-9 and _."; return 1
  fi
  if [ "$u" = "$BOT_LC" ]; then say "That name belongs to the sysop bot."; return 1; fi
  if user_exists "$u"; then say "That name is taken."; return 1; fi

  ask_secret "Password (4+ characters, case doesn't matter): "; p1=$(lower "$REPLY_LINE")
  if [ "${#p1}" -lt 4 ]; then say "Too short."; return 1; fi
  ask_secret "Type it again: "; p2=$(lower "$REPLY_LINE")
  if [ "$p1" != "$p2" ]; then say "Passwords did not match."; return 1; fi

  salt=$(random_hex)
  acquire "$DIR/.lock-users"
  count=$(awk 'END {print NR + 0}' "$DIR/users.db")
  printf '%s|%s|%s|%s\n' "$u" "$salt" "$(hash_pw "$salt" "$p1")" "$(date '+%Y-%m-%d')" >> "$DIR/users.db"
  [ "$count" -eq 0 ] && echo "$u" >> "$DIR/ops.txt"
  release "$DIR/.lock-users"

  USER_NAME=$u
  [ "$count" -eq 0 ] && say "You are the first user here, so you are the SYSOP."
  return 0
}

login_or_register() {
  while :; do
    clear_screen
    show_file login-screen.txt
    say ""
    say "   [L] Login      [R] Register      [Q] Disconnect"
    ask "Choice: "
    case "$(lower "$REPLY_LINE")" in
      l) do_login && return 0 ;;
      r) do_register && return 0 ;;
      q) return 1 ;;
    esac
  done
}

bye() {
  clear_screen
  show_file goodbye.txt
  log_event "LOGOUT ${USER_NAME:-anon}"
  exit 0
}

# ============================================================ topics and posts
topic_title()   { awk -F'|' -v s="$1" '$1 == s {print $2; exit}' "$DIR/topics.txt"; }
topic_slug_at() { awk -F'|' -v N="$1" '/^[ \t]*#/ || NF < 2 {next} {n++} n == N {print $1; exit}' "$DIR/topics.txt"; }

topic_list() {
  awk -F'|' '/^[ \t]*#/ || NF < 2 {next} {n++; printf "  %2d) %-18s %s\r\n", n, $2, $3}' "$DIR/topics.txt"
}

show_posts() {
  if [ ! -s "$1" ]; then say "  (no posts yet - be the first!)"; return; fi
  tail -n 20 "$1" | awk -F'\t' '{ printf "#%s  %s  <%s>\r\n    %s\r\n", $1, $2, $3, $4 }'
}

# add_post slug author body   -> sets REPLY_ID
add_post() {
  local f="$DIR/boards/$1.txt" lk="$DIR/.lock-board-$1"
  acquire "$lk"
  REPLY_ID=$(awk -F'\t' 'BEGIN {m = 0} $1 + 0 > m {m = $1 + 0} END {print m + 1}' "$f")
  printf '%s\t%s\t%s\t%s\n' "$REPLY_ID" "$(date '+%Y-%m-%d %H:%M')" "$2" "$3" >> "$f"
  release "$lk"
}

# Notify @mentioned users, and wake the bot if it was mentioned.
deliver_mentions() {  # slug author body
  local slug=$1 author=$2 body=$3 n names
  names=$(printf '%s' "$body" | grep -oE '@[A-Za-z0-9_]+' | tr -d '@' | tr '[:upper:]' '[:lower:]' | sort -u)
  for n in $names; do
    if [ "$n" = "$BOT_LC" ]; then
      ( bot_reply "$slug" "$author" "$body" ) </dev/null >/dev/null 2>&1 &
    elif user_exists "$n" && [ "$n" != "$author" ]; then
      printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M')" "$slug" "$author" \
        "$(printf '%s' "$body" | cut -c1-120)" >> "$DIR/inbox/$n.txt"
    fi
  done
}

post_message() {
  local slug=$1 now allowed cool body
  now=$(date +%s)
  allowed=$(cat "$DIR/cooldown/$USER_NAME" 2>/dev/null)
  case "$allowed" in ''|*[!0-9]*) allowed=0 ;; esac
  if [ "$now" -lt "$allowed" ]; then
    say "Slow down! You can post again in $((allowed - now)) seconds."
    pause; return
  fi

  ask "Your message (blank cancels, 300 chars max): "
  body=$(printf '%s' "$REPLY_LINE" | cut -c1-300)
  [ -z "$body" ] && return

  add_post "$slug" "$USER_NAME" "$body"
  cool=$(( RANDOM % (COOLDOWN_MAX - COOLDOWN_MIN + 1) + COOLDOWN_MIN ))
  echo $((now + cool)) > "$DIR/cooldown/$USER_NAME"
  deliver_mentions "$slug" "$USER_NAME" "$body"
  log_event "POST $slug #$REPLY_ID by $USER_NAME"
  say "Posted as #$REPLY_ID. Your next post is available in about $cool seconds."
  pause
}

delete_post() {  # slug id    (sysop)
  local f="$DIR/boards/$1.txt" lk="$DIR/.lock-board-$1" tmp
  [[ "$1" =~ ^[a-z0-9-]+$ ]] || return
  case "$2" in ''|*[!0-9]*) say "Give a numeric post id."; pause; return ;; esac
  acquire "$lk"
  tmp=$(mktemp "$DIR/.tmp.XXXXXX")
  awk -F'\t' -v id="$2" '$1 != id' "$f" > "$tmp" && mv "$tmp" "$f"
  release "$lk"
  log_event "DELETE $1 #$2 by $USER_NAME"
}

view_topic() {
  local slug=$1 f title c
  f="$DIR/boards/$slug.txt"
  title=$(topic_title "$slug")
  while :; do
    clear_screen
    say "== $title ($slug) =="
    show_posts "$f"
    say "--------------------------------------------------------"
    say " [P] post   [R] refresh   [B] back"
    say " Tip: write @name to notify someone, or @$BOT_USER to chat with the bot."
    is_op && say " [D <id>] delete a post (sysop)"
    ask "> "
    c=$(lower "$REPLY_LINE")
    case "$c" in
      p)    post_message "$slug" ;;
      b)    return ;;
      d\ *) is_op && delete_post "$slug" "${c#d }" ;;
    esac
  done
}

topics_menu() {
  local c slug
  while :; do
    clear_screen
    say "== TOPICS =="
    topic_list
    say ""
    ask "Open topic number (B = back): "
    c=$(lower "$REPLY_LINE")
    case "$c" in b|'') return ;; esac
    if [[ "$c" =~ ^[0-9]+$ ]]; then
      slug=$(topic_slug_at "$c")
      [ -n "$slug" ] && view_topic "$slug"
    fi
  done
}

# ============================================================ the sysop bot
bot_reply() {  # slug asker body     (runs in the background)
  local slug=$1 asker=$2 body=$3 f title ctx prompt payload resp reply
  f="$DIR/boards/$slug.txt"
  title=$(topic_title "$slug")
  ctx=$(tail -n 6 "$f" | awk -F'\t' '{ printf "%s: %s\n", $3, $4 }')
  prompt="You are $BOT_USER, the sysop's chat bot on the BBS '$BBS_NAME'. Answer in at most 60 words. Plain text only, no markdown, never use the @ sign.
Topic: $title
Recent posts:
$ctx

$asker wrote to you: $body

Your reply:"

  payload=$(jq -n --arg m "$BOT_MODEL" --arg p "$prompt" '{model: $m, prompt: $p, stream: false}') || return 1
  resp=$(curl -s -m 180 -H 'Content-Type: application/json' -d "$payload" "$OLLAMA_URL/api/generate")
  reply=$(printf '%s' "$resp" | jq -r '.response // empty' 2>/dev/null \
          | tr '\t\r\n' '   ' | tr '@' ' ' | cut -c1-400)
  [ -n "$reply" ] || reply="(my brain is offline right now - ask me again later)"
  add_post "$slug" "$BOT_USER" "$reply"
  log_event "BOT replied in $slug to $asker"
}

# ============================================================ file sharing
uploader_of() {  # filename -> who shared it
  local u
  u=$(awk -F'|' -v n="$1" '$1 == n {print $2; exit}' "$DIR/files.db")
  echo "${u:-unknown}"
}

# Fills the global FILES_ARR and prints a numbered list of shared files.
files_list() {
  local f
  FILES_ARR=()
  for f in "$UPL"/*; do
    [ -f "$f" ] || continue
    FILES_ARR+=("$f")
    say "  $(printf '%2d' "${#FILES_ARR[@]}")) $(printf '%-24s' "$(basename "$f")") $(wc -c < "$f" | tr -d ' ') bytes  by $(uploader_of "$(basename "$f")")"
  done
  [ "${#FILES_ARR[@]}" -eq 0 ] && say "  (no files shared yet)"
}

# file_at <number> -> prints the path of that numbered file, or fails
file_at() {
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  [ "$1" -ge 1 ] && [ "$1" -le "${#FILES_ARR[@]}" ] || return 1
  printf '%s' "${FILES_ARR[$(( $1 - 1 ))]}"
}

# Paste a file as base64 text, then decode it into the uploads folder.
upload_file() {
  local name tmp out limit
  ask "File name (letters, digits, . _ -; 64 max): "; name=$REPLY_LINE
  if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || [[ "$name" == *..* ]]; then
    say "That file name is not allowed."; pause; return
  fi
  if [ -e "$UPL/$name" ]; then say "A file with that name already exists."; pause; return; fi

  say "Paste the file as base64 text, a few lines at a time."
  say "On your computer, make the text with:  base64 < yourfile"
  say "When you are finished, type a single dot on a line by itself."
  tmp=$(mktemp "$DIR/.upl.XXXXXX")
  limit=$(( MAX_UPLOAD_KB * 1400 ))       # base64 is about 4/3 the size of the file
  while :; do
    readline || { rm -f "$tmp"; exit 0; }
    [ "$REPLY_LINE" = "." ] && break
    printf '%s' "$REPLY_LINE" >> "$tmp"
    if [ "$(wc -c < "$tmp" | tr -d ' ')" -gt "$limit" ]; then
      say "Too large. The limit is $MAX_UPLOAD_KB KB."
      rm -f "$tmp"; pause; return
    fi
  done

  out=$(mktemp "$DIR/.dec.XXXXXX")
  if base64 -d < "$tmp" > "$out" 2>/dev/null || base64 -D < "$tmp" > "$out" 2>/dev/null; then
    if [ ! -s "$out" ]; then
      say "Nothing was received."
    elif [ -e "$UPL/$name" ]; then
      say "Someone just uploaded a file with that name."
    else
      mv "$out" "$UPL/$name"
      printf '%s|%s|%s|%s\n' "$name" "$USER_NAME" "$(date '+%Y-%m-%d')" "$(wc -c < "$UPL/$name" | tr -d ' ')" >> "$DIR/files.db"
      log_event "UPLOAD $name by $USER_NAME"
      say "Shared as $name. Thanks!"
    fi
  else
    say "That was not valid base64. Nothing was saved."
  fi
  rm -f "$tmp" "$out"
  pause
}

get_file() {  # path: send the file as base64 so the caller can copy it down
  local p=$1
  say "--- BEGIN $(basename "$p") (base64) ---"
  base64 < "$p" | while IFS= read -r l; do printf '%s\r\n' "$l"; done
  say "--- END ---"
  say "Copy the lines between BEGIN and END, then run: base64 -d  (macOS: base64 -D)"
  pause
}

view_file() {  # path: show a text file, with control bytes removed
  local p=$1
  cat "$p" | tr -cd '\11\12\40-\176'
  echo " "
  pause
}

files_menu() {
  local c cmd arg p
  mkdir -p "$UPL"
  while :; do
    clear_screen
    say "== FILE SHARING ($UPLOADS_DIR) =="
    files_list
    say ""
    say " [U] upload     [G n] get file     [V n] view text file     [B] back"
    is_op && say " [X n] delete file (sysop)"
    ask "> "
    c=$(lower "$REPLY_LINE")
    read -r cmd arg <<<"$c"
    case "$cmd" in
      u)     upload_file ;;
      g)     p=$(file_at "$arg") && get_file "$p" ;;
      v)     p=$(file_at "$arg") && view_file "$p" ;;
      x)     if is_op; then
               p=$(file_at "$arg") && rm -f -- "$p" && log_event "FILEDEL $(basename "$p") by $USER_NAME"
             fi ;;
      b|'')  return ;;
    esac
  done
}

# ============================================================ web browser (w3m, interactive)
web_ok() { [ "$WEB_ENABLED" = 1 ] && command -v w3m >/dev/null 2>&1; }

# Only plain http and https addresses. Blocks file:// and anything that starts with '-'.
valid_url() {
  local re='^https?://[][A-Za-z0-9._~:/?#@!$&*+,;=%()'"'"'-]+$'
  [[ "$1" =~ $re ]]
}

# Adds https:// when the caller typed a bare domain.
normalize_url() {
  case "$1" in
    http://*|https://*) printf '%s' "$1" ;;
    *) printf 'https://%s' "$1" ;;
  esac
}

user_home() {  # the caller's own homepage, or the sysop's default
  local f="$DIR/web/$USER_NAME.home" h
  if [ -s "$f" ]; then
    h=$(head -n 1 "$f")
    if valid_url "$h"; then printf '%s' "$h"; return; fi
  fi
  printf '%s' "$WEB_HOME"
}

# abs_url <base-page> <href>: the absolute http(s) address for a link, or fails for links we skip
abs_url() {
  local base=$1 href=$2 b sh path dir u
  b=${base%%[?#]*}
  sh=$(printf '%s' "$b" | sed -E 's#^(https?://[^/]+).*#\1#')
  path=${b#"$sh"}; [ -z "$path" ] && path=/
  dir=${path%/*}/
  case "$href" in
    "")                                  u=$base ;;
    http://*|https://*)                  u=$href ;;
    //*)                                  u=${sh%%:*}:$href ;;
    /*)                                  u=$sh$href ;;
    \?*)                                 u=$b$href ;;
    \#*|mailto:*|javascript:*|tel:*|data:*) return 1 ;;
    *)                                   u=$sh$dir$href ;;
  esac
  while [[ "$u" == *"/./"* ]]; do u=${u/\/.\///}; done
  while [[ "$u" =~ /[^/]+/\.\./ ]]; do u=${u/\/[^\/]*\/..\//\/}; done
  valid_url "$u" || return 1
  printf '%s' "$u"
}

# Percent-encodes a value for a form submission.
urlenc() {
  local s=$1 i c h out=""
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case "$c" in
      [A-Za-z0-9._~-]) out+=$c ;;
      *) printf -v h '%%%02X' "'$c"; out+=$h ;;
    esac
  done
  printf '%s' "$out"
}

# fetch_page <outfile> <postfile-or-empty> <url>: raw HTML, killed after WEB_TIMEOUT seconds
fetch_page() {
  local out=$1 post=$2 url=$3 pid killer rc
  local -a opt
  opt=(-dump_source -cols 78)
  [ -n "$post" ] && opt+=(-post "$post")
  mkdir -p "$DIR/web/jar/$USER_NAME"
  HOME="$DIR/web/jar/$USER_NAME" w3m "${opt[@]}" "$url" > "$out" 2>/dev/null &
  pid=$!
  ( sleep "$WEB_TIMEOUT"; kill "$pid" ) </dev/null >/dev/null 2>&1 &
  killer=$!
  wait "$pid"; rc=$?
  kill "$killer" 2>/dev/null; wait "$killer" 2>/dev/null
  return "$rc"
}

# html_to_text <src> <out>: readable text from saved HTML, with control bytes removed
html_to_text() {
  w3m -T text/html -dump -cols 78 < "$1" 2>/dev/null \
    | tr -d '\000-\010\013\014\015\016-\037\177' | head -n 3000 > "$2"
}

# Fetches a page and rebuilds the text, link and form lists in $WTMP. Returns 0 on success.
load_page() {  # url postfile-or-empty
  local url=$1 post=$2 kind a b c d e u fu m cnt i
  fetch_page "$WTMP/src.new" "$post" "$url" || true
  if [ ! -s "$WTMP/src.new" ]; then rm -f "$WTMP/src.new"; return 1; fi
  mv -f "$WTMP/src.new" "$WTMP/src"
  log_event "WEB $USER_NAME $url"
  html_to_text "$WTMP/src" "$WTMP/text.new" && mv -f "$WTMP/text.new" "$WTMP/text"
  awk -f "$DIR/web-extract.awk" "$WTMP/src" > "$WTMP/parts"

  LN_URL=(); LN_TXT=(); FM_METHOD=(); FM_ACTION=()
  while IFS=$'\037' read -r kind a b c d e; do
    case "$kind" in
      L) if u=$(abs_url "$url" "$a"); then
           LN_URL+=("$u"); LN_TXT+=("${b:-(no text)}")
         fi ;;
      F) if fu=$(abs_url "$url" "$c"); then
           m=$(lower "$b"); [ -z "$m" ] && m=get
           FM_METHOD[a]=$m; FM_ACTION[a]=$fu
         fi ;;
    esac
  done < "$WTMP/parts"

  : > "$WTMP/menu"
  for ((i = 0; i < ${#LN_URL[@]}; i++)); do
    printf '[%d] %s\n' "$((i + 1))" "$(printf '%s' "${LN_TXT[$i]}" | cut -c1-70)" >> "$WTMP/menu"
  done
  for a in "${!FM_ACTION[@]}"; do
    cnt=$(awk -F'\037' -v n="$a" '$1=="I" && $2==n {c++} END {print c + 0}' "$WTMP/parts")
    printf '[F%s] %s form, %s field(s)\n' "$a" "${FM_METHOD[$a]}" "$cnt" >> "$WTMP/menu"
  done
  return 0
}

# page_file <file>: shows a file 20 lines at a time. Q stops early.
page_file() {
  local n=0 l
  exec 3< "$1"
  while IFS= read -r l <&3; do
    printf '%s\r\n' "$l"
    n=$((n + 1))
    if [ $((n % 20)) -eq 0 ]; then
      ask "-- more -- [ENTER] continue, Q to stop: "
      case "$(lower "$REPLY_LINE")" in q) break ;; esac
    fi
  done
  exec 3<&-
}

show_page() {
  clear_screen
  say "== $PAGE =="
  say "--------------------------------------------------------------"
  if [ -s "$WTMP/text" ]; then page_file "$WTMP/text"; else say "(this page has no text)"; fi
  say "--------------------------------------------------------------"
  if [ -s "$WTMP/menu" ]; then page_file "$WTMP/menu"; else say "(no links or forms)"; fi
  say "Type a number to follow a link, F n to fill in form n, ? for help."
}

# nav <url> <postfile-or-empty> <push 1|0>: loads a page and makes it current
nav() {
  local url=$1 post=$2 push=$3
  if ! load_page "$url" "$post"; then
    say "That page could not be loaded. It may be down, slow, or blocking text browsers."
    pause; return 1
  fi
  if [ "$push" = 1 ] && [ -n "$PAGE" ]; then HIST+=("$PAGE"); fi
  PAGE=$url
  show_page
}

# Asks for each field of form n, then sends the form.
fill_form() {
  local n data="" method action kind f type nm val o sep
  n=$((10#$1))
  if [ -z "${FM_ACTION[$n]+x}" ]; then say "There is no form $n on this page."; pause; return; fi
  method=${FM_METHOD[$n]}; action=${FM_ACTION[$n]}
  say "Filling in form $n. Press ENTER to keep the value shown in [brackets]."
  while IFS=$'\037' read -r kind f type nm val; do
    [ "$kind" = I ] || continue
    case "$type" in
      hidden|fixed) ;;
      password)
        ask_secret "$nm: "
        [ -n "$REPLY_LINE" ] && val=$REPLY_LINE ;;
      select)
        say "$nm choices (type the value):"
        awk -F'\037' -v n="$n" -v s="$nm" '$1=="O" && $2==n && $3==s {print "   " $4 "   " $5}' "$WTMP/parts" \
          | while IFS= read -r o; do say "$o"; done
        ask "$nm [$val]: "
        [ -n "$REPLY_LINE" ] && val=$REPLY_LINE ;;
      *)
        ask "$nm [$val]: "
        [ -n "$REPLY_LINE" ] && val=$REPLY_LINE ;;
    esac
    data=${data}${data:+&}$(urlenc "$nm")=$(urlenc "$val")
  done < <(awk -F'\037' -v n="$n" '$1=="I" && $2==n' "$WTMP/parts")

  if [ "$method" = post ]; then
    printf '%s' "$data" > "$WTMP/post"
    nav "$action" "$WTMP/post" 1
  else
    sep='?'; case "$action" in *\?*) sep='&' ;; esac
    if [ -n "$data" ]; then nav "$action$sep$data" "" 1; else nav "$action" "" 1; fi
  fi
}

follow() {  # link number
  local n=$((10#$1))
  if [ "$n" -ge 1 ] && [ "$n" -le "${#LN_URL[@]}" ]; then
    nav "${LN_URL[$((n - 1))]}" "" 1
  else
    say "There is no link $n on this page."
  fi
}

web_help() {
  say ""
  say " <number>  follow a numbered link"
  say " F <n>     fill in and send form n"
  say " G <addr>  go to an address"
  say " B  back    H  home    R  reload    V  show this page again"
  say " Q  leave the browser"
  say ""
}

# web_browse <url>: the interactive browser, until the caller types Q
web_browse() {
  local line cmd arg idx back_to
  if ! valid_url "$1"; then say "That is not a valid http or https address."; pause; return; fi
  WTMP=$(mktemp -d "$DIR/.web.XXXXXX")
  trap 'rm -rf -- "$WTMP"' EXIT
  HIST=(); PAGE=""
  if nav "$1" "" 0; then
    while :; do
      ask "web> "
      line=$REPLY_LINE
      cmd=${line%% *}; arg=${line#"$cmd"}; arg=${arg# }
      cmd=$(lower "$cmd")
      case "$cmd" in
        "")      ;;
        q)       break ;;
        \?|help) web_help ;;
        v)       show_page ;;
        r)       nav "$PAGE" "" 0 ;;
        h)       nav "$(user_home)" "" 1 ;;
        g)       if [ -n "$arg" ]; then nav "$(normalize_url "$arg")" "" 1
                 else say "Usage: G address"; fi ;;
        b)       if [ "${#HIST[@]}" -gt 0 ]; then
                   idx=$(( ${#HIST[@]} - 1 ))
                   back_to=${HIST[$idx]}; unset "HIST[$idx]"
                   nav "$back_to" "" 0
                 else say "No earlier page."; fi ;;
        f)       if [[ "$arg" =~ ^[0-9]+$ ]]; then fill_form "$arg"
                 else say "Usage: F number"; fi ;;
        *)       if [[ "$cmd" =~ ^[0-9]+$ ]]; then follow "$cmd"
                 else say "Unknown command. Type ? for help."; fi ;;
      esac
    done
  fi
  rm -rf -- "$WTMP"
  trap - EXIT
}

web_menu() {
  local line first arg cmd home
  while :; do
    home=$(user_home)
    clear_screen
    say "== WEB BROWSER (w3m) =="
    say " Home: $home"
    say ""
    say " [G address] open a page     [H] open your home page"
    say " [S address] set your home   [S] reset home to the BBS default"
    say " [B] back"
    ask "> "
    line=$REPLY_LINE
    first=${line%% *}
    arg=${line#"$first"}; arg=${arg# }
    cmd=$(lower "$first")
    case "$cmd" in
      g)
        if [ -z "$arg" ]; then say "Usage: G address"; pause
        else web_browse "$(normalize_url "$arg")"; fi ;;
      h)  web_browse "$home" ;;
      s)
        if [ -z "$arg" ]; then
          rm -f "$DIR/web/$USER_NAME.home"
          say "Your home page is back to the BBS default."; pause
        else
          arg=$(normalize_url "$arg")
          if valid_url "$arg"; then
            printf '%s\n' "$arg" > "$DIR/web/$USER_NAME.home"
            say "Your home page is now $arg"; pause
          else
            say "That is not a valid http or https address."; pause
          fi
        fi ;;
      b|'') return ;;
    esac
  done
}

# ============================================================ inbox, doors, BASIC
inbox_menu() {
  local f="$DIR/inbox/$USER_NAME.txt" c
  while :; do
    clear_screen
    say "== YOUR INBOX: mentions =="
    if [ -s "$f" ]; then
      awk -F'\t' '{ printf "%s [%s] <%s> %s\r\n", $1, $2, $3, $4 }' "$f"
    else
      say "  (nobody has mentioned you yet)"
    fi
    say ""
    ask "[C] clear   [B] back: "
    c=$(lower "$REPLY_LINE")
    case "$c" in
      c)    : > "$f" ;;
      b|'') return ;;
    esac
  done
}

door_title() { head -n 3 "$1" | grep -i -m1 'rem' | sed 's/^[0-9 ]*[Rr][Ee][Mm] *//' | cut -c1-40; }

# run_basic <file|""> <door|prompt>
run_basic() {
  awk -v MODE="$2" -v PROGFILE="$1" -v MAXSTEPS="$BASIC_MAX_STEPS" -v MAXOUT="$BASIC_MAX_OUTPUT" \
      -f "$DIR/basic.awk" 2>>"$DIR/logs/basic.err"
  printf '\r\n'
}

# The BASIC prompt. A filter reads the caller's lines and stops feeding the
# interpreter at QUIT, EXIT or BACK. The interpreter keeps its program and
# variables until then, and the caller returns to the main menu.
basic_prompt() {
  say "Type QUIT (or EXIT or BACK) to return to the main menu."
  (
    while readline; do
      case "$(lower "$REPLY_LINE")" in
        quit|exit|back) break ;;
      esac
      printf '%s\n' "$REPLY_LINE"
    done
  ) | run_basic "" prompt
  say ""
  say "Leaving the BASIC prompt."
}

doors_menu() {
  local files f c i
  while :; do
    files=()
    clear_screen
    say "== DOORS: C64 BASIC programs =="
    for f in "$DIR"/doors/*.bas; do
      [ -e "$f" ] || continue
      files+=("$f")
      say "  $(printf '%2d' "${#files[@]}")) $(basename "$f" .bas)   $(door_title "$f")"
    done
    [ "${#files[@]}" -eq 0 ] && say "  (none yet - drop .bas files into doors/)"
    say ""
    ask "Run door number (B = back): "
    c=$(lower "$REPLY_LINE")
    case "$c" in b|'') return ;; esac
    if [[ "$c" =~ ^[0-9]+$ ]] && [ "$c" -ge 1 ] && [ "$c" -le "${#files[@]}" ]; then
      run_basic "${files[$((c - 1))]}" door
      pause
    fi
  done
}

# ============================================================ sysop
sysop_menu() {
  local c slug title desc
  while :; do
    clear_screen
    say "== SYSOP MENU =="
    say "  [N] new topic    [D] delete a post    [U] user count    [B] back"
    ask "> "
    case "$(lower "$REPLY_LINE")" in
      n)
        ask "Topic slug (a-z, 0-9, dashes): "; slug=$(lower "$REPLY_LINE")
        if [[ ! "$slug" =~ ^[a-z0-9-]+$ ]] || [ -n "$(topic_title "$slug")" ]; then
          say "Bad or existing slug."; pause; continue
        fi
        ask "Title: "; title=${REPLY_LINE//|/ }
        ask "Short description: "; desc=${REPLY_LINE//|/ }
        printf '%s|%s|%s\n' "$slug" "$title" "$desc" >> "$DIR/topics.txt"
        : >> "$DIR/boards/$slug.txt"
        say "Topic created."; pause ;;
      d)
        ask "Topic slug: "; slug=$(lower "$REPLY_LINE")
        ask "Post id to delete: "; delete_post "$slug" "$REPLY_LINE"
        say "Done."; pause ;;
      u)
        say "Registered users: $(awk 'END {print NR + 0}' "$DIR/users.db")"; pause ;;
      b|'') return ;;
    esac
  done
}

# ============================================================ menus
main_menu() {
  while :; do
    say ""
    say "  ==== MAIN MENU ====================================="
    say "   [T] Topics     [D] Doors (C64 BASIC)    [B] BASIC prompt"
    say "   [I] Inbox ($(inbox_count) new)"
    web_ok && say "   [W] Web browser (text)"
    [ "$FILES_ENABLED" = 1 ] && say "   [F] File sharing"
    is_op && say "   [S] Sysop menu"
    say "   [Q] Logout"
    ask "Choice: "
    case "$(lower "$REPLY_LINE")" in
      t) topics_menu ;;
      d) doors_menu ;;
      b) basic_prompt ;;
      i) inbox_menu ;;
      f) [ "$FILES_ENABLED" = 1 ] && files_menu ;;
      s) is_op && sysop_menu ;;
      w) web_ok && web_menu ;;
      q) bye ;;
    esac
  done
}

session_main() {
  local n
  load_config
  USER_NAME=""
  log_event "CONNECT ${NCAT_REMOTE_ADDR:-unknown}"
  login_or_register || bye
  log_event "LOGIN $USER_NAME from ${NCAT_REMOTE_ADDR:-unknown}"
  clear_screen
  show_file welcome.txt
  n=$(inbox_count)
  [ "$n" -gt 0 ] && say "*** $n new mention(s) waiting - press I in the menu ***"
  main_menu
}

# ============================================================ server
start_server() {
  local tool
  for tool in ncat awk curl jq; do
    command -v "$tool" >/dev/null 2>&1 || {
      echo "Missing '$tool'. macOS: brew install nmap jq   |   Debian/Ubuntu: apt install ncat jq curl" >&2
      exit 1
    }
  done
  init_files
  load_config
  [ -f "$DIR/basic.awk" ] || { echo "basic.awk must sit next to bbs.sh" >&2; exit 1; }
  [ "$FILES_ENABLED" = 1 ] && mkdir -p "$UPL"
  echo "'$BBS_NAME' listening on port $PORT   (Ctrl-C to stop)"
  echo "Sysop bot: $BOT_USER, model $BOT_MODEL via $OLLAMA_URL"
  [ "$FILES_ENABLED" = 1 ] && echo "File sharing: $UPL (max $MAX_UPLOAD_KB KB)" || echo "File sharing: off"
  if [ "$WEB_ENABLED" = 1 ] && ! command -v w3m >/dev/null 2>&1; then
    echo "Web browser is enabled but w3m is not installed. Web menu hidden." >&2
  fi
  echo "Web browser: $([ "$WEB_ENABLED" = 1 ] && echo "on, home $WEB_HOME" || echo off)"
  exec ncat -lk -p "$PORT" --max-conns 64 --sh-exec "\"$BASH\" \"$DIR/bbs.sh\" session"
}

case "${1:-start}" in
  start)   start_server ;;
  session) session_main ;;
  *)       echo "usage: bash bbs.sh [start]" >&2; exit 1 ;;
esac
