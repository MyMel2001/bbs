# web-extract.awk - pulls links and forms out of raw HTML for the BBS web browser.
# Output fields are separated by ASCII 31 (unit separator):
#   L  href  text                 a link
#   F  n  method  action          form number n
#   I  n  type  name  value       input field of form n
#   O  n  name  value  label      one option of a select in form n
BEGIN { RS = "<"; OFS = "\037"; inA = 0; curf = 0; nf = 0; inSel = 0; skip = 0 }

function attr(s, a,   ls, rest, c, e) {
  ls = tolower(s)
  if (!match(ls, "[ \t\n]" a "[ \t\n]*=[ \t\n]*")) return ""
  rest = substr(s, RSTART + RLENGTH)
  c = substr(rest, 1, 1)
  if (c == "\"" || c == "'") {
    rest = substr(rest, 2); e = index(rest, c)
    return (e > 0) ? substr(rest, 1, e - 1) : rest
  }
  if (match(rest, /[ \t\n>]/)) return substr(rest, 1, RSTART - 1)
  return rest
}

function clean(s) {
  gsub(/[\001-\037\177]/, " ", s)
  gsub(/&nbsp;/, " ", s)
  gsub(/&#39;|&#x27;|&apos;/, "'", s)
  gsub(/&quot;/, "\"", s)
  gsub(/&lt;/, "<", s)
  gsub(/&gt;/, ">", s)
  gsub(/&amp;/, "\\&", s)
  gsub(/ +/, " ", s)
  sub(/^ /, "", s); sub(/ $/, "", s)
  return s
}

{
  tag = ""; txt = $0
  if (NR > 1) {
    p = index($0, ">")
    if (p > 0) { tag = substr($0, 1, p - 1); txt = substr($0, p + 1) }
  }
  t = tolower(tag); isclose = (substr(t, 1, 1) == "/")
  if (isclose) t = substr(t, 2)
  name = t; sub(/[ \t\n\/].*$/, "", name)

  if (skip) { if (isclose && (name == "script" || name == "style")) skip = 0; next }
  if (!isclose && (name == "script" || name == "style")) { skip = 1; next }

  if (name == "a") {
    if (isclose) { if (inA) { print "L", clean(href), clean(atext); inA = 0 } }
    else { href = attr(tag, "href"); inA = (href != ""); atext = "" }
  }
  else if (name == "form") {
    if (isclose) curf = 0
    else { nf++; curf = nf; print "F", nf, lower(attr(tag, "method")), clean(attr(tag, "action")) }
  }
  else if (name == "input" && curf > 0) {
    nm = attr(tag, "name")
    if (nm != "") {
      ty = tolower(attr(tag, "type")); if (ty == "") ty = "text"
      if (ty == "checkbox" || ty == "radio") {
        if (match(tolower(tag), /[ \t\n]checked([ \t\n\/]|$)/)) {
          v = clean(attr(tag, "value")); if (v == "") v = "on"
          print "I", curf, "fixed", clean(nm), v
        }
      }
      else if (ty != "submit" && ty != "button" && ty != "image" && ty != "reset" && ty != "file") {
        if (ty != "hidden" && ty != "password") ty = "text"
        print "I", curf, ty, clean(nm), clean(attr(tag, "value"))
      }
    }
  }
  else if (name == "textarea" && curf > 0 && !isclose) {
    nm = attr(tag, "name")
    if (nm != "") print "I", curf, "text", clean(nm), clean(txt)
  }
  else if (name == "select" && curf > 0) {
    if (isclose) { if (inSel) print "I", curf, "select", clean(selnm), clean(selval); inSel = 0 }
    else { selnm = attr(tag, "name"); inSel = (selnm != ""); selval = "" }
  }
  else if (name == "option" && inSel && !isclose) {
    lbl = clean(txt)
    ov = attr(tag, "value"); ov = (ov == "") ? lbl : clean(ov)
    print "O", curf, clean(selnm), ov, lbl
    if (selval == "" || match(tolower(tag), /[ \t\n]selected([ \t\n\/]|$)/)) selval = ov
  }

  if (inA) atext = atext " " txt
}
