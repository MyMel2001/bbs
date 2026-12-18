#!/usr/bin/env bash
# bbs.sh - a telnet bulletin board for macOS and Linux (ncat + bash + awk)
#
#   bash bbs.sh            start listening (creates any missing files first)
#   bash bbs.sh session    internal: ncat runs this once per caller
#
# Needs: ncat (nmap), awk, perl, curl, jq.   Optional: Ollama, for the sysop bot.

export LC_ALL=C
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR" || exit 1

# ============================================================ helpers
lower()        { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
say()          { printf '%s\r\n' "$*"; }
clear_screen() { printf '\033[2J\033[H'; }
log_event()    { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$DIR/logs/access.log"; }
seed()         { [ -e "$1" ] || cat > "$1"; }   # create a file from stdin if it is missing

telnet_strip() {
  perl -e '$|=1; binmode STDIN; binmode STDOUT; my ($c,$s,$b)=("",0,0);
  while (read(STDIN,$c,1)) { $b=ord $c;
    if ($s==0) { if ($b==255) {$s=1} else {print $c} }
    elsif ($s==1) { if ($b==255) {print $c; $s=0} elsif ($b>=251 && $b<=254) {$s=2} elsif ($b==250) {$s=3} else {$s=0} }
    elsif ($s==2) { $s=0 }
    elsif ($s==3) { $s=4 if $b==255 }
    elsif ($s==4) { $s = ($b==240) ? 0 : 3 }
  }'
}


# Print a text file with CRLF endings, substituting {BBS_NAME} {USER} {BOT}
# PETSCII mode. When a .seq screen exists, the session runs as
#   bash bbs.sh session-petscii | perl xfer.pl petscii
# so everything the BBS prints (ASCII, which a PETSCII terminal shows garbled) is
# converted to PETSCII on the way out. fd 4 is the untouched connection, used for
# the telnet handshake and file transfers. .seq screens skip the conversion.
PETSCII=${PETSCII:-0}

# Show a screen by base name (e.g. "welcome"). A PETSCII "$1.seq" file takes
# priority over "$1.txt". .seq bytes reach the caller unchanged (they are already
# CR terminated); placeholders apply to .txt screens only.
show_file() {
  local line
  if [ -f "$DIR/$1.seq" ]; then
    if [ "$PETSCII" = 1 ]; then      # NUL tells the converter "next byte is raw"
      perl -0777 -e 'binmode STDOUT; print map { "\0" . $_ } split //, <>' "$DIR/$1.seq"
    else
      cat "$DIR/$1.seq"
    fi
    return 0
  fi
  [ -f "$DIR/$1.txt" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line//'{BBS_NAME}'/$BBS_NAME}
    line=${line//'{USER}'/$USER_NAME}
    line=${line//'{BOT}'/$BOT_USER}
    printf '%s\r\n' "$line"
  done < "$DIR/$1.txt"
}

# Read one caller line into REPLY_LINE. xfer.pl accepts CR, LF, CR LF or CR NUL,
# removes telnet commands and control bytes, and notes whether telnet was seen.
SAW_CR=0
PENDING=0
TELNET=0
ECHO=1
readline() {
  local r
  r=$(perl "$DIR/xfer.pl" line "${IDLE_TIMEOUT:-900}" "$SAW_CR" "$PENDING" "$ECHO") || return 1
  SAW_CR=${r:0:1}
  [ "${r:1:1}" = 1 ] && TELNET=1
  PENDING=$((10#${r:2:3}))
  REPLY_LINE=${r:5}
}
ask() {
  printf '%s' "$1"
  readline || { log_event "DROP ${USER_NAME:-anon} ${NCAT_REMOTE_ADDR:-?}"; exit 0; }
}
ask_secret() {                         # like ask, but what is typed is not echoed
  ECHO=0
  ask "$1"
  ECHO=1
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
PETSCII_CASE=upper            # upper = capitals only, matches PETSCII art; mixed = lower+upper charset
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
    show_file login-screen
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
  show_file goodbye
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

# Ask for a transfer protocol -> sets PROTO, or fails if the caller backs out.
pick_protocol() {  # send|recv
  if [ "$1" = send ]; then
    say " [X] XMODEM   [K] XMODEM-1K   [Y] YMODEM"
  else
    say " [X] XMODEM (and 1K)   [Y] YMODEM"
  fi
  ask "Protocol (blank cancels): "
  PROTO=$(lower "$REPLY_LINE")
  case "$1:$PROTO" in
    *:x|*:y|send:k) return 0 ;;
    *) return 1 ;;
  esac
}

valid_name() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] && [[ "$1" != *..* ]]; }

store_upload() {  # temp-path name
  if ! valid_name "$2"; then say "$2: that file name is not allowed."
  elif [ ! -s "$1" ]; then say "$2: nothing was received."
  elif [ -e "$UPL/$2" ]; then say "$2: a file with that name already exists."
  else
    mv "$1" "$UPL/$2"
    printf '%s|%s|%s|%s\n' "$2" "$USER_NAME" "$(date '+%Y-%m-%d')" "$(wc -c < "$UPL/$2" | tr -d ' ')" >> "$DIR/files.db"
    log_event "UPLOAD $2 by $USER_NAME"
    say "Shared as $2. Thanks!"
  fi
}

# Receive a file over XMODEM or YMODEM into the uploads folder.
upload_file() {
  local name="" tmp f rc
  pick_protocol recv || return
  if [ "$PROTO" = x ]; then       # XMODEM does not send the name, YMODEM does
    ask "File name (letters, digits, . _ -; 64 max): "; name=$REPLY_LINE
    if ! valid_name "$name"; then say "That file name is not allowed."; pause; return; fi
    if [ -e "$UPL/$name" ]; then say "A file with that name already exists."; pause; return; fi
  fi

  say "Start the upload (send) in your terminal now."
  say "Press Ctrl-X a few times to cancel."
  tmp=$(mktemp -d "$DIR/.upl.XXXXXX")
  perl "$DIR/xfer.pl" recv "$TELNET" "$PROTO" "$tmp" "$(( MAX_UPLOAD_KB * 1024 ))" >&4
  rc=$?
  SAW_CR=0; PENDING=0
  say ""
  case "$rc" in
    0) if [ "$PROTO" = x ]; then
         store_upload "$tmp/xmodem" "$name"
       else
         for f in "$tmp"/*; do
           [ -f "$f" ] && store_upload "$f" "$(basename "$f")"
         done
       fi ;;
    2) say "Too large. The limit is $MAX_UPLOAD_KB KB." ;;
    *) say "Upload cancelled or failed. Nothing was saved." ;;
  esac
  rm -rf "$tmp"
  pause
}

get_file() {  # path: send the file over XMODEM or YMODEM
  local p=$1 rc
  pick_protocol send || return
  say "Start the download (receive) in your terminal now."
  say "Press Ctrl-X a few times to cancel."
  perl "$DIR/xfer.pl" send "$TELNET" "$PROTO" "$p" >&4
  rc=$?
  SAW_CR=0; PENDING=0
  say ""
  if [ "$rc" -eq 0 ]; then
    log_event "DOWNLOAD $(basename "$p") by $USER_NAME"
    say "Transfer complete."
  else
    say "Download cancelled or failed."
  fi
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

# ============================================================ web browser (w3m, full)
web_ok() { [ "$WEB_ENABLED" = 1 ] && command -v w3m >/dev/null 2>&1; }

# Accepts http, https and file addresses. Anything starting with '-' is refused.
valid_url() {
  local re='^(https?|file)://[][A-Za-z0-9._~:/?#@!$&*+,;=%()'"'"'-]+$'
  [[ "$1" =~ $re ]]
}

# Adds https:// when the caller typed a bare domain.
normalize_url() {
  case "$1" in
    http://*|https://*|file://*) printf '%s' "$1" ;;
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

# Page browser for PETSCII callers. w3m's full-screen VT100 output means nothing to
# a PETSCII terminal, so use w3m -dump (plain text, numbered links) and page it by hand.
web_text_fetch() {   # url file -> page text in file; sets WT_TOTAL
  local url=$1 f=$2 n
  HOME="$DIR/web/jar/$USER_NAME" perl -e 'alarm shift; exec @ARGV' "${WEB_TIMEOUT:-120}" \
    w3m -dump -cols 38 -o display_link_number=1 "$url" 2>/dev/null > "$f.all" </dev/null
  n=$(grep -n '^References:' "$f.all" | tail -n 1 | cut -d: -f1)
  if [ -n "$n" ]; then
    head -n $((n - 1)) "$f.all" > "$f"
    tail -n +$((n + 1)) "$f.all" > "$f.refs"
  else
    cp "$f.all" "$f"; : > "$f.refs"
  fi
  WT_TOTAL=$(awk 'END {print NR + 0}' "$f")
}

web_run_text() {
  local url=$1 tmp pos=0 ans lk first stack=()
  tmp=$(mktemp "$DIR/.web.XXXXXX")
  web_text_fetch "$url" "$tmp"
  while :; do
    if [ "$pos" -eq 0 ]; then clear_screen; fi
    sed -n "$((pos + 1)),$((pos + 20))p" "$tmp" | cut -c1-39 | while IFS= read -r line; do say "$line"; done
    pos=$((pos + 20))
    if [ "$pos" -ge "$WT_TOTAL" ]; then
      ask "#=link G=go B=back Q=quit: "
    else
      ask "ENTER=more #=link G=go B=back Q=quit: "
    fi
    ans=$REPLY_LINE; first=$(lower "${ans%% *}")
    case "$first" in
      '') [ "$pos" -ge "$WT_TOTAL" ] && pos=0 ;;
      q) break ;;
      b) if [ "${#stack[@]}" -gt 0 ]; then
           url=${stack[${#stack[@]}-1]}; unset "stack[${#stack[@]}-1]"
           web_text_fetch "$url" "$tmp"; pos=0
         else break; fi ;;
      g) lk=${ans#* }; [ "$lk" = "$ans" ] && ask "Address: " && lk=$REPLY_LINE
         lk=$(normalize_url "$lk")
         if valid_url "$lk"; then stack+=("$url"); url=$lk; web_text_fetch "$url" "$tmp"; pos=0
         else say "Not a valid address."; pause; pos=$((pos - 20)); fi ;;
      *[!0-9]*) say "Unknown command."; pause; pos=$((pos - 20)) ;;
      *) lk=$(awk -v n="$first" '$1 == "[" n "]" {print $2; exit}' "$tmp.refs")
         if [ -n "$lk" ] && valid_url "$lk"; then
           stack+=("$url"); url=$lk; web_text_fetch "$url" "$tmp"; pos=0
         else say "No such link."; pause; pos=$((pos - 20)); fi ;;
    esac
    [ "$pos" -lt 0 ] && pos=0
  done
  rm -f "$tmp" "$tmp.all" "$tmp.refs"
  clear_screen
}

web_run() {
  local url=$1 q
  if ! valid_url "$url"; then say "That is not a valid address."; pause; return; fi
  mkdir -p "$DIR/web/jar/$USER_NAME"
  log_event "WEB $USER_NAME $url"
  if [ "$PETSCII" = 1 ]; then web_run_text "$url"; return; fi
  q=$(printf '%q' "$url")

  # Ask the client for character-at-a-time mode: WILL SGA, WILL ECHO, DO SGA
  printf '\377\373\003\377\373\001\377\375\003' >&4

  if [ "$(uname -s)" = Darwin ]; then
    HOME="$DIR/web/jar/$USER_NAME" TERM=vt100 perl "$DIR/xfer.pl" keys "$SAW_CR" \
      script -q /dev/null w3m -cols 40 "$url"
  else
    HOME="$DIR/web/jar/$USER_NAME" TERM=vt100 perl "$DIR/xfer.pl" keys "$SAW_CR" \
      script -qc "w3m -cols 40 $q" /dev/null
  fi

  SAW_CR=0; PENDING=0
  # The BBS menus keep the server echoing, so nothing to switch back.
  clear_screen
}

web_menu() {
  local line first arg cmd home
  while :; do
    home=$(user_home)
    clear_screen
    say "== WEB BROWSER (w3m) =="
    say " Home: $home"
    say ""
    say " [H] open your home page     [G address] open an address"
    say " [S address] set your home   [S] reset home to the BBS default"
    say " [B] back"
    say ""
    if [ "$PETSCII" = 1 ]; then
      say " Pages are shown as text: type a link number to follow it."
    else
      say " Inside w3m: arrow keys follow links, U enters a URL, B goes back, Q quits."
    fi
    ask "> "
    line=$REPLY_LINE
    first=${line%% *}
    arg=${line#"$first"}; arg=${arg# }
    cmd=$(lower "$first")
    case "$cmd" in
      h) web_run "$home" ;;
      g)
        if [ -z "$arg" ]; then say "Usage: G address"; pause
        else web_run "$(normalize_url "$arg")"; fi ;;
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
            say "That is not a valid address."; pause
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
      # The last Enter ("END OF PROGRAM") is what ends the input loop.
      ( while readline; do printf '%s\n' "$REPLY_LINE" 2>/dev/null || break; done ) |
        run_basic "${files[$((c - 1))]}" door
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
  exec 3>&1                            # readline echoes here
  if [ "$PETSCII" != 1 ]; then exec 4>&1; fi   # (already set up by the petscii wrapper)
  printf '\377\373\001\377\373\003' >&4    # IAC WILL ECHO, IAC WILL SGA
  log_event "CONNECT ${NCAT_REMOTE_ADDR:-unknown}"
  login_or_register || bye
  log_event "LOGIN $USER_NAME from ${NCAT_REMOTE_ADDR:-unknown}"
  clear_screen
  show_file welcome
  n=$(inbox_count)
  [ "$n" -gt 0 ] && say "*** $n new mention(s) waiting - press I in the menu ***"
  main_menu
}

# ============================================================ server
start_server() {
  local tool
  for tool in ncat awk perl curl jq; do
    command -v "$tool" >/dev/null 2>&1 || {
      echo "Missing '$tool'. macOS: brew install nmap jq   |   Debian/Ubuntu: apt install ncat jq curl" >&2
      exit 1
    }
  done
  init_files
  load_config
  [ -f "$DIR/basic.awk" ] || { echo "basic.awk must sit next to bbs.sh" >&2; exit 1; }
  [ "$FILES_ENABLED" = 1 ] && mkdir -p "$UPL"
  [ -f "$DIR/xfer.pl" ] || { echo "xfer.pl must sit next to bbs.sh" >&2; exit 1; }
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
  session)
    if [ -f "$DIR/login-screen.seq" ] || [ -f "$DIR/welcome.seq" ] || [ -f "$DIR/goodbye.seq" ]; then
      exec 4>&1
      export PETSCII=1
      PETSCII_CASE=$( . "$DIR/config.env" 2>/dev/null; echo "${PETSCII_CASE:-upper}" )
      export PETSCII_CASE
      "$BASH" "$DIR/bbs.sh" session-petscii | BBS_DIR="$DIR" perl "$DIR/xfer.pl" petscii
    else
      session_main
    fi ;;
  session-petscii) session_main ;;
  *)       echo "usage: bash bbs.sh [start]" >&2; exit 1 ;;
esac
