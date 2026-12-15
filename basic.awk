# basic.awk - sandboxed Commodore 64 BASIC V2 subset interpreter in plain awk.
#
#   awk -v MODE=door   -v PROGFILE=doors/guess.bas -f basic.awk
#   awk -v MODE=prompt                              -f basic.awk
#
# Works on BSD awk (macOS) and gawk/mawk (Linux). No system(), no OPEN/SAVE/LOAD/SYS,
# no output redirection. Only PROGFILE and /dev/stdin are ever read. PEEK/POKE use a
# private array. MAXSTEPS and MAXOUT stop runaway programs.

BEGIN {
  if (MAXSTEPS == "") MAXSTEPS = 2000000
  if (MAXOUT == "")   MAXOUT   = 200000
  MAXLINES = 400
  srand()
  n = split("ABS INT SGN SQR RND LEN STR$ VAL CHR$ ASC LEFT$ RIGHT$ MID$ PEEK TAB SPC", t, " ")
  for (i = 1; i <= n; i++) FUNC[t[i]] = 1
  n = split("= <> < > <= >=", t, " ")
  for (i = 1; i <= n; i++) RELOP[t[i]] = 1
  n = split("THEN TO STEP GOTO GOSUB PRINT INPUT IF FOR NEXT LET AND OR NOT ON", t, " ")
  for (i = 1; i <= n; i++) RESERVED[t[i]] = 1
  n = split("SYS OPEN CLOSE LOAD SAVE VERIFY DOS MONITOR", t, " ")
  for (i = 1; i <= n; i++) BLOCKED[t[i]] = 1
  for (i = 32; i < 127; i++) ORD[sprintf("%c", i)] = i
  begin_command()

  if (MODE == "door") {
    load_file(PROGFILE)
    if (ERR == "") { reset_state(); if (NSORT > 0) { CL = SORT_[1]; P = 1; exec_loop() } }
    report()
    raw("\r\n** END OF PROGRAM - PRESS ENTER **\r\n")
    exit
  }
  prompt_loop()
  exit
}

# ---------------------------------------------------------------- I/O
function raw(s) { printf "%s", s; fflush() }

function out(s,   n, parts) {
  if (HALT) return
  OUTBYTES += length(s)
  if (OUTBYTES > MAXOUT) { HALT = 1; raw("\r\n?OUTPUT LIMIT EXCEEDED\r\n"); return }
  n = split(s, parts, "\r\n")
  if (n > 1) COL = length(parts[n]); else COL += length(s)
  raw(s)
}


function error(msg) { if (ERR == "") ERR = msg }

function begin_command() { ERR = ""; HALT = 0; STEPS = 0; OUTBYTES = 0; COL = 0 }

function report(   m) {
  if (ERR == "") return
  m = ERR
  if (CL > 0) m = m " IN " CL
  raw("\r\n" m "\r\n")
  ERR = ""
}

# ---------------------------------------------------------------- tokenizer
function tokenize(s, V, T,   n, i, L, c, c2, w, j) {
  n = 0; L = length(s); i = 1
  while (i <= L) {
    c = substr(s, i, 1)
    if (c == " " || c == "\t") { i++; continue }
    if (c == "\"") {
      j = index(substr(s, i + 1), "\"")
      if (j == 0) { w = substr(s, i + 1); i = L + 1 }
      else { w = substr(s, i + 1, j - 1); i = i + j + 1 }
      V[++n] = w; T[n] = "S"; continue
    }
    if (c ~ /[0-9]/ || (c == "." && substr(s, i + 1, 1) ~ /[0-9]/)) {
      w = ""
      while (i <= L && substr(s, i, 1) ~ /[0-9.]/) { w = w substr(s, i, 1); i++ }
      V[++n] = w + 0; T[n] = "N"; continue
    }
    if (c ~ /[A-Za-z]/) {
      w = ""
      while (i <= L && substr(s, i, 1) ~ /[A-Za-z]/) { w = w substr(s, i, 1); i++ }
      if (length(w) == 1) while (i <= L && substr(s, i, 1) ~ /[0-9]/) { w = w substr(s, i, 1); i++ }
      if (substr(s, i, 1) == "$") { w = w "$"; i++ }
      w = toupper(w)
      V[++n] = w; T[n] = "W"
      if (w == "REM") break
      continue
    }
    if (c == "?") { V[++n] = "PRINT"; T[n] = "W"; i++; continue }
    c2 = substr(s, i, 2)
    if (c2 == "<=" || c2 == ">=" || c2 == "<>") { V[++n] = c2; T[n] = "P"; i += 2; continue }
    if (index("+-*/^=<>(),;:#", c) > 0) { V[++n] = c; T[n] = "P"; i++; continue }
    i++
  }
  return n
}

# ---------------------------------------------------------------- program store
function clear_line(ln,   i) {
  for (i = 1; i <= NT[ln]; i++) { delete TK[ln, i]; delete TT[ln, i] }
  delete NT[ln]; delete HAS[ln]; delete RAW[ln]
  NLINES--; DIRTY = 1
}

function store_line(ln, text,   V, T, n, i) {
  if (ln < 1) { error("?ILLEGAL QUANTITY ERROR"); return }
  if (ln in HAS) clear_line(ln)
  sub(/^[ \t]+/, "", text)
  if (text == "") return
  if (NLINES >= MAXLINES) { error("?OUT OF MEMORY ERROR"); return }
  n = tokenize(text, V, T)
  for (i = 1; i <= n; i++) { TK[ln, i] = V[i]; TT[ln, i] = T[i] }
  NT[ln] = n; HAS[ln] = 1; RAW[ln] = text
  NLINES++; DIRTY = 1
}

function load_file(f,   line, r, ln, rest) {
  while ((r = (getline line < f)) > 0) {
    gsub(/\r/, "", line)
    if (length(line) > 255) line = substr(line, 1, 255)
    if (match(line, /^[ \t]*[0-9]+/)) {
      ln = substr(line, 1, RLENGTH) + 0
      rest = substr(line, RLENGTH + 1)
      store_line(ln, rest)
    }
  }
  if (r < 0) error("?FILE NOT FOUND")
  close(f)
}

# ---------------------------------------------------------------- program order and DATA
function build_order(   ln, i, j, tmp) {
  NSORT = 0
  for (ln in HAS) SORT_[++NSORT] = ln + 0
  for (i = 2; i <= NSORT; i++) {          # insertion sort of line numbers
    tmp = SORT_[i]
    for (j = i - 1; j >= 1 && SORT_[j] > tmp; j--) SORT_[j + 1] = SORT_[j]
    SORT_[j + 1] = tmp
  }
  for (i = 1; i <= NSORT; i++) POS[SORT_[i]] = i
  DIRTY = 0
}

function ensure_order() { if (DIRTY) build_order() }

# Collect every DATA item in program order, so READ can walk them.
function build_data(   i, ln, j, k, neg) {
  NDATA = 0
  for (i = 1; i <= NSORT; i++) {
    ln = SORT_[i]
    for (j = 1; j <= NT[ln]; j++) {
      if (TT[ln, j] != "W" || TK[ln, j] != "DATA") continue
      neg = 0
      for (k = j + 1; k <= NT[ln]; k++) {
        if (TT[ln, k] == "W" || (TT[ln, k] == "P" && TK[ln, k] == ":")) break
        if (TT[ln, k] == "P" && TK[ln, k] == "-") { neg = 1; continue }
        if (TT[ln, k] == "N" || TT[ln, k] == "S") {
          NDATA++
          DV[NDATA] = (neg ? -TK[ln, k] : TK[ln, k])
          DT[NDATA] = TT[ln, k]
        }
        neg = 0
      }
    }
  }
}

# ---------------------------------------------------------------- run control
function reset_state() {
  ensure_order()
  begin_command()
  SP = 0; FSP = 0; DPOS = 0
  delete VARS
  build_data()
}

# Immediate-mode lines are tokenized into line 0 and run once.
function run_immediate(text,   V, T, n, i) {
  for (i = 1; i <= NT[0]; i++) { delete TK[0, i]; delete TT[0, i] }
  n = tokenize(text, V, T)
  for (i = 1; i <= n; i++) { TK[0, i] = V[i]; TT[0, i] = T[i] }
  NT[0] = n
  begin_command()
  CL = 0; P = 1
  exec_loop()
  report()
}

function exec_loop(kw, kt) {
  while (ERR == "" && !HALT && CL >= 0) {
    if (++STEPS > MAXSTEPS) { error("?SYSTEM LIMIT: TOO MANY STEPS"); break }
    if (P > NT[CL]) { next_line(); continue }
    kt = TT[CL, P]; kw = TK[CL, P]
    if (kt == "P" && kw == ":") { P++; continue }
    exec_stmt(kw, kt)
  }
}

function next_line(   i) {
  if (CL == 0) { CL = -1; return }
  i = POS[CL] + 1
  if (i > NSORT) { CL = -1; return }
  CL = SORT_[i]; P = 1
}

function goto_line(n) {
  ensure_order()
  if (!(n in HAS)) { error("?UNDEF'D STATEMENT ERROR"); return }
  CL = n; P = 1
}

function gosub_line(n) {
  if (SP >= 100) { error("?OUT OF MEMORY ERROR"); return }
  SP++; GS_L[SP] = CL; GS_P[SP] = P
  goto_line(n)
}

function new_program() {
  delete HAS; delete RAW; delete NT; delete TK; delete TT
  delete VARS
  NLINES = 0; NSORT = 0; DIRTY = 0
}

# ---------------------------------------------------------------- token helpers
function is_p(s)    { return (P <= NT[CL] && TT[CL, P] == "P" && TK[CL, P] == s) }
function is_word(s) { return (P <= NT[CL] && TT[CL, P] == "W" && TK[CL, P] == s) }
function expect(s)  { if (is_p(s)) P++; else error("?SYNTAX  ERROR") }
function skip_stmt() { while (P <= NT[CL] && !(TT[CL, P] == "P" && TK[CL, P] == ":")) P++ }
function is_str_name(name) { return substr(name, length(name), 1) == "$" }

# Stores a value into a variable, enforcing the string/number split.
function assign_var(key, name, v, t) {
  if (is_str_name(name)) {
    if (t != "s") { error("?TYPE MISMATCH ERROR"); return }
    VARS[key] = v ""
  } else {
    if (t == "s") { error("?TYPE MISMATCH ERROR"); return }
    VARS[key] = v + 0
  }
}

# Reads a variable reference (name or array element) at P into LVN and LVK.
function parse_lvalue(   A, AT, n) {
  if (TT[CL, P] != "W") { error("?SYNTAX  ERROR"); return 0 }
  LVN = TK[CL, P]; P++; LVK = LVN
  if (is_p("(")) {
    n = parse_args(A, AT)
    if (ERR != "") return 0
    LVK = mkkey(LVN, A, n)
  }
  return 1
}

# ---------------------------------------------------------------- statement dispatch
# exec_stmt is entered with P pointing at the keyword. Handlers defined in Parts 3 and 4.
function exec_stmt(kw, kt) {
  P++
  if (kt != "W") { error("?SYNTAX  ERROR"); return }
  if (kw == "LET")     { do_assign(); return }
  if (kw == "PRINT")   { do_print(); return }
  if (kw == "GOTO")    { expr(); if (ERR == "") goto_line(int(VAL)); return }
  if (kw == "GOSUB")   { expr(); if (ERR == "") gosub_line(int(VAL)); return }
  if (kw == "RETURN") {
    if (SP < 1) error("?RETURN WITHOUT GOSUB ERROR")
    else { CL = GS_L[SP]; P = GS_P[SP]; SP-- }
    return
  }
  if (kw == "IF")      { do_if(); return }
  if (kw == "FOR")     { do_for(); return }
  if (kw == "NEXT")    { do_next(); return }
  if (kw == "ON")      { do_on(); return }
  if (kw == "INPUT")   { do_input(); return }
  if (kw == "GET")     { do_get(); return }
  if (kw == "READ")    { do_read(); return }
  if (kw == "DATA")    { skip_stmt(); return }
  if (kw == "RESTORE") { DPOS = 0; return }
  if (kw == "DIM" || kw == "REM") { skip_stmt(); return }
  if (kw == "POKE")    { do_poke(); return }
  if (kw == "END" || kw == "STOP") { CL = -1; return }
  if (kw == "CLR")     { delete VARS; FSP = 0; SP = 0; DPOS = 0; return }
  if (kw == "LIST")    { do_list(); return }
  if (kw == "RUN") {
    if (CL != 0) error("?SYNTAX  ERROR")
    else { reset_state(); CL = (NSORT > 0) ? SORT_[1] : -1; P = 1 }
    return
  }
  if (kw == "NEW") {
    if (CL != 0) error("?SYNTAX  ERROR")
    else new_program()
    return
  }
  if (kw in BLOCKED)  { error("?NOT ALLOWED IN SANDBOX"); return }
  if (kw in RESERVED) { error("?SYNTAX  ERROR"); return }
  P--                                   # implicit LET, e.g.  X=5  or  A(3)=7
  do_assign()
}

# ============================================================ Part 3: expressions and functions
# Each expression function leaves its result in VAL, with its type in VT ("n" or "s").
# Booleans are -1 (true) and 0 (false), as on the C64.

function want(AT, n, i, t) {
  if (i > n) { error("?SYNTAX  ERROR"); return 0 }
  if (AT[i] != t) { error("?TYPE MISMATCH ERROR"); return 0 }
  return 1
}

function at_end() { return (P > NT[CL]) || (TT[CL, P] == "P" && TK[CL, P] == ":") }

function cur_relop() {
  if (P <= NT[CL] && TT[CL, P] == "P" && (TK[CL, P] in RELOP)) return TK[CL, P]
  return ""
}

function spaces(n,   s) {
  s = ""; n = int(n)
  while (n-- > 0) s = s " "
  return s
}

# C64 numbers print with a leading space if non-negative.
function num2str(v) {
  if (v == int(v) && v > -1e12 && v < 1e12) return ((v >= 0) ? " " : "") sprintf("%d", v)
  return ((v >= 0) ? " " : "") sprintf("%.9g", v)
}

# CHR$: 147 clears the caller's screen, 13 is a newline.
function chr(c) {
  if (c == 147) return "\033[2J\033[H"
  if (c == 13)  return "\r\n"
  return sprintf("%c", c)
}

function expr() { expr_or() }

function expr_or(   lv) {
  expr_and()
  while (ERR == "" && is_word("OR")) {
    P++; lv = VAL
    expr_and()
    if (ERR != "") return
    VAL = (lv != 0 || VAL != 0) ? -1 : 0; VT = "n"
  }
}

function expr_and(   lv) {
  expr_not()
  while (ERR == "" && is_word("AND")) {
    P++; lv = VAL
    expr_not()
    if (ERR != "") return
    VAL = (lv != 0 && VAL != 0) ? -1 : 0; VT = "n"
  }
}

function expr_not() {
  if (is_word("NOT")) {
    P++; expr_not()
    if (ERR == "") { VAL = (VAL == 0) ? -1 : 0; VT = "n" }
    return
  }
  expr_rel()
}

function expr_rel(   op, lv, lt, a, b, r) {
  expr_add()
  if (ERR != "") return
  op = cur_relop()
  while (op != "") {
    P++; lv = VAL; lt = VT
    expr_add()
    if (ERR != "") return
    if (lt != VT) { error("?TYPE MISMATCH ERROR"); return }
    if (lt == "s") { a = lv ""; b = VAL "" } else { a = lv + 0; b = VAL + 0 }
    if (op == "=")       r = (a == b)
    else if (op == "<>") r = (a != b)
    else if (op == "<")  r = (a < b)
    else if (op == ">")  r = (a > b)
    else if (op == "<=") r = (a <= b)
    else                 r = (a >= b)
    VAL = r ? -1 : 0; VT = "n"
    op = cur_relop()
  }
}

function expr_add(   op, lv, lt) {
  expr_mul()
  while (ERR == "" && P <= NT[CL] && TT[CL, P] == "P" && (TK[CL, P] == "+" || TK[CL, P] == "-")) {
    op = TK[CL, P]; P++; lv = VAL; lt = VT
    expr_mul()
    if (ERR != "") return
    if (op == "+" && lt == "s" && VT == "s") { VAL = lv VAL; VT = "s"; continue }
    if (lt == "s" || VT == "s") { error("?TYPE MISMATCH ERROR"); return }
    VAL = (op == "+") ? lv + VAL : lv - VAL
    VT = "n"
  }
}

function expr_mul(   op, lv, lt) {
  expr_sign()
  while (ERR == "" && P <= NT[CL] && TT[CL, P] == "P" && (TK[CL, P] == "*" || TK[CL, P] == "/")) {
    op = TK[CL, P]; P++; lv = VAL; lt = VT
    expr_sign()
    if (ERR != "") return
    if (lt == "s" || VT == "s") { error("?TYPE MISMATCH ERROR"); return }
    if (op == "/") {
      if (VAL == 0) { error("?DIVISION BY ZERO ERROR"); return }
      VAL = lv / VAL
    } else {
      VAL = lv * VAL
    }
    VT = "n"
  }
}

# Unary minus binds looser than ^, so -2^2 is -4, as on the C64.
function expr_sign() {
  if (is_p("-")) {
    P++; expr_sign()
    if (ERR == "") { if (VT == "s") error("?TYPE MISMATCH ERROR"); else VAL = -VAL }
    return
  }
  if (is_p("+")) { P++; expr_sign(); return }
  expr_pow()
}

function expr_pow(   lv, neg) {
  expr_primary()
  while (ERR == "" && is_p("^")) {
    P++; lv = VAL; neg = 0
    if (is_p("-")) { neg = 1; P++ }
    else if (is_p("+")) P++
    expr_primary()
    if (ERR != "") return
    VAL = lv ^ (neg ? -VAL : VAL); VT = "n"
  }
}

function expr_primary(   name, A, AT, n, key) {
  if (ERR != "") return
  if (P > NT[CL]) { error("?SYNTAX  ERROR"); return }
  if (TT[CL, P] == "N") { VAL = TK[CL, P] + 0; VT = "n"; P++; return }
  if (TT[CL, P] == "S") { VAL = TK[CL, P]; VT = "s"; P++; return }
  if (is_p("(")) {
    P++; expr()
    if (ERR != "") return
    expect(")")
    return
  }
  if (TT[CL, P] != "W") { error("?SYNTAX  ERROR"); return }
  name = TK[CL, P]; P++
  if (name in FUNC) { call_func(name); return }
  if ((name in RESERVED) || (name in BLOCKED)) { error("?SYNTAX  ERROR"); return }
  if (is_p("(")) {
    n = parse_args(A, AT)
    if (ERR != "") return
    key = mkkey(name, A, n)
  } else {
    key = name
  }
  if (is_str_name(name)) {
    VT = "s"; VAL = (key in VARS) ? VARS[key] : ""
  } else {
    VT = "n"; VAL = (key in VARS) ? VARS[key] : 0
  }
}

# Parses "(expr, expr, ...)" into A[1..n] (values) and AT[1..n] (types). Returns n.
function parse_args(A, AT,   n) {
  n = 0
  expect("(")
  if (ERR != "") return 0
  if (is_p(")")) { P++; return 0 }
  while (1) {
    expr()
    if (ERR != "") return n
    A[++n] = VAL; AT[n] = VT
    if (is_p(",")) { P++; continue }
    expect(")")
    return n
  }
}

# Builds the storage key for an array element, e.g. A(3) -> "A(3)".
function mkkey(name, A, n,   k, i) {
  k = name "("
  for (i = 1; i <= n; i++) k = k (i > 1 ? "," : "") int(A[i])
  return k ")"
}

function call_func(name,   A, AT, n, s, k, L, v, c) {
  n = parse_args(A, AT)
  if (ERR != "") return

  if (name == "RND") { VAL = rand(); VT = "n"; return }

  if (name == "ABS") {
    if (!want(AT, n, 1, "n")) return
    VAL = (A[1] < 0) ? -A[1] : A[1]; VT = "n"; return
  }
  if (name == "INT") {       # floor, so INT(-2.5) is -3, as on the C64
    if (!want(AT, n, 1, "n")) return
    v = A[1]; k = int(v)
    if (k > v) k--
    VAL = k; VT = "n"; return
  }
  if (name == "SGN") {
    if (!want(AT, n, 1, "n")) return
    VAL = (A[1] > 0) - (A[1] < 0); VT = "n"; return
  }
  if (name == "SQR") {
    if (!want(AT, n, 1, "n")) return
    if (A[1] < 0) { error("?ILLEGAL QUANTITY ERROR"); return }
    VAL = sqrt(A[1]); VT = "n"; return
  }
  if (name == "PEEK") {
    if (!want(AT, n, 1, "n")) return
    k = int(A[1])
    VAL = (k in PEEKMEM) ? PEEKMEM[k] : 0; VT = "n"; return
  }
  if (name == "CHR$") {
    if (!want(AT, n, 1, "n")) return
    VAL = chr(int(A[1])); VT = "s"; return
  }
  if (name == "STR$") {
    if (!want(AT, n, 1, "n")) return
    VAL = num2str(A[1]); VT = "s"; return
  }
  if (name == "VAL") {
    if (!want(AT, n, 1, "s")) return
    VAL = A[1] + 0; VT = "n"; return
  }
  if (name == "ASC") {
    if (!want(AT, n, 1, "s")) return
    if (A[1] == "") { error("?ILLEGAL QUANTITY ERROR"); return }
    c = substr(A[1], 1, 1)
    VAL = (c in ORD) ? ORD[c] : 0; VT = "n"; return
  }
  if (name == "LEN") {
    if (!want(AT, n, 1, "s")) return
    VAL = length(A[1]); VT = "n"; return
  }
  if (name == "LEFT$") {
    if (!want(AT, n, 1, "s") || !want(AT, n, 2, "n")) return
    k = int(A[2])
    if (k < 0) { error("?ILLEGAL QUANTITY ERROR"); return }
    VAL = substr(A[1], 1, k); VT = "s"; return
  }
  if (name == "RIGHT$") {
    if (!want(AT, n, 1, "s") || !want(AT, n, 2, "n")) return
    k = int(A[2]); L = length(A[1])
    if (k < 0) { error("?ILLEGAL QUANTITY ERROR"); return }
    VAL = (k >= L) ? A[1] : substr(A[1], L - k + 1)
    VT = "s"; return
  }
  if (name == "MID$") {
    if (!want(AT, n, 1, "s") || !want(AT, n, 2, "n")) return
    k = int(A[2])
    if (k < 1) { error("?ILLEGAL QUANTITY ERROR"); return }
    if (n >= 3) {
      if (!want(AT, n, 3, "n")) return
      VAL = substr(A[1], k, int(A[3]))
    } else {
      VAL = substr(A[1], k)
    }
    VT = "s"; return
  }
  if (name == "TAB") {       # pad to column n on the current line
    if (!want(AT, n, 1, "n")) return
    VAL = spaces(int(A[1]) - COL); VT = "s"; return
  }
  if (name == "SPC") {
    if (!want(AT, n, 1, "n")) return
    VAL = spaces(int(A[1])); VT = "s"; return
  }
  error("?SYNTAX  ERROR")
}

# ============================================================ Part 4: statements and the prompt

# Reads one line from the caller into the global INLINE. Returns 0 on disconnect.
# Plain getline reads the main input (stdin), so no /dev/stdin is needed.
function readin(   r) {
  fflush()
  r = (getline INLINE)
  if (r <= 0) return 0
  gsub(/\r/, "", INLINE)
  gsub(/[^ -~]/, "", INLINE)
  return 1
}

function do_print(   nl) {
  nl = 1
  while (ERR == "" && !at_end()) {
    if (is_p(";")) { P++; nl = 0; continue }
    if (is_p(",")) { P++; out(spaces(10 - COL % 10)); nl = 0; continue }
    expr()
    if (ERR != "") return
    out((VT == "s") ? VAL : (num2str(VAL) " "))
    nl = 1
  }
  if (nl && ERR == "") out("\r\n")
}

function do_assign() {
  if (!parse_lvalue()) return
  expect("=")
  if (ERR != "") return
  expr()
  if (ERR != "") return
  assign_var(LVK, LVN, VAL, VT)
}

function do_if(   truth) {
  expr()
  if (ERR != "") return
  if (VT == "s") { error("?TYPE MISMATCH ERROR"); return }
  truth = (VAL != 0)
  if (is_word("THEN")) P++
  else if (!is_word("GOTO")) { error("?SYNTAX  ERROR"); return }
  if (!truth) { P = NT[CL] + 1; return }            # false: skip the rest of the line
  if (P <= NT[CL] && TT[CL, P] == "N") { goto_line(int(TK[CL, P])); return }
  # otherwise the statements after THEN run next
}

function do_for(   nm, lim, step) {
  if (P > NT[CL] || TT[CL, P] != "W") { error("?SYNTAX  ERROR"); return }
  nm = TK[CL, P]; P++
  expect("=")
  if (ERR != "") return
  expr()
  if (ERR != "") return
  if (VT == "s") { error("?TYPE MISMATCH ERROR"); return }
  assign_var(nm, nm, VAL, "n")
  if (!is_word("TO")) { error("?SYNTAX  ERROR"); return }
  P++
  expr()
  if (ERR != "") return
  lim = VAL
  step = 1
  if (is_word("STEP")) {
    P++
    expr()
    if (ERR != "") return
    step = VAL
  }
  while (FSP > 0 && FVAR[FSP] == nm) FSP--      # a reused name replaces its old frame
  FSP++
  FVAR[FSP] = nm; FLIM[FSP] = lim; FSTEP[FSP] = step
  FCL[FSP] = CL; FP[FSP] = P
}

function do_next(   nm) {
  if (FSP == 0) { error("?NEXT WITHOUT FOR ERROR"); return }
  if (P <= NT[CL] && TT[CL, P] == "W") { nm = TK[CL, P]; P++ }
  else nm = FVAR[FSP]
  while (FSP > 0 && FVAR[FSP] != nm) FSP--
  if (FSP == 0) { error("?NEXT WITHOUT FOR ERROR"); return }
  VARS[nm] = VARS[nm] + FSTEP[FSP]
  if ((FSTEP[FSP] >= 0 && VARS[nm] > FLIM[FSP]) || (FSTEP[FSP] < 0 && VARS[nm] < FLIM[FSP])) {
    FSP--                                       # loop finished
    return
  }
  CL = FCL[FSP]; P = FP[FSP]
}

function do_on(   idx, kind, k, target) {
  expr()
  if (ERR != "") return
  idx = int(VAL)
  if (is_word("GOTO")) kind = "G"
  else if (is_word("GOSUB")) kind = "S"
  else { error("?SYNTAX  ERROR"); return }
  P++
  k = 0; target = 0
  while (P <= NT[CL] && TT[CL, P] == "N") {
    k++
    if (k == idx) target = int(TK[CL, P])
    P++
    if (is_p(",")) P++
    else break
  }
  if (target == 0) return                       # out of range: fall through
  if (kind == "G") goto_line(target)
  else gosub_line(target)
}

function do_input(   prompt, pv) {
  prompt = "? "
  if (P <= NT[CL] && TT[CL, P] == "S") {
    prompt = TK[CL, P]; P++
    if (is_p(";") || is_p(",")) P++
    else { error("?SYNTAX  ERROR"); return }
  }
  pv = P
  while (1) {
    out(prompt)
    if (!readin()) { error("?END OF INPUT"); return }
    P = pv
    if (input_values(INLINE)) return
    if (ERR != "") return
    out("?REDO FROM START\r\n")
  }
}

# Assigns comma-separated values to the INPUT variable list. Returns 0 if a number was bad.
function input_values(line,   items, n, i, c) {
  n = split(line, items, ",")
  i = 0
  while (1) {
    if (!parse_lvalue()) return 0
    i++
    c = (i <= n) ? items[i] : ""
    if (is_str_name(LVN)) {
      assign_var(LVK, LVN, c, "s")
    } else {
      if (c !~ /^[ \t]*[-+]?[0-9.]+([eE][-+]?[0-9]+)?[ \t]*$/) return 0
      assign_var(LVK, LVN, c + 0, "n")
    }
    if (ERR != "") return 0
    if (is_p(",")) { P++; continue }
    return 1
  }
}

# GET cannot poll the socket, so this reads a whole line and takes its first character.
function do_get() {
  if (!parse_lvalue()) return
  if (!readin()) { error("?END OF INPUT"); return }
  if (is_str_name(LVN)) assign_var(LVK, LVN, substr(INLINE, 1, 1), "s")
  else assign_var(LVK, LVN, substr(INLINE, 1, 1) + 0, "n")
}

function do_read(   dt) {
  while (1) {
    if (!parse_lvalue()) return
    DPOS++
    if (DPOS > NDATA) { error("?OUT OF DATA ERROR"); return }
    dt = (DT[DPOS] == "S") ? "s" : "n"
    assign_var(LVK, LVN, DV[DPOS], dt)
    if (ERR != "") return
    if (is_p(",")) { P++; continue }
    return
  }
}

function do_poke(   a, v) {
  expr()
  if (ERR != "") return
  a = int(VAL)
  expect(",")
  if (ERR != "") return
  expr()
  if (ERR != "") return
  v = int(VAL)
  PEEKMEM[a] = ((v % 256) + 256) % 256
}

function do_list(   i, ln) {
  ensure_order()
  for (i = 1; i <= NSORT; i++) {
    ln = SORT_[i]
    out(ln " " RAW[ln] "\r\n")
  }
}

# The immediate-mode prompt. Numbered lines are stored, anything else runs at once.
function prompt_loop(   line, ln, rest) {
  raw("READY.\r\n")
  while (readin()) {
    line = INLINE
    sub(/^[ \t]+/, "", line)
    if (line == "") { raw("READY.\r\n"); continue }
    if (match(line, /^[0-9]+/)) {
      ln = substr(line, 1, RLENGTH) + 0
      rest = substr(line, RLENGTH + 1)
      store_line(ln, rest)
      report()
      continue
    }
    run_immediate(line)
    raw("READY.\r\n")
  }
}
